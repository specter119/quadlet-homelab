#!/usr/bin/env bash
# Build the three local images: raft-server / raft-web / raft-rw-bootstrap.
#
# Upstream publishes no images (releases are source snapshots only; the build pipeline is private),
# so images must be built locally. Follow the existing deepseek-harness pattern: localhost/<name>:latest
# with Pull=never on the Quadlet side; this script hashes its inputs for idempotent rebuilds.
#
# Apply only **three mechanical changes** to the upstream Dockerfiles, with no fork:
#   1. `RUN corepack enable` -> authenticate with the mounted ~/.npmrc and install the pnpm version
#      declared by packageManager globally
#   2. both `RUN pnpm install --frozen-lockfile` lines (server and web builder) ->
#      mount ~/.npmrc and the CA bundle via --mount=type=secret
#   3. short `FROM <name>:<tag>` -> qualify as `docker.io/library/<name>:<tag>` (see below)
# The script exits if the first two anchors are missing or packageManager cannot be parsed,
# rather than silently producing an image that cannot install dependencies.
#
# Why not corepack:
#   * registry.npmjs.org is unreachable from this host; the internal npm mirror is required
#   * the internal mirror returns 401 for anonymous reads, and npm credentials use keys like
#     `//host/path/:_authToken`, which cannot be injected via environment variables
#   * corepack does not read /root/.npmrc (nor any token env var), so its pnpm download is
#     necessarily anonymous and gets 401
#   npm reads /root/.npmrc, so "install pnpm with npm" is the only path that authenticates
#   without writing the token into image layers or ENV. The cost is pinning prefix explicitly (see below).
#
# CA: the corporate network uses a MITM proxy; the container trust store lacks the company root CA,
# and Node uses its bundled Mozilla store and **does not read the system store**, so
# NODE_EXTRA_CA_CERTS is required. Same approach as magpie.container (reuse the host
# /etc/ssl/certs/ca-certificates.crt), except build time uses a secret mount that never lands in an
# image layer; the runtime mount lives in raft-server.container.
#
# The web image also has two implicit upstream requirements (both hit in practice):
#   * short `FROM nginx:alpine` relies on host shortnames aliases, which this host lacks; this repo
#     always uses fully qualified names
#   * VITE_COMMIT_SHA (or VITE_FRONTEND_RELEASE_ID) is mandatory, otherwise the vite plugin does not emit
#     dist/desktop-manifest.json and the upstream Dockerfile **intentionally** fails its `test -f`
#     (the repo's check-immutable-assets.mjs tolerates the missing file, so the failure surfaces in the last stage)
set -euo pipefail

script_dir="$(dirname -- "$(readlink -f -- "$0")")"

RAFT_SOURCE_REPO="${RAFT_SOURCE_REPO:-https://github.com/botiverse/raft-source.git}"
RAFT_SOURCE_TAG="${RAFT_SOURCE_TAG:-v1.21.23-source.1}"
RAFT_NPMRC="${RAFT_NPMRC:-$HOME/.npmrc}"
RAFT_HOST_CA_BUNDLE="${RAFT_HOST_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
RAFT_WEB_API_URL="${RAFT_WEB_API_URL:?RAFT_WEB_API_URL 必须由 raft-prepare.service 提供（https://raft-api.<domain>）}"

cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/raft"
src_dir="$cache_root/src"
dockerfile_dir="$cache_root/dockerfiles"
marker="$cache_root/build.lockhash"

server_image="localhost/raft-server:latest"
web_image="localhost/raft-web:latest"
rw_bootstrap_image="localhost/raft-rw-bootstrap:latest"

fail() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "[raft-prepare] $*"; }

[[ -f "$RAFT_NPMRC" ]] || fail "找不到 $RAFT_NPMRC；内网 npm 镜像需要认证，没有它无法安装依赖"
if ! grep -q '^registry=' "$RAFT_NPMRC"; then
  echo "[raft-prepare] 警告：$RAFT_NPMRC 没有 registry= 行；若本机无法直连 npmjs，构建会失败" >&2
fi

build_secrets=(--secret "id=raft_npmrc,src=$RAFT_NPMRC")
ca_mount=""
ca_env=""
if [[ -f "$RAFT_HOST_CA_BUNDLE" ]]; then
  ca_mount="--mount=type=secret,id=raft_ca,target=/etc/raft-host-ca.crt"
  ca_env="NODE_EXTRA_CA_CERTS=/etc/raft-host-ca.crt "
  build_secrets+=(--secret "id=raft_ca,src=$RAFT_HOST_CA_BUNDLE")
