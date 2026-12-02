using System.Text.RegularExpressions;
using FnoAlmDashboard.Contracts;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Power Platform RBAC evaluation. Read comes from direct role assignments (tenant, environment group,
/// or environment scope) whose permissions include a read action. Manage (maintenance settings, applying a
/// version) needs an assignment that can write environment settings, or a Microsoft Entra admin role when
/// the dashboard is configured to honor them.
/// </summary>
public static partial class AccessEvaluator
{
    public static readonly IReadOnlyDictionary<string, string> BuiltInRoleNames =
        new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["0cb07c69-1631-4725-ab35-e59e001c51ea"] = "Power Platform Owner",
            ["ff954d61-a89a-4fbe-ace9-01c367b89f87"] = "Power Platform Contributor",
            ["c886ad2e-27f7-4874-8381-5849b8d8a090"] = "Power Platform Reader",
            ["95e94555-018c-447b-8691-bdac8e12211e"] = "Power Platform Role Based Access Control Administrator",
            ["38c9f647-07da-4e42-bfd7-4be26ee3110a"] = "Environment Management Administrator",
            ["d5b95a60-a291-4792-96d0-7b2fd086e7ad"] = "Environment Management Reader"
        };

    /// <summary>Microsoft Entra roles that administer every Power Platform environment.</summary>
    public static readonly IReadOnlyDictionary<string, string> AdminDirectoryRoles =
        new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["62e90394-69f5-4237-9190-012177145e10"] = "Global Administrator",
            ["11648597-926c-4cf3-9c36-bcebb0ba8dcc"] = "Power Platform Administrator",
            ["44367163-eba1-44c3-98af-f5787879f96a"] = "Dynamics 365 Administrator"
        };

    private static readonly string[] ManagePermissions =
    [
        "*",
        "EnvironmentManagement.*",
        "EnvironmentManagement.Environments.*",
        "EnvironmentManagement.Environments.Write",
        "EnvironmentManagement.Settings.*",
        "EnvironmentManagement.Settings.Write"
    ];

    public static (ScopeKind Kind, string? ResourceId) Classify(string? scope)
    {
        if (string.IsNullOrWhiteSpace(scope))
        {
            return (ScopeKind.Unknown, null);
        }

        var environment = EnvironmentScope().Match(scope);
        if (environment.Success)
        {
            return (ScopeKind.Environment, environment.Groups["id"].Value);
        }

        var group = EnvironmentGroupScope().Match(scope);
        if (group.Success)
        {
            return (ScopeKind.EnvironmentGroup, group.Groups["id"].Value);
        }

        var tenant = TenantScope().Match(scope);
        return tenant.Success ? (ScopeKind.Tenant, tenant.Groups["id"].Value) : (ScopeKind.Unknown, null);
    }

    public static bool PermissionsAllowRead(IEnumerable<string> permissions) =>
        permissions.Any(permission =>
            permission is "*" or "*.Read" ||
            permission.StartsWith("EnvironmentManagement.", StringComparison.OrdinalIgnoreCase) &&
            (permission.EndsWith(".Read", StringComparison.OrdinalIgnoreCase) || permission.EndsWith(".*", StringComparison.OrdinalIgnoreCase)));

    public static bool PermissionsAllowManage(IEnumerable<string> permissions) =>
        permissions.Any(permission => ManagePermissions.Contains(permission, StringComparer.OrdinalIgnoreCase));

    public static bool CanRead(AccessSnapshot access, string environmentId, string? environmentGroupId) =>
        access.CanReadTenant ||
        access.Assignments.Any(assignment => assignment.CanRead && Covers(assignment, environmentId, environmentGroupId));

    public static bool CanManage(AccessSnapshot access, string environmentId, string? environmentGroupId) =>
        access.CanManageTenant ||
        access.Assignments.Any(assignment => assignment.CanManage && Covers(assignment, environmentId, environmentGroupId));

    public static string ExplainManage(AccessSnapshot access, string environmentId, string? environmentGroupId)
    {
        var assignment = access.Assignments.FirstOrDefault(a => a.CanManage && Covers(a, environmentId, environmentGroupId));
        if (assignment is not null)
        {
            return $"{assignment.RoleName} ({assignment.ScopeKind})";
        }

        var role = access.HonorEntraAdminRoles ? access.DirectoryRoles.FirstOrDefault(r => r.GrantsManage) : null;
        return role is not null
            ? $"{role.Name} (Microsoft Entra role)"
            : "Requires Power Platform Contributor, Owner, or Environment Management Administrator at tenant, group, or environment scope.";
    }

    public static AccessSnapshot Build(
        UserIdentity user,
        IEnumerable<(string RoleDefinitionId, string? RoleName, string Scope, IReadOnlyList<string> Permissions)> assignments,
        bool honorEntraAdminRoles,
        IReadOnlyList<string> warnings)
    {
        var mapped = assignments
            .Select(assignment =>
            {
                var (kind, resourceId) = Classify(assignment.Scope);
                var builtIn = BuiltInRoleNames.TryGetValue(NormalizeId(assignment.RoleDefinitionId), out var builtInName);
                var permissions = assignment.Permissions.Count > 0
                    ? assignment.Permissions
                    : BuiltInPermissions(NormalizeId(assignment.RoleDefinitionId));
                return new AccessAssignment(
                    RoleName: assignment.RoleName ?? (builtIn ? builtInName! : "Power Platform role"),
                    RoleDefinitionId: assignment.RoleDefinitionId,
                    Scope: assignment.Scope,
                    ScopeKind: kind,
                    ScopeResourceId: resourceId,
                    CanRead: PermissionsAllowRead(permissions),
                    CanManage: PermissionsAllowManage(permissions),
                    Permissions: permissions);
            })
            .Where(assignment => assignment.ScopeKind != ScopeKind.Unknown)
            .OrderBy(assignment => assignment.ScopeKind)
            .ThenBy(assignment => assignment.RoleName, StringComparer.OrdinalIgnoreCase)
            .ToList();

        var directoryRoles = user.DirectoryRoleIds
            .Where(AdminDirectoryRoles.ContainsKey)
            .Select(id => new DirectoryRole(id, AdminDirectoryRoles[id], GrantsManage: true))
            .ToList();
        var entraAdmin = honorEntraAdminRoles && directoryRoles.Count > 0;

        var canReadTenant = entraAdmin || mapped.Any(a => a.CanRead && a.ScopeKind == ScopeKind.Tenant);
        var canManageTenant = entraAdmin || mapped.Any(a => a.CanManage && a.ScopeKind == ScopeKind.Tenant);
        var readScopes = mapped.Count(a => a.CanRead);

        var summary = (canReadTenant, canManageTenant) switch
        {
            (true, true) when entraAdmin && !mapped.Any(a => a.CanManage) =>
                $"Tenant-wide read and manage through the {directoryRoles[0].Name} Entra role.",
            (true, true) => "Tenant-wide read and manage through Power Platform RBAC.",
            (true, false) => "Tenant-wide read through Power Platform RBAC. Maintenance changes need a role with environment write permissions.",
            _ when readScopes > 0 => $"Read access to {readScopes} environment or environment-group scope(s). Other environments are hidden.",
            _ => "No Power Platform role assignment with read permission was found for this account."
        };

        return new AccessSnapshot(
            user,
            DateTimeOffset.UtcNow,
            mapped,
            directoryRoles,
            honorEntraAdminRoles,
            canReadTenant,
            canManageTenant,
            summary,
            warnings);
    }

    public static AccessSnapshot WithEntraAdminRoles(AccessSnapshot access, bool honor) =>
        Build(
            access.User,
            access.Assignments.Select(a => (a.RoleDefinitionId, (string?)a.RoleName, a.Scope, a.Permissions)),
            honor,
            access.Warnings);

    public static string NormalizeId(string? value) => (value ?? string.Empty).Trim().Trim('{', '}');

    private static IReadOnlyList<string> BuiltInPermissions(string roleDefinitionId) => roleDefinitionId switch
    {
        "0cb07c69-1631-4725-ab35-e59e001c51ea" or "ff954d61-a89a-4fbe-ace9-01c367b89f87" => ["*"],
        "c886ad2e-27f7-4874-8381-5849b8d8a090" => ["*.Read"],
        "95e94555-018c-447b-8691-bdac8e12211e" => ["*.Read", "Authorization.RoleAssignments.Write"],
        "38c9f647-07da-4e42-bfd7-4be26ee3110a" => ["EnvironmentManagement.*"],
        "d5b95a60-a291-4792-96d0-7b2fd086e7ad" => ["EnvironmentManagement.*.Read"],
        _ => []
    };

    private static bool Covers(AccessAssignment assignment, string environmentId, string? environmentGroupId) =>
        assignment.ScopeKind == ScopeKind.Tenant ||
        assignment.ScopeKind == ScopeKind.Environment && IdEquals(assignment.ScopeResourceId, environmentId) ||
        assignment.ScopeKind == ScopeKind.EnvironmentGroup && IdEquals(assignment.ScopeResourceId, environmentGroupId);

    private static bool IdEquals(string? left, string? right) =>
        !string.IsNullOrWhiteSpace(left) && !string.IsNullOrWhiteSpace(right) &&
        string.Equals(NormalizeId(left), NormalizeId(right), StringComparison.OrdinalIgnoreCase);

    [GeneratedRegex(@"(?:^|/)environmentGroups/(?<id>[^/]+)(?:/|$)", RegexOptions.IgnoreCase)]
    private static partial Regex EnvironmentGroupScope();

    [GeneratedRegex(@"(?:^|/)environments/(?<id>[^/]+)(?:/|$)", RegexOptions.IgnoreCase)]
    private static partial Regex EnvironmentScope();

    [GeneratedRegex(@"^/?tenants/(?<id>[^/]+)/?$", RegexOptions.IgnoreCase)]
    private static partial Regex TenantScope();
}
