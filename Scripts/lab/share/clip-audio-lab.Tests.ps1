#!/usr/bin/env pwsh
<#
.SYNOPSIS
    Test suite for the lane smoke-clip-audio host-side scripts: clip-stim.ps1, clip-read.ps1,
    sound-play.ps1, stage-clip-audio.ps1 and readback-clip-audio.ps1.

.DESCRIPTION
    Runs on macOS / Linux under PowerShell 7 with no external dependencies; exit code 0 when every
    case passes, 1 otherwise. Each script is dot-sourced with -NoRun and its pure helpers driven.
    NOTHING here touches a clipboard, plays a sound or calls Win32: the Add-Type / user32 /
    SoundPlayer halves cannot run off Windows and are not exercised (listed in the lane report).

    One case runs a child pwsh with the EXACT -Command form the smoke jobs hand to the RemoteApp,
    with USERPROFILE pointed at a temporary directory holding a stub script, to show that
    PowerShell itself resolves the host-local path and binds -Mode. PowerShell 7 on a Unix path
    stands in for 5.1 on Windows there; that difference is registered, not tested.

.EXAMPLE
    pwsh -NoProfile -File ./clip-audio-lab.Tests.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'clip-stim.ps1') -NoRun
. (Join-Path $PSScriptRoot 'clip-read.ps1') -NoRun
. (Join-Path $PSScriptRoot 'sound-play.ps1') -NoRun
. (Join-Path $PSScriptRoot 'stage-clip-audio.ps1') -NoRun
. (Join-Path $PSScriptRoot 'readback-clip-audio.ps1') -NoRun

$script:TestTotal = 0
$script:TestFailed = 0
function Test-Case {
    param([string] $Name, [scriptblock] $Body)
    $script:TestTotal++
    try {
        $ok = & $Body
        if ($ok -eq $true) { Write-Output "PASS  $Name" } else { $script:TestFailed++; Write-Output "FAIL  $Name" }
    } catch {
        $script:TestFailed++
        Write-Output "FAIL  $Name -- $($_.Exception.Message)"
    }
}

Test-Case 'clip-stim: -Mode accepts exactly Text and Excluded' {
    $refused = 0
    foreach ($bad in @('text', 'EXCLUDED', '', 'Other', ' Text')) {
        try { ConvertTo-ClipStimMode $bad | Out-Null } catch { $refused++ }
    }
    (ConvertTo-ClipStimMode 'Text') -eq 'Text' -and (ConvertTo-ClipStimMode 'Excluded') -eq 'Excluded' -and $refused -eq 5
}

Test-Case 'clip-stim: the exclusion formats are the bridge four, each a 4-byte value' {
    $names = @(Get-ClipStimExclusionFormats | ForEach-Object { $_.Name })
    $bridge = Get-Content -Raw (Join-Path $PSScriptRoot '../../../App/CRBridge/crclip_bridge.c') -ErrorAction SilentlyContinue
    $inBridge = $true
    if ($bridge) { foreach ($n in $names) { if (-not $bridge.Contains('"' + $n + '"')) { $inBridge = $false } } }
    $names.Count -eq 4 -and (($names -join ',') -eq 'ExcludeClipboardContentFromMonitorProcessing,CanIncludeInClipboardHistory,CanUploadToCloudClipboard,Clipboard Viewer Ignore') -and $inBridge -and
        (@(Get-ClipStimExclusionFormats | Where-Object { [BitConverter]::GetBytes($_.Value).Length -ne 4 }).Count -eq 0)
}

