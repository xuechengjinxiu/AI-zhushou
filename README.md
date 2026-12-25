# Desktop Agent · 筑手

面向建筑设计和日常项目工作的本地桌面 Agent。仓库包含 macOS 原生客户端、Windows 桌面客户端，以及早期 Python 桌面 / 网页原型。当前源码版本：macOS **v0.8.4 · build82**，Windows 与 Ubuntu 共享客户端 **v0.8.4 · build82**。默认开发分支为 `main`。

正式客户端通过内置 Codex App Server 与兼容 Responses API 的模型服务通信，可以读取附件、修改项目文件、运行本机工具、生成图片，并展示任务状态与执行记录。模型服务地址和 API Key 由每位使用者首次启动时自行配置。

构建与发布请查阅 [三平台打包与发布手册](docs/PACKAGING.md)。后续维护任务从 [AGENTS.md](AGENTS.md) 进入。

macOS 修复生图完成后，本地图片引用被重新送回模型上下文导致后续每轮请求失败的问题。Windows 与 Ubuntu 共用客户端同步使用纯文本工具结果，保持两端行为一致。

## 功能

- 项目文件夹与通用会话、历史任务恢复和删除。
- 流式回复、可折叠思考摘要、可展开的命令与输出记录。
- macOS 中，命令运行时会扫过一条高光，结束或暂停时停止；Agent 回复正文统一左对齐。
- 图片、音频、文件和文件夹附件，图片预览与剪贴板粘贴。
- 任务停止、调整方向、待处理消息队列，以及最多 3 个并行运行任务。
- 任务中途提问：支持 1–3 个问题、选项或自由输入，回答后继续执行；可跳过，停止任务会关闭待答问题。macOS / Windows 均支持。
- 输入框底部的同一个菜单可切换模型和推理强度。macOS 默认使用 `gpt-6.1-sol`，预设菜单只列 GPT；Windows 与 Ubuntu 默认使用 `glm-5.3-flash`。
- 默认按需确认，也可由使用者切换到完全访问模式。

模型选项还包括 `gpt-5.6-sol`、`gpt-6-astra` 和 `gpt-6.1-sol`，实际可用性取决于配置的 API 服务。CAD、3D 建模等任务需要电脑已安装对应软件或解析工具。

会话标题与「设置 API」按钮垂直居中对齐，头部隐藏模型名称。

同一会话中，相同图片、描述、标注和清晰度的修改在处理或排队时只提交一次。

macOS 和 Windows 界面采用贯穿历史栏、会话区和工作栏的深海军蓝背景，带靛蓝、青蓝光晕。

## v0.8.4 表格排版与图片右键修复

模型输出被 ``` 围栏包裹的 Markdown 表格时，两端自动去掉围栏线并把表格渲染为表格；普通代码块不受影响。macOS 表格列宽自动铺满气泡宽度、底色与斑马纹不再溢出色块宽度并补外边框；会话缩略图（消息气泡与活动行）右键真正弹出「复制图片」「另存为…」「查看图片」「在访达中显示」。Windows / Ubuntu 同步围栏剥离，图片加载失败的占位按钮也支持右键菜单。

## v0.8.3 Markdown 表格渲染与图片另存为

助手回复中的 Markdown 管道表格不再显示原始 `| --- |` 文本：macOS 用原生表格视图、Windows / Ubuntu 用带边框的网格控件渲染，含表头高亮与斑马纹。会话中的图片（原图与生成图）右键菜单新增「另存为…」，可直接把图片保存到任意位置；原有复制图片、查看与在文件管理器中显示保持不变。

## v0.8.2 侧栏底部与更新反馈

侧栏底部预留独立高度和上下留白，头像放入圆形底座，检查更新改为图标。手动检查显示最新版本、可用更新或请求失败的具体结果，发现新版后确认下载并安装重启。macOS 为现有 HTTP 更新域名添加网络访问配置。

## v0.8.1 生图后续会话修复

生图结果仍会保存在工作区并显示在会话中，但不再以 `file://` 图片内容回传给模型。这样模型可以在图片生成后继续分析、写代码和回答；旧会话若已写入本地图片引用，仍可能触发运行时限制，需要新开会话或回退受影响轮次。

## v0.8.0 侧栏头像与自动更新

侧栏底部新增随机个人头像（按安装生成、保持不变）和更新按钮。客户端启动后向团队共享服务器 `http://hs.wwszxc.tax:40115` 的 `/api/files` 查询与当前平台匹配的最新安装包（Windows `Zhushou-Windows-x64-*.zip`、Ubuntu `Zhushou-Ubuntu-x64-*.zip`、macOS `筑手-macOS-<架构>-*.dmg`），build 号高于本机时按钮变为下载图标。点击后确认，自动下载、替换并重启客户端：Windows 用独立 PowerShell 脚本在进程退出后 `robocopy /E` 覆盖并重启；Ubuntu 等待退出后重跑安装器；macOS 挂载 DMG 复制新 .app，由脚本替换后重新打开。服务器页面无需改动，发布新版本时把对应安装包上传到该页面即可。

## v0.7.0 图片生成与编辑

默认安装 `zhushou-image` skill，使用 Gemini Nano Banana 3 Official，支持文生图、最多14张参考图的图生图，以及 PNG 遮罩局部修改。直接在会话描述需求并添加原图即可。默认1K；图生图按方向校正后的第一张原图匹配最接近的接口比例。

