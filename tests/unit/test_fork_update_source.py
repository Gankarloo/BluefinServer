"""Fork only: bluefin-update-source switches sysupdate between release sources.

Runs the script against a directory used as / (BLUEFIN_UPDATE_SOURCE_ROOT),
with a fake efivarfs and the systemctl calls recorded instead of made.
"""

import os
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "files" / "fork" / "bluefin-update-source"
ELEMENT = ROOT / "elements" / "bluefin-server" / "os-fork-update-source.bst"
OFFICIAL = "https://github.com/projectbluefin/server/releases/latest/download/"
FORK = "https://github.com/Gankarloo/BluefinServer/releases/latest/download/"
GLOBAL = "8be4df61-93ca-11d2-aa0d-00e098032b8c"
DB = "d719b2cb-3d3a-4596-a3bc-dad00e67656f"

OFFICIAL_DER = b"\x30\x82official-db-certificate"
FORK_DER = b"\x30\x82fork-db-certificate"


def node(tmp_path: Path) -> Path:
    """A fork image: its transfers, the shipped keys, no choice made yet."""
    root = tmp_path / "root"
    shutil.copytree(ROOT / "files" / "os" / "sysupdate.d", root / "usr/lib/sysupdate.d")
    shutil.copytree(ROOT / "files" / "os" / "sysupdate.k0s.d", root / "usr/lib/sysupdate.k0s.d")
    share = root / "usr/share/bluefin/update-source"
    share.mkdir(parents=True)
    (share / "official.pgp").write_bytes(b"official-key")
    (share / "fork.pgp").write_bytes(b"fork-key")
    (share / "official-db.der").write_bytes(OFFICIAL_DER)
    (share / "fork-db.der").write_bytes(FORK_DER)
    shutil.copy(ROOT / "files" / "fork" / "bluefin-update-source.service", share)
    script = root / "usr/bin/bluefin-update-source"
    script.parent.mkdir(parents=True)
    shutil.copy(SCRIPT, script)
    return root


def efivars(tmp_path: Path, secure_boot: bool, db: bytes) -> Path:
    d = tmp_path / "efivars"
    d.mkdir(exist_ok=True)
    attrs = b"\x07\x00\x00\x00"
    (d / f"SecureBoot-{GLOBAL}").write_bytes(attrs + (b"\x01" if secure_boot else b"\x00"))
    (d / f"db-{DB}").write_bytes(attrs + b"list-header" + db + b"tail")
    return d


