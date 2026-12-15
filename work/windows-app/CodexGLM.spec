import struct
import sys
import _ctypes
import _tkinter
from pathlib import Path
from PyInstaller.utils.hooks import collect_data_files


if sys.platform != "win32" or struct.calcsize("P") != 8:
    raise RuntimeError("Build on Windows with 64-bit Python 3.11, 3.12, or 3.13.")
if not ((3, 11) <= sys.version_info[:2] < (3, 14)):
    raise RuntimeError("Use Python 3.11, 3.12, or 3.13 x64 for this build.")

root = Path(SPECPATH)
python_root = Path(sys.base_prefix)
dll_dir = python_root / "DLLs"
codex_package = root / "vendor" / "codex-runtime" / "package" / "vendor" / "x86_64-pc-windows-msvc"
server = codex_package / "bin" / "codex.exe"
code_mode_host = codex_package / "bin" / "codex-code-mode-host.exe"
command_runner = codex_package / "codex-resources" / "codex-command-runner.exe"
sandbox_setup = codex_package / "codex-resources" / "codex-windows-sandbox-setup.exe"
ripgrep = codex_package / "codex-path" / "rg.exe"
package_manifest = codex_package / "codex-package.json"

# Python.org keeps runtime DLLs in DLLs or the install root. Conda-compatible
# distributions may keep libffi and the VC runtime in Library/bin instead.
runtime_dirs = list(dict.fromkeys([
    dll_dir,
    python_root,
    python_root / "Library" / "bin",
    Path(_ctypes.__file__).resolve().parent,
    Path(_tkinter.__file__).resolve().parent,
]))
runtime_files = [Path(_ctypes.__file__).resolve(), Path(_tkinter.__file__).resolve()]
for runtime_dir in runtime_dirs:
    if not runtime_dir.is_dir():
        continue
    # Windows Python distributions place dependent DLLs differently. Collect
    # every runtime DLL from these narrow runtime directories so dependencies
    # of _ctypes, _tkinter, OpenSSL, and Python itself remain together.
    runtime_files += sorted(runtime_dir.glob("*.dll"))
unique_runtime_files = {}
for path in runtime_files:
    if path.is_file():
        unique_runtime_files.setdefault(path.name.casefold(), path)
runtime_files = list(unique_runtime_files.values())
required = [server, code_mode_host, command_runner, sandbox_setup, ripgrep, package_manifest, Path(_ctypes.__file__).resolve(), Path(_tkinter.__file__).resolve()]
for path in required:
    if not path.is_file():
        raise RuntimeError(f"Missing build dependency: {path}")

tkdnd_data = collect_data_files("tkinterdnd2")
app_manifest = r'''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security>
      <requestedPrivileges>
        <requestedExecutionLevel level="asInvoker" uiAccess="false" />
      </requestedPrivileges>
    </security>
  </trustInfo>
</assembly>'''

analysis = Analysis(
    [str(root / "windows_launcher.py")],
    pathex=[str(root)],
    binaries=[
        (str(server), "bin"),
        (str(code_mode_host), "bin"),
        (str(command_runner), "codex-resources"),
        (str(sandbox_setup), "codex-resources"),
        (str(ripgrep), "codex-path"),
        *[(str(path), ".") for path in runtime_files],
    ],
    datas=[(str(root / "conversation-background.jpg"), "."), (str(package_manifest), "."), *tkdnd_data],
    hiddenimports=["_ctypes", "ctypes.wintypes", "_tkinter", "_ssl", "_hashlib", "PIL.ImageGrab", "PIL.ImageTk", "tkinterdnd2"],
    hookspath=[],
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
)
archive = PYZ(analysis.pure)
executable = EXE(
    archive,
    analysis.scripts,
    [],
    exclude_binaries=True,
    name="筑手",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=False,
    manifest=app_manifest,
)
bundle = COLLECT(
    executable,
    analysis.binaries,
    analysis.datas,
    strip=False,
    upx=False,
    name="筑手",
)
