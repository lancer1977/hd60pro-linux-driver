#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# One-command install of the mz0380 driver on systemd distributions, including
# image-based ones with a read-only /usr (Bazzite, Fedora Atomic).
#
#   sudo ./scripts/hd60pro.sh install [--no-load]
#   ./scripts/hd60pro.sh status
#   sudo ./scripts/hd60pro.sh uninstall
#
# Nothing is written under /usr or /lib/modules. The sources, one built module
# per kernel and a copy of this script live in /var/lib/hd60pro; a systemd
# service loads the module at boot, building it first after a kernel update.
#
# This never writes card firmware and never starts a capture, so it costs no
# encoder spawns.

set -euo pipefail

# HD60_ROOT prefixes every system path; scripts/hd60pro-test.sh uses it.
R=${HD60_ROOT:-}
STATE=$R/var/lib/hd60pro
UNIT=$R/etc/systemd/system/hd60pro.service
BLOCK=$R/etc/modprobe.d/hd60pro.conf
OPTS=$R/etc/modprobe.d/mz0380.conf
KVER=$(uname -r)
SELF=$(readlink -f "${BASH_SOURCE[0]}")
TREE=$(dirname "$(dirname "$SELF")")
BUILD_DIR=
# The earlier hand install on our own Bazzite box, which install replaces.
OLD_UNIT=$R/etc/systemd/system/mz0380-load.service
OLD_MODULES=$R/usr/local/lib/mz0380
OLD_BLOCK=$R/etc/modprobe.d/hd60pro-block-sc0710.conf
# Outside $STATE, so that uninstall does not delete it.
BACKUP=$R/var/lib/hd60pro-backup

say()  { echo "hd60pro: $*"; }
warn() { echo "hd60pro: warning: $*" >&2; }
die()  { echo "hd60pro: ERROR: $*" >&2; exit 1; }
trap '[ -z "$BUILD_DIR" ] || rm -rf "$BUILD_DIR"' EXIT

need_root() {
	[ -n "$R" ] || [ "$(id -u)" = 0 ] || die "run this with sudo"
}

# PCI addresses of HD60 Pro cards.
cards() {
	local d
	for d in "$R"/sys/bus/pci/devices/*; do
		[ -r "$d/vendor" ] || continue
		[ "$(cat "$d/vendor")" = 0x12ab ] || continue
		case $(cat "$d/device") in 0x0380 | 0x0381) basename "$d" ;; esac
	done
}

secure_boot_on() {
	command -v mokutil >/dev/null 2>&1 &&
		mokutil --sb-state 2>/dev/null | grep -qi 'SecureBoot enabled'
}

source_id() {
	(cd "$1" && sha256sum Makefile src/*.c src/*.h | sha256sum | cut -c1-16)
}

module_path() { echo "$STATE/modules/$KVER-$1/mz0380.ko"; }

# Pacman kernels (CachyOS, Arch) record their package base in pkgbase; their
# headers package is that name plus -headers.
headers_hint() {
	local pb=$R/usr/lib/modules/$KVER/pkgbase
	if [ -r "$pb" ]; then
		echo "install the $(cat "$pb")-headers package"
	else
		echo "Fedora: kernel-devel, Debian/Ubuntu: linux-headers-$KVER, Arch: linux-headers"
	fi
}

# Build the module for the running kernel from $1, unless already built.
build() {
	local src=$1 ko log vermagic
	ko=$(module_path "$(source_id "$src")")
	[ -f "$ko" ] && return 0

	# A pacman kernel upgrade removes the running kernel's module tree until the
	# next boot, so no headers can be found for it either.
	[ -d "$R/lib/modules/$KVER" ] ||
		die "the running kernel $KVER has no module tree: its package was upgraded while it runs. Reboot, then install again"
	[ -e "$R/lib/modules/$KVER/build/Makefile" ] ||
		die "no kernel headers for $KVER ($(headers_hint))"
	command -v make >/dev/null || die "make is not installed"
	# A clang-built kernel (CONFIG_CC_IS_CLANG, as on CachyOS) gets a clang and
	# lld build from the Makefile, so gcc alone will not do.
	if grep -qsx 'CONFIG_CC_IS_CLANG=y' "$R/lib/modules/$KVER/build/include/config/auto.conf"; then
		{ command -v clang && command -v ld.lld; } >/dev/null ||
			die "kernel $KVER was built with clang, so the module needs clang and lld (Arch: pacman -S clang lld)"
	else
		command -v gcc >/dev/null || command -v clang >/dev/null ||
			die "no C compiler is installed"
	fi

	mkdir -p "$STATE/modules"
	BUILD_DIR=$(mktemp -d "$STATE/build.XXXXXX")
	cp -r "$src/Makefile" "$src/src" "$BUILD_DIR/"
	log=$STATE/build.log
	say "building for kernel $KVER"
	if ! make -C "$BUILD_DIR" KVER="$KVER" >"$log" 2>&1; then
		tail -n 25 "$log" >&2
		die "the build failed for kernel $KVER; full log in $log"
	fi
	vermagic=$(modinfo -F vermagic "$BUILD_DIR/mz0380.ko" | cut -d' ' -f1)
	[ "$vermagic" = "$KVER" ] ||
		die "built a module for '$vermagic', but the running kernel is '$KVER'"

	mkdir -p "$(dirname "$ko")"
	install -m 644 "$BUILD_DIR/mz0380.ko" "$ko"
	# SELinux: label it as a kernel module so it may be loaded.
	chcon -t modules_object_t "$ko" 2>/dev/null || true
	rm -rf "$BUILD_DIR"
	BUILD_DIR=

	# Keep the three newest builds, enough for a rollback to an older kernel.
	# shellcheck disable=SC2012 # names are kernel release + hex id
	ls -1dt "$STATE"/modules/*/ | tail -n +4 | xargs -r rm -rf
}

