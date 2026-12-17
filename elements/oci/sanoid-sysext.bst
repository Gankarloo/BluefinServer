kind: manual
description: |
  Produce the opt-in sanoid/syncoid systemd-sysext.

  Output: sanoid_<image-version>.raw.zst and SHA256SUMS. Contents: sanoid,
  syncoid and findoid with their units, tmpfiles.d and the two CPAN modules
  (in Perl's vendorlib) from zfs/sanoid.bst. The Perl interpreter and its
  core modules are not shipped: the base image already carries
  freedesktop-sdk.bst:components/perl.bst, and this sysext is locked to the
  image it was built with (the QEMU sanoid check runs the tools on it).
  mbuffer and pv, which syncoid uses when present, come from
  zfs/syncoid-helpers.bst.

  The tools drive the zfs and zpool commands, so they are useful only with
  the zfs sysext merged too. Units ship disabled (80-sanoid.preset); an
  operator writes /etc/sanoid/sanoid.conf and enables sanoid.timer.

(@):
- include/arch.yml
- include/image.yml
- include/sanoid.yml
- include/sysext.yml

build-depends:
- base/base-stack.bst
- freedesktop-sdk.bst:components/erofs-utils.bst
- freedesktop-sdk.bst:components/findutils.bst
- freedesktop-sdk.bst:components/zstd.bst
- filename: zfs/sanoid.bst
  config:
    location: /sanoid
- filename: zfs/syncoid-helpers.bst
  config:
    location: /syncoid-helpers

sources:
- kind: local
  path: files/sanoid/sysext
  directory: sysext-src

variables:
  strip-binaries: ""
  sysext-name: "sanoid"
  sysext-image: "sanoid_%{image-version}"
  sysext-release: "sanoid_%{image-version}"
  sysext-version: "%{image-version}"
  sysext-architecture: "%{systemd-arch}"

config:
  install-commands:
  - |
    set -euo pipefail
    mkdir -p "sysext%{bindir}" "sysext%{indep-libdir}"

    # sanoid.bst has no runtime dependencies, so its staged tree is its own.
    cp -a /sanoid%{prefix}/. "sysext%{prefix}/"
    cp -a /syncoid-helpers%{bindir}/mbuffer /syncoid-helpers%{bindir}/pv "sysext%{bindir}/"
    install -D -m 0644 sysext-src/80-sanoid.preset \
      "sysext%{indep-libdir}/systemd/system-preset/80-sanoid.preset"

  - |
    set -euo pipefail
    # Nothing outside this allow-list: anything else would shadow the base
    # image (its own Perl, say). The CPAN modules stay under vendor_perl,
    # which the base image's Perl searches but does not populate.
    unexpected="$(cd sysext && find . -mindepth 1 \( -type f -o -type l \) \
      ! -path './usr/bin/sanoid' ! -path './usr/bin/syncoid' ! -path './usr/bin/findoid' \
      ! -path './usr/bin/mbuffer' ! -path './usr/bin/pv' \
      ! -path './usr/lib/perl5/vendor_perl/*' ! -path './usr/share/sanoid/*' \
      ! -path './usr/lib/systemd/system/sanoid*' \
      ! -path './usr/lib/systemd/system-preset/80-sanoid.preset' \
      ! -path './usr/lib/tmpfiles.d/sanoid.conf')"
    if [ -n "${unexpected}" ]; then
      echo "ERROR: unexpected files in the sanoid sysext:" >&2
      echo "${unexpected}" >&2
      exit 1
    fi

  - "%{sysext-pack}"
