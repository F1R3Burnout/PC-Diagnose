$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $root 'lib/HardwareStability/Common.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'lib/HardwareStability/Profiles.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $root 'lib/HardwareStability/TestSelection.psm1') -Force -DisableNameChecking
function Assert($ok,$message) { if (-not $ok) { throw $message } }
Assert ((@(ConvertTo-HsTestSelection '1,4,5,5') -join ',') -eq 'CPU,RAM,GPULoad') 'Selection/duplicate mapping'
Assert ((@(ConvertTo-HsTestSelection '6') -join ',') -eq 'VRAMMemory') 'VRAM must not add GPU load'
Assert ((@(ConvertTo-HsTestSelection '9') -join ',') -eq 'CpuRam') 'CPU and RAM option'
Assert (@(ConvertTo-HsTestSelection 'A').Count -eq 9) 'All components'
Assert (@(ConvertTo-HsTestSelection '0').Count -eq 0) 'Cancel'
foreach ($bad in @('', '1,10', '1,foo', '-1')) {
    $rejected=$false
    try { ConvertTo-HsTestSelection $bad | Out-Null } catch { $rejected=$true }
    Assert $rejected "Invalid selection accepted: $bad"
}
$base=Get-HsProfile Standard
$custom=New-HsSelectedTestProfile $base 15 8
foreach ($name in @('CpuComputeMinutes','CpuCacheImcMinutes','RamDurationMinutes','VramTestMinutes','GpuLoadMinutes','SystemStabilityMinutes','SurfaceScanMaxMinutes')) {
    Assert ($custom.$name -eq 15) "Wrong duration: $name"
}
Assert ($custom.CoreCycleMinutesPerCore * 8 -eq 15) 'Core cycle must total selected minutes'
Assert ($base.CoreCycleMinutesPerCore -eq 6) 'Original profile mutated'
Assert $custom.SequentialSelection 'Storage must not run during GPU selection'
Assert ((Get-HsSelectionEstimate @('CPU','RAM','GPULoad') 15) -eq 45) 'Total estimate'
# Simulated prompts, no hardware calls: explicit confirmation and both cancel paths.
$m=Get-Module TestSelection
& $m {
    function script:Read-Host { param($Prompt) $script:answers.Dequeue() }
    function script:Read-HsDurationMinutes { return 30 }
    function script:Read-HsChoice { param($Prompt,$Allowed,$Default) $script:answers.Dequeue() }
    $script:answers=New-Object 'System.Collections.Generic.Queue[string]'
    @('10','1,4','j') | ForEach-Object { $script:answers.Enqueue($_) }
    $plan=Read-HsInitialTestPlan -PhysicalCores 8
    if (($plan.Keys -join ',') -ne 'CPU,RAM' -or $plan.EstimateMinutes -ne 60) { throw 'Confirmed menu plan incorrect' }
    $script:answers.Enqueue('0')
    if ($null -ne (Read-HsInitialTestPlan)) { throw 'Cancel should return null' }
    @('5','n') | ForEach-Object { $script:answers.Enqueue($_) }
    if ($null -ne (Read-HsInitialTestPlan)) { throw 'Decline should return null' }
}
foreach ($file in @('bootstrap.ps1','scripts/diagnostics/HardwareStability.ps1','lib/HardwareStability/TestSelection.psm1')) {
    $tokens=$null;$errors=$null
    [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file),[ref]$tokens,[ref]$errors)
    Assert ($errors.Count -eq 0) "Parse errors in $file : $errors"
}
$manifest=Get-Content (Join-Path $root 'manifest.json') -Raw | ConvertFrom-Json
foreach ($tool in @($manifest.tools | Where-Object { $_.id -in @('hardwarestability','corecycle') })) {
    # Match text independent of the manifest dependency property's spelling.
    Assert (($tool | ConvertTo-Json -Depth 8) -match 'TestSelection.psm1') "Module missing from $($tool.id)"
}
# Exercise the actual stage planner without invoking the script's startup or any workload.
$ast=[System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'scripts/diagnostics/HardwareStability.ps1'),[ref]$null,[ref]$null)
$planner=$ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-HsStagePlan' },$true)
Invoke-Expression $planner.Extent.Text
$inventory=[pscustomobject]@{ Cpus=@([pscustomobject]@{Cores=8}); PhysicalDisks=@([pscustomobject]@{DeviceId=0}) }
$stages=Get-HsStagePlan -Keys @('GPULoad','Storage') -StageProfile $custom
Assert (@($stages | Where-Object Stage -eq 'GPU_LOAD_THERMAL')[0].Seconds -eq 900) 'GPU plan duration'
Assert (@($stages | Where-Object Stage -eq 'STORAGE_SURFACE')[0].Seconds -eq 900) 'Sequential storage estimate must not subtract GPU time'
$cpuRamStages = @(Get-HsStagePlan -Keys @('CpuRam') -StageProfile $custom)
Assert ($cpuRamStages.Count -eq 1 -and $cpuRamStages[0].Stage -eq 'CPU_RAM_STABILITY' -and $cpuRamStages[0].Seconds -eq 900) 'CPU + RAM must plan only its own combined stage'
$planJson=[pscustomobject]@{ ComponentMinutes=15; Components=@('CPU','RAM'); Profile='Standard' } | ConvertTo-Json
$restored=$planJson | ConvertFrom-Json
$restoredProfile=New-HsSelectedTestProfile (Get-HsProfile $restored.Profile) $restored.ComponentMinutes 8
Assert ($restoredProfile.RamDurationMinutes -eq 15) 'Recovery retains chosen duration'
Write-Host 'PASS: component selection, invalid input, duration, estimate, cancellation, profile isolation, manifest and AST. No load started.'
