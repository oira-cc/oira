"""Standard Reachy Mini app that installs & launches Oira Live (BEAM + Rust OS).

Safety & Coexistence Guarantees:
- Never modifies `/venvs/mini_daemon`, `reachy-mini-bluetooth.service`, or system `apt` packages.
- Extracts exclusively inside `/home/pollen/oira-beam` after strict SHA-256 verification.
- Never installs or switches OS automatically on startup; both actions require explicit user clicks.
- Uses detached `sudo -n systemd-run` so stopping `reachy-mini-daemon` runs cleanly outside
  the daemon's own systemd cgroup.
- Zero-SSH first boot: auto-provisions per-robot `SECRET_KEY_BASE`, local self-signed TLS
  cert, and a single-use SHA-256-hashed bootstrap grant (raw token never written to disk).
"""

from __future__ import annotations

import hashlib
import hmac
import os
import platform
import secrets
import shutil
import socket
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any, Callable

from fastapi import FastAPI, HTTPException, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel

try:
    from reachy_mini import ReachyMini
    from reachy_mini.apps.app import ReachyMiniApp
except ImportError:  # Allows standalone unit testing without the robot SDK installed
    ReachyMini = Any  # type: ignore[misc,assignment]

    class ReachyMiniApp:  # type: ignore[no-redef]
        custom_app_url: str | None = None
        request_media_backend: str | None = None

        def __init__(self, *args: Any, **kwargs: Any) -> None:
            self.settings_app: FastAPI | None = None


DEFAULT_VERSION = os.environ.get("OIRA_RELEASE_VERSION", "0.2.0")
DEFAULT_RELEASE_BASE_URL = os.environ.get(
    "OIRA_RELEASE_BASE_URL",
    "https://huggingface.co/oira-cc/oira-models/resolve/main/releases",
)
DEFAULT_INSTALL_DIR = Path(os.environ.get("OIRA_INSTALL_DIR", "/home/pollen/oira-beam"))
DEFAULT_ENV_FILE = Path(os.environ.get("OIRA_ENV_FILE", "/home/pollen/.config/oira/env"))
DEFAULT_MEMORY_DIR = Path(os.environ.get("OIRA_WORLD_DATA_DIR", "/home/pollen/.config/oira/memory"))
DEFAULT_CERT_DIR = Path(os.environ.get("OIRA_CERT_DIR", "/home/pollen/.config/oira/certs"))
DEFAULT_HTTP_PORT = int(os.environ.get("OIRA_HTTP_PORT", "6767"))
DEFAULT_HTTPS_PORT = int(os.environ.get("OIRA_HTTPS_PORT", "6768"))
STATIC_DIR = Path(__file__).resolve().parent / "static"


class SwitchRequest(BaseModel):
    confirm: bool = False


class InstallRequest(BaseModel):
    release_base_url: str | None = None
    version: str | None = None
    background: bool = False


def release_artifact_name(version: str = DEFAULT_VERSION) -> str:
    return f"oira-{version}-linux-aarch64.tar.gz"


def parse_sha256_file(raw: str) -> str:
    """Parse a standard `sha256sum` line (`<64-hex>  <filename>`) or raw 64-hex digest."""
    first_token = raw.strip().split()[0].lower() if raw.strip() else ""
    if len(first_token) != 64 or any(c not in "0123456789abcdef" for c in first_token):
        raise ValueError("Invalid SHA-256 checksum file format")
    return first_token


def compute_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def verify_sha256(file_path: Path, expected_hex: str) -> bool:
    expected = parse_sha256_file(expected_hex)
    actual = compute_sha256(file_path)
    return hmac.compare_digest(actual, expected)


