param(
    [Parameter(Mandatory = $true)][string]$Workspace,
    [Parameter(Mandatory = $true)][hashtable]$Settings
)

$ErrorActionPreference = 'Stop'
$peers = @{}
$downloads = @($Settings.FirstWave + $Settings.SecondWave)
$payloads = @($Settings.SmallFile, $Settings.LargeFile)
$logFolder = Join-Path $Workspace 'Logs'
$stopFile = Join-Path $Workspace 'Stop'
$exe = Join-Path $PSHOME 'powershell.exe'
$hostScript = Join-Path $PSScriptRoot 'DemoHost.ps1'

function Start-PeerGroup($Ids, [string]$Mode) {
    foreach ($id in $Ids) {
        $outFile = Join-Path $logFolder "Peer$id.txt"
        $errorFile = Join-Path $logFolder "Peer$id-errors.txt"
        $options = @{
            FilePath = $exe
            ArgumentList = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode {1} -Id {2}' -f $hostScript, $Mode, $id
            NoNewWindow = $true
            PassThru = $true
            WorkingDirectory = Join-Path $Workspace "Peer$id"
            RedirectStandardOutput = $outFile
            RedirectStandardError = $errorFile
        }
        $process = Start-Process @options
        $peers[$id] = @{
            Process = $process
            OutFile = $outFile
            ErrorFile = $errorFile
            Offset = 0L
            Pending = ''
            Stopped = $false
            SeenList = $false
        }
    }
}

function Show-PeerOutput {
    foreach ($id in @($peers.Keys | Sort-Object)) {
        $peer = $peers[$id]
        if (!(Test-Path -LiteralPath $peer.OutFile)) { continue }
        $stream = [IO.File]::Open($peer.OutFile, 'Open', 'Read', 'ReadWrite')
        try {
            $stream.Position = $peer.Offset
            $reader = [IO.StreamReader]::new($stream)
            $block = $peer.Pending + $reader.ReadToEnd()
            $peer.Offset = $stream.Position
            $lines = $block -split "\r?\n"
            $peer.Pending = $lines[-1]
            for ($i = 0; $i -lt $lines.Count - 1; $i++) {
                Write-Host $lines[$i]
                Add-Content -LiteralPath (Join-Path $logFolder 'Demo.txt') -Value $lines[$i]
                if ($lines[$i] -eq ('Peer{0}: LIST' -f $id)) { $peer.SeenList = $true }
                if ($lines[$i] -match '^Peer\d+: createtracker ') {
                    Add-Content -LiteralPath (Join-Path $logFolder 'Seed registrations.txt') -Value $lines[$i]
                }
            }
        } finally {
            $stream.Dispose()
        }
    }
}

function Stop-Peer([int]$Id) {
    $peer = $peers[$Id]
    if (!$peer.Process.HasExited) { $peer.Process.Kill() }
    if (!$peer.Process.WaitForExit(3000)) { throw "Peer$Id is still running." }
    $peer.Stopped = $true
}

function Check-Running {
    if (Test-Path -LiteralPath $stopFile) { throw 'Demo stopped from the menu.' }
    foreach ($id in $peers.Keys) {
        $peer = $peers[$id]
        if (!$peer.Stopped -and $peer.Process.HasExited) {
            $detail = (Get-Content -LiteralPath $peer.ErrorFile -ErrorAction SilentlyContinue | Select-Object -Last 2) -join ' '
            throw "Peer$id exited early. $detail"
        }
    }
}

function Wait-Until([int]$Seconds) {
    while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
        Show-PeerOutput
        Check-Running
        Start-Sleep -Milliseconds 100
    }
}

