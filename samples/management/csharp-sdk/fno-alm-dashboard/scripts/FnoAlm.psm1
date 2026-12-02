#requires -Version 5.1
<#
.SYNOPSIS
    PowerShell wrappers around the Power Platform CLI (full .NET Framework build) for
    Finance and Operations X++ build and deployment on Azure DevOps agents.

.DESCRIPTION
    Every Finance and Operations operation in the FnO ALM demo pipelines goes through this module:

      Install-PacCli            Download + pin the Microsoft.PowerApps.CLI (.NET Framework) package.
      Connect-PacEnvironment    pac auth create --azureDevOpsFederated using a WIF service connection.
      Get-FederatedAccessToken  Exchange the pipeline OIDC token for an Entra token (Dataverse, PP API).
      Restore-XppBuildPackages  Restore the official X++ compiler + reference NuGet packages.
      Register-XppSdk           Assemble a slim PackagesLocalDirectory and register it for PAC.
      Set-XppModelVersion       Stamp the model descriptor with the pipeline build number.
      Invoke-XppCompile         pac package compile --package-type erp.
      Invoke-ErpPackageDeploy   pac package deploy --package-type erp, with a time budget and hand-off.
      Wait-ErpDeployment        Poll the deployment's Dataverse async operation until it finishes.
      Get-FinOpsEnvironmentInfo Power Platform API dynamics/finopsproperties for an environment.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Runs on Windows PowerShell 5.1 (self-hosted agents) and PowerShell 7 (Microsoft-hosted agents).
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

function Write-Utf8File([string]$Path, [string]$Text) {
    # Windows PowerShell's Set-Content -Encoding UTF8 adds a byte order mark; PAC and the dashboard expect plain UTF-8.
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}

$script:PacExe = $env:PAC_EXE
$script:DevToolsBase = 'https://developertools.powerplatform.microsoft.com/api/clientmetadata'

# --------------------------------------------------------------------------------------------
# Logging helpers (Azure Pipelines logging commands degrade gracefully when run locally)
# --------------------------------------------------------------------------------------------

function Write-Section([string]$Message) { Write-Host "##[section]$Message" }
function Write-PipelineWarning([string]$Message) { Write-Host "##vso[task.logissue type=warning]$Message" }

function Set-PipelineVariable {
    param([Parameter(Mandatory)][string]$Name, [AllowEmptyString()][string]$Value, [switch]$Output, [switch]$Secret)
    $flags = @()
    if ($Output) { $flags += 'isOutput=true' }
    if ($Secret) { $flags += 'issecret=true' }
    $suffix = if ($flags) { ';' + ($flags -join ';') } else { '' }
    Write-Host "##vso[task.setvariable variable=$Name$suffix]$Value"
    Set-Item -Path "env:$Name" -Value $Value
}

function Add-BuildTag([Parameter(Mandatory)][string]$Tag) { Write-Host "##vso[build.addbuildtag]$Tag" }

function Get-PacExe {
    if ($script:PacExe -and (Test-Path $script:PacExe)) { return $script:PacExe }
    if ($env:PAC_EXE -and (Test-Path $env:PAC_EXE)) { $script:PacExe = $env:PAC_EXE; return $script:PacExe }
    throw 'PAC CLI is not installed for this job. Call Install-PacCli first.'
}

function Invoke-Pac {
    # Simple function (not advanced) so pac-style arguments such as --name pass through $args untouched.
    $pac = Get-PacExe
    Write-Host "> pac $($args -join ' ')"
    & $pac @args | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "pac $($args[0]) $($args[1]) failed with exit code $LASTEXITCODE." }
}

# --------------------------------------------------------------------------------------------
# PAC CLI install (full .NET Framework build)
# --------------------------------------------------------------------------------------------

