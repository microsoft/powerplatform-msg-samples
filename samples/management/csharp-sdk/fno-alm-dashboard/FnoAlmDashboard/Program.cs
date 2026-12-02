using System.Text.Json;
using System.Text.Json.Serialization;
using FnoAlmDashboard;
using FnoAlmDashboard.Contracts;
using FnoAlmDashboard.Services;
using Microsoft.Kiota.Abstractions;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddOptions<PowerPlatformOptions>()
    .Bind(builder.Configuration.GetSection(PowerPlatformOptions.SectionName))
    .Validate(o => !string.IsNullOrWhiteSpace(o.ClientId), "PowerPlatform:ClientId is required.")
    .Validate(o => !string.IsNullOrWhiteSpace(o.TenantId), "PowerPlatform:TenantId is required.")
    .ValidateOnStart();
builder.Services.AddOptions<AzureDevOpsOptions>().Bind(builder.Configuration.GetSection(AzureDevOpsOptions.SectionName));
builder.Services.AddOptions<DashboardOptions>().Bind(builder.Configuration.GetSection(DashboardOptions.SectionName));
builder.Services.AddOptions<MultiTenantOptions>().Bind(builder.Configuration.GetSection(MultiTenantOptions.SectionName));

builder.Services.AddMemoryCache();
builder.Services.AddHttpClient("ado", c => c.Timeout = TimeSpan.FromSeconds(60));
builder.Services.AddHttpClient("dataverse", c => c.Timeout = TimeSpan.FromSeconds(30));
builder.Services.AddHttpClient("login", c => c.Timeout = TimeSpan.FromSeconds(15));
builder.Services.AddSingleton<DashboardSession>();
builder.Services.AddSingleton<FinOpsFleetService>();
builder.Services.AddSingleton<DataverseService>();
builder.Services.AddSingleton<AzureDevOpsService>();
builder.Services.AddSingleton<TenantDirectory>();
builder.Services.AddSingleton<ReleaseTargetManager>();
builder.Services.AddProblemDetails();
builder.Services.ConfigureHttpJsonOptions(o => o.SerializerOptions.Converters.Add(new JsonStringEnumConverter(JsonNamingPolicy.CamelCase)));

var app = builder.Build();
app.UseExceptionHandler();
app.UseDefaultFiles();
app.UseStaticFiles();

// ------------------------------------------------------------------------------- session

app.MapGet("/api/session", async (DashboardSession session, CancellationToken ct) =>
{
    await session.TryRestoreAsync(ct);
    return Results.Ok(session.GetProgress());
});

app.MapPost("/api/auth/signin", async (DashboardSession session, CancellationToken ct) =>
    Results.Ok(await session.BeginSignInAsync(ct)));

app.MapGet("/api/auth/progress", (DashboardSession session) => Results.Ok(session.GetProgress()));

app.MapPost("/api/auth/signout", (DashboardSession session, TenantDirectory tenants) =>
{
    // Signing out of the home tenant also ends every connected tenant's session.
    tenants.DisconnectAll();
    session.SignOut();
    return Results.Ok(session.GetProgress());
});

app.MapGet("/api/access", (DashboardSession session) => GuardAsync(session, () => Task.FromResult(Results.Ok(session.GetAccess()))));

app.MapPost("/api/access/entra-roles", (bool honor, DashboardSession session) =>
    GuardAsync(session, () => Task.FromResult(Results.Ok(session.SetHonorEntraAdminRoles(honor)))));

// ------------------------------------------------------------------------------- fleet (Power Platform Management SDK)

app.MapGet("/api/fleet", (bool? refresh, DashboardSession session, FinOpsFleetService fleet, CancellationToken ct) =>
    GuardAsync(session, async () => Results.Ok(await fleet.GetFleetAsync(refresh == true, ct))));

