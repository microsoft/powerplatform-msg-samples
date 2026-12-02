using FnoAlmDashboard.Contracts;
using FnoAlmDashboard.Services;

namespace FnoAlmDashboard.Tests;

public class ReleaseMathTests
{
    private static readonly DateTimeOffset T0 = new(2026, 10, 20, 2, 53, 0, TimeSpan.Zero);
    private static readonly ReleaseTarget Test = new() { Key = "Test", DisplayName = "Test", PowerPlatformEnvironmentId = "env-test" };

    private static AdoTimelineRecord Stage(string id, string identifier, string state, string? result = null) =>
        new(id, null, "Stage", identifier, identifier, state, result, T0, state == "completed" ? T0.AddMinutes(70) : null);

    private static AdoTimelineRecord Child(string id, string parent, string type, string name, string state, string? result = null) =>
        new(id, parent, type, name, name, state, result, T0, null);

    private static AdoRunTimeline Run(int id, DateTimeOffset queued, params AdoTimelineRecord[] records) =>
        new(new AdoReleaseRun(id, $"rel.{id}", "inProgress", null, queued, 205, "1.0.261020.2", $"https://example/{id}"), records);

    [Fact]
    public void MonitorJobInProgressReportsDatabaseSyncHandOff()
    {
        var records = new[]
        {
            Stage("s1", "Deploy_Test", "inProgress"),
            Child("p1", "s1", "Phase", "Deploy", "completed", "succeeded"),
            Child("j1", "p1", "Job", "Deploy", "completed", "succeeded"),
            Child("p2", "s1", "Phase", "Monitor1", "inProgress"),
            Child("j2", "p2", "Job", "Monitor1", "inProgress")
        };

        var (status, _, _, detail) = ReleaseMath.DeployStatus(records, "Deploy_Test");

        Assert.Equal("running", status);
        Assert.Contains("Database sync", detail);
    }

    [Fact]
    public void PendingApprovalCheckpointIsFoundAndReportedAsPending()
    {
        var records = new[]
        {
            Stage("s2", "Signoff_Test", "pending"),
            Child("c1", "s2", "Checkpoint", "Checkpoint", "inProgress"),
            Child("a1", "c1", "Checkpoint.Approval", "Checkpoint.Approval", "inProgress")
        };
        var approval = new ApprovalInfo("a1", "pending", null, null, T0, null, null);

        Assert.Equal("a1", ReleaseMath.FindApprovalId(records, "Signoff_Test"));
        Assert.Equal("pending", ReleaseMath.SignoffStatus(records, "Signoff_Test", approval));
        Assert.Equal("pending", ReleaseMath.SignoffStatus(records, "Signoff_Test", null));
    }

    [Fact]
    public void PromotionPrefersTheNewestRunThatReachedTheEnvironment()
    {
        var older = Run(206, T0, Stage("s1", "Deploy_Test", "completed", "succeeded"), Stage("s2", "Signoff_Test", "completed", "succeeded"));
        var newerQueuedOnly = Run(210, T0.AddHours(2), Stage("s1", "Deploy_Test", "pending"));

        var promotion = ReleaseMath.Promotion(Test, [older, newerQueuedOnly], new Dictionary<string, ApprovalInfo>());

        Assert.Equal(206, promotion.ReleaseRunId);
        Assert.Equal("succeeded", promotion.Deploy);
        Assert.Equal("approved", promotion.Signoff);
    }

    [Fact]
    public void ArtifactWithoutReleaseRunsIsNotDeployed()
    {
        var promotion = ReleaseMath.Promotion(Test, [], new Dictionary<string, ApprovalInfo>());

        Assert.Equal("notDeployed", promotion.Deploy);
        Assert.Equal("notStarted", promotion.Signoff);
    }
}
