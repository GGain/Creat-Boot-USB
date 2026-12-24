#Requires -Version 5.1
# SPDX-License-Identifier: MIT
# See LICENSE in this folder for the full license text.
<#
    Tạo USB khởi động từ ISO hybrid (raw/DD), Windows Setup hoặc WinPE.
    Các chế độ Windows dùng một phân vùng FAT32 và xác minh SHA-256 từng file.
#>

$ErrorActionPreference = 'Stop'

function Get-MediaDescription {
    param($Disk, $Device, $PhysicalDisks)

    $matched = @($PhysicalDisks | Where-Object {
        ($Disk.UniqueId -and $_.UniqueId -eq $Disk.UniqueId) -or
        ($Disk.SerialNumber -and $_.SerialNumber -and
         $_.SerialNumber.Trim() -eq $Disk.SerialNumber.Trim() -and $_.BusType -eq $Disk.BusType)
    })
    $physical = if ($matched.Count -eq 1) { $matched[0] }

    # A PnP vendor token may identify the bus or bridge, not the drive maker.
    $genericManufacturer = '^(?:\(?Standard disk drives?\)?|Generic(?: .*)?|Unknown|Unspecified|NVMe|ATA|SATA|SCSI|SAS|USB(?:STOR)?|MMC|SD|RAID|N/A|-)$'
    $manufacturer = @($physical.Manufacturer, $Disk.Manufacturer, $Device.Manufacturer) |
        ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -and $_ -notmatch $genericManufacturer } |
        Select-Object -First 1
    if (-not $manufacturer) {
        $brandPrefix = '^(SK hynix|Western Digital|Samsung|Toshiba|Seagate|Kingston|Crucial|SanDisk|Micron|Kioxia|Innostor|Solidigm|ADATA|TEAMGROUP|TEAM)(?=\s|$)'
        $model = if ($Device.Model) { $Device.Model } else { $Disk.FriendlyName }
        $manufacturer = if (([string]$model).Trim() -match $brandPrefix) { $Matches[1] } else { '-' }
    }

    $mediaType = [string]$physical.MediaType
    if (-not $mediaType) { $mediaType = 'Chưa rõ' }

    $reportsRemovable = $Device.MediaType -eq 'Removable Media'
    $removableMedia = if ($reportsRemovable) { 'Có' }
        elseif ($Device.MediaType -eq 'Fixed hard disk media') { 'Không' }
        else { 'Chưa rõ' }

    # The confirmation policy uses more evidence than the displayed media type.
    $usbFlashForConfirmation = $Disk.BusType -eq 'USB' -and $reportsRemovable -and
        $Device.Capabilities -contains 7 -and $mediaType -notin @('HDD', 'SCM') -and
        $Device.Model -notmatch '\b(?:HDD|SSD|NVMe|SATA)\b'

    [pscustomobject]@{
        Manufacturer = $manufacturer
        MediaType = $mediaType
        RemovableMedia = $removableMedia
        ExtraConfirmation = -not $usbFlashForConfirmation
    }
}

function Select-IsoFile {
    Write-Host 'Nhập đường dẫn file ISO hoặc nhấn Enter để mở hộp thoại chọn file.'
    $path = Read-Host 'File ISO (Q = thoát)'
    if ($path -eq 'Q') { return }
    if ([string]::IsNullOrWhiteSpace($path)) {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        try {
            $dialog.Title = 'Chọn file ISO cần ghi'
            $dialog.Filter = 'ISO images (*.iso)|*.iso'
            $dialog.CheckFileExists = $true
            $dialog.Multiselect = $false
            if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
            $path = $dialog.FileName
        } finally { $dialog.Dispose() }
    }

    $item = Get-Item -LiteralPath $path.Trim().Trim('"')
    if ($item.PSIsContainer -or $item.Extension -ne '.iso' -or $item.Length -le 0) {
        throw 'Hãy chọn một file ISO hợp lệ.'
    }
    return $item
}

function Get-FileDiskNumbers {
    param([string]$Path)

    # FilePath recognizes drive letters and mounted local-volume folders.
    $volume = Get-Volume -FilePath $Path -ErrorAction SilentlyContinue
    if ($volume) {
        $partitions = @(Get-Partition -Volume $volume -ErrorAction Stop)
        if ($partitions.Count) { return @($partitions.DiskNumber) }
    }
    throw "Không xác định được ổ đĩa vật lý chứa file '$Path'. Hãy dùng file trên ổ đĩa cục bộ được Windows nhận diện."
}

