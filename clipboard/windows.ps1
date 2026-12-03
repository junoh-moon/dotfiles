# Windows PowerShell under WSL; the argument is one UTF-8 JSON request in base64.
param([Parameter(Mandatory=$true)][string]$Request)
$ErrorActionPreference = 'Stop'
$outputStream = [Console]::OpenStandardOutput()
$started = $false

function Write-Header($value) {
    $line = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $value -Depth 5 -Compress) + "`n")
    $script:started = $true
    $outputStream.Write($line, 0, $line.Length)
}

function Assert-Generation($expected) {
    if ([NativeClipboard]::GetClipboardSequenceNumber() -ne $expected) { throw 'Clipboard changed' }
}

try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public class NativeClipboard {
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("ole32.dll")] private static extern int OleGetClipboard(out IDataObject data);
    [DllImport("ole32.dll")] private static extern void ReleaseStgMedium(ref STGMEDIUM medium);
    [DllImport("kernel32.dll")] private static extern UIntPtr GlobalSize(IntPtr memory);
    [DllImport("kernel32.dll")] private static extern uint GlobalFlags(IntPtr memory);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalLock(IntPtr memory);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(IntPtr memory);

    private IDataObject data;
    public NativeClipboard() { Marshal.ThrowExceptionForHR(OleGetClipboard(out data)); }

    // Ask OLE for bytes explicitly. Bitmap handles, streams and storage objects
    // have their own transfer semantics and must never be copied as pointers.
    private FORMATETC Format(int id) {
        return new FORMATETC { cfFormat = unchecked((short)id), dwAspect = DVASPECT.DVASPECT_CONTENT,
                               lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
    }
    public bool HasBytes(int id) {
        // CF_BITMAP, METAFILEPICT, PALETTE, ENHMETAFILE and their display
        // variants are handles (METAFILEPICT itself contains a nested handle).
        if (id == 2 || id == 3 || id == 9 || id == 14 || id == 0x80 ||
            id == 0x82 || id == 0x83 || id == 0x8e || (id >= 0x300 && id <= 0x3ff))
            return false;
        FORMATETC format = Format(id);
        return data.QueryGetData(ref format) == 0;
    }
    public byte[] Read(int id) {
        FORMATETC format = Format(id);
        STGMEDIUM medium;
        data.GetData(ref format, out medium);
        try {
            if (medium.tymed != TYMED.TYMED_HGLOBAL || medium.unionmember == IntPtr.Zero)
                throw new InvalidOperationException("Format has no byte representation");
            int size = checked((int)GlobalSize(medium.unionmember).ToUInt64());
            if (size == 0 && GlobalFlags(medium.unionmember) == 0x8000)
                throw new InvalidOperationException("Invalid clipboard memory handle");
            byte[] bytes = new byte[size];
            if (size == 0) return bytes;
            IntPtr address = GlobalLock(medium.unionmember);
            if (address == IntPtr.Zero) throw new InvalidOperationException("Cannot lock clipboard data");
            try { Marshal.Copy(address, bytes, 0, size); } finally { GlobalUnlock(medium.unionmember); }
            return bytes;
        } finally { ReleaseStgMedium(ref medium); }
    }
}
'@
    $r = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Request)) | ConvertFrom-Json
    $generation = [NativeClipboard]::GetClipboardSequenceNumber()
    if ($r.op -ne 'list') { Assert-Generation $r.generation }
    $data = [Windows.Forms.Clipboard]::GetDataObject()
    $formats = @()
    if ($null -ne $data) { $formats = @($data.GetFormats($false)) }
    $paths = @()
    if ($formats -ccontains 'FileDrop') { $paths = @([Windows.Forms.Clipboard]::GetFileDropList()) }
    $textType = $formats | Where-Object { $_ -in 'UnicodeText','Text','OEMText' } | Select-Object -First 1

    if ($r.op -eq 'list') {
        $items = @()
        if ($formats.Count) {
            $native = [NativeClipboard]::new()
            $opaque = @($formats | Where-Object { !$native.HasBytes([Windows.Forms.DataFormats]::GetFormat($_).Id) })
            $first = @{ types = $formats }
            if ($opaque.Count) { $first.unreadableTypes = $opaque }
            if ($textType) { $first.textType = $textType }
            $imageFormats = @{ PNG='png'; JFIF='jpg'; JPEG='jpg'; GIF='gif'; WebP='webp';
                TIFF='tiff'; TaggedImageFileFormat='tiff'; 'image/jpeg'='jpg' }
            $otherFormats = @{ WaveAudio='wav'; 'Rich Text Format'='rtf' }
            foreach ($format in $formats) {
                if ($opaque -ccontains $format) { continue }
                $mime = ($format -split ';', 2)[0].Trim()
                $extension = $imageFormats[$mime]
                if (!$extension) { $extension = $otherFormats[$format] }
                if (!$extension -and $mime -match '^(audio|video|image|application|text)/([\w.+-]+)$' -and $mime -ne 'text/plain') {
                    $subtype = $Matches[2]
                    $key = 'HKEY_CLASSES_ROOT\MIME\Database\Content Type\' + $mime
                    $extension = [Microsoft.Win32.Registry]::GetValue($key, 'Extension', $null)
                    if (!$extension) { $extension = if ($subtype -match '^[a-z0-9]{1,10}$') { $subtype } else { 'bin' } }
                }
                if ($extension -and !$first.preferredType) {
                    $first.preferredType = $format
                    $first.extension = $extension.TrimStart('.')
                }
                if (!$first.imageType -and ($imageFormats.ContainsKey($mime) -or $mime -match '^image/[\w.+-]+$')) {
                    $first.imageType = $format
                    $first.imageExtension = $extension.TrimStart('.')
                }
                if ($first.preferredType -and $first.imageType) { break }
            }
            # Windows has one set of formats for the entire selection. FileDrop
            # supplies the individual entries, in their original order.
            $items = @(for ($i = 0; $i -lt [Math]::Max(1, $paths.Count); $i++) {
                $entry = if ($i -eq 0) { $first } else { @{ types = @() } }
                if ($i -lt $paths.Count) {
                    $entry.fileReference = $true
                    if ([IO.File]::Exists($paths[$i])) { $entry.fileName = [IO.Path]::GetFileName($paths[$i]) }
                }
                $entry
            })
        }
        Assert-Generation $generation
        Write-Header @{ ok = $true; generation = $generation; items = $items }
        exit 0
    }

    $index = [int]$r.item
    if ($index -lt 0 -or !$formats.Count -or $index -ge [Math]::Max(1, $paths.Count)) { throw 'Invalid clipboard item' }
    if ($r.op -ne 'file' -and $index -ne 0) { throw 'Format belongs to the Windows clipboard selection' }
    $stream = $null
    try {
        switch ($r.op) {
            'file' {
                if ($index -ge $paths.Count -or ![IO.File]::Exists($paths[$index])) { throw 'No regular clipboard file' }
                $stream = [IO.File]::OpenRead($paths[$index])
            }
            'read' {
                if ($formats -cnotcontains $r.type) { throw 'Unknown clipboard format' }
                $native = [NativeClipboard]::new()
                $id = [Windows.Forms.DataFormats]::GetFormat($r.type).Id
                if (!$native.HasBytes($id)) { throw 'Format has no byte representation' }
                $stream = [IO.MemoryStream]::new($native.Read($id), $false)
            }
            'text' {
                if (!$textType) { throw 'No clipboard text' }
                $text = [Windows.Forms.Clipboard]::GetText()
                $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($text), $false)
            }
            default { throw 'Unknown clipboard operation' }
        }
        Assert-Generation $generation
        Write-Header @{ ok = $true; size = $stream.Length }
        $stream.CopyTo($outputStream)
    } finally { if ($null -ne $stream) { $stream.Dispose() } }
} catch {
    if ($started) { exit 1 }
    Write-Header @{ ok = $false; error = $_.Exception.Message }
}
