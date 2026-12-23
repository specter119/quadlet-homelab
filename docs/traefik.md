# Traefik 配置指南

## 冷启动配置

### 低端口绑定

Rootless Podman 默认无法绑定 80/443 端口。配置 sysctl 允许非特权用户绑定低端口：

```bash
sudo tee /etc/sysctl.d/99-unprivileged-ports.conf << 'EOF'
net.ipv4.ip_unprivileged_port_start=80
EOF

sudo sysctl --system  # 立即生效
```

验证：

```bash
sysctl net.ipv4.ip_unprivileged_port_start
# 输出应为 80
```

> [!TIP]
> **WSL 用户**：也可通过 `wsl --shutdown` 重启 WSL 使配置生效。

### SSL 证书初始化

证书有两条路线：

- **稳定使用**：用 [mkcert](https://github.com/FiloSottile/mkcert) 在浏览器所在 host 上安装本地 Root CA，再签发 `*.{{domain}}` 的 server cert。
- **快速尝试**：用 `certs-maker` 直接生成自签 wildcard 证书，适合先跑通服务，但 Firefox/Chrome 的信任行为需要单独验证。

> 详细差异和 Windows/Linux 分支见 [docs/browser-trust.md](browser-trust.md)。

稳定方案的最小流程：

1. **浏览器所在 host：安装本地 Root CA**

   ```powershell
   mkcert -install
   ```

1. **浏览器所在 host：签发 wildcard server cert**

   ```bash
   mkcert worklab.com "*.worklab.com"
   ```

   > [!NOTE]
   > `mkcert` 默认输出文件名可能是 `worklab.com+1.pem` 和 `worklab.com+1-key.pem`。这里的 `+1` 仅表示证书里额外包含 1 个名称（例如 `*.worklab.com`），不是旧文件残留或命名冲突。

1. **Traefik 所在 Linux/WSL：放置 leaf cert/key**

   将生成的 server cert/key 放到：

   - `~/.local/state/traefik/ssl/<domain>.pem.crt`
   - `~/.local/state/traefik/ssl/<domain>.pem.key`

   例如当前 `domain = "worklab.com"` 时，Traefik 读取：

   - `~/.local/state/traefik/ssl/worklab.com.pem.crt`
   - `~/.local/state/traefik/ssl/worklab.com.pem.key`

1. **Linux/WSL：重启 Traefik**

   ```bash
   systemctl --user restart traefik.service
   ```

1. **验证**

   ```bash
   openssl s_client -connect 127.0.0.1:443 -servername dozzle.worklab.com -showcerts </dev/null 2>/dev/null \
     | openssl x509 -noout -subject -issuer -dates -ext subjectAltName -ext basicConstraints
   ```

   预期结果：

   - `issuer` 是 `mkcert development CA`
   - `subjectAltName` 包含 `worklab.com` 和 `*.worklab.com`
   - leaf cert 是服务端证书，不是旧快速方案里的 `CA:TRUE` 自签站点证书

> [!NOTE]
> Firefox 若仍不信任，Windows 检查 `about:config` 中的 `security.enterprise_roots.enabled`，Linux 先确认 `certutil` 存在。Chrome 若只有某个站点仍显示 Not secure，优先清理该站点的 site data / service worker / socket cache。

## 域名解析配置

配置一次后自动解析所有子域名，新增服务无需手动添加条目。

- **本机访问**：按本节配置即可，本节不依赖 Tailscale
- **远程访问**：在本节基础上，额外配置 [Tailscale](tailscale.md)；叠加 Tailscale 不修改本节的任何文件

### 外部服务的回连（Webhook / OAuth callback）

本机没有公网入口，也不承担对外可达职责：

- `worklab.com` 在公网是指向第三方的通配记录，外部服务无法寻址到本机
- 这套 homelab 仅供个人及 tailnet 访问，不对外暴露入站端口

因此，需要外部主动回调的集成（GitLab Webhook、OAuth 重定向等）现阶段不做；涉及集成的场景改为由本机主动拉取。

### Linux：NetworkManager + systemd-resolved + dnsmasq

#### 为什么需要这套组合

目标是让本机能解析 `*.homelab.com`，并把宿主机的本地 DNS 分流与容器网络 DNS 分开处理：

- **问题**：如果把容器 DNS 指向宿主机的 `127.0.0.1` 或 `127.0.0.53`，容器网络内的回环地址无法代表宿主机解析器
- **方案**：systemd-resolved 做本机 DNS 分流
  - 默认域名 → 上游 DNS（由 NetworkManager 提供）
  - `homelab.com` → 127.0.0.1（dnsmasq）

结果：主机可解析 `homelab.com`；容器网络的 DNS 由对应的 Podman 网络配置负责，见 [quadlet.md](quadlet.md#%E7%BD%91%E7%BB%9C%E6%9E%B6%E6%9E%84)。

#### 1. NetworkManager 使用 systemd-resolved

```bash
sudo tee /etc/NetworkManager/conf.d/dns.conf > /dev/null << 'EOF'
[main]
dns=systemd-resolved
EOF

sudo systemctl enable --now systemd-resolved

# /etc/resolv.conf 交给 systemd-resolved 独占（stub 127.0.0.53）
sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
sudo systemctl restart NetworkManager
```

> [!NOTE]
> Arch 的 NetworkManager 默认 `rc-manager=symlink`：`/etc/resolv.conf` 是普通文件时 NM 会自己写它，是 symlink 时就不再碰。改成指向 resolved stub 的 symlink 后，只有 resolved 负责 `/etc/resolv.conf`。

> [!WARNING]
> 不要使用 NetworkManager 的 dnsmasq 插件（会导致容器 DNS 指向 127.0.0.1）。

#### 2. 配置 dnsmasq

```bash
# 写入 homelab 域名配置
sudo tee /etc/dnsmasq.d/homelab.conf > /dev/null << 'EOF'
listen-address=127.0.0.1
bind-interfaces
address=/.homelab.com/127.0.0.1
EOF

# 写入初始上游 DNS（防止冷启动时 dnsmasq 读 /etc/resolv.conf 指向 127.0.0.53 形成回环）
sudo tee /etc/dnsmasq.d/upstream.conf > /dev/null << 'EOF'
no-resolv
server=1.1.1.1
EOF

# 启动 dnsmasq
sudo systemctl enable --now dnsmasq
```

> [!TIP]
> `/etc/dnsmasq.d/*.conf` 可能默认未启用，需要在 `/etc/dnsmasq.conf` 里开启 `conf-dir`。

> [!NOTE]
> `upstream.conf` 会在步骤 3 的 dispatcher 脚本触发后被动态覆盖为实际的上游 DNS。这里先写入一个安全的默认值，确保 dnsmasq 在 dispatcher 触发前不会回环。

#### 3. 上游 DNS（动态写入）

通过 NetworkManager dispatcher 自动获取上游 DNS：

```bash
sudo tee /etc/NetworkManager/dispatcher.d/60-dnsmasq-upstream > /dev/null << 'EOF'
#!/usr/bin/env bash
set -euo pipefail

STATE=${2:-}
case "$STATE" in
  up|down|dhcp4-change|dns-change|connectivity-change) ;;
  *) exit 0 ;;
esac

# Re-evaluate the current IPv4 main-table default route instead of trusting
# the interface that emitted this event (which may be a TUN or bridge).
UPLINK=$(
  ip -4 route show table main default |
    awk 'NR == 1 {
      for (i = 1; i <= NF; i++) {
        if ($i == "dev") {
          print $(i + 1)
          exit
        }
      }
    }'
)

DNS=""
if [[ -n "$UPLINK" ]]; then
  TYPE=$(nmcli -g GENERAL.TYPE device show "$UPLINK" 2>/dev/null || true)
  case "$TYPE" in
    ethernet|wifi)
      DNS=$(
        nmcli -g IP4.DNS device show "$UPLINK" 2>/dev/null |
          awk 'NF && $0 != "--" { print; exit }' || true
      )
      ;;
  esac
fi

CONF=/etc/dnsmasq.d/upstream.conf
TMP=$(mktemp "${CONF}.XXXXXX")
trap 'rm -f "$TMP"' EXIT

{
  printf 'no-resolv\n'
  if [[ -n "$DNS" && "$DNS" != "1.1.1.1" ]]; then
    printf 'server=%s\n' "$DNS"
  fi
  printf 'server=1.1.1.1\n'
} >"$TMP"
chmod 0644 "$TMP"

# Repeated events with the same effective upstream are a no-op.
if cmp -s "$TMP" "$CONF"; then
  exit 0
fi

# Replace atomically, then restart only after an effective config change.
mv -f "$TMP" "$CONF"
trap - EXIT
systemctl restart --no-block dnsmasq
EOF

sudo chmod +x /etc/NetworkManager/dispatcher.d/60-dnsmasq-upstream
sudo bash -n /etc/NetworkManager/dispatcher.d/60-dnsmasq-upstream
sudo /etc/NetworkManager/dispatcher.d/60-dnsmasq-upstream enp1s0 up
```

该脚本每次只根据当前 IPv4 main-table 默认路由选择上游，而不信任触发事件的接口；只有 Ethernet/Wi-Fi 上联的有效 `IP4.DNS` 会被采用，否则只保留 `1.1.1.1` fallback。配置未变化时不写文件、不重启；变化时先同目录原子替换，再异步重启 dnsmasq。NetworkManager 的常规 `dispatcher.d` 脚本按序执行，因此这里不另加 `flock`。

> [!NOTE]
> 此脚本按 IPv4 main table 的第一条默认路由工作，适用于当前 `enp1s0` 上联；IPv6-only、multipath 或特殊策略路由环境需要相应调整。只读取 `IP4.DNS`，因此不监听 `dhcp6-change`。

> [!WARNING]
> 不要把 upstream 指向 `127.0.0.53`（systemd-resolved stub），否则会形成回环。

#### 4. 配置 split DNS

让 systemd-resolved 把 `homelab.com` 查询转发到 dnsmasq（127.0.0.1）。使用 resolved 的 drop-in 配置，将 `~homelab.com` 设为全局 routing domain：

```bash
sudo install -d /etc/systemd/resolved.conf.d
sudo tee /etc/systemd/resolved.conf.d/homelab.conf > /dev/null << 'EOF'
[Resolve]
DNS=127.0.0.1
Domains=~homelab.com
EOF

sudo systemctl restart systemd-resolved
```

> [!NOTE]
> `Domains=~homelab.com` 中的 `~` 前缀表示 routing domain：只有 `*.homelab.com` 查询会转发到 `DNS=127.0.0.1`（dnsmasq），其他域名走默认链路的 DNS 服务器。静态配置不会被 D-Bus 客户端覆盖，比 `resolvectl` 运行时状态更稳定。

#### 5. 验证

```bash
# 检查 dnsmasq 监听
ss -u -lpn | rg ':53'
# 应看到 127.0.0.1:53

# 检查 split DNS 配置
resolvectl status | head -10
# Global 部分应有 DNS Servers: 127.0.0.1 和 DNS Domain: ~homelab.com

# 测试解析
dig dozzle.homelab.com +short
# 应返回 127.0.0.1

# 测试 HTTP 访问
curl -k https://dozzle.homelab.com
```

### WSL：NRPT + dnsmasq

目标：Windows 只把 `*.homelab.com` 的解析转发到 WSL 内的 dnsmasq，不改动系统默认 DNS，也不影响 WSL 自己的上网解析。

#### 拓扑

```mermaid
flowchart LR
    browser["Windows browser / app"]
    nrpt["Windows NRPT\n.homelab.com only"]
    win_dns["Windows normal DNS\nother domains"]
    dnsmasq["WSL dnsmasq\nlisten: WSL_IP:53"]
    traefik["WSL Traefik\n:80 / :443"]
    svc["Podman service\nsystemd-* container"]

    browser -->|"*.homelab.com query"| nrpt
    nrpt -->|"DNS to WSL_IP:53"| dnsmasq
    dnsmasq -->|"A/AAAA = WSL_IP"| browser
    browser -->|"HTTPS Host: service.homelab.com"| traefik
    traefik -->|"container labels"| svc

    browser -.->|"other domains"| win_dns
```

这一路径只让 Windows 端把 `*.homelab.com` 交给 WSL 内的 dnsmasq。WSL 自己的默认上网 DNS 不由这套 NRPT 规则接管。

1. **安装 dnsmasq**（根据 WSL 发行版选择）：

   ```bash
   # Debian/Ubuntu
   sudo apt-get update && sudo apt-get install -y dnsmasq
   # Arch Linux
   sudo pacman -S dnsmasq
   ```

1. **启用 dnsmasq 配置目录**（Arch Linux 默认未启用）：

   ```bash
   # 检查 conf-dir 是否启用
   grep "^conf-dir" /etc/dnsmasq.conf

   # 如果没有输出，取消注释
   sudo sed -i 's/^#conf-dir=\/etc\/dnsmasq.d\/,\*\.conf$/conf-dir=\/etc\/dnsmasq.d\/,*.conf/' /etc/dnsmasq.conf
   ```

1. **获取 WSL IP**（记为 `<WSL_IP>`）：

   ```bash
   ip -4 -o addr show dev eth0 | awk '{print $4}' | cut -d/ -f1 | head -n1
   ```

1. **写入 dnsmasq 配置**（将 `<WSL_IP>` 替换为上一步取到的实际 IP）：

   ```bash
   sudo tee /etc/dnsmasq.d/homelab.conf > /dev/null << 'EOF'
   bind-interfaces
   listen-address=<WSL_IP>
   no-resolv
   domain-needed
   bogus-priv
   local=/homelab.com/
   address=/.homelab.com/<WSL_IP>
   EOF

   sudo systemctl enable --now dnsmasq
   ```

   > [!WARNING]
   > 不要加 `interface=eth0`，只用 `listen-address` 即可。加了会导致 dnsmasq 尝试绑定 WSL 内置 DNS 地址（10.255.255.254）而失败。

1. **Windows 管理员 PowerShell 添加 NRPT 规则**：

   ```powershell
   Add-DnsClientNrptRule -Namespace ".homelab.com" -NameServers "<WSL_IP>"
   ipconfig /flushdns
   ```

1. **验证**：

   ```powershell
   Resolve-DnsName dozzle.homelab.com
   # 应返回 <WSL_IP>
   ```

   如需移除 NRPT 规则：

   ```powershell
   Get-DnsClientNrptRule | Where-Object { $_.Namespace -contains ".homelab.com" } | Remove-DnsClientNrptRule -Force
   ```

   > [!NOTE]
   >
   > - NRPT 仅影响系统 DNS 解析器。若浏览器启用了 DoH，请改为系统解析器或关闭 DoH。
   > - 若 WSL IP 变化，需要重新添加 NRPT 规则。

## 架构设计

```
┌─────────────────────────────────────────────────────────────┐
│                        Traefik                              │
├─────────────────────────────────────────────────────────────┤
│  HTTP EntryPoints                                            │
│  ├── http (:80)   → 重定向到 https                           │
│  └── https (:443) → 业务服务                                 │
├─────────────────────────────────────────────────────────────┤
│  File Provider (middlewares.toml)                           │
│  ├── 共享中间件: compress, redir-https                       │
│  └── Dashboard 路由 → api@internal                          │
├─────────────────────────────────────────────────────────────┤
│  Docker Provider (container labels)                         │
│  ├── dozzle      → dozzle.{{domain}}                        │
│  ├── silverbullet → silverbullet.{{domain}}                 │
│  └── <service>   → <service>.{{domain}}                     │
└─────────────────────────────────────────────────────────────┘
```

> [!NOTE]
> `{{domain}}` 是 dotter 模板变量，可在 `.dotter/local.toml` 设置，例如 `homelab.com`。

**设计原则**：

- Traefik Dashboard: 使用 File Provider 定义路由
- 其他服务: 使用 Container Labels，配置与服务绑定，易于管理
- 共享中间件: 定义在 File Provider，通过 `@file` 后缀引用
- Label 与路由写法: 见 [docs/quadlet.md](quadlet.md#%E5%8D%95%E5%AE%B9%E5%99%A8%E6%9C%8D%E5%8A%A1%E6%A8%A1%E6%9D%BF)

## API 和 Dashboard 配置

根据[官方文档](https://doc.traefik.io/traefik/operations/dashboard/)：

- `[api]` 启用 API，`dashboard` 默认为 `true`
- `insecure = true` 会自动创建 `traefik` entrypoint 监听 `:8080`
- 生产环境不用 `insecure`，通过 file provider 路由到 `api@internal`

```toml
# traefik.toml
[api]  # dashboard 默认启用

# middlewares.toml
[http.routers.traefik-dashboard]
  rule = "Host(`traefik.{{domain}}`)"
  entrypoints = ["https"]
  service = "api@internal"
  middlewares = ["homelab-internal", "compress"]
  [http.routers.traefik-dashboard.tls]
```

## 共享中间件

定义在 `traefik/middlewares.toml`：

```toml
[http.middlewares]
  # Compression (zstd preferred, gzip fallback)
  [http.middlewares.compress.compress]
    encodings = ["zstd", "gzip"]

  [http.middlewares.redir-https.redirectScheme]
    scheme = "https"
    permanent = false

  # Access policy for services intended for the homelab network.
  [http.middlewares.homelab-internal.ipAllowList]
    sourceRange = [
{{#each traefik.trusted_source_ranges}}
      "{{this}}",
{{/each}}
    ]
```

`homelab-internal` 是共享的入站访问策略，不是所有服务的全局默认值。需要限制为
本机 LAN / Tailscale 的 HTTPS router 显式引用 `homelab-internal@file`；需要公开访问
的服务不能把它当作身份认证，应使用服务自身认证或单独的认证 middleware。

网段变量属于 `traefik` package：`.dotter/global.toml` 放常用 LAN 默认值，
`.dotter/local.toml` 如果定义，则显式写出本机最终范围。由于数组变量是完整替换而
不是隐式追加，local 应保留至少一个 global 范围并增加至少一个 local-only 范围；
local 未定义时直接继承 global。`pre_deploy` 会对此发出非阻断 warning。

## 服务 Labels 模板

> 完整的 Quadlet 服务模板（包含 Labels）详见 [docs/quadlet.md](quadlet.md#%E5%8D%95%E5%AE%B9%E5%99%A8%E6%9C%8D%E5%8A%A1%E6%A8%A1%E6%9D%BF)

## 单容器多服务配置

当一个容器运行多个服务（如 Web UI + API），需要为每个服务配置独立的 router 和 service：

```container
# Web UI (主入口)
Label=traefik.http.routers.myservice-web-https.rule=Host(`myservice.{{domain}}`)
Label=traefik.http.routers.myservice-web-https.service=myservice-web@docker
Label=traefik.http.services.myservice-web.loadbalancer.server.port=8000

# API (子域名)
Label=traefik.http.routers.myservice-api-https.rule=Host(`api.myservice.{{domain}}`)
Label=traefik.http.routers.myservice-api-https.service=myservice-api@docker
Label=traefik.http.services.myservice-api.loadbalancer.server.port=8888
```

> [!IMPORTANT]
> 必须显式指定 `service=xxx@docker`，否则 Traefik 无法自动关联 router 和 service，报错：
> `Router xxx cannot be linked automatically with multiple Services`

**配置要点**：

1. 每个服务定义独立的 `traefik.http.services.<name>.loadbalancer.server.port`
1. 对应的 HTTPS router 必须指定 `service=<name>@docker`
1. HTTP router 使用 `service=noop@internal`（仅做重定向）

## 共享基础设施访问

PostgreSQL 和 Silo 作为共享基础设施，由依赖它们的业务 package 通过 drop-in 加入业务子网，**不经过 Traefik 代理**。

| 服务       | 访问方式        | 说明                 |
| ---------- | --------------- | -------------------- |
| PostgreSQL | `postgres:5432` | 直接通过业务子网访问 |
| Silo S3    | `silo:9000`     | 直接通过业务子网访问 |

详见 [docs/quadlet.md](quadlet.md#%E7%BD%91%E7%BB%9C%E6%9E%B6%E6%9E%84)。

## 宿主机进程路由

并非所有服务都运行在 Podman 容器中。host-native 常驻进程（如 Eta）可以通过 File Provider 接入 Traefik：

- 动态配置放在 package 的 `traefik/*.toml`（例如 `eta/traefik/eta.toml`），由 Dotter 渲染 `{{domain}}` 后映射到 `~/.config/traefik/`
- 上游地址使用 `http://host.containers.internal:8787`：在 rootless Podman 的 `systemd-traefik` 网络中，该名称解析到 pasta 网关 `169.254.1.2`
- 宿主进程必须监听非回环地址（如 `0.0.0.0:8787`）；只监听 `127.0.0.1` 时，容器内连接会被拒绝
- 监听非回环地址会启用 Eta 的 token gate（`~/.eta/access-token`，权限 `0600`），这是预期行为
- 反向代理下需给 `eta-host` 传 `--allow-origin https://eta.{{domain}}`，否则 `/ws` 与 `/machines/connect` 的 WebSocket 升级会因 Origin 不匹配被拒绝；该选项没有对应环境变量，因此在 drop-in 中覆盖 `ExecStart`
- HTTPS router 只挂 `homelab-internal`，不挂 `compress`，避免压缩中间件干扰流式响应与 WebSocket

```ini
# eta/systemd/user/io.eta.host.service.d/traefik.conf
[Service]
ExecStart=
ExecStart=%h/.local/share/eta/host/eta-host --host 0.0.0.0 --allow-origin https://eta.{{domain}}
```

## 参考

> [!IMPORTANT]
> 修改本文档前，先查阅以下官方链接验证配置是否过时。

- [Traefik Documentation](https://doc.traefik.io/traefik/)
- [Traefik Docker Provider](https://doc.traefik.io/traefik/providers/docker/)
- [Traefik File Provider](https://doc.traefik.io/traefik/providers/file/)
- [NetworkManager.conf(5)](https://man.archlinux.org/man/NetworkManager.conf.5.en)
- [NetworkManager-dispatcher(8)](https://man.archlinux.org/man/NetworkManager-dispatcher.8.en)
- [resolved.conf(5)](https://man.archlinux.org/man/resolved.conf.5.en)
- [systemd-resolved(8)](https://man.archlinux.org/man/systemd-resolved.8.en)
- [dnsmasq(8)](https://man.archlinux.org/man/dnsmasq.8.en)
- [NRPT (Name Resolution Policy Table)](<https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-server-2012-r2-and-2012/dn593632(v=ws.11)>)
