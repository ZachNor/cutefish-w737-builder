# Cutefish 1.0 ARM64 Builder cho Samsung Galaxy Book2 (SM-W737PZ)

Repository này dùng **GitHub Actions ARM64 native (`ubuntu-24.04-arm`)** để tự động đóng gói một ảnh đĩa GPT hoàn chỉnh (`cutefish-w737-arm64-usb.img.xz`) chạy trên **USB 3.0 / SSD gắn ngoài** mà **không đụng vào ổ UFS 128GB chứa Windows 11 ARM**.

## Thành phần tích hợp sẵn

* **Hệ điều hành:** Debian 13 (`trixie`) `arm64` + **Cutefish 1.0 Nightly Desktop** từ kho APT chính thức `https://download.cutefish.org/debian` (đã xác minh khóa Ed25519 fingerprint `5F52 7F0C B976 4BA0 AF99 BAE5 F4A4 30BC 9E10 91A7`).
* **Bootloader chuyên biệt cho W737 (`PAHF`):** Sử dụng GRUB standalone không-shim (`grub-mkstandalone -O arm64-efi`) đặt tại `\EFI\BOOT\BOOTAA64.EFI` trên phân vùng **EFI FAT32** 512 MiB (nạp sẵn kernel, initrd và DTB trực tiếp từ `\w737-boot\` trên ESP, tránh lỗi `shimaa64.efi` boot loop và lỗi không đọc được ext4 khi khởi động).
* **Hardware Stack (`gb2-hw_1.1.9+valadis6` + bản vá sạc pin 27/11/2026):**
  * Màn hình AMOLED **2160×1440** + điều chỉnh độ sáng + tăng tốc GPU **Adreno 630** (`msm` DKMS).
  * Báo pin + sạc USB-C PD (`gb2-power` DKMS đã áp dụng bản vá fallback `req_mv == 0 && req_ma == 0` của Hyoko-Mos cho pin Samsung SDI trên W737).
  * **Bảo vệ UFS `KLUDG4U1EA-B0C1`:** Tự động tắt clock gating (`power/control=on`, `clkgate_enable=0`) ngay từ initramfs và udev để tránh lỗi mất dữ liệu ngầm.
  * Âm thanh (tự động map UCM2 cho biến thể `SM-W737PZ`), Wi-Fi, Bluetooth, cảm ứng, bút S Pen, camera trước/sau, cảm biến vân tay & tự xoay màn hình.
* **Tối ưu 4GB RAM:** Cấu hình sẵn `systemd-zram-generator` (`zstd`, 4 GB ZRAM) + tự động mở rộng phân vùng root (`w737-firstboot-growfs`) ở lần khởi động đầu tiên.
* **Đồng bộ firmware an toàn (`copy-w737-firmware.ps1`):** Không chứa blob độc quyền trong GitHub repo; lấy trực tiếp 11 file firmware Qualcomm đã ký sẵn từ `DriverStore` trên chính chiếc `SM-W737PZ` của bạn.

### Lưu ý trung thực về Deep Sleep (Suspend / Resume)
* Gói `gb2-hw` ghi nhận **ngủ hệ thống (`suspend`) làm treo GMU của GPU Adreno 630 khi đánh thức lại**, nên mặc định gập nắp máy được đặt ở chế độ **khóa màn hình (`lock`)** để đảm bảo ổn định.
* Kernel truyền tham số `mem_sleep_default=s2idle` và vẫn giữ sẵn công cụ `sudo w737-sleep-mode s2idle` (hoặc tùy chọn `allow_lid_s2idle` khi chạy workflow) nếu bạn muốn tự thử nghiệm chế độ `s2idle` (có thể chuyển lại về an toàn bằng `sudo w737-sleep-mode safe`).

---

## Hướng dẫn sử dụng (4 bước)

### Bước 1: Push lên GitHub và chạy Build
1. Tạo một repository mới trên GitHub (Public hoặc Private đều được) và push toàn bộ thư mục `cutefish-w737-builder` lên đó.
2. Vào tab **Actions** → chọn **Build Cutefish W737 ARM64 USB Image** → bấm **Run workflow** (giữ nguyên cấu hình mặc định: `image_size_mb=6656` = 6.5 GiB vừa khít USB 8 GB như Kingston DT 101 G2, `esp_fs=fat32`, `include_gb2_hw=true`, `allow_lid_s2idle=false`).
3. Sau khi hoàn tất (~15–25 phút), tải artifact `cutefish-w737-arm64-usb-<số>` về máy.

### Bước 2: Flash trực tiếp ra USB 8 GB trở lên (ví dụ Kingston DT 101 G2) hoặc SSD ngoài
1. Kiểm tra checksum của file `.img.xz` với file `.sha256` đi kèm.
2. Mở **Rufus** (chế độ DD) hoặc **balenaEtcher**, chọn thẳng file `cutefish-w737-arm64-usb.img.xz` và flash ra USB (nếu Windows đòi Format sau khi flash thì bấm **Cancel**).

### Bước 3: Chép 11 file Firmware Qualcomm từ chính chiếc `SM-W737PZ`
1. Cắm chiếc USB/SSD vừa flash vào máy `SM-W737PZ` đang chạy Windows 11 ARM.
2. Mở **PowerShell với quyền Administrator** và chạy:
   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass
   .\scripts\copy-w737-firmware.ps1
   ```
3. Script sẽ tự động dời Backup GPT ra đúng cuối ổ USB (bắt buộc cho BIOS `P02AHF.005`), copy đủ 11 file `.mbn`/`.elf` vào `\W737_FIRMWARE\` và ghi `SHA256SUMS.txt`.

### Bước 4: Boot vào Cutefish 1.0 trên `SM-W737PZ`
1. Rút USB ra rồi cắm vào **cổng USB-C phía trên** của Galaxy Book2 (nên cắm thêm bàn phím/chuột USB qua hub để dự phòng khi chọn GRUB).
2. Bật máy và nhấn liên tục phím **`F10`** khi thấy logo Samsung → chọn **`UEFI: USB Hard Drive`**.
3. Ở lần boot đầu tiên, dịch vụ `w737-firmware-sync` sẽ tự cài 11 file firmware, chạy `update-initramfs` và **tự khởi động lại 1 lần**. Sau khi khởi động lại sẽ vào màn hình đăng nhập Cutefish:
   * **Tài khoản mặc định:** `cutefish` / **Mật khẩu:** `cutefish` (hãy đổi mật khẩu ngay bằng lệnh `passwd`).