function Install-PacCli {
    <#
    .SYNOPSIS Installs a pinned Microsoft.PowerApps.CLI (.NET Framework) package and returns pac.exe.
    .PARAMETER LocalPacPath
        Use an already-installed pac.exe instead of downloading. Use this on self-hosted agents that
        cannot reach nuget.org (for example behind a corporate firewall).
    #>
    [CmdletBinding()]
    param(
        [string]$Version = '2.12.2',
        [string]$LocalPacPath,
        [string]$InstallRoot = $(if ($env:AGENT_TOOLSDIRECTORY) { Join-Path $env:AGENT_TOOLSDIRECTORY 'Microsoft.PowerApps.CLI' } else { Join-Path ([IO.Path]::GetTempPath()) 'Microsoft.PowerApps.CLI' }),
        [string]$PackageSource = 'https://www.nuget.org/api/v2/package'
    )
    Write-Section "Install PAC CLI $Version (.NET Framework)"
    if ($LocalPacPath) {
        $pac = if ((Get-Item $LocalPacPath).PSIsContainer) { Join-Path $LocalPacPath 'pac.exe' } else { $LocalPacPath }
        if (-not (Test-Path $pac)) { throw "Local PAC CLI not found at '$pac'." }
        Write-Host "Using locally installed PAC CLI: $pac"
    }
    else {
        $target = Join-Path $InstallRoot $Version
        $pac = Join-Path $target 'tools\pac.exe'
        if (-not (Test-Path $pac)) {
            New-Item -ItemType Directory -Force -Path $target | Out-Null
            $nupkg = Join-Path $target "Microsoft.PowerApps.CLI.$Version.nupkg"
            $url = "$PackageSource/Microsoft.PowerApps.CLI/$Version"
            Write-Host "Downloading $url"
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri $url -OutFile $nupkg -UseBasicParsing
            Write-Host 'Extracting package'
            & tar.exe -xf $nupkg -C $target
            if ($LASTEXITCODE -ne 0) { throw "Failed to extract $nupkg." }
        }
        else { Write-Host "PAC CLI $Version already present at $pac" }
    }

    $banner = (& $pac | Out-String)
    if ($banner -notmatch 'Version:\s*(?<v>\S+)\s*\((?<rt>[^)]*)\)') { throw "Could not read the PAC CLI version from '$pac'." }
    $pacVersion = $Matches.v
    $runtime = $Matches.rt
    Write-Host "PAC CLI $pacVersion [$runtime]"
    if (-not $runtime.Contains('.NET Framework')) {
        Write-PipelineWarning "PAC CLI at '$pac' is not the .NET Framework build. X++ compile and erp deploy require it."
    }
    $script:PacExe = $pac
    Set-PipelineVariable -Name 'PAC_EXE' -Value $pac
    Write-Host "##vso[task.prependpath]$(Split-Path $pac)"
    Set-PipelineVariable -Name 'PAC_VERSION' -Value $pacVersion
    return $pac
}

# --------------------------------------------------------------------------------------------
# Workload identity federation (no secrets)
# --------------------------------------------------------------------------------------------

function Get-AdoOidcRequestUrl {
    param([Parameter(Mandatory)][string]$ServiceConnectionId)
    foreach ($name in 'SYSTEM_COLLECTIONURI', 'SYSTEM_TEAMPROJECTID', 'SYSTEM_HOSTTYPE', 'SYSTEM_PLANID', 'SYSTEM_JOBID') {
        if (-not (Get-Item "env:$name" -ErrorAction SilentlyContinue)) { throw "$name is not set. Run inside an Azure Pipelines job." }
    }
    if (-not $env:SYSTEM_ACCESSTOKEN) { throw 'SYSTEM_ACCESSTOKEN is not mapped. Add env: SYSTEM_ACCESSTOKEN: $(System.AccessToken) to the step.' }
    $collection = $env:SYSTEM_COLLECTIONURI.TrimEnd('/') + '/'
    return "$collection$env:SYSTEM_TEAMPROJECTID/_apis/distributedtask/hubs/$env:SYSTEM_HOSTTYPE/plans/$env:SYSTEM_PLANID/jobs/$env:SYSTEM_JOBID/oidctoken?serviceConnectionId=$ServiceConnectionId&api-version=7.2-preview.1"
}

