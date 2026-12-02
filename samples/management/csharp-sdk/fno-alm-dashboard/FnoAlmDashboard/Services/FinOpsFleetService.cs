using System.Collections.Concurrent;
using System.Text.Json;
using FnoAlmDashboard.Contracts;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Options;
using Microsoft.Kiota.Abstractions;
using Microsoft.PowerPlatform.Management.Models;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Finance and Operations environment health and versions through the Power Platform Management SDK
/// (the same API surface as pac dynamics).
/// </summary>
public sealed class FinOpsFleetService(
    DashboardSession session,
    IOptions<PowerPlatformOptions> powerPlatformOptions,
    IOptions<AzureDevOpsOptions> azureDevOpsOptions,
    IOptions<DashboardOptions> dashboardOptions,
    IMemoryCache cache,
    ILogger<FinOpsFleetService> logger)
{
    private readonly string _apiVersion = powerPlatformOptions.Value.ApiVersion;
    private readonly AzureDevOpsOptions _ado = azureDevOpsOptions.Value;
    private readonly TimeSpan _ttl = TimeSpan.FromSeconds(dashboardOptions.Value.CacheSeconds);

    public static readonly IReadOnlyList<string> FleetSdkCalls =
    [
        "client.Environmentmanagement.Environments.GetAsync()",
        "client.Authorization.RoleAssignments.GetAsync()",
        "client.Dynamics.Environments[id].Finopsproperties.GetAsync()",
        "client.Dynamics.Environments[id].Finopsadminsettings.GetAsync()",
        "client.Dynamics.Environments[id].Operationerrors.GetAsync()"
    ];

    public async Task<FleetResponse> GetFleetAsync(bool refresh, CancellationToken cancellationToken)
    {
        var access = session.GetAccess();
        var environments = await GetFinOpsEnvironmentsAsync(refresh, cancellationToken);
        var visible = environments.Where(e => AccessEvaluator.CanRead(access, e.Id!, e.EnvironmentGroupId)).ToList();

        var results = new ConcurrentBag<FinOpsEnvironment>();
        await Parallel.ForEachAsync(visible, new ParallelOptions { MaxDegreeOfParallelism = 6, CancellationToken = cancellationToken },
            async (environment, token) => results.Add(await BuildSummaryAsync(environment, access, refresh, token)));

        return new FleetResponse(
            results.OrderBy(e => SortKey(e)).ThenBy(e => e.DisplayName, StringComparer.OrdinalIgnoreCase).ToList(),
            environments.Count - visible.Count,
            DateTimeOffset.UtcNow,
            access.Summary,
            FleetSdkCalls);
    }

    public async Task<(FinOpsEnvironment Summary, EnvironmentResponse Environment)> GetSummaryAsync(string environmentId, CancellationToken cancellationToken)
    {
        var access = session.GetAccess();
        var environment = (await GetFinOpsEnvironmentsAsync(false, cancellationToken))
            .FirstOrDefault(e => string.Equals(e.Id, environmentId, StringComparison.OrdinalIgnoreCase))
            ?? throw new KeyNotFoundException($"No Finance and Operations environment {environmentId}.");
        if (!AccessEvaluator.CanRead(access, environment.Id!, environment.EnvironmentGroupId))
        {
            throw new UnauthorizedAccessException("This environment is outside your Power Platform role assignments.");
        }

        return (await BuildSummaryAsync(environment, access, refresh: true, cancellationToken), environment);
    }

    public async Task<(IReadOnlyList<AvailableVersion> Versions, IReadOnlyList<OperationError> Errors, IReadOnlyList<ScheduledUpdate> Scheduled, IReadOnlyList<LifecycleOperation> Operations, string? OperationsError)>
        GetDetailAsync(string environmentId, CancellationToken cancellationToken)
    {
        var client = session.GetClient();
        var dynamics = Dynamics(environmentId);

        var versionsTask = dynamics.Finopsversions.GetAsync(r => r.QueryParameters.ApiVersion = _apiVersion, cancellationToken);
        var errorsTask = GetErrorsAsync(environmentId, cancellationToken);
        var propertiesTask = GetPropertiesAsync(environmentId, refresh: false, cancellationToken);

        IReadOnlyList<LifecycleOperation> operations = [];
        string? operationsError = null;
        try
        {
            var response = await client.Environmentmanagement.Environments[environmentId].Operations
                .GetAsync(r => { r.QueryParameters.ApiVersion = _apiVersion; r.QueryParameters.Limit = "25"; }, cancellationToken);
            operations = (response?.Collection ?? [])
                .Select(op => new LifecycleOperation(
                    op.Name ?? "Operation",
                    op.Status?.ToString() ?? "Unknown",
                    op.StartTime,
                    op.EndTime,
                    op.RequestedBy?.DisplayName))
                .OrderByDescending(op => op.Started)
                .ToList();
        }
        catch (ApiException exception)
        {
            operationsError = $"Lifecycle operations returned HTTP {exception.ResponseStatusCode}.";
        }

        var versions = await versionsTask;
        var properties = await propertiesTask;
        return (
            (versions?.AvailableVersions ?? [])
                .Where(v => !string.IsNullOrWhiteSpace(v.Version))
                .Select(v => new AvailableVersion(v.Version!, v.ReleaseStage))
                .ToList(),
            await errorsTask,
            ReadScheduledActions(properties),
            operations,
            operationsError);
    }

    public async Task<MaintenanceSettings> UpdateMaintenanceAsync(string environmentId, MaintenanceUpdateRequest request, CancellationToken cancellationToken)
    {
        if (!Enum.TryParse<FinOpsUpdateCadence>(request.Cadence, ignoreCase: true, out var cadence))
        {
            throw new ArgumentException($"Unknown cadence '{request.Cadence}'. Use EveryUpdate, EveryOtherUpdate, or Regulated.");
        }

        var days = new List<FinOpsDayOfWeek?>();
        foreach (var day in request.Days)
        {
            if (!Enum.TryParse<FinOpsDayOfWeek>(day, ignoreCase: true, out var parsed))
            {
                throw new ArgumentException($"Unknown day '{day}'.");
            }

            days.Add(parsed);
        }

        if (days.Count == 0)
        {
            throw new ArgumentException("Choose at least one maintenance day.");
        }

        var response = await Dynamics(environmentId).Finopsadminsettings.PutAsync(
            new UpdateFinOpsAdminSettingsRequestBody
            {
                UpdatedMaintenanceWindowCadence = cadence,
                UpdatedMaintenanceWindowDaysOfWeek = days
            },
            r => r.QueryParameters.ApiVersion = _apiVersion,
            cancellationToken);

        cache.Remove(Key("settings", environmentId));
        logger.LogInformation("Updated maintenance settings for {EnvironmentId}: {Cadence} on {Days}.", environmentId, cadence, string.Join(",", request.Days));
        return ToSettings(response) ?? await GetSettingsAsync(environmentId, refresh: true, cancellationToken) ?? new MaintenanceSettings(request.Cadence, request.Days, true, null);
    }

    public async Task<string?> ApplyVersionAsync(string environmentId, string version, CancellationToken cancellationToken)
    {
        var response = await Dynamics(environmentId).Finopsversions[version].Apply
            .PostAsync(r => r.QueryParameters.ApiVersion = _apiVersion, cancellationToken);
        cache.Remove(Key("properties", environmentId));
        logger.LogInformation("Requested Finance and Operations version {Version} for {EnvironmentId}. Operation {OperationId}.", version, environmentId, response?.OperationId);
        return response?.OperationId;
    }

    private async Task<IReadOnlyList<EnvironmentResponse>> GetFinOpsEnvironmentsAsync(bool refresh, CancellationToken cancellationToken)
    {
        var key = Key("environments", session.GetAccess().User.PrincipalObjectId);
        if (!refresh && cache.TryGetValue(key, out IReadOnlyList<EnvironmentResponse>? cached) && cached is not null)
        {
            return cached;
        }

        var response = await session.GetClient().Environmentmanagement.Environments
            .GetAsync(r => r.QueryParameters.ApiVersion = _apiVersion, cancellationToken);
        var environments = (response?.Value ?? [])
            .Where(e => e.FinOpsMetadata is not null && !string.IsNullOrWhiteSpace(e.Id))
            .ToList();
        cache.Set(key, (IReadOnlyList<EnvironmentResponse>)environments, _ttl);
        return environments;
    }

    private async Task<FinOpsEnvironment> BuildSummaryAsync(EnvironmentResponse environment, AccessSnapshot access, bool refresh, CancellationToken cancellationToken)
    {
        var id = environment.Id!;
        var linkType = environment.FinOpsMetadata?.Type ?? "Unknown";
        var enabled = string.Equals(environment.State, "Enabled", StringComparison.OrdinalIgnoreCase);

        JsonElement? properties = null;
        MaintenanceSettings? settings = null;
        IReadOnlyList<OperationError> errors = [];
        var signals = new List<HealthSignal>();
        if (enabled)
        {
            var propertiesTask = SafeAsync(() => GetPropertiesAsync(id, refresh, cancellationToken), signals, "F&O properties");
            var settingsTask = SafeAsync(() => GetSettingsAsync(id, refresh, cancellationToken), signals, "maintenance settings");
            var errorsTask = SafeAsync(() => GetErrorsAsync(id, cancellationToken), signals, "operation errors");
            properties = await propertiesTask;
            settings = await settingsTask;
            errors = await errorsTask ?? [];
        }

        var appVersion = ReadString(properties, "applicationVersion");
        var platformVersion = ReadString(properties, "platformVersion");
        var deploymentType = ReadString(properties, "deploymentType");
        var scheduled = ReadScheduledActions(properties);
        var nextUpdate = scheduled.Where(s => s.ScheduledTime > DateTimeOffset.UtcNow).OrderBy(s => s.ScheduledTime).FirstOrDefault();
        var recent = errors.Where(e => e.FailedAt > DateTimeOffset.UtcNow.AddDays(-30)).ToList();

        var (health, ruleSignals) = HealthRules.Evaluate(
            environment.State ?? "Unknown",
            linkType,
            deploymentType,
            ReadInt(properties, "lastObservedAOSCount"),
            ReadInt(properties, "maxAOSCount"),
            ReadInt(properties, "lastObservedBatchAOSCount"),
            ReadInt(properties, "maxBatchAOSCount"),
            recent,
            nextUpdate,
            DateTimeOffset.UtcNow);
        signals.InsertRange(0, ruleSignals);
        if (signals.Any(s => s.Level == "bad") && health == HealthRules.Healthy)
        {
            health = HealthRules.Attention;
        }

        var target = _ado.Targets.FirstOrDefault(t => string.Equals(t.PowerPlatformEnvironmentId, id, StringComparison.OrdinalIgnoreCase));
        return new FinOpsEnvironment(
            id,
            environment.DisplayName ?? id,
            environment.Type ?? "Unknown",
            environment.State ?? "Unknown",
            environment.AzureRegion ?? environment.Geo ?? string.Empty,
            environment.Url,
            environment.FinOpsMetadata?.Url,
            linkType,
            environment.EnvironmentGroupId,
            deploymentType,
            VersionCatalog.Describe(appVersion, platformVersion),
            ReadInt(properties, "lastObservedAOSCount"),
            ReadInt(properties, "maxAOSCount"),
            ReadInt(properties, "lastObservedBatchAOSCount"),
            ReadInt(properties, "maxBatchAOSCount"),
            settings,
            nextUpdate,
            recent.Count,
            health,
            signals,
            AccessEvaluator.CanManage(access, id, environment.EnvironmentGroupId),
            target?.Key,
            target?.DisplayName);
    }

    /// <summary>
    /// finopsproperties through the SDK request builder, read as raw JSON. The service returns
    /// applicationVersion, platformVersion, and scheduledActions (not yet in the OpenAPI description)
    /// and sends maxAOSCount as a string, which the typed model's integer property can't hold.
    /// </summary>
    private Task<JsonElement?> GetPropertiesAsync(string environmentId, bool refresh, CancellationToken cancellationToken) =>
        CachedAsync(Key("properties", environmentId), refresh, async () =>
        {
            var request = Dynamics(environmentId).Finopsproperties
                .ToGetRequestInformation(r => r.QueryParameters.ApiVersion = _apiVersion);
            await using var stream = await session.GetAdapter().SendPrimitiveAsync<Stream>(request, cancellationToken: cancellationToken)
                ?? throw new InvalidOperationException("Empty finopsproperties response.");
            using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
            return (JsonElement?)document.RootElement.Clone();
        });

    private Task<MaintenanceSettings?> GetSettingsAsync(string environmentId, bool refresh, CancellationToken cancellationToken) =>
        CachedAsync(Key("settings", environmentId), refresh, async () =>
        {
            var response = await Dynamics(environmentId).Finopsadminsettings
                .GetAsync(r => r.QueryParameters.ApiVersion = _apiVersion, cancellationToken);
            return ToSettings(response);
        });

    private async Task<IReadOnlyList<OperationError>> GetErrorsAsync(string environmentId, CancellationToken cancellationToken)
    {
        var response = await Dynamics(environmentId).Operationerrors
            .GetAsync(r => r.QueryParameters.ApiVersion = _apiVersion, cancellationToken);
        return (response?.Errors ?? [])
            .Select(e => new OperationError(
                e.OperationType ?? "Unknown",
                e.FailedActionName,
                e.ErrorCode,
                e.ErrorMessage,
                e.FailedAt,
                e.CorrelationId))
            .OrderByDescending(e => e.FailedAt)
            .ToList();
    }

    internal static MaintenanceSettings? ToSettings(FinOpsAdminSettingsResponse? response)
    {
        if (response is null)
        {
            return null;
        }

        var days = (response.MaintenanceWindowDaysOfWeek ?? []).Where(d => d is not null).Select(d => d!.Value.ToString()).ToList();
        var cadence = response.MaintenanceWindowCadence?.ToString();
        var message = response.AdditionalData.TryGetValue("message", out var m) ? m?.ToString() : null;
        return new MaintenanceSettings(cadence, days, cadence is not null || days.Count > 0, message);
    }

    internal static IReadOnlyList<ScheduledUpdate> ReadScheduledActions(JsonElement? properties)
    {
        if (properties is not { } root || !root.TryGetProperty("scheduledActions", out var actions) || actions.ValueKind != JsonValueKind.Array)
        {
            return [];
        }

        return actions.EnumerateArray().Select(action =>
        {
            var info = action.TryGetProperty("actionInformation", out var i) ? i : default;
            return new ScheduledUpdate(
                ReadString(action, "type") ?? "Update",
                info.ValueKind == JsonValueKind.Object ? ReadString(info, "subType") : null,
                ReadString(action, "scheduledTime") is { } time && DateTimeOffset.TryParse(time, out var parsed) ? parsed : null,
                ReadString(action, "window"),
                VersionCatalog.FromPackageId(info.ValueKind == JsonValueKind.Object ? ReadString(info, "applicationPackageId") : null),
                VersionCatalog.FromPackageId(info.ValueKind == JsonValueKind.Object ? ReadString(info, "platformPackageId") : null));
        }).ToList();
    }

    internal static string? ReadString(JsonElement? element, string name) =>
        element is { ValueKind: JsonValueKind.Object } e && e.TryGetProperty(name, out var value)
            ? value.ValueKind switch { JsonValueKind.String => value.GetString(), JsonValueKind.Null => null, _ => value.ToString() }
            : null;

    internal static int? ReadInt(JsonElement? element, string name) =>
        int.TryParse(ReadString(element, name), out var value) ? value : null;

    private async Task<T?> SafeAsync<T>(Func<Task<T>> action, List<HealthSignal> signals, string what)
    {
        try
        {
            return await action();
        }
        catch (ApiException exception)
        {
            signals.Add(new("bad", $"Couldn't read {what} (HTTP {exception.ResponseStatusCode})."));
            return default;
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException)
        {
            signals.Add(new("bad", $"Couldn't read {what}: {exception.Message}"));
            return default;
        }
    }

    private async Task<T> CachedAsync<T>(string key, bool refresh, Func<Task<T>> factory)
    {
        if (!refresh && cache.TryGetValue(key, out T? cached) && cached is not null)
        {
            return cached;
        }

        var value = await factory();
        cache.Set(key, value, _ttl);
        return value;
    }

    private Microsoft.PowerPlatform.Management.Dynamics.Environments.Item.WithEnvironmentItemRequestBuilder Dynamics(string environmentId) =>
        session.GetClient().Dynamics.Environments[Guid.Parse(environmentId)];

    private static string Key(string kind, string id) => $"fleet:{kind}:{id}";

    private static int SortKey(FinOpsEnvironment environment) => environment.DeploymentType switch
    {
        "UnifiedProduction" or "LCSProduction" => 0,
        "UnifiedSandbox" or "LCSSandbox" => 1,
        "UnifiedDeveloper" => 2,
        _ => 3
    };
}
