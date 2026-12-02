namespace FnoAlmDashboard;

public sealed class PowerPlatformOptions
{
    public const string SectionName = "PowerPlatform";

    public string TenantId { get; init; } = string.Empty;
    public string ClientId { get; init; } = string.Empty;
    public string BaseUrl { get; init; } = "https://api.powerplatform.com";
    public string Scope { get; init; } = "https://api.powerplatform.com/.default";
    public string ApiVersion { get; init; } = "2024-10-01";
}

public sealed class AzureDevOpsOptions
{
    public const string SectionName = "AzureDevOps";

    public string Organization { get; init; } = string.Empty;
    public string Project { get; init; } = string.Empty;
    public string BuildPipeline { get; init; } = "FnO-Build";
    public string ReleasePipeline { get; init; } = "FnO-Release";
    public string ArtifactName { get; init; } = "UnifiedPackage";
    public List<ReleaseTarget> Targets { get; init; } = [];

    /// <summary>Git repository, branch, and file that hold the release pipeline. Cross-tenant targets are committed there.</summary>
    public string Repository { get; init; } = string.Empty;
    public string Branch { get; init; } = "main";
    public string ReleasePipelinePath { get; init; } = "/fno-alm/pipelines/fno-release.yml";

    /// <summary>App registration behind the PowerPlatform-* workload identity service connections (the pipeline's deployAppId).</summary>
    public string DeployAppId { get; init; } = string.Empty;
}

/// <summary>
/// One promotion target. The release pipeline names its stages Deploy_{Key} and Signoff_{Key};
/// DeployEnvironment and SignoffEnvironment are the Azure DevOps environments those stages target.
/// Targets from appsettings.json are the home tenant's lanes. Targets added from the dashboard
/// (Managed) live in another tenant and are read back from their Azure DevOps environment descriptions.
/// </summary>
public sealed class ReleaseTarget
{
    public string Key { get; init; } = string.Empty;
    public string DisplayName { get; init; } = string.Empty;
    public string PowerPlatformEnvironmentId { get; init; } = string.Empty;
    public string DeployEnvironment { get; init; } = string.Empty;
    public string SignoffEnvironment { get; init; } = string.Empty;

    public bool Managed { get; init; }
    public string? TenantId { get; init; }
    public string? TenantDomain { get; init; }
    public string? EnvironmentName { get; init; }
    public string? EnvironmentUrl { get; init; }
    public string? ServiceConnectionId { get; init; }
    public int? DeployEnvironmentId { get; init; }
    public int? SignoffEnvironmentId { get; init; }

    public string DeployStage => $"Deploy_{Key}";
    public string SignoffStage => $"Signoff_{Key}";
}

public sealed class DashboardOptions
{
    public const string SectionName = "Dashboard";

    /// <summary>Treat Microsoft Entra admin roles (Global, Power Platform, Dynamics 365 admin) as tenant-wide manage rights.</summary>
    public bool HonorEntraAdminRoles { get; set; } = true;
    public int CacheSeconds { get; init; } = 60;
}

/// <summary>
/// Multi-tenant mode (preview). A separate, multi-tenant app registration with read-only Power Platform API
/// delegated permissions signs the operator in to each additional tenant. The home tenant keeps using
/// <see cref="PowerPlatformOptions.ClientId"/>.
/// </summary>
public sealed class MultiTenantOptions
{
    public const string SectionName = "MultiTenant";

    public string ClientId { get; init; } = string.Empty;

    /// <summary>Web-platform redirect URI registered on the app for the admin consent link.</summary>
    public string ConsentRedirectUri { get; init; } = "http://localhost:5117/consent-callback";
}
