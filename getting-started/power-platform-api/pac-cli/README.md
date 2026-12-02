# Get started with the Power Platform CLI

[![NuGet version](https://img.shields.io/nuget/v/Microsoft.PowerApps.CLI.Tool?label=NuGet&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerApps.CLI.Tool)
[![NuGet downloads](https://img.shields.io/nuget/dt/Microsoft.PowerApps.CLI.Tool?label=downloads&logo=nuget)](https://www.nuget.org/packages/Microsoft.PowerApps.CLI.Tool)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](../../../LICENSE)

The [Power Platform CLI](https://learn.microsoft.com/power-platform/developer/cli/introduction) (`pac`) includes command groups generated from the Power Platform API,
such as `pac environment-management`, `pac governance`, and `pac authorization`.

| Step | What you'll do |
| --- | --- |
| [01-authenticate](01-authenticate/README.md) | Create an auth profile, interactively or as a service principal |
| [02-first-call](02-first-call/README.md) | List the environments you can see |
| [03-paging-and-errors](03-paging-and-errors/README.md) | Page through results and handle errors in scripts |
| [04-long-running-operations](04-long-running-operations/README.md) | Track an environment's lifecycle operations |

## Prerequisites

- Install the Power Platform CLI. The cross-platform way is the .NET tool from NuGet:

  ```powershell
  dotnet tool install --global Microsoft.PowerApps.CLI.Tool
  dotnet tool update --global Microsoft.PowerApps.CLI.Tool   # to update later
  ```

  For other options, such as the Windows installer or Visual Studio Code extension, see [Install the Power Platform CLI](https://learn.microsoft.com/power-platform/developer/cli/introduction#install-microsoft-power-platform-cli).
- For service principals: an app registration from [Before you start](../README.md#before-you-start)

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.
