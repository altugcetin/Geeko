#!/bin/bash
set -euo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cd "$(dirname "$(readlink -f "$0")")"

msg() {
	printf '\033[1m==> %s\033[0m\n' "$*"
}

die() {
	echo "error: $*" >&2
	exit 1
}

pkgs() {
	zypper -n -q in --no-recommends "$@"
}

label() {
	if command -v selinuxenabled > /dev/null && selinuxenabled; then
		restorecon -F "$@"
	fi
}

put() {
	local dst=${2:-/$1}
	install -Dm"${3:-644}" "$1" "$dst"
	label "$dst"
}

merge() {
	local cur t w keep out=()
	read -ra cur <<< "$1"
	shift
	for t in "${cur[@]}"; do
		keep=1
		for w in "$@"; do
			if [[ ${t%%=*} == "${w%%=*}" ]]; then
				keep=
			fi
		done
		if [[ $keep ]]; then
			out+=("$t")
		fi
	done
	out+=("$@")
	echo "${out[*]}"
}

cmdline() {
	local want=(transparent_hugepage=madvise iommu=pt skew_tick=1 "mitigations=$MITIGATIONS") cur new
	if [[ -f /etc/kernel/cmdline ]] && command -v sdbootutil > /dev/null; then
		cur=$(< /etc/kernel/cmdline)
		new=$(merge "$cur" "${want[@]}")
		if [[ $new == "$cur" ]]; then
			return
		fi
		echo "$new" > /etc/kernel/cmdline
		sdbootutil update-all-entries
	elif [[ -f /etc/default/grub ]]; then
		if ! grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
			echo 'GRUB_CMDLINE_LINUX_DEFAULT=""' >> /etc/default/grub
		fi
		cur=$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"$/\1/p' /etc/default/grub)
		new=$(merge "$cur" "${want[@]}")
		if [[ $new == "$cur" ]]; then
			return
		fi
		sed -i "/^GRUB_CMDLINE_LINUX_DEFAULT=/c GRUB_CMDLINE_LINUX_DEFAULT=\"$new\"" /etc/default/grub
		if command -v update-bootloader > /dev/null; then
			update-bootloader --refresh
		else
			grub2-mkconfig -o /boot/grub2/grub.cfg
		fi
	else
		echo "add this to the kernel cmdline by hand: ${want[*]}" >&2
		return
	fi
	reboot=1
}

base() {
	msg base
	install -d /etc/geeko
	if [[ ! -f /etc/geeko/geeko.conf ]]; then
		put geeko.conf /etc/geeko/geeko.conf
	fi
	put bin/geeko /usr/local/bin/geeko 755
}

tune() {
	msg tune
	pkgs tuned irqbalance ethtool
	put etc/sysctl.d/90-geeko.conf
	put etc/modules-load.d/geeko.conf
	put etc/tmpfiles.d/geeko.conf
	put etc/udev/rules.d/61-geeko-io.rules
	put etc/tuned/profiles/geeko/tuned.conf
	modprobe -a tcp_bbr sch_fq
	sysctl -q -p /etc/sysctl.d/90-geeko.conf
	systemd-tmpfiles --create /etc/tmpfiles.d/geeko.conf
	udevadm control --reload
	udevadm trigger -s block -c change
	if systemctl -q is-active power-profiles-daemon; then
		systemctl disable -q --now power-profiles-daemon
	fi
	systemctl enable -q --now tuned
	if (( $(nproc) > 1 )); then
		systemctl enable -q --now irqbalance
	fi
	tuned-adm profile geeko
	cmdline
}

scx() {
	if [[ $SCHED == none ]]; then
		systemctl disable -q --now scx 2> /dev/null || true
		return
	fi
	msg "scx ($SCHED)"
	[[ -e /sys/kernel/sched_ext/state ]] || die "this kernel has no sched_ext"
	pkgs scx
	[[ -x /usr/bin/$SCHED ]] || die "no such scheduler: $SCHED"
	put etc/geeko/layered.json
	printf 'SCX_SCHEDULER=%s\nSCX_FLAGS="%s"\n' "$SCHED" "$SCHED_FLAGS" > /etc/default/scx
	label /etc/default/scx
	systemctl add-wants multi-user.target scx.service
	systemctl restart scx
	sleep 2
	if [[ $(< /sys/kernel/sched_ext/state) != enabled ]]; then
		echo "warning: $SCHED did not attach, check journalctl -u scx" >&2
	fi
}

net() {
	msg network
	put etc/systemd/system/geeko-net.service
	systemctl daemon-reload
	systemctl enable -q geeko-net
	systemctl restart geeko-net
}

kernel() {
	local last
	msg kernel
	/usr/local/bin/geeko kernel
	last=$(rpm -q --qf '%{VERSION}-%{RELEASE}-geeko\n' kernel-geeko | sort -V | tail -1)
	if [[ $(uname -r) != "$last" ]]; then
		reboot=1
	fi
}

(( EUID == 0 )) || die "run as root"

reboot=
. ./geeko.conf
if [[ -f /etc/geeko/geeko.conf ]]; then
	. /etc/geeko/geeko.conf
fi

mods=("$@")
if (( ${#mods[@]} == 0 )); then
	mods=(tune scx net)
fi
for m in "${mods[@]}"; do
	[[ $m =~ ^(tune|scx|net|kernel)$ ]] || die "unknown module: $m"
done

base
for m in "${mods[@]}"; do
	"$m"
done

if [[ $reboot ]]; then
	msg "reboot when you can"
fi
