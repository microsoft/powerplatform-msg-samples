# Dataverse migration toolkit: Standard to Full schema

Moves customizations, security, and data from a Dataverse organization created with the **Standard** schema type (for
example, one linked to Finance and operations through Lifecycle Services) to a new organization with the **Full**
schema type. It then keeps the target in step with the source until cutover.

Everything is in one script, `Invoke-DataverseMigration.ps1`, driven by one settings file.

| | |
| --- | --- |
| **Area** | Management |
| **Tech** | PowerShell 7.4 or later (some phases also run in Windows PowerShell 5.1) and the Power Platform CLI |
| **APIs used** | [Dataverse Web API](https://learn.microsoft.com/power-apps/developer/data-platform/webapi/overview), Power Platform CLI solution commands, Power Platform admin API (adding users to the target) |
| **Required permissions** | **System Administrator** in both environments, with the *Bypass custom business logic* privilege |
| **Level** | Advanced |
| **Version** | 1.5.2 |

Before you start, run the [Dataverse migration diagnostics](../dataverse-migration-diagnostics/README.md) to inventory
the source environment.

## Get the files

Copy the files in this folder to a folder on your computer. Or download the repository (**Code** > **Download ZIP**)
and use this folder.

## Requirements

- PowerShell 7.4 or later. **Preflight**, **Init**, and **SupportBundle** also run in Windows PowerShell 5.1. Started
  from Windows PowerShell, the other phases switch to PowerShell 7.4 or later by themselves if it's installed or in a
  `pwsh` folder next to the script. See [Locked-down computers](#locked-down-computers).
- The [Power Platform CLI](https://aka.ms/PowerAppsCLI) with an authentication profile that can reach both
  environments (`pac auth create`).
- An account that's System Administrator in both environments.

Sign-in is one device-code prompt per run, reused for every step of that run. For unattended runs, pass
`-TokenCommand "<command that prints a token for {resource}>"`.

## Quick start

```powershell
.\Invoke-DataverseMigration.ps1 -Phase Preflight     # checks this computer and both orgs; changes nothing
.\Invoke-DataverseMigration.ps1 -Phase Init          # writes migration.config.psd1; fill in the environments
.\Invoke-DataverseMigration.ps1 -Phase Dependencies  # what the target needs first (managed solutions); changes nothing
.\Invoke-DataverseMigration.ps1 -Phase Prepare       # dependencies, settings, packaging, deploy, security, coverage
.\Invoke-DataverseMigration.ps1 -Phase Sync -DryRun  # what would change; writes nothing
.\Invoke-DataverseMigration.ps1 -Phase Sync          # initial load + reconciliation
.\Invoke-DataverseMigration.ps1 -Phase Sync          # every true-up (nightly, then hourly)
.\Invoke-DataverseMigration.ps1 -Phase Cutover       # cutover day (see Cutover)
.\Invoke-DataverseMigration.ps1 -Phase VirtualTables # after Microsoft relinks Finance and operations to the target
```

## What gets migrated

Nothing is hard-coded. Every run looks at the source again, so customizations created after you filled in the
settings file are picked up without editing it.

| Scope | What's included |
| --- | --- |
| **Your solutions** | Every unmanaged, visible solution except Default and the transport solutions. Everything in them is packaged, and they're recreated in the target with the same publisher, unique name, version, and components. |
| **Your publishers** | The publishers of your solutions, plus the organization's default publishers (Default Publisher, CDS Default Publisher), plus any listed in `Publishers` (by unique name, display name, or prefix, for publishers that own no unmanaged solution). Microsoft publishers never count. You don't need to migrate one publisher at a time: every run covers all of them together. |
| **Transport** | `PublisherUniqueName` (optional; default: the organization's Default Publisher) only owns the three transport solutions. It doesn't limit what's migrated. |
| **Needed by them** | Whatever the packaged components depend on. See [Dependencies](#dependencies). |
| **Your prefixes** | Your publishers' prefixes (plus `Prefixes`). Tables, choices, web resources, canvas and model-driven apps, connection references, and environment variables with these prefixes are packaged even if they aren't in a solution; so are your columns, relationships, forms, views, and charts on Microsoft tables. Custom tables with these prefixes (plus `TablePrefixes`) are copied by **Sync**. |
| **Always** | Unmanaged (custom) security roles, and unmanaged cloud flows, classic workflows, actions, business rules, and business process flows. |

`customization-scope.csv` lists every publisher in the source and whether (and why) it counts as yours.

### Coverage report

**Prepare** and **Package** write `customization-coverage-<time>.csv`; **Sync**, **Compare**, and **Cutover** write
`reconciliation-<time>\coverage.csv`. It lists everything in the source that should reach the target but hasn't yet,
with what to do:

| Status | Meaning and fix |
| --- | --- |
| not packaged | New since the last **Prepare**: run `-Phase Prepare`. |
| not in target | Packaged but not deployed, a managed solution the target doesn't have (add its .zip to `VendorZips`), or one of your solutions (or a component in it) missing in the target. |
| not included | Found but not taken on its own: a component with the prefix of a publisher that isn't yours, or a plug-in assembly or custom API outside your solutions. Add it to one of your solutions, or exclude it. |
| data not copied | A custom table of yours that isn't in the data scope, or a table in scope that isn't in the target yet. |

Any of these, and any source column the target doesn't have (other than lookups left out on purpose, see
[Ignoring a solution](#ignoring-a-solution)), makes the cutover GO/NO-GO gate say NO-GO. To leave something out on
purpose, use `ExcludeSolutions`, `ExcludePrefixes`, `ExcludeComponents` (name or ID from the report; IDs with or without
braces), `FlowNameExclude`, or `ExcludeTables`. Excluded items stay in the report, marked not blocking. An
`ExcludeComponents` or `ExcludeTables` entry that matches nothing (a typo, or a display name instead of the logical
name) is logged as a warning, and as "no match" in `dependency-report.csv`. Lists in the settings file are taken as
written, so flow names that contain commas work in `FlowNameExclude`. To leave a whole solution out, managed or
unmanaged, list it in `IgnoreSolutions` (see [Ignoring a solution](#ignoring-a-solution)).

`DiscoverCustomizations = $false` turns discovery off and uses only `Prefixes` and `TablePrefixes` (v1.2 behavior).
The coverage report still lists what that leaves out.

### Ignoring a solution

`IgnoreSolutions = @('ContosoConnector')` leaves that solution out of the migration completely:

- Every component it owns is left out, even with one of your prefixes, and so are the columns, relationships, forms,
  views, and charts of its tables (including unmanaged ones added on top of a managed solution). Components it only
  references stay in scope, for example a Microsoft or partner table it customizes. Which solution owns a component
  comes from Dataverse's base-solution data (patches count as their parent); without it, an ignored solution owns a
  component only if no other managed solution has it.
- The rows of its tables aren't copied by **Sync** (even if they're listed in `Tables` or `-Tables`).
- It isn't recreated in the target (unmanaged) or required there (managed): no `VendorZips` entry is needed.
- Everything left out is in the packaging and coverage reports with status "ignored" (not blocking).
- Lookups and relationships on tables that *do* move that point at its tables are left out too, because the import
  can't create a lookup to a table the target doesn't have. So are the form fields, subgrids, quick views, navigation
  links, and view columns that use them. They're listed in `left-out-references.csv` and removed from the exported copy
  before the import. The source isn't changed, and **Sync** doesn't copy those lookup columns.

`ExcludeSolutions` is narrower: the solution isn't recreated and its publisher doesn't count as yours because of it,
but components with your prefixes in it are still packaged.

Ignoring a solution doesn't remove everything other components need from it. If something else that *is* migrated
needs one of its components (a flow, business rule, calculated column, key, or chart that uses one of the left-out
lookups, or one of its tables), `-Phase Dependencies` reports it as BLOCKING, by name, unless the target already has a
solution with the same unique name. Then either also leave out what needs it (`ExcludeComponents` or
`FlowNameExclude`), put that solution in the target first (its managed .zip, or an unmanaged copy, imported however
you like), or take it out of `IgnoreSolutions`. Tables left out with `ExcludeComponents` or `ExcludePrefixes` are
treated the same way. `DropLookupsToLeftOutTables = $false` makes every such lookup BLOCKING instead (the 1.5.1
behavior).

For example, with `IgnoreSolutions = @('ContosoConnector')`, where that solution owns `cr123_externalaccount`,
`left-out-references.csv` might list:

| Kind | Table | Name | PointsAt |
| --- | --- | --- | --- |
| Column | cr123_order | cr123_order.cr123_externalaccount | cr123_externalaccount |
| Relationship | cr123_order | cr123_Order_ExternalAccount_cr123_ExtAcct | cr123_externalaccount |
| Relationship | cr123_region | cr123_ExternalAccount_Region_cr123_Region | cr123_externalaccount |

The rest of `cr123_order` and `cr123_region` moves. If a flow named *Notify sales of new order* uses
`cr123_order.cr123_externalaccount`, `-Phase Dependencies` reports it as BLOCKING; add it to `FlowNameExclude`, or keep
the table.

## Phases

| Phase | What it does |
| --- | --- |
| **Init** | Writes a settings file template (doesn't overwrite one that exists). |
| **Dependencies** | Read-only. Follows the dependency graph (see [Dependencies](#dependencies)) and writes `dependency-report.csv` and `left-out-references.csv`. Exit code `1` if the target is missing a prerequisite. |
| **Prepare** | 1. Dependencies: stops before anything changes if the target is missing a prerequisite. 2. Org settings (applied). 3. Finds your solutions and customizations and packages them into Core, Apps, and Automation transport solutions in the **source**. 4. Imports managed prerequisites (`VendorZips`, in dependency order), then Core and Apps into the **target**, and recreates your solutions there. 5. Users, roles, and teams. 6. Coverage report. Rerun it whenever customizations change. |
| **Sync** | GUID-preserving copy of the tables in scope (the first run is the initial load; later runs copy only changes since the last run), notes, and shares; then reconciliation (row counts, row checksums, lookups, created-on, state, owner, notes, shares, and columns) and the coverage report. Tables or columns that aren't in the target yet are skipped and reported (run **Prepare**). Options: `-DryRun`, `-SkipCompare`, `-FullResync`, `-DeleteTargetOnlyRows`, `-MaxDeletePercent`. |
| **Cutover** | 1. Final sync. 2. Org settings (applied, then verified). 3. Reconciliation and coverage GO/NO-GO. 4. Autonumber seeds. 5. Automation solution (flows bound to connection references, imported off; `AutomationSettingsFile` supplies connections), then flows, connection references, and environment variables are added to your solutions. 6. Flow owners. Stops at the first failed gate; nothing after the final sync is changed. `-AcceptDifferences` continues past a NO-GO (logged). |
| **VirtualTables** | Enables the same Finance and operations virtual tables as the source (or `VirtualTableListFile`). |
| **Single steps** | `Settings [-Apply]`, `Package`, `Deploy [-Solutions a,b]`, `Security`, `Compare`, `AutoNumberSeeds`, `Automation`, `FlowOwners`. |
| **SupportBundle** | Zips everything needed to troubleshoot into one file. See [Troubleshooting](#troubleshooting). |

Common options: `-ConfigFile <path>` (default `.\migration.config.psd1`), `-StateFolder <path>`, `-Tables a,b`
(override the data scope), and `-TokenCommand`.

Exit code `0` means done; `1` means something needs review (failures, held deletes, target-only rows, differences, or a
stopped gate). The last log line says why. It's safe to schedule.

## Cutover

**Before:** turn off customer flows in the source and set the source to administration mode. If anyone changed
customizations since the last **Prepare**, run `-Phase Prepare` and `-Phase Sync` first (the coverage report says so).

**Run** `-Phase Cutover`. GO means reconciliation passed (no missing, extra, or different rows; no broken lookups; the
same statuses, created-on dates, and note counts; no source columns missing in the target), settings match, and the
coverage report has no blocking items. Owner and share differences (expected for users missing in the target) don't
stop the cutover; they're listed for review, and the run ends with exit code 1.

**After:** owners create connections (or use `AutomationSettingsFile`), then run `-Phase FlowOwners`. Microsoft relinks
Finance and operations, then run `-Phase VirtualTables`. Turn flows on, smoke test, and open the target.

## State and output

Everything goes in the state folder (`StateFolder`, default `.\migration-state` next to the settings file).

| File | What it holds |
| --- | --- |
| `run-<phase>-*.log` | What the run did, step by step, and why it stopped (if it did). A fatal error is recorded with its message, script line, and call stack. |
| `transcript-<phase>-*.txt` | Everything shown on screen during the run |
| `settings-*.log`, `package-*.log`, `deploy-*.log`, `security-*.log`, `sync-*.log`, `virtual-tables-*.log` | Detailed log of each step (one per step per run) |
| `sync-state.json` | Delta links per table, and notes and shares fingerprints (the resume point) |
| `sync-summary-*.csv` | Rows read, created, updated, deleted, and failed per table per run |
| `sync-dryrun-*.csv` | The same, planned only (`-DryRun`) |
| `sync-failures-*.csv` | Rows that failed, with the Dataverse error (retried next run) |
| `target-only-rows-*.csv` | Rows found only in the target (kept) |
| `held-deletes-*.csv` | Deletes held by the `MaxDeletePercent` guard |
| `owner-substitutions-*.csv` | Records whose owner or user lookup couldn't be mapped |
| `reconciliation-*\` | `reconciliation.html` and CSVs for each Sync, Compare, and Cutover run, including `coverage.csv` |
| `customization-scope.csv` | Every publisher in the source: yours or not, and why |
| `customization-coverage-*.csv` | Coverage report from Prepare and Package |
| `customer-solutions.csv` | Your solutions recreated in the target, component by component |
| `dependency-report.csv` | What was pulled in, moved, or left out; every managed solution needed and its status; `ExcludeComponents` entries that match nothing; and anything BLOCKING with what to do |
| `left-out-references.csv` | Lookups and relationships left out because they point at tables that aren't migrated |
| `transit-<solution>-*.csv` | What was removed from or trimmed in each exported transport solution before its import, and why |
| `missing-columns-*.csv` | Source columns Sync couldn't copy because the target doesn't have them yet |
| `security-map.csv`, `security-gaps.csv`, `packaging-report.csv`, `settings-compare.csv`, `virtual-tables-enable.csv` | Security mapping and gaps, packaging (with where each component came from), settings comparison, and virtual tables enabled |
| `support-bundle-*.zip` | Created by `-Phase SupportBundle` |

## Dependencies

A solution import fails if the target is missing anything the solution needs. Before anything is imported, the toolkit
reads the source's dependency records for every packaged component (including the columns and relationships of tables
packaged whole), follows them to the end, and:

- Pulls in unmanaged components that something packaged needs but discovery didn't find.
- Moves a component to an earlier transport solution if something deployed before it needs it, so Core, Apps, and
  Automation each import with their requirements already in place (least dependent first).
- Lists the managed solutions your customizations are built on or need, and checks the target has each one. Microsoft
  solutions: install the app in the target. Other managed solutions (a partner's, or one built in house): managed
  solutions can't be exported from the source, so get the managed .zip from whoever builds it and add it to
  `VendorZips`. `VendorZips` are imported first, each after the managed solutions it needs. Solutions in
  `IgnoreSolutions` aren't required (see [Ignoring a solution](#ignoring-a-solution)).
- Checks that tables needed from managed solutions exist in the target. Finance and operations virtual tables exist only
  after they're enabled: link the target to Finance and operations and run `-Phase VirtualTables` first.
- Leaves out lookups and relationships that point at tables that aren't migrated (`IgnoreSolutions`,
  `ExcludeComponents`, `ExcludePrefixes`) and aren't in the target, and reports by name anything that uses them and
  can't be trimmed (see [Ignoring a solution](#ignoring-a-solution)). Relationships of tables packaged whole are
  followed in both directions, so a relationship to a missing table is found here, not at import time.

Each exported transport solution is checked once more against its own list of missing dependencies just before it's
imported; each problem names what needs the missing component. What the settings leave out is first removed from the
exported copy in `OutFolder`, never from the source. The transport solutions in the source are only ever added to, so
after a settings change you don't need to delete or edit them. `dependency-report.csv` lists what was pulled in, moved,
or left out, every managed solution needed and its status, `ExcludeComponents` entries that match nothing, and anything
BLOCKING with what to do. Run `-Phase Dependencies` on its own to check first; it changes nothing.

For example, your tables named `contoso_...` are built on a managed solution called ContosoCore. Until the target has
ContosoCore (or its .zip is in `VendorZips`), `-Phase Dependencies` reports it as BLOCKING and `-Phase Prepare` stops
before changing anything, instead of failing halfway through the import.

## Locked-down computers

Run `-Phase Preflight` first. It checks PowerShell, language mode, execution policy, modules, the Power Platform CLI,
the temp folder, and HTTPS to sign-in and both organizations; says what to fix; and saves `preflight-<time>.txt` in the
state folder. It doesn't sign in, and it works in Windows PowerShell 5.1.

| Symptom | Fix |
| --- | --- |
| No PowerShell 7 | Without admin rights, download `PowerShell-7.x-win-x64.zip` from [PowerShell releases](https://github.com/PowerShell/PowerShell/releases) and extract it to a folder named `pwsh` next to `Invoke-DataverseMigration.ps1`. The script finds and uses it. |
| `Get-FileHash` or `Import-PowerShellDataFile` is not recognized | Usually Windows PowerShell started from a PowerShell 7 window, which hands over PowerShell 7's module folders. Version 1.4 uses Windows PowerShell's own modules and doesn't need those commands. |
| PowerShell refuses to run a downloaded script | `Get-ChildItem <folder> \| Unblock-File` |
| Exit code 3, Constrained Language mode | Application control (AppLocker or WDAC) sets it. The script stops and changes nothing; it won't try to get around the policy. Ask IT to allow the script (hash or publisher rule, or a signature the policy trusts), or use another computer. |
| Group Policy enforces AllSigned or Restricted | IT also needs to allow or sign the script. |

Exit codes: `2` = PowerShell 7.4 or later needed and not found, `3` = Constrained Language mode, `4` = PowerShell damaged.

## Target environment

Create the Full-schema target with the Dynamics 365 template, for example with
[Microsoft.PowerApps.Administration.PowerShell](https://learn.microsoft.com/power-platform/admin/powerapps-powershell):

```powershell
New-AdminPowerAppEnvironment -DisplayName "<name>" -LocationName "UnitedStates" -EnvironmentSku Sandbox `
  -ProvisionDatabase -Templates "D365_PowerFrameworkTemplate" -LanguageName "1033" -CurrencyName "USD" -DomainName "<name>"
```

The template name is `D365_PowerFrameworkTemplate` (not `D365_PowerFramework`).

## Troubleshooting

1. If the script won't start or stops before signing in, run `-Phase Preflight` and fix the FAIL lines.
2. Read the last lines of the run's log (the path is printed at the end of every run). They say what stopped the run
   and which file to look at (failures, held deletes, target-only rows, security gaps, or the reconciliation report).
3. Fix the cause and run the same command again. Every phase is safe to repeat.
4. To collect everything for troubleshooting in one file (for example, to share with your implementation partner), run
   `.\Invoke-DataverseMigration.ps1 -Phase SupportBundle`. It creates `support-bundle-<time>.zip` in the state folder.
   It doesn't connect to Dataverse, so it works even when sign-in or the network is the problem. Use `-StateFolder` or
   `-ConfigFile` if you keep them somewhere else.

The bundle has every run log, step log, and transcript; all CSV reports; reconciliation reports; `sync-state.json`; the
settings file; `diagnostics.txt` (toolkit version, script SHA-256, PowerShell, OS, Power Platform CLI version, and file
list); and `preflight.txt` (the computer checks, without network). It runs in Windows PowerShell 5.1 too.

It contains organization URLs, record IDs, user names, and Dataverse error messages. It contains no passwords, tokens,
record contents, or solution files. Review it before you share it.

## Safety and reruns

What each phase writes:

| Phase | Writes |
| --- | --- |
| Settings | Target org settings (with `-Apply`, and in Prepare and Cutover) |
| Package | **Source** metadata: creates three transport solutions, adds existing components to them, and creates missing connection references. No publish unless `-PublishSource`. No data or component changes. Nothing is ever removed from the source: what the settings leave out is removed from the exported copy. |
| Deploy, Automation | **Source**: bumps the transport solution's revision number and exports. **OutFolder**: removes what the settings leave out from the exported copy (`transit-<solution>-*.csv`). **Target**: imports (an unmanaged import overwrites the same components in the target; target-only components are left alone), and creates your publishers and solutions if missing and adds their components (never removes). |
| Security, FlowOwners | Reads the source; adds users, roles, teams, and members in the target. Never removes. |
| Sync | Reads the source; writes the target. `-EnableChangeTracking` is the only option that changes the source (it turns on **Track changes**). |
| Compare | Read-only on both |
| VirtualTables | Target only |

Rerunning is safe: every step checks what already exists. Sync matches rows by their source record ID, so a repeated,
interrupted, or state-less run updates rows instead of duplicating them.

Sync guards:

| Guard | Behavior |
| --- | --- |
| `-DryRun` | Reports planned creates, updates, and deletes; writes nothing. |
| Change tracking off | Stops before writing anything unless `-EnableChangeTracking`. |
| Deletes | Applied only when the source's change tracking reports them. If the script has to compare full tables (first run, lost state folder, expired delta link, `-FullResync`), rows that exist only in the target are **kept** and listed in `target-only-rows-*.csv`; `-DeleteTargetOnlyRows` removes them. |
| `MaxDeletePercent` (10) | Deletes above this share of a table's target rows are held, listed in `held-deletes-*.csv`, and the delta link isn't advanced. |
| Failures | A table's delta link advances only after all of its rows, second-pass lookups, states, and deletes succeed; otherwise the next run repeats. Notes and shares keep per-item state, so one bad item can't block others. |
| Source = target | Refuses to run. |

Operating rules:

- Keep the target closed to users until cutover: the sync is one-way, and the source wins.
- Keep the state folder for the life of the project. If it's lost, run `-Phase Sync -DryRun` first; the next run does a
  full compare (slower, still no duplicates or deletes).
- Use one dedicated migration account. API limits apply per user, so other users aren't affected.

## Notes

- Writes bypass custom plug-ins and flow triggers in the target (`BypassBusinessLogicExecution` and
  `SuppressCallbackRegistrationExpanderJob`), so target automation doesn't fire on loads. The account needs the
  *Bypass custom business logic* privilege (System Administrators have it).
- Original created-on dates are kept (`overriddencreatedon`). Modified-on and modified-by show the migration.
- Tokens are refreshed between write groups, so long tables don't outlive an access token.
- Solution imports wait and retry (up to about 16 minutes) while the target is busy with another import, a package
  install, or Finance and operations virtual table generation.

## Not covered

Do these with the product tools: connections (owners create them), sharing of apps and flows, Copilot Studio agents,
desktop flows, dataflows, AI Builder models, flow approval history, Power Pages, field security profiles and column
masking (unless they're in your solutions), environment variable values (set them in the target or with
`AutomationSettingsFile`), N:N relationship rows, and the Finance and operations relink itself. Items of these kinds
found in your solutions are listed in the coverage report as "not covered" (not blocking).

Plug-in assemblies and custom APIs move only when they're in one of your solutions; otherwise the coverage report lists
them. Managed solutions you don't have the .zip for are listed as "not in target".

## Changes

| Version | Changes |
| --- | --- |
| 1.5.2 | `IgnoreSolutions` leaves a solution out without import failures. Lookups and relationships on migrated tables that point at tables that aren't migrated (`IgnoreSolutions`, `ExcludeComponents`, `ExcludePrefixes`) and aren't in the target are left out, with the form fields, subgrids, quick views, navigation links, events, view columns, joins, column mappings, field permissions, app components, and site map entries that use them. They're listed in `left-out-references.csv`, removed from the exported copy before the import (`transit-*.csv`), and not copied by Sync or counted by reconciliation and coverage. What uses them and can't be trimmed (a flow, business rule, calculated column, key, or chart) is BLOCKING in `-Phase Dependencies`, by name. New setting `DropLookupsToLeftOutTables` (`$true`; `$false` = BLOCKING instead, the 1.5.1 behavior). Fix: `-Phase Dependencies` missed relationships of tables packaged whole to a table that isn't in the package, such as a lookup that an ignored solution's table has to one of yours (Dataverse files those dependency records under the other table), so **Prepare** failed at import with "needs N component(s) from solution ...". Nothing is ever removed from the source: components that an earlier run put in a transport solution and that the settings now leave out (tables, forms, views, choices, processes, web resources, roles) are removed from the exported copy, so after a settings change the transport solutions don't have to be deleted by hand. `ExcludeComponents`: IDs match with or without braces and in any case; entries that match nothing are a warning and "no match" in `dependency-report.csv`; an excluded ID is honored even for components found only through dependencies. `ExcludeTables` entries that match no table are a warning. Lists in the settings file are taken as written, so `FlowNameExclude` names with commas work (a single `'a,b'` string is still split). Pre-import check: every problem is logged, naming the component that needs what's missing. |
| 1.5.1 | New `IgnoreSolutions` setting: leaves solutions (managed or unmanaged) out of the migration completely. Their components, everything on their tables, and their tables' rows aren't moved; a managed one isn't required in the target. Anything still migrated that needs them is BLOCKING in `-Phase Dependencies` unless the target already has the solution. Listed as "ignored" in the packaging, coverage, and your-solutions reports. System and transport solutions can't be ignored; unknown names are logged as a warning. |
| 1.5 | Dependency-aware deployment. New `-Phase Dependencies`, and **Prepare** checks dependencies first and stops before changing anything if the target is missing a prerequisite: the dependency graph of everything packaged is followed to the end, unmanaged components something needs are pulled in, components move to an earlier transport solution when needed, managed solutions your customizations need are checked in the target, and `VendorZips` are imported in dependency order. Each exported transport solution is checked against its own missing-dependency list before import. Writes `dependency-report.csv`. Publishers: `PublisherUniqueName` is optional (default: the organization's Default Publisher) and only owns the transport solutions; the new `Publishers` setting lists more publishers to treat as yours, by unique name, display name, or prefix. A list in `PublisherUniqueName` is read the same way. Unknown names stop the run with the valid choices. |
| 1.4.1 | Messages no longer ask you to send the support bundle to Microsoft. The SupportBundle help, the message after a bundle is created, and the hint when a phase stops describe it as one file for troubleshooting that you review before you share it. |
| 1.4 | Runs on locked-down and damaged PowerShell installs, or says exactly why it can't. New `-Phase Preflight`. No longer needs `Get-FileHash`, `Import-PowerShellDataFile`, or `Compress-Archive` (they go missing when Windows PowerShell loads PowerShell 7's modules, or their module files are blocked); loads the core modules itself when autoloading is off or `PSModulePath` is wrong; stops with a clear message in Constrained Language mode. Preflight, Init, and SupportBundle run in Windows PowerShell 5.1, and other phases switch to PowerShell 7.4 or later by themselves (installed, or portable in a `pwsh` folder). Support bundles include `preflight.txt`. Fix: Compare, Sync, and Cutover stopped with "The property 'Sum' cannot be found" when the tables in scope had no notes or shares. |
| 1.3 | Nothing hard-coded: every run finds your unmanaged solutions and publishers in the source; packages everything in your solutions and everything with your publishers' prefixes (plus `Prefixes`), your custom security roles, and all unmanaged processes (classic workflows were skipped before because they have no unique name), your columns, relationships, forms, and views on Microsoft tables, and web resources; and copies data for every custom table with those prefixes (plus `TablePrefixes`). Your solutions are recreated in the target. New coverage report, part of the cutover GO/NO-GO gate. Sync and reconciliation report source columns missing in the target (they were skipped silently). Sync skips tables that aren't in the target yet instead of stopping. New settings: `DiscoverCustomizations`, `ExcludeSolutions`, `ExcludePrefixes`, `ExcludeComponents`, `ExcludeTables`; `Prefixes`, `TablePrefixes`, and `Roles` are now optional extras. |
| 1.2 | One script (`Invoke-DataverseMigration.ps1`) and one settings file instead of seven scripts and a module; phases Init, Prepare, Sync, Cutover, and VirtualTables with built-in reconciliation and a cutover GO/NO-GO gate; one sign-in per run; exit codes for scheduling; a transcript and fatal-error capture for every run; `-Phase SupportBundle`. Fixes: a sync run for fewer tables than before no longer touches notes and shares of the other tables; note count differences fail reconciliation. |
| 1.1 | Sync: `-DryRun`; target-only rows kept unless `-DeleteTargetOnlyRows`; `MaxDeletePercent` guard; change tracking enabled only with `-EnableChangeTracking`; delta link committed after the second pass and deletes; per-item state for notes and shares. Token refresh between write groups. Packaging no longer publishes the source. Imports retry while the target is busy. |

> [!NOTE]
> This sample is provided as-is, without warranty of any kind, and isn't a supported Microsoft product.
