#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Finds the OpenCore USB drive and the Windows EFI System Partition,
    copies OpenCore + patched ACPI tables to the system disk, and creates
    a firmware boot entry "OpenCore" placed first in BootOrder.

.DESCRIPTION
    Run from Windows (opened through the OpenCore USB while still on the
    stick). The script:
      1. locates a mounted drive containing EFI\OC\OpenCore.efi,
         EFI\OC\ACPI\DSDT.aml and EFI\BOOT\BOOTX64.EFI (prefers removable);
      2. locates the EFI System Partition on the Windows system disk;
      3. mounts it to a temporary folder, copies EFI\OC and replaces
         EFI\BOOT\BOOTX64.EFI (Windows bootmgfw.efi and BCD are untouched);
      4. creates/reuses a UEFI boot entry "OpenCore" pointing to
         \EFI\BOOT\BOOTX64.EFI and puts it first in firmware BootOrder.

    Run as Administrator. No third-party tools are required.
#>
[CmdletBinding()]
param(
    [string]$SourceDrive
)

$ErrorActionPreference = 'Stop'
$script:espMountDir = $null
$script:addedAccessPath = $false
$script:usedMountvol = $false

function Write-Step([string]$Message) {
    Write-Host "[*] $Message" -ForegroundColor Cyan
}

