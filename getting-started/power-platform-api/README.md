# Getting started with the Power Platform API

The [Power Platform API](https://learn.microsoft.com/rest/api/power-platform/) is the single, public API for administering Power Platform:
environments, governance policies, security, licensing, and more. The SDKs, the Power Platform CLI, and the
Power Platform for Admins V2 connector are all generated from it, so what you learn here works everywhere.
Read the [programmability overview](https://learn.microsoft.com/power-platform/admin/programmability-extensibility-overview) for the bigger picture.

## Pick your path

| Tool | Best for | Start |
| --- | --- | --- |
| **C# SDK** | .NET apps, services, and Azure Functions | [csharp-sdk](csharp-sdk/README.md) |
| **Python SDK** | Scripts, notebooks, and data work | [python-sdk](python-sdk/README.md) |
| **Power Platform CLI** | Command-line admins and CI/CD pipelines | [pac-cli](pac-cli/README.md) |
| **AdminV2 connector** | Low-code automation in Power Automate and Logic Apps | [adminv2-connector](adminv2-connector/README.md) |

Each path has the same four steps:

| Step | You'll learn to |
| --- | --- |
| **01-authenticate** | Sign in interactively and as a service principal |
| **02-first-call** | List the environments you can see |
| **03-paging-and-errors** | Read every page of results, and handle errors and throttling |
| **04-long-running-operations** | Track lifecycle operations that run in the background |

## Before you start

1. **Register an app in Microsoft Entra ID** (not needed for the AdminV2 connector).
   Follow [Authentication](https://learn.microsoft.com/power-platform/admin/programmability-authentication-v2): create a single-tenant app registration, add the
   `https://login.microsoftonline.com/common/oauth2/nativeclient` redirect URI for interactive sign-in, and add
   the Power Platform API delegated permissions you need. You need the **Application (client) ID** and
   **Directory (tenant) ID**.
2. **Have the right access.** Signed-in users need a Power Platform admin role, or an RBAC role assigned
   through the Power Platform API.

## Three things to know

- **One endpoint.** Call `https://api.powerplatform.com` for everything. To work with one environment, put its ID in the path,
  such as `/environmentmanagement/environments/{environmentId}`. Don't use tenant-specific or
  environment-specific hosts: they aren't public or supported.
- **Delegated permissions for users, RBAC roles for service principals.** The API uses delegated permissions
  for signed-in users. A service principal doesn't use application permissions; instead,
  [assign it an RBAC role](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment) such as Reader or Contributor at the tenant, environment group, or environment scope.
- **Always pass an `api-version`.** These samples use `2024-10-01`. The SDKs and the Power Platform CLI set it for you
  when you don't.

> [!NOTE]
> Samples in this repository are provided as-is, without warranty of any kind, and aren't supported Microsoft products.
> Review and test them before you use them in production.