else
  echo "[raft-prepare] 警告：找不到 $RAFT_HOST_CA_BUNDLE；若本机走 MITM 代理，构建会在拉取外部 tarball（如 cdn.sheetjs.com）时 TLS 失败" >&2
fi

# Sync source before hashing so the hash covers the resolved commit and self-heals when the tag moved
# (or the local clone is stale) instead of silently reusing old images.
log "同步 $RAFT_SOURCE_REPO 的 $RAFT_SOURCE_TAG"
if [[ -d "$src_dir/.git" ]]; then
  # Network may not be up at boot: if the tag exists locally, warn and continue instead of blocking
  # the whole stack on git fetch. The leading + force-allows tag moves; otherwise "self-heal" is just a comment.
  if ! git -C "$src_dir" fetch --quiet --depth 1 origin "+refs/tags/$RAFT_SOURCE_TAG:refs/tags/$RAFT_SOURCE_TAG"; then
    git -C "$src_dir" rev-parse -q --verify "refs/tags/$RAFT_SOURCE_TAG^{commit}" >/dev/null \
      || fail "无法获取 $RAFT_SOURCE_TAG，且本地没有该 tag"
    echo "[raft-prepare] 警告：git fetch 失败，使用本地已有的 $RAFT_SOURCE_TAG" >&2
  fi
  git -C "$src_dir" checkout --quiet --detach "$RAFT_SOURCE_TAG" 2>/dev/null
  # This is our own cache clone; clean untracked files so leftovers from the last build do not pollute the context.
  git -C "$src_dir" clean -qffd
else
  mkdir -p "$(dirname "$src_dir")"
  git clone --quiet --depth 1 --branch "$RAFT_SOURCE_TAG" "$RAFT_SOURCE_REPO" "$src_dir"
fi
commit_sha="$(git -C "$src_dir" rev-parse HEAD)"
log "commit $commit_sha"

# Derive the pnpm version from upstream packageManager instead of hardcoding: follow upstream upgrades
# and make pnpm's manage-package-manager-versions self-management a no-op (versions already match).
pnpm_version="$(python3 - "$src_dir/package.json" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
field = data.get("packageManager", "")
if not field.startswith("pnpm@") or len(field) <= len("pnpm@"):
    raise SystemExit(f"package.json 的 packageManager 不是 pnpm@<version>：{field!r}")
print(field.split("@", 1)[1])
PY
)" || fail "无法从 $src_dir/package.json 解析 pnpm 版本"
log "pnpm $pnpm_version（来自上游 packageManager）"

lockhash() {
  {
    printf 'tag=%s\n' "$RAFT_SOURCE_TAG"
    printf 'commit=%s\n' "$commit_sha"
    printf 'repo=%s\n' "$RAFT_SOURCE_REPO"
    printf 'web_api_url=%s\n' "$RAFT_WEB_API_URL"
    printf 'pnpm=%s\n' "$pnpm_version"
    # Deliberately exclude ~/.npmrc contents: token rotation should not trigger a full rebuild (tokens are build-time only).
    cat "$script_dir/prepare-images.sh" \
      "$script_dir/raft-rw-bootstrap.Containerfile" \
      "$script_dir/prepare-bootstrap-sql.mjs" \
      "$script_dir/risingwave-bootstrap.sh"
  } | sha256sum | cut -d' ' -f1
}

lockhash_now="$(lockhash)"

if podman image exists "$server_image" \
  && podman image exists "$web_image" \
  && podman image exists "$rw_bootstrap_image" \
  && [[ -f "$marker" ]] \
  && [[ "$(cat "$marker")" == "$lockhash_now" ]]; then
  log "镜像已是最新（输入未变），跳过构建"
  exit 0
fi

# Mechanically rewrite the upstream Dockerfiles for the internal mirror, outside the clone
# (to avoid polluting the git worktree and being deleted by the clean above).
mkdir -p "$dockerfile_dir"
python3 - "$src_dir/packages/server/Dockerfile" "$dockerfile_dir/server.Dockerfile" \
  "$src_dir/packages/web/Dockerfile" "$dockerfile_dir/web.Dockerfile" \
  "$pnpm_version" "$ca_mount" "$ca_env" <<'PY'
import re
import sys
from pathlib import Path

server_src, server_dst, web_src, web_dst, pnpm_version, ca_mount, ca_env = sys.argv[1:8]

