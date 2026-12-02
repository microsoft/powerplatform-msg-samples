using FnoAlmDashboard.Services;

namespace FnoAlmDashboard.Tests;

public class ReleaseTargetYamlTests
{
    private const string Pipeline =
        "stages:\r\n" +
        "  - template: templates/deploy-stage.yml\r\n" +
        "    parameters:\r\n" +
        "      name: Prod\r\n" +
        "      dependsOn: [Signoff_PreProd]\r\n" +
        "\r\n" +
        "  # >>> fno-alm-dashboard targets >>>\r\n" +
        "  # <<< fno-alm-dashboard targets <<<\r\n";

    private static ReleaseTarget Remote(string key, string environment) => new()
    {
        Key = key,
        DisplayName = "fabrikam",
        PowerPlatformEnvironmentId = $"{key}-id",
        DeployEnvironment = $"FnO-{key}",
        SignoffEnvironment = $"FnO-{key}-Signoff",
        Managed = true,
        TenantId = "55555555-5555-5555-5555-555555555555",
        TenantDomain = "fabrikam.onmicrosoft.com",
        EnvironmentName = environment,
        EnvironmentUrl = $"https://{environment}.crm.dynamics.com",
        ServiceConnectionId = $"{key}-connection"
    };

    [Theory]
    [InlineData("contosofinops-use", "ContosofinopsUse")]
    [InlineData("cmk test 001", "CmkTest001")]
    [InlineData("365-template", "Env365Template")]
    public void KeyForMakesStageSafeNames(string environment, string expected) =>
        Assert.Equal(expected, ReleaseTargetYaml.KeyFor(environment, ["Test", "PreProd", "Prod"]));

    [Fact]
    public void KeyForAvoidsExistingKeys() =>
        Assert.Equal("Prod2", ReleaseTargetYaml.KeyFor("prod", ["Test", "PreProd", "Prod"]));

    [Fact]
    public void TargetsChainAfterTheLastLaneInOrder()
    {
        var yaml = ReleaseTargetYaml.WithTargets(Pipeline, [Remote("ContosofinopsUse", "contosofinops-use"), Remote("CmkTest001", "cmk-test-001")], "Prod");

        Assert.Contains("dependsOn: [Signoff_Prod]\r\n", yaml);
        Assert.Contains("dependsOn: [Signoff_ContosofinopsUse]\r\n", yaml);
        Assert.Contains("tenantId: '55555555-5555-5555-5555-555555555555'", yaml);
        Assert.True(yaml.IndexOf("name: ContosofinopsUse", StringComparison.Ordinal) < yaml.IndexOf("name: CmkTest001", StringComparison.Ordinal));
        Assert.Equal(["ContosofinopsUse", "CmkTest001"], ReleaseTargetYaml.KeysInBlock(yaml));
        Assert.DoesNotContain("\r\r", yaml);
    }

    [Fact]
    public void EmptyTargetListRestoresTheOriginalFile()
    {
        var withTarget = ReleaseTargetYaml.WithTargets(Pipeline, [Remote("ContosofinopsUse", "contosofinops-use")], "Prod");

        Assert.Equal(Pipeline, ReleaseTargetYaml.WithTargets(withTarget, [], "Prod"));
    }

    [Fact]
    public void MissingMarkersAreAddedAtTheEnd()
    {
        var yaml = ReleaseTargetYaml.WithTargets("stages:\n  - stage: A\n", [Remote("ContosofinopsUse", "contosofinops-use")], "A");

        Assert.StartsWith("stages:\n  - stage: A\n\n  # >>> fno-alm-dashboard targets >>>\n  # Cross-tenant", yaml);
        Assert.Equal(["ContosofinopsUse"], ReleaseTargetYaml.KeysInBlock(yaml));
    }

    [Fact]
    public void ManagedTargetsComeBackFromEnvironmentDescriptions()
    {
        string Describe(string role) => ReleaseTargetYaml.Describe(
        [
            new("ppEnvironmentId", "env-1"), new("url", "https://contosofinops-use.crm.dynamics.com"), new("role", role), new("key", "ContosofinopsUse"),
            new("tenantId", "55555555-5555-5555-5555-555555555555"), new("tenant", "fabrikam.onmicrosoft.com"),
            new("environment", "contosofinops-use"), new("serviceConnectionId", "sc-1"), new("managedBy", ReleaseTargetYaml.ManagedBy)
        ]);

        var targets = ReleaseTargetYaml.ManagedTargets(
        [
            (9, "FnO-Test", "ppEnvironmentId=env-test; role=deploy"),
            (31, "FnO-ContosofinopsUse-Signoff", Describe("signoff")),
            (30, "FnO-ContosofinopsUse", Describe("deploy"))
        ]);

        var target = Assert.Single(targets);
        Assert.Equal("ContosofinopsUse", target.Key);
        Assert.Equal("fabrikam", target.DisplayName);
        Assert.Equal("env-1", target.PowerPlatformEnvironmentId);
        Assert.Equal(30, target.DeployEnvironmentId);
        Assert.Equal(31, target.SignoffEnvironmentId);
        Assert.Equal("sc-1", target.ServiceConnectionId);
    }
}
