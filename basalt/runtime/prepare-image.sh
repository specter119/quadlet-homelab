#!/usr/bin/env bash
# Assemble the local Basalt image from the prebuilt release archive.
#
# Downloads the pinned release's linux-x64 archive and release.json, checks the
# archive's size and SHA-256 against the manifest (and the manifest's minisign
# signature when minisign is installed), then builds Containerfile around it.
# Nothing is compiled. Host-specific inputs (CA bundle, apt mirrors, uv config,
# netrc) reach the build only as secrets.
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

BASALT_VERSION="${BASALT_VERSION:?BASALT_VERSION is required}"
BASALT_RELEASE_BASE="${BASALT_RELEASE_BASE:-https://github.com/jesdga95/basalt/releases/download}"
# Pinned in upstream docs/release-manifest.md.
BASALT_MINISIGN_PUBKEY="${BASALT_MINISIGN_PUBKEY:-RWRhA2IaIZdjqpYwsI09d0kn79OedZqql6BE0BIpxuM49IRvLdET+a65}"
BASALT_HOST_CA_BUNDLE="${BASALT_HOST_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
BASALT_UV_CONFIG="${BASALT_UV_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/uv/uv.toml}"
BASALT_NETRC="${BASALT_NETRC:-${NETRC:-$HOME/.netrc}}"

archive="basalt-${BASALT_VERSION}-linux-x64.tar.gz"
cache_root="${XDG_CACHE_HOME:-$HOME/.cache}/basalt"
download_dir="$cache_root/releases/$BASALT_VERSION"
context_dir="$cache_root/context"
image="localhost/basalt:latest"
hash_label="io.github.specter119.basalt.inputhash"

log() { printf '[basalt-prepare] %s\n' "$*"; }
fail() { printf '[basalt-prepare] ERROR: %s\n' "$*" >&2; exit 1; }
# A bad cached release would fail every start; drop it so the next run refetches.
fail_and_drop_cache() { rm -rf "$download_dir"; fail "$* (cleared $download_dir; rerun to download again)"; }

[[ -f "$BASALT_HOST_CA_BUNDLE" ]] || fail "CA bundle not found: $BASALT_HOST_CA_BUNDLE"
mkdir -p "$download_dir"

fetch() {
  local name="$1"
  [[ -s "$download_dir/$name" ]] && return 0
  log "Downloading $name"
  curl -fsSL --retry 3 -o "$download_dir/$name.part" "$BASALT_RELEASE_BASE/$BASALT_VERSION/$name"
  mv "$download_dir/$name.part" "$download_dir/$name"
}

fetch release.json
if command -v minisign >/dev/null; then
  fetch release.json.minisig
  minisign -Vqm "$download_dir/release.json" -P "$BASALT_MINISIGN_PUBKEY" \
    || fail_and_drop_cache "release.json signature check failed"
  log "release.json signature verified"
else
  log "WARNING: minisign not installed; release.json is trusted on HTTPS alone"
fi

asset="$(python3 - "$download_dir/release.json" "$archive" "$BASALT_VERSION" <<'PY' || true
import json, sys
manifest, name, tag = sys.argv[1:4]
try:
    data = json.load(open(manifest))
    assert data.get("schema") == 1 and data.get("tag") == tag
    asset = next(a for a in data["assets"] if a["name"] == name)
    print(asset["size"], asset["sha256"])
except Exception:
    sys.exit(1)
PY
)"
[[ -n "$asset" ]] || fail_and_drop_cache "release.json is not a schema-1 manifest for $BASALT_VERSION listing $archive"
read -r expected_size expected_sha <<<"$asset"

fetch "$archive"
actual_size="$(stat -c %s "$download_dir/$archive")"
actual_sha="$(sha256sum "$download_dir/$archive" | cut -d' ' -f1)"
if [[ "$actual_size" != "$expected_size" || "$actual_sha" != "$expected_sha" ]]; then
  fail_and_drop_cache "$archive does not match release.json (size $actual_size, sha256 $actual_sha)"
