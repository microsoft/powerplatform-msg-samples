using Microsoft.PowerPlatform.Management;

var environmentId = args.FirstOrDefault(a => !a.StartsWith("--"))
    ?? throw new ArgumentException("Pass an environment ID: dotnet run -- <environment ID>");

var client = CreateClient(args);
string? continuationToken = null;

do
{
    // GET https://api.powerplatform.com/environmentmanagement/environments/{id}/operations
    var page = await client.Environmentmanagement.Environments[environmentId].Operations.GetAsync(config =>
    {
        config.QueryParameters.ApiVersion = "2024-10-01";
        config.QueryParameters.Limit = "10";
        config.QueryParameters.ContinuationToken = continuationToken;
    });

    foreach (var operation in page?.Collection ?? [])
    {
        var end = operation.EndTime?.ToString("yyyy-MM-dd HH:mm") ?? "(in progress)";
        Console.WriteLine($"{operation.Name,-14} {operation.Status,-11} {operation.StartTime:yyyy-MM-dd HH:mm} → {end}");
    }

    continuationToken = page?.ContinuationToken;
}
while (!string.IsNullOrEmpty(continuationToken));

// Creates a Power Platform API client.
// Interactive sign-in by default; pass --service-principal to use a client secret.
static ServiceClient CreateClient(string[] args)
{
    var clientId = Required("PPAPI_CLIENT_ID");
    var factory = new ServiceClientFactory();

    if (args.Contains("--service-principal"))
    {
        return factory.CreateConfidential(
            tenantId: Required("PPAPI_TENANT_ID"),
            entraClientId: clientId,
            clientSecret: Required("PPAPI_CLIENT_SECRET"));
    }

    // Opens a browser window for sign-in. Calls go to the global endpoint, https://api.powerplatform.com.
    return factory.Create(clientId);
}

static string Required(string name) =>
    Environment.GetEnvironmentVariable(name)
    ?? throw new InvalidOperationException($"Set the {name} environment variable. See the README.");
