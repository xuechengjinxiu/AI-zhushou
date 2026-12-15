# 筑手 Ubuntu / Linux

Ubuntu 22.04 / 24.04 x86_64 桌面版本，与 Windows 共用当前 Tk 客户端，使用 Linux 原生 Codex App Server 和 Code Mode Host 0.154.0。提供历史会话、附件、流式输出、任务提问、权限确认与图片生成。

解压安装 ZIP，在含有 `install.py` 的目录执行：

```bash
sudo apt-get update
sudo apt-get install -y python3-tk python3-venv fonts-noto-cjk xclip xdg-user-dirs libglib2.0-bin
python3 install.py
```

从源码仓库安装时，最后一行换成 `python3 work/linux-app/install.py`。升级前先退出筑手，再运行新版安装器。

安装器校验固定 Linux 运行时的 SHA-512，创建独立 Python 虚拟环境，再生成应用菜单和桌面快捷方式。附带运行时的 ZIP 不用下载 Codex 引擎，但安装系统依赖和 Python 包仍需要可用的软件源。运行 `~/.local/bin/zhushou` 或点击「筑手」。首次使用需自行填写支持 Responses API 的服务地址与 API Key。

程序：`~/.local/opt/zhushou/`。设置与历史：`${XDG_DATA_HOME:-~/.local/share}/zhushou/`。Linux API Key 保存在权限 0600 的本机文件中，数据目录权限为 0700。该版本不使用 Windows DPAPI，不复制其他电脑的 API 设置和历史。

离线自检（需另装 `xvfb`、`xauth`）：

```bash
xvfb-run -a ~/.local/opt/zhushou/.venv/bin/python ~/.local/opt/zhushou/self_test.py
```

自检不需要真实 API Key。可删除程序目录、`~/.local/bin/zhushou` 和相应 `.desktop` 文件来卸载；用户数据需单独删除。

维护者在仓库根目录运行 `python3 work/linux-app/package.py` 生成安装 ZIP 和 SHA-256 文件，或加 `--runtime-archive` 附带已校验的原生引擎。完整发布步骤见仓库的 `docs/PACKAGING.md`。