function Test-SeedHandoff {
    foreach ($payload in $payloads) {
        $size = $sizeByFile[$payload]
        $digest = $hashByFile[$payload]
        $available = [Collections.Generic.HashSet[int]]::new()
        foreach ($id in $Settings.FirstWave) {
            $folder = Join-Path $Workspace "Peer$id"
            $saved = Get-Item -LiteralPath (Join-Path $folder "$($Settings.SharedFolder)\$payload") -ErrorAction SilentlyContinue
            if ($saved -and $saved.Length -eq $size) {
                $available = $null
                break
            }
            $cache = Join-Path $folder $Settings.CacheFolder
            $pattern = '^' + [regex]::Escape("$payload.$digest.") + '(\d+)\.seg$'
            foreach ($segment in Get-ChildItem -LiteralPath $cache -Filter "$payload.$digest.*.seg" -File) {
                if ($segment.Name -match $pattern) {
                    $index = [int]$Matches[1]
                    $expected = [Math]::Min($Settings.SegmentBytes, $size - [long]$index * $Settings.SegmentBytes)
                    if ($expected -gt 0 -and $segment.Length -eq $expected) { [void]$available.Add($index) }
                }
            }
        }
        if ($null -ne $available -and $available.Count -ne [Math]::Ceiling($size / $Settings.SegmentBytes)) { return $false }
    }
    return $true
}

function Test-SavedFiles {
    foreach ($id in $downloads) {
        foreach ($payload in $payloads) {
            $saved = Get-Item -LiteralPath (Join-Path $Workspace "Peer$id\$($Settings.SharedFolder)\$payload") -ErrorAction SilentlyContinue
            if (!$saved -or $saved.Length -ne $sizeByFile[$payload]) { return $false }
        }
    }
    return $true
}

try {
    New-Item -ItemType Directory -Force -Path $logFolder | Out-Null
    $sizeByFile = @{}
    $hashByFile = @{}
    for ($i = 0; $i -lt $payloads.Count; $i++) {
        $payload = $payloads[$i]
        $seedId = $Settings.Seeds[$i]
        $original = Join-Path $Workspace "Peer$seedId\$($Settings.SharedFolder)\$payload"
        $sizeByFile[$payload] = (Get-Item -LiteralPath $original).Length
        $hashByFile[$payload] = (Get-FileHash -LiteralPath $original -Algorithm MD5).Hash.ToLowerInvariant()
    }

    $timer = [Diagnostics.Stopwatch]::StartNew()
    Start-PeerGroup $Settings.Seeds 'seed'
    Wait-Until $Settings.FirstWaveSeconds
    Start-PeerGroup $Settings.FirstWave 'download'
    Wait-Until $Settings.SecondWaveSeconds
    Start-PeerGroup $Settings.SecondWave 'download'

    $deadline = $Settings.SecondWaveSeconds + $Settings.HandoffGraceSeconds
    while ($true) {
        Show-PeerOutput
        Check-Running
        $stillStarting = $Settings.SecondWave | Where-Object { !$peers[$_].SeenList }
        if (!$stillStarting -and (Test-SeedHandoff)) { break }
        if ($timer.Elapsed.TotalSeconds -ge $deadline) {
            throw 'Seed handoff could not be performed. Check the late wave and the first wave segment logs.'
        }
        Start-Sleep -Milliseconds 150
    }
    foreach ($id in $Settings.Seeds) {
        Stop-Peer $id
        Write-Host "Peer$id terminated"
        Add-Content -LiteralPath (Join-Path $logFolder 'Demo.txt') -Value "Peer$id terminated"
    }
    Set-Content -LiteralPath (Join-Path $logFolder 'Seed handoff seconds.txt') -Value ([Math]::Round($timer.Elapsed.TotalSeconds, 2))

    while (!(Test-SavedFiles)) {
        if ($timer.Elapsed.TotalSeconds -ge $Settings.RunTimeoutSeconds) {
            throw 'Downloads timed out. See Demo Workspace\Peers\Logs for the last peer output.'
        }
        Show-PeerOutput
        Check-Running
        Start-Sleep -Milliseconds 150
    }
    Show-PeerOutput
    Set-Content -LiteralPath (Join-Path $logFolder 'Completed seconds.txt') -Value ([Math]::Round($timer.Elapsed.TotalSeconds, 2))
    Write-Host ""
    Write-Host "All 11 downloading peers saved both files. Use menu options 5 and 6."
} finally {
    foreach ($id in @($peers.Keys)) {
        try { Stop-Peer $id } catch { Write-Warning $_.Exception.Message }
        $peers[$id].Process.Dispose()
    }
}
