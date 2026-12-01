<#
.SYNOPSIS
    Lab clipboard readback (authorized e2e lab, owner's own test host; lane smoke-clip-audio).
    Writes the host clipboard's current format table (format id and registered name) and the
    CF_UNICODETEXT text's UTF-16 length and SHA-256 to %USERPROFILE%\macdows-lab\clip-read-out.txt.

.DESCRIPTION
    Called by readback-clip-audio.ps1 inside a relay connection. Reads only; never writes the
    clipboard. The text itself is never written -- only its length and digest, which the record
    compares with the digest of the fixed test text clip-stim.ps1 wrote (macdows-host-clip-5c1e).

    Gate r1 I-4: it reads NOTHING from the clipboard unless the content is still the one this
    round's clip-stim.ps1 wrote -- its marker says status=ok and carries the clipboard sequence
    number right after the write, and the current sequence number (read without opening the
    clipboard, and again once it is open) is that number. Otherwise the result file holds one line,
    `[clip-read] state=no-marker|stim-failed|changed`, with no format, length or digest: a relay
    client that redirects its own clipboard replaces the host clipboard when it connects (the
    sequence number moves), and reading the text then could pull the CLIENT's clipboard over.

    -NoRun defines the functions and returns (the offline suite uses that).
#>
[CmdletBinding()]
param([switch] $NoRun)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# One line per format, then the text line. $Formats: objects with Id (uint32) and Name ('' for a
# standard format). $Text: $null when the clipboard holds no CF_UNICODETEXT.
function Get-ClipReadLines {
    param([object[]] $Formats, [AllowNull()][object] $Text)
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("[clip-read] formats=$(@($Formats).Count)")
    foreach ($f in @($Formats)) {
        [void]$lines.Add(('[clip-read] format id=0x{0:x4} name={1}' -f [uint32]$f.Id, $(if ($f.Name) { $f.Name } else { '-' })))
    }
    if ($null -eq $Text) {
        [void]$lines.Add('[clip-read] text=none')
    } else {
        $Text = [string]$Text
        $sha = [Security.Cryptography.SHA256]::Create()
        $digest = ($sha.ComputeHash([Text.Encoding]::Unicode.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) -join ''
        [void]$lines.Add("[clip-read] text-utf16-units=$($Text.Length) sha256-utf16le=$digest")
    }
    [string[]]$lines
}

# Whether the clipboard may be read: 'match' when $MarkerLines (clip-stim.done) say status=ok and
# carry exactly one clipboard-seq equal to $CurrentSequence, else the state word.
function Get-ClipReadGate {
    param([AllowNull()][string[]] $MarkerLines, [uint32] $CurrentSequence)
    if ($null -eq $MarkerLines -or @($MarkerLines).Count -eq 0) { return 'no-marker' }
    if (@($MarkerLines)[0] -cne '[clip-stim] status=ok') { return 'stim-failed' }
    $seq = @($MarkerLines | Where-Object { $_ -cmatch '^\[clip-stim\] clipboard-seq=[0-9]{1,10}$' })
    if ($seq.Count -ne 1) { return 'stim-failed' }
    $recorded = [uint64]($seq[0] -replace '^\[clip-stim\] clipboard-seq=', '')
    if ($recorded -ne [uint64]$CurrentSequence) { return 'changed' }
    'match'
}

# The result file when the gate is not 'match': the state word alone.
function Get-ClipReadStateLines {
    param([string] $State)
    [string[]]@("[clip-read] state=$State")
}

function Read-HostClipboard {
    param([string[]] $MarkerLines)
    Add-Type -Namespace MacdowsLab -Name ClipReadNative -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)] public static extern bool OpenClipboard(IntPtr hWnd);
[DllImport("user32.dll", SetLastError = true)] public static extern bool CloseClipboard();
[DllImport("user32.dll", SetLastError = true)] public static extern uint EnumClipboardFormats(uint format);
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern int GetClipboardFormatNameW(uint format, System.Text.StringBuilder name, int max);
[DllImport("user32.dll", SetLastError = true)] public static extern IntPtr GetClipboardData(uint format);
[DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GlobalLock(IntPtr hMem);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool GlobalUnlock(IntPtr hMem);
'@
    $native = [MacdowsLab.ClipReadNative]
    # First without opening the clipboard, then again while it is open (nobody can change it then).
    $state = Get-ClipReadGate -MarkerLines $MarkerLines -CurrentSequence $native::GetClipboardSequenceNumber()
    if ($state -ne 'match') { return [pscustomobject]@{ State = $state } }
    if (-not $native::OpenClipboard([IntPtr]::Zero)) { throw 'clip-read: OpenClipboard failed' }
    try {
        $state = Get-ClipReadGate -MarkerLines $MarkerLines -CurrentSequence $native::GetClipboardSequenceNumber()
        if ($state -ne 'match') { return [pscustomobject]@{ State = $state } }
        $formats = New-Object System.Collections.ArrayList
        $id = $native::EnumClipboardFormats(0)
        while ($id -ne 0) {
            $sb = New-Object System.Text.StringBuilder 256
            [void]$native::GetClipboardFormatNameW($id, $sb, 256)
            [void]$formats.Add([pscustomobject]@{ Id = $id; Name = $sb.ToString() })
            $id = $native::EnumClipboardFormats($id)
        }
        $text = $null
        $h = $native::GetClipboardData(13)
        if ($h -ne [IntPtr]::Zero) {
            $p = $native::GlobalLock($h)
            if ($p -eq [IntPtr]::Zero) { throw 'clip-read: GlobalLock failed' }
            $text = [Runtime.InteropServices.Marshal]::PtrToStringUni($p)
            [void]$native::GlobalUnlock($h)
        }
        [pscustomobject]@{ State = 'match'; Formats = [object[]]$formats; Text = $text }
    } finally {
        [void]$native::CloseClipboard()
    }
}

if ($NoRun) { return }

$dir = Join-Path $env:USERPROFILE 'macdows-lab'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$marker = Join-Path $dir 'clip-stim.done'
$markerLines = $null
if (Test-Path -LiteralPath $marker) { $markerLines = [string[]](Get-Content -LiteralPath $marker) }
$read = Read-HostClipboard -MarkerLines $markerLines
if ($read.State -eq 'match') {
    $out = [string[]](@('[clip-read] state=match') + (Get-ClipReadLines -Formats $read.Formats -Text $read.Text))
} else {
    $out = Get-ClipReadStateLines -State $read.State
}
[IO.File]::WriteAllLines((Join-Path $dir 'clip-read-out.txt'), $out)