function Get-FederatedAccessToken {
    <#
    .SYNOPSIS Exchanges the job's OIDC token (for a WIF service connection) for an Entra access token.
    .PARAMETER Scope e.g. https://contoso.crm.dynamics.com//.default or https://api.powerplatform.com/.default
    #>
    param(
        [Parameter(Mandatory)][string]$ServiceConnectionId,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ApplicationId,
        [Parameter(Mandatory)][string]$Scope
    )
    $oidc = Invoke-RestMethod -Method Post -Uri (Get-AdoOidcRequestUrl $ServiceConnectionId) `
        -Headers @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" } -ContentType 'application/json' -Body '{}'
    $body = @{
        client_id             = $ApplicationId
        scope                 = $Scope
        grant_type            = 'client_credentials'
        client_assertion_type = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        client_assertion      = $oidc.oidcToken
    }
    $token = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded'
    Write-Host "##vso[task.setsecret]$($token.access_token)"
    return $token.access_token
}

function Connect-PacEnvironment {
    <# pac auth create --azureDevOpsFederated against a WIF service connection. #>
    param(
        [Parameter(Mandatory)][string]$EnvironmentUrl,
        [Parameter(Mandatory)][string]$ServiceConnectionId,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ApplicationId,
        [string]$Name = 'fno-alm'
    )
    Write-Section "pac auth create (workload identity federation) -> $EnvironmentUrl"
    $env:PAC_ADO_ID_TOKEN_REQUEST_URL = Get-AdoOidcRequestUrl $ServiceConnectionId
    $env:PAC_ADO_ID_TOKEN_REQUEST_TOKEN = $env:SYSTEM_ACCESSTOKEN
    $profileName = $Name.Substring(0, [Math]::Min(30, $Name.Length))
    # Self-hosted agents keep PAC auth profiles between runs; replace the one a previous run left behind.
    $profiles = & (Get-PacExe) auth list | Out-String
    if ($profiles -match "(?m)^\[\d+\].*\s$([regex]::Escape($profileName))\s") { Invoke-Pac auth delete --name $profileName }
    Invoke-Pac auth create --name $profileName --azureDevOpsFederated --tenant $TenantId --applicationId $ApplicationId --environment $EnvironmentUrl
    Invoke-Pac org who
}

# --------------------------------------------------------------------------------------------
# X++ SDK from the official NuGet packages
# --------------------------------------------------------------------------------------------

$script:XppPackages = @(
    'Microsoft.Dynamics.AX.Platform.CompilerPackage',
    'Microsoft.Dynamics.AX.Platform.DevALM.BuildXpp',
    'Microsoft.Dynamics.AX.Application1.DevALM.BuildXpp'
)

function Restore-XppBuildPackages {
    <#
    .SYNOPSIS Restores the X++ compiler and reference packages for one application build.
    .DESCRIPTION
        Source 'DevTools' requests the official packages from the Power Platform developer tools
        service (the same source as Visual Studio's "Download Dynamics 365 FnO NuGets for CI/CD"),
        authenticated with a Dataverse token. Source 'Feed' installs them from an Azure Artifacts
        feed (requires the NuGetAuthenticate task earlier in the job). Packages already in Destination
        are reused, so a persistent Destination on a self-hosted agent acts as a cache.
    #>
    param(
        [Parameter(Mandatory)][string]$AppVersion,
        [Parameter(Mandatory)][string]$Destination,
        [ValidateSet('DevTools', 'Feed')][string]$Source = 'DevTools',
        [string[]]$Packages = $script:XppPackages,
        [string]$DataverseUrl,
        [string]$AccessToken,
        [string]$FeedUrl,
        [string]$PlatformVersion
    )
    Write-Section "Restore X++ build packages for $AppVersion from $Source"
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    $ProgressPreference = 'SilentlyContinue'
    $result = [ordered]@{}
    foreach ($package in $Packages) {
        $existing = Get-ChildItem $Destination -Directory -Filter "$package.*" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike '*.partial' } | Select-Object -First 1
        if ($existing) { Write-Host "$package already restored: $($existing.Name)"; $result[$package] = $existing.FullName; continue }

        if ($Source -eq 'DevTools') {
            if (-not $DataverseUrl -or -not $AccessToken) { throw 'DataverseUrl and AccessToken are required for the DevTools source.' }
            $headers = @{ Authorization = "Bearer $AccessToken"; dataverseEnvironmentUri = $DataverseUrl.TrimEnd('/') + '/' }
            $sas = (Invoke-RestMethod -Uri "$script:DevToolsBase/nugetpackage?packageName=$package&version=$($AppVersion.Replace('.', '-'))" -Headers $headers).Trim('"')
            $fileName = [IO.Path]::GetFileName(([uri]$sas).LocalPath)
            $nupkg = Join-Path $Destination $fileName
            $sw = [Diagnostics.Stopwatch]::StartNew()
            & curl.exe --silent --show-error --fail --location --retry 3 --output $nupkg $sas
            if ($LASTEXITCODE -ne 0) { throw "Download failed for $package." }
            Write-Host ("Downloaded {0} ({1:N0} MB) in {2:N0}s" -f $fileName, ((Get-Item $nupkg).Length / 1MB), $sw.Elapsed.TotalSeconds)
        }
        else {
            if (-not $FeedUrl) { throw 'FeedUrl is required for the Feed source.' }
            $version = if ($package -like 'Microsoft.Dynamics.AX.Platform.*') { $PlatformVersion } else { $AppVersion }
            if (-not $version) { throw "PlatformVersion is required to restore $package from a feed." }
            & nuget.exe install $package -Version $version -Source $FeedUrl -OutputDirectory $Destination -NonInteractive -DirectDownload
            if ($LASTEXITCODE -ne 0) { throw "nuget install failed for $package $version." }
            $nupkg = Get-ChildItem (Join-Path $Destination "$package.$version") -Filter *.nupkg | Select-Object -First 1 -ExpandProperty FullName
        }

        $folder = Join-Path $Destination ([IO.Path]::GetFileNameWithoutExtension($nupkg))
        if (-not (Test-Path (Join-Path $folder 'ref')) -and -not (Test-Path (Join-Path $folder 'xppc.exe'))) {
            # Extract beside the target and rename at the end, so an interrupted run never leaves a half-filled cache entry.
            $staging = "$folder.partial"
            if (Test-Path $staging) { cmd /c rmdir /s /q "$staging" | Out-Null }
            New-Item -ItemType Directory -Force -Path $staging | Out-Null
            & tar.exe -xf $nupkg -C $staging
            if ($LASTEXITCODE -ne 0) { throw "Failed to extract $nupkg." }
            if (Test-Path $folder) { cmd /c rmdir /s /q "$folder" | Out-Null }
            Rename-Item -Path $staging -NewName (Split-Path $folder -Leaf)
        }
        if ($Source -eq 'DevTools') { Remove-Item $nupkg -Force }
        $result[$package] = $folder
    }
    return $result
}

function Register-XppSdk {
    <#
    .SYNOPSIS Builds a slim PackagesLocalDirectory from restored packages and registers it with PAC.
    .DESCRIPTION
        PAC CLI compiles against an "X++ SDK" registered in %LOCALAPPDATA%\Microsoft\PowerAppsCli\xpp\sdks.json.
        Instead of the full SDK (about 17 GB), this links the compiler package as bin\ and each reference
        module from the BuildXpp packages, which is all xppc, LabelC, and xppbp need.
    #>
    param(
        [Parameter(Mandatory)][string]$AppVersion,
        [Parameter(Mandatory)][System.Collections.IDictionary]$RestoredPackages,
        [Parameter(Mandatory)][string]$SdkRoot
    )
    Write-Section "Register X++ SDK $AppVersion"
    $compiler = $RestoredPackages['Microsoft.Dynamics.AX.Platform.CompilerPackage']
    if (-not $compiler -or -not (Test-Path (Join-Path $compiler 'xppc.exe'))) { throw 'The compiler package (xppc.exe) was not restored.' }
    if (Test-Path $SdkRoot) { cmd /c rmdir /s /q "$SdkRoot" | Out-Null }
    New-Item -ItemType Directory -Force -Path $SdkRoot | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $SdkRoot 'bin') -Target $compiler | Out-Null
    $modules = 0
    foreach ($entry in $RestoredPackages.GetEnumerator()) {
        $ref = Join-Path $entry.Value 'ref\net40'
        if (-not (Test-Path $ref)) { continue }
        foreach ($module in Get-ChildItem $ref -Directory) {
            $link = Join-Path $SdkRoot $module.Name
            if (-not (Test-Path $link)) { New-Item -ItemType Junction -Path $link -Target $module.FullName | Out-Null; $modules++ }
        }
    }
    $xppc = Join-Path $SdkRoot 'bin\xppc.exe'
    Write-Host "Linked $modules reference modules. xppc $((Get-Item $xppc).VersionInfo.FileVersion)"

    $registryDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\PowerAppsCli\xpp'
    $registry = Join-Path $registryDir 'sdks.json'
    New-Item -ItemType Directory -Force -Path $registryDir | Out-Null
    $entries = @()
    if (Test-Path $registry) {
        # Assign before filtering: Windows PowerShell's ConvertFrom-Json emits a JSON array as one object.
        $existing = Get-Content $registry -Raw | ConvertFrom-Json
        $entries = @($existing | Where-Object { $_ -and $_.appVersion -ne $AppVersion })
    }
    $entries += [pscustomobject][ordered]@{
        appVersion             = $AppVersion
        packagesLocalDirectory = $SdkRoot
        xppcExe                = $xppc
        labelcExe              = Join-Path $SdkRoot 'bin\LabelC.exe'
        xppbpExe               = Join-Path $SdkRoot 'bin\xppbp.exe'
        installedAt            = (Get-Date).ToUniversalTime().ToString('o')
        source                 = 'nuget'
        environmentUrl         = ''
        dataverseUrl           = ''
    }
    Write-Utf8File -Path $registry -Text (ConvertTo-Json -InputObject @($entries) -Depth 3)
    Invoke-Pac tool xpp list
    return $SdkRoot
}

function Set-XppModelVersion {
    <# Stamps a model descriptor with a four-part version (for example the pipeline build number). #>
    param([Parameter(Mandatory)][string]$DescriptorPath, [Parameter(Mandatory)][version]$Version)
    [xml]$xml = Get-Content $DescriptorPath -Raw
    $root = $xml.AxModelInfo
    foreach ($pair in @(@('VersionMajor', $Version.Major), @('VersionMinor', $Version.Minor), @('VersionBuild', [Math]::Max(0, $Version.Build)), @('VersionRevision', [Math]::Max(0, $Version.Revision)))) {
        $node = $root.SelectSingleNode($pair[0])
        if (-not $node) { $node = $xml.CreateElement($pair[0]); [void]$root.AppendChild($node) }
        $node.InnerText = [string]$pair[1]
    }
    $xml.Save($DescriptorPath)
    Write-Host "Stamped $(Split-Path $DescriptorPath -Leaf) with version $Version"
}

function Invoke-XppCompile {
    <# pac package compile --package-type erp for every model in .erp/xpp.json. Returns the deployable zips. #>
    param(
        [Parameter(Mandatory)][string]$SolutionRoot,
        [Parameter(Mandatory)][string]$AppVersion,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [switch]$SkipBestPractices
    )
    Write-Section "pac package compile --package-type erp (SDK $AppVersion)"
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    $arguments = @('package', 'compile', '--package-type', 'erp', '--solution-root', $SolutionRoot, '--app-version', $AppVersion, '--output', $OutputDirectory)
    if ($SkipBestPractices) { $arguments += '--skip-bp' }
    Push-Location $SolutionRoot
    try { Invoke-Pac @arguments } finally { Pop-Location }
    $zips = @(Get-ChildItem $OutputDirectory -Filter '*_managed.zip' -File)
    if (-not $zips) { throw "No deployable packages were produced in $OutputDirectory." }
    $zips | ForEach-Object { Write-Host ("Package: {0} ({1:N0} KB)" -f $_.Name, ($_.Length / 1KB)) }
    return $zips
}

# --------------------------------------------------------------------------------------------
# Deployment
# --------------------------------------------------------------------------------------------

function Write-NewLogLines {
    param([string]$Path, [int]$Skip)
    if (-not (Test-Path $Path)) { return $Skip }
    $lines = @(Get-Content $Path -ErrorAction SilentlyContinue)
    for ($i = $Skip; $i -lt $lines.Count; $i++) { if ($lines[$i]) { Write-Host "  $($lines[$i])" } }
    return $lines.Count
}

function Invoke-ErpPackageDeploy {
    <#
    .SYNOPSIS pac package deploy --package-type erp with a wait budget.
    .DESCRIPTION
        Finance and Operations deployments with a full database sync can run longer than a
        Microsoft-hosted job allows. pac is given MaxWaitMinutes; if the deployment is still running
        after that, the wrapper stops waiting (the deployment keeps running server-side) and returns
        the Dataverse async operation ID so a follow-up job can call Wait-ErpDeployment. On a
        self-hosted agent, give it enough minutes to finish in one job.
    #>
    param(
        [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][string]$EnvironmentUrl,
        [ValidateSet('Dev', 'Release')][string]$ReleaseType = 'Release',
        [ValidateSet('Full', 'Incremental', 'Delete')][string]$BuildType = 'Full',
        [ValidateSet('None', 'Full', 'Module', 'Incremental')][string]$DbSync = 'None',
        [int]$MaxWaitMinutes = 50
    )
    Write-Section "pac package deploy --package-type erp -> $EnvironmentUrl"
    $pac = Get-PacExe
    $arguments = @('package', 'deploy', '--package-type', 'erp', '--package', $PackagePath, '--environment', $EnvironmentUrl,
        '--release-type', $ReleaseType, '--build-type', $BuildType, '--db-sync', $DbSync)
    Write-Host "> pac $($arguments -join ' ')"

    $logDir = if ($env:AGENT_TEMPDIRECTORY) { $env:AGENT_TEMPDIRECTORY } else { [IO.Path]::GetTempPath() }
    $outLog = Join-Path $logDir "pac-deploy-$([guid]::NewGuid().ToString('N')).log"
    $errLog = "$outLog.err"
    $argumentLine = ($arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $process = Start-Process -FilePath $pac -ArgumentList $argumentLine -NoNewWindow -PassThru `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    # Caching the handle keeps ExitCode available after exit (otherwise it can be null with -PassThru).
    $null = $process.Handle

    # Stream pac output while it runs so the pipeline log shows upload and polling progress live.
    $started = Get-Date
    $deadline = $started.AddMinutes($MaxWaitMinutes)
    $printed = 0
    $lastBeat = $started
    while (-not $process.WaitForExit(15000)) {
        $printed = Write-NewLogLines -Path $outLog -Skip $printed
        if (((Get-Date) - $lastBeat).TotalMinutes -ge 5) {
            Write-Host ("  ...deploying ({0:N0} min elapsed)" -f ((Get-Date) - $started).TotalMinutes)
            $lastBeat = Get-Date
        }
        if ((Get-Date) -gt $deadline) { break }
    }
    $completed = $process.HasExited
    if (-not $completed) { Stop-Process -Id $process.Id -Force; $process.WaitForExit() }
    $printed = Write-NewLogLines -Path $outLog -Skip $printed
    if (Test-Path $errLog) { Get-Content $errLog | Where-Object { $_ } | ForEach-Object { Write-Host "  $_" } }
    $output = (Get-Content $outLog -Raw -ErrorAction SilentlyContinue) + (Get-Content $errLog -Raw -ErrorAction SilentlyContinue)

    $operationId = if ($output -match 'AsyncOperationId:\s*(?<id>[0-9a-fA-F-]{36})') { $Matches.id } else { '' }
    Set-PipelineVariable -Name 'asyncOperationId' -Value $operationId -Output
    $state = if (-not $completed) { 'InProgress' } elseif ($process.ExitCode -eq 0) { 'Succeeded' } else { 'Failed' }
    Set-PipelineVariable -Name 'deployState' -Value $state -Output
    Write-Host "Deployment state: $state (AsyncOperationId: $operationId)"

    if ($state -eq 'Failed') { throw "pac package deploy failed with exit code $($process.ExitCode)." }
    if ($state -eq 'InProgress') {
        if (-not $operationId) { throw 'Deployment is still running but no AsyncOperationId was reported.' }
        Write-PipelineWarning "Still deploying after $MaxWaitMinutes minutes. Handing off to the monitor job (operation $operationId)."
    }
    return [pscustomobject]@{ State = $state; AsyncOperationId = $operationId; Started = $started }
}