点击原图或生成图，右侧工作记录切换为图片编辑区，提供「框选」「涂抹」「画笔」、撤销、清空、画笔颜色。框选/涂抹限定修改范围，画笔额外提供颜色或形状提示；填写修改描述并点「生成修改」。编辑固定为 1K，生成结果显示在会话中，可继续点击修改。未标注时修改整张图。「全屏查看」仍可查看大图。

生图服务独立使用 ToAPIs，客户端内置可用的生图 Key，无需在「设置 API」中额外配置；macOS 仍会优先读取 `~/Library/Application Support/CodexGLM/ImageAPI/api-settings.plist` 的 `apiKey` 覆盖内置值。原图和遮罩会上传到接口，局部编辑会一起缩放至接口允许的像素预算，确保尺寸和方向一致；输出从接口支持的比例中选择，可能与原图像素尺寸不同。

## 目录

| 路径 | 内容 |
| --- | --- |
| `work/app-src/` | macOS Swift / AppKit 客户端、应用信息、图标生成和构建脚本 |
| `work/app-src/tests/` | macOS 连接、附件、消息队列与界面回归测试，以及引擎诊断脚本 |
| `work/windows-app/` | Windows / Ubuntu 共用的 Python / Tk 客户端、Windows 构建工具 |
| `work/linux-app/` | Ubuntu 安装、打包和离线自检入口 |
| `work/windows-app/tests/` | Windows 源码、打包和界面回归测试 |
| `work/package-windows-kit.py` | 生成带运行时归档与校验清单的 Windows 源码构建包 |
| `outputs/codex-glm-mvp/` | 早期 Python 桌面 / 网页原型，使用 Chat Completions API |
| `.github/workflows/build-windows.yml` | 可在 GitHub 镜像仓库运行的 Windows 构建流程 |
| `work/CODEX-BINARY-SOURCE.txt` | macOS 引擎版本、来源和 SHA-256 |
| `work/LICENSE-CODEX` | Codex 组件的 Apache-2.0 许可证 |

Git 管理源码、文档、测试和构建配置。运行时二进制、安装包、构建输出、下载工具链、本机 API 配置和会话数据库均被 `.gitignore` 排除。早期原型虽然位于 `outputs/`，其源码仍纳入版本管理。

## 获取源码

```bash
git clone https://github.com/xuechengjinxiu/AI-zhushou.git
cd desktop-agent
```

## 快速打包

| 目标 | 从仓库根目录执行 |
| --- | --- |
| Mac · Apple Silicon | `MAC_ARCH=arm64 zsh work/app-src/build.sh` |
| Mac · Intel | `MAC_ARCH=x86_64 zsh work/app-src/build.sh` |
| Windows x64 | 在 Windows 双击 `work/windows-app/build-windows.cmd`，或运行 [Windows 构建工作流](.github/workflows/build-windows.yml) |
| Ubuntu x64 | `python3 work/linux-app/package.py` |

请按 [发布手册](docs/PACKAGING.md) 准备工具链、校验运行时和验收产物。另见 [Windows 使用说明](work/windows-app/README-USER.txt) 与 [Ubuntu 安装说明](work/linux-app/README.md)。

## 首次使用与本机数据

1. 启动应用，填写 API 服务根地址和个人 API Key。服务需支持 `/v1/responses`；图片生成使用 `/v1/images/generations`。
2. 选择项目文件夹，或直接开始通用任务。
3. 输入任务、添加附件并选择模型。Enter 发送，Shift + Enter 换行。
4. 运行中可停止、补充要求并调整方向，或把消息加入待处理队列。

API Key 和历史会话保存在本机：macOS 使用 `~/Library/Application Support/CodexGLM/`，API 设置文件权限为 `0600`；Windows 使用 `%APPDATA%\CodexGLM\`，API Key 使用 Windows DPAPI 保护；Ubuntu 使用 `${XDG_DATA_HOME:-~/.local/share}/zhushou/`，API Key 文件权限为 `0600`。不要把这些目录提交到仓库。生成的图片保存到工作区 `.codex-glm/generated-images/`。

上下文窗口默认是 128000，自动压缩阈值默认是 112000。两端都在每次启动 App Server 时读取独立配置文件；更改后重启会话生效。

- macOS：`~/Library/Application Support/CodexGLM/context-settings.json`
- Windows：`%APPDATA%\CodexGLM\context-settings.json`

示例：

```json
{
  "model_context_window": 128000,
  "model_auto_compact_token_limit": 112000,
  "model_context_limits": {
    "glm-5.3-flash": 128000
  }
}
```

`model_context_limits` 可选，用于声明某个模型服务实际提供的上下文上限；配置窗口或压缩阈值超过该模型上限时，客户端会停止启动并提示调整。无效 JSON、非整数值、超出 1024–2000000 的窗口，或不小于窗口的压缩阈值都会被拒绝。直接改 App Server 的 `config.toml` 不会改变此用户配置。

模型流空闲超时为 180 秒；客户端连续 5 分钟无进展会恢复连接，工具执行期间暂停该检测。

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

会话列表与滚动条之间增加留白。回复中的文件链接可单击定位，右键可选择浏览器或系统文件管理器。网页链接使用浏览器打开。
