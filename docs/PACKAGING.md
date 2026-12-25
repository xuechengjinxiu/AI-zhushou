# 筑手打包与发布手册

修改完成后，从仓库根目录按下表选择构建入口。默认交付目标为 macOS Apple Silicon（arm64）和 Windows x64。仅在用户明确要求时构建 Intel Mac（x86_64）、Ubuntu 或其他目标。打包和安装是两件事：构建包可以在开发机生成，安装验证需要相应的运行环境。

| 目标 | 构建机 | 构建命令 | 带版本的交付产物 |
| --- | --- | --- | --- |
| macOS 14+，Apple Silicon | macOS + Xcode 命令行工具 | `MAC_ARCH=arm64 zsh work/app-src/build.sh` | `outputs/筑手-macOS-arm64-v<VERSION>-build<BUILD>.dmg` |
| macOS 14+，Intel | 同上，可用 Apple Silicon 交叉构建 | `MAC_ARCH=x86_64 zsh work/app-src/build.sh` | `outputs/筑手-macOS-x86_64-v<VERSION>-build<BUILD>.dmg` |
| Windows 10/11 x64 | Windows x64 或 GitHub Actions Windows runner | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\work\windows-app\build-windows.ps1` | `work/windows-app/outputs/Zhushou-Windows-x64-v<VERSION>-build<BUILD>.zip` |
| Ubuntu 22.04 / 24.04 桌面 x64 | 有 Python 3.10+ 的 Mac、Windows 或 Linux；安装测试在 Ubuntu | `python3 work/linux-app/package.py`（Windows 可用 `py -3`） | `outputs/Zhushou-Ubuntu-x64-v<VERSION>-build<BUILD>.zip` |

## 每次发布的顺序

1. 核对要打进去的修改。macOS 源码在 `work/app-src/main.swift`；Windows 和 Ubuntu 共用 `work/windows-app/codex_glm_windows.py`。一端修了界面问题，先确认另一端有没有相同实现。
2. 交付新版本时更新 macOS [Info.plist](../work/app-src/Info.plist) 的 `CFBundleShortVersionString` / `CFBundleVersion`，以及共享客户端的 `APP_VERSION` / `APP_BUILD`。同一批次的包用同一版本号，已交付的 build 不覆盖；记下源码提交和未提交改动（如有）。同步更新面向用户的版本说明。
3. 跑受影响平台的测试，再打包。对产物核对版本、架构和 SHA-256；从打包后的文件安装或启动一次。旧包可能已移走，`outputs/` 为空不代表构建入口丢失。
4. 交付时记录「版本、架构、包路径、SHA-256、测试环境及结果」。压缩包仅包含程序和规定的运行时，别复制工作目录、API Key 或个人会话。

## macOS：按目标架构测试并构建 DMG

安装命令行工具：`xcode-select --install`。脚本先检查 `work/codex-server/` 的两个引擎是否匹配所选架构；不匹配时会从 `work/build/` 的架构专用缓存取固定 npm 归档，缺失时用 `npm pack` 下载。因此首次构建缺少本地运行时的架构需要 Node.js/npm 和网络。手工放入的引擎应来自官方，按 [运行时来源清单](../work/CODEX-BINARY-SOURCE.txt) 校验。已有 ARM64 本地引擎使用 `0.154.0-alpha.6.2`；如果走 npm 回退路径，用的是 `0.154.0`，发布记录注明实际版本。

```bash
mkdir -p work/build
ARCH="$(uname -m)"
swiftc -D CONNECTION_TESTS -target "${ARCH}-apple-macosx14.0" \
  -framework AppKit -framework PDFKit \
  work/app-src/main.swift work/app-src/tests/ConnectionTests.swift \
  -o "work/build/connection-tests-${ARCH}"
"work/build/connection-tests-${ARCH}"

