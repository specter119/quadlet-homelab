#!/bin/sh
# 把 silo 的 features bucket 镜像到 /backup/features（OneDrive 同步目录）。
#
# --remove 会让 bucket 里的删除同步到本地；历史由 OneDrive 回收站/版本历史负责。
set -eu

mcli alias set src http://silo:9000 "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" >/dev/null
mcli mirror --overwrite --remove src/features /backup/features
