kind: manual
description: |
  Produce the opt-in sanoid/syncoid systemd-sysext.

  Output: sanoid_<image-version>.raw.zst and SHA256SUMS. Contents: sanoid,
  syncoid and findoid with their units, tmpfiles.d and the two CPAN modules
  from zfs/sanoid.bst, plus the Perl interpreter and its library tree from
  freedesktop-sdk.bst:components/perl.bst (the base image has no Perl).
  Only Perl's own files are copied: its runtime dependencies (glibc,
  libxcrypt, ...) are in the base image. mbuffer and pv, which syncoid uses
  when present, come from zfs/syncoid-helpers.bst.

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
- filename: freedesktop-sdk.bst:components/perl.bst
  config:
    location: /perl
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

    # The interpreter and its library tree (core modules and libperl.so under
    # archlib/CORE), without documentation or C headers.
    cp -a /perl%{bindir}/perl /perl%{bindir}/perl5.* "sysext%{bindir}/"
    cp -a "/perl%{indep-libdir}/perl5" "sysext%{indep-libdir}/"
    find "sysext%{indep-libdir}/perl5" \
      \( -name '*.pod' -o -name '*.h' -o -name '.packlist' \) -delete
    rm -rf "sysext%{indep-libdir}/perl5"/*/pod

    # sanoid.bst has no runtime dependencies, so its staged tree is its own.
    cp -a /sanoid%{prefix}/. "sysext%{prefix}/"
    cp -a /syncoid-helpers%{bindir}/mbuffer /syncoid-helpers%{bindir}/pv "sysext%{bindir}/"
    install -D -m 0644 sysext-src/80-sanoid.preset \
      "sysext%{indep-libdir}/systemd/system-preset/80-sanoid.preset"

  - |
    set -euo pipefail
    # Nothing outside this allow-list: anything else would shadow the base
    # image (a staged runtime dependency of perl.bst leaking in, say).
    unexpected="$(cd sysext && find . -mindepth 1 \( -type f -o -type l \) \
      ! -path './usr/bin/perl' ! -path './usr/bin/perl5.*' \
      ! -path './usr/bin/sanoid' ! -path './usr/bin/syncoid' ! -path './usr/bin/findoid' \
      ! -path './usr/bin/mbuffer' ! -path './usr/bin/pv' \
      ! -path './usr/lib/perl5/*' ! -path './usr/share/sanoid/*' \
      ! -path './usr/lib/systemd/system/sanoid*' \
      ! -path './usr/lib/systemd/system-preset/80-sanoid.preset' \
      ! -path './usr/lib/tmpfiles.d/sanoid.conf')"
    if [ -n "${unexpected}" ]; then
      echo "ERROR: unexpected files in the sanoid sysext:" >&2
      echo "${unexpected}" >&2
      exit 1
    fi

  - "%{sysext-pack}"
