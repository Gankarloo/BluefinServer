kind: manual
description: |
  mbuffer (stream buffering) and pv (progress bar), the optional helpers
  syncoid looks for on PATH. FSDK ships neither.

  Both are built to need only glibc and libgcc_s, which the base image has: mbuffer
  without MD5 hashing (OpenSSL; syncoid does not use it) and pv without
  ncurses (terminal colours only). The build fails if either links anything
  else, so a new dependency cannot reach the sysext unnoticed.

  No runtime `depends:` on purpose: oci/sanoid-sysext.bst stages this
  artifact at a private location.

(@):
- include/sanoid.yml

build-depends:
- base/base-stack.bst
- freedesktop-sdk.bst:public-stacks/buildsystem-autotools.bst

sources:
- kind: tar
  url: mbuffer_dl:mbuffer-%{mbuffer-version}.tgz
  ref: ed9b717f9517b0ad0a0c1fb42c809dfb615db442833b7b5c8442e224b45d86bf
  directory: mbuffer
- kind: tar
  url: codeberg:ivarch/pv/releases/download/v%{pv-version}/pv-%{pv-version}.tar.gz
  ref: 5326ed7ee95ef18039390c0b17891ac28985ac7c7a4235070fab767c1fe37bd8
  directory: pv

config:
  build-commands:
  - |
    set -eu
    cd mbuffer
    ./configure --prefix=%{prefix} --sysconfdir=%{sysconfdir} --disable-md5
    make mbuffer
  - |
    set -eu
    cd pv
    ./configure --prefix=%{prefix} --without-ncurses --disable-nls
    make pv

  install-commands:
  - |
    set -eu
    install -D -m 0755 -t "%{install-root}%{bindir}" mbuffer/mbuffer pv/pv
    for b in mbuffer pv; do
      needed="$(readelf -d "%{install-root}%{bindir}/${b}" | sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p')"
      [ -n "${needed}" ] || { echo "ERROR: cannot read the libraries ${b} needs" >&2; exit 1; }
      for lib in ${needed}; do
        case "${lib}" in
          libc.so.6|libm.so.6|libgcc_s.so.1|ld-linux*.so.*) ;;
          *) echo "ERROR: ${b} links ${lib}, which is neither glibc nor libgcc_s" >&2; exit 1 ;;
        esac
      done
    done
    # They must run: syncoid pipes every stream through them.
    printf ok > in
    [ "$("%{install-root}%{bindir}/mbuffer" -q -s 128k -m 16M < in)" = ok ]
    [ "$("%{install-root}%{bindir}/pv" -q < in)" = ok ]
