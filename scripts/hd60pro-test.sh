#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# shellcheck disable=SC2016 # stub bodies expand when the stub runs
# Exercises hd60pro.sh against a fake system root with stub tools. No hardware,
# no root, nothing outside a temporary directory is touched.
set -euo pipefail

HERE=$(dirname "$(readlink -f "$0")")
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HD60_ROOT=$T/root LOG=$T/log KV=6.0.0-test
export PATH=$T/bin:$PATH
mkdir -p "$T/bin" "$HD60_ROOT"

stub() { printf '#!/bin/bash\n%s\n' "$2" >"$T/bin/$1"; chmod +x "$T/bin/$1"; }
stub uname 'echo "$KV"'
stub make '[ -z "${FAIL_BUILD:-}" ] || { echo "boom: compile error"; exit 2; }
echo "make $KV" >>"$LOG"; echo ko >"$2/mz0380.ko"'
stub modinfo 'case "$*" in
*vermagic*) echo "$KV SMP" ;; *depends*) echo videodev,snd-pcm ;;
*"-n mz0380"*) [ -n "${OTHER:-}" ] && echo "$OTHER" || exit 1 ;; esac'
stub modprobe '[ "$1" = --show-config ] && echo "options mz0380 enable_audio=1" || echo "modprobe $*" >>"$LOG"'
stub insmod 'echo "insmod $*" >>"$LOG"; mkdir -p "$HD60_ROOT/sys/module/mz0380"'
stub systemctl 'echo "systemctl $*" >>"$LOG"; case $1 in is-enabled) echo enabled ;; is-active) echo active ;; esac'
stub mokutil 'echo "SecureBoot ${SB:-disabled}"'
stub chcon 'exit 0'

fail() { echo "FAIL: $*"; cat "$T/out" 2>/dev/null; exit 1; }
run() { bash "$HERE/hd60pro.sh" "$@" >"$T/out" 2>&1; }
has() { grep -q -- "$1" "$T/out" || fail "output lacks '$1'"; }
count() { grep -c -- "$1" "$LOG" || true; }

mkdir -p "$HD60_ROOT/lib/modules/$KV/build"
touch "$HD60_ROOT/lib/modules/$KV/build/Makefile" "$LOG"

! run install || fail "installed without a card"
has 'no HD60 Pro'

d=$HD60_ROOT/sys/bus/pci/devices/0000:04:00.0
mkdir -p "$d/iommu_group"
echo 0x12ab >"$d/vendor"; echo 0x0380 >"$d/device"
echo 0x1cfa >"$d/subsystem_vendor"; echo 0x0003 >"$d/subsystem_device"
echo DMA-FQ >"$d/iommu_group/type"

! SB=enabled run install || fail "installed with Secure Boot on"
! OTHER=/lib/modules/x/mz0380.ko run install || fail "installed over another install"
! FAIL_BUILD=1 run install || fail "install ignored a failed build"
has 'compile error'
[ ! -e "$HD60_ROOT/etc/systemd/system/hd60pro.service" ] || fail "failed install left a service"
[ ! -e "$HD60_ROOT/etc/modprobe.d/hd60pro.conf" ] || fail "failed install left a block file"
echo "ok - refusals leave the system unchanged"

# A clang-built kernel (CachyOS) needs clang and lld; gcc alone is refused. The
# PATH here has no clang, so only the check can stop the install.
mkdir -p "$HD60_ROOT/lib/modules/$KV/build/include/config"
echo CONFIG_CC_IS_CLANG=y >"$HD60_ROOT/lib/modules/$KV/build/include/config/auto.conf"
stub gcc 'exit 0'
nc=$T/noclang; mkdir -p "$nc"
for c in bash cat cut basename readlink dirname sha256sum mkdir cp rm mv grep sed tr awk install ls tail xargs mktemp sort id; do
	ln -s "$(command -v "$c")" "$nc/$c"
