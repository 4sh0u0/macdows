<#
.SYNOPSIS
    Lab sound stimulus (authorized e2e lab, owner's own test host; lane smoke-clip-audio). Plays a
    short system wav through the host's audio device a few times (under ten seconds in all) and
    writes a done marker to %USERPROFILE%\macdows-lab\sound-play.done.

.DESCRIPTION
    Launched by window-smoke as its RemoteApp (jobs/smoke-audio-*.env) from the host-local copy.
    Under WINDOW_SMOKE_AUDIO=on the host's sound is redirected to the client, so A LIVE RUN PLAYS
    THIS THROUGH THE MAC'S SPEAKERS; under off the server is told not to send audio. It waits
    StimDelaySeconds first so the audio channel is up, uses System.Media.SoundPlayer (the audio
    device path, not the console beep), and changes nothing on the host but the marker file.

    -NoRun defines the functions and returns (the offline suite uses that).
#>
[CmdletBinding()]
param([switch] $NoRun)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:StimDelaySeconds = 4
$script:Plays = 3

# The system wavs tried, in order; the first that exists is played.
function Get-SoundPlayCandidates {
    @('Windows Notify System Generic.wav', 'chimes.wav', 'tada.wav', 'Windows Ding.wav')
}

function Select-SoundPlayFile {
    param([string] $MediaDir, [scriptblock] $Exists = { param($p) Test-Path -LiteralPath $p })
    foreach ($name in Get-SoundPlayCandidates) {
        $path = Join-Path $MediaDir $name
        if (& $Exists $path) { return $name }
    }
    return $null
}

function Get-SoundPlayMarkerLines {
    param([AllowNull()][string] $File, [int] $Plays, [datetime] $Utc)
    @(
        "[sound-play] file=$(if ($File) { $File } else { 'none' })"
        "[sound-play] plays=$Plays"
        ('[sound-play] utc=' + $Utc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
    )
}

if ($NoRun) { return }

$dir = Join-Path $env:USERPROFILE 'macdows-lab'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Start-Sleep -Seconds $script:StimDelaySeconds
$media = Join-Path $env:WINDIR 'Media'
$file = Select-SoundPlayFile -MediaDir $media
$played = 0
if ($file) {
    $player = New-Object System.Media.SoundPlayer (Join-Path $media $file)
    for ($i = 0; $i -lt $script:Plays; $i++) {
        $player.PlaySync()
        $played++
        Start-Sleep -Milliseconds 300
    }
}
[IO.File]::WriteAllLines((Join-Path $dir 'sound-play.done'), [string[]](Get-SoundPlayMarkerLines -File $file -Plays $played -Utc (Get-Date)))
Start-Sleep -Seconds 2
