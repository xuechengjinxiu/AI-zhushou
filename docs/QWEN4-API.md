# 自建 Qwen4 接口说明

## 接入参数

| 项目 | 值 |
| --- | --- |
| 模型 ID | `Qwen/Qwen4-35B-A3B` |
| 局域网 Base URL | `http://192.168.88.72:18443/v1` |
| 公网 Base URL | `http://hs.wwszxc.tax:40118/v1` |
| 筑手「API 地址」 | `http://192.168.88.72:18443` 或 `http://hs.wwszxc.tax:40118` |
| 认证 | 请求头 `Authorization: Bearer <API_KEY>` |
| 服务端上下文上限 | 每次请求最多 1,048,576 token，由输入和生成输出共用 |

同一局域网内优先使用局域网入口。OpenAI SDK 的 `base_url` 要带 `/v1`。筑手会自动补上 `/v1`，填写上表中的「API 地址」即可。API Key 由服务管理员提供。公网入口使用 HTTP，连接无需证书，网络传输不加密。

## 接口一览

下表的路径拼接在 **Base URL** 后。

| 方法和路径 | 用途 | 主要参数 |
| --- | --- | --- |
| `GET /models` | 列出可用模型，检查连通性与认证 | 无 |
| `POST /chat/completions` | 使用 Chat Completions 协议对话 | `model`、`messages`，可选 `max_tokens`、`stream` |
| `POST /responses` | 使用 Responses 协议对话，筑手使用此接口 | `model`、`input`，可选 `max_output_tokens`、`stream` |

POST 请求使用 JSON，设置 `Content-Type: application/json`。

## curl 快速验证

在 macOS 或 Linux 终端输入以下两行。终端会提示输入 API Key，输入时不回显。

```bash
export QWEN_BASE_URL='http://192.168.88.72:18443/v1'
export QWEN_API_KEY="$(python3 -c 'import getpass; print(getpass.getpass("Qwen API Key: "))')"
```

查询模型列表，在返回的 `data[].id` 中确认模型 ID。

```bash
curl -sS -i "$QWEN_BASE_URL/models" \
  -H "Authorization: Bearer $QWEN_API_KEY"
```

发送 Chat Completions 请求。文字结果位于 `choices[0].message.content`。

```bash
curl -sS "$QWEN_BASE_URL/chat/completions" \
  -H "Authorization: Bearer $QWEN_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "Qwen/Qwen4-35B-A3B",
    "messages": [{"role": "user", "content": "用一句话介绍你自己。"}],
    "max_tokens": 256,
    "chat_template_kwargs": {"enable_thinking": false}
  }'
```

发送与筑手相同协议的 Responses 流式请求。输出为 SSE 事件，可从 `response.output_text.delta` 获取文字增量，从 `response.completed` 判断请求完成。删除 `"stream": true` 所在行即可改用普通 JSON 响应，正文在 `output` 中消息条目的 `content[].text`。

```bash
curl -sS -N "$QWEN_BASE_URL/responses" \
  -H "Authorization: Bearer $QWEN_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "Qwen/Qwen4-35B-A3B",
    "input": "用一句话介绍你自己。",
    "max_output_tokens": 256,
    "store": false,
    "stream": true,
    "chat_template_kwargs": {"enable_thinking": false}
  }'
```

## 开启思考

在 `chat_template_kwargs` 中设置 `enable_thinking: true`。下面的 Responses 示例使用实测通过的 `reasoning.effort: "low"`。

```bash
curl -sS "$QWEN_BASE_URL/responses" \
  -H "Authorization: Bearer $QWEN_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "Qwen/Qwen4-35B-A3B",
    "input": "从 1 到 117，有多少个整数能被 3 或 7 整除？简单说明算法。",
    "reasoning": {"effort": "low"},
    "chat_template_kwargs": {"enable_thinking": true},
    "max_output_tokens": 4096,
    "store": false
  }'
```

| 接口 | 思考强度参数 | 思考与正文的返回位置 |
| --- | --- | --- |
| Responses | `reasoning.effort` | `output` 中 `type: "reasoning"` 是思考条目，`type: "message"` 的 `content[].text` 是正文 |
| Chat Completions | 顶层 `reasoning_effort` | `choices[0].message.reasoning` 是思考内容，`choices[0].message.content` 是正文 |

使用 Chat Completions 时，把 `input` 换成 `messages`，把 `max_output_tokens` 换成 `max_tokens`，并使用顶层的 `"reasoning_effort": "low"`。

## 最大输出和上下文

示例里的 `256` 是每次请求指定的输出预算，可以按需调高。Responses 用 `max_output_tokens`，Chat Completions 用 `max_tokens`。两种接口均已实测接受 `4096`。

**思考和正文共用输出预算，输入和输出共用服务端的 1,048,576 token 上下文。** 输入越长，留给输出的空间越少。输出上限是预算，模型可以提前结束。

一次 Responses 实测将 `max_output_tokens` 设为 `1,048,576`。服务端扣除 `54` 个输入 token 后，将输出预算调整为 `1,048,522`，该次请求实际生成了 `258` 个 token。

## Python 调用

执行 `python3 -m pip install -U openai` 后，在已设置上面两个环境变量的终端运行以下代码。

```python
import os
from openai import OpenAI

client = OpenAI(
    base_url=os.environ["QWEN_BASE_URL"],
    api_key=os.environ["QWEN_API_KEY"],
)

response = client.responses.create(
    model="Qwen/Qwen4-35B-A3B",
    input="用一句话介绍你自己。",
    max_output_tokens=256,
    store=False,
    extra_body={"chat_template_kwargs": {"enable_thinking": False}},
)
print(response.output_text)
```

## 常见问题

| 现象 | 检查方法 |
| --- | --- |
| `401 Unauthorized` | 检查 API Key 和 `Bearer` 前缀。 |
| `404 Not Found` | 检查端口、接口路径，以及是否重复拼接了 `/v1`。 |
| `400 Bad Request` | 查看错误正文。Chat Completions 用 `messages`，Responses 用 `input`。如果服务端提示上下文超限，缩短历史消息、工具输出或文件内容，并给生成输出留出空间。 |
| 无法连接或超时 | 先请求 `/models`。如果模型列表正常而长文本超时，检查客户端的请求和流式空闲超时。 |

筑手实际能使用的上下文还取决于客户端自己的窗口和自动压缩设置。服务端上限包含系统提示、聊天记录、工具输出和模型生成内容。