done
oldpath=$PATH; PATH=$nc:$T/bin
! run install || fail "installed for a clang kernel with gcc alone"
PATH=$oldpath
has 'clang'; has 'lld'
stub clang 'exit 0'; stub ld.lld 'exit 0'
echo "ok - a clang-built kernel needs clang and lld"

# The hand install this replaces on our Bazzite box.
mkdir -p "$HD60_ROOT/etc/systemd/system" "$HD60_ROOT/etc/modprobe.d" "$HD60_ROOT/usr/local/lib/mz0380/$KV"
echo 'ExecStart=/sbin/insmod /usr/local/lib/mz0380/%v/mz0380.ko' >"$HD60_ROOT/etc/systemd/system/mz0380-load.service"
echo 'blacklist sc0710' >"$HD60_ROOT/etc/modprobe.d/hd60pro-block-sc0710.conf"

run install || fail install
[ ! -e "$HD60_ROOT/etc/systemd/system/mz0380-load.service" ] || fail "old unit still there"
[ ! -e "$HD60_ROOT/usr/local/lib/mz0380" ] || fail "old module still there"
[ ! -e "$HD60_ROOT/etc/modprobe.d/hd60pro-block-sc0710.conf" ] || fail "old block file still there"
run install || fail "second install"
[ "$(count '^make')" = 1 ] || fail "rebuilt unchanged sources"
[ "$(count '^insmod')" = 1 ] || fail "reloaded a loaded module"
grep -q 'insmod .*enable_audio=1' "$LOG" || fail "module options not passed"
b=$HD60_ROOT/var/lib/hd60pro-backup
for f in etc/systemd/system/mz0380-load.service etc/modprobe.d/hd60pro-block-sc0710.conf "usr/local/lib/mz0380/$KV"; do
	[ -e "$b/$f" ] || fail "no backup of $f"
done
echo "ok - install is safe to run twice"

! run status || fail "status OK with no video device"
mkdir -p "$T/drivers/mz0380" "$HD60_ROOT/sys/class/video4linux/video0" "$HD60_ROOT/proc/asound"
ln -s "$T/drivers/mz0380" "$d/driver"
echo 'HD60 Pro HDMI capture' >"$HD60_ROOT/sys/class/video4linux/video0/name"
echo ' 2 [HDMI  ]: mz0380 - HD60 Pro HDMI' >"$HD60_ROOT/proc/asound/cards"
run status || fail "status not OK on a healthy system"
has '/dev/video0'; has '1cfa:0003'
echo "ok - status"

export KV=6.1.0-test
rm -rf "$HD60_ROOT/sys/module"
mkdir -p "$HD60_ROOT/lib/modules/$KV/build"
! run boot || fail "boot built without headers"
has 'no kernel headers'
# A pacman kernel names its headers package after pkgbase (CachyOS: linux-cachyos).
mkdir -p "$HD60_ROOT/usr/lib/modules/$KV"
echo linux-cachyos >"$HD60_ROOT/usr/lib/modules/$KV/pkgbase"
! run boot || fail "boot built without headers"
has 'linux-cachyos-headers'
rm -rf "$HD60_ROOT/usr/lib/modules/$KV"
touch "$HD60_ROOT/lib/modules/$KV/build/Makefile"
bash "$HD60_ROOT/var/lib/hd60pro/hd60pro.sh" boot >"$T/out" 2>&1 || fail "boot after kernel update"
grep -q "make $KV" "$LOG" || fail "no rebuild for the new kernel"
echo "ok - rebuilds after a kernel update"

# A pacman upgrade while running removes this kernel's module tree until reboot.
export KV=6.2.0-test
! run boot || fail "boot built with no module tree"
has 'Reboot'
echo "ok - a removed module tree says to reboot"

run uninstall || fail uninstall
has 'not restored'
run uninstall || fail "second uninstall"
[ -f "$b/etc/systemd/system/mz0380-load.service" ] || fail "uninstall removed the backup"
left=$(find "$HD60_ROOT/etc" "$HD60_ROOT/var" -path "$b" -prune -o -type f -print)
[ -z "$left" ] || fail "left behind: $left"
echo "ok - uninstall is complete and safe to run twice"
