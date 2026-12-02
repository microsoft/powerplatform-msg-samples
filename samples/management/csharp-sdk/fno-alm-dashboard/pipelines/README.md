# Finance and operations build and release pipelines

Two Azure Pipelines compile X++ models into a Power Platform unified package and promote it
Test → Pre-production → Production. Every Finance and operations step is a PowerShell wrapper around the
Power Platform CLI in [`../scripts/FnoAlm.psm1`](../scripts/FnoAlm.psm1). Authentication uses workload identity
federation service connections, so there are no secrets.

The [ALM dashboard](../README.md) reads these pipelines to show where each build is deployed and to let approvers
sign off.

| Pipeline | File | What it does |
| --- | --- | --- |
| **FnO-Build** | [`fno-build.yml`](fno-build.yml) | Installs the Power Platform CLI (.NET Framework build), restores the X++ compiler and reference packages for the target Finance and operations version, registers them as an X++ SDK, runs `pac package compile --package-type erp`, and publishes the `UnifiedPackage` artifact with a `build-manifest.json` |
| **FnO-Release** | [`fno-release.yml`](fno-release.yml) | For each environment: `pac package deploy --package-type erp`, a verify job (Dataverse async operation plus the Power Platform API Finance and operations version), and a post-deployment sign-off stage before the next environment starts |

## Set up

1. **Repository layout.** Copy this folder and `scripts/` into your X++ repository under `fno-alm/`:

   ```text
   .erp/xpp.json
   fno-alm/pipelines/   (this folder)
   fno-alm/scripts/FnoAlm.psm1
   <your X++ metadata folder>/
   ```

   `.erp/xpp.json` lists the models to build and where their metadata lives:

   ```json
   {
     "models": [ "ContosoExtensions" ],
     "sourceRoot": "./XppMetadata"
   }
   ```

2. **Build tools.** Install the [Microsoft Power Platform Build Tools](https://learn.microsoft.com/power-platform/alm/devops-build-tools)
   extension in your Azure DevOps organization. The pipelines use its service connection type.
3. **Service connections.** Create `PowerPlatform-Test`, `PowerPlatform-Preprod`, and `PowerPlatform-Prod` Power
   Platform service connections with workload identity federation, using the deploy app. See
   [App registrations](../README.md#2-deploy-app-for-the-pipelines).
4. **Environments and approvals.** In **Pipelines** > **Environments**, create `FnO-Test`, `FnO-PreProd`, and `FnO-Prod`
   for the deploy stages, and `FnO-Test-Signoff`, `FnO-PreProd-Signoff`, and `FnO-Prod-Signoff` for sign-off. Add an
   [Approvals check](https://learn.microsoft.com/azure/devops/pipelines/process/approvals) to each `-Signoff` environment.
   Put `ppEnvironmentId=<Power Platform environment ID>` in each environment's description so the dashboard can match
   deployments to environments.
5. **Variables.** Replace every placeholder in [`templates/fno-variables.yml`](templates/fno-variables.yml): tenant ID,
   deploy app ID, and the URL, environment ID, and service connection ID for each environment.
6. **Pipelines.** Create two pipelines from the YAML files and name them **FnO-Build** and **FnO-Release**. The release
   pipeline consumes the build pipeline's artifact by that name.

## X++ build packages

`pac package compile --package-type erp` compiles against an X++ SDK for one Finance and operations version. The build
creates a slim SDK from three NuGet packages instead of the full developer SDK (about 720 MB to download instead of
17 GB):

| Package | Contents |
| --- | --- |
| `Microsoft.Dynamics.AX.Platform.CompilerPackage` | The X++ compiler, label compiler, and best-practice checker |
| `Microsoft.Dynamics.AX.Platform.DevALM.BuildXpp` | Platform reference modules |
| `Microsoft.Dynamics.AX.Application1.DevALM.BuildXpp` | Application reference modules |

Choose where they come from with the `packageSource` parameter of **FnO-Build**:

- **Feed** (default). Push the packages for your target version to an
  [Azure Artifacts feed](https://learn.microsoft.com/azure/devops/artifacts/get-started-nuget), and set `xppFeedUrl` in
  `fno-variables.yml` and `xppPlatformVersion` in `fno-build.yml`. See
  [Build automation that uses Microsoft-hosted agents and Azure Pipelines](https://learn.microsoft.com/dynamics365/fin-ops-core/dev-itpro/dev-tools/hosted-build-automation).
- **DevTools.** Downloads the packages from the Power Platform developer tools service, the source Visual Studio uses
  for *Download Dynamics 365 FnO NuGets for CI/CD*, authorized with a Dataverse token for the Test environment. It
  needs no feed, but it calls a service endpoint that isn't a documented API, so prefer **Feed** for production pipelines.

If your models reference ApplicationSuite or other application modules that aren't in these packages, add the
matching `*.DevALM.BuildXpp` packages to `$script:XppPackages` in `FnoAlm.psm1`.

## Agents

| | Microsoft-hosted (default) | Self-hosted |
| --- | --- | --- |
| Choose with | `agentPool: Azure Pipelines` | `agentPool: Default` (or edit the values to your pool's name) |
| Power Platform CLI | Downloaded from nuget.org each run | `localPacPath` on the agent |
| X++ build packages | Downloaded each run | Cached in the agent's tools folder |
| Long deployments | The deploy job waits 45 minutes, then hands off to monitor jobs (60-minute job limit) | The deploy job waits up to `maxWaitMinutes` |

A Release package runs a full database sync, which can take more than an hour.

## Cross-tenant stages

The ALM dashboard can append environments from other tenants after Production. It writes them between these markers
in `fno-release.yml`, and **Reset demo** empties the block, so keep hand edits outside it:

```yaml
  # >>> fno-alm-dashboard targets >>>
  # <<< fno-alm-dashboard targets <<<
```

See [Optional: environments in other tenants](../README.md#optional-environments-in-other-tenants).
