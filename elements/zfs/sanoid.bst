kind: manual
description: |
  sanoid (policy-driven ZFS snapshots), syncoid (zfs send/receive
  replication) and findoid, from jimsalterjrs/sanoid, plus the two pure-Perl
  CPAN modules they need that FSDK does not ship: Config::IniFiles (sanoid)
  and Capture::Tiny (sanoid, syncoid). Config::IniFiles' optional IO::Scalar
  (only for reading a config from a scalar reference) is left out.

  The modules go to Perl's vendorlib; the Perl interpreter and its core
  modules come from the base image, which already carries
  freedesktop-sdk.bst:components/perl.bst.

  Units are upstream's packages/debian ones with /usr/sbin rewritten to
  /usr/bin, and sanoid.timer installed into multi-user.target instead of
  timers.target: units a merged sysext enables are started at boot by
  bluefin-sysext-activate.service re-requesting multi-user.target, which
  does not reach timers.target's wants (it is already active by then).
  Both services are also ordered after the ZFS import and mount units:
  upstream orders them only after zfs.target, which OpenZFS reaches before
  its module has loaded, so a run at boot (the timer's Persistent= catch-up)
  found no pool, failed every snapshot, and sanoid still exited 0.

  sanoid reads sanoid.defaults.conf from its configdir (/etc/sanoid), which
  a sysext cannot provide, so the shipped copy lives in /usr/share/sanoid
  and a tmpfiles.d link points /etc/sanoid at it. The services apply that
  tmpfiles.d snippet themselves: systemd-tmpfiles-setup runs before the
  sysext merges.

  No runtime `depends:` on purpose: oci/sanoid-sysext.bst stages this
  artifact at a private location, and a runtime dependency would be staged
  there with it.

(@):
- include/sanoid.yml

build-depends:
- base/base-stack.bst
- freedesktop-sdk.bst:components/findutils.bst
- freedesktop-sdk.bst:components/grep.bst
- freedesktop-sdk.bst:components/perl.bst
- freedesktop-sdk.bst:components/sed.bst

variables:
  strip-binaries: ""

sources:
- kind: git_repo
  url: github:jimsalterjrs/sanoid.git
  ref: "v%{sanoid-version}-0-g%{sanoid-commit}"
  directory: sanoid
# Upstream fixes not yet in a release (patches/README.md).
- kind: patch_queue
  path: patches/sanoid
  directory: sanoid
- kind: tar
  url: cpan:S/SH/SHLOMIF/Config-IniFiles-3.003000.tar.gz
  ref: 4f6f8eb0c4efbc9398a0f1ef0c97fb7704eee4ccd90af1a31dda32854aa81164
  directory: config-inifiles
- kind: tar
  url: cpan:D/DA/DAGOLDEN/Capture-Tiny-0.50.tar.gz
  ref: ca6e8d7ce7471c2be54e1009f64c367d7ee233a2894cacf52ebe6f53b04e81e5
  directory: capture-tiny
- kind: local
  path: files/sanoid/sysext/sanoid-tmpfiles.conf
  directory: local

config:
  install-commands:
  - |
    set -euo pipefail
    # Both modules are pure Perl: their lib/ trees are the installed form.
    vendorlib="%{install-root}$(perl -MConfig -e 'print $Config{vendorlib}')"
    mkdir -p "${vendorlib}"
    cp -a config-inifiles/lib/. capture-tiny/lib/. "${vendorlib}/"
    find "${vendorlib}" -name '*.pod' -delete

  - |
    set -euo pipefail
    bindir="%{install-root}%{bindir}"
    unitdir="%{install-root}%{indep-libdir}/systemd/system"
    sharedir="%{install-root}%{datadir}/sanoid"
    for t in sanoid syncoid findoid; do
      install -D -m 0755 "sanoid/${t}" "${bindir}/${t}"
    done
    install -D -m 0644 -t "${sharedir}" sanoid/sanoid.defaults.conf
    install -D -m 0644 sanoid/sanoid.conf "${sharedir}/sanoid.conf.example"
    install -D -m 0644 -t "${unitdir}" \
      sanoid/packages/debian/sanoid.service sanoid/packages/debian/sanoid.timer
    install -m 0644 sanoid/packages/debian/sanoid.sanoid-prune.service "${unitdir}/sanoid-prune.service"
    sed -i 's|/usr/sbin/|%{bindir}/|g' "${unitdir}"/sanoid*.service
    # systemd-tmpfiles-setup runs before the sysext merges, so the units seed
    # /etc/sanoid themselves (as OpenZFS's zfs-zed.service does).
    sed -i '/^\[Service\]$/a ExecStartPre=-%{bindir}/systemd-tmpfiles --create sanoid.conf' \
      "${unitdir}"/sanoid*.service
    if [ "$(grep -c '^ExecStartPre=.*systemd-tmpfiles --create sanoid.conf$' "${unitdir}"/sanoid*.service | grep -c ':1$')" -ne 2 ]; then
      echo "ERROR: expected one tmpfiles ExecStartPre= in each sanoid service" >&2
      exit 1
    fi
    # zfs.target is reached before the pool import; wait for it and the mounts.
    sed -i '/^\[Unit\]$/a After=zfs-import.target zfs-import-scan.service zfs-import-cache.service zfs-mount.service' \
      "${unitdir}"/sanoid*.service
    if [ "$(grep -c '^After=zfs-import.target zfs-import-scan.service zfs-import-cache.service zfs-mount.service$' "${unitdir}"/sanoid*.service | grep -c ':1$')" -ne 2 ]; then
      echo "ERROR: expected the ZFS import/mount ordering in each sanoid service" >&2
      exit 1
    fi
    # bluefin-sysext-activate.service only re-requests multi-user.target.
    sed -i 's|^WantedBy=timers.target$|WantedBy=multi-user.target|' "${unitdir}/sanoid.timer"
    if ! grep -qx 'WantedBy=multi-user.target' "${unitdir}/sanoid.timer" \
        || grep -q '^WantedBy=timers.target' "${unitdir}/sanoid.timer"; then
      echo "ERROR: sanoid.timer must be WantedBy=multi-user.target only" >&2
      exit 1
    fi
    if grep -q /usr/sbin "${unitdir}"/sanoid*; then
      echo "ERROR: a sanoid unit still names /usr/sbin" >&2
      exit 1
    fi
    install -D -m 0644 local/sanoid-tmpfiles.conf "%{install-root}%{indep-libdir}/tmpfiles.d/sanoid.conf"

  - |
    set -euo pipefail
    # Fail the build if a script needs a module the sysext will not carry.
    export PERL5LIB="%{install-root}$(perl -MConfig -e 'print $Config{vendorlib}')"
    for t in sanoid syncoid findoid; do
      perl -c "%{install-root}%{bindir}/${t}"
    done
