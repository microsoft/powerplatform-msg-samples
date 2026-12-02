using FnoAlmDashboard.Contracts;

namespace FnoAlmDashboard.Services;

/// <summary>Maps Finance and Operations application and platform builds to their release names.</summary>
public static class VersionCatalog
{
    // From the Power Platform developer tools service (finopsversions), October 2026.
    private static readonly (string AppBuild, string Release, string PlatformBuild, string PlatformUpdate)[] Releases =
    [
        ("10.0.2790", "10.0.49", "7.0.8199", "PU73"),
        ("10.0.2645", "10.0.48", "7.0.7996", "PU72"),
        ("10.0.2527", "10.0.47", "7.0.7858", "PU71"),
        ("10.0.2428", "10.0.46", "7.0.7778", "PU70"),
        ("10.0.2345", "10.0.45", "7.0.7690", "PU69"),
        ("10.0.2263", "10.0.44", "7.0.7606", "PU68")
    ];

    public static VersionInfo? Describe(string? applicationVersion, string? platformVersion)
    {
        if (string.IsNullOrWhiteSpace(applicationVersion))
        {
            return null;
        }

        var appPrefix = Prefix(applicationVersion);
        var platformPrefix = Prefix(platformVersion);
        var release = Releases.FirstOrDefault(r => r.AppBuild == appPrefix);
        var platform = Releases.FirstOrDefault(r => r.PlatformBuild == platformPrefix);
        return new VersionInfo(
            applicationVersion,
            release.Release,
            platformVersion,
            platform.PlatformUpdate ?? release.PlatformUpdate);
    }

    /// <summary>Compares two four-part versions; unparsable versions sort first.</summary>
    public static int Compare(string? left, string? right)
    {
        var l = Version.TryParse(left, out var lv) ? lv : new Version(0, 0);
        var r = Version.TryParse(right, out var rv) ? rv : new Version(0, 0);
        return l.CompareTo(r);
    }

    /// <summary>Reads "10.0.2790.46" from a package id such as "10.0.2790.46-application".</summary>
    public static string? FromPackageId(string? packageId) =>
        string.IsNullOrWhiteSpace(packageId) ? null : packageId.Split('-', 2)[0];

    private static string Prefix(string? version)
    {
        if (string.IsNullOrWhiteSpace(version))
        {
            return string.Empty;
        }

        var parts = version.Split('.');
        return parts.Length >= 3 ? string.Join('.', parts.Take(3)) : version;
    }
}

public static class HealthRules
{
    public const string Healthy = "healthy";
    public const string Attention = "attention";
    public const string Unavailable = "unavailable";

    public static (string Health, IReadOnlyList<HealthSignal> Signals) Evaluate(
        string state,
        string linkType,
        string? deploymentType,
        int? aosObserved,
        int? aosMax,
        int? batchObserved,
        int? batchMax,
        IReadOnlyList<OperationError> recentErrors,
        ScheduledUpdate? nextUpdate,
        DateTimeOffset now)
    {
        var signals = new List<HealthSignal>();
        if (!string.Equals(state, "Enabled", StringComparison.OrdinalIgnoreCase))
        {
            signals.Add(new("bad", $"Environment state is {state}."));
            return (Unavailable, signals);
        }

        if (aosMax is > 0 && aosObserved is not null && aosObserved < aosMax)
        {
            signals.Add(new("warn", $"{aosObserved} of {aosMax} interactive AOS instances observed."));
        }

        var isDeveloper = string.Equals(deploymentType, "UnifiedDeveloper", StringComparison.OrdinalIgnoreCase);
        if (!isDeveloper && batchMax is > 0 && batchObserved is 0)
        {
            signals.Add(new("warn", "No batch AOS instance observed."));
        }

        if (recentErrors.Count > 0)
        {
            var latest = recentErrors.OrderByDescending(e => e.FailedAt).First();
            signals.Add(new("warn", $"{recentErrors.Count} failed operation(s) in the last 30 days. Latest: {latest.OperationType} ({latest.ErrorCode})."));
        }

        if (string.Equals(linkType, "Linked", StringComparison.OrdinalIgnoreCase))
        {
            signals.Add(new("info", "Managed in Lifecycle Services. Migrate it to manage lifecycle operations here."));
        }

        if (nextUpdate?.ScheduledTime is { } when && when > now && when - now < TimeSpan.FromDays(7))
        {
            signals.Add(new("info", $"Service update scheduled {when:MMM d, HH:mm} UTC."));
        }

        if (signals.Count == 0 || signals.All(s => s.Level == "info"))
        {
            signals.Insert(0, new("good", "Running, all AOS instances observed, no recent operation errors."));
            return (Healthy, signals);
        }

        return (Attention, signals);
    }
}
