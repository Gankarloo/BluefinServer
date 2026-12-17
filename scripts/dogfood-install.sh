#!/usr/bin/env bash
# End-to-end A/B check in QEMU with Secure Boot:
#   1. boot <dir> diskless and run systemd-sysinstall onto a blank disk
#   2. boot the installed disk (usr slot A, persistent root); its first boot
#      names it bluefin-<machine-id[:8]>, and the probe renames it with
#      hostnamectl, a name every later boot must keep
#   3. with <next-dir>: systemd-sysupdate to that version over HTTP, reboot,
#      and confirm the node runs it from slot B with a boot-counted UKI
#   4. with <broken-dir>: update to it, break it, and confirm boot counting
#      rolls the node back to <next-dir> on its own. DOGFOOD_BROKEN=slot
#      (default) corrupts its usr slot, so the initrd fails; DOGFOOD_BROKEN=unit
#      adds a unit that fails on that version only, so the boot reaches
#      multi-user.target but never boot-complete.target, and
#      bluefin-boot-deadline.timer (shortened to DOGFOOD_DEADLINE, default 2min)
#      must reboot it until systemd-boot falls back. After the fallback the
#      failed version must not count as pending: no kured flag, and the
#      nightly reboot unit is skipped.
# The updates run through systemd-sysupdate.service, the unit the
# preset-enabled timer starts, verify the signed SHA256SUMS and have the
# optional "zfs" sysupdate feature enabled, so the ZFS sysext follows the OS
# in lock-step and must still be active after the rollback.
# DOGFOOD_SYSEXT is a comma-separated list of zfs (the default), nvidia and
# sanoid. sanoid (which needs zfs) enables the "sanoid" feature and adds a
# data disk (DOGFOOD_DATA_DISK). Before the A->B update the update probe
# writes /etc/sanoid/sanoid.conf and creates a user "backup" with root's SSH
# key, as an operator would. The first disk boot that merges sanoid creates
# the pool "dogfood" on the data disk (src, and parent/{a,b} under
# `recursive = zfs`) and delegates to backup what a pull needs. On every boot
# that merged sanoid: the config, user, key and delegation are unchanged;
# sanoid.service snapshots with the shipped defaults, parent, a and b in one
# atomic snapshot; pruning removes hourlies on all of them (sanoid-prune.service
# and the CLI); root pulls dogfood/src from backup@localhost over SSH with
# syncoid (full then incremental, zstd and none, mbuffer and pv found, no
# lzop), still incrementally after sanoid pruned every shared snapshot (from
# syncoid's sync snapshot) and, with --no-sync-snap, from a bookmark; the
# replica restores to a new dataset, a file comes back from .zfs/snapshot and
# findoid lists its versions. The first such boot finds sanoid.timer
# preset-disabled and enables it; an extra reboot of the updated disk must
# find it enabled and running (bluefin-sysext-activate.service starts what
# merged sysexts enable), the pool imported, and the timer's catch-up run
# ordered after the import and free of errors. With <broken-dir>, that set is
# then also served without its sanoid image, re-signed with
# files/boot-keys/sysupdate-signing.asc (DOGFOOD_SIGNING_KEY): with the
# feature enabled the update must hold back, and must be offered once the
# feature is off. The rollback boot runs the sanoid checks again.
# nvidia enables the "nvidia-open-595" feature plus the NVIDIA Container
# Toolkit component and its activation unit; after the update and after the
# rollback the driver sysext matching the booted version must be merged, its
# units must skip themselves (QEMU has no NVIDIA GPU), loading nvidia through
# bluefin-sysext-modules must reach the driver's own init (signed, "No NVIDIA
# GPU found") and the toolkit must be merged. zfs,nvidia merges both module
# sysexts at once; zfs must also have its module loaded. Once an update is
# staged the kured flag must be set, and the reboot unit must stand down while
# a stand-in kubelet.service runs. Every disk boot has both update timers
# enabled; a boot-counted UKI is blessed only after boot-complete.target,
# which requires that no unit failed.
# Usage: [DOGFOOD_BROKEN=slot|unit] [DOGFOOD_SYSEXT=zfs|nvidia|zfs,nvidia|zfs,sanoid] dogfood-install.sh <dir> [<next-dir> [<broken-dir>]]
# <next-dir> and <broken-dir> are image sets with increasingly higher versions.
# DOGFOOD_PORT (default 8765) is shared with dogfood-diskless.sh's server.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="$(realpath "${1:?usage: $0 <dir> [<next-dir> [<broken-dir>]]}")"
next="${2:+$(realpath "$2")}"
broken="${3:+$(realpath "$3")}"
state="$(realpath "${DOGFOOD_STATE:-dist/dogfood-install}")"
rm -rf "${state}"
mkdir -p "${state}"
truncate -s 16G "${state}/disk.raw"

features="" toolkit=0 want_zfs=0 want_nvidia=0 want_sanoid=0
IFS=, read -r -a sysexts <<< "${DOGFOOD_SYSEXT:-zfs}"
for sysext in "${sysexts[@]}"; do
    case "${sysext}" in
        zfs) want_zfs=1 features="${features} zfs" ;;
        nvidia) want_nvidia=1 toolkit=1 features="${features} nvidia-open-595" ;;
        sanoid) want_sanoid=1 features="${features} sanoid" ;;
        *) echo "ERROR: DOGFOOD_SYSEXT must list zfs, nvidia and/or sanoid, comma-separated" >&2; exit 1 ;;
    esac