Test-Case 'clip-stim: the marker carries status, mode, length, counts, sequence and stamp -- never the text' {
    $utc = [datetime]::new(2026, 11, 30, 1, 2, 3, [DateTimeKind]::Utc)
    $lines = Get-ClipStimMarkerLines -Mode 'Excluded' -TextUnits 22 -FormatsSet 5 -Sequence ([uint32]4711) -Utc $utc
    $joined = $lines -join "`n"
    $lines.Count -eq 7 -and $lines[0] -ceq '[clip-stim] status=ok' -and $lines[1] -eq '[clip-stim] mode=Excluded' -and
        $lines[2] -eq '[clip-stim] text-utf16-units=22' -and $lines[3] -eq '[clip-stim] formats-set=5' -and
        $lines[4] -eq '[clip-stim] formats-expected=5' -and $lines[5] -eq '[clip-stim] clipboard-seq=4711' -and
        $lines[6] -eq '[clip-stim] utc=2026-11-30T01:02:03Z' -and
        -not $joined.Contains($script:ClipStimText) -and ($script:ClipStimText -cmatch '^[ -~]+$')
}

Test-Case 'clip-stim: a failed step is written as status=failed, with no sequence number' {
    $utc = [datetime]::new(2026, 11, 30, 1, 2, 3, [DateTimeKind]::Utc)
    $lines = Get-ClipStimMarkerLines -Mode 'Text' -TextUnits 22 -FormatsSet 0 -Sequence $null -FailedStep 'EmptyClipboard' -Utc $utc
    $lines[0] -ceq '[clip-stim] status=failed step=EmptyClipboard' -and $lines[4] -eq '[clip-stim] formats-expected=1' -and
        @($lines | Where-Object { $_ -like '*clipboard-seq*' }).Count -eq 0 -and
        (Get-ClipStimExpectedFormats -Mode 'Text') -eq 1 -and (Get-ClipStimExpectedFormats -Mode 'Excluded') -eq 5
}

Test-Case 'clip-stim: the clipboard has an owner window, every step is checked, one marker write' {
    $src = Get-Content -Raw (Join-Path $PSScriptRoot 'clip-stim.ps1')
    -not $src.Contains('OpenClipboard([IntPtr]::Zero)') -and $src.Contains('OpenClipboard($owner.Handle)') -and
        $src.Contains('$cp.Parent = [IntPtr](-3)') -and $src.Contains("if (-not `$native::EmptyClipboard()) { throw") -and
        $src.Contains("if (`$p -eq [IntPtr]::Zero) { [void]`$native::GlobalFree(`$h); throw") -and
        $src.Contains("-eq [IntPtr]::Zero) { [void]`$native::GlobalFree(`$h); throw (New-ClipStimFailure `$Step) }") -and
        $src.Contains("if (`$set -ne (Get-ClipStimExpectedFormats -Mode `$Mode)) { throw") -and
        ([regex]::Matches($src, 'WriteAllLines\(')).Count -eq 1 -and $src.Contains('-FailedStep $failedStep')
}

Test-Case 'clip-stim: it waits before writing and lingers after, under twenty seconds in all' {
    $script:StimDelaySeconds -ge 3 -and $script:LingerSeconds -ge 8 -and ($script:StimDelaySeconds + $script:LingerSeconds) -le 20
}

Test-Case 'clip-read: format table, then length and SHA-256 of the UTF-16LE text -- never the text' {
    $formats = @([pscustomobject]@{ Id = 13; Name = '' }, [pscustomobject]@{ Id = 0xC0F1; Name = 'CanUploadToCloudClipboard' })
    $lines = Get-ClipReadLines -Formats $formats -Text 'macdows-smoke-clip-7f3a'
    $sha = [Security.Cryptography.SHA256]::Create()
    $want = ($sha.ComputeHash([Text.Encoding]::Unicode.GetBytes('macdows-smoke-clip-7f3a')) | ForEach-Object { $_.ToString('x2') }) -join ''
    $lines.Count -eq 4 -and $lines[0] -eq '[clip-read] formats=2' -and $lines[1] -eq '[clip-read] format id=0x000d name=-' -and
        $lines[2] -eq '[clip-read] format id=0xc0f1 name=CanUploadToCloudClipboard' -and
        $lines[3] -eq "[clip-read] text-utf16-units=23 sha256-utf16le=$want" -and -not (($lines -join "`n").Contains('macdows-smoke'))
}

