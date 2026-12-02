using FnoAlmDashboard.Contracts;
using FnoAlmDashboard.Services;

namespace FnoAlmDashboard.Tests;

public class FleetRulesTests
{
    private static readonly DateTimeOffset Now = new(2026, 10, 20, 3, 0, 0, TimeSpan.Zero);

    [Fact]
    public void DescribeMapsBuildsToReleaseAndPlatformUpdate()
    {
        var info = VersionCatalog.Describe("10.0.2645.136", "7.0.7996.119");

        Assert.NotNull(info);
        Assert.Equal("10.0.48", info.Release);
        Assert.Equal("PU72", info.PlatformUpdate);
    }

    [Fact]
    public void CompareOrdersFourPartVersionsNumerically() =>
        Assert.True(VersionCatalog.Compare("10.0.2790.46", "10.0.2645.136") > 0);

    [Fact]
    public void DisabledEnvironmentIsUnavailable()
    {
        var (health, _) = HealthRules.Evaluate("Disabled", "Linked", null, null, null, null, null, [], null, Now);
        Assert.Equal(HealthRules.Unavailable, health);
    }

    [Fact]
    public void DeveloperEnvironmentWithoutBatchAosIsHealthy()
    {
        var (health, _) = HealthRules.Evaluate("Enabled", "Internal", "UnifiedDeveloper", 1, 1, 0, 1, [], null, Now);
        Assert.Equal(HealthRules.Healthy, health);
    }

    [Fact]
    public void SandboxWithoutBatchAosOrWithRecentErrorsNeedsAttention()
    {
        var error = new OperationError("DeployCustomPackage", null, "UnexpectedError", null, Now.AddDays(-2), null);

        Assert.Equal(HealthRules.Attention, HealthRules.Evaluate("Enabled", "Internal", "UnifiedSandbox", 2, 2, 0, 2, [], null, Now).Health);
        Assert.Equal(HealthRules.Attention, HealthRules.Evaluate("Enabled", "Internal", "UnifiedSandbox", 2, 2, 2, 2, [error], null, Now).Health);
    }

    [Fact]
    public void InformationalSignalsAloneKeepAnEnvironmentHealthy()
    {
        var update = new ScheduledUpdate("ImageUpdate", null, Now.AddDays(3), null, "10.0.2790.46", null);
        var (health, signals) = HealthRules.Evaluate("Enabled", "Linked", "LCSSandbox", 2, 2, 1, 1, [], update, Now);

        Assert.Equal(HealthRules.Healthy, health);
        Assert.Contains(signals, s => s.Level == "info" && s.Text.Contains("Service update"));
    }
}