function Wait-ErpDeployment {
    <# Polls the Dataverse async operation for a deployment (statecode 3: 30 succeeded, 31 failed, 32 canceled). #>
    param(
        [Parameter(Mandatory)][string]$EnvironmentUrl,
        [Parameter(Mandatory)][string]$AsyncOperationId,
        [Parameter(Mandatory)][string]$ServiceConnectionId,
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ApplicationId,
        [int]$MaxWaitMinutes = 55,
        [int]$PollSeconds = 30,
        [switch]$FailIfStillRunning
    )
    Write-Section "Wait for deployment $AsyncOperationId"
    $deadline = (Get-Date).AddMinutes($MaxWaitMinutes)
    $uri = "$($EnvironmentUrl.TrimEnd('/'))/api/data/v9.2/asyncoperations($AsyncOperationId)?`$select=statecode,statuscode,message,friendlymessage,startedon,completedon"
    $scope = "$($EnvironmentUrl.TrimEnd('/'))/.default"
    $token = $null
    $tokenAt = [datetime]::MinValue
    do {
        if (((Get-Date) - $tokenAt).TotalMinutes -gt 30) {
            $token = Get-FederatedAccessToken -ServiceConnectionId $ServiceConnectionId -TenantId $TenantId -ApplicationId $ApplicationId -Scope $scope
            $tokenAt = Get-Date
        }
        $op = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $token"; Accept = 'application/json' }
        Write-Host ("  {0:HH:mm:ss} statecode={1} statuscode={2}" -f (Get-Date), $op.statecode, $op.statuscode)
        if ($op.statecode -eq 3) {
            switch ($op.statuscode) {
                30 { Set-PipelineVariable -Name 'deployState' -Value 'Succeeded' -Output; Write-Host 'Deployment succeeded.'; return 'Succeeded' }
                32 { throw "Deployment was canceled. $($op.friendlymessage)" }
                default { throw "Deployment failed. $($op.friendlymessage) $($op.message)" }
            }
        }
        Start-Sleep -Seconds $PollSeconds
    } while ((Get-Date) -lt $deadline)
    Set-PipelineVariable -Name 'deployState' -Value 'InProgress' -Output
    if ($FailIfStillRunning) { throw "Deployment $AsyncOperationId is still running after the final monitor window. Check the environment in the admin center." }
    Write-PipelineWarning "Deployment $AsyncOperationId is still running after $MaxWaitMinutes minutes."
    return 'InProgress'
}

function Get-FinOpsEnvironmentInfo {
    <# Reads dynamics/environments/{id}/finopsproperties from the Power Platform API. #>
    param([Parameter(Mandatory)][string]$EnvironmentId, [Parameter(Mandatory)][string]$AccessToken)
    Invoke-RestMethod -Uri "https://api.powerplatform.com/dynamics/environments/$EnvironmentId/finopsproperties?api-version=2024-10-01" `
        -Headers @{ Authorization = "Bearer $AccessToken" }
}

Export-ModuleMember -Function Install-PacCli, Connect-PacEnvironment, Get-FederatedAccessToken, Restore-XppBuildPackages, Register-XppSdk,
Set-XppModelVersion, Invoke-XppCompile, Invoke-ErpPackageDeploy, Wait-ErpDeployment, Get-FinOpsEnvironmentInfo, Invoke-Pac,
Set-PipelineVariable, Add-BuildTag, Write-Section, Write-PipelineWarning, Write-Utf8File
