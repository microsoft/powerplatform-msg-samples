using System.Net.Http.Headers;
using System.Text.Json;
using FnoAlmDashboard.Contracts;
using Microsoft.Extensions.Caching.Memory;

namespace FnoAlmDashboard.Services;

/// <summary>
/// Reads the Finance and Operations package history that pac package deploy --package-type erp writes to
/// Dataverse (msprov_fnopackages): what was actually deployed to an environment, independent of Azure DevOps.
/// </summary>
public sealed class DataverseService(DashboardSession session, IHttpClientFactory httpClientFactory, IMemoryCache cache)
{
    private const string FormattedValue = "@OData.Community.Display.V1.FormattedValue";

    public Task<IReadOnlyList<PackageRecord>> GetPackagesAsync(string dataverseUrl, CancellationToken cancellationToken) =>
        GetPackagesAsync(dataverseUrl, session.GetTokenAsync, cancellationToken);

    /// <summary>Package history with a caller-supplied token, such as a connected tenant's delegated token.</summary>
    public async Task<IReadOnlyList<PackageRecord>> GetPackagesAsync(string dataverseUrl, Func<string, CancellationToken, Task<string>> getToken, CancellationToken cancellationToken)
    {
        var baseUrl = dataverseUrl.TrimEnd('/');
        var key = $"dv:packages:{baseUrl}";
        if (cache.TryGetValue(key, out IReadOnlyList<PackageRecord>? cached) && cached is not null)
        {
            return cached;
        }

        var token = await getToken($"{baseUrl}/.default", cancellationToken);
        using var request = new HttpRequestMessage(HttpMethod.Get,
            $"{baseUrl}/api/data/v9.2/msprov_fnopackages?$top=15&$orderby=createdon desc" +
            "&$select=msprov_name,statuscode,msprov_packagetype,msprov_buildtype,createdon,modifiedon,msprov_asyncoperationid,_createdby_value");
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        request.Headers.Add("Prefer", "odata.include-annotations=\"OData.Community.Display.V1.FormattedValue\"");
        request.Headers.Add("OData-MaxVersion", "4.0");
        request.Headers.Add("OData-Version", "4.0");

        using var response = await httpClientFactory.CreateClient("dataverse").SendAsync(request, cancellationToken);
        if (!response.IsSuccessStatusCode)
        {
            throw new HttpRequestException(
                response.StatusCode == System.Net.HttpStatusCode.NotFound
                    ? "This environment has no Finance and Operations package history (msprov_fnopackages)."
                    : $"Dataverse returned HTTP {(int)response.StatusCode} for the package history.",
                null,
                response.StatusCode);
        }

        await using var stream = await response.Content.ReadAsStreamAsync(cancellationToken);
        using var document = await JsonDocument.ParseAsync(stream, cancellationToken: cancellationToken);
        var records = document.RootElement.GetProperty("value").EnumerateArray().Select(row => new PackageRecord(
            Text(row, "msprov_name") ?? "package",
            Text(row, "statuscode" + FormattedValue) ?? Text(row, "statuscode") ?? "Unknown",
            Text(row, "msprov_packagetype" + FormattedValue),
            Text(row, "msprov_buildtype" + FormattedValue),
            Date(row, "createdon"),
            Date(row, "modifiedon"),
            Text(row, "_createdby_value" + FormattedValue),
            Text(row, "msprov_asyncoperationid"))).ToList();

        cache.Set(key, (IReadOnlyList<PackageRecord>)records, TimeSpan.FromSeconds(30));
        return records;
    }

    private static string? Text(JsonElement row, string name) =>
        row.TryGetProperty(name, out var value) && value.ValueKind != JsonValueKind.Null
            ? value.ValueKind == JsonValueKind.String ? value.GetString() : value.ToString()
            : null;

    private static DateTimeOffset? Date(JsonElement row, string name) =>
        Text(row, name) is { } text && DateTimeOffset.TryParse(text, out var value) ? value : null;
}
