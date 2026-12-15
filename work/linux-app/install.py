#!/usr/bin/env python3
"""Install the shared Tk client and pinned Linux runtime for the current user."""
import base64
import hashlib
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path

VERSION = "0.154.0"
INTEGRITY = "a4FI3A8sGtwGrOqltrPbrS2hajrHQG591EwmRfiRoLMb10VxdBtUGW4gu6IJVYENiYGA7k3P4jlRHEoCZU/s9Q=="
ARCHIVE_NAME = f"codex-{VERSION}-linux-x64.tgz"


def verify_runtime(archive: Path) -> None:
    digest = hashlib.sha512()
    with archive.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    if base64.b64encode(digest.digest()).decode("ascii") != INTEGRITY:
        raise ValueError(f"Runtime integrity mismatch: {archive}")


def main():
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("This installer requires Linux x86_64.")
    import tkinter  # Fail before downloading when desktop dependencies are missing.
    source = Path(__file__).resolve().parent
    app = Path.home() / ".local/opt/zhushou"
    explicit = os.environ.get("ZHUSHOU_RUNTIME_ARCHIVE")
    bundled = source / ARCHIVE_NAME
    try:
        if explicit:
            archive = Path(explicit).expanduser()
        elif bundled.is_file():
            archive = bundled
        else:
            archive = Path.home() / ".cache/zhushou" / ARCHIVE_NAME
            if not archive.exists():
                archive.parent.mkdir(parents=True, exist_ok=True)
                url = f"https://registry.npmmirror.com/@openai/codex/-/{ARCHIVE_NAME}"
                print("Downloading Linux runtime…", flush=True)
                with tempfile.TemporaryDirectory(prefix="runtime-", dir=archive.parent) as temporary:
                    partial = Path(temporary) / ARCHIVE_NAME
                    urllib.request.urlretrieve(url, partial)
                    verify_runtime(partial)
                    partial.replace(archive)
        verify_runtime(archive)
    except (OSError, ValueError) as error:
        raise SystemExit(f"Cannot use Linux runtime: {error}") from error
    app.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="zhushou-runtime-") as temporary:
        with tarfile.open(archive) as package:
            root = Path(temporary).resolve()
            for member in package.getmembers():
                target = (root / member.name).resolve()
                if not target.is_relative_to(root) or member.issym() or member.islnk() or member.isdev():
                    raise RuntimeError(f"Unsafe archive entry: {member.name}")
            package.extractall(root)
        runtime = root / "package/vendor/x86_64-unknown-linux-musl"
        for item in runtime.iterdir():
            if item.is_dir():
                shutil.copytree(item, app / item.name, dirs_exist_ok=True)
            else:
                shutil.copy2(item, app / item.name)
    for name in ("codex", "codex-code-mode-host"):
        executable = app / "bin" / name
        executable.chmod(0o755)
        subprocess.run([str(executable), "--help"], check=True, stdout=subprocess.DEVNULL)
    shared = source / "codex_glm_windows.py"
    if not shared.exists():
        shared = source.parent / "windows-app/codex_glm_windows.py"
    shutil.copy2(shared, app / "codex_glm_windows.py")
    for name in ("icon.png", "README.md", "self_test.py", "test_clipboard.py"):
        if (source / name).exists():
            shutil.copy2(source / name, app / name)
    license_path = source / "LICENSE-CODEX.txt"
    if not license_path.exists():
        license_path = source.parent / "LICENSE-CODEX"
    shutil.copy2(license_path, app / "LICENSE-CODEX.txt")
    subprocess.run(["python3", "-m", "venv", str(app / ".venv")], check=True)
    python = app / ".venv/bin/python"
    subprocess.run([str(python), "-m", "pip", "install", "--index-url", "https://pypi.tuna.tsinghua.edu.cn/simple",
                    "Pillow==11.3.0", "tkinterdnd2==0.4.3"], check=True)
    launcher = Path.home() / ".local/bin/zhushou"
    launcher.parent.mkdir(parents=True, exist_ok=True)
    # Shell quoting keeps spaces and non-ASCII home paths intact.
    import shlex
    launcher.write_text("#!/bin/sh\numask 077\nexec " + shlex.quote(str(python)) + " "
                        + shlex.quote(str(app / "codex_glm_windows.py")) + ' "$@"\n')
    launcher.chmod(0o755)
    desktop = ("[Desktop Entry]\nType=Application\nName=筑手\nName[en]=Zhushou\n"
               "Comment=建筑设计与日常项目桌面 Agent\n"
               f'Exec="{launcher}"\nIcon={app / "icon.png"}\nTerminal=false\n'
               "Categories=Office;Development;\nStartupWMClass=Zhushou\n")
    applications = Path.home() / ".local/share/applications"
    applications.mkdir(parents=True, exist_ok=True)
    (applications / "zhushou.desktop").write_text(desktop)
    desktop_dir = subprocess.run(["xdg-user-dir", "DESKTOP"], capture_output=True, text=True, check=True).stdout.strip()
    if desktop_dir and Path(desktop_dir).is_dir():
        shortcut = Path(desktop_dir) / "zhushou.desktop"
        shortcut.write_text(desktop)
        shortcut.chmod(0o755)
        subprocess.run(["gio", "set", str(shortcut), "metadata::trusted", "true"], check=False)
    print(f"Installed Zhushou to {app}\nLaunch: {launcher}", flush=True)


if __name__ == "__main__":
    main()
