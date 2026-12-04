#!/bin/bash
set -euo pipefail

here=$(dirname "$(readlink -f "$0")")
top=/usr/src/packages
spec=$top/SPECS/kernel-geeko.spec
out=$top/out

fetch() {
	zypper -n -q ar -f https://download.opensuse.org/source/tumbleweed/repo/oss/ geeko-src
	zypper -n -q in --no-recommends rpm-build tar bzip2 cpio
	zypper -n si kernel-source kernel-default
}

flavor() {
	local p
	cd "$top/SOURCES"
	tar -xjf config.tar.bz2
	cp config/x86_64/default config/x86_64/geeko
	tar -cjf config.tar.bz2 config
	rm -r config
	tar -xjf config.addon.tar.bz2
	install -Dm644 "$here/config" config.addon/x86_64/geeko
	tar -cjf config.addon.tar.bz2 config.addon
	rm -r config.addon
	tar -xjf patches.addon.tar.bz2
	for p in "$here"/patches/*.patch; do
		cp "$p" patches.addon/
		echo "${p##*/}" >> patches.addon/series
	done
	tar -cjf patches.addon.tar.bz2 patches.addon
	rm -r patches.addon
	printf '+x86_64\t\tx86_64/geeko\n' >> config.conf
	touch TOLERATE-UNKNOWN-NEW-CONFIG-OPTIONS
	sed -e 's/^Name:\([[:space:]]*\)kernel-default$/Name:\1kernel-geeko/' \
		-e 's/^%define build_flavor default$/%define build_flavor geeko/' \
		-e "s/^Release:\([[:space:]]*\)\(.*\)$/Release:\1\2.${BUILD:-1}/" \
		-e "s/-name '\*\.ko' -prune/-name '*.ko*' -prune/" \
		"$top/SPECS/kernel-default.spec" > "$spec"
	grep -q '^Name:[[:space:]]*kernel-geeko$' "$spec"
	grep -q '^%define build_flavor geeko$' "$spec"
}

check() {
	local line sym bad=0
	while IFS= read -r line; do
		case $line in
			"# CONFIG_"*" is not set")
				sym=${line#\# }
				sym=${sym%% *}
				if grep -q "^$sym=" "$1"; then
					echo "$sym is still set" >&2
					bad=1
				fi
				;;
			CONFIG_*)
				if ! grep -qxF "$line" "$1"; then
					echo "$line did not stick" >&2
					bad=1
				fi
				;;
		esac
	done < "$here/config"
	return "$bad"
}

objdir() {
	find "$top/BUILD" -path '*/linux-obj/.config' -printf '%h\n' | head -1
}

prep() {
	fetch
	flavor
	rpmbuild -bp "$spec"
	check "$(objdir)/.config"
}

build() {
	local kver
	kver=$(rpmspec -q --srpm --qf '%{VERSION}-%{RELEASE}-geeko' "$spec")
	mkdir -p "/usr/lib/modules/$kver"
	ln -sfn "$(objdir)" "/usr/lib/modules/$kver/build"
	INSTALL_MOD_STRIP=1 rpmbuild -bb --define 'debug_package %{nil}' "$spec"
	rm -rf "$out"
	mkdir -p "$out"
	cp "$top"/RPMS/x86_64/kernel-geeko-[0-9]*.x86_64.rpm "$out"
	rpm2cpio "$out"/kernel-geeko-*.rpm | cpio -i --quiet --to-stdout '*/config' > "$top/config"
	check "$top/config"
	cd "$out"
	sha256sum -- *.rpm > SHA256SUMS
	ls -l
}

case ${1:-} in
	prep | build) "$1" ;;
	*)
		echo "usage: build.sh prep|build" >&2
		exit 1
		;;
esac