MAC_ARCH=arm64 zsh work/app-src/build.sh
```

用户明确要求 Intel Mac 包时，运行 `MAC_ARCH=x86_64 zsh work/app-src/build.sh`。

在 Apple Silicon 上测试 Intel 代码时，把上段的 `ARCH` 改成 `x86_64`，用 `arch -x86_64 work/build/connection-tests-x86_64` 运行（需 Rosetta）。只有在真实 Intel Mac 安装启动，才算原生 Intel 验证。

验证每个 DMG 时，将 `DMG` 改成本次实际文件、`ARCH` 改成产物架构。下面检查 DMG 本身、其中的应用及三个可执行文件，并生成同目录的校验文件：

```bash
(
  set -eu
  ARCH=x86_64
  DMG="$PWD/outputs/筑手-macOS-x86_64-v0.6.0-build58.dmg"   # 示例
  hdiutil verify "$DMG"
  MOUNT="$(mktemp -d)"
  trap 'hdiutil detach "$MOUNT" >/dev/null 2>&1; rmdir "$MOUNT"' EXIT
  hdiutil attach -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
  APP="$MOUNT/筑手.app"
  codesign --verify --deep --strict "$APP"
  for BIN in Contents/MacOS/CodexGLM Contents/Resources/codex-app-server Contents/Resources/codex-code-mode-host; do
    lipo "$APP/$BIN" -verify_arch "$ARCH"
  done
  /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist"
  cd "$(dirname "$DMG")"
  NAME="$(basename "$DMG")"
  LC_ALL=C shasum -a 256 "$NAME" > "$NAME.sha256"
)
```

默认是 **ad-hoc 签名**。签名完整性通过不等于 Apple 公证；浏览器下载后，Gatekeeper 可能提示无法验证开发者。自用时，核对来源和校验值后，可在目标 Mac 的「系统设置 → 隐私与安全性」里为该应用选择「仍要打开」（选项出现时）。对外发布应走 Developer ID 签名和 Apple 公证；不要为了安装关闭整台机器的 Gatekeeper。

在经授权的自有 Mac 上远程更新时，先确认目标架构、系统版本及没有进行中的任务。上传 DMG 后在远端比对 SHA-256、检查签名与版本；退出旧版，先备份旧 `.app` 再替换，最后确认 GUI 与内置 App Server 都启动。遇到新包启动失败，恢复旧应用。配置和历史在 `~/Library/Application Support/CodexGLM/`，替换应用时无需移动它。

## Windows：EXE 便携运行包

使用 Windows 10/11 x64、Python.org 的 Python 3.11–3.13 x64（保留 Tcl/Tk）和 PowerShell。也可直接双击 [build-windows.cmd](../work/windows-app/build-windows.cmd)。只有 Mac 开发机时，优先用 [GitHub Actions Windows 工作流](../.github/workflows/build-windows.yml) 的 `workflow_dispatch`；也可把源码交给 Windows 构建机。过去用过 Wine 验证，但它不是默认发布流程，也不能代替原生 Windows 验收。

脚本会复用 `.venv-build/` 和 `vendor/`，安装 PyInstaller、Pillow、tkinterdnd2；下载固定 `0.154.0` 的 Windows 运行时归档时会校验 SHA-256。改过 Python 版本或 venv 已失效时，重新创建构建用 venv；运行时校验失败时换回正确的固定归档，别跳过校验。

脚本先跑 `unittest`，再将生成的 EXE 复制到临时目录，在没有外部 Python 路径的环境里启动自检。检查 `work/windows-app/outputs/runtime-self-test-*.json` 的 `ok: true`、`frozen: true` 和版本号。分发带版本的 ZIP 和旁边的 `.sha256`；解压后必须保留 `筑手.exe` 旁的 `_internal`。

如果只给同事发 **源码构建包**，先准备 Windows 的固定运行时归档 `work/windows-app/vendor/openai-codex-0.154.0-win32-x64.tgz`，再执行 `python3 work/package-windows-kit.py`。该 ZIP 还没有可直接启动的 EXE，不应当作正式运行包交付。

## Ubuntu：安装 ZIP，可选自带 Codex 运行时

默认打包命令不联网，只收录安装器、共享客户端、图标、许可、使用说明与离线测试。打包成功后，把 ZIP 和 `.sha256` 一起交付。想省掉目标机器下载 Codex 引擎的步骤时，在打包命令追加：

```bash
python3 work/linux-app/package.py \
  --runtime-archive /path/to/codex-0.154.0-linux-x64.tgz