done
if [ "${want_sanoid}" = 1 ] && [ "${want_zfs}" = 0 ]; then
    echo "ERROR: DOGFOOD_SYSEXT=sanoid needs zfs too (zfs,sanoid)" >&2
    exit 1
fi
features="${features# }"

export DOGFOOD_PORT="${DOGFOOD_PORT:-8765}"
export DOGFOOD_STATE_DISK="${state}/disk.raw"
export DOGFOOD_VARS="${state}/vars.fd"
# sanoid's pool lives on a disk of its own, kept across every boot.
if [ "${want_sanoid}" = 1 ]; then
    export DOGFOOD_DATA_DISK="${state}/data.raw"
fi
run() { DOGFOOD_EXTRA_PROBE="$2" bash "${here}/dogfood-diskless.sh" "$1" --check; }

cat > "${state}/install.probe" <<'EOF'
systemctl start run-bluefin-boot.mount
kernel="$(ls /run/bluefin/boot/EFI/Linux/bluefin-server-[0-9]*.efi)"
rc=0
systemd-sysinstall --erase=yes --confirm=no --variables=yes --reboot=no \
    --definitions=/run/bluefin/boot/bluefin/repart.d \
    --kernel="${kernel}" /dev/vdb > /run/sysinstall.log 2>&1 || rc=$?
echo "PROBE install=${rc}"
tail -n 15 /run/sysinstall.log | sed 's/^/PROBE-LOG /'
lsblk -no NAME,PARTLABEL,SIZE /dev/vdb | sed 's/^/PROBE-LOG /'
EOF

cat > "${state}/disk.probe" <<'EOF'
echo "PROBE usr-part=$(lsblk -rsno PARTLABEL /dev/mapper/usr | grep bluefin_usr_ | tr '\n' ' ')"
echo "PROBE zfs=$(systemctl is-active zfs.target) $(ls /var/lib/extensions 2>/dev/null | tr '\n' ' ')"
# bluefin-sysext-activate.service re-requests multi-user.target after the
# merge, so the load units may still be queued or running.
for _ in $(seq 180); do
    systemctl list-jobs --no-legend | grep -qE 'zfs-load-module|nvidia-load' || break
    sleep 1
done
echo "PROBE zfs-module=$(test -d /sys/module/zfs && echo loaded || echo missing) load=$(systemctl show -P Result zfs-load-module.service)"
echo "PROBE boot-entry=$(bootctl status 2>/dev/null | sed -n 's/^ *Current Entry: *//p' | head -n1)"
echo "PROBE firstboot-ran=$(systemctl show -P ConditionResult systemd-firstboot.service)"
# The disk's first boot named it bluefin-<machine-id[:8]>; rename it as an
# operator would. Every later boot (reboot, A/B update, rollback) must keep it.
case "$(hostname)" in bluefin-*) hostnamectl set-hostname dogfood-renamed && echo "PROBE renamed=$(hostnamectl --static)" ;; esac
bootctl list --no-pager 2>/dev/null | sed -n 's/^ *\(title\|id\): */PROBE-LOG \1 /p'
systemctl start boot-complete.target 2>/dev/null || true
echo "PROBE ukis=$(ls /boot/EFI/Linux 2>/dev/null | tr '\n' ' ')"
echo "PROBE timers-enabled=$(systemctl is-enabled systemd-sysupdate.timer systemd-sysupdate-reboot.timer | tr '\n' ' ')"
echo "PROBE health=$(systemctl is-active systemd-boot-check-no-failures.service boot-complete.target | tr '\n' ' ')bless=$(/usr/lib/systemd/systemd-bless-boot status 2>/dev/null)"
echo "PROBE deadline=$(systemctl is-active bluefin-boot-deadline.timer) $(systemctl show -P ConditionResult bluefin-boot-deadline.timer)"
iv="$(. /usr/lib/os-release; echo "${IMAGE_VERSION}")"
echo "PROBE nvidia-driver=$(cat /usr/lib/extension-release.d/extension-release.nvidia-open-595_* 2>/dev/null | sed -n 's/^VERSION_ID=//p' | tr '\n' ' ')image=${iv} file=$(ls /var/lib/extensions 2>/dev/null | grep -x "nvidia-open-595_${iv}.raw") guard=$(systemctl is-active nvidia-flavour-guard.service) load=$(systemctl show -P Result nvidia-load.service)"
echo "PROBE nvidia-toolkit=$(test -e /usr/lib/extension-release.d/extension-release.nvidia-container-toolkit && echo merged) activate=$(systemctl show -P Result nvidia-container-toolkit-activate.service) ctk=$(nvidia-ctk --version 2>/dev/null | head -n1)"
echo "PROBE nvidia-toolkit-staged=$(ls /var/lib/nvidia-container-toolkit 2>/dev/null | tr '\n' ' ')"
if [ -e "/usr/lib/extension-release.d/extension-release.nvidia-open-595_${iv}" ]; then
    # nvidia-load.service skipped itself (no GPU); load by hand through the
    # helper: it must resolve the in-tree dependencies and reach the driver's
    # init, which fails with ENODEV, not "not found" or "Unknown symbol".
    kmods="$(/usr/libexec/bluefin-sysext-modules --basedir 2>/dev/null)"
    echo "PROBE nvidia-sig=$(for m in nvidia nvidia-uvm nvidia-modeset nvidia-drm; do modinfo -b "${kmods}" -F sig_hashalgo "${m}"; done | tr '\n' ' ')"
    modprobe -d "${kmods}" --show-depends nvidia-drm | sed 's|^|PROBE-LOG nvidia-drm deps: |'
    rc=0; /usr/libexec/bluefin-sysext-modules nvidia > /run/nvidia-helper.log 2>&1 || rc=$?
    echo "PROBE nvidia-helper=${rc} $(grep -v ' indexed ' /run/nvidia-helper.log | tr '\n' ' ')"
    echo "PROBE nvidia-no-gpu=$(journalctl -k -b -o cat --no-pager | grep -c 'NVRM: No NVIDIA GPU found')"
    echo "PROBE nvidia-rejected=$(journalctl -k -b -o cat --no-pager | cat - /run/nvidia-helper.log | grep -ciE 'module verification failed|key was rejected|unsigned module|required key not available|unknown symbol')"
    echo "PROBE nouveau-blacklisted=$(modprobe -d "${kmods}" -c | grep -cx 'blacklist nouveau')"
