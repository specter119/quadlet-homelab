# Quadlet 配置指南

> [!IMPORTANT]
> 本文定义项目里的默认 Quadlet 模板。若某个服务只是套用这里的默认模式，不要在 `docs/<service>.md` 重复抄写；服务文档只记录偏离默认模板的差异。

## 宿主 Podman

发行版自带 Podman 6 时（如 Arch Linux）直接安装系统包，本节其余内容不适用。Debian 13 只有 Podman 5.4，改用 nix profile 安装（`nix profile install nixpkgs#podman`），辅助程序随包在 `~/.nix-profile/libexec/podman`。宿主仍需发行版的 `uidmap`、`golang-github-containers-common`、`golang-github-containers-image`（提供 `/etc/containers/` 下的 policy 和 registries），以及当前用户在 `/etc/subuid`、`/etc/subgid` 里的范围。

让 systemd 用上 nix 的 Quadlet generator 和 podman user unit：

```ini
# ~/.config/systemd/user.conf
[Manager]
# Trailing ':' keeps the default generator dirs.
ManagerEnvironment=SYSTEMD_GENERATOR_PATH=%h/.config/systemd/user-generators:
```

```bash
mkdir -p ~/.config/systemd/user-generators ~/.config/systemd/user/sockets.target.wants
ln -sf ~/.nix-profile/libexec/podman/quadlet ~/.config/systemd/user-generators/podman-user-generator
for u in ~/.nix-profile/share/systemd/user/podman*; do ln -sf "$u" ~/.config/systemd/user/; done
ln -sf ../podman.socket ~/.config/systemd/user/sockets.target.wants/podman.socket
systemctl --user daemon-reexec   # 重新读取 user.conf
systemctl --user start podman.socket
```

```ini
# ~/.config/containers/storage.conf
[storage]
driver = "overlay"
```

用户级 `storage.conf` 会替换 `/usr/share/containers/storage.conf`；不写路径即用 rootless 默认的 `~/.local/share/containers/storage`（没有这个文件时 Podman 6 会套用 rootful 路径而报权限错误）。`podman info --format '{{.Store.GraphRoot}}'` 应在家目录下。

> [!IMPORTANT]
> 生成的 unit 里 podman 是 `/nix/store` 绝对路径。`nix profile upgrade` 后，在 `nix-collect-garbage` 之前 `daemon-reload` 并重启容器 unit。

> [!TIP]
> 从发行版 podman 切换后若容器间 DNS 失败，停掉旧版残留的 `aardvark-dns`、`catatonit`，删除 `$XDG_RUNTIME_DIR/containers/networks/aardvark-dns/aardvark.pid`，再 `podman network reload --all`。

## 文件类型

| 扩展名       | 用途       | 部署位置                        |
| ------------ | ---------- | ------------------------------- |
| `.container` | 容器定义   | `~/.config/containers/systemd/` |
| `.volume`    | 命名卷定义 | `~/.config/containers/systemd/` |
| `.network`   | 网络定义   | `~/.config/containers/systemd/` |
| `.target`    | 服务组     | `~/.config/systemd/user/`       |

## 命名规范

**保持简洁，让 Quadlet 自动命名**。Quadlet 生成的资源会自动加 `systemd-` 前缀，便于区分。

| 资源类型        | 是否指定名称 | 说明                           |
| --------------- | ------------ | ------------------------------ |
| `ContainerName` | ❌ 不指定    | 自动生成 `systemd-<filename>`  |
| `VolumeName`    | ❌ 不指定    | 自动生成 `systemd-<filename>`  |
| `NetworkName`   | ❌ 不指定    | 自动生成 `systemd-<filename>`  |
| `NetworkAlias`  | ✅ 按需指定  | 服务栈内被其他容器访问时才需要 |

**例外**：`NetworkAlias` 用于容器间通信的 DNS 别名，只有需要被访问的容器才指定（如数据库、Redis），主动访问其他服务的容器（如 Web、Worker）无需设置。

## 网络架构

```
traefik.network     ← 需要域名代理的容器（web 入口）
langfuse.network    ← langfuse 栈内部通信
omnivore.network    ← omnivore 栈内部通信
plane.network       ← plane 栈内部通信
```

**设计原则**：

- `traefik.network`：只有需要被 Traefik 代理的容器加入
- 业务子网：栈内部通信，worker/redis 等不暴露到代理网络
- `postgres` / `silo` / `garage`：由依赖它们的业务 package 通过 drop-in 加入对应业务子网，基础设施 unit 不引用业务服务名，也不加入 traefik.network

### 接入共享基础设施（drop-in）

`<infra>` 为 `postgres`、`silo` 或 `garage`；依赖它们且有自己 `<service>.network` 的服务，在该服务 package 内提供：

```plain
<service>/containers/systemd/<infra>.container.d/<service>.conf
```

```ini
[Container]
Network=<service>.network
```

