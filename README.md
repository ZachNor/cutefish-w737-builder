# Cutefish 1.0 ARM64 Builder cho Samsung Galaxy Book2 (SM-W737PZ)

Repository này dùng **GitHub Actions ARM64 native (`ubuntu-24.04-arm`)** để tự động đóng gói một ảnh đĩa GPT hoàn chỉnh (`cutefish-w737-arm64-usb.img.xz`) chạy trên **USB 3.0 / SSD gắn ngoài** mà **không đụng vào ổ UFS 128GB chứa Windows 11 ARM**.

## Thành phần tích hợp sẵn

* **Hệ điều hành:** Debian 13 (`trixie`) `arm64` + **Cutefish 1.0 Nightly Desktop** từ kho APT chính thức `https://download.cutefish.org/debian` (đã xác minh khóa Ed25519 fingerprint `5F52 7F0C B976 4BA0 AF99 BAE5 F4A4 30BC 9E10 91A7`), sử dụng trình đăng nhập chính thức `cutefish-dm.service` (không cài `gdm3`).
* **Bootloader chuyên biệt cho W737 (`P02AHF.005`):** Sử dụng GRUB standalone không-shim (`grub-mkstandalone -O arm64-efi`) đặt tại `\EFI\BOOT\BOOTAA64.EFI` trên phân vùng **EFI FAT32** 512 MiB, tự động vá PE header (`w737-patch-vmlinuz-pe`, tắt `NX_COMPAT` & `Security Directory`) để vượt qua lỗi sập nguồn cứng của UEFI W737, kèm sẵn EDK2 UEFI Shell dự phòng.
* **Hardware Stack (`gb2-hw_1.1.9+valadis6` + cập nhật USB-C/Dual-Port từ `GalaxyBook2-Linux`):**
  * Màn hình AMOLED **2160×1440** + điều chỉnh độ sáng + tăng tốc GPU **Adreno 630** (`msm` DKMS).
  * USB-C kép (`trial-usbc.dts` + `gb2_usbc.c` đã vá lỗi `provider retry` + `regulator-boot-on`), báo pin & sạc USB-C PD (`gb2-charger.c` có fallback `0/0` cho pin Samsung SDI W737).
  * **Bảo vệ UFS `KLUDG4U1EA-B0C1`:** Tự động tắt clock gating (`power/control=on`, `clkgate_enable=0`) ngay từ initramfs và udev để tránh lỗi mất dữ liệu ngầm.
  * Âm thanh (tự động map UCM2 cho biến thể `SM-W737PZ`), Wi-Fi, Bluetooth, cảm ứng, bút S Pen, camera trước/sau, cảm biến vân tay & tự xoay màn hình.
* **Tối ưu tốc độ trên USB & 4GB RAM:** Nén initramfs bằng **LZ4**, chạy sẵn `ldconfig`/`.updated` khi build, cấu hình sẵn **4 GB ZRAM (`zstd`)**, và tự động mở rộng phân vùng root (`w737-firstboot-growfs`) chạy nền ở lần khởi động thứ 2.
* **Tự động trích xuất Firmware hoàn toàn an toàn (Zero-Step):** Không chứa blob độc quyền trong GitHub repo; ở lần boot đầu tiên, dịch vụ `w737-firmware-sync` tự động mount **chỉ đọc (`ro,norecover`)** phân vùng Windows `DriverStore` để chép 11 file firmware Qualcomm đã ký sẵn từ chính chiếc `SM-W737PZ` của bạn (tuyệt đối không ghi lên ổ UFS nội bộ), cập nhật initramfs LZ4 và tự khởi động lại đúng 1 lần. Vẫn giữ `scripts\copy-w737-firmware.ps1` làm phương án dự phòng thủ công trên Windows nếu cần.

### Lưu ý trung thực về Deep Sleep (Suspend / Resume)
* Gói `gb2-hw` ghi nhận **ngủ hệ thống (`suspend`) làm treo GMU của GPU Adreno 630 khi đánh thức lại**, nên mặc định gập nắp máy được đặt ở chế độ **khóa màn hình (`lock`)** để đảm bảo ổn định.
* Kernel truyền tham số `mem_sleep_default=s2idle` và vẫn giữ sẵn công cụ `sudo w737-sleep-mode s2idle` (hoặc tùy chọn `allow_lid_s2idle` khi chạy workflow) nếu bạn muốn tự thử nghiệm chế độ `s2idle` (có thể chuyển lại về an toàn bằng `sudo w737-sleep-mode safe`).

---

## Hướng dẫn sử dụng (3 bước gọn nhẹ)

### Bước 1: Chạy Build trên GitHub Actions
1. Vào tab **Actions** → chọn **Build Cutefish W737 ARM64 USB Image** → bấm **Run workflow** (giữ nguyên mặc định: `image_size_mb=6656` = 6.5 GiB, `esp_fs=fat32`, `include_gb2_hw=true`, `allow_lid_s2idle=false`).
2. Sau khi hoàn tất (~15–25 phút), tải artifact `cutefish-w737-arm64-usb-<số>` về máy.