fi
if [ -e "/usr/lib/extension-release.d/extension-release.sanoid_${iv}" ]; then
    # sanoid works on a pool on the data disk (DOGFOOD_DATA_DISK) that lives
    # from boot to boot like a server's, with the config, the backup user and
    # its key that the update probe wrote before the A->B update.
    echo "PROBE sanoid-timer=$(systemctl is-enabled sanoid.timer 2>&1) $(systemctl is-active sanoid.timer 2>&1)"
    if [ -e /var/lib/dogfood-pool ]; then
        # The timer enabled on an earlier boot caught up the slot it missed
        # (its stamp is backdated below) as soon as it started: that run must
        # have waited for the pool import and found every dataset.
        for _ in $(seq 120); do
            [ "$(systemctl show -P ExecMainExitTimestampMonotonic sanoid.service)" != 0 ] && break
            sleep 1
        done
        ran="$(systemctl show -P ExecMainStartTimestampMonotonic sanoid.service)"
        imported="$(systemctl show -P ExecMainExitTimestampMonotonic zfs-import-scan.service)"
        echo "PROBE pool-imported=$(zpool list -H -o health dogfood 2>&1) boot-run=$(systemctl show -P Result sanoid.service) after-import=$([ "${imported}" != 0 ] && [ "${ran}" -gt "${imported}" ] && echo yes || echo no) took=$(journalctl -b -o cat --no-pager -u sanoid.service | grep -c '^taking snapshot') errors=$(journalctl -b -o cat --no-pager -u sanoid.service | grep -ciE 'critical|cannot|does not exist') mounted=$(zfs get -H -o value mounted dogfood/src 2>&1)"
        journalctl -b -o cat --no-pager -u sanoid.service | tail -n 6 | sed 's/^/PROBE-LOG boot-run: /'
        # OpenZFS's units can mount before the import ends; mount the rest.
        zfs mount -a
    else
        # cachefile=none: zfs-import-scan.service, the import unit the zfs
        # sysext enables, skips itself while /etc/zfs/zpool.cache exists.
        zpool create -f -o cachefile=none -m /var/dogfood dogfood /dev/disk/by-id/virtio-dogfood-data
        for ds in src parent parent/a parent/b; do zfs create "dogfood/${ds}"; done
        head -c 8M /dev/urandom > /var/dogfood/src/random.bin
        seq 1 100000 > /var/dogfood/src/numbers.txt
        (cd /var/dogfood/src && sha256sum random.bin) > /var/lib/dogfood-random.sums
        # What a pull with sync snapshots needs (hold: send -I holds the
        # snapshots; destroy and mount: syncoid removes its older sync
        # snapshot), plus bookmark for --create-bookmark.
        zfs allow -u backup send,hold,snapshot,destroy,mount,bookmark dogfood/src
        touch /var/lib/dogfood-pool
    fi
    conf=/etc/sanoid/sanoid.conf
    key=missing
    [ "$(cat "$(getent passwd backup | cut -d: -f6)/.ssh/authorized_keys" 2>/dev/null)" = "$(cat /root/.ssh/id_ed25519.pub)" ] && key=same
    echo "PROBE sanoid-conf=$(sha256sum < "${conf}" | cut -c1-16) backup-user=$(id -u backup 2>&1) key=${key} perms=$(zfs allow dogfood/src | sed -n 's/^[[:space:]]*user backup //p')"

    systemctl start sanoid.service || true
    echo "PROBE sanoid=$(systemctl show -P Result sanoid.service) defaults=$(readlink /etc/sanoid/sanoid.defaults.conf) snaps=$(zfs list -H -t snapshot -o name -r dogfood/src | grep -c '@autosnap_')"
    journalctl -b -o cat --no-pager -u sanoid.service | tail -n 5 | sed 's/^/PROBE-LOG sanoid: /'
    # recursive = zfs: one `zfs snapshot -r`, so parent, a and b carry the
    # same snapshot names, each taken at the same instant.
    names() { zfs list -H -t snapshot -o name -d 1 "dogfood/$1" | sed -n 's/^[^@]*@\(autosnap_.*\)$/\1/p' | sort | tr '\n' ' '; }
    pairs="$(zfs list -Hp -t snapshot -o name,creation -r dogfood/parent | sed 's/^[^@]*@//' | sort -u | wc -l)"
    distinct="$(zfs list -Hp -t snapshot -o name -r dogfood/parent | sed 's/^[^@]*@//' | sort -u | wc -l)"
    echo "PROBE recursive=$([ -n "$(names parent)" ] && [ "$(names parent)" = "$(names parent/a)" ] && [ "$(names parent)" = "$(names parent/b)" ] && echo same || echo differ) creations=$([ "${pairs}" = "${distinct}" ] && echo same || echo differ)"

    # Result= is also "success" for a unit that never ran, so make pruning
    # delete something: with hourlies no longer kept, the hourlies must go on
    # src and on every dataset of the recursive snapshot, and the dailies stay.
    snaps() { zfs list -H -t snapshot -o name -d 1 "dogfood/$1" | grep -c "@autosnap_.*_$2\$"; }
    systemctl start sanoid-prune.service || true
    echo "PROBE sanoid-prune-unit=$(systemctl show -P Result sanoid-prune.service)"
    mkdir -p /run/dogfood-sanoid
    cp /usr/share/sanoid/sanoid.defaults.conf /run/dogfood-sanoid/
    sed 's/hourly = 2/hourly = 0/' "${conf}" > /run/dogfood-sanoid/sanoid.conf
    sleep 2
    rc=0; sanoid --configdir=/run/dogfood-sanoid --prune-snapshots --verbose > /run/sanoid-prune.log 2>&1 || rc=$?
    echo "PROBE sanoid-prune=${rc} src=$(snaps src hourly),$(snaps src daily) parent=$(snaps parent hourly),$(snaps parent daily) a=$(snaps parent/a hourly),$(snaps parent/a daily) b=$(snaps parent/b hourly),$(snaps parent/b daily)"
    tail -n 5 /run/sanoid-prune.log | sed 's/^/PROBE-LOG sanoid-prune: /'
    echo "PROBE sanoid-fh-warnings=$(journalctl -b -o cat --no-pager -u sanoid.service -u sanoid-prune.service | cat - /run/sanoid-prune.log | grep -c 'closed filehandle')"

    # Pull replication as a backup host would run it: root here pulls from
    # backup@localhost, an unprivileged user with delegated permissions, so
    # zfs send and the compressor run on the source side over SSH.
    ssh-keygen -A
    systemd-run --quiet --unit=dogfood-sshd /usr/bin/sshd -D -e -p 2222 -o ListenAddress=127.0.0.1
    printf 'Host localhost\n\tPort 2222\n\tStrictHostKeyChecking accept-new\n\tUserKnownHostsFile /run/dogfood-known-hosts\n\tBatchMode yes\n' > /run/dogfood-ssh.conf
    for _ in $(seq 30); do ssh -F /run/dogfood-ssh.conf backup@localhost true </dev/null 2>/dev/null && break; sleep 1; done
    pull() {
        local rc=0 log="$1"
        shift
        syncoid --no-privilege-elevation --sshconfig=/run/dogfood-ssh.conf "$@" </dev/null > "${log}" 2>&1 || rc=$?
        tr '\r' '\n' < "${log}" | grep -E 'INFO|WARN|ERROR|CRITICAL|cannot' | tail -n 4 | sed "s|^|PROBE-LOG ${log##*/}: |"
        return "${rc}"
    }
    kind() { grep -q 'Sending oldest full' "$1" && echo full || { grep -q 'Sending incremental' "$1" && echo incremental || echo none; }; }
    helpers() { echo "missing-helpers=$(grep -cE '(mbuffer|pv|zstd) not available' "$1") lzo=$(grep -ci 'lzo' "$1")"; }
    src=backup@localhost:dogfood/src
    rc=0; pull /run/pull1.log --compress=zstd-fast "${src}" dogfood/pulled || rc=$?
    echo "PROBE pull=${rc} send=$(kind /run/pull1.log) $(helpers /run/pull1.log)"
    echo "pull-$(date +%s)" >> /var/dogfood/src/numbers.txt
    sleep 1.1
    rc=0; pull /run/pull2.log --compress=zstd-fast "${src}" dogfood/pulled || rc=$?
    echo "PROBE pull-again=${rc} send=$(kind /run/pull2.log) $(helpers /run/pull2.log)"
    sleep 1.1
    rc=0; pull /run/pull3.log --compress=none "${src}" dogfood/pulled || rc=$?
    echo "PROBE pull-uncompressed=${rc} pulled-same=$([ "$(sha256sum < /var/dogfood/src/numbers.txt)" = "$(sha256sum < /var/dogfood/pulled/numbers.txt)" ] && echo yes || echo no) sync-snaps=$(zfs list -H -t snapshot -o name dogfood/src | grep -c '@syncoid_')"

    # Once sanoid has pruned every snapshot the replica shares with the
    # source, the next incremental must start from syncoid's own sync
    # snapshot, which sanoid leaves alone.
    sed -e 's/hourly = 2/hourly = 0/' -e 's/daily = 1/daily = 0/' "${conf}" > /run/dogfood-sanoid/sanoid.conf
    sleep 1
    sanoid --configdir=/run/dogfood-sanoid --prune-snapshots --force-update > /dev/null 2>&1 || true
    echo "after-prune-$(date +%s)" >> /var/dogfood/src/numbers.txt
    sleep 1.1
    rc=0; pull /run/pull4.log --compress=zstd-fast "${src}" dogfood/pulled || rc=$?
    echo "PROBE pull-after-prune=${rc} src-autosnaps=$(zfs list -H -t snapshot -o name dogfood/src | grep -c '@autosnap_') base=$(grep -q 'Sending incremental [^ ]*@syncoid_' /run/pull4.log && echo syncoid || echo other)"
    # Without sync snapshots (--no-sync-snap, which needs only send, hold and
    # bookmark delegated), a bookmark of the last replicated snapshot is what
    # the next incremental starts from once that snapshot is gone.
    zfs destroy -r dogfood/marks 2>/dev/null || true
    zfs destroy -r dogfood/bookmarked 2>/dev/null || true
    zfs create dogfood/marks
    echo marks-1 > /var/dogfood/marks/file
    zfs allow -u backup send,hold,bookmark dogfood/marks
    zfs snapshot dogfood/marks@m1
    pull /run/pull5.log --no-sync-snap --create-bookmark --compress=zstd-fast backup@localhost:dogfood/marks dogfood/bookmarked || true
    zfs destroy dogfood/marks@m1
    echo marks-2 >> /var/dogfood/marks/file
    zfs snapshot dogfood/marks@m2
    rc=0; pull /run/pull6.log --no-sync-snap --create-bookmark --compress=zstd-fast backup@localhost:dogfood/marks dogfood/bookmarked || rc=$?
    echo "PROBE bookmark-pull=${rc} from-bookmark=$(grep -c 'Sending incremental [^ ]*#m1 ' /run/pull6.log) copy=$(tr '\n' ' ' < /var/dogfood/bookmarked/file)"
    zfs destroy -r dogfood/bookmarked
    zfs destroy -r dogfood/marks
    systemctl stop dogfood-sshd.service

    # Restore: the replica sent back to a new dataset on the source, one file
    # copied out of a replica snapshot, and findoid's list of its versions.
    # --no-sync-snap: a sync snapshot of its own would make syncoid delete the
    # replica's sync snapshot from the pulls (both are syncoid_<host>_*), and
    # the next pull would find nothing in common with the source.
    zfs destroy -r dogfood/restored 2>/dev/null || true
    rc=0; syncoid --no-sync-snap --compress=none dogfood/pulled dogfood/restored > /run/restore.log 2>&1 || rc=$?
    oldest="$(zfs list -H -t snapshot -o name -s creation dogfood/pulled | head -n 1 | cut -d@ -f2)"
    cp "/var/dogfood/pulled/.zfs/snapshot/${oldest}/random.bin" /run/dogfood-one-file
    echo "PROBE restore=${rc} checksums=$( (cd /var/dogfood/restored && sha256sum -c --quiet /var/lib/dogfood-random.sums) && [ "$(sha256sum < /var/dogfood/restored/numbers.txt)" = "$(sha256sum < /var/dogfood/pulled/numbers.txt)" ] && echo ok || echo bad) file=$([ "$(sha256sum < /run/dogfood-one-file | cut -d' ' -f1)" = "$(cut -d' ' -f1 /var/lib/dogfood-random.sums)" ] && echo ok || echo bad) findoid-versions=$(findoid /var/dogfood/pulled/numbers.txt 2>/dev/null | grep -c '/\.zfs/snapshot/')"
    zfs destroy -r dogfood/restored

    # As an operator would; the next boot must start it, and catch up a slot
    # missed while it was down (Persistent=true), which is the run the
    # boot-run probe above checks.
    systemctl enable sanoid.timer 2>/dev/null
    touch -d '-2 hours' /var/lib/systemd/timers/stamp-sanoid.timer
