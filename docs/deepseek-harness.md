# DeepSeek Harness

Base docs: [`docs/quadlet.md`](quadlet.md), [`docs/traefik.md`](traefik.md), [`docs/log-notify.md`](log-notify.md)

> 官方文档: <https://github.com/deepseek-ai/deepseek-harness/>

## 共享设施与安全边界

- **网络与访问**：上游 CLI 拒绝 `0.0.0.0`，由 `run-web.sh` 解析容器具体 IP 启动；Traefik 路由经由 `homelab-internal@file` 中间件限制仅内网来源可达。
- **登录凭据推送**：首次启动或服务重启时生成的动态访问 token 仅打印在 stdout，通过 `log-notify` 捕获并推送到宿主桌面（机制见 [`docs/log-notify.md`](log-notify.md)）。

## 参考

- [DeepSeek Harness GitHub](https://github.com/deepseek-ai/deepseek-harness/)
- [User Guide](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/user/guide/index.md)
