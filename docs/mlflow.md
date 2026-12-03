# MLflow

ML 实验追踪与模型注册服务（Tracking Server），元数据走共享 PostgreSQL，Artifact 走共享 Silo。

Base docs: [`docs/quadlet.md`](quadlet.md), [`docs/secrets.md`](secrets.md), [`docs/dotter.md`](dotter.md)

> 官方文档: <https://mlflow.org/docs/latest/ml/tracking/server/>
> 镜像来源: <https://github.com/mlflow/mlflow/blob/master/docker/Dockerfile.full>

## 偏离默认模板

- **必须用 `-full` 镜像变体**：`ghcr.io/mlflow/mlflow:latest` 只 `pip install mlflow`，实测 `import psycopg2` 与 `import boto3` 都抛 `ModuleNotFoundError`。`latest-full` 对应 `Dockerfile.full` 的 `pip install mlflow[extras,azure,db,gateway,genai,auth]`，自带 `psycopg2`（2.9.13）与 `boto3`（1.43.x）。PostgreSQL backend store 需要 psycopg2，`--serve-artifacts` + S3 需要 boto3，两者缺一不可。用 `Pull=newer` 跟随滚动 tag。
- **配置全部走环境变量，不用 `Exec=` 传 DSN**：`mlflow server` 的 click 选项都有 `envvar` 映射（`MLFLOW_BACKEND_STORE_URI`、`MLFLOW_ARTIFACTS_DESTINATION`、`MLFLOW_SERVE_ARTIFACTS`、`MLFLOW_HOST`、`MLFLOW_PORT`），所以含密码的 DSN 可以由 `Secret=...,type=env` 提供，不进命令行。
- **S3 path-style 用 `MLFLOW_BOTO_CLIENT_ADDRESSING_STYLE=path`**：MLflow 不读 `AWS_S3_FORCE_PATH_STYLE`，boto3 的 addressing style 由这个 MLflow 变量控制（`mlflow/store/artifact/s3_artifact_repo.py`）。Silo 只支持 path-style。
- **Host 白名单不用 `*`**：`MLFLOW_SERVER_ALLOWED_HOSTS` 设为 `mlflow.{{domain}},mlflow,mlflow:5000,localhost,localhost:5000,127.0.0.1:5000`，覆盖 Traefik 转发与容器内探针两种 Host。
- **健康检查只能用 python**：镜像基于 `python:3.11-slim`，没有 `curl` / `wget`。用 `python3 -c` 请求 `/health`（返回 `OK`）。`Notify=healthy` 让依赖方可以用 `After=mlflow.service` 做就绪门禁。
- **Schema 自动迁移**：`mlflow server` 启动时对 backend store 跑 Alembic 迁移，不需要单独的 migrate 单元。
- **无首次初始化步骤**：第一次访问就是空 experiment 列表，没有 admin 账号。

## 客户端接入

```bash
export MLFLOW_TRACKING_URI=https://mlflow.{{domain}}
mlflow ui --backend-store-uri "$MLFLOW_TRACKING_URI"   # 或直接在 python 里 mlflow.set_tracking_uri(...)
```

Artifact 默认落在 `s3://mlflow/`，由服务端代理上传下载（`--serve-artifacts`），客户端不需要 S3 凭据。

## 与 lakeFS 的配合（未启用，仅备选）

两条路径，都需要额外建 lakeFS repository 与凭据，当前未实现：

1. **MLflow artifact 走 lakeFS S3 Gateway**：把 `MLFLOW_S3_ENDPOINT_URL` 指向 lakeFS S3 gateway，artifact 路径带 repo/branch，得到版本化快照。见 <https://docs.lakefs.io/integrations/s3/>。
1. **客户端把 lakeFS commit ID 记进 MLflow**：训练脚本提交后 `mlflow.log_param("lakefs_commit", ...)`。见 <https://docs.lakefs.io/integrations/mlflow/>。

## 参考

- Tracking Server 文档：<https://mlflow.org/docs/latest/ml/tracking/server/>
- 镜像构建文件（`-full` 变体）：<https://github.com/mlflow/mlflow/blob/master/docker/Dockerfile.full>
- 服务端 CLI 选项：<https://mlflow.org/docs/latest/api_reference/cli.html>
- lakeFS 集成：<https://docs.lakefs.io/integrations/mlflow/>
