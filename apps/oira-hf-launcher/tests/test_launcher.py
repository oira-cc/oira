from __future__ import annotations

import hashlib
import io
import subprocess
import tarfile
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from oira_launcher.main import (
    OiraLauncherApp,
    build_handoff_command,
    create_app,
    ensure_first_boot_env,
    oira_bin_path,
    parse_sha256_file,
    prepare_bootstrap_access,
    safe_extract_tarball,
    verify_sha256,
)


def _make_valid_tarball(path: Path) -> str:
    with tarfile.open(path, "w:gz") as tf:
        payload = b"#!/bin/sh\necho oira\n"
        info = tarfile.TarInfo(name="_build/prod/rel/oira/bin/oira")
        info.size = len(payload)
        info.mode = 0o755
        tf.addfile(info, io.BytesIO(payload))
    return hashlib.sha256(path.read_bytes()).hexdigest()


def test_sha256_verification_passes_and_blocks_tampering(tmp_path: Path) -> None:
    artifact = tmp_path / "oira-0.2.0-linux-aarch64.tar.gz"
    good_hex = _make_valid_tarball(artifact)
    assert parse_sha256_file(f"{good_hex}  oira-0.2.0-linux-aarch64.tar.gz\n") == good_hex
    assert verify_sha256(artifact, good_hex) is True

    bad_hex = "0" * 64
    assert verify_sha256(artifact, bad_hex) is False

    with pytest.raises(ValueError):
        parse_sha256_file("not-a-valid-sha")


def test_safe_extract_blocks_path_traversal(tmp_path: Path) -> None:
    evil_tar = tmp_path / "evil.tar.gz"
    with tarfile.open(evil_tar, "w:gz") as tf:
        data = b"pwned"
        info = tarfile.TarInfo(name="../../etc/evil")
        info.size = len(data)
        tf.addfile(info, io.BytesIO(data))

    with pytest.raises(ValueError, match="unsafe archive path"):
        safe_extract_tarball(evil_tar, tmp_path / "dest")


def test_handoff_command_uses_detached_systemd_run_and_showcase_edition(tmp_path: Path) -> None:
    hash_file = tmp_path / "launcher_bootstrap.sha256"
    cmd = build_handoff_command(
        install_dir=tmp_path / "oira-beam",
        bootstrap_hash_file=hash_file,
        edition="showcase",
    )
    assert cmd[0:3] == ["sudo", "-n", "systemd-run"]
    assert any(arg.startswith("--unit=oira-handoff-") for arg in cmd)
    assert "sudo -n systemctl stop reachy-mini-daemon" in cmd[-1]
    assert 'start' in cmd[-1]
    assert 'daemon' not in cmd[-1].split('exec')[-1]
    assert "OIRA_EDITION" in cmd[-1]
    assert "Qwen/Qwen3-ASR-1.7B" in cmd[-1]
    assert str(hash_file) in cmd[-1]
    assert str(oira_bin_path(tmp_path / "oira-beam")) in cmd[-1]


def test_bootstrap_access_writes_only_sha256_hash_never_raw_token(tmp_path: Path) -> None:
    raw_token, hash_file = prepare_bootstrap_access(memory_dir=tmp_path)
    stored = hash_file.read_text(encoding="utf-8").strip()
    assert raw_token not in stored
    assert stored == hashlib.sha256(raw_token.encode("utf-8")).hexdigest()


def test_first_boot_env_provisions_showcase_defaults(tmp_path: Path) -> None:
    env_file = ensure_first_boot_env(
        env_file=tmp_path / "env",
        cert_dir=tmp_path / "certs",
        memory_dir=tmp_path / "memory",
    )
    text = env_file.read_text(encoding="utf-8")
    assert 'PORT="6767"' in text
    assert 'HTTPS_PORT="6768"' in text
    assert 'OIRA_EDITION="showcase"' in text
    assert 'OIRA_PYTHON_ORGANS_ENABLED="false"' in text
    assert 'OIRA_HF_STT_MODEL="Qwen/Qwen3-ASR-1.7B"' in text
    assert "SECRET_KEY_BASE=" in text