fi
EOF

cat > "${state}/update.probe" <<'EOF'
if [ @SANOID@ = 1 ]; then
    # Written once, before the A->B update, as an operator would: every boot
    # with sanoid must find the config unchanged and the user and its key in place.
    mkdir -p /etc/sanoid
    printf '[dogfood/src]\n\tuse_template = dogfood\n\n[dogfood/parent]\n\tuse_template = dogfood\n\trecursive = zfs\n\n[template_dogfood]\n\tfrequently = 0\n\thourly = 2\n\tdaily = 1\n\tmonthly = 0\n\tyearly = 0\n\tautosnap = yes\n\tautoprune = yes\n' \
        > /etc/sanoid/sanoid.conf
    echo "PROBE sanoid-conf-written=$(sha256sum < /etc/sanoid/sanoid.conf | cut -c1-16)"
    useradd -m backup 2>/dev/null
    home="$(getent passwd backup | cut -d: -f6)"
    install -d -m 0700 /root/.ssh
    [ -f /root/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519
    install -d -m 0700 -o backup -g backup "${home}/.ssh"
    install -m 0600 -o backup -g backup /root/.ssh/id_ed25519.pub "${home}/.ssh/authorized_keys"
    echo "PROBE backup-user-created=$(id -u backup) home=${home}"
fi
for feature in @FEATURES@; do
    mkdir -p "/etc/sysupdate.d/${feature}.feature.d"
    printf '[Feature]\nEnabled=true\n' > "/etc/sysupdate.d/${feature}.feature.d/enable.conf"
done
for f in /usr/lib/sysupdate.d/*.transfer; do
    sed -e 's|^Path=https://.*|Path=http://10.0.2.2:@DOGFOOD_PORT@/|' \
        "${f}" > "/etc/sysupdate.d/${f##*/}"
