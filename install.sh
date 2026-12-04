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

nocow() {
	if [[ $(stat -f -c %T "$1") == btrfs && -z $(ls -A "$1") ]]; then
		chattr +C "$1" || true
	fi
}

mb() {
	[[ ${1^^} =~ ^([0-9]+)([MG])$ ]] || die "bad size: $1"
	if [[ ${BASH_REMATCH[2]} == G ]]; then
		echo $(( 10#${BASH_REMATCH[1]} * 1024 ))
	else
		echo $(( 10#${BASH_REMATCH[1]} ))
	fi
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
	install -d /etc/geeko/servers
	if [[ ! -f /etc/geeko/geeko.conf ]]; then
		put geeko.conf /etc/geeko/geeko.conf
	fi
	put bin/geeko /usr/local/bin/geeko 755
}

kernel() {
	msg kernel
	pkgs tuned irqbalance ethtool e2fsprogs
	put etc/sysctl.d/90-geeko.conf
	put etc/modules-load.d/geeko.conf
	put etc/tmpfiles.d/geeko.conf
	put etc/udev/rules.d/61-geeko-io.rules
	put etc/security/limits.d/90-geeko.conf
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
	printf 'SCX_SCHEDULER=%s\nSCX_FLAGS="%s"\n' "$SCHED" "$SCHED_FLAGS" > /etc/default/scx
	label /etc/default/scx
	systemctl add-wants multi-user.target scx.service
	systemctl restart scx
	sleep 2
	if [[ $(< /sys/kernel/sched_ext/state) != enabled ]]; then
		echo "warning: $SCHED did not attach, check journalctl -u scx" >&2
	fi
}

java() {
	msg "java $JAVA"
	pkgs "java-$JAVA-openjdk-headless"
	put etc/sysusers.d/geeko.conf
	systemd-sysusers /etc/sysusers.d/geeko.conf
	if [[ ! -d /srv/minecraft ]]; then
		install -d -o minecraft -g minecraft -m 750 /srv/minecraft
		nocow /srv/minecraft
		label /srv/minecraft
	fi
	put etc/systemd/system/minecraft@.service
	put etc/systemd/system/minecraft@.socket
	systemctl daemon-reload
	if [[ $HUGEPAGES == static ]]; then
		/usr/local/bin/geeko pages
	fi
}

db() {
	local ram pool logsz bind="127.0.0.1 -::1"
	msg "mariadb + redis"
	pkgs mariadb mariadb-client redis

	ram=$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
	if [[ $DB_MEM == auto ]]; then
		pool=$(( ram / 8 ))
		pool=$(( pool < 256 ? 256 : pool > 8192 ? 8192 : pool ))
	else
		pool=$(mb "$DB_MEM")
	fi
	logsz=$(( pool / 4 ))
	logsz=$(( logsz < 128 ? 128 : logsz > 2048 ? 2048 : logsz ))
	if [[ ! -d /var/lib/mysql ]]; then
		install -d -o mysql -g mysql -m 700 /var/lib/mysql
	fi
	nocow /var/lib/mysql
	label /var/lib/mysql
	sed -e "s/@BIND@/$DB_BIND/" -e "s/@POOL@/${pool}M/" -e "s/@LOG@/${logsz}M/" etc/my.cnf.d/geeko.cnf > /etc/my.cnf.d/geeko.cnf
	label /etc/my.cnf.d/geeko.cnf
	systemctl enable -q mariadb
	systemctl restart mariadb

	if [[ $DB_BIND != 127.0.0.1 ]]; then
		bind=$DB_BIND
		if [[ -z $REDIS_PASS ]]; then
			echo "warning: redis is not on localhost and REDIS_PASS is empty" >&2
		fi
	fi
	install -d -o redis -g redis -m 750 /var/lib/redis/geeko
	nocow /var/lib/redis/geeko
	label /var/lib/redis/geeko
	sed -e "s/@BIND@/$bind/" -e "s/@MEM@/$REDIS_MEM/" etc/redis/geeko.conf > /etc/redis/geeko.conf
	if [[ -n $REDIS_PASS ]]; then
		echo "requirepass $REDIS_PASS" >> /etc/redis/geeko.conf
	fi
	chown root:redis /etc/redis/geeko.conf
	chmod 640 /etc/redis/geeko.conf
	label /etc/redis/geeko.conf
	systemctl enable -q redis@geeko
	systemctl restart redis@geeko
}

net() {
	local p
	msg network
	put etc/systemd/system/geeko-net.service
	systemctl daemon-reload
	systemctl enable -q geeko-net
	systemctl restart geeko-net
	if systemctl -q is-active firewalld; then
		for p in $PORTS; do
			firewall-cmd -q --permanent --add-port="$p"
		done
		firewall-cmd -q --reload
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
	mods=(kernel scx java db net)
fi
for m in "${mods[@]}"; do
	[[ $m =~ ^(kernel|scx|java|db|net)$ ]] || die "unknown module: $m"
done

base
for m in "${mods[@]}"; do
	"$m"
done

if [[ $reboot ]]; then
	msg "kernel cmdline changed, reboot when you can"
fi
