# Dotter 变量契约

本项目约定由 Dotter 负责**文件部署与模板渲染**，变量契约统一定义在这里。

变量分两类：

- `global.toml` / `local.toml` 覆盖变量：用于非敏感的模板参数
- Podman secret：用于密码、token、密钥等敏感值，见 [`docs/secrets.md`](secrets.md)

> [!IMPORTANT]
> 修改模板变量前，先确认是否符合 Dotter 的变量合并规则：package 默认值来自 `.dotter/global.toml` 的 `[package.variables]`，本机覆盖只来自 `.dotter/local.toml` 的顶层 `[variables]`。

## 文件映射

`.dotter/global.toml` 的 `[<package>.files]` 遵循**最少规则**：用上级规则覆盖整个 package，只有和上级规则冲突时才多写一行。

```toml
[log-notify.files]
log-notify = '~/.config'                          # 整包：systemd/ 等子目录都落在 ~/.config 下
'log-notify/runtime' = '~/.local/opt/log-notify'  # 冲突：目标根目录不同
```

- 默认写一行 `<package> = '~/.config'`，package 内按 `~/.config` 下的相对路径组织。新增子目录（如 `<service>/log-notify/rules.d/`）不需要改 `global.toml`
- 只有两种情况才加一行：**目标根目录不同**（`runtime/` 部署到 `~/.local/opt/<package>`），或**部署类型不同**（强制 `type = 'template'`，用于挂进容器的配置目录，如 `traefik/traefik`，以及含模板文件的构建目录，如 `deepseek-harness/runtime`）
- 更具体的路径覆盖上级规则：Dotter 按路径排序展开 `files`，子路径后展开并覆盖父路径展开出的同一目标
- 不为单个文件写精确映射；含 `{{` 的文件会自动按模板渲染，不必显式声明 `type = 'template'`。例外：需要按条件部署某个文件时，给它单独写一个条目并加 `if`（可调用 handlebars helper）；条件为假时该文件不会被部署，父目录映射不会把它带回来

## 条件配置

只在某个 package 被选中或某个变量已设置时才应存在的配置，不要放进无条件路径：**条件部署优先于条件上下文**。

