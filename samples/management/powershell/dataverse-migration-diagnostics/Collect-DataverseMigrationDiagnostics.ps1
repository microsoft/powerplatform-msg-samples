#requires -Version 5.1

[CmdletBinding()]
param(
    [ValidateRange(0, 999)]
    [int]$AuthProfileIndex = 0,

    [string]$OutputDirectory,

    [string]$TenantId,

    [string]$ClientId,

    [switch]$NonInteractive,

    [switch]$SkipInventoryApi,

    [switch]$SkipRecordCounts,

    [switch]$IncludePotentialSecrets,

    [switch]$ExcludePersonalData,

    [switch]$SelfTest,

    # Checks this computer and the network instead of collecting. Writes a report to send if something fails.
    [switch]$Preflight,

    # Optional for -Preflight: also checks that this Dataverse environment is reachable.
    [string]$EnvironmentUrl
)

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
    throw "Couldn't create $zip ($($errors -join '; ')). The files are still in $src; zip that folder yourself and send it."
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

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$script:CollectorVersion = "1.4.0"
$script:ApiVersion = "v9.2"
$script:ApiBase = $null
$script:Headers = @{}
$script:LogPath = $null
$script:RequestedOutputDirectory = $OutputDirectory
$script:CollectionStatus = New-Object System.Collections.Generic.List[object]
$script:RecordCountErrors = New-Object System.Collections.Generic.List[object]
$script:RecordCountStatusOverrides = @{}
$script:EntityMetadataByLogicalName = @{}
$script:AttributeMetadataCache = @{}
$script:OutputDirectory = $null

function Write-Status {
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet("Info", "Success", "Warning", "Error")]
        [string]$Level = "Info"
    )

    $color = switch ($Level) {
        "Success" { "Green" }
        "Warning" { "Yellow" }
        "Error" { "Red" }
        default { "Cyan" }
    }

    Write-Host $Message -ForegroundColor $color

    if ($script:LogPath) {
        $line = "{0:u} [{1}] {2}" -f (Get-Date), $Level.ToUpperInvariant(), $Message
        [System.IO.File]::AppendAllText(
            $script:LogPath,
            $line + [Environment]::NewLine,
            (New-Object System.Text.UTF8Encoding($false))
        )
    }
}

function Add-CollectionStatus {
    param(
        [Parameter(Mandatory)]
        [string]$Collector,

        [Parameter(Mandatory)]
        [ValidateSet("Success", "Warning", "Failed", "Skipped")]
        [string]$Status,

        [string]$Message = "",

        [long]$DurationMs = 0
    )

    [void]$script:CollectionStatus.Add([pscustomobject][ordered]@{
        Collector  = $Collector
        Status     = $Status
        Message    = $Message
        DurationMs = $DurationMs
    })
}

function Invoke-Collector {
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [scriptblock]$Action,

        [switch]$Required
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $result = & $Action
        $stopwatch.Stop()
        Add-CollectionStatus -Collector $Name -Status "Success" -DurationMs $stopwatch.ElapsedMilliseconds
        return $result
    }
    catch {
        $stopwatch.Stop()
        $message = $_.Exception.Message
        Add-CollectionStatus -Collector $Name -Status "Failed" -Message $message -DurationMs $stopwatch.ElapsedMilliseconds
        Write-Status "  Could not collect $Name`: $message" "Warning"

        if ($Required) {
            throw
        }

        return $null
    }
}

function Write-Utf8Text {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [AllowEmptyString()]
        [string]$Content
    )

    [System.IO.File]::WriteAllText(
        $Path,
        $Content,
        (New-Object System.Text.UTF8Encoding($false))
    )
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        $Value,

        [int]$Depth = 30
    )

    $json = ConvertTo-Json -InputObject $Value -Depth $Depth
    Write-Utf8Text -Path $Path -Content $json
}

function Convert-CellValue {
    param($Value)

    if ($null -eq $Value) {
        return ""
    }

    if ($Value -is [string] -or
        $Value -is [char] -or
        $Value -is [bool] -or
        $Value -is [byte] -or
        $Value -is [int16] -or
        $Value -is [int32] -or
        $Value -is [int64] -or
        $Value -is [decimal] -or
        $Value -is [double] -or
        $Value -is [single] -or
        $Value -is [guid] -or
        $Value -is [datetime]) {
        return [string]$Value
    }

    return (ConvertTo-Json -InputObject $Value -Depth 12 -Compress)
}

function Write-CsvFile {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$Rows,

        [Parameter(Mandatory)]
        [string[]]$Columns
    )

    if ($null -eq $Rows) {
        $Rows = @()
    }

    $normalized = New-Object System.Collections.Generic.List[object]

    foreach ($row in @($Rows)) {
        $record = [ordered]@{}
        foreach ($column in $Columns) {
            $property = $row.PSObject.Properties[$column]
            $record[$column] = if ($property) { Convert-CellValue $property.Value } else { "" }
        }
        [void]$normalized.Add([pscustomobject]$record)
    }

    if ($normalized.Count -eq 0) {
        $header = ($Columns | ForEach-Object { '"' + ($_ -replace '"', '""') + '"' }) -join ","
        Write-Utf8Text -Path $Path -Content ($header + [Environment]::NewLine)
        return
    }

    $tempPath = "$Path.tmp"
    $normalized | Export-Csv -LiteralPath $tempPath -NoTypeInformation -Encoding UTF8
    $content = [System.IO.File]::ReadAllText($tempPath)
    Write-Utf8Text -Path $Path -Content $content
    Remove-Item -LiteralPath $tempPath -Force
}

function Convert-ToSafeFileName {
    param(
        [string]$Value,
        [string]$Fallback = "Dataverse"
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $Fallback
    }

    $safe = $Value
    foreach ($character in [System.IO.Path]::GetInvalidFileNameChars()) {
        $safe = $safe.Replace([string]$character, "-")
    }
    $safe = ($safe -replace "\s+", "-") -replace "-{2,}", "-"
    $safe = $safe.Trim(" ", ".", "-")

    if ([string]::IsNullOrWhiteSpace($safe)) {
        return $Fallback
    }

    if ($safe.Length -gt 60) {
        $safe = $safe.Substring(0, 60).TrimEnd("-")
    }

    return $safe
}

function Get-LabelText {
    param($Label)

    if ($null -eq $Label) {
        return ""
    }

    if ($Label.UserLocalizedLabel -and $Label.UserLocalizedLabel.Label) {
        return [string]$Label.UserLocalizedLabel.Label
    }

    if ($Label.LocalizedLabels) {
        $first = @($Label.LocalizedLabels | Where-Object { $_.Label } | Select-Object -First 1)
        if ($first.Count -gt 0) {
            return [string]$first[0].Label
        }
    }

    return ""
}

function Get-PropertyValue {
    param(
        $Object,
        [Parameter(Mandatory)]
        [string]$Name,
        $Default = $null
    )

    if ($null -eq $Object) {
        return $Default
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }

    return $Default
}

function Invoke-PacCommand {
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [switch]$Sensitive
    )

    $output = & pac @Arguments 2>&1 | Out-String
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        $safeCommand = "pac " + ($Arguments -join " ")
        $safeOutput = $output.Trim()
        if ($Sensitive) {
            $safeCommand = "pac <sensitive command>"
            $safeOutput = "Sensitive command output was intentionally omitted."
        }
        throw "$safeCommand failed with exit code $exitCode. $safeOutput"
    }

    return $output.Trim()
}

function Get-PacAuthContext {
    $json = Invoke-PacCommand -Arguments @("auth", "who", "--json")
    try {
        $rows = @($json | ConvertFrom-Json)
    }
    catch {
        throw "PAC CLI returned authentication context that couldn't be read as JSON."
    }

    $values = @{}
    foreach ($row in $rows) {
        $key = ([string](Get-PropertyValue -Object $row -Name "Key")).Trim().TrimEnd(":")
        if ($key) {
            $values[$key] = Get-PropertyValue -Object $row -Name "Value"
        }
    }

    return [pscustomobject]@{
        TenantId     = [string]$values["Tenant Id"]
        User         = [string]$values["User"]
        Cloud        = [string]$values["Cloud"]
        EnvironmentId = [string]$values["Environment Id"]
    }
}

function ConvertTo-TenantGuid {
    param(
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    $parsed = [guid]::Empty
    if ([guid]::TryParse($Value.Trim(), [ref]$parsed)) {
        return $parsed.ToString("D")
    }

    return $null
}

function Get-TenantIdFromAuthenticationHeader {
    param(
        [AllowNull()]
        [string[]]$HeaderValues
    )

    $header = (@($HeaderValues) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ","
    if ([string]::IsNullOrWhiteSpace($header)) {
        return $null
    }

    $guidPattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    $loginHostPattern = "(?:login\.microsoftonline\.com|login\.windows\.net|sts\.windows\.net|login\.microsoftonline\.us|login\.chinacloudapi\.cn)"
    $match = [regex]::Match(
        $header,
        "(?i)https://$loginHostPattern/(?<tenant>$guidPattern)(?:/|`"|')"
    )
    if (-not $match.Success) {
        $match = [regex]::Match(
            $header,
            "(?i)(?:realm|tenant|tenant_id)\s*=\s*[`"']?(?<tenant>$guidPattern)"
        )
    }

    if ($match.Success) {
        return ConvertTo-TenantGuid -Value $match.Groups["tenant"].Value
    }

    return $null
}

function Get-TenantIdFromDataverseChallenge {
    param(
        [Parameter(Mandatory)]
        [string]$OrgUrl
    )

    $challengeUri = $OrgUrl.TrimEnd("/") + "/api/data/v9.2/WhoAmI"
    try {
        $null = Invoke-WebRequest `
            -Uri $challengeUri `
            -Method Get `
            -UseBasicParsing `
            -ErrorAction Stop
    }
    catch {
        $headers = $null
        try {
            $headers = $_.Exception.Response.Headers
        }
        catch {
        }

        if ($null -eq $headers) {
            return $null
        }

        $headerValues = @()
        try {
            $headerValues = @($headers.GetValues("WWW-Authenticate"))
        }
        catch {
            try {
                $values = $null
                if ($headers.TryGetValues("WWW-Authenticate", [ref]$values)) {
                    $headerValues = @($values)
                }
            }
            catch {
                try {
                    $headerValues = @($headers["WWW-Authenticate"])
                }
                catch {
                }
            }
        }

        return Get-TenantIdFromAuthenticationHeader -HeaderValues $headerValues
    }

    return $null
}

function Resolve-DataverseTenantId {
    param(
        [string]$ExplicitTenantId,

        [string]$PacTenantId,

        [Parameter(Mandatory)]
        [string]$OrgUrl,

        [switch]$DisablePrompt
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitTenantId)) {
        $validated = ConvertTo-TenantGuid -Value $ExplicitTenantId
        if (-not $validated) {
            throw "The -TenantId value must be a valid Microsoft Entra tenant GUID."
        }
        return [pscustomobject]@{ TenantId = $validated; Source = "command line" }
    }

    if (-not [string]::IsNullOrWhiteSpace($PacTenantId)) {
        $validated = ConvertTo-TenantGuid -Value $PacTenantId
        if ($validated) {
            return [pscustomobject]@{ TenantId = $validated; Source = "PAC profile" }
        }
        Write-Status "  PAC returned a tenant value that is not a GUID; trying Dataverse discovery." "Warning"
    }

    Write-Status "  PAC did not return a tenant ID. Discovering it from the Dataverse authentication challenge..." "Info"
    $discovered = Get-TenantIdFromDataverseChallenge -OrgUrl $OrgUrl
    if ($discovered) {
        return [pscustomobject]@{ TenantId = $discovered; Source = "Dataverse challenge" }
    }

    if (-not $DisablePrompt) {
        while ($true) {
            Write-Host ""
            $entered = Read-Host "Enter the Microsoft Entra tenant ID (GUID), or press Enter to use organization discovery during sign-in"
            if ([string]::IsNullOrWhiteSpace($entered)) {
                break
            }

            $validated = ConvertTo-TenantGuid -Value $entered
            if ($validated) {
                return [pscustomobject]@{ TenantId = $validated; Source = "customer input" }
            }

            Write-Status "  That value is not a valid tenant GUID. Try again or press Enter to continue." "Warning"
        }
    }

    return [pscustomobject]@{ TenantId = "organizations"; Source = "organizations sign-in fallback" }
}

function Get-OAuthErrorPayload {
    param($ErrorRecord)

    $content = [string](Get-PropertyValue -Object $ErrorRecord -Name "ErrorDetails")
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        $content = [string]$ErrorRecord.ErrorDetails.Message
    }

    if ([string]::IsNullOrWhiteSpace($content)) {
        try {
            $stream = $ErrorRecord.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            try {
                $content = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
            }
        }
        catch {
        }
    }

    if ([string]::IsNullOrWhiteSpace($content)) {
        return $null
    }

    try {
        return $content | ConvertFrom-Json
    }
    catch {
        return $null
    }
}

function Get-DataverseAccessTokenByDeviceCode {
    param(
        [Parameter(Mandatory)]
        [string]$OrgUrl,

        [Parameter(Mandatory)]
        [string]$TenantId,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [string]$CloudInstance = "Public",

        [string]$ExpectedUser
    )

    $loginHost = switch ($CloudInstance) {
        "China" { "https://login.chinacloudapi.cn" }
        "UsGov" { "https://login.microsoftonline.us" }
        "UsGovHigh" { "https://login.microsoftonline.us" }
        "UsGovDod" { "https://login.microsoftonline.us" }
        default { "https://login.microsoftonline.com" }
    }

    $tenant = if ([string]::IsNullOrWhiteSpace($TenantId)) { "organizations" } else { $TenantId }
    $scope = $OrgUrl.TrimEnd("/") + "/user_impersonation openid profile offline_access"
    $deviceCode = Invoke-RestMethod `
        -Uri "$loginHost/$tenant/oauth2/v2.0/devicecode" `
        -Method Post `
        -ContentType "application/x-www-form-urlencoded" `
        -Body @{
            client_id = $ClientId
            scope     = $scope
        } `
        -ErrorAction Stop

    Write-Host ""
    Write-Status "Dataverse sign-in is required once for this diagnostic run." "Warning"
    if (-not [string]::IsNullOrWhiteSpace($ExpectedUser)) {
        Write-Host "  Use the same account as the PAC profile: $ExpectedUser"
    }
    Write-Host "  Open: $($deviceCode.verification_uri)"
    Write-Host "  Enter code: $($deviceCode.user_code)" -ForegroundColor Yellow
    Write-Host ""

    try {
        Start-Process $deviceCode.verification_uri | Out-Null
    }
    catch {
        Write-Status "  The browser couldn't be opened automatically. Use the URL shown above." "Warning"
    }

    $interval = [Math]::Max(5, [int]$deviceCode.interval)
    $deadline = (Get-Date).AddSeconds([int]$deviceCode.expires_in)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $interval
        try {
            $tokenResponse = Invoke-RestMethod `
                -Uri "$loginHost/$tenant/oauth2/v2.0/token" `
                -Method Post `
                -ContentType "application/x-www-form-urlencoded" `
                -Body @{
                    grant_type = "urn:ietf:params:oauth:grant-type:device_code"
                    client_id  = $ClientId
                    device_code = $deviceCode.device_code
                } `
                -ErrorAction Stop

            if ($tokenResponse.access_token) {
                return [string]$tokenResponse.access_token
            }
        }
        catch {
            $oauthError = Get-OAuthErrorPayload $_
            $errorCode = [string](Get-PropertyValue -Object $oauthError -Name "error")
            switch ($errorCode) {
                "authorization_pending" { continue }
                "slow_down" {
                    $interval += 5
                    continue
                }
                "authorization_declined" { throw "Dataverse sign-in was declined." }
                "expired_token" { throw "The Dataverse sign-in code expired. Run the collector again." }
                default { throw }
            }
        }
    }

    throw "The Dataverse sign-in code expired. Run the collector again."
}

