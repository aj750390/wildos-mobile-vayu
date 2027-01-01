#!/bin/busybox sh
# Minimal bring-up initramfs for POCO X3 Pro (vayu) Wild OS Mobile.
# - Logs directly to fbcon (/dev/tty0) and UART (/dev/ttyMSM0).
# - Disables Samsung UFS 3.1 clkscale/auto_hibern8 for stability.
# - Mounts ext4 rootfs labeled WILDOS_ROOT and switch_root to systemd.
# - Falls back to USB RNDIS (172.16.42.1/24) + telnetd if rootfs is missing
#   (e.g., during zero-wipe `fastboot boot`) or if mount fails.

export PATH=/bin:/sbin:/usr/bin:/usr/sbin
/bin/busybox --install -s /bin

mkdir -p /proc /sys /dev /run /tmp /newroot /sys/kernel/config
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -t tmpfs tmpfs /run
mount -t configfs configfs /sys/kernel/config 2>/dev/null || true

log() {
    echo "[wildos-vayu] $*"
    [ -c /dev/tty0 ] && echo "[wildos-vayu] $*" > /dev/tty0 2>/dev/null || true
    [ -c /dev/ttyMSM0 ] && echo "[wildos-vayu] $*" > /dev/ttyMSM0 2>/dev/null || true
}

start_usb_debug() {
    log "Starting USB RNDIS debug gadget at 172.16.42.1/24 (telnet port 23)..."
    G=/sys/kernel/config/usb_gadget/g1
    mkdir -p "$G"
    echo 0x1d6b > "$G/idVendor"
    echo 0x0104 > "$G/idProduct"
    echo 0x0100 > "$G/bcdDevice"
    echo 0x0200 > "$G/bcdUSB"
    mkdir -p "$G/strings/0x409"
    echo "vayu-wildos" > "$G/strings/0x409/serialnumber"
    echo "Xiaomi" > "$G/strings/0x409/manufacturer"
    echo "POCO X3 Pro WildOS Debug" > "$G/strings/0x409/product"
    mkdir -p "$G/configs/c.1/strings/0x409"
    echo "RNDIS" > "$G/configs/c.1/strings/0x409/configuration"
    mkdir -p "$G/functions/rndis.usb0"
    echo "02:56:41:59:55:01" > "$G/functions/rndis.usb0/host_addr"
    echo "02:56:41:59:55:02" > "$G/functions/rndis.usb0/dev_addr"
    # Windows RNDIS OS descriptors
    echo 1 > "$G/os_desc/use" 2>/dev/null || true
    echo 0xcd > "$G/os_desc/b_vendor_code" 2>/dev/null || true
    echo "MSFT100" > "$G/os_desc/qw_sign" 2>/dev/null || true
    echo "RNDIS" > "$G/functions/rndis.usb0/os_desc/interface.rndis/compatible_id" 2>/dev/null || true
    echo "5162001" > "$G/functions/rndis.usb0/os_desc/interface.rndis/sub_compatible_id" 2>/dev/null || true
    ln -sf "$G/functions/rndis.usb0" "$G/configs/c.1/"
    ln -sf "$G/configs/c.1" "$G/os_desc/" 2>/dev/null || true
    UDC=$(ls /sys/class/udc 2>/dev/null | head -n 1)
    if [ -n "$UDC" ]; then
        echo "$UDC" > "$G/UDC"
        log "Bound USB gadget to $UDC"
    else
        log "WARNING: No UDC found under /sys/class/udc"
    fi
    sleep 1
    ip addr add 172.16.42.1/24 dev usb0 2>/dev/null || ifconfig usb0 172.16.42.1 netmask 255.255.255.0 up 2>/dev/null || true
    ip link set usb0 up 2>/dev/null || true
    # Assign 172.16.42.2 automatically on Windows/Linux (no gateway/DNS so PC internet stays intact)
    if /bin/busybox --list 2>/dev/null | grep -qx udhcpd; then
        mkdir -p /var/lib/misc
        : > /var/lib/misc/udhcpd.leases
        cat > /tmp/udhcpd.conf <<'EOF'
start 172.16.42.2
end 172.16.42.10
interface usb0
lease_file /var/lib/misc/udhcpd.leases
option subnet 255.255.255.0
option lease 3600
EOF
        udhcpd /tmp/udhcpd.conf 2>/dev/null || true
    fi
    dmesg > /tmp/dmesg-usb.txt 2>/dev/null || true
    mkdir -p /dev/pts
    mount -t devpts devpts /dev/pts 2>/dev/null || true
    telnetd -b 172.16.42.1:23 -l /bin/sh 2>/dev/null || telnetd -l /bin/sh 2>/dev/null || true
    log "Debug shell ready: telnet 172.16.42.1"
    exec /bin/sh
}

log "Booting Wild OS Mobile initramfs on POCO X3 Pro (vayu)..."
dmesg > /tmp/dmesg-init.txt 2>/dev/null || true
cat /proc/version | while read -r line; do log "$line"; done

# Samsung UFS 3.1 stability workarounds before heavy I/O
for d in /sys/devices/platform/soc@0/*.ufshc; do
    [ -d "$d" ] || continue
    [ -w "$d/clkscale_enable" ] && echo 0 > "$d/clkscale_enable" 2>/dev/null && log "UFS: clkscale_enable=0"
    [ -w "$d/auto_hibern8" ] && echo 0 > "$d/auto_hibern8" 2>/dev/null && log "UFS: auto_hibern8=0"
done

log "Waiting for ext4 rootfs (LABEL=WILDOS_ROOT)..."
ROOT_DEV=""
i=0
while [ "$i" -lt 20 ]; do
    ROOT_DEV=$(findfs LABEL=WILDOS_ROOT 2>/dev/null || true)
    if [ -n "$ROOT_DEV" ] && [ -b "$ROOT_DEV" ]; then
        break
    fi
    # Fallback: check blkid directly if findfs isn't populated yet
    for p in /dev/sda* /dev/mmcblk*p*; do
        [ -b "$p" ] || continue
        if blkid "$p" 2>/dev/null | grep -q 'LABEL="WILDOS_ROOT"'; then
            ROOT_DEV="$p"
            break 2
        fi
    done
    sleep 1
    i=$((i + 1))
done

if [ -z "$ROOT_DEV" ]; then
    log "WILDOS_ROOT not found after 20s (normal on zero-wipe fastboot boot test)."
    start_usb_debug
fi

log "Found rootfs at $ROOT_DEV; mounting..."
if ! mount -t ext4 -o rw,noatime "$ROOT_DEV" /newroot; then
    log "ERROR: Failed to mount $ROOT_DEV as ext4!"
    start_usb_debug
fi

if [ ! -x /newroot/sbin/init ] && [ ! -x /newroot/lib/systemd/systemd ]; then
    log "ERROR: No /sbin/init or systemd found inside $ROOT_DEV!"
    umount /newroot 2>/dev/null || true
    start_usb_debug
fi

INIT=/sbin/init
[ -x /newroot/lib/systemd/systemd ] && INIT=/lib/systemd/systemd
log "Switching root to $ROOT_DEV ($INIT)..."
umount /sys/kernel/config 2>/dev/null || true
mount --move /dev /newroot/dev
mount --move /proc /newroot/proc
mount --move /sys /newroot/sys
mount --move /run /newroot/run
exec switch_root /newroot "$INIT"
log "ERROR: switch_root failed!"
start_usb_debug
