using System.Text;
using System.Text.RegularExpressions;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Pure helpers for cross-tenant release targets: stage keys, the key=value descriptions stored on Azure DevOps
/// environments and service connections, and the dashboard-managed block of stages in fno-release.yml.
/// </summary>
public static partial class ReleaseTargetYaml
{
    public const string ManagedBy = "fno-alm-dashboard";
    private const string StartMarker = "# >>> fno-alm-dashboard targets >>>";
    private const string EndMarker = "# <<< fno-alm-dashboard targets <<<";

    /// <summary>A stage-safe key from an environment name, such as contosofinops-use to ContosofinopsUse, unique among existing keys.</summary>
    public static string KeyFor(string environmentName, IEnumerable<string> existingKeys)
    {
        var key = string.Concat(NonAlphanumeric().Split(environmentName ?? string.Empty)
            .Where(part => part.Length > 0)
            .Select(part => char.ToUpperInvariant(part[0]) + part[1..]));
        if (key.Length == 0 || !char.IsAsciiLetter(key[0]))
        {
            key = "Env" + key;
        }

        if (key.Length > 30)
        {
            key = key[..30];
        }

        var taken = new HashSet<string>(existingKeys, StringComparer.OrdinalIgnoreCase);
        var candidate = key;
        for (var n = 2; taken.Contains(candidate); n++)
        {
            candidate = $"{key}{n}";
        }

        return candidate;
    }

    public static string Describe(IEnumerable<KeyValuePair<string, string?>> values) =>
        string.Join("; ", values.Where(v => !string.IsNullOrWhiteSpace(v.Value)).Select(v => $"{v.Key}={Clean(v.Value!)}"));

    public static Dictionary<string, string> Parse(string? description)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var part in (description ?? string.Empty).Split(';', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
        {
            var equals = part.IndexOf('=');
            if (equals > 0)
            {
                result[part[..equals].Trim()] = part[(equals + 1)..].Trim();
            }
        }

        return result;
    }

    public static bool IsManaged(string? description) =>
        Parse(description).TryGetValue("managedBy", out var value) && value == ManagedBy;

    /// <summary>
    /// Dashboard-added targets from Azure DevOps environments whose description says managedBy=fno-alm-dashboard,
    /// in the order they were added (environment ID).
    /// </summary>
    public static IReadOnlyList<ReleaseTarget> ManagedTargets(IEnumerable<(int Id, string Name, string Description)> environments)
    {
        var managed = environments
            .Select(e => (e.Id, e.Name, Values: Parse(e.Description)))
            .Where(e => e.Values.GetValueOrDefault("managedBy") == ManagedBy && e.Values.ContainsKey("key"))
            .ToList();

        return managed
            .Where(e => e.Values.GetValueOrDefault("role") == "deploy")
            .OrderBy(e => e.Id)
            .Select(deploy =>
            {
                var values = deploy.Values;
                var key = values["key"];
                var signoff = managed.FirstOrDefault(e => e.Values.GetValueOrDefault("role") == "signoff" &&
                                                          string.Equals(e.Values["key"], key, StringComparison.OrdinalIgnoreCase));
                var domain = values.GetValueOrDefault("tenant");
                return new ReleaseTarget
                {
                    Key = key,
                    DisplayName = domain?.Split('.')[0] ?? key,
                    PowerPlatformEnvironmentId = values.GetValueOrDefault("ppEnvironmentId") ?? string.Empty,
                    DeployEnvironment = deploy.Name,
                    SignoffEnvironment = signoff.Name ?? $"FnO-{key}-Signoff",
                    Managed = true,
                    TenantId = values.GetValueOrDefault("tenantId"),
                    TenantDomain = domain,
                    EnvironmentName = values.GetValueOrDefault("environment"),
                    EnvironmentUrl = values.GetValueOrDefault("url"),
                    ServiceConnectionId = values.GetValueOrDefault("serviceConnectionId"),
                    DeployEnvironmentId = deploy.Id,
                    SignoffEnvironmentId = signoff.Name is null ? null : signoff.Id
                };
            })
            .ToList();
    }

