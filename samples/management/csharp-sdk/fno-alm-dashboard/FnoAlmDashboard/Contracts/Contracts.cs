namespace FnoAlmDashboard.Contracts;

// ---------------------------------------------------------------- session and access

public sealed record SessionStatus(
    bool IsSignedIn,
    string AuthenticationState,
    string? AuthenticationError,
    string? DisplayName,
    string? UserName,
    string? TenantId);

public sealed record DeviceCodePrompt(string UserCode, string VerificationUri, string Message, DateTimeOffset ExpiresOn);

public sealed record SignInProgress(SessionStatus Session, DeviceCodePrompt? DeviceCode, IReadOnlyList<InitStep> Steps);

public sealed record InitStep(string Id, string Label, string Status, string Detail);

public sealed record UserIdentity(string DisplayName, string UserName, string PrincipalObjectId, string TenantId, IReadOnlyList<string> DirectoryRoleIds);

public enum ScopeKind { Unknown, Tenant, EnvironmentGroup, Environment }

public sealed record AccessAssignment(
    string RoleName,
    string RoleDefinitionId,
    string Scope,
    ScopeKind ScopeKind,
    string? ScopeResourceId,
    bool CanRead,
    bool CanManage,
    IReadOnlyList<string> Permissions);

public sealed record DirectoryRole(string Id, string Name, bool GrantsManage);

public sealed record AccessSnapshot(
    UserIdentity User,
    DateTimeOffset LoadedAt,
    IReadOnlyList<AccessAssignment> Assignments,
    IReadOnlyList<DirectoryRole> DirectoryRoles,
    bool HonorEntraAdminRoles,
    bool CanReadTenant,
    bool CanManageTenant,
    string Summary,
    IReadOnlyList<string> Warnings);

// ---------------------------------------------------------------- fleet

public sealed record VersionInfo(string Build, string? Release, string? PlatformBuild, string? PlatformUpdate);

public sealed record ScheduledUpdate(string Type, string? SubType, DateTimeOffset? ScheduledTime, string? Window, string? TargetApplication, string? TargetPlatform);

public sealed record OperationError(string OperationType, string? FailedAction, string? ErrorCode, string? Message, DateTimeOffset? FailedAt, string? CorrelationId);

public sealed record MaintenanceSettings(string? Cadence, IReadOnlyList<string> Days, bool Configured, string? Message);

public sealed record AvailableVersion(string Version, string? ReleaseStage);

public sealed record HealthSignal(string Level, string Text);

public sealed record FinOpsEnvironment(
    string Id,
    string DisplayName,
    string Type,
    string State,
    string Region,
    string? DataverseUrl,
    string? FinOpsUrl,
    string LinkType,
    string? EnvironmentGroupId,
    string? DeploymentType,
    VersionInfo? Application,
    int? AosObserved,
    int? AosMax,
    int? BatchAosObserved,
    int? BatchAosMax,
    MaintenanceSettings? Maintenance,
    ScheduledUpdate? NextUpdate,
    int RecentErrorCount,
    string Health,
    IReadOnlyList<HealthSignal> Signals,
    bool CanManage,
    string? ReleaseTargetKey,
    string? ReleaseTargetName);

public sealed record FleetResponse(
    IReadOnlyList<FinOpsEnvironment> Environments,
    int HiddenByRbac,
    DateTimeOffset LoadedAt,
    string AccessSummary,
    IReadOnlyList<string> SdkCalls);

public sealed record PackageRecord(
    string Name,
    string Status,
    string? ReleaseType,
    string? BuildType,
    DateTimeOffset? CreatedOn,
    DateTimeOffset? ModifiedOn,
    string? CreatedBy,
    string? AsyncOperationId);

public sealed record LifecycleOperation(string Name, string Status, DateTimeOffset? Started, DateTimeOffset? Ended, string? RequestedBy);

public sealed record EnvironmentDetail(
    FinOpsEnvironment Environment,
    IReadOnlyList<AvailableVersion> AvailableVersions,
    IReadOnlyList<OperationError> Errors,
    IReadOnlyList<ScheduledUpdate> ScheduledUpdates,
    IReadOnlyList<LifecycleOperation> Operations,
    string? OperationsError,
    IReadOnlyList<PackageRecord> Packages,
    string? PackagesError,
    IReadOnlyList<DeploymentRecord> Deployments,
    string? DeploymentsError);

