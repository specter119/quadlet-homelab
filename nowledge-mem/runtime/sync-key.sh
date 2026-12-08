#!/usr/bin/bash
#
# sync-key.sh - extract the latest remote access API key from the nowledge-mem.service
# journal, atomically refresh ~/.config/environment.d/nowledge.conf, and import the
# variables into the current systemd user session.
#
# Runs after every nowledge-mem.service start via nowledge-mem-sync-key.service;
# must be idempotent, safe, and exit quietly when no key exists (without blocking startup).

set -euo pipefail

tag="[nowledge-mem-sync-key]"
_env_dir="$HOME/.config/environment.d"
_env_file="$_env_dir/nowledge.conf"
_api_url="https://nowledge-mem.worklab.com"
_log_unit="nowledge-mem.service"

# The key may not be in the journal right after startup; retry up to 3 times, 1s apart.
key=""
for attempt in 1 2 3; do
    raw="$(journalctl --user -u "$_log_unit" --no-pager -n 100 \
        | grep -oE '(remote_access_api_key=|API Key  )nmem_[A-Za-z0-9_]+' \
        | tail -1 \
        | sed -E 's/.*(nmem_.*)/\1/' || true)"
    if [[ -n "$raw" ]]; then
        key="$raw"
        break
    fi
    [[ "$attempt" -lt 3 ]] && sleep 1
done

if [[ -z "$key" ]]; then
    echo "$tag no API key found in journal yet; nothing to do" >&2
    exit 0
fi

# Read the current key from the env file (treat a missing file as empty).
current_key=""
if [[ -f "$_env_file" ]]; then
    current_key="$(sed -n 's/^NMEM_API_KEY=//p' "$_env_file" 2>/dev/null || true)"
fi

if [[ "$key" == "$current_key" ]]; then
    echo "$tag API key unchanged; no-op" >&2
    exit 0
fi

# Atomic write: keep the temp file in the same directory so mv is a same-filesystem rename.
mkdir -p "$_env_dir"
tmp="$(mktemp "$_env_dir/nowledge.conf.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
{
    printf 'NMEM_API_URL=%s\n' "$_api_url"
    printf 'NMEM_API_KEY=%s\n' "$key"
} > "$tmp"
chmod 644 "$tmp"
mv "$tmp" "$_env_file"
trap - EXIT

echo "$tag refreshed $_env_file with new API key" >&2

# `systemctl --user import-environment VARNAME` reads VARNAME from the
# *calling process* environment (not from any env file), so we must export
# the values here before importing them into the running user manager.
export NMEM_API_KEY="$key"
export NMEM_API_URL="$_api_url"
systemctl --user import-environment NMEM_API_KEY NMEM_API_URL
