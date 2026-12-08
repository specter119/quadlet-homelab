# raft-rw-bootstrap: self-contained RisingWave bootstrap image (SQL + apply script + psql).
#
# The upstream packages/server/Dockerfile only COPYs packages/* and manual/, **not infra/ or
# root scripts/**, so the bootstrap SQL generator is absent from the server image. Two stages:
#   emit   add infra/ + emitter on top of raft-server, generate SQL and inject heartbeat at **build time**
#   final  ship only psql and artifacts, no node or upstream source
# SQL therefore shares the image lifecycle: no "image upgraded while host SQL is stale", and no
# separately maintained SQL directory on the host.
#
# The extra build context `homelab` points at this file's directory (see --build-context in prepare-images.sh).

FROM localhost/raft-server:latest AS emit
WORKDIR /app
COPY infra/risingwave/sql/ infra/risingwave/sql/
COPY scripts/dev/raftdev-risingwave-bootstrap.ts scripts/dev/
COPY scripts/dev/emit-risingwave-bootstrap.ts scripts/dev/
COPY --from=homelab prepare-bootstrap-sql.mjs /tmp/prepare-bootstrap-sql.mjs
RUN mkdir /out \
 && node --import @oxc-node/core/register scripts/dev/emit-risingwave-bootstrap.ts \
      --source-root /app \
      --cdc-out /out/cdc.sql \
      --manifest-out /out/manifest.sql \
      --contract-out /out/contract.json \
 && node /tmp/prepare-bootstrap-sql.mjs /out

# Same PostgreSQL major as raft-initdb; psql 16+ is required for \getenv (see risingwave-bootstrap.sh)
FROM docker.io/library/postgres:17-alpine
COPY --from=emit /out/cdc.sql /out/manifest.sql /out/required_relations.txt /sql/
COPY --from=homelab risingwave-bootstrap.sh /bootstrap.sh
ENTRYPOINT ["/bin/sh", "/bootstrap.sh"]
