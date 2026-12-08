// Post-process emitter output during the emit stage:
//   1. inject debezium heartbeat into CREATE SOURCE
//   2. flatten contract.json required_relations into a line-by-line list for the bootstrap readiness check
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

const dir = process.argv[2];
if (!dir) throw new Error("usage: prepare-bootstrap-sql.mjs <dir>");

// RisingWave does not advance slot offsets during sparse writes, so WAL keeps accumulating (upstream
// issue #16697 records a single slot growing to 19GB). We set max_slot_wal_keep_size=256MB; when the
// backlog exceeds budget PG invalidates the slot and views must be fully rebuilt, so heartbeat is required, not an optimization.
const cdcPath = path.join(dir, "cdc.sql");
const anchor = "  publication.name = :'pg_publication_name'\n";
const text = readFileSync(cdcPath, "utf8");
if (text.split(anchor).length !== 2) {
  throw new Error("cdc.sql 里找不到唯一的 publication.name 行，无法注入 heartbeat；上游 emitter 的输出结构已变");
}
const heartbeat =
  ",\n" +
  "  debezium.heartbeat.interval.ms = '30000',\n" +
  "  debezium.heartbeat.action.query = 'SELECT pg_logical_emit_message(true, ''raft_cdc_heartbeat'', '''')'";
writeFileSync(cdcPath, text.replace(anchor, anchor.trimEnd() + heartbeat + "\n"));
console.log("[raft-prepare] 已向 CREATE SOURCE 注入 debezium heartbeat");

const contract = JSON.parse(readFileSync(path.join(dir, "contract.json"), "utf8"));
const relations = contract.required_relations;
if (!Array.isArray(relations) || relations.length === 0) {
  throw new Error("contract.json 的 required_relations 为空或缺失");
}
writeFileSync(path.join(dir, "required_relations.txt"), relations.join("\n") + "\n");
console.log(`[raft-prepare] required_relations: ${relations.length}`);
