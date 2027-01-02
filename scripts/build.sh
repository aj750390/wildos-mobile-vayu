#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="${PWD}"
WORK="${REPO_ROOT}/work"
OUT="${REPO_ROOT}/out"
mkdir -p "$WORK" "$OUT"

# Pinned upstream sources (all verified HTTP 200 on 2027-01-01)
LINUX_TAG="v7.0.0-sm8150"
LINUX_URL="https://gitlab.postmarketos.org/soc/qualcomm-sm8150/linux/-/archive/${LINUX_TAG}/linux-${LINUX_TAG}.tar.gz"
PMAPORTS_CFG_URL="https://gitlab.postmarketos.org/api/v4/projects/postmarketOS%2Fpmaports/repository/files/device%2Ftesting%2Flinux-postmarketos-qcom-sm8150%2Fconfig-postmarketos-qcom-sm8150.aarch64/raw?ref=main"
PMAPORTS_HIFI_URL="https://gitlab.postmarketos.org/api/v4/projects/postmarketOS%2Fpmaports/repository/files/device%2Ftesting%2Fdevice-xiaomi-vayu%2FHiFi.conf/raw?ref=main"
PMAPORTS_VAYU_UCM_URL="https://gitlab.postmarketos.org/api/v4/projects/postmarketOS%2Fpmaports/repository/files/device%2Ftesting%2Fdevice-xiaomi-vayu%2Fvayu.conf/raw?ref=main"

FW_COMMIT="9240ae83a70189c7513666a245a72de2c7aaf698"
FW_URL="https://gitlab.com/alinasrullayev/firmware-xiaomi-vayu/-/archive/${FW_COMMIT}/firmware-xiaomi-vayu-${FW_COMMIT}.tar.gz"

WILDOS_TAG="v2026.12.19.1147"
WILDOS_ZIP="wildos-oneplus-fajita-2026.12.19.1147.zip"
WILDOS_URL="https://github.com/wildorigins/wildos-mobile/releases/download/${WILDOS_TAG}/${WILDOS_ZIP}"

log() { echo "===> $*"; }
fetch_retry() {
  local out="$1" url="$2"
  curl -sSL -f --retry 6 --retry-delay 20 --retry-max-time 300 --retry-all-errors -o "$out" "$url"
}

log "Checking required tools"
for tool in \
  git curl unzip tar file clang lld llvm-objcopy make bc bison flex python3 \
  simg2img img2simg fsck.erofs mkfs.ext4 e2fsck losetup partprobe lsblk \
  mount mountpoint sudo cpio gzip openssl sha256sum
do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: Required tool '$tool' is not installed." >&2
    exit 1
  fi
done

log "Cloning AOSP mkbootimg tools"
rm -rf "$WORK/mkbootimg"
git clone --depth 1 https://android.googlesource.com/platform/system/tools/mkbootimg "$WORK/mkbootimg"

log "Fetching and patching linux-postmarketos-qcom-sm8150 (${LINUX_TAG})"
mkdir -p "$WORK/src"
if [ ! -d "$WORK/src/linux-${LINUX_TAG}" ]; then
  if ! fetch_retry "$WORK/src/linux.tar.gz" "$LINUX_URL"; then
    rm -f "$WORK/src/linux.tar.gz"
    log "Archive download failed (rate limit?); falling back to git fetch for ${LINUX_TAG}"
    git clone --depth 1 --branch "${LINUX_TAG}" "https://gitlab.postmarketos.org/soc/qualcomm-sm8150/linux.git" "$WORK/src/linux-${LINUX_TAG}"
  else
    tar -xf "$WORK/src/linux.tar.gz" -C "$WORK/src"
    rm -f "$WORK/src/linux.tar.gz"
  fi
fi
KSRC="$WORK/src/linux-${LINUX_TAG}"
fetch_retry "$KSRC/.config" "$PMAPORTS_CFG_URL"
python3 "$REPO_ROOT/scripts/patch-kernel.py" "$KSRC" "$KSRC/.config"

log "Building kernel, DTBs (tianma + huaxing), and modules with LLVM=1"
make -C "$KSRC" ARCH=arm64 LLVM=1 olddefconfig
make -C "$KSRC" ARCH=arm64 LLVM=1 -j"$(nproc)" \
  Image.gz \
  qcom/sm8150-xiaomi-vayu-tianma.dtb \
  qcom/sm8150-xiaomi-vayu-huaxing.dtb \
  modules

