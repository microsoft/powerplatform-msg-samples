# Finance and operations ALM dashboard

A local web dashboard for your whole Finance and operations fleet: versions, health, and maintenance settings for
every environment you can read, plus each unified package's journey from build to production in Azure DevOps.

![The Fleet page: version spread, health, and maintenance for every Finance and operations environment](media/fleet.png)

| | |
| --- | --- |
| **Area** | Management |
| **Tech** | C# SDK (ASP.NET Core, .NET 10) with Azure DevOps and Dataverse REST APIs |
| **APIs used** | Power Platform API: [Get environments](https://learn.microsoft.com/rest/api/power-platform/environmentmanagement/environments/list-environments-for-user), [Get Finance and operations properties](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-properties/get-fin-ops-properties), [Get](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-maintenance-settings/get-fin-ops-maintenance-settings) and [update](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-maintenance-settings/update-fin-ops-maintenance-settings) maintenance settings, [Get](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-versions/get-fin-ops-versions) and [apply](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-versions/apply-fin-ops-version) versions, [Get operation errors](https://learn.microsoft.com/rest/api/power-platform/dynamics/finance-and-operations-operation-errors/get-fin-ops-operation-errors), role assignments and definitions. [Azure DevOps REST API](https://learn.microsoft.com/rest/api/azure/devops/). Dataverse Web API. |
| **Required permissions** | See [App registrations](#app-registrations) and [Who can do what](#who-can-do-what) |
| **Level** | Advanced |

## What you'll learn

- Build a fleet view of Finance and operations environments with the `Dynamics.Environments[id]` request builders
  of the Power Platform Management SDK
- Gate read and write actions on Power Platform role-based access control (RBAC) at tenant, environment group, and
  environment scope
- Join Power Platform environments to Azure DevOps deployments, approvals, and build artifacts
- Read a unified package's deployment history from Dataverse
- Optionally, extend the view and the release pipeline to environments in other Microsoft Entra tenants

## What's in this folder

| Path | What it is |
| --- | --- |
| [FnoAlmDashboard/](FnoAlmDashboard/) | The dashboard: an ASP.NET Core minimal API and a single-page front end in `wwwroot/` |
| [FnoAlmDashboard.Tests/](FnoAlmDashboard.Tests/) | Unit tests for access rules, fleet health, version math, and pipeline YAML edits |
| [pipelines/](pipelines/README.md) | `FnO-Build` and `FnO-Release` Azure Pipelines that compile X++ into a unified package and deploy it with the Power Platform CLI |
| [scripts/FnoAlm.psm1](scripts/FnoAlm.psm1) | The PowerShell module the pipelines call for every Finance and operations step |

The dashboard works without the pipelines: the **Fleet** and **Access** pages need only the Power Platform API. The
**Releases** page and the deployment sections of an environment's details need the pipelines.

## What it does

| Page | What you see and do | Source |
| --- | --- | --- |
| **Fleet** | Version spread, health, AOS counts, maintenance, next update, and release lane for every Finance and operations environment you can read | `Environmentmanagement.Environments`, `Dynamics.Environments[id].Finopsproperties`, `.Finopsadminsettings`, `.Operationerrors` |
| **Environment details** | Properties, a maintenance editor, available versions with **Apply**, Azure DevOps deployments, unified package history, operation errors, and lifecycle operations | Power Platform API, Dataverse `msprov_fnopackages`, Azure DevOps `environmentdeploymentrecords` |
| **Releases** | `FnO-Build` artifacts and, for the selected build, deploy and sign-off status in each environment, with **Approve** and **Reject** | Azure DevOps builds, `FnO-Release` run timelines, `pipelines/approvals` |
| **Access** | Your role assignments, Microsoft Entra admin roles, and how your access was resolved | `Authorization.RoleAssignments`, `Authorization.RoleDefinitions`, token `wids` claim |
| **Tenants** (optional) | Read-only fleets in other tenants. See [Optional: environments in other tenants](#optional-environments-in-other-tenants). | Power Platform API and Dataverse, with a token for each tenant |

The fleet includes environments that have Finance and operations: unified environments and environments linked to
Finance and operations. Every Power Platform call goes to the global endpoint, `https://api.powerplatform.com`.

![Environment details: properties, maintenance settings, and service updates](media/environment-drawer.png)

![Environment details: Azure DevOps deployments and unified package history from Dataverse](media/environment-deployments.png)

![Releases: one build artifact followed through every environment, with sign-off approvals](media/releases.png)

![Access: role assignments and how access was resolved at sign-in](media/access.png)

## Prerequisites

- [.NET 10 SDK](https://dotnet.microsoft.com/download)
- Finance and operations environments in Power Platform (unified, or linked to Finance and operations)
- Permission to create app registrations in Microsoft Entra ID, or an admin who can create them for you
- For the **Releases** page: an Azure DevOps project with the [pipelines](pipelines/README.md) set up

## App registrations

The dashboard uses delegated sign-in only, so it stores no secrets. Depending on how much you use, you need up to
three app registrations.

| App registration | Needed for | Tenant |
| --- | --- | --- |
| **1. Dashboard app** | Signing in to the dashboard | Your tenant (single tenant) |
| **2. Deploy app** | The pipelines' service connections | Your tenant. Multitenant only for cross-tenant deployments. |
| **3. Multitenant app** | Optional: reading environments in other tenants | Your tenant, set to multitenant |

### 1. Dashboard app (required)

1. In the [Microsoft Entra admin center](https://entra.microsoft.com), go to **App registrations** > **New registration**.
   Name it (for example, *Finance and operations ALM dashboard*) and choose **Accounts in this organizational directory only**.
2. Under **Authentication**, set **Allow public client flows** to **Yes**. The dashboard signs in with the
   [device code flow](https://learn.microsoft.com/entra/identity-platform/v2-oauth2-device-code), so it needs no redirect URI.
3. Under **API permissions**, add these **delegated** permissions, then select **Grant admin consent**:

   | API | Permissions | Used for |
   | --- | --- | --- |
   | Power Platform API | `EnvironmentManagement.Read`, `EnvironmentManagement.Environments.Read`, `EnvironmentManagement.Groups.Read`, `EnvironmentManagement.Settings.Read`, `Authorization.Read`, `Authorization.RoleAssignments.Read`, `ResourceQuery.Resources.Read` | Fleet, details, and access |
   | Power Platform API | `EnvironmentManagement.Write`, `EnvironmentManagement.Settings.ReadWrite` | Saving maintenance settings and applying versions |
   | Dynamics CRM | `user_impersonation` | Unified package history from Dataverse |
   | Azure DevOps | `user_impersonation` | Releases, deployments, and approvals |
   | Microsoft Graph | `User.Read` | Sign-in (added by default) |

   If **Power Platform API** isn't listed under **APIs my organization uses**, follow
   [Authentication](https://learn.microsoft.com/power-platform/admin/programmability-authentication-v2) to add it to your tenant first.
4. Copy the **Application (client) ID** and **Directory (tenant) ID**.

If you leave out the two write permissions, the dashboard still reads everything, but saving maintenance settings
and applying versions fail with an authorization error.

### 2. Deploy app (for the pipelines)

The pipelines deploy as this app through Power Platform service connections that use workload identity federation,
so there are no client secrets.

1. Create a single-tenant app registration. It needs no API permissions or redirect URIs.
2. In Azure DevOps, create one **Power Platform** service connection per environment (`PowerPlatform-Test`,
   `PowerPlatform-Preprod`, `PowerPlatform-Prod`) with **Workload Identity federation**, using this app. Add the
   federated credential that each service connection shows to the app registration. See
   [Microsoft Power Platform Build Tools](https://learn.microsoft.com/power-platform/alm/devops-build-tools).
3. In each target environment, add the app as an
   [application user](https://learn.microsoft.com/power-platform/admin/manage-application-users) with the
   **System Administrator** security role. `pac package deploy` runs as this user.
4. Assign the app the Power Platform **Reader** role at environment, environment group, or tenant scope so the
   verify job can read the deployed version. See
   [Assign an RBAC role](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment).

Put the app's client ID in `pipelines/templates/fno-variables.yml` (`deployAppId`) and in the dashboard's
`AzureDevOps:DeployAppId` setting.

### 3. Multitenant app (optional)

Only needed for [environments in other tenants](#optional-environments-in-other-tenants).

1. Create an app registration with **Accounts in any organizational directory (multitenant)**.
2. Set **Allow public client flows** to **Yes**, and add a **Web** redirect URI of
   `http://127.0.0.1:5117/consent-callback` so the admin consent link can return to the dashboard.
3. Add only **read** delegated permissions: the Power Platform API read permissions from the dashboard app,
   Dynamics CRM `user_impersonation`, and Microsoft Graph `User.Read`.
4. Copy its client ID into `MultiTenant:ClientId`.

## Configure

The dashboard reads `FnoAlmDashboard/appsettings.json`. None of the values are secrets, but the IDs are specific to
your organization, so set them with environment variables instead of committing them:

```powershell
$env:PowerPlatform__TenantId = "<directory (tenant) ID>"
$env:PowerPlatform__ClientId = "<dashboard app client ID>"

# Releases page and deployment history (optional)
$env:AzureDevOps__Organization = "<organization>"
$env:AzureDevOps__Project = "<project>"
$env:AzureDevOps__Repository = "<repository with the pipelines>"
$env:AzureDevOps__DeployAppId = "<deploy app client ID>"
$env:AzureDevOps__Targets__0__PowerPlatformEnvironmentId = "<Test environment ID>"
$env:AzureDevOps__Targets__1__PowerPlatformEnvironmentId = "<Pre-production environment ID>"
$env:AzureDevOps__Targets__2__PowerPlatformEnvironmentId = "<Production environment ID>"

# Environments in other tenants (optional)
$env:MultiTenant__ClientId = "<multitenant app client ID>"
```

The `Targets` list maps each release stage to a Power Platform environment and to the Azure DevOps environments its
`Deploy_<Key>` and `Signoff_<Key>` stages use. Keep it in step with `pipelines/fno-release.yml`.

## Run

```powershell
cd samples/management/csharp-sdk/fno-alm-dashboard/FnoAlmDashboard
dotnet run --launch-profile http
```

Open `http://127.0.0.1:5117` and select **Sign in with Microsoft**. The page shows a device code; enter it at the
link shown and sign in. The dashboard caches the sign-in in your user profile
(`%LOCALAPPDATA%\FnoAlmDashboard\` plus the operating system's token cache), so later runs restore it silently.
**Sign out** removes it.

Run the tests:

```powershell
dotnet test ../FnoAlmDashboard.Tests
```

## Who can do what

Access follows [Power Platform role-based access control](https://learn.microsoft.com/power-platform/admin/programmability-tutorial-rbac-role-assignment).

| To | You need |
| --- | --- |
| See an environment | A role assignment whose permissions include `*`, `*.Read`, or `EnvironmentManagement.*.Read` (for example **Reader**) at tenant, environment group, or environment scope. Environments outside your scopes are hidden and counted. |
| Save maintenance settings or apply a version | A write permission (`*`, `EnvironmentManagement.*`, or the environment or settings write permissions; for example **Contributor**) at a scope that covers the environment |
| See unified package history | Read access to the package table in the environment's Dataverse organization, for example the **System Administrator** security role |
| See releases and deployments | Read access to the Azure DevOps project |
| Approve or reject a sign-off | Be an approver on the sign-off environment's approval check. Azure DevOps enforces its own approver list. |

Global, Power Platform, and Dynamics 365 administrators also get manage rights while **Honor Microsoft Entra admin
roles** is on. Turn it off on the **Access** page to gate actions on Power Platform RBAC only.

## Actions that change things

The dashboard is read-only until you use one of these actions. Each one runs as you.

| Action | What changes | Safeguard |
| --- | --- | --- |
| **Save maintenance** | The environment's Finance and operations maintenance cadence and days | Needs manage rights for the environment |
| **Apply** a version | Starts a Finance and operations service update on the environment | Needs manage rights, and you must type the environment's name to confirm |
| **Approve** or **Reject** | Decides a post-deployment sign-off in Azure DevOps | Azure DevOps checks that you're an approver |
| **Add environment** (cross-tenant) | Creates an Azure DevOps service connection and two environments, and commits a stage to `fno-release.yml` | Needs tenant-wide manage rights. Everything it creates is tagged `managedBy=fno-alm-dashboard`. |
| **Reset demo** (Settings) | Removes every cross-tenant stage, Azure DevOps environment, and service connection the dashboard created, and forgets added tenants | Needs tenant-wide manage rights and a confirmation |

**Reset demo** is meant for demos: it returns the pipeline and Azure DevOps project to their configured state, so you
can show the cross-tenant flow again. It never touches the configured Test, Pre-production, and Production stages.

## Optional: environments in other tenants

Most organizations keep every Finance and operations environment in one tenant and don't need this. If you manage
environments in more than one Microsoft Entra tenant, multitenant mode (preview) lets one dashboard show them all.

### Turn it on

Turning on multitenant mode and adding tenants need tenant-wide manage rights in your home tenant.

1. Set `MultiTenant:ClientId`, then turn on **Multi-tenant mode** in **Settings** (the gear icon). A **Tenants** page appears.
2. Add a tenant by domain or ID. The dashboard shows an **admin consent** link for the multitenant app. An admin in
   that tenant opens it once to approve the app's read-only permissions.
3. Select **Connect** and sign in to that tenant with a device code. Each tenant has its own sign-in and token cache.
4. The tenant's Finance and operations environments appear read-only, with properties, maintenance, versions,
   operation errors, and package history.

### Guardrails

- Only tenants you add can be connected, and every token's tenant ID must match the tenant it was requested for.
- One tenant's token is never used for another tenant.
- Nothing in multitenant mode changes an environment in another tenant.

### Deploy to another tenant

On the **Releases** page, **Add environment** appends an environment
from a connected tenant to the end of `FnO-Release`, after Production. It creates a `PowerPlatform-<Key>` service
connection, `FnO-<Key>` and `FnO-<Key>-Signoff` environments, and a stage inside the `fno-alm-dashboard targets`
block of `fno-release.yml`. Before that stage can deploy:

- The deploy app must be multitenant, and an admin in the other tenant must approve it.
- The deploy app needs an application user in the target environment.
- The deploy app needs a federated credential for the new service connection.

## How it works

- `Program.cs` maps a small JSON API that the page in `wwwroot/` calls. Every endpoint checks sign-in and access first.
- `DashboardSession` signs in with `DeviceCodeCredential` and creates the SDK client with an `HttpClientRequestAdapter` on
  `https://api.powerplatform.com`. The same credential gets tokens for Dataverse and Azure DevOps.
- `AccessEvaluator` turns your role assignments, role definitions, and Microsoft Entra roles into read and manage
  scopes. Tests in `AccessEvaluatorTests` cover the rules.
- `FinOpsFleetService` reads every environment in parallel, and `FleetRules` scores health from its properties,
  maintenance, and recent operation errors.
- `AzureDevOpsService` joins builds, `FnO-Release` run timelines, deployment records, and approvals to the
  configured targets.
- `DataverseService` reads the latest rows of `msprov_fnopackages` from the environment's Dataverse Web API.
- `TenantDirectory` and `ReleaseTargetManager` implement the optional multitenant mode.

## Clean up

- Select **Sign out** to remove the cached sign-in.
- If you added cross-tenant stages, use **Reset demo** in **Settings** to remove them and everything they created.
- Delete the app registrations, service connections, and Azure DevOps environments you created for this sample.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| The app stops at startup with `PowerPlatform:ClientId is required` | Set `PowerPlatform__TenantId` and `PowerPlatform__ClientId`. |
| Sign-in fails with `AADSTS7000218` | Turn on **Allow public client flows** for the dashboard app. |
| No environments appear, or **Hidden by your role assignments** is high | Assign yourself a Power Platform **Reader** role at the right scope, or check the **Access** page. |
| **Save** and **Apply** fail with an authorization error | You need a write role for that environment, and the dashboard app needs the two write permissions. |
| Package history says it can't read Dataverse | Grant admin consent for Dynamics CRM `user_impersonation`, and check your security role in that environment. |
| The **Releases** page shows an Azure DevOps error | Check the `AzureDevOps` settings and that your account can read the project. |

> [!NOTE]
> This sample is provided as-is, without warranty of any kind, and isn't a supported Microsoft product.
