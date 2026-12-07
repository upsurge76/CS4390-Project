param(
    [Parameter(Mandatory = $true)][ValidateSet('Tracker', 'seed', 'download', 'manual')][string]$Mode,
    [int]$Id
)

$ErrorActionPreference = 'Stop'
try {
    $source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Source\DemoNetwork.cs'))
    Add-Type -TypeDefinition $source -Language CSharp -ErrorAction Stop
    $root = (Get-Location).ProviderPath
    if ($Mode -eq 'Tracker') {
        $tracker = [ClassDemo.Tracker]::new($root)
        [Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
    } else {
        $peer = [ClassDemo.Peer]::new($root, $Id)
        $peer.Run($Mode)
    }
} catch {
    $cause = $_.Exception.GetBaseException()
    $label = if ($Mode -eq 'Tracker') { 'Tracker' } else { "Peer$Id" }
    [Console]::Error.WriteLine(("{0}: {1}" -f $label, $cause.Message))
    exit 1
}
