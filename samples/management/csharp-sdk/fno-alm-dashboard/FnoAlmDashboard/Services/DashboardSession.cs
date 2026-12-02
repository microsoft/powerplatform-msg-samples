using System.Text;
using System.Text.Json;
using Azure.Core;
using Azure.Identity;
using FnoAlmDashboard.Contracts;
using Microsoft.Extensions.Options;
using Microsoft.Kiota.Abstractions;
using Microsoft.Kiota.Authentication.Azure;
using Microsoft.Kiota.Http.HttpClientLibrary;
using Microsoft.PowerPlatform.Management;

namespace FnoAlmDashboard.Services;

/// <summary>
/// One signed-in user for this local demo app: device-code sign-in, the Power Platform Management SDK
/// client, the user's Power Platform RBAC snapshot, and delegated tokens for Azure DevOps and Dataverse.
/// </summary>
public sealed class DashboardSession(
    IOptions<PowerPlatformOptions> powerPlatformOptions,
    IOptions<DashboardOptions> dashboardOptions,
    ILogger<DashboardSession> logger)
{
    private readonly PowerPlatformOptions _options = powerPlatformOptions.Value;
    private readonly DashboardOptions _dashboard = dashboardOptions.Value;
    private readonly object _gate = new();
    private readonly SemaphoreSlim _restoreGate = new(1, 1);
    private readonly string _recordPath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "FnoAlmDashboard", "authentication-record.json");

    private DeviceCodeCredential? _credential;
    private ServiceClient? _client;
    private IRequestAdapter? _adapter;
    private AccessSnapshot? _access;
    private DeviceCodePrompt? _prompt;
    private CancellationTokenSource? _signInCancellation;
    private string _state = "signedOut";
    private string? _error;
    private bool _restoreAttempted;
    private IReadOnlyList<InitStep> _steps = [];

    public event Action? SignedIn;

    public bool IsSignedIn { get { lock (_gate) { return _client is not null && _access is not null; } } }

    public AccessSnapshot? Access { get { lock (_gate) { return _access; } } }

    public SessionStatus GetStatus()
    {
        lock (_gate)
        {
            var user = _access?.User;
            return new SessionStatus(_client is not null && _access is not null, _state, _error, user?.DisplayName, user?.UserName, user?.TenantId);
        }
    }

    public SignInProgress GetProgress()
    {
        lock (_gate)
        {
            return new SignInProgress(GetStatus(), _prompt, _steps);
        }
    }

    public ServiceClient GetClient()
    {
        lock (_gate)
        {
            return _client ?? throw new UnauthorizedAccessException("Sign in first.");
        }
    }

    /// <summary>The Kiota request adapter behind the SDK client, for reading a response payload as raw JSON.</summary>
    public IRequestAdapter GetAdapter()
    {
        lock (_gate)
        {
            return _adapter ?? throw new UnauthorizedAccessException("Sign in first.");
        }
    }

    public AccessSnapshot GetAccess()
    {
        lock (_gate)
        {
            return _access ?? throw new UnauthorizedAccessException("Sign in first.");
        }
    }

    public async Task<string> GetTokenAsync(string scope, CancellationToken cancellationToken)
    {
        DeviceCodeCredential credential;
        lock (_gate)
        {
            credential = _credential ?? throw new UnauthorizedAccessException("Sign in first.");
        }

        var token = await credential.GetTokenAsync(new TokenRequestContext([scope]), cancellationToken);
        return token.Token;
    }

    public AccessSnapshot SetHonorEntraAdminRoles(bool honor)
    {
        lock (_gate)
        {
            _dashboard.HonorEntraAdminRoles = honor;
            _access = _access is null ? null : AccessEvaluator.WithEntraAdminRoles(_access, honor);
            return _access ?? throw new UnauthorizedAccessException("Sign in first.");
        }
    }

    public async Task TryRestoreAsync(CancellationToken cancellationToken)
    {
        if (IsSignedIn)
        {
            return;
        }

        await _restoreGate.WaitAsync(cancellationToken);
        try
        {
            lock (_gate)
            {
                if (_restoreAttempted || _client is not null)
                {
                    return;
                }

                _restoreAttempted = true;
            }

            if (!File.Exists(_recordPath))
            {
                return;
            }

            SetState("restoring");
            AuthenticationRecord record;
            await using (var stream = File.OpenRead(_recordPath))
            {
                record = await AuthenticationRecord.DeserializeAsync(stream, cancellationToken);
            }

            var credential = CreateCredential(record, (_, _) =>
                Task.FromException(new InvalidOperationException("The cached session expired. Sign in again.")));
            await CompleteAsync(credential, cancellationToken);
        }
        catch (Exception exception)
        {
            logger.LogWarning(exception, "The cached session could not be restored.");
            DeleteRecord();
            lock (_gate)
            {
                _client = null;
                _access = null;
                _credential = null;
                _state = "signedOut";
            }
        }
        finally
        {
            _restoreGate.Release();
        }
    }

    public async Task<DeviceCodePrompt> BeginSignInAsync(CancellationToken cancellationToken)
    {
        TaskCompletionSource<DeviceCodePrompt> promptSource;
        lock (_gate)
        {
            if (_client is not null)
            {
                throw new InvalidOperationException("Already signed in.");
            }

            if (_prompt is not null && _state == "waitingForUser")
            {
                return _prompt;
            }

            _signInCancellation?.Cancel();
            _signInCancellation = new CancellationTokenSource();
            _restoreAttempted = true;
            _state = "starting";
            _error = null;
            _steps = NewSteps();
            promptSource = new TaskCompletionSource<DeviceCodePrompt>(TaskCreationOptions.RunContinuationsAsynchronously);
        }

        var credential = CreateCredential(null, (code, _) =>
        {
            var prompt = new DeviceCodePrompt(code.UserCode, code.VerificationUri.ToString(), code.Message, code.ExpiresOn);
            lock (_gate)
            {
                _prompt = prompt;
                _state = "waitingForUser";
            }

            promptSource.TrySetResult(prompt);
            return Task.CompletedTask;
        });

        var token = _signInCancellation!.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                var record = await credential.AuthenticateAsync(new TokenRequestContext([_options.Scope]), token);
                Directory.CreateDirectory(Path.GetDirectoryName(_recordPath)!);
                await using (var stream = File.Create(_recordPath))
                {
                    await record.SerializeAsync(stream, token);
                }

                await CompleteAsync(credential, token);
            }
            catch (Exception exception) when (!token.IsCancellationRequested)
            {
                logger.LogError(exception, "Sign-in failed.");
                promptSource.TrySetException(exception);
                lock (_gate)
                {
                    _state = "failed";
                    _error = exception.Message;
                    _prompt = null;
                }
            }
        }, CancellationToken.None);

        return await promptSource.Task.WaitAsync(TimeSpan.FromSeconds(30), cancellationToken);
    }

    public void SignOut()
    {
        lock (_gate)
        {
            _signInCancellation?.Cancel();
            _signInCancellation = null;
            _credential = null;
            _client = null;
            _adapter = null;
            _access = null;
            _prompt = null;
            _state = "signedOut";
            _error = null;
            _steps = [];
        }

        DeleteRecord();
    }

    private async Task CompleteAsync(DeviceCodeCredential credential, CancellationToken cancellationToken)
    {
        SetState("loadingAccess");
        var token = await credential.GetTokenAsync(new TokenRequestContext([_options.Scope]), cancellationToken);
        var user = ReadIdentity(token.Token);
        var adapter = new HttpClientRequestAdapter(new AzureIdentityAuthenticationProvider(credential, isCaeEnabled: false, scopes: [_options.Scope]))
        {
            BaseUrl = _options.BaseUrl.TrimEnd('/')
        };
        var client = new ServiceClient(adapter);
        var access = await LoadAccessAsync(client, user, cancellationToken);

        lock (_gate)
        {
            _credential = credential;
            _client = client;
            _adapter = adapter;
            _access = access;
            _prompt = null;
            _state = "signedIn";
            _error = null;
        }

        logger.LogInformation("Signed in as {User}. {Summary}", user.UserName, access.Summary);
        SignedIn?.Invoke();
    }

    private async Task<AccessSnapshot> LoadAccessAsync(ServiceClient client, UserIdentity user, CancellationToken cancellationToken)
    {
        var warnings = new List<string>();
        var definitions = new Dictionary<string, (string? Name, IReadOnlyList<string> Permissions)>(StringComparer.OrdinalIgnoreCase);
        try
        {
            var response = await client.Authorization.RoleDefinitions.GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
            foreach (var definition in response?.Value ?? [])
            {
                if (!string.IsNullOrWhiteSpace(definition.RoleDefinitionId))
                {
                    definitions[AccessEvaluator.NormalizeId(definition.RoleDefinitionId)] =
                        (definition.RoleDefinitionName, (IReadOnlyList<string>)(definition.Permissions ?? []));
                }
            }
        }
        catch (ApiException exception)
        {
            warnings.Add($"Role definitions returned HTTP {exception.ResponseStatusCode}; built-in role permissions were used.");
        }

        var assignments = new List<(string RoleDefinitionId, string? RoleName, string Scope, IReadOnlyList<string> Permissions)>();
        void AddAssignments(IEnumerable<Microsoft.PowerPlatform.Management.Models.RoleAssignmentResponse_value> source, string defaultScope)
        {
            foreach (var assignment in source)
            {
                if (!string.Equals(AccessEvaluator.NormalizeId(assignment.PrincipalObjectId), user.PrincipalObjectId, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                var id = AccessEvaluator.NormalizeId(assignment.RoleDefinitionId);
                definitions.TryGetValue(id, out var definition);
                assignments.Add((id, definition.Name, string.IsNullOrWhiteSpace(assignment.Scope) ? defaultScope : assignment.Scope!, definition.Permissions ?? []));
            }
        }

        UpdateStep("tenant", "running", "Checking tenant role assignments with Authorization.RoleAssignments.GetAsync.");
        try
        {
            var response = await client.Authorization.RoleAssignments.GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
            AddAssignments(response?.Value ?? [], $"/tenants/{user.TenantId}");
        }
        catch (ApiException exception)
        {
            warnings.Add($"Tenant role assignments returned HTTP {exception.ResponseStatusCode}.");
        }

        var snapshot = AccessEvaluator.Build(user, assignments, _dashboard.HonorEntraAdminRoles, warnings);
        if (snapshot.Assignments.Any(a => a.CanRead && a.ScopeKind == ScopeKind.Tenant))
        {
            UpdateStep("tenant", "passed", $"Tenant-scoped read found ({snapshot.Assignments.Count(a => a.ScopeKind == ScopeKind.Tenant)} assignment(s)).");
            UpdateStep("scoped", "skipped", "Tenant scope already covers every environment group and environment.");
        }
        else
        {
            UpdateStep("tenant", "continued", "No tenant-scoped read assignment. Checking environment-group and environment scopes.");
            UpdateStep("scoped", "running", "Reading role assignments at environment-group and environment scope.");
            var checkedScopes = 0;
            try
            {
                var groups = await client.Environmentmanagement.EnvironmentGroups.GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
                foreach (var group in groups?.Value ?? [])
                {
                    if (group.Id is not { } groupId)
                    {
                        continue;
                    }

                    try
                    {
                        var response = await client.Authorization.EnvironmentGroups[groupId.ToString()].RoleAssignments
                            .GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
                        AddAssignments(response?.Value ?? [], $"/tenants/{user.TenantId}/environmentGroups/{groupId}");
                        checkedScopes++;
                    }
                    catch (ApiException)
                    {
                        // Outside the caller's scope.
                    }
                }

                var environments = await client.Environmentmanagement.Environments.GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
                foreach (var environment in environments?.Value ?? [])
                {
                    if (environment.FinOpsMetadata is null || string.IsNullOrWhiteSpace(environment.Id))
                    {
                        continue;
                    }

                    try
                    {
                        var response = await client.Authorization.Environments[environment.Id].RoleAssignments
                            .GetAsync(r => r.QueryParameters.ApiVersion = _options.ApiVersion, cancellationToken);
                        AddAssignments(response?.Value ?? [], $"/tenants/{user.TenantId}/environments/{environment.Id}");
                        checkedScopes++;
                    }
                    catch (ApiException)
                    {
                        // Outside the caller's scope.
                    }
                }
            }
            catch (ApiException exception)
            {
                warnings.Add($"Scoped discovery returned HTTP {exception.ResponseStatusCode}.");
            }

            snapshot = AccessEvaluator.Build(user, assignments, _dashboard.HonorEntraAdminRoles, warnings);
            UpdateStep("scoped", snapshot.Assignments.Count > 0 ? "passed" : "continued",
                $"Checked {checkedScopes} scope(s); found {snapshot.Assignments.Count} direct assignment(s).");
        }

        UpdateStep("entra", snapshot.DirectoryRoles.Count > 0 ? "passed" : "skipped",
            snapshot.DirectoryRoles.Count > 0
                ? $"{string.Join(", ", snapshot.DirectoryRoles.Select(r => r.Name))} (honored: {(snapshot.HonorEntraAdminRoles ? "yes" : "no")})."
                : "No Microsoft Entra admin role in the token.");
        UpdateStep("finalize", snapshot.CanReadTenant || snapshot.Assignments.Any(a => a.CanRead) ? "passed" : "failed", snapshot.Summary);
        return snapshot;
    }

    private DeviceCodeCredential CreateCredential(AuthenticationRecord? record, Func<DeviceCodeInfo, CancellationToken, Task> callback) =>
        new(new DeviceCodeCredentialOptions
        {
            TenantId = _options.TenantId,
            ClientId = _options.ClientId,
            AuthenticationRecord = record,
            TokenCachePersistenceOptions = new TokenCachePersistenceOptions { Name = "FnoAlmDashboard" },
            DeviceCodeCallback = callback
        });

    private void SetState(string state)
    {
        lock (_gate)
        {
            _state = state;
            if (_steps.Count == 0)
            {
                _steps = NewSteps();
            }
        }
    }

    private static IReadOnlyList<InitStep> NewSteps() =>
    [
        new("tenant", "Tenant scope", "pending", "Waiting for sign-in."),
        new("scoped", "Environment-group and environment scopes", "pending", "Runs when tenant-wide read is not found."),
        new("entra", "Microsoft Entra admin roles", "pending", "Read from the token's wids claim."),
        new("finalize", "Effective access", "pending", "Combines every readable scope.")
    ];

    private void UpdateStep(string id, string status, string detail)
    {
        lock (_gate)
        {
            _steps = _steps.Select(step => step.Id == id ? step with { Status = status, Detail = detail } : step).ToList();
        }
    }

    private void DeleteRecord()
    {
        try
        {
            if (File.Exists(_recordPath))
            {
                File.Delete(_recordPath);
            }
        }
        catch (IOException exception)
        {
            logger.LogWarning(exception, "Could not delete the authentication record.");
        }
    }

    internal static UserIdentity ReadIdentity(string jwt)
    {
        var parts = jwt.Split('.');
        if (parts.Length < 2)
        {
            throw new InvalidOperationException("The access token was not a JWT.");
        }

        var payload = parts[1].Replace('-', '+').Replace('_', '/');
        payload = payload.PadRight(payload.Length + (4 - payload.Length % 4) % 4, '=');
        using var document = JsonDocument.Parse(Encoding.UTF8.GetString(Convert.FromBase64String(payload)));
        var root = document.RootElement;
        string? Get(string name) => root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

        var oid = Get("oid") ?? throw new InvalidOperationException("The token has no oid claim.");
        var userName = Get("preferred_username") ?? Get("upn") ?? oid;
        var roles = root.TryGetProperty("wids", out var wids) && wids.ValueKind == JsonValueKind.Array
            ? wids.EnumerateArray().Select(w => w.GetString() ?? string.Empty).Where(w => w.Length > 0).ToList()
            : [];
        return new UserIdentity(Get("name") ?? userName, userName, oid, Get("tid") ?? string.Empty, roles);
    }
}