def test_fastapi_install_and_confirmed_switch_flow(tmp_path: Path) -> None:
    install_dir = tmp_path / "oira-beam"
    source_tar = tmp_path / "source.tar.gz"
    good_hex = _make_valid_tarball(source_tar)

    def fake_downloader(url: str, dest: Path) -> None:
        if url.endswith(".sha256"):
            dest.write_text(f"{good_hex}  oira-0.2.0-linux-aarch64.tar.gz\n", encoding="utf-8")
        else:
            dest.write_bytes(source_tar.read_bytes())

    ran_cmds: list[list[str]] = []

    def fake_runner(cmd: list[str]) -> subprocess.CompletedProcess[str]:
        ran_cmds.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout="Running as unit", stderr="")

    app = create_app(
        install_dir=install_dir,
        env_file=tmp_path / "env",
        memory_dir=tmp_path / "memory",
        cert_dir=tmp_path / "certs",
        downloader=fake_downloader,
        command_runner=fake_runner,
    )
    client = TestClient(app)

    status_before = client.get("/api/status").json()
    assert status_before["installed"] is False
    assert status_before["stock_preserved"] is True
    assert status_before["edition"] == "showcase"

    # Cannot switch before installing or without explicit confirmation
    assert client.post("/api/switch-to-oira", json={"confirm": False}).status_code == 400
    assert client.post("/api/switch-to-oira", json={"confirm": True}).status_code == 409

    # Install with SHA-256 verification
    res_install = client.post("/api/install", json={})
    assert res_install.status_code == 200
    body = res_install.json()
    assert body["installed"] is True
    assert body["sha256"] == good_hex
    assert oira_bin_path(install_dir).is_file()

    # Now confirmed handoff succeeds and returns single-use bootstrap link to /showcase
    res_switch = client.post("/api/switch-to-oira", json={"confirm": True})
    assert res_switch.status_code == 200
    payload = res_switch.json()
    assert payload["handoff_scheduled"] is True
    assert payload["oira_port"] == 6767
    assert payload["edition"] == "showcase"
    assert payload["studio_path"] == "/showcase"
    assert payload["launch_path"].startswith("/access/link/")
    assert payload["launch_path"].endswith("?return_to=/showcase")
    assert len(ran_cmds) == 1
    assert ran_cmds[0][0:3] == ["sudo", "-n", "systemd-run"]


def test_fastapi_install_rejects_corrupted_checksum(tmp_path: Path) -> None:
    install_dir = tmp_path / "oira-beam"
    source_tar = tmp_path / "source.tar.gz"
    _make_valid_tarball(source_tar)

    def corrupted_downloader(url: str, dest: Path) -> None:
        if url.endswith(".sha256"):
            dest.write_text(f"{'f' * 64}  oira-0.2.0-linux-aarch64.tar.gz\n", encoding="utf-8")
        else:
            dest.write_bytes(source_tar.read_bytes())

    app = create_app(install_dir=install_dir, downloader=corrupted_downloader)
    client = TestClient(app)

    res = client.post("/api/install", json={})
    assert res.status_code == 422
    assert "SHA-256" in res.json()["detail"]
    assert not oira_bin_path(install_dir).exists()


def test_oira_launcher_app_accepts_running_on_wireless_kwarg() -> None:
    assert OiraLauncherApp.request_media_backend is None
    app_instance = OiraLauncherApp(running_on_wireless=True)
    assert app_instance.settings_app is not None
    client = TestClient(app_instance.settings_app)
    res = client.get("/api/status")
    assert res.status_code == 200
    assert res.json()["ok"] is True


def test_background_install_returns_202_and_reaches_ready(tmp_path: Path) -> None:
    import time

    install_dir = tmp_path / "oira-beam"
    source_tar = tmp_path / "source.tar.gz"
    good_hex = _make_valid_tarball(source_tar)

    def fake_downloader(url: str, dest: Path) -> None:
        if url.endswith(".sha256"):
            dest.write_text(f"{good_hex}  oira-0.2.0-linux-aarch64.tar.gz\n", encoding="utf-8")
        else:
            dest.write_bytes(source_tar.read_bytes())

    app = create_app(
        install_dir=install_dir,
        env_file=tmp_path / "env",
        memory_dir=tmp_path / "memory",
        cert_dir=tmp_path / "certs",
        downloader=fake_downloader,
    )
    client = TestClient(app)

    res = client.post("/api/install", json={"background": True})
    assert res.status_code == 202
    assert res.json()["started"] is True

    deadline = time.time() + 5.0
    status = {}
    while time.time() < deadline:
        status = client.get("/api/status").json()
        if not status["installing"]:
            break
        time.sleep(0.05)

    assert status["installed"] is True
    assert status["stage"] == "ready"
    assert status["progress_pct"] == 100
    assert status["verified_sha256"] == good_hex


def test_mobile_app_lan_probe_head_and_cors_succeed(tmp_path: Path) -> None:
    app = create_app(
        install_dir=tmp_path / "oira-beam",
        env_file=tmp_path / "env",
        memory_dir=tmp_path / "memory",
        cert_dir=tmp_path / "certs",
    )
    client = TestClient(app)

    assert OiraLauncherApp.custom_app_url == "http://0.0.0.0:8042/"

    head = client.head("/", headers={"Origin": "capacitor://localhost"})
    assert head.status_code == 200
    assert head.headers.get("access-control-allow-origin") == "*"

    opt = client.options(
        "/",
        headers={
            "Origin": "capacitor://localhost",
            "Access-Control-Request-Method": "GET",
        },
    )
    assert opt.status_code == 200
    assert opt.headers.get("access-control-allow-origin") == "*"