done
if [ @TOOLKIT@ = 1 ]; then
    # Own version axis: the component is fetched and merged on the next boot
    # by its opt-in activation unit, not by the OS update.
    mkdir -p /etc/sysupdate.nvidia-container-toolkit.d
    for f in /usr/lib/sysupdate.nvidia-container-toolkit.d/*.transfer; do
        sed -e 's|^Path=https://.*|Path=http://10.0.2.2:@DOGFOOD_PORT@/|' \
            "${f}" > "/etc/sysupdate.nvidia-container-toolkit.d/${f##*/}"
    done
    systemctl enable nvidia-container-toolkit-activate.service 2>/dev/null
fi
rm -f /run/reboot-required
rc=0
systemctl start --wait systemd-sysupdate.service || rc=$?
echo "PROBE update=${rc}"
journalctl -b -o cat --no-pager -u systemd-sysupdate.service | tail -n 15 | sed 's/^/PROBE-LOG /'
timeout 60 systemd-sysupdate list --no-pager 2>&1 | sed 's/^/PROBE-LOG /'
echo "PROBE kured-flag=$(test -e /run/reboot-required && echo set || echo none)"
systemd-run --quiet --unit=kubelet.service sleep 600
systemctl start systemd-sysupdate-reboot.service
echo "PROBE interlock=$(systemctl show -P Result systemd-sysupdate-reboot.service)"
systemctl stop kubelet.service
EOF
sed -i -e "s|@DOGFOOD_PORT@|${DOGFOOD_PORT}|" -e "s|@FEATURES@|${features}|" \
    -e "s|@TOOLKIT@|${toolkit}|" -e "s|@SANOID@|${want_sanoid}|" "${state}/update.probe"