app.MapGet("/api/environments/{id}", (string id, DashboardSession session, FinOpsFleetService fleet, DataverseService dataverse, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, async () =>
    {
        var (summary, environment) = await fleet.GetSummaryAsync(id, ct);
        var detailTask = fleet.GetDetailAsync(id, ct);

        IReadOnlyList<PackageRecord> packages = [];
        string? packagesError = null;
        if (!string.IsNullOrWhiteSpace(environment.Url))
        {
            try { packages = await dataverse.GetPackagesAsync(environment.Url, ct); }
            catch (Exception ex) when (ex is HttpRequestException or Azure.Identity.AuthenticationFailedException) { packagesError = ex.Message; }
        }

        IReadOnlyList<DeploymentRecord> deployments = [];
        string? deploymentsError = null;
        try { deployments = await ado.GetEnvironmentDeploymentsAsync(id, ct); }
        catch (Exception ex) when (ex is HttpRequestException or KeyNotFoundException or Azure.Identity.AuthenticationFailedException) { deploymentsError = ex.Message; }

        var detail = await detailTask;
        return Results.Ok(new EnvironmentDetail(summary, detail.Versions, detail.Errors, detail.Scheduled, detail.Operations, detail.OperationsError,
            packages, packagesError, deployments, deploymentsError));
    }));

app.MapPut("/api/environments/{id}/maintenance", (string id, MaintenanceUpdateRequest request, DashboardSession session, FinOpsFleetService fleet, CancellationToken ct) =>
    GuardAsync(session, async () =>
    {
        var (summary, _) = await fleet.GetSummaryAsync(id, ct);
        if (!summary.CanManage)
        {
            return Forbidden(session, summary);
        }

        return Results.Ok(await fleet.UpdateMaintenanceAsync(id, request, ct));
    }));

app.MapPost("/api/environments/{id}/versions/{version}/apply", (string id, string version, ApplyVersionRequest request, DashboardSession session, FinOpsFleetService fleet, CancellationToken ct) =>
    GuardAsync(session, async () =>
    {
        var (summary, _) = await fleet.GetSummaryAsync(id, ct);
        if (!summary.CanManage)
        {
            return Forbidden(session, summary);
        }

        if (!string.Equals(request.Confirm, summary.DisplayName, StringComparison.Ordinal))
        {
            return Results.Problem(statusCode: 400, title: "Confirmation required", detail: $"Type the environment name '{summary.DisplayName}' to apply {version}.");
        }

        return Results.Ok(new { operationId = await fleet.ApplyVersionAsync(id, version, ct) });
    }));

// ------------------------------------------------------------------------------- releases (Azure DevOps)

app.MapGet("/api/artifacts", (DashboardSession session, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, async () =>
    {
        var artifacts = await ado.GetArtifactsAsync(ct);
        var targets = await ado.GetTargetsAsync(ct);
        return Results.Ok(new
        {
            targets = targets.Select(t => new
            {
                t.Key, t.DisplayName, t.PowerPlatformEnvironmentId, t.Managed, t.TenantId, t.TenantDomain, t.EnvironmentName,
                t.DeployEnvironment, t.SignoffEnvironment, t.DeployStage, t.SignoffStage
            }),
            releasePipeline = ado.Options.ReleasePipeline,
            artifacts
        });
    }));

app.MapGet("/api/artifacts/{buildId:int}", (int buildId, DashboardSession session, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, async () => Results.Ok(await ado.GetArtifactDetailAsync(buildId, ct))));

app.MapPost("/api/approvals/{approvalId}", (string approvalId, ApprovalDecision decision, DashboardSession session, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, async () =>
    {
        try
        {
            return Results.Ok(await ado.DecideApprovalAsync(approvalId, decision, ct));
        }
        catch (InvalidOperationException exception)
        {
            return Results.Problem(statusCode: 403, title: "Azure DevOps declined the decision", detail: exception.Message);
        }
    }));

// ------------------------------------------------------------------------------- multi-tenant mode (preview)
// Remote tenants are read-only. Turning the mode on and changing the tenant list need manage rights in the
// home tenant; each remote tenant then enforces its own sign-in, consent, and Power Platform roles.

app.MapGet("/api/multitenant", (DashboardSession session, TenantDirectory tenants, CancellationToken ct) =>
    GuardAsync(session, async () => Results.Ok(await tenants.GetViewAsync(session.GetAccess().CanManageTenant, ct))));

app.MapPost("/api/multitenant", (MultiTenantToggle toggle, DashboardSession session, TenantDirectory tenants, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
    {
        if (!session.GetAccess().CanManageTenant)
        {
            return HomeAdminRequired();
        }

        tenants.SetEnabled(toggle.Enabled);
        return Results.Ok(await tenants.GetViewAsync(true, ct));
    })));

