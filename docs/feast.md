# Feast

特征库（Feature Store）的 Web UI，只读浏览共享 Silo 上 `features` bucket 里的 Feast registry。

Base docs: [`docs/quadlet.md`](quadlet.md), [`docs/secrets.md`](secrets.md), [`docs/dotter.md`](dotter.md), [`docs/silo.md`](silo.md)

> 官方文档: <https://docs.feast.dev/>
> 镜像来源: <https://quay.io/repository/feastdev/feature-server>

## 偏离默认模板

- **滚动 tag + `Pull=newer`**：`quay.io/feastdev/feature-server:latest`（同 mlflow 的跟随策略），当前实测 `0.68.0`。UI 只是 registry 的读侧，版本跟随上游更省事；升级前先看 feature repo 的语义化版本要求。
- **registry 直接放 bucket**：`registry.path = s3://features/feast/registry.db`，`registry_type: file` 只是选文件型 registry，路径由 fsspec 解析成 S3。S3 客户端**只**认环境变量 `FEAST_S3_ENDPOINT_URL`（`feast/infra/registry/s3.py` 里 `endpoint_url=os.environ.get("FEAST_S3_ENDPOINT_URL")`），所以必须显式设成 `http://silo:9000`；`AWS_ENDPOINT_URL` 只是给 boto3 / duckdb 的兜底一致性，缺了 registry 读取不会走 silo。`FileSource(s3_endpoint_override=...)` 只影响 offline store，对 registry 无效。
- **`--registry_ttl_sec` 不属于 `feast ui`**：0.68.0 里它只挂在 `feast serve`（gRPC feature server）上，`feast ui --registry_ttl_sec 60` 直接报 `No such option`。UI 的 registry 缓存时长由 `feature_store.yaml` 的 `registry.cache_ttl_seconds: 60` 控制，所以 `Exec=` 只有 host/port 两项。
- **`feature_store.yaml` 从包里部署**：`feast/feast/feature_store.yaml` → `~/.config/feast/`，整个目录只读挂到 `/repo` 并设 `WorkingDir=/repo`。该目录必须在 `global.toml` 里单独映射为 `type = 'template'`（同 `silo/silo`），否则 dotter 部署成指向仓库的符号链接，容器内报 `Can't find feature repo configuration file at /repo/feature_store.yaml`。也可以用全局的 `feast -c /repo ui ...`，但工作目录更直接，`Exec=` 就不用再带 CLI 前缀。
- **UI 只读、无认证、独立域名**：`feast ui --root_path` 实测不搬动应用（`/feast/` 仍 404，页面和 API 依旧在 `/`），所以它不能挂在子路径下，只能给 `feast.{{domain}}` 独立域名。Traefik 标签与 mlflow 同组（`redir-https` / `compress` / `homelab-internal`），不加任何认证；可见范围靠 `homelab-internal` 收窄到本机 LAN / Tailscale。
- **健康检查只能用 python**：镜像里没有 `curl` / `wget`（`which` 都没有）。`GET /health` 返回空 body + 200，用 `python3 -c` 探针即可，URL 走 argv（原因见 mlflow 的 `94a0398`：Quadlet 会转义内层引号）。
- **空 registry 能直接启动**：实测空 bucket 上首次 `feast ui` 会在启动阶段自己写一个 55 B 的空 registry（只有 `project_uuid`，无 entity / feature view）到 `s3://.../feast/registry.db`，`/health` 200、`/api/v1/projects` 返回 `{"projects":[]}`。**不需要**先跑 `feast apply`，也没有 `ExecStartPre` 之类的自举单元。反过来，`features` bucket 完全不存在时进程会直接退出（`S3RegistryBucketNotExist`），所以 `Requires=feast-s3-init.service` 是硬依赖。

## 存储与初始化

- bucket / 凭据：`feast-s3-init.container` 复用 `silo/silo/s3-init.sh`，`S3_BUCKET=features`，secret 为 `.dotter/secrets/feast.conf` 里的 `feast-s3-access-key` / `feast-s3-secret-key`（`hex:16` / `hex:32`）。
- 容器内访问 silo 一律写 `http://silo:9000`（`feast.network` 与 silo 的业务子网互通）；不要写 `localhost`。
- 写入 registry 的是**执行 `feast apply` 的客户端**，不是 UI。也就是说 registry 的 S3 endpoint 由客户端环境决定，见下文「客户端约定」。

## 每日备份

`feast-backup.container`（oneshot）+ `feast-backup.timer`（每天 03:00，`Persistent=true`，`RandomizedDelaySec=10m`）用 silo 镜像里的 `mcli` 把 bucket 镜像到宿主 OneDrive 同步目录：

