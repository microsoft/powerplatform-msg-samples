using System.Collections.Concurrent;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Azure.Core;
using Azure.Identity;
using FnoAlmDashboard.Contracts;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Options;
using Microsoft.Kiota.Abstractions;
using Microsoft.Kiota.Authentication.Azure;
using Microsoft.Kiota.Http.HttpClientLibrary;
using Microsoft.PowerPlatform.Management;
using Microsoft.PowerPlatform.Management.Models;
using UserIdentity = FnoAlmDashboard.Contracts.UserIdentity;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Multi-tenant mode (preview): the tenants an operator added, one delegated sign-in per tenant through the
/// multi-tenant app registration, and a read-only view of each tenant's Finance and Operations environments.
/// Guardrails: only added tenants can be connected, every token's tid must match the tenant it was requested
/// for, nothing here changes a remote environment, and one tenant's token is never used for another.
/// </summary>
public sealed partial class TenantDirectory(
    IOptions<PowerPlatformOptions> powerPlatformOptions,
    IOptions<MultiTenantOptions> multiTenantOptions,
    IOptions<DashboardOptions> dashboardOptions,
    IHttpClientFactory httpClientFactory,
    IMemoryCache cache,
    ILogger<TenantDirectory> logger)
{
    public static readonly IReadOnlyList<string> SdkCalls =
    [
        "new DeviceCodeCredential(new() { TenantId = tenant, ClientId = multiTenantApp })",
        "client.Environmentmanagement.Environments.GetAsync()",
        "client.Dynamics.Environments[id].Finopsproperties.GetAsync()",
        "client.Dynamics.Environments[id].Finopsadminsettings.GetAsync()"
    ];

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };

    private readonly PowerPlatformOptions _pp = powerPlatformOptions.Value;
    private readonly MultiTenantOptions _mt = multiTenantOptions.Value;
    private readonly TimeSpan _ttl = TimeSpan.FromSeconds(dashboardOptions.Value.CacheSeconds);
    private readonly string _root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "FnoAlmDashboard");
    private readonly object _gate = new();
    private readonly Dictionary<string, Connection> _connections = new(StringComparer.OrdinalIgnoreCase);
    private MultiTenantSettings? _settings;

    public sealed class DisabledException() : InvalidOperationException("Multi-tenant mode is off. Turn it on in Settings.");

    private sealed class Connection
    {
        public DeviceCodeCredential? Credential;
        public ServiceClient? Client;
        public IRequestAdapter? Adapter;
        public string State = "notConnected";
        public string? Error;
        public DeviceCodePrompt? Prompt;
        public UserIdentity? User;
        public List<InitStep> Checks = [];
        public CancellationTokenSource? Cancellation;
        public bool RestoreAttempted;
    }

    public bool Configured => Guid.TryParse(_mt.ClientId, out _);

    public bool Enabled => Configured && LoadSettings().Enabled;

    public async Task<MultiTenantView> GetViewAsync(bool canToggle, CancellationToken cancellationToken)
    {
        var settings = LoadSettings();
        if (settings.Enabled && Configured)
        {
            await RestoreAllAsync(settings);
        }

        return new MultiTenantView(settings.Enabled && Configured, Configured, Configured ? _mt.ClientId : null, _pp.TenantId, canToggle,
            settings.Tenants.Select(Status).ToList());
    }

    public void SetEnabled(bool enabled)
    {
        if (!Configured)
        {
            throw new InvalidOperationException("MultiTenant:ClientId isn't configured in appsettings.json.");
        }

        lock (_gate)
        {
            _settings = LoadSettings() with { Enabled = enabled };
            SaveSettings();
        }

        if (!enabled)
        {
            DisconnectAll();
        }

        logger.LogInformation("Multi-tenant mode turned {State}.", enabled ? "on" : "off");
    }

    public async Task<TenantStatus> AddAsync(string? input, CancellationToken cancellationToken)
    {
        RequireEnabled();
        var value = (input ?? string.Empty).Trim().ToLowerInvariant();
        var isGuid = Guid.TryParse(value, out _);
        if (!isGuid && !DomainPattern().IsMatch(value))
        {
            throw new ArgumentException("Enter a tenant ID or a domain such as contoso.onmicrosoft.com.");
        }

        // Resolve the tenant ID from public OpenID metadata. No sign-in is needed for this step.
        var http = httpClientFactory.CreateClient("login");
        using var response = await http.GetAsync(
            $"https://login.microsoftonline.com/{Uri.EscapeDataString(value)}/v2.0/.well-known/openid-configuration", cancellationToken);
        if (!response.IsSuccessStatusCode)
        {
            throw new KeyNotFoundException($"No Microsoft Entra tenant was found for '{value}'.");
        }

        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(cancellationToken));
        var issuer = document.RootElement.TryGetProperty("issuer", out var i) ? i.GetString() : null;
        var segment = issuer is null ? null : new Uri(issuer).Segments.ElementAtOrDefault(1)?.Trim('/');
        if (!Guid.TryParse(segment, out var tenantGuid))
        {
            throw new KeyNotFoundException($"Couldn't read the tenant ID for '{value}'.");
        }

        var tenantId = tenantGuid.ToString();
        var entry = new TenantEntry(tenantId, isGuid ? tenantId : value, isGuid ? tenantId[..8] : value.Split('.')[0], DateTimeOffset.UtcNow);
        lock (_gate)
        {
            var settings = LoadSettings();
            if (settings.Tenants.Any(t => Same(t.TenantId, tenantId)))
            {
                throw new InvalidOperationException($"{entry.Domain} is already in the list.");
            }

            _settings = settings with { Tenants = [.. settings.Tenants, entry] };
            SaveSettings();
            _connections.Remove(tenantId);
        }

        logger.LogInformation("Added tenant {Domain} ({TenantId}).", entry.Domain, tenantId);
        return Status(entry);
    }

    public void Remove(string tenantId)
    {
        RequireEnabled();
        var entry = Find(tenantId);
        Disconnect(entry.TenantId);
        lock (_gate)
        {
            var settings = LoadSettings();
            _settings = settings with { Tenants = settings.Tenants.Where(t => !Same(t.TenantId, entry.TenantId)).ToList() };
            SaveSettings();
            _connections.Remove(entry.TenantId);
        }

        logger.LogInformation("Removed tenant {Domain}.", entry.Domain);
    }

    public TenantStatus GetStatus(string tenantId)
    {
        RequireEnabled();
        return Status(Find(tenantId));
    }

    public async Task<DeviceCodePrompt> BeginConnectAsync(string tenantId, CancellationToken cancellationToken)
    {
        RequireEnabled();
        var entry = Find(tenantId);
        var promptSource = new TaskCompletionSource<DeviceCodePrompt>(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken token;
        lock (_gate)
        {
            var connection = Conn(entry);
            if (connection.State == "connected")
            {
                throw new InvalidOperationException($"Already connected to {entry.Domain}.");
            }

            if (connection.State == "waitingForUser" && connection.Prompt is not null)
            {
                return connection.Prompt;
            }

            connection.Cancellation?.Cancel();
            connection.Cancellation = new CancellationTokenSource();
            connection.RestoreAttempted = true;
            connection.State = "starting";
            connection.Error = null;
            connection.Prompt = null;
            connection.Checks = NewChecks(entry);
            token = connection.Cancellation.Token;
        }

        var credential = CreateCredential(entry.TenantId, null, (code, _) =>
        {
            var prompt = new DeviceCodePrompt(code.UserCode, code.VerificationUri.ToString(), code.Message, code.ExpiresOn);
            lock (_gate)
            {
                var connection = Conn(entry);
                connection.Prompt = prompt;
                connection.State = "waitingForUser";
            }

            promptSource.TrySetResult(prompt);
            return Task.CompletedTask;
        });

        _ = Task.Run(async () =>
        {
            try
            {
                var record = await credential.AuthenticateAsync(new TokenRequestContext([_pp.Scope]), token);
                await CompleteAsync(entry, credential, token);
                Directory.CreateDirectory(Path.GetDirectoryName(RecordPath(entry.TenantId))!);
                await using var stream = File.Create(RecordPath(entry.TenantId));
                await record.SerializeAsync(stream, token);
            }
            catch (Exception exception) when (!token.IsCancellationRequested)
            {
                logger.LogWarning(exception, "Connecting to {Domain} failed.", entry.Domain);
                promptSource.TrySetException(exception);
                Fail(entry, exception is AuthenticationFailedException ? FriendlyAuthError(exception) : exception.Message);
            }
        }, CancellationToken.None);

        return await promptSource.Task.WaitAsync(TimeSpan.FromSeconds(30), cancellationToken);
    }

    public void Disconnect(string tenantId)
    {
        lock (_gate)
        {
            if (_connections.TryGetValue(tenantId, out var connection))
            {
                connection.Cancellation?.Cancel();
                _connections.Remove(tenantId);
            }
        }

        cache.Remove(EnvironmentsKey(tenantId));
        DeleteRecord(tenantId);
    }

    public void DisconnectAll()
    {
        List<string> ids;
        lock (_gate)
        {
            ids = [.. LoadSettings().Tenants.Select(t => t.TenantId), .. _connections.Keys];
        }

        foreach (var id in ids.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            Disconnect(id);
        }
    }

    public async Task<TenantFleet> GetFleetAsync(string tenantId, bool refresh, CancellationToken cancellationToken)
    {
        var (entry, client, adapter, _) = Connected(tenantId);
        var key = EnvironmentsKey(entry.TenantId);
        if (refresh || !cache.TryGetValue(key, out IReadOnlyList<EnvironmentResponse>? environments) || environments is null)
        {
            environments = await ListEnvironmentsAsync(client, cancellationToken);
            cache.Set(key, environments, _ttl);
        }

        var finOps = environments.Where(e => e.FinOpsMetadata is not null && Guid.TryParse(e.Id, out _)).ToList();
        var results = new ConcurrentBag<FinOpsEnvironment>();
        await Parallel.ForEachAsync(finOps, new ParallelOptions { MaxDegreeOfParallelism = 6, CancellationToken = cancellationToken },
            async (environment, token) => results.Add(await SummarizeAsync(client, adapter, entry, environment, token)));

        return new TenantFleet(
            entry.TenantId,
            entry.DisplayName,
            results.OrderBy(e => e.DeploymentType switch { "UnifiedProduction" or "LCSProduction" => 0, "UnifiedSandbox" or "LCSSandbox" => 1, "UnifiedDeveloper" => 2, _ => 3 })
                .ThenBy(e => e.DisplayName, StringComparer.OrdinalIgnoreCase)
                .ToList(),
            environments.Count - finOps.Count,
            DateTimeOffset.UtcNow,
            SdkCalls);
    }

    /// <summary>One finance and operations environment in a connected tenant, read with that tenant's token.</summary>
    public async Task<(TenantEntry Tenant, FinOpsEnvironment Environment)> GetEnvironmentAsync(string tenantId, string environmentId, CancellationToken cancellationToken)
    {
        var (entry, client, adapter, _) = Connected(tenantId);
        var environment = await FindEnvironmentAsync(entry, client, environmentId, cancellationToken);
        return (entry, (await SummarizeWithScheduleAsync(client, adapter, entry, environment, cancellationToken)).Summary);
    }

    /// <summary>
    /// The details panel for a remote environment: the same read calls as the home tenant, made with the remote
    /// tenant's token, plus its Dataverse package history. Nothing here writes to the remote tenant.
    /// </summary>
    public async Task<EnvironmentDetail> GetEnvironmentDetailAsync(string tenantId, string environmentId, DataverseService dataverse, CancellationToken cancellationToken)
    {
        var (entry, client, adapter, credential) = Connected(tenantId);
        var environment = await FindEnvironmentAsync(entry, client, environmentId, cancellationToken);
        var id = environment.Id!;
        var dynamics = client.Dynamics.Environments[Guid.Parse(id)];

        var summaryTask = SummarizeWithScheduleAsync(client, adapter, entry, environment, cancellationToken);
        var versionsTask = TryAsync(() => dynamics.Finopsversions.GetAsync(r => r.QueryParameters.ApiVersion = _pp.ApiVersion, cancellationToken), "available versions");
        var errorsTask = TryAsync(() => dynamics.Operationerrors.GetAsync(r => r.QueryParameters.ApiVersion = _pp.ApiVersion, cancellationToken), "operation errors");
        var operationsTask = TryAsync(() => client.Environmentmanagement.Environments[id].Operations
            .GetAsync(r => { r.QueryParameters.ApiVersion = _pp.ApiVersion; r.QueryParameters.Limit = "25"; }, cancellationToken), "lifecycle operations");

        IReadOnlyList<PackageRecord> packages = [];
        string? packagesError = null;
        if (!string.IsNullOrWhiteSpace(environment.Url))
        {
            try
            {
                packages = await dataverse.GetPackagesAsync(environment.Url, (scope, token) => TenantTokenAsync(entry, credential, scope, token), cancellationToken);
            }
            catch (AuthenticationFailedException)
            {
                packagesError = $"Dataverse access in {entry.Domain} needs the app's updated permissions. Open the admin consent link on the Tenants tab again, then reopen this panel.";
            }
            catch (HttpRequestException exception)
            {
                packagesError = exception.Message;
            }
        }

        var (summary, scheduled) = await summaryTask;
        var (versions, versionsError) = await versionsTask;
        var (errors, errorsError) = await errorsTask;
        var (operations, operationsError) = await operationsTask;
        var readErrors = new[] { versionsError, errorsError }.OfType<HealthSignal>().ToList();
        if (readErrors.Count > 0)
        {
            summary = summary with { Signals = [.. summary.Signals, .. readErrors] };
        }

        var errorList = (errors?.Errors ?? [])
            .Select(e => new OperationError(e.OperationType ?? "Unknown", e.FailedActionName, e.ErrorCode, e.ErrorMessage, e.FailedAt, e.CorrelationId))
            .OrderByDescending(e => e.FailedAt)
            .ToList();
        return new EnvironmentDetail(
            summary with { RecentErrorCount = errorList.Count(e => e.FailedAt > DateTimeOffset.UtcNow.AddDays(-30)) },
            (versions?.AvailableVersions ?? []).Where(v => !string.IsNullOrWhiteSpace(v.Version)).Select(v => new AvailableVersion(v.Version!, v.ReleaseStage)).ToList(),
            errorList,
            scheduled,
            (operations?.Collection ?? [])
                .Select(op => new LifecycleOperation(op.Name ?? "Operation", op.Status?.ToString() ?? "Unknown", op.StartTime, op.EndTime, op.RequestedBy?.DisplayName))
                .OrderByDescending(op => op.Started)
                .ToList(),
            operationsError?.Text,
            packages,
            packagesError,
            [],
            null);
    }

    /// <summary>Back to the home tenant only: disconnects and forgets every added tenant, and optionally turns the mode off.</summary>
    public int Reset(bool turnOff)
    {
        DisconnectAll();
        int removed;
        lock (_gate)
        {
            var settings = LoadSettings();
            removed = settings.Tenants.Count;
            _settings = settings with { Enabled = !turnOff && settings.Enabled, Tenants = [] };
            SaveSettings();
            _connections.Clear();
        }

        logger.LogInformation("Reset multi-tenant mode: removed {Count} tenant(s), mode {State}.", removed, turnOff ? "off" : "unchanged");
        return removed;
    }

    private (TenantEntry Entry, ServiceClient Client, IRequestAdapter Adapter, TokenCredential Credential) Connected(string tenantId)
    {
        RequireEnabled();
        var entry = Find(tenantId);
        lock (_gate)
        {
            var connection = Conn(entry);
            if (connection.State != "connected" || connection.Client is null || connection.Adapter is null || connection.Credential is null)
            {
                throw new InvalidOperationException($"Connect to {entry.Domain} first.");
            }

            return (entry, connection.Client, connection.Adapter, connection.Credential);
        }
    }

    private async Task<EnvironmentResponse> FindEnvironmentAsync(TenantEntry entry, ServiceClient client, string environmentId, CancellationToken cancellationToken)
    {
        var key = EnvironmentsKey(entry.TenantId);
        if (!cache.TryGetValue(key, out IReadOnlyList<EnvironmentResponse>? environments) || environments is null)
        {
            environments = await ListEnvironmentsAsync(client, cancellationToken);
            cache.Set(key, environments, _ttl);
        }

        return environments.FirstOrDefault(e => Same(e.Id, environmentId) && e.FinOpsMetadata is not null && Guid.TryParse(e.Id, out _))
               ?? throw new KeyNotFoundException($"No finance and operations environment {environmentId} in {entry.Domain}.");
    }

    private static async Task<string> TenantTokenAsync(TenantEntry entry, TokenCredential credential, string scope, CancellationToken cancellationToken)
    {
        var token = await credential.GetTokenAsync(new TokenRequestContext([scope]), cancellationToken);
        if (!Same(ReadClaim(token.Token, "tid"), entry.TenantId))
        {
            throw new InvalidOperationException($"A token for {scope} came from a different tenant than {entry.Domain}.");
        }

        return token.Token;
    }

    // ---------------------------------------------------------------- sign-in

    private async Task CompleteAsync(TenantEntry entry, DeviceCodeCredential credential, CancellationToken cancellationToken)
    {
        SetState(entry, "verifying");
        var token = await credential.GetTokenAsync(new TokenRequestContext([_pp.Scope]), cancellationToken);
        var user = DashboardSession.ReadIdentity(token.Token);
        var scopes = (ReadClaim(token.Token, "scp") ?? string.Empty).Split(' ', StringSplitOptions.RemoveEmptyEntries);
        UpdateCheck(entry, "consent", "passed", $"Signed in as {user.UserName} with {scopes.Length} read-only Power Platform API permission(s).");

        // Never trust a token for a tenant other than the one it was requested for.
        if (!Same(user.TenantId, entry.TenantId))
        {
            UpdateCheck(entry, "tid", "failed", $"The token was issued by tenant {user.TenantId}, not {entry.TenantId}.");
            throw new InvalidOperationException($"That account signed in to a different tenant. Use an account from {entry.Domain}.");
        }

        UpdateCheck(entry, "tid", "passed", $"Token tid claim matches {entry.TenantId}.");
        UpdateCheck(entry, "api", "running", "Calling Environmentmanagement.Environments.GetAsync with this tenant's token.");
        var adapter = new HttpClientRequestAdapter(new AzureIdentityAuthenticationProvider(credential, isCaeEnabled: false, scopes: [_pp.Scope]))
        {
            BaseUrl = _pp.BaseUrl.TrimEnd('/')
        };
        var client = new ServiceClient(adapter);
        var environments = await ListEnvironmentsAsync(client, cancellationToken);
        cache.Set(EnvironmentsKey(entry.TenantId), environments, _ttl);
        var finOps = environments.Count(e => e.FinOpsMetadata is not null);
        UpdateCheck(entry, "api", "passed", $"{environments.Count} environment(s) readable with your role in {entry.Domain}.");
        UpdateCheck(entry, "finops", finOps > 0 ? "passed" : "continued", $"{finOps} finance and operations environment(s) found.");

        cancellationToken.ThrowIfCancellationRequested();
        lock (_gate)
        {
            var connection = Conn(entry);
            connection.Credential = credential;
            connection.Client = client;
            connection.Adapter = adapter;
            connection.User = user;
            connection.Prompt = null;
            connection.Error = null;
            connection.State = "connected";
        }

        logger.LogInformation("Connected to {Domain} as {User}: {Count} F&O environment(s).", entry.Domain, user.UserName, finOps);
    }

    private async Task RestoreAllAsync(MultiTenantSettings settings)
    {
        var pending = new List<TenantEntry>();
        lock (_gate)
        {
            foreach (var entry in settings.Tenants)
            {
                var connection = Conn(entry);
                if (connection.RestoreAttempted || connection.State != "notConnected")
                {
                    continue;
                }

                connection.RestoreAttempted = true;
                if (File.Exists(RecordPath(entry.TenantId)))
                {
                    connection.State = "restoring";
                    pending.Add(entry);
                }
            }
        }

        await Task.WhenAll(pending.Select(RestoreAsync));
    }

    private async Task RestoreAsync(TenantEntry entry)
    {
        try
        {
            AuthenticationRecord record;
            await using (var stream = File.OpenRead(RecordPath(entry.TenantId)))
            {
                record = await AuthenticationRecord.DeserializeAsync(stream);
            }

            var credential = CreateCredential(entry.TenantId, record, (_, _) =>
                Task.FromException(new InvalidOperationException("The saved sign-in for this tenant expired. Connect again.")));
            await CompleteAsync(entry, credential, CancellationToken.None);
        }
        catch (Exception exception)
        {
            logger.LogWarning(exception, "The saved sign-in for {Domain} couldn't be restored.", entry.Domain);
            DeleteRecord(entry.TenantId);
            lock (_gate)
            {
                var connection = Conn(entry);
                connection.State = "notConnected";
                connection.Checks = NewChecks(entry);
            }
        }
    }

    private DeviceCodeCredential CreateCredential(string tenantId, AuthenticationRecord? record, Func<DeviceCodeInfo, CancellationToken, Task> callback) =>
        new(new DeviceCodeCredentialOptions
        {
            TenantId = tenantId,
            ClientId = _mt.ClientId,
            AuthenticationRecord = record,
            TokenCachePersistenceOptions = new TokenCachePersistenceOptions { Name = "FnoAlmDashboard-tenants" },
            // Only Connect (AuthenticateAsync) shows a device code. Later token requests, such as Dataverse for the
            // details panel, are silent and fail with AuthenticationRequiredException instead of prompting.
            DisableAutomaticAuthentication = true,
            DeviceCodeCallback = callback
        });

    private static string FriendlyAuthError(Exception exception)
    {
        var message = exception.Message;
        if (message.Contains("AADSTS65001", StringComparison.Ordinal) || message.Contains("consent", StringComparison.OrdinalIgnoreCase))
        {
            return "This tenant hasn't consented to the dashboard app yet. Ask a tenant admin to grant consent, then connect again.";
        }

        if (message.Contains("AADSTS50020", StringComparison.Ordinal))
        {
            return "That account isn't a member or guest of this tenant. Sign in with an account from the tenant.";
        }

        var firstLine = message.Split('\n', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault() ?? message;
        return firstLine.Length > 300 ? firstLine[..300] : firstLine;
    }

    // ---------------------------------------------------------------- reading environments

    private async Task<IReadOnlyList<EnvironmentResponse>> ListEnvironmentsAsync(ServiceClient client, CancellationToken cancellationToken)
    {
        var response = await client.Environmentmanagement.Environments.GetAsync(r => r.QueryParameters.ApiVersion = _pp.ApiVersion, cancellationToken);
        return (response?.Value ?? []).Where(e => !string.IsNullOrWhiteSpace(e.Id)).ToList();
    }

    private async Task<FinOpsEnvironment> SummarizeAsync(ServiceClient client, IRequestAdapter adapter, TenantEntry entry, EnvironmentResponse environment, CancellationToken cancellationToken) =>
        (await SummarizeWithScheduleAsync(client, adapter, entry, environment, cancellationToken)).Summary;

    private async Task<(FinOpsEnvironment Summary, IReadOnlyList<ScheduledUpdate> Scheduled)> SummarizeWithScheduleAsync(
        ServiceClient client, IRequestAdapter adapter, TenantEntry entry, EnvironmentResponse environment, CancellationToken cancellationToken)
    {
        var id = environment.Id!;
        var signals = new List<HealthSignal>();
        JsonElement? properties = null;
        MaintenanceSettings? settings = null;
        if (string.Equals(environment.State, "Enabled", StringComparison.OrdinalIgnoreCase))
        {
            var dynamics = client.Dynamics.Environments[Guid.Parse(id)];
            var propertiesTask = TryAsync(async () =>
            {
                var request = dynamics.Finopsproperties.ToGetRequestInformation(r => r.QueryParameters.ApiVersion = _pp.ApiVersion);
                await using var stream = await adapter.SendPrimitiveAsync<Stream>(request, cancellationToken: cancellationToken)
                    ?? throw new InvalidOperationException("Empty finopsproperties response.");
                using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
                return (JsonElement?)document.RootElement.Clone();
            }, "F&O properties");
            var settingsTask = TryAsync(async () => FinOpsFleetService.ToSettings(
                await dynamics.Finopsadminsettings.GetAsync(r => r.QueryParameters.ApiVersion = _pp.ApiVersion, cancellationToken)), "maintenance settings");

            (properties, var propertiesError) = await propertiesTask;
            (settings, var settingsError) = await settingsTask;
            signals.AddRange(new[] { propertiesError, settingsError }.OfType<HealthSignal>());
        }

        var linkType = environment.FinOpsMetadata?.Type ?? "Unknown";
        var deploymentType = FinOpsFleetService.ReadString(properties, "deploymentType");
        var scheduled = FinOpsFleetService.ReadScheduledActions(properties);
        var nextUpdate = scheduled.Where(s => s.ScheduledTime > DateTimeOffset.UtcNow).OrderBy(s => s.ScheduledTime).FirstOrDefault();
        var (health, ruleSignals) = HealthRules.Evaluate(
            environment.State ?? "Unknown",
            linkType,
            deploymentType,
            FinOpsFleetService.ReadInt(properties, "lastObservedAOSCount"),
            FinOpsFleetService.ReadInt(properties, "maxAOSCount"),
            FinOpsFleetService.ReadInt(properties, "lastObservedBatchAOSCount"),
            FinOpsFleetService.ReadInt(properties, "maxBatchAOSCount"),
            [],
            nextUpdate,
            DateTimeOffset.UtcNow);
        signals.InsertRange(0, ruleSignals);
        signals.Add(new("info", $"Read-only view from {entry.Domain}."));
        if (signals.Any(s => s.Level == "bad") && health == HealthRules.Healthy)
        {
            health = HealthRules.Attention;
        }

        return (new FinOpsEnvironment(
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
            VersionCatalog.Describe(FinOpsFleetService.ReadString(properties, "applicationVersion"), FinOpsFleetService.ReadString(properties, "platformVersion")),
            FinOpsFleetService.ReadInt(properties, "lastObservedAOSCount"),
            FinOpsFleetService.ReadInt(properties, "maxAOSCount"),
            FinOpsFleetService.ReadInt(properties, "lastObservedBatchAOSCount"),
            FinOpsFleetService.ReadInt(properties, "maxBatchAOSCount"),
            settings,
            nextUpdate,
            0,
            health,
            signals,
            CanManage: false,
            ReleaseTargetKey: null,
            ReleaseTargetName: null), scheduled);
    }

    private static async Task<(T? Value, HealthSignal? Error)> TryAsync<T>(Func<Task<T>> action, string what)
    {
        try
        {
            return (await action(), null);
        }
        catch (ApiException exception)
        {
            return (default, new HealthSignal("bad", $"Couldn't read {what} (HTTP {exception.ResponseStatusCode})."));
        }
        catch (Exception exception) when (exception is HttpRequestException or TaskCanceledException or AuthenticationFailedException)
        {
            return (default, new HealthSignal("bad", $"Couldn't read {what}: {exception.Message}"));
        }
    }

    // ---------------------------------------------------------------- state

    private TenantStatus Status(TenantEntry entry)
    {
        lock (_gate)
        {
            var connection = Conn(entry);
            var roles = (connection.User?.DirectoryRoleIds ?? [])
                .Select(id => AccessEvaluator.AdminDirectoryRoles.TryGetValue(id, out var name) ? name : null)
                .OfType<string>()
                .ToList();
            return new TenantStatus(
                entry.TenantId,
                entry.Domain,
                entry.DisplayName,
                Same(entry.TenantId, _pp.TenantId),
                connection.State,
                connection.Error,
                connection.State == "waitingForUser" ? connection.Prompt : null,
                connection.User?.UserName,
                connection.User?.DisplayName,
                roles,
                connection.Checks.ToList(),
                $"https://login.microsoftonline.com/{entry.TenantId}/adminconsent?client_id={_mt.ClientId}&redirect_uri={Uri.EscapeDataString(_mt.ConsentRedirectUri)}&state={entry.TenantId}");
        }
    }

    private Connection Conn(TenantEntry entry)
    {
        if (!_connections.TryGetValue(entry.TenantId, out var connection))
        {
            connection = new Connection { Checks = NewChecks(entry) };
            _connections[entry.TenantId] = connection;
        }

        return connection;
    }

    private static List<InitStep> NewChecks(TenantEntry entry) =>
    [
        new("tenant", "Tenant found", "passed", $"{entry.Domain} resolves to {entry.TenantId}."),
        new("consent", "Signed in with consent", "pending", "Sign in with an account from this tenant. A tenant admin approves the app once."),
        new("tid", "Token issued by this tenant", "pending", "The token's tid claim must match the tenant ID."),
        new("api", "Power Platform API", "pending", "Lists environments with your role in this tenant."),
        new("finops", "Finance and operations environments", "pending", "Read-only: versions and maintenance settings.")
    ];

    private void SetState(TenantEntry entry, string state)
    {
        lock (_gate)
        {
            Conn(entry).State = state;
        }
    }

    private void UpdateCheck(TenantEntry entry, string id, string status, string detail)
    {
        lock (_gate)
        {
            var connection = Conn(entry);
            connection.Checks = connection.Checks.Select(c => c.Id == id ? c with { Status = status, Detail = detail } : c).ToList();
        }
    }

    private void Fail(TenantEntry entry, string message)
    {
        DeleteRecord(entry.TenantId);
        lock (_gate)
        {
            var connection = Conn(entry);
            connection.State = "failed";
            connection.Error = message;
            connection.Prompt = null;
            connection.Credential = null;
            connection.Client = null;
            connection.Adapter = null;
            connection.User = null;
            if (connection.Checks.FirstOrDefault(c => c.Id == "consent") is { Status: "pending" })
            {
                connection.Checks = connection.Checks.Select(c => c.Id == "consent" ? c with { Status = "failed", Detail = message } : c).ToList();
            }
        }
    }

    private TenantEntry Find(string tenantId) =>
        LoadSettings().Tenants.FirstOrDefault(t => Same(t.TenantId, tenantId))
        ?? throw new KeyNotFoundException("That tenant isn't in your list. Add it first.");

    private void RequireEnabled()
    {
        if (!Enabled)
        {
            throw new DisabledException();
        }
    }

    private MultiTenantSettings LoadSettings()
    {
        lock (_gate)
        {
            if (_settings is not null)
            {
                return _settings;
            }

            try
            {
                if (File.Exists(SettingsPath))
                {
                    _settings = JsonSerializer.Deserialize<MultiTenantSettings>(File.ReadAllText(SettingsPath), Json);
                }
            }
            catch (Exception exception) when (exception is JsonException or IOException)
            {
                logger.LogWarning(exception, "Couldn't read {Path}. Multi-tenant mode starts off.", SettingsPath);
            }

            _settings ??= new MultiTenantSettings(false, []);
            return _settings;
        }
    }

    private void SaveSettings()
    {
        Directory.CreateDirectory(_root);
        File.WriteAllText(SettingsPath, JsonSerializer.Serialize(_settings, Json));
    }

    private string SettingsPath => Path.Combine(_root, "multitenant.json");

    private string RecordPath(string tenantId) => Path.Combine(_root, "tenants", $"{tenantId}.json");

    private void DeleteRecord(string tenantId)
    {
        try
        {
            if (File.Exists(RecordPath(tenantId)))
            {
                File.Delete(RecordPath(tenantId));
            }
        }
        catch (IOException exception)
        {
            logger.LogWarning(exception, "Couldn't delete the saved sign-in for {TenantId}.", tenantId);
        }
    }

    private static string EnvironmentsKey(string tenantId) => $"tenant:environments:{tenantId.ToLowerInvariant()}";

    private static bool Same(string? left, string? right) => string.Equals(left, right, StringComparison.OrdinalIgnoreCase);

    private static string? ReadClaim(string jwt, string name)
    {
        var parts = jwt.Split('.');
        if (parts.Length < 2)
        {
            return null;
        }

        var payload = parts[1].Replace('-', '+').Replace('_', '/');
        payload = payload.PadRight(payload.Length + (4 - payload.Length % 4) % 4, '=');
        using var document = JsonDocument.Parse(Encoding.UTF8.GetString(Convert.FromBase64String(payload)));
        return document.RootElement.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    }

    [GeneratedRegex(@"^(?=.{4,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")]
    private static partial Regex DomainPattern();
}
