# Wild OS Mobile for Xiaomi POCO X3 Pro (`vayu`)

Experimental GitHub Actions port combining:
- **Userspace:** [Wild OS Mobile](https://github.com/wildorigins/wildos-mobile) (`v2026.12.19.1147`, Debian Trixie + `wild-shell` + `wild-compositor` + Qt 6)
- **Kernel:** [`soc/qualcomm-sm8150/linux`](https://gitlab.postmarketos.org/soc/qualcomm-sm8150/linux) (`v7.0.0-sm8150`) with targeted `vayu` patches:
  - Samsung UFS 3.1 `ufshcd.c` `pseudo_sdev` error-handler deadlock fix (from [`vayu-debian-server`](https://github.com/p1ndotdev/vayu-debian-server)) + `limit-hs-gear = <3>` + boot-time `clkscale_enable=0` / `auto_hibern8=0`
  - USB-C OTG fix (removes `try-power-role = "sink";`)
  - Built-in `panel-tianma-nt36672` & `panel-huaxing-nt36672`, `CONFIG_OVERLAY_FS=y`, `CONFIG_PSTORE_RAM=y`, `PANIC_TIMEOUT=0`
  - Verbose `console=tty0` boot output (no silent splash screen) + `initramfs` USB RNDIS debug shell (`telnet 172.16.42.1`)
- **Firmware:** pinned `firmware-xiaomi-vayu` (`9240ae83`) + `linux-firmware` (`a630_sqe.fw`, `a640_gmu.bin`, `crbtfw21.tlv`, `crnv21.bin`)

> **Status:** Experimental bring-up — **awaiting first build & on-device boot test**. Mainline `vayu` still lacks camera and cellular modem (calls/SMS/mobile data), and `pmaports#5051` (Tianma black backlight screen) may still apply until tested on hardware.

## Which boot image to use
- **`vayu-wildos-tianma-boot.img`** — `dsi_j20s_36_02_0a_video_display` (**your unit**)
- **`vayu-wildos-huaxing-boot.img`** — `dsi_j20s_42_02_0b_video_display`

## Build (GitHub Actions)
1. Push this folder to a new GitHub repository (e.g. `aj750390/wildos-mobile-vayu`).
2. Actions automatically runs **Build Wild OS Mobile for POCO X3 Pro (vayu)** (~25–40 min on `ubuntu-24.04`) and publishes a prerelease with:
   - `vayu-wildos-tianma-boot.img`
   - `vayu-wildos-huaxing-boot.img`
   - `vayu-wildos-rootfs.img` (or `.zst` if ≥ 2 GiB)
   - `SHA256SUMS`

## Before flashing (CRITICAL)
Back up all personal data **plus** TWRP/OrangeFox backups of **`boot`**, **`dtbo`**, **`persist`**, and **`efs`** to your PC.

## Step 1 — Zero-wipe debug test first
In `FASTBOOT` (**Volume Down + Power**):
```bat
fastboot boot vayu-wildos-tianma-boot.img
```
- Because `userdata` does not have `WILDOS_ROOT` yet, the initramfs waits 20 s, prints logs on screen, and starts a **USB RNDIS debug shell at `172.16.42.1:23`** (`telnet 172.16.42.1`).
- *(If the bootloader bounces back to `FASTBOOT` or stays black with Android's `dtbo` still present, Wild OS's own `docs/device-bringup.md` notes Qualcomm ABL tries to overlay Android's `dtbo` onto the mainline DTB — only test `fastboot erase dtbo` once you have a verified `dtbo.img` backup!)*

## Step 2 — Full flash via `fastbootd` (wipes `userdata`)
```bat
# Enter fastbootd (verify `fastboot getvar is-userspace` prints `yes`)
fastboot reboot fastboot

# Optional only if ABL rejects mainline DTB due to Android dtbo overlay:
# fastboot erase dtbo

fastboot flash boot vayu-wildos-tianma-boot.img
fastboot flash userdata vayu-wildos-rootfs.img
fastboot reboot
```
- **Dev logins:** `root` / `00000000` (SSH enabled) and `wild` / `0000`.
- **Debug console:** `getty@tty1` is unmasked and `DefaultTimeoutStartSec=15s` prevents any service from hanging boot.

## Reverting to Android
```bat
fastboot flash boot <backup-boot.img>
fastboot flash dtbo <backup-dtbo.img>
```
Then Format Data in recovery and re-flash your Android ROM.

