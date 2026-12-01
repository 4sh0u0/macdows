<#
.SYNOPSIS
    Lab clipboard stimulus (authorized e2e lab, owner's own test host; lane smoke-clip-audio). Puts
    a FIXED ASCII test text on the host clipboard -- alone (-Mode Text) or together with the four
    clipboard exclusion formats the bridge recognises (-Mode Excluded) -- then lingers so the
    window-smoke connection that launched it sees the server's format list.

.DESCRIPTION
    Launched by window-smoke as its RemoteApp (jobs/smoke-clip-*.env), from the host-local copy
    stage-clip-audio.ps1 put in %USERPROFILE%\macdows-lab\. The smoke connection has no redirected
    drive, so the done marker is written host-locally and carried back later by
    readback-clip-audio.ps1 through a relay connection.

    Timing: it waits StimDelaySeconds first, so the write lands AFTER the client's initial format
    list (window-smoke answers the channel's ready with it), then writes, then lingers
    LingerSeconds. Runs as the lab account, unelevated; changes nothing but the clipboard content
    and one marker file. The exclusion names are crclip_bridge.c's four (crclip_exclusion_names).

    The clipboard is opened with a message-only window as its owner, every Win32 step is checked,
    and the marker's first line says status=ok or status=failed step=<name> (a failed run lingers
    no further and exits 1). On success the marker also carries the clipboard sequence number
    right after the write, which clip-read.ps1 compares before it reads anything.

    -NoRun defines the functions and returns (the offline suite uses that).
#>
[CmdletBinding()]
param(
    [string] $Mode = 'Text',
    [switch] $NoRun
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ClipStimText = 'macdows-host-clip-5c1e'
$script:StimDelaySeconds = 5
$script:LingerSeconds = 10

function ConvertTo-ClipStimMode {
    param([string] $Value)
    switch -CaseSensitive ($Value) {
        'Text' { return 'Text' }
        'Excluded' { return 'Excluded' }
        default { throw "clip-stim: -Mode must be Text or Excluded" }
    }
}

# The four registered names a Windows program adds to keep content out of clipboard history /
# cloud sync, as crclip_bridge.c lists them, and the 4-byte value each one carries.
function Get-ClipStimExclusionFormats {
    @(
        [pscustomobject]@{ Name = 'ExcludeClipboardContentFromMonitorProcessing'; Value = [uint32]0 }
        [pscustomobject]@{ Name = 'CanIncludeInClipboardHistory'; Value = [uint32]0 }
        [pscustomobject]@{ Name = 'CanUploadToCloudClipboard'; Value = [uint32]0 }
        [pscustomobject]@{ Name = 'Clipboard Viewer Ignore'; Value = [uint32]0 }
    )
}

# The number of formats a successful write puts on the clipboard: the text, plus the four
# exclusion formats in Excluded mode. Anything else is a failed write.
function Get-ClipStimExpectedFormats {
    param([string] $Mode)
    if ($Mode -eq 'Excluded') { 1 + @(Get-ClipStimExclusionFormats).Count } else { 1 }
}

# The done marker: status first (ok, or failed and the step that failed), then mode, the text's
# UTF-16 length, how many formats were set, the clipboard sequence number right after the write
# (clip-read.ps1 reads the clipboard only while it is still this number) and a UTC stamp. Never
# the text itself. A failed run writes status=failed and no sequence number; the record treats
# that marker as an invalid run, like a missing one.
function Get-ClipStimMarkerLines {
    param([string] $Mode, [int] $TextUnits, [int] $FormatsSet, [AllowNull()][object] $Sequence,
        [string] $FailedStep = '', [datetime] $Utc)
    $lines = New-Object System.Collections.ArrayList
    if ($FailedStep) {
        [void]$lines.Add("[clip-stim] status=failed step=$FailedStep")
    } else {
        [void]$lines.Add('[clip-stim] status=ok')
    }
    [void]$lines.Add("[clip-stim] mode=$Mode")
    [void]$lines.Add("[clip-stim] text-utf16-units=$TextUnits")
    [void]$lines.Add("[clip-stim] formats-set=$FormatsSet")
    [void]$lines.Add("[clip-stim] formats-expected=$(Get-ClipStimExpectedFormats -Mode $Mode)")
    if (-not $FailedStep) { [void]$lines.Add("[clip-stim] clipboard-seq=$([uint32]$Sequence)") }
    [void]$lines.Add('[clip-stim] utc=' + $Utc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
    [string[]]$lines
}

# A failure of one named step: Invoke-ClipStim throws it and the main block records the step.
function New-ClipStimFailure {
    param([string] $Step)
    $e = New-Object System.InvalidOperationException ("clip-stim: $Step failed")
    $e.Data['Step'] = $Step
    $e
}

function Get-ClipStimLabDir { Join-Path $env:USERPROFILE 'macdows-lab' }

# Writes the clipboard with a message-only window as its owner (gate r1 I-3: with a NULL owner,
# EmptyClipboard leaves the clipboard without an owner and SetClipboardData then fails, per the
# OpenClipboard remarks on Microsoft Learn -- read from the documentation, not run here). Every
# step is checked; any failure throws a step name, frees what it allocated, closes the clipboard
# and destroys the window. Returns the number of formats set and the sequence number after the
# window is destroyed.
function Invoke-ClipStim {
    param([string] $Mode)
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -Namespace MacdowsLab -Name ClipNative -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)] public static extern bool OpenClipboard(IntPtr hWnd);
[DllImport("user32.dll", SetLastError = true)] public static extern bool CloseClipboard();
[DllImport("user32.dll", SetLastError = true)] public static extern bool EmptyClipboard();
[DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetClipboardData(uint format, IntPtr hMem);
[DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern uint RegisterClipboardFormatW(string name);
[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalLock(IntPtr hMem);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool GlobalUnlock(IntPtr hMem);
[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalFree(IntPtr hMem);
'@
    $native = [MacdowsLab.ClipNative]
    # GMEM_MOVEABLE; the handle belongs to the clipboard once SetClipboardData succeeds, to us before.
    function New-GlobalBytes([byte[]] $Bytes) {
        $h = $native::GlobalAlloc(2, [UIntPtr]::new([uint64]$Bytes.Length))
        if ($h -eq [IntPtr]::Zero) { throw (New-ClipStimFailure 'GlobalAlloc') }
        $p = $native::GlobalLock($h)
        if ($p -eq [IntPtr]::Zero) { [void]$native::GlobalFree($h); throw (New-ClipStimFailure 'GlobalLock') }
        [Runtime.InteropServices.Marshal]::Copy($Bytes, 0, $p, $Bytes.Length)
        [void]$native::GlobalUnlock($h)
        $h
    }
    function Set-OneFormat([uint32] $Format, [byte[]] $Bytes, [string] $Step) {
        $h = New-GlobalBytes $Bytes
        if ($native::SetClipboardData($Format, $h) -eq [IntPtr]::Zero) { [void]$native::GlobalFree($h); throw (New-ClipStimFailure $Step) }
    }
    # A message-only window (parent HWND_MESSAGE): never shown, owns the clipboard while we write.
    $owner = New-Object System.Windows.Forms.NativeWindow
    $cp = New-Object System.Windows.Forms.CreateParams
    $cp.Parent = [IntPtr](-3)
    try { $owner.CreateHandle($cp) } catch { throw (New-ClipStimFailure 'CreateWindow') }
    $set = 0
    try {
        if ($owner.Handle -eq [IntPtr]::Zero) { throw (New-ClipStimFailure 'CreateWindow') }
        $opened = $false
        for ($i = 0; $i -lt 20 -and -not $opened; $i++) {
            $opened = $native::OpenClipboard($owner.Handle)
            if (-not $opened) { Start-Sleep -Milliseconds 100 }
        }
        if (-not $opened) { throw (New-ClipStimFailure 'OpenClipboard') }
        $closed = $false
        try {
            if (-not $native::EmptyClipboard()) { throw (New-ClipStimFailure 'EmptyClipboard') }
            Set-OneFormat 13 ([Text.Encoding]::Unicode.GetBytes($script:ClipStimText + [char]0)) 'SetClipboardData-text'
            $set++
            if ($Mode -eq 'Excluded') {
                foreach ($f in Get-ClipStimExclusionFormats) {
                    $id = $native::RegisterClipboardFormatW($f.Name)
                    if ($id -eq 0) { throw (New-ClipStimFailure 'RegisterClipboardFormat') }
                    Set-OneFormat $id ([BitConverter]::GetBytes($f.Value)) 'SetClipboardData-exclusion'
                    $set++
                }
            }
            $closed = $true
            if (-not $native::CloseClipboard()) { throw (New-ClipStimFailure 'CloseClipboard') }
        } finally {
            if (-not $closed) { [void]$native::CloseClipboard() }
        }
        if ($set -ne (Get-ClipStimExpectedFormats -Mode $Mode)) { throw (New-ClipStimFailure 'FormatCount') }
    } finally {
        $owner.DestroyHandle()
    }
    # Taken after the owner window is gone, so whatever its destruction does to the clipboard is
    # already counted (whether it changes the number at all is not known here).
    [pscustomobject]@{ FormatsSet = $set; Sequence = $native::GetClipboardSequenceNumber() }
}

if ($NoRun) { return }

$Mode = ConvertTo-ClipStimMode $Mode
$dir = Get-ClipStimLabDir
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Start-Sleep -Seconds $script:StimDelaySeconds
$failedStep = ''
$result = $null
try {
    $result = Invoke-ClipStim -Mode $Mode
} catch {
    $failedStep = 'unknown'
    $inner = $_.Exception
    while ($null -ne $inner) {
        if ($inner.Data.Contains('Step')) { $failedStep = [string]$inner.Data['Step']; break }
        $inner = $inner.InnerException
    }
}
$formatsSet = 0
$sequence = $null
if ($null -ne $result) { $formatsSet = $result.FormatsSet; $sequence = $result.Sequence }
[IO.File]::WriteAllLines((Join-Path $dir 'clip-stim.done'),
    [string[]](Get-ClipStimMarkerLines -Mode $Mode -TextUnits $script:ClipStimText.Length -FormatsSet $formatsSet `
        -Sequence $sequence -FailedStep $failedStep -Utc (Get-Date)))
if ($failedStep) { exit 1 }
Start-Sleep -Seconds $script:LingerSeconds