# The lock-step sysexts matching the booted version $1 are active in log $2.
sysext_active() {
    local v="$1" log="$2" ctk conf
    if [ "${want_zfs}" = 1 ]; then
        grep -q "PROBE zfs=active" "${log}"
        grep -q "PROBE zfs-module=loaded load=success" "${log}"
    fi
    if [ "${want_sanoid}" = 1 ]; then
        grep -Eq "PROBE sanoid-timer=(disabled inactive|enabled active)" "${log}"
        grep -Eq "PROBE sanoid=success defaults=/usr/share/sanoid/sanoid.defaults.conf snaps=[1-9]" "${log}"
        # The config, the user, its key and its delegation, all written before
        # the A->B update, are unchanged.
        conf="$(sed -n 's/.*PROBE sanoid-conf-written=\([0-9a-f]*\).*/\1/p' "${state}/3-update.log")"
        grep -Eq "PROBE sanoid-conf=${conf:?} backup-user=[0-9]+ key=same perms=bookmark,destroy,hold,mount,send,snapshot" "${log}"
        grep -q "PROBE recursive=same creations=same" "${log}"
        grep -q "PROBE sanoid-prune-unit=success" "${log}"
        grep -Eq "PROBE sanoid-prune=0 src=0,[1-9] parent=0,[1-9] a=0,[1-9] b=0,[1-9]" "${log}"
        grep -q "PROBE sanoid-fh-warnings=0" "${log}"
        grep -Eq "PROBE pull=0 send=(full|incremental) missing-helpers=0 lzo=0" "${log}"
        grep -q "PROBE pull-again=0 send=incremental missing-helpers=0 lzo=0" "${log}"
        grep -q "PROBE pull-uncompressed=0 pulled-same=yes sync-snaps=1" "${log}"
        grep -q "PROBE pull-after-prune=0 src-autosnaps=0 base=syncoid" "${log}"
        grep -q "PROBE bookmark-pull=0 from-bookmark=1 copy=marks-1 marks-2 " "${log}"
        grep -Eq "PROBE restore=0 checksums=ok file=ok findoid-versions=[1-9]" "${log}"
    fi
    [ "${want_nvidia}" = 1 ] || return 0
    grep -q "PROBE nvidia-driver=${v} image=${v} file=nvidia-open-595_${v}.raw guard=active load=exec-condition" "${log}"
    grep -q "PROBE nvidia-sig=sha512 sha512 sha512 sha512 " "${log}"
    grep -q "PROBE nvidia-helper=1 modprobe: ERROR: could not insert 'nvidia': No such device " "${log}"
    grep -Eq "PROBE nvidia-no-gpu=[1-9]" "${log}"
    grep -q "PROBE nvidia-rejected=0" "${log}"
    grep -q "PROBE nouveau-blacklisted=1" "${log}"
    # shellcheck disable=SC2012 # release file names have no odd characters
    ctk="$(ls "${next}"/nvidia-container-toolkit-*.raw.zst | sed -n 's|.*/nvidia-container-toolkit-\(.*\)\.raw\.zst$|\1|p')"
    grep -q "PROBE nvidia-toolkit=merged activate=success ctk=NVIDIA Container Toolkit CLI version ${ctk}" "${log}"
    grep -Eq "PROBE nvidia-toolkit-staged=.*nvidia-container-toolkit-${ctk}\.raw " "${log}"
}

echo "==> 1/4 diskless boot + systemd-sysinstall"
run "${dir}" "${state}/install.probe" | tee "${state}/1-install.log"
grep -q 'PROBE install=0' "${state}/1-install.log"

echo "==> 2/4 boot the installed disk"
DOGFOOD_BOOT=disk run "${dir}" "${state}/disk.probe" | tee "${state}/2-disk.log"
grep -q 'PROBE root=xfs' "${state}/2-disk.log"
grep -q 'PROBE timers-enabled=enabled enabled' "${state}/2-disk.log"
grep -q 'PROBE update-timers=active active inactive' "${state}/2-disk.log"
grep -Eq 'PROBE identity=ok hostname=bluefin-[0-9a-f]{8} static=bluefin-[0-9a-f]{8} ' "${state}/2-disk.log"
grep -q 'PROBE renamed=dogfood-renamed' "${state}/2-disk.log"

[ -n "${next}" ] || { echo "PASS: installed and booted from disk"; exit 0; }

echo "==> 3/4 systemd-sysupdate to $(basename "${next}")"
DOGFOOD_TIMEOUT="${DOGFOOD_UPDATE_TIMEOUT:-900}" DOGFOOD_BOOT=disk run "${next}" "${state}/update.probe" | tee "${state}/3-update.log"
grep -q 'PROBE update=0' "${state}/3-update.log"
grep -q 'PROBE kured-flag=set' "${state}/3-update.log"
grep -q 'PROBE interlock=exec-condition' "${state}/3-update.log"
grep -q 'PROBE identity=ok hostname=dogfood-renamed static=dogfood-renamed ' "${state}/3-update.log"