Test-Case 'clip-read: the gate opens only on this round''s ok marker and an unchanged sequence number' {
    $ok = @('[clip-stim] status=ok', '[clip-stim] mode=Text', '[clip-stim] clipboard-seq=42', '[clip-stim] utc=x')
    (Get-ClipReadGate -MarkerLines $ok -CurrentSequence 42) -eq 'match' -and
        (Get-ClipReadGate -MarkerLines $ok -CurrentSequence 43) -eq 'changed' -and
        (Get-ClipReadGate -MarkerLines $null -CurrentSequence 42) -eq 'no-marker' -and
        (Get-ClipReadGate -MarkerLines @() -CurrentSequence 42) -eq 'no-marker' -and
        (Get-ClipReadGate -MarkerLines @('[clip-stim] status=failed step=OpenClipboard', '[clip-stim] clipboard-seq=42') -CurrentSequence 42) -eq 'stim-failed' -and
        (Get-ClipReadGate -MarkerLines @('[clip-stim] status=ok') -CurrentSequence 42) -eq 'stim-failed' -and
        (Get-ClipReadGate -MarkerLines @('[clip-stim] status=ok', '[clip-stim] clipboard-seq=42', '[clip-stim] clipboard-seq=42') -CurrentSequence 42) -eq 'stim-failed' -and
        (Get-ClipReadGate -MarkerLines @('[clip-stim] STATUS=OK', '[clip-stim] clipboard-seq=42') -CurrentSequence 42) -eq 'stim-failed'
}

Test-Case 'clip-read: a closed gate writes the state word alone, and nothing is read before the gate' {
    $lines = @(Get-ClipReadStateLines -State 'changed')
    $src = Get-Content -Raw (Join-Path $PSScriptRoot 'clip-read.ps1')
    $body = $src.Substring($src.IndexOf('function Read-HostClipboard'))
    $firstGate = $body.IndexOf('Get-ClipReadGate')
    $open = $body.IndexOf('$native::OpenClipboard(')
    $secondGate = $body.IndexOf('Get-ClipReadGate', $open)
    $lines.Count -eq 1 -and $lines[0] -ceq '[clip-read] state=changed' -and $firstGate -gt 0 -and $firstGate -lt $open -and
        $secondGate -gt $open -and $secondGate -lt $body.IndexOf('EnumClipboardFormats(0)') -and
        $secondGate -lt $body.IndexOf('GetClipboardData(13)') -and
        ([regex]::Matches($body, 'if \(\$state -ne ''match''\) \{ return')).Count -eq 2
}

Test-Case 'clip-read: an empty clipboard says so' {
    $lines = Get-ClipReadLines -Formats @() -Text $null
    $lines.Count -eq 2 -and $lines[0] -eq '[clip-read] formats=0' -and $lines[1] -eq '[clip-read] text=none'
}

Test-Case 'sound-play: the first existing system wav is chosen, none when none exists' {
    $only = { param($p) $p.EndsWith('chimes.wav') }
    (Select-SoundPlayFile -MediaDir 'M' -Exists $only) -eq 'chimes.wav' -and
        $null -eq (Select-SoundPlayFile -MediaDir 'M' -Exists { param($p) $false }) -and
        (Select-SoundPlayFile -MediaDir 'M' -Exists { param($p) $true }) -eq 'Windows Notify System Generic.wav'
}

Test-Case 'sound-play: marker lines, and the whole run stays under ten seconds of sound' {
    $lines = Get-SoundPlayMarkerLines -File $null -Plays 0 -Utc ([datetime]::new(2026, 11, 30, 0, 0, 0, [DateTimeKind]::Utc))
    $lines[0] -eq '[sound-play] file=none' -and $lines[1] -eq '[sound-play] plays=0' -and $lines[2] -eq '[sound-play] utc=2026-11-30T00:00:00Z' -and
        $script:Plays -le 3 -and $script:StimDelaySeconds -le 5
}

