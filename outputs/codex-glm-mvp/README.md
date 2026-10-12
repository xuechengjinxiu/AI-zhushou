# CodePilot GLM MVP

一个本地运行的 Codex 风格编程 Agent MVP：使用原生桌面界面选择项目目录，使用 `glm-5.3-flash` 流式对话，Agent 可以列出/读取项目文件，在明确打开权限时写入文件并运行有限的开发命令。界面会实时显示文本增量、工作状态、工具调用和已修改文件。`app.py` 也保留了一个轻量网页入口，便于调试。

## 启动桌面端

需要 Python 3.9+（macOS 通常自带 Tk；如果系统 Python 没有 Tk，请安装带 Tk 的 Python）。在 `codex-glm-mvp` 目录执行：

```bash
export TOAPIS_TOKEN="你的 toapis.cn token"
python3 desktop_app.py
```

启动后点击“选择项目文件夹…”。项目选择使用系统原生文件夹选择器，选中的文件夹会成为 Agent 的工作区。

如果希望限制文件夹选择的初始位置，可以设置：

```bash
export PROJECT_ROOTS="/绝对路径/你的项目父目录"
```

## 启动网页调试版

如果只想快速调试接口，也可以运行：

```bash
export TOAPIS_TOKEN="你的 toapis.cn token"
export PROJECT_ROOTS="/绝对路径/你的项目父目录"
python3 app.py
```

然后打开 http://127.0.0.1:8787 。网页版会发现 `PROJECT_ROOTS` 下一级的 Git 或常见工程目录。

## API 设置

默认值已经按你的示例设置：

```text
GLM_MODEL=glm-5.3-flash
GLM_API_URL=https://toapis.cn/v1/chat/completions
```

Token 从 `TOAPIS_TOKEN` 读取，也兼容 `GLM_API_KEY`。Token 只在本地服务端发给模型接口，不放入浏览器代码。

请求会带 `"stream": true`。如果中转服务返回标准 SSE，桌面端会逐字显示；如果服务忽略该参数返回普通 JSON，程序仍会兼容，但不会有逐字动画。

界面展示的是模型公开输出、工具调用和可验证的工作状态（例如“正在读取文件”“正在执行测试”）。如果接口额外返回 `reasoning_content`，程序不会将隐藏思维链原样显示，而是用这些公开状态模拟 Codex 风格的工作过程。

## 权限模型

- 默认只读：可以列目录、读文件，但不能写文件或执行命令。
- 打开“自动修改文件并执行命令”后，Agent 才能调用 `write_file` 和 `run_command`。
- 文件路径不能离开当前项目，也禁止操作 `.git`。
- 命令必须是单条命令，禁止 Shell 串联、管道、重定向；仅允许常见开发命令。
- Git 的 `commit`、`push`、`reset`、`clean`、`checkout`、`restore` 被禁止。
- 单次对话最多 8 次工具迭代，避免模型陷入无限循环。

这是单机开发原型，不建议直接暴露到公网或作为多用户服务。正式版本还应增加登录认证、审批弹窗、补丁预览/回滚、增量文件读取、流式响应、审计日志和更严格的命令沙箱。