- **条件部署（首选）**：把条件部分放到目标工具读取的 drop-in / include 位置（`environment.d/`、`<unit>.d/`、`config.d/`、`*.d/`），基础文件不含条件。本仓库的条件通常就是「某个业务 package 被选中」，所以 drop-in 直接放在该业务 package 内，package 本身就是条件；示例见 raft 的 `{silo,postgres}.container.d/raft.conf`。
- **共享宿主条件**：由宿主环境或共享变量决定、且涉及多个服务的条件，放 `quadlet-common/<条件>/`，每个条件在 `[traefik.files]` 里一条带 `if` 的目录映射（现有 `wsl`、`corporate-ca`）。因此使用本仓库的主机必须启用 `traefik`。条件变为假后重新部署即移除这些文件。细节见 [docs/quadlet.md](quadlet.md#wsl-%E5%85%B1%E4%BA%AB-drop-in)。
- **条件上下文（兜底）**：在模板里写 `#if`，只用于没有 drop-in 的单文件，例如 unit 的 `[Install]` 段按 `autostart_services` 变量启用。
- 判断 package 是否启用只用 `dotter.packages.<name>`，不要用 `depends`；`command_success` 只探测宿主环境（如 WSL），不判断 package。

## 覆盖顺序

```toml
# .dotter/global.toml
[package_name.variables]
scalar_value = ""
nested_value = { key_a = "", key_b = "" }
```

```toml
# .dotter/local.toml
[variables]
scalar_value = "local"
nested_value = { key_b = "overridden" }
```

- `[package.variables]` 在 `.dotter/global.toml` 中定义 package 级占位符和 schema
- `.dotter/local.toml` 不使用 `[package.variables]`，只使用顶层 `[variables]`
- Dotter 会先合并所有启用 package 的变量，再用 `.dotter/local.toml` 的 `[variables]` 按变量名递归覆盖
- 同名标量会直接替换；同名 table 会按子键递归合并
- 数组变量会由 local 完整替换，不会隐式追加；需要表达“保留部分 global 并追加本机值”时，local 应显式写出最终数组
- 没有合理默认值时，优先在 `.dotter/global.toml` 放空占位符，减少模板分支；这是 schema 声明，不代表推荐默认值

> [!WARNING]
> 不要让多个 package 提供同名标量默认值，例如同时定义 `domain = "..."`。这类冲突会在 package 合并阶段直接报错，`local.toml` 无法兜底。

## 来源规则

- **跨机器共享的非敏感默认值**：放在 `.dotter/global.toml` 的 `[package.variables]`
- **本机变量 / 不跨机器同步的值**：先在 `.dotter/global.toml` 定义占位符，再从 `.dotter/local.toml` 的顶层 `[variables]` 覆盖
- **只由本机决定且模板必须直接读取的变量**：必须在 `.dotter/local.toml` 的 `[variables]` 中显式定义，例如 `autostart_services = []`
- **敏感值**：不要放进 `.dotter/local.toml`，改用 `.dotter/secrets/*.conf` 和 Quadlet `Secret=`
- **服务私有配置**：使用 namespaced table，避免多个 package 共享顶层变量名

> [!NOTE]
> 上面的敏感值规则只适用于 **容器消费的输入依赖**（数据库密码、上游 API token 等容器通过 `Secret=` 读取的 secret）。对于 **容器生产、供宿主机 CLI 消费** 的输出型 key（例如 nowledge-mem 的 `NMEM_API_KEY`：容器初始化时自动生成，哈希存于 `remote-access.json`，宿主机 `nmem` CLI 通过 systemd user env 读取），走 podman `Secret=` 在语义上是错的（它是输出不是输入）。这类输出型 key 放进 `.dotter/local.toml` 作为冷启动基线、再由运行时同步脚本在每次服务启动后覆盖，是上述规则的 **有正当理由的例外**。

- hook 脚本不负责补写变量默认值；变量行为由模板和本文件约定保证

## 包依赖（depends）

`[<package>] depends = [...]` 不只是变量求值顺序：**被依赖的 package 会随依赖方一起部署**。例如 `langfuse` 依赖 `postgres` 与 `silo`，只在 `.dotter/local.toml` 的 `packages` 里启用 `langfuse` 即可，不需要把共享基础设施也写进去。

`.dotter/pre_deploy.sh` 按同样规则展开依赖闭包（`parse_packages()`），所以被依赖包的 secret（如 `silo.conf`）也会被创建，并优先于业务栈处理。

## 当前变量 Schema

| 变量                            | 类型             | 来源             | 说明                                                                                                                                                                                                             |
| ------------------------------- | ---------------- | ---------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `domain`                        | string           | `global + local` | Traefik 和服务路由使用的基础域名；默认由 `traefik` package 提供                                                                                                                                                  |
| `corporate_ca`                  | boolean          | `global + local` | 宿主处于 TLS 中间人代理后、且公司根证书已进系统信任库时设为 `true`，出网容器才挂载宿主 CA bundle；默认 `false`，由 `traefik` package 提供                                                                        |
| `autostart_services`            | array of strings | `local`          | 单容器服务自启动列表；必须在 `.dotter/local.toml` 显式定义，可为空数组。quadlet 生成的 unit 不能 `systemctl enable`，`[Install]` 只能靠模板条件渲染，因此只覆盖单 quadlet 服务；多组件栈由 `<stack>.target` 管理 |
| `traefik.trusted_source_ranges` | array of strings | `global + local` | 共享 `homelab-internal@file` middleware 的客户端 CIDR；global 放常用 LAN，local 显式覆盖为本机范围                                                                                                               |
| `marimo.volumes`                | array of strings | `global + local` | Marimo 额外挂载；每项直接渲染为一行 `Volume=`                                                                                                                                                                    |
| `unsloth.volumes`               | array of strings | `global + local` | Unsloth 额外挂载；每项直接渲染为一行 `Volume=`                                                                                                                                                                   |
| `arcane.admin_username`         | string           | `local`          | Arcane 初始管理员用户名，启用 arcane 时必须在 `.dotter/local.toml` 定义；只在数据库为空时生效                                                                                                                    |
| `deepseek-harness.volumes`      | array of strings | `global + local` | DeepSeek Harness 额外挂载；每项直接渲染为一行 `Volume=`                                                                                                                                                          |

## 共享变量

`domain` 是共享标量变量，只能有一个 package 提供默认值：

```toml
# .dotter/global.toml
[traefik.variables]
domain = "homelab.com"

[traefik.variables.traefik]
trusted_source_ranges = [
  "127.0.0.1/32",
  "10.0.0.0/8",
  "172.16.0.0/12",
  "192.168.0.0/16",
]
```

本机覆盖写在顶层 `[variables]`：

```toml
# .dotter/local.toml
[variables]
domain = "worklab.com"
autostart_services = ["silverbullet", "marimo"]

[variables.traefik]
trusted_source_ranges = [
  "127.0.0.1/32",
  "192.168.0.0/16",
  "100.64.0.0/10",
]
```

## 服务私有变量

服务私有变量使用 namespaced table。模板读取 `marimo.volumes`、`unsloth.volumes`，所以 schema 必须写在对应 package 的同名 table 下：

```toml
# .dotter/global.toml
[marimo.variables.marimo]
volumes = []

[unsloth.variables.unsloth]
volumes = []
```

本机覆盖仍然写在 `.dotter/local.toml` 的顶层 `[variables]` 下；TOML 子表写法如下：

```toml
# .dotter/local.toml
[variables.marimo]
volumes = [
  "/path/to/data:/data:ro",
]

[variables.unsloth]
volumes = [
  "/path/to/models:/models:ro",
]
```

未定义对应 table 时，使用 `global.toml` 中的空数组，占位符不会生成额外 `Volume=`。

## 参考

- [Dotter](https://github.com/SuperCuber/dotter)
