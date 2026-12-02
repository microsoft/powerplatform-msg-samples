# Dataverse migration diagnostics

A read-only collector that inventories a Dataverse environment created with the **Standard** schema type, so you and
Microsoft can plan its move to a new environment with the **Full** schema type. It never changes Dataverse records or
metadata.

| | |
| --- | --- |
| **Area** | Management |
| **Tech** | PowerShell (Windows PowerShell 5.1 or PowerShell 7) and the Power Platform CLI |
| **APIs used** | [Dataverse Web API](https://learn.microsoft.com/power-apps/developer/data-platform/webapi/overview) (read only), Power Platform API resource query through `pac resource-query` (optional) |
| **Required permissions** | **System Administrator** in the Dataverse environment. Optional: Power Platform admin, for the app, flow, and agent inventory. |
| **Level** | Beginner |
| **Version** | 1.4.1 |

Use it to scope a Standard-to-Full schema migration: what you have, what's custom, and what needs attention. To run the migration itself, use the
[Dataverse migration toolkit](../dataverse-migration-toolkit/README.md).

## Download

Download `dataverse-migration-diagnostics-v1.4.1.zip` from this repository's
[Releases](https://github.com/microsoft/powerplatform-msg-samples/releases), and extract it to a folder. Or copy this
folder.

## Run it

1. Install the [Power Platform CLI](https://aka.ms/PowerAppsCLI).
2. Make sure it has an authentication profile for the Dataverse environment. If needed, open a command prompt and run:

   ```cmd
   pac auth create --name MigrationDiagnostic --environment https://YOUR-ORG.crm.dynamics.com
   ```

3. Double-click `Run-Diagnostics.cmd`.
4. The collector lists the Power Platform CLI profiles on the computer. Press **Enter** to use the active profile
   (marked with `*`), or type another profile's index.
5. Confirm the environment name and URL.
6. The collector finds the Microsoft Entra tenant from the profile. If it can't, it tries the Dataverse sign-in
   challenge, then asks you for the tenant ID, then falls back to organization discovery.
7. Complete the one-time device-code sign-in with the account the profile uses. By default the collector signs in with
   the Power Platform CLI's public client app and keeps the token in memory only.
8. Wait for collection to finish. Large environments can take several minutes. The collector creates a folder and a
   ZIP file on your desktop.
9. Open `report.html` to plan your migration. If you share the ZIP with anyone, such as your implementation partner, review
   every file first.

## If it doesn't start or stops early

Run `Run-Diagnostics.cmd preflight` (or the script with `-Preflight`). It checks the computer without collecting
anything: PowerShell version and language mode, execution policy, modules, the Power Platform CLI, the temp folder,
and HTTPS to Microsoft Entra sign-in. Add `-EnvironmentUrl https://YOUR-ORG.crm.dynamics.com` to check the environment
too. It saves `Dataverse-Diagnostics-Preflight-<time>.txt` on the desktop, which lists what to fix for every line that says FAIL.

Common causes on locked-down computers:

| Symptom | Cause and fix |
| --- | --- |
| `Get-FileHash is not recognized` | Windows PowerShell started from a PowerShell 7 window loads PowerShell 7's modules. Version 1.4 uses Windows PowerShell's own modules and doesn't need `Get-FileHash`, `Import-PowerShellDataFile`, or `Compress-Archive`. |
| PowerShell refuses to run a downloaded file | `Run-Diagnostics.cmd` unblocks its own files. If you run the script directly: `Get-ChildItem <folder> \| Unblock-File` |
| Exit code 3, Constrained Language mode | AppLocker or Windows Defender Application Control is enforcing it. The collector stops and changes nothing; it won't try to get around the policy. Ask IT to allow the script (file-hash or publisher rule, or a signature the policy trusts), or run it on another computer that can reach the environment. |
| Error 53003 at sign-in | Conditional Access blocks the Microsoft public client. See [Use your own app registration](#use-your-own-app-registration). |

If collection finishes but the manifest or ZIP can't be created, the collector says so and keeps every file in the
output folder. Zip that folder yourself if you need one file.

## What it collects

- Environment and organization identifiers, Dataverse version, and schema type
- Table metadata and approximate record counts from a snapshot taken within 24 hours
- Custom tables, columns, relationships, choices, keys, solutions, and components
- Environment variable definitions and safe or redacted values
- Users and application users, Microsoft Entra object IDs, teams, business units, roles, and assignments
- Organization locale and time zone settings, and transaction currencies
- Model-driven apps, canvas apps, workflows and flows, agents, and connections
- Plug-in assemblies, types, and steps, custom APIs, service endpoints, and web resources
- Virtual tables, Finance and operations virtual entity solutions, and integration table signals
- A collection status file, SHA-256 manifest, HTML report, and ZIP bundle

If you're a Power Platform admin, the collector also uses the Power Platform API's resource query (preview) to list
apps, flows, and agents. If that's unavailable, it continues with its Dataverse inventories. Skip it with
`-SkipInventoryApi`.

## What it doesn't collect

- Business records from your tables
- OAuth access tokens, passwords, client secrets, or Key Vault secret values
- Plug-in binaries, web resource content, solution exports, or data exports

## Privacy

The output can contain personal data and confidential configuration metadata, including names, email addresses, user
IDs, endpoint names, and non-secret environment variable values. Secret-type and credential-like values are redacted by
default. Review the ZIP before you share it with anyone.

## Advanced options

Run the script from PowerShell to use these switches:

```powershell
.\Collect-DataverseMigrationDiagnostics.ps1 -AuthProfileIndex 2
.\Collect-DataverseMigrationDiagnostics.ps1 -TenantId 00000000-0000-0000-0000-000000000000
.\Collect-DataverseMigrationDiagnostics.ps1 -ClientId 11111111-1111-1111-1111-111111111111
.\Collect-DataverseMigrationDiagnostics.ps1 -SkipInventoryApi
.\Collect-DataverseMigrationDiagnostics.ps1 -SkipRecordCounts
.\Collect-DataverseMigrationDiagnostics.ps1 -ExcludePersonalData
.\Collect-DataverseMigrationDiagnostics.ps1 -Preflight -EnvironmentUrl https://YOUR-ORG.crm.dynamics.com
```

Use `-IncludePotentialSecrets` only after you've reviewed what it exports. Secret-type variables are never exported:

```powershell
.\Collect-DataverseMigrationDiagnostics.ps1 -IncludePotentialSecrets
```

For unattended runs, set the profile index and output folder:

```powershell
.\Collect-DataverseMigrationDiagnostics.ps1 `
  -AuthProfileIndex 2 `
  -TenantId 00000000-0000-0000-0000-000000000000 `
  -ClientId 11111111-1111-1111-1111-111111111111 `
  -OutputDirectory C:\Temp\Dataverse-Diagnostics `
  -NonInteractive
```

The collector finds the tenant in this order: the `-TenantId` parameter, the selected Power Platform CLI profile, the
Dataverse `WWW-Authenticate` challenge, a prompt (interactive runs only), and Microsoft Entra organization discovery.

## Use your own app registration

If your tenant blocks Microsoft's public client apps, an admin can create a single-tenant app registration instead:

1. Register an application in your tenant.
2. Under **Authentication**, set **Allow public client flows** to **Yes**.
3. Under **API permissions**, add the Dynamics CRM delegated permission `user_impersonation`.
4. Grant admin consent for the tenant.
5. Don't create a client secret or certificate. The collector signs in with the device code flow as the signed-in user.
6. Run the collector with the application ID and tenant ID:

   ```powershell
   .\Collect-DataverseMigrationDiagnostics.ps1 -ClientId <application-client-id> -TenantId <tenant-id>
   ```

The permission doesn't grant Dataverse data access by itself. The signed-in user still needs the Dataverse security
roles the collector requires (System Administrator is recommended).

## Changes

| Version | Changes |
| --- | --- |
| 1.4.1 | Messages no longer ask you to send files to Microsoft. The preflight hint, the HTML report's schema-type note, and the bundle's READ-ME-FIRST.txt now say what to fix, or to review the files before you share them with anyone. |
| 1.4.0 | Works on locked-down and damaged PowerShell installs, or says exactly why it can't: no longer needs `Get-FileHash`, `Import-PowerShellDataFile`, or `Compress-Archive`; uses Windows PowerShell's own modules when PowerShell 7's are on `PSModulePath`; loads core modules itself when autoloading is off; stops clearly in Constrained Language mode. New `-Preflight` check. A manifest or ZIP failure no longer discards a finished collection. |

> [!NOTE]
> This sample is provided as-is, without warranty of any kind, and isn't a supported Microsoft product.
