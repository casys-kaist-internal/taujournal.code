#!/bin/bash
# C1 prep for a τ kernel build: the guest's initrd and disk overlay, made the same way for every C1 kernel
# since #411 (bench/workspace/libra08-c1/prep.sh, stagger-c1/prep_c1s.sh, askcap-c1/prep_c1a.sh).
#   1  the pin: bzImage md5 = $KMD5, PINNED, .config against f01f7633's perf build ($K0) up to the
#      compiler's name; sha256 of bzImage and vmlinux into $C1_WORK/build_sha256.txt (c1.sh checks them)
#   2  the modules of $K and of base+ ($B) staged in $ST (nothing written into either tree); signatures checked
#   3  the τ initrd tools/qemu/vm_imgs/initrd.img-6.8.0tjournal+-$TAG (an existing one, e.g. from a diag
#      prep of the same build, is checked against the staged modules, not remade)
#   4  the overlay /mnt/tau_backup/r2-guest/r2-guest-$TAG.qcow2 on r2-guest.qcow2: both kernels' modules,
#      guest jhlee = this host's uid/gid, the VM key, the guest's DB versions checked; $ST removed after it
# A build already prepared (overlay and initrd exist): STEPS="1 2 3" only writes and checks build_sha256.txt.
# Environment: K (the τ build tree, with PINNED), KMD5 (its bzImage md5), TAG (its name) required;
#   C1_WORK as for c1.sh (default bench/workspace/c1/$TAG); STEPS (default "1 2 3 4").
# Run: K=<build> KMD5=<md5> TAG=<name> bash prep.sh 2>&1 | tee -a bench/workspace/c1/<name>.prep.log
set -u
S=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
R=$(cd "$S/../../../.." && pwd)
K=${K:?K = the τ build tree}
KMD5=${KMD5:?KMD5 = its bzImage md5}
TAG=${TAG:?TAG = the τ build name}
W=${C1_WORK:-$R/bench/workspace/c1/$TAG}
G=/mnt/tau_backup/r2-guest
V=$R/tools/qemu/vm_imgs
K0=${K0:-/mnt/tau_backup/build/linux-tau-f01f7633}
B=${BASE_BUILD:-/home/jhlee/codes/linux-6.8.0plus-build}
ST=/mnt/tau_backup/c1/stage-$TAG
O=r2-guest-$TAG.qcow2
MP=/mnt/tau_backup/c1/mnt-overlay-$TAG
GROOT=home/jhlee/codes/djournalplus.code
KREL=6.8.0tjournal+
BREL=$(cat $B/include/config/kernel.release)
INITRD=$V/initrd.img-$KREL-$TAG
STEPS=${STEPS:-1 2 3 4}
log() { echo "[$(date '+%F %T')] $*"; }
die() { log "!!! $*"; exit 1; }
step() { [[ " $STEPS " == *" $1 "* ]]; }
mkdir -p "$W" || die "mkdir $W"

if step 1; then
	log "=== 1 the pin $K"
	[ -f $K/arch/x86/boot/bzImage ] && [ -f $K/vmlinux ] && [ -f $K/modules.order ] && [ -f $K/PINNED ] || die "$K is not a pinned tree"
	[ "$(md5sum < $K/arch/x86/boot/bzImage | cut -c1-32)" = "$KMD5" ] || die "$K's bzImage md5 is not $KMD5"
	head -c 400 $K/PINNED | sed 's/^/PINNED: /'; echo
	echo "bzImage: $(strings $K/arch/x86/boot/bzImage | grep -m1 '^6\.8\.0tjournal')"
	echo "base+: $(strings $B/arch/x86/boot/bzImage | grep -m1 '^6\.8\.0-base')"
	echo ".config against f01f7633's perf build (comments left out):"
	diff <(grep -v '^#' $K0/.config | sort) <(grep -v '^#' $K/.config | sort) | grep '^[<>]' | grep -v CONFIG_CC_VERSION_TEXT &&
		die ".config differs from f01f7633's beyond the compiler's name"
	echo "  same but possibly CONFIG_CC_VERSION_TEXT"
	(cd $K && sha256sum arch/x86/boot/bzImage vmlinux) | tee $W/build_sha256.txt
	log "--- 1 done"
fi

