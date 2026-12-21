<#
.SYNOPSIS
    Lists USB drives, checks an ISO, writes Windows installation media to a drive, and
    ejects it.
.DESCRIPTION
    The elevated USB worker. The media boots from the ISO's own Microsoft-signed UEFI
    files; a WIM over 4 GiB is split for FAT32. Request values are data, and a disk
    number alone never authorises a write: the drive's identity must still match what
    the user confirmed.

    Atlas Manager stages it in a protected media job folder (see Stage-App.ps1) and runs
    it elevated with -File. It writes lines for the app on standard output:
    ATLAS_PROGRESS with the stage and bytes done, ATLAS_ERROR with a typed failure
    reason, and ATLAS_RESULT with the outcome. A file named cancel in the job folder
    stops the job at the next checkpoint.
.PARAMETER RequestFile
    The request Atlas Manager writes in the job folder: the confirmed drive, the source
    ISO, the app and the Atlas package's supported builds.
.PARAMETER Operation
    List reports USB drives, marking those too small to write. Check reads the source
    ISO, without a drive, and reports the bytes a write copies, or that it's busy while
    another worker writes or ejects. Write erases the confirmed drive, writes and
    verifies the media, then ejects the drive. Eject ejects the confirmed drive again
    after Windows refused.
.NOTES
    Exit codes: 0 done, 1 failed or cancelled. The error is on standard error and in
    error.txt in the job folder.
#>
param(
    [Parameter(Mandatory=$true)][string]$RequestFile,
    [ValidateSet('List','Check','Write','Eject')][string]$Operation = 'List'
)
# This elevated worker must never autoload a module from an inherited user path.
$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules')
$ErrorActionPreference = 'Stop'
# The app reads stdout as UTF-8; volume labels and drive names are not ASCII-only.
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$ProgressPreference = 'SilentlyContinue'

# A typed reason the app turns into advice; the message goes to the log. The app
# reads a marker as the reason the job failed, so a caller that handles the failure
# itself, without ending the job, passes -Quiet.
function Fail([string]$Reason, [string]$Message, [switch]$Quiet) {
    if (-not $Quiet) { [Console]::Out.WriteLine("ATLAS_ERROR:$Reason") }
    throw $Message
}
. (Join-Path $PSScriptRoot 'Iso-Mount.ps1')

function Read-AtlasUsbRequest {
    param([string]$Path)
    # The app writes UTF-8 without a byte order mark; Get-Content would read it as ANSI.
    return ([IO.File]::ReadAllText($Path) | ConvertFrom-Json)
}

function Get-AtlasUsbIdentity {
    param($Disk, [switch]$IncludeVolumes)
    [pscustomobject]@{
        number = [int]$Disk.Number
        name = [string]$Disk.FriendlyName
        serial = ([string]$Disk.SerialNumber).Trim()
        uniqueId = ([string]$Disk.UniqueId).Trim()
        path = [string]$Disk.Path
        size = [long]$Disk.Size
        # Always an array, so the app reads one letter as a list too.
        letters = @(if ($IncludeVolumes) {
            Get-Partition -DiskNumber $Disk.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter } | ForEach-Object { [string]$_.DriveLetter }
        })
    }
}

# Every rule but the smallest size, so the list can show a drive too small to use.
function Test-AtlasUsbCandidate {
    param($Disk)
    return ($null -ne $Disk -and [string]$Disk.BusType -eq 'USB' -and
        -not $Disk.IsBoot -and -not $Disk.IsSystem -and -not $Disk.IsReadOnly -and
        -not $Disk.IsOffline -and $Disk.Size -gt 0 -and $Disk.Size -le 2TB -and
        -not [string]::IsNullOrWhiteSpace([string]$Disk.UniqueId) -and
        -not [string]::IsNullOrWhiteSpace([string]$Disk.Path))
}

function Test-AtlasUsbDisk {
    param($Disk)
    return ((Test-AtlasUsbCandidate $Disk) -and $Disk.Size -ge 8GB)
}

# The app carries the user's agreement to erase a drive only by these same parts
# of its identity (Drive::same_identity in src/services/usb.rs, which a test keeps
# in step). -Quiet leaves the marker out, as Fail does.
function Assert-AtlasUsbIdentity {
    param($Expected, [switch]$Quiet)
    if ($null -eq $Expected) { throw 'No USB drive was confirmed.' }
    # A missing disk is one that changed: it was removed or renumbered.
    $disk = Get-Disk -Number ([int]$Expected.number) -ErrorAction SilentlyContinue
    if (-not (Test-AtlasUsbDisk $disk)) { Fail 'drive-changed' 'The selected drive is not an eligible USB disk.' -Quiet:$Quiet }
    $actual = Get-AtlasUsbIdentity $disk
    foreach ($key in @('number','name','serial','uniqueId','path','size')) {
        if ([string]$actual.$key -cne [string]$Expected.$key) {
            Fail 'drive-changed' 'The USB drive changed. Select it again and confirm erasing it.' -Quiet:$Quiet
        }
    }
    return $disk
}