```sh
mcli alias set src http://silo:9000 "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY"
mcli mirror --overwrite --remove src/features /backup/features
```

- **单元本身不启用**：`feast-backup.container` 没有 `[Install]`（由 timer 拉起）。timer 需要手动 `systemctl --user enable --now feast-backup.timer`；`Persistent=true` 会把停机期间错过的一次补跑。

- **目标目录是 dotter 变量**：`[feast.variables.feast] backup_dir`，默认空串；真实值写在 `.dotter/local.toml` 的 `[variables.feast]`。`backup_dir` 为空时 `.dotter/global.toml` 的 `if` 条件让 dotter 跳过这两个单元，没有 OneDrive 的机器完全不受影响。

- **`--remove` 会传播删除**：bucket 里删掉的 registry 对象，本地下一次镜像也会删。历史层是 OneDrive 的回收站 / 版本历史，不是脚本自己保存的世代。

- **含空格的路径不用 `Volume=`**：Quadlet 由 `Volume=` 生成的 `RequiresMountsFor=` 会把含空格路径按空格拆成多条（`systemd-analyze verify` 报 `path is not absolute`）。所以宿主目录用整条引号的 `PodmanArgs=--mount "type=bind,source=...,destination=/backup"`，并在 `[Unit]` 里用带引号的 `RequiresMountsFor="{{feast.backup_dir}}"` 显式给出正确的 mount 依赖。

- **恢复**：同一个 `mcli mirror` 反向跑即可，但 endpoint 必须与写入时一致 —— registry 的 `FileSource` 里存的是绝对 `s3_endpoint_override`（实测 `http://silo:9000` 会原样写进 registry），换域名/端口会让 offline store 指向旧地址：

  silo 容器里没有挂备份目录，所以用一次性容器反向镜像（先 `systemctl --user start feast-s3-init.service` 建好 bucket 与凭据）：

  ```sh
  podman run --rm --network systemd-feast \
    --secret feast-s3-access-key,type=env,target=AWS_ACCESS_KEY_ID \
    --secret feast-s3-secret-key,type=env,target=AWS_SECRET_ACCESS_KEY \
    --mount "type=bind,source=<backup_dir>,destination=/backup,ro" \
    --entrypoint /bin/sh docker.io/pgsty/silo:RELEASE.2026-09-16T00-00-00Z -c '
      mcli alias set dst http://silo:9000 "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" &&
      mcli mirror --overwrite /backup/features dst/features'
  ```

  只恢复 registry 而不恢复数据文件时，`feast apply` 重新生成 registry 更干净。

## 客户端约定

- **offline store 用 duckdb，不要 dask**：`dask`（`file`）offline store 读 `DeltaFormat` 源时不解析 `_delta_log`，直接扫目录下全部 parquet，表被 overwrite / delete 后旧行会被读回来且不报错（PoC 实测：log 里 2 行，返回 4 行）。`feature_store.yaml` 固定 `offline_store: {type: duckdb}`。同理，不要用 `pl.scan_parquet` 直接扫 Delta 表目录，用 `pl.read_delta` / `pl.scan_delta`。
- **0.68.0 的 duckdb + `DeltaFormat` 需要补丁**：`feast/infra/offline_stores/duckdb.py` 用 `ibis.read_delta(path, storage_options=...)`，而 duckdb 的 `delta_scan` 不接受这个命名参数，直接报 `BinderException: Invalid named parameter "storage_options" for function delta_scan`（0.68.0 实测，本地路径与 S3 走同一代码分支）。上游修好之前只能改用 `ParquetFormat`（本次验证走的就是 parquet），或在 feature repo 里 monkey-patch。
- **registry 的 S3 地址由 `feast apply` 所在环境决定**：客户端要设 `FEAST_S3_ENDPOINT_URL=http://silo:9000`，且能解析 `silo`（在 `feast.network` 里跑，或临时 `podman run --network systemd-feast`）。写进去的 endpoint 会随 registry 分发给所有读者。
- **项目名 `features`**：`project` 字段只允许小写字母、数字和下划线（`feast` 的 `project` 校验），bucket 名也是 `features`，两者别混。

## 参考

- Feast 文档：<https://docs.feast.dev/>
- `feature_store.yaml` 配置项：<https://docs.feast.dev/reference/feature-repository/feature-store-yaml>
- Registry 类型：<https://docs.feast.dev/reference/registries>
- CLI 参考（`feast ui` / `feast apply`）：<https://docs.feast.dev/reference/feast-cli-commands>
- 镜像：<https://quay.io/repository/feastdev/feature-server>
- Silo：<https://github.com/pgsty/silo>