Test-Case 'stage / readback: the same three results are cleared before and carried back after' {
    $staged = @(Get-StageClipAudioScripts)
    $cleared = @(Get-StageClipAudioResults)
    $carried = @(Get-ReadbackClipAudioPairs | ForEach-Object { $_[0] })
    ($staged -join ',') -eq 'clip-stim.ps1,clip-read.ps1,sound-play.ps1' -and ($cleared -join ',') -eq ($carried -join ',') -and
        @($staged | Where-Object { -not (Test-Path (Join-Path $PSScriptRoot $_)) }).Count -eq 0
}

Test-Case 'stage: the previous round''s results are removed (on a temporary directory)' {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('clip-audio-stage-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        foreach ($n in Get-StageClipAudioResults) { Set-Content -LiteralPath (Join-Path $tmp $n) -Value 'previous round' }
        Set-Content -LiteralPath (Join-Path $tmp 'keep.txt') -Value 'not a result'
        $lines = @(Clear-StageClipAudioResults -Dir $tmp)
        $left = @(Get-StageClipAudioResults | Where-Object { Test-Path -LiteralPath (Join-Path $tmp $_) })
        $left.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $tmp 'keep.txt')) -and $lines.Count -eq 3 -and
            $lines[0] -ceq '[stage-clip-audio] clip-stim.done cleared=True' -and
            @($lines | Where-Object { $_ -notlike '* cleared=True' }).Count -eq 0
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmp
    }
}

Test-Case 'no script names a session, policy, registry, service, task, network or elevation command' {
    $bad = 'logoff|tsdiscon|shutdown|LockWorkStation|quser|reg add|Set-ItemProperty|New-ItemProperty|schtasks|Register-ScheduledTask|New-Service|sc\.exe|Stop-Computer|Restart-Computer|Disconnect|rwinsta' +
        '|Invoke-WebRequest|Invoke-RestMethod|iwr |irm |WebClient|HttpClient|WebRequest|DownloadFile|DownloadString|Start-BitsTransfer|BitsTransfer|curl|wget|https?://|Net\.Sockets|TcpClient' +
        '|RunAs|Start-Process|Verb|runas\.exe|Set-ExecutionPolicy|Add-LocalGroupMember|net localgroup|Enable-PSRemoting|Invoke-Command|New-PSSession'
    $hits = foreach ($n in 'clip-stim.ps1', 'clip-read.ps1', 'sound-play.ps1', 'stage-clip-audio.ps1', 'readback-clip-audio.ps1') {
        Select-String -Path (Join-Path $PSScriptRoot $n) -Pattern $bad
    }
    @($hits).Count -eq 0
}

Test-Case 'the smoke jobs'' -Command form resolves the host-local path and binds -Mode' {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('clip-audio-lab-' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path (Join-Path $tmp 'macdows-lab') -Force | Out-Null
        Set-Content -Path (Join-Path $tmp 'macdows-lab/clip-stim.ps1') -Value 'param([string] $Mode) "stub-mode=$Mode"'
        $saved = $env:USERPROFILE
        $env:USERPROFILE = $tmp
        try {
            $out = & pwsh -NoProfile -Command '. (Join-Path (Get-Item Env:USERPROFILE).Value macdows-lab\clip-stim.ps1) -Mode Excluded'
        } finally {
            $env:USERPROFILE = $saved
        }
        ($out -join '') -eq 'stub-mode=Excluded'
    } finally {
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $tmp
    }
}

Write-Output ''
Write-Output "$($script:TestTotal - $script:TestFailed) passed, $script:TestFailed failed"
# A run that reaches this summary with no case counted must not read as a pass.
if ($script:TestTotal -eq 0) { Write-Output 'FAIL: no test case ran'; exit 1 }
if ($script:TestFailed -ne 0) { exit 1 }
exit 0
