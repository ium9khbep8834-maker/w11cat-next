# w11cat shared security helpers (Windows PowerShell 5.1 compatible)
# Used by install/uninstall/inject/watch scripts and the test suite.

function Get-FileSha256Hex {
    param([Parameter(Mandatory=$true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        try {
            $hash = $sha.ComputeHash($fs)
        } finally {
            $fs.Dispose()
        }
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Read-Sha256Sums {
    param([Parameter(Mandatory=$true)][string]$Path)
    $out = @{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $out }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -gt 65536) { throw "SHA256SUMS file too large: $Path" }
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $t = $line.Trim()
        if ($t.Length -eq 0 -or $t.StartsWith('#')) { continue }
        if ($t -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
            $h = $Matches[1].ToLowerInvariant()
            $name = $Matches[2].Trim()
            $out[$name.ToLowerInvariant()] = $h
        }
    }
    return $out
}

function Get-ExpectedHashFromSums {
    param(
        [Parameter(Mandatory=$true)][string]$SumsPath,
        [Parameter(Mandatory=$true)][string]$FileName
    )
    $sums = Read-Sha256Sums -Path $SumsPath
    $key = $FileName.ToLowerInvariant().Replace('\', '/')
    if ($sums.ContainsKey($key)) { return $sums[$key] }
    $base = [System.IO.Path]::GetFileName($FileName).ToLowerInvariant()
    if ($sums.ContainsKey($base)) { return $sums[$base] }
    return $null
}

function Test-FileSha256 {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$ExpectedSha256
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ($ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') { return $false }
    try {
        $actual = Get-FileSha256Hex -Path $Path
    } catch {
        return $false
    }
    return ($actual -eq $ExpectedSha256.ToLowerInvariant())
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$ExpectedSha256,
        [string]$Label = ''
    )
    $name = if ($Label) { $Label } else { [System.IO.Path]::GetFileName($Path) }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Integrity check failed: file not found: $Path"
    }
    if ($ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Integrity check failed: invalid expected SHA-256 for $name"
    }
    $actual = Get-FileSha256Hex -Path $Path
    if ($actual -ne $ExpectedSha256.ToLowerInvariant()) {
        throw "Integrity check failed for ${name}: expected $($ExpectedSha256.ToLowerInvariant()) got $actual"
    }
    return $actual
}

function Resolve-SafeLocalPath {
    param(
        [string]$Path,
        [switch]$MustExist,
        [int]$MaxLength = 1024
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ($Path.Length -gt $MaxLength) { return $null }
    if ($Path -match '[\x00-\x1F]') { return $null }
    if (-not [System.IO.Path]::IsPathRooted($Path)) { return $null }
    foreach ($rawSeg in ($Path -replace '/', '\').Split('\')) {
        if ($rawSeg -eq '.' -or $rawSeg -eq '..') { return $null }
    }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
    } catch {
        return $null
    }
    if ($full -notmatch '^[A-Za-z]:\\') { return $null }
    $rest = $full.Substring(3)
    foreach ($seg in $rest.Split('\')) {
        if ($seg.Length -eq 0) { continue }
        if ($seg.Contains(':')) { return $null }
        $base = $seg.TrimEnd('.', ' ')
        if ($base -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') { return $null }
    }
    if ($MustExist -and -not (Test-Path -LiteralPath $full)) { return $null }
    return $full
}

function Test-ArchiveEntryNameSafe {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $false }
    if ($Name.Length -gt 1024) { return $false }
    if ($Name -match '[\x00-\x1F]') { return $false }
    if ($Name.Contains('\')) { return $false }
    if ($Name.Contains(':')) { return $false }
    if ($Name.StartsWith('/')) { return $false }
    if ($Name -match '^[A-Za-z]:') { return $false }
    foreach ($seg in $Name.Split('/')) {
        if ($seg -eq '..' -or $seg -eq '.') { return $false }
    }
    return $true
}

function Assert-SafeZipArchive {
    param(
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$DestDir,
        [int]$MaxEntries = 500,
        [long]$MaxTotalBytes = 67108864,
        [long]$MaxEntryBytes = 16777216
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipFull = [System.IO.Path]::GetFullPath($ZipPath)
    if (-not (Test-Path -LiteralPath $zipFull -PathType Leaf)) { throw "ZIP not found: $zipFull" }
    $destRoot = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\') + '\'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zipFull)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    try {
        $count = 0
        $total = [long]0
        foreach ($e in $archive.Entries) {
            $count++
            if ($count -gt $MaxEntries) { throw "ZIP entry count exceeds limit ($MaxEntries)" }
            $name = $e.FullName
            if (-not (Test-ArchiveEntryNameSafe -Name $name)) { throw "Unsafe ZIP entry name: $name" }
            if (-not $seen.Add($name)) { throw "Duplicate ZIP entry: $name" }
            $mode = (($e.ExternalAttributes -shr 16) -band 0xF000)
            if ($mode -eq 0xA000) { throw "ZIP contains a symbolic link: $name" }
            if ($e.Length -lt 0 -or $e.Length -gt $MaxEntryBytes) { throw "ZIP entry too large: $name ($($e.Length) bytes)" }
            $total += $e.Length
            if ($total -gt $MaxTotalBytes) { throw "ZIP uncompressed size exceeds limit ($MaxTotalBytes bytes)" }
            $target = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($destRoot, $name))
            if (-not $target.StartsWith($destRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "ZIP path traversal detected: $name"
            }
            if ($target -eq $destRoot.TrimEnd('\')) {
                throw "Invalid ZIP entry target: $name"
            }
        }
        return [pscustomobject]@{ EntryCount = $count; TotalBytes = $total }
    } finally {
        $archive.Dispose()
    }
}

function Expand-SafeZipArchive {
    param(
        [Parameter(Mandatory=$true)][string]$ZipPath,
        [Parameter(Mandatory=$true)][string]$DestDir
    )
    $info = Assert-SafeZipArchive -ZipPath $ZipPath -DestDir $DestDir
    if (-not (Test-Path -LiteralPath $DestDir)) {
        New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory([System.IO.Path]::GetFullPath($ZipPath), [System.IO.Path]::GetFullPath($DestDir))
    return $info
}

function Get-InstallDirectoryAclProblems {
    param([Parameter(Mandatory=$true)][string]$Path)
    $problems = @()
    if (-not (Test-Path -LiteralPath $Path)) { return $problems }
    $allowed = @(
        ([System.Security.Principal.WindowsIdentity]::GetCurrent()).User.Value,
        'S-1-5-18',
        'S-1-5-32-544'
    )
    $writeMask = [int64](
        [int64][System.Security.AccessControl.FileSystemRights]::WriteData -bor
        [int64][System.Security.AccessControl.FileSystemRights]::AppendData -bor
        [int64][System.Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [int64][System.Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [int64][System.Security.AccessControl.FileSystemRights]::Delete -bor
        [int64][System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [int64][System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [int64][System.Security.AccessControl.FileSystemRights]::TakeOwnership
    )
    $acl = Get-Acl -LiteralPath $Path
    foreach ($r in $acl.Access) {
        if ($r.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $bits = [int64]$r.FileSystemRights
        if (($bits -band $writeMask) -eq 0) { continue }
        $sid = $null
        try {
            $sid = $r.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {
            $sid = [string]$r.IdentityReference.Value
        }
        if ($allowed -notcontains $sid) {
            $problems += ("{0} : {1} : {2}" -f $r.IdentityReference.Value, $r.FileSystemRights, $r.InheritanceFlags)
        }
    }
    return $problems
}

function Protect-InstallDirectory {
    param([Parameter(Mandatory=$true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Force -Path $Path | Out-Null
    }
    $pre = @(Get-InstallDirectoryAclProblems -Path $Path)
    if ($pre.Count -eq 0) {
        return [pscustomobject]@{ Changed = $false; Problems = @() }
    }
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void]$acl.RemoveAccessRuleSpecific($rule)
    }
    $me = ([System.Security.Principal.WindowsIdentity]::GetCurrent()).User
    $sids = @(
        $me,
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')),
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544'))
    )
    foreach ($sid in $sids) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $sid,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit',
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    try { $acl.SetOwner($me) } catch {}
    Set-Acl -LiteralPath $Path -AclObject $acl
    $post = @(Get-InstallDirectoryAclProblems -Path $Path)
    if ($post.Count -gt 0) {
        throw ("Install directory ACL is not safe after hardening: " + ($post -join '; '))
    }
    return [pscustomobject]@{ Changed = $true; Problems = $pre }
}

function Test-W11CatTaskOwned {
    param($Task)
    if ($null -eq $Task) { return $false }
    $actions = @($Task.Actions)
    if ($actions.Count -eq 0) { return $false }
    $desc = ''
    if ($Task.PSObject.Properties.Name -contains 'Description') { $desc = [string]$Task.Description }
    foreach ($a in $actions) {
        if ($null -eq $a) { return $false }
        $exe = [System.IO.Path]::GetFileName([string]$a.Execute).ToLowerInvariant()
        $argsText = [string]$a.Arguments
        if ($exe -eq 'w11cat-watch.exe') {
            if ($argsText -notmatch '(?i)w11cat\.dll') { return $false }
            if ($desc -notmatch '(?i)w11cat') { return $false }
            if (([string]$a.Execute) -notmatch '(?i)\\w11cat\\' -and $desc -notmatch '(?i)\[w11cat-managed\]') { return $false }
        } elseif ($exe -eq 'powershell.exe' -or $exe -eq 'pwsh.exe') {
            if ($argsText -notmatch '(?i)watch\.ps1' -or $argsText -notmatch '(?i)w11cat') { return $false }
            if ($desc -notmatch '(?i)w11cat' -and $argsText -notmatch '(?i)\\w11cat\\') { return $false }
        } else {
            return $false
        }
    }
    return $true
}

function Read-InstallMarker {
    param([Parameter(Mandatory=$true)][string]$InstallDir)
    $markerPath = Join-Path $InstallDir 'install.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $null }
    try {
        $info = Get-Item -LiteralPath $markerPath
        if ($info.Length -gt 65536) { return $null }
        return ([System.IO.File]::ReadAllText($markerPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Test-InstallDirOwned {
    param([Parameter(Mandatory=$true)][string]$InstallDir)
    $info = Get-InstallMarkerInfo -InstallDir $InstallDir
    return ($info.State -eq 'valid')
}

# Detailed marker state: distinguishes "install.json does not exist" from
# "exists but corrupt/unreadable/foreign". Only 'absent' proves that no
# installation marker is present; 'invalid'/'mismatch' are unknown states.
function Get-InstallMarkerInfo {
    param([Parameter(Mandatory=$true)][string]$InstallDir)
    $markerPath = Join-Path $InstallDir 'install.json'
    if (-not (Test-Path -LiteralPath $markerPath)) {
        return [pscustomobject]@{ State = 'absent'; Marker = $null; Error = '' }
    }
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        return [pscustomobject]@{ State = 'invalid'; Marker = $null; Error = 'install.json is not a regular file' }
    }
    try {
        $info = Get-Item -LiteralPath $markerPath -ErrorAction Stop
        if ($info.Length -gt 65536) {
            return [pscustomobject]@{ State = 'invalid'; Marker = $null; Error = 'install.json is too large' }
        }
        $text = [System.IO.File]::ReadAllText($markerPath, [System.Text.Encoding]::UTF8)
        $m = $text | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $m) {
            return [pscustomobject]@{ State = 'invalid'; Marker = $null; Error = 'install.json is empty' }
        }
        if ([string]$m.product -ne 'w11cat') {
            return [pscustomobject]@{ State = 'mismatch'; Marker = $null; Error = 'install.json product mismatch' }
        }
        if (-not $m.installDir) {
            return [pscustomobject]@{ State = 'mismatch'; Marker = $null; Error = 'install.json installDir missing' }
        }
        $a = [System.IO.Path]::GetFullPath([string]$m.installDir).TrimEnd('\')
        $b = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
        if ($a -ine $b) {
            return [pscustomobject]@{ State = 'mismatch'; Marker = $null; Error = 'install.json installDir mismatch' }
        }
        return [pscustomobject]@{ State = 'valid'; Marker = $m; Error = '' }
    } catch {
        return [pscustomobject]@{ State = 'invalid'; Marker = $null; Error = $_.Exception.Message }
    }
}

# Classifies the installed state of a directory:
#   none          install.json truly absent and no w11cat binaries present
#   installed     valid install.json marker (binaries may or may not be present)
#   unknown       marker exists but is corrupt / unreadable / wrong identity,
#                 or binaries exist without a marker (never treated as 'none')
function Get-W11CatInstalledStateKind {
    param([Parameter(Mandatory=$true)][string]$InstallDir)
    $mi = Get-InstallMarkerInfo -InstallDir $InstallDir
    if ($mi.State -eq 'absent') {
        if (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat.dll') -PathType Leaf) { return 'unknown' }
        if (Test-Path -LiteralPath (Join-Path $InstallDir 'w11cat-watch.exe') -PathType Leaf) { return 'unknown' }
        return 'none'
    }
    if ($mi.State -eq 'valid') { return 'installed' }
    return 'unknown'
}

function Get-AuthenticodeInfo {
    param([Parameter(Mandatory=$true)][string]$Path)
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        $cert = $sig.SignerCertificate
        return [pscustomobject]@{
            Status = [string]$sig.Status
            StatusMessage = [string]$sig.StatusMessage
            SignatureType = [string]$sig.SignatureType
            IsSigned = (([string]$sig.Status -ne 'NotSigned') -and ([string]$sig.SignatureType -ne 'None'))
            SignerSubject = $(if ($cert) { [string]$cert.Subject } else { '' })
            SignerThumbprint = $(if ($cert) { ([string]$cert.Thumbprint).ToUpperInvariant() } else { '' })
        }
    } catch {
        return [pscustomobject]@{
            Status = 'Error'
            StatusMessage = $_.Exception.Message
            SignatureType = 'Unknown'
            IsSigned = $false
            SignerSubject = ''
            SignerThumbprint = ''
        }
    }
}

function Test-SignaturePolicy {
    param(
        $Signature,
        [bool]$Required = $false,
        [string]$ExpectedSubject = '',
        [string]$ExpectedThumbprint = ''
    )
    if (-not $Required) {
        return [pscustomobject]@{ Ok = $true; Reason = 'signature not required for this release (unsigned mode; integrity via SHA-256)' }
    }
    if ($null -eq $Signature -or -not $Signature.IsSigned) {
        return [pscustomobject]@{ Ok = $false; Reason = 'release signature is required but file is not signed' }
    }
    if ([string]$Signature.Status -ne 'Valid') {
        return [pscustomobject]@{ Ok = $false; Reason = ("release signature status is not Valid: " + [string]$Signature.Status) }
    }
    if ($ExpectedSubject) {
        if ([string]$Signature.SignerSubject -notlike ("*" + $ExpectedSubject + "*")) {
            return [pscustomobject]@{ Ok = $false; Reason = 'release signer subject does not match expected publisher' }
        }
    }
    if ($ExpectedThumbprint) {
        if ([string]$Signature.SignerThumbprint -ne $ExpectedThumbprint.ToUpperInvariant()) {
            return [pscustomobject]@{ Ok = $false; Reason = 'release signer thumbprint does not match expected publisher' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'signature Valid and publisher matches' }
}

function New-SecureTempDir {
    param([string]$Prefix = 'w11cat')
    $base = [System.IO.Path]::GetTempPath()
    $name = $Prefix + '-' + [Guid]::NewGuid().ToString('N')
    $dir = Join-Path $base $name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

function Write-InstallLog {
    param(
        [Parameter(Mandatory=$true)][string]$Dir,
        [Parameter(Mandatory=$true)][string]$Message
    )
    try {
        if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
        $path = Join-Path $Dir 'install.log'
        $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $Message + [Environment]::NewLine
        [System.IO.File]::AppendAllText($path, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

function Resolve-DllExpectedHash {
    param(
        [Parameter(Mandatory=$true)][string]$DllPath,
        [string]$RepoRoot = ''
    )
    $candidates = @()
    $dllDir = Split-Path -Parent $DllPath
    if ($dllDir) { $candidates += (Join-Path $dllDir 'SHA256SUMS.txt') }
    if ($RepoRoot) {
        $candidates += (Join-Path $RepoRoot 'dist\SHA256SUMS.txt')
        $candidates += (Join-Path $RepoRoot 'SHA256SUMS.txt')
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            $h = Get-ExpectedHashFromSums -SumsPath $c -FileName ([System.IO.Path]::GetFileName($DllPath))
            if ($h) { return $h }
        }
    }
    return $null
}

function Initialize-W11InjectorType {
    if ('W11CatInjector' -as [type]) { return }
    $src = @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

public static class W11CatInjector {
    const uint PROCESS_CREATE_THREAD = 0x0002;
    const uint PROCESS_VM_OPERATION = 0x0008;
    const uint PROCESS_VM_WRITE = 0x0020;
    const uint INJECT_ACCESS = PROCESS_CREATE_THREAD | PROCESS_VM_OPERATION | PROCESS_VM_WRITE;
    const uint MEM_COMMIT = 0x1000;
    const uint MEM_RESERVE = 0x2000;
    const uint MEM_RELEASE = 0x8000;
    const uint PAGE_READWRITE = 0x04;
    const uint WAIT_OBJECT_0 = 0;
    const uint WAIT_TIMEOUT = 258;
    const uint WAIT_FAILED = 0xFFFFFFFF;
    const uint TH32CS_SNAPMODULE = 0x00000008;
    const uint TH32CS_SNAPMODULE32 = 0x00000010;
    const int ERROR_BAD_LENGTH = 24;
    const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    const uint STILL_ACTIVE = 259;

    [StructLayout(LayoutKind.Sequential)]
    struct FILETIME {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct MODULEENTRY32W {
        public uint dwSize;
        public uint th32ModuleID;
        public uint th32ProcessID;
        public uint GlblcntUsage;
        public uint ProccntUsage;
        public IntPtr modBaseAddr;
        public uint modBaseSize;
        public IntPtr hModule;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szModule;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExePath;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAllocEx(IntPtr hp, IntPtr addr, UIntPtr size, uint type, uint protect);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteProcessMemory(IntPtr hp, IntPtr addr, byte[] buf, UIntPtr size, out UIntPtr written);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateRemoteThread(IntPtr hp, IntPtr attr, UIntPtr stack, IntPtr start, IntPtr param, uint flags, out uint tid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeThread(IntPtr h, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFreeEx(IntPtr hp, IntPtr addr, UIntPtr size, uint freeType);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr GetModuleHandleW(string name);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr GetProcAddress(IntPtr mod, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Module32FirstW(IntPtr snap, ref MODULEENTRY32W me);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Module32NextW(IntPtr snap, ref MODULEENTRY32W me);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr h, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessTimes(IntPtr h, out FILETIME creation, out FILETIME exit, out FILETIME kernel, out FILETIME user);

    class Pending {
        public IntPtr hp;
        public IntPtr th;
        public IntPtr mem;
        public uint pid;
        public ulong startKey;
    }
    static readonly List<Pending> pending = new List<Pending>();

    static ulong ProcStartKey(uint pid) {
        if (pid == 0) return 0;
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return 0;
        try {
            FILETIME c, e, k, u;
            if (!GetProcessTimes(h, out c, out e, out k, out u)) return 0;
            return ((ulong)c.dwHighDateTime << 32) | c.dwLowDateTime;
        } finally { CloseHandle(h); }
    }

    // Returns false only when the original target process is provably gone
    // (exited or pid reused by another process). Query failures are treated as
    // "still alive" so remote memory is never freed without proof.
    static bool IsSameProcessAlive(uint pid, ulong startKey) {
        if (pid == 0) return false;
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) {
            int err = Marshal.GetLastWin32Error();
            if (err == 87) return false;
            return true;
        }
        try {
            uint code;
            if (GetExitCodeProcess(h, out code) && code != STILL_ACTIVE) return false;
            FILETIME c, e, k, u;
            if (startKey != 0 && GetProcessTimes(h, out c, out e, out k, out u)) {
                ulong key = ((ulong)c.dwHighDateTime << 32) | c.dwLowDateTime;
                if (key != startKey) return false;
            }
            return true;
        } finally { CloseHandle(h); }
    }

    // Parity with C++ watcher CleanupDeferred:
    //  - process gone: drop record + handles (remote memory died with process)
    //  - WAIT_OBJECT_0: thread provably finished -> free remote memory, close handles
    //  - WAIT_TIMEOUT / WAIT_FAILED / unexpected while process alive: retain record for retry
    public static string CleanupPending() {
        int cleaned = 0;
        int retained = 0;
        for (int i = 0; i < pending.Count; ) {
            Pending p = pending[i];
            uint w = WaitForSingleObject(p.th, 0);
            if (!IsSameProcessAlive(p.pid, p.startKey)) {
                CloseHandle(p.th);
                CloseHandle(p.hp);
                pending.RemoveAt(i);
                cleaned++;
            } else if (w == WAIT_OBJECT_0) {
                uint code;
                GetExitCodeThread(p.th, out code);
                VirtualFreeEx(p.hp, p.mem, UIntPtr.Zero, MEM_RELEASE);
                CloseHandle(p.th);
                CloseHandle(p.hp);
                pending.RemoveAt(i);
                cleaned++;
            } else {
                retained++;
                i++;
            }
        }
        return "pending=" + pending.Count + " cleaned=" + cleaned + " retained=" + retained;
    }

    public static int PendingCount() { return pending.Count; }

    static bool HasModulePath(uint pid, string fullPath) {
        IntPtr snap = IntPtr.Zero;
        for (int attempt = 0; attempt < 5; attempt++) {
            snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
            if (snap != IntPtr.Zero && snap.ToInt64() != -1) break;
            if (Marshal.GetLastWin32Error() != ERROR_BAD_LENGTH) return false;
            System.Threading.Thread.Sleep(10);
        }
        if (snap == IntPtr.Zero || snap.ToInt64() == -1) return false;
        bool found = false;
        try {
            MODULEENTRY32W me = new MODULEENTRY32W();
            me.dwSize = (uint)Marshal.SizeOf(typeof(MODULEENTRY32W));
            if (Module32FirstW(snap, ref me)) {
                do {
                    try {
                        string p = Path.GetFullPath(me.szExePath);
                        if (string.Equals(p, fullPath, StringComparison.OrdinalIgnoreCase)) { found = true; break; }
                    } catch {}
                } while (Module32NextW(snap, ref me));
            }
        } finally { CloseHandle(snap); }
        return found;
    }

    // Returns "OK 0x<code>" on success, or "ERR:<class> <detail>".
    public static string InjectVerified(uint pid, string dllPath, string expectedSha256) {
        string fullPath;
        try { fullPath = Path.GetFullPath(dllPath); }
        catch (Exception ex) { return "ERR:BadPath " + ex.Message; }
        if (!Path.IsPathRooted(fullPath)) return "ERR:BadPath path must be absolute";
        if (expectedSha256 == null || expectedSha256.Length != 64) return "ERR:BadExpectedHash invalid expected hash";

        FileStream fs = null;
        try {
            FileAttributes attr = File.GetAttributes(fullPath);
            if ((attr & FileAttributes.ReparsePoint) != 0) return "ERR:Integrity DLL is a reparse point/symlink";
            // FileShare.Read denies writers/deleters until we finish loading (reduces TOCTOU window).
            fs = new FileStream(fullPath, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (fs.Length <= 0 || fs.Length > 32L * 1024L * 1024L) return "ERR:Integrity abnormal DLL size";
            byte[] actual;
            using (SHA256 sha = SHA256.Create()) { actual = sha.ComputeHash(fs); }
            string actualHex = BitConverter.ToString(actual).Replace("-", "").ToLowerInvariant();
            if (!string.Equals(actualHex, expectedSha256.ToLowerInvariant(), StringComparison.Ordinal)) {
                return "ERR:Integrity SHA-256 mismatch expected=" + expectedSha256.ToLowerInvariant() + " actual=" + actualHex;
            }

            IntPtr hp = OpenProcess(INJECT_ACCESS, false, pid);
            if (hp == IntPtr.Zero) {
                int err = Marshal.GetLastWin32Error();
                if (err == 5) return "ERR:AccessDenied OpenProcess err=5";
                if (err == 87) return "ERR:ProcessExited OpenProcess err=87";
                return "ERR:OpenProcess err=" + err;
            }
            IntPtr mem = IntPtr.Zero;
            IntPtr th = IntPtr.Zero;
            try {
                IntPtr k32 = GetModuleHandleW("kernel32.dll");
                IntPtr loadLib = GetProcAddress(k32, "LoadLibraryW");
                if (loadLib == IntPtr.Zero) return "ERR:GetProcAddress LoadLibraryW failed";
                byte[] bytes = Encoding.Unicode.GetBytes(fullPath + "\0");
                mem = VirtualAllocEx(hp, IntPtr.Zero, (UIntPtr)bytes.Length, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
                if (mem == IntPtr.Zero) return "ERR:VirtualAllocEx err=" + Marshal.GetLastWin32Error();
                UIntPtr written;
                if (!WriteProcessMemory(hp, mem, bytes, (UIntPtr)bytes.Length, out written) || written.ToUInt64() != (ulong)bytes.Length) {
                    return "ERR:WriteProcessMemory err=" + Marshal.GetLastWin32Error() + " written=" + written.ToUInt64();
                }
                uint tid;
                th = CreateRemoteThread(hp, IntPtr.Zero, UIntPtr.Zero, loadLib, mem, 0, out tid);
                if (th == IntPtr.Zero) return "ERR:CreateRemoteThread err=" + Marshal.GetLastWin32Error();
                ulong startKey = ProcStartKey(pid);

                uint wr = WaitForSingleObject(th, 15000);
                uint waitErr = (wr == WAIT_FAILED) ? (uint)Marshal.GetLastWin32Error() : 0;
                if (wr == WAIT_OBJECT_0) {
                    uint code;
                    bool got = GetExitCodeThread(th, out code);
                    bool loaded = got && code != 0 && HasModulePath(pid, fullPath);
                    bool freed = VirtualFreeEx(hp, mem, UIntPtr.Zero, MEM_RELEASE);
                    mem = IntPtr.Zero;
                    CloseHandle(th); th = IntPtr.Zero;
                    CloseHandle(hp); hp = IntPtr.Zero;
                    if (!got) return "ERR:GetExitCodeThread failed";
                    if (code == 0) return "ERR:LoadLibrary LoadLibraryW returned 0";
                    if (!loaded) return "ERR:ModuleNotLoaded LoadLibraryW=0x" + code.ToString("X") + " but module not found in target";
                    return "OK 0x" + code.ToString("X") + (freed ? "" : " (warn: VirtualFreeEx failed)");
                }
                // WAIT_TIMEOUT / WAIT_FAILED / unexpected: cannot prove the remote thread
                // ended. Never free remote memory and never drop the cleanup record:
                // move ownership to the deferred cleanup list (with process-start key).
                Pending p = new Pending();
                p.hp = hp; p.th = th; p.mem = mem; p.pid = pid; p.startKey = startKey;
                pending.Add(p);
                hp = IntPtr.Zero; th = IntPtr.Zero; mem = IntPtr.Zero; // ownership moved to deferred cleanup
                if (wr == WAIT_TIMEOUT) {
                    return "ERR:WaitTimeout thread still running; remote memory retained for deferred cleanup";
                }
                return "ERR:WaitFailed wait=" + wr + " err=" + waitErr + "; remote memory retained for deferred cleanup";
            } finally {
                if (th != IntPtr.Zero) CloseHandle(th);
                if (mem != IntPtr.Zero && hp != IntPtr.Zero) VirtualFreeEx(hp, mem, UIntPtr.Zero, MEM_RELEASE);
                if (hp != IntPtr.Zero) CloseHandle(hp);
            }
        } catch (Exception ex) {
            return "ERR:Exception " + ex.GetType().Name + ": " + ex.Message;
        } finally {
            if (fs != null) fs.Dispose();
        }
    }
}
'@
    Add-Type -TypeDefinition $src -Language CSharp
}

# ============================================================ install transaction + process identity (v2, ASCII only)

function Write-W11CatTextAtomic {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    $tmp = $Path + '.tmp.' + [Guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-W11CatTxState {
    param([Parameter(Mandatory)][string]$TxDir, [Parameter(Mandatory)]$State)
    $State.updatedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-W11CatTextAtomic -Path (Join-Path $TxDir 'state.json') -Text ($State | ConvertTo-Json -Depth 8)
}

function Read-W11CatTxState {
    param([Parameter(Mandatory)][string]$TxDir)
    try {
        $p = Join-Path $TxDir 'state.json'
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $null }
        $s = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($null -eq $s -or -not $s.phase) { return $null }
        # Do NOT synthesize a missing 'files' property: callers must detect and
        # reject a manifest that is absent instead of treating it as an empty list.
        return $s
    } catch { return $null }
}

function Remove-W11CatEmptyTxnRoot {
    param([Parameter(Mandatory)][string]$InstallDir)
    $root = Join-Path $InstallDir '.txn'
    if (Test-Path -LiteralPath $root -PathType Container) {
        try { if (@(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $root -Force -ErrorAction Stop } } catch {}
    }
}

function Set-W11CatTxPhase {
    param([Parameter(Mandatory)][string]$TxDir, [Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Phase, [string]$ErrorText = '')
    $State.phase = $Phase
    if ($ErrorText) { $State.error = $ErrorText }
    Write-W11CatTxState -TxDir $TxDir -State $State
}

function New-W11CatTransaction {
    param([Parameter(Mandatory)][string]$InstallDir, [string]$Version = '', [string]$SourceCommit = '')
    $txnRoot = Join-Path $InstallDir '.txn'
    New-Item -ItemType Directory -Force -Path $txnRoot | Out-Null
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $tx = Join-Path $txnRoot $stamp
    New-Item -ItemType Directory -Force -Path (Join-Path $tx 'new'), (Join-Path $tx 'old') | Out-Null
    $state = [pscustomobject]@{
        schema = 1
        stamp = $stamp
        version = $Version
        sourceCommit = $SourceCommit
        phase = 'Preparing'
        result = ''
        error = ''
        startedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        updatedUtc = ''
        files = @()
    }
    Write-W11CatTxState -TxDir $tx -State $state
    return [pscustomobject]@{ Dir = $tx; State = $state }
}

# Enumerates a transaction backup directory. Ok=$false means enumeration itself failed;
# callers MUST NOT treat that as an empty directory (no rollback/cleanup/deletion).
# BackupEnumerator is injectable for deterministic tests (default: strict Get-ChildItem).
function Get-W11CatBackupDirEntries {
    param([Parameter(Mandatory=$true)][string]$Path, [scriptblock]$BackupEnumerator = $null)
    $enum = $BackupEnumerator
    if (-not $enum) {
        $enum = { param($p) @(Get-ChildItem -LiteralPath $p -Force -Recurse -ErrorAction Stop) }
    }
    try {
        $raw = @(& $enum $Path)
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $raw) { if ($null -ne $item) { [void]$list.Add($item) } }
        return [pscustomobject]@{ Ok = $true; Entries = @($list); Error = '' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Entries = @(); Error = $_.Exception.Message }
    }
}

# Validates the transaction manifest (state.files) and its consistency with the
# backup directory (old\). Returns Ok=$false with explicit reasons when the manifest
# is missing, malformed, duplicated, has invalid names/hashes, when old\ holds
# unregistered entries, or when old\ cannot be enumerated completely. Callers must
# keep the whole transaction directory on failure.
function Get-W11CatTxManifestProblems {
    param([Parameter(Mandatory=$true)]$State, [Parameter(Mandatory)][string]$TxDir, [scriptblock]$BackupEnumerator = $null)
    $problems = New-Object System.Collections.ArrayList
    $names = @($State.PSObject.Properties.Name)
    $hasFiles = ($names -contains 'files')
    if (-not $hasFiles) {
        [void]$problems.Add('manifest missing files property')
        return [pscustomobject]@{ Ok = $false; Problems = @($problems); Records = @(); HasFilesProperty = $false }
    }
    $raw = $State.files
    if ($null -eq $raw) {
        [void]$problems.Add('manifest files is null')
        return [pscustomobject]@{ Ok = $false; Problems = @($problems); Records = @(); HasFilesProperty = $true }
    }
    if ($raw -isnot [System.Array]) {
        [void]$problems.Add('manifest files is not an array')
        return [pscustomobject]@{ Ok = $false; Problems = @($problems); Records = @(); HasFilesProperty = $true }
    }
    $records = @($raw)
    $seen = @{}
    $existedNames = @{}
    $idx = 0
    foreach ($f in $records) {
        $idx++
        if ($null -eq $f) { [void]$problems.Add('record ' + $idx + ' is null'); continue }
        $pnames = @($f.PSObject.Properties.Name)
        foreach ($req in @('name', 'existed', 'preSha', 'newSha')) {
            if ($pnames -notcontains $req) { [void]$problems.Add('record ' + $idx + ' missing field ' + $req) }
        }
        $name = ''
        if ($pnames -contains 'name') { $name = [string]$f.name }
        if (-not $name) { [void]$problems.Add('record ' + $idx + ' has empty name') }
        elseif ($name -match '[\\/:]' -or $name -eq '.' -or $name -eq '..') { [void]$problems.Add('invalid manifest name: ' + $name) }
        elseif ($seen.ContainsKey($name.ToLowerInvariant())) { [void]$problems.Add('duplicate manifest name: ' + $name) }
        else { $seen[$name.ToLowerInvariant()] = $true }
        if ($pnames -contains 'existed') {
            if ($f.existed -isnot [bool]) { [void]$problems.Add('record ' + $name + ' field existed is not boolean') }
        }
        $newSha = ''
        if ($pnames -contains 'newSha') { $newSha = [string]$f.newSha }
        if (-not ($newSha -match '^[0-9a-fA-F]{64}$')) { [void]$problems.Add('record ' + $name + ' has invalid newSha') }
        if (($pnames -contains 'existed') -and ($f.existed -is [bool]) -and $f.existed) {
            $preSha = ''
            if ($pnames -contains 'preSha') { $preSha = [string]$f.preSha }
            if (-not ($preSha -match '^[0-9a-fA-F]{64}$')) { [void]$problems.Add('record ' + $name + ' has invalid preSha') }
            if ($name) { $existedNames[$name.ToLowerInvariant()] = $true }
        }
    }
    $oldDir = Join-Path $TxDir 'old'
    if (Test-Path -LiteralPath $oldDir) {
        if (-not (Test-Path -LiteralPath $oldDir -PathType Container)) {
            [void]$problems.Add('backup path old is not a directory')
        } else {
            $enum = Get-W11CatBackupDirEntries -Path $oldDir -BackupEnumerator $BackupEnumerator
            if (-not $enum.Ok) {
                [void]$problems.Add('backup directory enumeration failed: ' + $enum.Error)
            } else {
                foreach ($e in @($enum.Entries)) {
                    if ($e.PSIsContainer) { [void]$problems.Add('unregistered backup subdirectory: ' + $e.Name); continue }
                    if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { [void]$problems.Add('reparse entry in backup: ' + $e.Name); continue }
                    if (-not $existedNames.ContainsKey($e.Name.ToLowerInvariant())) { [void]$problems.Add('unregistered backup file: ' + $e.Name) }
                }
            }
        }
    } else {
        [void]$problems.Add('backup directory old is missing')
    }
    return [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = @($problems); Records = @($records); HasFilesProperty = $true }
}

# Restores the state recorded BEFORE a transaction started. Idempotent: safe to call
# again after a crash during the previous rollback because backups stay in old\.
# Preflight validates EVERY record before touching any installed file:
#  - backup exists  => its SHA-256 MUST equal the recorded preSha BEFORE copying;
#                      a mismatch aborts the whole rollback with no target changes
#  - backup missing => only acceptable when the current target already equals preSha
#                      (nothing to restore); otherwise rollback fails
function Invoke-W11CatTxRollback {
    param([Parameter(Mandatory)][string]$InstallDir, [Parameter(Mandatory)][string]$TxDir, [Parameter(Mandatory)]$State, [scriptblock]$BackupEnumerator = $null)
    $mp = Get-W11CatTxManifestProblems -State $State -TxDir $TxDir -BackupEnumerator $BackupEnumerator
    if (-not $mp.Ok) {
        $mf = @($mp.Problems | ForEach-Object { 'manifest invalid: ' + $_ })
        return [pscustomobject]@{ Ok = $false; Restored = @(); Removed = @(); Unchanged = @(); Failed = @($mf) }
    }
    $planRestore = New-Object System.Collections.ArrayList
    $planRemove = New-Object System.Collections.ArrayList
    $planUnchanged = New-Object System.Collections.ArrayList
    $failed = New-Object System.Collections.ArrayList
    foreach ($f in @($mp.Records)) {
        $name = [string]$f.name
        if (-not $name -or $name -match '[\\/:]' -or $name -eq '.' -or $name -eq '..') {
            [void]$failed.Add(('invalid manifest name: ' + $name)); continue
        }
        $target = Join-Path $InstallDir $name
        $old = Join-Path (Join-Path $TxDir 'old') $name
        $preSha = ([string]$f.preSha).ToLowerInvariant()
        $newSha = ([string]$f.newSha).ToLowerInvariant()
        if ([bool]$f.existed) {
            if (Test-Path -LiteralPath $old -PathType Leaf) {
                $backupSha = ''
                try { $backupSha = Get-FileSha256Hex -Path $old }
                catch { [void]$failed.Add(($name + ': cannot hash backup file: ' + $_.Exception.Message)); continue }
                if ($backupSha -ne $preSha) {
                    [void]$failed.Add(($name + ': backup content hash mismatch (expected ' + $preSha + ', actual ' + $backupSha + '), not copied'))
                    continue
                }
                [void]$planRestore.Add([pscustomobject]@{ Name = $name; Old = $old; Target = $target; PreSha = $preSha })
            } elseif (Test-Path -LiteralPath $target -PathType Leaf) {
                $targetSha = ''
                try { $targetSha = Get-FileSha256Hex -Path $target }
                catch { [void]$failed.Add(($name + ': cannot hash installed file: ' + $_.Exception.Message)); continue }
                if ($targetSha -eq $preSha) { [void]$planUnchanged.Add($name) }
                else { [void]$failed.Add(($name + ': backup missing and installed file differs from previous version')) }
            } else {
                [void]$failed.Add(($name + ': backup missing and installed file missing'))
            }
        } else {
            if (Test-Path -LiteralPath $target -PathType Leaf) {
                $targetSha = ''
                try { $targetSha = Get-FileSha256Hex -Path $target }
                catch { [void]$failed.Add(($name + ': cannot hash newly deployed file: ' + $_.Exception.Message)); continue }
                if ($targetSha -eq $newSha) {
                    [void]$planRemove.Add([pscustomobject]@{ Name = $name; Target = $target; NewSha = $newSha })
                } else {
                    [void]$failed.Add(($name + ': new-only file exists with unexpected content, left in place'))
                }
            }
        }
    }
    if ($failed.Count -gt 0) {
        # Any preflight problem aborts before a single installed file is modified.
        return [pscustomobject]@{ Ok = $false; Restored = @(); Removed = @(); Unchanged = @(); Failed = @($failed) }
    }
    $restored = New-Object System.Collections.ArrayList
    $removed = New-Object System.Collections.ArrayList
    foreach ($r in @($planRestore)) {
        try {
            Copy-Item -LiteralPath $r.Old -Destination $r.Target -Force -ErrorAction Stop
            $h = Get-FileSha256Hex -Path $r.Target
            if ($h -ne $r.PreSha) { [void]$failed.Add(($r.Name + ': restored content hash mismatch')) }
            else { [void]$restored.Add($r.Name) }
        } catch { [void]$failed.Add(($r.Name + ': restore failed: ' + $_.Exception.Message)) }
    }
    foreach ($r in @($planRemove)) {
        try { Remove-Item -LiteralPath $r.Target -Force -ErrorAction Stop; [void]$removed.Add($r.Name) }
        catch { [void]$failed.Add(($r.Name + ': cannot remove newly deployed file: ' + $_.Exception.Message)) }
    }
    return [pscustomobject]@{ Ok = ($failed.Count -eq 0); Restored = @($restored); Removed = @($removed); Unchanged = @($planUnchanged); Failed = @($failed) }
}

# True only when the CURRENT installed state is a complete, self-consistent w11cat
# installation: valid install.json identity AND on-disk dll/watcher hashes equal to the
# artifact hashes recorded in that marker. Used to distinguish "an older Committed
# transaction was legitimately superseded by a newer install" from "deployed files are
# in an unknown/broken state".
function Test-W11CatCurrentInstallSelfConsistent {
    param([Parameter(Mandatory)][string]$InstallDir)
    $mi = Get-InstallMarkerInfo -InstallDir $InstallDir
    if ($mi.State -ne 'valid') { return $false }
    $marker = $mi.Marker
    foreach ($n in @('w11cat.dll', 'w11cat-watch.exe')) {
        $sha = ''
        try { $sha = [string]$marker.artifacts.$n.sha256 } catch { $sha = '' }
        if (-not ($sha -match '^[0-9a-fA-F]{64}$')) { return $false }
        $p = Join-Path $InstallDir $n
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $false }
        if ((Get-FileSha256Hex -Path $p) -ne $sha.ToLowerInvariant()) { return $false }
    }
    return $true
}

# True ONLY when the directory has no install.json at all AND no w11cat binaries.
# A marker that exists but is corrupt/truncated/wrong-identity is an UNKNOWN state
# and must never be classified as "no installed state".
function Test-W11CatNoInstalledState {
    param([Parameter(Mandatory)][string]$InstallDir)
    return ((Get-W11CatInstalledStateKind -InstallDir $InstallDir) -eq 'none')
}

# Evaluates a Committed transaction against the current deployed files.
# Verdict:
#   verified    manifest valid and every deployed file matches newSha -> safe to clean backups
#   superseded  deployed mismatch but current install is self-consistent -> older commit, keep backup
#   orphaned    deployed mismatch and no installed state (marker truly absent, no binaries) -> keep backup
#   invalid     manifest missing/empty/malformed or old\ has unregistered entries -> keep backup, error
#   unknown     deployed mismatch in an unknown/broken install state (incl. corrupt marker) -> keep backup, error
function Test-W11CatCommittedTransaction {
    param([Parameter(Mandatory)][string]$InstallDir, [Parameter(Mandatory)][string]$TxDir, [Parameter(Mandatory)]$State, [scriptblock]$BackupEnumerator = $null)
    $mp = Get-W11CatTxManifestProblems -State $State -TxDir $TxDir -BackupEnumerator $BackupEnumerator
    if (-not $mp.HasFilesProperty) {
        return [pscustomobject]@{ Verdict = 'invalid'; Problems = @('committed transaction has no file records (missing files property)'); ManifestProblems = @($mp.Problems); DeployedProblems = @() }
    }
    if (@($mp.Records).Count -eq 0) {
        return [pscustomobject]@{ Verdict = 'invalid'; Problems = @('committed transaction has no file records'); ManifestProblems = @($mp.Problems); DeployedProblems = @() }
    }
    if (-not $mp.Ok) {
        return [pscustomobject]@{ Verdict = 'invalid'; Problems = @($mp.Problems); ManifestProblems = @($mp.Problems); DeployedProblems = @() }
    }
    $deployed = New-Object System.Collections.ArrayList
    foreach ($f in @($mp.Records)) {
        $name = [string]$f.name
        $target = Join-Path $InstallDir $name
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { [void]$deployed.Add(($name + ': deployed file missing')); continue }
        if ((Get-FileSha256Hex -Path $target) -ne ([string]$f.newSha).ToLowerInvariant()) { [void]$deployed.Add(($name + ': deployed hash mismatch')) }
    }
    if ($deployed.Count -eq 0) {
        return [pscustomobject]@{ Verdict = 'verified'; Problems = @(); ManifestProblems = @(); DeployedProblems = @() }
    }
    if (Test-W11CatCurrentInstallSelfConsistent -InstallDir $InstallDir) {
        return [pscustomobject]@{ Verdict = 'superseded'; Problems = @($deployed); ManifestProblems = @(); DeployedProblems = @($deployed) }
    }
    if (Test-W11CatNoInstalledState -InstallDir $InstallDir) {
        return [pscustomobject]@{ Verdict = 'orphaned'; Problems = @($deployed); ManifestProblems = @(); DeployedProblems = @($deployed) }
    }
    return [pscustomobject]@{ Verdict = 'unknown'; Problems = @($deployed); ManifestProblems = @(); DeployedProblems = @($deployed) }
}

# Handles leftover transaction directories from an interrupted install/rollback.
#  - Committed:       deployed files already verified -> only stale backups are removed.
#  - Preparing/Staging: no installed file was touched -> transaction dir discarded.
#  - BackingUp/Deploying/Verifying/RolledBack/Failed: roll back to previous files.
#  - Unreadable state or failed rollback: keep everything and report failure (caller must stop).
function Invoke-W11CatTransactionRecovery {
    param([Parameter(Mandatory)][string]$InstallDir, [scriptblock]$BackupEnumerator = $null)
    $actions = New-Object System.Collections.ArrayList
    $pending = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $txnRoot = Join-Path $InstallDir '.txn'
    if (Test-Path -LiteralPath $txnRoot -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $txnRoot -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $st = Read-W11CatTxState -TxDir $d.FullName
            if ($null -eq $st) {
                [void]$errors.Add(($d.Name + ': transaction state missing or unreadable, backups kept'))
                [void]$pending.Add($d.FullName)
                continue
            }
            $phase = [string]$st.phase
            if ($phase -eq 'Committed') {
                # 'Committed' was written only after verification, but the deployed files and
                # the transaction manifest/backups may have changed since. Re-verify before
                # trusting the committed state: invalid/empty manifests, unregistered backup
                # files, missing deployed files or hash mismatches keep the backup and are
                # reported as errors (never treated as a normal commit).
                $asm = Test-W11CatCommittedTransaction -InstallDir $InstallDir -TxDir $d.FullName -State $st -BackupEnumerator $BackupEnumerator
                if ($asm.Verdict -eq 'superseded') {
                    [void]$actions.Add(($d.Name + ': committed transaction superseded by a newer verified install (' + (@($asm.Problems) -join '; ') + '); backup kept, not deleted'))
                    continue
                }
                if ($asm.Verdict -eq 'orphaned') {
                    [void]$actions.Add(($d.Name + ': orphaned committed transaction backup kept (no installed marker/binaries present: ' + (@($asm.Problems) -join '; ') + ')'))
                    continue
                }
                if ($asm.Verdict -ne 'verified') {
                    $detail = @($asm.Problems) -join '; '
                    if ($asm.Verdict -eq 'unknown') {
                        [void]$errors.Add(($d.Name + ': committed transaction deployment state cannot be confirmed and installed state is unknown (install marker absent/corrupt/invalid; ' + $detail + '), backup kept'))
                    } else {
                        [void]$errors.Add(($d.Name + ': committed transaction is invalid or unconfirmable (' + $detail + '), backup kept'))
                    }
                    [void]$pending.Add($d.FullName)
                    continue
                }
                # Deployed files match the recorded newSha and manifest/backups are consistent:
                # backups are stale copies only.
                try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; [void]$actions.Add(($d.Name + ': committed transaction verified against deployed files and cleaned')) }
                catch { [void]$actions.Add(($d.Name + ': committed transaction backup still locked, cleanup deferred')) }
                continue
            }
            if ($phase -eq 'Preparing' -or $phase -eq 'Staging') {
                $oldEnum = Get-W11CatBackupDirEntries -Path (Join-Path $d.FullName 'old') -BackupEnumerator $BackupEnumerator
                if (-not $oldEnum.Ok) {
                    [void]$errors.Add(($d.Name + ': ' + $phase + ' transaction backup directory enumeration failed (' + $oldEnum.Error + '), transaction kept'))
                    [void]$pending.Add($d.FullName)
                } elseif ($oldEnum.Entries.Count -eq 0) {
                    try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; [void]$actions.Add(($d.Name + ': interrupted ' + $phase + ' transaction discarded (no installed file was touched)')) }
                    catch { [void]$errors.Add(($d.Name + ': cannot discard ' + $phase + ' transaction: ' + $_.Exception.Message)); [void]$pending.Add($d.FullName) }
                } else {
                    [void]$errors.Add(($d.Name + ': ' + $phase + ' transaction has unexpected backup files, kept for inspection'))
                    [void]$pending.Add($d.FullName)
                }
                continue
            }
            if ($phase -eq 'BackingUp' -or $phase -eq 'Deploying' -or $phase -eq 'Verifying' -or $phase -eq 'RolledBack' -or $phase -eq 'Failed') {
                $mp = Get-W11CatTxManifestProblems -State $st -TxDir $d.FullName -BackupEnumerator $BackupEnumerator
                if (-not $mp.Ok) {
                    [void]$errors.Add(($d.Name + ': transaction manifest invalid for ' + $phase + ' phase (' + (@($mp.Problems) -join '; ') + '), backup kept'))
                    [void]$pending.Add($d.FullName)
                    continue
                }
                $rb = Invoke-W11CatTxRollback -InstallDir $InstallDir -TxDir $d.FullName -State $st -BackupEnumerator $BackupEnumerator
                if ($rb.Ok) {
                    try {
                        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                        [void]$actions.Add(($d.Name + ': interrupted at ' + $phase + ' -> rolled back to previous version (' + $rb.Restored.Count + ' restored, ' + $rb.Removed.Count + ' removed)'))
                    } catch {
                        [void]$errors.Add(($d.Name + ': rolled back but cannot remove transaction dir: ' + $_.Exception.Message)); [void]$pending.Add($d.FullName)
                    }
                } else {
                    [void]$errors.Add(($d.Name + ': rollback of interrupted ' + $phase + ' transaction failed: ' + ($rb.Failed -join '; ')))
                    [void]$pending.Add($d.FullName)
                }
                continue
            }
            [void]$errors.Add(($d.Name + ': unknown transaction phase "' + $phase + '", backups kept'))
            [void]$pending.Add($d.FullName)
        }
    }
    if ($errors.Count -eq 0) { Remove-W11CatEmptyTxnRoot -InstallDir $InstallDir }
    return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Actions = @($actions); Errors = @($errors); PendingDirs = @($pending) }
}

# Collects trusted hashes for w11cat artifacts from the CURRENT install dir.
# New-format install.json records hashes for every deployed file; old-format markers
# only record the two binaries (scripts then have NO trusted hash and residue dirs
# containing them are kept, never deleted by name alone).
function Get-W11CatTrustedArtifactHashes {
    param([Parameter(Mandatory)][string]$InstallDir)
    $trusted = @{}
    $known = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json')
    $mi = Get-InstallMarkerInfo -InstallDir $InstallDir
    if ($mi.State -eq 'valid' -and $mi.Marker.artifacts) {
        foreach ($prop in @($mi.Marker.artifacts.PSObject.Properties)) {
            $n = [string]$prop.Name
            if ($known -notcontains $n) { continue }
            $sha = ''
            try { $sha = [string]$prop.Value.sha256 } catch { $sha = '' }
            if ($sha -match '^[0-9a-fA-F]{64}$') {
                if (-not $trusted.ContainsKey($n)) { $trusted[$n] = @{} }
                $trusted[$n][$sha.ToLowerInvariant()] = $true
            }
        }
    }
    $sums = Join-Path $InstallDir 'SHA256SUMS.txt'
    if (Test-Path -LiteralPath $sums -PathType Leaf) {
        foreach ($n in @('w11cat.dll', 'w11cat-watch.exe')) {
            $sha = Get-ExpectedHashFromSums -SumsPath $sums -FileName $n
            if ($sha -match '^[0-9a-fA-F]{64}$') {
                if (-not $trusted.ContainsKey($n)) { $trusted[$n] = @{} }
                $trusted[$n][$sha.ToLowerInvariant()] = $true
            }
        }
    }
    $rel = Join-Path $InstallDir 'release.json'
    if (Test-Path -LiteralPath $rel -PathType Leaf) {
        try {
            $r = [IO.File]::ReadAllText($rel, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($n in @('w11cat.dll', 'w11cat-watch.exe')) {
                $sha = ''
                try { $sha = [string]$r.artifacts.$n.sha256 } catch { $sha = '' }
                if ($sha -match '^[0-9a-fA-F]{64}$') {
                    if (-not $trusted.ContainsKey($n)) { $trusted[$n] = @{} }
                    $trusted[$n][$sha.ToLowerInvariant()] = $true
                }
            }
        } catch {}
    }
    return $trusted
}

# A legacy `.backup-*` / `.stage-*` directory is recognised as w11cat's only when ALL hold:
#  - it is a direct child of the given install dir and named `.backup-*` / `.stage-*`;
#  - it contains plain files only (any subdirectory / reparse entry => unknown);
#  - every file name is a known w11cat artifact name (no foreign/unknown files);
#  - ownership is PROVEN either by a self-consistent install snapshot inside the dir
#    (valid w11cat install.json whose recorded artifact hashes match its own dll / exe),
#    or by every binary hash matching the current install's trusted hashes
#    (install.json / SHA256SUMS.txt / release.json).
# Anything else returns $false and the directory MUST be kept.
function Test-W11CatOwnedResidueDir {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][string]$InstallDir)
    $known = @('w11cat.dll', 'w11cat-watch.exe', 'watch.ps1', 'uninstall.ps1', 'security-common.ps1', 'SHA256SUMS.txt', 'release.json', 'install.json')
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return $false }
    $parent = Split-Path -Parent $Dir
    if ($parent.TrimEnd('\') -ine $InstallDir.TrimEnd('\')) { return $false }
    $leaf = Split-Path -Leaf $Dir
    if (-not ($leaf -like '.backup-*' -or $leaf -like '.stage-*')) { return $false }
    $entries = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)
    if ($entries.Count -eq 0) { return $false }
    foreach ($e in $entries) {
        if ($e.PSIsContainer) { return $false }
        if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        if ($known -notcontains $e.Name) { return $false }
    }
    # Evidence A: self-consistent snapshot (valid w11cat install.json for this install dir
    # whose recorded artifact hashes cover EVERY file in the directory; install.json itself
    # is the validated identity root). At least one verified binary must be present.
    # A file without a recorded hash (e.g. scripts under an old-format marker) fails.
    $snapMarker = Join-Path $Dir 'install.json'
    if (Test-Path -LiteralPath $snapMarker -PathType Leaf) {
        try {
            $m = [IO.File]::ReadAllText($snapMarker, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if (([string]$m.product -eq 'w11cat') -and $m.installDir) {
                $a = [System.IO.Path]::GetFullPath([string]$m.installDir).TrimEnd('\')
                $b = [System.IO.Path]::GetFullPath($InstallDir).TrimEnd('\')
                if ($a -ieq $b) {
                    $ok = $true
                    $binaryVerified = 0
                    foreach ($e in $entries) {
                        if ($e.Name -eq 'install.json') { continue }
                        $sha = ''
                        try { $sha = [string]$m.artifacts.($e.Name).sha256 } catch { $sha = '' }
                        if (-not ($sha -match '^[0-9a-fA-F]{64}$')) { $ok = $false; break }
                        if ((Get-FileSha256Hex -Path $e.FullName) -ne $sha.ToLowerInvariant()) { $ok = $false; break }
                        if ($e.Name -eq 'w11cat.dll' -or $e.Name -eq 'w11cat-watch.exe') { $binaryVerified++ }
                    }
                    if ($ok -and $binaryVerified -gt 0) { return $true }
                }
            }
        } catch {}
    }
    # Evidence B: every file is a known w11cat artifact whose hash matches the current
    # install's trusted hashes (new-format marker / SHA256SUMS.txt / release.json).
    $trusted = Get-W11CatTrustedArtifactHashes -InstallDir $InstallDir
    foreach ($e in $entries) {
        if (-not $trusted.ContainsKey($e.Name)) { return $false }
        $h = Get-FileSha256Hex -Path $e.FullName
        if (-not $trusted[$e.Name].ContainsKey($h)) { return $false }
    }
    return $true
}

# Best-effort removal of legacy transaction leftovers; only called AFTER a successful
# commit. Locked/foreign/unprovable directories are kept and reported.
function Remove-W11CatLegacyResidue {
    param([Parameter(Mandatory)][string]$InstallDir)
    $removed = New-Object System.Collections.ArrayList
    $kept = New-Object System.Collections.ArrayList
    foreach ($d in @(Get-ChildItem -LiteralPath $InstallDir -Force -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.backup-*' -or $_.Name -like '.stage-*' })) {
        if (-not (Test-W11CatOwnedResidueDir -Dir $d.FullName -InstallDir $InstallDir)) { [void]$kept.Add(($d.Name + ': ownership not proven, kept')); continue }
        try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; [void]$removed.Add($d.Name) }
        catch { [void]$kept.Add(($d.Name + ': locked or in use')) }
    }
    return [pscustomobject]@{ Removed = @($removed); Kept = @($kept) }
}

# Transactional deploy:
#   Preparing -> Staging -> BackingUp -> Deploying -> Verifying -> Committed
# On any failure: rollback to the exact previous files; if rollback itself fails the
# transaction dir is preserved with phase=Failed for the next run to retry.
function Invoke-W11CatFileDeploy {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Files,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Hashes,
        [scriptblock]$PostVerify = $null,
        [string]$Version = '',
        [string]$SourceCommit = ''
    )
    $tx = New-W11CatTransaction -InstallDir $InstallDir -Version $Version -SourceCommit $SourceCommit
    $dir = $tx.Dir
    $state = $tx.State
    try {
        $meta = New-Object System.Collections.ArrayList
        foreach ($name in @($Files.Keys)) {
            $src = [string]$Files[$name]
            if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw ('staging source missing: ' + $name) }
            $staged = Join-Path (Join-Path $dir 'new') $name
            Copy-Item -LiteralPath $src -Destination $staged -Force -ErrorAction Stop
            $stagedSha = Get-FileSha256Hex -Path $staged
            if ($Hashes.Contains($name)) {
                $want = ([string]$Hashes[$name]).ToLowerInvariant()
                if ($stagedSha -ne $want) { throw ('staged content hash mismatch: ' + $name) }
            }
            $target = Join-Path $InstallDir $name
            $existed = Test-Path -LiteralPath $target -PathType Leaf
            $preSha = ''
            if ($existed) { $preSha = Get-FileSha256Hex -Path $target }
            [void]$meta.Add([pscustomobject]@{ name = $name; existed = [bool]$existed; preSha = $preSha; newSha = $stagedSha })
        }
        $state.files = @($meta)
        Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'Staging'

        Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'BackingUp'
        foreach ($m in $meta) {
            if ($m.existed) { Move-Item -LiteralPath (Join-Path $InstallDir $m.name) -Destination (Join-Path (Join-Path $dir 'old') $m.name) -Force -ErrorAction Stop }
        }

        Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'Deploying'
        foreach ($m in $meta) {
            Move-Item -LiteralPath (Join-Path (Join-Path $dir 'new') $m.name) -Destination (Join-Path $InstallDir $m.name) -Force -ErrorAction Stop
        }

        Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'Verifying'
        foreach ($m in $meta) {
            $h = Get-FileSha256Hex -Path (Join-Path $InstallDir $m.name)
            if ($h -ne $m.newSha) { throw ('deployed file changed before verification: ' + $m.name) }
        }
        if ($PostVerify) { & $PostVerify }

        Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'Committed'
        $cleanupOk = $true
        try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } catch { $cleanupOk = $false }
        if ($cleanupOk) { Remove-W11CatEmptyTxnRoot -InstallDir $InstallDir }
        return [pscustomobject]@{ Ok = $true; Error = ''; TxDir = $(if ($cleanupOk) { '' } else { $dir }); Rollback = $null; Deployed = @($meta | ForEach-Object { $_.name }) }
    } catch {
        $errText = $_.Exception.Message
        try { Set-W11CatTxPhase -TxDir $dir -State $state -Phase 'Failed' -ErrorText $errText } catch {}
        $rb = Invoke-W11CatTxRollback -InstallDir $InstallDir -TxDir $dir -State $state
        $final = $(if ($rb.Ok) { 'RolledBack' } else { 'Failed' })
        try { Set-W11CatTxPhase -TxDir $dir -State $state -Phase $final -ErrorText $errText } catch {}
        if ($rb.Ok) {
            try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop; Remove-W11CatEmptyTxnRoot -InstallDir $InstallDir } catch {}
        } else {
            try { Remove-Item -LiteralPath (Join-Path $dir 'new') -Recurse -Force -ErrorAction SilentlyContinue } catch {}
        }
        return [pscustomobject]@{ Ok = $false; Error = $errText; TxDir = $dir; Rollback = $rb; Deployed = @() }
    }
}

function Read-W11CatKeyValueFile {
    param([Parameter(Mandatory)][string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $kv = @{}
        foreach ($ln in [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8)) {
            $i = $ln.IndexOf('=')
            if ($i -gt 0) { $kv[$ln.Substring(0, $i)] = $ln.Substring($i + 1) }
        }
        return $kv
    } catch { return $null }
}

function ConvertTo-W11CatUtc {
    param([string]$Text)
    try { return [DateTime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal) }
    catch { return $null }
}

# Runs a Win32_Process CIM query and distinguishes three outcomes:
#   Ok=$true  + empty Processes  => query succeeded, no matching process
#   Ok=$true  + Processes        => query succeeded with results
#   Ok=$false + Error            => query itself failed (callers must NOT treat as "no process")
# The query scriptblock is injectable for deterministic tests; production default is
# Get-CimInstance with -ErrorAction Stop.
function Invoke-W11CatProcessQuery {
    param([Parameter(Mandatory)][string]$Filter, [scriptblock]$ProcessQuery = $null)
    if (-not $ProcessQuery) {
        $ProcessQuery = { param($f) @(Get-CimInstance Win32_Process -Filter $f -ErrorAction Stop) }
    }
    try {
        $raw = @(& $ProcessQuery $Filter)
        $list = New-Object System.Collections.ArrayList
        foreach ($item in $raw) { if ($null -ne $item) { [void]$list.Add($item) } }
        return [pscustomobject]@{ Ok = $true; Processes = @($list); Error = '' }
    } catch {
        return [pscustomobject]@{ Ok = $false; Processes = @(); Error = $_.Exception.Message }
    }
}

# Determines which `w11cat-watch.exe` processes belong to THIS installation:
#  - path evidence:   readable ExecutablePath equals <InstallDir>\w11cat-watch.exe
#  - status evidence: watch.state in InstallDir names the pid, its exe/dll paths match
#                     this install, and the process creation time matches started_utc.
# Anything else is reported as Unknown and must NOT be stopped.
# EnumerationOk=$false means the process query itself failed; callers must treat that as
# "cannot confirm no watcher is running" (blocking), never as an empty process list.
function Get-W11CatWatcherInfo {
    param([Parameter(Mandatory)][string]$InstallDir, [scriptblock]$ProcessQuery = $null)
    $watcher = Join-Path $InstallDir 'w11cat-watch.exe'
    $dll = Join-Path $InstallDir 'w11cat.dll'
    $state = Read-W11CatKeyValueFile -Path (Join-Path $InstallDir 'watch.state')
    if ($state -and $state['version'] -ne '1') { $state = $null }
    $confirmed = New-Object System.Collections.ArrayList
    $unknown = New-Object System.Collections.ArrayList
    $q = Invoke-W11CatProcessQuery -Filter "Name='w11cat-watch.exe'" -ProcessQuery $ProcessQuery
    if (-not $q.Ok) {
        return [pscustomobject]@{
            EnumerationOk = $false
            Status = 'query-failed'
            Error = $q.Error
            Confirmed = @()
            Unknown = @()
            State = $state
        }
    }
    foreach ($p in @($q.Processes)) {
        $procId = [int]$p.ProcessId
        $exe = [string]$p.ExecutablePath
        $evidence = ''
        if ($exe) {
            $norm = Resolve-SafeLocalPath -Path $exe
            if ($norm) {
                if ($norm -ieq $watcher) { $evidence = 'path' }
                else {
                    # A watcher moved into our own backup/residue dir (contains-install-dir path) is still ours.
                    $prefix = $InstallDir.TrimEnd('\') + '\'
                    if (($norm.Length -gt $prefix.Length) -and $norm.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -and ([IO.Path]::GetFileName($norm) -ieq 'w11cat-watch.exe')) { $evidence = 'install-dir-path' }
                }
            }
        }
        if (-not $evidence -and $state -and ($state['pid'] -eq [string]$procId)) {
            $exeOk = (-not $state['exe']) -or ($state['exe'] -ieq $watcher) -or ([IO.Path]::GetFileName($state['exe']) -ieq 'w11cat-watch.exe')
            $dllOk = ([string]$state['dll']) -ieq $dll
            $startOk = $false
            if ($p.CreationDate -and $state['started_utc']) {
                $st = ConvertTo-W11CatUtc -Text $state['started_utc']
                if ($st) { if ([Math]::Abs(($p.CreationDate.ToUniversalTime() - $st).TotalSeconds) -le 3) { $startOk = $true } }
            }
            if ($exeOk -and $dllOk -and $startOk) { $evidence = 'status' }
        }
        if ($evidence) { [void]$confirmed.Add([pscustomobject]@{ Pid = $procId; Exe = $exe; Evidence = $evidence; CreationUtc = $(if ($p.CreationDate) { $p.CreationDate.ToUniversalTime() } else { $null }) }) }
        else { [void]$unknown.Add([pscustomobject]@{ Pid = $procId; Exe = $exe; Reason = 'ownership could not be confirmed for this install' }) }
    }
    return [pscustomobject]@{ EnumerationOk = $true; Status = 'ok'; Error = ''; Confirmed = @($confirmed); Unknown = @($unknown); State = $state }
}

# Uninstall-time transaction guard: runs BEFORE any installed file is deleted.
#  - Committed: deployed files must match recorded newSha; mismatch / missing => error,
#    backup kept (never treated as a normal commit).
#  - Incomplete (Preparing/Staging/BackingUp/Deploying/Verifying/RolledBack/Failed):
#    rolled back first via Invoke-W11CatTxRollback; rollback failure => error, backup kept.
#  - Unreadable state / unknown phase => error, kept.
# Ok=$false means at least one transaction could not be verified or handled; the caller
# must then skip file deletion and keep the installation directory as-is.
function Invoke-W11CatUninstallTxnGuard {
    param([Parameter(Mandatory)][string]$InstallDir, [scriptblock]$BackupEnumerator = $null)
    $actions = New-Object System.Collections.ArrayList
    $errors = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $txnRoot = Join-Path $InstallDir '.txn'
    if (Test-Path -LiteralPath $txnRoot -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $txnRoot -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $st = Read-W11CatTxState -TxDir $d.FullName
            if ($null -eq $st) { [void]$errors.Add(($d.Name + ': transaction state missing or unreadable, backup kept')); continue }
            $phase = [string]$st.phase
            if ($phase -eq 'Committed') {
                $asm = Test-W11CatCommittedTransaction -InstallDir $InstallDir -TxDir $d.FullName -State $st -BackupEnumerator $BackupEnumerator
                if ($asm.Verdict -eq 'superseded') {
                    [void]$warnings.Add(($d.Name + ': older committed transaction superseded by a newer verified install (' + (@($asm.Problems) -join '; ') + '); backup kept, not deleted'))
                    continue
                }
                if ($asm.Verdict -eq 'orphaned') {
                    [void]$warnings.Add(($d.Name + ': orphaned committed transaction backup kept (no installed marker/binaries present: ' + (@($asm.Problems) -join '; ') + ')'))
                    continue
                }
                if ($asm.Verdict -ne 'verified') {
                    $detail = @($asm.Problems) -join '; '
                    if ($asm.Verdict -eq 'unknown') {
                        [void]$errors.Add(($d.Name + ': committed transaction deployment state cannot be confirmed and installed state is unknown (install marker absent/corrupt/invalid; ' + $detail + '), backup kept'))
                    } else {
                        [void]$errors.Add(($d.Name + ': committed transaction is invalid or unconfirmable (' + $detail + '), backup kept'))
                    }
                    continue
                }
                try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; [void]$actions.Add(($d.Name + ': committed transaction verified against deployed files, backup cleaned')) }
                catch { [void]$warnings.Add(($d.Name + ': committed transaction verified but backup is locked; backup kept')) }
                continue
            }
            if ($phase -eq 'Preparing' -or $phase -eq 'Staging') {
                $oldEnum = Get-W11CatBackupDirEntries -Path (Join-Path $d.FullName 'old') -BackupEnumerator $BackupEnumerator
                if (-not $oldEnum.Ok) {
                    [void]$errors.Add(($d.Name + ': ' + $phase + ' transaction backup directory enumeration failed (' + $oldEnum.Error + '), transaction kept'))
                } elseif ($oldEnum.Entries.Count -eq 0) {
                    try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop; [void]$actions.Add(($d.Name + ': ' + $phase + ' transaction discarded (no installed file was touched)')) }
                    catch { [void]$errors.Add(($d.Name + ': cannot discard ' + $phase + ' transaction: ' + $_.Exception.Message)) }
                } else {
                    [void]$errors.Add(($d.Name + ': ' + $phase + ' transaction has unexpected backup files, backup kept'))
                }
                continue
            }
            if ($phase -eq 'BackingUp' -or $phase -eq 'Deploying' -or $phase -eq 'Verifying' -or $phase -eq 'RolledBack' -or $phase -eq 'Failed') {
                $mp = Get-W11CatTxManifestProblems -State $st -TxDir $d.FullName -BackupEnumerator $BackupEnumerator
                if (-not $mp.Ok) {
                    [void]$errors.Add(($d.Name + ': transaction manifest invalid for ' + $phase + ' phase (' + (@($mp.Problems) -join '; ') + '), backup kept'))
                    continue
                }
                $rb = Invoke-W11CatTxRollback -InstallDir $InstallDir -TxDir $d.FullName -State $st -BackupEnumerator $BackupEnumerator
                if ($rb.Ok) {
                    try {
                        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
                        [void]$actions.Add(($d.Name + ': incomplete ' + $phase + ' transaction rolled back (' + $rb.Restored.Count + ' restored, ' + $rb.Removed.Count + ' removed), backup cleaned'))
                    } catch {
                        [void]$errors.Add(($d.Name + ': rolled back but cannot remove transaction dir: ' + $_.Exception.Message))
                    }
                } else {
                    [void]$errors.Add((($d.Name + ': rollback of incomplete ' + $phase + ' transaction failed: ' + ($rb.Failed -join '; ')) + '; backup kept'))
                }
                continue
            }
            [void]$errors.Add(($d.Name + ': unknown transaction phase "' + $phase + '", backup kept'))
        }
        if ($errors.Count -eq 0) { Remove-W11CatEmptyTxnRoot -InstallDir $InstallDir }
    }
    return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Actions = @($actions); Errors = @($errors); Warnings = @($warnings) }
}

# Compares a queried process object with a previously identified instance.
# Returns 'same' | 'gone' | 'reused'. A PID reused by another process is 'reused'
# (never stopped as if it were ours).
function Get-W11CatProcessInstanceVerdict {
    param($Process, [int]$ProcessId, $CreationUtc = $null, [string]$ExpectedExe = '', [string]$ExpectedName = 'w11cat-watch.exe')
    if ($null -eq $Process) { return 'gone' }
    if ([string]$Process.Name -ine $ExpectedName) { return 'reused' }
    if ($CreationUtc) {
        if (-not $Process.CreationDate) { return 'reused' }
        $cur = $Process.CreationDate.ToUniversalTime()
        if ([Math]::Abs(($cur - ([DateTime]$CreationUtc)).TotalSeconds) -gt 1) { return 'reused' }
    }
    $exe = [string]$Process.ExecutablePath
    if ($exe -and $ExpectedExe -and ((Resolve-SafeLocalPath -Path $exe) -ine $ExpectedExe)) { return 'reused' }
    return 'same'
}

# Re-checks a previously identified process instance right before stopping it, so a
# reused PID is never mistaken for our watcher. Returns 'same' | 'gone' | 'reused' | 'unknown'.
# 'unknown' means the process query failed: callers must NOT treat it as 'gone'.
function Test-W11CatProcessInstance {
    param([Parameter(Mandatory)][int]$ProcessId, $CreationUtc = $null, [string]$ExpectedExe = '', [string]$ExpectedName = 'w11cat-watch.exe', [scriptblock]$ProcessQuery = $null)
    $q = Invoke-W11CatProcessQuery -Filter ('ProcessId=' + $ProcessId) -ProcessQuery $ProcessQuery
    if (-not $q.Ok) { return 'unknown' }
    $p = @($q.Processes | Where-Object { $_.ProcessId -eq $ProcessId }) | Select-Object -First 1
    return (Get-W11CatProcessInstanceVerdict -Process $p -ProcessId $ProcessId -CreationUtc $CreationUtc -ExpectedExe $ExpectedExe -ExpectedName $ExpectedName)
}

# Stops only processes confirmed to belong to this install. Before stopping, each
# process instance is re-verified (creation time + executable path) so a reused PID is
# never touched; after stopping, exit is confirmed by polling a successful process query
# (query failures are never treated as proof of exit) and anything still alive or
# unconfirmable at the timeout is reported in Failed (caller must then abort deployment).
function Stop-W11CatWatchers {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [int]$TimeoutMs = 3000,
        [scriptblock]$StopAction = $null,
        [scriptblock]$ProcessQuery = $null
    )
    $info = Get-W11CatWatcherInfo -InstallDir $InstallDir -ProcessQuery $ProcessQuery
    $stopped = New-Object System.Collections.ArrayList
    $failed = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    $pending = New-Object System.Collections.ArrayList
    if (-not $info.EnumerationOk) {
        $msg = 'process enumeration failed: ' + $info.Error
        [void]$failed.Add($msg)
        return [pscustomobject]@{ Stopped = @(); Failed = @($failed); Unknown = @(); EnumerationOk = $false; Error = $info.Error }
    }
    if (-not $StopAction) { $StopAction = { param($id) Stop-Process -Id $id -Force -ErrorAction Stop } }
    foreach ($c in @($info.Confirmed)) {
        $chk = Test-W11CatProcessInstance -ProcessId $c.Pid -CreationUtc $c.CreationUtc -ExpectedExe ([string]$c.Exe) -ProcessQuery $ProcessQuery
        if ($chk -eq 'gone') { [void]$stopped.Add([pscustomobject]@{ Pid = $c.Pid; Evidence = $c.Evidence; State = 'already-exited' }); continue }
        if ($chk -eq 'reused') { [void]$skipped.Add([pscustomobject]@{ Pid = $c.Pid; Exe = $c.Exe; Reason = 'pid now belongs to a different process instance (reused); not stopped' }); continue }
        if ($chk -eq 'unknown') { [void]$failed.Add(($c.Pid.ToString() + ': cannot re-verify process identity (process query failed); not stopped')); continue }
        try {
            & $StopAction $c.Pid
            [void]$pending.Add([pscustomobject]@{ Pid = $c.Pid; Evidence = $c.Evidence; Exe = [string]$c.Exe; CreationUtc = $c.CreationUtc })
        } catch { [void]$failed.Add(($c.Pid.ToString() + ': stop request failed: ' + $_.Exception.Message)) }
    }
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    foreach ($s in @($pending)) {
        $exited = $false
        $queryErr = ''
        while ($true) {
            $q = Invoke-W11CatProcessQuery -Filter ('ProcessId=' + $s.Pid) -ProcessQuery $ProcessQuery
            if (-not $q.Ok) { $queryErr = $q.Error; break }
            $cur = @($q.Processes | Where-Object { $_.ProcessId -eq $s.Pid }) | Select-Object -First 1
            $verdict = Get-W11CatProcessInstanceVerdict -Process $cur -ProcessId $s.Pid -CreationUtc $s.CreationUtc -ExpectedExe $s.Exe
            if ($verdict -eq 'gone' -or $verdict -eq 'reused') { $exited = $true; break }
            if ((Get-Date) -ge $deadline) { break }
            Start-Sleep -Milliseconds 100
        }
        if ($queryErr) {
            [void]$failed.Add(($s.Pid.ToString() + ': cannot confirm exit because process query failed: ' + $queryErr))
        } elseif ($exited) {
            [void]$stopped.Add([pscustomobject]@{ Pid = $s.Pid; Evidence = $s.Evidence; State = 'stopped' })
        } else {
            [void]$failed.Add(($s.Pid.ToString() + ': still alive after ' + $TimeoutMs + 'ms wait'))
        }
    }
    $unknown = @($info.Unknown) + @($skipped)
    return [pscustomobject]@{ Stopped = @($stopped); Failed = @($failed); Unknown = @($unknown); EnumerationOk = $true; Error = '' }
}

# Pre-deployment gate used by install.ps1: Ok=$false means the watcher stop could not
# be confirmed (stop failed, process still alive, or process query failed) and the
# caller MUST abort before touching any installed file.
function Invoke-W11CatPreDeployWatcherStop {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [int]$TimeoutMs = 3000,
        [scriptblock]$StopAction = $null,
        [scriptblock]$ProcessQuery = $null
    )
    $stop = Stop-W11CatWatchers -InstallDir $InstallDir -TimeoutMs $TimeoutMs -StopAction $StopAction -ProcessQuery $ProcessQuery
    $blocking = @($stop.Failed)
    return [pscustomobject]@{ Ok = ($blocking.Count -eq 0); Blocking = @($blocking); Stop = $stop }
}

# Enumerates legacy PowerShell watcher processes (powershell.exe / pwsh.exe whose
# CommandLine references THIS install's watch.ps1). Only confirmed matches are listed;
# unrelated PowerShell processes are ignored. Creation time is recorded for PID-reuse
# recheck. EnumerationOk=$false means the query itself failed.
function Get-W11CatLegacyWatcherInfo {
    param([Parameter(Mandatory)][string]$InstallDir, [scriptblock]$ProcessQuery = $null)
    $watcherCmd = Join-Path $InstallDir 'watch.ps1'
    $confirmed = New-Object System.Collections.ArrayList
    $unconfirmed = New-Object System.Collections.ArrayList
    $q = Invoke-W11CatProcessQuery -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ProcessQuery $ProcessQuery
    if (-not $q.Ok) {
        return [pscustomobject]@{ EnumerationOk = $false; Status = 'query-failed'; Error = $q.Error; Confirmed = @(); Unconfirmed = @() }
    }
    foreach ($p in @($q.Processes)) {
        $name = [string]$p.Name
        if ($name -ine 'powershell.exe' -and $name -ine 'pwsh.exe') { continue }
        $cmd = [string]$p.CommandLine
        if (-not $cmd) { continue }
        if ($cmd -notlike '*watch.ps1*') { continue }
        if ($cmd.IndexOf($watcherCmd, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $creation = $null
        if ($p.CreationDate) {
            try { $creation = $p.CreationDate.ToUniversalTime() } catch { $creation = $null }
        }
        if ($null -eq $creation) {
            [void]$unconfirmed.Add([pscustomobject]@{ Pid = [int]$p.ProcessId; Reason = 'process creation time unavailable; not stopped' })
            continue
        }
        [void]$confirmed.Add([pscustomobject]@{ Pid = [int]$p.ProcessId; Name = $name; Exe = [string]$p.ExecutablePath; CreationUtc = $creation; Evidence = 'commandline' })
    }
    return [pscustomobject]@{ EnumerationOk = $true; Status = 'ok'; Error = ''; Confirmed = @($confirmed); Unconfirmed = @($unconfirmed) }
}

# Stops only legacy PowerShell watchers confirmed to belong to this install. Before
# stopping, each instance is re-verified (name + creation time) so a reused PID is not
# killed; stop request failures are failures (never counted as stopped); exit is
# confirmed by polling a successful query, and alive/unconfirmable at timeout is Failed.
function Stop-W11CatLegacyWatchers {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [int]$TimeoutMs = 3000,
        [scriptblock]$StopAction = $null,
        [scriptblock]$ProcessQuery = $null
    )
    $info = Get-W11CatLegacyWatcherInfo -InstallDir $InstallDir -ProcessQuery $ProcessQuery
    $stopped = New-Object System.Collections.ArrayList
    $failed = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    $pending = New-Object System.Collections.ArrayList
    if (-not $info.EnumerationOk) {
        [void]$failed.Add('process enumeration failed: ' + $info.Error)
        return [pscustomobject]@{ Stopped = @(); Failed = @($failed); Skipped = @(); EnumerationOk = $false; Error = $info.Error }
    }
    if (-not $StopAction) { $StopAction = { param($id) Stop-Process -Id $id -Force -ErrorAction Stop } }
    foreach ($u in @($info.Unconfirmed)) { [void]$failed.Add(($u.Pid.ToString() + ': ' + $u.Reason)) }
    foreach ($c in @($info.Confirmed)) {
        $chk = Test-W11CatProcessInstance -ProcessId $c.Pid -CreationUtc $c.CreationUtc -ExpectedExe '' -ExpectedName $c.Name -ProcessQuery $ProcessQuery
        if ($chk -eq 'gone') { [void]$stopped.Add([pscustomobject]@{ Pid = $c.Pid; Evidence = $c.Evidence; State = 'already-exited' }); continue }
        if ($chk -eq 'reused') { [void]$skipped.Add([pscustomobject]@{ Pid = $c.Pid; Exe = $c.Exe; Reason = 'pid now belongs to a different process instance (reused); not stopped' }); continue }
        if ($chk -eq 'unknown') { [void]$failed.Add(($c.Pid.ToString() + ': cannot re-verify process identity (process query failed); not stopped')); continue }
        try {
            & $StopAction $c.Pid
            [void]$pending.Add([pscustomobject]@{ Pid = $c.Pid; Name = $c.Name; CreationUtc = $c.CreationUtc; Exe = $c.Exe; Evidence = $c.Evidence })
        } catch { [void]$failed.Add(($c.Pid.ToString() + ': stop request failed: ' + $_.Exception.Message)) }
    }
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    foreach ($s in @($pending)) {
        $exited = $false
        $queryErr = ''
        while ($true) {
            $q = Invoke-W11CatProcessQuery -Filter ('ProcessId=' + $s.Pid) -ProcessQuery $ProcessQuery
            if (-not $q.Ok) { $queryErr = $q.Error; break }
            $cur = @($q.Processes | Where-Object { $_.ProcessId -eq $s.Pid }) | Select-Object -First 1
            $verdict = Get-W11CatProcessInstanceVerdict -Process $cur -ProcessId $s.Pid -CreationUtc $s.CreationUtc -ExpectedExe '' -ExpectedName $s.Name
            if ($verdict -eq 'gone' -or $verdict -eq 'reused') { $exited = $true; break }
            if ((Get-Date) -ge $deadline) { break }
            Start-Sleep -Milliseconds 100
        }
        if ($queryErr) {
            [void]$failed.Add(($s.Pid.ToString() + ': cannot confirm exit because process query failed: ' + $queryErr))
        } elseif ($exited) {
            [void]$stopped.Add([pscustomobject]@{ Pid = $s.Pid; Evidence = $s.Evidence; State = 'stopped' })
        } else {
            [void]$failed.Add(($s.Pid.ToString() + ': still alive after ' + $TimeoutMs + 'ms wait'))
        }
    }
    return [pscustomobject]@{ Stopped = @($stopped); Failed = @($failed); Skipped = @($skipped); EnumerationOk = $true; Error = '' }
}

# Pre-deployment gate for legacy PowerShell watchers: Ok=$false means the stop could not
# be confirmed and the installer MUST abort before touching installed files.
function Invoke-W11CatPreDeployLegacyWatcherStop {
    param(
        [Parameter(Mandatory)][string]$InstallDir,
        [int]$TimeoutMs = 3000,
        [scriptblock]$StopAction = $null,
        [scriptblock]$ProcessQuery = $null
    )
    $stop = Stop-W11CatLegacyWatchers -InstallDir $InstallDir -TimeoutMs $TimeoutMs -StopAction $StopAction -ProcessQuery $ProcessQuery
    $blocking = @($stop.Failed)
    return [pscustomobject]@{ Ok = ($blocking.Count -eq 0); Blocking = @($blocking); Stop = $stop }
}

# After Start-Process, waits until the NEW watcher proves it is the one running for this
# install: same pid alive, executable path matches (when readable), and watch.state in
# this install names that pid + our dll path + matching start time.
function Wait-W11CatWatcherReady {
    param([Parameter(Mandatory)][string]$InstallDir, [Parameter(Mandatory)][int]$ProcessId, [int]$TimeoutSeconds = 10, [scriptblock]$ProcessQuery = $null)
    $watcher = Join-Path $InstallDir 'w11cat-watch.exe'
    $dll = Join-Path $InstallDir 'w11cat.dll'
    $statePath = Join-Path $InstallDir 'watch.state'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastReason = 'watcher did not report ready'
    do {
        $q = Invoke-W11CatProcessQuery -Filter ('ProcessId=' + $ProcessId) -ProcessQuery $ProcessQuery
        if (-not $q.Ok) {
            $lastReason = ('process query failed: ' + $q.Error)
            Start-Sleep -Milliseconds 200
            continue
        }
        $p = @($q.Processes | Where-Object { $_.ProcessId -eq $ProcessId }) | Select-Object -First 1
        if (-not $p) { return [pscustomobject]@{ Ok = $false; Reason = 'watcher process exited during startup'; State = $null } }
        $exe = [string]$p.ExecutablePath
        if ($exe -and ((Resolve-SafeLocalPath -Path $exe) -ine $watcher)) {
            return [pscustomobject]@{ Ok = $false; Reason = ('unexpected executable path: ' + $exe); State = $null }
        }
        $state = Read-W11CatKeyValueFile -Path $statePath
        if ($state -and ($state['version'] -eq '1') -and ($state['pid'] -eq [string]$ProcessId) -and ([string]$state['dll']) -ieq $dll) {
            $startOk = $true
            if ($p.CreationDate -and $state['started_utc']) {
                $st = ConvertTo-W11CatUtc -Text $state['started_utc']
                if ($st) { if ([Math]::Abs(($p.CreationDate.ToUniversalTime() - $st).TotalSeconds) -gt 3) { $startOk = $false } }
            }
            if ($startOk) {
                return [pscustomobject]@{ Ok = $true; Reason = ''; State = $state; Exe = $exe; DllSha256 = [string]$state['dll_sha256'] }
            }
            $lastReason = 'watch.state start time does not match process'
        } elseif ($state -and ($state['pid'] -ne [string]$ProcessId)) {
            $lastReason = ('watch.state belongs to another pid (' + $state['pid'] + ')')
        }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    return [pscustomobject]@{ Ok = $false; Reason = $lastReason; State = $null }
}

function Compare-W11CatVersion {
    param(
        [Parameter(Mandatory=$true)][string]$A,
        [Parameter(Mandatory=$true)][string]$B
    )
    if ($A -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "invalid version: $A" }
    if ($B -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "invalid version: $B" }
    $pa = $A.Split('.') | ForEach-Object { [int]$_ }
    $pb = $B.Split('.') | ForEach-Object { [int]$_ }
    for ($i = 0; $i -lt 3; $i++) {
        if ($pa[$i] -lt $pb[$i]) { return -1 }
        if ($pa[$i] -gt $pb[$i]) { return 1 }
    }
    return 0
}

function Get-W11CatInstallTransition {
    param(
        [string]$InstalledVersion = '',
        [Parameter(Mandatory=$true)][string]$TargetVersion
    )
    if ($TargetVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') { throw "invalid target version: $TargetVersion" }
    if ([string]::IsNullOrWhiteSpace($InstalledVersion)) {
        return [pscustomobject]@{ Kind = 'Install'; Allowed = $true; Reason = 'no existing installation' }
    }
    if ($InstalledVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        return [pscustomobject]@{ Kind = 'Unknown'; Allowed = $true; Reason = 'existing installation has no comparable version' }
    }
    $cmp = Compare-W11CatVersion -A $TargetVersion -B $InstalledVersion
    if ($cmp -gt 0) {
        return [pscustomobject]@{ Kind = 'Upgrade'; Allowed = $true; Reason = ("upgrade " + $InstalledVersion + " -> " + $TargetVersion) }
    }
    if ($cmp -eq 0) {
        return [pscustomobject]@{ Kind = 'Reinstall'; Allowed = $true; Reason = ("same-version reinstall " + $TargetVersion) }
    }
    return [pscustomobject]@{ Kind = 'Downgrade'; Allowed = $false; Reason = ("downgrade " + $InstalledVersion + " -> " + $TargetVersion + " blocked by default") }
}
