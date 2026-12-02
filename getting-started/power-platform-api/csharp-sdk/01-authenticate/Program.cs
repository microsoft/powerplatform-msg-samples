using Microsoft.PowerPlatform.Management;

var client = CreateClient(args);

// The SDK signs in on the first call. Ask for a single environment to confirm the token works.
var page = await client.Environmentmanagement.Environments.GetAsync(config =>
{
    config.QueryParameters.ApiVersion = "2024-10-01";
    config.QueryParameters.Top = 1;
});

Console.WriteLine($"Signed in. The Power Platform API returned {page?.Value?.Count ?? 0} environment.");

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