fi
log "$archive matches release.json"

input_hash="$({
  printf '%s\n' "$expected_sha"
  cat "$script_dir/prepare-image.sh" "$script_dir/Containerfile"
} | sha256sum | cut -d' ' -f1)"

# The hash lives on the image itself, so a retagged older image is rebuilt.
if [[ "$(podman image inspect --format "\{{index .Labels \"$hash_label\"}}" "$image" 2>/dev/null || true)" == "$input_hash" ]]; then
  log "Image $image matches build inputs; skipping build"
  exit 0
fi

rm -rf "$context_dir"
mkdir -p "$context_dir/basalt" "$context_dir/secrets"
tar -xzf "$download_dir/$archive" -C "$context_dir/basalt" --strip-components=1
cp "$script_dir/Containerfile" "$context_dir/Containerfile"

secret_or_empty() {
  if [[ -f "$1" ]]; then printf '%s' "$1"; else : >"$context_dir/secrets/$2"; printf '%s' "$context_dir/secrets/$2"; fi
}
uv_config="$(secret_or_empty "$BASALT_UV_CONFIG" uv.toml)"
netrc="$(secret_or_empty "$BASALT_NETRC" netrc)"

# Debian mirrors: BASALT_DEBIAN_MIRROR / BASALT_DEBIAN_SECURITY_MIRROR override each
# one (empty keeps deb.debian.org); otherwise the host's enabled deb822 stanzas
# signed by the Debian archive key are reused.
apt_sources="$context_dir/secrets/apt.sources"
python3 - "$apt_sources" <<'PY'
import glob, os, sys
found = {"main": "", "security": ""}
for path in sorted(glob.glob("/etc/apt/sources.list.d/*.sources")):
    for stanza in open(path).read().split("\n\n"):
        fields = {}
        for line in stanza.splitlines():
            if ":" in line and not line.lstrip().startswith("#"):
                key, value = line.split(":", 1)
                fields[key.strip()] = value.strip()
        if fields.get("Enabled", "yes").lower() == "no":
            continue
        if "debian-archive-keyring" not in fields.get("Signed-By", "") or not fields.get("URIs"):
            continue
        kind = "security" if any(s.endswith("-security") for s in fields.get("Suites", "").split()) else "main"
        found[kind] = found[kind] or fields["URIs"].split()[0]
mirror = {
    kind: os.environ[var] if var in os.environ else found[kind]
    for kind, var in (("main", "BASALT_DEBIAN_MIRROR"), ("security", "BASALT_DEBIAN_SECURITY_MIRROR"))
}
if not mirror["main"] and not mirror["security"]:
    open(sys.argv[1], "w").close()
    sys.exit()
keyring = "/usr/share/keyrings/debian-archive-keyring.pgp"
stanzas = [
    (mirror["main"] or "http://deb.debian.org/debian", "trixie trixie-updates"),
    (mirror["security"] or "http://deb.debian.org/debian-security", "trixie-security"),
]
with open(sys.argv[1], "w") as out:
    out.write("\n".join(
        f"Types: deb\nURIs: {uri}\nSuites: {suites}\nComponents: main\nSigned-By: {keyring}\n"
        for uri, suites in stanzas
    ))
PY
if [[ -s "$apt_sources" ]]; then log "Using the host's Debian mirror"; else log "Using deb.debian.org"; fi

log "Building $image from $archive"
podman build \
  --pull=newer \
  --label "$hash_label=$input_hash" \
  --secret "id=hostca,src=$BASALT_HOST_CA_BUNDLE" \
  --secret "id=aptsources,src=$apt_sources" \
  --secret "id=uvconfig,src=$uv_config" \
  --secret "id=netrc,src=$netrc" \
  -f "$context_dir/Containerfile" \
  --tag "$image" \
  "$context_dir"

rm -rf "$context_dir/secrets"
log "Built $image ($hash_label=$input_hash)"