def safe_extract_tarball(
    tar_path: Path,
    dest_dir: Path,
    on_progress: Callable[[int, int], None] | None = None,
) -> None:
    """Safely extract a `.tar.gz` release into `dest_dir`, blocking path traversal & unsafe links."""
    dest_resolved = dest_dir.resolve()
    dest_resolved.mkdir(parents=True, exist_ok=True)

    with tarfile.open(tar_path, "r:gz") as tf:
        members = tf.getmembers()
        for member in members:
            member_path = (dest_resolved / member.name).resolve()
            if not (member_path == dest_resolved or str(member_path).startswith(str(dest_resolved) + os.sep)):
                raise ValueError(f"Blocked unsafe archive path: {member.name}")
            if member.issym() or member.islnk():
                link_target = (member_path.parent / member.linkname).resolve()
                if not (link_target == dest_resolved or str(link_target).startswith(str(dest_resolved) + os.sep)):
                    raise ValueError(f"Blocked unsafe archive symlink: {member.name} -> {member.linkname}")
            if member.isdev():
                raise ValueError(f"Blocked device node in archive: {member.name}")

        total = len(members)
        if on_progress is None:
            try:
                tf.extractall(path=dest_resolved, members=members, filter="data")
            except TypeError:
                tf.extractall(path=dest_resolved, members=members)
        else:
            step = max(1, total // 25)
            for idx, member in enumerate(members, 1):
                try:
                    tf.extract(member, path=dest_resolved, filter="data")
                except TypeError:
                    tf.extract(member, path=dest_resolved)
                if idx == 1 or idx == total or idx % step == 0:
                    on_progress(idx, total)


def oira_bin_path(install_dir: Path = DEFAULT_INSTALL_DIR) -> Path:
    return install_dir / "_build" / "prod" / "rel" / "oira" / "bin" / "oira"


def ensure_local_tls_cert(cert_dir: Path = DEFAULT_CERT_DIR) -> tuple[Path, Path]:
    """Ensure a unique per-robot self-signed TLS cert exists for optional HTTPS port 6768."""
    cert_dir.mkdir(parents=True, exist_ok=True)
    cert_path = cert_dir / "selfsigned.pem"
    key_path = cert_dir / "selfsigned_key.pem"
    if cert_path.is_file() and key_path.is_file():
        return cert_path, key_path

    hostname = socket.gethostname() or "reachy-mini.local"
    san_entries = ["DNS:localhost", "DNS:reachy-mini.local", f"DNS:{hostname}", "IP:127.0.0.1"]
    try:
        for ip in socket.gethostbyname_ex(hostname)[2]:
            if ip and f"IP:{ip}" not in san_entries:
                san_entries.append(f"IP:{ip}")
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect(("8.8.8.8", 80))
            lan_ip = sock.getsockname()[0]
            if lan_ip and f"IP:{lan_ip}" not in san_entries:
                san_entries.append(f"IP:{lan_ip}")
        finally:
            sock.close()
    except OSError:
        pass
    san = ",".join(san_entries)
    openssl = shutil.which("openssl")
    if openssl:
        subprocess.run(
            [
                openssl,
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-days",
                "825",
                "-subj",
                f"/CN={hostname}",
                "-addext",
                f"subjectAltName={san}",
                "-keyout",
                str(key_path),
                "-out",
                str(cert_path),
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if key_path.is_file():
            os.chmod(key_path, 0o600)
    return cert_path, key_path


def ensure_first_boot_env(
    env_file: Path = DEFAULT_ENV_FILE,
    cert_dir: Path = DEFAULT_CERT_DIR,
    memory_dir: Path = DEFAULT_MEMORY_DIR,
) -> Path:
    """Create a safe `0600` runtime env file on first launch (never overwrites existing secrets)."""
    env_file.parent.mkdir(parents=True, exist_ok=True)
    memory_dir.mkdir(parents=True, exist_ok=True)
    cert_path, key_path = ensure_local_tls_cert(cert_dir)

    existing = env_file.read_text(encoding="utf-8") if env_file.is_file() else ""
    lines = [line for line in existing.splitlines() if line.strip()]
    existing_keys = {
        line.replace("export ", "", 1).split("=", 1)[0].strip()
        for line in lines
        if "=" in line and not line.lstrip().startswith("#")
    }

    defaults = {
        "SECRET_KEY_BASE": secrets.token_urlsafe(64),
        "PHX_HOST": socket.gethostname() or "reachy-mini.local",
        "PORT": str(DEFAULT_HTTP_PORT),
        "HTTPS_PORT": str(DEFAULT_HTTPS_PORT),
        "SSL_CERT_PATH": str(cert_path),
        "SSL_KEY_PATH": str(key_path),
        "OIRA_EDITION": "showcase",
        "OIRA_PROFILE": "robot",
        "OIRA_BACKEND": "hardware",
        "OIRA_DYNAMIXEL_PORT": "/dev/ttyAMA3",
        "OIRA_PYTHON_ORGANS_ENABLED": "false",
        "OIRA_AUTO_ARM": "false",
        "OIRA_HANDS_FREE_VOICE": "true",
        "OIRA_TTS_SPEAKER": "robot",
        "OIRA_BRAIN_ADAPTER": "huggingface",
        "OIRA_STT_ADAPTER": "huggingface",
        "OIRA_TTS_ADAPTER": "huggingface",
        "OIRA_TTS_VOICE": "Aiden",
        "OIRA_HF_STT_MODEL": "Qwen/Qwen3-ASR-1.7B",
        "OIRA_WORLD_DATA_DIR": str(memory_dir),
    }

    added = False
    for key, val in defaults.items():
        if key not in existing_keys:
            lines.append(f'export {key}="{val}"')
            added = True

    if added or not env_file.is_file():
        env_file.write_text("\n".join(lines) + "\n", encoding="utf-8")
        os.chmod(env_file, 0o600)

    return env_file


def read_env_http_port(env_file: Path = DEFAULT_ENV_FILE, default: int = DEFAULT_HTTP_PORT) -> int:
    """Read configured `PORT` from the Oira env file (falls back to `default`)."""
    if not env_file.is_file():
        return default
    for raw in env_file.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if line.startswith("PORT="):
            val = line.split("=", 1)[1].strip().strip('"').strip("'")
            if val.isdigit():
                return int(val)
    return default


def prepare_bootstrap_access(memory_dir: Path = DEFAULT_MEMORY_DIR) -> tuple[str, Path]:
    """Create a single-use random admin token in RAM and write ONLY its SHA-256 hash (`0600`) to disk."""
    memory_dir.mkdir(parents=True, exist_ok=True)
    raw_token = secrets.token_urlsafe(32)
    token_hash_hex = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
    hash_file = memory_dir / "launcher_bootstrap.sha256"
    hash_file.write_text(token_hash_hex + "\n", encoding="utf-8")
    os.chmod(hash_file, 0o600)
    return raw_token, hash_file


def build_handoff_command(
    install_dir: Path = DEFAULT_INSTALL_DIR,
    env_file: Path = DEFAULT_ENV_FILE,
    memory_dir: Path = DEFAULT_MEMORY_DIR,
    bootstrap_hash_file: Path | None = None,
    edition: str = "showcase",
) -> list[str]:
    """Build detached `systemd-run` handoff args that run outside `reachy-mini-daemon`'s cgroup."""
    unit = f"oira-handoff-{int(time.time())}"
    bin_str = str(oira_bin_path(install_dir))
    env_str = str(env_file)
    mem_str = str(memory_dir)
    bootstrap_export = (
        f'export OIRA_BOOTSTRAP_HASH_FILE="{bootstrap_hash_file}"; '
        if bootstrap_hash_file is not None
        else ""
    )

    script = (
        "sleep 3.5; "
        "sudo -n systemctl stop reachy-mini-daemon || true; "
        "sleep 1; "
        f'mkdir -p "{mem_str}"; '
        f'if [ -f "{env_str}" ]; then set -a; . "{env_str}"; set +a; fi; '
        f'export PORT="${{PORT:-{DEFAULT_HTTP_PORT}}}"; '
        f'export HTTPS_PORT="${{HTTPS_PORT:-{DEFAULT_HTTPS_PORT}}}"; '
        f'export OIRA_EDITION="${{OIRA_EDITION:-{edition}}}"; '
        f'export OIRA_WORLD_DATA_DIR="${{OIRA_WORLD_DATA_DIR:-{mem_str}}}"; '
        f'export OIRA_BACKEND="${{OIRA_BACKEND:-hardware}}"; '
        f'export OIRA_PROFILE="${{OIRA_PROFILE:-robot}}"; '
        f'export OIRA_PYTHON_ORGANS_ENABLED="${{OIRA_PYTHON_ORGANS_ENABLED:-false}}"; '
        f'export OIRA_HANDS_FREE_VOICE="${{OIRA_HANDS_FREE_VOICE:-true}}"; '
        f'export OIRA_BRAIN_ADAPTER="${{OIRA_BRAIN_ADAPTER:-huggingface}}"; '
        f'export OIRA_STT_ADAPTER="${{OIRA_STT_ADAPTER:-huggingface}}"; '
        f'export OIRA_TTS_ADAPTER="${{OIRA_TTS_ADAPTER:-huggingface}}"; '
        f'export OIRA_TTS_VOICE="${{OIRA_TTS_VOICE:-Aiden}}"; '
        f'export OIRA_HF_STT_MODEL="${{OIRA_HF_STT_MODEL:-Qwen/Qwen3-ASR-1.7B}}"; '
        f"{bootstrap_export}"
        f'exec "{bin_str}" start'
    )
    return [
        "sudo",
        "-n",
        "systemd-run",
        f"--unit={unit}",
        "--uid=pollen",
        "--description=Oira BEAM OS non-destructive handoff",
        "/bin/sh",
        "-c",
        script,
    ]


def create_app(
    install_dir: Path = DEFAULT_INSTALL_DIR,
    release_base_url: str = DEFAULT_RELEASE_BASE_URL,
    version: str = DEFAULT_VERSION,
    env_file: Path = DEFAULT_ENV_FILE,
    memory_dir: Path = DEFAULT_MEMORY_DIR,
    cert_dir: Path = DEFAULT_CERT_DIR,
    downloader: Callable[[str, Path], None] | None = None,
    command_runner: Callable[[list[str]], subprocess.CompletedProcess[str]] | None = None,
    app: FastAPI | None = None,
) -> FastAPI:
    register_root = app is None
    if app is None:
        app = FastAPI(title="Oira Live BEAM OS Launcher", version=version)

    # Allow Reachy Mini mobile/desktop WebViews to probe http://<robot-ip>:8042/
    # via HEAD / OPTIONS / CORS fetch when verifying same-Wi-Fi reachability.
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_methods=["*"],
        allow_headers=["*"],
    )

    state: dict[str, Any] = {
        "installing": False,
        "stage": "ready" if oira_bin_path(install_dir).is_file() else "idle",
        "progress_pct": 100 if oira_bin_path(install_dir).is_file() else 0,
        "download_mb": 0,
        "download_total_mb": 0,
        "last_message": "Ready — stock Reachy Mini OS & Bluetooth stay 100% intact.",
        "last_error": None,
        "verified_sha256": None,
    }
    lock = threading.Lock()

    def default_download(url: str, dest: Path) -> None:
        req = urllib.request.Request(url, headers={"User-Agent": f"oira-launcher/{version}"})
        with urllib.request.urlopen(req, timeout=300) as resp, dest.open("wb") as out:
            total = int(resp.headers.get("Content-Length") or 0)
            received = 0
            while True:
                chunk = resp.read(512 * 1024)
                if not chunk:
                    break
                out.write(chunk)
                received += len(chunk)
                if url.endswith(".tar.gz"):
                    with lock:
                        state["stage"] = "downloading"
                        state["download_mb"] = round(received / (1024 * 1024), 1)
                        state["download_total_mb"] = round(total / (1024 * 1024), 1) if total else 0
                        if total:
                            dl_pct = min(100, int(received * 100 / total))
                            # Download represents 0..70% of total install bar
                            state["progress_pct"] = max(2, int(dl_pct * 0.70))
                            state["last_message"] = (
                                f"Downloading Oira Live: {state['download_mb']} / {state['download_total_mb']} MB ({dl_pct}%)..."
                            )

    def default_run(cmd: list[str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(cmd, capture_output=True, text=True, check=False)

    dl = downloader or default_download
    run_cmd = command_runner or default_run

    if register_root:
        @app.get("/")
        def index() -> FileResponse:
            return FileResponse(STATIC_DIR / "index.html")

    @app.head("/")
    def head_index() -> Response:
        return Response(status_code=200)

    @app.head("/api/status")
    def head_status() -> Response:
        return Response(status_code=200)

    @app.get("/api/status")
    def get_status() -> JSONResponse:
        bin_path = oira_bin_path(install_dir)
        artifact = release_artifact_name(version)
        with lock:
            snapshot = dict(state)
        return JSONResponse(
            {
                "ok": True,
                "version": version,
                "edition": "showcase",
                "arch": platform.machine(),
                "installed": bin_path.is_file(),
                "install_dir": str(install_dir),
                "release_url": f"{release_base_url.rstrip('/')}/{artifact}",
                "stock_preserved": True,
                "bluetooth_preserved": True,
                **snapshot,
            }
        )

    def _run_install(req_version: str, base: str) -> dict[str, Any]:
        artifact = release_artifact_name(req_version)
        tar_url = f"{base}/{artifact}"
        sha_url = f"{base}/{artifact}.sha256"

        try:
            with tempfile.TemporaryDirectory(prefix="oira-install-") as tmp_str:
                tmp = Path(tmp_str)
                tar_file = tmp / artifact
                sha_file = tmp / f"{artifact}.sha256"
                stage_dir = tmp / "stage"

                with lock:
                    state["stage"] = "downloading"
                    state["progress_pct"] = 2
                    state["last_message"] = "Fetching SHA-256 checksum from Hugging Face..."

                dl(sha_url, sha_file)
                expected_hex = parse_sha256_file(sha_file.read_text(encoding="utf-8"))

                dl(tar_url, tar_file)
                with lock:
                    state["stage"] = "verifying"
                    state["progress_pct"] = 74
                    state["last_message"] = "Verifying SHA-256 cryptographic checksum..."

                if not verify_sha256(tar_file, expected_hex):
                    raise ValueError("SHA-256 checksum mismatch — download aborted for safety!")

                def _on_extract(done: int, total_files: int) -> None:
                    with lock:
                        state["stage"] = "extracting"
                        frac = (done / total_files) if total_files else 1.0
                        state["progress_pct"] = min(98, 78 + int(frac * 20))
                        state["last_message"] = f"Extracting Oira Live BEAM OS ({done} / {total_files} files)..."

                with lock:
                    state["stage"] = "extracting"
                    state["progress_pct"] = 78
                    state["last_message"] = "Extracting Oira Live BEAM OS into /home/pollen/oira-beam..."

                safe_extract_tarball(tar_file, stage_dir, on_progress=_on_extract)
                if not oira_bin_path(stage_dir).is_file():
                    raise ValueError("Archive does not contain a valid Oira BEAM release binary")

                # Atomic swap into install_dir without touching any stock Pollen directories
                install_dir.parent.mkdir(parents=True, exist_ok=True)
                backup_dir = install_dir.with_name(install_dir.name + ".prev")
                if backup_dir.exists():
                    shutil.rmtree(backup_dir)
                if install_dir.exists():
                    install_dir.rename(backup_dir)
                shutil.move(str(stage_dir), str(install_dir))
                if backup_dir.exists():
                    shutil.rmtree(backup_dir)

            with lock:
                state["installing"] = False
                state["stage"] = "ready"
                state["progress_pct"] = 100
                state["verified_sha256"] = expected_hex
                state["last_message"] = f"Installed & SHA-256 verified Oira Live {req_version}. Click Launch!"
                state["last_error"] = None

            return {
                "ok": True,
                "installed": True,
                "version": req_version,
                "sha256": expected_hex,
                "install_dir": str(install_dir),
            }
        except Exception as exc:
            with lock:
                state["installing"] = False
                state["stage"] = "error"
                state["last_error"] = str(exc)
                state["last_message"] = f"Install failed: {exc}"
            raise

    @app.post("/api/install")
    def install_oira(req: InstallRequest | None = None) -> JSONResponse:
        with lock:
            if state["installing"]:
                raise HTTPException(status_code=409, detail="Installation already in progress")
            state["installing"] = True
            state["stage"] = "downloading"
            state["progress_pct"] = 1
            state["download_mb"] = 0
            state["download_total_mb"] = 0
            state["last_error"] = None
            state["last_message"] = "Starting Oira Live BEAM OS download..."

        req_version = (req.version if req and req.version else version).strip()
        base = (req.release_base_url if req and req.release_base_url else release_base_url).rstrip("/")
        if not base.startswith(("https://", "http://127.0.0.1", "http://localhost")):
            with lock:
                state["installing"] = False
                state["stage"] = "error"
                state["last_error"] = "release_base_url must use https://"
            raise HTTPException(status_code=400, detail="release_base_url must use https://")

        if req and req.background:
            def _bg_worker() -> None:
                try:
                    _run_install(req_version, base)
                except Exception:
                    pass

            threading.Thread(target=_bg_worker, daemon=True).start()
            return JSONResponse(
                {"ok": True, "started": True, "installing": True, "version": req_version},
                status_code=202,
            )

        try:
            return JSONResponse(_run_install(req_version, base))
        except Exception as exc:
            raise HTTPException(status_code=422, detail=str(exc)) from exc

    @app.post("/api/switch-to-oira")
    def switch_to_oira(req: SwitchRequest) -> JSONResponse:
        if not req.confirm:
            raise HTTPException(status_code=400, detail="Explicit confirmation (confirm=true) required")

        if not oira_bin_path(install_dir).is_file():
            raise HTTPException(status_code=409, detail="Oira BEAM OS is not installed yet")

        ensure_first_boot_env(env_file=env_file, cert_dir=cert_dir, memory_dir=memory_dir)
        http_port = read_env_http_port(env_file=env_file)
        raw_token, hash_file = prepare_bootstrap_access(memory_dir=memory_dir)

        cmd = build_handoff_command(
            install_dir=install_dir,
            env_file=env_file,
            memory_dir=memory_dir,
            bootstrap_hash_file=hash_file,
            edition="showcase",
        )
        result = run_cmd(cmd)
        if result.returncode != 0:
            err = (result.stderr or result.stdout or f"exit {result.returncode}").strip()
            raise HTTPException(status_code=500, detail=f"Handoff failed: {err}")

        with lock:
            state["last_message"] = f"Handing off cleanly to Oira Live BEAM OS on port {http_port}..."

        return JSONResponse(
            {
                "ok": True,
                "handoff_scheduled": True,
                "oira_port": http_port,
                "edition": "showcase",
                "studio_path": "/showcase",
                "launch_path": f"/access/link/{raw_token}?return_to=/showcase",
            }
        )

    return app


class OiraLauncher(ReachyMiniApp):
    """Pollen Robotics standard `ReachyMiniApp` wrapper for Oira Live BEAM OS."""

    custom_app_url: str | None = "http://0.0.0.0:8042/"
    # Keep default (None) so Reachy Mini Wireless does NOT call `/api/media/release`,
    # which would stop Pollen's central_signaling_relay and make the robot appear
    # offline in the Reachy Mini mobile app while the launcher is open.
    request_media_backend: str | None = None

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, **kwargs)
        self.settings_app = create_app(app=self.settings_app)

    def run(self, reachy_mini: ReachyMini, stop_event: threading.Event) -> None:
        # Passive launcher: never moves motors or switches OS until user clicks in the UI.
        while not stop_event.is_set():
            stop_event.wait(0.5)


# Backward-compatible alias
OiraLauncherApp = OiraLauncher


if __name__ == "__main__":
    import signal

    launcher = OiraLauncher()

    def _handle_signal(_signum: int, _frame: Any) -> None:
        launcher.stop()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    try:
        launcher.wrapped_run()
    except KeyboardInterrupt:
        launcher.stop()