```

归档可来自已安装 Ubuntu 的 `~/.cache/zhushou/`，或安装脚本里的固定 npm 来源。打包与安装都会校验固定 SHA-512。便于区分，附带运行时的文件名以 `-with-runtime.zip` 结尾。两种包都仍需要 Ubuntu 系统依赖和 Python 包源。

在 Ubuntu x86_64 上解压后，从解压出来的目录执行。正常安装不要用 `sudo` 运行 Python 安装器：

```bash
sudo apt-get update
sudo apt-get install -y python3-tk python3-venv fonts-noto-cjk xclip xdg-user-dirs libglib2.0-bin
python3 install.py
```

升级前退出筑手，再用新版安装器。启动入口是 `~/.local/bin/zhushou` 或应用菜单里的「筑手」。程序装在 `~/.local/opt/zhushou/`，配置和历史在 `${XDG_DATA_HOME:-~/.local/share}/zhushou/`。目前交付的是安装 ZIP；没有 `.deb` 或 AppImage。

验收时可以先在 ZIP 所在目录运行 `sha256sum -c <文件名>.zip.sha256`。安装后跑以下离线检查（系统需有 `xvfb`、`xauth`）。主自检会隔离用户数据，验证 Tk 界面、附件、API 配置窗口和内置 App Server 初始化；剪贴板回归独立跑：

```bash
sudo apt-get install -y xvfb xauth
APP_DIR="$HOME/.local/opt/zhushou"
xvfb-run -a "$APP_DIR/.venv/bin/python" "$APP_DIR/self_test.py"
(
  TEST_DATA="$(mktemp -d)"
  trap 'rmdir "$TEST_DATA/zhushou" "$TEST_DATA" 2>/dev/null || true' EXIT
  XDG_DATA_HOME="$TEST_DATA" xvfb-run -a "$APP_DIR/.venv/bin/python" "$APP_DIR/test_clipboard.py"
)
```

最终还应在实际桌面试一次文本/图片粘贴。在远程桌面环境中，剪贴板表现也取决于桥接程序。安装失败时先确认运行的是 x64 Ubuntu；缺 `tkinter`、`venv` 或 `xdg-user-dir` 时装齐前述依赖。固定运行时损坏时替换该归档；若为默认缓存，移走错误缓存后重装即可重新下载。


## 上传安装包供客户端更新

在团队文件共享页面上传构建后的原始安装包，点击「开始上传」并等待文件出现在列表。客户端读取同站点的 `/api/files`，按平台、架构和文件名挑选高于本机 build 的最大值。版本号和 build 必须与包内源码一致，同批次各平台共用版本与 build。

- macOS Apple Silicon 使用 `筑手-macOS-arm64-v0.8.4-build82.dmg`。
- Windows x64 使用 `Zhushou-Windows-x64-v0.8.4-build82.zip`。ZIP 包含 EXE 与运行时，由 Windows 打包步骤生成。
- 如需发布 Ubuntu，使用手册对应入口生成的 `Zhushou-Ubuntu-x64-v<VERSION>-build<BUILD>.zip`。

保留上述命名规则，下一次发布递增 build。共享页上的「一键构建包」供源码构建使用，客户端识别的是上述运行安装包。校验文件可一并上传留存。

客户端启动后后台检查一次，点击侧栏底部刷新图标可随时重查。检查成功且发现新版时显示下载图标，点击并确认后下载、替换与重启。macOS 先将应用放进可写的应用程序目录，并退出进行中的工作后更新。Windows 解压至可写目录使用。