function Assert-TargetDisk {
    param($Selected, [switch]$CheckOriginalId, [switch]$RequireEmpty)

    $disk = Get-Disk -Number $Selected.Number
    $device = Get-CimInstance Win32_DiskDrive -Filter "Index = $($Selected.Number)"
    if (-not $device -or $device.PNPDeviceID -ne $Selected.InstanceId -or
        $disk.Size -ne $Selected.SizeBytes -or $disk.BusType -ne $Selected.BusType -or
        $disk.FriendlyName -ne $Selected.DiskName -or $disk.SerialNumber -ne $Selected.Serial -or
        $disk.LogicalSectorSize -ne $Selected.SectorSize -or
        $disk.IsBoot -or $disk.IsSystem -or $disk.IsOffline -or $disk.IsReadOnly) {
        throw 'Ổ đĩa đã thay đổi hoặc không còn an toàn để ghi. Đã dừng.'
    }
    if ($CheckOriginalId -and $disk.UniqueId -ne $Selected.UniqueId) {
        throw 'Mã định danh ổ đĩa đã thay đổi. Đã dừng.'
    }
    if ($RequireEmpty -and $disk.NumberOfPartitions -ne 0) {
        throw 'Ổ đĩa vẫn còn phân vùng. Đã dừng để tránh ghi đè ngoài dự kiến.'
    }
    return $disk
}

function Read-ExactBytes {
    param([System.IO.Stream]$Stream, [byte[]]$Buffer, [int]$Count)

    $offset = 0
    while ($offset -lt $Count) {
        $read = $Stream.Read($Buffer, $offset, $Count - $offset)
        if ($read -le 0) { throw 'Dữ liệu kết thúc trước kích thước dự kiến.' }
        $offset += $read
    }
}

function Show-TransferProgress {
    param([string]$Activity, [long]$Completed, [long]$Total)

    $percent = [Math]::Min(100.0, [Math]::Floor(100.0 * $Completed / $Total))
    $status = '{0:N2} / {1:N2} GiB ({2}%)' -f ($Completed / 1GB), ($Total / 1GB), $percent
    Write-Progress -Activity $Activity -Status $status -PercentComplete $percent
}

function Write-AndVerifyIso {
    param([System.IO.FileStream]$Source, [System.IO.FileStream]$Target,
          [long]$DiskSize, [int]$SectorSize, [string]$SourceHash)

    $isoLength = $Source.Length
    $padding = ($SectorSize - ($isoLength % $SectorSize)) % $SectorSize
    if ($isoLength + $padding -gt $DiskSize) { throw 'Ổ đĩa không đủ dung lượng.' }
    $buffer = New-Object byte[] (4MB)

    # Remove a stale backup GPT at the physical end before copying the image.
    $tailLength = [int][Math]::Min([long]1MB, $DiskSize)
    $tailLength -= $tailLength % $SectorSize
    if ($tailLength -gt 0) {
        $null = $Target.Seek($DiskSize - $tailLength, [System.IO.SeekOrigin]::Begin)
        $Target.Write((New-Object byte[] $tailLength), 0, $tailLength)
        $Target.Flush($true)
    }
    $null = $Target.Seek(0, [System.IO.SeekOrigin]::Begin)
    $null = $Source.Seek(0, [System.IO.SeekOrigin]::Begin)

    [long]$written = 0
    $lastPercent = 0
    try {
        Show-TransferProgress -Activity 'Ghi ISO trực tiếp (DD)' -Completed 0 -Total $isoLength
        while ($written -lt $isoLength) {
            $count = [int][Math]::Min([long]$buffer.Length, $isoLength - $written)
            Read-ExactBytes -Stream $Source -Buffer $buffer -Count $count
            $writeCount = $count + (($SectorSize - ($count % $SectorSize)) % $SectorSize)
            if ($writeCount -gt $count) { [Array]::Clear($buffer, $count, $writeCount - $count) }
            $Target.Write($buffer, 0, $writeCount)
            $written += $count
            $percent = [Math]::Floor(100.0 * $written / $isoLength)
            if ($percent -ne $lastPercent) {
                Show-TransferProgress -Activity 'Ghi ISO trực tiếp (DD)' -Completed $written -Total $isoLength
                $lastPercent = $percent
            }
        }
        $Target.Flush($true)
    } finally { Write-Progress -Activity 'Ghi ISO trực tiếp (DD)' -Completed }

    Write-Host 'Đã ghi xong. Đang đọc lại toàn bộ ảnh ISO trên ổ đích...'
    $null = $Target.Seek(0, [System.IO.SeekOrigin]::Begin)
    $hasher = [System.Security.Cryptography.SHA256]::Create()
    [long]$verified = 0
    $lastPercent = -1
    try {
        while ($verified -lt $isoLength) {
            $count = [int][Math]::Min([long]$buffer.Length, $isoLength - $verified)
            $readCount = $count + (($SectorSize - ($count % $SectorSize)) % $SectorSize)
            Read-ExactBytes -Stream $Target -Buffer $buffer -Count $readCount
            $null = $hasher.TransformBlock($buffer, 0, $count, $buffer, 0)
            $verified += $count
            $percent = [Math]::Floor(100.0 * $verified / $isoLength)
            if ($percent -ne $lastPercent) {
                Show-TransferProgress -Activity 'Kiểm tra SHA-256 sau khi ghi' -Completed $verified -Total $isoLength
                $lastPercent = $percent
            }
        }
        $null = $hasher.TransformFinalBlock([byte[]]@(), 0, 0)
        $targetHash = [BitConverter]::ToString($hasher.Hash).Replace('-', '')
        Write-Host "SHA-256 ổ đích: $targetHash"
        if ($targetHash -ne $SourceHash) { throw 'SHA-256 ổ đích khác ISO gốc. USB chưa được xác minh.' }
        Write-Host 'Xác minh thành công: dữ liệu ghi khớp với file ISO.' -ForegroundColor Green
    } finally {
        $hasher.Dispose()
        Write-Progress -Activity 'Kiểm tra SHA-256 sau khi ghi' -Completed
    }
}