KSTAGE="$WORK/kstage"
rm -rf "$KSTAGE"
mkdir -p "$KSTAGE"
make -C "$KSRC" ARCH=arm64 LLVM=1 INSTALL_MOD_PATH="$KSTAGE" INSTALL_MOD_STRIP=1 modules_install
rm -f "$KSTAGE"/lib/modules/*/build "$KSTAGE"/lib/modules/*/source
cat "$KSRC/arch/arm64/boot/Image.gz" "$KSRC/arch/arm64/boot/dts/qcom/sm8150-xiaomi-vayu-tianma.dtb" > "$WORK/Image.gz-dtb-tianma"
cat "$KSRC/arch/arm64/boot/Image.gz" "$KSRC/arch/arm64/boot/dts/qcom/sm8150-xiaomi-vayu-huaxing.dtb" > "$WORK/Image.gz-dtb-huaxing"
KVER="$(make -s -C "$KSRC" kernelrelease)"
log "Built kernel release: $KVER"

log "Fetching Wild OS Mobile ${WILDOS_TAG} (${WILDOS_ZIP})"
mkdir -p "$WORK/wildos/extracted"
fetch_retry "$WORK/wildos/${WILDOS_ZIP}" "$WILDOS_URL"
unzip -q -o "$WORK/wildos/${WILDOS_ZIP}" -d "$WORK/wildos/extracted"
ls -lhR "$WORK/wildos/extracted"

SYS_IMG="$(find "$WORK/wildos/extracted" -type f \( -name 'system*.img' -o -name '*.erofs' \) | head -n 1)"
[ -n "$SYS_IMG" ] || SYS_IMG="$(find "$WORK/wildos/extracted" -type f -name 'userdata.img' | head -n 1)"
[ -n "$SYS_IMG" ] || { echo "ERROR: No system/erofs/userdata image found in Wild OS zip!" >&2; exit 1; }
log "Using Wild OS image: $SYS_IMG"

RAW_SYS="$WORK/wildos/system.raw"
if file "$SYS_IMG" | grep -qi "Android sparse image"; then
  simg2img "$SYS_IMG" "$RAW_SYS"
else
  cp "$SYS_IMG" "$RAW_SYS"
fi

ROOTFS="$WORK/rootfs"
rm -rf "$ROOTFS"
mkdir -p "$ROOTFS" "$WORK/mnt_sys"
if file "$RAW_SYS" | grep -qi "EROFS"; then
  fsck.erofs --extract="$ROOTFS" "$RAW_SYS"
elif sudo mount -o loop,ro "$RAW_SYS" "$WORK/mnt_sys" 2>/dev/null; then
  sudo cp -a "$WORK/mnt_sys/." "$ROOTFS/"
  sudo umount "$WORK/mnt_sys"
elif fsck.erofs --extract="$ROOTFS" "$RAW_SYS" 2>/dev/null; then
  log "Extracted EROFS directly (with trailing metadata)"
else
  SYS_LOOP="$(sudo losetup -fP --show "$RAW_SYS")"
  sudo partprobe "$SYS_LOOP" 2>/dev/null || true
  sleep 1
  EXTRACTED=0
  for p in "${SYS_LOOP}"p*; do
    [ -b "$p" ] || continue
    if file -s "$p" | grep -qi "EROFS"; then
      fsck.erofs --extract="$ROOTFS" "$p"
      EXTRACTED=1
      break
    elif sudo mount -o ro "$p" "$WORK/mnt_sys" 2>/dev/null; then
      sudo cp -a "$WORK/mnt_sys/." "$ROOTFS/"
      sudo umount "$WORK/mnt_sys"
      EXTRACTED=1
      break
    fi
  done
  sudo losetup -d "$SYS_LOOP"
  [ "$EXTRACTED" -eq 1 ] || { echo "ERROR: Could not extract Wild OS filesystem!" >&2; exit 1; }
fi