### Bước 2: Flash ra USB 8 GB trở lên hoặc SSD ngoài
1. Kiểm tra checksum của file `.img.xz` với file `.sha256` đi kèm.
2. Mở **Rufus** (chế độ DD) hoặc **balenaEtcher**, chọn thẳng file `cutefish-w737-arm64-usb.img.xz` và flash ra USB (nếu Windows đòi Format sau khi flash thì bấm **Cancel**).
3. *(Tùy chọn dự phòng)* Chỉ cần chạy `scripts\copy-w737-firmware.ps1` trên Windows nếu trên ổ nội bộ không có phân vùng Windows `DriverStore` (hoặc để dời Backup GPT thủ công ngay từ Windows).

### Bước 3: Boot thẳng vào Cutefish 1.0 trên `SM-W737PZ`
1. Cắm USB trực tiếp (hoặc qua hub USB-C) vào Galaxy Book2.
2. Bật máy và nhấn liên tục phím **`F10`** khi thấy logo Samsung → chọn **`UEFI: USB Hard Drive`**.
3. Ở lần boot đầu tiên, `w737-firmware-sync` sẽ tự động đọc-chỉ 11 file firmware từ Windows `DriverStore`, cập nhật initramfs LZ4 (~15–25 giây) và **tự khởi động lại 1 lần**. Sau khi khởi động lại sẽ vào thẳng màn hình đăng nhập **Cutefish 1.0**:
   * **Tài khoản mặc định:** `cutefish` / **Mật khẩu:** `cutefish` (hãy đổi mật khẩu ngay bằng lệnh `passwd`).

---

## Gói tối ưu Android 13 Tablet (`Waydroid` + `W737` AIO)

Ảnh **Android 13 Tablet** (`scripts/build-android-image.sh`) tích hợp sẵn toàn bộ bộ script tối ưu tại `/usr/local/share/w737-scripts/` (cùng lệnh `sudo w737-setup-all`). Sau khi khởi tạo Waydroid xong, chỉ cần chạy 1 lệnh:

* **Cài đặt đầy đủ từ đầu (`--full`):**
  ```bash
  sudo w737-setup-all
  ```
* **Chỉ nâng cấp các tính năng mới trên máy đã cấu hình sẵn (`--upgrade`):**
  ```bash
  sudo w737-setup-all --upgrade
  ```

Các nâng cấp chính trong bộ script `w737-*.sh`:
1. **Camera Kép + Contrast Auto-Focus (`scripts/w737-camera-bridge.sh`, `scripts/w737-native-camera-fix.sh`):** Hỗ trợ Pixel Camera PWA (`/camera`), bridge V4L2/HAL sang Android, và quét tương phản VCM `dw9807` (`w737-camera-ctl autofocus`, nút `AF` ngay trong Pixel Camera & W737 Control, tự lấy nét khi mở Camera Sau).
2. **Độ sáng tự động thích ứng & Tối ưu Pin/RAM (`scripts/w737-power-tune.sh`):** ZRAM `lz4` tới 4 GiB (`vm.swappiness=60`, `vfs_cache_pressure=100` để giảm độ trễ và tránh `kswapd0` ngốn CPU), tắt `iio-sensor-proxy` dư thừa, bật Wi-Fi `power_save = 3`, giới hạn `journald`, và daemon `w737-autobrightness` (tự nhận cảm biến ALS IIO nếu kernel/DTB hỗ trợ hoặc dùng đường cong theo khung giờ + pin, không bao giờ bật sáng lại màn hình đã tắt đen, tự tạm dừng 30 phút nếu bạn chỉnh độ sáng bằng tay). Không giới hạn mức sạc pin và không bật `s2idle` khi gập nắp (tránh treo GPU Adreno 630 GMU).
3. **Xoay tự do Android 13 (`scripts/w737-free-orientation.sh`):** Backport `services.jar` + cấu hình compat flags mặc định cho Facebook, Messenger và TikTok (`com.ss.android.ugc.trill`).
4. **W737 Control nâng cao & Bảo mật (`scripts/w737-control-upgrade.sh`, `scripts/w737-security-harden.sh`):** Theo dõi dòng pin (mA), ZRAM/RAM/nhiệt độ SoC, bật/tắt Độ sáng tự động, nút `Lấy nét AF`, trình quản lý xoay tự do cho mọi app Android cài thêm, kết nối Wi-Fi thông minh giữ profile cũ và công tắc bật/tắt SSH ngay trên trình duyệt Android (`http://192.168.240.1:8737`).
5. **Widevine L3 DRM (phần mềm SD — `scripts/w737-widevine-l3.sh`):** Cài đặt HAL `android.hardware.drm.IDrmFactory/widevine` (ARM64 AIDL Android 13, tải đúng commit đã ghim SHA-256 lúc cài đặt mà không chứa blob độc quyền trong repo) qua `/var/lib/waydroid/overlay/vendor`. Lưu ý phần cứng W737 trên Linux/Waydroid không có Android TEE/keybox nên không thể đạt Widevine L1 (xem phim Full HD có DRM cần chạy trên phân vùng Windows 11 ARM).
6. **Thử nghiệm Android 16 + Giải mã cứng Qualcomm Venus (`scripts/w737-waydroid-a16.sh`):** Chuyển đổi A/B sang ảnh `dragon-waydroid` LineageOS 23.2 (Android 16 ARM64 có `v4l2_codec2` dùng `/dev/video12` `qcom-venus-decoder` cho H.264/HEVC/VP9), tự sao lưu nguyên vẹn Android 13 để có thể `--rollback` quay về bất kỳ lúc nào.
