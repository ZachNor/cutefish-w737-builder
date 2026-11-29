#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$DriveLetter
)

$ErrorActionPreference = 'Stop'

$FirmwareFiles = @(
    'qcadsp850.mbn',
    'qccdsp850.mbn',
    'qcdsp1v2850.mbn',
    'qcdsp2850.mbn',
    'qcdsp2850_nm.mbn',
    'qcslpi850.mbn',
    'qcvss850.mbn',
    'qcwdsp850.mbn',
    'wlanmdsp.mbn',
    'ipa_fws.elf',
    'qcdxkmsuc850.mbn'
)

$DriverRepo = 'C:\Windows\System32\DriverStore\FileRepository'
if (-not (Test-Path $DriverRepo)) {
    throw "DriverStore repository not found at $DriverRepo"
}

$AssignedLetter = $false
$TargetPartition = $null
$RootPath = $null

try {
    if ($DriveLetter) {
        $clean = $DriveLetter.TrimEnd(':', '\').ToUpper()
        $RootPath = "${clean}:\"
        if (-not (Test-Path (Join-Path $RootPath 'EFI\BOOT\BOOTAA64.EFI'))) {
            throw "Drive $RootPath does not contain EFI\BOOT\BOOTAA64.EFI"
        }
    } else {
        $usbDisks = Get-Disk | Where-Object { $_.BusType -eq 'USB' -and $_.PartitionStyle -eq 'GPT' }
        foreach ($disk in $usbDisks) {
            $parts = Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue
            foreach ($part in $parts) {
                $isEsp = ($part.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}') -or ($part.Size -le 1GB)
                if (-not $isEsp) { continue }

                $letter = $part.DriveLetter
                $tempAssigned = $false
                if (-not $letter -or $letter -eq [char]0) {
                    $used = (Get-Volume | Where-Object DriveLetter).DriveLetter | ForEach-Object { $_.ToString().ToUpper() }
                    $free = [char[]](68..90) | ForEach-Object { $_.ToString() } | Where-Object { $_ -notin $used } | Select-Object -First 1
                    if (-not $free) { throw "No free drive letters available to temporarily mount USB EFI partition." }
                    Add-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -AccessPath "${free}:\"
                    $letter = $free
                    $tempAssigned = $true
                    Start-Sleep -Milliseconds 500
                }

                $candidate = "${letter}:\"
                if ((Test-Path (Join-Path $candidate 'EFI\BOOT\BOOTAA64.EFI')) -and
                    (Test-Path (Join-Path $candidate 'W737_FIRMWARE'))) {
                    $RootPath = $candidate
                    $TargetPartition = $part
                    $AssignedLetter = $tempAssigned
                    break
                }

                if ($tempAssigned) {
                    Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -AccessPath "${letter}:\" -ErrorAction SilentlyContinue
                }
            }
            if ($RootPath) { break }
        }

        if (-not $RootPath) {
            throw "Could not auto-detect the flashed Cutefish W737 USB EFI partition. Pass -DriveLetter X manually if it already has a drive letter."
        }
    }

    $DestDir = Join-Path $RootPath 'W737_FIRMWARE'
    New-Item -ItemType Directory -Path $DestDir -Force | Out-Null

    Write-Host "Target USB EFI directory: $DestDir" -ForegroundColor Cyan
    Write-Host "Scanning $DriverRepo for SM-W737PZ Qualcomm firmware..." -ForegroundColor Cyan

    $hashLines = New-Object System.Collections.Generic.List[string]
    $copied = 0
    $missing = New-Object System.Collections.Generic.List[string]

    foreach ($fname in $FirmwareFiles) {
        $match = Get-ChildItem -Path $DriverRepo -Filter $fname -Recurse -File -ErrorAction SilentlyContinue |
                 Sort-Object LastWriteTime -Descending |
                 Select-Object -First 1
        if ($match) {
            $destFile = Join-Path $DestDir $fname
            Copy-Item -Path $match.FullName -Destination $destFile -Force
            $sha = (Get-FileHash -Path $destFile -Algorithm SHA256).Hash.ToLowerInvariant()
            $hashLines.Add("$sha  $fname")
            $copied++
            Write-Host ("  [OK]      {0,-18} ({1,10} bytes)  SHA256: {2}" -f $fname, $match.Length, $sha.Substring(0, 16) + '...') -ForegroundColor Green
        } else {
            $missing.Add($fname)
            Write-Host ("  [MISSING] {0}" -f $fname) -ForegroundColor Yellow
        }
    }

    if ($hashLines.Count -gt 0) {
        $sumPath = Join-Path $DestDir 'SHA256SUMS.txt'
        Set-Content -Path $sumPath -Value $hashLines -Encoding Ascii
    }

    Write-Host ""
    Write-Host "Copied $copied / $($FirmwareFiles.Count) firmware files to $DestDir" -ForegroundColor Cyan
    if ($missing.Count -gt 0) {
        Write-Warning "Missing files: $($missing -join ', '). Ensure Qualcomm Subsystem/Adreno/IPA drivers are installed on Windows."
    } else {
        Write-Host "All 11 Qualcomm firmware files copied successfully." -ForegroundColor Green
    }
    Write-Host "Next steps:" -ForegroundColor White
    Write-Host "  1. Safely eject the USB/SSD drive."
    Write-Host "  2. Plug it into the upper USB-C port of your Galaxy Book2 SM-W737PZ."
    Write-Host "  3. Power on and tap F10 -> select 'UEFI: USB Hard Drive'."
    Write-Host "  4. On first boot, w737-firmware-sync will install firmware, rebuild initramfs, and reboot once automatically."
}
finally {
    if ($AssignedLetter -and $TargetPartition) {
        Write-Host "Removing temporary drive letter $($RootPath)..." -ForegroundColor DarkGray
        Remove-PartitionAccessPath -DiskNumber $TargetPartition.DiskNumber -PartitionNumber $TargetPartition.PartitionNumber -AccessPath $RootPath -ErrorAction SilentlyContinue
    }
}
