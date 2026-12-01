# lab readback for lane smoke-clip-audio (authorized e2e lab, owner's own test host): runs the
# host-local clip-read.ps1 (the clipboard's format table, text length and digest -- never the text),
# then copies the round's markers and results back over the relay's redirected drive as
# <name>-out.txt and writes a done marker that says which of them existed. Unelevated; writes only
# under %USERPROFILE%\macdows-lab\ and \\tsclient\lab\. readback.ps1 is untouched. clip-read.ps1
# reads the clipboard only while it still holds what this round's clip-stim.ps1 wrote (gate r1
# I-4). The relay job passes -clipboard (relay.command's one extra shape), so this connection does
# not redirect the client's clipboard; clip-read.ps1 still reads only while the sequence number
# matches the marker, and a `changed` state word is read by the record as no evidence.
param([switch] $NoRun)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-ReadbackClipAudioPairs {
    @(
        , @('clip-stim.done', 'clip-stim-out.txt')
        , @('clip-read-out.txt', 'clip-read-out.txt')
        , @('sound-play.done', 'sound-play-out.txt')
    )
}

if ($NoRun) { return }

$dir = Join-Path $env:USERPROFILE 'macdows-lab'
$reader = Join-Path $dir 'clip-read.ps1'
$lines = New-Object System.Collections.ArrayList
if (Test-Path $reader) {
    try { & $reader; [void]$lines.Add('[readback-clip-audio] clip-read ran=True') }
    catch { [void]$lines.Add('[readback-clip-audio] clip-read ran=False') }
} else {
    [void]$lines.Add('[readback-clip-audio] clip-read ran=False (not staged)')
}
foreach ($pair in Get-ReadbackClipAudioPairs) {
    $src = Join-Path $dir $pair[0]
    $present = Test-Path $src
    if ($present) { Copy-Item $src (Join-Path '\\tsclient\lab' $pair[1]) -Force }
    [void]$lines.Add("[readback-clip-audio] $($pair[0]) present=$present")
}
[IO.File]::WriteAllLines('\\tsclient\lab\readback-clip-audio.done', [string[]]$lines)