# Without a $Disk, as when checking an ISO before a drive is chosen, only the
# path rules apply.
function Assert-AtlasUsbPaths {
    param($Disk, [string[]]$Paths)
    foreach ($path in $Paths) {
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.FullName -notmatch '^[A-Za-z]:\\') { Fail 'source-location' 'Use a local source and working directory.' }
        # Reject links and mount points (LinkType Junction): the drive letter alone must
        # describe the backing disk. Other reparse points, such as OneDrive Files
        # On-Demand folders, keep their data on the same volume.
        $ancestor = $item
        while ($null -ne $ancestor) {
            if (($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -and @('SymbolicLink', 'Junction') -contains $ancestor.LinkType) { Fail 'source-location' 'Linked source or working paths are not supported.' }
            $ancestor = if ($ancestor -is [IO.FileInfo]) { $ancestor.Directory } else { $ancestor.Parent }
        }
        try { $partition = Get-Partition -DriveLetter $item.FullName.Substring(0,1) -ErrorAction Stop }
        catch {
            # Mapped network, optical and encrypted-container drives have no partition.
            # Any other lookup failure is not the user's to fix.
            if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { Fail 'source-location' 'The ISO, app or working files are on a drive with no local disk partition. Move them to a local folder first.' }
            throw
        }
        if ($null -ne $Disk -and $partition.DiskNumber -eq $Disk.Number) { Fail 'source-location' 'The USB contains the ISO, app or working files. Move them to another drive first.' }
    }
}

function Assert-AtlasUsbContinue {
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'cancel')) { throw [OperationCanceledException]::new('USB creation stopped.') }
}

function Write-AtlasUsbProgress {
    param([string]$Stage, [long]$Done=0, [long]$Total=0)
    # Straight to the console: a caller that captures output must not swallow it.
    [Console]::Out.WriteLine('ATLAS_PROGRESS:' + (@{ stage=$Stage; done=$Done; total=$Total } | ConvertTo-Json -Compress))
}

function Assert-AtlasUsbVolume {
    param($ExpectedDrive, $ExpectedVolume)
    $null = Assert-AtlasUsbIdentity $ExpectedDrive
    $volumeId = Get-AtlasUsbVolumeId "$($ExpectedVolume.DriveLetter):\"
    if ($volumeId -ine $ExpectedVolume.UniqueId) {
        throw 'The USB volume changed. Stop and select the drive again.'
    }
}

