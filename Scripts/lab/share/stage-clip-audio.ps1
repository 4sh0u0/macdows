# lab staging for lane smoke-clip-audio (authorized e2e lab, owner's own test host): copies the
# three host-side stimulus / readback scripts from the relay's redirected drive into the account's
# own lab directory (the one stage.ps1 creates), clears the previous round's markers and results so
# none of them can be read as this round's, and writes a done marker back. Unelevated; touches only
# files under %USERPROFILE%\macdows-lab\. stage.ps1 is untouched.
param([switch] $NoRun)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-StageClipAudioScripts { @('clip-stim.ps1', 'clip-read.ps1', 'sound-play.ps1') }
function Get-StageClipAudioResults { @('clip-stim.done', 'clip-read-out.txt', 'sound-play.done') }

# Removes the previous round's results from $Dir and returns one `cleared=` line per result (gate
# r1 I-6: the offline suite drives this on a temporary directory).
function Clear-StageClipAudioResults {
    param([string] $Dir)
    foreach ($name in Get-StageClipAudioResults) {
        Remove-Item -Force -ErrorAction SilentlyContinue -LiteralPath (Join-Path $Dir $name)
    }
    foreach ($name in Get-StageClipAudioResults) {
        "[stage-clip-audio] $name cleared=$(-not (Test-Path -LiteralPath (Join-Path $Dir $name)))"
    }
}

if ($NoRun) { return }

$dir = Join-Path $env:USERPROFILE 'macdows-lab'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$clearedLines = @(Clear-StageClipAudioResults -Dir $dir)
$lines = New-Object System.Collections.ArrayList
foreach ($name in Get-StageClipAudioScripts) {
    Copy-Item (Join-Path '\\tsclient\lab' $name) (Join-Path $dir $name) -Force
    [void]$lines.Add("[stage-clip-audio] $name present=$(Test-Path (Join-Path $dir $name))")
}
foreach ($line in $clearedLines) { [void]$lines.Add($line) }
[IO.File]::WriteAllLines('\\tsclient\lab\stage-clip-audio.done', [string[]]$lines)
