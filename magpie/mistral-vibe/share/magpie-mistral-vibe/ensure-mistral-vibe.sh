#!/usr/bin/env bash
#
# ensure-mistral-vibe.sh — 在 Magpie 的持久卷里准备 Mistral Vibe。
#
# 由 magpie-mistral-vibe.service（oneshot）执行；整个目录仅当 Dotter 变量
# magpie.install_mistral_vibe 为 true 时才部署（见 docs/magpie.md）。
#
# 为什么装在卷里而不是镜像里：上游镜像自带 uv 0.13.x 和 Python 3.14（UV_PYTHON=3.14），
# 却没有 Mistral Vibe；magpie 只提供 `magpie claude-code install`，不会替我们装 Vibe。
# 所以只能把 Vibe 装进命名卷 /config：卷还在就一直可用，卷为空或被删（首次部署、
# `podman volume rm`）就得重装一次——本脚本就是补这一步。
#
# 幂等：已安装时只尝试升级一次，失败就保留现有版本，不阻断 magpie 启动；
# 未安装又装不上则以非零码退出（unit 记为 failed），便于 `systemctl --user status` 发现。

set -euo pipefail

log() { printf '[magpie-mistral-vibe] %s\n' "$*"; }

image="${MAGPIE_IMAGE:-ghcr.io/yetone/magpie:latest}"
volume="${MAGPIE_VOLUME:-systemd-magpie-data}"
python="${MAGPIE_TOOL_PYTHON:-3.14}"
budget="${MAGPIE_TOOL_TIMEOUT:-900}"
tool="mistral-vibe"

deadline=$((SECONDS + budget))

# 每次 podman run 只用剩余预算，避免首次安装和升级检查叠加后超出总预算。
remaining() {
  local left=$((deadline - SECONDS))
  (( left > 0 )) || { log "已超出 ${budget}s 预算，放弃"; exit 1; }
  printf '%s' "$left"
}

# user/userns 映射与 magpie.container 一致，装出来的文件才和 magpie 自己写入的
# 卷内文件同属容器内 nonroot(65532)。CA bundle 也和容器一样从宿主机只读挂入：
# 公司 MITM 代理下容器里没有公司根证书。
in_volume() {
  timeout "$(remaining)" podman run --rm \
    --user 65532:65532 \
    --userns keep-id:uid=65532,gid=65532 \
    -v "${volume}:/config" \
    -v /etc/ssl/certs/ca-certificates.crt:/etc/ssl/certs/ca-certificates.crt:ro \
    --entrypoint /bin/sh \
    "$image" -c "$1"
}

if in_volume "uv tool list 2>/dev/null | grep -q '^${tool} '"; then
  log "${tool} 已安装，尝试升级"
  if in_volume "uv tool install --upgrade --python ${python} ${tool}"; then
    log "${tool} 升级完成"
  else
    log "${tool} 升级失败，保留卷内现有版本"
  fi
else
  log "${tool} 未安装，开始安装（首次要下载，约 1 分钟）"
  in_volume "uv tool install --python ${python} ${tool}"
  log "${tool} 安装完成"
fi

in_volume "uv tool list"
