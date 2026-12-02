using System.IO.Compression;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using FnoAlmDashboard.Contracts;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Options;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Azure DevOps REST calls as the signed-in user: FnO-Build artifacts, FnO-Release runs and their stage
/// timelines, post-deployment approvals, and environment deployment history.
/// </summary>
public sealed class AzureDevOpsService(
    DashboardSession session,
    IHttpClientFactory httpClientFactory,
    IOptions<AzureDevOpsOptions> options,
    IMemoryCache cache,
    ILogger<AzureDevOpsService> logger)
{
    public const string Scope = "499b84ac-1321-427f-aa17-267ca6975798/.default";
    private readonly AzureDevOpsOptions _options = options.Value;

    internal string OrganizationUrl => $"https://dev.azure.com/{_options.Organization}";

    internal string ProjectUrl => $"{OrganizationUrl}/{Uri.EscapeDataString(_options.Project)}";

    internal AzureDevOpsOptions Options => _options;

    public IReadOnlyList<ReleaseTarget> Targets => _options.Targets;

    /// <summary>The configured lanes followed by targets added from the dashboard, in release order.</summary>
    public async Task<IReadOnlyList<ReleaseTarget>> GetTargetsAsync(CancellationToken cancellationToken)
    {
        var environments = await GetAdoEnvironmentsAsync(cancellationToken);
        var configured = _options.Targets.Select(t => t.Key).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var managed = ReleaseTargetYaml.ManagedTargets(environments.Select(e => (e.Id, e.Name, e.Description)))
            .Where(t => !configured.Contains(t.Key));
        return [.. _options.Targets, .. managed];
    }

    public async Task<IReadOnlyList<BuildArtifact>> GetArtifactsAsync(CancellationToken cancellationToken)
    {
        var buildPipelineId = await GetPipelineIdAsync(_options.BuildPipeline, cancellationToken);
        using var document = await GetJsonAsync(
            $"{ProjectUrl}/_apis/build/builds?definitions={buildPipelineId}&$top=15&queryOrder=queueTimeDescending&api-version=7.1", cancellationToken);
        var releases = await GetReleaseTimelinesAsync(cancellationToken);
        var approvals = await GetApprovalsAsync(releases, cancellationToken);
        var targets = await GetTargetsAsync(cancellationToken);

        return document.RootElement.GetProperty("value").EnumerateArray()
            .Select(build => ToArtifact(build, releases, approvals, targets))
            .ToList();
    }

    public async Task<ArtifactDetail> GetArtifactDetailAsync(int buildId, CancellationToken cancellationToken)
    {
        using var document = await GetJsonAsync($"{ProjectUrl}/_apis/build/builds/{buildId}?api-version=7.1", cancellationToken);
        var releases = await GetReleaseTimelinesAsync(cancellationToken);
        var approvals = await GetApprovalsAsync(releases, cancellationToken);
        var targets = await GetTargetsAsync(cancellationToken);
        var artifact = ToArtifact(document.RootElement, releases, approvals, targets);
        var runs = releases.Where(r => r.Run.SourceBuildId == buildId).ToList();

        return new ArtifactDetail(
            artifact,
            await GetManifestAsync(buildId, cancellationToken),
            targets.Select(t => ReleaseMath.Promotion(t, runs, approvals)).ToList(),
            runs.OrderByDescending(r => r.Run.Queued)
                .Select(r => new ReleaseRunSummary(r.Run.RunId, r.Run.Name, r.Run.Status, r.Run.Result, r.Run.Queued, r.Run.Url))
                .ToList());
    }

    public async Task<IReadOnlyList<DeploymentRecord>> GetEnvironmentDeploymentsAsync(string powerPlatformEnvironmentId, CancellationToken cancellationToken)
    {
        var environments = await GetAdoEnvironmentsAsync(cancellationToken);
        var matches = environments.Where(e => e.Description.Contains($"ppEnvironmentId={powerPlatformEnvironmentId}", StringComparison.OrdinalIgnoreCase)).ToList();
        if (matches.Count == 0)
        {
            return [];
        }

        var releases = await GetReleaseTimelinesAsync(cancellationToken);
        var approvals = await GetApprovalsAsync(releases, cancellationToken);
        var records = new List<DeploymentRecord>();
        foreach (var environment in matches)
        {
            using var document = await GetJsonAsync(
                $"{ProjectUrl}/_apis/distributedtask/environments/{environment.Id}/environmentdeploymentrecords?top=25&api-version=7.1", cancellationToken);
            foreach (var record in document.RootElement.GetProperty("value").EnumerateArray())
            {
                var owner = record.TryGetProperty("owner", out var o) ? o : default;
                var runId = owner.ValueKind == JsonValueKind.Object && owner.TryGetProperty("id", out var idElement) ? idElement.GetInt32() : 0;
                var release = releases.FirstOrDefault(r => r.Run.RunId == runId);
                var stageName = Text(record, "stageName") ?? string.Empty;
                ApprovalInfo? approval = null;
                if (release is not null && environment.Role == "signoff")
                {
                    var approvalId = ReleaseMath.FindApprovalId(release.Records, stageName);
                    if (approvalId is not null)
                    {
                        approvals.TryGetValue(approvalId, out approval);
                    }
                }

                records.Add(new DeploymentRecord(
                    environment.Name,
                    environment.Role,
                    stageName,
                    Text(record, "result") ?? (record.TryGetProperty("finishTime", out _) ? "unknown" : "inProgress"),
                    Date(record, "startTime") ?? Date(record, "queueTime"),
                    Date(record, "finishTime"),
                    runId,
                    release?.Run.Name ?? (owner.ValueKind == JsonValueKind.Object ? Text(owner, "name") ?? runId.ToString() : runId.ToString()),
                    $"{ProjectUrl}/_build/results?buildId={runId}",
                    release?.Run.SourceVersion,
                    release?.Run.SourceBuildId,
                    approval));
            }
        }

        return records.OrderByDescending(r => r.Started).ToList();
    }

    public async Task<ApprovalInfo> DecideApprovalAsync(string approvalId, ApprovalDecision decision, CancellationToken cancellationToken)
    {
        if (decision.Status is not ("approved" or "rejected"))
        {
            throw new ArgumentException("Status must be 'approved' or 'rejected'.");
        }

        var body = JsonSerializer.Serialize(new[] { new { approvalId, status = decision.Status, comment = decision.Comment ?? string.Empty } });
        using var request = new HttpRequestMessage(HttpMethod.Patch, $"{ProjectUrl}/_apis/pipelines/approvals?api-version=7.1")
        {
            Content = new StringContent(body, Encoding.UTF8, "application/json")
        };
        using var response = await SendAsync(request, cancellationToken);
        var text = await response.Content.ReadAsStringAsync(cancellationToken);
        if (!response.IsSuccessStatusCode)
        {
            var message = TryReadMessage(text) ?? $"Azure DevOps returned HTTP {(int)response.StatusCode}.";
            throw new InvalidOperationException(message);
        }

        InvalidateReleases();
        using var document = JsonDocument.Parse(text);
        return ToApproval(document.RootElement.GetProperty("value")[0]);
    }

    public void InvalidateReleases() => cache.Remove("ado:releases");

    public void InvalidateEnvironments() => cache.Remove("ado:environments");

    /// <summary>Sends a JSON request as the signed-in user. Returns null for an empty response body.</summary>
    internal async Task<JsonDocument?> SendJsonAsync(HttpMethod method, string url, object? body, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(method, url);
        if (body is not null)
        {
            request.Content = new StringContent(body as string ?? JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
        }

        using var response = await SendAsync(request, cancellationToken);
        var text = await response.Content.ReadAsStringAsync(cancellationToken);
        if (!response.IsSuccessStatusCode)
        {
            throw new HttpRequestException(TryReadMessage(text) ?? $"Azure DevOps returned HTTP {(int)response.StatusCode}.", null, response.StatusCode);
        }

        return string.IsNullOrWhiteSpace(text) ? null : JsonDocument.Parse(text);
    }

    // ------------------------------------------------------------------------------------------ release runs

    private async Task<IReadOnlyList<AdoRunTimeline>> GetReleaseTimelinesAsync(CancellationToken cancellationToken)
    {
        if (cache.TryGetValue("ado:releases", out IReadOnlyList<AdoRunTimeline>? cached) && cached is not null)
        {
            return cached;
        }

        var releasePipelineId = await GetPipelineIdAsync(_options.ReleasePipeline, cancellationToken);
        using var document = await GetJsonAsync(
            $"{ProjectUrl}/_apis/build/builds?definitions={releasePipelineId}&$top=30&queryOrder=queueTimeDescending&api-version=7.1", cancellationToken);

        var runs = new List<AdoRunTimeline>();
        foreach (var build in document.RootElement.GetProperty("value").EnumerateArray())
        {
            var runId = build.GetProperty("id").GetInt32();
            var source = await GetRunSourceAsync(releasePipelineId, runId, cancellationToken);
            var run = new AdoReleaseRun(
                runId,
                Text(build, "buildNumber") ?? runId.ToString(),
                Text(build, "status") ?? "unknown",
                Text(build, "result"),
                Date(build, "queueTime"),
                source.BuildId,
                source.Version,
                $"{ProjectUrl}/_build/results?buildId={runId}");
            runs.Add(new AdoRunTimeline(run, await GetTimelineAsync(runId, run.Status == "completed", cancellationToken)));
        }

        cache.Set("ado:releases", (IReadOnlyList<AdoRunTimeline>)runs, TimeSpan.FromSeconds(20));
        return runs;
    }

    /// <summary>The FnO-Build run a release run consumed, from the run's pipeline resources.</summary>
    private async Task<(int? BuildId, string? Version)> GetRunSourceAsync(int pipelineId, int runId, CancellationToken cancellationToken)
    {
        var key = $"ado:runsource:{runId}";
        if (cache.TryGetValue(key, out (int? BuildId, string? Version) cached))
        {
            return cached;
        }

        using var document = await GetJsonAsync($"{ProjectUrl}/_apis/pipelines/{pipelineId}/runs/{runId}?api-version=7.1", cancellationToken);
        (int? BuildId, string? Version) source = (null, null);
        if (document.RootElement.TryGetProperty("resources", out var resources) &&
            resources.TryGetProperty("pipelines", out var pipelines))
        {
            foreach (var resource in pipelines.EnumerateObject())
            {
                var pipeline = resource.Value.TryGetProperty("pipeline", out var p) ? p : default;
                if (pipeline.ValueKind == JsonValueKind.Object && pipeline.TryGetProperty("id", out var id))
                {
                    source = (id.GetInt32(), Text(resource.Value, "version"));
                    break;
                }
            }
        }

        cache.Set(key, source);
        return source;
    }

    private async Task<IReadOnlyList<AdoTimelineRecord>> GetTimelineAsync(int runId, bool completed, CancellationToken cancellationToken)
    {
        var key = $"ado:timeline:{runId}";
        if (completed && cache.TryGetValue(key, out IReadOnlyList<AdoTimelineRecord>? cached) && cached is not null)
        {
            return cached;
        }

        using var document = await GetJsonAsync($"{ProjectUrl}/_apis/build/builds/{runId}/timeline?api-version=7.1", cancellationToken);
        var records = document.RootElement.TryGetProperty("records", out var array)
            ? array.EnumerateArray().Select(r => new AdoTimelineRecord(
                Text(r, "id") ?? string.Empty,
                Text(r, "parentId"),
                Text(r, "type") ?? string.Empty,
                Text(r, "name") ?? string.Empty,
                Text(r, "identifier"),
                Text(r, "state") ?? "pending",
                Text(r, "result"),
                Date(r, "startTime"),
                Date(r, "finishTime"))).ToList()
            : [];

        if (completed)
        {
            cache.Set(key, (IReadOnlyList<AdoTimelineRecord>)records);
        }

        return records;
    }

    private async Task<IReadOnlyDictionary<string, ApprovalInfo>> GetApprovalsAsync(IReadOnlyList<AdoRunTimeline> runs, CancellationToken cancellationToken)
    {
        var ids = runs.SelectMany(r => r.Records).Where(r => r.Type == "Checkpoint.Approval").Select(r => r.Id).Distinct().ToList();
        var result = new Dictionary<string, ApprovalInfo>(StringComparer.OrdinalIgnoreCase);
        foreach (var chunk in ids.Chunk(25))
        {
            try
            {
                using var document = await GetJsonAsync(
                    $"{ProjectUrl}/_apis/pipelines/approvals?approvalIds={string.Join(',', chunk)}&$expand=steps&api-version=7.1", cancellationToken);
                foreach (var approval in document.RootElement.GetProperty("value").EnumerateArray())
                {
                    var info = ToApproval(approval);
                    result[info.ApprovalId] = info;
                }
            }
            catch (HttpRequestException exception)
            {
                logger.LogWarning(exception, "Approvals lookup failed.");
            }
        }

        return result;
    }

    private BuildArtifact ToArtifact(JsonElement build, IReadOnlyList<AdoRunTimeline> releases, IReadOnlyDictionary<string, ApprovalInfo> approvals, IReadOnlyList<ReleaseTarget> targets)
    {
        var buildId = build.GetProperty("id").GetInt32();
        var tags = build.TryGetProperty("tags", out var t) ? t.EnumerateArray().Select(x => x.GetString() ?? string.Empty).ToList() : [];
        var runs = releases.Where(r => r.Run.SourceBuildId == buildId).ToList();
        var coverage = targets.Select(target =>
        {
            var promotion = ReleaseMath.Promotion(target, runs, approvals);
            return new TargetCoverage(target.Key, target.DisplayName, promotion.Deploy, promotion.Signoff);
        }).ToList();

        return new BuildArtifact(
            buildId,
            Text(build, "buildNumber") ?? buildId.ToString(),
            Text(build, "status") ?? "unknown",
            Text(build, "result"),
            Text(build, "sourceBranch")?.Replace("refs/heads/", string.Empty),
            Text(build, "sourceVersion"),
            build.TryGetProperty("requestedFor", out var rf) ? Text(rf, "displayName") : null,
            Date(build, "queueTime"),
            Date(build, "finishTime"),
            tags.FirstOrDefault(x => x.StartsWith("app-", StringComparison.Ordinal))?[4..],
            tags.Where(x => x.StartsWith("model-", StringComparison.Ordinal)).Select(x => x[6..]).ToList(),
            $"{ProjectUrl}/_build/results?buildId={buildId}",
            coverage);
    }

    private async Task<IReadOnlyDictionary<string, object?>?> GetManifestAsync(int buildId, CancellationToken cancellationToken)
    {
        var key = $"ado:manifest:{buildId}";
        if (cache.TryGetValue(key, out IReadOnlyDictionary<string, object?>? cached))
        {
            return cached;
        }

        try
        {
            using var artifact = await GetJsonAsync(
                $"{ProjectUrl}/_apis/build/builds/{buildId}/artifacts?artifactName={Uri.EscapeDataString(_options.ArtifactName)}&api-version=7.1", cancellationToken);
            var downloadUrl = artifact.RootElement.GetProperty("resource").GetProperty("downloadUrl").GetString();
            using var request = new HttpRequestMessage(HttpMethod.Get, downloadUrl);
            using var response = await SendAsync(request, cancellationToken);
            response.EnsureSuccessStatusCode();
            await using var zipStream = new MemoryStream();
            await response.Content.CopyToAsync(zipStream, cancellationToken);
            using var zip = new ZipArchive(zipStream, ZipArchiveMode.Read);
            var entry = zip.Entries.FirstOrDefault(e => e.Name.Equals("build-manifest.json", StringComparison.OrdinalIgnoreCase));
            IReadOnlyDictionary<string, object?>? manifest = null;
            if (entry is not null)
            {
                await using var manifestStream = entry.Open();
                manifest = await JsonSerializer.DeserializeAsync<Dictionary<string, object?>>(manifestStream, cancellationToken: cancellationToken);
            }

            cache.Set(key, manifest);
            return manifest;
        }
        catch (Exception exception) when (exception is HttpRequestException or InvalidDataException or KeyNotFoundException or JsonException)
        {
            logger.LogInformation(exception, "No build manifest for build {BuildId}.", buildId);
            return null;
        }
    }

    // ------------------------------------------------------------------------------------------ helpers

    internal sealed record AdoEnvironment(int Id, string Name, string Description, string Role);

    internal async Task<IReadOnlyList<AdoEnvironment>> GetAdoEnvironmentsAsync(CancellationToken cancellationToken)
    {
        if (cache.TryGetValue("ado:environments", out IReadOnlyList<AdoEnvironment>? cached) && cached is not null)
        {
            return cached;
        }

        using var document = await GetJsonAsync($"{ProjectUrl}/_apis/distributedtask/environments?$top=200&api-version=7.1", cancellationToken);
        var environments = document.RootElement.GetProperty("value").EnumerateArray()
            .Select(e =>
            {
                var description = Text(e, "description") ?? string.Empty;
                var role = description.Contains("role=signoff", StringComparison.OrdinalIgnoreCase) ? "signoff" : "deploy";
                return new AdoEnvironment(e.GetProperty("id").GetInt32(), Text(e, "name") ?? string.Empty, description, role);
            })
            .Where(e => e.Description.Contains("ppEnvironmentId=", StringComparison.OrdinalIgnoreCase))
            .ToList();
        cache.Set("ado:environments", (IReadOnlyList<AdoEnvironment>)environments, TimeSpan.FromMinutes(5));
        return environments;
    }

    internal async Task<int> GetPipelineIdAsync(string name, CancellationToken cancellationToken)
    {
        var key = $"ado:pipeline:{name}";
        if (cache.TryGetValue(key, out int id))
        {
            return id;
        }

        using var document = await GetJsonAsync($"{ProjectUrl}/_apis/pipelines?$top=200&api-version=7.1", cancellationToken);
        var pipeline = document.RootElement.GetProperty("value").EnumerateArray()
            .FirstOrDefault(p => string.Equals(Text(p, "name"), name, StringComparison.OrdinalIgnoreCase));
        if (pipeline.ValueKind != JsonValueKind.Object)
        {
            throw new KeyNotFoundException($"Azure DevOps pipeline '{name}' was not found in {_options.Project}.");
        }

        id = pipeline.GetProperty("id").GetInt32();
        cache.Set(key, id);
        return id;
    }

    internal async Task<JsonDocument> GetJsonAsync(string url, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        using var response = await SendAsync(request, cancellationToken);
        if (!response.IsSuccessStatusCode)
        {
            var text = await response.Content.ReadAsStringAsync(cancellationToken);
            throw new HttpRequestException(TryReadMessage(text) ?? $"Azure DevOps returned HTTP {(int)response.StatusCode}.", null, response.StatusCode);
        }

        await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
        return await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
    }

    private async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", await session.GetTokenAsync(Scope, cancellationToken));
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        return await httpClientFactory.CreateClient("ado").SendAsync(request, cancellationToken);
    }

    private static ApprovalInfo ToApproval(JsonElement approval)
    {
        var steps = approval.TryGetProperty("steps", out var s) && s.ValueKind == JsonValueKind.Array ? s.EnumerateArray().ToList() : [];
        var decided = steps.FirstOrDefault(step => step.TryGetProperty("actualApprover", out _));
        var approver = decided.ValueKind == JsonValueKind.Object
            ? Text(decided.GetProperty("actualApprover"), "displayName")
            : steps.Count > 0 && steps[0].TryGetProperty("assignedApprover", out var assigned) ? Text(assigned, "displayName") : null;
        return new ApprovalInfo(
            Text(approval, "id") ?? string.Empty,
            Text(approval, "status") ?? "unknown",
            approver,
            decided.ValueKind == JsonValueKind.Object ? Text(decided, "comment") : null,
            Date(approval, "createdOn"),
            decided.ValueKind == JsonValueKind.Object ? Date(decided, "lastModifiedOn") ?? Date(approval, "lastModifiedOn") : null,
            Text(approval, "instructions"));
    }

    private static string? TryReadMessage(string text)
    {
        try
        {
            using var document = JsonDocument.Parse(text);
            return Text(document.RootElement, "message");
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static string? Text(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) && value.ValueKind != JsonValueKind.Null
            ? value.ValueKind == JsonValueKind.String ? value.GetString() : value.ToString()
            : null;

    private static DateTimeOffset? Date(JsonElement element, string name) =>
        Text(element, name) is { } text && DateTimeOffset.TryParse(text, out var value) ? value : null;
}