app.MapPost("/api/tenants", (AddTenantRequest request, DashboardSession session, TenantDirectory tenants, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
        session.GetAccess().CanManageTenant ? Results.Ok(await tenants.AddAsync(request.Tenant, ct)) : HomeAdminRequired())));

app.MapDelete("/api/tenants/{tenantId:guid}", (Guid tenantId, DashboardSession session, TenantDirectory tenants) =>
    GuardAsync(session, () => TenantCallAsync(() =>
    {
        if (!session.GetAccess().CanManageTenant)
        {
            return Task.FromResult(HomeAdminRequired());
        }

        tenants.Remove(tenantId.ToString());
        return Task.FromResult(Results.NoContent());
    })));

app.MapGet("/api/tenants/{tenantId:guid}", (Guid tenantId, DashboardSession session, TenantDirectory tenants) =>
    GuardAsync(session, () => TenantCallAsync(() => Task.FromResult(Results.Ok(tenants.GetStatus(tenantId.ToString()))))));

app.MapPost("/api/tenants/{tenantId:guid}/connect", (Guid tenantId, DashboardSession session, TenantDirectory tenants, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () => Results.Ok(await tenants.BeginConnectAsync(tenantId.ToString(), ct)))));

app.MapPost("/api/tenants/{tenantId:guid}/disconnect", (Guid tenantId, DashboardSession session, TenantDirectory tenants) =>
    GuardAsync(session, () => TenantCallAsync(() =>
    {
        tenants.Disconnect(tenantId.ToString());
        return Task.FromResult(Results.Ok(tenants.GetStatus(tenantId.ToString())));
    })));

app.MapGet("/api/tenants/{tenantId:guid}/fleet", (Guid tenantId, bool? refresh, DashboardSession session, TenantDirectory tenants, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
    {
        var fleet = await tenants.GetFleetAsync(tenantId.ToString(), refresh == true, ct);
        var targets = await TryGetTargetsAsync(ado, ct);
        return Results.Ok(fleet with { Environments = [.. fleet.Environments.Select(e => WithTarget(e, targets))] });
    })));

// The details panel for an environment in a connected tenant: read with that tenant's token. Azure DevOps
// deployments come from the home organization, because that's where the release pipeline lives.
app.MapGet("/api/tenants/{tenantId:guid}/environments/{environmentId:guid}", (Guid tenantId, Guid environmentId, DashboardSession session, TenantDirectory tenants,
        DataverseService dataverse, AzureDevOpsService ado, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
    {
        var detail = await tenants.GetEnvironmentDetailAsync(tenantId.ToString(), environmentId.ToString(), dataverse, ct);
        IReadOnlyList<DeploymentRecord> deployments = [];
        string? deploymentsError = null;
        try { deployments = await ado.GetEnvironmentDeploymentsAsync(detail.Environment.Id, ct); }
        catch (Exception ex) when (ex is HttpRequestException or KeyNotFoundException or Azure.Identity.AuthenticationFailedException) { deploymentsError = ex.Message; }

        var targets = await TryGetTargetsAsync(ado, ct);
        return Results.Ok(detail with { Environment = WithTarget(detail.Environment, targets), Deployments = deployments, DeploymentsError = deploymentsError });
    })));

// ------------------------------------------------------------------------------- cross-tenant release targets
// Adding or removing a target changes the shared release pipeline, so it needs manage rights in the home tenant.

app.MapPost("/api/release/targets", (AddReleaseTargetRequest request, DashboardSession session, ReleaseTargetManager manager, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
        session.GetAccess().CanManageTenant
            ? Results.Ok(await manager.AddAsync(request.TenantId, request.EnvironmentId, ct))
            : HomeAdminRequired())));

app.MapDelete("/api/release/targets/{key}", (string key, DashboardSession session, ReleaseTargetManager manager, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
        session.GetAccess().CanManageTenant ? Results.Ok(await manager.RemoveAsync(key, ct)) : HomeAdminRequired())));

app.MapPost("/api/demo/reset", (DemoResetRequest request, DashboardSession session, ReleaseTargetManager manager, CancellationToken ct) =>
    GuardAsync(session, () => TenantCallAsync(async () =>
        session.GetAccess().CanManageTenant ? Results.Ok(await manager.ResetAsync(request.TurnOffMultiTenant, ct)) : HomeAdminRequired())));

