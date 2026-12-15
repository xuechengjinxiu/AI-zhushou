# Windows 界面二次开发

界面采用 Python Tkinter/ttk。主要修改 `codex_glm_windows.py`：

- `CodexGLMWindow`：主窗口。
- `_styles()`：字体、颜色和 ttk 样式。
- `_build()`：主窗口布局与控件。
- `UserQuestionCard`、`ImagePreview`、`MacScrollbar`：问题卡片、图片预览和滚动条。
- `AppServerClient`：后端通信；调整界面时注意保留现有 queue/after 主线程刷新机制。

## 直接运行源码

使用 Windows 10/11 x64、Python.org Python 3.11–3.13 x64（保留 Tcl/Tk）。在源码包根目录打开 PowerShell，确认 `py -3` 对应上述版本，然后执行：

```powershell
cd .\work\windows-app
py -3 -m venv .venv-dev
.\.venv-dev\Scripts\python.exe -m pip install "Pillow>=10.4,<13" "tkinterdnd2>=0.4.3,<1"
$archive = ".\vendor\openai-codex-0.154.0-win32-x64.tgz"
if ((Get-FileHash -Algorithm SHA256 $archive).Hash.ToLower() -ne "27eedae55e37ed1da4078b36a6ef9e4ffe8546a60fd6df5ee6408fdd16aff8ea") { throw "Runtime checksum mismatch" }
New-Item -ItemType Directory -Force .\vendor\codex-runtime | Out-Null
tar -xzf $archive -C .\vendor\codex-runtime
.\.venv-dev\Scripts\python.exe .\windows_launcher.py
```

首次启动填写自己的 API 站点和 Key；包内不含个人配置与会话。修改 Python 后重新启动即可查看界面。

## 测试和打包

在 `work/windows-app` 下运行 `.\.venv-dev\Scripts\python.exe -m unittest discover -s tests`。
需要 EXE 时双击源码包根目录 `build-windows.cmd`，构建步骤和产物见 `开始打包.txt`。

此 Python 客户端同时供 Ubuntu 使用，修改共享布局后需回归两端；macOS 为独立 Swift/AppKit 客户端，源码不在此包内。
本包为当前工作树的源码快照；原生 Windows 启动、界面和 EXE 构建请在 Windows 本机验收。
