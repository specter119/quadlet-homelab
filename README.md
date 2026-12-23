# Quadlet Homelab

通过 [dotter](https://github.com/SuperCuber/dotter) 管理的自托管服务配置，使用 [Podman Quadlet](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html) 生成 systemd 管理的容器服务。

> [!NOTE]
> `README.md` 只保留服务简介，通用维护流程、冷启动步骤与文档分工统一放在 [AGENTS.md](AGENTS.md)。

## 服务列表

### 基础服务

| 服务               | 说明                                                               |
| ------------------ | ------------------------------------------------------------------ |
| Tailscale          | 远程访问 homelab（Split DNS）                                      |
| Traefik            | 反向代理，统一域名访问，自动 HTTPS                                 |
| PostgreSQL         | 共享数据库 (pgvector)，供 Langfuse/Plane/Omnivore 使用             |
| Silo               | 共享 S3 存储，供 Langfuse/Plane/Omnivore 使用                      |
| Garage             | 历史 S3 存储，已不再被依赖                                         |
| Dozzle             | 容器日志查看器                                                     |
| Arcane             | 容器管理 UI：经 systemd 重启 Quadlet 服务、触发 Podman auto-update |
| Podman Auto-Update | 启用 Podman 每日镜像更新 timer                                     |
| Log Notify         | 按服务声明的日志正则触发桌面通知（如验证码）                       |

### 业务服务

| 服务             | 说明                                                                       |
| ---------------- | -------------------------------------------------------------------------- |
| SilverBullet     | 个人知识管理                                                               |
| Langfuse         | LLM 应用可观测性                                                           |
| Omnivore         | Read-it-later 阅读服务                                                     |
| Plane            | 项目管理                                                                   |
| Copyparty        | 文件共享服务                                                               |
| Marimo           | Python 交互式 Notebook                                                     |
| LunaTV           | 影视聚合播放器                                                             |
| Unsloth          | GPU Notebook / LLM 实验环境                                                |
| Strata           | 本地 MoE LLM 推理服务（OpenAI 兼容 API）                                   |
| Basalt           | 本地 LLM 推理服务（Blackwell，OpenAI/Anthropic 兼容 API）                  |
| Multica          | AI Agent 协作看板与 Runtime 管理平台                                       |
| Nowledge Mem     | 个人记忆与上下文管理服务（官方镜像 nowledgelabs/mem）                      |
| Phoenix          | LLM tracing / eval 可观测性（OTLP host ingress 按需启用）                  |
| DeepSeek Harness | DeepSeek AI Agent Web UI                                                   |
| Magpie           | AI Agent 模型管理 Web UI                                                   |
| Raft             | 人类 + AI Agent 协作工作区（server/web 自建镜像，RisingWave 承载未读视图） |
| Superset         | 数据可视化与 BI 分析平台（Apache Superset）                                |
| Suwayomi         | 漫画服务器（Suwayomi，兼容 Tachidesk 扩展）                                |
| MLflow           | ML 实验追踪与模型注册（Tracking Server + Artifact 存储）                   |
| Feast            | 特征库（Feature Store）Web UI，只读特征目录（共享 Silo 上的 registry）     |
| Tachyon          | 离线地理编码服务（Photon 兼容 API，按需启动）                              |
| Eta              | 个人 AI Agent 工作台（host-native 常驻进程，经 Traefik 反向代理）          |

## 文档入口

- 文档契约、冷启动与维护入口：[`AGENTS.md`](AGENTS.md)
- Quadlet 默认模板：[`docs/quadlet.md`](docs/quadlet.md)
- Dotter 变量契约：[`docs/dotter.md`](docs/dotter.md)
- Secrets 与 hook 约定：[`docs/secrets.md`](docs/secrets.md)、[`docs/hooks.md`](docs/hooks.md)
- 基础设施配置：[`docs/traefik.md`](docs/traefik.md)、[`docs/tailscale.md`](docs/tailscale.md)
- 服务文档：`docs/<service>.md` **存在就先读**；不存在表示该服务完全继承通用规则

## 参考文档

- Podman Quadlet: `man podman-systemd.unit`
- systemd: `man systemd.unit`
- dotter: <https://github.com/SuperCuber/dotter>