public sealed record MaintenanceUpdateRequest(string Cadence, IReadOnlyList<string> Days);

public sealed record ApplyVersionRequest(string Confirm);

// ---------------------------------------------------------------- Azure DevOps

public sealed record BuildArtifact(
    int BuildId,
    string BuildNumber,
    string Status,
    string? Result,
    string? SourceBranch,
    string? SourceVersion,
    string? RequestedFor,
    DateTimeOffset? QueueTime,
    DateTimeOffset? FinishTime,
    string? CompiledAgainst,
    IReadOnlyList<string> Models,
    string WebUrl,
    IReadOnlyList<TargetCoverage> Coverage);

public sealed record TargetCoverage(string TargetKey, string TargetName, string Deploy, string Signoff);

public sealed record ApprovalInfo(
    string ApprovalId,
    string Status,
    string? Approver,
    string? Comment,
    DateTimeOffset? CreatedOn,
    DateTimeOffset? DecidedOn,
    string? Instructions);

public sealed record TargetPromotion(
    string TargetKey,
    string TargetName,
    string PowerPlatformEnvironmentId,
    string Deploy,
    DateTimeOffset? DeployStarted,
    DateTimeOffset? DeployFinished,
    string? DeployDetail,
    string Signoff,
    ApprovalInfo? Approval,
    int? ReleaseRunId,
    string? ReleaseRunName,
    string? ReleaseRunUrl);

public sealed record ReleaseRunSummary(int RunId, string Name, string State, string? Result, DateTimeOffset? Created, string Url);

public sealed record ArtifactDetail(
    BuildArtifact Artifact,
    IReadOnlyDictionary<string, object?>? Manifest,
    IReadOnlyList<TargetPromotion> Targets,
    IReadOnlyList<ReleaseRunSummary> ReleaseRuns);

public sealed record DeploymentRecord(
    string AdoEnvironment,
    string Role,
    string StageName,
    string Result,
    DateTimeOffset? Started,
    DateTimeOffset? Finished,
    int RunId,
    string RunName,
    string RunUrl,
    string? ArtifactVersion,
    int? ArtifactBuildId,
    ApprovalInfo? Approval);

public sealed record ApprovalDecision(string Status, string? Comment);

// ---------------------------------------------------------------- cross-tenant release targets

public sealed record AddReleaseTargetRequest(string TenantId, string EnvironmentId);

public sealed record ReleaseChangeStep(string Title, string Detail, string? Url);

public sealed record ReleaseChangeResult(string Summary, IReadOnlyList<ReleaseChangeStep> Steps, string? CommitUrl);

public sealed record DemoResetRequest(bool TurnOffMultiTenant);

// ---------------------------------------------------------------- multi-tenant (preview)

public sealed record TenantEntry(string TenantId, string Domain, string DisplayName, DateTimeOffset AddedAt);

public sealed record MultiTenantSettings(bool Enabled, IReadOnlyList<TenantEntry> Tenants);

public sealed record TenantStatus(
    string TenantId,
    string Domain,
    string DisplayName,
    bool IsHomeTenant,
    string State,
    string? Error,
    DeviceCodePrompt? DeviceCode,
    string? UserName,
    string? UserDisplayName,
    IReadOnlyList<string> DirectoryRoles,
    IReadOnlyList<InitStep> Checks,
    string AdminConsentUrl);

public sealed record MultiTenantView(
    bool Enabled,
    bool Configured,
    string? ClientId,
    string HomeTenantId,
    bool CanToggle,
    IReadOnlyList<TenantStatus> Tenants);

public sealed record TenantFleet(
    string TenantId,
    string DisplayName,
    IReadOnlyList<FinOpsEnvironment> Environments,
    int OtherEnvironments,
    DateTimeOffset LoadedAt,
    IReadOnlyList<string> SdkCalls);

public sealed record MultiTenantToggle(bool Enabled);

public sealed record AddTenantRequest(string Tenant);
