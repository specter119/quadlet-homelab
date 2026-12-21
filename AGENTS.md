# AGENTS.md

## 文档索引

| 文档                    | Scope                                                             |
| ----------------------- | ----------------------------------------------------------------- |
| README.md               | 项目简介、服务列表（只保留 description）                          |
| AGENTS.md               | 文档规则、冷启动/维护入口、写作规范、新建服务检查清单             |
| docs/dotter.md          | Dotter 文件映射规则、变量契约、覆盖规则、共享/私有变量约定        |
| docs/quadlet.md         | Quadlet 文件类型、命名规范、网络架构、容器模板、GPU、Volume/Label |
| docs/secrets.md         | Secrets 格式定义、一致性检查                                      |
| docs/hooks.md           | pre/post_deploy 脚本、handlebars 转义                             |
| docs/traefik.md         | Traefik 配置：SSL、域名解析（本机访问）、架构设计、中间件         |
| docs/tailscale.md       | 叠加在本机 DNS 之上的 tailnet 层：职责、ACL、Split DNS、时序      |
| docs/tailscale-wsl.md   | WSL2 主机接入 Tailscale 的差异（`worklab.com`）                   |
| docs/tailscale-relay.md | relay-vps 的 Peer Relay 部署                                      |
| docs/log-notify.md      | 日志命中正则 → 桌面通知（规则格式、接入方式、TODO）               |
| docs/browser-trust.md   | Windows/Linux host 浏览器信任本地 Traefik 证书的验证记录          |
| `docs/<service>.md`     | 少见：服务与共享基础设施之间无法在 unit 内自解释的耦合            |

## 文档规则

`docs/` 记录维护 quadlet 时 homelab 自身要处理、接入新服务时可以照搬的做法：共享 PostgreSQL / Silo S3、Traefik 路由、secrets、宿主网络与证书等。不写应用手册。

维护某个服务前，先读它的 `docs/<service>.md`（若有）；没有就说明它只用通用规则，配置以 unit 为准。

新内容优先写进通用文档；只对单个 unit 成立的一句理由写在 unit 注释里。只有服务与共享组件的耦合在 unit 里说不清时才建 `docs/<service>.md`，只写差异并附官方链接。同一处理在第二个服务出现时，移到通用文档。

## 冷启动入口（最小流程）

1. 启用 linger：`sudo loginctl enable-linger $USER`
1. 按 [`docs/quadlet.md`](docs/quadlet.md#%E5%AE%BF%E4%B8%BB-podman) 安装 Podman 6
1. 初始化 dotter 本地配置：`dotter init`
1. 按 [`docs/dotter.md`](docs/dotter.md) 设置本机变量
1. 按 [`docs/traefik.md`](docs/traefik.md) 完成 SSL、低端口和本机 DNS
1. `dotter deploy`
1. 启动基础服务或对应 `<stack>.target`

### 维护规范

修改服务文档前，**必须先查阅官方文档**验证配置是否过时：

1. 检查文档末尾「参考」章节的官方链接
1. 对比本地配置与官方最新推荐
1. 移除已废弃的配置方式，只保留当前推荐做法
1. 同步检查交叉引用是否仍指向当前 canonical source

## 版本控制约定

- 本仓库使用 colocated `jj + git`：保留 `.git/` 作为 Git 远端兼容层，本地变更优先用 `jj` 管理
- 默认分支保持为仓库的单一真实状态，原则上直接收敛到 default branch，不长期保留额外 branch/bookmark
- 只有在需要验证某个 package 的新实现或隔离高风险实验时，才临时创建 branch/bookmark
- 实验结束后应尽快合并回 default branch，并删除多余 branch/bookmark
- 删除服务时，按 package 维度清理对应配置、文档、secrets、systemd/containers 文件，避免遗留半套状态

### 文档写作规范

使用 [GitHub Alerts](https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax#alerts) 替代 `> **加粗前缀**：` 风格的 blockquote：

| Alert 类型       | 用途                     | 示例场景                         |
| ---------------- | ------------------------ | -------------------------------- |
| `> [!NOTE]`      | 补充说明、设计决策       | 解释为什么用 Wants 而非 Requires |
| `> [!TIP]`       | 可选建议、平台特定提示   | WSL 用户额外操作                 |
| `> [!IMPORTANT]` | 必须遵守的规则、前置条件 | 修改文档前先查阅官方链接         |
| `> [!WARNING]`   | 会导致故障的错误配置     | 不要把 upstream 指向 127.0.0.53  |
| `> [!CAUTION]`   | 不可逆操作、数据丢失风险 | 删除数据库、重置配置             |

**不使用 alert 的场景**：纯引用链接（如 `> 官方文档: <url>`）、交叉引用（如 `> 详见 [其他文档](...)`）。

部署文件（unit、drop-in、runtime 脚本、容器内配置、hook）注释用英文；docs/ 等文档用中文。

## 新建服务检查清单

每次新建微服务时，必须完成以下步骤：

1. **创建服务目录结构**

   ```plain
   <service>/
   └── containers/systemd/
       └── <service>.container
   ```

1. **更新 `.dotter/global.toml`** - 添加部署配置（映射规则见 [docs/dotter.md](docs/dotter.md#%E6%96%87%E4%BB%B6%E6%98%A0%E5%B0%84)）

   ```toml
   [<service>.files]
   <service> = '~/.config'
   ```

1. **更新 `.dotter/local.toml`** - 启用新服务

   ```toml
   packages = ["traefik", "dozzle", "silverbullet", "<service>"]
   ```

1. **更新 `README.md`** - 在服务列表补充一行 description

1. **默认跳过 `docs/<service>.md`** - 能从 unit 读出的配置不写手册；仅有跨组件特殊耦合时才建，且只写 delta。

1. **配置 Traefik labels** - 见 [docs/quadlet.md](docs/quadlet.md#%E5%8D%95%E5%AE%B9%E5%99%A8%E6%9C%8D%E5%8A%A1%E6%A8%A1%E6%9D%BF)

1. **接入共享基础设施** - 有自己网络且依赖 postgres / silo / garage 的服务，按 [docs/quadlet.md](docs/quadlet.md#%E6%8E%A5%E5%85%A5%E5%85%B1%E4%BA%AB%E5%9F%BA%E7%A1%80%E8%AE%BE%E6%96%BDdrop-in) 提供 `<infra>.container.d/<service>.conf`