if step 2; then
	log "=== 2 modules staged in $ST"
	mkdir -p $ST || die "mkdir $ST"
	stamp=$W/.stage-stamp
	touch $stamp; sleep 1
	rm -rf "${ST:?}/tau" "${ST:?}/base"
	# the build's own compiler (the perf builds: gcc-9): another one would make Kbuild redo the config
	KCC=gcc; grep -q '^CONFIG_CC_VERSION_TEXT="gcc-9 ' $K/.config && KCC=gcc-9
	echo "modules_install with CC=$KCC ($(grep ^CONFIG_CC_VERSION_TEXT $K/.config))"
	make -C $K -s CC=$KCC LOCALVERSION=+ INSTALL_MOD_PATH=$ST/tau INSTALL_MOD_STRIP=1 modules_install || die "modules_install $K"
	make -C $B -s INSTALL_MOD_PATH=$ST/base INSTALL_MOD_STRIP=1 modules_install || die "modules_install $B"
	for t in $K $B; do
		n=$(find $t -newer $stamp -print 2>/dev/null | head -5)
		[ -z "$n" ] || die "modules_install wrote into $t: $n"
	done
	echo "nothing in $K or $B newer than the step's start"
	ls $ST/tau/lib/modules/ $ST/base/lib/modules/
	[ -d $ST/tau/lib/modules/$KREL ] || die "no $ST/tau/lib/modules/$KREL"
	du -sh $ST/tau/lib/modules/$KREL $ST/base/lib/modules/$BREL
	want=$(openssl x509 -in $K/certs/signing_key.x509 -inform DER -noout -serial | sed 's/^serial=//')
	got=$(modinfo -F sig_key $ST/tau/lib/modules/$KREL/kernel/fs/btrfs/btrfs.ko* 2>/dev/null | tr -d ':')
	echo "$KREL btrfs sig_key $got, build key $want"
	[ -n "$got" ] && [ "$got" = "$want" ] || die "the staged τ btrfs.ko does not carry the build key"
	wantb=$(openssl x509 -in $B/certs/signing_key.x509 -inform DER -noout -serial | sed 's/^serial=//')
	gotb=$(modinfo -F sig_key $ST/base/lib/modules/$BREL/kernel/drivers/net/ethernet/intel/e1000/e1000.ko* 2>/dev/null | tr -d ':')
	echo "$BREL e1000 sig_key $gotb, build key $wantb"
	[ -n "$gotb" ] && [ "$gotb" = "$wantb" ] || die "the staged base+ e1000.ko does not carry its build key"
	echo "τ btrfs vermagic: $(modinfo -F vermagic $ST/tau/lib/modules/$KREL/kernel/fs/btrfs/btrfs.ko*)"
	log "--- 2 done"
fi

if step 3; then
	log "=== 3 τ initrd $INITRD"
	if [ ! -e "$INITRD" ]; then
		sudo dracut -q --force --kver $KREL --kmoddir $ST/tau/lib/modules/$KREL "$INITRD" || die "dracut"
		sudo chown jhlee:jhlee "$INITRD"
	else
		echo "$INITRD exists: checking it against the modules staged now"
	fi
	lsinitrd "$INITRD" > $W/initrd.lst 2>&1
	lsinitrd $V/initrd.img-6.8.0tjournal+-f01f7633 > $W/initrd-f01f7633.lst 2>&1
	sed -n '/^Version:/,/^dracut modules:/p' $W/initrd.lst
	mods() { grep -oE "lib/modules/[^/]+/kernel/[^ ]+\.ko(\.zst)?$" "$1" | sed -E 's|lib/modules/[^/]+/||' | sort; }
	echo "modules: $(mods $W/initrd.lst | wc -l) here, $(mods $W/initrd-f01f7633.lst | wc -l) in f01f7633's"
	diff <(mods $W/initrd-f01f7633.lst) <(mods $W/initrd.lst) && echo "same module list as f01f7633's initrd" || die "module list differs from f01f7633's initrd"
	f=usr/lib/modules/$KREL/kernel/fs/btrfs/btrfs.ko.zst
	a=$(lsinitrd -f $f "$INITRD" | sha256sum | cut -c1-64)
	b=$(sha256sum < $ST/tau/lib/modules/$KREL/kernel/fs/btrfs/btrfs.ko.zst | cut -c1-64)
	echo "btrfs.ko.zst in the initrd $a, staged $b"
	[ "$a" = "$b" ] || die "the initrd's btrfs.ko.zst is not the staged one"
	sha256sum "$INITRD" | tee -a $W/build_sha256.txt
	log "--- 3 done"
fi

