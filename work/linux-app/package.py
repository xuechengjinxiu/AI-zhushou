#!/usr/bin/env python3
"""Build the Ubuntu installer ZIP from an explicit list of project files."""
import argparse
import ast
import hashlib
from pathlib import Path
import tempfile
import zipfile

from install import ARCHIVE_NAME, verify_runtime


SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent.parent
CLIENT = ROOT / "work/windows-app/codex_glm_windows.py"


def release_version() -> tuple[str, int]:
    release = {}
    for node in ast.parse(CLIENT.read_text(encoding="utf-8")).body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id in ("APP_VERSION", "APP_BUILD"):
                    release[target.id] = ast.literal_eval(node.value)
    return release["APP_VERSION"], release["APP_BUILD"]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime-archive", type=Path, help="Bundle a verified Linux x64 Codex archive")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "outputs")
    args = parser.parse_args()

    version, build = release_version()
    stem = f"Zhushou-Ubuntu-x64-v{version}-build{build}"
    if args.runtime_archive is not None:
        try:
            verify_runtime(args.runtime_archive)
        except (OSError, ValueError) as error:
            parser.error(str(error))
        stem += "-with-runtime"

    sources = {name: SOURCE / name for name in ("install.py", "self_test.py", "test_clipboard.py", "README.md", "icon.png")}
    sources["codex_glm_windows.py"] = CLIENT
    sources["LICENSE-CODEX.txt"] = ROOT / "work/LICENSE-CODEX"
    args.output_dir.mkdir(parents=True, exist_ok=True)
    destination = args.output_dir / f"{stem}.zip"

    with tempfile.TemporaryDirectory(prefix=".zhushou-package-", dir=args.output_dir) as temporary:
        pending = Path(temporary) / destination.name
        with zipfile.ZipFile(pending, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
            for name, source in sources.items():
                bundle.write(source, f"{stem}/{name}")
            if args.runtime_archive is not None:
                bundle.write(args.runtime_archive, f"{stem}/{ARCHIVE_NAME}", compress_type=zipfile.ZIP_STORED)
        with zipfile.ZipFile(pending) as bundle:
            damaged = bundle.testzip()
            if damaged:
                raise OSError(f"ZIP integrity check failed: {damaged}")
        digest = hashlib.sha256()
        with pending.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        checksum = pending.with_suffix(".zip.sha256")
        checksum.write_text(f"{digest.hexdigest()}  {destination.name}\n", encoding="ascii")
        pending.replace(destination)
        checksum.replace(destination.with_suffix(".zip.sha256"))
    print(destination)
    print(destination.with_suffix(".zip.sha256"))


if __name__ == "__main__":
    main()
