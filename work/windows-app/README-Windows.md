当前发布：v0.8.0 · build78。内置生图skill、侧栏自动更新入口及右侧图片编辑功能的使用说明见 README-USER.txt；共享代码也用于Ubuntu。

# 筑手 Windows v0.6.0 · build61

build61 调整侧栏折叠按钮位置、工作区选择入口和助手显示名称，并移除 App Server 状态行。

build58 为长任务的事件处理加上时间预算，减少聊天和命令详情的重复绘制。聊天与执行记录只在视图位于底部时自动跟随新输出。

build56 修复连续提问时的回复流程。顶部「待回答」显示剩余卡片数量，点击会跳到下一张。

build57 支持从 `%APPDATA%\CodexGLM\context-settings.json` 动态读取上下文窗口与自动压缩阈值。每次启动 App Server 会重新读取；修改后重启会话生效。若在 `model_context_limits` 中为模型声明上下文上限，启动时也会校验配置值不超过该模型的上限。

build55 按项目文件夹汇总历史会话，可从组标题新建同文件夹会话或删除整组历史。推理程度新增「极高」。

build54 支持在最后一轮结束后，点击最后一条用户消息下方的「编辑并重发」。确认后会替换这轮对话并保留原附件；工作区文件的改动不会撤销。

build50 将应用更名为“筑手”，对话中的助手名称统一为“Agent”。
build51 将欢迎语更新为“和筑手一起完成任务”。

build47 修复单宿主窗口下并行会话切换的布局闪动，并保持运行中的会话始终出现在共享历史列表；侧栏只更新变化的行。
build45 修复暂停后点击开始只恢复连接的问题：点击 ▶ 后自动从原会话上下文续跑，不要求重新输入，也不新增用户提示词；连接恢复期间的开始操作会等待并且只续跑一次。
这是一个独立的 Windows 桌面客户端。它把官方 Codex App Server 一起打包，不要求同事另外安装 Codex CLI。客户端默认使用 `glm-5.3-flash`，也可以在输入框下方切换到其他已配置模型，通过 ToAPIs 兼容接口访问模型。左侧历史栏与右侧工作栏可以拖动调整宽度；整块思考摘要可点击展开或收起；命令记录可以点击查看完整命令及输出；运行中的历史任务显示旋转指示，切换会话后任务仍在后台执行。

build38 把多任务改为真正的单窗口结构：应用始终只有一个 Windows 主窗口，每个任务保留独立的 App Server 客户端、会话界面和运行状态；点击历史任务时只切换主窗口内部的会话视图，其他任务在后台继续执行。任务切换不再创建、关闭或隐藏额外的系统窗口。

本目录是源码和构建工具，不是已经生成的 EXE。需要先在 Windows 构建一次；随后把生成的运行包发给同事，同事不需要安装 Python。macOS 本机完成的测试不替代 Windows EXE 自检。

build30 为主会话、历史会话和本轮工作加入统一的 Mac 风格细滚动条：无箭头、深色轨道、圆头灰色滑块，内容不足一页时隐藏滑块；输入框继续隐藏滚动条并保留滚轮滚动。每个思考阶段显示为独立的折叠摘要块，默认折叠，任务结束后仍可展开或收起；右侧工作记录不显示 reasoning、agentMessage 等内部准备事件。运行跑马灯保持与 Mac 版相同的 1.35 秒周期。当前上下文配置为 128000，自动压缩阈值 112000；客户端 5 分钟无进展时恢复连接，工具运行期间暂停检测。

## 在 Windows 上构建

需要 Windows 10/11、64 位 Python 3.11、3.12 或 3.13（安装时保留 Tcl/Tk）。构建会从 Python 包源安装 PyInstaller、Pillow 和 tkinterdnd2。Git 仓库不保存运行时二进制：首次构建会从 npm 镜像下载固定版本 `0.154.0` 的 Codex Windows 运行组件，校验 SHA-256 后解压；如果本机已有 `vendor/openai-codex-0.154.0-win32-x64.tgz`，则直接校验并使用。

在 PowerShell 中执行：

```powershell
cd work\windows-app
.\build-windows.ps1
```

也可以直接双击 `build-windows.cmd`。它会以允许本地脚本的方式调用同一套构建和自检流程。

完成后：

- `dist\筑手\筑手.exe` 是可运行目录版；
- `outputs\Zhushou-Windows-x64.zip` 是可发给同事的压缩包。
- `outputs\Zhushou-Windows-x64-v0.6.0-build61.zip` 是同一份带版本号的运行包，旁边有 SHA-256 校验文件。