function Get-DataverseAccessToken {
    param(
        [Parameter(Mandatory)]
        [string]$OrgUrl,

        [string]$TenantIdOverride,

        [string]$ClientIdOverride
    )

    $context = Get-PacAuthContext
    $resolvedTenant = Resolve-DataverseTenantId `
        -ExplicitTenantId $TenantIdOverride `
        -PacTenantId $context.TenantId `
        -OrgUrl $OrgUrl `
        -DisablePrompt:$NonInteractive
    Write-Status "  Tenant authority: $($resolvedTenant.TenantId) ($($resolvedTenant.Source))" "Success"

    $cloudInstance = switch -Regex ($context.Cloud) {
        "^(0|Public)$" { "Public" }
        "^(1|UsGov)$" { "UsGov" }
        "^(2|UsGovHigh)$" { "UsGovHigh" }
        "^(3|UsGovDod)$" { "UsGovDod" }
        "^(4|China)$" { "China" }
        default { "Public" }
    }
    $powerPlatformCliClientId = "9cee029c-6210-4654-90bb-17e6e9d36617"
    $oauthClientId = if ([string]::IsNullOrWhiteSpace($ClientIdOverride)) {
        $powerPlatformCliClientId
    }
    else {
        $validatedClientId = ConvertTo-TenantGuid -Value $ClientIdOverride
        if (-not $validatedClientId) {
            throw "The -ClientId value must be a valid Microsoft Entra application (client) GUID."
        }
        $validatedClientId
    }
    $clientSource = if ([string]::IsNullOrWhiteSpace($ClientIdOverride)) {
        "Power Platform CLI first-party client"
    }
    else {
        "customer-supplied app registration"
    }
    Write-Status "  OAuth public client: $oauthClientId ($clientSource)" "Success"

    return Get-DataverseAccessTokenByDeviceCode `
        -OrgUrl $OrgUrl `
        -TenantId $resolvedTenant.TenantId `
        -ClientId $oauthClientId `
        -CloudInstance $cloudInstance `
        -ExpectedUser $context.User
}

function Select-PacEnvironment {
    if (-not (Get-Command "pac" -ErrorAction SilentlyContinue)) {
        throw "Microsoft Power Platform CLI (pac) was not found. Install it from https://aka.ms/PowerAppsCLI and create an auth profile."
    }

    Write-Host ""
    Write-Status "Available PAC authentication profiles" "Info"
    $listOutput = Invoke-PacCommand -Arguments @("auth", "list")
    Write-Host $listOutput
    Write-Host ""

    if ($AuthProfileIndex -gt 0) {
        Write-Status "Selecting PAC profile index $AuthProfileIndex..." "Info"
        [void](Invoke-PacCommand -Arguments @("auth", "select", "--index", [string]$AuthProfileIndex))
    }
    elseif (-not $NonInteractive) {
        $selection = Read-Host "Press Enter to use the active (*) profile, or type a profile index"
        if (-not [string]::IsNullOrWhiteSpace($selection)) {
            $parsedIndex = 0
            if (-not [int]::TryParse($selection, [ref]$parsedIndex) -or $parsedIndex -lt 1) {
                throw "The PAC profile index must be a positive number."
            }
            [void](Invoke-PacCommand -Arguments @("auth", "select", "--index", [string]$parsedIndex))
        }
    }

    $environmentJson = Invoke-PacCommand -Arguments @("env", "who", "--json")
    try {
        $environment = $environmentJson | ConvertFrom-Json
    }
    catch {
        throw "PAC CLI returned environment information that could not be read as JSON. Update PAC CLI and try again."
    }

    $orgUrl = [string](Get-PropertyValue -Object $environment -Name "OrgUrl")
    if ([string]::IsNullOrWhiteSpace($orgUrl)) {
        throw "The selected PAC profile doesn't have a Dataverse organization. Run 'pac auth update --index <index> --environment <org-url>' and try again."
    }

    return $environment
}

function Get-HttpStatusCode {
    param($ErrorRecord)

    try {
        $statusCode = $ErrorRecord.Exception.Response.StatusCode
        if ($statusCode -is [int]) {
            return [int]$statusCode
        }
        if ($statusCode.PSObject.Properties["value__"]) {
            return [int]$statusCode.value__
        }
        return [int]$statusCode
    }
    catch {
        return 0
    }
}

function Get-DataverseErrorMessage {
    param($ErrorRecord)

    $content = if ($ErrorRecord.ErrorDetails) { [string]$ErrorRecord.ErrorDetails.Message } else { "" }
    if ([string]::IsNullOrWhiteSpace($content)) {
        try {
            $stream = $ErrorRecord.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            try {
                $content = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
            }
        }
        catch {
        }
    }

    if ([string]::IsNullOrWhiteSpace($content)) {
        return ""
    }

    try {
        $payload = $content | ConvertFrom-Json
        $errorObject = Get-PropertyValue -Object $payload -Name "error"
        $message = Get-PropertyValue -Object $errorObject -Name "message"
        if ($message) {
            return [string]$message
        }
    }
    catch {
    }

    return $content.Trim()
}

function Invoke-DataverseRequest {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [int]$MaxAttempts = 5
    )

    $uri = if ($Path -match "^https://") { $Path } else { $script:ApiBase + $Path.TrimStart("/") }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $parameters = @{
                Uri         = $uri
                Method      = "Get"
                Headers     = $script:Headers
                ErrorAction = "Stop"
            }

            return Invoke-RestMethod @parameters
        }
        catch {
            $statusCode = Get-HttpStatusCode $_
            $retryable = $statusCode -in @(429, 502, 503, 504)
            if (-not $retryable -or $attempt -eq $MaxAttempts) {
                $serviceMessage = Get-DataverseErrorMessage $_
                if ($serviceMessage) {
                    throw "Dataverse returned HTTP $statusCode for '$Path': $serviceMessage"
                }
                throw
            }

            $delay = [Math]::Min(30, [Math]::Pow(2, $attempt))
            try {
                $retryAfter = $_.Exception.Response.Headers["Retry-After"]
                if ($retryAfter) {
                    $delay = [Math]::Min(60, [int]$retryAfter)
                }
            }
            catch {
            }

            Write-Status "  Dataverse returned HTTP $statusCode. Retrying in $delay seconds..." "Warning"
            Start-Sleep -Seconds $delay
        }
    }
}

function Get-DataverseCollection {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $items = New-Object System.Collections.Generic.List[object]
    $nextLink = $Path

    while (-not [string]::IsNullOrWhiteSpace($nextLink)) {
        $response = Invoke-DataverseRequest -Path $nextLink
        $value = Get-PropertyValue -Object $response -Name "value"

        if ($null -ne $value) {
            foreach ($item in @($value)) {
                [void]$items.Add($item)
            }
        }

        $next = Get-PropertyValue -Object $response -Name "@odata.nextLink"
        $nextLink = if ($next) { [string]$next } else { $null }
    }

    return $items.ToArray()
}

function Get-EntityAttributeMetadata {
    param(
        [Parameter(Mandatory)]
        [string]$LogicalName
    )

    if ($script:AttributeMetadataCache.ContainsKey($LogicalName)) {
        return @($script:AttributeMetadataCache[$LogicalName])
    }

    $escaped = $LogicalName.Replace("'", "''")
    $path = "EntityDefinitions(LogicalName='$escaped')/Attributes?`$select=LogicalName,AttributeType"
    $attributes = @(Get-DataverseCollection -Path $path)
    $script:AttributeMetadataCache[$LogicalName] = $attributes
    return $attributes
}

function Get-SafeEntityRows {
    param(
        [Parameter(Mandatory)]
        [string]$LogicalName,

        [Parameter(Mandatory)]
        [string[]]$PreferredColumns,

        [string]$Filter
    )

    if (-not $script:EntityMetadataByLogicalName.ContainsKey($LogicalName)) {
        return @()
    }

    $entity = $script:EntityMetadataByLogicalName[$LogicalName]
    $entitySetName = [string](Get-PropertyValue -Object $entity -Name "EntitySetName")
    if ([string]::IsNullOrWhiteSpace($entitySetName)) {
        return @()
    }

    $attributes = @(Get-EntityAttributeMetadata -LogicalName $LogicalName)
    $attributeNames = @{}
    foreach ($attribute in $attributes) {
        $name = [string](Get-PropertyValue -Object $attribute -Name "LogicalName")
        if ($name) {
            $attributeNames[$name.ToLowerInvariant()] = $true
        }
    }

    $columns = New-Object System.Collections.Generic.List[string]
    foreach ($column in $PreferredColumns) {
        $lookupMatch = [regex]::Match($column, "^_(.+)_value$")
        $baseName = if ($lookupMatch.Success) { $lookupMatch.Groups[1].Value } else { $column }
        if ($attributeNames.ContainsKey($baseName.ToLowerInvariant())) {
            [void]$columns.Add($column)
        }
    }

    if ($columns.Count -eq 0) {
        return @()
    }

    $path = $entitySetName + "?`$select=" + ($columns -join ",")
    if (-not [string]::IsNullOrWhiteSpace($Filter)) {
        $path += "&`$filter=" + $Filter
    }

    return @(Get-DataverseCollection -Path $path)
}

function Get-EnvironmentVariableTypeName {
    param($Type)

    switch ([int]$Type) {
        100000000 { "String" }
        100000001 { "Number" }
        100000002 { "Boolean" }
        100000003 { "JSON" }
        100000004 { "Data source" }
        100000005 { "Secret" }
        default { "Unknown ($Type)" }
    }
}

function Protect-EnvironmentVariableValue {
    param(
        [string]$Name,
        $Type,
        $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrEmpty([string]$Value)) {
        return ""
    }

    if ([int]$Type -eq 100000005) {
        return "[SECRET VALUE NOT EXPORTED]"
    }

    $looksSensitive = $Name -match "(?i)(secret|password|passwd|pwd|token|api.?key|client.?key|credential|connection.?string|sas)"
    if ($looksSensitive -and -not $IncludePotentialSecrets) {
        return "[REDACTED - use -IncludePotentialSecrets only after customer review]"
    }

    return [string]$Value
}

function Get-EntityMetadata {
    $select = @(
        "MetadataId",
        "LogicalName",
        "SchemaName",
        "EntitySetName",
        "DisplayName",
        "Description",
        "IsCustomEntity",
        "IsManaged",
        "IsActivity",
        "IsIntersect",
        "IsPrivate",
        "OwnershipType",
        "PrimaryIdAttribute",
        "PrimaryNameAttribute",
        "DataProviderId",
        "DataSourceId",
        "ExternalName",
        "ExternalCollectionName"
    ) -join ","

    $rawMetadata = @(Get-DataverseCollection -Path ("EntityDefinitions?`$select=" + $select))
    foreach ($entity in $rawMetadata) {
        $logicalName = [string](Get-PropertyValue -Object $entity -Name "LogicalName")
        if ($logicalName) {
            $script:EntityMetadataByLogicalName[$logicalName] = $entity
        }
    }

    return $rawMetadata
}

function Test-IsVirtualEntityMetadata {
    param($Entity)

    $dataProviderId = [string](Get-PropertyValue -Object $Entity -Name "DataProviderId")
    $dataSourceId = [string](Get-PropertyValue -Object $Entity -Name "DataSourceId")
    return -not [string]::IsNullOrWhiteSpace($dataProviderId) -or
        -not [string]::IsNullOrWhiteSpace($dataSourceId)
}

function Convert-EntityMetadataRows {
    param(
        [Parameter(Mandatory)]
        [object[]]$Metadata,

        [hashtable]$RecordCounts = @{}
    )

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($entity in $Metadata) {
        $logicalName = [string](Get-PropertyValue -Object $entity -Name "LogicalName")
        $isVirtual = Test-IsVirtualEntityMetadata $entity
        $count = $null
        $countStatus = if ($SkipRecordCounts) { "Skipped" } elseif ($isVirtual) { "Not applicable - virtual table" } else { "Unavailable" }

        if ($RecordCounts.ContainsKey($logicalName)) {
            $count = $RecordCounts[$logicalName]
            $countStatus = if ($script:RecordCountStatusOverrides.ContainsKey($logicalName)) {
                $script:RecordCountStatusOverrides[$logicalName]
            }
            else {
                "Snapshot within last 24 hours"
            }
        }

        [void]$rows.Add([pscustomobject][ordered]@{
            DisplayName          = Get-LabelText (Get-PropertyValue -Object $entity -Name "DisplayName")
            LogicalName          = $logicalName
            SchemaName           = Get-PropertyValue -Object $entity -Name "SchemaName"
            EntitySetName        = Get-PropertyValue -Object $entity -Name "EntitySetName"
            MetadataId           = Get-PropertyValue -Object $entity -Name "MetadataId"
            RecordCount          = $count
            RecordCountStatus    = $countStatus
            IsCustomEntity       = Get-PropertyValue -Object $entity -Name "IsCustomEntity"
            IsManaged            = Get-PropertyValue -Object $entity -Name "IsManaged"
            IsVirtualEntity      = $isVirtual
            IsActivity           = Get-PropertyValue -Object $entity -Name "IsActivity"
            IsIntersect          = Get-PropertyValue -Object $entity -Name "IsIntersect"
            IsPrivate            = Get-PropertyValue -Object $entity -Name "IsPrivate"
            OwnershipType        = Get-PropertyValue -Object $entity -Name "OwnershipType"
            PrimaryIdAttribute   = Get-PropertyValue -Object $entity -Name "PrimaryIdAttribute"
            PrimaryNameAttribute = Get-PropertyValue -Object $entity -Name "PrimaryNameAttribute"
            DataProviderId        = Get-PropertyValue -Object $entity -Name "DataProviderId"
            DataSourceId          = Get-PropertyValue -Object $entity -Name "DataSourceId"
            ExternalName          = Get-PropertyValue -Object $entity -Name "ExternalName"
            ExternalCollectionName = Get-PropertyValue -Object $entity -Name "ExternalCollectionName"
        })
    }

    return $rows.ToArray()
}

