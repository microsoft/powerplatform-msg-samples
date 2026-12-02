using System.Net;
using FnoAlmDashboard.Contracts;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Adds an environment from a connected tenant to the end of FnO-Release, and takes it out again. Everything it
/// creates in Azure DevOps carries managedBy=fno-alm-dashboard, so Reset demo can find and delete it. Nothing here
/// queues the pipeline or writes to the other tenant.
/// </summary>
public sealed class ReleaseTargetManager(AzureDevOpsService ado, TenantDirectory tenants, ILogger<ReleaseTargetManager> logger)
{
    private const string ApprovalCheckTypeId = "8c6f20a7-a545-4486-9777-f762fafe0d4d";
    private static readonly SemaphoreSlim Gate = new(1, 1);

    private sealed class Created
    {
        public string? ServiceConnectionId;
        public readonly List<int> EnvironmentIds = [];
    }

    public async Task<ReleaseChangeResult> AddAsync(string tenantId, string environmentId, CancellationToken cancellationToken)
    {
        var options = ado.Options;
        if (string.IsNullOrWhiteSpace(options.Repository) || !Guid.TryParse(options.DeployAppId, out _) || options.Targets.Count == 0)
        {
            throw new InvalidOperationException("Set AzureDevOps:Repository, AzureDevOps:DeployAppId, and at least one AzureDevOps:Targets entry in appsettings.json.");
        }

        var (tenant, environment) = await tenants.GetEnvironmentAsync(tenantId, environmentId, cancellationToken);
        if (string.IsNullOrWhiteSpace(environment.DataverseUrl))
        {
            throw new InvalidOperationException($"{environment.DisplayName} has no Dataverse URL, so pac package deploy can't target it.");
        }

        await Gate.WaitAsync(cancellationToken);
        var created = new Created();
        string? projectId = null;
        try
        {
            ado.InvalidateEnvironments();
            var targets = await ado.GetTargetsAsync(cancellationToken);
            if (targets.FirstOrDefault(t => Same(t.PowerPlatformEnvironmentId, environment.Id)) is { } existing)
            {
                throw new InvalidOperationException($"{environment.DisplayName} is already in {options.ReleasePipeline} as stage {existing.DeployStage}.");
            }

            var key = ReleaseTargetYaml.KeyFor(environment.DisplayName, targets.Select(t => t.Key));
            var url = environment.DataverseUrl.TrimEnd('/');
            var label = $"{environment.DisplayName} ({tenant.Domain})";
            var previous = targets[^1];
            projectId = await GetProjectIdAsync(cancellationToken);
            var pipelineId = await ado.GetPipelineIdAsync(options.ReleasePipeline, cancellationToken);
            var approver = await GetCurrentApproverAsync(cancellationToken);
            var steps = new List<ReleaseChangeStep>();

            // 1. The identity the stage would deploy with: a workload identity service connection to the other tenant.
            var connectionName = $"PowerPlatform-{key}";
            var connectionDescription = ReleaseTargetYaml.Describe(
            [
                new("managedBy", ReleaseTargetYaml.ManagedBy), new("key", key), new("tenantId", tenant.TenantId),
                new("tenant", tenant.Domain), new("environment", environment.DisplayName)
            ]);
            using (var connection = await ado.SendJsonAsync(HttpMethod.Post, $"{ado.OrganizationUrl}/_apis/serviceendpoint/endpoints?api-version=7.1", new
                   {
                       name = connectionName,
                       type = "powerplatform-spn",
                       url = url + "/",
                       description = connectionDescription,
                       authorization = new
                       {
                           scheme = "WorkloadIdentityFederation",
                           parameters = new Dictionary<string, string> { ["tenantid"] = tenant.TenantId, ["serviceprincipalid"] = options.DeployAppId }
                       },
                       isShared = false,
                       serviceEndpointProjectReferences = new[]
                       {
                           new { projectReference = new { id = projectId, name = options.Project }, name = connectionName, description = connectionDescription }
                       }
                   }, cancellationToken))
            {
                created.ServiceConnectionId = connection?.RootElement.GetProperty("id").GetString()
                                              ?? throw new InvalidOperationException("Azure DevOps didn't return the new service connection.");
            }

            await AuthorizeAsync("endpoint", created.ServiceConnectionId, pipelineId, cancellationToken);
            steps.Add(new("Service connection", $"{connectionName}: workload identity federation to {tenant.Domain} for app {options.DeployAppId}.",
                $"{ado.ProjectUrl}/_settings/adminservices?resourceId={created.ServiceConnectionId}"));

            // 2. Deployment history and the post-deployment approval, same shape as the home tenant's lanes.
            KeyValuePair<string, string?>[] Values(string role) =>
            [
                new("ppEnvironmentId", environment.Id), new("url", url), new("role", role), new("key", key),
                new("tenantId", tenant.TenantId), new("tenant", tenant.Domain), new("environment", environment.DisplayName),
                new("serviceConnectionId", created.ServiceConnectionId), new("managedBy", ReleaseTargetYaml.ManagedBy)
            ];
            var deployName = $"FnO-{key}";
            var signoffName = $"FnO-{key}-Signoff";
            var deployId = await CreateEnvironmentAsync(deployName, ReleaseTargetYaml.Describe(Values("deploy")), created, pipelineId, cancellationToken);
            var signoffId = await CreateEnvironmentAsync(signoffName, ReleaseTargetYaml.Describe(Values("signoff")), created, pipelineId, cancellationToken);
            using (await ado.SendJsonAsync(HttpMethod.Post, $"{ado.ProjectUrl}/_apis/pipelines/checks/configurations?api-version=7.1-preview.1", new
                   {
                       type = new { id = ApprovalCheckTypeId, name = "Approval" },
                       settings = new
                       {
                           approvers = new[] { approver },
                           executionOrder = "anyOrder",
                           minRequiredApprovers = 0,
                           instructions = $"Post-deployment sign-off for {label}: confirm the deployment is healthy.",
                           blockedApprovers = Array.Empty<object>()
                       },
                       resource = new { type = "environment", id = signoffId.ToString(), name = signoffName },
                       timeout = 10080
                   }, cancellationToken))
            {
            }

            steps.Add(new("Azure DevOps environments", $"{deployName} records the deployment. {signoffName} holds your post-deployment approval.",
                $"{ado.ProjectUrl}/_environments/{deployId}"));

            // 3. The stage itself, compiled with a preview run before anything is committed.
            var target = new ReleaseTarget
            {
                Key = key,
                DisplayName = tenant.Domain.Split('.')[0],
                PowerPlatformEnvironmentId = environment.Id,
                DeployEnvironment = deployName,
                SignoffEnvironment = signoffName,
                Managed = true,
                TenantId = tenant.TenantId,
                TenantDomain = tenant.Domain,
                EnvironmentName = environment.DisplayName,
                EnvironmentUrl = url,
                ServiceConnectionId = created.ServiceConnectionId
            };
            var (yaml, head) = await ReadPipelineAsync(cancellationToken);
            var updated = ReleaseTargetYaml.WithTargets(yaml, [.. targets.Where(t => t.Managed), target], options.Targets[^1].Key);
            var stages = await PreviewAsync(pipelineId, updated, cancellationToken);
            steps.Add(new("Pipeline compiled", $"A preview run compiled {options.ReleasePipeline} with {stages} stages. Nothing was queued.", null));

            var commitUrl = await PushAsync(updated, head, $"{options.ReleasePipeline}: add {label} after {previous.EnvironmentName ?? previous.DisplayName}", cancellationToken);
            steps.Add(new("Release pipeline updated", $"{target.DeployStage} and {target.SignoffStage} now run after {previous.SignoffStage}.", commitUrl));

            logger.LogInformation("Added release target {Key} for {Environment} in {Tenant}.", key, environment.DisplayName, tenant.Domain);
            return new ReleaseChangeResult($"Added {environment.DisplayName} from {tenant.Domain} to the end of {options.ReleasePipeline}.", steps, commitUrl);
        }
        catch
        {
            await RollbackAsync(created, projectId);
            throw;
        }
        finally
        {
            ado.InvalidateEnvironments();
            ado.InvalidateReleases();
            Gate.Release();
        }
    }