构建脚本会在压缩前把程序复制到一个临时目录，并真实启动打包后的 EXE 做离线自检。自检覆盖 `_ctypes/libffi`、SSL、Windows DPAPI、Tk 界面、停止/调整方向状态切换、输入滚动、附件布局、侧边栏省略、图片预览与 Esc 关闭，以及内置 App Server 和 Code Mode Host。任一检查失败时脚本会直接失败，不会生成新的可分发 ZIP。构建同时兼容 Python.org 和把运行库放在 `Library\bin` 的 Conda 类 Python 布局；是否可用以 EXE 的实际自检结果为准，不依赖某个固定 DLL 文件名。

也可以将构建包中的 `work/windows-app` 和 `.github/workflows/build-windows.yml` 按原结构放入自己的 GitHub 仓库，在 Actions 中手动运行 `Build Zhushou for Windows`，然后下载生成的 artifact。不要上传个人配置、聊天记录或项目文件。

## 使用方式

1. 双击 `筑手.exe`。
2. 第一次启动时填写 API 站点和每位使用者自己的 API Key。站点可以填写 `https://toapis.cn`、`https://ai.gjxtech.com` 等兼容服务；Key 会使用 Windows DPAPI 保存在本机，不写入项目文件。
3. 点击“选择项目文件夹”，或直接使用不绑定项目的通用会话。
4. 在输入框描述任务。输入框下方可以切换 `glm-5.3-flash`、`gpt-5.6-sol`、`gpt-6-astra` 和 `gpt-6.1-sol`。模型是否可用取决于所配置的 API 服务，切换会在下一轮请求生效。
5. 点击输入框左下角的 `+` 可以添加图片、视频、文件或文件夹。也可以先在系统中复制图片，再聚焦输入框按 `Ctrl+V`；图片会保存为附件缩略图，不会直接发送。
   图片和音频会按 App Server 的专用输入发送；其他文件和文件夹会把本地绝对路径交给 Agent，由内置 Code Mode Host 提供文件和命令工具读取。CAD、压缩包等二进制格式需要电脑上存在相应解析工具。
6. `按需确认` 是默认权限。切换到 `完全访问` 后，Agent 可直接执行命令、联网并读写当前账户可访问的文件，不再逐次弹窗确认；切换会弹出一次风险确认，运行中的任务不会改变权限，下一轮才生效。
7. Agent 可以读取工作区文件、修改代码、运行命令，并在对话中显示思考摘要、工具事件和执行状态。
8. Agent 执行中，输入框右下角只显示方形停止按钮。此时继续输入并按回车，会在输入框上方生成一条待处理指令；点击“调整方向”才会通过 `turn/steer` 把新要求发给当前任务，也可以点击 `×` 删除。若当前任务已完成，按钮会自动变为“发送”。
9. 左侧历史会话单击恢复，右键删除。
10. Agent 请求执行命令或修改文件时，在 `按需确认` 模式下选择允许或拒绝。

当用户要求生成图片时，Agent 会调用 ToAPIs 的图片接口，并将生成的文件保存到当前工作区的 `.codex-glm\generated-images`。

API 站点会自动转换为 `站点/v1` 供 Agent 使用，并以 `站点/v1/images/generations` 调用图片接口。设置中填写根地址即可，不需要手动添加 `/v1`。

## 分发提醒

- 必须分发完整的 `Zhushou-Windows-x64.zip`，不能只复制 `筑手.exe`；解压后也不能删除或移动旁边的 `_internal` 文件夹。
- 旧包如果报 `DLL load failed while importing _ctypes` 或误报缺少 `libffi-*.dll`，请删除旧的解压目录，使用修复后重新构建的 ZIP。新构建支持 Python 3.11–3.13 x64，并兼容不同 Python 发行版的运行库布局。
- 不要把 API Key 写进源码、构建脚本、压缩包或 GitHub Actions 配置。请让每位同事首次启动时自己填写。
- PyInstaller 未签名程序可能触发 Windows Defender SmartScreen，这是正常的未签名提示。正式对外分发建议购买并配置代码签名证书。
- 该版本面向 Windows x64。Windows ARM64 需要把 App Server 下载地址替换为 `codex-app-server-aarch64-pc-windows-msvc.exe`，并在对应架构机器上重新构建。
