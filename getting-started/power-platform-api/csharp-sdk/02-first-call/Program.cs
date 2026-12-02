using Microsoft.PowerPlatform.Management;

var client = CreateClient(args);

// GET https://api.powerplatform.com/environmentmanagement/environments?api-version=2024-10-01&$top=10
var environments = await client.Environmentmanagement.Environments.GetAsync(config =>
{
    config.QueryParameters.ApiVersion = "2024-10-01";
    config.QueryParameters.Top = 10;
});

foreach (var environment in environments?.Value ?? [])
{
    Console.WriteLine($"{environment.DisplayName,-36} {environment.Type,-13} {environment.Geo}");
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
