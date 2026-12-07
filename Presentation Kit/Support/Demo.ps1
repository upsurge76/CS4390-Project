param(
    [ValidateSet('Menu', 'Prepare', 'Start', 'Registrations', 'Files', 'MD5')]
    [string]$Action = 'Menu',
    [ValidateSet('Tracker', 'Peers')][string]$Role,
    [string]$TrackerIp
)

$ErrorActionPreference = 'Stop'
$settings = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'Demo Settings.psd1')
$kit = Split-Path $PSScriptRoot
$originals = Join-Path $kit 'Demo Files'
$workspaceRoot = Join-Path $kit 'Demo Workspace'
$allPeers = @($settings.Seeds + $settings.FirstWave + $settings.SecondWave)
$downloadingPeers = @($settings.FirstWave + $settings.SecondWave)
$payloads = @($settings.SmallFile, $settings.LargeFile)

function Set-RolePaths {
    $script:workspace = Join-Path $workspaceRoot $Role
    $script:lockPath = Join-Path $workspaceRoot "$Role.lock"
    $script:ipPath = Join-Path $workspace 'Tracker IPv4.txt'
    $script:stopPath = Join-Path $workspace 'Stop'
}

function Test-Ipv4([string]$Address) {
    $parsed = $null
    return $Address -match '^\d{1,3}(\.\d{1,3}){3}$' -and
        [Net.IPAddress]::TryParse($Address, [ref]$parsed) -and $parsed.ToString() -eq $Address -and
        !$parsed.Equals([Net.IPAddress]::Any) -and !$parsed.Equals([Net.IPAddress]::Broadcast)
}

function Get-LocalAddresses {
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($adapter.OperationalStatus -ne 'Up' -or $adapter.NetworkInterfaceType -eq 'Loopback') { continue }
        $info = $adapter.GetIPProperties()
        foreach ($address in $info.UnicastAddresses) {
            if ($address.Address.AddressFamily -eq 'InterNetwork') {
                [pscustomobject]@{
                    Address = $address.Address.ToString()
                    Adapter = $adapter.Name
                    HasGateway = [bool](@($info.GatewayAddresses | Where-Object {
                        $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0'
                    }).Count)
                }
            }
        }
    }
}