drop-in 按文件名顺序合并：`Network=`、`NetworkAlias=`、`Label=` 等多值键累加，`Exec=` 等单值键被覆盖（[podman-systemd.unit(5)](https://docs.podman.io/en/latest/markdown/podman-systemd.unit.5.html)）。

### 容器的外部 DNS

自定义 bridge 网络启用 aardvark DNS 以支持容器名解析，非容器名的查询由 aardvark 转发到上游。上游有两种来源：

```mermaid
flowchart LR
    c["Container"]
    gw["aardvark-dns\nnetwork gateway"]
    names["container names\nand aliases"]
    pin["DNS= pinned uplink\n(deploy-time)"]
    fwd["169.254.1.1\n(pasta)"]
    host["host resolver\n(resolved stub)"]

    c --> gw
    gw --> names
    gw -->|"network has DNS="| pin
    gw -->|"no DNS="| fwd --> host
```

- **默认路径（网络没有 `DNS=`）**：上游是 `169.254.1.1`，由 pasta 转给宿主机 `/etc/resolv.conf` 的第一个 nameserver，后面跟着 `/run/systemd/resolve/resolv.conf` 里所有非回环的条目。Podman 能识别 resolved stub（`127.0.0.53`），所以 stub 主机不需要额外处理。容器因此继承宿主机的分域路由：能解析 `*.ts.net`，也能随宿主机换网自动跟随。代价是宿主机的本地域名也会透进来，例如 m600 上容器查 `*.{{domain}}` 得到 `127.0.0.1`，指向容器自己，没有用。
- **模板路径（`DNS=` 由 `.dotter/podman-network-dns.sh` 渲染）**：固定一个真实上联，只读取内核默认路由接口对应的 DNS，发现不到时再从 `/etc/resolv.conf` 读非回环 nameserver，都没有时回退到默认网关，最多输出一个候选。Tailscale MagicDNS（`100.100.100.100`、`fd7a:115c:a1e0::53`）、回环、link-local 以及 mihomo fake-ip 常用的网段会被跳过，所以容器外部解析不依赖 tailscaled 或代理。代价：`DNS=` 在 `dotter deploy` 时计算，不随 DHCP、VPN 或代理变化重算；`*.{{domain}}` 会被发往公网 DNS，同样没有用；不保证候选 DNS 在容器网络中可达。容器之间应该用容器名或 alias 互访，不要用 `*.{{domain}}`。

这一补丁来自 marimo 通过自定义 bridge 访问外部 Python mirror 的排障案例，它不把 Tailscale、mihomo 或 split DNS 视为必需依赖。

> [!NOTE]
> 哪些网络渲染模板：`traefik.network`，以及含有「需要外网、且不在 `traefik.network` 上」的容器的子网（目前是 `langfuse`、`omnivore`），其余网络保持默认。同时加入两个网络的容器，`/etc/resolv.conf` 里有两个网关，只有前一个返回 SERVFAIL 或超时才会换到下一个，返回 NXDOMAIN 不会换。没有 `DNS=` 不等于隔离：网络不会因此被阻断，只有 `Internal=true` 会切断出网（并让非容器名一律返回 NXDOMAIN），目前没有使用。

不要关闭 `traefik.network` 的 DNS 插件来规避解析问题，否则会丢失同一自定义网络内的容器名解析。

**刷新**：这里有两份快照，刷新方式不同。

| 快照                                                                             | 何时生成                       | 刷新                                                                                                                                                                                                                                                                    |
| -------------------------------------------------------------------------------- | ------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 网络里的 `DNS=`                                                                  | `dotter deploy`                | 重新部署后，`podman network update --dns-drop <旧> --dns-add <新> systemd-<name>`，或停掉该网络上的容器后 `podman network rm` 再启动；网络单元执行的是 `podman network create --ignore`，只重启单元不会套用新值。用 `podman network inspect` 核对 `network_dns_servers` |
| rootless netns 的 `resolv.conf`、pasta 的转发目标，以及 netns 的接口、地址和路由 | 第一个容器启动、netns 被创建时 | 停掉**全部**容器（含 `http.socket`、`https.socket`，避免 socket 激活把 traefik 提前拉起）后重新启动。宿主机第一个 nameserver 变化、或 netns 建立时宿主还没有 IPv4 默认路由时需要这样做                                                                                  |

核对 netns 快照：容器运行时执行 `podman unshare --rootless-netns cat /etc/resolv.conf` 和 `podman unshare --rootless-netns ip -4 route`。没有容器运行时执行这些命令会新建临时 netns，结果不代表实际状态。后者应有经物理上联的 `default`；只剩 TUN 网段和容器子网时，所有容器都无法出网，常见表现是容器内 DNS `i/o timeout`。

**示例**：langfuse-web 加入两个网络（被代理 + 栈内部），langfuse-worker 只加入栈内部网络。

## 自启动

Quadlet 文件由 generator 生成，**不能用 `systemctl enable`**。
自启动通过 `[Install] WantedBy=...` 配置，`daemon-reload` 时自动生效。

## 宿主机网络就绪（network-online）

rootless Quadlet 会隐式加上 `Wants=` / `After=podman-user-wait-network-online.service`（见 `man podman-systemd.unit` 的 “Implicit network dependencies”）。该 unit 每 0.5s 用 `systemctl is-active network-online.target` 轮询 **system** 级 target，90s 超时；超时不会阻止容器启动，但每个依赖它的 unit 都会被多推迟 90s。

rootful Quadlet 直接依赖 `network-online.target`，所以只有 rootless 需要下面的宿主机前置。WSL 改为关闭这项隐式依赖，见 [WSL 共享 drop-in](#wsl-%E5%85%B1%E4%BA%AB-drop-in)。

```mermaid
flowchart LR
    um["user@UID.service"] -.->|Wants| no["network-online.target"]
    nw["NM-wait-online"] -->|Before| no
    pw["podman-user-wait"] -->|polls| no
    qu["Quadlet units"] -->|After / Wants| pw
```

### 宿主机前置（稳定契约）

适用：非 WSL、由 NetworkManager 管理网络、运行 rootless Quadlet 的主机。

`network-online.target` 是 active target（`man systemd.special`）：只有某个 system unit `Wants=` 它才会在开机时启动，“在线”由网络管理器的 wait-online 服务定义。user unit 拉不起 system unit，所以宿主机必须同时满足两点：

1. 有 system unit 拉起 `network-online.target`
1. 启用 wait-online 服务

触发条件（缺任一项时）：

```bash
systemctl --user status podman-user-wait-network-online.service   # Result: timeout
systemctl is-active network-online.target                         # inactive
systemctl is-enabled NetworkManager-wait-online.service           # disabled
```

修复（以目标用户身份执行，不要在 `sudo -i` 的 root shell 里执行，否则 `id -u` 为 0）：

```bash
sudo install -d /etc/systemd/system/user@$(id -u).service.d
sudo tee /etc/systemd/system/user@$(id -u).service.d/10-wants-network-online.conf > /dev/null << 'EOF'
[Unit]
# Rootless Quadlet waits on system network-online.target via podman-user-wait-network-online;
# user units cannot pull system units, so the user manager pulls it in. No After= on purpose.
Wants=network-online.target
EOF

sudo systemctl enable NetworkManager-wait-online.service
sudo systemctl daemon-reload
sudo systemctl start network-online.target
systemctl --user restart podman-user-wait-network-online.service
```

> [!NOTE]
> 这里用 `user@UID.service` 的 drop-in，而不是 `systemctl add-wants multi-user.target network-online.target`。target 会把 `Wants=` 自动补成 `After=`，后者会让 `multi-user.target` / `graphical.target` 等到网络在线才到达。drop-in 只加 `Wants=`，不引入排序。

> [!WARNING]
> networkd 不管理任何链接时，不要启用 `systemd-networkd-wait-online.service`。它同样 `WantedBy=network-online.target`，会一直等到自己的超时。

user unit 里写 `After=network-online.target` 不起作用：user manager 里没有这个 target。需要等网络的自定义 user unit 应依赖 `podman-user-wait-network-online.service`，例如 `raft-prepare.service` 和 `deepseek-harness-prepare.service`。

### 本机特例：任一上联有 IPv4 默认路由即在线

触发条件：原生 `NetworkManager-wait-online` 执行 `nm-online -s`，要等所有 autoconnect 配置收敛（startup complete），一个上联慢就会推迟“在线”。不带 `-s` 的 `nm-online` 只看 NM 全局状态，本机开机时 NM 在上联激活前就因 `lo`、`virbr0`、`Meta` 等外部设备进入过 `CONNECTED_LOCAL`，不能代表上联在线。设备状态 `connected` 也不够：任一地址族就绪即算 `connected`，IPv6 可能比 DHCPv4 早到。pasta 只在启动时复制一次宿主机路由，此时没有 IPv4 默认路由，netns 就一直无法出网。

适用边界：有多个上联、任意一个拿到 IPv4 默认路由即可的主机。纯 IPv6 网络会一直等到超时。

> [!IMPORTANT]
> 下面的 `enp1s0`、`wlp3s0` 只是示例，对应作者本机的有线和无线物理网卡。使用时必须先用 `nmcli -t -f DEVICE,TYPE,STATE device status` 查看自己的物理设备（`ethernet` / `wifi`），再替换正则里的设备名；上联变化（换网卡、新增 USB 网卡）时同步修改。

```bash
sudo install -d /etc/systemd/system/NetworkManager-wait-online.service.d
sudo tee /etc/systemd/system/NetworkManager-wait-online.service.d/10-any-uplink.conf > /dev/null << 'EOF'
# Only the listed uplinks count; loopback, bridges and tunnels (lo, virbr0, Meta, tailscale0) are ignored on purpose.
# NM reports "connected" once either address family is up, but pasta copies routes only once at startup.
[Service]
ExecStart=
ExecStart=/bin/sh -c 'until /usr/bin/ip -4 route show default | grep -qwE "dev (enp1s0|wlp3s0)"; do sleep 0.5; done'
TimeoutStartSec=60s
EOF

sudo systemctl daemon-reload
sudo systemctl restart NetworkManager-wait-online.service
```

- `ip -4 route show default` 只查主路由表，mihomo TUN 策略路由表里的默认路由不会命中；`grep -w` 按整词匹配网卡名。
- `TimeoutStartSec=60s` 必须保留：替换 `ExecStart` 后，`NM_ONLINE_TIMEOUT` 不再生效，而 oneshot 默认没有启动超时。没有它，无上联的开机会让 wait-online 一直挂着，`network-online.target` 永远不激活。
- 超时后 wait-online 会出现在 `systemctl --failed` 里，这是预期行为。target 仍会经 `Wants=` 激活，podman 的 90s 等待能通过。此时启动的容器可能拿不到默认路由，且网络恢复后不会自愈，按上文「刷新」停掉全部容器后重新启动。

> [!WARNING]
> `ExecStart` 必须保持单行。从聊天或网页复制时被断行，systemd 会报 `Unbalanced quoting, ignoring` 并丢掉这行，wait-online 变成 `LoadState=bad-setting`。

### 验证

```bash
systemctl is-active network-online.target NetworkManager-wait-online.service
systemctl show -p LoadState NetworkManager-wait-online.service    # 必须是 loaded，不是 bad-setting
systemctl --user is-active podman-user-wait-network-online.service
```

重启后，`systemctl show -p ActiveEnterTimestamp network-online.target` 应接近首个物理上联出现 IPv4 默认路由的时间，且早于 `journalctl -b` 中 `rootless-netns-*.scope` 的启动时间。

参考：

- <https://systemd.io/NETWORK_ONLINE>

## 单容器服务模板

```ini
[Unit]
Description=<Service Description>
After=traefik.service
Wants=traefik.service

[Service]
Restart=always

[Container]
\{{#if (command_success "timedatectl show -p Timezone --value")}}
Environment=TZ=\{{command_output "timedatectl show -p Timezone --value"}}
\{{/if}}
Image=<image>
# AutoUpdate=registry
Network=traefik.network

# Dozzle group
Label=dev.dozzle.group=quadlet

# Traefik labels - 启用发现
Label=traefik.enable=true
Label=traefik.docker.network=systemd-traefik

# HTTP -> HTTPS 重定向
Label=traefik.http.routers.<service>-http.entrypoints=http
Label=traefik.http.routers.<service>-http.rule=Host(`<service>.{{domain}}`)
Label=traefik.http.routers.<service>-http.middlewares=redir-https@file
Label=traefik.http.routers.<service>-http.service=noop@internal

# HTTPS 路由
Label=traefik.http.routers.<service>-https.entrypoints=https
Label=traefik.http.routers.<service>-https.rule=Host(`<service>.{{domain}}`)
Label=traefik.http.routers.<service>-https.tls=true
Label=traefik.http.routers.<service>-https.middlewares=compress@file
Label=traefik.http.services.<service>.loadbalancer.server.port=<port>

\{{#if (contains autostart_services "<service>")}}
[Install]
WantedBy=default.target
\{{/if}}
```

**说明**：

- `<service>`: 服务名，如 `dozzle`, `silverbullet`
- `<port>`: 容器内部端口，如 `8080`, `3000`
- `domain`: Dotter 共享变量，默认值与本机覆盖规则见 [docs/dotter.md](dotter.md)
- `autostart_services`: 单容器服务的自启动列表，在 `.dotter/local.toml` 的 `[variables]` 中设置，使用自定义 `contains` helper 判断；多组件栈不读此变量，见下文 Target
- `redir-https@file`, `compress@file`: 引用 `middlewares.toml` 中定义的共享中间件
- `noop@internal`: Traefik 内置空服务，用于重定向场景
- WSL 不需要在 unit 里写任何条件，见 [WSL 共享 drop-in](#wsl-%E5%85%B1%E4%BA%AB-drop-in)

**可选配置**：

- `AutoUpdate=registry`：追浮动 tag 的服务加这一行（`Image=` 写完整 registry 前缀）。`podman auto-update` 拉到新镜像后经 systemd 重启 unit，起不来则回滚。label 在容器重建后生效。
- 带迁移 oneshot 的栈（如 Superset）把 `Pull=newer` 放在迁移单元上，重启整个 target 升级，迁移和应用用同一个镜像。`Pull=newer` 和 `AutoUpdate=` 不要同时用，前者会把回滚掉的镜像重新拉回来。

在 `local.toml` 启用 `podman-auto-update` package 即开启 Podman 的每日更新 timer；`podman auto-update --dry-run` 查看待更新容器，`systemctl --user start podman-auto-update.service` 立即执行。在 Web 界面重启 Quadlet 服务或触发 Podman auto-update 用 Arcane，它经 systemd 和 Podman API 操作，自带的更新器会跳过 Quadlet 容器；Docker 兼容 API（如 Dozzle 的按钮）会绕开 unit，见 [podman#28589](https://github.com/podman-container-tools/podman/issues/28589)。

## WSL 共享 drop-in

WSL 的差异放在 `quadlet-common/wsl/`，由 `.dotter/global.toml` 的一条目录映射整体部署到 `~/.config/containers/systemd/`，非 WSL 主机不部署。新增服务不用改任何东西。

- `{container,network,volume}.d/10-wsl.conf`: `[Quadlet]` 段的 `DefaultDependencies=false`，禁用 Quadlet 默认的网络依赖避免启动超时。顶层 `<类型>.d/` 对当前用户的所有 Quadlet 生效，包括其他仓库部署的
- `<service>.container.d/20-go-edns.conf`: WSL 的 DNS 转发对无数据 AAAA 返回畸形 EDNS 响应，aardvark-dns 丢弃后 Go 1.26+ 解析每次等满 10 秒。受影响的 Go 服务在 `[Container]` 段写 `Environment=GODEBUG=netedns0=0` 临时规避（示例见 `magpie`）；上游修复后移除

> [!WARNING]
> 服务目录里的 drop-in 不要命名为 `10-wsl.conf`：`<service>.container.d/` 里的同名文件会整个盖掉 `container.d/10-wsl.conf`。

## GPU 注入

宿主能看到 NVIDIA 设备时，才注入 GPU。检测发生在 dotter 渲染期：

```ini
{{#if (command_success "PATH=$PATH:/usr/lib/wsl/lib nvidia-smi -L >/dev/null 2>&1")}}
PodmanArgs=--gpus all
{{/if}}
```

- `PATH` 必须补 `/usr/lib/wsl/lib`：WSL 的 `nvidia-smi` 不在默认搜索路径，只写 `nvidia-smi -L` 在 WSL 上恒为假，GPU 会被静默跳过
- 本机 WSL 已实测 `--gpus all` 可用，无需 `/etc/cdi` 下的 CDI 规范
- 检测只证明宿主有卡，不代表镜像的 CUDA 运行时匹配；启动失败先核对镜像要求
- 上游若推荐 `Ulimit=memlock=-1:-1`，rootless Podman 下会被 user manager 硬上限截为 64 MiB，实测不影响服务正常运行

## 本地构建镜像

无现成上游镜像或需打入依赖时，通过独立的 oneshot service 本地构建 `localhost/*` 镜像（以 `deepseek-harness` 为例，`raft` 亦同）：

1. **构建服务 (`<service>-prepare.service`)**：`Type=oneshot` + `RemainAfterExit=yes`，执行 `prepare-image.sh`。非 WSL 环境添加 `Wants=`/`After=podman-user-wait-network-online.service` 等待网络。
1. **幂等判定**：脚本将构建输入文件（`Containerfile`、配置、源码等）的合并 `sha256sum` 写入缓存 marker；仅当镜像存在且 marker 匹配时跳过，避免每次启动重构。
1. **构建凭据隔离**：需要内网私有源凭据（如 `~/.npmrc`）时，通过 `podman build --secret id=npmrc,src="$HOME/.npmrc"` 传入，不残留于镜像层。
1. **容器依赖**：业务容器配置 `Image=localhost/<service>:latest` 与 `Pull=never`，并在 `[Unit]` 声明 `After=<service>-prepare.service` 和 `Requires=<service>-prepare.service`。

## 多容器服务栈

当服务需要数据库等辅助容器时，涉及：容器编排、容器间通信。

### 容器编排

使用 `.target` 统一管理多个容器。

**容器文件配置**：

```ini
[Unit]
PartOf=<service>.target      # 随 target 一起 stop/restart

[Install]
WantedBy=<service>.target    # 随 target 一起 start（自启动关键）
```

**Target 文件** (`<service>.target`)：

```ini
[Unit]
Description=<Service> Stack

# 可选：若需整个栈随系统自启动，添加以下配置
[Install]
WantedBy=default.target
```

> [!NOTE]
> `.target` 放在 `~/.config/systemd/user/`，不是 `containers/systemd/`。

target 是普通 user unit，用 `systemctl --user enable <service>.target` 控制自启动，成员不读 `autostart_services`。

### 容器间通信

使用 `NetworkAlias` 提供 DNS 别名，让其他容器通过短名称访问：

```ini
# 数据库容器 - 需要被其他容器访问，提供短别名
NetworkAlias=postgres

# Web 容器 - 只访问其他服务，无需 alias
```

### 基础服务依赖（Postgres / S3）

**有依赖就必须显式声明**。判断依据是环境变量中是否出现对应连接信息：

- Postgres：`PGHOST=postgres`、`PG_HOST=postgres`、`POSTGRES_USER=...`、`POSTGRES_DB=...`、`POSTGRES_PASSWORD=...`、
  `POSTGRES_PORT=5432`、`DATABASE_URL=postgresql://...@postgres:5432/...`
- S3/Silo：`AWS_S3_ENDPOINT_URL=http://silo:9000`、`LOCAL_MINIO_URL=http://silo:9000`、
  `AWS_ENDPOINT_URL=...silo...`、`S3_ENDPOINT=...silo...`、`MINIO_ENDPOINT=...silo...`、`AWS_REGION=us-east-1`

当容器配置包含上述变量时，必须在 `[Unit]` 中显式添加依赖：

```ini
Requires=postgres.service
After=postgres.service

Requires=silo.service <stack>-s3-init.service
After=silo.service <stack>-s3-init.service
```

`silo.container` 与 `postgres.container` 都配置了 `Notify=healthy`，所以 `After=<dep>.service` 即代表依赖已可服务，依赖方不需要自己探测就绪（见「依赖就绪门禁」）。`<stack>-s3-init.service` 负责该栈的 bucket 与凭据（见「S3 桶与凭据初始化」）。

**消费数据库的 unit 都要自己写 `postgres.service`，不要依赖 `initdb`/`migrate` 的传递依赖。** `langfuse-web`、`langfuse-worker`、`superset`、`superset-init` 这类单元不能只靠 `Requires=<service>-initdb.service` 间接依赖到 postgres：一旦 `initdb` 环节被调整，这条边会静默消失。S3 消费端同理：显式写 `silo.service`，并单独写该栈的 `<stack>-s3-init.service`。

### 依赖就绪门禁

`After=<dep>.service` 只保证依赖单元的 unit 处于 active。Podman 默认 sdnotify 在 conmon 拉起容器进程后就发 `READY=1`，所以它**不代表依赖服务已经能接受连接**。

**默认做法：让被依赖服务自己声明就绪。** 给被依赖的 Quadlet 容器配健康检查，并用 `Notify=healthy` 把 `READY=1` 推迟到健康检查首次通过：

```ini
# 被依赖服务，例如 postgres.container
[Container]
HealthCmd=pg_isready -h 127.0.0.1 -U postgres -d postgres
Notify=healthy
```

依赖方只留依赖即可：

```ini
[Unit]
Requires=postgres.service
After=postgres.service
```

> [!IMPORTANT]
> `Notify=healthy` 依赖 `HealthCmd=`，且健康检查必须探测容器真正对外服务的通道。`pg_isready` 不带 `-h` 时走 Unix socket，会在 docker-library/postgres 首次初始化的“仅 socket 临时服务”阶段误报健康（TCP 还没监听），依赖方照样 `connection refused`；因此这里显式用 `-h 127.0.0.1`。

> [!WARNING]
> `HealthCmd=` 的值如果**以双引号结尾**（如 `node -e "..."`、`python3 -c "..."`），Quadlet（podman 5.4）生成 `--health-cmd` 时会丢掉最后那个 `"`，容器内报 `Syntax error: Unterminated quoted string`，健康检查永远失败，`Notify=healthy` 的单元因此卡在 activating。在该值结尾的引号后追加 `|| exit 1`（与引号之间用空格分隔），让值不以引号结尾即可规避（语义不变）。需要内联脚本时优先用这种写法，而不是改成单引号包整体。
>
> 另外，健康检查只能用**容器镜像里已有的**工具：例如 `risingwavelabs/risingwave` 没有 `psql` / `pg_isready`，但有 `python3`。

> [!IMPORTANT]
> 启用 `Notify=healthy` 后，systemd 的 `TimeoutStartSec`（默认 90s）要覆盖「拉镜像 + 首次 initdb + `HealthStartPeriod`」。冷启动明显变慢或超时的服务，在 `[Service]` 显式提高（例如 `TimeoutStartSec=5min`）。

> [!NOTE]
> `Notify=healthy` 只影响**首次** `READY=1`：后续变成 unhealthy 不会停容器（`HealthOnFailure=` 默认 `none`），也不会重新门禁。`Restart=always` 的依赖服务每次重新激活（手工 restart、崩溃后自动重启）都会再走一次门禁；依赖方保持 active 时重启则不会等待。

### S3 桶与凭据初始化

对象存储需要「建 bucket + 建用户 + 授权」才能用，用 oneshot 单元表达，消费端依赖它。具体实现见 [`docs/silo.md`](silo.md)。

- **每个栈一个 init 单元**，不要集中成一个 bootstrap：集中式单元会引用所有栈的 secret，只启用部分栈时必然启动失败。
- **不要用 `|| true` 之类静默放行**：初始化失败就应该让单元失败，消费端才不会带着坏凭据启动。用 `Restart=on-failure` + 幂等命令重试。
- **初始化逻辑放进脚本文件**（只读挂载 + `Entrypoint=/bin/sh`），不要内联 `Exec=-c "..."`：secret 插值会同时穿过 Quadlet 与 systemd 两层引号。
- **init 单元加入本栈子网即可**，`silo` 由本服务 package 的 `silo.container.d/<service>.conf` 加入同一子网（地址写 `http://silo:9000`，不要写 `localhost`）。
- **init 成功不能代替就绪门禁**：消费端仍然需要 `After=silo.service`。

**Fallback：被依赖服务无法暴露 readiness（例如没有可用的协议探针）时**，才在依赖方加带重试的 gate：

```ini
[Service]
Type=oneshot
RemainAfterExit=yes
Restart=on-failure
RestartSec=2s
ExecStartPre=/bin/sh -c 'for i in $(seq 1 30); do podman healthcheck run systemd-postgres && exit 0; sleep 2; done; exit 1'
```

> [!WARNING]
> 不要写一次性的 `ExecStartPre=/usr/bin/podman healthcheck run systemd-postgres`。`podman healthcheck run` 在容器处于 `starting`（含 `HealthStartPeriod`）期间必然返回非 0，一次性 gate 在冷启动时必失败；配合 `Requires=<dep>.service` 还会把依赖方一起打成 `dependency` 失败且**不再重试**，而 `<service>.target` 依然显示 `Reached`（退出码 0），故障完全静默。

> [!WARNING]
> gate 必须有次数上限并显式 `exit 1`，否则 oneshot 会无限挂起，`systemctl --user start <service>.target` 一起卡住。

参考：

- <https://hub.docker.com/_/postgres>
- <https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-envvars.html>
- <https://docs.aws.amazon.com/sdkref/latest/guide/feature-endpoints.html>

## Volume 规范

### 默认不创建 log volume

容器日志输出到 stdout/stderr，由 Podman journald 驱动统一管理。

- 查看日志：`journalctl --user -u <service> -f` 或使用 Dozzle Web UI
- 日志持久化、轮转由 systemd-journald 处理

```ini
# ❌ 不推荐 - 日志不需要持久化
Volume=xxx-logs.volume:/var/log/xxx

# ✅ 正确 - 只持久化数据
Volume=xxx-data.volume:/var/lib/xxx
```

**例外情况**（需要单独 log volume）：

1. 日志内容与 stdout 不同（如应用写入特定格式的审计日志）
1. 日志量极大且需要独立管理（如数据库查询日志）
1. 第三方工具需要读取日志文件（如日志分析器）

若无上述情况，**禁止创建 log volume**，避免数据重复和磁盘浪费。

### 宿主 bind 源目录必须预先创建

`Volume=%D/xxx:/path` 这类 bind mount 的宿主源不存在时，podman 以 125 退出（`statfs ...: no such file or directory`），Quadlet 不会自动创建。用 `ExecStartPre` 兜底：

```ini
[Service]
ExecStartPre=/usr/bin/mkdir -p %D/xxx
```

specifier：`%E` = `~/.config`，`%D` = `~/.local/share`，`%C` = `~/.cache`，`%S` = `~/.local/state`。

> [!NOTE]
> 只对由容器写入的数据目录这样做。由 dotter 部署的配置文件/目录（如 `%E/garage/garage.toml`）和用户自行提供的文件（如 `%h/.netrc`、Traefik 证书目录）不要 `mkdir`，缺失应当直接失败。

### 镜像匿名卷的持久化

镜像声明但未被显式挂载覆盖的 `VOLUME` 默认生成匿名卷；Quadlet 服务重启重建容器时，旧匿名卷随 `--rm` 删除。

- 判断：先用 `podman inspect <容器> --format '{{json .Mounts}}'` 找到挂到目标路径的卷，再运行 `podman volume inspect <卷名> --format '{{.Anonymous}}'`；不要用重启验证，重启会先把旧卷删掉。
- 修复：为应用实际写入的子目录显式配 `Volume=`（bind 或命名卷）；只有 bind 的宿主数据目录需按[上一节](#%E5%AE%BF%E4%B8%BB-bind-%E6%BA%90%E7%9B%AE%E5%BD%95%E5%BF%85%E9%A1%BB%E9%A2%84%E5%85%88%E5%88%9B%E5%BB%BA)用 `ExecStartPre` 预建，把旧匿名卷里的数据搬过去再重启服务。

### 企业 MITM 代理：复用宿主 CA bundle

容器不信任公司代理重签用的根证书时会拒绝 HTTPS（精简镜像典型报 `self-signed certificate in certificate chain`）。可挂载宿主已更新的 CA bundle，前提是两端路径存在、且应用读取该信任库。

只有公司代理后的主机需要它，所以挂载不写进 unit，而是放在 `quadlet-common/corporate-ca/<service>.container.d/10-corporate-ca.conf`，整个目录仅在共享变量 `corporate_ca` 为真时部署（默认 `false`）。公司主机在 `.dotter/local.toml` 的 `[variables]` 里写 `corporate_ca = true`。新服务需要时只加这一个文件：

```ini
[Container]
Volume=/etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro
```

- 例子里的 `:ro` 只能防写，不决定 SELinux 读取权限；宿主启用 SELinux 时需另行确认容器能读到该文件。不要加 `,Z`：它会重标记宿主的系统证书，多个容器共用时还会互相抢占标签。
- 单文件 bind 会固定在 inode 上；`update-ca-certificates` 替换文件后，运行中的容器仍看到旧内容，需要重启容器。
- 不要为此改宿主全局环境（会污染其他 CLI）。路径覆盖只对目标容器设置，且要用该运行时认可的变量：`SSL_CERT_FILE`、Node 的 `NODE_EXTRA_CA_CERTS` 等；运行时本来就读默认路径时不需要设。

### 非 root 镜像的卷权限映射（UserNS）

镜像以非 root UID 运行且该 UID 与宿主用户 UID 不同（如 Magpie UID `65532`、Nowledge Mem UID `10001`）时，裸 `UserNS=keep-id` 只映射宿主当前 UID，容器进程无权写挂载卷。需显式映射目标 UID/GID：

```ini
UserNS=keep-id:uid=10001,gid=10001
```

镜像 UID 与宿主用户 UID 相同（本机为 `1000`，如 Basalt、DeepSeek Harness、Suwayomi）时可只用 `UserNS=keep-id`。

## Label 规范

### 特殊字符必须加引号

```ini
# ❌ 错误 - 特殊字符后的内容会被截断
Label=traefik.http.routers.xxx.rule=Host(`a.com`) && PathPrefix(`/path`)

# ✅ 正确 - 双引号保护完整值
Label=traefik.http.routers.xxx.rule="Host(`a.com`) && PathPrefix(`/path`)"
```

## 非 HTTP 端口通过 Traefik 代理（OTLP / 专用协议）

当服务暴露非标准 HTTP(S) 端口（如 OTLP、gRPC、SSH、纯 API 等——只要不是浏览器访问的 UI 服务）时，不要用 `PublishPort` 直接绑主机端口，也不要分配独立域名。那样绕过 Traefik，无法按域名路由，也无法与其他服务复用端口。

两类做法：

1. **协议不同（OTLP、gRPC、SSH 等）** → 自定义 EntryPoint，见下方模式
1. **HTTP API 但无 UI**（如 GraphQL API）→ 不暴露独立域名，通过主服务的路径前缀路由

> [!NOTE]
> 浏览器端直调的 API（如 Omnivore 的 `omnivore-api`）仍需独立域名，不在上述第 2 条范畴。

### 模式：自定义 EntryPoint + 路由

这是按需启用的通用模式。下方以 Phoenix OTLP HTTP（Traefik 对外监听 `4318`，转发到容器内 `6006`）为例展示配置方法。

#### 1. 在 Traefik 添加 EntryPoint

`traefik/traefik/traefik.toml`：

```toml
[entryPoints.otlp-http]
address = ":4318"
```

#### 2. 创建 systemd socket unit

`traefik/systemd/user/otlp-http.socket`：

```ini
[Socket]
ListenStream=4318
FileDescriptorName=otlp-http
Service=traefik.service

[Install]
WantedBy=sockets.target
```

#### 3. 在 Traefik 容器声明 socket 依赖

`traefik/containers/systemd/traefik.container`：

```ini
[Unit]
After=http.socket https.socket otlp-http.socket podman.socket
Requires=http.socket https.socket otlp-http.socket podman.socket

[Service]
Sockets=http.socket https.socket otlp-http.socket
```

#### 4. 在业务容器添加 Traefik 路由 labels

```ini
# OTLP HTTP — 走自定义 entrypoint
Label=traefik.http.routers.phoenix-otlp.entrypoints=otlp-http
Label=traefik.http.routers.phoenix-otlp.rule=Host(`phoenix.{{domain}}`)
Label=traefik.http.routers.phoenix-otlp.service=phoenix-otlp
Label=traefik.http.services.phoenix-otlp.loadbalancer.server.port=6006
```

> [!IMPORTANT]
> 当同一容器有多个 Traefik service 时（如 Phoenix 同时有 UI 的 `phoenix` 和 OTLP 的 `phoenix-otlp`），**每个 router 必须显式指定 `service` label**，否则 Traefik 无法自动关联，router 会被忽略。

### 对比：不要用 PublishPort

```ini
# ❌ 绕过 Traefik，无法按域名路由，端口冲突风险
PublishPort=4318:4318

# ✅ 通过 Traefik entrypoint 代理，支持域名路由和端口复用
Label=traefik.http.routers.xxx-otlp.entrypoints=otlp-http
Label=traefik.http.routers.xxx-otlp.rule=Host(`xxx.{{domain}}`)
Label=traefik.http.routers.xxx-otlp.service=xxx-otlp
Label=traefik.http.services.xxx-otlp.loadbalancer.server.port=4318
```

## 参考命令

| 主题                               | 命令                                                      |
| ---------------------------------- | --------------------------------------------------------- |
| Quadlet 参数                       | `man podman-systemd.unit`                                 |
| systemd 单元（specifiers、依赖等） | `man systemd.unit`                                        |
| `network-online.target` 语义       | `man systemd.special`                                     |
| NetworkManager 在线判定            | `man nm-online`, `man NetworkManager-wait-online.service` |