COREPACK_ANCHOR = "RUN corepack enable"
INSTALL_ANCHOR = "RUN pnpm install --frozen-lockfile"
SECRET_MOUNT = "--mount=type=secret,id=raft_npmrc,target=/root/.npmrc"
# Pin the global prefix explicitly: the mounted ~/.npmrc may set prefix= (this host does), and
# without pinning npm installs pnpm into ~/.local/bin, which is not on PATH so later `pnpm` is missing.
PNPM_PREFIX = "npm_config_prefix=/usr/local"
# Short FROM names rely on host shortnames aliases (this host has node but not nginx), and this repo
# always uses fully qualified names (e.g. docker.io/library/traefik), so add docker.io/library/ here.
UNQUALIFIED_FROM = re.compile(
    r"^FROM\s+(--platform=\S+\s+)?([A-Za-z0-9][A-Za-z0-9._-]*:[A-Za-z0-9._${}-]+)\s*$"
)

mounts = SECRET_MOUNT + (" " + ca_mount if ca_mount else "")


def patch(src: str, dst: str) -> None:
    lines = Path(src).read_text(encoding="utf-8").splitlines(keepends=True)

    for index, line in enumerate(lines):
        match = UNQUALIFIED_FROM.match(line.rstrip("\n"))
        if match is None:
            continue
        platform, image = match.group(1) or "", match.group(2)
        lines[index] = f"FROM {platform}docker.io/library/{image}\n"
        print(f"[raft-prepare] 限定基础镜像：{image} → docker.io/library/{image}")

    corepack = [i for i, line in enumerate(lines) if line.strip() == COREPACK_ANCHOR]
    if len(corepack) != 1:
        raise SystemExit(
            f"{src}: 期望恰好一行 `{COREPACK_ANCHOR}`，实际 {len(corepack)} 行；"
            "上游 Dockerfile 结构已变，需同步 raft/runtime/prepare-images.sh 的补丁锚点"
        )
    install = [i for i, line in enumerate(lines) if line.strip() == INSTALL_ANCHOR]
    if len(install) != 1:
        raise SystemExit(
            f"{src}: 期望恰好一行 `{INSTALL_ANCHOR}`，实际 {len(install)} 行；"
            "上游 Dockerfile 结构已变，需同步 raft/runtime/prepare-images.sh 的补丁锚点"
        )

    lines[corepack[0]] = f"RUN {mounts} {ca_env}{PNPM_PREFIX} npm install --global pnpm@{pnpm_version}\n"
    lines[install[0]] = f"RUN {mounts} {ca_env}{INSTALL_ANCHOR[len('RUN ') :]}\n"

    Path(dst).write_text("".join(lines), encoding="utf-8")
    print(f"[raft-prepare] 生成 {dst}")


patch(server_src, server_dst)
patch(web_src, web_dst)
PY

log "构建 $server_image"
podman build --pull=always "${build_secrets[@]}" \
  --tag "$server_image" \
  --file "$dockerfile_dir/server.Dockerfile" \
  "$src_dir"

# VITE_COMMIT_SHA is not optional: without it the vite plugin does not emit desktop-manifest.json
# and the upstream Dockerfile fails (see header). releaseId falls back to commitSha,
# so VITE_FRONTEND_RELEASE_ID does not need to be passed separately.
log "构建 $web_image（VITE_API_URL=$RAFT_WEB_API_URL，build-time 烤入）"
podman build --pull=always "${build_secrets[@]}" \
  --build-arg "VITE_API_URL=$RAFT_WEB_API_URL" \
  --build-arg "VITE_COMMIT_SHA=$commit_sha" \
  --build-arg "VITE_BUILD_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --build-arg "VITE_RELEASE_BRANCH=$RAFT_SOURCE_TAG" \
  --tag "$web_image" \
  --file "$dockerfile_dir/web.Dockerfile" \
  "$src_dir"

# Must run after the server image (FROM localhost/raft-server). SQL is generated in the emit stage here,
# with our scripts supplied through the extra homelab build context (they are not in upstream source).
log "构建 $rw_bootstrap_image"
podman build \
  --build-context "homelab=$script_dir" \
  --tag "$rw_bootstrap_image" \
  --file "$script_dir/raft-rw-bootstrap.Containerfile" \
  "$src_dir"

mkdir -p "$cache_root"
printf '%s\n' "$lockhash_now" >"$marker"
log "完成，标记写入 $marker"
