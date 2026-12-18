kind: manual
description: |
  Fork only: bluefin-update-source switches systemd-sysupdate between the
  official Bluefin Server releases and this fork's (files/fork/). It ships the
  two public signing keyrings and the two Secure Boot DB certificates (DER)
  it copies to /etc/bluefin/update-source, so a node keeps the choice, and a
  way back, after switching to an official image.

build-depends:
  - base/base-stack.bst
  - freedesktop-sdk.bst:components/openssl.bst

sources:
  - kind: local
    path: files/fork
    directory: fork
  # The public half of the key that signs this build's SHA256SUMS, and the
  # certificate its UKIs are signed with (public files only: never depend on
  # a private-key element from the OS).
  - kind: local
    path: files/boot-keys/import-pubring.pgp
    directory: fork
  - kind: local
    path: files/boot-keys/DB.crt
    directory: fork

variables:
  strip-binaries: ""

config:
  install-commands:
    - |
      set -euo pipefail
      share="%{install-root}/usr/share/bluefin/update-source"
      install -Dm0755 fork/bluefin-update-source "%{install-root}/usr/bin/bluefin-update-source"
      install -Dm0644 fork/bluefin-update-source.service "${share}/bluefin-update-source.service"
      install -Dm0644 fork/official-pubring.pgp "${share}/official.pgp"
      install -Dm0644 fork/import-pubring.pgp "${share}/fork.pgp"
      openssl x509 -in fork/official-db.crt -outform der -out "${share}/official-db.der"
      openssl x509 -in fork/DB.crt -outform der -out "${share}/fork-db.der"
      chmod 0644 "${share}"/*.der
      if cmp -s "${share}/official.pgp" "${share}/fork.pgp" || cmp -s "${share}/official-db.der" "${share}/fork-db.der"; then
        echo "ERROR: the fork's keys are the official ones" >&2
        exit 1
      fi