echo "==> 4/4 boot the updated disk"
DOGFOOD_BOOT=disk run "${next}" "${state}/disk.probe" | tee "${state}/4-updated.log"
# shellcheck disable=SC2012 # release file names have no odd characters
new_ver="$(ls "${next}"/bluefin-server-[0-9]*.efi | sed -n 's|.*/bluefin-server-\(.*\)\.efi$|\1|p')"
grep -q "PROBE os=bluefin-server ${new_ver}" "${state}/4-updated.log"
sysext_active "${new_ver}" "${state}/4-updated.log"
grep -q "PROBE health=active active bless=good" "${state}/4-updated.log"
grep -q 'PROBE identity=ok hostname=dogfood-renamed static=dogfood-renamed ' "${state}/4-updated.log"
if [ "${want_sanoid}" = 1 ]; then
    grep -q "PROBE sanoid-timer=disabled inactive" "${state}/4-updated.log"
    grep -q "PROBE pull=0 send=full" "${state}/4-updated.log"
    echo "==> reboot the updated disk: the sanoid.timer enabled last boot must run"
    DOGFOOD_BOOT=disk run "${next}" "${state}/disk.probe" | tee "${state}/4-rebooted.log"
    grep -q "PROBE os=bluefin-server ${new_ver}" "${state}/4-rebooted.log"
    grep -q "PROBE sanoid-timer=enabled active" "${state}/4-rebooted.log"
    # The pool on the data disk came back by itself, and the timer's catch-up
    # run waited for its import and snapshotted every dataset without errors.
    grep -Eq "PROBE pool-imported=ONLINE boot-run=success after-import=yes took=[1-9][0-9]* errors=0 " "${state}/4-rebooted.log"
    grep -q "PROBE pull=0 send=incremental" "${state}/4-rebooted.log"
    sysext_active "${new_ver}" "${state}/4-rebooted.log"
    grep -q "PROBE health=active active bless=clean" "${state}/4-rebooted.log"
    if [ -n "${broken}" ]; then
        # A release without the sanoid image (a fork's, or one that lost it):
        # <broken-dir> served without sanoid_<ver>.raw.zst and re-signed. With
        # the sanoid feature enabled, sysupdate must not take it, and sanoid
        # alone must be what holds it back.
        echo "==> offer $(basename "${broken}") without its sanoid image: the update must hold back"
        nosanoid="${state}/no-sanoid"
        rm -rf "${nosanoid}"
        cp -al "${broken}/." "${nosanoid}/"
        # The check writes its logs into the served directory: drop the links.
        rm -f "${nosanoid}"/sanoid_*.raw.zst "${nosanoid}"/SHA256SUMS* "${nosanoid}"/dogfood-*.log
        grep -Ev ' [ *]sanoid_[^ ]*\.raw\.zst$' "${broken}/SHA256SUMS" > "${nosanoid}/SHA256SUMS"
        key="${DOGFOOD_SIGNING_KEY:-${here}/../files/boot-keys/sysupdate-signing.asc}"
        [ -s "${key}" ] || { echo "ERROR: no image signing key at ${key} (DOGFOOD_SIGNING_KEY)" >&2; exit 1; }
        gnupg="$(mktemp -d)"
        GNUPGHOME="${gnupg}" gpg --batch --quiet --import "${key}"
        GNUPGHOME="${gnupg}" gpg --batch --quiet --yes --pinentry-mode loopback --passphrase '' \
            --detach-sign --output "${nosanoid}/SHA256SUMS.gpg" "${nosanoid}/SHA256SUMS"
        rm -rf "${gnupg}"
        cat > "${state}/nosanoid.probe" <<'EOF'
rm -f /run/reboot-required
rc=0
systemctl start --wait systemd-sysupdate.service || rc=$?
echo "PROBE nosanoid-update=${rc} pending=$(test -e /run/reboot-required && echo set || echo none) booted=$(. /usr/lib/os-release; echo "${IMAGE_VERSION}")"
candidates() { timeout 60 systemd-sysupdate list --no-pager 2>/dev/null | grep -c candidate || true; }
with="$(candidates)"
mv /etc/sysupdate.d/sanoid.feature.d/enable.conf /run/dogfood-sanoid-enable.conf
without="$(candidates)"
mv /run/dogfood-sanoid-enable.conf /etc/sysupdate.d/sanoid.feature.d/enable.conf
echo "PROBE nosanoid-candidate=${with} without-feature=${without}"
echo "PROBE nosanoid-warnings=$(journalctl -b -p warning -o cat --no-pager -u systemd-sysupdate.service | grep -cv '^gpg' || true)"
journalctl -b -o cat --no-pager -u systemd-sysupdate.service | grep -v '^gpg' | tail -n 4 | sed 's/^/PROBE-LOG nosanoid: /'
EOF
        DOGFOOD_BOOT=disk run "${nosanoid}" "${state}/nosanoid.probe" | tee "${state}/4-nosanoid.log"
        grep -q "PROBE nosanoid-update=0 pending=none booted=${new_ver}" "${state}/4-nosanoid.log"
        grep -q "PROBE nosanoid-candidate=0 without-feature=1" "${state}/4-nosanoid.log"
    fi
fi
[ -n "${broken}" ] || { echo "PASS: installed, updated A->B and booted ${new_ver} with the ${features} sysext(s)"; exit 0; }

