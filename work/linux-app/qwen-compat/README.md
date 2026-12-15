# Qwen4 API 参数兼容层

部署于 Ubuntu 的 `qwen4-compat.service`，监听 `127.0.0.1:18081`。现有 Nginx 继续负责 API Key 校验、局域网和 FRP 入口，再转发到该服务；该服务转发到 vLLM `127.0.0.1:18080`。

将 Responses 的 `reasoning.effort=medium` 和 Chat Completions 的 `reasoning_effort=medium` 映射为 Qwen4 支持的 `high`；`none` 映射为 `off`。保留其他请求字段及上游流式响应、错误状态。此处没有实现或声称完全兼容所有 Sub2API 功能。

验证：Mac 筑手自带 App Server 0.154.0 使用 `turn/start effort=medium` 成功收到 agentMessage delta 和 completed；公网 models、Chat Completions JSON/SSE、Responses JSON/SSE 均应通过原 smoke-test.sh。

Qwen4 当前实例上下文上限仍为 16384；本适配不会扩大服务端上下文上限。修改前 Nginx 备份为 nginx.conf.before-compat。