// Return address for the tenant admin consent link. Microsoft Entra ID adds admin_consent, tenant, and
// state on success, or error and error_description. Only a fixed set of values is passed to the page.
app.MapGet("/consent-callback", (HttpRequest request) =>
{
    var query = request.Query;
    var tenant = Guid.TryParse(query["tenant"], out var t) ? t.ToString() : Guid.TryParse(query["state"], out var s) ? s.ToString() : null;
    var granted = string.Equals(query["admin_consent"], "True", StringComparison.OrdinalIgnoreCase);
    var error = ((string?)query["error_description"] ?? (string?)query["error"] ?? "Admin consent wasn't granted.").Split('\r', '\n')[0];
    if (error.Length > 240) error = error[..240];
    var target = granted
        ? $"/?consent=granted&tenant={tenant}#tenants"
        : $"/?consent=failed{(tenant is null ? "" : $"&tenant={tenant}")}&message={Uri.EscapeDataString(error)}#tenants";
    return Results.Redirect(target);
});

app.MapFallbackToFile("index.html");
app.Run();

static async Task<IResult> TenantCallAsync(Func<Task<IResult>> action)
{
    try
    {
        return await action();
    }
    catch (TenantDirectory.DisabledException exception)
    {
        return Results.Problem(statusCode: 404, title: "Multi-tenant mode is off", detail: exception.Message);
    }
    catch (InvalidOperationException exception)
    {
        return Results.Problem(statusCode: 409, title: "Can't do that yet", detail: exception.Message);
    }
    catch (TimeoutException)
    {
        return Results.Problem(statusCode: 504, title: "Sign-in didn't start", detail: "Microsoft Entra ID didn't return a device code in time. Try again.");
    }
}

static IResult HomeAdminRequired() =>
    Results.Problem(statusCode: 403, title: "Home tenant admin required",
        detail: "Only people who can manage every environment in the home tenant can turn on multi-tenant mode, change the tenant list, or change the release pipeline's targets.");

static async Task<IReadOnlyList<ReleaseTarget>> TryGetTargetsAsync(AzureDevOpsService ado, CancellationToken ct)
{
    try { return await ado.GetTargetsAsync(ct); }
    catch (Exception ex) when (ex is HttpRequestException or Azure.Identity.AuthenticationFailedException) { return ado.Targets; }
}

static FinOpsEnvironment WithTarget(FinOpsEnvironment environment, IReadOnlyList<ReleaseTarget> targets) =>
    targets.FirstOrDefault(t => string.Equals(t.PowerPlatformEnvironmentId, environment.Id, StringComparison.OrdinalIgnoreCase)) is { } target
        ? environment with { ReleaseTargetKey = target.Key, ReleaseTargetName = target.Managed ? $"stage {target.DeployStage}" : target.DisplayName }
        : environment;

static async Task<IResult> GuardAsync(DashboardSession session, Func<Task<IResult>> action)
{
    // After an app restart, pick up the cached sign-in instead of failing calls from an open page.
    await session.TryRestoreAsync(CancellationToken.None);
    if (!session.IsSignedIn)
    {
        return Results.Problem(statusCode: 401, title: "Sign-in required");
    }

    try
    {
        return await action();
    }
    catch (UnauthorizedAccessException exception)
    {
        return Results.Problem(statusCode: 403, title: "Outside your role assignments", detail: exception.Message);
    }
    catch (KeyNotFoundException exception)
    {
        return Results.Problem(statusCode: 404, title: "Not found", detail: exception.Message);
    }
    catch (ArgumentException exception)
    {
        return Results.Problem(statusCode: 400, title: "Invalid request", detail: exception.Message);
    }
    catch (ApiException exception)
    {
        return Results.Problem(statusCode: exception.ResponseStatusCode is >= 400 and < 600 ? exception.ResponseStatusCode : 502,
            title: "Power Platform API error", detail: exception.Message);
    }
    catch (HttpRequestException exception)
    {
        return Results.Problem(statusCode: (int?)exception.StatusCode ?? 502, title: "Upstream request failed", detail: exception.Message);
    }
}

static IResult Forbidden(DashboardSession session, FinOpsEnvironment environment) =>
    Results.Problem(statusCode: 403, title: "Manage permission required",
        detail: AccessEvaluator.ExplainManage(session.GetAccess(), environment.Id, environment.EnvironmentGroupId));

public partial class Program;
