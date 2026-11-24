"""Install, inspect, or remove AI Daily's per-user macOS background jobs."""

import argparse
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = Path.home() / "Library" / "Application Support" / "AI-Daily"
AGENTS = Path.home() / "Library" / "LaunchAgents"
DOMAIN = f"gui/{os.getuid()}"
LABELS = ("com.ai-daily.server", "com.ai-daily.refresh")


def definitions():
    python = str(RUNTIME / ".venv" / "bin" / "python")
    logs = RUNTIME / "data"
    common = {"WorkingDirectory": str(RUNTIME), "ProcessType": "Background"}
    return {
        LABELS[0]: {
            **common, "Label": LABELS[0],
            "ProgramArguments": [python, "-m", "uvicorn", "server:app", "--host", "127.0.0.1", "--port", "8787"],
            "EnvironmentVariables": {"AI_DAILY_SCHEDULER": "0"},
            "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 10,
            "StandardOutPath": str(logs / "server.log"),
            "StandardErrorPath": str(logs / "server-error.log"),
        },
        LABELS[1]: {
            **common, "Label": LABELS[1],
            "ProgramArguments": [python, str(RUNTIME / "pipeline.py")],
            "RunAtLoad": True, "StartCalendarInterval": {"Hour": 6, "Minute": 30},
            "StandardOutPath": str(logs / "refresh.log"),
            "StandardErrorPath": str(logs / "refresh-error.log"),
        },
    }


def loaded(label):
    result = subprocess.run(["launchctl", "print", f"{DOMAIN}/{label}"], capture_output=True, text=True)
    return result.returncode == 0


def install():
    if not (ROOT / ".venv" / "bin" / "python").exists():
        raise SystemExit("Create ai-daily/.venv and install requirements first.")
    RUNTIME.mkdir(parents=True, exist_ok=True)
    if not (RUNTIME / ".venv" / "bin" / "python").exists():
        shutil.copytree(ROOT / ".venv", RUNTIME / ".venv", symlinks=True)
    subprocess.run([str(RUNTIME / ".venv" / "bin" / "python"), "-m", "pip", "install", "-r",
                    str(ROOT / "requirements.txt")], check=True)
    for label in LABELS:
        if loaded(label):
            subprocess.run(["launchctl", "bootout", f"{DOMAIN}/{label}"], check=True)
    AGENTS.mkdir(parents=True, exist_ok=True)
    (RUNTIME / "static").mkdir(exist_ok=True)
    for name in ("content.py", "minimax_video.py", "moderation.py", "pipeline.py", "server.py", "store.py"):
        shutil.copy2(ROOT / name, RUNTIME / name)
    for source in (ROOT / "static").iterdir():
        if source.is_file():
            shutil.copy2(source, RUNTIME / "static" / source.name)
    shutil.copytree(ROOT / "node_modules" / "lucide", RUNTIME / "node_modules" / "lucide", dirs_exist_ok=True)
    if not (RUNTIME / "data").exists() and (ROOT / "data").exists():
        shutil.copytree(ROOT / "data", RUNTIME / "data")
    else:
        (RUNTIME / "data").mkdir(exist_ok=True)
    for label, data in definitions().items():
        path = AGENTS / f"{label}.plist"
        if path.exists():
            with path.open("rb") as handle:
                old = plistlib.load(handle)
            if old.get("Label") != label or "ai-daily" not in " ".join(old.get("ProgramArguments", [])).lower():
                raise SystemExit(f"Refusing to replace unrelated job: {path}")
        with path.open("wb") as handle:
            plistlib.dump(data, handle)
        subprocess.run(["plutil", "-lint", str(path)], check=True, capture_output=True)
        subprocess.run(["launchctl", "bootstrap", DOMAIN, str(path)], check=True)
        print(f"Installed {label}: {path}")


def remove():
    for label in LABELS:
        path = AGENTS / f"{label}.plist"
        if loaded(label):
            subprocess.run(["launchctl", "bootout", f"{DOMAIN}/{label}"], check=True)
        if path.exists():
            path.unlink()
        print(f"Removed {label}")


def status():
    for label in LABELS:
        print(f"{label}: {'running/scheduled' if loaded(label) else 'not installed'}")


if __name__ == "__main__":
    if sys.platform != "darwin":
        raise SystemExit("This helper supports macOS only.")
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("install", "status", "remove"))
    action = parser.parse_args().action
    {"install": install, "status": status, "remove": remove}[action]()
