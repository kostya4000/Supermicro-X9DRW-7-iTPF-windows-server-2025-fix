#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Configures OpenCore on the Windows system ESP:
      * Timeout = 2 seconds;
      * AllowSetDefault = true;
      * RequestBootVarRouting = true;
      * puts OpenCore first and Windows Boot Manager ({bootmgr}) second
        in the UEFI firmware BootOrder.

.DESCRIPTION
    Run as Administrator from Windows (booted through OpenCore).
    OpenCore selects the first valid primary entry in the configured boot
    order. Timeout is set to 2 seconds so the default entry boots
    automatically; AllowSetDefault enables Ctrl+Enter in the picker;
    RequestBootVarRouting keeps OpenCore's own boot order variables so the
    chosen default survives Windows boots.

    UEFI firmware BootOrder is arranged as: OpenCore, Windows Boot Manager,
    then everything else.
#>
[CmdletBinding()]
param(
    [string]$OpenCoreGuid
)

$ErrorActionPreference = 'Stop'
$script:espMountDir = $null
$script:addedAccessPath = $false
$script:usedMountvol = $false

function Write-Step([string]$Message) { Write-Host "[*] $Message" -ForegroundColor Cyan }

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
    if (-not $esp) { throw ("EFI System Partition not found on system disk {0}" -f $systemDisk.Number) }
    return [pscustomobject]@{
        DiskNumber      = $systemDisk.Number
        PartitionNumber = $esp.PartitionNumber
        Disk            = $systemDisk
    }
}

