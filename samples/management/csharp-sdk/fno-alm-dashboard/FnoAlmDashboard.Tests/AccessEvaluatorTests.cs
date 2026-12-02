using FnoAlmDashboard.Contracts;
using FnoAlmDashboard.Services;

namespace FnoAlmDashboard.Tests;

public class AccessEvaluatorTests
{
    private const string Tenant = "/tenants/11111111-1111-1111-1111-111111111111";
    private const string Reader = "c886ad2e-27f7-4874-8381-5849b8d8a090";
    private const string Contributor = "ff954d61-a89a-4fbe-ace9-01c367b89f87";
    private const string GlobalAdmin = "62e90394-69f5-4237-9190-012177145e10";
    private const string EnvA = "22222222-2222-2222-2222-222222222222";
    private const string EnvB = "33333333-3333-3333-3333-333333333333";
    private const string GroupX = "44444444-4444-4444-4444-444444444444";

    private static UserIdentity User(params string[] directoryRoles) => new("Avery", "admin@contoso.com", "oid", "tid", directoryRoles);

    private static AccessSnapshot Build(bool honorEntra, string[] directoryRoles, params (string Role, string Scope)[] assignments) =>
        AccessEvaluator.Build(User(directoryRoles), assignments.Select(a => (a.Role, (string?)null, a.Scope, (IReadOnlyList<string>)[])), honorEntra, []);

    [Fact]
    public void TenantReaderCanReadEverythingButManageNothing()
    {
        var access = Build(true, [], (Reader, Tenant));

        Assert.True(access.CanReadTenant);
        Assert.False(access.CanManageTenant);
        Assert.True(AccessEvaluator.CanRead(access, EnvA, null));
        Assert.False(AccessEvaluator.CanManage(access, EnvA, null));
    }

    [Fact]
    public void EntraAdminRoleGrantsManageOnlyWhileHonored()
    {
        var honored = Build(true, [GlobalAdmin], (Reader, Tenant));
        var rbacOnly = AccessEvaluator.WithEntraAdminRoles(honored, false);

        Assert.True(AccessEvaluator.CanManage(honored, EnvA, null));
        Assert.False(AccessEvaluator.CanManage(rbacOnly, EnvA, null));
        Assert.True(AccessEvaluator.CanRead(rbacOnly, EnvA, null));
        Assert.Contains("Contributor", AccessEvaluator.ExplainManage(rbacOnly, EnvA, null));
    }

    [Fact]
    public void EnvironmentScopedContributorManagesOnlyThatEnvironment()
    {
        var access = Build(false, [], (Contributor, $"{Tenant}/environments/{EnvA}"));

        Assert.False(access.CanReadTenant);
        Assert.True(AccessEvaluator.CanManage(access, EnvA, null));
        Assert.False(AccessEvaluator.CanRead(access, EnvB, null));
    }

    [Fact]
    public void EnvironmentGroupScopeCoversMembersOfTheGroup()
    {
        var access = Build(false, [], (Contributor, $"{Tenant}/environmentGroups/{GroupX}"));

        Assert.True(AccessEvaluator.CanManage(access, EnvA, GroupX));
        Assert.False(AccessEvaluator.CanRead(access, EnvB, null));
    }

    [Theory]
    [InlineData("Authorization.RoleAssignments.Read", false)]
    [InlineData("CopilotStudio.Copilots.Read", false)]
    [InlineData("EnvironmentManagement.Environments.Read", true)]
    [InlineData("*.Read", true)]
    public void ReadRequiresAnEnvironmentManagementOrWildcardReadPermission(string permission, bool expected) =>
        Assert.Equal(expected, AccessEvaluator.PermissionsAllowRead([permission]));
}