# Normalize /usr-only layout and usrmerge symlinks
if [ ! -d "$ROOTFS/usr" ] && [ -d "$ROOTFS/bin" ] && [ -d "$ROOTFS/lib" ]; then
  mkdir -p "$WORK/full_rootfs/usr"
  mv "$ROOTFS"/* "$WORK/full_rootfs/usr/"
  rm -rf "$ROOTFS"
  mv "$WORK/full_rootfs" "$ROOTFS"
fi
for d in bin sbin lib; do
  [ ! -e "$ROOTFS/$d" ] && [ -d "$ROOTFS/usr/$d" ] && ln -s "usr/$d" "$ROOTFS/$d"
done
mkdir -p "$ROOTFS"/{dev,proc,sys,run,tmp,etc,var,home,root,mnt,media,boot,opt}
chmod 1777 "$ROOTFS/tmp"

if [ -d "$ROOTFS/usr/share/factory" ]; then
  for sub in etc var home root; do
    [ -d "$ROOTFS/usr/share/factory/$sub" ] && cp -a --update=none "$ROOTFS/usr/share/factory/$sub/." "$ROOTFS/$sub/" || true
  done
fi

log "Installing built kernel modules into rootfs"
rm -rf "$ROOTFS/usr/lib/modules"
mkdir -p "$ROOTFS/usr/lib/modules"
cp -a "$KSTAGE/lib/modules/." "$ROOTFS/usr/lib/modules/"

log "Fetching and installing Xiaomi POCO X3 Pro (vayu) firmware"
mkdir -p "$WORK/fw"
FW_DIR="$WORK/fw/firmware-xiaomi-vayu-${FW_COMMIT}"
if [ ! -d "$FW_DIR" ]; then
  if ! fetch_retry "$WORK/fw/fw-vayu.tar.gz" "$FW_URL"; then
    rm -f "$WORK/fw/fw-vayu.tar.gz"
    log "Firmware archive download failed (HTTP 429?); falling back to git fetch for ${FW_COMMIT}"
    mkdir -p "$FW_DIR"
    git -C "$FW_DIR" init -q
    git -C "$FW_DIR" remote add origin "https://gitlab.com/alinasrullayev/firmware-xiaomi-vayu.git"
    git -C "$FW_DIR" fetch --depth 1 origin "${FW_COMMIT}"
    git -C "$FW_DIR" checkout -q FETCH_HEAD
  else
    tar -xf "$WORK/fw/fw-vayu.tar.gz" -C "$WORK/fw"
    rm -f "$WORK/fw/fw-vayu.tar.gz"
  fi
fi
FW_SRC="$FW_DIR/lib/firmware"
FW_DST="$ROOTFS/usr/lib/firmware"
mkdir -p "$FW_DST/ath10k/WCN3990/hw1.0" "$FW_DST/qcom/sm8150/Xiaomi/vayu" "$FW_DST/novatek" "$FW_DST/qcom" "$FW_DST/qca"
cp -a "$FW_SRC/ath10k/WCN3990/hw1.0/board-2.bin" "$FW_DST/ath10k/WCN3990/hw1.0/"
cp -a "$FW_SRC/ath10k/WCN3990/hw1.0/firmware-5.bin" "$FW_DST/ath10k/WCN3990/hw1.0/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/adsp"* "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/a640_zap.mbn" "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/a640_zap.elf" "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/cdsp"* "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/ipa_"* "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/modem"* "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/qcom/sm8150/xiaomi/vayu/wlanmdsp.mbn" "$FW_DST/qcom/sm8150/Xiaomi/vayu/"
cp -a "$FW_SRC/novatek/j20s_novatek_ts"* "$FW_DST/novatek/"

# Copy Adreno 640 / WCN3990 BT firmware from pinned firmware-xiaomi-vayu (with linux-firmware fallback)
for pair in \
  "qcom/a630_sqe.fw" \
  "qcom/a640_gmu.bin" \
  "qca/crbtfw21.tlv" \
  "qca/crnv21.bin"
do
  if [ -f "$FW_SRC/$pair" ]; then
    cp -a "$FW_SRC/$pair" "$FW_DST/$pair"
  elif [ ! -f "$FW_DST/$pair" ]; then
    curl -sSL -f -o "$FW_DST/$pair" "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/${pair}" || rm -f "$FW_DST/$pair"
  fi
done

# Upstream ALSA UCM2 configs for vayu speakers/mic
mkdir -p "$ROOTFS/usr/share/alsa/ucm2/Xiaomi/vayu" "$ROOTFS/usr/share/alsa/ucm2/conf.d/sm8150"
curl -sSL -f -o "$ROOTFS/usr/share/alsa/ucm2/Xiaomi/vayu/HiFi.conf" "$PMAPORTS_HIFI_URL" || rm -f "$ROOTFS/usr/share/alsa/ucm2/Xiaomi/vayu/HiFi.conf"
curl -sSL -f -o "$ROOTFS/usr/share/alsa/ucm2/conf.d/sm8150/Xiaomi POCO X3 Pro.conf" "$PMAPORTS_VAYU_UCM_URL" || rm -f "$ROOTFS/usr/share/alsa/ucm2/conf.d/sm8150/Xiaomi POCO X3 Pro.conf"

log "Configuring Wild OS Mobile rootfs for vayu"
echo "wildos-vayu" > "$ROOTFS/etc/hostname"
cat > "$ROOTFS/etc/fstab" <<'EOF'
LABEL=WILDOS_ROOT  /  ext4  defaults,noatime  0  1
EOF

mkdir -p "$ROOTFS/etc/modules-load.d"
cat > "$ROOTFS/etc/modules-load.d/vayu-wildos.conf" <<'EOF'
ath10k_snoc
btqca
EOF

# Short timeouts so no broken OnePlus/Pixel unit can stall boot
mkdir -p "$ROOTFS/etc/systemd/system.conf.d"
cat > "$ROOTFS/etc/systemd/system.conf.d/99-vayu.conf" <<'EOF'
[Manager]
DefaultTimeoutStartSec=15s
DefaultTimeoutStopSec=10s
DefaultDeviceTimeoutSec=15s
EOF

# Samsung UFS 3.1 tuning service
cat > "$ROOTFS/etc/systemd/system/vayu-ufs-tune.service" <<'EOF'
[Unit]
Description=Tune Samsung UFS 3.1 on POCO X3 Pro (vayu)
DefaultDependencies=no
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for d in /sys/devices/platform/soc@0/*.ufshc; do [ -w "$d/clkscale_enable" ] && echo 0 > "$d/clkscale_enable"; [ -w "$d/auto_hibern8" ] && echo 0 > "$d/auto_hibern8"; done; true'

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOTFS/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/vayu-ufs-tune.service "$ROOTFS/etc/systemd/system/multi-user.target.wants/vayu-ufs-tune.service"

# Mask OnePlus 6T / Pixel 6 / A-B / verity / Plymouth / firewall units; keep Qualcomm rmtfs/tqftpserv/pd-mapper/qrtr-ns
MASK_RE='^(droid-juicer|fajita|oriole|pixel|gs101|wildos-usb-bridge|wildos-link-usb|wildos-firewall|wildos-vpn-lockdown|wildos-fp-fajita|wild-oops-restart|wildos-ab-mark|wildos-update|wildos-verity|systemd-cryptsetup@userdata|plymouth|hexagon|qbootctl|umtp-responder|nftables|ufw|firewalld).*\.(service|socket|target|timer|path)$'
mkdir -p "$ROOTFS/etc/systemd/system"
for dir in "$ROOTFS/usr/lib/systemd/system" "$ROOTFS/lib/systemd/system" "$ROOTFS/etc/systemd/system"; do
  [ -d "$dir" ] || continue
  while IFS= read -r -d '' unit_path; do
    unit="$(basename "$unit_path")"
    if [[ "$unit" =~ $MASK_RE ]]; then
      rm -f "$ROOTFS/etc/systemd/system"/*.wants/"$unit" 2>/dev/null || true
      ln -sf /dev/null "$ROOTFS/etc/systemd/system/$unit"
    fi
  done < <(find "$dir" -maxdepth 1 \( -type f -o -type l \) -print0)
done

# Keep getty@tty1 masked so it never races greetd/wild-shell on vt1 (upstream setup-session.sh);
# provide getty@tty2 as a clean Ctrl+Alt+F2 fallback console instead.
ln -sf /dev/null "$ROOTFS/etc/systemd/system/getty@tty1.service"
if [ -f "$ROOTFS/usr/lib/systemd/system/getty@.service" ]; then
  mkdir -p "$ROOTFS/etc/systemd/system/getty.target.wants"
  ln -sf /usr/lib/systemd/system/getty@.service "$ROOTFS/etc/systemd/system/getty.target.wants/getty@tty2.service"
fi

# Install busybox-static (for initramfs) + openssh-server inside arm64 rootfs via qemu
log "Installing busybox-static and openssh-server inside arm64 rootfs"
mount --bind /dev "$ROOTFS/dev"
mount --bind /dev/pts "$ROOTFS/dev/pts"
mount -t proc proc "$ROOTFS/proc"
mount -t sysfs sysfs "$ROOTFS/sys"
ORIG_RESOLV=""
rm -f "$WORK/resolv.conf.orig"
if [ -L "$ROOTFS/etc/resolv.conf" ]; then
  ORIG_RESOLV="$(readlink "$ROOTFS/etc/resolv.conf")"
elif [ -f "$ROOTFS/etc/resolv.conf" ]; then
  cp -a "$ROOTFS/etc/resolv.conf" "$WORK/resolv.conf.orig"
fi
rm -f "$ROOTFS/etc/resolv.conf"
cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf" 2>/dev/null || printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > "$ROOTFS/etc/resolv.conf"
for qb in /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64; do
  if [ -x "$qb" ]; then
    cp "$qb" "$ROOTFS/usr/bin/qemu-aarch64-static"
    break
  fi
done
chroot "$ROOTFS" /bin/sh -c 'DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends busybox-static openssh-server && apt-get clean && rm -rf /var/lib/apt/lists/*'
BB_SRC=""
for cand in "$ROOTFS/usr/bin/busybox" "$ROOTFS/bin/busybox"; do
  if [ -f "$cand" ]; then
    BB_SRC="$cand"
    break
  fi
done
[ -n "$BB_SRC" ] || { echo "ERROR: busybox-static binary not found after apt-get install!" >&2; exit 1; }
file "$BB_SRC" | grep -qi "statically linked" || { echo "ERROR: $BB_SRC is not statically linked!" >&2; exit 1; }
cp -a "$BB_SRC" "$WORK/busybox-aarch64-static"
rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"
rm -f "$ROOTFS/etc/resolv.conf"
if [ -n "$ORIG_RESOLV" ]; then
  ln -sf "$ORIG_RESOLV" "$ROOTFS/etc/resolv.conf"
elif [ -f "$WORK/resolv.conf.orig" ]; then
  cp -a "$WORK/resolv.conf.orig" "$ROOTFS/etc/resolv.conf"
fi
umount "$ROOTFS/sys" "$ROOTFS/proc" "$ROOTFS/dev/pts" "$ROOTFS/dev" || true

# Enable SSH (dev login: root / 00000000, wild / 000000)
for unit in ssh.service sshd.service; do
  if [ -f "$ROOTFS/usr/lib/systemd/system/$unit" ] || [ -f "$ROOTFS/lib/systemd/system/$unit" ]; then
    ln -sf "/usr/lib/systemd/system/$unit" "$ROOTFS/etc/systemd/system/multi-user.target.wants/$unit"
    break
  fi
done
mkdir -p "$ROOTFS/etc/ssh/sshd_config.d"
cat > "$ROOTFS/etc/ssh/sshd_config.d/99-vayu-debug.conf" <<'EOF'
PermitRootLogin yes
PasswordAuthentication yes
EOF
# Set dev passwords natively via chpasswd and verify shadow/unix_chkpwd/home ownership
if [ -f "$ROOTFS/etc/shadow" ]; then
  for qb in /usr/bin/qemu-aarch64-static /usr/bin/qemu-aarch64; do
    [ -x "$qb" ] && cp "$qb" "$ROOTFS/usr/bin/qemu-aarch64-static" && break
  done
  if [ -f "$ROOTFS/usr/sbin/chpasswd" ]; then
    chroot "$ROOTFS" /bin/sh -c 'printf "root:00000000\nwild:000000\n" | chpasswd'
  else
    ROOT_HASH="$(openssl passwd -6 00000000)"
    WILD_HASH="$(openssl passwd -6 000000)"
    sed -i "s|^root:[^:]*:|root:${ROOT_HASH}:|" "$ROOTFS/etc/shadow"
    sed -i "s|^wild:[^:]*:|wild:${WILD_HASH}:|" "$ROOTFS/etc/shadow"
  fi
  chroot "$ROOTFS" /bin/sh -c '
    [ -f /etc/shadow ] && chown root:shadow /etc/shadow && chmod 0640 /etc/shadow
    [ -f /usr/sbin/unix_chkpwd ] && chown root:shadow /usr/sbin/unix_chkpwd && chmod 2755 /usr/sbin/unix_chkpwd
    [ -d /home/wild ] && id wild >/dev/null 2>&1 && chown -R wild:wild /home/wild
    true
  '
  rm -f "$ROOTFS/usr/bin/qemu-aarch64-static"
fi
echo "===> Verifying shadow entries & permissions:"
grep -E '^(root|wild):' "$ROOTFS/etc/shadow" || true
ls -l "$ROOTFS/etc/shadow" "$ROOTFS/usr/sbin/unix_chkpwd" 2>/dev/null || true
ls -ld "$ROOTFS/home/wild" 2>/dev/null || true

# Build minimal static-busybox initramfs with live console + USB RNDIS telnet fallback
log "Building initramfs"
IRD="$WORK/initramfs"
rm -rf "$IRD"
mkdir -p "$IRD"/{bin,sbin,dev,proc,sys,run,tmp,newroot,etc}
cp "$WORK/busybox-aarch64-static" "$IRD/bin/busybox"
chmod 755 "$IRD/bin/busybox"
cp "$REPO_ROOT/scripts/initramfs-init.sh" "$IRD/init"
chmod 755 "$IRD/init"
(cd "$IRD" && find . -print0 | cpio --null -ov --format=newc | gzip -9 > "$WORK/initramfs.cpio.gz")

# Pack boot images (exact pmaports deviceinfo offsets, header v0, pagesize 4096)
BASE_CMDLINE="earlycon console=ttyMSM0,115200 console=tty0 fbcon=font:TER16x32 consoleblank=0 loglevel=7 systemd.show_status=1 panic=0 rootwait rw"
pack_boot() {
  local name="$1" panel="$2" extra_cmd="$3"
  log "Packing ${name}"
  python3 "$WORK/mkbootimg/mkbootimg.py" \
    --header_version 0 \
    --base 0x00000000 \
    --kernel_offset 0x00008000 \
    --ramdisk_offset 0x01000000 \
    --second_offset 0x00f00000 \
    --tags_offset 0x00000100 \
    --pagesize 4096 \
    --kernel "$WORK/Image.gz-dtb-${panel}" \
    --ramdisk "$WORK/initramfs.cpio.gz" \
    --cmdline "${BASE_CMDLINE} ${extra_cmd}" \
    --output "$OUT/${name}"
}
pack_boot "vayu-wildos-tianma-boot.img"          "tianma"  "msm.slice_per_pkt=2"
pack_boot "vayu-wildos-tianma-slice1-boot.img"   "tianma"  "msm.slice_per_pkt=1"
pack_boot "vayu-wildos-tianma-notetrig-boot.img" "tianma"  "msm.slice_per_pkt=2 msm.dsi_no_te_trig=1"
pack_boot "vayu-wildos-tianma-contclk-boot.img"  "tianma"  "msm.slice_per_pkt=2 msm.dsi_cont_clk=1"
pack_boot "vayu-wildos-tianma-simplefb-boot.img" "tianma"  "initcall_blacklist=msm_drm_register clk_ignore_unused pd_ignore_unused"
pack_boot "vayu-wildos-huaxing-boot.img"         "huaxing" "msm.slice_per_pkt=2"

# Pack single ext4 rootfs image labeled WILDOS_ROOT (sparse for fastboot flash userdata)
log "Creating ext4 rootfs image (WILDOS_ROOT)"
ROOT_MB=$(( $(du -sm "$ROOTFS" | awk '{print $1}') + 1536 ))
RAW_OUT="$WORK/vayu-wildos-rootfs.raw"
truncate -s "${ROOT_MB}M" "$RAW_OUT"
mkfs.ext4 -F -L WILDOS_ROOT -b 4096 -d "$ROOTFS" "$RAW_OUT"
e2fsck -fy "$RAW_OUT" || true
img2simg "$RAW_OUT" "$OUT/vayu-wildos-rootfs.img"

cd "$OUT"
sha256sum *.img > SHA256SUMS
log "Done! Build artifacts:"
ls -lh "$OUT"
cat "$OUT/SHA256SUMS"