function Mount-SystemEsp {
    param([object]$Esp)
    $systemRoot = $env:SystemDrive.TrimEnd('\') + '\'
    $mountDir = Join-Path $systemRoot ('OpenCoreCfg_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $mountDir -Force | Out-Null
    try {
        Add-PartitionAccessPath -DiskNumber $Esp.DiskNumber -PartitionNumber $Esp.PartitionNumber -AccessPath $mountDir -ErrorAction Stop
        $script:addedAccessPath = $true
    } catch {
        Remove-Item -LiteralPath $mountDir -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $mountDir -Force | Out-Null
        & mountvol.exe $mountDir /S | Out-Null
        if ($LASTEXITCODE -ne 0) { throw ("Failed to mount EFI System Partition: {0}" -f $_.Exception.Message) }
        $script:usedMountvol = $true
    }
    if (-not (Test-Path -LiteralPath (Join-Path $mountDir 'EFI\OC\config.plist'))) {
        throw 'EFI\OC\config.plist not found on the system ESP.'
    }
    return $mountDir
}

function Dismount-SystemEsp {
    param([object]$Esp, [string]$MountDir, [bool]$AddedAccessPath, [bool]$UsedMountvol)
    if ($AddedAccessPath) {
        try {
            Remove-PartitionAccessPath -DiskNumber $Esp.DiskNumber -PartitionNumber $Esp.PartitionNumber -AccessPath $MountDir -ErrorAction SilentlyContinue
        } catch { }
    }
    if ($UsedMountvol) { & mountvol.exe $MountDir /D | Out-Null }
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
    if ($code -ne 0) { throw ("bcdedit {0} failed ({1}): {2}" -f ($BcdArgs -join ' '), $code, $text) }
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

function Set-PlistDictValue {
    param(
        [System.Xml.XmlDocument]$Doc,
        [System.Xml.XmlNode]$Dict,
        [string]$Key,
        [ValidateSet('integer', 'true')][string]$Type,
        [string]$Text = ''
    )
    $child = $Dict.FirstChild
    while ($null -ne $child) {
        if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element -and $child.Name -eq 'key' -and $child.InnerText -eq $Key) {
            $value = $child.NextSibling
            while ($null -ne $value -and $value.NodeType -ne [System.Xml.XmlNodeType]::Element) { $value = $value.NextSibling }
            if ($null -eq $value) { throw ("No value node after key {0}" -f $Key) }
            if ($Type -eq 'true') {
                $newNode = $Doc.CreateElement('true')
                $value.ParentNode.ReplaceChild($newNode, $value) | Out-Null
            } else {
                if ($value.Name -ne 'integer') {
                    $newNode = $Doc.CreateElement('integer')
                    $value.ParentNode.ReplaceChild($newNode, $value) | Out-Null
                    $value = $newNode
                }
                $value.InnerText = $Text
            }
            return
        }
        $child = $child.NextSibling
    }
    throw ("Key {0} not found in plist" -f $Key)
}

function Get-PlistDict {
    param([System.Xml.XmlNode]$Parent, [string]$Key)
    $child = $Parent.FirstChild
    while ($null -ne $child) {
        if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element -and $child.Name -eq 'key' -and $child.InnerText -eq $Key) {
            $value = $child.NextSibling
            while ($null -ne $value -and $value.NodeType -ne [System.Xml.XmlNodeType]::Element) { $value = $value.NextSibling }
            if ($null -eq $value -or $value.Name -ne 'dict') { throw ("Key {0} is not a dict" -f $Key) }
            return $value
        }
        $child = $child.NextSibling
    }
    throw ("Key {0} not found in plist" -f $Key)
}

try {
    Write-Step 'Locating system ESP...'
    $esp = Get-SystemEsp
    $script:espMountDir = Mount-SystemEsp -Esp $esp
    Write-Step ("ESP mounted at {0}" -f $script:espMountDir)

    $cfgPath = Join-Path $script:espMountDir 'EFI\OC\config.plist'
    $backupPath = $cfgPath + '.bak'
    if (-not (Test-Path -LiteralPath $backupPath)) {
        Copy-Item -LiteralPath $cfgPath -Destination $backupPath -Force
    }
    Write-Host ("    Backup: {0}" -f $backupPath)

    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($cfgPath)
    $rootDict = $doc.SelectSingleNode('/plist/dict')
    if ($null -eq $rootDict) { throw 'Invalid OpenCore config.plist: no root dict' }

    $misc = Get-PlistDict $rootDict 'Misc'
    $boot = Get-PlistDict $misc 'Boot'
    $security = Get-PlistDict $misc 'Security'
    $uefi = Get-PlistDict $rootDict 'UEFI'
    $quirks = Get-PlistDict $uefi 'Quirks'

    Set-PlistDictValue -Doc $doc -Dict $boot -Key 'Timeout' -Type 'integer' -Text '2'
    Set-PlistDictValue -Doc $doc -Dict $boot -Key 'ShowPicker' -Type 'true'
    Set-PlistDictValue -Doc $doc -Dict $security -Key 'AllowSetDefault' -Type 'true'
    Set-PlistDictValue -Doc $doc -Dict $quirks -Key 'RequestBootVarRouting' -Type 'true'

    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $settings.Indent = $false
    $writer = [System.Xml.XmlWriter]::Create($cfgPath, $settings)
    try { $doc.Save($writer) } finally { $writer.Close() }
    Write-Host '    config.plist: Timeout=2, ShowPicker=true, AllowSetDefault=true, RequestBootVarRouting=true'

    # Make working Windows Boot Manager ({bootmgr}) the first non-OpenCore boot option.
    Write-Step 'Reordering UEFI BootOrder (OpenCore, Windows Boot Manager, rest)...'
    $entries = @(Get-FirmwareEntries)
    if ($OpenCoreGuid) {
        $openCore = [pscustomobject]@{ Guid = $OpenCoreGuid; Raw = '' }
    } else {
        $openCore = $entries |
            Where-Object {
                $_.Guid -ne '{bootmgr}' -and $_.Guid -ne '{fwbootmgr}' -and
                $_.Raw -match '(?i)\\EFI\\BOOT\\BOOTX64\.EFI'
            } |
            Select-Object -First 1
        if (-not $openCore) {
            $openCore = $entries |
                Where-Object {
                    $_.Guid -ne '{bootmgr}' -and $_.Guid -ne '{fwbootmgr}' -and
                    $_.Raw -match '(?im)^\S+\s+OpenCore\s*$'
                } |
                Select-Object -First 1
        }
    }
    if (-not $openCore) {
        throw ("OpenCore firmware entry not found in bcdedit /enum firmware. Raw output:`n{0}" -f $script:firmwareRaw)
    }

    Invoke-Bcd /set '{fwbootmgr}' displayorder '{bootmgr}' /addfirst | Out-Null
    Invoke-Bcd /set '{fwbootmgr}' displayorder $openCore.Guid /addfirst | Out-Null

    $final = Invoke-Bcd /enum firmware
    Write-Host ''
    Write-Host ("OpenCore entry: {0}" -f $openCore.Guid)
    Write-Host ("OpenCore config: {0}" -f $cfgPath)
    Write-Host ''
    Write-Host $final
    Write-Step 'Done.'
    Write-Host ''
    Write-Host 'Next boot:'
    Write-Host '  1) Unplug the OpenCore USB stick if it is still connected.'
    Write-Host '     It can show up as a second (Windows Setup) boot entry.'
    Write-Host '  2) Immediately press an arrow key to stop the 2-second countdown.'
    Write-Host '  3) Select the Windows entry that actually boots and press Ctrl+Enter.'
    Write-Host '     Alternative if Ctrl is not detected: hold = and press Enter.'
    Write-Host '  OpenCore will remember that entry; future boots wait 2 seconds and auto-boot it.'
} finally {
    if ($script:espMountDir) {
        Dismount-SystemEsp -Esp $esp -MountDir $script:espMountDir -AddedAccessPath $script:addedAccessPath -UsedMountvol $script:usedMountvol
    }
}