function Get-FetchXmlRecordCounts {
    param(
        [Parameter(Mandatory)]
        [object[]]$EntityMetadata
    )

    $counts = @{}
    $eligible = @(
        $EntityMetadata |
            Where-Object {
                -not (Test-IsVirtualEntityMetadata $_) -and
                (Get-PropertyValue -Object $_ -Name "IsPrivate" -Default $false) -ne $true -and
                -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue -Object $_ -Name "EntitySetName")) -and
                -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue -Object $_ -Name "PrimaryIdAttribute"))
            }
    )

    $processed = 0
    foreach ($entity in $eligible) {
        $logicalName = [string](Get-PropertyValue -Object $entity -Name "LogicalName")
        $entitySetName = [string](Get-PropertyValue -Object $entity -Name "EntitySetName")
        $primaryId = [string](Get-PropertyValue -Object $entity -Name "PrimaryIdAttribute")
        $fetchXml = "<fetch aggregate='true'><entity name='$logicalName'><attribute name='$primaryId' alias='recordcount' aggregate='count'/></entity></fetch>"
        $path = $entitySetName + "?fetchXml=" + [System.Uri]::EscapeDataString($fetchXml)

        try {
            $response = Invoke-DataverseRequest -Path $path
            $row = @(Get-PropertyValue -Object $response -Name "value" -Default @()) | Select-Object -First 1
            $recordCount = [long](Get-PropertyValue -Object $row -Name "recordcount" -Default 0)
            $counts[$logicalName] = $recordCount
            $script:RecordCountStatusOverrides[$logicalName] = "Exact FetchXML aggregate"
        }
        catch {
            $message = [string]$_.Exception.Message
            if ($message -match "(?i)(AggregateQueryRecordLimit|aggregate query record limit|0x8004E023)") {
                $counts[$logicalName] = 50000
                $script:RecordCountStatusOverrides[$logicalName] = "At least 50,000 (aggregate limit reached)"
            }
            else {
                $message = [regex]::Replace(
                    $message,
                    "^Dataverse returned HTTP \d+ for '.*?':\s*",
                    ""
                )
                if ($message.Length -gt 500) {
                    $message = $message.Substring(0, 500) + "..."
                }
                [void]$script:RecordCountErrors.Add([pscustomobject]@{
                    LogicalName = $logicalName
                    Reason      = $message
                })
            }
        }

        $processed++
        if (($processed % 100) -eq 0) {
            Write-Status "  Counted $processed of $($eligible.Count) readable table definitions..." "Info"
        }
    }

    return $counts
}

function Get-RecordCountSnapshot {
    param(
        [Parameter(Mandatory)]
        [object[]]$EntityMetadata
    )

    $counts = @{}
    $logicalNames = @(
        $EntityMetadata |
            Where-Object {
                -not (Test-IsVirtualEntityMetadata $_) -and
                (Get-PropertyValue -Object $_ -Name "IsPrivate" -Default $false) -ne $true -and
                -not [string]::IsNullOrWhiteSpace([string](Get-PropertyValue -Object $_ -Name "EntitySetName"))
            } |
            ForEach-Object { [string](Get-PropertyValue -Object $_ -Name "LogicalName") } |
            Where-Object { $_ } |
            Sort-Object -Unique
    )

    $probeNames = @($logicalNames | Where-Object { $_ -in @("solution", "systemuser") })
    if ($probeNames.Count -gt 0) {
        try {
            $probeJson = ConvertTo-Json -InputObject $probeNames -Compress
            $probePath = "RetrieveTotalRecordCount(EntityNames=@p1)?@p1=" + [System.Uri]::EscapeDataString($probeJson)
            $probeResponse = Invoke-DataverseRequest -Path $probePath
            $probeCollection = Get-PropertyValue -Object $probeResponse -Name "EntityRecordCountCollection"
            $probeValues = @(Get-PropertyValue -Object $probeCollection -Name "Values")
            $positiveProbe = @($probeValues | Where-Object { [long]$_ -gt 0 }).Count -gt 0
            if (-not $positiveProbe) {
                Write-Status "  Snapshot counts are unpopulated; using exact FetchXML aggregates instead." "Warning"
                Add-CollectionStatus -Collector "Record count snapshot quality" -Status "Success" -Message "Snapshot probe returned zero for solution/systemuser; exact FetchXML fallback used."
                return Get-FetchXmlRecordCounts -EntityMetadata $EntityMetadata
            }
        }
        catch {
            Write-Status "  Snapshot count probe failed; using exact FetchXML aggregates instead." "Warning"
            Add-CollectionStatus -Collector "Record count snapshot quality" -Status "Success" -Message "Snapshot probe failed; exact FetchXML fallback used."
            return Get-FetchXmlRecordCounts -EntityMetadata $EntityMetadata
        }
    }

    $processBatch = $null
    $processBatch = {
        param([string[]]$Batch)

        if ($Batch.Count -eq 0) {
            return
        }

        $json = ConvertTo-Json -InputObject $batch -Compress
        $encoded = [System.Uri]::EscapeDataString($json)
        $path = "RetrieveTotalRecordCount(EntityNames=@p1)?@p1=$encoded"

        try {
            $response = Invoke-DataverseRequest -Path $path
            $collection = Get-PropertyValue -Object $response -Name "EntityRecordCountCollection"
            $keys = @(Get-PropertyValue -Object $collection -Name "Keys")
            $values = @(Get-PropertyValue -Object $collection -Name "Values")

            for ($index = 0; $index -lt $keys.Count; $index++) {
                $counts[[string]($keys[$index])] = [long]($values[$index])
            }
        }
        catch {
            if ($Batch.Count -gt 1) {
                $midpoint = [int][Math]::Floor($Batch.Count / 2)
                $left = @($Batch[0..($midpoint - 1)])
                $right = @($Batch[$midpoint..($Batch.Count - 1)])
                & $processBatch $left
                & $processBatch $right
            }
            else {
                $message = [string]$_.Exception.Message
                $message = [regex]::Replace(
                    $message,
                    "^Dataverse returned HTTP \d+ for '.*?':\s*",
                    ""
                )
                if ($message.Length -gt 500) {
                    $message = $message.Substring(0, 500) + "..."
                }
                [void]$script:RecordCountErrors.Add([pscustomobject]@{
                    LogicalName = $Batch[0]
                    Reason      = $message
                })
            }
        }
    }

    $batchSize = 40
    for ($offset = 0; $offset -lt $logicalNames.Count; $offset += $batchSize) {
        $last = [Math]::Min($offset + $batchSize - 1, $logicalNames.Count - 1)
        [string[]]$batch = @($logicalNames[$offset..$last])
        & $processBatch $batch
    }

    if ($script:RecordCountErrors.Count -gt 0) {
        $message = "$($script:RecordCountErrors.Count) table(s) were not readable and have no count."
        Add-CollectionStatus -Collector "Individual table record counts" -Status "Warning" -Message $message
        Write-Status "  $message Details are in record-count-errors.csv." "Warning"
    }

    return $counts
}

function Get-CustomColumnRows {
    $path = "EntityDefinitions?`$select=LogicalName&`$expand=Attributes(" +
        "`$select=MetadataId,LogicalName,SchemaName,DisplayName,AttributeType,AttributeTypeName,IsCustomAttribute,IsManaged,RequiredLevel,AutoNumberFormat,ExternalName,IsSecured,SourceType,IsValidForCreate,IsValidForRead,IsValidForUpdate;" +
        "`$filter=IsCustomAttribute eq true)"

    $entities = @(Get-DataverseCollection -Path $path)
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($entity in $entities) {
        $entityLogicalName = [string](Get-PropertyValue -Object $entity -Name "LogicalName")
        foreach ($attribute in @(Get-PropertyValue -Object $entity -Name "Attributes" -Default @())) {
            if (-not [bool](Get-PropertyValue -Object $attribute -Name "IsCustomAttribute" -Default $false)) {
                continue
            }

            $attributeTypeName = Get-PropertyValue -Object (Get-PropertyValue -Object $attribute -Name "AttributeTypeName") -Name "Value"
            $requiredLevel = Get-PropertyValue -Object (Get-PropertyValue -Object $attribute -Name "RequiredLevel") -Name "Value"
            [void]$rows.Add([pscustomobject][ordered]@{
                TableLogicalName  = $entityLogicalName
                DisplayName       = Get-LabelText (Get-PropertyValue -Object $attribute -Name "DisplayName")
                LogicalName       = Get-PropertyValue -Object $attribute -Name "LogicalName"
                SchemaName        = Get-PropertyValue -Object $attribute -Name "SchemaName"
                MetadataId        = Get-PropertyValue -Object $attribute -Name "MetadataId"
                AttributeType     = Get-PropertyValue -Object $attribute -Name "AttributeType"
                AttributeTypeName = $attributeTypeName
                RequiredLevel     = $requiredLevel
                AutoNumberFormat  = Get-PropertyValue -Object $attribute -Name "AutoNumberFormat"
                ExternalName      = Get-PropertyValue -Object $attribute -Name "ExternalName"
                IsSecured         = Get-PropertyValue -Object $attribute -Name "IsSecured"
                SourceType        = Get-PropertyValue -Object $attribute -Name "SourceType"
                IsValidForCreate  = Get-PropertyValue -Object $attribute -Name "IsValidForCreate"
                IsValidForRead    = Get-PropertyValue -Object $attribute -Name "IsValidForRead"
                IsValidForUpdate  = Get-PropertyValue -Object $attribute -Name "IsValidForUpdate"
                IsManaged         = Get-PropertyValue -Object $attribute -Name "IsManaged"
            })
        }
    }

    return $rows.ToArray()
}

function Get-CustomRelationshipRows {
    $path = "RelationshipDefinitions?`$select=MetadataId,SchemaName,RelationshipType,IsCustomRelationship,IsManaged,IntroducedVersion&`$filter=IsCustomRelationship eq true"
    $relationships = @(Get-DataverseCollection -Path $path)
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($relationship in $relationships) {
        [void]$rows.Add([pscustomobject][ordered]@{
            SchemaName           = Get-PropertyValue -Object $relationship -Name "SchemaName"
            MetadataId           = Get-PropertyValue -Object $relationship -Name "MetadataId"
            RelationshipType     = Get-PropertyValue -Object $relationship -Name "RelationshipType"
            IsCustomRelationship = Get-PropertyValue -Object $relationship -Name "IsCustomRelationship"
            IsManaged            = Get-PropertyValue -Object $relationship -Name "IsManaged"
            IntroducedVersion    = Get-PropertyValue -Object $relationship -Name "IntroducedVersion"
        })
    }

    return $rows.ToArray()
}

function Get-AlternateKeyRows {
    $path = "EntityDefinitions?`$select=LogicalName&`$expand=Keys(" +
        "`$select=MetadataId,LogicalName,SchemaName,DisplayName,KeyAttributes,EntityKeyIndexStatus,IsManaged)"
    $entities = @(Get-DataverseCollection -Path $path)
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($entity in $entities) {
        $entityLogicalName = [string](Get-PropertyValue -Object $entity -Name "LogicalName")
        foreach ($key in @(Get-PropertyValue -Object $entity -Name "Keys" -Default @())) {
            [void]$rows.Add([pscustomobject][ordered]@{
                TableLogicalName    = $entityLogicalName
                DisplayName         = Get-LabelText (Get-PropertyValue -Object $key -Name "DisplayName")
                LogicalName         = Get-PropertyValue -Object $key -Name "LogicalName"
                SchemaName          = Get-PropertyValue -Object $key -Name "SchemaName"
                MetadataId          = Get-PropertyValue -Object $key -Name "MetadataId"
                KeyAttributes       = @((Get-PropertyValue -Object $key -Name "KeyAttributes" -Default @())) -join ";"
                EntityKeyIndexStatus = Get-PropertyValue -Object $key -Name "EntityKeyIndexStatus"
                IsManaged           = Get-PropertyValue -Object $key -Name "IsManaged"
            })
        }
    }

    return $rows.ToArray()
}

function Get-CustomGlobalChoiceRows {
    $optionSets = @(Get-DataverseCollection -Path "GlobalOptionSetDefinitions")
    $rows = New-Object System.Collections.Generic.List[object]

    foreach ($optionSet in $optionSets) {
        if ((Get-PropertyValue -Object $optionSet -Name "IsCustomOptionSet") -ne $true) {
            continue
        }

        $options = @(Get-PropertyValue -Object $optionSet -Name "Options" -Default @())
        if ($options.Count -eq 0) {
            foreach ($booleanOptionName in @("FalseOption", "TrueOption")) {
                $booleanOption = Get-PropertyValue -Object $optionSet -Name $booleanOptionName
                if ($null -ne $booleanOption) {
                    $options += $booleanOption
                }
            }
        }
        if ($options.Count -eq 0) {
            $options = ,$null
        }

        foreach ($option in $options) {
            [void]$rows.Add([pscustomobject][ordered]@{
                ChoiceName       = Get-PropertyValue -Object $optionSet -Name "Name"
                ChoiceDisplayName = Get-LabelText (Get-PropertyValue -Object $optionSet -Name "DisplayName")
                ChoiceMetadataId = Get-PropertyValue -Object $optionSet -Name "MetadataId"
                OptionSetType    = Get-PropertyValue -Object $optionSet -Name "OptionSetType"
                IsManaged        = Get-PropertyValue -Object $optionSet -Name "IsManaged"
                OptionValue      = Get-PropertyValue -Object $option -Name "Value"
                OptionLabel      = Get-LabelText (Get-PropertyValue -Object $option -Name "Label")
                OptionDescription = Get-LabelText (Get-PropertyValue -Object $option -Name "Description")
            })
        }
    }

    return $rows.ToArray()
}