function Invoke-SafeUsbEject {
    param([string]$DiskInstance)

    if (-not ('IsoWriter.SafeEject' -as [type])) {
        Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using System.Text;

namespace IsoWriter {
    public static class SafeEject {
        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Locate_DevNodeW(out uint device, string instanceId, uint flags);
        [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
        private static extern uint CM_Request_Device_EjectW(uint device, out uint vetoType, StringBuilder vetoName, int nameLength, uint flags);

        public static uint Request(string instanceId) {
            uint device;
            uint result = CM_Locate_DevNodeW(out device, instanceId, 0);
            if (result != 0) return result;
            uint veto;
            StringBuilder name = new StringBuilder(1024);
            return CM_Request_Device_EjectW(device, out veto, name, name.Capacity, 0);
        }
    }
}
'@
    }

    $result = [IsoWriter.SafeEject]::Request($DiskInstance)
    if ($result -eq 0) { return $true }

    # Some USB storage drivers accept eject only on the parent device.
    # Never eject a parent containing more than this one child device.
    $parent = (Get-PnpDeviceProperty -InstanceId $DiskInstance -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
    if ($parent) {
        $service = (Get-PnpDeviceProperty -InstanceId $parent -KeyName 'DEVPKEY_Device_Service' -ErrorAction Stop).Data
        $children = @((Get-PnpDeviceProperty -InstanceId $parent -KeyName 'DEVPKEY_Device_Children' -ErrorAction Stop).Data)
        if ($service -in @('USBSTOR', 'UASPStor') -and $children.Count -eq 1 -and $children[0] -eq $DiskInstance) {
            $result = [IsoWriter.SafeEject]::Request($parent)
            if ($result -eq 0) { return $true }
        }
    }
    Write-Warning "Windows chưa chấp nhận eject (mã $result). Hãy dùng Safely Remove Hardware."
    return $false
}

function Select-WriterMode {
    Write-Host '=== ISO BOOT USB WRITER ===' -ForegroundColor Cyan
    Write-Host '1. Raw/DD (Proxmox, Debian, Ubuntu và các ISO hybrid)'
    Write-Host '2. USB cài Windows từ ISO'
    Write-Host '3. USB khởi động WinPE từ ISO'
    while ($true) {
        switch ((Read-Host 'Chọn chế độ (1/2/3, Q = thoát)').Trim()) {
            '1' { return 'Raw' }
            '2' { return 'Windows' }
            '3' { return 'WinPE' }
            'Q' { return }
            default { Write-Warning 'Hãy chọn 1, 2 hoặc 3.' }
        }
    }
}

function Get-WindowsMediaPlan {
    param([string]$Root, [ValidateSet('Windows', 'WinPE')][string]$Mode)

    $files = @(Get-ChildItem -LiteralPath $Root -File -Recurse -Force | ForEach-Object {
        [pscustomobject]@{
            Path = $_.FullName
            Relative = $_.FullName.Substring($Root.Length)
            Length = $_.Length
        }
    })
    $paths = @($files.Relative)
    if ('sources\boot.wim' -notin $paths) { throw 'ISO thiếu sources\boot.wim của Windows Setup/WinPE.' }
    if ($Mode -eq 'Windows' -and ('setup.exe' -notin $paths -or
            -not @($paths | Where-Object { $_ -in @('sources\install.wim', 'sources\install.esd', 'sources\install.swm') }).Count)) {
        throw 'ISO thiếu setup.exe hoặc ảnh cài đặt trong thư mục sources.'
    }

    $loaders = @($paths | Where-Object { $_ -in @('efi\boot\bootx64.efi', 'efi\boot\bootaa64.efi', 'efi\boot\bootia32.efi') })
    $bootsect = $null
    $bootsectPath = Join-Path $Root 'boot\bootsect.exe'
    if ('bootmgr' -in $paths -and 'boot\bcd' -in $paths -and (Test-Path -LiteralPath $bootsectPath -PathType Leaf)) {
        $signature = Get-AuthenticodeSignature -LiteralPath $bootsectPath
        if ($signature.Status -eq 'Valid' -and $signature.SignerCertificate.Subject -match '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
            $bootsect = $bootsectPath
        }
    }
    if (-not $loaders.Count -and -not $bootsect) {
        throw 'ISO không có trình khởi động UEFI chuẩn hoặc bộ khởi động BIOS Legacy kèm bootsect.exe hợp lệ.'
    }

    $fat32MaxFile = [long]4GB - 1
    $oversized = @($files | Where-Object { $_.Length -gt $fat32MaxFile -and $_.Relative -ne 'sources\install.wim' })
    if ($oversized.Count) {
        throw ('File vượt giới hạn FAT32 và không thể tự chia: ' + ($oversized.Relative -join ', '))
    }
    $splitWim = $files | Where-Object { $_.Relative -eq 'sources\install.wim' -and $_.Length -gt $fat32MaxFile } | Select-Object -First 1
    if ($splitWim -and @($paths | Where-Object { $_ -match '^sources\\install(?:\d+)?\.swm$' }).Count) {
        throw 'ISO có cả install.wim quá lớn và các file install.swm. Hãy dùng ISO có một bộ ảnh cài đặt duy nhất.'
    }

    [pscustomobject]@{ Files = $files; SplitWim = $splitWim; Loaders = $loaders; Bootsect = $bootsect }
}

function Get-MediaRequiredBytes {
    param($Files)

    # 4 KiB clusters, plus room for FAT tables and directory metadata.
    [long]$required = 128MB
    foreach ($file in $Files) {
        $required += [long]$file.Length + ((4096 - ($file.Length % 4096)) % 4096)
    }
    return $required
}

function Split-MediaInstallWim {
    param([string]$WimPath, [string]$Directory, [string]$DismPath,
          [ValidateRange(1, 3800)][int]$PartSizeMB = 3800)

    Write-Host "Đang chia install.wim bằng DISM (mục tiêu $PartSizeMB MB mỗi phần)..."
    $swm = Join-Path $Directory 'install.swm'
    & $DismPath '/Split-Image' "/ImageFile:$WimPath" "/SWMFile:$swm" "/FileSize:$PartSizeMB" '/CheckIntegrity' | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "DISM không thể chia install.wim (mã $LASTEXITCODE)." }
    $parts = @(Get-ChildItem -LiteralPath $Directory -File -Filter '*.swm')
    if (-not (Test-Path -LiteralPath $swm -PathType Leaf) -or
        @($parts | Where-Object { $_.Name -notmatch '^install(?:\d+)?\.swm$' -or $_.Length -le 0 -or $_.Length -ge 4GB }).Count) {
        throw 'Các phần SWM do DISM tạo không phù hợp với FAT32.'
    }
    foreach ($part in $parts) {
        [pscustomobject]@{ Path = $part.FullName; Relative = "sources\$($part.Name)"; Length = $part.Length }
    }
}

function Copy-VerifiedMedia {
    param($Files, [string]$Destination)

    [long]$total = [Math]::Max([long]1, [long]($Files | Measure-Object -Property Length -Sum).Sum)
    [long]$written = 0
    $lastPercent = 0
    $activity = 'Ghi các file khởi động'
    $buffer = New-Object byte[] (4MB)
    try {
        Show-TransferProgress -Activity $activity -Completed 0 -Total $total
        foreach ($file in $Files) {
            $targetFile = Join-Path $Destination $file.Relative
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($targetFile))
            $inputStream = [IO.File]::OpenRead($file.Path)
            try {
                if ($inputStream.Length -ne $file.Length) { throw "File nguồn đã thay đổi: $($file.Relative)" }
                $outputStream = [IO.File]::Open($targetFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try {
                    [long]$remaining = $file.Length
                    while ($remaining -gt 0) {
                        $count = [int][Math]::Min([long]$buffer.Length, $remaining)
                        Read-ExactBytes -Stream $inputStream -Buffer $buffer -Count $count
                        $outputStream.Write($buffer, 0, $count)
                        $remaining -= $count
                        $written += $count
                        $percent = [int][Math]::Floor(100.0 * $written / $total)
                        if ($percent -ne $lastPercent) {
                            Show-TransferProgress -Activity $activity -Completed $written -Total $total
                            $lastPercent = $percent
                        }
                    }
                } finally { $outputStream.Dispose() }
                $inputStream.Position = 0
                $sourceHash = (Get-FileHash -InputStream $inputStream -Algorithm SHA256).Hash
            } finally { $inputStream.Dispose() }
            $targetHash = (Get-FileHash -LiteralPath $targetFile -Algorithm SHA256).Hash
            if ($sourceHash -ne $targetHash) { throw "SHA-256 không khớp: $($file.Relative)" }
        }
        Write-Host "Đã xác minh SHA-256 của $($Files.Count) file." -ForegroundColor Green
    } finally { Write-Progress -Activity $activity -Completed }
}

function New-WindowsMediaVolume {
    param($Selected, [long]$PartitionBytes, [string]$Label)

    $disk = Assert-TargetDisk -Selected $Selected -RequireEmpty
    if ($disk.PartitionStyle -eq 'RAW') {
        Initialize-Disk -InputObject $disk -PartitionStyle MBR
    } elseif ($disk.PartitionStyle -ne 'MBR') {
        Set-Disk -InputObject $disk -PartitionStyle MBR
    }
    $disk = Assert-TargetDisk -Selected $Selected -RequireEmpty
    if ($disk.PartitionStyle -ne 'MBR') { throw 'Không tạo được bảng phân vùng MBR.' }
    $partition = New-Partition -InputObject $disk -Size $PartitionBytes -AssignDriveLetter -IsActive
    $null = Assert-TargetDisk -Selected $Selected
    if ($partition.DiskNumber -ne $Selected.Number -or $partition.DriveLetter -notmatch '^[A-Z]$') {
        throw 'Không xác định được phân vùng đích vừa tạo.'
    }
    $volume = Format-Volume -Partition $partition -FileSystem FAT32 -AllocationUnitSize 4096 -NewFileSystemLabel $Label -Confirm:$false
    if ($volume.FileSystem -ne 'FAT32' -or $volume.DriveLetter -ne $partition.DriveLetter) {
        throw 'Không xác minh được phân vùng FAT32.'
    }
    return $volume
}

function Format-TargetDiskTable {
    param($Targets, [int]$Width)

    if ($Width -lt 80) {
        $Targets | Format-List Number,BusType,MediaType,@{Label='Removable';Expression='RemovableMedia'},Manufacturer,Model,SizeGB,Drives,Status
        return
    }

    $columns = @(
        @{Label='Disk'; Expression='Number'; Width=4}
        @{Expression='BusType'; Width=7}
        @{Expression='MediaType'; Width=9}
        @{Label='Removable'; Expression='RemovableMedia'; Width=9}
        @{Expression='Manufacturer'; Width=12}
    )
    if ($Width -ge 104) { $columns += @{Expression='Model'; Width=24} }
    $columns += @(
        @{Expression='SizeGB'; Width=7}
        @{Expression='Drives'; Width=8}
        @{Expression='Status'; Width=16}
    )
    $Targets | Format-Table -Property $columns -Wrap
}

function Select-TargetDisk {
    param($Iso, [string]$ToolPath, [string]$Mode)

    $sourceDisks = @(Get-FileDiskNumbers -Path $iso.FullName)
    $toolDisks = @(Get-FileDiskNumbers -Path $ToolPath)
    $protectedDisks = @($sourceDisks + $toolDisks)

    $devices = @(Get-CimInstance Win32_DiskDrive)
    $physicalDisks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    $partitions = @(Get-Partition -ErrorAction SilentlyContinue)
    $localBusTypes = @('USB', 'SATA', 'ATA', 'NVMe', 'SAS', 'SCSI', 'RAID', 'SD', 'MMC')

    $targets = @(foreach ($disk in (Get-Disk | Sort-Object Number)) {
        $device = $devices | Where-Object { $_.Index -eq $disk.Number } | Select-Object -First 1
        $media = Get-MediaDescription -Disk $disk -Device $device -PhysicalDisks $physicalDisks
        $diskPartitions = @($partitions | Where-Object { $_.DiskNumber -eq $disk.Number })
        $letters = @($diskPartitions | Where-Object { $_.DriveLetter -match '^[A-Z]$' } | ForEach-Object { "$($_.DriveLetter):" }) -join ', '
        $reason = ''
        if ($disk.IsBoot -or $disk.IsSystem -or @($diskPartitions | Where-Object { $_.IsBoot -or $_.IsSystem }).Count -gt 0) {
            $reason = 'Ổ khởi động/hệ thống Windows'
        } elseif ($disk.Number -in $protectedDisks) {
            $reason = 'Chứa ISO nguồn hoặc script'
        } elseif ($disk.IsOffline -or $disk.IsReadOnly) {
            $reason = 'Offline hoặc chỉ đọc'
        } elseif ($disk.BusType -notin $localBusTypes -or -not $device.PNPDeviceID) {
            $reason = 'Không xác minh được là ổ cục bộ'
        } elseif ($disk.LogicalSectorSize -notin @(512, 4096) -or $disk.Size % $disk.LogicalSectorSize -ne 0) {
            $reason = 'Kích thước sector không hỗ trợ'
        } elseif ($Mode -eq 'Raw' -and $iso.Length + (($disk.LogicalSectorSize - ($iso.Length % $disk.LogicalSectorSize)) % $disk.LogicalSectorSize) -gt $disk.Size) {
            $reason = 'Không đủ dung lượng'
        } elseif ($Mode -ne 'Raw' -and $disk.Size -lt (512MB + 2MB)) {
            $reason = 'Quá nhỏ để tạo phân vùng FAT32'
        }

        [pscustomobject]@{
            Number = $disk.Number
            BusType = [string]$disk.BusType
            MediaType = $media.MediaType
            RemovableMedia = $media.RemovableMedia
            Manufacturer = $media.Manufacturer
            Model = if ($device.Model) { $device.Model } else { $disk.FriendlyName }
            SizeGB = [Math]::Round($disk.Size / 1000000000, 2)
            Drives = $letters
            Status = if ($reason) { "Chặn: $reason" } else { 'Có thể chọn' }
            Blocked = [bool]$reason
            ExtraConfirmation = $media.ExtraConfirmation
            SizeBytes = [long]$disk.Size
            SectorSize = [int]$disk.LogicalSectorSize
            DiskName = $disk.FriendlyName
            Serial = $disk.SerialNumber
            InstanceId = $device.PNPDeviceID
            UniqueId = $disk.UniqueId
            PartitionStyle = $disk.PartitionStyle
            PartitionCount = $disk.NumberOfPartitions
        }
    })

    Write-Host ''
    Write-Host 'DANH SÁCH Ổ ĐĨA' -ForegroundColor Cyan
    $windowWidth = 80
    try { $windowWidth = $Host.UI.RawUI.WindowSize.Width } catch { }
    Format-TargetDiskTable -Targets $targets -Width $windowWidth | Out-Host
    if (-not @($targets | Where-Object { -not $_.Blocked }).Count) { throw 'Không có ổ đĩa đích hợp lệ.' }

    do {
        $choice = Read-Host 'Nhập số Disk cần ghi (Q = thoát)'
        if ($choice -eq 'Q') { return }
        $selected = $targets | Where-Object { [string]$_.Number -eq $choice.Trim() } | Select-Object -First 1
        if (-not $selected) { Write-Warning 'Số Disk không hợp lệ.' }
        elseif ($selected.Blocked) { Write-Warning $selected.Status; $selected = $null }
    } until ($selected)

    Write-Host ''
    Write-Host 'Ổ ĐĨA ĐÍCH ĐƯỢC CHỌN' -ForegroundColor Yellow
    $selected | Select-Object Number,Manufacturer,Model,Serial,BusType,MediaType,@{Name='Removable';Expression={$_.RemovableMedia}},SizeGB,SizeBytes,Drives,PartitionStyle,PartitionCount | Format-List | Out-Host
    $partitions | Where-Object { $_.DiskNumber -eq $selected.Number } | Select-Object PartitionNumber,DriveLetter,Type,Size | Format-Table -AutoSize | Out-Host
    return $selected
}

function Read-YesNo {
    param([string]$Question)

    while ($true) {
        switch ((Read-Host "$Question [yes/no]").Trim()) {
            'yes' { return $true }
            'no' { return $false }
            default { Write-Warning 'Hãy nhập yes hoặc no.' }
        }
    }
}

function Start-IsoWriter {
    param([string]$ToolPath, [ValidateSet('Raw', 'Windows', 'WinPE')][string]$Mode = 'Raw')

    if ($Mode -eq 'Raw') { Write-Host 'Chế độ raw/DD dành cho ISO hỗ trợ khởi động từ USB.' }
    else { Write-Host "Chế độ $Mode dùng một phân vùng FAT32, tối đa 30 GiB." }
    Write-Host 'Toàn bộ phân vùng và dữ liệu trên ổ đích sẽ bị xóa.' -ForegroundColor Yellow
    Write-Host ''

    $iso = Select-IsoFile
    if (-not $iso) { Write-Host 'Đã hủy.'; return }
    Write-Host "ISO: $($iso.FullName)"
    Write-Host ('Kích thước: {0:N2} GiB' -f ($iso.Length / 1GB))

    $mountedHere = $false
    $splitDirectory = $null
    $mediaPlan = $null
    $sourceStream = [System.IO.FileStream]::new($iso.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 4MB)
    try {
        if ($sourceStream.Length -ne $iso.Length) { throw 'File ISO đã thay đổi. Hãy chọn lại file.' }
        $officialHash = (Read-Host 'Nhập SHA-256 chính thức của nhà phát hành nếu có (Enter = bỏ qua)').Trim()
        if ($officialHash -and $officialHash -notmatch '^[0-9A-Fa-f]{64}$') {
            throw 'SHA-256 của nhà phát hành phải có đúng 64 ký tự hex.'
        }
        Write-Host 'Đang tính SHA-256 của ISO nguồn...'
        $hasher = [System.Security.Cryptography.SHA256]::Create()
        try { $sourceHash = [BitConverter]::ToString($hasher.ComputeHash($sourceStream)).Replace('-', '') }
        finally { $hasher.Dispose() }
        Write-Host "SHA-256 ISO nguồn: $sourceHash"
        if ($officialHash) {
            if ($officialHash -ne $sourceHash) { throw 'SHA-256 của nhà phát hành không khớp ISO. Đã dừng.' }
            Write-Host 'SHA-256 của nhà phát hành khớp.' -ForegroundColor Green
        }

        # Optical-only ISOs commonly lack the hybrid MBR/GPT used by USB boot media.
        if ($Mode -eq 'Raw' -and $sourceStream.Length -ge 1024) {
            $header = New-Object byte[] 1024
            $null = $sourceStream.Seek(0, [System.IO.SeekOrigin]::Begin)
            Read-ExactBytes -Stream $sourceStream -Buffer $header -Count $header.Length
            $hasMbr = $header[510] -eq 0x55 -and $header[511] -eq 0xAA
            $hasGpt = [Text.Encoding]::ASCII.GetString($header, 512, 8) -eq 'EFI PART'
            if (-not $hasMbr -and -not $hasGpt) {
                Write-Warning 'Không thấy dấu hiệu MBR/GPT trong ISO. Nếu đây là ISO chỉ boot từ CD/DVD (ví dụ nhiều ISO Windows), ghi raw có thể không tạo được USB boot.'
            }
        }
        $selected = Select-TargetDisk -Iso $iso -ToolPath $ToolPath -Mode $Mode
        if (-not $selected) { Write-Host 'Đã hủy.'; return }
        Write-Host 'Không rút hoặc thay thiết bị cho đến khi chương trình hoàn tất.'

        if ($Mode -ne 'Raw') {
            $image = Get-DiskImage -ImagePath $iso.FullName
            if (-not $image.Attached) {
                $image = Mount-DiskImage -ImagePath $iso.FullName -StorageType ISO -Access ReadOnly -PassThru
                $mountedHere = $true
            }
            $isoVolumes = @($image | Get-Volume | Where-Object { $_.DriveLetter -match '^[A-Z]$' })
            if ($isoVolumes.Count -ne 1) { throw 'Không xác định được ký tự ổ đĩa của ISO đã mount.' }
            $sourceRoot = '{0}:\' -f $isoVolumes[0].DriveLetter
            $mediaPlan = Get-WindowsMediaPlan -Root $sourceRoot -Mode $Mode
            $partitionBytes = [Math]::Min([long]30GB, $selected.SizeBytes - 2MB)
            $partitionBytes -= $partitionBytes % 1MB
            if ((Get-MediaRequiredBytes -Files $mediaPlan.Files) -gt $partitionBytes) {
                throw 'Nội dung ISO không vừa phân vùng FAT32 có thể tạo trên ổ này (tối đa 30 GiB).'
            }
            if ($mediaPlan.Loaders.Count) { Write-Host ('Trình khởi động UEFI: ' + ($mediaPlan.Loaders -join ', ')) }
            if ($mediaPlan.Bootsect) { Write-Host 'Sẽ cài thêm mã khởi động BIOS Legacy bằng Bootsect của Microsoft.' }
            elseif ($mediaPlan.Loaders.Count) { Write-Host 'USB này sẽ được chuẩn bị để boot UEFI.' }
            if ($mediaPlan.SplitWim) {
                $tempVolume = Get-Volume -FilePath $env:TEMP -ErrorAction Stop
                $tempDisks = @(Get-Partition -Volume $tempVolume -ErrorAction Stop | ForEach-Object DiskNumber)
                if ($selected.Number -in $tempDisks) { throw 'Ổ đích chứa thư mục tạm để chia WIM. Hãy chọn ổ khác.' }
                if ($tempVolume.SizeRemaining -lt ($mediaPlan.SplitWim.Length + 256MB)) {
                    throw 'Ổ chứa thư mục tạm không đủ chỗ cho các phần install.swm.'
                }
                $dismPath = Join-Path $env:SystemRoot 'System32\dism.exe'
                if (-not (Test-Path -LiteralPath $dismPath -PathType Leaf)) { throw 'Không tìm thấy DISM của Windows.' }
                Write-Host 'install.wim vượt giới hạn FAT32 và sẽ tự động được chia thành install.swm, install2.swm, ...'
            }
        }

        Write-Host ''
        Write-Host "CẢNH BÁO: Tất cả dữ liệu trên Disk $($selected.Number) sẽ bị xóa!" -ForegroundColor Red
        if (-not (Read-YesNo "Bạn có chắc muốn xóa và ghi lại Disk $($selected.Number) không?")) {
            Write-Host 'Đã hủy. Không ghi dữ liệu.'
            return
        }
        if ($selected.ExtraConfirmation) {
            if ($selected.BusType -in @('SATA', 'ATA', 'NVMe', 'SAS', 'SCSI', 'RAID')) {
                Write-Host "CẢNH BÁO LẦN 2: Bạn đang ghi vào ổ cứng trong máy tính (Disk $($selected.Number), $($selected.BusType))." -ForegroundColor Red
            } else {
                Write-Host "CẢNH BÁO LẦN 2: Disk $($selected.Number) là HDD/SSD hoặc chưa xác định rõ là USB flash." -ForegroundColor Red
            }
            if (-not (Read-YesNo "Bạn có thật sự muốn xóa và ghi lại Disk $($selected.Number) không?")) {
                Write-Host 'Đã hủy. Không ghi dữ liệu.'
                return
            }
        }

        if ($mediaPlan -and $mediaPlan.SplitWim) {
            # Prepare and validate the SWM files before touching the target disk.
            $splitDirectory = (New-Item -Path (Join-Path $env:TEMP ('ISO-Boot-USB-' + [Guid]::NewGuid())) -ItemType Directory).FullName
            $splitFiles = @(Split-MediaInstallWim -WimPath $mediaPlan.SplitWim.Path -Directory $splitDirectory -DismPath $dismPath)
            $mediaPlan.Files = @($mediaPlan.Files | Where-Object { $_.Relative -ne 'sources\install.wim' }) + $splitFiles
            if ((Get-MediaRequiredBytes -Files $mediaPlan.Files) -gt $partitionBytes) {
                throw 'Các phần SWM và nội dung ISO không vừa phân vùng FAT32.'
            }
        }

        # Re-check protected paths and the physical identity after confirmations.
        $currentProtected = @(Get-FileDiskNumbers -Path $iso.FullName) + @(Get-FileDiskNumbers -Path $ToolPath)
        if ($splitDirectory) { $currentProtected += @(Get-FileDiskNumbers -Path $splitFiles[0].Path) }
        if ($selected.Number -in $currentProtected) { throw 'Ổ đích hiện đang chứa ISO hoặc script. Đã dừng.' }
        $targetDisk = Assert-TargetDisk -Selected $selected -CheckOriginalId
        if ($targetDisk.NumberOfPartitions -gt 0) {
            Write-Host 'Đang xóa bảng phân vùng cũ...'
            Clear-Disk -InputObject $targetDisk -RemoveData -RemoveOEM -Confirm:$false
        }
        if ($Mode -eq 'Raw') {
            $null = Assert-TargetDisk -Selected $selected -RequireEmpty
            $rawPath = '\\.\PhysicalDrive{0}' -f $selected.Number
            $targetStream = [System.IO.FileStream]::new($rawPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite, 4MB)
            try {
                $null = Assert-TargetDisk -Selected $selected -RequireEmpty
                Write-AndVerifyIso -Source $sourceStream -Target $targetStream -DiskSize $selected.SizeBytes -SectorSize $selected.SectorSize -SourceHash $sourceHash
            } finally { $targetStream.Dispose() }
        } else {
            $label = if ($Mode -eq 'Windows') { 'WIN_SETUP' } else { 'WINPE' }
            Write-Host 'Đang tạo phân vùng khởi động FAT32...'
            $volume = New-WindowsMediaVolume -Selected $selected -PartitionBytes $partitionBytes -Label $label
            $letter = $volume.DriveLetter
            $targetPartition = Get-Partition -DriveLetter $letter
            $null = Assert-TargetDisk -Selected $selected
            if ($targetPartition.DiskNumber -ne $selected.Number) { throw 'Ký tự ổ đĩa đích đã thay đổi.' }
            $destination = '{0}:\' -f $letter
            Copy-VerifiedMedia -Files $mediaPlan.Files -Destination $destination

            if ($mediaPlan.Bootsect) {
                $null = Assert-TargetDisk -Selected $selected
                if ((Get-Partition -DriveLetter $letter).DiskNumber -ne $selected.Number) {
                    throw 'Ký tự ổ đĩa đã đổi trước khi cài mã khởi động.'
                }
                $legacyReady = $false
                try {
                    & $mediaPlan.Bootsect '/nt60' ('{0}:' -f $letter) '/mbr' | Out-Host
                    $legacyReady = $LASTEXITCODE -eq 0
                } catch {
                    if (-not $mediaPlan.Loaders.Count) { throw }
                    Write-Warning $_.Exception.Message
                }
                if ($legacyReady) { Write-Host 'Đã cài mã khởi động BIOS Legacy.' }
                elseif ($mediaPlan.Loaders.Count) { Write-Warning 'Không cài được mã BIOS Legacy. Hãy boot USB bằng UEFI.' }
                else { throw 'Không cài được mã BIOS Legacy và ISO không có trình khởi động UEFI.' }
            }
        }
    } finally {
        $sourceStream.Dispose()
        if ($mountedHere) {
            try { Dismount-DiskImage -ImagePath $iso.FullName | Out-Null }
            catch { Write-Warning "Không tháo được ISO: $($_.Exception.Message)" }
        }
        if ($splitDirectory) {
            try {
                Get-ChildItem -LiteralPath $splitDirectory -File -Force | Remove-Item -Force
                Remove-Item -LiteralPath $splitDirectory -Force -ErrorAction Stop
            } catch { Write-Warning "Không dọn được thư mục SWM tạm: $splitDirectory" }
        }
    }

    if ($selected.BusType -eq 'USB') {
        try {
            if (Invoke-SafeUsbEject -DiskInstance $selected.InstanceId) {
                Write-Host 'USB đã eject an toàn. Bạn có thể rút USB.' -ForegroundColor Green
            }
        } catch { Write-Warning "Không tự eject được USB: $($_.Exception.Message). Hãy dùng Safely Remove Hardware." }
    } else {
        Write-Host 'Ổ đĩa đã ghi và xác minh thành công. Ổ không kết nối USB không được tự eject.'
    }
}

# Relaunch in an interactive elevated Windows PowerShell when needed.
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $windowsPowerShell = (Get-Command powershell.exe).Source
    Start-Process -FilePath $windowsPowerShell -Verb RunAs -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    return
}

$logPath = Join-Path $env:TEMP ('ISO-Boot-USB-{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
Start-Transcript -LiteralPath $logPath -Force
$failed = $false
try {
    Write-Host "Nhật ký phiên này: $logPath"
    $mode = Select-WriterMode
    if ($mode) { Start-IsoWriter -ToolPath $PSCommandPath -Mode $mode }
    else { Write-Host 'Đã hủy.' }
}
catch {
    $failed = $true
    Write-Host "LỖI: $($_.Exception.Message)" -ForegroundColor Red
} finally {
    Write-Host "Nhật ký: $logPath"
    Stop-Transcript
    Read-Host 'Nhấn Enter để kết thúc' | Out-Null
}
if ($failed) { exit 1 }
