# Desktop Agent · 筑手

面向建筑设计和日常项目工作的本地桌面 Agent。仓库包含 macOS 原生客户端、Windows 桌面客户端，以及早期 Python 桌面 / 网页原型。两端当前版本为 **v0.6.0 · build56**，默认开发分支为 `main`。build56 修复了连续提问时的回复流程，顶部「待回答」可跳到下一张问题卡。

正式客户端通过内置 Codex App Server 与兼容 Responses API 的模型服务通信，可以读取附件、修改项目文件、运行本机工具、生成图片，并展示任务状态与执行记录。模型服务地址和 API Key 由每位使用者首次启动时自行配置。

## 功能

- 项目文件夹与通用会话、历史任务恢复和删除。
- 流式回复、可折叠思考摘要、可展开的命令与输出记录。
- 图片、音频、文件和文件夹附件，图片预览与剪贴板粘贴。
- 任务停止、调整方向、待处理消息队列，以及最多 3 个并行运行任务。
- 任务中途提问：支持 1–3 个问题、选项或自由输入，回答后继续执行；可跳过，停止任务会关闭待答问题。macOS / Windows 均支持。
- 可切换模型和推理强度；默认模型为 `glm-5.3-flash`。
- 默认按需确认，也可由使用者切换到完全访问模式。

模型选项还包括 `gpt-5.6-sol`、`gpt-6-astra` 和 `gpt-6.1-sol`，实际可用性取决于配置的 API 服务。CAD、3D 建模等任务需要电脑已安装对应软件或解析工具。

## 目录

| 路径 | 内容 |
| --- | --- |
| `work/app-src/` | macOS Swift / AppKit 客户端、应用信息、图标生成和构建脚本 |
| `work/app-src/tests/` | macOS 连接、附件、消息队列与界面回归测试，以及引擎诊断脚本 |
| `work/windows-app/` | Windows Python / Tk 客户端、PyInstaller 配置和一键构建工具 |
| `work/windows-app/tests/` | Windows 源码、打包和界面回归测试 |
| `work/package-windows-kit.py` | 生成带运行时归档与校验清单的 Windows 源码构建包 |
| `outputs/codex-glm-mvp/` | 早期 Python 桌面 / 网页原型，使用 Chat Completions API |
| `.github/workflows/build-windows.yml` | 可在 GitHub 镜像仓库运行的 Windows 构建流程 |
| `work/CODEX-BINARY-SOURCE.txt` | macOS 引擎版本、来源和 SHA-256 |
| `work/LICENSE-CODEX` | Codex 组件的 Apache-2.0 许可证 |

Git 管理源码、文档、测试和构建配置。运行时二进制、安装包、构建输出、下载工具链、本机 API 配置和会话数据库均被 `.gitignore` 排除。早期原型虽然位于 `outputs/`，其源码仍纳入版本管理。

## 获取源码

```bash
git clone http://139.9.181.38:8848/xuechengjinxiu/desktop-agent.git
cd desktop-agent
```

## 构建 macOS 客户端

环境：Apple Silicon Mac、macOS 14 或更新版本、Xcode Command Line Tools（`swiftc`、`sips`、`iconutil`、`codesign`、`hdiutil`）。可使用 `xcode-select --install` 安装命令行开发工具。

先准备与本项目兼容的两个 ARM64 引擎可执行文件，放在：

```text
work/codex-server/codex-app-server
work/codex-server/codex-code-mode-host
```

当前版本使用 `codex-cli 0.154.0-alpha.6.2`，文件来源与预期校验值见 [CODEX-BINARY-SOURCE.txt](work/CODEX-BINARY-SOURCE.txt)。这两个文件不在 Git 中，也不会由 macOS 构建脚本自动下载；可以从维护者提供的对应运行组件或现有同版本应用的 `Contents/Resources/` 中复制。下面把 `RUNTIME_SOURCE` 替换为实际资源目录：

```bash
RUNTIME_SOURCE="/absolute/path/to/Contents/Resources"
mkdir -p work/codex-server
install -m 755 "$RUNTIME_SOURCE/codex-app-server" work/codex-server/codex-app-server
install -m 755 "$RUNTIME_SOURCE/codex-code-mode-host" work/codex-server/codex-code-mode-host
shasum -a 256 work/codex-server/codex-app-server work/codex-server/codex-code-mode-host
```

确认 SHA-256 与来源文件一致后，在仓库根目录执行：

```bash
zsh work/app-src/build.sh
```

脚本默认构建本机架构。加上 `MAC_ARCH=x86_64` 可构建 Intel 版，加上 `MAC_ARCH=arm64` 可构建 Apple Silicon 版。带版本和架构的 DMG 写入 `outputs/`。脚本采用本地 ad-hoc 签名；公开分发需另外配置 Developer ID 签名与 Apple 公证。

## 构建 Windows 客户端