function Lock-Role {
    New-Item -ItemType Directory -Force -Path $workspaceRoot | Out-Null
    try {
        return [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        throw "$Role is already running. Use menu 8 to stop it."
    }
}

function Test-RoleRunning {
    $lock = $null
    try {
        $lock = Lock-Role
        return $false
    } catch {
        return $true
    } finally {
        if ($lock) { $lock.Dispose() }
    }
}

function Read-TrackerIp {
    if (!(Test-Path -LiteralPath $ipPath -PathType Leaf)) { throw 'Use menu 0 to set up this computer first.' }
    $address = (Get-Content -LiteralPath $ipPath -Raw).Trim()
    if (!(Test-Ipv4 $address)) { throw 'Use menu 0 to enter the Tracker computer IPv4 address.' }
    return $address
}

function Get-PeerFolder([int]$Id, [string]$Child = '') {
    $path = Join-Path $workspace "Peer$Id"
    if ($Child) { $path = Join-Path $path $Child }
    return $path
}

function Write-DemoFolders([string]$Address) {
    New-Item -ItemType Directory -Force -Path $workspace | Out-Null
    if ($Role -eq 'Tracker') {
        New-Item -ItemType Directory -Force -Path (Join-Path $workspace $settings.TrackerFolder) | Out-Null
        @($settings.TrackerPort, $settings.TrackerFolder, $settings.TrackerDeadSeconds, $Address) |
            Set-Content -LiteralPath (Join-Path $workspace 'sconfig') -Encoding Ascii
    } else {
        foreach ($id in $allPeers) {
            $peer = Get-PeerFolder $id
            $share = Get-PeerFolder $id $settings.SharedFolder
            $cache = Get-PeerFolder $id $settings.CacheFolder
            New-Item -ItemType Directory -Force -Path @($share, $cache) | Out-Null
            @($settings.TrackerPort, $Address, $settings.RefreshSeconds, $settings.SegmentBytes,
              $settings.LargeBatchMilliseconds, $settings.FirstWave[0], $settings.CacheFolder) |
                Set-Content -LiteralPath (Join-Path $peer 'clientThreadConfig.cfg') -Encoding Ascii
            @(($settings.FirstPeerPort + $id - 1), $settings.SharedFolder) |
                Set-Content -LiteralPath (Join-Path $peer 'serverThreadConfig.cfg') -Encoding Ascii
        }
        for ($i = 0; $i -lt $payloads.Count; $i++) {
            $share = Get-PeerFolder $settings.Seeds[$i] $settings.SharedFolder
            $payload = $payloads[$i]
            $destination = Join-Path $share $payload
            if (!(Test-Path -LiteralPath $destination)) {
                Copy-Item -LiteralPath (Join-Path $originals $payload) -Destination $destination
            }
        }
    }
    $Address | Set-Content -LiteralPath $ipPath -Encoding Ascii
    @(
        "Role                 $Role"
        "Tracker IPv4         $Address"
        "Tracker TCP port     $($settings.TrackerPort)"
        "Tracker folder       $($settings.TrackerFolder)"
        "Peer shared folder   $($settings.SharedFolder)"
        "Peer cache folder    $($settings.CacheFolder)"
        "Peer TCP ports       $($settings.FirstPeerPort) through $($settings.FirstPeerPort + $allPeers.Count - 1)"
        "Tracker refresh      $($settings.RefreshSeconds) seconds"
        "Seeds at 0 s         Peers $($settings.Seeds -join ', ')"
        "At $($settings.FirstWaveSeconds) s             Peers $($settings.FirstWave -join ', ')"
        "At $($settings.SecondWaveSeconds) s             Peers $($settings.SecondWave -join ', '), then stop the seeds"
        "Segment size         $($settings.SegmentBytes) bytes"
        "Large-file pacing    $($settings.LargeBatchMilliseconds) ms per pair of segments"
    ) | Set-Content -LiteralPath (Join-Path $workspace 'Active Configuration.txt') -Encoding Ascii
}

function Confirm-Clean {
    if ($Role -eq 'Tracker') {
        if (Get-ChildItem -Force -LiteralPath (Join-Path $workspace $settings.TrackerFolder) | Select-Object -First 1) {
            throw 'The tracker folder has data from a previous run. Use menu 9 to reset.'
        }
        return
    }
    for ($i = 0; $i -lt $settings.Seeds.Count; $i++) {
        $id = $settings.Seeds[$i]
        $files = @(Get-ChildItem -Force -LiteralPath (Get-PeerFolder $id $settings.SharedFolder))
        $reference = Get-FileHash -LiteralPath (Join-Path $originals $payloads[$i]) -Algorithm MD5
        if ($files.Count -ne 1 -or $files[0].Name -ne $payloads[$i] -or
            (Get-FileHash -LiteralPath $files[0].FullName -Algorithm MD5).Hash -ne $reference.Hash) {
            throw "Peer$id needs its original seed file only. Use menu 9 to reset."
        }
    }
    foreach ($id in $downloadingPeers) {
        foreach ($folder in @($settings.SharedFolder, $settings.CacheFolder)) {
            if (Get-ChildItem -Force -LiteralPath (Get-PeerFolder $id $folder) | Select-Object -First 1) {
                throw "Peer$id has data from a previous run. Use menu 9 to reset."
            }
        }
    }
}

function Read-TrackerList([string]$Address) {
    $client = [Net.Sockets.TcpClient]::new()
    try {
        $attempt = $client.BeginConnect($Address, $settings.TrackerPort, $null, $null)
        if (!$attempt.AsyncWaitHandle.WaitOne(2500)) { throw "Timed out reaching $Address port $($settings.TrackerPort)." }
        $client.EndConnect($attempt)
        $client.ReceiveTimeout = 2500
        $client.SendTimeout = 2500
        $stream = $client.GetStream()
        $request = [Text.Encoding]::ASCII.GetBytes("<REQ LIST>`n")
        $stream.Write($request, 0, $request.Length)
        $response = [IO.StreamReader]::new($stream).ReadToEnd()
        if ($response -notmatch '^<REP LIST (\d+)>\r?\n' -or $response -notmatch '(?m)^<REP LIST END>\r?$') {
            throw 'The port is open, but the CS 4390 tracker did not reply to LIST.'
        }
        return $response
    } finally { $client.Dispose() }
}

function Start-Role {
    $address = Read-TrackerIp
    $lock = Lock-Role
    try {
        Confirm-Clean
        if (Test-Path -LiteralPath $stopPath) { Remove-Item -LiteralPath $stopPath }
        if ($Role -eq 'Tracker') {
            $hostScript = Join-Path $PSScriptRoot 'DemoHost.ps1'
            $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode Tracker' -f $hostScript
            $tracker = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $arguments -WorkingDirectory $workspace -NoNewWindow -PassThru
            try {
                while (!(Test-Path -LiteralPath $stopPath)) {
                    if ($tracker.WaitForExit(200)) { throw "Tracker exited (code $($tracker.ExitCode))." }
                }
            } finally {
                if (!$tracker.HasExited) { $tracker.Kill(); $tracker.WaitForExit() }
                $tracker.Dispose()
            }
        } else {
            $list = Read-TrackerList $address
            if ($list -notmatch '^<REP LIST 0>') {
                throw 'The tracker already has files. Stop and reset both computers before starting again.'
            }
            & (Join-Path $PSScriptRoot 'Start-Peers.ps1') -Workspace $workspace -Settings $settings
        }
    } finally { $lock.Dispose() }
}

function Open-Folder([string]$Path) {
    Start-Process explorer.exe -ArgumentList ('"{0}"' -f $Path)
}

function Open-Window([string]$Mode) {
    Start-Process -FilePath $env:ComSpec -WorkingDirectory $PSScriptRoot -ArgumentList @('/d', '/k', "Demo-Window.cmd $Mode $Role")
}

function Show-SavedFiles {
    Read-TrackerIp | Out-Null
    $rows = foreach ($id in $downloadingPeers) {
        $folder = Get-PeerFolder $id $settings.SharedFolder
        $status = [ordered]@{ Peer = "Peer$id"; Folder = "Peer$id\$($settings.SharedFolder)" }
        foreach ($payload in $payloads) {
            $actual = Get-Item -LiteralPath (Join-Path $folder $payload) -ErrorAction SilentlyContinue
            $expected = Get-Item -LiteralPath (Join-Path $originals $payload)
            $status[$payload] = if ($actual -and $actual.Length -eq $expected.Length) { "$($actual.Length) bytes" } else { 'Waiting' }
        }
        [pscustomobject]$status
    }
    $rows | Format-Table -AutoSize | Out-Host
    if (!($rows | Where-Object { $_.($payloads[0]) -eq 'Waiting' -or $_.($payloads[1]) -eq 'Waiting' })) {
        Open-Folder (Get-PeerFolder $downloadingPeers[-1] $settings.SharedFolder)
    }
}

function Show-Md5 {
    $reference = Join-Path (Get-PeerFolder $settings.Seeds[1] $settings.SharedFolder) $settings.LargeFile
    $download = Join-Path (Get-PeerFolder $downloadingPeers[-1] $settings.SharedFolder) $settings.LargeFile
    if (!(Test-Path -LiteralPath $download -PathType Leaf)) { throw 'Peer13 is still downloading. Wait for the live demo to finish.' }
    foreach ($file in @($reference, $download)) {
        Write-Host ('> certutil -hashfile "{0}" MD5' -f $file)
        & certutil.exe -hashfile $file MD5
        if ($LASTEXITCODE -ne 0) { throw "certutil failed for $file." }
        Write-Host ''
    }
    if ((Get-FileHash -LiteralPath $reference -Algorithm MD5).Hash -ne (Get-FileHash -LiteralPath $download -Algorithm MD5).Hash) {
        throw 'MD5 mismatch.'
    }
    Write-Host 'MATCH - Peer13 downloaded the same large file.' -ForegroundColor Green
}

function Set-Network {
    $previous = $null
    if (Test-Path -LiteralPath $ipPath) { $previous = Read-TrackerIp }
    if ($Role -eq 'Tracker') {
        $addresses = @(Get-LocalAddresses | Sort-Object HasGateway -Descending)
        if (!$addresses.Count) { throw 'Connect this computer to the demo network first.' }
        Write-Host ''
        Write-Host 'Choose the IPv4 for the Wi-Fi or Ethernet network both computers share.'
        for ($i = 0; $i -lt $addresses.Count; $i++) {
            Write-Host " $($i + 1)  $($addresses[$i].Address)  $($addresses[$i].Adapter)"
        }
        $suggested = 1
        for ($i = 0; $i -lt $addresses.Count; $i++) {
            if ($addresses[$i].Address -eq $previous) { $suggested = $i + 1 }
        }
        $choice = Read-Host "Network number [$suggested]"
        if (!$choice) { $choice = "$suggested" }
        if ($choice -notmatch '^\d{1,3}$' -or [int]$choice -lt 1 -or [int]$choice -gt $addresses.Count) {
            throw 'Choose one of the listed network numbers.'
        }
        $address = $addresses[[int]$choice - 1].Address
    } else {
        $address = (Read-Host "Enter the Tracker computer IPv4 [$previous]").Trim()
        if (!$address) { $address = $previous }
        if (!(Test-Ipv4 $address) -or $address.StartsWith('127.')) {
            throw 'Enter the Tracker computer LAN IPv4 (for example 192.168.1.23).'
        }
    }
    $lock = Lock-Role
    try { Write-DemoFolders $address } finally { $lock.Dispose() }
    Write-Host "Ready. Tracker IPv4 is $address." -ForegroundColor Green
}

function Reset-Demo {
    $address = Read-TrackerIp
    if ((Read-Host "Type RESET to clear $Role demo files and logs on this computer") -cne 'RESET') { return }
    $lock = Lock-Role
    try {
        $root = Get-Item -LiteralPath $workspaceRoot
        $target = Get-Item -LiteralPath $workspace
        $expectedPath = Join-Path $kit "Demo Workspace\$Role"
        if ($target.FullName -ne $expectedPath -or $target.Parent.FullName -ne $root.FullName -or
            ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($target.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-ChildItem -LiteralPath $target.FullName -Recurse -Force -Attributes ReparsePoint)) {
            throw 'Reset stopped because a demo folder is redirected.'
        }
        Remove-Item -LiteralPath $target.FullName -Recurse -Force
        Write-DemoFolders $address
    } finally { $lock.Dispose() }
    Write-Host "$Role is ready for a fresh run." -ForegroundColor Green
}

function Menu {
    Write-Host ''
    Write-Host 'CS 4390  /  FINAL DEMO'
    Write-Host ' 1  Tracker computer'
    Write-Host ' 2  Peers computer'
    $script:Role = switch (Read-Host 'This computer') { '1' { 'Tracker' } '2' { 'Peers' } default { return } }
    if (!$Role) { return }
    Set-RolePaths
    while ($true) {
        $address = if (Test-Path -LiteralPath $ipPath) { (Get-Content -LiteralPath $ipPath -Raw).Trim() } else { 'setup needed' }
        Write-Host ''
        Write-Host "CS 4390  /  $Role  /  $address"
        Write-Host ' 0  Set up or change the tracker IPv4'
        Write-Host ' 1  Show this computer IP addresses'
        if ($Role -eq 'Tracker') {
            Write-Host ' 2  Show the empty tracker folder and config'
            Write-Host ' 3  Start the tracker'
            Write-Host ' 4  Show the two .track files'
        } else {
            Write-Host ' 2  Show the two seed folders and config'
            Write-Host ' 3  Start the timed demo after the tracker is ready'
            Write-Host ' 4  Show Peer1 and Peer2 registration messages'
            Write-Host ' 5  Show saved files for Peers 3 through 13'
            Write-Host ' 6  Compare Peer13 and original MD5 hashes'
        }
        Write-Host ' 7  Test tracker connection'
        Write-Host ' 8  Stop this role'
        Write-Host ' 9  Reset this role for a fresh run'
        Write-Host ' Q  Quit menu'
        try {
            switch (Read-Host 'Choose') {
                '0' { Set-Network }
                '1' { Start-Process -FilePath $env:ComSpec -ArgumentList '/d /k ipconfig' }
                '2' {
                    Read-TrackerIp | Out-Null
                    if ($Role -eq 'Tracker') {
                        Open-Folder (Join-Path $workspace $settings.TrackerFolder)
                    } else {
                        foreach ($id in $settings.Seeds) { Open-Folder (Get-PeerFolder $id $settings.SharedFolder) }
                    }
                    Start-Process notepad.exe -ArgumentList ('"{0}"' -f (Join-Path $workspace 'Active Configuration.txt'))
                }
                '3' {
                    Read-TrackerIp | Out-Null
                    if (Test-RoleRunning) { throw "$Role is already running." }
                    Confirm-Clean
                    Open-Window 'Start'
                }
                '4' {
                    Read-TrackerIp | Out-Null
                    if ($Role -eq 'Tracker') {
                        Open-Folder (Join-Path $workspace $settings.TrackerFolder)
                    } else { Open-Window 'Registrations' }
                }
                '5' { if ($Role -eq 'Peers') { Open-Window 'Files' } }
                '6' { if ($Role -eq 'Peers') { Open-Window 'MD5' } }
                '7' {
                    $address = Read-TrackerIp
                    $reply = Read-TrackerList $address
                    Write-Host "Connection OK. Tracker $address replied to LIST." -ForegroundColor Green
                    Write-Host $reply.Trim()
                }
                '8' {
                    Read-TrackerIp | Out-Null
                    if (Test-RoleRunning) {
                        New-Item -ItemType File -Path $stopPath -Force | Out-Null
                        for ($i = 0; $i -lt 30 -and (Test-RoleRunning); $i++) { Start-Sleep -Milliseconds 150 }
                        if (Test-RoleRunning) { throw 'Still stopping. Try again in a moment.' }
                    }
                    Write-Host "$Role stopped."
                }
                '9' { Reset-Demo }
                'q' { return }
                default { Write-Host 'Choose one of the menu options.' }
            }
        } catch {
            Write-Host $_.Exception.Message -ForegroundColor Yellow
        }
    }
}

try {
    if ($Action -eq 'Menu') { Menu; exit 0 }
    if (!$Role) { throw 'Specify Tracker or Peers.' }
    Set-RolePaths
    switch ($Action) {
        'Prepare' {
            if (!(Test-Ipv4 $TrackerIp)) { throw 'Supply a valid Tracker IPv4 address.' }
            $lock = Lock-Role
            try { Write-DemoFolders $TrackerIp } finally { $lock.Dispose() }
        }
        'Start' { Start-Role }
        'Registrations' {
            $file = Join-Path $workspace 'Logs\Seed registrations.txt'
            if (!(Test-Path -LiteralPath $file)) { throw 'The starter has not recorded a seed registration yet.' }
            Get-Content -LiteralPath $file
        }
        'Files' { Show-SavedFiles }
        'MD5' { Show-Md5 }
    }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
