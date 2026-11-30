<#
.SYNOPSIS
    Remote starter for PC-Diagnose tools.

.DESCRIPTION
    Intended entry point:
        irm https://raw.githubusercontent.com/F1R3Burnout/PC-Diagnose/main/r | iex
#>

[CmdletBinding()]
param(
    [string]$Tool = "menu",
    [string]$Branch = "main",
    [string]$OutputRoot = "C:\Temp",
    [int]$DaysBack = 0,
    [int]$MaxEvents = 2000,
    [int]$EventTimeoutSeconds = 180,
    [int]$StepTimeoutSeconds = 90,
    [switch]$PrivacyMode,
    [switch]$AutoInstallDebugTools,
    [switch]$DaysBackProvided,
    [switch]$NoElevate,
    [string]$OutputPath = "C:\Temp\NetzwerkDiagnose",
    [string[]]$LocalTargets = @(),
    [string[]]$TcpTargets = @(),
    [string[]]$DnsTestNames = @("google.de", "microsoft.com", "dns.msftncsi.com"),
    [string]$LanSpeedTarget = "",
    [string]$SmbTestPath = "",
    [int]$SmbTestSizeMB = 256,
    [int]$PingCount = 10,
    [int]$EventHours = 168,
    [switch]$IncludeEventLogs,
    [switch]$IncludeRawData,
    [switch]$IncludeTraceroute,
    [switch]$IncludeMtuTest,
    [switch]$IncludeSpeedtest,
    [switch]$IncludeSubnetDiscovery,
    [switch]$NoInternetTest,
    [switch]$NoWriteTests,
    # Empty = the hardware test asks for Kurz/Mittel/Lang itself. Checked
    # below instead of with [ValidateSet]: "irm ... | iex" turns this param
    # block into variable declarations, and PowerShell then validates the
    # DEFAULT value too - an empty default with ValidateSet aborts every start.
    [string]$Profile = "",
    [string]$Components = "CPU,Cache,RAM,GPU,VRAM,Storage,PCIe,System",
    [switch]$NoDownload,
    [switch]$SkipTelemetry,
    [switch]$HsDryRun,
    [switch]$TemporaryScriptPermission,
    [switch]$TemporarySession,
    [long]$SurfaceScanMaxBytes = 0
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
if ($Profile -and $Profile -notin @("Quick", "Standard", "Extended")) {
    throw "Unbekanntes Profil '$Profile'. Erlaubt: Quick (Kurz), Standard (Mittel), Extended (Lang) oder leer fuer die Auswahl beim Start."
}
$DaysBackWasProvided = $PSBoundParameters.ContainsKey("DaysBack") -or [bool]$DaysBackProvided
$BootstrapArguments = @{}
foreach ($entry in $PSBoundParameters.GetEnumerator()) {
    $BootstrapArguments[$entry.Key] = if ($entry.Value -is [Management.Automation.SwitchParameter]) { [bool]$entry.Value } else { $entry.Value }
}

$RepoOwner = "F1R3Burnout"
$RepoName = "PC-Diagnose"
$RawBase = "https://raw.githubusercontent.com/$RepoOwner/$RepoName/$Branch"
$BootstrapUrl = "$RawBase/r"
$ManifestUrl = "$RawBase/manifest.json"

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch {}

# Persistent, append-only log for this launcher stage (menu, manifest fetch,
# elevation, tool download). Console output alone is lost as soon as the
# window closes, which made a real failure here (a false-positive antivirus
# block of the elevation relaunch) hard to diagnose from a screenshot alone.
# HardwareStability.ps1 and the other tools have their own, more detailed
# per-run logs once they actually start (see their own output folders); this
# file specifically covers everything before that point.
$BootstrapLogDir = Join-Path $env:TEMP "PC-Diagnose"
New-Item -ItemType Directory -Force -Path $BootstrapLogDir -ErrorAction SilentlyContinue | Out-Null
$BootstrapLogPath = Join-Path $BootstrapLogDir "bootstrap.log"

function Write-BootstrapLog {
    param([string]$Text)
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text
    try { $line | Out-File -FilePath $BootstrapLogPath -Encoding UTF8 -Append } catch {}
}

Write-BootstrapLog "=== bootstrap.ps1 started (Tool=$Tool, Branch=$Branch, PID=$PID) ==="

function Test-IsAdmin {
    $currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RemoteText {
    param([Parameter(Mandatory=$true)][string]$Uri)

    $text = (Invoke-WebRequest -UseBasicParsing -Uri $Uri).Content
    return ([string]$text).TrimStart([char]0xFEFF)
}

function Get-RepositoryFileText {
    param([Parameter(Mandatory=$true)][string]$Path)

    # raw.githubusercontent.com, not the api.github.com "contents" endpoint:
    # the Contents API used here previously counts against GitHub's
    # unauthenticated REST rate limit (60 requests/hour per IP total, shared
    # across every API endpoint), and a tool with many dependency files
    # (hardwarestability alone fetches 19: the script plus 18 dependencies)
    # exhausts that after only 2-3 runs - reproduced for real as
    # "API rate limit exceeded" (HTTP 403). Raw content URLs are served from
    # GitHub's CDN and are not subject to that same low limit.
    $escapedSegments = (([string]$Path).TrimStart("/") -split "/") | ForEach-Object { [Uri]::EscapeDataString($_) }
    $escapedPath = $escapedSegments -join "/"
    return Get-RemoteText -Uri "$RawBase/$escapedPath"
}

function Get-Manifest {
    $json = Get-RepositoryFileText -Path "manifest.json"
    return $json | ConvertFrom-Json
}

function Quote-ForSingleQuotedPowerShell {
    param([AllowNull()][string]$Value)

    if ($null -eq $Value) { return "''" }
    return "'" + ([string]$Value -replace "'", "''") + "'"
}

function Start-ElevatedBootstrap {
    param([Parameter(Mandatory=$true)][string]$SelectedTool)

    $command = @(
        "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12"
        "& ([scriptblock]::Create((Invoke-WebRequest -UseBasicParsing -Uri $(Quote-ForSingleQuotedPowerShell $BootstrapUrl)).Content.TrimStart([char]0xFEFF))) " +
            "-Tool $(Quote-ForSingleQuotedPowerShell $SelectedTool) " +
            "-Branch $(Quote-ForSingleQuotedPowerShell $Branch) " +
            "-OutputRoot $(Quote-ForSingleQuotedPowerShell $OutputRoot) " +
            "-DaysBack $DaysBack " +
            "-MaxEvents $MaxEvents " +
            "-EventTimeoutSeconds $EventTimeoutSeconds " +
            "-StepTimeoutSeconds $StepTimeoutSeconds " +
            "$(if ($PrivacyMode) { '-PrivacyMode ' } else { '' })" +
            "$(if ($AutoInstallDebugTools) { '-AutoInstallDebugTools ' } else { '' })" +
            "$(if ($DaysBackWasProvided) { '-DaysBackProvided ' } else { '' })" +
            "$(if ($Profile) { "-Profile $(Quote-ForSingleQuotedPowerShell $Profile) " } else { '' })" +
            "-Components $(Quote-ForSingleQuotedPowerShell $Components) " +
            "$(if ($NoDownload) { '-NoDownload ' } else { '' })" +
            "$(if ($SkipTelemetry) { '-SkipTelemetry ' } else { '' })" +
            "$(if ($HsDryRun) { '-HsDryRun ' } else { '' })" +
            "$(if ($SurfaceScanMaxBytes -gt 0) { "-SurfaceScanMaxBytes $SurfaceScanMaxBytes " } else { '' })" +
            "-NoElevate"
    ) -join "; "

    # A relaunch built from -EncodedCommand (base64 of "download + scriptblock.Create +
    # invoke") matches the generic pattern several antivirus ML classifiers flag as a
    # dropper/stager (observed in practice as a false-positive "Trojan:Win32/Commando.A!ml"
    # detection on a legitimate run of this exact code). Writing the same command to a
    # plain, readable temporary .ps1 file and launching it with -File instead removes that
    # signature without changing what actually runs.
    $elevatedScriptPath = Join-Path ([IO.Path]::GetTempPath()) ("PC-Diagnose-elevate-{0}.ps1" -f ([guid]::NewGuid().ToString("N")))
    [IO.File]::WriteAllText($elevatedScriptPath, $command, [Text.UTF8Encoding]::new($true))
    Write-BootstrapLog "Elevation: writing relaunch script to $elevatedScriptPath for tool '$SelectedTool'"
    try {
        Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoExit", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $elevatedScriptPath) -Verb RunAs | Out-Null
        Write-BootstrapLog "Elevation: Start-Process -Verb RunAs returned without throwing (a UAC prompt may still be pending, or the elevated window may already be open)."
    } catch {
        Write-BootstrapLog "Elevation FAILED: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
        Write-Host ""
        Write-Host "Could not open an elevated PowerShell window automatically: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Open PowerShell as Administrator yourself (right-click Start -> 'Windows PowerShell (Admin)') and run:" -ForegroundColor Yellow
        Write-Host "  irm $BootstrapUrl | iex" -ForegroundColor Yellow
        Write-Host "Log file for this attempt: $BootstrapLogPath" -ForegroundColor DarkGray
    }
}

function Get-BlockingScriptGroupPolicy {
    foreach ($scope in @("MachinePolicy", "UserPolicy")) {
        $policy = [string](Get-ExecutionPolicy -Scope $scope)
        if ($policy -eq "Undefined") { continue }
        if ($policy -in @("Restricted", "AllSigned")) {
            return "${scope}: $policy"
        }
        # The first configured group policy has precedence over lower scopes.
        return $null
    }
    return $null
}

function Read-TemporaryScriptPermission {
    param([Parameter(Mandatory=$true)][string]$ToolName)

    Write-Host ""
    Write-Host "PowerShell blockiert lokale Skripte: $(Get-ExecutionPolicy)" -ForegroundColor Yellow
    Write-Host "[1] $ToolName einmalig in eigenem Prozess starten"
    Write-Host "[2] Aktuelle Richtlinien anzeigen"
    Write-Host "[0] Abbrechen"
    Write-Host "RemoteSigned gilt nur fuer diesen Prozess und seine Kindprozesse, nicht als Datei-Whitelist." -ForegroundColor Gray
    Write-Host "Die dauerhaften Richtlinien werden nicht geaendert." -ForegroundColor Gray

    while ($true) {
        $choice = Read-Host "Auswahl [0]"
        switch ($choice.Trim()) {
            "1" { return $true }
            "2" { Get-ExecutionPolicy -List | Format-Table -AutoSize | Out-Host }
            { $_ -in @("", "0") } { return $false }
            default { Write-Host "Bitte 1, 2 oder 0 eingeben." -ForegroundColor Yellow }
        }
    }
}

function Start-TemporaryToolProcess {
    param(
        [Parameter(Mandatory=$true)][string]$ScriptPath,
        [Parameter(Mandatory=$true)][hashtable]$ToolArguments,
        [switch]$RequiresAdmin
    )

    $blockingPolicy = Get-BlockingScriptGroupPolicy
    if ($blockingPolicy) {
        throw "Eine Gruppenrichtlinie blockiert die Skriptausfuehrung ($blockingPolicy). Ein einmaliger Start kann sie nicht uebersteuern."
    }

    $invocationId = [guid]::NewGuid().ToString("N")
    $runnerPath = Join-Path $BootstrapLogDir "run-once-$invocationId.ps1"
    $argumentsPath = Join-Path $BootstrapLogDir "run-once-$invocationId.clixml"
    $runnerText = @'
param([Parameter(Mandatory=$true)][string]$ArgumentsPath)
$ErrorActionPreference = "Stop"
try {
    if ((Get-ExecutionPolicy) -in @("Restricted", "AllSigned")) {
        throw "PowerShell blockiert den einmaligen Start weiterhin. Bitte Get-ExecutionPolicy -List pruefen."
    }
    $invocation = Import-Clixml -LiteralPath $ArgumentsPath
    $toolArguments = $invocation.Arguments
    & $invocation.ScriptPath @toolArguments
} catch {
    Write-Error $_ -ErrorAction Continue
    exit 1
}
'@

    try {
        # Serialize values rather than embedding paths or user arguments in code.
        @{ ScriptPath = $ScriptPath; Arguments = $ToolArguments } |
            Export-Clixml -LiteralPath $argumentsPath -Depth 10
        [IO.File]::WriteAllText($runnerPath, $runnerText, [Text.UTF8Encoding]::new($true))
        $executable = if ($PSVersionTable.PSEdition -eq "Core") { "pwsh.exe" } else { "powershell.exe" }
        $startArguments = @{
            FilePath = Join-Path $PSHOME $executable
            ArgumentList = @("-NoLogo", "-NoProfile", "-ExecutionPolicy", "RemoteSigned", "-File", ('"{0}"' -f $runnerPath), "-ArgumentsPath", ('"{0}"' -f $argumentsPath))
            Wait = $true
            PassThru = $true
        }
        if ($RequiresAdmin -and -not (Test-IsAdmin)) {
            $startArguments.Verb = "RunAs"
        } else {
            $startArguments.NoNewWindow = $true
        }

        Write-Host "Einmaliger Start in eigenem PowerShell-Prozess (RemoteSigned)." -ForegroundColor Cyan
        Write-BootstrapLog "One-time tool start: $ScriptPath; Process=RemoteSigned; persistent execution policies unchanged"
        $process = Start-Process @startArguments
        if ($process.ExitCode -ne 0) {
            throw "Der einmalige Tool-Start wurde mit Exitcode $($process.ExitCode) beendet."
        }
    } finally {
        Remove-Item -LiteralPath $runnerPath, $argumentsPath -Force -ErrorAction SilentlyContinue
    }
}

function Start-TemporaryMenu {
    $blockingPolicy = Get-BlockingScriptGroupPolicy
    if ($blockingPolicy) {
        throw "Eine Gruppenrichtlinie blockiert die Skriptausfuehrung ($blockingPolicy). Die temporaere Freigabe kann sie nicht uebersteuern."
    }

    $menuPath = Join-Path $BootstrapLogDir ("menu-once-{0}.ps1" -f ([guid]::NewGuid().ToString("N")))
    try {
        $menuText = Get-RepositoryFileText -Path "r"
        [IO.File]::WriteAllText($menuPath, $menuText, [Text.UTF8Encoding]::new($true))
        $menuArguments = @{} + $BootstrapArguments
        $menuArguments.Tool = "menu"
        $menuArguments.Branch = $Branch
        $menuArguments.TemporarySession = $true
        [void]$menuArguments.Remove("TemporaryScriptPermission")
        Write-Host "Temporaere Skriptfreigabe wird geoeffnet. Danach bitte einen Test waehlen." -ForegroundColor Cyan
        Start-TemporaryToolProcess -ScriptPath $menuPath -ToolArguments $menuArguments
    } finally {
        Remove-Item -LiteralPath $menuPath -Force -ErrorAction SilentlyContinue
    }
}

function Show-ToolList {
    param([Parameter(Mandatory=$true)]$Manifest)

    Write-Host ""
    Write-Host "PC-Diagnose Tools" -ForegroundColor Cyan
    Write-Host "=================" -ForegroundColor Cyan
    if ($TemporarySession) {
        Write-Host "Temporaere Skriptfreigabe aktiv. Jetzt den gewuenschten Test waehlen." -ForegroundColor Green
    }
    Write-Host ""

    $i = 1
    foreach ($item in $Manifest.tools) {
        $adminText = if ($item.requiresAdmin) { "Admin" } else { "User" }
        Write-Host ("[{0}] {1} ({2})" -f $i, $item.name, $adminText) -ForegroundColor Yellow
        Write-Host ("    {0}" -f $item.description) -ForegroundColor Gray
        Write-Host ("    Tool-ID: {0}" -f $item.id) -ForegroundColor DarkGray
        $i++
    }

    if (-not $TemporarySession) {
        Write-Host "[F] PowerShell-Skripte temporaer zulassen, danach Test waehlen" -ForegroundColor Yellow
        Write-Host "    Eigene Sitzung mit RemoteSigned; keine dauerhafte Richtlinienaenderung." -ForegroundColor Gray
    }
    Write-Host "[0] Abbrechen" -ForegroundColor Gray

    Write-Host ""
}

function Select-ToolFromMenu {
    param([Parameter(Mandatory=$true)]$Manifest)

    Show-ToolList -Manifest $Manifest
    $selection = Read-Host "Enter number or tool ID"

    if ([string]::IsNullOrWhiteSpace($selection)) {
        throw "No selection entered."
    }

    if ($selection.Trim() -eq "0") { return "exit" }
    if ($selection.Trim() -eq "F" -and -not $TemporarySession) {
        return "script-permission"
    }

    $number = 0
    if ([int]::TryParse($selection, [ref]$number)) {
        if ($number -lt 1 -or $number -gt $Manifest.tools.Count) {
            throw "Invalid selection: $selection"
        }

        return [string]$Manifest.tools[$number - 1].id
    }

    return [string]$selection
}

function Read-DaysBackForTool {
    param(
        [Parameter(Mandatory=$true)][string]$ToolId,
        [int]$DefaultDays = 0
    )

    if ($ToolId -ne "pcdiag" -or $DaysBackWasProvided) {
        return $DaysBack
    }

    Write-Host ""
    $inputValue = Read-Host "How many days back should be analyzed? [all]"
    if ([string]::IsNullOrWhiteSpace($inputValue)) {
        return 0
    }

    $parsed = 0
    if (-not [int]::TryParse($inputValue, [ref]$parsed) -or $parsed -lt 0 -or $parsed -gt 3650) {
        throw "Invalid DaysBack value: $inputValue. Press Enter or enter 0 for all entries, or enter a number between 1 and 3650."
    }

    return $parsed
}

function Invoke-RemoteTool {
    param(
        [Parameter(Mandatory=$true)]$Manifest,
        [Parameter(Mandatory=$true)][string]$SelectedTool
    )

    if ($SelectedTool -eq "hardwarestability-once") {
        $SelectedTool = "hardwarestability"
        $TemporaryScriptPermission = $true
    }

    $toolInfo = @($Manifest.tools | Where-Object { $_.id -eq $SelectedTool -or $_.name -eq $SelectedTool }) | Select-Object -First 1
    if (-not $toolInfo) {
        Write-BootstrapLog "Tool not found: $SelectedTool"
        throw "Tool not found: $SelectedTool"
    }
    Write-BootstrapLog "Resolved tool: id=$($toolInfo.id) name=$($toolInfo.name) requiresAdmin=$($toolInfo.requiresAdmin)"

    $blockingPolicy = Get-BlockingScriptGroupPolicy
    if ($blockingPolicy) {
        throw "Eine Gruppenrichtlinie blockiert die Skriptausfuehrung ($blockingPolicy). Bitte eine signierte Version bzw. die zustaendige Administration verwenden."
    }
    if (-not $TemporaryScriptPermission -and (Get-ExecutionPolicy) -in @("Restricted", "AllSigned")) {
        $TemporaryScriptPermission = Read-TemporaryScriptPermission -ToolName ([string]$toolInfo.name)
        if (-not $TemporaryScriptPermission) {
            Write-BootstrapLog "User cancelled the one-time tool start"
            return
        }
    }

    if ($toolInfo.id -eq "pcdiag") {
        $script:DaysBack = Read-DaysBackForTool -ToolId ([string]$toolInfo.id) -DefaultDays 0
    }

    if ($toolInfo.requiresAdmin -and -not (Test-IsAdmin)) {
        if ($NoElevate) {
            throw "This tool requires Administrator rights: $($toolInfo.name)"
        }

        Write-Host ""
        Write-Host "$($toolInfo.name) requires Administrator rights. Opening UAC..." -ForegroundColor Yellow
        if (-not $TemporaryScriptPermission -and -not $TemporarySession) {
            Start-ElevatedBootstrap -SelectedTool ([string]$toolInfo.id)
            return
        }
        $TemporaryScriptPermission = $true
    }

    $toolUri = "$RawBase/$($toolInfo.path)"
    $cacheRoot = Join-Path $env:TEMP "PC-Diagnose"
    $toolCacheDir = Join-Path $cacheRoot ([string]$toolInfo.id)
    New-Item -ItemType Directory -Force -Path $toolCacheDir | Out-Null

    $scriptPath = Join-Path $toolCacheDir (Split-Path -Path ([string]$toolInfo.path) -Leaf)
    $scriptText = Get-RepositoryFileText -Path ([string]$toolInfo.path)
    [IO.File]::WriteAllText($scriptPath, [string]$scriptText, [Text.UTF8Encoding]::new($true))
    Write-BootstrapLog "Fetched tool script $($toolInfo.path) -> $scriptPath ($($scriptText.Length) chars)"
    try {
        Unblock-File -LiteralPath $scriptPath -ErrorAction SilentlyContinue
    } catch {}

    $dependencyPaths = @{}
    foreach ($dependency in @($toolInfo.dependencies)) {
        if ([string]::IsNullOrWhiteSpace([string]$dependency)) { continue }
        # Preserve the dependency's relative subfolder structure (e.g.
        # "lib/HardwareStability/Native/RawDiskReader.cs") under the cache
        # dir instead of flattening to just the leaf file name, so modules
        # that Import-Module their siblings or load a "Native\*.cs" file
        # relative to their own folder keep working when fetched standalone.
        $relativePath = ([string]$dependency).Replace("/", "\")
        $dependencyPath = Join-Path $toolCacheDir $relativePath
        New-Item -ItemType Directory -Force -Path (Split-Path -Path $dependencyPath -Parent) | Out-Null
        $dependencyText = Get-RepositoryFileText -Path ([string]$dependency)
        [IO.File]::WriteAllText($dependencyPath, [string]$dependencyText, [Text.UTF8Encoding]::new($true))
        try { Unblock-File -LiteralPath $dependencyPath -ErrorAction SilentlyContinue } catch {}
        $dependencyPaths[(Split-Path -Path ([string]$dependency) -Leaf)] = $dependencyPath
        $dependencyPaths[[string]$dependency] = $dependencyPath
    }
    if (@($toolInfo.dependencies).Count -gt 0) {
        Write-BootstrapLog "Fetched $(@($toolInfo.dependencies).Count) dependency file(s) into $toolCacheDir"
    }

    Write-Host ""
    Write-Host ("Starting {0}..." -f $toolInfo.name) -ForegroundColor Cyan
    Write-Host ("Source: {0}" -f $toolUri) -ForegroundColor DarkGray
    Write-Host ""

    $toolArgs = @{}
    if ($toolInfo.id -eq "pcdiag") {
        $toolArgs.OutputRoot = $OutputRoot
        $toolArgs.DaysBack = $DaysBack
        $toolArgs.MaxEvents = $MaxEvents
        $toolArgs.EventTimeoutSeconds = $EventTimeoutSeconds
        $toolArgs.StepTimeoutSeconds = $StepTimeoutSeconds
        if ($PrivacyMode) {
            $toolArgs.PrivacyMode = $true
        }
        if ($AutoInstallDebugTools) {
            $toolArgs.AutoInstallDebugTools = $true
        }
    } elseif ($toolInfo.id -eq "netdiag") {
        $toolArgs.OutputPath = $OutputPath
        $toolArgs.LocalTargets = $LocalTargets
        $toolArgs.TcpTargets = $TcpTargets
        $toolArgs.DnsTestNames = $DnsTestNames
        $toolArgs.LanSpeedTarget = $LanSpeedTarget
        $toolArgs.SmbTestPath = $SmbTestPath
        $toolArgs.SmbTestSizeMB = $SmbTestSizeMB
        $toolArgs.PingCount = $PingCount
        $toolArgs.EventHours = $EventHours
        if ($IncludeEventLogs) {
            $toolArgs.IncludeEventLogs = $true
        }
        if ($IncludeRawData) {
            $toolArgs.IncludeRawData = $true
        }
        if ($IncludeTraceroute) {
            $toolArgs.IncludeTraceroute = $true
        }
        if ($IncludeMtuTest) {
            $toolArgs.IncludeMtuTest = $true
        }
        if ($IncludeSpeedtest) {
            $toolArgs.IncludeSpeedtest = $true
        }
        if ($IncludeSubnetDiscovery) {
            $toolArgs.IncludeSubnetDiscovery = $true
        }
        if ($NoInternetTest) {
            $toolArgs.NoInternetTest = $true
        }
        if ($NoWriteTests) {
            $toolArgs.NoWriteTests = $true
        }
        $toolArgs.OpenReport = $true
    } elseif ($toolInfo.id -eq "displaydiag") {
        $toolArgs.OutputRoot = Join-Path $OutputRoot "HDMIDiagnose"
        $toolArgs.Branch = $Branch
        if ($dependencyPaths.ContainsKey("HDMIDiagnostics.Core.psm1")) {
            $toolArgs.ModulePath = $dependencyPaths["HDMIDiagnostics.Core.psm1"]
        }
    } elseif ($toolInfo.id -in @("hardwarestability", "corecycle")) {
        $toolArgs.OutputRoot = $OutputRoot
        if ($Profile) { $toolArgs.Profile = $Profile }
        # "corecycle" is the stability test with only its core-by-core stage.
        $toolArgs.Components = if ($toolInfo.id -eq "corecycle") { "CoreCycle" } else { $Components }
        if ($toolInfo.id -eq "hardwarestability" -and -not $BootstrapArguments.ContainsKey("Components") -and -not $Profile -and -not $HsDryRun) { $toolArgs.SelectTests = $true }
        $toolArgs.SurfaceScanMaxBytes = $SurfaceScanMaxBytes
        if ($NoDownload) { $toolArgs.NoDownload = $true }
        if ($SkipTelemetry) { $toolArgs.SkipTelemetry = $true }
        if ($HsDryRun) { $toolArgs.DryRun = $true }
        $toolArgs.ModuleRootOverride = Join-Path $toolCacheDir "lib\HardwareStability"
        $toolArgs.ConfigPathOverride = Join-Path $toolCacheDir "config\HardwareStabilityTools.json"
    } elseif ($toolInfo.id -eq "stresstest") {
        # Mode and duration are chosen in the tool itself.
        $toolArgs.OutputRoot = $OutputRoot
        if ($NoDownload) { $toolArgs.NoDownload = $true }
        if ($SkipTelemetry) { $toolArgs.SkipTelemetry = $true }
        $toolArgs.ModuleRootOverride = Join-Path $toolCacheDir "lib\HardwareStability"
        $toolArgs.ConfigPathOverride = Join-Path $toolCacheDir "config\HardwareStabilityTools.json"
    }

    Write-BootstrapLog "Launching $($toolInfo.id) with args: $((@($toolArgs.Keys) | ForEach-Object { "$_=$($toolArgs[$_])" }) -join ', ')"
    if ($TemporaryScriptPermission) {
        Start-TemporaryToolProcess -ScriptPath $scriptPath -ToolArguments $toolArgs -RequiresAdmin:([bool]$toolInfo.requiresAdmin)
        return
    }
    $toolScriptBlock = [scriptblock]::Create([string]$scriptText)
    & $toolScriptBlock @toolArgs
}

try {
    if ($TemporarySession -and (Get-ExecutionPolicy) -in @("Restricted", "AllSigned")) {
        throw "Die temporaere Skriptfreigabe ist in dieser Sitzung nicht aktiv. Bitte im Hauptmenue F waehlen."
    }
    $manifest = Get-Manifest
    Write-BootstrapLog "Fetched manifest.json: $(@($manifest.tools).Count) tool(s)"

    if ($Tool -eq "list") {
        Show-ToolList -Manifest $manifest
        return
    }

    if ($Tool -eq "menu") {
        $Tool = if ($TemporaryScriptPermission) { "script-permission" } else { Select-ToolFromMenu -Manifest $manifest }
        Write-BootstrapLog "Menu selection: $Tool"
    }

    if ($Tool -eq "exit") { return }
    if ($Tool -eq "script-permission") {
        Start-TemporaryMenu
        return
    }

    Invoke-RemoteTool -Manifest $manifest -SelectedTool $Tool
    Write-BootstrapLog "=== bootstrap.ps1 finished normally ==="
} catch {
    Write-BootstrapLog "UNHANDLED ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    Write-BootstrapLog ($_.ScriptStackTrace -join " | ")
    Write-Host ""
    Write-Host "PC-Diagnose failed to start: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Details were written to: $BootstrapLogPath" -ForegroundColor Yellow
    throw
}