环境：Windows 10/11 x64、Python 3.11–3.13 x64（保留 Tcl/Tk）、PowerShell，以及首次构建所需的网络访问。

在 PowerShell 中执行：

```powershell
cd work\windows-app
.\build-windows.ps1
```

也可以双击 `work/windows-app/build-windows.cmd`。脚本创建独立构建环境、安装 PyInstaller / Pillow / tkinterdnd2，并下载固定版本 `0.154.0` 的 Codex Windows 运行组件。下载归档来自 npm 镜像，必须通过脚本中固定的 SHA-256 校验；本机已有归档时可以复用。

构建流程运行回归测试，并在临时目录真实启动打包后的 EXE 完成离线自检，全部成功后生成：

```text
work/windows-app/dist/筑手/筑手.exe
work/windows-app/outputs/Zhushou-Windows-x64.zip
work/windows-app/outputs/Zhushou-Windows-x64-v0.6.0-build56.zip
work/windows-app/outputs/Zhushou-Windows-x64-v0.6.0-build56.zip.sha256
```

使用者无需安装 Python 或 Codex CLI。分发时提供完整 ZIP，保留 EXE 旁的 `_internal` 文件夹。详细说明见 [README-Windows.md](work/windows-app/README-Windows.md) 和 [README-USER.txt](work/windows-app/README-USER.txt)。

需要提供自带运行时归档的源码构建包时，先准备 `work/windows-app/vendor/openai-codex-0.154.0-win32-x64.tgz`（Windows 构建脚本首次下载后会保留该文件），再在仓库根目录执行 `python3 work/package-windows-kit.py`。

## 首次使用与本机数据

1. 启动应用，填写 API 服务根地址和个人 API Key。服务需支持 `/v1/responses`；图片生成使用 `/v1/images/generations`。
2. 选择项目文件夹，或直接开始通用任务。
3. 输入任务、添加附件并选择模型。Enter 发送，Shift + Enter 换行。
4. 运行中可停止、补充要求并调整方向，或把消息加入待处理队列。

API Key 和历史会话保存在本机：macOS 使用 `~/Library/Application Support/CodexGLM/`，API 设置文件权限为 `0600`；Windows 使用 `%APPDATA%\CodexGLM\`，API Key 使用 Windows DPAPI 保护。不要把这些目录提交到仓库。生成的图片保存到工作区 `.codex-glm/generated-images/`。

两端配置的上下文窗口为 128000，自动压缩阈值为 112000。模型流空闲超时为 180 秒；客户端连续 5 分钟无进展会恢复连接，工具执行期间暂停该检测。

## 验证

macOS 连接和界面回归测试不需要真实 API Key，在仓库根目录执行：

```bash
mkdir -p work/build
swiftc -D CONNECTION_TESTS -target arm64-apple-macosx14.0 \
  -framework AppKit -framework PDFKit \
  work/app-src/main.swift work/app-src/tests/ConnectionTests.swift \
  -o work/build/connection-tests
work/build/connection-tests
```

Windows 在具备 Tk 桌面环境和 Pillow 的 Python 中执行：

```powershell
cd work\windows-app
python -m unittest discover -s tests -v
```

尚未下载运行时归档的纯源码检出会跳过本地归档校验测试；构建脚本仍会强制校验下载归档。Windows EXE 的运行验证须在 Windows 完成，macOS 上的源码 / Tk 测试不能替代它。

`work/app-src/tests/probe_engine_questions.py` 使用本地模拟 Responses API 验证原生提问、自定义提问和历史恢复后的答案回传，不读取个人 API 设置或使用真实 Key。运行：`python3 work/app-src/tests/probe_engine_questions.py`。现有运行时已支持提问，无需为本功能升级；新任务提供 `ask_user` 工具，旧历史会话可使用已启用的原生 `request_user_input`。

`work/app-src/tests/probe_engine_retry.py` 使用本地模拟接口测试引擎重试，不需要真实 Key。`probe_history_compaction.js` 是人工诊断工具，会读取当前本机配置并向模型服务发送请求，可能产生费用，不属于默认回归测试。

## 早期 Python 原型

`outputs/codex-glm-mvp/` 保留独立桌面入口 `desktop_app.py` 和网页入口 `app.py`，供参考与调试。它使用 Chat Completions API 和较简单的工具权限模型，与正式客户端不同。启动方法见其 [README](outputs/codex-glm-mvp/README.md)。

## 持续集成与第三方组件

现有 `.github/workflows/build-windows.yml` 仅在 GitHub Actions 生效；仓库尚未提供 `.gitlab-ci.yml`，当前使用上述本机构建命令。

Codex App Server 与 Code Mode Host 来自 [openai/codex](https://github.com/openai/codex)，其 Apache-2.0 许可证保留在仓库和分发包中。客户端项目自身未另行指定开源许可证。
