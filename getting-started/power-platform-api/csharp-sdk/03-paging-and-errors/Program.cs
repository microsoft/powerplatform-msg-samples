using Microsoft.Kiota.Abstractions;
using Microsoft.PowerPlatform.Management;

var client = CreateClient(args);
const string ApiVersion = "2024-10-01";

// 1. Paging: ask for small pages and follow the next link until it's empty.
var pageNumber = 0;
var total = 0;
var page = await client.Environmentmanagement.Environments.GetAsync(config =>
{
    config.QueryParameters.ApiVersion = ApiVersion;
    config.QueryParameters.Top = 5;
});

while (page is not null)
{
    pageNumber++;
    var count = page.Value?.Count ?? 0;
    total += count;
    Console.WriteLine($"Page {pageNumber}: {count} environment(s)");

    if (string.IsNullOrEmpty(page.OdataNextlink))
    {
        break;
    }

    // The next link is a full URL on https://api.powerplatform.com that already includes the query.
    page = await client.Environmentmanagement.Environments.WithUrl(page.OdataNextlink).GetAsync();
}

Console.WriteLine($"Read {total} environment(s) in {pageNumber} page(s).");

// 2. Errors: the SDK throws ApiException (or a typed subclass) for 4xx and 5xx responses.
Console.WriteLine("Looking up an environment that doesn't exist...");
try
{
    await client.Environmentmanagement.Environments["00000000-0000-0000-0000-000000000000"].GetAsync(config =>
        config.QueryParameters.ApiVersion = ApiVersion);
}
catch (ApiException ex)
{
    Console.WriteLine($"The API returned {ex.ResponseStatusCode}. Check the ID and your permissions.");
}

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
