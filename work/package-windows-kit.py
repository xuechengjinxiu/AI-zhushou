"""Create a reviewed source build kit; never include local settings or sessions."""

import ast
import hashlib
import json
from pathlib import Path
import zipfile


ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "work" / "windows-app"
OUTPUT = ROOT / "outputs"
RUNTIME_NAME = "openai-codex-0.154.0-win32-x64.tgz"
FILES = (
    "codex_glm_windows.py", "windows_launcher.py", "ui_checks.py",
    "conversation-background.jpg", "CodexGLM.spec", "build-windows.ps1", "build-windows.cmd",
    "README-Windows.md", "README-UI开发.md", "README-USER.txt", "LICENSE-CODEX.txt", ".gitignore",
    "tests/test_packaging.py", "tests/test_processing_time.py",
    "tests/test_questions.py", "tests/test_ui.py",
    "tests/test_history_lifecycle.py", "tests/test_images.py",
)


def main():
    tree = ast.parse((SOURCE / "codex_glm_windows.py").read_text(encoding="utf-8"))
    release = {}
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id in {"APP_VERSION", "APP_BUILD"}:
                    release[target.id] = ast.literal_eval(node.value)
    version, build = release["APP_VERSION"], release["APP_BUILD"]
    payload = {f"work/windows-app/{name}": (SOURCE / name).read_bytes() for name in FILES}
    workflow = ".github/workflows/build-windows.yml"
    payload[workflow] = (ROOT / workflow).read_bytes()
    payload["build-windows.cmd"] = (
        '@echo off\r\ncd /d "%~dp0"\r\ncall "%~dp0work\\windows-app\\build-windows.cmd"\r\n'
    ).encode("ascii")
    payload["开始打包.txt"] = f"""筑手 Windows v{version} · build{build} 一键构建包

这是源码构建包，里面还没有可直接运行的 Windows EXE。
包内包含 Windows 客户端源码、构建脚本和完整测试；Windows EXE 验证需要在 Windows 完成。
二次开发先看 work\\windows-app\\README-UI开发.md。

在一台 Windows 10/11 x64 电脑上：
1. 安装 Python.org 的 Python 3.11、3.12 或 3.13（64 位，保留 Tcl/Tk）。
2. 完整解压本包，然后双击根目录 build-windows.cmd。
3. 包内已经附带固定版本的官方 Windows Codex 运行组件并校验 SHA-256，
   不再从 GitHub 下载。脚本仍会从 Python 包源安装 PyInstaller、Pillow 和 tkinterdnd2，然后打包并启动 EXE 自检。
4. 成功后，将以下运行包发给同事：
   work\\windows-app\\outputs\\Zhushou-Windows-x64-v{version}-build{build}.zip
   同事完整解压，双击 筑手.exe；无需另外安装 Python 或 Codex CLI。
5. 每人首次启动填写自己的 API 站点和 Key。

也可使用 GitHub Actions：将 .github 和 work 两个目录按原结构提交到自己的仓库，
在 Actions 页面运行 Build Zhushou for Windows，下载成功构建的 artifact。

改动说明：work\\windows-app\\README-Windows.md
同事使用说明：work\\windows-app\\README-USER.txt
包内清单和校验值：manifest.json
""".encode("utf-8-sig")
    runtime_source = SOURCE / "vendor" / RUNTIME_NAME
    runtime_archive_name = f"work/windows-app/vendor/{RUNTIME_NAME}"
    runtime_hash = hashlib.sha256(runtime_source.read_bytes()).hexdigest()
    payload["manifest.json"] = json.dumps({
        "artifact_type": "source-build-kit",
        "version": version, "build": build,
        "target": "Windows 10/11 x64",
        "validation": {"source_tests": "included in tests/", "windows_exe_self_test": "pending Windows build"},
        "files": {**{name: hashlib.sha256(data).hexdigest() for name, data in sorted(payload.items())},
                  runtime_archive_name: runtime_hash},
    }, ensure_ascii=False, indent=2).encode("utf-8")
    OUTPUT.mkdir(exist_ok=True)
    archive = OUTPUT / f"筑手-Windows-一键构建包-v{version}-build{build}.zip"
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for name, data in sorted(payload.items()):
            bundle.writestr(name, data)
        bundle.write(runtime_source, runtime_archive_name, compress_type=zipfile.ZIP_STORED)
    with zipfile.ZipFile(archive) as bundle:
        assert bundle.testzip() is None
        assert set(bundle.namelist()) == set(payload) | {runtime_archive_name}
        for name, data in payload.items():
            assert bundle.read(name) == data
        assert hashlib.sha256(bundle.read(runtime_archive_name)).hexdigest() == runtime_hash
    checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
    archive.with_suffix(".zip.sha256").write_text(f"{checksum}  {archive.name}\n", encoding="utf-8")
    (OUTPUT / "Zhushou-Windows-build-kit.zip").write_bytes(archive.read_bytes())
    print(archive)
    print(f"{len(payload) + 1} files; SHA256 {checksum}")


if __name__ == "__main__":
    main()