function Get-SolutionComponentTypeName {
    param($ComponentType)

    switch ([int]$ComponentType) {
        1 { "Table" }
        2 { "Column" }
        3 { "Relationship" }
        9 { "Choice" }
        10 { "Table relationship" }
        20 { "Security role" }
        24 { "Form" }
        26 { "View" }
        29 { "Workflow" }
        44 { "Duplicate rule" }
        48 { "Ribbon command" }
        50 { "Ribbon customization" }
        60 { "System form" }
        61 { "Web resource" }
        62 { "Site map" }
        63 { "Connection role" }
        66 { "Custom control" }
        80 { "Model-driven app" }
        90 { "Plug-in type" }
        91 { "Plug-in assembly" }
        92 { "SDK message processing step" }
        93 { "SDK message processing step image" }
        95 { "Service endpoint" }
        300 { "Canvas app" }
        371 { "Environment variable definition" }
        372 { "Environment variable value" }
        380 { "AI project type" }
        default { "Component type $ComponentType" }
    }
}

function Get-SolutionsAndComponents {
    $solutionColumns = @(
        "solutionid",
        "uniquename",
        "friendlyname",
        "version",
        "ismanaged",
        "isvisible",
        "installedon",
        "modifiedon",
        "description",
        "_publisherid_value"
    )
    $publisherColumns = @(
        "publisherid",
        "uniquename",
        "friendlyname",
        "customizationprefix",
        "customizationoptionvalueprefix"
    )

    $solutions = @(Get-SafeEntityRows -LogicalName "solution" -PreferredColumns $solutionColumns)
    $publishers = @(Get-SafeEntityRows -LogicalName "publisher" -PreferredColumns $publisherColumns)
    $publisherById = @{}
    foreach ($publisher in $publishers) {
        $publisherById[[string](Get-PropertyValue -Object $publisher -Name "publisherid")] = $publisher
    }

    $solutionRows = New-Object System.Collections.Generic.List[object]
    foreach ($solution in $solutions) {
        $publisherId = [string](Get-PropertyValue -Object $solution -Name "_publisherid_value")
        $publisher = if ($publisherById.ContainsKey($publisherId)) { $publisherById[$publisherId] } else { $null }
        [void]$solutionRows.Add([pscustomobject][ordered]@{
            SolutionId                   = Get-PropertyValue -Object $solution -Name "solutionid"
            UniqueName                   = Get-PropertyValue -Object $solution -Name "uniquename"
            FriendlyName                 = Get-PropertyValue -Object $solution -Name "friendlyname"
            Version                      = Get-PropertyValue -Object $solution -Name "version"
            IsManaged                    = Get-PropertyValue -Object $solution -Name "ismanaged"
            IsVisible                    = Get-PropertyValue -Object $solution -Name "isvisible"
            InstalledOn                  = Get-PropertyValue -Object $solution -Name "installedon"
            ModifiedOn                   = Get-PropertyValue -Object $solution -Name "modifiedon"
            PublisherId                  = $publisherId
            PublisherUniqueName          = Get-PropertyValue -Object $publisher -Name "uniquename"
            PublisherFriendlyName        = Get-PropertyValue -Object $publisher -Name "friendlyname"
            PublisherCustomizationPrefix = Get-PropertyValue -Object $publisher -Name "customizationprefix"
            Description                  = Get-PropertyValue -Object $solution -Name "description"
        })
    }

    $componentRows = New-Object System.Collections.Generic.List[object]
    $customSolutions = @(
        $solutionRows |
            Where-Object {
                $_.IsManaged -ne $true -and
                $_.UniqueName -notmatch "^(Default|Active|Basic|System|CommonDataServicesDefaultSolution)$"
            }
    )

    foreach ($solution in $customSolutions) {
        $solutionId = [string]$solution.SolutionId
        if ([string]::IsNullOrWhiteSpace($solutionId)) {
            continue
        }

        try {
            $components = @(
                Get-SafeEntityRows `
                    -LogicalName "solutioncomponent" `
                    -PreferredColumns @(
                        "solutioncomponentid",
                        "componenttype",
                        "objectid",
                        "rootsolutioncomponentid",
                        "rootcomponentbehavior",
                        "ismetadata",
                        "_solutionid_value"
                    ) `
                    -Filter "_solutionid_value eq $solutionId"
            )
            foreach ($component in $components) {
                $componentType = Get-PropertyValue -Object $component -Name "componenttype"
                [void]$componentRows.Add([pscustomobject][ordered]@{
                    SolutionUniqueName      = $solution.UniqueName
                    SolutionFriendlyName    = $solution.FriendlyName
                    SolutionId              = $solutionId
                    SolutionComponentId     = Get-PropertyValue -Object $component -Name "solutioncomponentid"
                    ComponentType           = $componentType
                    ComponentTypeName       = Get-SolutionComponentTypeName $componentType
                    ObjectId                = Get-PropertyValue -Object $component -Name "objectid"
                    RootSolutionComponentId = Get-PropertyValue -Object $component -Name "rootsolutioncomponentid"
                    RootComponentBehavior   = Get-PropertyValue -Object $component -Name "rootcomponentbehavior"
                    IsMetadata              = Get-PropertyValue -Object $component -Name "ismetadata"
                })
            }
        }
        catch {
            Add-CollectionStatus -Collector "Solution components: $($solution.UniqueName)" -Status "Failed" -Message $_.Exception.Message
            Write-Status "  Could not enumerate components for solution '$($solution.UniqueName)'." "Warning"
        }
    }

    return [pscustomobject]@{
        Solutions  = $solutionRows.ToArray()
        Components = $componentRows.ToArray()
    }
}

function Get-EnvironmentVariableRows {
    $definitionColumns = @(
        "environmentvariabledefinitionid",
        "schemaname",
        "displayname",
        "description",
        "type",
        "defaultvalue",
        "valueschema",
        "secretstore",
        "ismanaged",
        "createdon",
        "modifiedon"
    )
    $valueColumns = @(
        "environmentvariablevalueid",
        "_environmentvariabledefinitionid_value",
        "value",
        "statecode",
        "statuscode",
        "createdon",
        "modifiedon"
    )

    $definitions = @(Get-SafeEntityRows -LogicalName "environmentvariabledefinition" -PreferredColumns $definitionColumns)
    $values = @(Get-SafeEntityRows -LogicalName "environmentvariablevalue" -PreferredColumns $valueColumns)
    $valuesByDefinition = @{}

    foreach ($value in $values) {
        $definitionId = [string](Get-PropertyValue -Object $value -Name "_environmentvariabledefinitionid_value")
        if ($definitionId) {
            if (-not $valuesByDefinition.ContainsKey($definitionId)) {
                $valuesByDefinition[$definitionId] = New-Object System.Collections.Generic.List[object]
            }
            [void]$valuesByDefinition[$definitionId].Add($value)
        }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($definition in $definitions) {
        $definitionId = [string](Get-PropertyValue -Object $definition -Name "environmentvariabledefinitionid")
        $schemaName = [string](Get-PropertyValue -Object $definition -Name "schemaname")
        $type = Get-PropertyValue -Object $definition -Name "type"
        [object[]]$currentValues = if ($valuesByDefinition.ContainsKey($definitionId)) {
            @($valuesByDefinition[$definitionId].ToArray())
        }
        else {
            @()
        }

        if ($null -eq $currentValues -or @($currentValues).Count -eq 0) {
            $currentValues = ,$null
        }

        foreach ($currentValue in $currentValues) {
            $rawCurrent = Get-PropertyValue -Object $currentValue -Name "value"
            $rawDefault = Get-PropertyValue -Object $definition -Name "defaultvalue"
            [void]$rows.Add([pscustomobject][ordered]@{
                SchemaName                  = $schemaName
                DisplayName                 = Get-PropertyValue -Object $definition -Name "displayname"
                Description                 = Get-PropertyValue -Object $definition -Name "description"
                Type                        = $type
                TypeName                    = Get-EnvironmentVariableTypeName $type
                CurrentValue                = Protect-EnvironmentVariableValue -Name $schemaName -Type $type -Value $rawCurrent
                DefaultValue                = Protect-EnvironmentVariableValue -Name $schemaName -Type $type -Value $rawDefault
                HasCurrentValue             = -not [string]::IsNullOrEmpty([string]$rawCurrent)
                WasRedacted                 = ((Protect-EnvironmentVariableValue -Name $schemaName -Type $type -Value $rawCurrent) -match "^\[")
                ValueSchema                 = Get-PropertyValue -Object $definition -Name "valueschema"
                SecretStore                 = Get-PropertyValue -Object $definition -Name "secretstore"
                IsManaged                   = Get-PropertyValue -Object $definition -Name "ismanaged"
                DefinitionId                = $definitionId
                EnvironmentVariableValueId  = Get-PropertyValue -Object $currentValue -Name "environmentvariablevalueid"
                DefinitionModifiedOn        = Get-PropertyValue -Object $definition -Name "modifiedon"
                ValueModifiedOn             = Get-PropertyValue -Object $currentValue -Name "modifiedon"
            })
        }
    }

    return $rows.ToArray()
}

function Get-IdentityData {
    $userColumns = @(
        "systemuserid",
        "azureactivedirectoryobjectid",
        "applicationid",
        "accessmode",
        "isdisabled",
        "userlicensetype",
        "_businessunitid_value",
        "createdon",
        "modifiedon"
    )
    if (-not $ExcludePersonalData) {
        $userColumns += @("fullname", "domainname", "internalemailaddress")
    }

    $users = @(Get-SafeEntityRows -LogicalName "systemuser" -PreferredColumns $userColumns)
    $businessUnits = @(Get-SafeEntityRows -LogicalName "businessunit" -PreferredColumns @(
        "businessunitid", "name", "_parentbusinessunitid_value", "isdisabled", "createdon", "modifiedon"
    ))
    $teams = @(Get-SafeEntityRows -LogicalName "team" -PreferredColumns @(
        "teamid", "name", "teamtype", "azureactivedirectoryobjectid", "membershiptype",
        "_businessunitid_value", "_administratorid_value", "isdefault", "createdon", "modifiedon"
    ))
    $roles = @(Get-SafeEntityRows -LogicalName "role" -PreferredColumns @(
        "roleid", "name", "roletemplateid", "_businessunitid_value", "iscustomizable", "ismanaged", "createdon", "modifiedon"
    ))

    $teamMemberships = @()
    $userRoles = @()
    $teamRoles = @()

    foreach ($definition in @(
        @{ Name = "teammemberships"; Path = "teammemberships?`$select=teamid,systemuserid" },
        @{ Name = "systemuserroles"; Path = "systemuserrolescollection?`$select=systemuserid,roleid" },
        @{ Name = "teamroles"; Path = "teamrolescollection?`$select=teamid,roleid" }
    )) {
        try {
            $rows = @(Get-DataverseCollection -Path $definition.Path)
            switch ($definition.Name) {
                "teammemberships" { $teamMemberships = $rows }
                "systemuserroles" { $userRoles = $rows }
                "teamroles" { $teamRoles = $rows }
            }
        }
        catch {
            Add-CollectionStatus -Collector $definition.Name -Status "Failed" -Message $_.Exception.Message
            Write-Status "  Could not collect $($definition.Name)." "Warning"
        }
    }

    return [pscustomobject]@{
        Users           = $users
        BusinessUnits   = $businessUnits
        Teams           = $teams
        Roles           = $roles
        TeamMemberships = $teamMemberships
        UserRoles       = $userRoles
        TeamRoles       = $teamRoles
    }
}

function Get-MigrationReferenceData {
    $organizationSettings = @(Get-SafeEntityRows -LogicalName "organization" -PreferredColumns @(
        "organizationid",
        "name",
        "_basecurrencyid_value",
        "languagecode",
        "localeid",
        "timezonecode",
        "pricingdecimalprecision",
        "fullnameconventioncode",
        "fiscalcalendarstart",
        "fiscalperiodtype",
        "fiscalsettingsupdated",
        "blockedattachments",
        "maxuploadfilesize"
    ))
    $currencies = @(Get-SafeEntityRows -LogicalName "transactioncurrency" -PreferredColumns @(
        "transactioncurrencyid",
        "currencyname",
        "isocurrencycode",
        "currencysymbol",
        "exchangerate",
        "currencyprecision",
        "statecode",
        "statuscode",
        "createdon",
        "modifiedon"
    ))

    return [pscustomobject]@{
        OrganizationSettings = $organizationSettings
        Currencies           = $currencies
    }
}

function Get-PlatformResourceData {
    $definitions = @(
        @{
            Name = "model-driven-apps"
            LogicalName = "appmodule"
            Columns = @("appmoduleid", "name", "uniquename", "version", "ismanaged", "statecode", "statuscode", "createdon", "modifiedon")
        },
        @{
            Name = "canvas-apps"
            LogicalName = "canvasapp"
            Columns = @("canvasappid", "name", "displayname", "description", "status", "createdtime", "lastmodifiedtime", "_ownerid_value", "createdon", "modifiedon")
        },
        @{
            Name = "workflows-and-flows"
            LogicalName = "workflow"
            Columns = @("workflowid", "name", "uniquename", "category", "type", "mode", "primaryentity", "statecode", "statuscode", "_ownerid_value", "createdon", "modifiedon")
        },
        @{
            Name = "copilot-agents"
            LogicalName = "bot"
            Columns = @("botid", "name", "schemaname", "description", "statecode", "statuscode", "_ownerid_value", "createdon", "modifiedon")
        },
        @{
            Name = "connection-references"
            LogicalName = "connectionreference"
            Columns = @("connectionreferenceid", "connectionreferencelogicalname", "connectionreferencedisplayname", "connectionid", "connectorid", "ismanaged", "statecode", "statuscode", "createdon", "modifiedon")
        }
    )

    $result = @{}
    foreach ($definition in $definitions) {
        try {
            $rows = @(Get-SafeEntityRows -LogicalName $definition.LogicalName -PreferredColumns $definition.Columns)
            $result[$definition.Name] = $rows
        }
        catch {
            $result[$definition.Name] = @()
            Add-CollectionStatus -Collector $definition.Name -Status "Failed" -Message $_.Exception.Message
            Write-Status "  Could not collect $($definition.Name)." "Warning"
        }
    }

    return $result
}

function Get-CustomCodeAndIntegrationData {
    $definitions = @(
        @{
            Name = "plugin-assemblies"
            LogicalName = "pluginassembly"
            Columns = @("pluginassemblyid", "name", "version", "culture", "publickeytoken", "isolationmode", "sourcetype", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "plugin-types"
            LogicalName = "plugintype"
            Columns = @("plugintypeid", "typename", "friendlyname", "name", "_pluginassemblyid_value", "isworkflowactivity", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "plugin-steps"
            LogicalName = "sdkmessageprocessingstep"
            Columns = @("sdkmessageprocessingstepid", "name", "stage", "mode", "rank", "filteringattributes", "statecode", "statuscode", "_eventhandler_value", "_sdkmessagefilterid_value", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "custom-apis"
            LogicalName = "customapi"
            Columns = @("customapiid", "name", "uniquename", "displayname", "description", "bindingtype", "boundentitylogicalname", "isfunction", "isprivate", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "service-endpoints"
            LogicalName = "serviceendpoint"
            Columns = @("serviceendpointid", "name", "contract", "connectionmode", "authtype", "namespaceaddress", "path", "solutionnamespace", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "web-resources"
            LogicalName = "webresource"
            Columns = @("webresourceid", "name", "displayname", "webresourcetype", "ismanaged", "createdon", "modifiedon")
        },
        @{
            Name = "entity-data-sources"
            LogicalName = "entitydatasource"
            Columns = @("entitydatasourceid", "name", "entitydatasource", "ismanaged", "createdon", "modifiedon")
        }
    )

    $result = @{}
    foreach ($definition in $definitions) {
        try {
            $result[$definition.Name] = @(
                Get-SafeEntityRows -LogicalName $definition.LogicalName -PreferredColumns $definition.Columns
            )
        }
        catch {
            $result[$definition.Name] = @()
            Add-CollectionStatus -Collector $definition.Name -Status "Failed" -Message $_.Exception.Message
            Write-Status "  Could not collect $($definition.Name)." "Warning"
        }
    }

    return $result
}

function Invoke-InventoryApiCollection {
    param(
        [Parameter(Mandatory)]
        [string]$EnvironmentId,

        [Parameter(Mandatory)]
        [string]$DestinationDirectory
    )

    $query = [ordered]@{
        Options   = [ordered]@{
            Top       = 5000
            Skip      = 0
            SkipToken = ""
        }
        TableName = "PowerPlatformResources"
        Clauses   = @(
            [ordered]@{
                '$type'     = "extend"
                FieldName   = "environmentId"
                Expression  = "tostring(properties.environmentId)"
            },
            [ordered]@{
                '$type'     = "where"
                FieldName   = "environmentId"
                Operator    = "=="
                Values      = @("'$EnvironmentId'")
            },
            [ordered]@{
                '$type'     = "where"
                FieldName   = "type"
                Operator    = "in~"
                Values      = @(
                    "'microsoft.powerapps/canvasapps'",
                    "'microsoft.powerapps/modeldrivenapps'",
                    "'microsoft.powerapps/codeapps'",
                    "'microsoft.powerapps/apps'",
                    "'microsoft.powerautomate/cloudflows'",
                    "'microsoft.powerautomate/agentflows'",
                    "'microsoft.powerautomate/m365agentflows'",
                    "'microsoft.copilotstudio/agents'"
                )
            },
            [ordered]@{
                '$type'   = "project"
                FieldList = @(
                    "name",
                    "type",
                    "location",
                    "properties.displayName",
                    "properties.environmentId",
                    "properties.ownerId",
                    "properties.createdAt",
                    "properties.lastModifiedAt",
                    "properties.lastModifiedBy",
                    "properties.powerPlatformConnectors"
                )
            }
        )
    }

    $queryPath = Join-Path $DestinationDirectory "inventory-query.json"
    Write-JsonFile -Path $queryPath -Value $query -Depth 20

    $output = Invoke-PacCommand -Arguments @(
        "resource-query",
        "query-resources",
        "--body",
        "@$queryPath",
        "--json"
    )

    $rawPath = Join-Path $DestinationDirectory "power-platform-inventory.json"
    try {
        $parsed = $output | ConvertFrom-Json
        Write-JsonFile -Path $rawPath -Value $parsed -Depth 60

        $data = @(Get-PropertyValue -Object $parsed -Name "data" -Default @())
        if ($data.Count -eq 0 -and $parsed -is [System.Array]) {
            $data = @($parsed)
        }

        $counts = @(
            $data |
                Group-Object -Property type |
                ForEach-Object {
                    [pscustomobject]@{
                        ResourceType = $_.Name
                        Count        = $_.Count
                    }
                } |
                Sort-Object ResourceType
        )
        Write-CsvFile -Path (Join-Path $DestinationDirectory "power-platform-inventory-summary.csv") -Rows $counts -Columns @(
            "ResourceType", "Count"
        )

        return [pscustomobject]@{
            Rows   = $data
            Counts = $counts
        }
    }
    catch {
        $textPath = Join-Path $DestinationDirectory "power-platform-inventory-output.txt"
        Write-Utf8Text -Path $textPath -Content $output
        throw "The preview inventory command ran, but its output was not JSON. Raw output was retained in $textPath."
    }
}

function ConvertTo-HtmlEncoded {
    param($Value)

    if ($null -eq $Value) {
        return ""
    }

    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function New-HtmlTable {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows,

        [Parameter(Mandatory)]
        [string[]]$Columns,

        [int]$MaximumRows = 20
    )

    if ($null -eq $Rows) {
        $Rows = @()
    }

    if (@($Rows).Count -eq 0) {
        return "<p class='muted'>No records were returned.</p>"
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append("<div class='table-wrap'><table><thead><tr>")
    foreach ($column in $Columns) {
        [void]$builder.Append("<th>$(ConvertTo-HtmlEncoded $column)</th>")
    }
    [void]$builder.Append("</tr></thead><tbody>")

    foreach ($row in @($Rows | Select-Object -First $MaximumRows)) {
        [void]$builder.Append("<tr>")
        foreach ($column in $Columns) {
            $property = $row.PSObject.Properties[$column]
            $value = if ($property) { Convert-CellValue $property.Value } else { "" }
            [void]$builder.Append("<td>$(ConvertTo-HtmlEncoded $value)</td>")
        }
        [void]$builder.Append("</tr>")
    }
    [void]$builder.Append("</tbody></table></div>")

    if (@($Rows).Count -gt $MaximumRows) {
        [void]$builder.Append("<p class='muted'>Showing $MaximumRows of $(@($Rows).Count) rows. See the CSV file for the complete inventory.</p>")
    }

    return $builder.ToString()
}

function New-DiagnosticHtmlReport {
    param(
        [Parameter(Mandatory)]
        $OrganizationDetail,

        [Parameter(Mandatory)]
        $PacEnvironment,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$TableRows,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$CustomColumns,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$CustomRelationships,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$AlternateKeys,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$Solutions,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$EnvironmentVariables,

        [Parameter(Mandatory)]
        $IdentityData,

        [Parameter(Mandatory)]
        [hashtable]$PlatformResources,

        [Parameter(Mandatory)]
        [hashtable]$CustomCodeData,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$VirtualTables,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$IntegrationCandidates,

        [Parameter(Mandatory)]
        [string]$Path
    )

    if ($null -eq $TableRows) { $TableRows = @() }
    if ($null -eq $CustomColumns) { $CustomColumns = @() }
    if ($null -eq $CustomRelationships) { $CustomRelationships = @() }
    if ($null -eq $AlternateKeys) { $AlternateKeys = @() }
    if ($null -eq $Solutions) { $Solutions = @() }
    if ($null -eq $EnvironmentVariables) { $EnvironmentVariables = @() }
    if ($null -eq $VirtualTables) { $VirtualTables = @() }
    if ($null -eq $IntegrationCandidates) { $IntegrationCandidates = @() }

    $schemaType = [string](Get-PropertyValue -Object $OrganizationDetail -Name "SchemaType")
    $schemaClass = if ($schemaType -eq "Standard") { "danger" } elseif ($schemaType -in @("Full", "Uno")) { "success" } else { "warning" }
    $tablesWithData = @($TableRows | Where-Object { $null -ne $_.RecordCount -and [long]$_.RecordCount -gt 0 })
    $totalRecords = [long]0
    foreach ($table in $tablesWithData) {
        $totalRecords += [long]$table.RecordCount
    }
    $customTables = @($TableRows | Where-Object { $_.IsCustomEntity -eq $true })
    $unmanagedSolutions = @(
        $Solutions |
            Where-Object {
                $_.IsManaged -ne $true -and
                $_.UniqueName -notmatch "^(Default|Active|Basic|System|CommonDataServicesDefaultSolution)$"
            }
    )
    $users = @($IdentityData.Users)
    $redactedVariables = @($EnvironmentVariables | Where-Object { $_.WasRedacted -eq $true })
    $flows = @($PlatformResources["workflows-and-flows"])
    $cloudFlows = @($flows | Where-Object { [int](Get-PropertyValue -Object $_ -Name "category" -Default -1) -in @(5, 6) })
    $modelApps = @($PlatformResources["model-driven-apps"])
    $canvasApps = @($PlatformResources["canvas-apps"])
    $agents = @($PlatformResources["copilot-agents"])
    $collectionWarnings = @($script:CollectionStatus | Where-Object { $_.Status -in @("Failed", "Warning") })
    $topTables = @($tablesWithData | Sort-Object -Property @{ Expression = { [long]$_.RecordCount }; Descending = $true } | Select-Object -First 20)
    $erpUrl = [string](Get-PropertyValue -Object $PacEnvironment -Name "ErpUrl")
    $erpVersion = [string](Get-PropertyValue -Object $PacEnvironment -Name "ErpVersion")

    $schemaMessage = if ($schemaType -eq "Standard") {
        "This environment is Standard schema. Standard can't be converted in place to Full. Plan migration to a new Full-schema organization."
    }
    elseif ($schemaType -eq "Full") {
        "This environment is Full schema and contains the Dynamics base schema."
    }
    elseif ($schemaType -eq "Uno") {
        "This environment is Uno schema and includes the Finance and Operations application infrastructure."
    }
    else {
        "Review the schema type with Microsoft before planning the target environment."
    }

    $topTablesHtml = New-HtmlTable -Rows $topTables -Columns @("DisplayName", "LogicalName", "RecordCount", "IsCustomEntity", "IsManaged")
    $solutionsHtml = New-HtmlTable -Rows @($unmanagedSolutions | Sort-Object FriendlyName) -Columns @("FriendlyName", "UniqueName", "Version", "PublisherFriendlyName")
    $virtualTablesHtml = New-HtmlTable -Rows @($VirtualTables | Sort-Object DisplayName) -Columns @("DisplayName", "LogicalName", "SchemaName", "IsManaged")
    $statusHtml = New-HtmlTable -Rows $script:CollectionStatus.ToArray() -Columns @("Collector", "Status", "Message", "DurationMs") -MaximumRows 100

    $html = @"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Dataverse migration diagnostic report</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;margin:0;background:#f4f6f9;color:#1b1a19}
.hero{background:#0b1020;color:#fff;padding:34px 44px;border-top:8px solid #742774}
.hero h1{margin:4px 0 8px;font-size:30px}.hero p{margin:0;color:#c7d0de}
.container{max-width:1180px;margin:0 auto;padding:26px}
.callout{padding:16px 18px;border-radius:8px;margin:0 0 20px;border-left:6px solid}
.callout.danger{background:#fde7e9;border-color:#d13438}.callout.success{background:#dff6dd;border-color:#107c10}.callout.warning{background:#fff4ce;border-color:#ffb900}
.privacy{background:#fff4ce;border-left:6px solid #ffb900;padding:16px 18px;border-radius:8px;margin:20px 0}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:14px;margin:20px 0}
.card{background:#fff;border:1px solid #d8dee9;border-radius:8px;padding:16px}.card .value{font-size:27px;font-weight:700;color:#742774}.card .label{color:#5b6575;margin-top:4px}
.section{background:#fff;border:1px solid #d8dee9;border-radius:8px;padding:20px;margin:18px 0}.section h2{margin-top:0}
.two-col{display:grid;grid-template-columns:1fr 1fr;gap:18px}
.table-wrap{overflow:auto}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border-bottom:1px solid #e2e7ef;text-align:left;padding:8px;vertical-align:top}th{background:#eef1f6}
.muted{color:#667085;font-size:13px}.pill{display:inline-block;padding:3px 8px;border-radius:12px;background:#e8def8;color:#5c2d91;font-weight:600;font-size:12px}
code{background:#eef1f6;padding:2px 5px;border-radius:3px}
@media(max-width:760px){.two-col{grid-template-columns:1fr}.hero{padding:24px}.container{padding:14px}}
</style>
</head>
<body>
<div class="hero">
  <div>MICROSOFT POWER PLATFORM</div>
  <h1>Dataverse migration diagnostic report</h1>
  <p>Read-only source-environment inventory | Collector $($script:CollectorVersion) | Generated $(ConvertTo-HtmlEncoded ((Get-Date).ToUniversalTime().ToString("u"))) UTC</p>
</div>
<div class="container">
  <div class="callout $schemaClass"><strong>Schema type: $(ConvertTo-HtmlEncoded $schemaType)</strong><br>$(ConvertTo-HtmlEncoded $schemaMessage)</div>
  <div class="privacy"><strong>Review before sharing.</strong> This bundle can contain user identifiers, email addresses, configuration values, endpoint names, and customization metadata. Secret-type and credential-like environment-variable values are redacted by default. No business table rows or OAuth access tokens are exported.</div>

  <div class="section">
    <h2>Environment</h2>
    <div class="two-col">
      <div>
        <p><strong>Name:</strong> $(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $OrganizationDetail -Name "FriendlyName"))</p>
        <p><strong>Dataverse URL:</strong> $(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $PacEnvironment -Name "OrgUrl"))</p>
        <p><strong>Environment ID:</strong> <code>$(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $OrganizationDetail -Name "EnvironmentId"))</code></p>
        <p><strong>Organization ID:</strong> <code>$(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $OrganizationDetail -Name "OrganizationId"))</code></p>
      </div>
      <div>
        <p><strong>Dataverse version:</strong> $(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $OrganizationDetail -Name "OrganizationVersion"))</p>
        <p><strong>Region:</strong> $(ConvertTo-HtmlEncoded (Get-PropertyValue -Object $OrganizationDetail -Name "Geo"))</p>
        <p><strong>F&amp;O URL:</strong> $(ConvertTo-HtmlEncoded $erpUrl)</p>
        <p><strong>F&amp;O version:</strong> $(ConvertTo-HtmlEncoded $erpVersion)</p>
      </div>
    </div>
  </div>

  <div class="cards">
    <div class="card"><div class="value">$($TableRows.Count)</div><div class="label">Dataverse tables</div></div>
    <div class="card"><div class="value">$($tablesWithData.Count)</div><div class="label">Tables with records</div></div>
    <div class="card"><div class="value">$("{0:N0}" -f $totalRecords)</div><div class="label">Approx. records counted</div></div>
    <div class="card"><div class="value">$($customTables.Count)</div><div class="label">Custom tables</div></div>
    <div class="card"><div class="value">$($CustomColumns.Count)</div><div class="label">Custom columns</div></div>
    <div class="card"><div class="value">$($AlternateKeys.Count)</div><div class="label">Alternate keys</div></div>
    <div class="card"><div class="value">$($unmanagedSolutions.Count)</div><div class="label">Unmanaged solutions</div></div>
    <div class="card"><div class="value">$($users.Count)</div><div class="label">Users / app users</div></div>
    <div class="card"><div class="value">$($VirtualTables.Count)</div><div class="label">Virtual tables</div></div>
  </div>

  <div class="section">
    <h2>Power Platform resources</h2>
    <div class="cards">
      <div class="card"><div class="value">$($modelApps.Count)</div><div class="label">Model-driven apps</div></div>
      <div class="card"><div class="value">$($canvasApps.Count)</div><div class="label">Canvas apps</div></div>
      <div class="card"><div class="value">$($cloudFlows.Count)</div><div class="label">Cloud / modern flows</div></div>
      <div class="card"><div class="value">$($agents.Count)</div><div class="label">Copilot Studio agents</div></div>
      <div class="card"><div class="value">$(@($PlatformResources["connection-references"]).Count)</div><div class="label">Connection references</div></div>
      <div class="card"><div class="value">$($EnvironmentVariables.Count)</div><div class="label">Environment variables</div></div>
    </div>
    <p class="muted">$($redactedVariables.Count) environment-variable row(s) contain redacted values. The preview inventory API is an enrichment; Dataverse-native inventories are retained even if that API is unavailable.</p>
  </div>

  <div class="section">
    <h2>Largest tables with records</h2>
    <p class="muted">The collector uses Dataverse count snapshots when populated and automatically falls back to exact FetchXML aggregates when the snapshot is unavailable or clearly stale. A table can show “At least 50,000” when the Dataverse aggregate limit is reached. Virtual tables are excluded because their data remains in the external system.</p>
    $topTablesHtml
  </div>

  <div class="section">
    <h2>Customization packaging</h2>
    <p><strong>$($unmanagedSolutions.Count)</strong> non-system unmanaged solution(s), <strong>$($customTables.Count)</strong> custom table(s), <strong>$($CustomColumns.Count)</strong> custom column(s), <strong>$($CustomRelationships.Count)</strong> custom relationship(s), and <strong>$($AlternateKeys.Count)</strong> alternate key(s) were identified.</p>
    <p class="muted">Review custom components that exist only in the Default Solution. Add anything required in the target to an explicit solution before export.</p>
    $solutionsHtml
  </div>

  <div class="section">
    <h2>Finance and Operations integration signals</h2>
    <p><strong>$($VirtualTables.Count)</strong> virtual table(s) and <strong>$($IntegrationCandidates.Count)</strong> table(s) with names suggesting F&amp;O, dual-write, virtual-entity, or ERP integration were identified.</p>
    $virtualTablesHtml
  </div>

  <div class="section">
    <h2>Custom code and external dependencies</h2>
    <div class="cards">
      <div class="card"><div class="value">$(@($CustomCodeData["plugin-assemblies"]).Count)</div><div class="label">Plug-in assemblies</div></div>
      <div class="card"><div class="value">$(@($CustomCodeData["plugin-steps"]).Count)</div><div class="label">Plug-in steps</div></div>
      <div class="card"><div class="value">$(@($CustomCodeData["custom-apis"]).Count)</div><div class="label">Custom APIs</div></div>
      <div class="card"><div class="value">$(@($CustomCodeData["service-endpoints"]).Count)</div><div class="label">Service endpoints</div></div>
      <div class="card"><div class="value">$(@($CustomCodeData["web-resources"]).Count)</div><div class="label">Web resources</div></div>
    </div>
  </div>

  <div class="section">
    <h2>Collection status</h2>
    <p><span class="pill">$($collectionWarnings.Count) warning(s) or failed optional collector(s)</span></p>
    $statusHtml
  </div>

  <div class="section">
    <h2>Recommended next planning steps</h2>
    <ol>
      <li>Confirm the new environment is provisioned with the required <strong>Full</strong> schema before importing Dynamics-dependent solutions.</li>
      <li>Classify tables with records into migrate, recreate, reference-only, or do-not-migrate.</li>
      <li>Package required Default Solution customizations into explicit unmanaged solutions, then test managed deployment to the target.</li>
      <li>Map users, application users, teams, business units, security roles, and record owners before moving data.</li>
      <li>Recreate connection references, environment-variable values, service endpoints, and F&amp;O virtual-entity configuration in the target.</li>
      <li>Run migration rehearsals and reconcile row counts, ownership, lookups, currencies, state/status values, and integration behavior.</li>
    </ol>
  </div>
</div>
</body>
</html>
"@

    Write-Utf8Text -Path $Path -Content $html
}

function Write-OutputReadme {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        $OrganizationDetail
    )

    $content = @"
DATAVERSE MIGRATION DIAGNOSTIC BUNDLE
=====================================

Environment: $(Get-PropertyValue -Object $OrganizationDetail -Name "FriendlyName")
Environment ID: $(Get-PropertyValue -Object $OrganizationDetail -Name "EnvironmentId")
Organization ID: $(Get-PropertyValue -Object $OrganizationDetail -Name "OrganizationId")
Schema type: $(Get-PropertyValue -Object $OrganizationDetail -Name "SchemaType")
Generated (UTC): $((Get-Date).ToUniversalTime().ToString("u"))
Collector version: $($script:CollectorVersion)

START HERE
----------
Open report.html for the diagnostic summary, major findings, and recommended
planning steps. The CSV files contain the complete inventories.

PRIVACY AND SECURITY
--------------------
Review this bundle before sharing it with Microsoft or another party.

The bundle can contain:
- User IDs, Microsoft Entra object IDs, names, and email addresses
- Environment-variable configuration values
- Endpoint, connector, solution, publisher, app, flow, and agent metadata
- Custom table, column, relationship, plug-in, and web-resource metadata

The collector does NOT export:
- OAuth access tokens, passwords, client secrets, or Key Vault secret values
- Business records from customer tables
- Plug-in binaries, web-resource content, solution ZIP files, or data extracts

Secret-type and credential-like environment-variable values are redacted by
default. A customer should still inspect every file before sharing.

RECORD COUNT NOTE
-----------------
table-record-counts.csv uses Dataverse RetrieveTotalRecordCount snapshots when
they are populated. If the snapshot is unavailable or clearly stale, the
collector uses exact FetchXML aggregate counts instead. A table can show
"At least 50,000" when the Dataverse aggregate limit is reached. Virtual
tables do not have Dataverse row counts because the records remain in the
external system.

KEY FILES
---------
report.html                         Human-readable summary
environment-summary.json           Organization, schema, and F&O link details
table-record-counts.csv             Table metadata and approximate row counts
tables-with-data.csv                Tables where the snapshot count is greater than zero
custom-tables.csv                   Custom Dataverse tables
custom-columns.csv                  Custom columns across custom and standard tables
custom-relationships.csv            Custom relationship metadata
alternate-keys.csv                  Upsert/reconciliation keys and key columns
custom-global-choices.csv           Custom global choices and numeric option values
solutions.csv                       Installed managed and unmanaged solutions
solution-components.csv             Components in non-system unmanaged solutions
environment-variables.csv           Definitions and safe/redacted current/default values
users.csv                           User/app-user identity map
teams.csv / business-units.csv      Ownership and organizational structure
security-roles*.csv                 Role definitions and assignments
organization-settings.csv           Locale, currency, time zone, and file-size settings
transaction-currencies.csv           Currency IDs, ISO codes, precision, and exchange rates
virtual-tables.csv                  Dataverse virtual table inventory
fo-integration-candidate-tables.csv Tables whose names suggest F&O/ERP integration
model-driven-apps.csv               Dataverse model-driven apps
canvas-apps.csv                     Dataverse canvas apps
workflows-and-flows.csv             Workflow and flow inventory
copilot-agents.csv                  Dataverse bot/agent inventory
connection-references.csv           ALM connection references
plugin-*.csv / custom-apis.csv      Server-side extension inventory
service-endpoints.csv               External service endpoint inventory
collection-status.csv               Successful, skipped, and failed collectors
manifest.json                       File sizes and SHA-256 hashes
diagnostic.log                      High-level collector log (never includes the token)

This bundle is diagnostic inventory only. It is not a migration package and
does not make any changes to the source environment.
"@

    Write-Utf8Text -Path $Path -Content $content
}

function Write-Manifest {
    param(
        [Parameter(Mandatory)]
        [string]$Directory,

        [Parameter(Mandatory)]
        $OrganizationDetail
    )

    $files = @(
        Get-ChildItem -LiteralPath $Directory -File -Recurse |
            Where-Object { $_.Name -ne "manifest.json" } |
            ForEach-Object {
                $relative = $_.FullName.Substring($Directory.TrimEnd("\").Length + 1)
                [pscustomobject][ordered]@{
                    Path   = $relative
                    Bytes  = $_.Length
                    Sha256 = Get-MigSha256 -Path $_.FullName
                }
            } |
            Sort-Object Path
    )

    $manifest = [ordered]@{
        CollectorVersion = $script:CollectorVersion
        GeneratedUtc     = (Get-Date).ToUniversalTime().ToString("o")
        EnvironmentId    = Get-PropertyValue -Object $OrganizationDetail -Name "EnvironmentId"
        OrganizationId   = Get-PropertyValue -Object $OrganizationDetail -Name "OrganizationId"
        SchemaType       = Get-PropertyValue -Object $OrganizationDetail -Name "SchemaType"
        FileCount        = $files.Count
        Files            = $files
    }

    Write-JsonFile -Path (Join-Path $Directory "manifest.json") -Value $manifest -Depth 10
}

function Invoke-SelfTest {
    $tempDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("DataverseDiagnosticSelfTest-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null

    try {
        $bundleDirectory = Join-Path $tempDirectory "bundle"
        New-Item -ItemType Directory -Path $bundleDirectory -Force | Out-Null
        $script:OutputDirectory = $bundleDirectory
        $script:LogPath = Join-Path $bundleDirectory "diagnostic.log"
        Write-Utf8Text -Path $script:LogPath -Content ""

        $safeName = Convert-ToSafeFileName -Value "Contoso / Finance: Test"
        if ($safeName -match "[\\/:*?`"<>|]") {
            throw "Safe file name conversion failed."
        }

        $sampleTenantId = "33333333-3333-3333-3333-333333333333"
        $sampleChallenge = @(
            "Bearer authorization_uri=`"https://login.microsoftonline.com/$sampleTenantId/oauth2/authorize`", resource_id=`"https://contoso.crm.dynamics.com/`""
        )
        $parsedChallengeTenant = Get-TenantIdFromAuthenticationHeader -HeaderValues $sampleChallenge
        if ($parsedChallengeTenant -ne $sampleTenantId) {
            throw "Dataverse authentication challenge tenant parsing failed."
        }

        $resolvedExplicitTenant = Resolve-DataverseTenantId `
            -ExplicitTenantId $sampleTenantId `
            -PacTenantId "" `
            -OrgUrl "https://contoso.crm.dynamics.com" `
            -DisablePrompt
        if ($resolvedExplicitTenant.TenantId -ne $sampleTenantId -or
            $resolvedExplicitTenant.Source -ne "command line") {
            throw "Explicit tenant resolution failed."
        }

        $resolvedPacTenant = Resolve-DataverseTenantId `
            -ExplicitTenantId "" `
            -PacTenantId $sampleTenantId `
            -OrgUrl "https://contoso.crm.dynamics.com" `
            -DisablePrompt
        if ($resolvedPacTenant.TenantId -ne $sampleTenantId -or
            $resolvedPacTenant.Source -ne "PAC profile") {
            throw "PAC tenant resolution failed."
        }

        if ($null -ne (ConvertTo-TenantGuid -Value "not-a-guid")) {
            throw "Invalid tenant ID validation failed."
        }

        $secret = Protect-EnvironmentVariableValue -Name "contoso_ClientSecret" -Type 100000005 -Value "not-exported"
        if ($secret -notmatch "SECRET VALUE NOT EXPORTED") {
            throw "Secret environment-variable redaction failed."
        }

        $credentialLike = Protect-EnvironmentVariableValue -Name "contoso_ApiKey" -Type 100000000 -Value "not-exported"
        if (-not $IncludePotentialSecrets -and $credentialLike -notmatch "REDACTED") {
            throw "Credential-like environment-variable redaction failed."
        }

        $rows = @(
            [pscustomobject]@{ Name = "One"; Count = 1 },
            [pscustomobject]@{ Name = "Two"; Count = 2 }
        )
        $csvPath = Join-Path $bundleDirectory "test.csv"
        $jsonPath = Join-Path $bundleDirectory "test.json"
        Write-CsvFile -Path $csvPath -Rows $rows -Columns @("Name", "Count")
        Write-JsonFile -Path $jsonPath -Value $rows

        if (-not (Test-Path -LiteralPath $csvPath) -or -not (Test-Path -LiteralPath $jsonPath)) {
            throw "Output helper self-test failed."
        }

        $organizationDetail = [pscustomobject]@{
            FriendlyName        = "Contoso Finance"
            EnvironmentId       = "11111111-1111-1111-1111-111111111111"
            OrganizationId      = "22222222-2222-2222-2222-222222222222"
            OrganizationVersion = "9.2.0.0"
            OrganizationType    = "CustomerTest"
            SchemaType          = "Standard"
            State               = "Enabled"
            Geo                 = "NAM"
            TenantId            = "33333333-3333-3333-3333-333333333333"
            UniqueName          = "org-self-test"
        }
        $pacEnvironment = [pscustomobject]@{
            OrgUrl      = "https://contoso.crm.dynamics.com"
            FriendlyName = "Contoso Finance"
            EnvironmentId = $organizationDetail.EnvironmentId
            ErpUrl      = "https://contoso.operations.dynamics.com"
            ErpVersion  = "10.0.49"
        }
        $tableRows = @(
            [pscustomobject]@{
                DisplayName = "Accounts"; LogicalName = "account"; SchemaName = "Account"
                EntitySetName = "accounts"; MetadataId = [guid]::NewGuid(); RecordCount = 42
                RecordCountStatus = "Snapshot within last 24 hours"; IsCustomEntity = $false
                IsManaged = $true; IsVirtualEntity = $false; IsActivity = $false
                IsIntersect = $false; OwnershipType = "UserOwned"; PrimaryIdAttribute = "accountid"
                PrimaryNameAttribute = "name"
            }
        )
        $customColumns = @(
            [pscustomobject]@{ TableLogicalName = "account"; LogicalName = "contoso_code"; MetadataId = [guid]::NewGuid() }
        )
        $customRelationships = @()
        $alternateKeys = @(
            [pscustomobject]@{ TableLogicalName = "account"; LogicalName = "contoso_accountkey"; KeyAttributes = "contoso_code" }
        )
        $solutions = @(
            [pscustomobject]@{
                SolutionId = [guid]::NewGuid(); UniqueName = "ContosoCore"; FriendlyName = "Contoso Core"
                Version = "1.0.0.0"; IsManaged = $false; PublisherFriendlyName = "Contoso"
            }
        )
        $environmentVariables = @(
            [pscustomobject]@{ SchemaName = "contoso_ApiKey"; WasRedacted = $true }
        )
        $identityData = [pscustomobject]@{
            Users = @([pscustomobject]@{ systemuserid = [guid]::NewGuid() })
            BusinessUnits = @(); Teams = @(); Roles = @(); TeamMemberships = @(); UserRoles = @(); TeamRoles = @()
        }
        $platformResources = @{
            "model-driven-apps"    = @([pscustomobject]@{ appmoduleid = [guid]::NewGuid() })
            "canvas-apps"          = @()
            "workflows-and-flows"  = @([pscustomobject]@{ category = 5 })
            "copilot-agents"       = @()
            "connection-references" = @()
        }
        $customCodeData = @{
            "plugin-assemblies" = @(); "plugin-types" = @(); "plugin-steps" = @()
            "custom-apis" = @(); "service-endpoints" = @(); "web-resources" = @()
            "entity-data-sources" = @()
        }
        Add-CollectionStatus -Collector "Self-test collector" -Status "Success" -Message "Synthetic data"
        $reportPath = Join-Path $bundleDirectory "report.html"
        New-DiagnosticHtmlReport `
            -OrganizationDetail $organizationDetail `
            -PacEnvironment $pacEnvironment `
            -TableRows $tableRows `
            -CustomColumns $customColumns `
            -CustomRelationships $customRelationships `
            -AlternateKeys $alternateKeys `
            -Solutions $solutions `
            -EnvironmentVariables $environmentVariables `
            -IdentityData $identityData `
            -PlatformResources $platformResources `
            -CustomCodeData $customCodeData `
            -VirtualTables @() `
            -IntegrationCandidates @() `
            -Path $reportPath
        Write-OutputReadme -Path (Join-Path $bundleDirectory "READ-ME-FIRST.txt") -OrganizationDetail $organizationDetail
        Write-Manifest -Directory $bundleDirectory -OrganizationDetail $organizationDetail

        if (-not (Test-Path -LiteralPath $reportPath) -or
            -not (Test-Path -LiteralPath (Join-Path $bundleDirectory "manifest.json"))) {
            throw "Report or manifest self-test failed."
        }

        $reportContent = [System.IO.File]::ReadAllText($reportPath)
        if ($reportContent -notmatch "Schema type: Standard" -or $reportContent -notmatch "Contoso Finance") {
            throw "Synthetic report content self-test failed."
        }

        $zipPath = Join-Path $tempDirectory "bundle.zip"
        $null = New-MigZip -SourceDirectory $bundleDirectory -ZipPath $zipPath
        if (-not (Test-Path -LiteralPath $zipPath)) {
            throw "ZIP creation self-test failed."
        }

        Write-Host "Self-test passed." -ForegroundColor Green
    }
    finally {
        if (Test-Path -LiteralPath $tempDirectory) {
            Remove-Item -LiteralPath $tempDirectory -Recurse -Force
        }
    }
}

function Invoke-Main {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    Write-Host ""
    Write-Host "======================================================================" -ForegroundColor Magenta
    Write-Host "  Dataverse Migration Diagnostics" -ForegroundColor White
    Write-Host "  Read-only collector for Standard-to-Full migration planning" -ForegroundColor Gray
    Write-Host "======================================================================" -ForegroundColor Magenta
    Write-Host ""

    $pacEnvironment = Invoke-Collector -Name "PAC profile and target selection" -Required -Action {
        Select-PacEnvironment
    }

    $orgUrl = ([string](Get-PropertyValue -Object $pacEnvironment -Name "OrgUrl")).TrimEnd("/")
    $friendlyName = [string](Get-PropertyValue -Object $pacEnvironment -Name "FriendlyName" -Default "Dataverse")
    $environmentId = [string](Get-PropertyValue -Object $pacEnvironment -Name "EnvironmentId")

    Write-Host ""
    Write-Status "Selected environment" "Info"
    Write-Host "  Name: $friendlyName"
    Write-Host "  URL:  $orgUrl"
    Write-Host "  ID:   $environmentId"
    Write-Host ""

    if (-not $NonInteractive) {
        $confirmation = Read-Host "Continue with this environment? [Y/n]"
        if ($confirmation -match "^(?i)n(o)?$") {
            Write-Status "Collection cancelled. No environment changes were made." "Warning"
            return
        }
    }

    $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $requestedOutputDirectory = $script:RequestedOutputDirectory
    if ([string]::IsNullOrWhiteSpace($requestedOutputDirectory)) {
        $desktop = [Environment]::GetFolderPath("Desktop")
        if ([string]::IsNullOrWhiteSpace($desktop)) {
            $desktop = (Get-Location).Path
        }
        $folderName = "Dataverse-Diagnostics-{0}-{1}" -f (Convert-ToSafeFileName $friendlyName), $timestamp
        $requestedOutputDirectory = Join-Path $desktop $folderName
    }

    $resolvedParent = Split-Path -Parent ([System.IO.Path]::GetFullPath($requestedOutputDirectory))
    if (-not (Test-Path -LiteralPath $resolvedParent)) {
        New-Item -ItemType Directory -Path $resolvedParent -Force | Out-Null
    }
    New-Item -ItemType Directory -Path $requestedOutputDirectory -Force | Out-Null
    $script:OutputDirectory = [System.IO.Path]::GetFullPath($requestedOutputDirectory)
    $script:LogPath = Join-Path $script:OutputDirectory "diagnostic.log"
    Write-Utf8Text -Path $script:LogPath -Content ""

    Write-Status "Output folder: $($script:OutputDirectory)" "Info"

    Write-Status "[1/10] Signing in to Dataverse with a Microsoft public client..." "Info"
    $token = Invoke-Collector -Name "Dataverse public-client sign-in" -Required -Action {
        Get-DataverseAccessToken `
            -OrgUrl $orgUrl `
            -TenantIdOverride $TenantId `
            -ClientIdOverride $ClientId
    }

    $script:ApiBase = "$orgUrl/api/data/$($script:ApiVersion)/"
    $script:Headers = @{
        Authorization      = "Bearer $token"
        Accept             = "application/json"
        "OData-MaxVersion" = "4.0"
        "OData-Version"    = "4.0"
        Prefer             = 'odata.maxpagesize=5000,odata.include-annotations="*"'
    }
    $token = $null

    Write-Status "[2/10] Reading organization and schema details..." "Info"
    $organizationResponse = Invoke-Collector -Name "Organization details and schema type" -Required -Action {
        Invoke-DataverseRequest -Path "RetrieveCurrentOrganization(AccessType=@p1)?@p1=Microsoft.Dynamics.CRM.EndpointAccessType'Default'"
    }
    $organizationDetail = Get-PropertyValue -Object $organizationResponse -Name "Detail"
    if ($null -eq $organizationDetail) {
        throw "RetrieveCurrentOrganization didn't return organization details."
    }

    if ([string]::IsNullOrWhiteSpace($environmentId)) {
        $environmentId = [string](Get-PropertyValue -Object $organizationDetail -Name "EnvironmentId")
    }

    $environmentSummary = [ordered]@{
        CollectorVersion    = $script:CollectorVersion
        GeneratedUtc        = (Get-Date).ToUniversalTime().ToString("o")
        OrgUrl              = $orgUrl
        FriendlyName        = Get-PropertyValue -Object $organizationDetail -Name "FriendlyName"
        UniqueName          = Get-PropertyValue -Object $organizationDetail -Name "UniqueName"
        EnvironmentId       = Get-PropertyValue -Object $organizationDetail -Name "EnvironmentId"
        OrganizationId      = Get-PropertyValue -Object $organizationDetail -Name "OrganizationId"
        OrganizationVersion = Get-PropertyValue -Object $organizationDetail -Name "OrganizationVersion"
        OrganizationType    = Get-PropertyValue -Object $organizationDetail -Name "OrganizationType"
        SchemaType          = Get-PropertyValue -Object $organizationDetail -Name "SchemaType"
        State               = Get-PropertyValue -Object $organizationDetail -Name "State"
        Geo                 = Get-PropertyValue -Object $organizationDetail -Name "Geo"
        TenantId            = Get-PropertyValue -Object $organizationDetail -Name "TenantId"
        ErpUrl              = Get-PropertyValue -Object $pacEnvironment -Name "ErpUrl"
        ErpVersion          = Get-PropertyValue -Object $pacEnvironment -Name "ErpVersion"
    }
    Write-JsonFile -Path (Join-Path $script:OutputDirectory "environment-summary.json") -Value $environmentSummary -Depth 8

    Write-Status "  Schema type: $($environmentSummary.SchemaType)" $(if ($environmentSummary.SchemaType -eq "Standard") { "Warning" } else { "Success" })

    Write-Status "[3/10] Inventorying Dataverse tables and record counts..." "Info"
    $entityMetadata = @(Invoke-Collector -Name "Dataverse table metadata" -Required -Action {
        Get-EntityMetadata
    })

    $recordCounts = @{}
    if ($SkipRecordCounts) {
        Add-CollectionStatus -Collector "Dataverse record count snapshots" -Status "Skipped" -Message "Skipped by command-line option."
    }
    else {
        $recordCountsResult = Invoke-Collector -Name "Dataverse record count snapshots" -Action {
            Get-RecordCountSnapshot -EntityMetadata $entityMetadata
        }
        if ($recordCountsResult) {
            $recordCounts = $recordCountsResult
        }
    }

    $tableRows = @(Convert-EntityMetadataRows -Metadata $entityMetadata -RecordCounts $recordCounts)
    $tablesWithData = @($tableRows | Where-Object { $null -ne $_.RecordCount -and [long]$_.RecordCount -gt 0 } | Sort-Object -Property @{ Expression = { [long]$_.RecordCount }; Descending = $true })
    $customTables = @($tableRows | Where-Object { $_.IsCustomEntity -eq $true } | Sort-Object LogicalName)
    $virtualTables = @($tableRows | Where-Object { $_.IsVirtualEntity -eq $true } | Sort-Object LogicalName)
    $integrationCandidates = @(
        $tableRows |
            Where-Object {
                ($_.LogicalName + " " + $_.DisplayName + " " + $_.SchemaName) -match "(?i)(mserp|finops|finance.?and.?operations|d365fo|dual.?write|virtual.?entity|cdsvirtual|\berp\b)"
            } |
            Sort-Object LogicalName
    )

    $tableColumns = @(
        "DisplayName", "LogicalName", "SchemaName", "EntitySetName", "MetadataId", "RecordCount",
        "RecordCountStatus", "IsCustomEntity", "IsManaged", "IsVirtualEntity", "IsActivity",
        "IsIntersect", "IsPrivate", "OwnershipType", "PrimaryIdAttribute", "PrimaryNameAttribute",
        "DataProviderId", "DataSourceId", "ExternalName", "ExternalCollectionName"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "table-record-counts.csv") -Rows $tableRows -Columns $tableColumns
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "tables-with-data.csv") -Rows $tablesWithData -Columns $tableColumns
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "record-count-errors.csv") -Rows $script:RecordCountErrors.ToArray() -Columns @(
        "LogicalName", "Reason"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "custom-tables.csv") -Rows $customTables -Columns $tableColumns
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "virtual-tables.csv") -Rows $virtualTables -Columns $tableColumns
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "fo-integration-candidate-tables.csv") -Rows $integrationCandidates -Columns $tableColumns

    Write-Status "[4/10] Inventorying customized schema and solutions..." "Info"
    $customColumnsResult = Invoke-Collector -Name "Custom columns" -Action { Get-CustomColumnRows }
    $customColumns = if ($null -eq $customColumnsResult) { [object[]]@() } else { @($customColumnsResult) }
    $customRelationshipsResult = Invoke-Collector -Name "Custom relationships" -Action { Get-CustomRelationshipRows }
    $customRelationships = if ($null -eq $customRelationshipsResult) { [object[]]@() } else { @($customRelationshipsResult) }
    $alternateKeysResult = Invoke-Collector -Name "Alternate keys" -Action { Get-AlternateKeyRows }
    $alternateKeys = if ($null -eq $alternateKeysResult) { [object[]]@() } else { @($alternateKeysResult) }
    $customGlobalChoicesResult = Invoke-Collector -Name "Custom global choices" -Action { Get-CustomGlobalChoiceRows }
    $customGlobalChoices = if ($null -eq $customGlobalChoicesResult) { [object[]]@() } else { @($customGlobalChoicesResult) }
    $solutionData = Invoke-Collector -Name "Solutions and unmanaged solution components" -Action {
        Get-SolutionsAndComponents
    }
    if ($null -eq $solutionData) {
        $solutionData = [pscustomobject]@{ Solutions = @(); Components = @() }
    }

    $componentObjectIds = @{}
    foreach ($component in @($solutionData.Components)) {
        $objectId = [string]$component.ObjectId
        if ($objectId) {
            $componentObjectIds[$objectId.ToLowerInvariant()] = $true
        }
    }
    foreach ($row in $customTables) {
        $row | Add-Member -NotePropertyName "InExplicitUnmanagedSolution" -NotePropertyValue $componentObjectIds.ContainsKey(([string]$row.MetadataId).ToLowerInvariant()) -Force
    }
    foreach ($row in $customColumns) {
        $row | Add-Member -NotePropertyName "InExplicitUnmanagedSolution" -NotePropertyValue $componentObjectIds.ContainsKey(([string]$row.MetadataId).ToLowerInvariant()) -Force
    }
    foreach ($row in $customRelationships) {
        $row | Add-Member -NotePropertyName "InExplicitUnmanagedSolution" -NotePropertyValue $componentObjectIds.ContainsKey(([string]$row.MetadataId).ToLowerInvariant()) -Force
    }

    Write-CsvFile -Path (Join-Path $script:OutputDirectory "custom-tables.csv") -Rows $customTables -Columns ($tableColumns + "InExplicitUnmanagedSolution")
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "custom-columns.csv") -Rows $customColumns -Columns @(
        "TableLogicalName", "DisplayName", "LogicalName", "SchemaName", "MetadataId", "AttributeType",
        "AttributeTypeName", "RequiredLevel", "AutoNumberFormat", "ExternalName", "IsSecured", "SourceType",
        "IsValidForCreate", "IsValidForRead", "IsValidForUpdate", "IsManaged", "InExplicitUnmanagedSolution"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "custom-relationships.csv") -Rows $customRelationships -Columns @(
        "SchemaName", "MetadataId", "RelationshipType", "IsCustomRelationship", "IsManaged",
        "IntroducedVersion", "InExplicitUnmanagedSolution"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "alternate-keys.csv") -Rows $alternateKeys -Columns @(
        "TableLogicalName", "DisplayName", "LogicalName", "SchemaName", "MetadataId",
        "KeyAttributes", "EntityKeyIndexStatus", "IsManaged"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "custom-global-choices.csv") -Rows $customGlobalChoices -Columns @(
        "ChoiceName", "ChoiceDisplayName", "ChoiceMetadataId", "OptionSetType", "IsManaged",
        "OptionValue", "OptionLabel", "OptionDescription"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "solutions.csv") -Rows @($solutionData.Solutions) -Columns @(
        "SolutionId", "UniqueName", "FriendlyName", "Version", "IsManaged", "IsVisible", "InstalledOn",
        "ModifiedOn", "PublisherId", "PublisherUniqueName", "PublisherFriendlyName",
        "PublisherCustomizationPrefix", "Description"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "solution-components.csv") -Rows @($solutionData.Components) -Columns @(
        "SolutionUniqueName", "SolutionFriendlyName", "SolutionId", "SolutionComponentId", "ComponentType",
        "ComponentTypeName", "ObjectId", "RootSolutionComponentId", "RootComponentBehavior", "IsMetadata"
    )

    $knownFoSolutionNames = @(
        "Dynamics365Company",
        "MicrosoftOperationsVESupport",
        "MicrosoftOperationsERPCatalog",
        "MicrosoftOperationsERPVE"
    )
    $foSolutions = @(
        $solutionData.Solutions |
            Where-Object {
                $uniqueName = [string]$_.UniqueName
                $friendlyNameValue = [string]$_.FriendlyName
                ($knownFoSolutionNames -contains $uniqueName) -or
                (($uniqueName + " " + $friendlyNameValue) -match "(?i)(MicrosoftOperations|Finance.?and.?Operations|Dual.?write|Dynamics365Company)")
            }
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "fo-related-solutions.csv") -Rows $foSolutions -Columns @(
        "SolutionId", "UniqueName", "FriendlyName", "Version", "IsManaged", "PublisherFriendlyName", "InstalledOn"
    )

    Write-Status "[5/10] Inventorying environment variables, identities, and ownership..." "Info"
    $environmentVariableResult = Invoke-Collector -Name "Environment variables" -Action {
        Get-EnvironmentVariableRows
    }
    $environmentVariables = if ($null -eq $environmentVariableResult) { [object[]]@() } else { @($environmentVariableResult) }
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "environment-variables.csv") -Rows $environmentVariables -Columns @(
        "SchemaName", "DisplayName", "Description", "Type", "TypeName", "CurrentValue", "DefaultValue",
        "HasCurrentValue", "WasRedacted", "ValueSchema", "SecretStore", "IsManaged", "DefinitionId",
        "EnvironmentVariableValueId", "DefinitionModifiedOn", "ValueModifiedOn"
    )

    $identityData = Invoke-Collector -Name "Users, teams, business units, and security roles" -Action {
        Get-IdentityData
    }
    if ($null -eq $identityData) {
        $identityData = [pscustomobject]@{
            Users = @(); BusinessUnits = @(); Teams = @(); Roles = @()
            TeamMemberships = @(); UserRoles = @(); TeamRoles = @()
        }
    }

    $userOutputColumns = @(
        "systemuserid", "azureactivedirectoryobjectid", "applicationid", "accessmode", "isdisabled",
        "userlicensetype", "_businessunitid_value", "createdon", "modifiedon"
    )
    if (-not $ExcludePersonalData) {
        $userOutputColumns += @("fullname", "domainname", "internalemailaddress")
    }
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "users.csv") -Rows @($identityData.Users) -Columns $userOutputColumns
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "business-units.csv") -Rows @($identityData.BusinessUnits) -Columns @(
        "businessunitid", "name", "_parentbusinessunitid_value", "isdisabled", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "teams.csv") -Rows @($identityData.Teams) -Columns @(
        "teamid", "name", "teamtype", "azureactivedirectoryobjectid", "membershiptype",
        "_businessunitid_value", "_administratorid_value", "isdefault", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "team-memberships.csv") -Rows @($identityData.TeamMemberships) -Columns @("teamid", "systemuserid")
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "security-roles.csv") -Rows @($identityData.Roles) -Columns @(
        "roleid", "name", "roletemplateid", "_businessunitid_value", "iscustomizable", "ismanaged", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "security-role-user-assignments.csv") -Rows @($identityData.UserRoles) -Columns @("systemuserid", "roleid")
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "security-role-team-assignments.csv") -Rows @($identityData.TeamRoles) -Columns @("teamid", "roleid")

    $referenceData = Invoke-Collector -Name "Organization settings and currencies" -Action {
        Get-MigrationReferenceData
    }
    if ($null -eq $referenceData) {
        $referenceData = [pscustomobject]@{ OrganizationSettings = @(); Currencies = @() }
    }
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "organization-settings.csv") -Rows @($referenceData.OrganizationSettings) -Columns @(
        "organizationid", "name", "_basecurrencyid_value", "languagecode", "localeid", "timezonecode",
        "pricingdecimalprecision", "fullnameconventioncode", "fiscalcalendarstart", "fiscalperiodtype",
        "fiscalsettingsupdated", "blockedattachments", "maxuploadfilesize"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "transaction-currencies.csv") -Rows @($referenceData.Currencies) -Columns @(
        "transactioncurrencyid", "currencyname", "isocurrencycode", "currencysymbol", "exchangerate",
        "currencyprecision", "statecode", "statuscode", "createdon", "modifiedon"
    )

    Write-Status "[6/10] Inventorying apps, flows, agents, and ALM dependencies..." "Info"
    $platformResources = Invoke-Collector -Name "Dataverse app, flow, agent, and connection-reference inventory" -Action {
        Get-PlatformResourceData
    }
    if ($null -eq $platformResources) {
        $platformResources = @{}
    }
    foreach ($name in @("model-driven-apps", "canvas-apps", "workflows-and-flows", "copilot-agents", "connection-references")) {
        if (-not $platformResources.ContainsKey($name)) {
            $platformResources[$name] = @()
        }
    }
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "model-driven-apps.csv") -Rows @($platformResources["model-driven-apps"]) -Columns @(
        "appmoduleid", "name", "uniquename", "version", "ismanaged", "statecode", "statuscode", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "canvas-apps.csv") -Rows @($platformResources["canvas-apps"]) -Columns @(
        "canvasappid", "name", "displayname", "description", "status", "createdtime", "lastmodifiedtime", "_ownerid_value", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "workflows-and-flows.csv") -Rows @($platformResources["workflows-and-flows"]) -Columns @(
        "workflowid", "name", "uniquename", "category", "type", "mode", "primaryentity", "statecode", "statuscode", "_ownerid_value", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "copilot-agents.csv") -Rows @($platformResources["copilot-agents"]) -Columns @(
        "botid", "name", "schemaname", "description", "statecode", "statuscode", "_ownerid_value", "createdon", "modifiedon"
    )
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "connection-references.csv") -Rows @($platformResources["connection-references"]) -Columns @(
        "connectionreferenceid", "connectionreferencelogicalname", "connectionreferencedisplayname",
        "connectionid", "connectorid", "ismanaged", "statecode", "statuscode", "createdon", "modifiedon"
    )

    Write-Status "[7/10] Inventorying custom code and external endpoints..." "Info"
    $customCodeData = Invoke-Collector -Name "Plug-ins, custom APIs, service endpoints, and web resources" -Action {
        Get-CustomCodeAndIntegrationData
    }
    if ($null -eq $customCodeData) {
        $customCodeData = @{}
    }
    foreach ($name in @("plugin-assemblies", "plugin-types", "plugin-steps", "custom-apis", "service-endpoints", "web-resources", "entity-data-sources")) {
        if (-not $customCodeData.ContainsKey($name)) {
            $customCodeData[$name] = @()
        }
    }
    $customCodeColumns = @{
        "plugin-assemblies"   = @("pluginassemblyid", "name", "version", "culture", "publickeytoken", "isolationmode", "sourcetype", "ismanaged", "createdon", "modifiedon")
        "plugin-types"        = @("plugintypeid", "typename", "friendlyname", "name", "_pluginassemblyid_value", "isworkflowactivity", "ismanaged", "createdon", "modifiedon")
        "plugin-steps"        = @("sdkmessageprocessingstepid", "name", "stage", "mode", "rank", "filteringattributes", "statecode", "statuscode", "_eventhandler_value", "_sdkmessagefilterid_value", "ismanaged", "createdon", "modifiedon")
        "custom-apis"         = @("customapiid", "name", "uniquename", "displayname", "description", "bindingtype", "boundentitylogicalname", "isfunction", "isprivate", "ismanaged", "createdon", "modifiedon")
        "service-endpoints"   = @("serviceendpointid", "name", "contract", "connectionmode", "authtype", "namespaceaddress", "path", "solutionnamespace", "ismanaged", "createdon", "modifiedon")
        "web-resources"       = @("webresourceid", "name", "displayname", "webresourcetype", "ismanaged", "createdon", "modifiedon")
        "entity-data-sources" = @("entitydatasourceid", "name", "entitydatasource", "ismanaged", "createdon", "modifiedon")
    }
    foreach ($name in $customCodeColumns.Keys) {
        Write-CsvFile -Path (Join-Path $script:OutputDirectory "$name.csv") -Rows @($customCodeData[$name]) -Columns $customCodeColumns[$name]
    }

    Write-Status "[8/10] Attempting preview Power Platform inventory enrichment..." "Info"
    $inventoryData = $null
    if ($SkipInventoryApi) {
        Add-CollectionStatus -Collector "Power Platform inventory API" -Status "Skipped" -Message "Skipped by command-line option."
    }
    elseif ([string]::IsNullOrWhiteSpace($environmentId)) {
        Add-CollectionStatus -Collector "Power Platform inventory API" -Status "Skipped" -Message "Environment ID was unavailable."
    }
    else {
        $inventoryData = Invoke-Collector -Name "Power Platform inventory API" -Action {
            Invoke-InventoryApiCollection -EnvironmentId $environmentId -DestinationDirectory $script:OutputDirectory
        }
    }

    Write-Status "[9/10] Building the customer-readable report..." "Info"
    Write-CsvFile -Path (Join-Path $script:OutputDirectory "collection-status.csv") -Rows $script:CollectionStatus.ToArray() -Columns @(
        "Collector", "Status", "Message", "DurationMs"
    )
    Write-OutputReadme -Path (Join-Path $script:OutputDirectory "READ-ME-FIRST.txt") -OrganizationDetail $organizationDetail
    New-DiagnosticHtmlReport `
        -OrganizationDetail $organizationDetail `
        -PacEnvironment $pacEnvironment `
        -TableRows $tableRows `
        -CustomColumns $customColumns `
        -CustomRelationships $customRelationships `
        -AlternateKeys $alternateKeys `
        -Solutions @($solutionData.Solutions) `
        -EnvironmentVariables $environmentVariables `
        -IdentityData $identityData `
        -PlatformResources $platformResources `
        -CustomCodeData $customCodeData `
        -VirtualTables $virtualTables `
        -IntegrationCandidates $integrationCandidates `
        -Path (Join-Path $script:OutputDirectory "report.html")

    $failedCollectors = @($script:CollectionStatus | Where-Object { $_.Status -eq "Failed" })
    Write-Status "[10/10] Creating the ZIP bundle..." "Info"
    if ($failedCollectors.Count -gt 0) {
        Write-Status "$($failedCollectors.Count) optional collector(s) failed. Review collection-status.csv before sharing." "Warning"
    }
    else {
        Write-Status "All requested collectors completed. Review the bundle before sharing." "Success"
    }

    # The manifest is a convenience for reviewers; a hashing or file problem here must not cost the whole collection.
    try {
        Write-Manifest -Directory $script:OutputDirectory -OrganizationDetail $organizationDetail
    }
    catch {
        Add-CollectionStatus -Collector "SHA-256 manifest" -Status "Failed" -Message $_.Exception.Message
        Write-Status "  The file manifest couldn't be created ($($_.Exception.Message)). Continuing without it." "Warning"
    }

    $zipPath = $script:OutputDirectory.TrimEnd("\") + ".zip"
    try {
        $zipPath = New-MigZip -SourceDirectory $script:OutputDirectory -ZipPath $zipPath
    }
    catch {
        $zipPath = "not created: $($_.Exception.Message)"
        Write-Status "  The ZIP couldn't be created. Zip the folder $($script:OutputDirectory) yourself and send it." "Warning"
    }

    Write-Host ""
    Write-Host "======================================================================" -ForegroundColor Green
    Write-Host "  Diagnostic collection complete" -ForegroundColor Green
    Write-Host "======================================================================" -ForegroundColor Green
    Write-Host "  Report: $(Join-Path $script:OutputDirectory 'report.html')"
    Write-Host "  ZIP:    $zipPath"
    Write-Host "  Schema: $($environmentSummary.SchemaType)"
    Write-Host ""

    if ($failedCollectors.Count -gt 0) {
        Write-Host "$($failedCollectors.Count) optional collector(s) failed. Review collection-status.csv before sharing." -ForegroundColor Yellow
    }
    else {
        Write-Host "All requested collectors completed. Review the bundle before sharing." -ForegroundColor Green
    }
}

if ($Preflight) {
    $preflightFolder = $script:RequestedOutputDirectory
    if ([string]::IsNullOrWhiteSpace($preflightFolder)) {
        $preflightFolder = [Environment]::GetFolderPath("Desktop")
        if ([string]::IsNullOrWhiteSpace($preflightFolder)) { $preflightFolder = (Get-Location).Path }
    }
    $preflightFile = Join-Path $preflightFolder ("Dataverse-Diagnostics-Preflight-{0}.txt" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
    $preflightUrls = @()
    if ($EnvironmentUrl) { $preflightUrls += $EnvironmentUrl }
    exit (Invoke-MigPreflight -Tool "Dataverse Migration Diagnostics" -Version $script:CollectorVersion -Urls $preflightUrls -OutFile $preflightFile -NeedsPac)
}
elseif ($SelfTest) {
    Invoke-SelfTest
}
else {
    try {
        Invoke-Main
    }
    catch {
        Write-Host ""
        Write-Status "Collection stopped: $($_.Exception.Message)" "Error"
        Write-Host "No changes were made to the Dataverse environment." -ForegroundColor Gray
        exit 1
    }
}
