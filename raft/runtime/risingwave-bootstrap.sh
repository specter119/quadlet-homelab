#!/bin/sh
# Apply the bootstrap SQL under /sql to the local RisingWave; safe to re-run.
#
# SQL is generated at build time by the upstream emitter (see raft-rw-bootstrap.Containerfile), in fixed order:
#   cdc.sql       CREATE SOURCE (psql-parameterized) + CDC tables  <- requires PG tables already migrated
#   manifest.sql  materialized views + indexes
# Upstream infra/risingwave/sql/README.md states these SQL files are not PG migrations and must not be run alphabetically.
# The statements have no IF NOT EXISTS while RisingWave state is persistent, so on restart we must inspect
# current state instead of blindly replaying. Three states:
#   source missing                    first bootstrap: apply SQL and verify
#   source exists with all relations  ready: exit 0
#   source exists but relations missing  partial failure or view generation change: exit 3, manual rebuild
#                                    (see docs/raft.md; the unit sets RestartPreventExitStatus for 3
#                                    to avoid infinite retries)
#
# Parameters are passed via psql -v; the PG password goes through psql \getenv (env var), never argv.
set -eu

RW_HOST="${RW_HOST:?RW_HOST 必填}"
RW_PORT="${RW_PORT:-4566}"
RW_USER="${RW_USER:-root}"
RW_DB="${RW_DB:-dev}"
RW_SOURCE_NAME="${RW_SOURCE_NAME:?RW_SOURCE_NAME 必填}"
SQL_DIR="${SQL_DIR:-/sql}"

rw_psql() {
  psql --no-psqlrc --quiet -w -v ON_ERROR_STOP=1 \
    -h "$RW_HOST" -p "$RW_PORT" -U "$RW_USER" -d "$RW_DB" "$@"
}

for artifact in cdc.sql manifest.sql required_relations.txt; do
  [ -s "$SQL_DIR/$artifact" ] || {
    echo "[rw-bootstrap] 镜像内缺少 $SQL_DIR/$artifact；重建 raft-rw-bootstrap 镜像（raft-prepare.service）" >&2
    exit 1
  }
done

# Print missing relations (one per line). LIMIT 0 makes "relation does not exist" error without reading data.
missing_relations() {
  while IFS= read -r relation; do
    [ -n "$relation" ] || continue
    rw_psql -c "SELECT 1 FROM $relation LIMIT 0" >/dev/null 2>&1 || echo "$relation"
  done <"$SQL_DIR/required_relations.txt"
}

source_count="$(printf "SELECT count(*) FROM rw_catalog.rw_sources WHERE name = :'rw_source_name';\n" \
  | rw_psql -At -v rw_source_name="$RW_SOURCE_NAME")"

if [ "$source_count" != "0" ]; then
  missing="$(missing_relations)"
  if [ -z "$missing" ]; then
    echo "[rw-bootstrap] 已就绪（source $RW_SOURCE_NAME 与全部必需 relation 都存在），跳过"
    exit 0
  fi
  echo "[rw-bootstrap] source $RW_SOURCE_NAME 已存在，但缺少以下 relation：" >&2
  echo "$missing" | sed 's/^/[rw-bootstrap]   /' >&2
  echo "[rw-bootstrap] 需要按 docs/raft.md 的「失槽后的重建流程」清理后重跑；不自动重放，避免半套状态" >&2
  exit 3
fi

# psql 16+ \getenv: inject the secret env var into a psql variable so it never appears in argv
printf '\\getenv pg_password CDC_PG_PASSWORD\n' >/tmp/params.sql

echo "[rw-bootstrap] 应用 cdc.sql（CREATE SOURCE + CDC 表）"
rw_psql -f /tmp/params.sql \
  -v rw_source_name="$RW_SOURCE_NAME" \
  -v pg_host="$CDC_PG_HOST" \
  -v pg_port="$CDC_PG_PORT" \
  -v pg_user="$CDC_PG_USER" \
  -v pg_database="$CDC_PG_DATABASE" \
  -v pg_ssl_mode="$CDC_PG_SSL_MODE" \
  -v pg_slot_name="$CDC_SLOT_NAME" \
  -v pg_publication_name="$CDC_PUBLICATION_NAME" \
  -f "$SQL_DIR/cdc.sql"

echo "[rw-bootstrap] 应用 manifest.sql（物化视图 + 索引）"
rw_psql -v rw_source_name="$RW_SOURCE_NAME" -f "$SQL_DIR/manifest.sql"

echo "[rw-bootstrap] 校验必需 relation 都已存在"
missing="$(missing_relations)"
if [ -n "$missing" ]; then
  echo "[rw-bootstrap] 应用后仍缺少：" >&2
  echo "$missing" | sed 's/^/[rw-bootstrap]   /' >&2
  exit 1
fi

echo "[rw-bootstrap] 完成"