load() {
	local ko dep opts
	if [ -e "$R/sys/module/mz0380" ]; then
		say "mz0380 is already loaded and was left alone; a new build takes effect after a reboot"
		return 0
	fi
	[ ! -e "$R/sys/module/sc0710" ] ||
		warn "sc0710 is loaded and may be holding the card; reboot if no video device appears"

	ko=$(module_path "$(source_id "$STATE/src")")
	for dep in $(modinfo -F depends "$ko" | tr ',' ' '); do
		modprobe "$dep" || die "could not load the kernel module '$dep'"
	done
	opts=$(modprobe --show-config 2>/dev/null |
		awk '$1 == "options" && $2 == "mz0380" { $1 = $2 = ""; print }')
	# shellcheck disable=SC2086 # one word per module option
	insmod "$ko" $opts ||
		die "the kernel refused the module; see: dmesg | tail"
	say "mz0380 loaded"
}

# Runs only once the new service is in place, so the card is never left without
# a way to load. A unit that does not point at the hand-built modules is someone
# else's and stays. Everything removed is copied to $BACKUP first.
remove_hand_install() {
	local f
	[ -f "$OLD_UNIT" ] && grep -q /usr/local/lib/mz0380 "$OLD_UNIT" || return 0
	for f in "$OLD_UNIT" "$OLD_MODULES" "$OLD_BLOCK"; do
		[ -e "$f" ] || continue
		mkdir -p "$BACKUP$(dirname "${f#"$R"}")"
		cp -a "$f" "$BACKUP$(dirname "${f#"$R"}")/"
	done
	systemctl disable mz0380-load.service
	rm -f "$OLD_UNIT"
	rm -rf "$OLD_MODULES"
	[ "$(grep -v '^[[:space:]]*\(#.*\)\?$' "$OLD_BLOCK" 2>/dev/null)" != "blacklist sc0710" ] ||
		rm -f "$OLD_BLOCK"
	systemctl daemon-reload
	say "replaced the earlier hand install (mz0380-load.service); copy kept in $BACKUP"
}

cmd_install() {
	local do_load=1 other new
	[ "${1:-}" != --no-load ] || do_load=0
	need_root

	{ [ -f "$TREE/Makefile" ] && [ -d "$TREE/src" ]; } ||
		die "run install from a checkout of the driver repository"
	[ ! -e "$R/etc/NIXOS" ] || die "on NixOS use the flake; see README, NixOS"
	command -v systemctl >/dev/null || die "systemd is required"
	! secure_boot_on ||
		die "Secure Boot is on, so an unsigned module cannot load; turn it off or sign the module"
	[ -n "$(cards)" ] || die "no HD60 Pro (12ab:0380/0381) found in this PC"
	other=$(modinfo -k "$KVER" -n mz0380 2>/dev/null || true)
	[ -z "$other" ] ||
		die "another mz0380 install exists ($other); remove it first (sudo make dkms-uninstall, or sudo make uninstall)"

	# Build from a staged copy first: a failed build changes nothing that an
	# earlier install relies on.
	mkdir -p "$STATE"
	new=$STATE/src.new
	rm -rf "$new"
	mkdir -p "$new"
	cp -r "$TREE/Makefile" "$TREE/src" "$new/"
	rm -f "$new"/src/*.o "$new"/src/.*.cmd
	build "$new"
	rm -rf "$STATE/src"
	mv "$new" "$STATE/src"
	[ "$SELF" -ef "$STATE/hd60pro.sh" ] || install -m 755 "$SELF" "$STATE/hd60pro.sh"

	mkdir -p "$(dirname "$BLOCK")" "$(dirname "$UNIT")"
	cat >"$BLOCK" <<-'CONF'
		# Installed by hd60pro.sh. sc0710 claims the HD60 Pro by mistake.
		blacklist sc0710
		install sc0710 /bin/false
	CONF
	[ -e "$OPTS" ] || [ ! -f "$TREE/mz0380.modprobe.conf" ] ||
		install -m 644 "$TREE/mz0380.modprobe.conf" "$OPTS"

	# Type=simple so that a slow or failed build never holds up the boot.
	cat >"$UNIT" <<-'CONF'
		[Unit]
		Description=Build and load the HD60 Pro capture driver (mz0380)
		After=local-fs.target systemd-modules-load.service

		[Service]
		Type=simple
		RemainAfterExit=yes
		ExecStart=/bin/bash /var/lib/hd60pro/hd60pro.sh boot

		[Install]
		WantedBy=multi-user.target
	CONF
	systemctl daemon-reload
	systemctl enable hd60pro.service
	remove_hand_install

	say "installed; it loads at every boot and rebuilds after kernel updates"
	if [ "$do_load" = 1 ]; then
		load
	fi
	say "check it with: $STATE/hd60pro.sh status"
}

cmd_boot() {
	need_root
	[ -d "$STATE/src" ] || die "not installed"
	! secure_boot_on || die "Secure Boot is on; the module cannot load"
	build "$STATE/src"
	load
}

cmd_uninstall() {
	need_root
	if [ -f "$UNIT" ]; then
		systemctl disable hd60pro.service
		rm -f "$UNIT"
		systemctl daemon-reload
	fi
	rm -f "$BLOCK"
	# Keep an options file that was edited.
	if [ -f "$OPTS" ] && cmp -s "$OPTS" "$TREE/mz0380.modprobe.conf"; then
		rm -f "$OPTS"
	elif [ -f "$OPTS" ] && ! grep -qv '^[[:space:]]*\(#.*\)\?$' "$OPTS"; then
		rm -f "$OPTS"
	fi
	rm -rf "$STATE"
	say "uninstalled"
	[ ! -d "$BACKUP" ] ||
		say "the earlier hand install is not restored; its files are in $BACKUP"
	[ ! -e "$R/sys/module/mz0380" ] ||
		say "the driver is still loaded and goes away at the next reboot"
}

row() { printf '  %-14s %s\n' "$1" "$2"; }

cmd_status() {
	local bad=0 c d drv found type f
	echo "HD60 Pro driver status (kernel $KVER)"

	found=
	for c in $(cards); do
		d=$R/sys/bus/pci/devices/$c
		drv=none
		[ ! -e "$d/driver" ] || drv=$(basename "$(readlink -f "$d/driver")")
		row card "$c subsystem $(cut -c3- "$d/subsystem_vendor"):$(cut -c3- "$d/subsystem_device"), driver: $drv"
		[ "$drv" = mz0380 ] || bad=1
		type=$(cat "$d/iommu_group/type" 2>/dev/null || echo none)
		case $type in
		DMA*) row iommu "$type (ok)" ;;
		*) row iommu "$type: capture will be refused; enable VT-d/AMD-Vi and see README, IOMMU"; bad=1 ;;
		esac
		found=1
	done
	[ -n "$found" ] || { row card "not found"; bad=1; }

	found=
	for f in "$R"/sys/class/video4linux/video*/name; do
		grep -qs 'HD60 Pro HDMI capture' "$f" || continue
		found=/dev/$(basename "$(dirname "$f")")
	done
	row video "${found:-not present}"
	[ -n "$found" ] || bad=1

	if grep -q 'HD60 Pro HDMI' "$R/proc/asound/cards" 2>/dev/null; then
		row sound "HD60 Pro HDMI"
	else
		row sound "not present"
		bad=1
	fi

	if [ -f "$UNIT" ]; then
		row service "$(systemctl is-enabled hd60pro.service 2>/dev/null || true), $(systemctl is-active hd60pro.service 2>/dev/null || true)"
		if [ -d "$STATE/src" ] && [ -f "$(module_path "$(source_id "$STATE/src")")" ]; then
			row build "ready for this kernel"
		else
			row build "missing for this kernel; see: journalctl -u hd60pro"
			bad=1
		fi
	else
		row service "not installed"
		bad=1
	fi

	[ ! -e "$R/sys/module/sc0710" ] || { row sc0710 "loaded (should be blocked; reboot)"; bad=1; }
	[ ! -r "$R/proc/mz0380-state" ] ||
		grep -i 'enc spawns' "$R/proc/mz0380-state" | sed 's/^[[:space:]]*/  /' || true

	if [ "$bad" = 0 ]; then echo "OK"; else echo "NOT OK"; fi
	return "$bad"
}

case ${1:-} in
install)   shift; cmd_install "$@" ;;
uninstall) cmd_uninstall ;;
status)    cmd_status ;;
boot)      cmd_boot ;;
*)         echo "usage: $0 install [--no-load] | status | uninstall" >&2; exit 2 ;;
esac