    /// <summary>
    /// Rewrites the dashboard-managed block of the release pipeline so it holds exactly these targets, chained
    /// after <paramref name="afterKey"/> (the last configured lane) in order. Everything outside the block is kept.
    /// </summary>
    public static string WithTargets(string yaml, IReadOnlyList<ReleaseTarget> targets, string afterKey)
    {
        var newline = yaml.Contains("\r\n", StringComparison.Ordinal) ? "\r\n" : "\n";
        var lines = yaml.Replace("\r\n", "\n", StringComparison.Ordinal).Split('\n').ToList();
        var start = lines.FindIndex(l => l.Trim() == StartMarker);
        var end = lines.FindIndex(l => l.Trim() == EndMarker);
        if (start < 0 || end < start)
        {
            while (lines.Count > 0 && lines[^1].Trim().Length == 0)
            {
                lines.RemoveAt(lines.Count - 1);
            }

            lines.Add(string.Empty);
            lines.Add($"  {StartMarker}");
            lines.Add($"  {EndMarker}");
            lines.Add(string.Empty);
            start = lines.Count - 3;
            end = lines.Count - 2;
        }

        var indent = lines[start][..(lines[start].Length - lines[start].TrimStart().Length)];
        var block = new List<string>();
        var previous = afterKey;
        foreach (var target in targets)
        {
            block.AddRange(StageLines(target, previous).Select(line => indent + line));
            previous = target.Key;
        }

        lines.RemoveRange(start + 1, end - start - 1);
        lines.InsertRange(start + 1, block);
        return string.Join(newline, lines);
    }

    /// <summary>Keys of the stages currently inside the managed block, for drift checks.</summary>
    public static IReadOnlyList<string> KeysInBlock(string yaml)
    {
        var lines = yaml.Replace("\r\n", "\n", StringComparison.Ordinal).Split('\n');
        var start = Array.FindIndex(lines, l => l.Trim() == StartMarker);
        var end = Array.FindIndex(lines, l => l.Trim() == EndMarker);
        if (start < 0 || end < start)
        {
            return [];
        }

        return lines[(start + 1)..end]
            .Select(l => StageName().Match(l))
            .Where(m => m.Success)
            .Select(m => m.Groups[1].Value)
            .ToList();
    }

    private static IEnumerable<string> StageLines(ReleaseTarget target, string previousKey)
    {
        var label = $"{target.EnvironmentName ?? target.Key} ({target.DisplayName})";
        return
        [
            $"# Cross-tenant: {Clean(target.EnvironmentName ?? target.Key)} in {Clean(target.TenantDomain ?? target.TenantId ?? "another tenant")}",
            "- template: templates/deploy-stage.yml",
            "  parameters:",
            $"    name: {target.Key}",
            $"    displayName: {Quote(label)}",
            $"    adoEnvironment: {target.DeployEnvironment}",
            $"    signoffEnvironment: {target.SignoffEnvironment}",
            $"    environmentUrl: {Quote(target.EnvironmentUrl ?? string.Empty)}",
            $"    environmentId: {Quote(target.PowerPlatformEnvironmentId)}",
            $"    serviceConnectionId: {Quote(target.ServiceConnectionId ?? string.Empty)}",
            $"    tenantId: {Quote(target.TenantId ?? string.Empty)}",
            $"    dependsOn: [Signoff_{previousKey}]",
            "    agentPool: ${{ parameters.agentPool }}",
            "    localPacPath: ${{ parameters.localPacPath }}",
            "    pacVersion: ${{ parameters.pacVersion }}",
            "    releaseType: ${{ parameters.releaseType }}",
            "    maxWaitMinutes: ${{ parameters.maxWaitMinutes }}"
        ];
    }

    private static string Quote(string value) => $"'{Clean(value).Replace("'", "''", StringComparison.Ordinal)}'";

    private static string Clean(string value)
    {
        var builder = new StringBuilder(value.Length);
        foreach (var c in value)
        {
            builder.Append(c is ';' or '=' or '\r' or '\n' || char.IsControl(c) ? ' ' : c);
        }

        return builder.ToString().Trim();
    }

    [GeneratedRegex("[^A-Za-z0-9]+")]
    private static partial Regex NonAlphanumeric();

    [GeneratedRegex(@"^\s*name:\s*([A-Za-z][A-Za-z0-9]*)\s*$")]
    private static partial Regex StageName();
}