function Get-AtlasUsbVolumeId {
    param([string]$Root)
    if (-not ('AtlasUsbVolume' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class AtlasUsbVolume {
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 [return: MarshalAs(UnmanagedType.Bool)]
 static extern bool GetVolumeNameForVolumeMountPointW(string root, StringBuilder name, uint length);
 public static string Identity(string root) {
  var name = new StringBuilder(260);
  if(!GetVolumeNameForVolumeMountPointW(root,name,260)) throw new Win32Exception(Marshal.GetLastWin32Error());
  return name.ToString();
 }
}
'@
    }
    return [AtlasUsbVolume]::Identity($Root)
}

function Get-AtlasUsbTargetRoot {
    param($Volume)
    $root = [string]$Volume.UniqueId
    if ($root -notmatch '^\\\\\?\\Volume\{[0-9a-fA-F-]{36}\}\\$') {
        throw 'Windows did not provide a stable USB volume path.'
    }
    return $root
}

function Format-AtlasUsb {
    param($ExpectedDrive, [long]$Capacity)
    Assert-AtlasUsbContinue
    $disk = Assert-AtlasUsbIdentity $ExpectedDrive
    # Clear-Disk rejects an uninitialised (RAW) disk, such as one left by a
    # cancelled write or diskpart clean. Such a disk has nothing to clear.
    if ($disk.PartitionStyle -ne 'RAW') {
        Clear-Disk -InputObject $disk -RemoveData -RemoveOEM -Confirm:$false
        Assert-AtlasUsbContinue
        $disk = Assert-AtlasUsbIdentity $ExpectedDrive
    }
    # Clear-Disk leaves a fixed disk RAW, but removable media, as most USB flash
    # drives report themselves, keep their partition style, which Initialize-Disk refuses.
    if ($disk.PartitionStyle -eq 'GPT') {
        Set-Disk -InputObject $disk -PartitionStyle MBR
    }
    elseif ($disk.PartitionStyle -ne 'MBR') {
        Initialize-Disk -InputObject $disk -PartitionStyle MBR
    }
    Assert-AtlasUsbContinue
    $disk = Assert-AtlasUsbIdentity $ExpectedDrive
    $partition = New-Partition -InputObject $disk -Size $Capacity -AssignDriveLetter -IsActive
    Assert-AtlasUsbContinue
    $null = Assert-AtlasUsbIdentity $ExpectedDrive
    return ($partition | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'ATLAS' -Confirm:$false -Force)
}

function Get-AtlasUsbParentPath {
    param([string]$Path)
    # Split-Path removes the trailing separator from a volume GUID root.
    # Win32 requires it when opening the volume as a directory.
    return (Split-Path -Parent $Path).TrimEnd('\') + '\'
}

function Write-AtlasUsbFileBuffer {
    param($Stream, [byte[]]$Buffer, [int]$Count, [switch]$Flush, [switch]$ToUsb)
    try {
        if ($Flush) { $Stream.Flush($true) }
        else { $Stream.Write($Buffer, 0, $Count) }
    }
    catch {
        $cause = $_.Exception.GetBaseException()
        # ERROR_NO_SUCH_DEVICE, ERROR_MEDIA_CHANGED and ERROR_DEVICE_NOT_CONNECTED.
        if ($ToUsb -and $cause -is [IO.IOException] -and $cause.HResult -in @(0x800701B1, 0x80070456, 0x8007048F)) {
            Fail 'drive-unavailable' ('Windows lost access to the USB drive while writing (0x{0:X8}): {1}' -f $cause.HResult, $cause.Message)
        }
        throw
    }
}

function Copy-AtlasUsbFile {
    param([string]$Source,[string]$Destination,[switch]$ToUsb)
    $parent = Get-AtlasUsbParentPath $Destination
    [void][IO.Directory]::CreateDirectory($parent)
    $inputStream = [IO.File]::Open($Source,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        $outputStream = [IO.File]::Open($Destination,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {
            $buffer = New-Object byte[] (4MB)
            while (($read = $inputStream.Read($buffer,0,$buffer.Length)) -gt 0) {
                Assert-AtlasUsbContinue
                Write-AtlasUsbFileBuffer -Stream $outputStream -Buffer $buffer -Count $read -ToUsb:$ToUsb
            }
            Write-AtlasUsbFileBuffer -Stream $outputStream -Flush -ToUsb:$ToUsb
        } finally { $outputStream.Dispose() }
    } finally { $inputStream.Dispose() }
}

function Get-AtlasUsbDeviceHash {
    param([string]$Path)
    # Pages written a moment ago stay in the file cache, where an ordinary read would
    # find them. An unbuffered handle makes the file data come from the device.
    if (-not ('AtlasUsbDeviceReader' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public sealed class AtlasUsbDeviceReader : IDisposable {
 // Unbuffered reads need sector-aligned sizes and buffers; a page-aligned
 // allocation of whole megabytes satisfies both.
 public const int BufferSize = 4 * 1024 * 1024;
 [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
 static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
 [DllImport("kernel32.dll", SetLastError=true)]
 [return: MarshalAs(UnmanagedType.Bool)]
 static extern bool ReadFile(SafeFileHandle file, IntPtr buffer, int length, out int read, IntPtr overlapped);
 [DllImport("kernel32.dll", SetLastError=true)]
 static extern IntPtr VirtualAlloc(IntPtr address, UIntPtr size, uint type, uint protect);
 [DllImport("kernel32.dll", SetLastError=true)]
 [return: MarshalAs(UnmanagedType.Bool)]
 static extern bool VirtualFree(IntPtr address, UIntPtr size, uint type);
 readonly SafeFileHandle file;
 IntPtr buffer;
 public AtlasUsbDeviceReader(string path) {
  // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING, FILE_FLAG_NO_BUFFERING | FILE_FLAG_SEQUENTIAL_SCAN
  file = CreateFileW(path, 0x80000000, 1, IntPtr.Zero, 3, 0x20000000 | 0x08000000, IntPtr.Zero);
  if (file.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
  // MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE
  buffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)BufferSize, 0x3000, 0x04);
  if (buffer == IntPtr.Zero) { int error = Marshal.GetLastWin32Error(); file.Dispose(); throw new Win32Exception(error); }
 }
 public int Read(byte[] destination) {
  int read;
  if (!ReadFile(file, buffer, BufferSize, out read, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error());
  Marshal.Copy(buffer, destination, 0, read);
  return read;
 }
 public void Dispose() {
  // MEM_RELEASE
  if (buffer != IntPtr.Zero) { VirtualFree(buffer, UIntPtr.Zero, 0x8000); buffer = IntPtr.Zero; }
  file.Dispose();
 }
}
'@
    }
    $hasher = [Security.Cryptography.HashAlgorithm]::Create('SHA256')
    $reader = $null
    try {
        $reader = [AtlasUsbDeviceReader]::new($Path)
        $buffer = New-Object byte[] ([AtlasUsbDeviceReader]::BufferSize)
        while (($read = $reader.Read($buffer)) -gt 0) {
            Assert-AtlasUsbContinue
            [void]$hasher.TransformBlock($buffer, 0, $read, $null, 0)
        }
        [void]$hasher.TransformFinalBlock($buffer, 0, 0)
        return [BitConverter]::ToString($hasher.Hash).Replace('-', '')
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        $hasher.Dispose()
    }
}

function Test-AtlasUsbCopy {
    param($Files, [string]$Target, $ExpectedDrive, $ExpectedVolume, [long]$Total)
    $done = 0L
    foreach ($file in $Files) {
        Assert-AtlasUsbContinue
        Assert-AtlasUsbVolume $ExpectedDrive $ExpectedVolume
        $destination = Join-Path $Target $file.relative
        if ((Get-Item -LiteralPath $destination).Length -ne $file.bytes -or (Get-AtlasUsbDeviceHash $destination) -cne $file.hash) { throw "USB verification failed: $($file.relative)" }
        $done += $file.bytes
        Write-AtlasUsbProgress 'verify' $done $Total
    }
}

function Get-AtlasUsbEjectTarget {
    param($Disk)
    $devices = @(Get-CimInstance Win32_DiskDrive)
    $device = @($devices | Where-Object Index -eq $Disk.Number)
    if ($device.Count -ne 1) { throw 'The USB device could not be located.' }
    $target = [string]$device[0].PNPDeviceID
    # UAS disks are non-removable SCSI children. Eject their physical USB device,
    # never a root hub/controller or a parent shared with another disk.
    for ($depth=0; $depth -lt 6; $depth++) {
        if ($target -match '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}[^\\]*\\') { break }
        $target = [string](Get-PnpDeviceProperty -InstanceId $target -KeyName DEVPKEY_Device_Parent -ErrorAction Stop).Data
        if ([string]::IsNullOrWhiteSpace($target) -or $target -match '^USB\\ROOT_HUB|^PCI\\') { throw 'No removable USB parent was found.' }
    }
    if ($target -notmatch '^USB\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4}[^\\]*\\') { throw 'No removable USB parent was found.' }
    $service = [string](Get-PnpDeviceProperty -InstanceId $target -KeyName DEVPKEY_Device_Service -ErrorAction Stop).Data
    if ($service -match 'hub') { throw 'A USB hub cannot be ejected by this writer.' }
    foreach ($other in @($devices | Where-Object Index -ne $Disk.Number)) {
        $ancestor = [string]$other.PNPDeviceID
        for ($depth=0; $depth -lt 8 -and $ancestor; $depth++) {
            if ($ancestor -ieq $target) { throw 'Another disk shares this USB device. Use Windows to safely remove it.' }
            if ($ancestor -match '^USB\\ROOT_HUB|^PCI\\|^HTREE\\') { break }
            $ancestor = [string](Get-PnpDeviceProperty -InstanceId $ancestor -KeyName DEVPKEY_Device_Parent -ErrorAction Stop).Data
        }
    }
    return $target
}

function Get-AtlasUsbMediaInfo {
    param([string]$Root, [int[]]$SupportedBuilds)
    foreach ($required in @('sources\boot.wim','setup.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $required) -PathType Leaf)) { Fail 'iso-unsupported' 'The ISO is not Windows UEFI installation media.' }
    }
    $images = @('sources\install.wim','sources\install.esd' | ForEach-Object { Join-Path $Root $_ } | Where-Object { Test-Path -LiteralPath $_ })
    if ($images.Count -ne 1) { Fail 'iso-unsupported' 'Expected one install.wim or install.esd in the ISO.' }
    $architecture = $null
    foreach ($edition in @(Get-WindowsImage -ImagePath $images[0])) {
        $info = Get-WindowsImage -ImagePath $images[0] -Index $edition.ImageIndex
        # The package's supported builds decide, as for ISO creation; an empty list supports nothing.
        if ([int]$info.Architecture -notin @(9,12) -or $SupportedBuilds -notcontains ([version]$info.Version).Build -or $info.InstallationType -ne 'Client') {
            Fail 'iso-unsupported' "Unsupported Windows image $($info.Version), architecture $($info.Architecture). Use Windows 11 x64 or ARM64 installation media for a build this Atlas package supports."
        }
        if ($null -ne $architecture -and $architecture -ne [int]$info.Architecture) { Fail 'iso-unsupported' 'Mixed x64 and ARM64 installation images are not supported.' }
        $architecture = [int]$info.Architecture
    }
    if ($null -eq $architecture) { Fail 'iso-unsupported' 'The ISO contains no Windows installation images.' }
    $bootFile = if ($architecture -eq 12) { 'efi\boot\bootaa64.efi' } else { 'efi\boot\bootx64.efi' }
    if (-not (Test-Path -LiteralPath (Join-Path $Root $bootFile) -PathType Leaf)) { Fail 'iso-unsupported' "The ISO is missing its architecture's UEFI boot file: $bootFile" }
    return [pscustomobject]@{ imagePath=$images[0]; architecture=$architecture }
}

function Write-AtlasUsbDriveList {
    $drives = @(Get-Disk | Where-Object { Test-AtlasUsbCandidate $_ } | ForEach-Object {
        $identity = Get-AtlasUsbIdentity $_ -IncludeVolumes
        $identity | Add-Member -NotePropertyName tooSmall -NotePropertyValue (-not (Test-AtlasUsbDisk $_))
        $identity
    })
    Write-Output ('ATLAS_RESULT:' + (@{ drives=$drives } | ConvertTo-Json -Depth 5 -Compress))
}

# Mounts the ISO unless it already is. The result says whether this worker
# mounted it, so it dismounts only its own mount.
function Mount-AtlasUsbSource {
    param([string]$Source)
    $image = Get-AtlasIsoImage $Source -Quiet
    if ($image -and $image.Attached) { return [pscustomobject]@{ image=$image; owned=$false; source=$Source } }
    return [pscustomobject]@{ image=(Mount-AtlasIso $Source); owned=$true; source=$Source }
}

function Get-AtlasUsbSourceRoot {
    param($Mount)
    return (Get-AtlasIsoRoot -ImagePath $Mount.source -Disk $Mount.image -Owned:$Mount.owned)
}

# Where a large install image is split: the job folder while its drive has $Needed
# bytes free, otherwise a new folder on another internal drive, the ISO's own
# first. Returns nothing when no drive has the room.
function Find-AtlasUsbWorkFolder {
    param([long]$Needed, [string]$JobFolder, [string]$Source)
    if ((Get-Volume -DriveLetter $JobFolder.Substring(0,1)).SizeRemaining -ge $Needed) { return (Join-Path $JobFolder 'split') }
    $sourceDrive = $Source.Substring(0,1)
    $volumes = @(Get-Volume | Where-Object {
        $_.DriveLetter -and [string]$_.DriveType -eq 'Fixed' -and @('NTFS', 'ReFS') -contains $_.FileSystem -and $_.SizeRemaining -ge $Needed
    } | Sort-Object @{ Expression={ [string]$_.DriveLetter -ne $sourceDrive } }, @{ Expression='SizeRemaining'; Descending=$true })
    foreach ($volume in $volumes) {
        # No USB or virtual disk: an external disk can be the one about to be erased or
        # be unplugged mid-write, and a virtual disk can be stored on that disk.
        $disk = Get-Partition -DriveLetter $volume.DriveLetter -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue
        if ($null -ne $disk -and @('ATA', 'SATA', 'NVMe', 'SAS', 'RAID') -contains [string]$disk.BusType) {
            return ('{0}:\.atlas-usb-{1}' -f $volume.DriveLetter, [guid]::NewGuid().ToString('N'))
        }
    }
}

# A folder outside the protected job gets the job's protection: full control for
# SYSTEM (S-1-5-18) and Administrators (S-1-5-32-544) only, set as it's created, so
# nothing else can change the image parts before they're hashed and copied.
function New-AtlasUsbWorkFolder {
    param([string]$Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    [void][IO.Directory]::CreateDirectory($Path, $acl)
}

# Whether a folder is one New-AtlasUsbWorkFolder made: a real folder, closed to
# inherited rules and owned by Administrators, which only an elevated process can set.
function Test-AtlasUsbWorkFolder {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    return ($acl.AreAccessRulesProtected -and $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544')
}

# Holds a file open in a work folder. Windows refuses to rename or delete a folder
# with an open file in it, whatever the drive's root lets other accounts do.
function Lock-AtlasUsbWorkFolder {
    param([string]$Path)
    $lock = [IO.File]::Open((Join-Path $Path 'lock'), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    # Nothing can rename the folder from here, so check it's still the one just made.
    if (-not (Test-AtlasUsbWorkFolder $Path)) {
        $lock.Dispose()
        throw "The working folder was replaced: $Path"
    }
    return $lock
}

# Removes work folders that an earlier write left at the root of an internal drive,
# for example after a power cut. The caller holds the writer lock, so none is in use.
function Remove-AtlasUsbLeftover {
    param([string[]]$Roots = @(Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.DriveLetter -and [string]$_.DriveType -eq 'Fixed' } | ForEach-Object { "$($_.DriveLetter):\" }))
    foreach ($root in $Roots) {
        foreach ($item in @(Get-ChildItem -LiteralPath $root -Directory -Force -Filter '.atlas-usb-*' -ErrorAction SilentlyContinue)) {
            if ($item.Name -cnotmatch '^\.atlas-usb-[0-9a-f]{32}$') { continue }
            # A folder that can't be removed must not stop the check or the write.
            try {
                if (Test-AtlasUsbWorkFolder $item.FullName) { Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop }
            } catch { [Console]::Error.WriteLine("Cleanup required: $($item.FullName). $_") }
        }
    }
}

# The files a write copies from the mounted ISO at $Root, its install image, and
# where to split that image when it's too large. Refuses media the writer can't
# put on FAT32, and an image too large to split in the working space left.
function Get-AtlasUsbSourcePlan {
    param([string]$Root, [int[]]$SupportedBuilds, [string]$Source)
    $mediaInfo = Get-AtlasUsbMediaInfo $Root $SupportedBuilds
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | ForEach-Object {
        if (($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { Fail 'iso-unsupported' 'The ISO contains a linked file.' }
        [pscustomobject]@{ source=$_.FullName; relative=$_.FullName.Substring($Root.Length); bytes=$_.Length; hash=$null }
    })
    $large = @($files | Where-Object { $_.bytes -ge 4GB })
    foreach ($file in $large) { if ($file.source -ine $mediaInfo.imagePath) { Fail 'iso-unsupported' "This file exceeds the FAT32 limit: $($file.relative)" } }
    $workFolder = $null
    if ($large.Count -gt 0) {
        # The working WIM and its split parts, with room for an ESD export, which
        # comes out larger than its source.
        $needed = [long]$large[0].bytes * 3 + 2GB
        $workFolder = Find-AtlasUsbWorkFolder $needed $PSScriptRoot $Source
        if (-not $workFolder) { Fail 'working-space' 'There is not enough working space to prepare the Windows image.' }
    }
    return [pscustomobject]@{ imagePath=$mediaInfo.imagePath; files=$files; large=$large; workFolder=$workFolder }
}

# What a write would refuse about the source, found before a drive is chosen, so
# the app can say so before anything is erased.
function Invoke-AtlasUsbCheck {
    param($Request)
    Assert-AtlasUsbPaths $null @($Request.source,$RequestFile,$Request.app)
    $source = (Get-Item -LiteralPath $Request.source).FullName
    if ([IO.Path]::GetExtension($source) -ine '.iso') { Fail 'iso-unsupported' 'Select a Windows installation ISO.' }
    $mount = $null
    try {
        Assert-AtlasUsbContinue
        $mount = Mount-AtlasUsbSource $source
        $root = Get-AtlasUsbSourceRoot $mount
        Import-Module Dism
        # Before the space is counted, so a leftover can't make the check fail.
        Remove-AtlasUsbLeftover
        $plan = Get-AtlasUsbSourcePlan $root @($Request.supportedBuilds) $source
        # A split image's parts hold what the image does. An ESD exported to a WIM
        # comes out larger, so for one the write checks the fit again before erasing.
        $bytes = [long](($plan.files | Measure-Object bytes -Sum).Sum)
        Write-Output ('ATLAS_RESULT:' + (@{ checked=$true; bytes=$bytes } | ConvertTo-Json -Compress))
    } finally {
        if ($null -ne $mount -and $mount.owned) { Dismount-AtlasIso $source }
    }
}

# -Quiet when the failure doesn't end the job: a write ejects a drive it has
# already verified, which is ready whatever the eject finds.
function Invoke-AtlasUsbEject {
    param($Drive, [switch]$Quiet)
    if (-not ('AtlasUsbEject' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class AtlasUsbEject {
 [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode)] public static extern uint CM_Locate_DevNodeW(out uint node, string id, uint flags);
 [DllImport("cfgmgr32.dll", CharSet=CharSet.Unicode)] public static extern uint CM_Request_Device_EjectW(uint node, out uint veto, StringBuilder name, uint length, uint flags);
 public static void Eject(string id) {
  uint node, veto; var name = new StringBuilder(260);
  // Flags 0 is CM_LOCATE_DEVNODE_NORMAL; a result of 0 is CR_SUCCESS.
  uint result = CM_Locate_DevNodeW(out node, id, 0);
  if(result != 0) throw new InvalidOperationException("USB device could not be located: " + result);
  result = CM_Request_Device_EjectW(node, out veto, name, 260, 0);
  if(result != 0) throw new InvalidOperationException("USB ejection was blocked: " + result + ", veto " + veto);
 }
}
'@
    }
    # Windows refuses while something has a file on the drive open, such as a scan
    # of the files just written. That usually ends within seconds.
    for ($attempt = 1; ; $attempt++) {
        $disk = Assert-AtlasUsbIdentity $Drive -Quiet:$Quiet
        $device = Get-AtlasUsbEjectTarget $disk
        $null = Assert-AtlasUsbIdentity $Drive -Quiet:$Quiet
        try { [AtlasUsbEject]::Eject($device); return }
        catch {
            if ($attempt -ge 5) { throw }
            Start-Sleep -Seconds 2
        }
    }
}

function Invoke-AtlasUsbWorker {
    $request = Read-AtlasUsbRequest $RequestFile
    if ($Operation -eq 'List') { Write-AtlasUsbDriveList; return }
    if ($Operation -eq 'Check') { Invoke-AtlasUsbCheck $request; return }
    if ($Operation -eq 'Eject') {
        Invoke-AtlasUsbEject $request.drive
        Write-Output 'ATLAS_RESULT:{"ejected":true}'
        return
    }
    $disk = Assert-AtlasUsbIdentity $request.drive
    if ($request.eraseConfirmed -ne $true) { throw 'Erasing this USB drive has not been confirmed.' }
    Assert-AtlasUsbPaths $disk @($request.source,$RequestFile,$request.app)
    $source = (Get-Item -LiteralPath $request.source).FullName
    if ([IO.Path]::GetExtension($source) -ine '.iso') { Fail 'iso-unsupported' 'Select a Windows installation ISO.' }
    $sourceLock = [IO.File]::Open($source,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $mount = $null
    $scratch = Join-Path $PSScriptRoot 'split'
    $lock = $null
    try {
        Write-AtlasUsbProgress 'prepare'
        Assert-AtlasUsbContinue
        $mount = Mount-AtlasUsbSource $source
        $root = Get-AtlasUsbSourceRoot $mount
        Import-Module Dism
        Remove-AtlasUsbLeftover
        $plan = Get-AtlasUsbSourcePlan $root @($request.supportedBuilds) $source
        $images = @($plan.imagePath)
        $files = @($plan.files)
        $large = @($plan.large)
        if ($large.Count -gt 0) {
            if ($plan.workFolder -and $plan.workFolder -ne $scratch) {
                New-AtlasUsbWorkFolder $plan.workFolder
                # The cleanup below removes $scratch, so it changes only once the folder is locked.
                $lock = Lock-AtlasUsbWorkFolder $plan.workFolder
                $scratch = $plan.workFolder
                [Console]::Error.WriteLine("Not enough space beside the job, so the image is split in $scratch.")
            } else {
                [void][IO.Directory]::CreateDirectory($scratch)
            }
            $wim = $images[0]
            if ([IO.Path]::GetExtension($wim) -ieq '.esd') {
                $wim = Join-Path $scratch 'install.wim'
                $indexes = @(Get-WindowsImage -ImagePath $images[0] | ForEach-Object { [int]$_.ImageIndex })
                Export-AtlasWindowsImages -SourceImage $images[0] -DestinationImage $wim -Indexes $indexes -Checkpoint { Assert-AtlasUsbContinue }
            } else {
                # WIMGAPI's integrity-checked split can request write access to its input.
                # Work on our own writable copy, never on the mounted optical image.
                $wim = Join-Path $scratch 'install.wim'
                Copy-AtlasUsbFile $images[0] $wim
            }
            Assert-AtlasUsbContinue
            # 3800 MB parts stay under FAT32's 4 GB file limit.
            Split-WindowsImage -ImagePath $wim -SplitImagePath (Join-Path $scratch 'install.swm') -FileSize 3800 -CheckIntegrity | Out-Null
            $files = @($files | Where-Object { $_.source -ine $images[0] })
            $files += @(Get-ChildItem -LiteralPath $scratch -Filter '*.swm' -File | ForEach-Object {
                [pscustomobject]@{ source=$_.FullName; relative=('sources\'+$_.Name); bytes=$_.Length; hash=$null }
            })
        }
        # Windows formats FAT32 only up to 32 GB. 16 MB stays free for the partition
        # table and alignment.
        $capacity = [long]([math]::Floor([math]::Min(32000000000, $disk.Size - 16MB) / 1MB) * 1MB)
        $total = [long](($files | Measure-Object bytes -Sum).Sum)
        if ($total + 512MB -gt $capacity -or @($files | Where-Object { $_.bytes -ge 4GB }).Count -gt 0) { Fail 'does-not-fit' 'The prepared files do not fit the USB installation partition.' }
        # Hash the immutable source before erasing anything. Generated SWMs stay in the job for verification.
        $hashed = 0L
        foreach ($file in $files) {
            Assert-AtlasUsbContinue
            $file.hash = (Get-FileHash -LiteralPath $file.source -Algorithm SHA256).Hash
            $hashed += $file.bytes
            Write-AtlasUsbProgress 'prepare' $hashed $total
        }
        $files | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'manifest.json') -Encoding UTF8
        Assert-AtlasUsbContinue
        $disk = Assert-AtlasUsbIdentity $request.drive
        Assert-AtlasUsbPaths $disk @($source,$RequestFile,$request.app)
        Write-AtlasUsbProgress 'format'
        # Preserve the CIM disk identity across the destructive calls; never rescan and pick a replacement.
        $usbVolume = Format-AtlasUsb $request.drive $capacity
        if (-not $usbVolume.DriveLetter) { throw 'Windows did not assign the USB a drive letter.' }
        # A drive letter can be reassigned between validation and opening a file.
        # Open the confirmed volume itself so a replacement cannot receive writes.
        $target = Get-AtlasUsbTargetRoot $usbVolume
        $done = 0L
        foreach ($file in $files) {
            Assert-AtlasUsbContinue
            Assert-AtlasUsbVolume $request.drive $usbVolume
            Copy-AtlasUsbFile $file.source (Join-Path $target $file.relative) -ToUsb
            $done += $file.bytes
            Write-AtlasUsbProgress 'copy' $done $total
        }
        Test-AtlasUsbCopy $files $target $request.drive $usbVolume $total
        Assert-AtlasUsbVolume $request.drive $usbVolume
        # A verified drive is ready whether or not Windows lets it go, so a refused
        # eject is reported in the result and logged, never thrown.
        Write-AtlasUsbProgress 'eject'
        $ejected = $true
        try { Invoke-AtlasUsbEject $request.drive -Quiet }
        catch {
            $ejected = $false
            [Console]::Error.WriteLine("The USB drive is ready, but Windows didn't eject it: $_")
        }
        Write-Output ('ATLAS_RESULT:' + (@{ verified=$true; ejected=$ejected; driveLetter=[string]$usbVolume.DriveLetter; files=$files.Count } | ConvertTo-Json -Compress))
    } finally {
        if ($null -ne $mount -and $mount.owned) { Dismount-AtlasIso $source }
        $sourceLock.Dispose()
        # Remove only the split scratch folder; logs and manifest.json stay in the job.
        # A file still held open must not fail a verified write or replace the error
        # in flight: the app prunes old jobs later, and the next check or write
        # removes a folder left on another drive.
        if ($null -ne $lock) { $lock.Dispose() }
        if (Test-Path -LiteralPath $scratch) {
            try { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction Stop }
            catch { [Console]::Error.WriteLine("Cleanup required: $scratch. $_") }
        }
    }
}

$mutex = $null
$ownsMutex = $false
try {
    # Writing and ejecting change a drive, and a check mounts the ISO a write reads
    # and dismounts it after, so they take turns across every Atlas Manager window.
    # Listing reads only, and may overlap.
    if ($Operation -ne 'List') {
        $mutex = [Threading.Mutex]::new($false,'Global\AtlasOS.UsbWriter')
        try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    }
    if ($null -ne $mutex -and -not $ownsMutex) {
        if ($Operation -ne 'Check') { throw 'Another Atlas USB operation is running. Wait for it to finish.' }
        # Nothing was read; the app checks again once the write may be done.
        Write-Output 'ATLAS_RESULT:{"busy":true}'
    }
    else { Invoke-AtlasUsbWorker }
} catch {
    $_ | Out-String | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'error.txt') -Encoding UTF8
    Write-Error $_
    exit 1
} finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
}
