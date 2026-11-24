# AI 日课

一个可运行的 AI 知识短视频与资讯推荐 MVP。移动端是全屏滑动信息流；桌面端显示推荐流、话题导航和学习概览。喜欢、收藏和话题筛选可以直接使用，推荐排序会根据当前浏览器的交互偏好调整。

## 启动

需要 Python 3.9+、Node.js。macOS 可使用系统中文语音 `say` 制作配音；其他系统生成带文字画面的无声视频。

```bash
cd ai-daily
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
npm install
.venv/bin/uvicorn server:app --host 127.0.0.1 --port 8000
```

打开 http://127.0.0.1:8000 。首次启动会立即在后台运行一次采集与视频制作，之后服务运行期间每 5 分钟检查一次日期，每天最多自动运行一次。手动执行：

```bash
.venv/bin/python pipeline.py
.venv/bin/python pipeline.py --force
```

`--force` 会重新抓取当天来源；已有教程视频不会重复生成。可设置 `AI_DAILY_DATA` 指向持久数据目录，`AI_DAILY_SCHEDULER=0` 关闭进程内定时任务。生产环境应只启动一个 scheduler 实例，或用系统定时器每天执行 `pipeline.py`。

## H3 动态画面

可选接入你提供的 MiniMax H3 视频服务。设置 `OCR_KEY` 或 `MINIMAX_VIDEO_KEY` 后，每次制作新教程时会先提交一个 576×1024、8 秒的竖屏片段，把第 1 页知识文字叠在动态画面上，再接 3 页课件，成片仍为 32 秒并保留中文配音。任务 ID 保存在 SQLite 中；任务超时后下次运行会继续查询，队列满、鉴权失败或服务不可用时使用本地课件画面，并把原因写入每日任务状态。视频提示词定义在 `content.py`。

macOS 后台服务优先读取环境变量或以下私有文件，文件内只放 Bearer Key，不加 `Bearer ` 前缀：

```text
~/Library/Application Support/AI-Daily/video-key
```

如果没有设置环境变量或文件，macOS 会直接从当前用户钥匙串的 `unlimited-ocr-api-key` 项读取。写入私有文件时建议设为仅本人可读（`chmod 600`）。没有任何可用密钥时仍能制作本地课件视频。若服务地址变化，可通过 `MINIMAX_VIDEO_URL` 指定 API 根地址（默认 `http://hs.wwszxc.tax:40119/v1/video`）。密钥不会写入仓库、LaunchAgent plist 或日志。

在 macOS 上可安装用户级后台服务。安装脚本会把运行副本复制到 `~/Library/Application Support/AI-Daily/`，以便后台服务在 macOS 的文件权限限制下运行。它会在登录后启动本地网页服务，并于每天 06:30 运行采集与视频制作；电脑休眠时会在唤醒后执行。修改源码后重新执行 `install` 更新运行副本。安装前先停止上面手动启动的 uvicorn，以免占用同一端口。

```bash
.venv/bin/python scripts/macos_service.py install
.venv/bin/python scripts/macos_service.py status
.venv/bin/python scripts/macos_service.py remove
```

## 社区投稿与审核

读者可在桌面导航或手机底栏打开“投稿”，选择图文或视频教程。图文需要正文和图片（PNG、JPEG、WebP，最多 10 MB）；视频支持 MP4、MOV、WebM，时长 2 秒到 10 分钟，最多 100 MB。提交后会生成仅保存在当前浏览器的回执，用于查询“我的投稿”审核状态。视频在入库前会转码为竖屏 MP4，因此较长视频需要等待处理。

主管打开 `/admin` 登录审核台，预览完整投稿后选择“通过并发布”或填写原因“驳回”。通过的内容立即进入“最新”列表，同时参与推荐；待审内容和媒体不能通过公开内容接口读取。管理员口令默认在数据目录的 `admin-key` 文件中自动生成，亦可在启动前设置 `AI_DAILY_ADMIN_KEY`。请妥善保管这个口令，不要把它发给投稿者。数据目录中的 `submissions/` 保存原投稿和审核记录，备份时需与 SQLite 数据库一起保留。

## 内容和边界

- 从 Hugging Face、Google AI、Google DeepMind、OpenAI 和 MIT News 的公开 RSS 读取近 30 天条目。页面保留发布来源、原始链接和 RSS 摘要。源站不可用时不会伪造新资讯。
- 教程脚本保存在 `content.py`。每天从尚未制作的脚本中选一条，生成 32 秒竖屏 MP4；当前内置 6 条，因此第 7 天起需要补充脚本才会继续有新教程。资讯采集继续运行。
- 知识卡片画面由 Pillow 制作，H3 可生成动态片段，FFmpeg 来自 `imageio-ffmpeg`。macOS `say` 提供中文语音；无 `say` 的系统仍会输出可播放的视频。
- 内容、交互事件和任务状态存储在 `data/content.sqlite`；视频保存在 `data/media/`。它们已从 Git 排除。收藏保存在浏览器本地，无登录和跨设备同步。
- 这个 MVP 没有自动翻译或 AI 改写原文。正式开放给更多用户前，还需要部署域名、数据库备份、投稿限流与来源授权检查。
