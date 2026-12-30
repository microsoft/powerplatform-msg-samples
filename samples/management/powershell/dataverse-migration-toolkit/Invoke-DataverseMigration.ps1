# Requires PowerShell 7.4+ for most phases; checked at run time below so older hosts get a clear message (v1.4).
<#
.SYNOPSIS
  Dataverse Standard-to-Full schema migration toolkit, in one script.

.DESCRIPTION
  Moves customizations, security, and data from a Dataverse org created with the Standard schema type (for example,
  one linked to Finance and Operations through LCS) to a new org with the Full schema type, then keeps the target
  trued up until cutover. Everything is driven by one settings file (create it with -Phase Init).

  Phases (run in this order over the project):
    Dependencies   Read-only: explodes the dependency graph of everything that would be packaged, pulls in what's needed,
                   orders the transport solutions, and checks the target has every managed solution they need (or gets it
                   from VendorZips). Writes dependency-report.csv. Prepare runs it first and stops if something's missing.
    Init           Writes a settings file template (migration.config.psd1) to fill in.
    Prepare        Org settings -> find your solutions and customizations and package them into transport solutions in
                   the source -> deploy managed prerequisites, Core, and Apps to the target and recreate your solutions
                   there -> users, roles, teams -> coverage report.
    Sync           Copies data (GUID-preserving; first run = initial load, later runs = only changes), notes, shares,
                   then reconciles source and target and reports coverage. Repeat nightly/hourly until cutover.
                   Use -DryRun first.
    Cutover        Final sync -> settings check -> reconciliation and coverage go/no-go gate -> autonumber seeds ->
                   Automation solution (flows bound to connection references) -> flow owners. Stops at the gate on
                   differences, or when the source has customizations or tables that aren't in the target.
    VirtualTables  After the F&O relink: enables the same F&O virtual tables as the source (or a list).
  Single steps, for re-runs and troubleshooting:
    Settings, Package, Deploy, Security, Compare, AutoNumberSeeds, Automation, FlowOwners
  Support:
    Preflight      Checks this computer (PowerShell, modules, policies, Power Platform CLI, network to both orgs) and writes
                   preflight-<time>.txt. Runs in Windows PowerShell 5.1 too. Doesn't sign in.
    SupportBundle  Zips the logs, transcripts, CSV reports, reconciliation reports, sync state, settings file, and a
                   diagnostics summary into one file for troubleshooting. Doesn't connect to Dataverse.

  Scope: nothing is hard-coded. Every run finds your unmanaged solutions and your publishers in the source, and includes
  everything in those solutions and everything with those publishers' prefixes, so customizations created after the
  settings file was filled in are picked up. Anything found that can't be included is listed in a coverage report.

  Safety: production data in the source is only read. In the source, only transport solutions (and connection
  references they need) are created; nothing is published unless -PublishSource. Nothing is ever removed from the
  source: what the settings leave out is removed from the exported copy in OutFolder, before the import (v1.5.2).
  Every phase is safe to re-run.
  Sync deletes rows only when the source's change tracking reports a delete; rows that exist only in the target are
  kept and listed unless -DeleteTargetOnlyRows, and deletes over -MaxDeletePercent (default 10) of a table are held.
  Exit code 0 = success; 1 = failures, held deletes, or differences (details in the state folder).
  Every run writes run-<phase>-<time>.log (steps, decisions, and any fatal error with its script line and stack) and
  transcript-<phase>-<time>.txt (everything shown on screen) to the state folder.

.EXAMPLE
  .\Invoke-DataverseMigration.ps1 -Phase Init            # then edit migration.config.psd1
.EXAMPLE
  .\Invoke-DataverseMigration.ps1 -Phase Prepare
.EXAMPLE
  .\Invoke-DataverseMigration.ps1 -Phase Sync -DryRun    # shows planned creates/updates/deletes, writes nothing
  .\Invoke-DataverseMigration.ps1 -Phase Sync            # initial load, and every later true-up
.EXAMPLE
  .\Invoke-DataverseMigration.ps1 -Phase Cutover
  .\Invoke-DataverseMigration.ps1 -Phase VirtualTables   # after Microsoft relinks F&O to the target
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Init', 'Prepare', 'Sync', 'Cutover', 'VirtualTables', 'Settings', 'Package', 'Deploy', 'Security', 'Compare', 'AutoNumberSeeds', 'Automation', 'FlowOwners', 'SupportBundle', 'Preflight', 'Dependencies')]
    [string]$Phase,
    [string]$ConfigFile = '.\migration.config.psd1',
    [switch]$DryRun,
    [switch]$Apply,
    [switch]$FullResync,
    [switch]$DeleteTargetOnlyRows,
    [ValidateRange(-1, 100)][int]$MaxDeletePercent = -1,
    [switch]$EnableChangeTracking,
    [switch]$PublishSource,
    [switch]$SkipCompare,
    [switch]$AcceptDifferences,
    [string[]]$Tables,
    [string[]]$Solutions,
    [string]$StateFolder,
    [string]$TokenCommand
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ToolkitVersion = '1.5.2'

# >>> host resilience (shared by the Dataverse migration toolkit and diagnostics, v1.4) >>>
# Runs before anything else, so a locked-down or damaged PowerShell either keeps working or stops with a clear reason.
# Works on Windows PowerShell 5.1 and PowerShell 7 under Set-StrictMode -Version Latest.
#
# 1. Core modules: load Utility, Management, and Security from $PSHOME if module autoloading is off or PSModulePath is
#    damaged. Until then only Core cmdlets (Get-Module, Import-Module, Get-Command, ForEach-Object) are used.
# 2. Language mode: application control (AppLocker or WDAC) can force Constrained Language mode, which blocks the .NET
#    calls these tools need. Stop with an explanation instead of failing halfway. Never try to get around it.
# 3. Replacements for commands that Windows PowerShell 5.1 defines in .psm1 files, which disappear when those files are
#    blocked or damaged: Get-FileHash, Import-PowerShellDataFile (Microsoft.PowerShell.Utility.psm1), Compress-Archive.
$script:MigHostNotes = @()
if ($PSVersionTable.PSEdition -ne 'Core') {
    # Windows PowerShell started from PowerShell 7 (for example a .cmd run in a PowerShell 7 terminal), or with a machine
    # PSModulePath that lists PowerShell 7's module folders, loads PowerShell 7's core modules. They half-work here: the
    # compiled cmdlets load, but Get-FileHash and Import-PowerShellDataFile go missing. Use Windows PowerShell's own.
    $migPaths = @("$PSHOME\Modules"); $migRemoved = @()
    foreach ($p in ($env:PSModulePath -split ';')) {
        if (-not $p) { continue }
        if ($p -match '\\PowerShell\\(7[^\\]*\\)?Modules\\?$') { $migRemoved += $p }
        elseif ($migPaths -notcontains $p.TrimEnd('\')) { $migPaths += $p.TrimEnd('\') }
    }
    if ($migRemoved.Count) {
        $script:MigHostNotes += "PSModulePath listed PowerShell 7's module folders; left out for this run: $($migRemoved -join '; ')."
        $env:PSModulePath = $migPaths -join ';'
    }
    foreach ($migLoaded in @(Get-Module -Name Microsoft.PowerShell.Utility, Microsoft.PowerShell.Management, Microsoft.PowerShell.Security, Microsoft.PowerShell.Archive)) {
        if ($migLoaded.ModuleBase -and -not $migLoaded.ModuleBase.StartsWith($PSHOME, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Module -ModuleInfo $migLoaded -Force -ErrorAction SilentlyContinue
            $script:MigHostNotes += "Replaced $($migLoaded.Name) $($migLoaded.Version) from $($migLoaded.ModuleBase) with Windows PowerShell's own (PSModulePath listed PowerShell 7's modules)."
        }
    }
}
foreach ($migPair in @(@('Microsoft.PowerShell.Utility', 'Invoke-RestMethod'), @('Microsoft.PowerShell.Management', 'Join-Path'), @('Microsoft.PowerShell.Security', 'Get-ExecutionPolicy'))) {
    # Modules load on first use, so check for a command rather than the module.
    if (Get-Command -Name $migPair[1] -ErrorAction SilentlyContinue) { continue }
    $migModule = $migPair[0]
    try { Import-Module -Name "$PSHOME\Modules\$migModule\$migModule.psd1" -ErrorAction Stop -WarningAction SilentlyContinue } catch { }
    if (-not (Get-Module -Name $migModule)) { try { Import-Module -Name $migModule -ErrorAction Stop -WarningAction SilentlyContinue } catch { } }
    if (Get-Command -Name $migPair[1] -ErrorAction SilentlyContinue) { $script:MigHostNotes += "Loaded $migModule explicitly (module autoloading didn't)." }
}

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    $migMessage = @(
        ''
        "PowerShell is running in $($ExecutionContext.SessionState.LanguageMode) mode on this computer."
        'Your organization''s application control policy (AppLocker or Windows Defender Application Control) sets this mode.'
        'It blocks the .NET features this script needs, and the script won''t try to get around it. Nothing was changed.'
        ''
        'To continue, either:'
        '  - ask IT to allow this script, for example with a file-hash or publisher rule, or by signing it with a'
        '    certificate the policy trusts (get the hash with: certutil -hashfile <script> SHA256), or'
        '  - run it on a computer that isn''t under that policy and can reach the Dataverse environment.'
        ''
    )
    if (Get-Command -Name Write-Host -ErrorAction SilentlyContinue) { $migMessage | ForEach-Object { Write-Host $_ -ForegroundColor Yellow } }
    else { $migMessage }
    exit 3
}

# Last resort for core cmdlets: import the compiled part of the module when its manifest can't be loaded.
foreach ($migPair in @(
        @('Microsoft.PowerShell.Utility', 'Microsoft.PowerShell.Commands.Utility', 'Invoke-RestMethod'),
        @('Microsoft.PowerShell.Management', 'Microsoft.PowerShell.Commands.Management', 'Join-Path'),
        @('Microsoft.PowerShell.Security', 'Microsoft.PowerShell.Security', 'Get-ExecutionPolicy'))) {
    if (Get-Command -Name $migPair[2] -ErrorAction SilentlyContinue) { continue }
    $migAssembly = $null
    foreach ($a in [AppDomain]::CurrentDomain.GetAssemblies()) { if ($a.GetName().Name -eq $migPair[1]) { $migAssembly = $a; break } }
    if (-not $migAssembly) { try { $migAssembly = [Reflection.Assembly]::Load("$($migPair[1]), Version=3.0.0.0, Culture=neutral, PublicKeyToken=31bf3856ad364e35") } catch { } }
    if (-not $migAssembly) { try { $migAssembly = [Reflection.Assembly]::LoadFrom("$PSHOME\$($migPair[1]).dll") } catch { } }
    if ($migAssembly) {
        try { Import-Module -Assembly $migAssembly -ErrorAction Stop; $script:MigHostNotes += "Loaded the compiled part of $($migPair[0]) (its module files couldn't be loaded)." } catch { }
    }
    if (-not (Get-Command -Name $migPair[2] -ErrorAction SilentlyContinue)) {
        "PowerShell's $($migPair[0]) module couldn't be loaded on this computer, so $($migPair[2]) isn't available."
        'Repair Windows PowerShell (or install PowerShell 7 from https://aka.ms/powershell) and run this script again. Nothing was changed.'
        exit 4
    }
}
if ($PSVersionTable.PSVersion.Major -lt 6) {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
}

function Get-MigSha256 {
    # SHA-256 of a file as upper-case hex, without Get-FileHash. Returns '' if no hash implementation is allowed
    # (for example a FIPS policy that blocks the managed one, and certutil also blocked).
    param([Parameter(Mandatory)][string]$Path)
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    foreach ($factory in @({ [Security.Cryptography.SHA256]::Create() }, { New-Object Security.Cryptography.SHA256CryptoServiceProvider })) {
        $sha = $null; $stream = $null
        try {
            $sha = & $factory
            $stream = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '')
        }
        catch { }
        finally { if ($stream) { $stream.Dispose() }; if ($sha) { $sha.Dispose() } }
    }
    try {
        $out = & "$env:SystemRoot\System32\certutil.exe" -hashfile $full SHA256 2>$null
        foreach ($line in @($out)) { $hex = ("$line" -replace '\s', ''); if ($hex -match '^[0-9a-fA-F]{64}$') { return $hex.ToUpperInvariant() } }
    }
    catch { }
    return ''
}

function Import-MigDataFile {
    # Reads a .psd1 data file the same safe way Import-PowerShellDataFile does (parse it, then SafeGetValue, which allows
    # only constants, arrays, hashtables, and $true/$false/$null), without depending on that command.
    param([Parameter(Mandatory)][string]$Path)
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($full, [ref]$tokens, [ref]$errors)
    if ($errors -and @($errors).Count) { throw "$full isn't a valid settings file: $(@($errors)[0].Message) (line $(@($errors)[0].Extent.StartLineNumber))" }
    $table = $ast.Find({ param($node) $node -is [Management.Automation.Language.HashtableAst] }, $false)
    if (-not $table) { throw "$full doesn't contain a settings table (@{ ... })." }
    try { return $table.SafeGetValue() }
    catch { throw "$full can contain only values (text, numbers, `$true/`$false, @() lists, @{} tables), not commands or variables: $($_.Exception.Message)" }
}

function New-MigZip {
    # Zips the contents of a folder. Tries .NET, then Compress-Archive, then Windows' built-in zip folders.
    param([Parameter(Mandatory)][string]$SourceDirectory, [Parameter(Mandatory)][string]$ZipPath)
    $src = (Resolve-Path -LiteralPath $SourceDirectory).ProviderPath
    $zip = [IO.Path]::GetFullPath($ZipPath)
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    $errors = @()
    try {
        try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch { [void][Reflection.Assembly]::Load('System.IO.Compression.FileSystem, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b77a5c561934e089') }
        [IO.Compression.ZipFile]::CreateFromDirectory($src, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
        return $zip
    }
    catch { $errors += ".NET: $($_.Exception.Message)"; if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue } }
    if (Get-Command -Name Compress-Archive -ErrorAction SilentlyContinue) {
        try { Compress-Archive -Path (Join-Path $src '*') -DestinationPath $zip -Force -ErrorAction Stop; return $zip }
        catch { $errors += "Compress-Archive: $($_.Exception.Message)" }
    }
    try {
        [IO.File]::WriteAllBytes($zip, [byte[]](80, 75, 5, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        $shell = New-Object -ComObject Shell.Application
        $target = $shell.NameSpace($zip)
        # The shell copies in the background and drops a copy that starts while another is still writing, so copy one
        # item at a time: wait until it shows up in the zip, then until the shell releases the file.
        $expected = 0
        foreach ($item in @(Get-ChildItem -LiteralPath $src -Force)) {
            $expected++
            $target.CopyHere($item.FullName, 0x14)
            $deadline = (Get-Date).AddMinutes(10)
            while ($target.Items().Count -lt $expected -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 300 }
            if ($target.Items().Count -lt $expected) { throw "timed out adding $($item.Name)" }
            $released = $false
            while (-not $released -and (Get-Date) -lt $deadline) {
                try { $fs = [IO.File]::Open($zip, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None); $fs.Dispose(); $released = $true }
                catch { Start-Sleep -Milliseconds 300 }
            }
        }
        return $zip
    }
    catch { $errors += "Windows zip folders: $($_.Exception.Message)" }
    throw "Couldn't create $zip ($($errors -join '; ')). The files are still in $src; zip that folder yourself if you need one file."
}

function Find-MigPwsh {
    # Newest PowerShell 7.4+ on this computer, including a portable copy in a 'pwsh' folder next to this script.
    $candidates = @()
    if ($PSScriptRoot) { $candidates += (Join-Path $PSScriptRoot 'pwsh\pwsh.exe') }
    $candidates += @(Get-Command -Name pwsh -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path "$env:LOCALAPPDATA" 'Microsoft\PowerShell'))) {
        if ($root -and (Test-Path -LiteralPath $root)) {
            $candidates += @(Get-ChildItem -Path (Join-Path $root 'PowerShell\*\pwsh.exe'), (Join-Path $root '*\pwsh.exe') -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        }
    }
    $best = $null; $bestVersion = $null
    foreach ($c in ($candidates | Where-Object { $_ } | Sort-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        $vi = (Get-Item -LiteralPath $c).VersionInfo
        $v = New-Object Version $vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart
        if ($v -ge [version]'7.4' -and (-not $bestVersion -or $v -gt $bestVersion)) { $best = $c; $bestVersion = $v }
    }
    if ($best) { return [pscustomobject]@{ Path = $best; Version = $bestVersion } }
    return $null
}

function Invoke-MigPreflight {
    # Checks this computer for everything the tool needs and writes a report. Exit code: 0 = ready, 1 = fix the FAIL lines.
    param(
        [Parameter(Mandatory)][string]$Tool,
        [Parameter(Mandatory)][string]$Version,
        [string[]]$Urls = @(),
        [string]$OutFile,
        [switch]$NeedsPwsh74,
        [switch]$NeedsPac,
        [switch]$NoNetwork
    )
    $rows = New-Object System.Collections.ArrayList
    $add = { param($Status, $Check, $Detail, $Fix) [void]$rows.Add([pscustomobject]@{ Status = $Status; Check = $Check; Detail = $Detail; Fix = $Fix }) }

    $ps = $PSVersionTable.PSVersion
    & $add 'INFO' 'Tool' "$Tool $Version ($PSCommandPath)" ''
    & $add 'INFO' 'Computer' ("{0}; 64-bit process: {1}; culture {2}; user {3}" -f [Environment]::OSVersion.VersionString, [Environment]::Is64BitProcess, [Globalization.CultureInfo]::CurrentCulture.Name, [Environment]::UserName) ''
    if ($ps -lt [version]'5.1') { & $add 'FAIL' 'PowerShell' "$ps" 'Use Windows PowerShell 5.1 or PowerShell 7.4+.' }
    else { & $add 'PASS' 'PowerShell' "$ps $($PSVersionTable.PSEdition) ($PSHOME)" '' }
    if ($NeedsPwsh74 -and $ps -lt [version]'7.4') {
        $pw = Find-MigPwsh
        if ($pw) { & $add 'PASS' 'PowerShell 7.4+' "$($pw.Version) at $($pw.Path); the script switches to it automatically" '' }
        else {
            & $add 'FAIL' 'PowerShell 7.4+' 'not found' ('Install PowerShell 7 (https://aka.ms/powershell), or without admin rights download PowerShell-7.x-win-x64.zip ' +
                'from https://github.com/PowerShell/PowerShell/releases and extract it to a folder named pwsh next to this script.')
        }
    }
    & $add 'PASS' 'Language mode' "$($ExecutionContext.SessionState.LanguageMode)" ''
    foreach ($note in @($script:MigHostNotes)) { & $add 'WARN' 'Modules' $note 'Worked around. To fix the computer, repair Windows PowerShell or check PSModulePath and $PSModuleAutoloadingPreference.' }

    try {
        $policies = @(Get-ExecutionPolicy -List)
        $text = ($policies | ForEach-Object { "$($_.Scope)=$($_.ExecutionPolicy)" }) -join ', '
        $enforced = @($policies | Where-Object { $_.Scope -in 'MachinePolicy', 'UserPolicy' -and "$($_.ExecutionPolicy)" -ne 'Undefined' })
        $blocked = $false
        try { $blocked = [bool](Get-Item -LiteralPath $PSCommandPath -Stream Zone.Identifier -ErrorAction Stop) } catch { }
        if (@($enforced | Where-Object { "$($_.ExecutionPolicy)" -in 'AllSigned', 'Restricted' }).Count) {
            & $add 'FAIL' 'Execution policy' "$text (set by Group Policy)" 'Group Policy allows only signed scripts. Ask IT to allow or sign this script, or run it on another computer.'
        }
        elseif ($blocked -and @($enforced | Where-Object { "$($_.ExecutionPolicy)" -eq 'RemoteSigned' }).Count) {
            & $add 'FAIL' 'Execution policy' "$text; the script is marked as downloaded from the internet" "Unblock the files you downloaded: Get-ChildItem '$(Split-Path -Parent $PSCommandPath)' | Unblock-File"
        }
        elseif ($blocked) { & $add 'WARN' 'Execution policy' "$text; the script is marked as downloaded from the internet" "If PowerShell refuses to run it, unblock it: Get-ChildItem '$(Split-Path -Parent $PSCommandPath)' | Unblock-File" }
        else { & $add 'PASS' 'Execution policy' $text '' }
    }
    catch { & $add 'WARN' 'Execution policy' "couldn't read it: $($_.Exception.Message)" '' }

    $required = 'Invoke-RestMethod', 'Invoke-WebRequest', 'ConvertFrom-Json', 'ConvertTo-Json', 'Export-Csv', 'Import-Csv', 'New-Object', 'Add-Type', 'Select-Object', 'Sort-Object', 'Join-Path', 'Get-ChildItem', 'Set-Content'
    $missing = @($required | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
    if ($missing.Count) { & $add 'FAIL' 'Core commands' "missing: $($missing -join ', ')" 'Repair Windows PowerShell or install PowerShell 7 (https://aka.ms/powershell).' }
    else { & $add 'PASS' 'Core commands' "$($required.Count) of $($required.Count) available" '' }
    $optional = @('Get-FileHash', 'Import-PowerShellDataFile', 'Compress-Archive' | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
    if ($optional.Count) { & $add 'WARN' 'Module functions' "missing: $($optional -join ', ')" 'Not needed: this version has built-in replacements. Their module files are blocked or damaged on this computer.' }
    else { & $add 'PASS' 'Module functions' 'Get-FileHash, Import-PowerShellDataFile, Compress-Archive available (not required)' '' }

    $hash = Get-MigSha256 -Path $PSCommandPath
    if ($hash) { & $add 'PASS' 'SHA-256' "script $hash" '' } else { & $add 'WARN' 'SHA-256' 'no hash implementation is allowed on this computer' 'Reports are created without file hashes.' }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('dvmig-preflight-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tmp 'probe.txt') -Value 'probe'
        $z = New-MigZip -SourceDirectory $tmp -ZipPath "$tmp.zip"
        & $add 'PASS' 'Temp folder and ZIP' "$([IO.Path]::GetTempPath()) is writable; $((Get-Item -LiteralPath $z).Length) byte test zip" ''
    }
    catch { & $add 'FAIL' 'Temp folder and ZIP' $_.Exception.Message 'Make sure the TEMP folder is writable, or point TEMP to a folder you can write to.' }
    finally { Remove-Item -LiteralPath $tmp, "$tmp.zip" -Recurse -Force -ErrorAction SilentlyContinue }

    $pac = Get-Command -Name pac -ErrorAction SilentlyContinue
    if ($pac) {
        $banner = try { "$((& $pac.Source 2>&1 | Select-String -Pattern 'Version:' | Select-Object -First 1))".Trim() } catch { '' }
        & $add 'PASS' 'Power Platform CLI' "$banner ($($pac.Source))" ''
    }
    elseif ($NeedsPac) { & $add 'FAIL' 'Power Platform CLI' 'pac not found' 'Install it from https://aka.ms/PowerAppsCLI, then open a new window.' }
    else { & $add 'INFO' 'Power Platform CLI' 'pac not found (optional)' '' }

    if (-not $NoNetwork) {
        $proxyNote = ''
        try { $p = [Net.WebRequest]::DefaultWebProxy.GetProxy([uri]'https://login.microsoftonline.com'); if ($p -and $p.Host -ne 'login.microsoftonline.com') { $proxyNote = " via proxy $p" } } catch { }
        $probes = @(@{ Name = 'Microsoft Entra sign-in'; Url = 'https://login.microsoftonline.com/organizations/v2.0/.well-known/openid-configuration'; Expect = 200 })
        foreach ($u in @($Urls | Where-Object { $_ } | Sort-Object -Unique)) { $probes += @{ Name = "Dataverse $u"; Url = "$($u.TrimEnd('/'))/api/data/v9.2/"; Expect = 401 } }
        foreach ($probe in $probes) {
            $code = 0; $err = ''
            try { $r = Invoke-WebRequest -Uri $probe.Url -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop; $code = [int]$r.StatusCode }
            catch {
                $resp = $null
                if ($_.Exception.PSObject.Properties['Response']) { $resp = $_.Exception.Response }
                if ($resp) { $code = [int]$resp.StatusCode } else { $err = $_.Exception.Message }
            }
            if ($code -eq $probe.Expect -or ($probe.Expect -eq 401 -and $code -in 200, 401, 403)) { & $add 'PASS' 'Network' "$($probe.Name) reachable (HTTP $code)$proxyNote" '' }
            elseif ($code) { & $add 'WARN' 'Network' "$($probe.Name): HTTP $code$proxyNote" 'Reachable, but the answer was unexpected. Check the URL.' }
            else { & $add 'FAIL' 'Network' "$($probe.Name): $err$proxyNote" 'Check the URL, proxy, and firewall. TLS 1.2 to *.microsoftonline.com and *.dynamics.com must be allowed.' }
        }
    }

    $fails = @($rows | Where-Object Status -eq 'FAIL').Count
    $warns = @($rows | Where-Object Status -eq 'WARN').Count
    $lines = @("$Tool preflight, $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')", '')
    foreach ($r in $rows) {
        $lines += ('{0,-5} {1,-20} {2}' -f $r.Status, $r.Check, $r.Detail)
        if ($r.Fix) { $lines += ('{0,-5} {1,-20} -> {2}' -f '', '', $r.Fix) }
    }
    $lines += ''
    $lines += $(if ($fails) { "Result: NOT READY ($fails to fix, $warns warning(s))." } elseif ($warns) { "Result: READY with $warns warning(s)." } else { 'Result: READY.' })
    foreach ($l in $lines) {
        $color = if ($l -like 'FAIL*' -or $l -like 'Result: NOT*') { 'Red' } elseif ($l -like 'WARN*') { 'Yellow' } elseif ($l -like 'PASS*' -or $l -like 'Result: READY*') { 'Green' } else { 'Gray' }
        Write-Host $l -ForegroundColor $color
    }
    if ($OutFile) {
        $dir = Split-Path -Parent $OutFile
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Set-Content -LiteralPath $OutFile -Value $lines -Encoding UTF8
        Write-Host "Preflight report: $OutFile" -ForegroundColor Cyan
    }
    return [int]($fails -gt 0)
}
# <<< host resilience <<<

# PowerShell 7.4+ runs every phase. Preflight, Init, and SupportBundle also run in Windows PowerShell 5.1, so you can check a
# computer, start a project, and get help even where PowerShell 7 isn't installed. Other phases started from Windows
# PowerShell switch to PowerShell 7.4+ when one is found (installed, or a portable copy in a 'pwsh' folder next to this script).
if ($Phase -eq 'Preflight') {
    $pfUrls = @(); $pfFolder = (Get-Location).Path
    if (Test-Path -LiteralPath $ConfigFile) {
        try {
            $pfCfg = Import-MigDataFile -Path $ConfigFile
            foreach ($k in 'SourceUrl', 'TargetUrl') { if ($pfCfg.ContainsKey($k) -and "$($pfCfg[$k])" -and "$($pfCfg[$k])" -notmatch '//contoso') { $pfUrls += "$($pfCfg[$k])" } }
            $pfState = if ($StateFolder) { $StateFolder } elseif ($pfCfg.ContainsKey('StateFolder') -and "$($pfCfg['StateFolder'])") { "$($pfCfg['StateFolder'])" } else { '.\migration-state' }
            $pfFolder = if ([IO.Path]::IsPathRooted($pfState)) { $pfState } else { Join-Path (Split-Path -Parent (Resolve-Path -LiteralPath $ConfigFile).ProviderPath) $pfState }
        }
        catch { Write-Host "Couldn't read $ConfigFile ($($_.Exception.Message)). Checking without it." -ForegroundColor Yellow }
    }
    elseif ($StateFolder) { $pfFolder = $StateFolder }
    $pfFile = Join-Path $pfFolder ('preflight-{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    exit (Invoke-MigPreflight -Tool 'Dataverse migration toolkit' -Version $ToolkitVersion -Urls $pfUrls -OutFile $pfFile -NeedsPwsh74 -NeedsPac)
}
if ($PSVersionTable.PSVersion -lt [version]'7.4' -and $Phase -notin 'Init', 'SupportBundle') {
    $pw = Find-MigPwsh
    if (-not $pw) {
        Write-Host "-Phase $Phase needs PowerShell 7.4 or later; this is Windows PowerShell $($PSVersionTable.PSVersion), and no PowerShell 7.4+ was found." -ForegroundColor Red
        Write-Host 'Install it from https://aka.ms/powershell, or without admin rights: download PowerShell-7.x-win-x64.zip from'
        Write-Host 'https://github.com/PowerShell/PowerShell/releases and extract it to a folder named pwsh next to this script.'
        Write-Host 'Then run the same command again. To check this computer: .\Invoke-DataverseMigration.ps1 -Phase Preflight. Nothing was changed.'
        exit 2
    }
    Write-Host "Running -Phase $Phase in PowerShell $($pw.Version) ($($pw.Path)); this is Windows PowerShell $($PSVersionTable.PSVersion)." -ForegroundColor Cyan
    $relaunch = @("& '$($PSCommandPath -replace "'", "''")'")
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        $v = $kv.Value
        if ($v -is [Management.Automation.SwitchParameter]) { $relaunch += "-$($kv.Key):`$$("$($v.IsPresent)".ToLower())" }
        elseif ($v -is [int]) { $relaunch += "-$($kv.Key) $v" }
        elseif ($v -is [array]) { $relaunch += "-$($kv.Key) " + ((@($v) | ForEach-Object { "'" + ("$_" -replace "'", "''") + "'" }) -join ',') }
        else { $relaunch += "-$($kv.Key) '" + ("$v" -replace "'", "''") + "'" }
    }
    $relaunchCommand = '$global:LASTEXITCODE = 0; try { ' + ($relaunch -join ' ') + ' } catch { Write-Host $_ -ForegroundColor Red; exit 1 }; exit $LASTEXITCODE'
    & $pw.Path -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($relaunchCommand)))
    exit $LASTEXITCODE
}
function Get-MigSum($Items, [string]$Property) {
    # Sum of a numeric property; 0 for an empty list or missing values (Measure-Object returns nothing for empty input).
    $sum = 0
    foreach ($item in @($Items)) { if ($null -ne $item -and $item.PSObject.Properties[$Property] -and $null -ne $item.$Property) { $sum += $item.$Property } }
    return $sum
}

# =====================================================================================================================
#  Shared helpers: sign-in, Web API calls with retry, paging, metadata, parallel bulk writes, state
# =====================================================================================================================
<#
.SYNOPSIS
  Shared helpers for the Dataverse Standard-to-Full schema migration toolkit.

.DESCRIPTION
  Authentication, Web API calls with service-protection retry, paging, metadata
  helpers, and parallel bulk writes (CreateMultiple / UpdateMultiple).

  Sign-in uses the Power Platform CLI first-party public client with device code,
  the same approach as Collect-DataverseMigrationDiagnostics.ps1. One sign-in yields a
  refresh token that is used for the source org, the target org, and the Power
  Platform admin API. For unattended runs, pass -TokenCommand: a command line that
  prints an access token for the resource substituted into {resource}.
#>


$script:Ctx = [ordered]@{
    TenantId     = 'organizations'
    ClientId     = '9cee029c-6210-4654-90bb-17e6e9d36617'
    RefreshToken = $null
    TokenCommand = $null
    Tokens       = @{}
    LogFile      = $null
}

function Write-MigLog {
    param([string]$Message, [ValidateSet('Info', 'Success', 'Warning', 'Error')][string]$Level = 'Info')
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.ToUpper(), $Message
    $color = @{ Info = 'Gray'; Success = 'Green'; Warning = 'Yellow'; Error = 'Red' }[$Level]
    Write-Host $line -ForegroundColor $color
    if ($script:Ctx.LogFile) { Add-Content -Path $script:Ctx.LogFile -Value $line -Encoding utf8 }
}

function Initialize-MigrationSession {
    <#
    .SYNOPSIS Configures authentication and logging for the toolkit scripts.
    #>
    param(
        [string]$TenantId = 'organizations',
        [string]$TokenCommand,
        [string]$LogFile
    )
    $script:Ctx.TenantId = $TenantId
    $script:Ctx.TokenCommand = $TokenCommand
    if ($LogFile) {
        $dir = Split-Path -Parent $LogFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $script:Ctx.LogFile = $LogFile
    }
}

function Get-DeviceCodeRefreshToken {
    param([string]$Resource)
    $login = 'https://login.microsoftonline.com'
    $scope = $Resource.TrimEnd('/') + '/user_impersonation openid profile offline_access'
    $dc = Invoke-RestMethod -Method Post -Uri "$login/$($script:Ctx.TenantId)/oauth2/v2.0/devicecode" `
        -ContentType 'application/x-www-form-urlencoded' -Body @{ client_id = $script:Ctx.ClientId; scope = $scope }
    Write-Host ''
    Write-MigLog 'Sign-in is required once for this run (use an account that is System Administrator in both environments).' 'Warning'
    Write-Host "  Open: $($dc.verification_uri)"
    Write-Host "  Enter code: $($dc.user_code)" -ForegroundColor Yellow
    $interval = [Math]::Max(5, [int]$dc.interval)
    $deadline = (Get-Date).AddSeconds([int]$dc.expires_in)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        try {
            $t = Invoke-RestMethod -Method Post -Uri "$login/$($script:Ctx.TenantId)/oauth2/v2.0/token" -ContentType 'application/x-www-form-urlencoded' `
                -Body @{ grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; client_id = $script:Ctx.ClientId; device_code = $dc.device_code }
            $script:Ctx.RefreshToken = $t.refresh_token
            return $t
        }
        catch {
            $msg = "$($_.ErrorDetails.Message)"
            if ($msg -match 'authorization_pending') { continue }
            if ($msg -match 'slow_down') { $interval += 5; continue }
            throw
        }
    }
    throw 'The sign-in code expired. Run the script again.'
}

function Get-DvToken {
    <#
    .SYNOPSIS Returns a cached access token for a resource (Dataverse org URL or API audience).
    #>
    param([Parameter(Mandatory)][string]$Resource)
    $Resource = $Resource.TrimEnd('/')
    $cached = $script:Ctx.Tokens[$Resource]
    if ($cached -and $cached.Expires -gt (Get-Date).AddMinutes(5)) { return $cached.Token }

    if ($script:Ctx.TokenCommand) {
        $cmd = $script:Ctx.TokenCommand.Replace('{resource}', $Resource)
        $tok = "$(& ([scriptblock]::Create($cmd)) | Select-Object -Last 1)".Trim()
        if (-not $tok) { throw "TokenCommand returned no token for $Resource" }
        $script:Ctx.Tokens[$Resource] = @{ Token = $tok; Expires = (Get-Date).AddMinutes(40) }
        return $tok
    }
    if (-not $script:Ctx.RefreshToken) {
        $t = Get-DeviceCodeRefreshToken -Resource $Resource
    }
    else {
        $t = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$($script:Ctx.TenantId)/oauth2/v2.0/token" `
            -ContentType 'application/x-www-form-urlencoded' `
            -Body @{ grant_type = 'refresh_token'; client_id = $script:Ctx.ClientId; refresh_token = $script:Ctx.RefreshToken; scope = "$Resource/.default offline_access" }
        if ($t.refresh_token) { $script:Ctx.RefreshToken = $t.refresh_token }
    }
    $script:Ctx.Tokens[$Resource] = @{ Token = $t.access_token; Expires = (Get-Date).AddSeconds([int]$t.expires_in) }
    return $t.access_token
}

function Get-DvHeaders {
    param([string]$OrgUrl, [hashtable]$Extra)
    $h = @{
        Authorization      = 'Bearer ' + (Get-DvToken -Resource $OrgUrl)
        Accept             = 'application/json'
        'OData-MaxVersion' = '4.0'
        'OData-Version'    = '4.0'
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $h[$k] = $Extra[$k] } }
    return $h
}

function Invoke-Dv {
    <#
    .SYNOPSIS Calls the Dataverse Web API with retry on throttling (429), transient 5xx, and metadata locks.
    #>
    param(
        [Parameter(Mandatory)][string]$OrgUrl,
        [Parameter(Mandatory)][string]$Path,
        [string]$Method = 'GET',
        [object]$Body,
        [hashtable]$Headers,
        [int]$MaxAttempts = 20
    )
    $uri = if ($Path -match '^https://') { $Path } else { $OrgUrl.TrimEnd('/') + '/api/data/v9.2/' + $Path }
    $json = if ($null -eq $Body) { $null } elseif ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 30 -Compress }
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $p = @{ Uri = $uri; Method = $Method; Headers = (Get-DvHeaders -OrgUrl $OrgUrl -Extra $Headers); TimeoutSec = 600 }
            if ($null -ne $json) { $p.Body = [Text.Encoding]::UTF8.GetBytes($json); $p.ContentType = 'application/json; charset=utf-8' }
            $r = Invoke-WebRequest @p -SkipHttpErrorCheck
        }
        catch {
            Start-Sleep -Seconds (3 * $attempt); continue
        }
        $code = [int]$r.StatusCode
        if ($code -lt 300) {
            if ($r.Content -and "$($r.Headers['Content-Type'])" -match 'json') { return ($r.Content | ConvertFrom-Json -DateKind String -Depth 50) }
            return $null
        }
        $text = "$($r.Content)"
        $retryable = $code -eq 429 -or $code -ge 500 -or $text -match 'Cannot start another|try again|deadlock|SqlLock|0x80044150'
        if ($retryable -and $attempt -lt $MaxAttempts) {
            $wait = 0
            if ($r.Headers['Retry-After']) { [int]::TryParse("$($r.Headers['Retry-After'])", [ref]$wait) | Out-Null }
            if ($wait -le 0) { $wait = [Math]::Min(5 * $attempt, 60) }
            Start-Sleep -Seconds $wait; continue
        }
        throw "Dataverse $Method $uri failed ($code): $($text.Substring(0, [Math]::Min(1200, $text.Length)))"
    }
    throw "Dataverse $Method $uri failed after $MaxAttempts attempts."
}

function Get-DvAll {
    <#
    .SYNOPSIS Reads every page of a collection. With -TrackChanges, returns rows plus the delta link.
    #>
    param(
        [Parameter(Mandatory)][string]$OrgUrl,
        [Parameter(Mandatory)][string]$Path,
        [switch]$TrackChanges,
        [int]$PageSize = 5000,
        [switch]$Annotations
    )
    $prefer = @("odata.maxpagesize=$PageSize")
    if ($TrackChanges) { $prefer += 'odata.track-changes' }
    if ($Annotations) { $prefer += 'odata.include-annotations="Microsoft.Dynamics.CRM.lookuplogicalname"' }
    $h = @{ Prefer = ($prefer -join ',') }
    $rows = [System.Collections.Generic.List[object]]::new()
    $next = $Path; $delta = $null
    while ($next) {
        $page = Invoke-Dv -OrgUrl $OrgUrl -Path $next -Headers $h
        if ($page.PSObject.Properties['value']) { foreach ($v in $page.value) { $rows.Add($v) } }
        $next = if ($page.PSObject.Properties['@odata.nextLink']) { $page.'@odata.nextLink' } else { $null }
        if ($page.PSObject.Properties['@odata.deltaLink']) { $delta = $page.'@odata.deltaLink' }
    }
    if ($TrackChanges) { return [pscustomobject]@{ Rows = $rows; DeltaLink = $delta } }
    return $rows
}

function Get-DvTableMetadata {
    <#
    .SYNOPSIS Returns entity set, keys, attributes, and lookup navigation properties for a table.
    #>
    param([Parameter(Mandatory)][string]$OrgUrl, [Parameter(Mandatory)][string]$LogicalName)
    $e = Invoke-Dv -OrgUrl $OrgUrl -Path ("EntityDefinitions(LogicalName='$LogicalName')?`$select=LogicalName,EntitySetName,PrimaryIdAttribute,PrimaryNameAttribute,ObjectTypeCode,ChangeTrackingEnabled,IsManaged,OwnershipType" +
        "&`$expand=Attributes(`$select=LogicalName,AttributeType,AttributeOf,IsValidForCreate,IsValidForUpdate,IsValidForRead,SourceType,IsCustomAttribute,IsPrimaryId)," +
        "ManyToOneRelationships(`$select=ReferencingAttribute,ReferencedEntity,ReferencingEntityNavigationPropertyName,ReferencedAttribute)")
    $nav = @{}
    foreach ($r in $e.ManyToOneRelationships) {
        if (-not $nav.ContainsKey($r.ReferencingAttribute)) { $nav[$r.ReferencingAttribute] = @{} }
        $nav[$r.ReferencingAttribute][$r.ReferencedEntity] = $r.ReferencingEntityNavigationPropertyName
    }
    [pscustomobject]@{
        LogicalName    = $e.LogicalName
        EntitySetName  = $e.EntitySetName
        PrimaryId      = $e.PrimaryIdAttribute
        PrimaryName    = $e.PrimaryNameAttribute
        ChangeTracking = [bool]$e.ChangeTrackingEnabled
        IsManaged      = [bool]$e.IsManaged
        Ownership      = "$($e.OwnershipType)"
        Attributes     = $e.Attributes
        Nav            = $nav
    }
}

function Get-DvEntitySetMap {
    param([Parameter(Mandatory)][string]$OrgUrl)
    $map = @{}
    foreach ($e in (Get-DvAll -OrgUrl $OrgUrl -Path 'EntityDefinitions?$select=LogicalName,EntitySetName')) { $map[$e.LogicalName] = $e.EntitySetName }
    return $map
}

function Invoke-DvBulkWrite {
    <#
    .SYNOPSIS Writes rows with CreateMultiple/UpdateMultiple in parallel batches and returns rows that failed.
    .DESCRIPTION A failed batch is retried row by row so one bad record doesn't block the rest.
    #>
    param(
        [Parameter(Mandatory)][string]$OrgUrl,
        [Parameter(Mandatory)][string]$EntitySetName,
        [Parameter(Mandatory)][string]$LogicalName,
        [Parameter(Mandatory)][ValidateSet('CreateMultiple', 'UpdateMultiple', 'UpsertMultiple')][string]$Message,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.IList]$Rows,
        [int]$BatchSize = 500,
        [int]$ThrottleLimit = 6,
        [hashtable]$Headers
    )
    if ($Rows.Count -eq 0) { return @() }
    $base = $OrgUrl.TrimEnd('/') + '/api/data/v9.2/'
    $type = "Microsoft.Dynamics.CRM.$LogicalName"
    $batches = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Rows.Count; $i += $BatchSize) {
        $end = [Math]::Min($i + $BatchSize, $Rows.Count) - 1
        $batches.Add(@($Rows[$i..$end]))
    }
    $extra = if ($Headers) { $Headers } else { @{} }
    $all = [System.Collections.Generic.List[object]]::new()
    $groupSize = [Math]::Max(1, $ThrottleLimit * 8)
    for ($g = 0; $g -lt $batches.Count; $g += $groupSize) {
        # fresh token per group so a long table can't outlive it
        $token = Get-DvToken -Resource $OrgUrl
        $failures = $batches.GetRange($g, [Math]::Min($groupSize, $batches.Count - $g)) | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            $batch = $_
            $hdr = @{ Authorization = "Bearer $using:token"; Accept = 'application/json'; 'OData-MaxVersion' = '4.0'; 'OData-Version' = '4.0' }
            $ex = $using:extra
            foreach ($k in $ex.Keys) { $hdr[$k] = $ex[$k] }
            $url = $using:base + $using:EntitySetName + '/Microsoft.Dynamics.CRM.' + $using:Message
            $odataType = $using:type
            $send = {
                param($items)
                $targets = foreach ($it in $items) { $o = [ordered]@{ '@odata.type' = $odataType }; foreach ($k in $it.Keys) { $o[$k] = $it[$k] }; $o }
                $body = @{ Targets = @($targets) } | ConvertTo-Json -Depth 20 -Compress
                for ($a = 1; $a -le 10; $a++) {
                    try {
                        $r = Invoke-WebRequest -Uri $url -Method Post -Headers $hdr -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
                            -ContentType 'application/json; charset=utf-8' -SkipHttpErrorCheck -TimeoutSec 900
                    }
                    catch { Start-Sleep -Seconds (3 * $a); continue }
                    $c = [int]$r.StatusCode
                    if ($c -lt 300) { return $null }
                    $txt = "$($r.Content)"
                    if ($c -eq 429 -or $c -ge 500 -or $txt -match 'try again|deadlock|SqlLock') {
                        $w = 0; if ($r.Headers['Retry-After']) { [int]::TryParse("$($r.Headers['Retry-After'])", [ref]$w) | Out-Null }
                        Start-Sleep -Seconds ([Math]::Max($w, [Math]::Min(5 * $a, 60))); continue
                    }
                    return "$c $($txt.Substring(0, [Math]::Min(600, $txt.Length)))"
                }
                return 'retries exhausted'
            }
            $err = & $send $batch
            if ($err) {
                foreach ($row in $batch) {
                    $e2 = & $send @(, $row)
                    if ($e2) { [pscustomobject]@{ Row = $row; Error = $e2 } }
                }
            }
        }
        foreach ($x in @($failures | Where-Object { $_ })) { $all.Add($x) }
    }
    return @($all)
}

function Invoke-DvParallelRequests {
    <#
    .SYNOPSIS Sends independent Web API requests (@{Method; Path; Body}) in parallel; returns the ones that failed.
    #>
    param(
        [Parameter(Mandatory)][string]$OrgUrl,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.IList]$Requests,
        [int]$ThrottleLimit = 8,
        [hashtable]$Headers
    )
    if ($Requests.Count -eq 0) { return @() }
    $base = $OrgUrl.TrimEnd('/') + '/api/data/v9.2/'
    $extra = if ($Headers) { $Headers } else { @{} }
    $reqList = [System.Collections.Generic.List[object]]::new(); foreach ($q in $Requests) { $reqList.Add($q) }
    $all = [System.Collections.Generic.List[object]]::new()
    $groupSize = [Math]::Max(1, $ThrottleLimit * 50)
    for ($g = 0; $g -lt $reqList.Count; $g += $groupSize) {
        # fresh token per group so a long table can't outlive it
        $token = Get-DvToken -Resource $OrgUrl
        $failures = $reqList.GetRange($g, [Math]::Min($groupSize, $reqList.Count - $g)) | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
            $q = $_
            $hdr = @{ Authorization = "Bearer $using:token"; Accept = 'application/json'; 'OData-MaxVersion' = '4.0'; 'OData-Version' = '4.0' }
            $ex = $using:extra
            foreach ($k in $ex.Keys) { $hdr[$k] = $ex[$k] }
            $p = @{ Uri = ($using:base + $q.Path); Method = $q.Method; Headers = $hdr; SkipHttpErrorCheck = $true; TimeoutSec = 600 }
            if ($null -ne $q.Body) { $p.Body = [Text.Encoding]::UTF8.GetBytes(($q.Body | ConvertTo-Json -Depth 20 -Compress)); $p.ContentType = 'application/json; charset=utf-8' }
            $err = 'retries exhausted'
            for ($a = 1; $a -le 10; $a++) {
                try { $r = Invoke-WebRequest @p } catch { Start-Sleep -Seconds (3 * $a); continue }
                $c = [int]$r.StatusCode
                if ($c -lt 300 -or ($q.Method -eq 'DELETE' -and $c -eq 404)) { $err = $null; break }
                $txt = "$($r.Content)"
                if ($c -eq 429 -or $c -ge 500 -or $txt -match 'try again|deadlock|SqlLock') {
                    $w = 0; if ($r.Headers['Retry-After']) { [int]::TryParse("$($r.Headers['Retry-After'])", [ref]$w) | Out-Null }
                    Start-Sleep -Seconds ([Math]::Max($w, [Math]::Min(5 * $a, 60))); continue
                }
                $err = "$c $($txt.Substring(0, [Math]::Min(600, $txt.Length)))"; break
            }
            if ($err) { [pscustomobject]@{ Request = $q; Error = $err } }
        }
        foreach ($x in @($failures | Where-Object { $_ })) { $all.Add($x) }
    }
    return @($all)
}

function Get-StateFile {
    param([Parameter(Mandatory)][string]$Path)
    if (Test-Path $Path) { return (Get-Content $Path -Raw | ConvertFrom-Json -AsHashtable -DateKind String) }
    return @{}
}

function Save-StateFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable]$State)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp"
    $State | ConvertTo-Json -Depth 20 | Set-Content -Path $tmp -Encoding utf8
    Move-Item -Path $tmp -Destination $Path -Force
}

# =====================================================================================================================
#  Step: Copy-EnvironmentSettings
# =====================================================================================================================
function Copy-EnvironmentSettings {
    <#
    .SYNOPSIS
      Compares organization settings between the source and target orgs and (with -Apply) copies them to the target.

    .DESCRIPTION
      Copies the settings that a new environment doesn't inherit and that affect how migrated data and apps behave:
      file-size limit, blocked attachment extensions, fiscal calendar, number/currency precision, name format,
      auditing switches, session/inactivity timeouts, and similar. Base currency and base language can't be changed
      after an org is created; they're reported only. Writes settings-compare.csv.

    .EXAMPLE
      .\Copy-EnvironmentSettings.ps1 -SourceUrl https://contoso.crm.dynamics.com -TargetUrl https://contoso-full.crm.dynamics.com -Apply
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [switch]$Apply,
        [string]$StateFolder = '.\migration-state',
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    if ($SourceUrl -eq $TargetUrl) { throw 'SourceUrl and TargetUrl are the same org.' }
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "settings-$(Get-Date -Format 'yyyyMMdd-HHmmss').log")

    $copy = @('maxuploadfilesize', 'blockedattachments', 'fiscalcalendarstart', 'fiscalperiodtype', 'fiscalyeardisplaycode', 'fiscalperiodformatperiod', 'fiscalyearformat',
        'pricingdecimalprecision', 'fullnameconventioncode', 'currencydisplayoption', 'currencyformatcode', 'negativeformatcode', 'dateformatcode', 'timeformatcode',
        'isauditenabled', 'isuseraccessauditenabled', 'auditretentionperiodv2', 'sessiontimeoutenabled', 'sessiontimeoutinmins', 'sessiontimeoutreminderinmins',
        'inactivitytimeoutenabled', 'inactivitytimeoutinmins', 'inactivitytimeoutreminderinmins', 'enablebingmapsintegration', 'isdefaultcountrycodecheckenabled',
        'defaultcountrycode', 'maxrecordsforexporttoexcel', 'allowautoresponsecreation', 'isautosaveenabled', 'globalhelpurlenabled', 'isappmode', 'plugintracelogsetting',
        'enableunifiedinterfaceshellrefresh', 'localeid')
    $reportOnly = @('languagecode', '_basecurrencyid_value', 'schematype')
    $sel = ($copy + @('organizationid', 'languagecode', '_basecurrencyid_value')) -join ','
    function Get-Org($url) {
        $o = (Invoke-Dv -OrgUrl $url -Path "organizations?`$select=$sel").value[0]
        $cur = (Invoke-Dv -OrgUrl $url -Path "transactioncurrencies($($o._basecurrencyid_value))?`$select=isocurrencycode").isocurrencycode
        $o | Add-Member -NotePropertyName basecurrency -NotePropertyValue $cur -Force
        return $o
    }
    $s = Get-Org $SourceUrl; $t = Get-Org $TargetUrl
    $rows = foreach ($k in $copy + @('languagecode', 'basecurrency')) {
        $sv = $s.PSObject.Properties[$k]; $tv = $t.PSObject.Properties[$k]
        if (-not $sv -or -not $tv) { continue }
        [pscustomobject]@{ Setting = $k; Source = "$($sv.Value)"; Target = "$($tv.Value)"; Same = ("$($sv.Value)" -eq "$($tv.Value)"); Copyable = $k -in $copy }
    }
    $diff = @($rows | Where-Object { -not $_.Same })
    $script:MigLastSettings = [pscustomobject]@{ Differ = @($diff | Where-Object Copyable).Count; ReportOnly = @($diff | Where-Object { -not $_.Copyable }).Count }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $rows | Export-Csv (Join-Path $StateFolder 'settings-compare.csv') -NoTypeInformation -Encoding utf8
    foreach ($d in $diff) { Write-MigLog ("{0,-36} source={1}  target={2}{3}" -f $d.Setting, $d.Source.Substring(0, [Math]::Min(60, $d.Source.Length)), $d.Target.Substring(0, [Math]::Min(60, $d.Target.Length)), $(if ($d.Copyable) { '' } else { '  (fixed at creation; report only)' })) 'Warning' }
    if ($Apply) {
        $body = @{}
        foreach ($d in ($diff | Where-Object Copyable)) { $body[$d.Setting] = $s.($d.Setting) }
        if ($body.Count) {
            Invoke-Dv -OrgUrl $TargetUrl -Method PATCH -Path "organizations($($t.organizationid))" -Body $body | Out-Null
            Write-MigLog "Applied $($body.Count) setting(s) to the target: $($body.Keys -join ', ')" 'Success'
        }
    }
    Write-MigLog "$($diff.Count) setting(s) differ; details in settings-compare.csv" $(if ($diff.Count) { 'Warning' } else { 'Success' })
}

# =====================================================================================================================
#  Customization scope: your publishers and solutions (found on every run), packaging plan, coverage, your solutions
# =====================================================================================================================
$script:MsPublisherPattern = '^(microsoft|dynamics|msdyn|adxstudio|corehr|qmsanchor)'
$script:MsFriendlyPattern = '^(Microsoft|Dynamics)\b'
$script:MsPrefixes = @('adx', 'cdm', 'msa', 'mscrm', 'msdyn', 'msdynce', 'msdyncrm', 'msdynmkt', 'msdyusd', 'mserp', 'msevtmgt', 'msfp', 'msfsi', 'msft', 'mshc', 'msiot', 'msnfp', 'mspcat', 'mspp', 'msvi')
$script:ComponentKinds = @{
    1 = 'Table'; 2 = 'Column'; 3 = 'Relationship'; 9 = 'Choice'; 10 = 'Relationship'; 14 = 'Key'; 20 = 'Security role'; 24 = 'Form'; 26 = 'View'
    29 = 'Process'; 31 = 'Report'; 36 = 'Email template'; 44 = 'Duplicate detection rule'; 46 = 'Table mapping'; 50 = 'Ribbon'; 59 = 'Chart'
    60 = 'Form'; 61 = 'Web resource'; 62 = 'Site map'; 63 = 'Connection role'; 65 = 'Hierarchy rule'; 66 = 'Custom control'; 70 = 'Field security profile'
    80 = 'Model-driven app'; 90 = 'Plug-in type'; 91 = 'Plug-in assembly'; 92 = 'Plug-in step'; 93 = 'Plug-in step image'; 95 = 'Service endpoint'
    150 = 'Routing rule'; 152 = 'SLA'; 154 = 'Record creation rule'; 161 = 'Mobile offline profile'; 300 = 'Canvas app'; 371 = 'Connector'; 372 = 'Connector'
    380 = 'Environment variable'; 381 = 'Environment variable value'; 400 = 'AI project type'; 401 = 'AI project'; 402 = 'AI configuration'
}
$script:AutomationEntities = @('connectionreference', 'connector', 'customapi', 'customapirequestparameter', 'customapiresponseproperty', 'environmentvariabledefinition')
# Listed in the README under NOT COVERED: moved with their own solution export/import, not by the transport solutions.
$script:NotCoveredEntityPattern = '^(bot|botcomponent|msdyn_ai|msdyn_dataflow|powerpage|desktopflow|flowmachine|adx_|mspp_)'

function Get-MigBucket([int]$Type, [string]$Entity, [int]$Category = -1) {
    # Which transport solution a component travels in: Core (schema and roles, deployed in Prepare), Apps (deployed in
    # Prepare after Core), or Automation (deployed at cutover). Skip = environment-specific; NotCovered = see README.
    if ($Type -eq 381 -or $Entity -eq 'environmentvariablevalue') { return 'Skip' }
    if ($Type -in 400, 401, 402 -or ($Entity -and $Entity -match $script:NotCoveredEntityPattern)) { return 'NotCovered' }
    if ($Type -eq 29 -and $Category -ge 0 -and $Category -notin 0, 2, 3, 4, 5) { return 'NotCovered' }
    if ($Type -in 62, 80, 300) { return 'Apps' }
    if ($Type -in 29, 90, 91, 92, 93, 95, 150, 151, 152, 153, 154, 155, 371, 372, 380 -or $Entity -in $script:AutomationEntities) { return 'Automation' }
    if ($Entity) { return 'Apps' }
    return 'Core'
}
function ConvertTo-MigPrefix([string]$Value) {
    $x = "$Value".Trim().ToLowerInvariant().TrimEnd('_')
    if ($x) { return "$($x)_" }
    return $null
}
function ConvertTo-MigExcludeKey([string]$Value) {
    # IDs match with or without braces, in any case (v1.5.2); names match as written (without regard to case).
    $v = "$Value".Trim()
    if ($v -match '^\{?([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\}?$') { return $Matches[1].ToLowerInvariant() }
    return $v
}
function Get-MigNamePrefix([string]$Name) {
    if ("$Name" -match '^([A-Za-z0-9]+)_') { return "$($Matches[1].ToLowerInvariant())_" }
    return $null
}
function Test-MigPrefix([string]$Name, [string[]]$Prefixes) {
    foreach ($p in @($Prefixes)) { if ($p -and "$Name".StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}
function Get-MigPrefixClass($Scope, [string]$Name) {
    # customer = one of your prefixes; other = a non-Microsoft publisher that isn't yours; microsoft; excluded; none; unknown
    if (Test-MigPrefix $Name $Scope.Prefixes) { return 'customer' }
    $p = Get-MigNamePrefix $Name
    if (-not $p) { return 'none' }
    if ($p -in $Scope.ExcludedPrefixes) { return 'excluded' }
    if ($Scope.MicrosoftPrefixes.Contains($p)) { return 'microsoft' }
    if ($Scope.PrefixOwner.ContainsKey($p)) { return $Scope.PrefixOwner[$p].Class }
    return 'unknown'
}
function Get-MigSolutionMembers([string]$OrgUrl, [string]$UniqueName) {
    # objectid -> component type for one solution (root components, and subcomponents that are listed on their own because
    # their root is included without all subcomponents), or $null if the solution doesn't exist
    $s = @((Invoke-Dv -OrgUrl $OrgUrl -Path "solutions?`$select=solutionid&`$filter=uniquename eq '$($UniqueName.Replace("'", "''"))'").value)
    if (-not $s.Count) { return $null }
    $rows = @(Get-DvAll -OrgUrl $OrgUrl -Path "solutioncomponents?`$select=solutioncomponentid,objectid,componenttype,rootcomponentbehavior,rootsolutioncomponentid&`$filter=_solutionid_value eq $($s[0].solutionid)")
    $behavior = @{}; foreach ($r in $rows) { $behavior["$($r.solutioncomponentid)"] = [int]$r.rootcomponentbehavior }
    $m = @{}
    foreach ($r in $rows) {
        if ($r.rootsolutioncomponentid -and $behavior["$($r.rootsolutioncomponentid)"] -eq 0) { continue }
        $m["$($r.objectid)".ToLowerInvariant()] = [int]$r.componenttype
    }
    return $m
}
function Get-MigComponentIndex([string]$OrgUrl) {
    # Natural keys for components that get a new ID when they're imported into another org: tables, columns, choices,
    # relationships, model-driven and canvas apps, site maps, web resources, connection references, environment variables.
    # Forms, views, charts, security roles, and processes keep their ID, so the ID is their key.
    $byId = @{}; $byKey = @{}
    $put = { param($id, [string]$kind, [string]$name) if ($id -and $name) { $k = "$kind|$name".ToLowerInvariant(); $i = "$id".ToLowerInvariant(); $byId[$i] = $k; $byKey[$k] = $i } }
    foreach ($e in (Get-DvAll -OrgUrl $OrgUrl -Path 'EntityDefinitions?$select=LogicalName,MetadataId&$expand=Attributes($select=LogicalName,MetadataId;$filter=IsCustomAttribute eq true)')) {
        & $put $e.MetadataId 'table' $e.LogicalName
        foreach ($a in @($e.Attributes)) { & $put $a.MetadataId 'column' "$($e.LogicalName).$($a.LogicalName)" }
    }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'GlobalOptionSetDefinitions?$select=Name,MetadataId')) { & $put $x.MetadataId 'choice' $x.Name }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'RelationshipDefinitions?$select=SchemaName,MetadataId&$filter=IsCustomRelationship eq true')) { & $put $x.MetadataId 'relationship' $x.SchemaName }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'appmodules?$select=appmoduleid,uniquename')) { & $put $x.appmoduleid 'appmodule' $x.uniquename }
    # sitemaps: an unfiltered query returns only the default site map
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'sitemaps?$select=sitemapid,sitemapnameunique&$filter=sitemapnameunique ne null')) { & $put $x.sitemapid 'sitemap' $x.sitemapnameunique }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'canvasapps?$select=canvasappid,name')) { & $put $x.canvasappid 'canvasapp' $x.name }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'webresourceset?$select=webresourceid,name&$filter=ismanaged eq false')) { & $put $x.webresourceid 'webresource' $x.name }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'connectionreferences?$select=connectionreferenceid,connectionreferencelogicalname')) { & $put $x.connectionreferenceid 'connectionreference' $x.connectionreferencelogicalname }
    foreach ($x in (Get-DvAll -OrgUrl $OrgUrl -Path 'environmentvariabledefinitions?$select=environmentvariabledefinitionid,schemaname')) { & $put $x.environmentvariabledefinitionid 'environmentvariable' $x.schemaname }
    [pscustomobject]@{ ById = $byId; ByKey = $byKey }
}
function Get-MigComponentKey($Index, [string]$Id) {
    $i = "$Id".ToLowerInvariant()
    if ($Index.ById.ContainsKey($i)) { return $Index.ById[$i] }
    return "id|$i"
}
function Get-MigKeySet($Index, $Members) {
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($Members) { foreach ($id in $Members.Keys) { [void]$set.Add((Get-MigComponentKey $Index $id)) } }
    return , $set
}
function Get-SolutionZipInfo([string]$Zip) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $Zip))
    try {
        $r = [IO.StreamReader]::new($z.GetEntry('solution.xml').Open()); [xml]$x = $r.ReadToEnd(); $r.Close()
        # solutions this one needs, from the missing-dependency list the platform writes into every export
        $req = @($x.SelectNodes('//MissingDependencies/MissingDependency/Required') | ForEach-Object { ($_.GetAttribute('solution') -replace '\s*\([^)]*\)\s*$', '').Trim() } | Where-Object { $_ } | Sort-Object -Unique)
        return [pscustomobject]@{ Name = $x.ImportExportXml.SolutionManifest.UniqueName; Version = [version]$x.ImportExportXml.SolutionManifest.Version; Managed = $x.ImportExportXml.SolutionManifest.Managed -eq '1'; RequiredSolutions = $req }
    }
    finally { $z.Dispose() }
}

function Get-MigrationScope {
    <#
    .SYNOPSIS
      Finds your publishers, your unmanaged solutions, and non-Microsoft managed solutions in the source (read-only).

    .DESCRIPTION
      Your publishers are the publishers of your unmanaged solutions, the org's default publishers (Default Publisher,
      CDS Default Publisher), and the transport publisher. Microsoft publishers never count. Their prefixes, plus -Prefix,
      are the schema prefixes that are packaged and copied. This runs in every phase, so solutions, publishers, and
      components created since the last run are picked up. -Discover:$false keeps only -Prefix (the v1.2 behavior).
      -IgnoreSolution (managed or unmanaged, v1.5.1) leaves a solution out completely: it isn't yours, isn't a managed
      prerequisite, and its components (listed in IgnoredIds and IgnoredTableIds) are left out by Get-MigrationPackagePlan.
    #>
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [string]$PublisherUniqueName,
        [string[]]$TransportSolutions = @(),
        [string[]]$Prefix = @(),
        [string[]]$ExcludePrefix = @(),
        [string[]]$ExcludeSolution = @(),
        [string[]]$IgnoreSolution = @(),
        [string[]]$IncludePublisher = @(),
        [bool]$Discover = $true
    )
    $exPfx = @($ExcludePrefix | ForEach-Object { ConvertTo-MigPrefix $_ } | Where-Object { $_ })
    $pubs = @(Get-DvAll -OrgUrl $SourceUrl -Path 'publishers?$select=publisherid,uniquename,friendlyname,customizationprefix,customizationoptionvalueprefix,description')
    $sols = @(Get-DvAll -OrgUrl $SourceUrl -Path 'solutions?$select=solutionid,uniquename,friendlyname,version,ismanaged,description,_publisherid_value,_parentsolutionid_value&$filter=isvisible eq true')
    $IgnoreSolution = @($IgnoreSolution | Where-Object { $_ } | Sort-Object -Unique)
    # patches of an ignored solution are ignored with it
    $ignoredParentIds = @($sols | Where-Object { $_.uniquename -in $IgnoreSolution } | ForEach-Object { "$($_.solutionid)".ToLowerInvariant() })
    $IgnoreSolution = @(@($IgnoreSolution) + @($sols | Where-Object { $_._parentsolutionid_value -and "$($_._parentsolutionid_value)".ToLowerInvariant() -in $ignoredParentIds } | ForEach-Object uniquename) | Sort-Object -Unique)
    $isOwn = { param($s) -not $s.ismanaged -and $s.uniquename -ne 'Default' -and $s.uniquename -notin $TransportSolutions -and $s.uniquename -notin $ExcludeSolution -and $s.uniquename -notin $IgnoreSolution }
    # ---- IgnoreSolutions: the solutions, and the components they own (objectid -> solution unique name). A component that
    # an ignored solution only references (a Microsoft or partner table it customizes, for example) stays in scope.
    # Ownership comes from Dataverse's base solution of the component (dependency records; patches count as their parent;
    # unmanaged components have the unmanaged Active solution as base). Without a dependency record, the ignored solution
    # owns it only if no managed solution outside its family has it.
    $reservedIgnored = @($IgnoreSolution | Where-Object { $_ -in @('Default', 'Active', 'System', 'Basic') + @($TransportSolutions) })
    $ignoredSols = [System.Collections.Generic.List[object]]::new()
    $ignoredIds = @{}
    $ignoredTableIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $unknownIgnored = @()
    $allSols = @{}
    if (@($IgnoreSolution | Where-Object { $_ -notin $reservedIgnored }).Count) {
        foreach ($x in (Get-DvAll -OrgUrl $SourceUrl -Path 'solutions?$select=solutionid,uniquename,ismanaged,_parentsolutionid_value')) { $allSols["$($x.solutionid)".ToLowerInvariant()] = $x }
    }
    $rootOf = { param([string]$Id) $x = $allSols[$Id]; if ($x -and $x._parentsolutionid_value) { "$($x._parentsolutionid_value)".ToLowerInvariant() } else { $Id } }
    $inFilter = { param([string]$Property, $Ids) "Microsoft.Dynamics.CRM.In(PropertyName='$Property',PropertyValues=[" + ((@($Ids) | ForEach-Object { "'$_'" }) -join ',') + '])' }
    foreach ($n in @($IgnoreSolution | Where-Object { $_ -notin $reservedIgnored })) {
        $s = @($sols | Where-Object uniquename -eq $n | Select-Object -First 1)
        if (-not $s.Count) { $unknownIgnored += $n; continue }
        $sid = "$($s[0].solutionid)".ToLowerInvariant()
        $fam = & $rootOf $sid
        $rows = @(Get-DvAll -OrgUrl $SourceUrl -Path "solutioncomponents?`$select=objectid,componenttype&`$filter=_solutionid_value eq $sid")
        $inSols = @{}; $baseOf = @{}
        $memberIds = @($rows | ForEach-Object { "$($_.objectid)".ToLowerInvariant() } | Sort-Object -Unique)
        for ($i = 0; $i -lt $memberIds.Count; $i += 60) {
            $batch = @($memberIds[$i..([Math]::Min($i + 60, $memberIds.Count) - 1)])
            foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "solutioncomponents?`$select=objectid,_solutionid_value&`$filter=$(& $inFilter 'objectid' $batch)")) {
                $k = "$($r.objectid)".ToLowerInvariant()
                if (-not $inSols.ContainsKey($k)) { $inSols[$k] = [System.Collections.Generic.List[string]]::new() }
                $inSols[$k].Add("$($r._solutionid_value)".ToLowerInvariant())
            }
            foreach ($side in 'required', 'dependent') {
                foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "dependencies?`$select=$($side)componentobjectid,$($side)componentbasesolutionid&`$filter=$(& $inFilter "$($side)componentobjectid" $batch)")) {
                    $k = "$($r."$($side)componentobjectid")".ToLowerInvariant(); $b = "$($r."$($side)componentbasesolutionid")".ToLowerInvariant()
                    if ($b -and -not $baseOf.ContainsKey($k)) { $baseOf[$k] = $b }
                }
            }
        }
        $owned = 0
        foreach ($r in $rows) {
            $k = "$($r.objectid)".ToLowerInvariant()
            $isOwned = if ($baseOf.ContainsKey($k) -and $allSols.ContainsKey($baseOf[$k])) {
                $b = $baseOf[$k]
                if ($s[0].ismanaged) { (& $rootOf $b) -eq $fam } else { -not $allSols[$b].ismanaged }
            }
            else { -not @(@($inSols[$k]) | Where-Object { $_ -and $allSols.ContainsKey($_) -and $allSols[$_].ismanaged -and (& $rootOf $_) -ne $fam }).Count }
            if (-not $isOwned) { continue }
            $owned++
            if (-not $ignoredIds.ContainsKey($k)) { $ignoredIds[$k] = $s[0].uniquename }
            if ([int]$r.componenttype -eq 1) { [void]$ignoredTableIds.Add($k) }
        }
        $ignoredSols.Add([pscustomobject]@{ Id = $sid; UniqueName = $s[0].uniquename; FriendlyName = $s[0].friendlyname; Version = $s[0].version
                Managed = [bool]$s[0].ismanaged; Components = $owned; Referenced = $rows.Count - $owned })
    }
    $msPrefixes = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $script:MsPrefixes) { [void]$msPrefixes.Add("$($p)_") }
    $publishers = [System.Collections.Generic.List[object]]::new()
    $flagged = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $pubs) {
        $pfx = ConvertTo-MigPrefix $p.customizationprefix
        $ms = -not $pfx -or $msPrefixes.Contains($pfx) -or "$($p.uniquename)" -match $script:MsPublisherPattern -or "$($p.friendlyname)" -match $script:MsFriendlyPattern
        $own = @($sols | Where-Object { $_._publisherid_value -eq $p.publisherid -and (& $isOwn $_) } | ForEach-Object uniquename)
        $why = @()
        if ($own.Count) { $why += "owns $($own -join ', ')" }
        if ("$($p.uniquename)" -like 'DefaultPublisher*' -or "$($p.friendlyname)" -like 'CDS Default Publisher*') { $why += 'default publisher' }
        if ($PublisherUniqueName -and $p.uniquename -eq $PublisherUniqueName) { $why += 'transport publisher' }
        $listed = @($IncludePublisher | Where-Object { $_ -and ($_ -eq $p.uniquename -or $_ -eq $p.friendlyname -or (ConvertTo-MigPrefix $_) -eq $pfx) })
        if ($listed.Count) { $why += 'Publishers setting' }
        $customer = (($Discover -and -not $ms -and $why.Count -gt 0) -or $listed.Count) -and $pfx -notin $exPfx
        if ($Discover -and $ms -and $own.Count) {
            $flagged.Add([pscustomobject]@{ Kind = 'Publisher'; Name = $p.uniquename; Id = $p.publisherid
                    Reason = "owns unmanaged solution(s) $($own -join ', ') but looks like a Microsoft publisher, so it isn't included"
                    Action = 'Add its prefix to Prefixes to include it, or list the solution(s) in ExcludeSolutions' })
        }
        $included = if ($customer) { 'yes' } elseif ($ms) { 'no (Microsoft)' } elseif ($pfx -in $exPfx) { 'no (ExcludePrefixes)' } elseif (-not $Discover) { 'no (DiscoverCustomizations is off)' } else { 'no (no unmanaged solution here)' }
        $publishers.Add([pscustomobject]@{ Id = $p.publisherid; UniqueName = $p.uniquename; FriendlyName = $p.friendlyname; Prefix = $pfx
                OptionValuePrefix = $p.customizationoptionvalueprefix; Description = $p.description; Microsoft = [bool]$ms; Customer = [bool]$customer
                Included = $included; Reason = ($why -join '; ') })
    }
    $byId = @{}; foreach ($p in $publishers) { $byId[$p.Id] = $p }
    $rank = @{ customer = 3; microsoft = 2; other = 1 }
    $owner = @{}
    foreach ($p in $publishers) {
        if (-not $p.Prefix) { continue }
        if ($p.Microsoft) { [void]$msPrefixes.Add($p.Prefix) }
        $class = if ($p.Customer) { 'customer' } elseif ($p.Microsoft) { 'microsoft' } else { 'other' }
        if (-not $owner.ContainsKey($p.Prefix) -or $rank[$class] -gt $rank[$owner[$p.Prefix].Class]) { $owner[$p.Prefix] = [pscustomobject]@{ Class = $class; Publisher = $p.UniqueName } }
    }
    $custSols = @($sols | Where-Object { (& $isOwn $_) -and $byId.ContainsKey($_._publisherid_value) -and $byId[$_._publisherid_value].Customer } | Sort-Object uniquename | ForEach-Object {
            [pscustomobject]@{ Id = $_.solutionid; UniqueName = $_.uniquename; FriendlyName = $_.friendlyname; Version = $_.version; Description = $_.description
                PublisherId = $_._publisherid_value; Publisher = $byId[$_._publisherid_value].UniqueName }
        })
    $managed = @($sols | Where-Object { $_.ismanaged -and $_.uniquename -notin $ExcludeSolution -and $_.uniquename -notin $IgnoreSolution -and $byId.ContainsKey($_._publisherid_value) -and -not $byId[$_._publisherid_value].Microsoft } | Sort-Object uniquename | ForEach-Object {
            [pscustomobject]@{ UniqueName = $_.uniquename; FriendlyName = $_.friendlyname; Version = $_.version; Publisher = $byId[$_._publisherid_value].UniqueName }
        })
    $prefixes = @(@($publishers | Where-Object Customer | ForEach-Object Prefix) + @($Prefix | ForEach-Object { ConvertTo-MigPrefix $_ }) | Where-Object { $_ -and $_ -notin $exPfx } | Sort-Object -Unique)
    $unknown = @($IncludePublisher | Where-Object { $x = $_; $x -and -not ($publishers | Where-Object { $x -eq $_.UniqueName -or $x -eq $_.FriendlyName -or (ConvertTo-MigPrefix $x) -eq $_.Prefix }) })
    [pscustomobject]@{ Discover = $Discover; Publishers = $publishers; CustomerSolutions = $custSols; ManagedSolutions = $managed; Prefixes = $prefixes; UnknownPublishers = $unknown
        ExcludedPrefixes = $exPfx; MicrosoftPrefixes = $msPrefixes; PrefixOwner = $owner; Flagged = $flagged
        IgnoredSolutions = $ignoredSols; IgnoredIds = $ignoredIds; IgnoredTableIds = $ignoredTableIds; UnknownIgnoredSolutions = $unknownIgnored; ReservedIgnoredSolutions = $reservedIgnored
    }
}

function Get-MigrationPackagePlan {
    <#
    .SYNOPSIS
      Works out which source components belong in the Core, Apps, and Automation transport solutions (read-only).

    .DESCRIPTION
      Included:
        - every component of every one of your unmanaged solutions (see Get-MigrationScope)
        - tables, global choices, web resources, canvas and model-driven apps, connection references, and environment
          variables with one of your prefixes; your columns and relationships, and unmanaged forms, views, and charts,
          on tables that aren't packaged whole
        - unmanaged security roles (plus -Roles), and unmanaged cloud flows, classic workflows, actions, business rules,
          and business process flows
      Flagged (listed for review, not included): unmanaged components with the prefix of a publisher that isn't yours,
      and unmanaged plug-in assemblies and custom APIs that aren't in one of your solutions.
      Ignored (IgnoreSolutions): every component in those solutions, and the columns, relationships, forms, views, and
      charts of their tables, is left out and listed with status 'ignored' (Ignored: id -> solution and reason).
    #>
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)]$Scope,
        [string[]]$Roles = @(),
        [string[]]$SkipRoles = @(),
        [string[]]$FlowNameExclude = @(),
        [string[]]$ExcludeComponent = @(),
        [switch]$WithFlowConnectors
    )
    $items = [ordered]@{}
    $names = @{}
    $flagged = [System.Collections.Generic.List[object]]::new()
    $info = [System.Collections.Generic.List[object]]::new()
    $infoKeys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $exSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $exHit = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $exListed = [ordered]@{}   # ExcludeComponents entry (normalized) -> as written, to report entries that match nothing
    foreach ($x in @($ExcludeComponent)) { $k = ConvertTo-MigExcludeKey $x; if ($k) { [void]$exSet.Add($k); if (-not $exListed.Contains($k)) { $exListed[$k] = "$x".Trim() } } }
    foreach ($x in @($FlowNameExclude)) { if ("$x".Trim()) { [void]$exSet.Add("$x".Trim()) } }
    $exMatch = {
        param([string]$Key, [string]$Name)
        if ($Key -and $exSet.Contains($Key)) { [void]$exHit.Add($Key); return $true }
        if ($Name -and $exSet.Contains($Name)) { [void]$exHit.Add($Name); return $true }
        return $false
    }
    $excludedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    # IgnoreSolutions: id -> solution and reason; tables are added below with their columns, relationships, forms, views, charts
    $ignored = @{}
    foreach ($k in $Scope.IgnoredIds.Keys) { $ignored[$k] = [pscustomobject]@{ Solution = $Scope.IgnoredIds[$k]; Why = "in solution $($Scope.IgnoredIds[$k]) (IgnoreSolutions)" } }
    $ignoredTables = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $ignoredTableIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $ignorePart = { param([string]$Id, $Part) $k = "$Id".ToLowerInvariant(); if ($k -and -not $ignored.ContainsKey($k)) { $ignored[$k] = $Part } }
    $entityOfType = @{}; $typeOf = @{}
    foreach ($d in (Get-DvAll -OrgUrl $SourceUrl -Path 'solutioncomponentdefinitions?$select=primaryentityname,solutioncomponenttype')) {
        $entityOfType[[int]$d.solutioncomponenttype] = $d.primaryentityname; $typeOf[$d.primaryentityname] = [int]$d.solutioncomponenttype
    }
    $kindOf = { param([int]$t) if ($script:ComponentKinds.ContainsKey($t)) { $script:ComponentKinds[$t] } elseif ($entityOfType.ContainsKey($t)) { $entityOfType[$t] } else { "Component type $t" } }
    $note = {
        param([string]$Kind, [string]$Name, [string]$Id, [string]$Status, [string]$Action, [string]$Detail)
        if ($infoKeys.Add("$Status|$Id")) { $info.Add([pscustomobject]@{ Kind = $Kind; Name = $Name; Id = $Id; Status = $Status; Action = $Action; Detail = $Detail }) }
    }
    $add = {
        param([string]$Bucket, [string]$Id, [int]$Type, [string]$Kind, [string]$Name, [string]$Origin, [bool]$NoSub = $false)
        if (-not $Id) { return }
        $key = $Id.ToLowerInvariant()
        if ($items.Contains($key)) { if ($items[$key].Origin -notlike "*$Origin*") { $items[$key].Origin += "; $Origin" }; return }
        if ($excludedIds.Contains($key)) { return }
        if ($ignored.ContainsKey($key)) { [void](& $exMatch $key $Name); & $note $Kind $Name $key 'ignored' 'Listed in IgnoreSolutions' $ignored[$key].Why; return }
        if (& $exMatch $key $Name) {
            [void]$excludedIds.Add($key)
            & $note $Kind $Name $key 'excluded' 'Listed in ExcludeComponents or FlowNameExclude' $Origin
            return
        }
        $items[$key] = [pscustomobject]@{ Bucket = $Bucket; Id = $key; Type = $Type; Kind = $Kind; Name = $Name; Origin = $Origin; NoSub = $NoSub }
    }
    $flag = {
        param([string]$Kind, [string]$Name, [string]$Id, [string]$Reason, [string]$Action)
        $key = "$Id".ToLowerInvariant()
        if ($ignored.ContainsKey($key)) { [void](& $exMatch $key $Name); & $note $Kind $Name $key 'ignored' 'Listed in IgnoreSolutions' $ignored[$key].Why; return }
        if (& $exMatch $key $Name) { [void]$excludedIds.Add($key); & $note $Kind $Name $key 'excluded' 'Listed in ExcludeComponents' $Reason; return }
        $flagged.Add([pscustomobject]@{ Kind = $Kind; Name = $Name; Id = $key; Reason = $Reason; Action = $Action })
    }
    $otherReason = { param([string]$n) $p = Get-MigNamePrefix $n; "prefix $p belongs to publisher $($Scope.PrefixOwner[$p].Publisher), which has no unmanaged solution here, so it isn't treated as yours" }
    $otherAction = 'Add it to one of your solutions, add its prefix to Prefixes, or list it in ExcludeComponents'
    $origin = { param([string]$n) "prefix $(Get-MigNamePrefix $n)" }

    # ---- tables (whole, with all subcomponents) and your columns on other tables
    $ents = @(Get-DvAll -OrgUrl $SourceUrl -Path 'EntityDefinitions?$select=LogicalName,MetadataId,IsCustomEntity,IsManaged,IsIntersect,TableType&$expand=Attributes($select=LogicalName,MetadataId,IsManaged,AttributeOf;$filter=IsCustomAttribute eq true)')
    $whole = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $wholeIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $skipTables = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $virtual = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in $ents) {
        $names["$($e.MetadataId)".ToLowerInvariant()] = $e.LogicalName
        if ($e.TableType -eq 'Virtual') { [void]$virtual.Add($e.LogicalName) }
    }
    # ---- custom tables in IgnoreSolutions: left out with everything on them
    $tablePart = @{}
    foreach ($e in @($ents | Where-Object { $_.IsCustomEntity -and $Scope.IgnoredTableIds.Contains("$($_.MetadataId)") })) {
        $tid = "$($e.MetadataId)".ToLowerInvariant()
        [void]$ignoredTables.Add($e.LogicalName); [void]$ignoredTableIds.Add($tid); [void]$skipTables.Add($e.LogicalName)
        $part = [pscustomobject]@{ Solution = $ignored[$tid].Solution; Why = "on table $($e.LogicalName), which is in solution $($ignored[$tid].Solution) (IgnoreSolutions)" }
        $tablePart[$e.LogicalName] = $part
        [void](& $exMatch $tid $e.LogicalName)
        foreach ($a in @($e.Attributes)) { & $ignorePart $a.MetadataId $part }
        foreach ($q in @(@('systemforms', 'formid', 'objecttypecode'), @('savedqueries', 'savedqueryid', 'returnedtypecode'), @('savedqueryvisualizations', 'savedqueryvisualizationid', 'primaryentitytypecode'))) {
            foreach ($x in (Get-DvAll -OrgUrl $SourceUrl -Path "$($q[0])?`$select=$($q[1])&`$filter=$($q[2]) eq '$($e.LogicalName)'")) { & $ignorePart $x.($q[1]) $part }
        }
        & $note 'Table' $e.LogicalName $tid 'ignored' 'Listed in IgnoreSolutions' "$($ignored[$tid].Why); its rows aren't copied"
    }
    foreach ($e in @($ents | Where-Object IsCustomEntity | Sort-Object LogicalName)) {
        if ($ignoredTables.Contains($e.LogicalName)) { continue }
        switch (Get-MigPrefixClass $Scope $e.LogicalName) {
            'customer' {
                & $add 'Core' $e.MetadataId 1 'Table' $e.LogicalName (& $origin $e.LogicalName)
                if ($items.Contains("$($e.MetadataId)".ToLowerInvariant())) { [void]$whole.Add($e.LogicalName); [void]$wholeIds.Add("$($e.MetadataId)") } else { [void]$skipTables.Add($e.LogicalName) }
            }
            'other' { if (-not $e.IsManaged) { & $flag 'Table' $e.LogicalName $e.MetadataId (& $otherReason $e.LogicalName) $otherAction; [void]$skipTables.Add($e.LogicalName) } }
            'excluded' { [void]$skipTables.Add($e.LogicalName) }
        }
    }
    $otherTable = { param([string]$t) $t -and -not $whole.Contains($t) -and -not $skipTables.Contains($t) }
    foreach ($e in $ents) {
        if (-not (& $otherTable $e.LogicalName) -or $virtual.Contains($e.LogicalName)) { continue }
        foreach ($a in @($e.Attributes)) {
            if ($a.IsManaged -or $a.AttributeOf) { continue }
            $n = "$($e.LogicalName).$($a.LogicalName)"
            $names["$($a.MetadataId)".ToLowerInvariant()] = $n
            switch (Get-MigPrefixClass $Scope $a.LogicalName) {
                'customer' { & $add 'Core' $a.MetadataId 2 'Column' $n (& $origin $a.LogicalName) }
                'other' { & $flag 'Column' $n $a.MetadataId (& $otherReason $a.LogicalName) $otherAction }
            }
        }
    }
    # ---- your relationships between tables that aren't packaged whole
    foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path 'RelationshipDefinitions/Microsoft.Dynamics.CRM.OneToManyRelationshipMetadata?$select=SchemaName,MetadataId,IsManaged,ReferencingEntity&$filter=IsCustomRelationship eq true')) {
        if ($tablePart.ContainsKey("$($r.ReferencingEntity)")) { & $ignorePart $r.MetadataId $tablePart["$($r.ReferencingEntity)"] }
        if ($r.IsManaged -or -not (& $otherTable $r.ReferencingEntity) -or $virtual.Contains($r.ReferencingEntity)) { continue }
        $names["$($r.MetadataId)".ToLowerInvariant()] = $r.SchemaName
        switch (Get-MigPrefixClass $Scope $r.SchemaName) {
            'customer' { & $add 'Core' $r.MetadataId 10 'Relationship' $r.SchemaName (& $origin $r.SchemaName) }
            'other' { & $flag 'Relationship' $r.SchemaName $r.MetadataId (& $otherReason $r.SchemaName) $otherAction }
        }
    }
    foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path 'RelationshipDefinitions/Microsoft.Dynamics.CRM.ManyToManyRelationshipMetadata?$select=SchemaName,MetadataId,IsManaged,Entity1LogicalName,Entity2LogicalName&$filter=IsCustomRelationship eq true')) {
        foreach ($side in "$($r.Entity1LogicalName)", "$($r.Entity2LogicalName)") { if ($tablePart.ContainsKey($side)) { & $ignorePart $r.MetadataId $tablePart[$side]; break } }
        if ($r.IsManaged -or -not (& $otherTable $r.Entity1LogicalName) -or -not (& $otherTable $r.Entity2LogicalName)) { continue }
        $names["$($r.MetadataId)".ToLowerInvariant()] = $r.SchemaName
        switch (Get-MigPrefixClass $Scope $r.SchemaName) {
            'customer' { & $add 'Core' $r.MetadataId 10 'Relationship' $r.SchemaName (& $origin $r.SchemaName) }
            'other' { & $flag 'Relationship' $r.SchemaName $r.MetadataId (& $otherReason $r.SchemaName) $otherAction }
        }
    }
    # ---- global choices
    foreach ($o in (Get-DvAll -OrgUrl $SourceUrl -Path 'GlobalOptionSetDefinitions?$select=Name,MetadataId,IsCustomOptionSet,IsManaged')) {
        if (-not $o.IsCustomOptionSet) { continue }
        $names["$($o.MetadataId)".ToLowerInvariant()] = $o.Name
        switch (Get-MigPrefixClass $Scope $o.Name) {
            'customer' { & $add 'Core' $o.MetadataId 9 'Choice' $o.Name (& $origin $o.Name) }
            'other' { if (-not $o.IsManaged) { & $flag 'Choice' $o.Name $o.MetadataId (& $otherReason $o.Name) $otherAction } }
        }
    }
    # ---- unmanaged forms, dashboards, views, and charts on tables that aren't packaged whole (system tables, for example)
    $later = 'Recreate it after -Phase VirtualTables (F&O virtual tables are enabled in the target after cutover)'
    foreach ($f in (Get-DvAll -OrgUrl $SourceUrl -Path 'systemforms?$select=formid,name,objecttypecode&$filter=ismanaged eq false')) {
        $t = "$($f.objecttypecode)"
        if (-not (& $otherTable $t)) { continue }
        $kind = if ($t -eq 'none') { 'Dashboard' } else { 'Form' }
        $n = if ($t -eq 'none') { $f.name } else { "$t / $($f.name)" }
        $names["$($f.formid)".ToLowerInvariant()] = $n
        if ($virtual.Contains($t)) { & $note $kind $n $f.formid 'after cutover' $later ''; continue }
        & $add 'Core' $f.formid 60 $kind $n "unmanaged $($kind.ToLower())"
    }
    foreach ($v in (Get-DvAll -OrgUrl $SourceUrl -Path 'savedqueries?$select=savedqueryid,name,returnedtypecode&$filter=ismanaged eq false')) {
        $t = "$($v.returnedtypecode)"
        if (-not (& $otherTable $t)) { continue }
        $n = "$t / $($v.name)"
        $names["$($v.savedqueryid)".ToLowerInvariant()] = $n
        if ($virtual.Contains($t)) { & $note 'View' $n $v.savedqueryid 'after cutover' $later ''; continue }
        & $add 'Core' $v.savedqueryid 26 'View' $n 'unmanaged view'
    }
    foreach ($c in (Get-DvAll -OrgUrl $SourceUrl -Path 'savedqueryvisualizations?$select=savedqueryvisualizationid,name,primaryentitytypecode&$filter=ismanaged eq false')) {
        $t = "$($c.primaryentitytypecode)"
        if (-not (& $otherTable $t)) { continue }
        $n = "$t / $($c.name)"
        $names["$($c.savedqueryvisualizationid)".ToLowerInvariant()] = $n
        if ($virtual.Contains($t)) { & $note 'Chart' $n $c.savedqueryvisualizationid 'after cutover' $later ''; continue }
        & $add 'Core' $c.savedqueryvisualizationid 59 'Chart' $n 'unmanaged chart'
    }
    # ---- web resources
    foreach ($w in (Get-DvAll -OrgUrl $SourceUrl -Path 'webresourceset?$select=webresourceid,name&$filter=ismanaged eq false')) {
        $names["$($w.webresourceid)".ToLowerInvariant()] = $w.name
        switch (Get-MigPrefixClass $Scope $w.name) {
            'customer' { & $add 'Core' $w.webresourceid 61 'Web resource' $w.name (& $origin $w.name) }
            'other' { & $flag 'Web resource' $w.name $w.webresourceid (& $otherReason $w.name) $otherAction }
        }
    }
    # ---- security roles: every unmanaged (custom) role, plus -Roles by name
    $roleRows = @(Get-DvAll -OrgUrl $SourceUrl -Path 'roles?$select=roleid,name,ismanaged&$filter=_parentroleid_value eq null')
    foreach ($r in $roleRows) {
        $names["$($r.roleid)".ToLowerInvariant()] = $r.name
        if ($r.name -in $SkipRoles) { continue }
        if (-not $r.ismanaged) { & $add 'Core' $r.roleid 20 'Security role' $r.name 'custom security role' }
        elseif ($r.name -in $Roles) { & $add 'Core' $r.roleid 20 'Security role' $r.name 'Roles setting' }
    }
    foreach ($rn in $Roles) { if (-not ($roleRows | Where-Object name -eq $rn)) { $warnings.Add("Role $rn (Roles setting) wasn't found in the source.") } }
    # ---- canvas and model-driven apps
    foreach ($a in (Get-DvAll -OrgUrl $SourceUrl -Path 'canvasapps?$select=canvasappid,name,displayname,ismanaged')) {
        $names["$($a.canvasappid)".ToLowerInvariant()] = $a.displayname
        switch (Get-MigPrefixClass $Scope $a.name) {
            'customer' { & $add 'Apps' $a.canvasappid 300 'Canvas app' $a.displayname (& $origin $a.name) }
            'other' { if (-not $a.ismanaged) { & $flag 'Canvas app' $a.displayname $a.canvasappid (& $otherReason $a.name) $otherAction } }
        }
    }
    foreach ($m in (Get-DvAll -OrgUrl $SourceUrl -Path 'appmodules?$select=appmoduleid,uniquename,name&$filter=ismanaged eq false')) {
        $names["$($m.appmoduleid)".ToLowerInvariant()] = $m.name
        switch (Get-MigPrefixClass $Scope $m.uniquename) {
            'customer' {
                & $add 'Apps' $m.appmoduleid 80 'Model-driven app' $m.name (& $origin $m.uniquename)
                foreach ($sm in (Invoke-Dv -OrgUrl $SourceUrl -Path "sitemaps?`$select=sitemapid,sitemapnameunique&`$filter=sitemapnameunique eq '$($m.uniquename)'").value) {
                    $names["$($sm.sitemapid)".ToLowerInvariant()] = $sm.sitemapnameunique
                    & $add 'Apps' $sm.sitemapid 62 'Site map' $sm.sitemapnameunique "app $($m.uniquename)"
                }
            }
            'other' { & $flag 'Model-driven app' $m.name $m.appmoduleid (& $otherReason $m.uniquename) $otherAction }
        }
    }
    # ---- processes: unmanaged cloud flows (5), classic workflows (0), business rules (2), actions (3), business process flows (4)
    $sel = 'workflowid,name,category' + $(if ($WithFlowConnectors) { ',clientdata' } else { '' })
    $categoryOf = @{}
    $connectors = @{}
    foreach ($f in (Get-DvAll -OrgUrl $SourceUrl -Path "workflows?`$select=$sel&`$filter=ismanaged eq false and type eq 1")) {
        $k = "$($f.workflowid)".ToLowerInvariant()
        $names[$k] = $f.name; $categoryOf[$k] = [int]$f.category
        if ([int]$f.category -notin 0, 2, 3, 4, 5) { continue }
        & $add 'Automation' $k 29 $(if ($f.category -eq 5) { 'Cloud flow' } else { 'Process' }) $f.name 'unmanaged process'
        if ($WithFlowConnectors -and $f.category -eq 5 -and $f.clientdata -and $items.Contains($k)) {
            $cd = $f.clientdata | ConvertFrom-Json -AsHashtable
            $refs = if ($cd -and $cd['properties'] -is [hashtable]) { $cd['properties']['connectionReferences'] } else { $null }
            if ($refs -is [hashtable]) { foreach ($ck in $refs.Keys) { if ($refs[$ck]['api'] -is [hashtable] -and $refs[$ck]['api']['name']) { $connectors[$refs[$ck]['api']['name']] = $true } } }
        }
    }
    # ---- connection references and environment variables
    $crs = @(Get-DvAll -OrgUrl $SourceUrl -Path 'connectionreferences?$select=connectionreferenceid,connectionreferencelogicalname,connectorid&$filter=ismanaged eq false')
    foreach ($c in $crs) {
        $names["$($c.connectionreferenceid)".ToLowerInvariant()] = $c.connectionreferencelogicalname
        switch (Get-MigPrefixClass $Scope $c.connectionreferencelogicalname) {
            'customer' { & $add 'Automation' $c.connectionreferenceid $typeOf['connectionreference'] 'Connection reference' $c.connectionreferencelogicalname (& $origin $c.connectionreferencelogicalname) }
            'other' { & $flag 'Connection reference' $c.connectionreferencelogicalname $c.connectionreferenceid (& $otherReason $c.connectionreferencelogicalname) $otherAction }
        }
    }
    foreach ($e in (Get-DvAll -OrgUrl $SourceUrl -Path 'environmentvariabledefinitions?$select=environmentvariabledefinitionid,schemaname&$filter=ismanaged eq false')) {
        $names["$($e.environmentvariabledefinitionid)".ToLowerInvariant()] = $e.schemaname
        switch (Get-MigPrefixClass $Scope $e.schemaname) {
            'customer' { & $add 'Automation' $e.environmentvariabledefinitionid 380 'Environment variable' $e.schemaname (& $origin $e.schemaname) }
            'other' { & $flag 'Environment variable' $e.schemaname $e.environmentvariabledefinitionid (& $otherReason $e.schemaname) $otherAction }
        }
    }
    # ---- everything in your unmanaged solutions
    $members = @{}
    foreach ($cs in $Scope.CustomerSolutions) {
        $rows = @(Get-DvAll -OrgUrl $SourceUrl -Path "solutioncomponents?`$select=solutioncomponentid,objectid,componenttype,rootcomponentbehavior,rootsolutioncomponentid&`$filter=_solutionid_value eq $($cs.Id)")
        $byRow = @{}; foreach ($r in $rows) { $byRow["$($r.solutioncomponentid)"] = $r }
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($r in $rows) {
            $type = [int]$r.componenttype; $id = "$($r.objectid)".ToLowerInvariant()
            $noSub = $false
            if ($r.rootsolutioncomponentid) {
                # a subcomponent listed on its own: needed only when its root is included without all subcomponents
                $root = $byRow["$($r.rootsolutioncomponentid)"]
                if ($root -and ([int]$root.rootcomponentbehavior -eq 0 -or ([int]$root.componenttype -eq 1 -and $wholeIds.Contains("$($root.objectid)")))) { continue }
                $noSub = $true
            }
            elseif ($type -eq 1 -and [int]$r.rootcomponentbehavior -ne 0) { $noSub = $true }
            $kind = & $kindOf $type
            $name = if ($names.ContainsKey($id)) { $names[$id] } else { "$kind $id" }
            $cat = if ($categoryOf.ContainsKey($id)) { $categoryOf[$id] } else { -1 }
            $bucket = Get-MigBucket $type $entityOfType[$type] $cat
            $list.Add([pscustomobject]@{ Id = $id; Type = $type; Entity = $entityOfType[$type]; Kind = $kind; Name = $name; Bucket = $bucket; NoSub = $noSub })
            switch ($bucket) {
                'Skip' { & $note $kind $name $id 'not copied' 'Environment-specific: set it in the target (or with AutomationSettingsFile at cutover)' "solution $($cs.UniqueName)" }
                'NotCovered' { & $note $kind $name $id 'not covered' 'Not moved by the toolkit: move it with its own solution export/import, or rebuild it (README, NOT COVERED)' "solution $($cs.UniqueName)" }
                default { & $add $bucket $id $type $kind $name "solution $($cs.UniqueName)" $noSub }
            }
        }
        $members[$cs.UniqueName] = $list
    }
    # ---- code components the toolkit doesn't pick up on its own (their steps can't be told apart from platform steps)
    foreach ($x in (Get-DvAll -OrgUrl $SourceUrl -Path 'pluginassemblies?$select=pluginassemblyid,name&$filter=ismanaged eq false')) {
        $k = "$($x.pluginassemblyid)".ToLowerInvariant(); $names[$k] = $x.name
        if (-not $items.Contains($k)) { & $flag 'Plug-in assembly' $x.name $k "isn't in any of your solutions" 'Add the assembly and its steps to one of your solutions, or list it in ExcludeComponents' }
    }
    foreach ($x in (Get-DvAll -OrgUrl $SourceUrl -Path 'customapis?$select=customapiid,uniquename&$filter=ismanaged eq false')) {
        $k = "$($x.customapiid)".ToLowerInvariant(); $names[$k] = $x.uniquename
        if (-not $items.Contains($k)) { & $flag 'Custom API' $x.uniquename $k "isn't in any of your solutions" 'Add it (with its parameters and plug-in) to one of your solutions, or list it in ExcludeComponents' }
    }
    foreach ($w in $warnings) { Write-MigLog $w 'Warning' }
    [pscustomobject]@{ Items = @($items.Values); Flagged = $flagged; Info = $info; Names = $names; EntityOfType = $entityOfType; TypeOf = $typeOf
        Members = $members; WholeTables = $whole; Connectors = $connectors; ConnectionReferences = $crs; ExcludedIds = $excludedIds; HasConnectors = [bool]$WithFlowConnectors
        Ignored = $ignored; IgnoredTables = $ignoredTables; IgnoredTableIds = $ignoredTableIds
        ExcludeKeys = $exSet; ExcludeListed = $exListed; ExcludeHits = $exHit; LeftOut = $null
    }
}

function Resolve-MigrationDependencies {
    <#
    .SYNOPSIS
      Explodes the dependency graph of everything that's packaged and works out a deployment order that imports (read-only).

    .DESCRIPTION
      Reads Dataverse's dependency records in the source for every packaged component and for the columns and
      relationships of tables packaged whole, follows them to the end, and then:
        - pulls in unmanaged components that a packaged component needs but discovery didn't pick up
        - moves a component to an earlier transport solution when a component deployed before it needs it
          (Core, then Apps, then Automation), so every solution's requirements are in the target before it's imported
        - lists the managed solutions the packaged components are built on or need (for example a partner solution whose
          tables you customized), and checks that the target has each one or that VendorZips supplies it. Managed
          solutions can't be exported from the source, so their .zip has to come from whoever builds them.
        - checks that tables needed from managed solutions exist in the target (F&O virtual tables, for example, exist only
          after they're enabled)
        - orders VendorZips so a managed solution is imported after the ones it needs
        - leaves out (v1.5.2) relationships between a migrated table and a table that isn't migrated (IgnoreSolutions,
          ExcludeComponents, ExcludePrefixes) and isn't in the target, and the lookup columns on migrated tables that
          point at such a table: the import can't create a lookup to a table that doesn't exist. They're removed from the
          exported copy before the import (Edit-MigTransportZip), never from the source, and listed in
          left-out-references.csv. What uses them and can't be trimmed (a flow, a calculated column, a key, a chart) is
          BLOCKING. With -DropLookupsToLeftOutTables:$false they're BLOCKING instead (v1.5.1 behavior).
      Changes the plan in memory only. Writes dependency-report.csv. Returns Blocking (the import would fail; each with an
      action), VendorOrder (VendorZips in import order), and counts.
    #>
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)]$Scope,
        [string[]]$VendorZip = @(),
        [bool]$DropLookupsToLeftOutTables = $true,
        [string]$StateFolder = '.\migration-state'
    )
    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    $order = @{ Core = 1; Apps = 2; Automation = 3 }
    $items = @{}; foreach ($i in @($Plan.Items)) { $items[$i.Id] = $i }
    $report = [System.Collections.Generic.List[object]]::new()
    $blocking = [System.Collections.Generic.List[object]]::new()
    $kindOf = { param([int]$t) if ($script:ComponentKinds.ContainsKey($t)) { $script:ComponentKinds[$t] } elseif ($Plan.EntityOfType.ContainsKey($t)) { $Plan.EntityOfType[$t] } else { "Component type $t" } }

    # ---- source: solutions, publishers, tables
    $sols = @{}
    foreach ($s in (Get-DvAll -OrgUrl $SourceUrl -Path 'solutions?$select=solutionid,uniquename,friendlyname,version,ismanaged,_publisherid_value')) { $sols["$($s.solutionid)".ToLowerInvariant()] = $s }
    $tgtSols = @{}; foreach ($s in (Get-DvAll -OrgUrl $TargetUrl -Path 'solutions?$select=uniquename,version,ismanaged')) { $tgtSols[$s.uniquename] = $s }
    $ignoredSols = @{}; foreach ($s in @($Scope.IgnoredSolutions)) { $ignoredSols[$s.Id] = $s.UniqueName }
    $ignoredSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pubById = @{}; foreach ($p in $Scope.Publishers) { $pubById["$($p.Id)".ToLowerInvariant()] = $p }
    $platform = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $activeId = $null
    foreach ($k in $sols.Keys) {
        switch ($sols[$k].uniquename) { 'Active' { $activeId = $k } 'System' { [void]$platform.Add($k) } 'Basic' { [void]$platform.Add($k) } }
    }
    $tables = @{}
    foreach ($e in (Get-DvAll -OrgUrl $SourceUrl -Path 'EntityDefinitions?$select=LogicalName,MetadataId,TableType,IsManaged')) { $tables["$($e.MetadataId)".ToLowerInvariant()] = $e }
    # tables packaged whole carry their columns, keys, and relationships (both sides) with them
    $wholeByName = @{}
    foreach ($i in @($Plan.Items | Where-Object { $_.Type -eq 1 -and -not $_.NoSub })) { $t = $tables[$i.Id]; if ($t) { $wholeByName[$t.LogicalName] = $i } }
    $relTables = @{}
    $rels1N = @(Get-DvAll -OrgUrl $SourceUrl -Path 'RelationshipDefinitions/Microsoft.Dynamics.CRM.OneToManyRelationshipMetadata?$select=MetadataId,SchemaName,ReferencingEntity,ReferencedEntity,ReferencingAttribute,IsCustomRelationship')
    $relsNN = @(Get-DvAll -OrgUrl $SourceUrl -Path 'RelationshipDefinitions/Microsoft.Dynamics.CRM.ManyToManyRelationshipMetadata?$select=MetadataId,SchemaName,Entity1LogicalName,Entity2LogicalName')
    foreach ($r in $rels1N) { $relTables["$($r.MetadataId)".ToLowerInvariant()] = @($r.ReferencingEntity, $r.ReferencedEntity) }
    foreach ($r in $relsNN) { $relTables["$($r.MetadataId)".ToLowerInvariant()] = @($r.Entity1LogicalName, $r.Entity2LogicalName) }
    # component types that can be added to a solution on their own; anything else (relationship roles, view attributes,
    # labels, privileges, ...) travels with the component it belongs to
    $rootTypes = [System.Collections.Generic.HashSet[int]]::new([int[]](1, 2, 9, 10, 14, 20, 24, 26, 29, 31, 36, 44, 46, 50, 59, 60, 61, 62, 63, 65, 66, 70, 80, 90, 91, 92, 93, 95, 150, 151, 152, 153, 154, 161, 300, 371, 372, 380))
    $nameOf = {
        param([string]$Id, [int]$Type)
        if ($Plan.Names.ContainsKey($Id)) { return $Plan.Names[$Id] }
        if ($tables.ContainsKey($Id)) { return $tables[$Id].LogicalName }
        return "$(& $kindOf $Type) $Id"
    }
    $solLabel = { param($s) "$($s.uniquename) $($s.version)" }
    $isMicrosoftSol = {
        param($s)
        $p = $pubById["$($s._publisherid_value)".ToLowerInvariant()]
        if ($p) { return [bool]$p.Microsoft }
        return "$($s.uniquename)" -match '^(msdyn|mscrm|msft|Microsoft|Dynamics)'
    }
    $inFilter = { param([string]$Property, $Ids) "Microsoft.Dynamics.CRM.In(PropertyName='$Property',PropertyValues=[" + ((@($Ids) | ForEach-Object { "'$_'" }) -join ',') + '])' }
    $batches = { param($Ids, [int]$Size = 60) $a = @($Ids); for ($i = 0; $i -lt $a.Count; $i += $Size) { , @($a[$i..([Math]::Min($i + $Size, $a.Count) - 1)]) } }

    # ---- tables that aren't migrated, and what on migrated tables points at them (v1.5.2)
    # A table is left out when IgnoreSolutions, ExcludeComponents, or ExcludePrefixes leave it out and the target doesn't
    # have it. Relationships between it and a migrated table, and lookup columns on migrated tables that point at it, can't
    # be imported, so they're left out too: removed from the exported copy (Edit-MigTransportZip), never from the source.
    $tgtTables = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in (Get-DvAll -OrgUrl $TargetUrl -Path 'EntityDefinitions?$select=LogicalName')) { [void]$tgtTables.Add($e.LogicalName) }
    $packagedTables = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $wholeIdSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in @($Plan.Items | Where-Object Type -eq 1)) { $t = $tables[$i.Id]; if ($t) { [void]$packagedTables.Add($t.LogicalName); if (-not $i.NoSub) { [void]$wholeIdSet.Add($i.Id) } } }
    $colItemByName = @{}; foreach ($i in @($Plan.Items | Where-Object Type -eq 2)) { $colItemByName["$($i.Name)".ToLowerInvariant()] = $i }
    $goneTables = @{}   # logical name -> why it isn't migrated
    foreach ($tid in $tables.Keys) {
        $n = $tables[$tid].LogicalName
        if ($packagedTables.Contains($n) -or $tgtTables.Contains($n)) { continue }
        $why = if ($Plan.IgnoredTableIds.Contains($tid) -and $Plan.Ignored.ContainsKey($tid)) { "in solution $($Plan.Ignored[$tid].Solution) (IgnoreSolutions)" }
        elseif ($Plan.ExcludedIds.Contains($tid)) { 'listed in ExcludeComponents' }
        elseif ((Get-MigPrefixClass $Scope $n) -eq 'excluded') { "prefix $(Get-MigNamePrefix $n) is in ExcludePrefixes" }
        else { $null }
        if ($why) { $goneTables[$n] = "$n isn't migrated ($why) and the target doesn't have it" }
    }
    $leftOut = [System.Collections.Generic.List[object]]::new()   # Kind, Table, Name, Id, PointsAt, Why
    $leftOutIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $leftOutCols = @{}   # 'table.column' -> why
    $leftOutRels = @{}   # relationship schema name (lower case) -> why
    $relOwner = @{}      # relationship id -> the table packaged whole that it travels with (for the dependency records below)
    $lookupTargets = @{} # 'table.column' -> number of relationships (a multi-table lookup has one per table it can point at)
    foreach ($r in $rels1N) { $k = "$($r.ReferencingEntity).$($r.ReferencingAttribute)".ToLowerInvariant(); $lookupTargets[$k] = 1 + [int]$lookupTargets[$k] }
    foreach ($r in $rels1N) {
        $rid = "$($r.MetadataId)".ToLowerInvariant(); $ing = "$($r.ReferencingEntity)"; $ed = "$($r.ReferencedEntity)"
        if ($wholeByName.ContainsKey($ing)) { $relOwner[$rid] = $wholeByName[$ing] } elseif ($wholeByName.ContainsKey($ed)) { $relOwner[$rid] = $wholeByName[$ed] }
        $g = if ($goneTables.ContainsKey($ed) -and -not $goneTables.ContainsKey($ing)) { $ed } elseif ($goneTables.ContainsKey($ing) -and -not $goneTables.ContainsKey($ed)) { $ing } else { $null }
        if (-not $g) { continue }
        $colKey = "$ing.$($r.ReferencingAttribute)".ToLowerInvariant()
        $colIn = $g -eq $ed -and ($wholeByName.ContainsKey($ing) -or $colItemByName.ContainsKey($colKey))
        if (-not ($items.ContainsKey($rid) -or $relOwner.ContainsKey($rid) -or $colIn)) { continue }
        $kept = if ($g -eq $ed) { $ing } else { $ed }
        $leftOutRels["$($r.SchemaName)".ToLowerInvariant()] = $goneTables[$g]; [void]$leftOutIds.Add($rid)
        $leftOut.Add([pscustomobject]@{ Kind = 'Relationship'; Table = $kept; Name = $r.SchemaName; Id = $rid; PointsAt = $g; Why = $goneTables[$g] })
        # the lookup column goes too, unless it's a system or multi-table lookup that can still point at other tables
        if ($colIn -and $r.IsCustomRelationship -and [int]$lookupTargets[$colKey] -eq 1 -and -not $leftOutCols.ContainsKey($colKey)) {
            $leftOutCols[$colKey] = $goneTables[$g]
            $leftOut.Add([pscustomobject]@{ Kind = 'Column'; Table = $ing; Name = $colKey; Id = ''; PointsAt = $g; Why = $goneTables[$g] })
        }
    }
    foreach ($r in $relsNN) {
        $rid = "$($r.MetadataId)".ToLowerInvariant(); $a = "$($r.Entity1LogicalName)"; $b = "$($r.Entity2LogicalName)"
        if ($wholeByName.ContainsKey($a)) { $relOwner[$rid] = $wholeByName[$a] } elseif ($wholeByName.ContainsKey($b)) { $relOwner[$rid] = $wholeByName[$b] }
        $g = if ($goneTables.ContainsKey($a) -and -not $goneTables.ContainsKey($b)) { $a } elseif ($goneTables.ContainsKey($b) -and -not $goneTables.ContainsKey($a)) { $b } else { $null }
        if (-not $g -or -not ($items.ContainsKey($rid) -or $relOwner.ContainsKey($rid))) { continue }
        $leftOutRels["$($r.SchemaName)".ToLowerInvariant()] = $goneTables[$g]; [void]$leftOutIds.Add($rid)
        $leftOut.Add([pscustomobject]@{ Kind = 'Relationship'; Table = $(if ($g -eq $a) { $b } else { $a }); Name = $r.SchemaName; Id = $rid; PointsAt = $g; Why = $goneTables[$g] })
    }
    # column IDs, and the name columns that belong to a lookup (they go with it)
    foreach ($t in @($leftOutCols.Keys | ForEach-Object { $_.Split('.')[0] } | Sort-Object -Unique)) {
        foreach ($a in (Get-DvAll -OrgUrl $SourceUrl -Path "EntityDefinitions(LogicalName='$t')/Attributes?`$select=LogicalName,MetadataId,AttributeOf")) {
            $k = "$t.$($a.LogicalName)".ToLowerInvariant(); $aid = "$($a.MetadataId)".ToLowerInvariant()
            if ($leftOutCols.ContainsKey($k)) { [void]$leftOutIds.Add($aid); foreach ($x in @($leftOut | Where-Object { $_.Kind -eq 'Column' -and $_.Name -eq $k })) { $x.Id = $aid } }
            elseif ($a.AttributeOf -and $leftOutCols.ContainsKey("$t.$($a.AttributeOf)".ToLowerInvariant())) { [void]$leftOutIds.Add($aid) }
        }
    }
    # forms, views, and charts of the tables that aren't migrated (model-driven apps and site maps can list them)
    $goneComponentIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if ($goneTables.Count -and @($Plan.Items | Where-Object { $_.Type -in 62, 80 }).Count) {
        foreach ($g in $goneTables.Keys) {
            foreach ($q in @(@('systemforms', 'formid', 'objecttypecode'), @('savedqueries', 'savedqueryid', 'returnedtypecode'), @('savedqueryvisualizations', 'savedqueryvisualizationid', 'primaryentitytypecode'))) {
                foreach ($x in (Get-DvAll -OrgUrl $SourceUrl -Path "$($q[0])?`$select=$($q[1])&`$filter=$($q[2]) eq '$g'")) { [void]$goneComponentIds.Add("$($x.($q[1]))".ToLowerInvariant()) }
            }
        }
    }
    $dropRefs = $DropLookupsToLeftOutTables
    if ($leftOut.Count -and -not $dropRefs) {
        # v1.5.1 behavior: every reference to a table that isn't migrated stops the run
        foreach ($x in $leftOut) {
            $blocking.Add([pscustomobject]@{ Kind = $x.Kind; Name = $x.Name; Problem = "points at $($x.PointsAt), which $($x.Why -replace "^$([regex]::Escape($x.PointsAt)) ", '')"
                    Action = "Migrate $($x.PointsAt) (take it out of IgnoreSolutions or ExcludeComponents, or put it in the target first), leave out $($x.Table) too, or set DropLookupsToLeftOutTables = `$true" })
        }
        $leftOut.Clear(); $leftOutIds.Clear(); $leftOutCols.Clear(); $leftOutRels.Clear()
    }
    # what uses a left-out column or relationship and can't be trimmed from the exported copy (forms and views can)
    if ($leftOutIds.Count) {
        $why = @{}; foreach ($x in $leftOut) { if ($x.Id) { $why[$x.Id] = $x } }
        $seenUse = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($batch in @(& $batches @($leftOutIds))) {
            foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "dependencies?`$select=dependentcomponentobjectid,dependentcomponenttype,dependentcomponentparentid,requiredcomponentobjectid&`$filter=$(& $inFilter 'requiredcomponentobjectid' $batch)")) {
                $depId = "$($r.dependentcomponentobjectid)".ToLowerInvariant(); $depParent = "$($r.dependentcomponentparentid)".ToLowerInvariant(); $depType = [int]$r.dependentcomponenttype
                if ($leftOutIds.Contains($depId) -or $depType -in 24, 26, 60) { continue }
                if (-not ($items.ContainsKey($depId) -or ($depParent -and $wholeIdSet.Contains($depParent)))) { continue }
                $x = $why["$($r.requiredcomponentobjectid)".ToLowerInvariant()]
                if (-not $x -or -not $seenUse.Add("$depId|$($x.Name)")) { continue }
                $depName = & $nameOf $depId $depType
                $blocking.Add([pscustomobject]@{ Kind = (& $kindOf $depType); Name = $depName; Problem = "uses $($x.Kind.ToLower()) $($x.Name), which is left out because it points at $($x.PointsAt) ($($x.Why))"
                        Action = "Leave $depName out too (ExcludeComponents$(if ($depType -eq 29) { ' or FlowNameExclude' })), or migrate $($x.PointsAt) (take it out of IgnoreSolutions or ExcludeComponents, or put it in the target first)" })
            }
        }
    }

    # ---- managed solutions a packaged component is built on (a customized table from a partner solution, for example)
    $needs = @{}   # managed solution id -> list of "kind name" that need it
    $addNeed = { param([string]$SolId, [string]$What) if (-not $needs.ContainsKey($SolId)) { $needs[$SolId] = [System.Collections.Generic.List[string]]::new() }; if (-not $needs[$SolId].Contains($What)) { $needs[$SolId].Add($What) } }
    $neededTables = @{}  # table metadata id -> list of dependents (tables from managed solutions that must exist in the target)
    $built = 0
    foreach ($batch in @(& $batches @($items.Keys))) {
        foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path ("solutioncomponents?`$select=objectid,_solutionid_value&`$filter=" + (& $inFilter 'objectid' $batch)))) {
            $sid = "$($r._solutionid_value)".ToLowerInvariant()
            $s = $sols[$sid]
            if (-not $s -or -not $s.ismanaged -or $platform.Contains($sid) -or $ignoredSols.ContainsKey($sid)) { continue }
            $it = $items["$($r.objectid)".ToLowerInvariant()]
            if (-not $it) { continue }
            & $addNeed $sid "$($it.Kind) $($it.Name) (built on it)"
            if ($it.Type -eq 1) { $neededTables[$it.Id] = "$($it.Kind) $($it.Name)" }
            $built++
        }
    }

    # ---- dependency records, followed until nothing new turns up
    $whole = @($Plan.Items | Where-Object { $_.Type -eq 1 -and -not $_.NoSub } | ForEach-Object Id)
    $queue = [System.Collections.Generic.List[string]]::new(); foreach ($k in $items.Keys) { $queue.Add($k) }
    # relationships of tables packaged whole: Dataverse files their dependency records under the table on the other side
    # (v1.5.2; before, a relationship to a table that isn't migrated was found only when the export was checked)
    foreach ($k in $relOwner.Keys) { if (-not $leftOutIds.Contains($k) -and -not $items.ContainsKey($k)) { $queue.Add($k) } }
    $parentQueue = [System.Collections.Generic.List[string]]::new(); foreach ($k in $whole) { $parentQueue.Add($k) }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $edges = [System.Collections.Generic.List[object]]::new()
    $pulled = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $rowsSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $sel = 'dependencyid,dependentcomponentobjectid,dependentcomponenttype,dependentcomponentparentid,requiredcomponentobjectid,requiredcomponenttype,requiredcomponentparentid,requiredcomponentbasesolutionid'
    $pass = 0
    while (($queue.Count -or $parentQueue.Count) -and $pass -lt 20) {
        $pass++
        $rows = [System.Collections.Generic.List[object]]::new()
        $ids = @($queue | Where-Object { $seen.Add("o|$_") }); $queue.Clear()
        foreach ($batch in @(& $batches $ids)) { foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "dependencies?`$select=$sel&`$filter=$(& $inFilter 'dependentcomponentobjectid' $batch)")) { if ($rowsSeen.Add("$($r.dependencyid)")) { $rows.Add($r) } } }
        $pids = @($parentQueue | Where-Object { $seen.Add("p|$_") }); $parentQueue.Clear()
        foreach ($batch in @(& $batches $pids)) { foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "dependencies?`$select=$sel&`$filter=$(& $inFilter 'dependentcomponentparentid' $batch)")) { if ($rowsSeen.Add("$($r.dependencyid)")) { $rows.Add($r) } } }
        foreach ($r in $rows) {
            $depId = "$($r.dependentcomponentobjectid)".ToLowerInvariant(); $depParent = "$($r.dependentcomponentparentid)".ToLowerInvariant()
            if ($leftOutIds.Contains($depId)) { continue }
            $dep = if ($items.ContainsKey($depId)) { $items[$depId] } elseif ($items.ContainsKey($depParent)) { $items[$depParent] } elseif ($relOwner.ContainsKey($depId)) { $relOwner[$depId] } else { $null }
            if (-not $dep) { continue }
            $reqId = "$($r.requiredcomponentobjectid)".ToLowerInvariant(); $reqParent = "$($r.requiredcomponentparentid)".ToLowerInvariant()
            $reqType = [int]$r.requiredcomponenttype
            $reqSol = "$($r.requiredcomponentbasesolutionid)".ToLowerInvariant()
            if ($reqId -eq $dep.Id) { continue }
            # needed component travels in a transport solution (itself, or as part of a table packaged whole)
            $req = if ($items.ContainsKey($reqId)) { $items[$reqId] } elseif ($items.ContainsKey($reqParent) -and $items[$reqParent].Type -eq 1 -and -not $items[$reqParent].NoSub) { $items[$reqParent] } else { $null }
            if (-not $req -and $reqType -eq 10 -and $relTables.ContainsKey($reqId)) { foreach ($side in $relTables[$reqId]) { if ($side -and $wholeByName.ContainsKey($side)) { $req = $wholeByName[$side]; break } } }            if ($req) { if ($req.Id -ne $dep.Id) { $edges.Add([pscustomobject]@{ Dep = $dep; Req = $req }) }; continue }
            # forms, views, relationships, apps, and site maps are trimmed of what points at a table that isn't migrated (v1.5.2)
            $reqTable = if ($tables.ContainsKey($reqId)) { $tables[$reqId].LogicalName } elseif ($reqParent -and $tables.ContainsKey($reqParent)) { $tables[$reqParent].LogicalName } else { $null }
            if ($dropRefs -and ($leftOutIds.Contains($reqId) -or ($reqTable -and $goneTables.ContainsKey($reqTable))) -and [int]$r.dependentcomponenttype -in 10, 24, 26, 60, 62, 80) { continue }
            if ($platform.Contains($reqSol)) { continue }
            $depLabel = "$($dep.Kind) $($dep.Name)"
            # in IgnoreSolutions: fine only if the target already has that solution (unless Dataverse says another managed
            # solution owns it; then the managed-prerequisite check below applies)
            $otherBase = $sols.ContainsKey($reqSol) -and $sols[$reqSol].ismanaged -and -not $ignoredSols.ContainsKey($reqSol)
            $ig = if ($otherBase) { $null }
            elseif ($Plan.Ignored.ContainsKey($reqId)) { $Plan.Ignored[$reqId] }
            elseif ($reqParent -and $Plan.IgnoredTableIds.Contains($reqParent)) { $Plan.Ignored[$reqParent] }
            elseif ($ignoredSols.ContainsKey($reqSol)) { [pscustomobject]@{ Solution = $ignoredSols[$reqSol]; Why = "in solution $($ignoredSols[$reqSol]) (IgnoreSolutions)" } }
            else { $null }
            if ($ig) {
                if ($tgtSols.ContainsKey($ig.Solution) -or -not $ignoredSeen.Add("$reqId|$($dep.Id)")) { continue }
                $blocking.Add([pscustomobject]@{ Kind = (& $kindOf $reqType); Name = (& $nameOf $reqId $reqType); Problem = "is ignored ($($ig.Why)), but $depLabel needs it and the target doesn't have $($ig.Solution)"
                        Action = "Put $($ig.Solution) in the target first, also leave out $($dep.Name) (ExcludeComponents), or take $($ig.Solution) out of IgnoreSolutions" })
                continue
            }
            if ($reqSol -eq $activeId -or -not $sols.ContainsKey($reqSol) -or -not $sols[$reqSol].ismanaged) {
                # unmanaged in the source and not packaged yet: pull it in (parts of other components come with them)
                if (-not $rootTypes.Contains($reqType) -and $reqType -lt 10000) { continue }
                $kind = & $kindOf $reqType
                $name = & $nameOf $reqId $reqType
                if ($Plan.ExcludedIds.Contains($reqId) -or $Plan.ExcludeKeys.Contains($reqId)) {
                    [void]$Plan.ExcludeHits.Add($reqId)
                    $blocking.Add([pscustomobject]@{ Kind = $kind; Name = $name; Problem = "is excluded, but $depLabel needs it"; Action = "Remove it from ExcludeComponents, or exclude $($dep.Name) too" })
                    continue
                }
                $bucket = Get-MigBucket $reqType $Plan.EntityOfType[$reqType]
                if ($bucket -notin 'Core', 'Apps', 'Automation') {
                    if ($bucket -eq 'NotCovered') { $blocking.Add([pscustomobject]@{ Kind = $kind; Name = $name; Problem = "isn't moved by the toolkit, but $depLabel needs it"; Action = "Move it to the target with its own solution first, or exclude $($dep.Name)" }) }
                    continue
                }
                $new = [pscustomobject]@{ Bucket = $bucket; Id = $reqId; Type = $reqType; Kind = $kind; Name = $name; Origin = "needed by $depLabel"; NoSub = ($reqType -eq 1) }
                $items[$reqId] = $new; [void]$pulled.Add($reqId); $queue.Add($reqId)
                $edges.Add([pscustomobject]@{ Dep = $dep; Req = $new })
                $report.Add([pscustomobject]@{ Component = $name; Kind = $kind; Status = "pulled into $bucket"; NeededBy = $depLabel; Detail = 'unmanaged in the source but not found by discovery'; Action = '' })
                continue
            }
            & $addNeed $reqSol $depLabel
            if ($reqType -eq 1) { $neededTables[$reqId] = $depLabel }
        }
    }

    # ---- deployment order: anything needed by a component in an earlier transport solution moves to that solution
    $moved = 0
    for ($round = 0; $round -lt 10; $round++) {
        $changed = $false
        foreach ($e in $edges) {
            if ($order[$e.Req.Bucket] -gt $order[$e.Dep.Bucket]) {
                $report.Add([pscustomobject]@{ Component = $e.Req.Name; Kind = $e.Req.Kind; Status = "moved from $($e.Req.Bucket) to $($e.Dep.Bucket)"; NeededBy = "$($e.Dep.Kind) $($e.Dep.Name)"; Detail = "$($e.Dep.Bucket) is deployed first"; Action = '' })
                $e.Req.Bucket = $e.Dep.Bucket; $changed = $true; $moved++
            }
        }
        if (-not $changed) { break }
    }
    if ($pulled.Count) {
        $Plan.Items = @($Plan.Items) + @($pulled | ForEach-Object { $items[$_] })
        [void]$Plan.Flagged.RemoveAll([Predicate[object]] { param($x) $pulled.Contains("$($x.Id)") })
    }

    # ---- what's left out because it points at a table that isn't migrated: not packaged, trimmed from the exported copy
    if ($leftOutIds.Count) {
        $Plan.Items = @($Plan.Items | Where-Object { -not $leftOutIds.Contains($_.Id) })
        foreach ($x in $leftOut) {
            $Plan.Info.Add([pscustomobject]@{ Kind = $x.Kind; Name = $x.Name; Id = $x.Id; Status = 'left out'; Action = 'Points at a table that isn''t migrated; removed from the exported copy before the import'; Detail = $x.Why })
            $report.Add([pscustomobject]@{ Component = $x.Name; Kind = $x.Kind; Status = 'left out'; NeededBy = ''; Detail = $x.Why; Action = 'Removed from the exported copy before the import (the source is unchanged)' })
        }
    }
    $Plan.LeftOut = [pscustomobject]@{ Tables = $goneTables; Columns = $leftOutCols; Relationships = $leftOutRels; Ids = $leftOutIds; ComponentIds = $goneComponentIds; Rows = $leftOut; Enabled = $dropRefs }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $loFile = Join-Path $StateFolder 'left-out-references.csv'
    if ($leftOut.Count) { $leftOut | Select-Object Kind, Table, Name, PointsAt, Why | Export-Csv $loFile -NoTypeInformation -Encoding utf8 }
    else { 'Kind,Table,Name,PointsAt,Why' | Set-Content $loFile -Encoding utf8 }
    # ---- ExcludeComponents entries that match nothing (a typo, a display name instead of the logical name, ...)
    foreach ($k in @($Plan.ExcludeListed.Keys)) {
        if ($Plan.ExcludeHits.Contains($k)) { continue }
        $report.Add([pscustomobject]@{ Component = $Plan.ExcludeListed[$k]; Kind = 'ExcludeComponents entry'; Status = 'no match'; NeededBy = ''; Detail = 'matches no component found in the source, by name or ID'
                Action = 'Check it against the Name column of customization-coverage-<time>.csv (tables: logical name; columns: table.column), or remove it' })
    }

    # ---- managed prerequisites: in the target already, or imported first from VendorZips
    $vendor = @{}
    foreach ($vz in @($VendorZip | Where-Object { $_ })) {
        if (-not (Test-Path -LiteralPath $vz)) { $blocking.Add([pscustomobject]@{ Kind = 'VendorZips'; Name = $vz; Problem = "isn't there"; Action = 'Fix the path in VendorZips' }); continue }
        $info = Get-SolutionZipInfo $vz
        $vendor[$info.Name] = [pscustomobject]@{ Path = $vz; Info = $info }
    }
    $prereqs = [System.Collections.Generic.List[object]]::new()
    $missingSols = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sid in $needs.Keys) {
        $s = $sols[$sid]; $name = $s.uniquename; $ms = & $isMicrosoftSol $s
        $who = @($needs[$sid]); $sample = (@($who | Select-Object -First 3) -join '; ') + $(if ($who.Count -gt 3) { "; and $($who.Count - 3) more" } else { '' })
        $status = $null; $action = ''
        if ($tgtSols.ContainsKey($name)) {
            $status = "in the target ($($tgtSols[$name].version))"
            if ([version]$tgtSols[$name].version -lt [version]$s.version) { $status += "; older than the source ($($s.version))" }
        }
        elseif ($vendor.ContainsKey($name)) { $status = "imported first from VendorZips ($($vendor[$name].Info.Version))" }
        else {
            [void]$missingSols.Add($name)
            $status = 'MISSING in the target'
            $action = if ($ms) { "Install $($s.friendlyname) ($name) in the target (Power Platform admin center > the environment > Dynamics 365 apps, or the app's own setup), then run again" }
            else { "Managed solutions can't be exported from the source. Get the managed .zip of $name $($s.version) from whoever builds it (publisher $($pubById["$($s._publisherid_value)".ToLowerInvariant()].UniqueName)) and add it to VendorZips; it's imported before your customizations. Or exclude what needs it (see dependency-report.csv)" }
            $blocking.Add([pscustomobject]@{ Kind = 'Managed solution'; Name = (& $solLabel $s); Problem = "isn't in the target, and $($who.Count) packaged component(s) need it, for example $sample"; Action = $action })
        }
        $prereqs.Add([pscustomobject]@{ Solution = $name; Version = $s.version; Microsoft = $ms; Status = $status; NeededBy = $who.Count })
        $report.Add([pscustomobject]@{ Component = (& $solLabel $s); Kind = 'Managed solution'; Status = $status; NeededBy = $sample; Detail = "$($who.Count) packaged component(s)"; Action = $action })
    }
    foreach ($tid in $neededTables.Keys) {
        $t = $tables[$tid]
        if (-not $t -or $tgtTables.Contains($t.LogicalName)) { continue }
        $fromMissing = $false
        foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "solutioncomponents?`$select=_solutionid_value&`$filter=objectid eq $tid")) { $s = $sols["$($r._solutionid_value)".ToLowerInvariant()]; if ($s -and ($missingSols.Contains($s.uniquename) -or $vendor.ContainsKey($s.uniquename))) { $fromMissing = $true } }
        if ($fromMissing) { continue }
        if ($t.TableType -eq 'Virtual') {
            $blocking.Add([pscustomobject]@{ Kind = 'Virtual table'; Name = $t.LogicalName; Problem = "isn't enabled in the target, and $($neededTables[$tid]) needs it"
                    Action = 'Link the target to Finance and Operations and run -Phase VirtualTables before -Phase Prepare (or add it to VirtualTableListFile), or exclude what needs it' })
        }
        else { $blocking.Add([pscustomobject]@{ Kind = 'Table'; Name = $t.LogicalName; Problem = "isn't in the target, and $($neededTables[$tid]) needs it"; Action = 'Install the solution that provides it in the target, or exclude what needs it' }) }
    }

    # ---- VendorZips in dependency order: a managed solution after the ones it needs
    $vendorOrder = [System.Collections.Generic.List[string]]::new()
    $placed = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $pending = [System.Collections.Generic.List[string]]::new(); foreach ($n in $vendor.Keys) { $pending.Add($n) }
    while ($pending.Count) {
        $ready = @($pending | Where-Object { $n = $_; -not @($vendor[$n].Info.RequiredSolutions | Where-Object { $vendor.ContainsKey($_) -and -not $placed.Contains($_) -and $_ -ne $n }).Count } | Sort-Object)
        if (-not $ready.Count) { $ready = @($pending | Sort-Object | Select-Object -First 1) }   # a cycle: keep going in name order
        foreach ($n in $ready) { $vendorOrder.Add($vendor[$n].Path); [void]$placed.Add($n); [void]$pending.Remove($n) }
    }
    foreach ($n in $vendor.Keys) {
        foreach ($rs in @($vendor[$n].Info.RequiredSolutions)) {
            if ($rs -in 'Active', 'System', 'Basic' -or $vendor.ContainsKey($rs) -or $tgtSols.ContainsKey($rs)) { continue }
            $blocking.Add([pscustomobject]@{ Kind = 'Managed solution'; Name = $rs; Problem = "isn't in the target, and $n (VendorZips) needs it"; Action = "Install $rs in the target, or add its .zip to VendorZips" })
        }
    }

    foreach ($b in $blocking) { $report.Add([pscustomobject]@{ Component = $b.Name; Kind = $b.Kind; Status = 'BLOCKING'; NeededBy = ''; Detail = $b.Problem; Action = $b.Action }) }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $out = Join-Path $StateFolder 'dependency-report.csv'
    $report | Export-Csv $out -NoTypeInformation -Encoding utf8
    $result = [pscustomobject]@{ Blocking = $blocking; VendorOrder = @($vendorOrder); Prerequisites = $prereqs; PulledIn = $pulled.Count; Moved = $moved
        BuiltOnManaged = $built; Edges = $edges.Count; Report = $out; LeftOut = $leftOut; LeftOutReport = $loFile
        ExcludeNoMatch = @($Plan.ExcludeListed.Keys | Where-Object { -not $Plan.ExcludeHits.Contains($_) } | ForEach-Object { $Plan.ExcludeListed[$_] })
    }
    $script:MigLastDependencies = $result
    return $result
}

function Get-MigTransitFilter($Plan) {
    # What Edit-MigTransportZip removes from an exported transport solution, from this run's plan (v1.5.2).
    $out = @{}   # component ID -> why: left out by this run's settings, but maybe still in a transport solution from an earlier run
    foreach ($k in @($Plan.ExcludedIds)) { $out["$k"] = 'listed in ExcludeComponents' }
    foreach ($k in @($Plan.ExcludeKeys)) { if ("$k" -match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $out["$k"] = 'listed in ExcludeComponents' } }
    foreach ($k in @($Plan.Ignored.Keys)) { $out["$k"] = "$($Plan.Ignored[$k].Why)" }
    $choices = @{}
    foreach ($x in @($Plan.Info | Where-Object { $_.Kind -eq 'Choice' -and $_.Status -in 'excluded', 'ignored' })) {
        $choices["$($x.Name)".ToLowerInvariant()] = if ($x.Status -eq 'excluded') { 'listed in ExcludeComponents' } else { "$($x.Detail)" }
    }
    $lo = $Plan.LeftOut
    [pscustomobject]@{
        Tables = $(if ($lo) { $lo.Tables } else { @{} }); Columns = $(if ($lo) { $lo.Columns } else { @{} }); Relationships = $(if ($lo) { $lo.Relationships } else { @{} })
        ComponentIds = $(if ($lo) { $lo.ComponentIds } else { [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) })
        OutIds = $out; Choices = $choices
    }
}

function Edit-MigTransportZip {
    <#
    .SYNOPSIS
      Leaves out of an exported transport solution what this run's settings leave out, in the exported copy only (v1.5.2).

    .DESCRIPTION
      Works on the .zip in OutFolder, after the export and before the import. The source isn't touched: its transport
      solutions are only ever added to, so a component an earlier run packaged stays there and is removed here instead.
        - tables that aren't migrated and aren't in the target (IgnoreSolutions, ExcludeComponents, ExcludePrefixes)
        - relationships between a migrated table and one of them, and the lookup columns that point at them (see
          Resolve-MigrationDependencies), with what uses them on migrated tables: form fields, subgrids, quick views,
          navigation links, and onchange events; view columns, conditions, sort orders, and joins; column mappings;
          field permissions; model-driven app components and site map entries for those tables
        - forms, views, processes, web resources, security roles, and global choices listed in ExcludeComponents or
          FlowNameExclude, or owned by an ignored solution (a choice a migrated column still uses is kept)
      solution.xml loses the matching root components, and the missing dependencies whose dependent was removed or
      trimmed here. Anything else that still needs a left-out component stays listed, so Test-MigZipDependencies reports
      it before the import. Writes transit-<solution>-<time>.csv (what was removed or trimmed, and why).
    #>
    param([Parameter(Mandatory)][string]$Zip, [Parameter(Mandatory)]$Filter, [string]$StateFolder = '.\migration-state')
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $report = [System.Collections.Generic.List[object]]::new()
    $note = { param([string]$Action, [string]$Kind, [string]$Name, [string]$Why) $report.Add([pscustomobject]@{ Action = $Action; Kind = $Kind; Name = $Name; Why = $Why }) }
    $lc = { param($v) "$v".Trim().ToLowerInvariant() }
    $gid = { param($v) "$v".Trim().Trim('{', '}').ToLowerInvariant() }
    $drop = { param($n) if ($n -and $n.ParentNode) { [void]$n.ParentNode.RemoveChild($n) } }
    $text = { param($n, [string]$Child) $x = $n.SelectSingleNode($Child); if ($x) { "$($x.InnerText)".Trim() } else { '' } }
    $newSet = { , [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $gone = $Filter.Tables; $cols = $Filter.Columns; $rels = $Filter.Relationships; $outIds = $Filter.OutIds
    $colsOf = @{}
    foreach ($k in $cols.Keys) { $p = $k.Split('.', 2); if (-not $colsOf.ContainsKey($p[0])) { $colsOf[$p[0]] = & $newSet }; [void]$colsOf[$p[0]].Add($p[1]) }
    $noCols = & $newSet
    $colSet = { param([string]$Table) $k = & $lc $Table; if ($colsOf.ContainsKey($k)) { , $colsOf[$k] } else { , $noCols } }
    $quickFormHit = { param([string]$Value) foreach ($m in [regex]::Matches("$Value", 'entityname="([^"]+)"')) { if ($gone.ContainsKey($m.Groups[1].Value.ToLowerInvariant())) { return $true } }; return $false }
    $rmTables = & $newSet; $rmCols = & $newSet; $rmRels = & $newSet; $rmIds = & $newSet; $rmChoices = & $newSet; $trimmed = & $newSet
    $rmFiles = [System.Collections.Generic.List[string]]::new()
    $appsTrimmed = $false

    $trimForm = {
        param($Form, $EntCols)
        $n = 0; $uids = & $newSet
        foreach ($c in @($Form.SelectNodes('.//control'))) {
            if (-not $c.SelectSingleNode('ancestor::form')) { continue }   # already removed with its cell
            $dfn = & $lc $c.GetAttribute('datafieldname')
            $relName = & $lc (& $text $c 'parameters/RelationshipName'); $target = & $lc (& $text $c 'parameters/TargetEntityType'); $qf = & $text $c 'parameters/QuickForms'
            if (-not (($dfn -and $EntCols.Contains($dfn)) -or ($relName -and $rels.ContainsKey($relName)) -or ($target -and $gone.ContainsKey($target)) -or ($qf -and (& $quickFormHit $qf)))) { continue }
            $u = $c.GetAttribute('uniqueid'); if ($u) { [void]$uids.Add((& $gid $u)) }
            $cell = $c.ParentNode
            if ($cell.LocalName -eq 'cell') {
                # the cell becomes a spacer, so the row, section, and tab layout stay as they are
                & $drop $c
                foreach ($x in @($cell.ChildNodes | Where-Object { $_.NodeType -eq 'Element' -and $_.LocalName -ne 'labels' })) { & $drop $x }
                $cell.SetAttribute('showlabel', 'false'); $cell.SetAttribute('userspacer', 'true')
            }
            else { & $drop $c }
            $n++
        }
        foreach ($x in @($Form.SelectNodes('.//NavBarByRelationshipItem'))) { if ($rels.ContainsKey((& $lc $x.GetAttribute('RelationshipName')))) { & $drop $x; $n++ } }
        foreach ($x in @($Form.SelectNodes('.//event[@attribute]'))) { if ($EntCols.Contains((& $lc $x.GetAttribute('attribute')))) { & $drop $x; $n++ } }
        foreach ($x in @($Form.SelectNodes('.//controlDescription[@forControl]'))) { if ($uids.Contains((& $gid $x.GetAttribute('forControl')))) { & $drop $x } }
        # containers left empty (innermost first, so Navigation goes when its NavBar does)
        $boxes = @($Form.SelectNodes('.//events | .//controlDescriptions | .//NavBar | .//Navigation')); [array]::Reverse($boxes)
        foreach ($x in $boxes) { if ($x.ParentNode -and -not $x.SelectNodes('*').Count) { & $drop $x } }
        return $n
    }
    $trimView = {
        param($View, $EntCols)
        $n = 0; $aliases = & $newSet
        $fetch = $View.SelectSingleNode('fetchxml/fetch')
        if ($fetch) {
            foreach ($le in @($fetch.SelectNodes('.//link-entity'))) {
                if (-not $le.SelectSingleNode('ancestor::fetch')) { continue }   # already removed with an outer join
                $own = & $lc $le.ParentNode.GetAttribute('name'); $ln = & $lc $le.GetAttribute('name')
                if (-not ($gone.ContainsKey($ln) -or (& $colSet $own).Contains((& $lc $le.GetAttribute('to'))) -or (& $colSet $ln).Contains((& $lc $le.GetAttribute('from'))))) { continue }
                foreach ($x in @($le.SelectNodes('descendant-or-self::link-entity'))) { $al = $x.GetAttribute('alias'); if ($al) { [void]$aliases.Add($al) } }
                & $drop $le; $n++
            }
            foreach ($x in @($fetch.SelectNodes('.//attribute | .//order'))) {
                $own = $x.SelectSingleNode('ancestor::*[self::entity or self::link-entity][1]')
                $an = if ($x.LocalName -eq 'order') { $x.GetAttribute('attribute') } else { $x.GetAttribute('name') }
                if ($own -and $an -and (& $colSet $own.GetAttribute('name')).Contains((& $lc $an))) { & $drop $x; $n++ }
            }
            foreach ($x in @($fetch.SelectNodes('.//condition'))) {
                $en = $x.GetAttribute('entityname')
                if ($en) { if ($aliases.Contains($en)) { & $drop $x; $n++ }; continue }
                $own = $x.SelectSingleNode('ancestor::*[self::entity or self::link-entity][1]')
                if ($own -and (& $colSet $own.GetAttribute('name')).Contains((& $lc $x.GetAttribute('attribute')))) { & $drop $x; $n++ }
            }
            $boxes = @($fetch.SelectNodes('.//filter')); [array]::Reverse($boxes)
            foreach ($x in $boxes) { if ($x.ParentNode -and -not $x.SelectNodes('*').Count) { & $drop $x } }
        }
        foreach ($c in @($View.SelectNodes('layoutxml/grid//cell'))) {
            $cn = & $lc $c.GetAttribute('name'); $al = if ($cn.Contains('.')) { $cn.Split('.')[0] } else { '' }
            if ($EntCols.Contains($cn) -or ($al -and $aliases.Contains($al))) { & $drop $c; $n++ }
        }
        return $n
    }

    $z = [IO.Compression.ZipFile]::Open((Resolve-Path $Zip).Path, 'Update')
    try {
        $readXml = { param([string]$Entry) $s = $z.GetEntry($Entry).Open(); try { $d = [System.Xml.XmlDocument]::new(); $d.PreserveWhitespace = $true; $d.Load($s); return , $d } finally { $s.Dispose() } }
        $label = { param($n) $x = $n.SelectSingleNode('LocalizedNames/LocalizedName'); if ($x) { $x.GetAttribute('description') } else { '' } }
        $cx = & $readXml 'customizations.xml'; $sx = & $readXml 'solution.xml'
        $root = $cx.DocumentElement
        $solName = & $text $sx.DocumentElement 'SolutionManifest/UniqueName'

        # tables: left out whole, or kept and trimmed
        foreach ($e in @($root.SelectNodes('Entities/Entity'))) {
            $en = & $lc (& $text $e 'Name')
            if ($en -and $gone.ContainsKey($en)) { & $drop $e; [void]$rmTables.Add($en); & $note 'removed' 'Table' $en $gone[$en]; continue }
            $ec = & $colSet $en
            if ($ec.Count) {
                foreach ($a in @($e.SelectNodes('EntityInfo/entity/attributes/attribute'))) {
                    $an = & $lc (& $text $a 'LogicalName'); if (-not $an) { $an = & $lc $a.GetAttribute('PhysicalName') }
                    if ($ec.Contains($an)) { & $drop $a; [void]$rmCols.Add("$en.$an"); & $note 'removed' 'Column' "$en.$an" $cols["$en.$an"] }
                }
            }
            foreach ($f in @($e.SelectNodes('FormXml/forms/systemform'))) {
                $fid = & $gid (& $text $f 'formid'); $fn = "$en / $(& $label $f)"
                if ($fid -and $outIds.ContainsKey($fid)) { & $drop $f; [void]$rmIds.Add($fid); & $note 'removed' 'Form' $fn $outIds[$fid]; continue }
                $form = $f.SelectSingleNode('form')
                if ($form) { $n = & $trimForm $form $ec; if ($n) { [void]$trimmed.Add($fid); & $note 'trimmed' 'Form' $fn "$n field(s), subgrid(s), link(s), or event(s) for left-out columns or tables taken off" } }
            }
            foreach ($v in @($e.SelectNodes('SavedQueries/savedqueries/savedquery'))) {
                $vid = & $gid (& $text $v 'savedqueryid'); $vn = "$en / $(& $label $v)"
                if ($vid -and $outIds.ContainsKey($vid)) { & $drop $v; [void]$rmIds.Add($vid); & $note 'removed' 'View' $vn $outIds[$vid]; continue }
                $n = & $trimView $v $ec
                if ($n) { [void]$trimmed.Add($vid); & $note 'trimmed' 'View' $vn "$n column(s), condition(s), or join(s) for left-out columns or tables taken off" }
            }
        }
        # relationships
        foreach ($r in @($root.SelectNodes('EntityRelationships/EntityRelationship'))) {
            $rn = & $lc $r.GetAttribute('Name')
            $side = @('ReferencingEntityName', 'ReferencedEntityName', 'FirstEntityName', 'SecondEntityName') | ForEach-Object { & $lc (& $text $r $_) } | Where-Object { $_ -and $gone.ContainsKey($_) } | Select-Object -First 1
            if (-not ($rels.ContainsKey($rn) -or $side)) { continue }
            & $drop $r; [void]$rmRels.Add($rn); & $note 'removed' 'Relationship' $r.GetAttribute('Name') $(if ($rels.ContainsKey($rn)) { $rels[$rn] } else { $gone[$side] })
        }
        # column mappings and field permissions
        foreach ($m in @($root.SelectNodes('EntityMaps/EntityMap'))) {
            $src = & $lc (& $text $m 'EntitySource'); $tgt = & $lc (& $text $m 'EntityTarget')
            if ($gone.ContainsKey($src) -or $gone.ContainsKey($tgt)) { & $drop $m; & $note 'removed' 'Column mappings' "$src -> $tgt" $(if ($gone.ContainsKey($src)) { $gone[$src] } else { $gone[$tgt] }); continue }
            foreach ($am in @($m.SelectNodes('AttributeMaps/AttributeMap'))) {
                $as = & $lc (& $text $am 'AttributeSource'); $at = & $lc (& $text $am 'AttributeTarget')
                if ((& $colSet $src).Contains($as) -or (& $colSet $tgt).Contains($at)) { & $drop $am; & $note 'removed' 'Column mapping' "$src.$as -> $tgt.$at" 'maps a left-out lookup column' }
            }
        }
        foreach ($fp in @($root.SelectNodes('FieldSecurityProfiles/FieldSecurityProfile/FieldPermissions/FieldPermission'))) {
            $en = & $lc $fp.GetAttribute('entityname'); $an = & $lc $fp.GetAttribute('attributelogicalname')
            if ($gone.ContainsKey($en) -or (& $colSet $en).Contains($an)) { & $drop $fp; & $note 'removed' 'Field permission' "$en.$an" 'for a left-out column or table' }
        }
        # model-driven apps and site maps
        foreach ($c in @($root.SelectNodes('AppModules/AppModule/AppModuleComponents/AppModuleComponent'))) {
            $sn = & $lc $c.GetAttribute('schemaName'); $cid = & $gid $c.GetAttribute('id')
            if (($c.GetAttribute('type') -eq '1' -and $gone.ContainsKey($sn)) -or ($cid -and ($Filter.ComponentIds.Contains($cid) -or $rmIds.Contains($cid)))) {
                & $drop $c; $appsTrimmed = $true; & $note 'removed' 'App component' $(if ($sn) { $sn } else { $cid }) 'a left-out table, or one of its forms, views, or charts'
            }
        }
        foreach ($s in @($root.SelectNodes('//SubArea[@Entity]'))) {
            $en = & $lc $s.GetAttribute('Entity')
            if ($gone.ContainsKey($en)) { & $drop $s; $appsTrimmed = $true; & $note 'removed' 'Site map entry' "$($s.GetAttribute('Id')) ($en)" $gone[$en] }
        }
        # global choices, processes, web resources, and roles that this run's settings leave out
        $used = & $newSet
        foreach ($o in @($root.SelectNodes('Entities/Entity/EntityInfo/entity/attributes/attribute/OptionSetName'))) { [void]$used.Add("$($o.InnerText)".Trim()) }
        foreach ($o in @($root.SelectNodes('optionsets/optionset'))) {
            $on = & $lc $o.GetAttribute('Name')
            if (-not $Filter.Choices.ContainsKey($on)) { continue }
            if ($used.Contains($on)) { & $note 'kept' 'Choice' $on "$($Filter.Choices[$on]), but a migrated column uses it"; continue }
            & $drop $o; [void]$rmChoices.Add($on); & $note 'removed' 'Choice' $on $Filter.Choices[$on]
        }
        foreach ($w in @($root.SelectNodes('Workflows/Workflow'))) {
            $wid = & $gid $w.GetAttribute('WorkflowId')
            if (-not ($wid -and $outIds.ContainsKey($wid))) { continue }
            foreach ($fn in 'JsonFileName', 'XamlFileName') { $f = & $text $w $fn; if ($f) { $rmFiles.Add($f.TrimStart('/')) } }
            & $drop $w; [void]$rmIds.Add($wid); & $note 'removed' 'Process' $w.GetAttribute('Name') $outIds[$wid]
        }
        foreach ($w in @($root.SelectNodes('WebResources/WebResource'))) {
            $wid = & $gid (& $text $w 'WebResourceId')
            if (-not ($wid -and $outIds.ContainsKey($wid))) { continue }
            $f = & $text $w 'FileName'; if ($f) { $rmFiles.Add($f.TrimStart('/')) }
            & $drop $w; [void]$rmIds.Add($wid); & $note 'removed' 'Web resource' (& $text $w 'Name') $outIds[$wid]
        }
        foreach ($r in @($root.SelectNodes('Roles/Role'))) {
            $rid = & $gid $r.GetAttribute('id')
            if ($rid -and $outIds.ContainsKey($rid)) { & $drop $r; [void]$rmIds.Add($rid); & $note 'removed' 'Security role' $r.GetAttribute('name') $outIds[$rid] }
        }

        # solution.xml: root components that were removed, and missing dependencies of what was removed or trimmed
        $removed = {
            param($n)
            $t = $n.GetAttribute('type'); $sn = & $lc $n.GetAttribute('schemaName'); $ps = & $lc $n.GetAttribute('parentSchemaName'); $id = & $gid $n.GetAttribute('id')
            switch ($t) {
                '1' { return $rmTables.Contains($sn) }
                '2' { return $rmTables.Contains($ps) -or $rmCols.Contains("$ps.$sn") }
                '9' { return $rmChoices.Contains($sn) }
                '10' { return $rmRels.Contains($sn) }
                default { return [bool](($id -and $rmIds.Contains($id)) -or ($ps -and $rmTables.Contains($ps))) }
            }
        }
        $leftOutRef = {
            param($n)
            $t = $n.GetAttribute('type'); $sn = & $lc $n.GetAttribute('schemaName'); $ps = & $lc $n.GetAttribute('parentSchemaName'); $id = & $gid $n.GetAttribute('id')
            if ($ps -and $gone.ContainsKey($ps)) { return $true }
            switch ($t) {
                '1' { return $gone.ContainsKey($sn) }
                '2' { return $cols.ContainsKey("$ps.$sn") }
                '10' { return $rels.ContainsKey($sn) }
                default { return [bool]($id -and ($Filter.ComponentIds.Contains($id) -or $rmIds.Contains($id))) }
            }
        }
        $man = $sx.DocumentElement.SelectSingleNode('SolutionManifest')
        $rootsRemoved = 0; $depsRemoved = 0
        foreach ($rc in @($man.SelectNodes('RootComponents/RootComponent'))) { if (& $removed $rc) { & $drop $rc; $rootsRemoved++ } }
        foreach ($md in @($man.SelectNodes('MissingDependencies/MissingDependency'))) {
            $req = $md.SelectSingleNode('Required'); $dep = $md.SelectSingleNode('Dependent')
            if (-not $dep) { continue }
            $dt = $dep.GetAttribute('type'); $did = & $gid $dep.GetAttribute('id')
            $gone2 = & $removed $dep
            $trim = $req -and (& $leftOutRef $req) -and ((($dt -in '24', '26', '60') -and $did -and $trimmed.Contains($did)) -or ($dt -in '62', '80' -and $appsTrimmed))
            if ($gone2 -or $trim) { & $drop $md; $depsRemoved++ }
        }

        $changed = $report.Count -or $rootsRemoved -or $depsRemoved
        if ($changed) {
            $writeXml = {
                param([string]$Entry, $Doc)
                $z.GetEntry($Entry).Delete()
                $w = [IO.StreamWriter]::new($z.CreateEntry($Entry).Open(), [Text.UTF8Encoding]::new($true))
                try { $Doc.Save($w) } finally { $w.Dispose() }
            }
            & $writeXml 'customizations.xml' $cx
            & $writeXml 'solution.xml' $sx
            foreach ($f in $rmFiles) { $ze = $z.GetEntry($f); if ($ze) { $ze.Delete() } }
        }
    }
    finally { $z.Dispose() }
    $file = $null
    if ($report.Count) {
        New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
        $file = Join-Path $StateFolder ('transit-{0}-{1}.csv' -f $solName, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        $report | Export-Csv $file -NoTypeInformation -Encoding utf8
    }
    [pscustomobject]@{ Solution = $solName; Removed = @($report | Where-Object Action -eq 'removed').Count; Trimmed = @($report | Where-Object Action -eq 'trimmed').Count
        Kept = @($report | Where-Object Action -eq 'kept').Count; RootComponentsRemoved = $rootsRemoved; MissingDependenciesRemoved = $depsRemoved; Report = $file; Rows = $report
    }
}

function Test-MigZipDependencies {
    <#
    .SYNOPSIS
      Checks an exported solution's own list of missing dependencies against the target, before it's imported.
    .DESCRIPTION
      Every exported solution lists, in solution.xml, the components it needs that it doesn't contain, with the solution
      each comes from. This is the platform's final word on what the import needs, so it catches anything the dependency
      records didn't. Returns one line per problem, naming what needs the missing component (empty when the import has
      what it needs). With -Filter (v1.5.2), a component that's left out on purpose is reported with why and what to do.
    #>
    param([Parameter(Mandatory)][string]$Zip, [Parameter(Mandatory)][string]$TargetUrl, $Filter)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead((Resolve-Path $Zip))
    try { $r = [IO.StreamReader]::new($z.GetEntry('solution.xml').Open()); [xml]$x = $r.ReadToEnd(); $r.Close() } finally { $z.Dispose() }
    $missing = @($x.SelectNodes('//MissingDependencies/MissingDependency'))
    if (-not $missing.Count) { return @() }
    $tgtSols = @{}; foreach ($s in (Get-DvAll -OrgUrl $TargetUrl -Path 'solutions?$select=uniquename,version')) { $tgtSols[$s.uniquename] = $s.version }
    $tgtTables = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in (Get-DvAll -OrgUrl $TargetUrl -Path 'EntityDefinitions?$select=LogicalName')) { [void]$tgtTables.Add($e.LogicalName) }
    # attributes vary by component type, so read them with GetAttribute ('' when missing)
    $label = {
        param($n)
        if (-not $n) { return 'something' }
        $t = $n.GetAttribute('type'); $kind = if ($t -match '^\d+$' -and $script:ComponentKinds.ContainsKey([int]$t)) { $script:ComponentKinds[[int]$t].ToLower() } else { "component type $t" }
        $name = foreach ($a in 'schemaName', 'displayName', 'id') { if ($n.GetAttribute($a)) { $n.GetAttribute($a); break } }
        $parent = foreach ($a in 'parentSchemaName', 'parentDisplayName') { if ($n.GetAttribute($a)) { $n.GetAttribute($a); break } }
        "$kind $name$(if ($parent) { " on $parent" })"
    }
    $leftOutWhy = {
        param($n)
        if (-not $Filter -or -not $n) { return $null }
        $t = $n.GetAttribute('type'); $sn = $n.GetAttribute('schemaName').ToLowerInvariant(); $ps = $n.GetAttribute('parentSchemaName').ToLowerInvariant()
        if ($t -eq '1' -and $Filter.Tables.ContainsKey($sn)) { return $Filter.Tables[$sn] }
        if ($t -eq '2' -and $Filter.Columns.ContainsKey("$ps.$sn")) { return "it's a lookup to a table that isn't migrated: $($Filter.Columns["$ps.$sn"])" }
        if ($t -eq '10' -and $Filter.Relationships.ContainsKey($sn)) { return "it's a relationship with a table that isn't migrated: $($Filter.Relationships[$sn])" }
        if ($ps -and $Filter.Tables.ContainsKey($ps)) { return $Filter.Tables[$ps] }
        return $null
    }
    $bySolution = @{}; $tablesMissing = @{}; $leftOutUses = [System.Collections.Generic.List[string]]::new()
    foreach ($m in $missing) {
        $req = $m.SelectSingleNode('Required'); $dep = $m.SelectSingleNode('Dependent')
        if (-not $req) { continue }
        $rv = @{}; foreach ($a in 'solution', 'type', 'schemaName', 'displayName', 'id') { $rv[$a] = $req.GetAttribute($a) }
        $needer = & $label $dep
        $why = & $leftOutWhy $req
        if ($why) {
            $line = "$needer needs $(& $label $req), which is left out ($why). Leave it out too (ExcludeComponents, or FlowNameExclude for a flow), or migrate that table"
            if (-not $leftOutUses.Contains($line)) { $leftOutUses.Add($line) }
            continue
        }
        $solName = ($rv.solution -replace '\s*\([^)]*\)\s*$', '').Trim()
        if ($solName -in '', 'System', 'Basic') { continue }
        if ($solName -eq 'Active') {
            if ($rv.type -eq '1' -and $rv.schemaName -and -not $tgtTables.Contains($rv.schemaName)) {
                if (-not $tablesMissing.ContainsKey($rv.schemaName)) { $tablesMissing[$rv.schemaName] = [System.Collections.Generic.List[string]]::new() }
                if (-not $tablesMissing[$rv.schemaName].Contains($needer)) { $tablesMissing[$rv.schemaName].Add($needer) }
            }
            continue
        }
        if ($tgtSols.ContainsKey($solName)) { continue }
        if (-not $bySolution.ContainsKey($solName)) { $bySolution[$solName] = [ordered]@{} }
        $what = if ($rv.schemaName) { $rv.schemaName } elseif ($rv.displayName) { $rv.displayName } else { $rv.id }
        if ($what) { if (-not $bySolution[$solName].Contains($what)) { $bySolution[$solName][$what] = [System.Collections.Generic.List[string]]::new() }; if (-not $bySolution[$solName][$what].Contains($needer)) { $bySolution[$solName][$what].Add($needer) } }
    }
    $sample = { param($list) $a = @($list); (@($a | Select-Object -First 3) -join '; ') + $(if ($a.Count -gt 3) { "; and $($a.Count - 3) more" } else { '' }) }
    $problems = @()
    foreach ($s in $bySolution.Keys) {
        $needs = @($bySolution[$s].Keys | ForEach-Object { "$_ (needed by $(& $sample $bySolution[$s][$_]))" })
        $problems += "needs $($needs.Count) component(s) from solution $s, which isn't in the target: $($needs -join ' | '). Install $s in the target, add its managed .zip to VendorZips, list it in IgnoreSolutions to leave it out, or leave out what needs it."
    }
    foreach ($t in $tablesMissing.Keys) { $problems += "needs table $t (unmanaged in the source), which isn't in the target yet; needed by $(& $sample $tablesMissing[$t]). Run -Phase Dependencies to see where it's packaged, or leave out what needs it." }
    foreach ($l in $leftOutUses) { $problems += $l }
    return $problems
}

function Test-MigrationCoverage {
    <#
    .SYNOPSIS
      Lists every customization and table in the source that should reach the target but hasn't yet (read-only).

    .DESCRIPTION
      Writes a CSV (Area, Kind, Name, Status, Blocking, Action, Detail). Blocking items fail the cutover GO/NO-GO gate:
        not packaged           found in the source (your solutions, your prefixes, unmanaged roles and processes) but not
                               in a transport solution yet: run -Phase Prepare (or Package, then Deploy)
        not included           unmanaged customizations the toolkit doesn't take on its own (another publisher's prefix,
                               plug-in assemblies and custom APIs outside your solutions): include or exclude them
        not in target          packaged but not deployed yet, a managed solution the target doesn't have, or one of your
                               solutions (or one of its components) missing in the target
        data not copied        a custom table that isn't in the data scope (TablePrefixes/Tables) or ExcludeTables
      Non-blocking items (excluded, ignored, environment-specific values, not covered by the toolkit, after cutover) are listed too.
      Automation components are deployed at cutover, after the gate, so the target check covers Core and Apps.
    #>
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [Parameter(Mandatory)]$Scope,
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)][hashtable]$Transport,
        [string[]]$VendorSolutions = @(),
        $DataScope,
        [switch]$CheckTarget,
        [Parameter(Mandatory)][string]$OutFile
    )
    $rows = [System.Collections.Generic.List[object]]::new()
    $row = {
        param([string]$Area, [string]$Kind, [string]$Name, [string]$Status, [bool]$Blocking, [string]$Action, [string]$Detail)
        $rows.Add([pscustomobject]@{ Area = $Area; Kind = $Kind; Name = $Name; Status = $Status; Blocking = $(if ($Blocking) { 'yes' } else { 'no' }); Action = $Action; Detail = $Detail })
    }
    $nameOf = { param([string]$id) if ($Plan.Names.ContainsKey($id)) { $Plan.Names[$id] } else { $id } }
    $kindOf = { param([int]$t) if ($script:ComponentKinds.ContainsKey($t)) { $script:ComponentKinds[$t] } elseif ($Plan.EntityOfType.ContainsKey($t)) { $Plan.EntityOfType[$t] } else { "Component type $t" } }
    $prepare = 'Run -Phase Prepare (or -Phase Package, then -Phase Deploy)'
    $deploy = 'Run -Phase Deploy (or -Phase Prepare)'

    # 1. packaged in a transport solution in the source
    $srcMembers = @{}
    $packaged = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($b in 'Core', 'Apps', 'Automation') {
        $srcMembers[$b] = Get-MigSolutionMembers $SourceUrl $Transport[$b]
        if ($srcMembers[$b]) { foreach ($k in $srcMembers[$b].Keys) { [void]$packaged.Add($k) } }
    }
    foreach ($i in $Plan.Items) { if (-not $packaged.Contains($i.Id)) { & $row 'Customizations' $i.Kind $i.Name 'not packaged' $true $prepare "$($i.Origin); travels in $($Transport[$i.Bucket])" } }
    # 2. found, but not taken on its own
    foreach ($f in @($Scope.Flagged) + @($Plan.Flagged)) { & $row 'Customizations' $f.Kind $f.Name 'not included' $true $f.Action $f.Reason }
    # 3. managed solutions from other publishers (ISVs, your own managed solutions)
    $tgtVersion = @{}
    foreach ($s in (Get-DvAll -OrgUrl $TargetUrl -Path 'solutions?$select=uniquename,version')) { $tgtVersion[$s.uniquename] = $s.version }
    foreach ($m in $Scope.ManagedSolutions) {
        $have = $tgtVersion[$m.UniqueName]
        if ($have -and [version]$have -ge [version]$m.Version) { continue }
        $inZip = $m.UniqueName -in $VendorSolutions
        if ($inZip -and -not $CheckTarget) { continue }
        & $row 'Managed solutions' 'Managed solution' "$($m.UniqueName) $($m.Version)" 'not in target' $true $(if ($inZip) { $deploy } else { 'Add its managed .zip to VendorZips, then run -Phase Deploy' }) "publisher $($m.Publisher); target has $(if ($have) { $have } else { 'none' })"
    }
    if ($CheckTarget) {
        # Imported components can get new IDs in the target, so source and target are matched by name (Get-MigComponentIndex).
        $srcIndex = Get-MigComponentIndex $SourceUrl
        $tgtIndex = Get-MigComponentIndex $TargetUrl
        # 4. deployed: Core and Apps transport solutions in the target
        foreach ($b in 'Core', 'Apps') {
            if (-not $srcMembers[$b]) { continue }
            $tgtMembers = Get-MigSolutionMembers $TargetUrl $Transport[$b]
            if ($null -eq $tgtMembers) { & $row 'Customizations' 'Solution' $Transport[$b] 'not in target' $true $deploy "$($srcMembers[$b].Count) component(s) packaged in the source"; continue }
            $tgtKeys = Get-MigKeySet $tgtIndex $tgtMembers
            foreach ($id in $srcMembers[$b].Keys) {
                if ($tgtKeys.Contains((Get-MigComponentKey $srcIndex $id))) { continue }
                # left out by the settings but still in the source transport solution from an earlier run: removed from the
                # exported copy, so it's expected to be missing (v1.5.2)
                if ($Plan.ExcludedIds.Contains($id) -or $Plan.ExcludeKeys.Contains($id) -or $Plan.Ignored.ContainsKey($id) -or ($Plan.LeftOut -and $Plan.LeftOut.Ids.Contains($id))) {
                    & $row 'Customizations' (& $kindOf $srcMembers[$b][$id]) (& $nameOf $id) 'left out' $false 'Left out by the settings; removed from the exported copy before the import' "in $($Transport[$b]) in the source from an earlier run"
                    continue
                }
                & $row 'Customizations' (& $kindOf $srcMembers[$b][$id]) (& $nameOf $id) 'not in target' $true $deploy "in $($Transport[$b]) in the source"
            }
        }
        # 5. your solutions in the target, with the same components
        foreach ($cs in $Scope.CustomerSolutions) {
            $tgtMembers = Get-MigSolutionMembers $TargetUrl $cs.UniqueName
            if ($null -eq $tgtMembers) { & $row 'Your solutions' 'Solution' $cs.UniqueName 'not in target' $true $deploy "publisher $($cs.Publisher), version $($cs.Version)"; continue }
            $tgtKeys = Get-MigKeySet $tgtIndex $tgtMembers
            foreach ($m in @($Plan.Members[$cs.UniqueName])) {
                if ($m.Bucket -notin 'Core', 'Apps' -or $Plan.ExcludedIds.Contains($m.Id) -or $Plan.Ignored.ContainsKey($m.Id) -or ($Plan.LeftOut -and $Plan.LeftOut.Ids.Contains($m.Id)) -or $tgtKeys.Contains((Get-MigComponentKey $srcIndex $m.Id))) { continue }
                & $row 'Your solutions' $m.Kind $m.Name 'not in target solution' $true $deploy "solution $($cs.UniqueName)"
            }
        }
    }
    # 6. data
    if ($DataScope) {
        foreach ($t in @($DataScope.MissingInTarget)) { & $row 'Data' 'Table' $t 'not in target' $true 'Run -Phase Prepare (it deploys the table), then -Phase Sync' 'in the data scope; Sync skips it until the table exists in the target' }
        foreach ($t in @($DataScope.NotInScope)) { & $row 'Data' 'Table' $t.Name 'data not copied' $true 'Add it to TablePrefixes or Tables, or list it in ExcludeTables' $t.Reason }
        foreach ($t in @($DataScope.Excluded)) { & $row 'Data' 'Table' $t 'excluded' $false 'Listed in ExcludeTables' '' }
        foreach ($t in @($DataScope.Ignored)) { & $row 'Data' 'Table' $t 'ignored' $false 'Listed in IgnoreSolutions' 'its rows are not copied' }
    }
    # 7. for information
    foreach ($s in @($Scope.IgnoredSolutions)) {
        & $row 'Solutions' 'Solution' "$($s.UniqueName) $($s.Version)" 'ignored' $false 'Listed in IgnoreSolutions: not moved, and not required in the target' "$(if ($s.Managed) { 'managed' } else { 'unmanaged' }); $($s.Components) component(s) it owns left out; $($s.Referenced) it only references (owned by other solutions) still in scope"
    }
    foreach ($x in $Plan.Info) { & $row 'Customizations' $x.Kind $x.Name $x.Status $false $x.Action $x.Detail }

    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($rows.Count) { $rows | Export-Csv $OutFile -NoTypeInformation -Encoding utf8 } else { 'Area,Kind,Name,Status,Blocking,Action,Detail' | Set-Content $OutFile -Encoding utf8 }
    $blocking = @($rows | Where-Object Blocking -eq 'yes')
    if ($blocking.Count) {
        $by = ($blocking | Group-Object Status | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', '
        Write-MigLog "Coverage: $($blocking.Count) item(s) in the source aren't covered yet ($by). Report: $OutFile" 'Warning'
        foreach ($b in ($blocking | Select-Object -First 15)) { Write-MigLog ("  {0}: {1} {2} -> {3}" -f $b.Status, $b.Kind, $b.Name, $b.Action) 'Warning' }
        if ($blocking.Count -gt 15) { Write-MigLog "  ... and $($blocking.Count - 15) more in the report" 'Warning' }
    }
    else { Write-MigLog "Coverage: every customization$(if ($DataScope) { ' and table' }) found in the source is packaged$(if ($CheckTarget) { ' and in the target' }). Report: $OutFile" 'Success' }
    $script:MigLastCoverage = [pscustomobject]@{ Blocking = $blocking.Count; Total = $rows.Count; Report = $OutFile; Rows = $rows }
    return $script:MigLastCoverage
}

function Copy-CustomerSolutions {
    <#
    .SYNOPSIS
      Recreates your unmanaged solutions in the target: same publisher, unique name, version, and components.

    .DESCRIPTION
      The components arrive with the transport solutions; this rebuilds the solution containers around them, so you keep
      working in the same solutions after cutover. Publishers that don't exist in the target are created with the same
      unique name, prefix, and choice-value prefix. Components that travel in the Automation solution (flows, connection
      references, environment variables, plug-ins) are added with -IncludeAutomation, after they're deployed at cutover.
      Only adds; never removes. Writes customer-solutions.csv.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [Parameter(Mandatory)]$Scope,
        [Parameter(Mandatory)]$Plan,
        [switch]$IncludeAutomation,
        [string]$StateFolder = '.\migration-state',
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $TargetUrl = $TargetUrl.TrimEnd('/')
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "solutions-$runId.log")
    $report = [System.Collections.Generic.List[object]]::new()
    $tPub = @{}; foreach ($p in (Get-DvAll -OrgUrl $TargetUrl -Path 'publishers?$select=publisherid,uniquename')) { $tPub[$p.uniquename] = $p.publisherid }
    $tTypeOf = @{}; foreach ($d in (Get-DvAll -OrgUrl $TargetUrl -Path 'solutioncomponentdefinitions?$select=primaryentityname,solutioncomponenttype')) { $tTypeOf[$d.primaryentityname] = [int]$d.solutioncomponenttype }
    # Imported components can get new IDs in the target: match them by name.
    $srcIndex = Get-MigComponentIndex $SourceUrl.TrimEnd('/')
    $tgtIndex = Get-MigComponentIndex $TargetUrl
    foreach ($cs in $Scope.CustomerSolutions) {
        $pub = $Scope.Publishers | Where-Object Id -eq $cs.PublisherId | Select-Object -First 1
        if (-not $tPub.ContainsKey($pub.UniqueName)) {
            Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path 'publishers' -Body @{ uniquename = $pub.UniqueName; friendlyname = $pub.FriendlyName; customizationprefix = $pub.Prefix.TrimEnd('_')
                customizationoptionvalueprefix = $pub.OptionValuePrefix; description = "$($pub.Description)" } | Out-Null
            $tPub[$pub.UniqueName] = (Invoke-Dv -OrgUrl $TargetUrl -Path "publishers?`$select=publisherid&`$filter=uniquename eq '$($pub.UniqueName)'").value[0].publisherid
            Write-MigLog "Created publisher $($pub.UniqueName) ($($pub.Prefix)) in the target"
        }
        $ts = @((Invoke-Dv -OrgUrl $TargetUrl -Path "solutions?`$select=solutionid,version,friendlyname&`$filter=uniquename eq '$($cs.UniqueName)'").value)
        if (-not $ts.Count) {
            Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path 'solutions' -Body @{ uniquename = $cs.UniqueName; friendlyname = $cs.FriendlyName; version = $cs.Version; description = "$($cs.Description)"
                'publisherid@odata.bind' = "/publishers($($tPub[$pub.UniqueName]))" } | Out-Null
            Write-MigLog "Created solution $($cs.UniqueName) $($cs.Version) in the target"
        }
        elseif ($ts[0].version -ne $cs.Version -or $ts[0].friendlyname -ne $cs.FriendlyName) {
            Invoke-Dv -OrgUrl $TargetUrl -Method PATCH -Path "solutions($($ts[0].solutionid))" -Body @{ version = $cs.Version; friendlyname = $cs.FriendlyName } | Out-Null
            Write-MigLog "Updated solution $($cs.UniqueName) to version $($cs.Version) in the target"
        }
        $have = Get-MigKeySet $tgtIndex (Get-MigSolutionMembers $TargetUrl $cs.UniqueName)
        foreach ($m in @($Plan.Members[$cs.UniqueName])) {
            $key = Get-MigComponentKey $srcIndex $m.Id
            $status = if ($Plan.ExcludedIds.Contains($m.Id)) { 'excluded' }
            elseif ($Plan.Ignored.ContainsKey($m.Id)) { 'ignored (IgnoreSolutions)' }
            elseif ($Plan.LeftOut -and $Plan.LeftOut.Ids.Contains($m.Id)) { 'left out (points at a table that isn''t migrated; see left-out-references.csv)' }
            elseif ($m.Bucket -eq 'Skip') { 'not copied (environment-specific value)' }
            elseif ($m.Bucket -eq 'NotCovered') { 'not copied (not covered by the toolkit)' }
            elseif ($m.Bucket -eq 'Automation' -and -not $IncludeAutomation) { 'pending (arrives with the Automation solution at cutover)' }
            elseif ($have.Contains($key)) { 'present' }
            else { $null }
            if (-not $status) {
                $type = if ($m.Entity) { $tTypeOf[$m.Entity] } else { $m.Type }
                $targetId = if ($key -like 'id|*') { $m.Id } else { $tgtIndex.ByKey[$key] }
                if (-not $type) { $status = "FAILED: the target has no $($m.Entity) component type" }
                elseif (-not $targetId) { $status = "FAILED: $($key -replace '\|', ' ') isn't in the target (deploy it first)" }
                else {
                    try {
                        Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path 'AddSolutionComponent' -MaxAttempts 3 -Body @{ ComponentId = $targetId; ComponentType = $type; SolutionUniqueName = $cs.UniqueName
                            AddRequiredComponents = $false; DoNotIncludeSubcomponents = $m.NoSub } | Out-Null
                        [void]$have.Add($key)
                        $status = 'added'
                    }
                    catch { $status = "FAILED: $($_.Exception.Message.Substring(0, [Math]::Min(250, $_.Exception.Message.Length)))" }
                }
            }
            $report.Add([pscustomobject]@{ Solution = $cs.UniqueName; Kind = $m.Kind; Name = $m.Name; Status = $status })
        }
    }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $report | Export-Csv (Join-Path $StateFolder 'customer-solutions.csv') -NoTypeInformation -Encoding utf8
    $failed = @($report | Where-Object Status -like 'FAILED*')
    $script:MigLastContainers = [pscustomobject]@{ Solutions = @($Scope.CustomerSolutions).Count; Added = @($report | Where-Object Status -eq 'added').Count; Failed = $failed.Count
        Pending = @($report | Where-Object Status -like 'pending*').Count
    }
    $c = $script:MigLastContainers
    Write-MigLog ("Your solutions in the target: {0} solution(s); components added {1}, already there {2}, pending until cutover {3}, failed {4} (see customer-solutions.csv)" -f `
            $c.Solutions, $c.Added, @($report | Where-Object Status -eq 'present').Count, $c.Pending, $c.Failed) $(if ($c.Failed) { 'Warning' } else { 'Success' })
}

# =====================================================================================================================
#  Step: New-MigrationSolutions
# =====================================================================================================================
function New-MigrationSolutions {
    <#
    .SYNOPSIS
      Packages your customizations into migration solutions in the SOURCE org, without changing them.

    .DESCRIPTION
      Creates (if missing) three unmanaged solutions under an existing publisher and adds the components that
      Get-MigrationPackagePlan finds: everything in your unmanaged solutions, everything with your publishers' prefixes,
      your security roles, and your processes. The plan is worked out again on every run, so new customizations are
      picked up.
        Core        tables (with all columns, forms, views, relationships), your columns, relationships, forms, and views
                    on other tables, global choices, web resources, security roles, and other schema
        Apps        canvas apps, model-driven apps (with their site maps), and other app components
        Automation  cloud flows, classic workflows, actions, business rules, business process flows, connection
                    references, environment variable definitions, plug-ins and custom APIs from your solutions
      The solutions are transport containers only: components keep their schema names and stay unmanaged.
      For every connector used by an in-scope flow, the script makes sure a connection reference exists in the
      Automation solution, so Deploy-MigrationSolutions -RewriteFlowConnections can bind flows to references
      in transit (the source flows themselves aren't edited).
      Idempotent; writes packaging-report.csv.

      What this changes in the source: it creates the three transport solutions, adds existing components to them
      (adding a component to a solution doesn't change the component), and creates a connection reference for any
      connector used by a flow that doesn't have one. It doesn't publish: unpublished edits stay unpublished and
      aren't exported. Use -PublishSource only if you want pending source customizations published and included.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$PublisherUniqueName,
        [Parameter(Mandatory)]$Plan,
        [string]$CoreSolution = 'MigrationCore',
        [string]$AppsSolution = 'MigrationApps',
        [string]$AutomationSolution = 'MigrationAutomation',
        [switch]$PublishSource,
        [string]$StateFolder = '.\migration-state',
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $SourceUrl = $SourceUrl.TrimEnd('/')
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "package-$runId.log")
    $report = [System.Collections.Generic.List[object]]::new()

    $pub = (Invoke-Dv -OrgUrl $SourceUrl -Path "publishers?`$select=publisherid,customizationprefix&`$filter=uniquename eq '$PublisherUniqueName'").value
    if (-not $pub) { throw "Publisher $PublisherUniqueName not found in the source." }
    foreach ($s in $CoreSolution, $AppsSolution, $AutomationSolution) {
        if (-not (Invoke-Dv -OrgUrl $SourceUrl -Path "solutions?`$select=solutionid&`$filter=uniquename eq '$s'").value) {
            Invoke-Dv -OrgUrl $SourceUrl -Method POST -Path 'solutions' -Body @{ uniquename = $s; friendlyname = $s; version = '1.0.0.0'; 'publisherid@odata.bind' = "/publishers($($pub[0].publisherid))"
                description = 'Migration transport solution (components unchanged)' } | Out-Null
            Write-MigLog "Created solution $s"
        }
    }
    function Get-SolutionObjects([string]$name) {
        $id = (Invoke-Dv -OrgUrl $SourceUrl -Path "solutions?`$select=solutionid&`$filter=uniquename eq '$name'").value[0].solutionid
        $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($c in (Get-DvAll -OrgUrl $SourceUrl -Path "solutioncomponents?`$select=objectid&`$filter=_solutionid_value eq $id")) { [void]$set.Add($c.objectid) }
        return , $set
    }
    function Add-Component([string]$solution, [System.Collections.Generic.HashSet[string]]$have, [string]$id, [int]$type, [string]$kind, [string]$name, [string]$origin, [bool]$noSub = $false) {
        if ($have.Contains($id)) { $report.Add([pscustomobject]@{ Solution = $solution; Kind = $kind; Name = $name; Origin = $origin; Status = 'already in solution' }); return }
        try {
            Invoke-Dv -OrgUrl $SourceUrl -Method POST -Path 'AddSolutionComponent' -Body @{ ComponentId = $id; ComponentType = $type; SolutionUniqueName = $solution
                AddRequiredComponents = $false; DoNotIncludeSubcomponents = $noSub } | Out-Null
            [void]$have.Add($id)
            $report.Add([pscustomobject]@{ Solution = $solution; Kind = $kind; Name = $name; Origin = $origin; Status = 'added' })
        }
        catch { $report.Add([pscustomobject]@{ Solution = $solution; Kind = $kind; Name = $name; Origin = $origin; Status = "FAILED: $($_.Exception.Message.Substring(0, [Math]::Min(250, $_.Exception.Message.Length)))" }) }
    }

    $solutionOf = @{ Core = $CoreSolution; Apps = $AppsSolution; Automation = $AutomationSolution }
    $have = @{}
    foreach ($b in 'Core', 'Apps', 'Automation') { $have[$b] = Get-SolutionObjects $solutionOf[$b] }
    foreach ($b in 'Core', 'Apps', 'Automation') {
        foreach ($i in @($Plan.Items | Where-Object Bucket -eq $b)) { Add-Component $solutionOf[$b] $have[$b] $i.Id $i.Type $i.Kind $i.Name $i.Origin $i.NoSub }
    }

    # ---- a connection reference in the Automation solution for every connector an in-scope flow uses
    $auto = $have['Automation']
    $crs = @($Plan.ConnectionReferences)
    $crType = $Plan.TypeOf['connectionreference']
    $pfx = $pub[0].customizationprefix
    foreach ($api in $Plan.Connectors.Keys) {
        $inSol = $crs | Where-Object { $_.connectorid -like "*/$api" -and $auto.Contains($_.connectionreferenceid) } | Select-Object -First 1
        if ($inSol) { continue }
        $ln = "${pfx}_mig$($api -replace '^shared_', '')".ToLower()
        $ln = $ln.Substring(0, [Math]::Min(90, $ln.Length))
        $existing = $crs | Where-Object connectionreferencelogicalname -eq $ln | Select-Object -First 1
        if ($existing) { Add-Component $AutomationSolution $auto $existing.connectionreferenceid $crType 'Connection reference' $ln "connector $api"; continue }
        Invoke-Dv -OrgUrl $SourceUrl -Method POST -Path 'connectionreferences' -Headers @{ 'MSCRM.SolutionUniqueName' = $AutomationSolution } -Body @{
            connectionreferencelogicalname = $ln; connectionreferencedisplayname = "$($api -replace '^shared_', '') (migration)"; connectorid = "/providers/Microsoft.PowerApps/apis/$api" } | Out-Null
        $report.Add([pscustomobject]@{ Solution = $AutomationSolution; Kind = 'Connection reference'; Name = $ln; Origin = "connector $api"; Status = 'created for flow binding' })
    }
    if ($PublishSource) { Invoke-Dv -OrgUrl $SourceUrl -Method POST -Path 'PublishAllXml' -Body @{} | Out-Null; Write-MigLog 'Published all customizations in the source (-PublishSource).' 'Warning' }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $report | Export-Csv (Join-Path $StateFolder 'packaging-report.csv') -NoTypeInformation -Encoding utf8
    $report | Group-Object Solution, Kind, { $_.Status -replace ':.*' } | Sort-Object Name | ForEach-Object { Write-MigLog ("{0,-70} {1,5}" -f $_.Name, $_.Count) }
    $failed = @($report | Where-Object Status -like 'FAILED*')
    $script:MigLastPackage = [pscustomobject]@{ Components = $report.Count; Failed = $failed.Count; Added = @($report | Where-Object Status -eq 'added').Count }
    Write-MigLog "Packaging done: $($report.Count) components ($($script:MigLastPackage.Added) newly added), $($failed.Count) failed." $(if ($failed.Count) { 'Warning' } else { 'Success' })
}

# =====================================================================================================================
#  Step: Deploy-MigrationSolutions
# =====================================================================================================================
function Deploy-MigrationSolutions {
    <#
    .SYNOPSIS
      Exports the migration solutions from the source and imports them into the target, in dependency order.

    .DESCRIPTION
      1. Imports managed prerequisite packages (-VendorZip, for example a managed ISV/partner solution) into the
         target if they're missing or older.
      2. Bumps the revision number of each migration solution in the source, exports it unmanaged with PAC CLI,
         and imports it unmanaged into the target (customizations are held the same way as in the source).
         With -Filter (v1.5.2), what the settings leave out is first removed from the exported copy (Edit-MigTransportZip);
         the transport solutions in the source are never emptied or edited.
      3. With -RewriteFlowConnections, flows in the exported zip that use embedded (personal) connections are bound
         to the connection references packaged in the same solution, in transit. Source flows aren't edited.
      4. With -SettingsFile, connection references and environment variables are set during import
         (generate a template with: pac solution create-settings --solution-zip <zip> --settings-file <json>).
      Flows are imported turned off unless -ActivateFlows is given. Re-running deploys new versions (true-up).
      Uses the active PAC CLI auth profile, which must be able to reach both environments.

    .EXAMPLE
      .\Deploy-MigrationSolutions.ps1 -SourceUrl https://contoso.crm.dynamics.com -TargetUrl https://contoso-full.crm.dynamics.com `
          -Solutions MigrationCore,MigrationApps -VendorZip .\vendor\ContosoPartner_managed.zip
      .\Deploy-MigrationSolutions.ps1 ... -Solutions MigrationAutomation -RewriteFlowConnections -SettingsFile .\cfg\target.settings.json
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [Parameter(Mandatory)][string[]]$Solutions,
        [string[]]$VendorZip = @(),
        [string]$OutFolder = '.\out',
        [string]$SettingsFile,
        [switch]$RewriteFlowConnections,
        [switch]$ActivateFlows,
        [switch]$SkipExport,
        $Filter,
        [string]$StateFolder = '.\migration-state',
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    # pwsh -File passes comma lists as one string; split them.
    if ($Solutions) { $Solutions = @($Solutions | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($VendorZip) { $VendorZip = @($VendorZip | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    if ($SourceUrl -eq $TargetUrl) { throw 'SourceUrl and TargetUrl are the same org.' }
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "deploy-$runId.log")
    New-Item -ItemType Directory -Force -Path $OutFolder | Out-Null

    function Invoke-Pac([string[]]$PacArgs) {
        # Another import, a package install, or F&O virtual-table generation holds the customization lock; wait and retry.
        for ($attempt = 1; $attempt -le 8; $attempt++) {
            $out = & pac @PacArgs 2>&1 | Out-String
            if ($LASTEXITCODE -eq 0 -and $out -notmatch '(?m)^Error:') { return $out }
            $busy = $out -match 'Cannot start another|try again later|0x80071151|CustomizationLock|currently (being )?(imported|installed|in progress)|another (solution )?(import|operation)|0x8004F00B'
            if (-not $busy -or $attempt -eq 8) { throw "pac $($PacArgs -join ' ') failed:`n$out" }
            Write-MigLog "Target is busy with another customization operation; retrying in 2 minutes (attempt $attempt of 8)." 'Warning'
            Start-Sleep -Seconds 120
        }
    }
    function Get-TargetSolutionVersion([string]$name) {
        $s = (Invoke-Dv -OrgUrl $TargetUrl -Path "solutions?`$select=version&`$filter=uniquename eq '$name'").value
        if ($s) { return [version]$s[0].version }; return $null
    }

    # 1. managed prerequisites
    foreach ($vz in $VendorZip) {
        $info = Get-SolutionZipInfo $vz
        $have = Get-TargetSolutionVersion $info.Name
        if ($have -and $have -ge $info.Version) { Write-MigLog "Prerequisite $($info.Name) $have already in target"; continue }
        Write-MigLog "Importing prerequisite $($info.Name) $($info.Version) (managed=$($info.Managed))"
        Invoke-Pac @('solution', 'import', '--environment', $TargetUrl, '--path', (Resolve-Path $vz), '--async', '--max-async-wait-time', '60') | Out-Null
        Write-MigLog "Imported $($info.Name)" 'Success'
    }

    # 2-4. migration solutions
    foreach ($s in $Solutions) {
        $zip = Join-Path (Resolve-Path $OutFolder) "$s.zip"
        if (-not $SkipExport) {
            $found = @((Invoke-Dv -OrgUrl $SourceUrl -Path "solutions?`$select=solutionid,version&`$filter=uniquename eq '$s'").value)
            if (-not $found.Count) { throw "Solution '$s' wasn't found in the source. Run -Phase Package first, or check the solution names in the settings file." }
            $sol = $found[0]
            $v = [version]$sol.version
            $nv = '{0}.{1}.{2}.{3}' -f $v.Major, $v.Minor, [Math]::Max($v.Build, 0), ([Math]::Max($v.Revision, 0) + 1)
            Invoke-Dv -OrgUrl $SourceUrl -Method PATCH -Path "solutions($($sol.solutionid))" -Body @{ version = $nv } | Out-Null
            $sw = [Diagnostics.Stopwatch]::StartNew()
            Invoke-Pac @('solution', 'export', '--environment', $SourceUrl, '--name', $s, '--path', $zip, '--overwrite', '--async', '--max-async-wait-time', '60') | Out-Null
            Write-MigLog ("Exported {0} {1} ({2:n1} MB) in {3}s" -f $s, $nv, ((Get-Item $zip).Length / 1MB), [int]$sw.Elapsed.TotalSeconds) 'Success'
        }
        if ($Filter) {
            # what the settings leave out, removed from the exported copy only (the source isn't changed)
            $t = Edit-MigTransportZip -Zip $zip -Filter $Filter -StateFolder $StateFolder
            if ($t.Removed -or $t.Trimmed -or $t.MissingDependenciesRemoved) {
                Write-MigLog ("Left out of {0} in the exported copy (the source is unchanged): {1} component(s) removed, {2} form(s) or view(s) trimmed, {3} missing dependenc(ies) resolved. Details: {4}" -f `
                        $s, $t.Removed, $t.Trimmed, $t.MissingDependenciesRemoved, $t.Report) 'Success'
            }
            foreach ($k in @($t.Rows | Where-Object Action -eq 'kept')) { Write-MigLog "Kept $($k.Kind) $($k.Name) in $($s): $($k.Why)" 'Warning' }
        }
        if ($RewriteFlowConnections) {
            $z = [IO.Compression.ZipFile]::Open($zip, 'Update')
            try {
                $r = [IO.StreamReader]::new($z.GetEntry('customizations.xml').Open()); [xml]$cx = $r.ReadToEnd(); $r.Close()
                $byApi = @{}
                foreach ($c in @($cx.SelectNodes('//connectionreferences/connectionreference'))) {
                    $api = ($c.connectorid -split '/')[-1]
                    if (-not $byApi.ContainsKey($api)) { $byApi[$api] = $c.connectionreferencelogicalname }
                }
                $rewritten = 0; $unbound = [System.Collections.Generic.HashSet[string]]::new()
                foreach ($e in @($z.Entries | Where-Object { $_.FullName -like 'Workflows/*.json' })) {
                    $rd = [IO.StreamReader]::new($e.Open()); $json = $rd.ReadToEnd(); $rd.Close()
                    $doc = $json | ConvertFrom-Json -AsHashtable -Depth 100
                    if (-not ($doc.ContainsKey('properties') -and $doc['properties'].ContainsKey('connectionReferences'))) { continue }
                    $refs = $doc['properties']['connectionReferences']
                    if (-not $refs) { continue }
                    $changed = $false
                    foreach ($k in @($refs.Keys)) {
                        $ref = $refs[$k]
                        if ($ref.ContainsKey('connection') -and $ref['connection'] -is [hashtable] -and $ref['connection'].ContainsKey('connectionReferenceLogicalName')) { continue }
                        $api = $ref['api']['name']
                        if (-not $byApi.ContainsKey($api)) { [void]$unbound.Add($api); continue }
                        $refs[$k] = @{ runtimeSource = 'embedded'; connection = @{ connectionReferenceLogicalName = $byApi[$api] }; api = @{ name = $api } }
                        $changed = $true
                    }
                    if ($changed) {
                        $name = $e.FullName; $e.Delete()
                        $ne = $z.CreateEntry($name)
                        $wr = [IO.StreamWriter]::new($ne.Open()); $wr.Write(($doc | ConvertTo-Json -Depth 100 -Compress)); $wr.Close()
                        $rewritten++
                    }
                }
                Write-MigLog "Bound $rewritten flow(s) in $s to connection references in transit$(if ($unbound.Count) { "; no reference for: $($unbound -join ', ')" })" $(if ($unbound.Count) { 'Warning' } else { 'Success' })
            }
            finally { $z.Dispose() }
        }
        # The export lists what it needs that it doesn't contain; make sure the target has it before importing.
        $zipProblems = @(Test-MigZipDependencies -Zip $zip -TargetUrl $TargetUrl -Filter $Filter)
        if ($zipProblems.Count) {
            foreach ($zp in $zipProblems) { Write-MigLog "$s $zp" 'Error' }
            throw "$s wasn't imported because the target is missing what it needs ($($zipProblems.Count) problem(s), each in the log above): $($zipProblems[0])"
        }
        $importArgs = @('solution', 'import', '--environment', $TargetUrl, '--path', $zip, '--async', '--max-async-wait-time', '90', '--publish-changes')
        if ($SettingsFile) { $importArgs += @('--settings-file', (Resolve-Path $SettingsFile)) }
        if ($ActivateFlows) { $importArgs += '--activate-plugins' }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Invoke-Pac $importArgs | Out-Null
        Write-MigLog ("Imported {0} into target {1} in {2}s" -f $s, (Get-TargetSolutionVersion $s), [int]$sw.Elapsed.TotalSeconds) 'Success'
    }
    Write-MigLog 'Deployment complete.' 'Success'
}

# =====================================================================================================================
#  Step: Copy-Security
# =====================================================================================================================
function Copy-Security {
    <#
    .SYNOPSIS
      Replicates users, security-role assignments, teams, and team membership from the source org to the target org.

    .DESCRIPTION
      - Users are matched by Microsoft Entra object ID. Users missing from the target are added through the
        Power Platform admin API (the same thing PPAC "Add user" does). Users who can't be added (for example,
        unlicensed or removed from Entra) are reported; Sync-DataverseData.ps1 maps their records to -SubstituteOwner.
      - Role assignments are replayed by role name in the root business unit (custom roles arrive with the
        migration solution, so import solutions first).
      - Owner teams are created by name; Entra group teams are created against the same group object ID.
        Team roles and memberships are replayed.
      - Idempotent: re-running only adds what's missing. Nothing is removed from the target.
      - With -IncludeFlowOwners (run after the Automation solution is imported), each cloud flow is reassigned
        from the importing account to the user who owns it in the source.
      - Writes security-map.csv (source ID -> target ID) and security-gaps.csv to -StateFolder.

    .EXAMPLE
      .\Copy-Security.ps1 -SourceUrl https://contoso.crm.dynamics.com -TargetUrl https://contoso-full.crm.dynamics.com -TargetEnvironmentId <guid>
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [Parameter(Mandatory)][string]$TargetEnvironmentId,
        [string]$StateFolder = '.\migration-state',
        [switch]$IncludeDisabledUsers,
        [switch]$IncludeFlowOwners,
        [string[]]$SkipRoles = @(),
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    # pwsh -File passes comma lists as one string; split them.
    if ($SkipRoles) { $SkipRoles = @($SkipRoles | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    if ($SourceUrl -eq $TargetUrl) { throw 'SourceUrl and TargetUrl are the same org.' }
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "security-$runId.log")
    $map = [System.Collections.Generic.List[object]]::new(); $gaps = [System.Collections.Generic.List[object]]::new()

    function Get-Users($url) {
        Get-DvAll -OrgUrl $url -Path 'systemusers?$select=systemuserid,azureactivedirectoryobjectid,domainname,fullname,isdisabled,accessmode,applicationid,_businessunitid_value'
    }
    $su = Get-Users $SourceUrl
    $scope = @($su | Where-Object { $_.azureactivedirectoryobjectid -and $_.accessmode -eq 0 -and -not $_.applicationid -and ($IncludeDisabledUsers -or -not $_.isdisabled) })
    Write-MigLog "Source: $($scope.Count) interactive users in scope"

    # ---- users
    $tu = Get-Users $TargetUrl
    $tByAad = @{}; foreach ($u in $tu) { if ($u.azureactivedirectoryobjectid) { $tByAad[$u.azureactivedirectoryobjectid] = $u } }
    $bapToken = Get-DvToken -Resource 'https://service.powerapps.com'
    $added = 0
    foreach ($u in $scope) {
        $t = $tByAad[$u.azureactivedirectoryobjectid]
        if ($t -and -not $t.isdisabled) { continue }
        $r = Invoke-WebRequest -Method Post -SkipHttpErrorCheck -Headers @{ Authorization = "Bearer $bapToken" } -ContentType 'application/json' `
            -Uri "https://api.bap.microsoft.com/providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/$TargetEnvironmentId/addUser?api-version=2020-10-01" `
            -Body (@{ ObjectId = $u.azureactivedirectoryobjectid } | ConvertTo-Json)
        if ([int]$r.StatusCode -lt 300) { $added++ }
        else {
            $gaps.Add([pscustomobject]@{ Kind = 'User'; Source = $u.domainname; Detail = "Could not add to target ($([int]$r.StatusCode)): $("$($r.Content)".Substring(0, [Math]::Min(300, "$($r.Content)".Length)))" })
        }
    }
    if ($added) { Write-MigLog "Added $added users to the target; waiting for them to sync"; Start-Sleep -Seconds 20 }
    $tu = Get-Users $TargetUrl
    $tByAad = @{}; foreach ($u in $tu) { if ($u.azureactivedirectoryobjectid) { $tByAad[$u.azureactivedirectoryobjectid] = $u } }
    $userMap = @{}
    foreach ($u in $scope) {
        $t = $tByAad[$u.azureactivedirectoryobjectid]
        if ($t) { $userMap[$u.systemuserid] = $t.systemuserid; $map.Add([pscustomobject]@{ Kind = 'User'; Name = $u.domainname; SourceId = $u.systemuserid; TargetId = $t.systemuserid }) }
        elseif (-not ($gaps | Where-Object Source -eq $u.domainname)) { $gaps.Add([pscustomobject]@{ Kind = 'User'; Source = $u.domainname; Detail = 'Not present in target' }) }
    }
    Write-MigLog "Users mapped: $($userMap.Count)/$($scope.Count)" 'Success'

    # ---- roles (root BU)
    $sRoot = (Invoke-Dv -OrgUrl $SourceUrl -Path 'businessunits?$select=businessunitid&$filter=_parentbusinessunitid_value eq null').value[0].businessunitid
    $tRoot = (Invoke-Dv -OrgUrl $TargetUrl -Path 'businessunits?$select=businessunitid&$filter=_parentbusinessunitid_value eq null').value[0].businessunitid
    $sRoles = @{}; foreach ($r in (Get-DvAll -OrgUrl $SourceUrl -Path "roles?`$select=roleid,name,_businessunitid_value")) { $sRoles[$r.roleid] = $r }
    $tRoles = @{}; foreach ($r in (Get-DvAll -OrgUrl $TargetUrl -Path "roles?`$select=roleid,name&`$filter=_businessunitid_value eq $tRoot")) { $tRoles[$r.name] = $r.roleid }
    $assign = 0
    foreach ($u in $scope) {
        if (-not $userMap.ContainsKey($u.systemuserid)) { continue }
        $tid = $userMap[$u.systemuserid]
        $want = @(Get-DvAll -OrgUrl $SourceUrl -Path "systemusers($($u.systemuserid))/systemuserroles_association?`$select=name" | ForEach-Object name | Sort-Object -Unique)
        $have = @(Get-DvAll -OrgUrl $TargetUrl -Path "systemusers($tid)/systemuserroles_association?`$select=name" | ForEach-Object name)
        foreach ($rn in $want) {
            if ($rn -in $have -or $rn -in $SkipRoles) { continue }
            if (-not $tRoles.ContainsKey($rn)) { $gaps.Add([pscustomobject]@{ Kind = 'Role'; Source = "$($u.domainname): $rn"; Detail = 'Role does not exist in target (install its solution, then re-run)' }); continue }
            Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path "systemusers($tid)/systemuserroles_association/`$ref" -Body @{ '@odata.id' = "$TargetUrl/api/data/v9.2/roles($($tRoles[$rn]))" } | Out-Null
            $assign++
        }
    }
    Write-MigLog "Role assignments added: $assign" 'Success'

    # ---- teams
    $st = Get-DvAll -OrgUrl $SourceUrl -Path 'teams?$select=teamid,name,teamtype,azureactivedirectoryobjectid,membershiptype,isdefault,_businessunitid_value,_administratorid_value'
    $tt = Get-DvAll -OrgUrl $TargetUrl -Path 'teams?$select=teamid,name,teamtype,azureactivedirectoryobjectid,isdefault,_businessunitid_value'
    $me = (Invoke-Dv -OrgUrl $TargetUrl -Path 'WhoAmI').UserId
    foreach ($t in $st) {
        if ($t.teamtype -notin 0, 2, 3) { continue }   # owner, Entra security group, Entra Office group
        if ($t.isdefault -and $t._businessunitid_value -eq $sRoot) {
            $target = $tt | Where-Object { $_.isdefault -and $_._businessunitid_value -eq $tRoot } | Select-Object -First 1
        }
        elseif ($t.isdefault) { continue }
        else {
            $target = if ($t.azureactivedirectoryobjectid) { $tt | Where-Object azureactivedirectoryobjectid -eq $t.azureactivedirectoryobjectid | Select-Object -First 1 } else { $tt | Where-Object { $_.name -eq $t.name -and $_.teamtype -eq $t.teamtype } | Select-Object -First 1 }
            if (-not $target) {
                if ($t.name -match '^[0-9a-f]{32}_\d+$') { continue }  # system-generated access teams
                $admin = if ($userMap.ContainsKey("$($t._administratorid_value)")) { $userMap["$($t._administratorid_value)"] } else { $me }
                $body = @{ name = $t.name; teamtype = $t.teamtype; 'businessunitid@odata.bind' = "/businessunits($tRoot)"; 'administratorid@odata.bind' = "/systemusers($admin)" }
                if ($t.azureactivedirectoryobjectid) { $body.azureactivedirectoryobjectid = $t.azureactivedirectoryobjectid; $body.membershiptype = $t.membershiptype }
                try {
                    Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path 'teams' -Body $body | Out-Null
                    $target = (Invoke-Dv -OrgUrl $TargetUrl -Path "teams?`$select=teamid,name&`$filter=name eq '$($t.name.Replace("'", "''"))'").value | Select-Object -First 1
                    Write-MigLog "Team created: $($t.name)"
                }
                catch { $gaps.Add([pscustomobject]@{ Kind = 'Team'; Source = $t.name; Detail = $_.Exception.Message.Substring(0, [Math]::Min(300, $_.Exception.Message.Length)) }); continue }
            }
        }
        $map.Add([pscustomobject]@{ Kind = 'Team'; Name = $t.name; SourceId = $t.teamid; TargetId = $target.teamid })
        if ($t.isdefault) { continue }
        # team roles
        $haveRoles = @(Get-DvAll -OrgUrl $TargetUrl -Path "teams($($target.teamid))/teamroles_association?`$select=name" | ForEach-Object name)
        foreach ($rn in @(Get-DvAll -OrgUrl $SourceUrl -Path "teams($($t.teamid))/teamroles_association?`$select=name" | ForEach-Object name)) {
            if ($rn -in $haveRoles -or -not $tRoles.ContainsKey($rn)) { continue }
            Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path "teams($($target.teamid))/teamroles_association/`$ref" -Body @{ '@odata.id' = "$TargetUrl/api/data/v9.2/roles($($tRoles[$rn]))" } | Out-Null
        }
        # owner-team membership (Entra group teams get their members from Entra)
        if ($t.teamtype -eq 0) {
            $haveM = @(Get-DvAll -OrgUrl $TargetUrl -Path "teams($($target.teamid))/teammembership_association?`$select=systemuserid" | ForEach-Object systemuserid)
            foreach ($m in (Get-DvAll -OrgUrl $SourceUrl -Path "teams($($t.teamid))/teammembership_association?`$select=systemuserid")) {
                if (-not $userMap.ContainsKey($m.systemuserid)) { continue }
                $tm = $userMap[$m.systemuserid]
                if ($tm -in $haveM) { continue }
                Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path "teams($($target.teamid))/teammembership_association/`$ref" -Body @{ '@odata.id' = "$TargetUrl/api/data/v9.2/systemusers($tm)" } | Out-Null
            }
        }
    }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    if ($IncludeFlowOwners) {
        # Solution import makes the importing account the owner of every flow; put each flow back with its source owner.
        $sf = Get-DvAll -OrgUrl $SourceUrl -Path 'workflows?$select=workflowid,name,_ownerid_value&$filter=category eq 5 and ismanaged eq false'
        $tf = @{}; foreach ($f in (Get-DvAll -OrgUrl $TargetUrl -Path 'workflows?$select=workflowid,_ownerid_value&$filter=category eq 5')) { $tf[$f.workflowid] = $f._ownerid_value }
        $moved = 0; $flowGaps = 0
        foreach ($f in $sf) {
            if (-not $tf.ContainsKey($f.workflowid)) { continue }
            $owner = $userMap["$($f._ownerid_value)"]
            if (-not $owner) { $flowGaps++; $gaps.Add([pscustomobject]@{ Kind = 'Flow owner'; Source = $f.name; Detail = 'Source owner not mapped; left with importing account' }); continue }
            if ($tf[$f.workflowid] -eq $owner) { continue }
            try { Invoke-Dv -OrgUrl $TargetUrl -Method PATCH -Path "workflows($($f.workflowid))" -Body @{ 'ownerid@odata.bind' = "/systemusers($owner)" } | Out-Null; $moved++ }
            catch { $gaps.Add([pscustomobject]@{ Kind = 'Flow owner'; Source = $f.name; Detail = $_.Exception.Message.Substring(0, [Math]::Min(250, $_.Exception.Message.Length)) }) }
        }
        Write-MigLog "Flow owners replayed: $moved reassigned, $flowGaps unmapped" 'Success'
    }
    $map | Export-Csv (Join-Path $StateFolder 'security-map.csv') -NoTypeInformation -Encoding utf8
    $gaps | Export-Csv (Join-Path $StateFolder 'security-gaps.csv') -NoTypeInformation -Encoding utf8
    $script:MigLastSecurity = [pscustomobject]@{ Gaps = $gaps.Count; FlowGaps = @($gaps | Where-Object Kind -eq 'Flow owner').Count }
    Write-MigLog "Security replication done: $(@($map | Where-Object Kind -eq 'User').Count) users, $(@($map | Where-Object Kind -eq 'Team').Count) teams mapped; $($gaps.Count) gaps (see security-gaps.csv)" $(if ($gaps.Count) { 'Warning' } else { 'Success' })
}

# =====================================================================================================================
#  Step: Sync-DataverseData
# =====================================================================================================================
function Sync-DataverseData {
    <#
    .SYNOPSIS
      Copies business data from a source Dataverse org to a target org, preserving record IDs,
      then keeps the target trued up with change-tracking deltas.

    .DESCRIPTION
      - Initial load and every true-up use one code path. With no saved delta link, Dataverse
        returns every row plus a delta link; later runs read only created, updated, and deleted rows.
      - Rows keep their source primary key, so lookups, notes, shares, and any app or flow that
        stores a record ID keep resolving in the target.
      - New rows are created with CreateMultiple (with overriddencreatedon so the original
        creation date is kept); existing rows are updated with UpdateMultiple.
      - Tables are written in dependency waves computed from target metadata. Lookups that close a
        cycle (or point to the same or a later wave) are written in a second pass.
      - Owners, user lookups, teams, business units, and currencies are mapped by Microsoft Entra
        object ID, name, or ISO code. Unmappable owners go to -SubstituteOwner (logged).
      - statecode/statuscode are applied in a second pass. Deletes are applied children-first.
      - Writes carry headers that bypass custom plug-ins and flow triggers in the target.
      - The delta link for a table is saved only after all of its writes (rows, second-pass lookups,
        state, deletes) succeed, so a failed or interrupted run simply repeats from the last good point.
        Every write is keyed by the source record ID, so repeating a run never creates duplicates.

      Safety:
      - The source is only read. The one exception is -EnableChangeTracking (off by default): without it,
        the script stops before writing anything if a source table doesn't have change tracking on.
      - -DryRun reads both orgs and reports what would be created, updated, and deleted, without writing.
      - Deletes come only from the source's change tracking. When the script has to compare full tables
        (first run, lost state, expired delta link, -FullResync), rows that exist only in the target are
        reported in target-only-rows-<run>.csv and kept, unless -DeleteTargetOnlyRows is given.
      - If deletes for a table exceed -MaxDeletePercent of its target rows (default 10%), they're held,
        listed in held-deletes-<run>.csv, and the delta link isn't advanced. Re-run with a higher value to apply.
      - Updates are source-wins: keep the target closed to users until cutover.

    .EXAMPLE
      .\Sync-DataverseData.ps1 -SourceUrl ... -TargetUrl ... -TablePrefix cr123_,contoso_ -IncludeNotes -IncludeShares -DryRun
      Shows the planned creates, updates, and deletes without changing either org.

    .EXAMPLE
      .\Sync-DataverseData.ps1 -SourceUrl https://contoso.crm.dynamics.com -TargetUrl https://contoso-full.crm.dynamics.com `
          -TablePrefix cr123_,contoso_ -IncludeNotes -IncludeShares
      Run it again any time to apply only the changes since the previous run.

    .EXAMPLE
      .\Sync-DataverseData.ps1 ... -SetAutoNumberSeeds
      Cutover step: after the final delta, moves every autonumber seed in the target past the highest migrated value.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [string[]]$Tables,
        [string[]]$TablePrefix,
        [string]$StateFolder = '.\migration-state',
        [string]$SubstituteOwner,
        [switch]$IncludeNotes,
        [switch]$IncludeShares,
        [switch]$FullResync,
        [switch]$SetAutoNumberSeeds,
        [switch]$SkipData,
        [switch]$DryRun,
        [switch]$DeleteTargetOnlyRows,
        [ValidateRange(0, 100)][int]$MaxDeletePercent = 10,
        [switch]$EnableChangeTracking,
        [string[]]$LeftOutColumns = @(),
        [int]$BatchSize = 500,
        [int]$ThrottleLimit = 6,
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )

    # pwsh -File passes comma lists as one string; split them.
    if ($Tables) { $Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($TablePrefix) { $TablePrefix = @($TablePrefix | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    if ($SourceUrl -eq $TargetUrl) { throw 'SourceUrl and TargetUrl are the same org.' }
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "sync-$runId.log")
    $statePath = Join-Path $StateFolder 'sync-state.json'
    $state = Get-StateFile -Path $statePath
    foreach ($k in 'Tables', 'Notes', 'Shares') { if (-not $state.ContainsKey($k)) { $state[$k] = @{} } }
    $writeHeaders = @{ 'MSCRM.BypassBusinessLogicExecution' = 'CustomSync,CustomAsync'; 'MSCRM.SuppressCallbackRegistrationExpanderJob' = 'true' }
    $summary = [System.Collections.Generic.List[object]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()
    $runStart = Get-Date

    $SkipColumns = @('ownerid', 'owninguser', 'owningteam', 'owningbusinessunit', 'createdby', 'createdon', 'modifiedby', 'modifiedon',
        'createdonbehalfby', 'modifiedonbehalfby', 'versionnumber', 'overriddencreatedon', 'statecode', 'statuscode', 'exchangerate',
        'timezoneruleversionnumber', 'importsequencenumber', 'processid', 'stageid', 'traversedpath')

    # ---------------------------------------------------------------- scope
    Write-MigLog "Run $runId  source=$SourceUrl  target=$TargetUrl"
    if (-not $Tables) {
        if (-not $TablePrefix) { throw 'Specify -Tables or -TablePrefix.' }
        $all = Get-DvAll -OrgUrl $SourceUrl -Path 'EntityDefinitions?$select=LogicalName,IsCustomEntity,IsIntersect,IsPrivate,DataProviderId,TableType&$filter=IsCustomEntity eq true'
        $Tables = @($all | Where-Object {
                $n = $_.LogicalName; ($TablePrefix | Where-Object { $n.StartsWith($_) }) -and -not $_.IsIntersect -and $_.TableType -eq 'Standard'
            } | ForEach-Object LogicalName | Sort-Object)
    }
    Write-MigLog "In scope: $($Tables.Count) tables"

    if ($DryRun) { Write-MigLog 'DRY RUN: nothing will be written to the target, and the state file will not change.' 'Warning' }
    $src = @{}; $tgt = @{}
    foreach ($t in $Tables) {
        $src[$t] = Get-DvTableMetadata -OrgUrl $SourceUrl -LogicalName $t
        $tgt[$t] = Get-DvTableMetadata -OrgUrl $TargetUrl -LogicalName $t
    }
    $noCt = @($Tables | Where-Object { -not $src[$_].ChangeTracking })
    if ($noCt.Count) {
        if (-not $EnableChangeTracking -or $DryRun) {
            throw "Change tracking is off on source table(s): $($noCt -join ', '). Turn on 'Track changes' in the table properties, or re-run with -EnableChangeTracking (this changes source metadata). Nothing was written."
        }
        foreach ($t in $noCt) {
            Write-MigLog "Turning on change tracking for source table $t (-EnableChangeTracking)." 'Warning'
            Invoke-Dv -OrgUrl $SourceUrl -Method PUT -Path "EntityDefinitions(LogicalName='$t')" -Headers @{ 'MSCRM.MergeLabels' = 'true' } -Body (
                (Invoke-Dv -OrgUrl $SourceUrl -Path "EntityDefinitions(LogicalName='$t')") | Select-Object * -ExcludeProperty '@odata.context' | ForEach-Object { $_.ChangeTrackingEnabled = $true; $_ })
        }
    }
    $targetSets = Get-DvEntitySetMap -OrgUrl $TargetUrl

    # ---------------------------------------------------------------- identity maps
    Write-MigLog 'Building user, team, business unit, and currency maps'
    $su = Get-DvAll -OrgUrl $SourceUrl -Path 'systemusers?$select=systemuserid,azureactivedirectoryobjectid,domainname,fullname,isdisabled'
    $tu = Get-DvAll -OrgUrl $TargetUrl -Path 'systemusers?$select=systemuserid,azureactivedirectoryobjectid,domainname,fullname,isdisabled'
    $tByAad = @{}; $tByName = @{}
    foreach ($u in $tu) { if ($u.azureactivedirectoryobjectid) { $tByAad[$u.azureactivedirectoryobjectid] = $u.systemuserid }; $tByName["$($u.fullname)"] = $u.systemuserid }
    $userMap = @{}
    foreach ($u in $su) {
        if ($u.azureactivedirectoryobjectid -and $tByAad.ContainsKey($u.azureactivedirectoryobjectid)) { $userMap[$u.systemuserid] = $tByAad[$u.azureactivedirectoryobjectid] }
        elseif ($u.fullname -in 'SYSTEM', 'INTEGRATION' -and $tByName.ContainsKey($u.fullname)) { $userMap[$u.systemuserid] = $tByName[$u.fullname] }
    }
    $me = (Invoke-Dv -OrgUrl $TargetUrl -Path 'WhoAmI').UserId
    $substitute = $me
    if ($SubstituteOwner) {
        $m = $tu | Where-Object { $_.domainname -eq $SubstituteOwner -or $_.systemuserid -eq $SubstituteOwner } | Select-Object -First 1
        if (-not $m) { throw "Substitute owner $SubstituteOwner is not a user in the target." }
        $substitute = $m.systemuserid
    }
    $st = Get-DvAll -OrgUrl $SourceUrl -Path 'teams?$select=teamid,name,azureactivedirectoryobjectid,isdefault,teamtype,_businessunitid_value'
    $tt = Get-DvAll -OrgUrl $TargetUrl -Path 'teams?$select=teamid,name,azureactivedirectoryobjectid,isdefault,teamtype,_businessunitid_value'
    $sbu = Get-DvAll -OrgUrl $SourceUrl -Path 'businessunits?$select=businessunitid,name,_parentbusinessunitid_value'
    $tbu = Get-DvAll -OrgUrl $TargetUrl -Path 'businessunits?$select=businessunitid,name,_parentbusinessunitid_value'
    $buMap = @{}
    $tRoot = ($tbu | Where-Object { -not $_._parentbusinessunitid_value }).businessunitid
    foreach ($b in $sbu) {
        if (-not $b._parentbusinessunitid_value) { $buMap[$b.businessunitid] = $tRoot; continue }
        $m = $tbu | Where-Object name -eq $b.name | Select-Object -First 1
        if ($m) { $buMap[$b.businessunitid] = $m.businessunitid }
    }
    $teamMap = @{}
    foreach ($t in $st) {
        $m = $null
        if ($t.isdefault) { $m = $tt | Where-Object { $_.isdefault -and $_._businessunitid_value -eq $buMap[$t._businessunitid_value] } | Select-Object -First 1 }
        elseif ($t.azureactivedirectoryobjectid) { $m = $tt | Where-Object azureactivedirectoryobjectid -eq $t.azureactivedirectoryobjectid | Select-Object -First 1 }
        if (-not $m) { $m = $tt | Where-Object { $_.name -eq $t.name -and $_.teamtype -eq $t.teamtype } | Select-Object -First 1 }
        if ($m) { $teamMap[$t.teamid] = $m.teamid }
    }
    $scur = Get-DvAll -OrgUrl $SourceUrl -Path 'transactioncurrencies?$select=transactioncurrencyid,isocurrencycode'
    $tcur = Get-DvAll -OrgUrl $TargetUrl -Path 'transactioncurrencies?$select=transactioncurrencyid,isocurrencycode'
    $curMap = @{}
    foreach ($c in $scur) { $m = $tcur | Where-Object isocurrencycode -eq $c.isocurrencycode | Select-Object -First 1; if ($m) { $curMap[$c.transactioncurrencyid] = $m.transactioncurrencyid } }
    Write-MigLog ("Mapped {0}/{1} users, {2}/{3} teams, {4}/{5} business units, {6}/{7} currencies; substitute owner {8}" -f `
            $userMap.Count, $su.Count, $teamMap.Count, $st.Count, $buMap.Count, $sbu.Count, $curMap.Count, $scur.Count, $substitute)
    $substitutions = [System.Collections.Generic.List[object]]::new()

    function Get-Prop($obj, [string]$name) { $pp = $obj.PSObject.Properties[$name]; if ($pp) { return $pp.Value }; return $null }

    function Resolve-Reference([string]$entity, [string]$id) {
        switch ($entity) {
            'systemuser' { if ($userMap.ContainsKey($id)) { return @('systemuser', $userMap[$id]) }; return @('systemuser', $null) }
            'team' { if ($teamMap.ContainsKey($id)) { return @('team', $teamMap[$id]) }; return @('team', $null) }
            'businessunit' { if ($buMap.ContainsKey($id)) { return @('businessunit', $buMap[$id]) }; return @('businessunit', $tRoot) }
            'transactioncurrency' { if ($curMap.ContainsKey($id)) { return @('transactioncurrency', $curMap[$id]) }; return @('transactioncurrency', $null) }
            default { return @($entity, $id) }
        }
    }

    # ---------------------------------------------------------------- columns and waves
    $plan = @{}
    $schemaGaps = [System.Collections.Generic.List[object]]::new()
    # lookups left out because they point at tables that aren't migrated (v1.5.2): not copied, and not reported as gaps
    $leftOutSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($LeftOutColumns)) { if ($c) { [void]$leftOutSet.Add("$c".Trim()) } }
    $leftOutSeen = [System.Collections.Generic.List[string]]::new()
    foreach ($t in $Tables) {
        $sa = @{}; foreach ($a in $src[$t].Attributes) { $sa[$a.LogicalName] = $a }
        $ta = @{}; foreach ($a in $tgt[$t].Attributes) { $ta[$a.LogicalName] = $a }
        # Source columns the target doesn't have (added after the last deploy) can't be copied: report them, don't skip silently.
        foreach ($a in $src[$t].Attributes) {
            $n = $a.LogicalName
            if ($leftOutSet.Contains("$t.$n")) { $leftOutSeen.Add("$t.$n"); continue }
            if ($ta.ContainsKey($n) -or $n -in $SkipColumns -or $a.IsPrimaryId -or $a.AttributeOf -or $n.EndsWith('_base') -or -not ($a.IsValidForCreate -or $a.IsValidForUpdate)) { continue }
            if ($a.SourceType -in 1, 2 -or $a.AttributeType -in 'Virtual', 'EntityName', 'CalendarRules', 'PartyList', 'ManagedProperty', 'Owner') { continue }
            $schemaGaps.Add([pscustomobject]@{ Table = $t; Column = $n; Type = "$($a.AttributeType)" })
        }
        $cols = [System.Collections.Generic.List[object]]::new()
        foreach ($a in $tgt[$t].Attributes) {
            $n = $a.LogicalName
            if (-not $sa.ContainsKey($n) -or $n -in $SkipColumns -or $a.IsPrimaryId -or $a.AttributeOf -or $n.EndsWith('_base') -or $leftOutSet.Contains("$t.$n")) { continue }
            if (-not ($a.IsValidForCreate -or $a.IsValidForUpdate)) { continue }
            if ($a.SourceType -in 1, 2) { continue }
            if ($a.AttributeType -in 'Virtual', 'EntityName', 'CalendarRules', 'PartyList', 'ManagedProperty', 'Owner') { continue }
            $isLookup = $a.AttributeType -in 'Lookup', 'Customer'
            if ($isLookup -and -not $tgt[$t].Nav.ContainsKey($n)) { continue }
            $cols.Add([pscustomobject]@{ Name = $n; IsLookup = $isLookup; Field = if ($isLookup) { "_$($n)_value" } else { $n }; Nav = if ($isLookup) { $tgt[$t].Nav[$n] } else { $null } })
        }
        $plan[$t] = [pscustomobject]@{ Columns = $cols; Wave = 0; Deferred = @{} }
    }
    # dependency waves among in-scope tables
    $deps = @{}
    foreach ($t in $Tables) { $deps[$t] = @($plan[$t].Columns | Where-Object IsLookup | ForEach-Object { $_.Nav.Keys } | Where-Object { $_ -in $Tables -and $_ -ne $t } | Sort-Object -Unique) }
    $wave = @{}; $w = 1; $remaining = [System.Collections.Generic.List[string]]::new([string[]]$Tables)
    while ($remaining.Count) {
        $ready = @($remaining | Where-Object { $d = $deps[$_]; -not ($d | Where-Object { -not $wave.ContainsKey($_) }) })
        if (-not $ready) { $ready = @($remaining | Sort-Object { @($deps[$_] | Where-Object { -not $wave.ContainsKey($_) }).Count } | Select-Object -First 1) }
        foreach ($r in $ready) { $wave[$r] = $w; [void]$remaining.Remove($r) }
        $w++
    }
    foreach ($t in $Tables) {
        $plan[$t].Wave = $wave[$t]
        foreach ($c in ($plan[$t].Columns | Where-Object IsLookup)) {
            foreach ($target in $c.Nav.Keys) { if ($target -eq $t -or ($wave.ContainsKey($target) -and $wave[$target] -ge $wave[$t])) { $plan[$t].Deferred[$c.Name] = $true } }
        }
    }
    $ordered = @($Tables | Sort-Object { $wave[$_] }, { $_ })
    if ($leftOutSeen.Count) {
        Write-MigLog ("{0} lookup column(s) not copied on purpose: they point at tables that aren't migrated (left-out-references.csv): {1}" -f $leftOutSeen.Count, ($leftOutSeen -join ', '))
    }
    if ($schemaGaps.Count) {
        $schemaGaps | Export-Csv -Path (Join-Path $StateFolder "missing-columns-$runId.csv") -NoTypeInformation -Encoding utf8
        Write-MigLog ("{0} source column(s) don't exist in the target and can't be copied until they're deployed (run -Phase Prepare): {1}" -f `
                $schemaGaps.Count, (($schemaGaps | Select-Object -First 10 | ForEach-Object { "$($_.Table).$($_.Column)" }) -join ', ')) 'Warning'
    }
    Write-MigLog ("Waves: " + (($ordered | Group-Object { $wave[$_] } | ForEach-Object { "W$($_.Name)=$($_.Count)" }) -join ' ') +
        "; deferred lookups: " + (($Tables | ForEach-Object { $t = $_; $plan[$t].Deferred.Keys | ForEach-Object { "$t.$_" } }) -join ', '))

    function ConvertTo-TargetRow($t, $row, [bool]$isCreate, [bool]$deferredOnly) {
        $p = $plan[$t]; $m = $src[$t]
        $o = @{}
        foreach ($c in $p.Columns) {
            if ($c.IsLookup) {
                if ($p.Deferred.ContainsKey($c.Name) -ne $deferredOnly) { continue }
                $id = Get-Prop $row $c.Field
                if (-not $id) { if (-not $isCreate) { foreach ($nv in $c.Nav.Values) { $o[$nv] = $null } }; continue }
                $ent = Get-Prop $row "$($c.Field)@Microsoft.Dynamics.CRM.lookuplogicalname"
                if (-not $ent) { $ent = @($c.Nav.Keys)[0] }
                $r = Resolve-Reference $ent $id
                if (-not $r[1]) {
                    if ($r[0] -eq 'systemuser') { $r[1] = $substitute; $substitutions.Add([pscustomobject]@{ Table = $t; Id = $row.($m.PrimaryId); Column = $c.Name; SourceValue = $id }) } else { continue }
                }
                $nav = $c.Nav[$r[0]]; if (-not $nav) { continue }
                $set = $targetSets[$r[0]]
                $o["$nav@odata.bind"] = "/$set($($r[1]))"
            }
            elseif (-not $deferredOnly) {
                $prop = $row.PSObject.Properties[$c.Field]
                if ($null -eq $prop) { continue }
                if ($null -eq $prop.Value -and $isCreate) { continue }
                $o[$c.Name] = $prop.Value
            }
        }
        if ($deferredOnly) { if ($o.Count) { $o[$tgt[$t].PrimaryId] = $row.($m.PrimaryId) }; return $o }
        $o[$tgt[$t].PrimaryId] = $row.($m.PrimaryId)
        if ($tgt[$t].Ownership -eq 'UserOwned' -and $row.PSObject.Properties['_ownerid_value']) {
            $ot = $row.'_ownerid_value@Microsoft.Dynamics.CRM.lookuplogicalname'
            $r = Resolve-Reference $ot $row._ownerid_value
            if (-not $r[1]) { $r = @('systemuser', $substitute); $substitutions.Add([pscustomobject]@{ Table = $t; Id = $row.($m.PrimaryId); Column = 'ownerid'; SourceValue = $row._ownerid_value }) }
            $o['ownerid@odata.bind'] = "/$($targetSets[$r[0]])($($r[1]))"
        }
        if ($isCreate -and $row.PSObject.Properties['createdon'] -and $row.createdon) { $o['overriddencreatedon'] = $row.createdon }
        return $o
    }

    # ---------------------------------------------------------------- data
    $pendingDeletes = @{}; $tableFailed = @{}; $newLinks = @{}; $sumRow = @{}; $heldTables = @{}
    $targetOnly = [System.Collections.Generic.List[object]]::new(); $heldDeletes = [System.Collections.Generic.List[object]]::new()
    if (-not $SkipData) {
        foreach ($t in $ordered) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $m = $src[$t]; $p = $plan[$t]
            $ts = if ($state.Tables.ContainsKey($t)) { $state.Tables[$t] } else { @{} }
            $select = @($m.PrimaryId) + @($p.Columns | ForEach-Object Field) + @('statecode', 'statuscode', 'createdon')
            if ($tgt[$t].Ownership -eq 'UserOwned') { $select += '_ownerid_value' }
            $select = $select | Sort-Object -Unique
            $mode = 'initial'
            $res = $null
            if ($ts['DeltaLink'] -and -not $FullResync) {
                $mode = 'delta'
                try { $res = Get-DvAll -OrgUrl $SourceUrl -Path $ts['DeltaLink'] -TrackChanges -Annotations }
                catch {
                    Write-MigLog "$t delta link rejected ($($_.Exception.Message.Substring(0, [Math]::Min(160, $_.Exception.Message.Length)))); falling back to full compare." 'Warning'
                    $mode = 'full-compare'; $res = $null
                }
            }
            elseif ($ts['DeltaLink']) { $mode = 'full-compare' }
            if (-not $res) { $res = Get-DvAll -OrgUrl $SourceUrl -Path "$($m.EntitySetName)?`$select=$($select -join ',')" -TrackChanges -Annotations }
            $changed = [System.Collections.Generic.List[object]]::new(); $deleted = [System.Collections.Generic.List[string]]::new()
            foreach ($r in $res.Rows) {
                if ($r.PSObject.Properties['@odata.context'] -and "$($r.'@odata.context')" -like '*$deletedEntity*') { $deleted.Add($r.id) }
                elseif ($r.PSObject.Properties['reason'] -and $r.reason -eq 'deleted') { $deleted.Add($r.id) }
                else { $changed.Add($r) }
            }
            $targetIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($x in (Get-DvAll -OrgUrl $TargetUrl -Path "$($tgt[$t].EntitySetName)?`$select=$($tgt[$t].PrimaryId)")) { [void]$targetIds.Add($x.($tgt[$t].PrimaryId)) }
            $keptCount = 0
            if ($mode -ne 'delta') {
                # Full read: rows that exist only in the target aren't proof of a source delete, so they're kept unless asked.
                $srcIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); foreach ($r in $changed) { [void]$srcIds.Add($r.($m.PrimaryId)) }
                foreach ($id in $targetIds) {
                    if ($srcIds.Contains($id)) { continue }
                    if ($DeleteTargetOnlyRows) { $deleted.Add($id) } else { $targetOnly.Add([pscustomobject]@{ Table = $t; Id = $id; Mode = $mode }); $keptCount++ }
                }
                if ($keptCount) { Write-MigLog "$t has $keptCount row(s) only in the target; kept (see target-only-rows-$runId.csv, or re-run with -DeleteTargetOnlyRows)." 'Warning' }
            }
            $deleted = @($deleted | Where-Object { $targetIds.Contains($_) })
            if ($deleted.Count -gt 10 -and $targetIds.Count -gt 0 -and ($deleted.Count * 100.0 / $targetIds.Count) -gt $MaxDeletePercent) {
                Write-MigLog ("{0}: {1} deletes are {2:n1}% of its {3} target rows (over -MaxDeletePercent {4}); deletes held and the delta link isn't advanced." -f `
                        $t, $deleted.Count, ($deleted.Count * 100.0 / $targetIds.Count), $targetIds.Count, $MaxDeletePercent) 'Warning'
                foreach ($id in $deleted) { $heldDeletes.Add([pscustomobject]@{ Table = $t; Id = $id }) }
                $heldTables[$t] = $deleted.Count
                $deleted = @()
            }
            $creates = [System.Collections.Generic.List[object]]::new(); $updates = [System.Collections.Generic.List[object]]::new()
            $deferredRows = [System.Collections.Generic.List[object]]::new(); $stateRows = [System.Collections.Generic.List[object]]::new()
            foreach ($r in $changed) {
                $id = $r.($m.PrimaryId)
                $isCreate = -not $targetIds.Contains($id)
                if ($isCreate) { $creates.Add((ConvertTo-TargetRow $t $r $true $false)) } else { $updates.Add((ConvertTo-TargetRow $t $r $false $false)) }
                if ($p.Deferred.Count) { $d = ConvertTo-TargetRow $t $r $isCreate $true; if ($d.Count) { $deferredRows.Add($d) } }
                if ($r.PSObject.Properties['statecode'] -and ($r.statecode -ne 0 -or -not $isCreate)) {
                    $stateRows.Add(@{ $tgt[$t].PrimaryId = $id; statecode = $r.statecode; statuscode = $r.statuscode })
                }
            }
            $f = @()
            if (-not $DryRun) {
                $f += Invoke-DvBulkWrite -OrgUrl $TargetUrl -EntitySetName $tgt[$t].EntitySetName -LogicalName $t -Message CreateMultiple -Rows $creates -BatchSize $BatchSize -ThrottleLimit $ThrottleLimit -Headers $writeHeaders
                $f += Invoke-DvBulkWrite -OrgUrl $TargetUrl -EntitySetName $tgt[$t].EntitySetName -LogicalName $t -Message UpdateMultiple -Rows $updates -BatchSize $BatchSize -ThrottleLimit $ThrottleLimit -Headers $writeHeaders
            }
            foreach ($x in $f) { $failures.Add([pscustomobject]@{ Table = $t; Phase = 'write'; Id = $x.Row[$tgt[$t].PrimaryId]; Error = $x.Error }) }
            $tableFailed[$t] = $f.Count
            $plan[$t] | Add-Member -NotePropertyName DeferredRows -NotePropertyValue $deferredRows -Force
            $plan[$t] | Add-Member -NotePropertyName StateRows -NotePropertyValue $stateRows -Force
            if ($deleted.Count) { $pendingDeletes[$t] = $deleted }
            $newLinks[$t] = $res.DeltaLink
            if (-not $DryRun) {
                $ts.Pending = @{ Deferred = $deferredRows.Count; State = $stateRows.Count }
                $ts.LastRun = $runId; $ts.LastMode = $mode
                $state.Tables[$t] = $ts
                Save-StateFile -Path $statePath -State $state
            }
            $row = [pscustomobject]@{ Table = $t; Wave = $wave[$t]; Mode = $(if ($DryRun) { "dryrun-$mode" } else { $mode }); SourceRead = $changed.Count; Created = $creates.Count
                Updated = $updates.Count; Deleted = $deleted.Count; HeldDeletes = $(if ($heldTables.ContainsKey($t)) { $heldTables[$t] } else { 0 }); TargetOnlyKept = $keptCount
                Failed = $f.Count; Seconds = [int]$sw.Elapsed.TotalSeconds }
            $summary.Add($row); $sumRow[$t] = $row
            $verb = if ($DryRun) { 'would ' } else { '' }
            Write-MigLog ("{0,-36} W{1} {2,-12} read {3,7}  {9}create {4,7}  {9}update {5,7}  {9}delete {6,5}  failed {7,4}  {8,5}s" -f $t, $wave[$t], $mode, $changed.Count, $creates.Count, $updates.Count, $deleted.Count, $f.Count, [int]$sw.Elapsed.TotalSeconds, $verb) $(if ($f.Count) { 'Warning' } else { 'Success' })
        }

        if (-not $DryRun) {
            # pass 2: deferred lookups, then state
            foreach ($t in $ordered) {
                $p = $plan[$t]
                if (-not $p.PSObject.Properties['DeferredRows']) { continue }
                foreach ($pair in @(@('deferred', $p.DeferredRows), @('state', $p.StateRows))) {
                    if ($pair[1].Count -eq 0) { continue }
                    $f = @(Invoke-DvBulkWrite -OrgUrl $TargetUrl -EntitySetName $tgt[$t].EntitySetName -LogicalName $t -Message UpdateMultiple -Rows $pair[1] -BatchSize $BatchSize -ThrottleLimit $ThrottleLimit -Headers $writeHeaders)
                    foreach ($x in $f) { $failures.Add([pscustomobject]@{ Table = $t; Phase = $pair[0]; Id = $x.Row[$tgt[$t].PrimaryId]; Error = $x.Error }) }
                    $tableFailed[$t] += $f.Count; $sumRow[$t].Failed += $f.Count
                    Write-MigLog "$t pass 2 $($pair[0]): $($pair[1].Count) rows, $($f.Count) failed" $(if ($f.Count) { 'Warning' } else { 'Info' })
                }
            }

            # deletes, children first
            foreach ($t in ($ordered | Sort-Object { $wave[$_] } -Descending)) {
                if (-not $pendingDeletes.ContainsKey($t)) { continue }
                $reqs = @($pendingDeletes[$t] | ForEach-Object { @{ Method = 'DELETE'; Path = "$($tgt[$t].EntitySetName)($_)" } })
                $f = @(Invoke-DvParallelRequests -OrgUrl $TargetUrl -Requests $reqs -ThrottleLimit $ThrottleLimit -Headers $writeHeaders)
                foreach ($x in $f) { $failures.Add([pscustomobject]@{ Table = $t; Phase = 'delete'; Id = $x.Request.Path; Error = $x.Error }) }
                $tableFailed[$t] += $f.Count; $sumRow[$t].Failed += $f.Count
                Write-MigLog "$t deletes: $($reqs.Count), $($f.Count) failed"
            }

            # Advance each table's delta link only now, after every phase for that table succeeded.
            foreach ($t in $ordered) {
                if ($tableFailed[$t] -eq 0 -and -not $heldTables.ContainsKey($t) -and $newLinks[$t]) { $state.Tables[$t].DeltaLink = $newLinks[$t] }
                else { Write-MigLog "$($t): delta link not advanced ($($tableFailed[$t]) failed, $(if ($heldTables.ContainsKey($t)) { $heldTables[$t] } else { 0 }) deletes held); the next run repeats these changes." 'Warning' }
            }
            Save-StateFile -Path $statePath -State $state
        }
    }

    # ---------------------------------------------------------------- notes
    if ($IncludeNotes) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $known = $state.Notes
        $seen = @{}; $reqs = [System.Collections.Generic.List[object]]::new(); $nCreate = 0; $nUpdate = 0
        $annNav = @{}
        foreach ($r in (Invoke-Dv -OrgUrl $TargetUrl -Path "EntityDefinitions(LogicalName='annotation')/ManyToOneRelationships?`$select=ReferencedEntity,ReferencingEntityNavigationPropertyName,ReferencingAttribute").value) {
            if ($r.ReferencingAttribute -eq 'objectid') { $annNav[$r.ReferencedEntity] = $r.ReferencingEntityNavigationPropertyName }
        }
        $inScopeTarget = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($t in $Tables) {
            if (-not $annNav.ContainsKey($t)) {
                if ((Invoke-Dv -OrgUrl $SourceUrl -Path "annotations?`$select=annotationid&`$top=1&`$filter=objecttypecode eq '$t'").value) {
                    Write-MigLog "$t has notes in the source but notes are turned off on the target table; its notes are skipped." 'Warning'
                }
                continue
            }
            $inTarget = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($x in (Get-DvAll -OrgUrl $TargetUrl -Path "annotations?`$select=annotationid&`$filter=objecttypecode eq '$t'")) { [void]$inTarget.Add($x.annotationid); [void]$inScopeTarget.Add($x.annotationid) }
            $notes = Get-DvAll -OrgUrl $SourceUrl -Annotations -Path "annotations?`$select=annotationid,subject,notetext,filename,mimetype,isdocument,_objectid_value,_ownerid_value,createdon,modifiedon&`$filter=objecttypecode eq '$t'"
            foreach ($n in $notes) {
                $seen[$n.annotationid] = $n.modifiedon
                $exists = $inTarget.Contains($n.annotationid)
                if ($exists -and $known.ContainsKey($n.annotationid) -and $known[$n.annotationid] -eq $n.modifiedon) { continue }
                if ($DryRun) { if ($exists) { $nUpdate++ } else { $nCreate++ }; continue }
                $b = @{ subject = $n.subject; notetext = $n.notetext; "$($annNav[$t])@odata.bind" = "/$($targetSets[$t])($($n._objectid_value))" }
                $own = Resolve-Reference $n.'_ownerid_value@Microsoft.Dynamics.CRM.lookuplogicalname' $n._ownerid_value
                $b['ownerid@odata.bind'] = "/$($targetSets[$own[0]])($(if ($own[1]) { $own[1] } else { $substitute }))"
                if ($n.isdocument) {
                    $doc = Invoke-Dv -OrgUrl $SourceUrl -Path "annotations($($n.annotationid))?`$select=documentbody"
                    $b.filename = $n.filename; $b.mimetype = $n.mimetype; $b.documentbody = $doc.documentbody
                }
                # Create vs update is decided by what's in the target, so a lost or partial state never produces duplicates.
                if (-not $exists) { $b.annotationid = $n.annotationid; $b.overriddencreatedon = $n.createdon; $reqs.Add(@{ Method = 'POST'; Path = 'annotations'; Body = $b; Id = $n.annotationid }); $nCreate++ }
                else { $reqs.Add(@{ Method = 'PATCH'; Path = "annotations($($n.annotationid))"; Body = $b; Id = $n.annotationid }); $nUpdate++ }
            }
        }
        # A known note that the source no longer has is a delete only if it's still in the target on a table in this
        # run's scope. Notes of tables outside the scope (for example a run with -Tables) keep their state untouched.
        $missingNotes = @($known.Keys | Where-Object { -not $seen.ContainsKey($_) })
        $gone = @($missingNotes | Where-Object { $inScopeTarget.Contains($_) })
        $carry = @($missingNotes | Where-Object { -not $inScopeTarget.Contains($_) })
        $heldNotes = 0
        if ($gone.Count -gt 10 -and ($gone.Count * 100.0 / [Math]::Max(1, $inScopeTarget.Count)) -gt $MaxDeletePercent) {
            Write-MigLog ("Notes: {0} deletes are {1:n1}% of the {2} notes in the target (over -MaxDeletePercent {3}); held, see held-deletes-$runId.csv." -f `
                    $gone.Count, ($gone.Count * 100.0 / [Math]::Max(1, $inScopeTarget.Count)), $inScopeTarget.Count, $MaxDeletePercent) 'Warning'
            foreach ($id in $gone) { $heldDeletes.Add([pscustomobject]@{ Table = 'annotation'; Id = $id }) }
            $heldNotes = $gone.Count; $carry += $gone; $gone = @()
        }
        $f = @()
        if (-not $DryRun) {
            foreach ($id in $gone) { $reqs.Add(@{ Method = 'DELETE'; Path = "annotations($id)"; Id = $id }) }
            $f = @(Invoke-DvParallelRequests -OrgUrl $TargetUrl -Requests $reqs -ThrottleLimit $ThrottleLimit -Headers $writeHeaders)
            foreach ($x in $f) { $failures.Add([pscustomobject]@{ Table = 'annotation'; Phase = $x.Request.Method; Id = $x.Request.Id; Error = $x.Error }) }
            # Per-note state: failed creates/updates are retried next run; failed or held deletes stay known so they're retried too.
            $newState = @{} + $seen
            foreach ($id in $carry) { $newState[$id] = $known[$id] }
            foreach ($x in $f) { if ($x.Request.Method -eq 'DELETE') { $newState[$x.Request.Id] = $known[$x.Request.Id] } else { $newState.Remove($x.Request.Id) } }
            $state.Notes = $newState; Save-StateFile -Path $statePath -State $state
        }
        $summary.Add([pscustomobject]@{ Table = 'annotation (notes)'; Wave = 99; Mode = $(if ($DryRun) { 'dryrun-compare' } else { 'compare' }); SourceRead = $seen.Count; Created = $nCreate; Updated = $nUpdate; Deleted = $gone.Count; HeldDeletes = $heldNotes; TargetOnlyKept = 0; Failed = $f.Count; Seconds = [int]$sw.Elapsed.TotalSeconds })
        Write-MigLog "Notes: $($seen.Count) in scope, $nCreate $(if ($DryRun) { 'to create' } else { 'created' }), $nUpdate $(if ($DryRun) { 'to update' } else { 'updated' }), $($gone.Count) $(if ($DryRun) { 'to delete' } else { 'deleted' }), $($f.Count) failed" $(if ($f.Count) { 'Warning' } else { 'Success' })
    }

    # ---------------------------------------------------------------- shares
    if ($IncludeShares) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $flags = [ordered]@{ ReadAccess = 1; WriteAccess = 2; AppendAccess = 4; AppendToAccess = 16; CreateAccess = 32; DeleteAccess = 65536; ShareAccess = 262144; AssignAccess = 524288 }
        $known = $state.Shares; $seen = @{}; $reqs = [System.Collections.Generic.List[object]]::new(); $skipped = 0; $granted = 0; $revoked = 0
        foreach ($t in $Tables) {
            $poa = Get-DvAll -OrgUrl $SourceUrl -Path "principalobjectaccessset?`$select=objectid,principalid,principaltypecode,accessrightsmask&`$filter=objecttypecode eq '$t' and accessrightsmask gt 0"
            foreach ($s in $poa) {
                $pr = Resolve-Reference $s.principaltypecode $s.principalid
                if (-not $pr[1]) { $skipped++; continue }
                $key = "$t|$($s.objectid)|$($pr[0])|$($pr[1])"
                $seen[$key] = [int]$s.accessrightsmask
                if ($known.ContainsKey($key) -and $known[$key] -eq [int]$s.accessrightsmask) { continue }
                $mask = ($flags.Keys | Where-Object { ([int]$s.accessrightsmask -band $flags[$_]) -ne 0 }) -join ','
                $principal = @{ '@odata.type' = "Microsoft.Dynamics.CRM.$($pr[0])"; "$($pr[0])id" = $pr[1] }
                # GrantAccess and ModifyAccess are idempotent, so repeating a share is harmless.
                $action = if ($known.ContainsKey($key)) { 'ModifyAccess' } else { 'GrantAccess' }
                $reqs.Add(@{ Method = 'POST'; Path = $action; Key = $key; Body = @{ Target = @{ '@odata.type' = "Microsoft.Dynamics.CRM.$t"; $tgt[$t].PrimaryId = $s.objectid }; PrincipalAccess = @{ Principal = $principal; AccessMask = $mask } } })
                $granted++
            }
        }
        $carryShares = [System.Collections.Generic.List[string]]::new()
        foreach ($key in @($known.Keys | Where-Object { -not $seen.ContainsKey($_) })) {
            $k = $key.Split('|')
            # Shares on tables outside this run's scope keep their state untouched.
            if (-not $tgt.ContainsKey($k[0])) { $carryShares.Add($key); continue }
            $reqs.Add(@{ Method = 'POST'; Path = 'RevokeAccess'; Key = $key; Body = @{ Target = @{ '@odata.type' = "Microsoft.Dynamics.CRM.$($k[0])"; $tgt[$k[0]].PrimaryId = $k[1] }; Revokee = @{ '@odata.type' = "Microsoft.Dynamics.CRM.$($k[2])"; "$($k[2])id" = $k[3] } } })
            $revoked++
        }
        $f = @()
        if (-not $DryRun) {
            $f = @(Invoke-DvParallelRequests -OrgUrl $TargetUrl -Requests $reqs -ThrottleLimit $ThrottleLimit)
            # Revoking a share on a record that's already gone from the target needs nothing more.
            $f = @($f | Where-Object { -not ($_.Request.Path -eq 'RevokeAccess' -and $_.Error -match '^404|Does Not Exist|0x80040217') })
            foreach ($x in $f) { $failures.Add([pscustomobject]@{ Table = 'principalobjectaccess'; Phase = $x.Request.Path; Id = $x.Request.Key; Error = $x.Error }) }
            $newState = @{} + $seen
            foreach ($key in $carryShares) { $newState[$key] = $known[$key] }
            foreach ($x in $f) { if ($x.Request.Path -eq 'RevokeAccess') { $newState[$x.Request.Key] = $known[$x.Request.Key] } else { $newState.Remove($x.Request.Key) } }
            $state.Shares = $newState; Save-StateFile -Path $statePath -State $state
        }
        $summary.Add([pscustomobject]@{ Table = 'principalobjectaccess (shares)'; Wave = 99; Mode = $(if ($DryRun) { 'dryrun-compare' } else { 'compare' }); SourceRead = $seen.Count; Created = $granted; Updated = 0; Deleted = $revoked; HeldDeletes = 0; TargetOnlyKept = 0; Failed = $f.Count; Seconds = [int]$sw.Elapsed.TotalSeconds })
        Write-MigLog "Shares: $($seen.Count) explicit shares in scope, $granted $(if ($DryRun) { 'to grant/modify' } else { 'granted/modified' }), $revoked $(if ($DryRun) { 'to revoke' } else { 'revoked' }), $skipped skipped (principal not in target), $($f.Count) failed" $(if ($f.Count) { 'Warning' } else { 'Success' })
    }

    # ---------------------------------------------------------------- autonumber seeds (cutover)
    if ($SetAutoNumberSeeds) {
        foreach ($t in $Tables) {
            $ans = (Invoke-Dv -OrgUrl $TargetUrl -Path "EntityDefinitions(LogicalName='$t')/Attributes/Microsoft.Dynamics.CRM.StringAttributeMetadata?`$select=LogicalName,AutoNumberFormat").value |
                Where-Object { $_.AutoNumberFormat -match '\{SEQNUM:\d+\}' }
            foreach ($a in $ans) {
                $fmt = $a.AutoNumberFormat
                $prefix = [regex]::Escape(($fmt -split '\{SEQNUM')[0])
                $max = 0
                foreach ($r in (Get-DvAll -OrgUrl $TargetUrl -Path "$($tgt[$t].EntitySetName)?`$select=$($a.LogicalName)")) {
                    $v = $r.($a.LogicalName)
                    if ($v -and $v -match "^$prefix(\d+)") { $n = [long]$Matches[1]; if ($n -gt $max) { $max = $n } }
                }
                if ($max -gt 0) {
                    if ($DryRun) { Write-MigLog "Would set autonumber seed $t.$($a.LogicalName) ($fmt) -> $($max + 1)"; continue }
                    Invoke-Dv -OrgUrl $TargetUrl -Method POST -Path 'SetAutoNumberSeed' -Body @{ EntityName = $t; AttributeName = $a.LogicalName; Value = $max + 1 } | Out-Null
                    Write-MigLog "Autonumber seed $t.$($a.LogicalName) ($fmt) -> $($max + 1)" 'Success'
                }
            }
        }
    }

    $script:MigLastSync = [pscustomobject]@{ Failed = $failures.Count; HeldDeletes = $heldDeletes.Count; TargetOnlyKept = $targetOnly.Count; DryRun = [bool]$DryRun; MissingColumns = $schemaGaps.Count }
    # ---------------------------------------------------------------- report
    if ($targetOnly.Count) { $targetOnly | Export-Csv -Path (Join-Path $StateFolder "target-only-rows-$runId.csv") -NoTypeInformation -Encoding utf8 }
    if ($heldDeletes.Count) { $heldDeletes | Export-Csv -Path (Join-Path $StateFolder "held-deletes-$runId.csv") -NoTypeInformation -Encoding utf8 }
    if ($summary.Count -eq 0) {
        Write-MigLog ("DONE in {0:n0}s (no data phase)." -f ((Get-Date) - $runStart).TotalSeconds) 'Success'
        return
    }
    $summaryPath = Join-Path $StateFolder "$(if ($DryRun) { 'sync-dryrun' } else { 'sync-summary' })-$runId.csv"
    $summary | Export-Csv -Path $summaryPath -NoTypeInformation -Encoding utf8
    if ($failures.Count) { $failures | Export-Csv -Path (Join-Path $StateFolder "sync-failures-$runId.csv") -NoTypeInformation -Encoding utf8 }
    if ($substitutions.Count) { $substitutions | Export-Csv -Path (Join-Path $StateFolder "owner-substitutions-$runId.csv") -NoTypeInformation -Encoding utf8 }
    $tot = $summary | Measure-Object -Property SourceRead, Created, Updated, Deleted, Failed, HeldDeletes, TargetOnlyKept -Sum
    Write-MigLog ("{0} in {1:n0}s: read {2}, {3}created {4}, {3}updated {5}, {3}deleted {6}, failed {7}, deletes held {8}, target-only rows kept {9}, owner substitutions {10}. Summary: {11}" -f `
            $(if ($DryRun) { 'DRY RUN DONE' } else { 'DONE' }), ((Get-Date) - $runStart).TotalSeconds, $tot[0].Sum, $(if ($DryRun) { 'would be ' } else { '' }), $tot[1].Sum, $tot[2].Sum, $tot[3].Sum, $tot[4].Sum, $tot[5].Sum, $tot[6].Sum, $substitutions.Count, $summaryPath) `
        $(if ($failures.Count -or $heldDeletes.Count) { 'Warning' } else { 'Success' })
}

# =====================================================================================================================
#  Step: Compare-DataverseEnvironments
# =====================================================================================================================
function Compare-DataverseEnvironments {
    <#
    .SYNOPSIS
      Reconciles migrated data between the source and target orgs and writes a CSV + HTML report.

    .DESCRIPTION
      For every in-scope table:
        Row counts             source vs target
        Missing / extra IDs    rows missing from the target or present only in the target
        Content checksums      SHA-256 per row over business columns (lookups compared by ID; user lookups and
                               owners compared by Microsoft Entra object ID), row-by-row diff
        Lookup integrity       lookup values pointing at rows that don't exist in the target
        Created on             target createdon equals the source createdon (overriddencreatedon honored)
        State                  statecode distribution
        Ownership              rows whose owner differs (by Entra object ID)
      Plus notes (annotations) and explicit shares on in-scope tables.

    .EXAMPLE
      .\Compare-DataverseEnvironments.ps1 -SourceUrl ... -TargetUrl ... -TablePrefix cr123_,contoso_ -OutFolder .\reconciliation
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [string[]]$Tables,
        [string[]]$TablePrefix,
        [string]$OutFolder = '.\reconciliation',
        [string]$Title = 'Dataverse migration reconciliation',
        [object[]]$Coverage,
        [string[]]$LeftOutColumns = @(),
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    # pwsh -File passes comma lists as one string; split them.
    if ($Tables) { $Tables = @($Tables | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($TablePrefix) { $TablePrefix = @($TablePrefix | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    # lookups left out because they point at tables that aren't migrated (v1.5.2) aren't compared or counted as missing
    $leftOutSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in @($LeftOutColumns)) { if ($c) { [void]$leftOutSet.Add("$c".Trim()) } }
    $SourceUrl = $SourceUrl.TrimEnd('/'); $TargetUrl = $TargetUrl.TrimEnd('/')
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss'
    New-Item -ItemType Directory -Force -Path $OutFolder | Out-Null
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $OutFolder "compare-$runId.log")

    if (-not $Tables) {
        $all = Get-DvAll -OrgUrl $SourceUrl -Path 'EntityDefinitions?$select=LogicalName,IsIntersect,TableType&$filter=IsCustomEntity eq true'
        $Tables = @($all | Where-Object { $n = $_.LogicalName; ($TablePrefix | Where-Object { $n.StartsWith($_) }) -and -not $_.IsIntersect -and $_.TableType -eq 'Standard' } | ForEach-Object LogicalName | Sort-Object)
    }
    $aadOf = @{}
    foreach ($url in $SourceUrl, $TargetUrl) {
        foreach ($u in (Get-DvAll -OrgUrl $url -Path 'systemusers?$select=systemuserid,azureactivedirectoryobjectid,fullname')) { $aadOf[$u.systemuserid] = if ($u.azureactivedirectoryobjectid) { $u.azureactivedirectoryobjectid } else { "name:$($u.fullname)" } }
        foreach ($t in (Get-DvAll -OrgUrl $url -Path 'teams?$select=teamid,name,isdefault')) { $aadOf[$t.teamid] = if ($t.isdefault) { 'team:default' } else { "team:$($t.name)" } }
    }
    $skip = @('ownerid', 'owninguser', 'owningteam', 'owningbusinessunit', 'createdby', 'createdon', 'modifiedby', 'modifiedon', 'createdonbehalfby', 'modifiedonbehalfby',
        'versionnumber', 'overriddencreatedon', 'exchangerate', 'timezoneruleversionnumber', 'importsequencenumber', 'processid', 'stageid', 'traversedpath', 'transactioncurrencyid')
    $sha = [Security.Cryptography.SHA256]::Create()
    $results = [System.Collections.Generic.List[object]]::new(); $diffs = [System.Collections.Generic.List[object]]::new()
    $idSets = @{}

    function Get-Prop($obj, [string]$name) { $pp = $obj.PSObject.Properties[$name]; if ($pp) { return $pp.Value }; return $null }

    function Read-Table($url, $meta, $cols) {
        $sel = @($meta.PrimaryId, 'createdon', 'statecode', 'statuscode') + @($cols | ForEach-Object Field)
        if ($meta.Ownership -eq 'UserOwned') { $sel += '_ownerid_value' }
        $rows = Get-DvAll -OrgUrl $url -Path "$($meta.EntitySetName)?`$select=$(($sel | Sort-Object -Unique) -join ',')"
        $h = @{}; foreach ($r in $rows) { $h[$r.($meta.PrimaryId)] = $r }
        return $h
    }
    function Get-RowHash($r, $cols) {
        $sb = [Text.StringBuilder]::new()
        foreach ($c in $cols) {
            $v = Get-Prop $r $c.Field
            if ($c.IsUser -and $v) { $v = $aadOf["$v"] }
            if ($v -is [double] -or $v -is [decimal]) { $v = ([decimal]$v).ToString('0.########', [Globalization.CultureInfo]::InvariantCulture) }
            [void]$sb.Append($c.Name).Append('=').Append("$v").Append('|')
        }
        return [Convert]::ToHexString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString())))
    }

    foreach ($t in $Tables) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $sm = Get-DvTableMetadata -OrgUrl $SourceUrl -LogicalName $t
        $tm = Get-DvTableMetadata -OrgUrl $TargetUrl -LogicalName $t
        $ta = @{}; foreach ($a in $tm.Attributes) { $ta[$a.LogicalName] = $a }
        $missingCols = @(foreach ($a in $sm.Attributes) {
                $n = $a.LogicalName
                if ($ta.ContainsKey($n) -or $n -in $skip -or $n -in 'statecode', 'statuscode' -or $a.IsPrimaryId -or $a.AttributeOf -or $n.EndsWith('_base') -or $leftOutSet.Contains("$t.$n")) { continue }
                if (-not ($a.IsValidForCreate -or $a.IsValidForUpdate) -or $a.SourceType -in 1, 2) { continue }
                if ($a.AttributeType -in 'Virtual', 'EntityName', 'CalendarRules', 'PartyList', 'ManagedProperty', 'Owner') { continue }
                $n
            })
        foreach ($n in $missingCols) { $diffs.Add([pscustomobject]@{ Table = $t; Id = ''; Check = 'column not in target'; Columns = $n }) }
        $cols = @(foreach ($a in $sm.Attributes) {
                $n = $a.LogicalName
                if (-not $ta.ContainsKey($n) -or $n -in $skip -or $n -in 'statecode', 'statuscode' -or $a.IsPrimaryId -or $a.AttributeOf -or $n.EndsWith('_base') -or $leftOutSet.Contains("$t.$n")) { continue }
                if (-not ($a.IsValidForCreate -or $a.IsValidForUpdate) -or $a.SourceType -in 1, 2) { continue }
                if ($a.AttributeType -in 'Virtual', 'EntityName', 'CalendarRules', 'PartyList', 'ManagedProperty', 'Owner') { continue }
                $isLookup = $a.AttributeType -in 'Lookup', 'Customer'
                $targets = if ($isLookup -and $sm.Nav.ContainsKey($n)) { @($sm.Nav[$n].Keys) } else { @() }
                [pscustomobject]@{ Name = $n; Field = if ($isLookup) { "_$($n)_value" } else { $n }; IsLookup = $isLookup; Targets = $targets; IsUser = [bool]($targets | Where-Object { $_ -in 'systemuser', 'team' }) }
            }) | Sort-Object Name
        $SrcRows = Read-Table $SourceUrl $sm $cols
        $TgtRows = Read-Table $TargetUrl $tm $cols
        $idSets[$t] = $TgtRows
        $missing = @($SrcRows.Keys | Where-Object { -not $TgtRows.ContainsKey($_) })
        $extra = @($TgtRows.Keys | Where-Object { -not $SrcRows.ContainsKey($_) })
        $hashDiff = 0; $createdDiff = 0; $stateDiff = 0; $ownerDiff = 0
        foreach ($id in $SrcRows.Keys) {
            if (-not $TgtRows.ContainsKey($id)) { continue }
            $a = $SrcRows[$id]; $b = $TgtRows[$id]
            if ((Get-RowHash $a $cols) -ne (Get-RowHash $b $cols)) {
                $hashDiff++
                if ($diffs.Count -lt 500) {
                    $cdiff = @($cols | Where-Object { $va = Get-Prop $a $_.Field; $vb = Get-Prop $b $_.Field; if ($_.IsUser) { $va = $aadOf["$va"]; $vb = $aadOf["$vb"] }; "$va" -ne "$vb" } | ForEach-Object Name)
                    $diffs.Add([pscustomobject]@{ Table = $t; Id = $id; Check = 'content'; Columns = ($cdiff -join ';') })
                }
            }
            if ("$($a.createdon)" -ne "$($b.createdon)") { $createdDiff++ }
            if ("$($a.statecode)/$($a.statuscode)" -ne "$($b.statecode)/$($b.statuscode)") { $stateDiff++ }
            if ($sm.Ownership -eq 'UserOwned' -and $aadOf["$($a._ownerid_value)"] -ne $aadOf["$($b._ownerid_value)"]) { $ownerDiff++ }
        }
        foreach ($id in ($missing | Select-Object -First 50)) { $diffs.Add([pscustomobject]@{ Table = $t; Id = $id; Check = 'missing in target'; Columns = '' }) }
        foreach ($id in ($extra | Select-Object -First 50)) { $diffs.Add([pscustomobject]@{ Table = $t; Id = $id; Check = 'only in target'; Columns = '' }) }
        $results.Add([pscustomobject]@{ Table = $t; SourceRows = $SrcRows.Count; TargetRows = $TgtRows.Count; Missing = $missing.Count; Extra = $extra.Count
                ContentMismatch = $hashDiff; CreatedOnMismatch = $createdDiff; StateMismatch = $stateDiff; OwnerMismatch = $ownerDiff; DanglingLookups = 0
                MissingColumns = $missingCols.Count; Columns = $cols.Count; Lookups = @($cols | Where-Object IsLookup).Count; Seconds = 0; Cols = $cols; PrimaryId = $sm.PrimaryId })
        Write-MigLog ("{0,-36} src {1,7} tgt {2,7} missing {3,5} extra {4,4} content {5,5} created {6,5} state {7,4} owner {8,4}{9}" -f $t, $SrcRows.Count, $TgtRows.Count, $missing.Count, $extra.Count, $hashDiff, $createdDiff, $stateDiff, $ownerDiff, $(if ($missingCols.Count) { " columns not in target: $($missingCols -join ', ')" }))
        $results[-1].Seconds = [int]$sw.Elapsed.TotalSeconds
    }
    # lookup integrity across in-scope tables (target side)
    foreach ($r in $results) {
        $dangling = 0
        foreach ($c in ($r.Cols | Where-Object { $_.IsLookup -and -not $_.IsUser })) {
            $tgtTable = $c.Targets | Where-Object { $idSets.ContainsKey($_) } | Select-Object -First 1
            if (-not $tgtTable) { continue }
            foreach ($row in $idSets[$r.Table].Values) {
                $v = Get-Prop $row $c.Field
                if ($v -and -not $idSets[$tgtTable].ContainsKey($v)) { $dangling++; if ($diffs.Count -lt 600) { $diffs.Add([pscustomobject]@{ Table = $r.Table; Id = $row.($r.PrimaryId); Check = "dangling $($c.Name)"; Columns = $v }) } }
            }
        }
        $r.DanglingLookups = $dangling
    }
    # notes and shares
    $extras = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $Tables) {
        $ns = @(Get-DvAll -OrgUrl $SourceUrl -Path "annotations?`$select=annotationid&`$filter=objecttypecode eq '$t'").Count
        $nt = @(Get-DvAll -OrgUrl $TargetUrl -Path "annotations?`$select=annotationid&`$filter=objecttypecode eq '$t'").Count
        $ss = @(Get-DvAll -OrgUrl $SourceUrl -Path "principalobjectaccessset?`$select=principalobjectaccessid&`$filter=objecttypecode eq '$t' and accessrightsmask gt 0").Count
        $st = @(Get-DvAll -OrgUrl $TargetUrl -Path "principalobjectaccessset?`$select=principalobjectaccessid&`$filter=objecttypecode eq '$t' and accessrightsmask gt 0").Count
        if ($ns + $nt + $ss + $st) { $extras.Add([pscustomobject]@{ Table = $t; SourceNotes = $ns; TargetNotes = $nt; SourceShares = $ss; TargetShares = $st }) }
    }
    $out = $results | Select-Object Table, SourceRows, TargetRows, Missing, Extra, ContentMismatch, CreatedOnMismatch, StateMismatch, OwnerMismatch, DanglingLookups, MissingColumns, Columns, Lookups, Seconds
    $out | Export-Csv (Join-Path $OutFolder 'reconciliation-tables.csv') -NoTypeInformation -Encoding utf8
    $diffs | Export-Csv (Join-Path $OutFolder 'reconciliation-differences.csv') -NoTypeInformation -Encoding utf8
    $extras | Export-Csv (Join-Path $OutFolder 'reconciliation-notes-shares.csv') -NoTypeInformation -Encoding utf8
    $covBlocking = @($Coverage | Where-Object { $_ -and $_.Blocking -eq 'yes' })

    $tot = [ordered]@{
        Tables = $out.Count; 'Source rows' = (Get-MigSum $out 'SourceRows'); 'Target rows' = (Get-MigSum $out 'TargetRows')
        Missing = (Get-MigSum $out 'Missing'); Extra = (Get-MigSum $out 'Extra'); 'Content mismatches' = (Get-MigSum $out 'ContentMismatch')
        'Created-on mismatches' = (Get-MigSum $out 'CreatedOnMismatch'); 'State mismatches' = (Get-MigSum $out 'StateMismatch')
        'Owner mismatches' = (Get-MigSum $out 'OwnerMismatch'); 'Dangling lookups' = (Get-MigSum $out 'DanglingLookups')
        'Columns not in target' = (Get-MigSum $out 'MissingColumns')
        'Notes (src/tgt)' = "$((Get-MigSum $extras 'SourceNotes')) / $((Get-MigSum $extras 'TargetNotes'))"
        'Shares (src/tgt)' = "$((Get-MigSum $extras 'SourceShares')) / $((Get-MigSum $extras 'TargetShares'))"
    }
    if ($null -ne $Coverage) { $tot['Customizations not covered'] = $covBlocking.Count }
    $pass = $tot.Missing -eq 0 -and $tot.Extra -eq 0 -and $tot.'Content mismatches' -eq 0 -and $tot.'Dangling lookups' -eq 0 -and $tot.'Columns not in target' -eq 0 -and $covBlocking.Count -eq 0
    $script:MigLastCompare = [pscustomobject]@{ Pass = $pass; Missing = [int]$tot.Missing; Extra = [int]$tot.Extra; Content = [int]$tot.'Content mismatches'; CreatedOn = [int]$tot.'Created-on mismatches'; State = [int]$tot.'State mismatches'; Owner = [int]$tot.'Owner mismatches'; Dangling = [int]$tot.'Dangling lookups'; MissingColumns = [int]$tot.'Columns not in target'; NotesSource = [int](Get-MigSum $extras 'SourceNotes'); NotesTarget = [int](Get-MigSum $extras 'TargetNotes'); SharesSource = [int](Get-MigSum $extras 'SourceShares'); SharesTarget = [int](Get-MigSum $extras 'TargetShares'); Report = (Join-Path $OutFolder 'reconciliation.html') }
    $enc = { param($s) [Net.WebUtility]::HtmlEncode("$s") }
    $rowsHtml = ($out | ForEach-Object {
            $bad = $_.Missing + $_.Extra + $_.ContentMismatch + $_.DanglingLookups + $_.StateMismatch + $_.CreatedOnMismatch + $_.MissingColumns
            "<tr class='$(if ($bad) { 'bad' } else { 'ok' })'><td>$(& $enc $_.Table)</td><td>$($_.SourceRows)</td><td>$($_.TargetRows)</td><td>$($_.Missing)</td><td>$($_.Extra)</td><td>$($_.ContentMismatch)</td><td>$($_.CreatedOnMismatch)</td><td>$($_.StateMismatch)</td><td>$($_.OwnerMismatch)</td><td>$($_.DanglingLookups)</td><td>$($_.MissingColumns)</td></tr>"
        }) -join "`n"
    $totHtml = ($tot.GetEnumerator() | ForEach-Object { "<div class='k'><b>$(& $enc $_.Value)</b><span>$(& $enc $_.Key)</span></div>" }) -join ''
    $covHtml = ''
    if ($null -ne $Coverage) {
        $covInfo = @($Coverage | Where-Object { $_ -and $_.Blocking -ne 'yes' })
        $covRows = ($covBlocking | Select-Object -First 500 | ForEach-Object { "<tr class='bad'><td>$(& $enc $_.Area)</td><td>$(& $enc $_.Kind)</td><td>$(& $enc $_.Name)</td><td>$(& $enc $_.Status)</td><td>$(& $enc $_.Action)</td><td>$(& $enc $_.Detail)</td></tr>" }) -join "`n"
        $covHtml = "<h2>Customization coverage</h2><div class='sub'>Everything the toolkit found in the source (your solutions, your publishers' prefixes, your roles and processes, your tables) that isn't in the target or the data scope yet. Details, including $($covInfo.Count) informational item(s): coverage.csv</div>" +
        $(if ($covBlocking.Count) { "<table><tr><th>Area</th><th>Kind</th><th>Name</th><th>Status</th><th>Action</th><th>Detail</th></tr>$covRows</table>" } else { "<div class='verdict' style='background:#107c10'>Every customization and table found in the source is covered</div>" })
    }
    @"
<!doctype html><html><head><meta charset='utf-8'><title>$(& $enc $Title)</title><style>
body{font-family:Segoe UI,Arial;margin:24px;color:#111}h1{margin:0 0 4px}h2{margin:28px 0 4px}.sub{color:#555;margin-bottom:16px}
.verdict{display:inline-block;padding:6px 14px;border-radius:6px;font-weight:600;color:#fff;background:$(if ($pass) { '#107c10' } else { '#c50f1f' })}
.k{display:inline-block;margin:6px 10px 6px 0;padding:10px 14px;background:#f3f6fb;border-radius:8px;min-width:120px}.k b{display:block;font-size:20px}.k span{font-size:12px;color:#444}
table{border-collapse:collapse;margin-top:16px;font-size:13px}td,th{border:1px solid #ddd;padding:4px 8px;text-align:right}td:first-child,th:first-child{text-align:left}
tr.bad td{background:#fde7e9}th{background:#eef2f7}</style></head><body>
<h1>$(& $enc $Title)</h1><div class='sub'>Source $(& $enc $SourceUrl) &rarr; Target $(& $enc $TargetUrl) &middot; $(Get-Date -Format 'yyyy-MM-dd HH:mm') &middot; checksums over every row and business column</div>
<div class='verdict'>$(if ($pass) { 'PASS: target matches source' } else { 'DIFFERENCES FOUND' })</div><div>$totHtml</div>
<table><tr><th>Table</th><th>Source rows</th><th>Target rows</th><th>Missing</th><th>Extra</th><th>Content diff</th><th>Created-on diff</th><th>State diff</th><th>Owner diff</th><th>Dangling lookups</th><th>Columns not in target</th></tr>
$rowsHtml</table>$covHtml</body></html>
"@ | Set-Content (Join-Path $OutFolder 'reconciliation.html') -Encoding utf8
    Write-MigLog ("Reconciliation {0}: {1}" -f $(if ($pass) { 'PASS' } else { 'DIFFERENCES' }), (($tot.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; ')) $(if ($pass) { 'Success' } else { 'Warning' })
}

# =====================================================================================================================
#  Step: Enable-FnoVirtualTables
# =====================================================================================================================
function Enable-FnoVirtualTables {
    <#
    .SYNOPSIS
      Enables the same Finance and Operations virtual tables in the target as in the source (run after the F&O relink).

    .DESCRIPTION
      Reads the enabled F&O virtual tables (mserp_*) from the source org, or from -ListFile (a CSV with a LogicalName
      column, such as virtual-tables.csv from the diagnostics bundle), and turns on the matching entries in the target's
      Finance and Operations entity catalog (mserp_financeandoperationsentity.mserp_hasbeengenerated = true).
      Each table is generated synchronously and takes a metadata lock, so this runs one table at a time.
      Idempotent; writes virtual-tables-enable.csv.

    .EXAMPLE
      .\Enable-FnoVirtualTables.ps1 -SourceUrl https://contoso.crm.dynamics.com -TargetUrl https://contoso-full.crm.dynamics.com
      .\Enable-FnoVirtualTables.ps1 -TargetUrl ... -ListFile .\virtual-tables.csv -Include 'hcm|proj' -Exclude 'bientity$|cdrentity$'
    #>
    [CmdletBinding()]
    param(
        [string]$SourceUrl,
        [Parameter(Mandatory)][string]$TargetUrl,
        [string]$ListFile,
        [string]$Include = '.',
        [string]$Exclude = '^$',
        [int]$Max = 100000,
        [string]$StateFolder = '.\migration-state',
        [string]$TenantId = 'organizations',
        [string]$TokenCommand
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $TargetUrl = $TargetUrl.TrimEnd('/')
    Initialize-MigrationSession -TenantId $TenantId -TokenCommand $TokenCommand -LogFile (Join-Path $StateFolder "virtual-tables-$(Get-Date -Format 'yyyyMMdd-HHmmss').log")

    if ($ListFile) { $wanted = @(Import-Csv $ListFile | Where-Object { $_.LogicalName -like 'mserp_*' } | ForEach-Object LogicalName) }
    elseif ($SourceUrl) {
        $wanted = @(Get-DvAll -OrgUrl $SourceUrl.TrimEnd('/') -Path 'mserp_financeandoperationsentities?$select=mserp_physicalname&$filter=mserp_hasbeengenerated eq true' |
                ForEach-Object { 'mserp_' + $_.mserp_physicalname.ToLower() })
    }
    else { throw 'Specify -SourceUrl or -ListFile.' }
    $wanted = @($wanted | Where-Object { $_ -match $Include -and $_ -notmatch $Exclude } | Sort-Object -Unique | Select-Object -First $Max)
    Write-MigLog "$($wanted.Count) virtual tables requested"

    $catalog = @{}
    foreach ($c in (Get-DvAll -OrgUrl $TargetUrl -Path 'mserp_financeandoperationsentities?$select=mserp_financeandoperationsentityid,mserp_physicalname,mserp_hasbeengenerated')) {
        $catalog['mserp_' + $c.mserp_physicalname.ToLower()] = $c
    }
    if (-not $catalog.Count) { throw 'The target has no F&O entity catalog. Link F&O and install the Finance and Operations Virtual Entity solution first.' }
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($n in $wanted) {
        $c = $catalog[$n]
        if (-not $c) { $out.Add([pscustomobject]@{ Table = $n; Status = 'not in target catalog' }); continue }
        if ($c.mserp_hasbeengenerated) { $out.Add([pscustomobject]@{ Table = $n; Status = 'already enabled' }); continue }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            Invoke-Dv -OrgUrl $TargetUrl -Method PATCH -Path "mserp_financeandoperationsentities($($c.mserp_financeandoperationsentityid))" -Body @{ mserp_hasbeengenerated = $true } | Out-Null
            $out.Add([pscustomobject]@{ Table = $n; Status = "enabled ($([int]$sw.Elapsed.TotalSeconds)s)" })
            Write-MigLog "Enabled $n in $([int]$sw.Elapsed.TotalSeconds)s" 'Success'
        }
        catch { $out.Add([pscustomobject]@{ Table = $n; Status = "FAILED: $($_.Exception.Message.Substring(0, [Math]::Min(200, $_.Exception.Message.Length)))" }); Write-MigLog "Failed $n" 'Warning' }
    }
    New-Item -ItemType Directory -Force -Path $StateFolder | Out-Null
    $out | Export-Csv (Join-Path $StateFolder 'virtual-tables-enable.csv') -NoTypeInformation -Encoding utf8
    $out | Group-Object { $_.Status -replace ' \(.*' -replace ':.*' } | ForEach-Object { Write-MigLog "$($_.Name): $($_.Count)" }
}


# =====================================================================================================================
#  Orchestrator: settings file, phases, gates, exit code
# =====================================================================================================================
$ConfigTemplate = @'
# Settings for Invoke-DataverseMigration.ps1. Relative paths are relative to this file's folder.
@{
    # ---- Environments -----------------------------------------------------------------------------------------
    SourceUrl           = 'https://contoso.crm.dynamics.com'          # Standard-schema org (only read, see README)
    TargetUrl           = 'https://contoso-full.crm.dynamics.com'     # new Full-schema org (written)
    TargetEnvironmentId = '00000000-0000-0000-0000-000000000000'      # target environment ID from the Power Platform admin center
    TenantId            = 'organizations'                             # or your tenant ID / domain
    StateFolder         = '.\migration-state'                         # sync progress and all reports; keep it for the whole project

    # ---- Customizations (packaged in the source, deployed to the target) ---------------------------------------
    # Every run finds your unmanaged solutions and your publishers (the publishers of those solutions, plus the org's
    # default publishers) and includes everything in those solutions and everything with those publishers' prefixes,
    # so customizations created after you filled this in are picked up. Anything found that can't be included is
    # listed in the coverage report and stops the cutover until it's included or excluded below.
    PublisherUniqueName = ''                                          # optional: publisher that owns the 3 transport solutions (default: the org's
                                                                      # Default Publisher). It doesn't limit what's migrated.
    Publishers          = @()                                         # optional: more publishers to treat as yours, by unique name, display name, or
                                                                      # prefix, e.g. @('contoso', 'cr123') (publishers of your solutions are found)
    DiscoverCustomizations = $true                                    # $false = only the Prefixes below (v1.2 behavior)
    Prefixes            = @()                                         # extra schema prefixes to include, e.g. 'abc_'
    ExcludeSolutions    = @()                                         # your unmanaged solutions not to recreate in the target, by unique name
                                                                      # (components with your prefixes are still packaged)
    IgnoreSolutions     = @()                                         # solutions (managed or unmanaged) to leave out completely, by unique name: their
                                                                      # components, the tables' columns/forms/views and rows aren't moved, and a managed
                                                                      # one isn't required in the target. Lookups and relationships on migrated tables
                                                                      # that point at its tables are left out too (left-out-references.csv). Anything
                                                                      # else still migrated that needs them (a flow, for example) stops at -Phase
                                                                      # Dependencies unless the target already has the solution.
    ExcludePrefixes     = @()                                         # publisher prefixes to leave out, e.g. 'test_'
    ExcludeComponents   = @()                                         # components to leave out, by name or ID (see the coverage report); IDs with or
                                                                      # without braces. Entries that match nothing are listed as a warning.
    DropLookupsToLeftOutTables = $true                                # $false: a lookup or relationship to a table that isn't migrated (IgnoreSolutions,
                                                                      # ExcludeComponents, ExcludePrefixes) stops -Phase Dependencies instead of being left out
    CoreSolution        = 'MigrationCore'                             # tables, columns, choices, forms, views, web resources, security roles
    AppsSolution        = 'MigrationApps'                             # canvas and model-driven apps
    AutomationSolution  = 'MigrationAutomation'                       # flows, processes, connection references, environment variables, plug-ins
    Roles               = @()                                         # extra Microsoft security roles to carry, by name (your custom roles are included)
    FlowNameExclude     = @()                                         # flow and process names to leave out
    VendorZips          = @()                                         # managed solutions your customizations need that the target doesn't have,
                                                                      # imported first in dependency order, e.g. '.\vendor\Partner_managed.zip'
                                                                      # (-Phase Dependencies lists them; managed solutions can't be exported)
    OutFolder           = '.\out'                                     # exported solution files
    AutomationSettingsFile = ''                                       # cutover: pac solution create-settings file with connection IDs

    # ---- Data ----------------------------------------------------------------------------------------------------
    TablePrefixes       = @()                                         # extra table prefixes to copy (your publishers' prefixes are included)
    Tables              = @()                                         # or copy exactly these tables (turns off table discovery)
    ExcludeTables       = @()                                         # tables whose rows you don't want copied
    IncludeNotes        = $true
    IncludeShares       = $true
    SubstituteOwner     = ''                                          # user (domain name) who gets records of owners missing in the target; default: you
    MaxDeletePercent    = 10                                          # hold deletes above this share of a table's rows
    BatchSize           = 500
    ThrottleLimit       = 6

    # ---- Security ------------------------------------------------------------------------------------------------
    SkipRoles            = @()
    IncludeDisabledUsers = $false

    # ---- F&O virtual tables (after the relink) -------------------------------------------------------------------
    VirtualTableListFile = ''                                         # CSV with a LogicalName column; empty = same as the source
    VirtualTableInclude  = '.'                                        # regex filter, e.g. 'hcm|proj'
    VirtualTableExclude  = '^$'
}
'@

function Write-RunLog([string]$Message, [string]$Level = 'Info') { $script:Ctx.LogFile = $script:RunLog; Write-MigLog $Message $Level }
function Exit-Run([int]$Code) {
    if ($script:Transcript) { try { Stop-Transcript | Out-Null } catch { } }
    exit $Code
}
function Stop-Run([string]$Message) {
    Write-RunLog $Message 'Error'
    Write-RunLog "Stopped. Log: $script:RunLog" 'Error'
    Exit-Run 1
}
function New-SupportBundle {
    $cfgPath = if (Test-Path $ConfigFile) { (Resolve-Path $ConfigFile).Path } else { $null }
    $folder = if ($StateFolder) { [IO.Path]::GetFullPath($StateFolder) }
    elseif ($cfgPath) {
        $sf = "$((Import-MigDataFile -Path $cfgPath)['StateFolder'])"; if (-not $sf) { $sf = '.\migration-state' }
        if ([IO.Path]::IsPathRooted($sf)) { $sf } else { [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $cfgPath) $sf)) }
    }
    else { [IO.Path]::GetFullPath('.\migration-state') }
    if (-not (Test-Path $folder)) { throw "State folder $folder not found. Pass -StateFolder <path> or -ConfigFile <settings file>." }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $work = Join-Path ([IO.Path]::GetTempPath()) "dvmig-support-$stamp"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $files = @(Get-ChildItem $folder -Recurse -File | Where-Object { $_.Extension -in '.log', '.csv', '.html', '.txt' -or $_.Name -eq 'sync-state.json' } | Where-Object { $_.Name -notlike 'support-bundle-*' })
    foreach ($f in $files) {
        $rel = $f.FullName.Substring($folder.TrimEnd('\').Length + 1)
        $dest = Join-Path (Join-Path $work 'state') $rel
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        Copy-Item $f.FullName $dest
    }
    if ($cfgPath) { Copy-Item $cfgPath (Join-Path $work (Split-Path -Leaf $cfgPath)) }
    $pacVersion = try { "$((& pac 2>&1 | Select-String -Pattern 'Version' | Select-Object -First 1))".Trim() } catch { 'pac not found' }
    $hash = Get-MigSha256 -Path $PSCommandPath; if (-not $hash) { $hash = 'unavailable on this computer' }
    $null = Invoke-MigPreflight -Tool 'Dataverse migration toolkit' -Version $ToolkitVersion -OutFile (Join-Path $work 'preflight.txt') -NeedsPwsh74 -NeedsPac -NoNetwork
    @(
        "Dataverse migration toolkit support bundle, created $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz') ($([TimeZoneInfo]::Local.Id))"
        "Toolkit version : $ToolkitVersion"
        "Script          : $PSCommandPath"
        "Script SHA256   : $hash"
        "PowerShell      : $($PSVersionTable.PSVersion) $($PSVersionTable.PSEdition)"
        "OS              : $([Environment]::OSVersion.VersionString); 64-bit process: $([Environment]::Is64BitProcess)"
        "Culture         : $([Globalization.CultureInfo]::CurrentCulture.Name)"
        "Power Platform CLI: $pacVersion"
        "Settings file   : $(if ($cfgPath) { $cfgPath } else { 'not found' })"
        "State folder    : $folder"
        ''
        'Files in the state folder (newest first):'
        (Get-ChildItem $folder -Recurse -File | Sort-Object LastWriteTime -Descending | ForEach-Object { '{0:yyyy-MM-dd HH:mm:ss}  {1,12:n0}  {2}' -f $_.LastWriteTime, $_.Length, $_.FullName.Substring($folder.TrimEnd('\').Length + 1) })
    ) | Set-Content (Join-Path $work 'diagnostics.txt') -Encoding utf8
    $zip = Join-Path $folder "support-bundle-$stamp.zip"
    $zip = New-MigZip -SourceDirectory $work -ZipPath $zip
    Remove-Item $work -Recurse -Force
    Write-Host ("Support bundle: {0} ({1} files, {2:n1} MB)" -f $zip, ($files.Count + 2), ((Get-Item $zip).Length / 1MB)) -ForegroundColor Green
    Write-Host 'Review it before you share it with anyone, such as your implementation partner. It contains logs, transcripts, CSV and reconciliation reports, sync state, and your settings file:'
    Write-Host 'org URLs, record IDs, user names, and Dataverse error messages. It contains no passwords, tokens, record contents, or solution files.'
}
function Get-Cfg([string]$Name, $Default) {
    if ($Cfg.ContainsKey($Name) -and $null -ne $Cfg[$Name] -and "$($Cfg[$Name])" -ne '') { return $Cfg[$Name] }
    return $Default
}
function Get-CfgList([string]$Name) {
    if (-not $Cfg.ContainsKey($Name) -or $null -eq $Cfg[$Name]) { return , @() }
    # a list (@('a', 'b')) is taken as written, so names with commas work (flow names, v1.5.2); a single 'a,b' string is split
    $v = $Cfg[$Name]
    $parts = if ($v -is [array]) { @($v | ForEach-Object { "$_" }) } else { @("$v" -split ',') }
    return , @($parts | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Resolve-CfgPath([string]$Path) {
    if (-not $Path) { return '' }
    if ([IO.Path]::IsPathRooted($Path)) { return $Path }
    return [IO.Path]::GetFullPath((Join-Path $ConfigDir $Path))
}
function Assert-Pac {
    if (-not (Get-Command pac -ErrorAction SilentlyContinue)) {
        Stop-Run 'Power Platform CLI (pac) is required for solution export/import. Install it and run: pac auth create (an account that can reach both environments).'
    }
}
function Assert-TargetEnvironmentId {
    $id = "$(Get-Cfg TargetEnvironmentId '')"
    if (-not $id -or $id -eq '00000000-0000-0000-0000-000000000000') { Stop-Run "Set TargetEnvironmentId in $ConfigFile." }
    return $id
}
function Get-Transport {
    return @{ Core = "$(Get-Cfg CoreSolution 'MigrationCore')"; Apps = "$(Get-Cfg AppsSolution 'MigrationApps')"; Automation = "$(Get-Cfg AutomationSolution 'MigrationAutomation')" }
}
function Get-TransportPublisherSetting {
    # PublisherUniqueName names the publisher that owns the three transport solutions; it doesn't limit what's migrated.
    # A list there is read as: the first one owns the transport solutions, and all of them count as yours (like Publishers).
    # Get-CfgList returns its list as one object; assign it (wrapping it in @() would nest it).
    $list = Get-CfgList PublisherUniqueName
    $pubs = Get-CfgList Publishers
    $extra = @(@($pubs) + @($list) | Where-Object { $_ } | Sort-Object -Unique)
    return [pscustomobject]@{ Name = $(if ($list.Count) { $list[0] } else { '' }); Extra = $extra }
}
function Resolve-TransportPublisher {
    # The publisher that owns the transport solutions in the source: PublisherUniqueName, or else the org's Default Publisher.
    if ($script:MigTransportPublisher) { return $script:MigTransportPublisher }
    $tp = Get-TransportPublisherSetting
    $scope = Get-MigScope
    if ($tp.Name) {
        $p = @($scope.Publishers | Where-Object { $_.UniqueName -eq $tp.Name -or $_.FriendlyName -eq $tp.Name -or $_.Prefix -eq (ConvertTo-MigPrefix $tp.Name) } | Select-Object -First 1)
        if (-not $p.Count) { Stop-Run "PublisherUniqueName '$($tp.Name)' isn't a publisher in the source. Leave it empty to use the org's Default Publisher." }
    }
    else {
        $p = @($scope.Publishers | Where-Object { "$($_.UniqueName)" -like 'DefaultPublisher*' } | Select-Object -First 1)
        if (-not $p.Count) { Stop-Run "No Default Publisher found in the source. Set PublisherUniqueName in $ConfigFile to any existing publisher there; it only owns the transport solutions." }
    }
    $script:MigTransportPublisher = $p[0].UniqueName
    Write-RunLog "Transport publisher: $($p[0].UniqueName) ($($p[0].Prefix)). It owns the three transport solutions only; what's migrated comes from your publishers and solutions."
    return $script:MigTransportPublisher
}
function Step-Dependencies([switch]$StopOnBlocking) {
    # Dependency graph of everything packaged (Resolve-MigrationDependencies), once per run.
    if (-not $script:MigDeps) {
        $vz = @(Get-CfgList VendorZips | ForEach-Object { Resolve-CfgPath $_ })
        $d = Resolve-MigrationDependencies -SourceUrl $Src -TargetUrl $Tgt -Plan (Get-MigPlan -WithFlowConnectors) -Scope (Get-MigScope) -VendorZip $vz -StateFolder $State `
            -DropLookupsToLeftOutTables ([bool](Get-Cfg DropLookupsToLeftOutTables $true))
        $script:MigDeps = $d
        Write-RunLog ("Dependencies: {0} link(s) between packaged components; {1} component(s) pulled in because something packaged needs them; {2} moved to an earlier transport solution; {3} built on a managed solution" -f $d.Edges, $d.PulledIn, $d.Moved, $d.BuiltOnManaged)
        if (@($d.LeftOut).Count) {
            $byTable = @($d.LeftOut | Group-Object PointsAt | Sort-Object Name | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', '
            Write-RunLog ("Left out because they point at tables that aren't migrated (removed from the exported copy before the import; the source is unchanged): {0} lookup column(s), {1} relationship(s); pointing at {2}. Details: {3}" -f `
                    @($d.LeftOut | Where-Object Kind -eq 'Column').Count, @($d.LeftOut | Where-Object Kind -eq 'Relationship').Count, $byTable, $d.LeftOutReport) 'Warning'
        }
        foreach ($nm in @($d.ExcludeNoMatch)) { Write-RunLog "ExcludeComponents entry '$nm' matches no component in the source, so it leaves nothing out. Use the name or ID from the coverage report (tables: logical name; columns: table.column)." 'Warning' }
        foreach ($p in @($d.Prerequisites | Sort-Object Microsoft, Solution)) {
            Write-RunLog ("  needs managed solution {0} {1}{2}: {3} ({4} component(s))" -f $p.Solution, $p.Version, $(if ($p.Microsoft) { ' (Microsoft)' } else { '' }), $p.Status, $p.NeededBy) $(if ($p.Status -like 'MISSING*') { 'Error' } else { 'Info' })
        }
        if ($d.VendorOrder.Count -gt 1) { Write-RunLog "  VendorZips import order: $(($d.VendorOrder | ForEach-Object { Split-Path -Leaf $_ }) -join ' -> ')" }
        if (-not $d.Blocking.Count) { Write-RunLog "Dependencies: the target has everything the transport solutions need, or gets it first from VendorZips. Report: $($d.Report)" 'Success' }
    }
    $d = $script:MigDeps
    if ($d.Blocking.Count) {
        foreach ($b in $d.Blocking) { Write-RunLog "Dependency: $($b.Kind) $($b.Name) $($b.Problem). $($b.Action)." 'Error' }
        if ($StopOnBlocking) { Stop-Run "Stopped before importing anything: the target is missing $($d.Blocking.Count) prerequisite(s) listed above (also in $($d.Report)). Fix them and run the same command again." }
        $script:Problems.Add("Dependencies: the target is missing $($d.Blocking.Count) prerequisite(s) (see $($d.Report))")
    }
    return $d
}
function Get-MigScope {
    # Your publishers, solutions, and prefixes, found once per run (Get-MigrationScope).
    if ($script:MigScope) { return $script:MigScope }
    $t = Get-Transport
    $tp = Get-TransportPublisherSetting
    $s = Get-MigrationScope -SourceUrl $Src -PublisherUniqueName $tp.Name -IncludePublisher $tp.Extra -TransportSolutions @($t.Values) -Prefix (Get-CfgList Prefixes) `
        -ExcludePrefix (Get-CfgList ExcludePrefixes) -ExcludeSolution (Get-CfgList ExcludeSolutions) -IgnoreSolution (Get-CfgList IgnoreSolutions) -Discover ([bool](Get-Cfg DiscoverCustomizations $true))
    if ($s.ReservedIgnoredSolutions.Count) { Stop-Run "IgnoreSolutions in $ConfigFile lists $($s.ReservedIgnoredSolutions -join ', '), which can't be ignored (system or transport solution). Remove it." }
    $s.Publishers | Sort-Object { -not $_.Customer }, UniqueName | Select-Object UniqueName, FriendlyName, Prefix, Included, Reason |
        Export-Csv (Join-Path $State 'customization-scope.csv') -NoTypeInformation -Encoding utf8
    if ($s.UnknownPublishers.Count) {
        $known = @($s.Publishers | Where-Object { -not $_.Microsoft } | ForEach-Object { "$($_.UniqueName) ($($_.Prefix))" }) -join ', '
        Stop-Run "Publisher(s) $($s.UnknownPublishers -join ', ') in $ConfigFile aren't in the source. Use a unique name, display name, or prefix from: $known"
    }
    $mine = @($s.Publishers | Where-Object Customer | ForEach-Object { "$($_.UniqueName) ($($_.Prefix))" })
    Write-RunLog ("Your publishers: {0}" -f $(if ($mine.Count) { $mine -join ', ' } else { 'none found' }))
    Write-RunLog ("Your solutions: {0}" -f $(if ($s.CustomerSolutions.Count) { ($s.CustomerSolutions | ForEach-Object { "$($_.UniqueName) $($_.Version)" }) -join ', ' } else { 'none found' }))
    Write-RunLog ("Prefixes included: {0}{1}" -f $(if ($s.Prefixes.Count) { $s.Prefixes -join ', ' } else { 'none' }), $(if (-not $s.Discover) { ' (DiscoverCustomizations is off)' }))
    if ($s.IgnoredSolutions.Count) { Write-RunLog ("Ignored solutions (IgnoreSolutions; not moved, not required in the target): {0}" -f (($s.IgnoredSolutions | ForEach-Object { "$($_.UniqueName) $($_.Version) ($(if ($_.Managed) { 'managed' } else { 'unmanaged' }), $($_.Components) component(s) it owns$(if ($_.Referenced) { "; $($_.Referenced) owned by other solutions stay in scope" }))" }) -join ', ')) 'Warning' }
    if ($s.UnknownIgnoredSolutions.Count) { Write-RunLog "IgnoreSolutions lists $($s.UnknownIgnoredSolutions -join ', '), which isn't a visible solution in the source; nothing to ignore for it." 'Warning' }
    $script:MigScope = $s
    return $s
}
function Get-MigPlan([switch]$WithFlowConnectors) {
    if ($script:MigPlan -and ($script:MigPlan.HasConnectors -or -not $WithFlowConnectors)) { return $script:MigPlan }
    $script:MigPlan = Get-MigrationPackagePlan -SourceUrl $Src -Scope (Get-MigScope) -Roles (Get-CfgList Roles) -SkipRoles (Get-CfgList SkipRoles) `
        -FlowNameExclude (Get-CfgList FlowNameExclude) -ExcludeComponent (Get-CfgList ExcludeComponents) -WithFlowConnectors:$WithFlowConnectors
    return $script:MigPlan
}
function Get-DataScopeInfo {
    # Tables whose rows are copied: -Tables, else the Tables setting, else custom tables with TablePrefixes or one of your
    # publishers' prefixes; minus ExcludeTables and the tables of IgnoreSolutions. Tables that aren't in the target yet are skipped and reported.
    if ($script:DataScope) { return $script:DataScope }
    $scope = Get-MigScope
    $exclude = Get-CfgList ExcludeTables
    $all = @(Get-DvAll -OrgUrl $Src -Path 'EntityDefinitions?$select=LogicalName,MetadataId,IsIntersect,TableType&$filter=IsCustomEntity eq true')
    $customNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($all | ForEach-Object LogicalName), [StringComparer]::OrdinalIgnoreCase)
    foreach ($x in @($exclude | Where-Object { -not $customNames.Contains($_) })) { Write-RunLog "ExcludeTables entry '$x' isn't a custom table in the source, so it leaves nothing out. Use the table's logical name (for example cr123_project)." 'Warning' }
    $ignoredTables = @($all | Where-Object { $scope.IgnoredTableIds.Contains("$($_.MetadataId)") } | ForEach-Object LogicalName | Sort-Object)
    $info = [pscustomobject]@{ Tables = @(); Source = ''; MissingInTarget = @(); NotInScope = @(); Excluded = @(); Ignored = $ignoredTables }
    $cli = @($Tables | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $cfgTables = Get-CfgList Tables
    if ($cli.Count) { $info.Source = 'command line (-Tables)'; $list = $cli }
    elseif ($cfgTables.Count) { $info.Source = 'Tables setting'; $list = $cfgTables }
    else {
        $p = @((Get-CfgList TablePrefixes) + $(if ($scope.Discover) { @($scope.Prefixes) } else { @() }) | Where-Object { $_ } | Sort-Object -Unique)
        if (-not $p.Count) { return $null }
        $info.Source = "prefixes $($p -join ', ')"
        $list = @($all | Where-Object { -not $_.IsIntersect -and $_.TableType -eq 'Standard' -and (Test-MigPrefix $_.LogicalName $p) } | ForEach-Object LogicalName)
    }
    $list = @($list | Where-Object { $_ -notin $exclude -and $_ -notin $ignoredTables } | Sort-Object -Unique)
    if (-not $cli.Count) {
        # custom tables of yours (or of another non-Microsoft publisher) whose rows wouldn't be copied
        foreach ($e in @($all | Where-Object { -not $_.IsIntersect -and $_.TableType -ne 'Virtual' -and $_.LogicalName -notin $list -and $_.LogicalName -notin $ignoredTables } | Sort-Object LogicalName)) {
            $class = Get-MigPrefixClass $scope $e.LogicalName
            if ($class -notin 'customer', 'other') { continue }
            if ($e.LogicalName -in $exclude) { $info.Excluded += $e.LogicalName; continue }
            $why = if ($e.TableType -ne 'Standard') { "$($e.TableType) table: the toolkit doesn't copy its rows" }
            elseif ($class -eq 'other') { "prefix of publisher $($scope.PrefixOwner[(Get-MigNamePrefix $e.LogicalName)].Publisher)$(if ($scope.Discover) { ", which isn't one of yours" } else { ' (DiscoverCustomizations is off)' })" }
            else { "not in the $($info.Source)" }
            $info.NotInScope += [pscustomobject]@{ Name = $e.LogicalName; Reason = $why }
        }
    }
    $inTarget = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in (Get-DvAll -OrgUrl $Tgt -Path 'EntityDefinitions?$select=LogicalName')) { [void]$inTarget.Add($e.LogicalName) }
    $info.MissingInTarget = @($list | Where-Object { -not $inTarget.Contains($_) })
    $info.Tables = @($list | Where-Object { $inTarget.Contains($_) })
    Write-RunLog "Data scope: $($info.Tables.Count) table(s) from $($info.Source)$(if ($exclude.Count) { "; ExcludeTables: $($exclude -join ', ')" })$(if ($ignoredTables.Count) { "; ignored (IgnoreSolutions): $($ignoredTables -join ', ')" })"
    if ($info.MissingInTarget.Count) { Write-RunLog ("{0} table(s) in the data scope aren't in the target yet and are skipped until they're deployed (run -Phase Prepare): {1}" -f $info.MissingInTarget.Count, ($info.MissingInTarget -join ', ')) 'Warning' }
    $script:DataScope = $info
    return $info
}
function Get-DataScope {
    $i = Get-DataScopeInfo
    if (-not $i) { Stop-Run "Set TablePrefixes or Tables in $ConfigFile (or DiscoverCustomizations = `$true)." }
    if (-not $i.Tables.Count) {
        Stop-Run "No tables to copy: $(if ($i.MissingInTarget.Count) { "the $($i.MissingInTarget.Count) table(s) in scope aren't in the target yet; run -Phase Prepare first." } else { "no custom tables match the $($i.Source)." })"
    }
    return @{ Tables = $i.Tables }
}

function Step-Settings([switch]$ApplySettings) {
    $script:MigLastSettings = $null
    $null = Copy-EnvironmentSettings @SrcTgt @Base -Apply:$ApplySettings
    return $script:MigLastSettings
}
function Step-Package {
    $script:MigLastPackage = $null
    $pubName = Resolve-TransportPublisher
    if (-not [bool](Get-Cfg DiscoverCustomizations $true) -and -not (Get-CfgList Prefixes).Count) { Stop-Run "Set Prefixes in $ConfigFile, or set DiscoverCustomizations = `$true." }
    $t = Get-Transport
    $plan = Get-MigPlan -WithFlowConnectors
    $null = Step-Dependencies
    $null = New-MigrationSolutions -SourceUrl $Src @Base -PublisherUniqueName $pubName -Plan $plan -CoreSolution $t.Core -AppsSolution $t.Apps -AutomationSolution $t.Automation -PublishSource:$PublishSource
    if ($script:MigLastPackage -and $script:MigLastPackage.Failed) { $script:Problems.Add("Packaging: $($script:MigLastPackage.Failed) component(s) failed (see packaging-report.csv)") }
}
function Step-Deploy([string[]]$Names, [switch]$WithVendor, [switch]$Automation) {
    Assert-Pac
    $p = @{ Solutions = $Names; OutFolder = (Resolve-CfgPath (Get-Cfg OutFolder '.\out')) }
    if ($WithVendor) { $p.VendorZip = @((Step-Dependencies).VendorOrder) }
    # what this run's settings leave out is removed from the exported copies (v1.5.2)
    if ($script:MigPlan) { $p.Filter = Get-MigTransitFilter $script:MigPlan }
    if ($Automation) {
        $p.RewriteFlowConnections = $true
        $sf = Resolve-CfgPath (Get-Cfg AutomationSettingsFile '')
        if ($sf) { $p.SettingsFile = $sf } else { Write-RunLog 'No AutomationSettingsFile: flows are imported without connections; owners connect them in the target.' 'Warning' }
    }
    $null = Deploy-MigrationSolutions @SrcTgt @Base @p
    Step-CustomerSolutions -IncludeAutomation:$Automation
}
function Step-CustomerSolutions([switch]$IncludeAutomation) {
    $scope = Get-MigScope
    if (-not @($scope.CustomerSolutions).Count) { return }
    $script:MigLastContainers = $null
    $null = Copy-CustomerSolutions @SrcTgt @Base -Scope $scope -Plan (Get-MigPlan) -IncludeAutomation:$IncludeAutomation
    $r = $script:MigLastContainers
    if ($r -and $r.Failed) { $script:Problems.Add("Your solutions: $($r.Failed) component(s) couldn't be added to their solution in the target (see customer-solutions.csv)") }
}
function Step-Coverage([string]$OutFile, [switch]$CheckTarget, [switch]$WithData) {
    $script:Ctx.LogFile = $script:RunLog
    # the target check needs what's left out on purpose (v1.5.2); the dependency check is read-only and runs once per run
    if ($CheckTarget -and -not $script:MigDeps) { $null = Step-Dependencies }
    $script:Ctx.LogFile = $script:RunLog
    $zips = Get-CfgList VendorZips
    $vendor = @($zips | ForEach-Object { $z = Resolve-CfgPath $_; if ($z -and (Test-Path $z)) { (Get-SolutionZipInfo $z).Name } })
    $ds = if ($WithData) { Get-DataScopeInfo } else { $null }
    $cov = Test-MigrationCoverage -SourceUrl $Src -TargetUrl $Tgt -Scope (Get-MigScope) -Plan (Get-MigPlan) -Transport (Get-Transport) -VendorSolutions $vendor -DataScope $ds -CheckTarget:$CheckTarget -OutFile $OutFile
    if ($cov.Blocking) { $script:Problems.Add("Coverage: $($cov.Blocking) customization(s) or table(s) in the source aren't covered yet (see $OutFile)") }
    return $cov
}
function Step-Security([switch]$FlowOwners) {
    $script:MigLastSecurity = $null
    $p = @{ TargetEnvironmentId = (Assert-TargetEnvironmentId); SkipRoles = (Get-CfgList SkipRoles) }
    if (Get-Cfg IncludeDisabledUsers $false) { $p.IncludeDisabledUsers = $true }
    $null = Copy-Security @SrcTgt @Base @p -IncludeFlowOwners:$FlowOwners
    $g = $script:MigLastSecurity
    if ($g -and $g.Gaps) { Write-RunLog "Security: $($g.Gaps) gap(s) to review in security-gaps.csv$(if ($g.FlowGaps) { " ($($g.FlowGaps) flow owners: re-run -Phase FlowOwners after connections exist)" })" 'Warning' }
}
function Get-MigLeftOutColumns {
    # 'table.column' lookups left out because they point at tables that aren't migrated (v1.5.2): from this run's dependency
    # check, or else from left-out-references.csv, written by the last Prepare or Dependencies run.
    if ($script:MigPlan -and $script:MigPlan.LeftOut) { return @($script:MigPlan.LeftOut.Columns.Keys) }
    $f = Join-Path $State 'left-out-references.csv'
    if (Test-Path -LiteralPath $f) { return @(Import-Csv -LiteralPath $f | Where-Object Kind -eq 'Column' | ForEach-Object Name) }
    return @()
}
function Step-Sync([switch]$SeedsOnly) {
    $script:MigLastSync = $null
    $p = @{} + (Get-DataScope)
    $lo = @(Get-MigLeftOutColumns)
    if ($lo.Count) { $p.LeftOutColumns = $lo }
    if ($SeedsOnly) { $p.SkipData = $true; $p.SetAutoNumberSeeds = $true }
    else {
        if (Get-Cfg IncludeNotes $true) { $p.IncludeNotes = $true }
        if (Get-Cfg IncludeShares $true) { $p.IncludeShares = $true }
        $p.MaxDeletePercent = if ($MaxDeletePercent -ge 0) { $MaxDeletePercent } else { [int](Get-Cfg MaxDeletePercent 10) }
        $p.BatchSize = [int](Get-Cfg BatchSize 500); $p.ThrottleLimit = [int](Get-Cfg ThrottleLimit 6)
        $so = Get-Cfg SubstituteOwner ''
        if ($so) { $p.SubstituteOwner = $so }
        if ($DryRun) { $p.DryRun = $true }
        if ($FullResync) { $p.FullResync = $true }
        if ($DeleteTargetOnlyRows) { $p.DeleteTargetOnlyRows = $true }
        if ($EnableChangeTracking) { $p.EnableChangeTracking = $true }
    }
    $null = Sync-DataverseData @SrcTgt @Base @p
    $r = $script:MigLastSync
    if ($r -and -not $SeedsOnly) {
        if ($r.Failed) { $script:Problems.Add("Sync: $($r.Failed) failed item(s) (see sync-failures-*.csv); the next run retries them") }
        if ($r.HeldDeletes) { $script:Problems.Add("Sync: $($r.HeldDeletes) delete(s) held by the MaxDeletePercent guard (see held-deletes-*.csv)") }
        if ($r.TargetOnlyKept) { $script:Problems.Add("Sync: $($r.TargetOnlyKept) row(s) exist only in the target and were kept (see target-only-rows-*.csv)") }
        if ($r.MissingColumns) { $script:Problems.Add("Sync: $($r.MissingColumns) source column(s) don't exist in the target and weren't copied (see missing-columns-*.csv); run -Phase Prepare to deploy them") }
        $ds = Get-DataScopeInfo
        if ($ds -and $ds.MissingInTarget.Count) { $script:Problems.Add("Sync: $($ds.MissingInTarget.Count) table(s) in scope aren't in the target yet and were skipped ($($ds.MissingInTarget -join ', ')); run -Phase Prepare, then -Phase Sync") }
    }
    return $r
}
function Step-Compare {
    $script:MigLastCompare = $null
    $out = Join-Path $State ('reconciliation-{0}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $scope = Get-DataScope
    $cov = Step-Coverage -OutFile (Join-Path $out 'coverage.csv') -CheckTarget -WithData
    $lo = @(Get-MigLeftOutColumns)
    $null = Compare-DataverseEnvironments @SrcTgt @Auth @scope -OutFolder $out -Title "Dataverse migration reconciliation ($Phase)" -Coverage @($cov.Rows) -LeftOutColumns $lo
    $c = $script:MigLastCompare
    $core = $c.Missing + $c.Extra + $c.Content + $c.CreatedOn + $c.State + $c.Dangling + $c.MissingColumns + [Math]::Abs($c.NotesSource - $c.NotesTarget)
    $review = [System.Collections.Generic.List[string]]::new()
    if ($c.Owner) { $review.Add("$($c.Owner) owner difference(s): expected only for owners missing in the target (owner-substitutions-*.csv)") }
    if ($c.SharesSource -ne $c.SharesTarget) { $review.Add("shares $($c.SharesTarget)/$($c.SharesSource) (target/source): shares to principals missing in the target are skipped") }
    $c | Add-Member -NotePropertyName Gate -NotePropertyValue (($core -eq 0) -and ($cov.Blocking -eq 0)) -Force
    $c | Add-Member -NotePropertyName Coverage -NotePropertyValue $cov -Force
    $c | Add-Member -NotePropertyName ReviewItems -NotePropertyValue $review -Force
    Write-RunLog ("Reconciliation {0}: missing {1}, extra {2}, content {3}, created-on {4}, state {5}, dangling lookups {6}, columns not in target {7}, notes {8}/{9} (target/source); customizations or tables not covered {10}. Report: {11}" -f `
            $(if ($c.Gate) { 'PASS' } else { 'FAILED' }), $c.Missing, $c.Extra, $c.Content, $c.CreatedOn, $c.State, $c.Dangling, $c.MissingColumns, $c.NotesTarget, $c.NotesSource, $cov.Blocking, $c.Report) $(if ($c.Gate) { 'Success' } else { 'Error' })
    foreach ($x in $review) { Write-RunLog "Review: $x" 'Warning'; $script:Problems.Add("Reconciliation review: $x") }
    return $c
}
function Step-VirtualTables {
    $p = @{ TargetUrl = $Tgt; Include = (Get-Cfg VirtualTableInclude '.'); Exclude = (Get-Cfg VirtualTableExclude '^$') }
    $lf = Resolve-CfgPath (Get-Cfg VirtualTableListFile '')
    if ($lf) { $p.ListFile = $lf } else { $p.SourceUrl = $Src }
    $null = Enable-FnoVirtualTables @Base @p
}

# ---------------------------------------------------------------- start
if ($Phase -eq 'Init') {
    if (Test-Path $ConfigFile) { Write-Host "$ConfigFile already exists; it wasn't changed." -ForegroundColor Yellow; exit 0 }
    Set-Content -Path $ConfigFile -Value $ConfigTemplate -Encoding utf8
    Write-Host "Created $ConfigFile. Fill in the environments and scope, then run: .\Invoke-DataverseMigration.ps1 -Phase Prepare" -ForegroundColor Green
    exit 0
}
if (-not (Test-Path $ConfigFile) -and $Phase -ne 'SupportBundle') { throw "Settings file $ConfigFile not found. Create one with: .\Invoke-DataverseMigration.ps1 -Phase Init" }
if ($Phase -eq 'SupportBundle') { New-SupportBundle; exit 0 }
if ($DryRun -and $Phase -ne 'Sync') { throw '-DryRun applies to -Phase Sync.' }
$ConfigDir = Split-Path -Parent (Resolve-Path $ConfigFile).Path
$Cfg = Import-MigDataFile -Path $ConfigFile
$Src = "$(Get-Cfg SourceUrl '')".TrimEnd('/'); $Tgt = "$(Get-Cfg TargetUrl '')".TrimEnd('/')
if (-not $Src -or -not $Tgt -or "$Src$Tgt" -match '//contoso') { throw "Set SourceUrl and TargetUrl in $ConfigFile." }
if ($Src -eq $Tgt) { throw 'SourceUrl and TargetUrl are the same org.' }
$State = if ($StateFolder) { [IO.Path]::GetFullPath($StateFolder) } else { Resolve-CfgPath (Get-Cfg StateFolder '.\migration-state') }
New-Item -ItemType Directory -Force -Path $State | Out-Null
$script:RunLog = Join-Path $State ('run-{0}-{1}.log' -f $Phase.ToLower(), (Get-Date -Format 'yyyyMMdd-HHmmss'))
$script:Transcript = $null
try { $transcriptPath = $script:RunLog -replace '\\run-([^\\]+)\.log$', '\transcript-$1.txt'; Start-Transcript -Path $transcriptPath -UseMinimalHeader | Out-Null; $script:Transcript = $transcriptPath } catch { }
$Auth = @{ TenantId = "$(Get-Cfg TenantId 'organizations')" }
if ($TokenCommand) { $Auth.TokenCommand = $TokenCommand }
$Base = $Auth + @{ StateFolder = $State }
$SrcTgt = @{ SourceUrl = $Src; TargetUrl = $Tgt }
$script:Problems = [System.Collections.Generic.List[string]]::new()
$script:MigScope = $null; $script:MigPlan = $null; $script:DataScope = $null; $script:MigDeps = $null; $script:MigTransportPublisher = $null
Initialize-MigrationSession @Auth -LogFile $script:RunLog
Write-RunLog "Dataverse migration toolkit $ToolkitVersion | phase $Phase | source $Src | target $Tgt | state $State"
Write-RunLog ("Environment: PowerShell {0} on {1}; script SHA256 {2}; options: {3}" -f $PSVersionTable.PSVersion, [Environment]::OSVersion.VersionString,
    "$(Get-MigSha256 -Path $PSCommandPath)0000000000000000".Substring(0, 16), $(if ($PSBoundParameters.Count) { (($PSBoundParameters.GetEnumerator() | Where-Object Key -ne 'TokenCommand' | ForEach-Object { "-$($_.Key) $($_.Value -join ',')" }) -join ' ') } else { 'none' }))
foreach ($migNote in @($script:MigHostNotes)) { Write-RunLog "PowerShell: $migNote" 'Warning' }
$next = ''

try {
    switch ($Phase) {
        'Settings' {
            $s = Step-Settings -ApplySettings:$Apply
            if ($s.Differ -and -not $Apply) { $script:Problems.Add("$($s.Differ) setting(s) differ; run -Phase Settings -Apply to copy them") }
        }
        'Package' {
            Step-Package
            $null = Step-Coverage -OutFile (Join-Path $State ('customization-coverage-{0}.csv' -f (Get-Date -Format 'yyyyMMdd-HHmmss')))
            $next = '-Phase Deploy'
        }
        'Deploy' {
            $names = if ($Solutions) { @($Solutions | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) } else { @((Get-Cfg CoreSolution 'MigrationCore'), (Get-Cfg AppsSolution 'MigrationApps')) }
            $null = Step-Dependencies -StopOnBlocking
            Step-Deploy -Names $names -WithVendor
        }
        'Dependencies' {
            $d = Step-Dependencies
            $next = if ($d.Blocking.Count) { "fix what dependency-report.csv marks BLOCKING, then -Phase Dependencies again" } else { '-Phase Prepare' }
        }
        'Security' { Step-Security }
        'FlowOwners' { Step-Security -FlowOwners }
        'Compare' { $c = Step-Compare; if (-not $c.Gate) { $script:Problems.Add('Reconciliation found differences') } }
        'AutoNumberSeeds' { $null = Step-Sync -SeedsOnly }
        'Automation' { $null = Step-Dependencies -StopOnBlocking; Step-Deploy -Names @(Get-Cfg AutomationSolution 'MigrationAutomation') -Automation; $next = 'Owners create connections, then: -Phase FlowOwners' }
        'VirtualTables' { Step-VirtualTables }
        'Prepare' {
            Assert-Pac; $null = Assert-TargetEnvironmentId
            Write-RunLog 'Prepare 1/6: dependencies (stops before anything changes if the target is missing a prerequisite)' 'Success'
            $null = Step-Dependencies -StopOnBlocking
            Write-RunLog 'Prepare 2/6: org settings' 'Success'
            $null = Step-Settings -ApplySettings
            Write-RunLog 'Prepare 3/6: find your solutions and customizations; package them into transport solutions (source)' 'Success'
            Step-Package
            Write-RunLog 'Prepare 4/6: deploy managed prerequisites, Core, and Apps; recreate your solutions (target)' 'Success'
            Step-Deploy -Names @((Get-Cfg CoreSolution 'MigrationCore'), (Get-Cfg AppsSolution 'MigrationApps')) -WithVendor
            Write-RunLog 'Prepare 5/6: users, roles, teams (target)' 'Success'
            Step-Security
            Write-RunLog "Prepare 6/6: coverage (anything in the source that isn't in the target yet)" 'Success'
            $null = Step-Coverage -OutFile (Join-Path $State ('customization-coverage-{0}.csv' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))) -CheckTarget -WithData
            $next = '-Phase Sync -DryRun, then -Phase Sync'
        }
        'Sync' {
            $null = Step-Sync
            if (-not $DryRun -and -not $SkipCompare) {
                $c = Step-Compare
                if (-not $c.Gate) { $script:Problems.Add('Reconciliation found differences') }
            }
            $next = if ($DryRun) { '-Phase Sync (for real)' } else { '-Phase Sync again for each true-up; -Phase Cutover on cutover day' }
        }
        'Cutover' {
            Assert-Pac
            $null = Step-Dependencies -StopOnBlocking
            Write-RunLog 'Cutover 1/6: final sync (source flows off, source in administration mode)' 'Success'
            $null = Step-Sync
            if ($script:Problems.Count -and -not $AcceptDifferences) { Stop-Run "Final sync isn't clean: $($script:Problems -join '; '). Fix and re-run -Phase Cutover." }
            Write-RunLog 'Cutover 2/6: org settings' 'Success'
            $null = Step-Settings -ApplySettings
            $s = Step-Settings
            if ($s.Differ) { Stop-Run "$($s.Differ) org setting(s) still differ after applying (see settings-compare.csv)." }
            Write-RunLog 'Cutover 3/6: reconciliation and coverage (go/no-go)' 'Success'
            $c = Step-Compare
            if (-not $c.Gate) {
                if (-not $AcceptDifferences) {
                    $cov = if ($c.Coverage.Blocking) { "$($c.Coverage.Blocking) customization(s) or table(s) in the source aren't in the target ($($c.Coverage.Report)); run -Phase Prepare and -Phase Sync to bring them over. " } else { '' }
                    Stop-Run "GO/NO-GO: NO-GO. $($cov)Reconciliation report: $($c.Report). Nothing after the final sync was changed. Fix and re-run -Phase Cutover, or accept with -AcceptDifferences."
                }
                Write-RunLog 'Differences accepted with -AcceptDifferences.' 'Warning'
            }
            else { Write-RunLog 'GO/NO-GO: GO' 'Success' }
            Write-RunLog 'Cutover 4/6: autonumber seeds' 'Success'
            $null = Step-Sync -SeedsOnly
            Write-RunLog 'Cutover 5/6: Automation solution (flows bound to connection references, imported off)' 'Success'
            Step-Deploy -Names @(Get-Cfg AutomationSolution 'MigrationAutomation') -Automation
            Write-RunLog 'Cutover 6/6: flow owners' 'Success'
            Step-Security -FlowOwners
            $next = 'Owners create connections (then -Phase FlowOwners); Microsoft relinks F&O (then -Phase VirtualTables); turn flows on; smoke test; open the target'
        }
    }
}
catch {
    # Anything unexpected: record it where support can see it (the run log and the step's own log), then stop.
    $err = $_
    $where = if ($err.InvocationInfo -and $err.InvocationInfo.ScriptLineNumber) { "line $($err.InvocationInfo.ScriptLineNumber): $("$($err.InvocationInfo.Line)".Trim())" } else { 'unknown location' }
    if ($script:Ctx.LogFile -and $script:Ctx.LogFile -ne $script:RunLog) { Write-MigLog "FAILED: $($err.Exception.Message)" 'Error' }
    Write-RunLog "FAILED: $($err.Exception.Message)" 'Error'
    Write-RunLog "Error type $($err.Exception.GetType().FullName) at $where" 'Error'
    if ($err.ScriptStackTrace) { Write-RunLog "Stack: $(($err.ScriptStackTrace -split '\r?\n' | Where-Object { $_ }) -join ' <- ')" 'Error' }
    Write-RunLog "Phase $Phase stopped. It's safe to fix the cause and run the same command again. To collect everything for troubleshooting in one file, run: .\Invoke-DataverseMigration.ps1 -Phase SupportBundle" 'Error'
    Exit-Run 1
}
if ($script:Problems.Count) {
    foreach ($p in $script:Problems) { Write-RunLog $p 'Warning' }
    Write-RunLog "Phase $Phase finished with $($script:Problems.Count) item(s) to review. Log: $script:RunLog" 'Warning'
    Exit-Run 1
}
Write-RunLog "Phase $Phase finished.$(if ($next) { " Next: $next" }) Log: $script:RunLog" 'Success'
Exit-Run 0