def run(root: Path, *args: str, script: Path | None = None, vars_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
    log = root.parent / "systemctl.log"
    fake = root.parent / "systemctl"
    fake.write_text(f'#!/bin/sh\necho "$*" >> {log}\n')
    fake.chmod(0o755)
    env = {
        **os.environ,
        "BLUEFIN_UPDATE_SOURCE_ROOT": str(root),
        "BLUEFIN_EFIVARS": str(vars_dir or root.parent / "no-efivars"),
        "SYSTEMCTL": str(fake),
    }
    return subprocess.run(
        ["bash", str(script or root / "usr/bin/bluefin-update-source"), *args],
        env=env,
        capture_output=True,
        text=True,
    )


def source_paths(transfer: str) -> list[str]:
    section, paths = "", []
    for line in transfer.splitlines():
        if line.startswith("["):
            section = line
        elif line.startswith("Path=") and section == "[Source]":
            paths.append(line[5:])
    return paths


def test_choosing_a_source_rewrites_only_the_source_address(tmp_path: Path) -> None:
    root = node(tmp_path)
    result = run(root, "official")
    assert result.returncode == 0, result.stderr
    shipped = sorted(p.name for p in (root / "usr/lib/sysupdate.d").glob("*.transfer"))
    written = sorted(p.name for p in (root / "run/sysupdate.d").glob("*.transfer"))
    assert written == shipped
    assert (root / "run/sysupdate.k0s.d/70-k0s.transfer").exists()
    for f in (root / "run").glob("sysupdate*.d/*.transfer"):
        text = f.read_text()
        assert source_paths(text) == [OFFICIAL], f
        # Everything but the source address is the image's own transfer.
        original = (root / "usr/lib" / f.parent.name / f.name).read_text()
        body = text.split("\n", 1)[1]
        assert re.sub(r"(?m)^Path=https://\S+$", "", body) == re.sub(r"(?m)^Path=https://\S+$", "", original)
    assert (root / "etc/bluefin/update-source/source").read_text().strip() == "official"


def test_the_keyring_trusts_both_sources_and_the_unit_outlives_the_image(tmp_path: Path) -> None:
    root = node(tmp_path)
    assert run(root, "fork").returncode == 0
    assert (root / "etc/systemd/import-pubring.pgp").read_bytes() == b"official-key" + b"fork-key"
    state = root / "etc/bluefin/update-source"
    for name in ("bluefin-update-source", "official.pgp", "fork.pgp", "official-db.der", "fork-db.der"):
        assert (state / name).is_file(), name
    unit = (root / "etc/systemd/system/bluefin-update-source.service").read_text()
    assert "ExecStart=/usr/bin/bash /etc/bluefin/update-source/bluefin-update-source apply" in unit
    assert "enable --quiet bluefin-update-source.service" in (tmp_path / "systemctl.log").read_text()


def test_switching_back_works_from_an_image_without_the_tool(tmp_path: Path) -> None:
    root = node(tmp_path)
    assert run(root, "fork").returncode == 0
    # An official image: no tool, no shipped keys, official addresses.
    shutil.rmtree(root / "usr/share/bluefin")
    (root / "usr/bin/bluefin-update-source").unlink()
    for f in (root / "usr/lib/sysupdate.d").glob("*.transfer"):
        f.write_text(f.read_text().replace(FORK, OFFICIAL))
    shutil.rmtree(root / "run")
    kept = root / "etc/bluefin/update-source/bluefin-update-source"
    assert run(root, "apply", script=kept).returncode == 0
    assert all(source_paths(f.read_text()) == [FORK] for f in (root / "run/sysupdate.d").glob("*.transfer"))
    result = run(root, "official", script=kept)
    assert result.returncode == 0, result.stderr
    assert all(source_paths(f.read_text()) == [OFFICIAL] for f in (root / "run/sysupdate.d").glob("*.transfer"))


def test_an_operator_override_is_left_alone(tmp_path: Path) -> None:
    root = node(tmp_path)
    own = root / "etc/sysupdate.d/10-usr.transfer"
    own.parent.mkdir(parents=True)
    own.write_text("[Source]\nPath=http://mirror.example/\n")
    other = root / "run/sysupdate.d/99-other.transfer"
    other.parent.mkdir(parents=True)
    other.write_text("[Source]\nPath=http://other.example/\n")
    assert run(root, "fork").returncode == 0
    assert not (root / "run/sysupdate.d/10-usr.transfer").exists()
    assert run(root, "image").returncode == 0
    assert own.exists() and other.exists()
    assert not list((root / "run/sysupdate.d").glob("[0-4]*.transfer"))


def test_going_back_to_the_image_removes_what_it_added(tmp_path: Path) -> None:
    root = node(tmp_path)
    assert run(root, "official").returncode == 0
    result = run(root, "image")
    assert result.returncode == 0, result.stderr
    assert not (root / "etc/systemd/import-pubring.pgp").exists()
    assert not (root / "etc/systemd/system/bluefin-update-source.service").exists()
    assert not (root / "etc/bluefin/update-source/source").exists()
    assert not list((root / "run").glob("sysupdate*.d/*.transfer"))
    # The way back stays.
    assert (root / "etc/bluefin/update-source/bluefin-update-source").exists()


def test_a_foreign_keyring_is_never_replaced(tmp_path: Path) -> None:
    root = node(tmp_path)
    keyring = root / "etc/systemd/import-pubring.pgp"
    keyring.parent.mkdir(parents=True)
    keyring.write_bytes(b"someone-elses-key")
    result = run(root, "fork")
    assert result.returncode != 0
    assert "is not ours" in result.stderr
    assert keyring.read_bytes() == b"someone-elses-key"


def test_a_firmware_db_without_the_sources_certificate_is_reported(tmp_path: Path) -> None:
    root = node(tmp_path)
    only_fork = efivars(tmp_path, True, FORK_DER)
    result = run(root, "official", vars_dir=only_fork)
    assert result.returncode == 0
    assert "lacks the official DB certificate" in result.stderr
    status = run(root, "status", vars_dir=only_fork).stdout
    assert "db trusts official: no" in status and "db trusts fork: yes" in status
    both = efivars(tmp_path, True, FORK_DER + OFFICIAL_DER)
    assert "lacks" not in run(root, "official", vars_dir=both).stderr


def test_following_official_with_sanoid_enabled_warns(tmp_path: Path) -> None:
    root = node(tmp_path)
    enable = root / "etc/sysupdate.d/sanoid.feature.d/enable.conf"
    enable.parent.mkdir(parents=True)
    enable.write_text("[Feature]\nEnabled=true\n")
    assert "sanoid feature is enabled" in run(root, "official").stderr
    assert "sanoid" not in run(root, "fork").stderr


def test_the_element_ships_every_file_the_tool_copies() -> None:
    script = SCRIPT.read_text(encoding="utf-8")
    copied = re.search(r"for f in (official\.pgp [^;]+); do", script)
    assert copied
    element = ELEMENT.read_text(encoding="utf-8")
    for name in copied[1].split():
        assert f'"${{share}}/{name}"' in element, name
    # The fork's address is the one its own transfers use.
    assert f"FORK_URL={FORK}" in script
    usr = (ROOT / "files/os/sysupdate.d/10-usr.transfer").read_text(encoding="utf-8")
    assert f"Path={FORK}" in usr