# shellcheck disable=SC2012 # release file names have no odd characters
bad_ver="$(ls "${broken}"/bluefin-server-[0-9]*.efi | sed -n 's|.*/bluefin-server-\(.*\)\.efi$|\1|p')"
mode="${DOGFOOD_BROKEN:-slot}"
case "${mode}" in
    slot)
        sed "s|^echo \"PROBE update=|dd if=/dev/urandom of=/dev/disk/by-partlabel/bluefin_usr_${bad_ver} bs=1M count=64 conv=fsync 2>/dev/null \&\& echo PROBE corrupted=${bad_ver}\necho \"PROBE update=|" \
            "${state}/update.probe" > "${state}/break.probe"
        cp "${state}/disk.probe" "${state}/rollback.probe" ;;
    unit)
        # A unit that fails on ${bad_ver} only, and a deadline short enough
        # for three tries in one run.
        { cat "${state}/update.probe"; cat <<BREAK; } > "${state}/break.probe"
cat > /etc/systemd/system/dogfood-broken.service <<'UNIT'
[Unit]
Description=Dogfood: fail on ${bad_ver} only
ConditionOSRelease=IMAGE_VERSION=${bad_ver}
[Service]
Type=oneshot
ExecStart=/usr/bin/false
[Install]
WantedBy=multi-user.target
UNIT
systemctl enable dogfood-broken.service 2>/dev/null
mkdir -p /etc/systemd/system/bluefin-boot-deadline.timer.d
printf '[Timer]\nOnBootSec=\nOnBootSec=${DOGFOOD_DEADLINE:-2min}\n' > /etc/systemd/system/bluefin-boot-deadline.timer.d/dogfood.conf
echo "PROBE corrupted=${bad_ver} (dogfood-broken.service)"
BREAK
        # A broken boot reports the gate and waits for the deadline to reboot
        # it; only the fallback boot finishes the probe, and reads the
        # deadline's log of every try from the persistent journal.
        { cat <<GATE; cat "${state}/disk.probe" - <<'AFTER'; } > "${state}/rollback.probe"
if [ "\$(. /usr/lib/os-release; echo "\${IMAGE_VERSION}")" = ${bad_ver} ]; then
    echo "PROBE counted-boot=${bad_ver} bless=\$(/usr/lib/systemd/systemd-bless-boot status) failed=\$(systemctl --failed --no-legend --plain | cut -d' ' -f1 | tr '\n' ' ')deadline=\$(systemctl is-active bluefin-boot-deadline.timer)"
    exec sleep infinity
fi
GATE
journalctl -o cat --no-pager -u bluefin-boot-deadline.service | grep 'boot deadline' | sed 's/^/PROBE-LOG /'
rm -f /run/reboot-required
systemctl start --wait systemd-sysupdate.service || true
journalctl -b -o cat --no-pager -u systemd-sysupdate.service | grep 'failed its boot tries' | sed 's/^/PROBE-LOG /'
echo "PROBE after-rollback kured-flag=$(test -e /run/reboot-required && echo set || echo none)"
systemctl start systemd-sysupdate-reboot.service
echo "PROBE after-rollback reboot-unit=$(systemctl show -P Result systemd-sysupdate-reboot.service)"
AFTER
        ;;
    *) echo "ERROR: DOGFOOD_BROKEN must be slot or unit" >&2; exit 1 ;;
esac

echo "==> 5/6 update to ${bad_ver} and break it (${mode})"
DOGFOOD_TIMEOUT="${DOGFOOD_UPDATE_TIMEOUT:-900}" DOGFOOD_BOOT=disk run "${broken}" "${state}/break.probe" | tee "${state}/5-break.log"
grep -q "PROBE corrupted=${bad_ver}" "${state}/5-break.log"

echo "==> 6/6 boot: ${bad_ver} must fail its tries and fall back to ${new_ver}"
# In unit mode the broken boots log [FAILED] for the deliberately failed unit,
# so the fallback boot is judged by its own probe below.
DOGFOOD_TIMEOUT="${DOGFOOD_ROLLBACK_TIMEOUT:-1800}" DOGFOOD_BOOT=disk run "${broken}" "${state}/rollback.probe" \
    | tee "${state}/6-rollback.log" || [ "${mode}" = unit ]
grep -q "PROBE os=bluefin-server ${new_ver}" "${state}/6-rollback.log"
grep -q "bluefin-server-${bad_ver}+0-3.efi" "${state}/6-rollback.log"
sysext_active "${new_ver}" "${state}/6-rollback.log"
if [ "${want_sanoid}" = 1 ]; then
    grep -q "PROBE pool-imported=ONLINE" "${state}/6-rollback.log"
    grep -q "PROBE pull=0 send=incremental" "${state}/6-rollback.log"
fi
if [ "${mode}" = unit ]; then
    [ "$(grep -Ec "PROBE counted-boot=${bad_ver} bless=(indeterminate|dirty) failed=dogfood-broken.service .*deadline=active" "${state}/6-rollback.log")" = 3 ]
    [ "$(grep -c "PROBE-LOG Bluefin Server ${bad_ver} did not reach boot-complete.target .*rebooting so systemd-boot falls back" "${state}/6-rollback.log")" = 3 ]
    grep -q "PROBE deadline=inactive no" "${state}/6-rollback.log"
    grep -q "PROBE health=active active bless=clean" "${state}/6-rollback.log"
    grep -q "PROBE after-rollback kured-flag=none" "${state}/6-rollback.log"
    grep -q "PROBE after-rollback reboot-unit=exec-condition" "${state}/6-rollback.log"
    grep -q "PROBE failed=0" "${state}/6-rollback.log"
fi
echo "PASS: installed, updated A->B, and rolled back from a broken (${mode}) ${bad_ver} to ${new_ver} with the ${features} sysext(s)"