if step 4; then
	log "=== 4 overlay $G/$O with the modules of τ $KREL ($TAG) and $BREL"
	sudo modprobe nbd max_part=8 || die "modprobe nbd"
	[ "$(cat /sys/block/nbd0/size)" = 0 ] || die "/dev/nbd0 is in use"
	[ -e $V/$O ] && [ "$(readlink $V/$O)" != $G/$O ] && die "$V/$O exists and is not the link to $G/$O"
	[ -e $G/$O ] && die "$G/$O exists"
	(cd $G && qemu-img create -q -f qcow2 -b r2-guest.qcow2 -F qcow2 "$O") || die "overlay $O"
	ln -sfn $G/$O $V/$O
	mkdir -p $MP
	sudo qemu-nbd -c /dev/nbd0 $G/$O && sleep 2 && sudo mount /dev/nbd0 $MP || die "mount $O"
	echo "base layer modules: $(ls $MP/lib/modules | tr '\n' ' ')"
	for d in lib/modules etc/passwd etc/group; do
		r=$(sudo readlink -f "$MP/$d")
		case "$r" in "$MP"/*) ;; *) sudo umount $MP; sudo qemu-nbd -d /dev/nbd0 > /dev/null; die "$MP/$d resolves outside the guest's root ($r)" ;; esac
	done
	rc=0
	sudo rm -rf "${MP:?}/lib/modules/$KREL" "${MP:?}/lib/modules/$BREL"
	sudo cp -a $ST/tau/lib/modules/$KREL $MP/lib/modules/ || rc=1
	sudo cp -a $ST/base/lib/modules/$BREL $MP/lib/modules/ || rc=1
	sudo chown -R root:root $MP/lib/modules/$KREL $MP/lib/modules/$BREL || rc=1
	sudo rm -f $MP/lib/modules/$KREL/build $MP/lib/modules/$BREL/build
	du -sh $MP/lib/modules/$KREL $MP/lib/modules/$BREL
	g_ug=$(awk -F: '$1 == "jhlee" {print $3 ":" $4}' $MP/etc/passwd)
	h_ug="$(id -u jhlee):$(id -g jhlee)"
	echo "guest jhlee uid:gid $g_ug (this host's: $h_ug)"
	if [ -z "$g_ug" ]; then
		echo "!!! no jhlee in the guest"; rc=1
	elif [ "$g_ug" != "$h_ug" ]; then
		ou=${g_ug%:*} og=${g_ug#*:} nu=${h_ug%:*} ng=${h_ug#*:}
		if awk -F: -v u=$nu '$3 == u' $MP/etc/passwd | grep -q . || awk -F: -v g=$ng '$3 == g' $MP/etc/group | grep -q .; then
			echo "!!! uid $nu or gid $ng is taken in the guest"; rc=1
		else
			sudo sed -i -E "s/^(jhlee:[^:]*:)$ou:$og:/\1$nu:$ng:/" $MP/etc/passwd
			sudo sed -i -E "s/^(jhlee:[^:]*:)$og:/\1$ng:/" $MP/etc/group
			sudo find $MP -uid $ou -exec chown -h $nu {} + || rc=1
			sudo find $MP -gid $og -exec chgrp -h $ng {} + || rc=1
			echo "guest jhlee now $(awk -F: '$1 == "jhlee" {print $3 ":" $4}' $MP/etc/passwd)"
			[ "$(awk -F: '$1 == "jhlee" {print $3 ":" $4}' $MP/etc/passwd)" = "$h_ug" ] || rc=1
		fi
	fi
	AKG=/home/jhlee/.ssh/authorized_keys
	KEY=$(cat ~/.ssh/tau_vm_ed25519.pub)
	echo "guest authorized_keys: $AKG -> $(sudo chroot $MP readlink -f $AKG)"
	if sudo chroot $MP grep -qxF "$KEY" $AKG 2>/dev/null; then
		echo "this host's VM key is in the guest's authorized_keys"
	else
		echo "adding this host's VM key to the guest's authorized_keys (overlay only)"
		sudo chroot $MP sh -c "[ -z \"\$(tail -c1 $AKG)\" ] || echo >> $AKG"
		printf '%s\n' "$KEY" | sudo chroot $MP sh -c "cat >> $AKG" || rc=1
	fi
	sudo chroot $MP grep -qxF "$KEY" $AKG || { echo "!!! the key is not in the guest's authorized_keys"; rc=1; }
	PGI=$MP/$GROOT/bench/workspace/pg_install
	cv=$(grep -h "define CATALOG_VERSION_NO" $PGI/include/postgresql/server/catalog/catversion.h $PGI/include/server/catalog/catversion.h 2>/dev/null | awk '{print $3}')
	pv=$(strings $PGI/bin/postgres 2>/dev/null | grep -m1 -E '^PostgreSQL [0-9]+\.[0-9]+ on ')
	MYB=$MP/$GROOT/bench/mysql-server/build
	myd=$MYB/runtime_output_directory/mysqld
	[ -f "$myd" ] || myd=$MYB/bin/mysqld
	mv=$(strings "$myd" 2>/dev/null | grep -m1 -E '^MySQL 8\.[0-9]+\.[0-9]+$')
	echo "guest PostgreSQL: ${pv:-?}; catalog ${cv:-?} (this host's images: 17.5, 202406281)"
	echo "guest MySQL: ${mv:-?} (this host's images: MySQL 8.4.5)"
	[ "$cv" = 202406281 ] || rc=1
	[[ "$pv" == "PostgreSQL 17.5 on "* ]] || rc=1
	[ "$mv" = "MySQL 8.4.5" ] || rc=1
	echo "guest sysbench: $(sudo chroot $MP sh -c 'command -v sysbench' 2>/dev/null || echo missing)"
	sync
	sudo umount $MP; sudo qemu-nbd -d /dev/nbd0 > /dev/null; rmdir $MP
	[ $rc = 0 ] || die "step 4 failed (see above)"
	(cd $G && sha256sum $O) | tee -a $W/build_sha256.txt
	qemu-img info --backing-chain $V/$O | grep -E "^(image|backing file|virtual size|disk size)"
	rm -rf "${ST:?}" && echo "staged modules $ST removed (the overlay and the initrd have them)"
	log "--- 4 done ($O before its first boot)"
fi
log "prep done"
