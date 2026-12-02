# Get started with the C# SDK

[![NuGet version](https://img.shields.io/nuget/v/Microsoft.PowerPlatform.Management?label=NuGet&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerPlatform.Management)
[![NuGet downloads](https://img.shields.io/nuget/dt/Microsoft.PowerPlatform.Management?label=downloads&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerPlatform.Management)
[![.NET](https://img.shields.io/badge/.NET-10.0-512BD4?logo=dotnet)](https://dotnet.microsoft.com/download)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](../../../LICENSE)

Use the [Microsoft.PowerPlatform.Management](https://www.nuget.org/packages/Microsoft.PowerPlatform.Management)
NuGet package to call the Power Platform API from .NET.

| Step | What you'll do |
| --- | --- |
| [01-authenticate](01-authenticate/README.md) | Create a client and sign in, interactively or as a service principal |
| [02-first-call](02-first-call/README.md) | List the environments you can see |
| [03-paging-and-errors](03-paging-and-errors/README.md) | Page through results and handle API errors |
| [04-long-running-operations](04-long-running-operations/README.md) | Track an environment's lifecycle operations |

## Prerequisites

- [.NET 10 SDK](https://dotnet.microsoft.com/download) or later
- An app registration from [Before you start](../README.md#before-you-start)

## Configure once

Every step reads these environment variables:

```powershell
$env:PPAPI_CLIENT_ID = "<application (client) ID>"
# Only for --service-principal:
$env:PPAPI_TENANT_ID = "<directory (tenant) ID>"
$env:PPAPI_CLIENT_SECRET = "<client secret>"   # never commit this
```

Then `cd` into a step folder and run `dotnet run`.

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.
