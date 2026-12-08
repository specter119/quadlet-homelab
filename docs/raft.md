# Raft

Base docs: [`docs/quadlet.md`](quadlet.md), [`docs/secrets.md`](secrets.md), [`docs/silo.md`](silo.md)

> 官方文档: <https://github.com/botiverse/raft-source>

## Client 与 Server 的跨仓边界

Raft 体系区分 Client（本机 Agent）与 Server（自托管后端），二者宿主状态完全隔离：

- **Client (`raft-computer`)**：由 dotfiles 仓库管理，独占 `~/.local/share/raft/`（`SLOCK_HOME`）与 `raft-computer.service`。
- **Server（本仓库）**：由 `raft.target` 编排。**不使用任何宿主 `share/` 目录**；构建入口位于 `~/.local/opt/raft/`，产物与源码缓存位于 `~/.cache/raft/`，业务数据持久化于命名卷（`raft-*`）与共享基础设施。

## 共享设施依赖

- **PostgreSQL 逻辑复制**：RisingWave CDC 依赖共享 Postgres 的逻辑复制（`wal_level=logical`）。配置在 `raft/containers/systemd/postgres.container.d/raft.conf`，Postgres 配置了 `max_slot_wal_keep_size=256MB` 预算；若 RisingWave 长期停机导致超预算，Postgres 会作废复制槽，需重置 CDC source 后重建视图。
- **Silo S3 预签名 URL**：浏览器直取附件依赖 `raft/containers/systemd/silo.container.d/raft.conf` 加入的 `PathPrefix(/raft)` 路由，且应用需配置 `S3_FORCE_PATH_STYLE=true`（详见 [`docs/silo.md`](silo.md)）。
- **镜像本地构建**：上游未提供官方镜像，遵循通用本地构建模式（见 [`docs/quadlet.md`](quadlet.md#%E6%9C%AC%E5%9C%B0%E6%9E%84%E5%BB%BA%E9%95%9C%E5%83%8F)）。

## 参考

- [Raft source](https://github.com/botiverse/raft-source)
- [RisingWave PostgreSQL CDC](https://docs.risingwave.com/ingestion/sources/postgresql/pg-cdc)
- [PostgreSQL max_slot_wal_keep_size](https://www.postgresql.org/docs/17/runtime-config-replication.html)
