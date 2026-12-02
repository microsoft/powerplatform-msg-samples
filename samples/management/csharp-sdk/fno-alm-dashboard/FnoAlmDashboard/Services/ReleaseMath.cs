using FnoAlmDashboard.Contracts;

namespace FnoAlmDashboard.Services;

public sealed record AdoTimelineRecord(
    string Id,
    string? ParentId,
    string Type,
    string Name,
    string? Identifier,
    string State,
    string? Result,
    DateTimeOffset? Start,
    DateTimeOffset? Finish);

public sealed record AdoReleaseRun(
    int RunId,
    string Name,
    string Status,
    string? Result,
    DateTimeOffset? Queued,
    int? SourceBuildId,
    string? SourceVersion,
    string Url);

public sealed record AdoRunTimeline(AdoReleaseRun Run, IReadOnlyList<AdoTimelineRecord> Records);

/// <summary>Turns release-run timelines and approvals into per-environment promotion status.</summary>
public static class ReleaseMath
{
    public static (string Status, DateTimeOffset? Start, DateTimeOffset? Finish, string? Detail) DeployStatus(
        IReadOnlyList<AdoTimelineRecord> records, string stageIdentifier)
    {
        var stage = FindStage(records, stageIdentifier);
        if (stage is null)
        {
            return ("notDeployed", null, null, null);
        }

        var jobs = Descendants(records, stage.Id).Where(r => r.Type == "Job").ToList();
        var active = jobs.FirstOrDefault(j => j.State == "inProgress");
        var detail = active?.Name switch
        {
            null => null,
            var name when name.StartsWith("Monitor", StringComparison.OrdinalIgnoreCase) => "Database sync still running; monitoring the deployment.",
            var name when name.StartsWith("Verify", StringComparison.OrdinalIgnoreCase) => "Verifying the package in Dataverse and the Power Platform API.",
            _ => "pac package deploy is uploading and applying the package."
        };

        var status = stage.State switch
        {
            "completed" => stage.Result switch
            {
                "succeeded" or "succeededWithIssues" => "succeeded",
                "failed" => "failed",
                "canceled" or "abandoned" => "canceled",
                "skipped" => "skipped",
                _ => stage.Result ?? "completed"
            },
            "inProgress" => "running",
            _ => HasPendingCheckpoint(records, stage.Id) ? "waiting" : "queued"
        };

        if (status == "failed")
        {
            detail = jobs.FirstOrDefault(j => j.Result == "failed")?.Name is { } failedJob ? $"{failedJob} failed." : "The deploy stage failed.";
        }

        return (status, stage.Start, stage.Finish, detail);
    }

    public static string? FindApprovalId(IReadOnlyList<AdoTimelineRecord> records, string stageIdentifier)
    {
        var stage = FindStage(records, stageIdentifier);
        return stage is null
            ? null
            : Descendants(records, stage.Id).FirstOrDefault(r => r.Type == "Checkpoint.Approval")?.Id;
    }

    public static string SignoffStatus(IReadOnlyList<AdoTimelineRecord> records, string stageIdentifier, ApprovalInfo? approval)
    {
        var stage = FindStage(records, stageIdentifier);
        if (stage is null)
        {
            return "notStarted";
        }

        if (approval is not null)
        {
            return approval.Status switch
            {
                "approved" => "approved",
                "rejected" => "rejected",
                "pending" or "uninitiated" or "inProgress" => "pending",
                "timedOut" => "timedOut",
                "canceled" => "canceled",
                "skipped" => "skipped",
                var other => other
            };
        }

        return stage.State switch
        {
            "completed" when stage.Result is "succeeded" or "succeededWithIssues" => "approved",
            "completed" when stage.Result == "skipped" => "skipped",
            "completed" when stage.Result == "canceled" => "canceled",
            "completed" => "rejected",
            _ => HasPendingCheckpoint(records, stage.Id) ? "pending" : "notStarted"
        };
    }

    public static TargetPromotion Promotion(ReleaseTarget target, IReadOnlyList<AdoRunTimeline> runs, IReadOnlyDictionary<string, ApprovalInfo> approvals)
    {
        // The most recent run that got this artifact at least as far as this environment wins.
        var ordered = runs.OrderByDescending(r => r.Run.Queued).ToList();
        var chosen = ordered.FirstOrDefault(r => DeployStatus(r.Records, target.DeployStage).Status is not ("notDeployed" or "skipped" or "queued"))
                     ?? ordered.FirstOrDefault();
        if (chosen is null)
        {
            return new TargetPromotion(target.Key, target.DisplayName, target.PowerPlatformEnvironmentId, "notDeployed", null, null, null, "notStarted", null, null, null, null);
        }

        var deploy = DeployStatus(chosen.Records, target.DeployStage);
        var approvalId = FindApprovalId(chosen.Records, target.SignoffStage);
        var approval = approvalId is not null && approvals.TryGetValue(approvalId, out var found) ? found : null;
        return new TargetPromotion(
            target.Key,
            target.DisplayName,
            target.PowerPlatformEnvironmentId,
            deploy.Status,
            deploy.Start,
            deploy.Finish,
            deploy.Detail,
            SignoffStatus(chosen.Records, target.SignoffStage, approval),
            approval,
            chosen.Run.RunId,
            chosen.Run.Name,
            chosen.Run.Url);
    }

    private static AdoTimelineRecord? FindStage(IReadOnlyList<AdoTimelineRecord> records, string identifier) =>
        records.FirstOrDefault(r => r.Type == "Stage" && string.Equals(r.Identifier, identifier, StringComparison.OrdinalIgnoreCase));

    private static bool HasPendingCheckpoint(IReadOnlyList<AdoTimelineRecord> records, string stageId) =>
        Descendants(records, stageId).Any(r => r.Type.StartsWith("Checkpoint", StringComparison.Ordinal) && r.State != "completed");

    private static IEnumerable<AdoTimelineRecord> Descendants(IReadOnlyList<AdoTimelineRecord> records, string parentId)
    {
        foreach (var child in records.Where(r => r.ParentId == parentId))
        {
            yield return child;
            foreach (var grandchild in Descendants(records, child.Id))
            {
                yield return grandchild;
            }
        }
    }
}
