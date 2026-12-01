Set-StrictMode -Version 2.0

function Get-HsSelectableTests {
    @(
        @{Key='CPU'; Label='CPU (alle Kerne)'}
        @{Key='Cache'; Label='CPU-Cache / Speichercontroller'}
        @{Key='CoreCycle'; Label='CPU Kern fuer Kern (Dauer auf alle Kerne verteilt)'}
        @{Key='RAM'; Label='Arbeitsspeicher'}
        @{Key='GPULoad'; Label='Grafikkarte (GPU-Dauerlast mit Ergebnispruefung)'}
        @{Key='VRAMMemory'; Label='Grafikspeicher (VRAM)'}
        @{Key='Storage'; Label='Datentraeger (Lesezeit plus SMART und Testdatei-Pruefung)'}
        @{Key='System'; Label='Gesamtsystem (CPU + RAM + GPU gleichzeitig)'}
        @{Key='CpuRam'; Label='CPU + RAM gleichzeitig (ohne GPU-Last)'}
    ) | ForEach-Object { [pscustomobject]$_ }
}

function ConvertTo-HsTestSelection {
    param([string]$Answer)
    $options = @(Get-HsSelectableTests)
    if ($Answer.Trim() -eq '0') { return @() }
    if ($Answer.Trim() -match '^(?i)a$') { return @($options.Key) }
    $tokens = @($Answer.Trim() -split '[,;\s]+' | Where-Object { $_ })
    if (-not $tokens.Count) { throw 'Bitte mindestens eine Nummer waehlen.' }
    $keys = @()
    foreach ($token in $tokens) {
        if ($token -notmatch '^[1-9]$' -or [int]$token -gt $options.Count) { throw "Ungueltige Auswahl: $token" }
        $key = $options[[int]$token - 1].Key
        if ($keys -notcontains $key) { $keys += $key }
    }
    return $keys
}

function New-HsSelectedTestProfile {
    param($BaseProfile, [ValidateRange(0.01,600)][double]$Minutes, [int]$PhysicalCores=1)
    $result = Get-HsRetestProfile -BaseProfile $BaseProfile -Minutes $Minutes
    $result.Name = $BaseProfile.Name
    $result.CoreCycleMinutesPerCore = $Minutes / [math]::Max(1,$PhysicalCores)
    $result | Add-Member NoteProperty SequentialSelection $true -Force
    return $result
}

function Get-HsSelectionEstimate {
    param([string[]]$Keys, [double]$Minutes, [int]$PhysicalCores=1)
    $total = @($Keys | Select-Object -Unique).Count * $Minutes
    if ($Keys -contains 'CoreCycle') { $total += [math]::Max(1,$PhysicalCores) * 5.0 / 60 }
    return [math]::Round($total,1)
}

function Read-HsTestSelection {
    param([object[]]$Options)

    $interactive = $false
    try {
        if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
            $null = [Console]::KeyAvailable
            $interactive = $true
        }
    } catch {
        # Hosts without a real console use the numbered prompt below.
    }

    if ($interactive) {
        $checked = [bool[]]::new($Options.Count)
        $cursor = 0
        $empty = $false
        while ($true) {
            Clear-Host
            Write-Host 'Welche Komponenten sollen getestet werden?' -ForegroundColor Cyan
            Write-Host 'Pfeiltasten: bewegen | Leertaste: markieren | Enter: weiter | Esc: abbrechen'
            for ($i = 0; $i -lt $Options.Count; $i++) {
                $box = if ($checked[$i]) { '[x]' } else { '[ ]' }
                $marker = if ($i -eq $cursor) { '>' } else { ' ' }
                Write-Host ("{0} {1} {2}" -f $marker, $box, $Options[$i].Label)
            }
            if ($empty) { Write-Host 'Bitte mindestens eine Komponente markieren.' -ForegroundColor Yellow }
            $empty = $false
            switch ([Console]::ReadKey($true).Key) {
                UpArrow   { $cursor = ($cursor + $Options.Count - 1) % $Options.Count }
                DownArrow { $cursor = ($cursor + 1) % $Options.Count }
                Spacebar  { $checked[$cursor] = -not $checked[$cursor] }
                Escape    { return }
                Enter {
                    $keys = @(for ($i = 0; $i -lt $Options.Count; $i++) {
                        if ($checked[$i]) { $Options[$i].Key }
                    })
                    if ($keys.Count) { return $keys }
                    $empty = $true
                }
            }
        }
    }

    Write-Host "`nWelche Komponenten sollen getestet werden?" -ForegroundColor Cyan
    for ($i=0; $i -lt $options.Count; $i++) { Write-Host ("  [{0}] {1}" -f ($i+1),$options[$i].Label) }
    Write-Host '  [A] Alle   [0] Abbrechen'
    $keys = @()
    while (-not $keys.Count) {
        $answer = Read-Host 'Nummern mit Komma, z.B. 1,4,5'
        try { $keys = @(ConvertTo-HsTestSelection -Answer $answer) } catch { Write-Host $_.Exception.Message -ForegroundColor Yellow; continue }
        if ($answer.Trim() -eq '0') { return }
    }
    return $keys
}

function Read-HsInitialTestPlan {
    param([int]$PhysicalCores=1)
    $options = @(Get-HsSelectableTests)
    $keys = @(Read-HsTestSelection -Options $options)
    if (-not $keys.Count) { return $null }
    $minutes = Read-HsDurationMinutes -Title 'Dauer JE ausgewaehlter Komponente' -Choices @(5,15,30,60) -DefaultIndex 2 -MaxMinutes 600 -Hint 'Beim Kern-fuer-Kern-Test wird diese Zeit auf alle Kerne verteilt.'
    Write-Host "`nGeplanter Durchlauf:" -ForegroundColor Cyan
    foreach ($key in $keys) { Write-Host ("  {0}: {1} Minuten" -f (@($options | Where-Object Key -eq $key)[0].Label),$minutes) }
    $estimate = Get-HsSelectionEstimate -Keys $keys -Minutes $minutes -PhysicalCores $PhysicalCores
    Write-Host "  Gesamtschaetzung: ca. $estimate Minuten Testzeit + Vorbereitung und Auswertung."
    if ($keys -contains 'Storage') { Write-Host '  Datentraeger: Minuten begrenzen den Lesetest; SMART und Testdatei-Pruefung brauchen zusaetzliche Zeit.' -ForegroundColor Yellow }
    Write-Host '  Fehlende Werkzeuge, Temperaturgrenzen oder Fehler koennen Tests verkuerzen oder verhindern.' -ForegroundColor Gray
    $confirm = Read-HsChoice -Prompt 'Diese Tests starten? [j/N]' -Allowed @('j','J','ja','n','N','nein') -Default 'n'
    if ($confirm -notmatch '^(?i)j') { return $null }
    return [pscustomobject]@{ Keys=$keys; Minutes=[double]$minutes; EstimateMinutes=$estimate }
}
Export-ModuleMember -Function *