function Test-OpenCoreRoot([string]$Root) {
    if ([string]::IsNullOrWhiteSpace($Root)) { return $false }
    $base = $Root.TrimEnd('\') + '\'
    $required = @(
        'EFI\OC\OpenCore.efi',
        'EFI\OC\config.plist',
        'EFI\OC\ACPI\DSDT.aml',
        'EFI\OC\ACPI\SSDT-CpuPm.aml',
        'EFI\BOOT\BOOTX64.EFI'
    )
    foreach ($rel in $required) {
        if (-not (Test-Path -LiteralPath ($base + $rel))) { return $false }
    }
    return $true
}

function Find-OpenCoreSource {
    param([string]$RequestedDrive)

    if ($RequestedDrive) {
        $root = $RequestedDrive.TrimEnd('\') + '\'
        if (-not (Test-OpenCoreRoot $root)) {
            throw "OpenCore payload not found on $root"
        }
        return $root
    }

    $candidates = @()
    $volumes = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=2 OR DriveType=3'
    foreach ($volume in $volumes) {
        if ($volume.DeviceID -eq $env:SystemDrive) { continue }
        $root = $volume.DeviceID + '\'
        if (Test-OpenCoreRoot $root) {
            $hasBocore = Test-Path -LiteralPath ($root + 'BOCORE')
            $candidates += [pscustomobject]@{
                Root      = $root
                DriveType = [int]$volume.DriveType
                Label     = [string]$volume.VolumeName
                HasBocore = $hasBocore
            }
        }
    }

    if ($candidates.Count -eq 0) {
        throw 'No drive with OpenCore payload found. Insert the OpenCore USB and retry.'
    }

    $chosen = @($candidates | Where-Object { $_.DriveType -eq 2 -and $_.HasBocore }) | Select-Object -First 1
    if (-not $chosen) {
        $chosen = @($candidates | Where-Object { $_.DriveType -eq 2 }) | Select-Object -First 1
    }
    if (-not $chosen) {
        $chosen = @($candidates | Where-Object { $_.HasBocore }) | Select-Object -First 1
    }
    if (-not $chosen) {
        $chosen = $candidates | Select-Object -First 1
    }

    if ($candidates.Count -gt 1) {
        Write-Host 'Multiple OpenCore payload drives found; selected:'
        $candidates | ForEach-Object {
            Write-Host ("    {0}  label={1} type={2}" -f $_.Root, $_.Label, $_.DriveType)
        }
    }
    Write-Step ("Using OpenCore source: {0}" -f $chosen.Root)
    return $chosen.Root
}

function Get-SystemEsp {
    $systemLetter = $env:SystemDrive.TrimEnd(':')
    $systemPartition = Get-Partition -DriveLetter $systemLetter -ErrorAction Stop
    $systemDisk = $systemPartition | Get-Disk -ErrorAction Stop
    $esp = Get-Partition -DiskNumber $systemDisk.Number |
        Where-Object {
            $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -or
            $_.Type -eq 'System'
        } |
        Select-Object -First 1

    if (-not $esp) {
        throw ("EFI System Partition not found on system disk {0}" -f $systemDisk.Number)
    }

    return [pscustomobject]@{
        DiskNumber      = $systemDisk.Number
        PartitionNumber = $esp.PartitionNumber
        Disk            = $systemDisk
        Partition       = $esp
    }
}

function Mount-SystemEsp {
    param([object]$Esp)

    $systemRoot = $env:SystemDrive.TrimEnd('\') + '\'
    $mountDir = Join-Path $systemRoot ('OpenCoreEsp_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $mountDir -Force | Out-Null

    try {
        Add-PartitionAccessPath -DiskNumber $Esp.DiskNumber -PartitionNumber $Esp.PartitionNumber -AccessPath $mountDir -ErrorAction Stop
        $script:addedAccessPath = $true
    } catch {
        # Fallback for systems where Add-PartitionAccessPath cannot mount ESP to a folder.
        Remove-Item -LiteralPath $mountDir -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $mountDir -Force | Out-Null
        & mountvol.exe $mountDir /S | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item -LiteralPath $mountDir -Force -ErrorAction SilentlyContinue
            throw ("Failed to mount EFI System Partition: {0}" -f $_.Exception.Message)
        }
        $script:usedMountvol = $true
    }

    if (-not (Test-Path -LiteralPath (Join-Path $mountDir 'EFI\Microsoft\Boot\BCD')) -or
        -not (Test-Path -LiteralPath (Join-Path $mountDir 'EFI\Microsoft\Boot\bootmgfw.efi'))) {
        throw 'Mounted partition does not look like the Windows EFI System Partition.'
    }
    return $mountDir
}

function Dismount-SystemEsp {
    param(
        [object]$Esp,
        [string]$MountDir,
        [bool]$AddedAccessPath,
        [bool]$UsedMountvol
    )
    if ($AddedAccessPath) {
        try {
            Remove-PartitionAccessPath -DiskNumber $Esp.DiskNumber -PartitionNumber $Esp.PartitionNumber -AccessPath $MountDir -ErrorAction SilentlyContinue
        } catch { }
    }
    if ($UsedMountvol) {
        & mountvol.exe $MountDir /D | Out-Null
    }
    if ($MountDir -and (Test-Path -LiteralPath $MountDir)) {
        Remove-Item -LiteralPath $MountDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-Bcd {
    [CmdletBinding()]
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$BcdArgs)
    $output = & bcdedit.exe @BcdArgs 2>&1
    $code = $LASTEXITCODE
    $text = (($output | Out-String).Trim())
    if ($code -ne 0) {
        throw ("bcdedit {0} failed ({1}): {2}" -f ($BcdArgs -join ' '), $code, $text)
    }
    return $text
}

function Get-FirmwareEntries {
    # Parse bcdedit /enum firmware independently of localized field names.
    # Each firmware entry starts after a "-----" line with its identifier line.
    $raw = Invoke-Bcd /enum firmware
    $script:firmwareRaw = $raw
    $entries = @()
    $current = $null
    $expectIdentifier = $false
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^-{3,}\s*$') {
            $expectIdentifier = $true
            $current = $null
            continue
        }
        if ($expectIdentifier) {
            if ($line.Trim() -eq '') { continue }
            $m = [regex]::Match(
                $line,
                '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}'
            )
            if ($m.Success) {
                $current = [pscustomobject]@{
                    Guid = $m.Value
                    Raw  = $line
                }
                $entries += $current
            }
            $expectIdentifier = $false
            continue
        }
        if ($null -ne $current) {
            $current.Raw = $current.Raw + "`n" + $line
        }
    }
    return $entries
}

try {
    Write-Step 'Searching for OpenCore USB payload...'
    $sourceRoot = Find-OpenCoreSource -RequestedDrive $SourceDrive

    Write-Step 'Searching for EFI System Partition on system disk...'
    $esp = Get-SystemEsp
    Write-Step ("System disk: {0}, ESP partition: {1}" -f $esp.Disk.FriendlyName, $esp.PartitionNumber)

    $script:espMountDir = Mount-SystemEsp -Esp $esp
    Write-Step ("Mounted ESP at {0}" -f $script:espMountDir)

    $sourceOc = Join-Path $sourceRoot 'EFI\OC'
    $targetOc = Join-Path $script:espMountDir 'EFI\OC'
    New-Item -ItemType Directory -Path $targetOc -Force | Out-Null
    Copy-Item -Path (Join-Path $sourceOc '*') -Destination $targetOc -Recurse -Force

    $targetBootDir = Join-Path $script:espMountDir 'EFI\BOOT'
    New-Item -ItemType Directory -Path $targetBootDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'EFI\BOOT\BOOTX64.EFI') -Destination (Join-Path $targetBootDir 'BOOTX64.EFI') -Force

    if (-not (Test-OpenCoreRoot $script:espMountDir)) {
        throw 'Verification failed: OpenCore files were not copied to the ESP.'
    }
    Write-Step 'OpenCore and patched ACPI tables copied to the system ESP.'

    $dsdtHash = (Get-FileHash -LiteralPath (Join-Path $targetOc 'ACPI\DSDT.aml') -Algorithm SHA256).Hash
    Write-Host ("    DSDT.aml SHA256: {0}" -f $dsdtHash)
    Write-Host '    Windows bootmgfw.efi and BCD were left untouched.'

    Write-Step 'Creating/updating UEFI firmware boot entry...'
    $entries = @(Get-FirmwareEntries)
    $existing = $entries |
        Where-Object {
            $_.Guid -ne '{bootmgr}' -and $_.Guid -ne '{fwbootmgr}' -and
            $_.Raw -match '(?i)\\EFI\\BOOT\\BOOTX64\.EFI'
        } |
        Select-Object -First 1
    if (-not $existing) {
        $existing = $entries |
            Where-Object {
                $_.Guid -ne '{bootmgr}' -and $_.Guid -ne '{fwbootmgr}' -and
                $_.Raw -match '(?im)^\S+\s+OpenCore\s*$'
            } |
            Select-Object -First 1
    }

    if ($existing) {
        $guid = $existing.Guid
        Write-Step ("Reusing existing OpenCore entry: {0}" -f $guid)
    } else {
        $copyOutput = Invoke-Bcd /copy '{bootmgr}' /d 'OpenCore'
        if ($copyOutput -match '(\{[0-9a-fA-F\-]{36}\})') {
            $guid = $Matches[1]
        } else {
            throw ("Could not parse GUID from bcdedit output: {0}" -f $copyOutput)
        }
        Write-Step ("Created OpenCore entry: {0}" -f $guid)
    }

    Invoke-Bcd /set $guid path '\EFI\BOOT\BOOTX64.EFI' | Out-Null
    Invoke-Bcd /set '{fwbootmgr}' displayorder $guid /addfirst | Out-Null

    $verify = Get-FirmwareEntries | Where-Object { $_.Guid -eq $guid } | Select-Object -First 1
    if (-not $verify) {
        throw ("OpenCore entry {0} not found after bcdedit update. Raw output:`n{1}" -f $guid, $script:firmwareRaw)
    }
    $device = [regex]::Match($verify.Raw, '(?im)^\S+\s+(partition=\S+)\s*$').Groups[1].Value
    $path = [regex]::Match($verify.Raw, '(?im)^\S+\s+(\\EFI\\\S+)\s*$').Groups[1].Value
    Write-Host ''
    Write-Host ("OpenCore UEFI entry : {0}" -f $guid)
    Write-Host ("Device              : {0}" -f $device)
    Write-Host ("Path                : {0}" -f $path)
    Write-Host ''
    Write-Step 'Done. Reboot, keep Secure Boot disabled, and boot from the OpenCore entry.'
} finally {
    if ($script:espMountDir) {
        Dismount-SystemEsp -Esp $esp -MountDir $script:espMountDir -AddedAccessPath $script:addedAccessPath -UsedMountvol $script:usedMountvol
    }
}