    public async Task<ReleaseChangeResult> RemoveAsync(string key, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);
        try
        {
            ado.InvalidateEnvironments();
            var targets = await ado.GetTargetsAsync(cancellationToken);
            var target = targets.FirstOrDefault(t => t.Managed && Same(t.Key, key))
                         ?? throw new KeyNotFoundException($"No dashboard-added target {key}. Lanes from appsettings.json can't be removed here.");
            var steps = new List<ReleaseChangeStep>();

            // The stage goes first, so the pipeline never references a deleted environment or connection.
            var commitUrl = await RewriteBlockAsync([.. targets.Where(t => t.Managed && !Same(t.Key, key))],
                $"{ado.Options.ReleasePipeline}: remove {target.EnvironmentName} ({target.TenantDomain})", cancellationToken);
            steps.Add(new("Release pipeline updated", $"Removed {target.DeployStage} and {target.SignoffStage}.", commitUrl));

            var projectId = await GetProjectIdAsync(cancellationToken);
            foreach (var id in new[] { target.DeployEnvironmentId, target.SignoffEnvironmentId }.OfType<int>())
            {
                await DeleteEnvironmentAsync(id, cancellationToken);
            }

            steps.Add(new("Azure DevOps environments", $"Deleted {target.DeployEnvironment} and {target.SignoffEnvironment}.", null));
            if (!string.IsNullOrWhiteSpace(target.ServiceConnectionId))
            {
                await DeleteServiceConnectionAsync(target.ServiceConnectionId, projectId, cancellationToken);
                steps.Add(new("Service connection", $"Deleted PowerPlatform-{target.Key}.", null));
            }

            return new ReleaseChangeResult($"Removed {target.EnvironmentName} from {ado.Options.ReleasePipeline}.", steps, commitUrl);
        }
        finally
        {
            ado.InvalidateEnvironments();
            ado.InvalidateReleases();
            Gate.Release();
        }
    }

    /// <summary>
    /// Back to the home tenant only: empties the dashboard block in the release pipeline, deletes every Azure DevOps
    /// environment and service connection the dashboard created, and forgets the added tenants.
    /// </summary>
    public async Task<ReleaseChangeResult> ResetAsync(bool turnOffMultiTenant, CancellationToken cancellationToken)
    {
        await Gate.WaitAsync(cancellationToken);
        try
        {
            var steps = new List<ReleaseChangeStep>();
            var commitUrl = await RewriteBlockAsync([], $"{ado.Options.ReleasePipeline}: reset dashboard-added targets", cancellationToken);
            steps.Add(commitUrl is null
                ? new("Release pipeline", "No dashboard-added stages to remove.", null)
                : new("Release pipeline", "Removed every dashboard-added stage.", commitUrl));

            var projectId = await GetProjectIdAsync(cancellationToken);
            var environments = new List<(int Id, string Name)>();
            using (var document = await ado.GetJsonAsync($"{ado.ProjectUrl}/_apis/distributedtask/environments?$top=500&api-version=7.1", cancellationToken))
            {
                environments.AddRange(document.RootElement.GetProperty("value").EnumerateArray()
                    .Where(e => ReleaseTargetYaml.IsManaged(Text(e, "description")))
                    .Select(e => (e.GetProperty("id").GetInt32(), Text(e, "name") ?? string.Empty)));
            }

            foreach (var (id, _) in environments)
            {
                await DeleteEnvironmentAsync(id, cancellationToken);
            }

            steps.Add(new("Azure DevOps environments", environments.Count == 0 ? "None to remove." : $"Deleted {string.Join(", ", environments.Select(e => e.Name))}.", null));

            var connections = new List<(string Id, string Name)>();
            using (var document = await ado.GetJsonAsync($"{ado.ProjectUrl}/_apis/serviceendpoint/endpoints?api-version=7.1", cancellationToken))
            {
                connections.AddRange(document.RootElement.GetProperty("value").EnumerateArray()
                    .Where(e => ReleaseTargetYaml.IsManaged(Text(e, "description")))
                    .Select(e => (Text(e, "id") ?? string.Empty, Text(e, "name") ?? string.Empty)));
            }

            foreach (var (id, _) in connections)
            {
                await DeleteServiceConnectionAsync(id, projectId, cancellationToken);
            }

            steps.Add(new("Service connections", connections.Count == 0 ? "None to remove." : $"Deleted {string.Join(", ", connections.Select(c => c.Name))}.", null));

            var removed = tenants.Reset(turnOffMultiTenant);
            steps.Add(new("Tenants",
                $"Disconnected and removed {removed} tenant(s){(turnOffMultiTenant ? " and turned multi-tenant mode off" : string.Empty)}. Admin consent in those tenants stays in place.",
                null));
            logger.LogInformation("Demo reset: {Environments} environment(s), {Connections} service connection(s), {Tenants} tenant(s).",
                environments.Count, connections.Count, removed);
            return new ReleaseChangeResult("The dashboard is back to the home tenant only.", steps, commitUrl);
        }
        finally
        {
            ado.InvalidateEnvironments();
            ado.InvalidateReleases();
            Gate.Release();
        }
    }

    // ---------------------------------------------------------------- Azure DevOps helpers

    private async Task<string?> RewriteBlockAsync(IReadOnlyList<ReleaseTarget> managed, string message, CancellationToken cancellationToken)
    {
        var (yaml, head) = await ReadPipelineAsync(cancellationToken);
        var updated = ReleaseTargetYaml.WithTargets(yaml, managed, ado.Options.Targets[^1].Key);
        return updated == yaml ? null : await PushAsync(updated, head, message, cancellationToken);
    }

    private async Task<string> GetProjectIdAsync(CancellationToken cancellationToken)
    {
        using var document = await ado.GetJsonAsync($"{ado.OrganizationUrl}/_apis/projects/{Uri.EscapeDataString(ado.Options.Project)}?api-version=7.1", cancellationToken);
        return document.RootElement.GetProperty("id").GetString()!;
    }

    private async Task<object> GetCurrentApproverAsync(CancellationToken cancellationToken)
    {
        using var document = await ado.GetJsonAsync($"{ado.OrganizationUrl}/_apis/connectionData", cancellationToken);
        var user = document.RootElement.GetProperty("authenticatedUser");
        var account = user.TryGetProperty("properties", out var properties) && properties.TryGetProperty("Account", out var a) ? Text(a, "$value") : null;
        return new
        {
            id = Text(user, "id") ?? throw new InvalidOperationException("Azure DevOps didn't return your identity."),
            displayName = Text(user, "providerDisplayName"),
            uniqueName = account,
            descriptor = Text(user, "subjectDescriptor")
        };
    }

    private async Task AuthorizeAsync(string resourceType, string resourceId, int pipelineId, CancellationToken cancellationToken)
    {
        using var _ = await ado.SendJsonAsync(HttpMethod.Patch,
            $"{ado.ProjectUrl}/_apis/pipelines/pipelinepermissions/{resourceType}/{resourceId}?api-version=7.1-preview.1",
            new { pipelines = new[] { new { id = pipelineId, authorized = true } } }, cancellationToken);
    }

    private async Task<int> CreateEnvironmentAsync(string name, string description, Created created, int pipelineId, CancellationToken cancellationToken)
    {
        using var document = await ado.SendJsonAsync(HttpMethod.Post, $"{ado.ProjectUrl}/_apis/distributedtask/environments?api-version=7.1",
            new { name, description }, cancellationToken);
        var id = document?.RootElement.GetProperty("id").GetInt32() ?? throw new InvalidOperationException($"Azure DevOps didn't return environment {name}.");
        created.EnvironmentIds.Add(id);
        await AuthorizeAsync("environment", id.ToString(), pipelineId, cancellationToken);
        return id;
    }

    private string RepositoryPath => $"{ado.ProjectUrl}/_apis/git/repositories/{Uri.EscapeDataString(ado.Options.Repository)}";

    private async Task<(string Yaml, string Head)> ReadPipelineAsync(CancellationToken cancellationToken)
    {
        var branch = $"refs/heads/{ado.Options.Branch}";
        string head;
        using (var refs = await ado.GetJsonAsync($"{RepositoryPath}/refs?filter={branch[5..]}&api-version=7.1", cancellationToken))
        {
            head = refs.RootElement.GetProperty("value").EnumerateArray()
                       .Where(r => Text(r, "name") == branch)
                       .Select(r => Text(r, "objectId"))
                       .FirstOrDefault()
                   ?? throw new KeyNotFoundException($"Branch {ado.Options.Branch} wasn't found in {ado.Options.Repository}.");
        }

        using var item = await ado.GetJsonAsync(
            $"{RepositoryPath}/items?path={Uri.EscapeDataString(ado.Options.ReleasePipelinePath)}&versionDescriptor.version={head}&versionDescriptor.versionType=commit&includeContent=true&$format=json&api-version=7.1",
            cancellationToken);
        return (Text(item.RootElement, "content") ?? throw new InvalidOperationException("The release pipeline file is empty."), head);
    }

    private async Task<string> PushAsync(string yaml, string head, string message, CancellationToken cancellationToken)
    {
        using var document = await ado.SendJsonAsync(HttpMethod.Post, $"{RepositoryPath}/pushes?api-version=7.1", new
        {
            refUpdates = new[] { new { name = $"refs/heads/{ado.Options.Branch}", oldObjectId = head } },
            commits = new[]
            {
                new
                {
                    comment = $"{message}\n\nMade by the FnO ALM Dashboard (Releases > Add environment).",
                    changes = new[]
                    {
                        new { changeType = "edit", item = new { path = ado.Options.ReleasePipelinePath }, newContent = new { content = yaml, contentType = "rawtext" } }
                    }
                }
            }
        }, cancellationToken);
        var commitId = document?.RootElement.GetProperty("commits")[0].GetProperty("commitId").GetString();
        return $"{ado.ProjectUrl}/_git/{Uri.EscapeDataString(ado.Options.Repository)}/commit/{commitId}";
    }

    private async Task<int> PreviewAsync(int pipelineId, string yaml, CancellationToken cancellationToken)
    {
        try
        {
            using var document = await ado.SendJsonAsync(HttpMethod.Post, $"{ado.ProjectUrl}/_apis/pipelines/{pipelineId}/preview?api-version=7.1",
                new { previewRun = true, yamlOverride = yaml }, cancellationToken);
            var finalYaml = document is not null ? Text(document.RootElement, "finalYaml") ?? string.Empty : string.Empty;
            return finalYaml.Split('\n').Count(line => line.StartsWith("- stage:", StringComparison.Ordinal));
        }
        catch (HttpRequestException exception)
        {
            throw new InvalidOperationException($"{ado.Options.ReleasePipeline} didn't compile with the new stage, so nothing was committed: {exception.Message}");
        }
    }

    private async Task DeleteEnvironmentAsync(int id, CancellationToken cancellationToken)
    {
        try
        {
            using var _ = await ado.SendJsonAsync(HttpMethod.Delete, $"{ado.ProjectUrl}/_apis/distributedtask/environments/{id}?api-version=7.1", null, cancellationToken);
        }
        catch (HttpRequestException exception) when (exception.StatusCode == HttpStatusCode.NotFound)
        {
        }
    }

    private async Task DeleteServiceConnectionAsync(string id, string projectId, CancellationToken cancellationToken)
    {
        try
        {
            using var _ = await ado.SendJsonAsync(HttpMethod.Delete,
                $"{ado.OrganizationUrl}/_apis/serviceendpoint/endpoints/{id}?projectIds={projectId}&api-version=7.1", null, cancellationToken);
        }
        catch (HttpRequestException exception) when (exception.StatusCode == HttpStatusCode.NotFound)
        {
        }
    }

    private async Task RollbackAsync(Created created, string? projectId)
    {
        foreach (var id in created.EnvironmentIds)
        {
            try { await DeleteEnvironmentAsync(id, CancellationToken.None); }
            catch (HttpRequestException exception) { logger.LogWarning(exception, "Rollback couldn't delete environment {Id}.", id); }
        }

        if (created.ServiceConnectionId is not null && projectId is not null)
        {
            try { await DeleteServiceConnectionAsync(created.ServiceConnectionId, projectId, CancellationToken.None); }
            catch (HttpRequestException exception) { logger.LogWarning(exception, "Rollback couldn't delete service connection {Id}.", created.ServiceConnectionId); }
        }
    }

    private static string? Text(System.Text.Json.JsonElement element, string name) =>
        element.ValueKind == System.Text.Json.JsonValueKind.Object && element.TryGetProperty(name, out var value) &&
        value.ValueKind == System.Text.Json.JsonValueKind.String
            ? value.GetString()
            : null;

    private static bool Same(string? left, string? right) => string.Equals(left, right, StringComparison.OrdinalIgnoreCase);
}
