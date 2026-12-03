# lakeFS

数据湖版本管理服务（Git-like 分支 / 提交 / 合并），块存储走共享 Silo，元数据走共享 PostgreSQL。

Base docs: [`docs/quadlet.md`](quadlet.md), [`docs/secrets.md`](secrets.md), [`docs/dotter.md`](dotter.md)

> 官方文档: <https://docs.lakefs.io/>
> 配置项参考: <https://docs.lakefs.io/reference/configuration/>

## 偏离默认模板

- **镜像**：`docker.io/treeverse/lakefs:latest` + `Pull=newer`（滚动 tag，升级会自动跑 schema 迁移，降级不安全）。
- **首次初始化必须手工完成**：`lakefs setup` 会在元数据库写入初始 admin 用户，但 lakeFS 1.88 的 `LAKEFS_INSTALLATION_USER_NAME` / `LAKEFS_INSTALLATION_ACCESS_KEY_ID` / `LAKEFS_INSTALLATION_SECRET_ACCESS_KEY` **不会**在 `lakefs run` 时自动创建 admin 用户（实测 `setup_lakefs` 仍返回 `state: not_initialized`，用安装变量里的凭据访问 API 返回 401）。因此不建 `lakefs-setup` oneshot，改为浏览器首次访问时初始化，见下文。
- **Schema 迁移自动执行**：`lakefs run` 启动时会跑 `Migrator.Migrate`（`pkg/api/controller.go`），不需要单独的 `lakefs migrate up` 单元。
- **健康检查用 `/api/v1/healthcheck`**（返回 204），不是 `/_health`。镜像内只有 `wget`，没有 `curl`。
- **密钥**：`LAKEFS_AUTH_ENCRYPT_SECRET_KEY` 必须是 32 字节，所以用 `hex:16`（32 个十六进制字符）；DSN 用 `computed` secret 拼装，密码不进 `Exec=`。

## 首次初始化（手工，一次性）

1. `systemctl --user start lakefs.target`，等 `lakefs.service` 健康。
1. 浏览器打开 `https://lakefs.{{domain}}/setup`，填写 Administrator Email 与凭据。
   - 完成后页面会显示 **Access Key ID / Secret Access Key**（仅此一次可见），保存到密码管理器。
1. 验证：`curl -u <access-key-id>:<secret-access-key> https://lakefs.{{domain}}/api/v1/repositories` 返回空列表即正常。

> [!NOTE]
> 未初始化时 lakeFS 的 Web UI 与 API 都能正常响应（`/api/v1/healthcheck` 返回 204），所以容器健康检查无法区分「未初始化」。冷启动后第一次访问会自动跳转 `/setup`。

## 作为 MLflow 的 Artifact 后端（未启用，仅备选）

本仓库的 `mlflow` 栈直接写 Silo 的 `s3://mlflow/`，不经过 lakeFS。若需要实验产物带版本化快照，两条可行路径：

1. **lakeFS S3 Gateway 作为 MLflow 的 S3 endpoint**：把 `MLFLOW_S3_ENDPOINT_URL` 指向 lakeFS S3 gateway（`http://lakefs:8000`），artifact 路径写成 `s3://<repo>/<branch>/...`。见 <https://docs.lakefs.io/integrations/s3/>。
1. **客户端把 lakeFS commit ID 记录到 MLflow**：训练脚本 `lakefs commit` 后用 `mlflow.log_param("lakefs_commit", ...)` 记录快照。见 <https://docs.lakefs.io/integrations/mlflow/>。

两条路径都需要先建 lakeFS repository 并给 MLflow 配一套 lakeFS 凭据，属于额外工作，当前未实现。

## 参考

- lakeFS 官方文档：<https://docs.lakefs.io/>
- 配置项全表：<https://docs.lakefs.io/reference/configuration/>
- CLI 参考（`setup` / `migrate` / `superuser`）：<https://docs.lakefs.io/reference/cli/>
- S3 Gateway：<https://docs.lakefs.io/integrations/s3/>
- MLflow 集成：<https://docs.lakefs.io/integrations/mlflow/>
