# Apache Iceberg Kafka Connect — self-contained local test rig

End-to-end rig for the Apache Iceberg Kafka Connect sink connector (1.11.0). Everything runs in Docker — no AWS, no external catalog. Designed to verify real data lands, not just that the connector starts cleanly.

## Stack

| Service          | Role                                                          |
|------------------|---------------------------------------------------------------|
| `seaweedfs`      | S3-compatible warehouse (`:9000`)                             |
| `mc`             | One-shot: creates the `warehouse` bucket                      |
| `iceberg-rest`   | `apache/iceberg-rest-fixture:1.10.1` REST catalog (`:8181`)   |
| `broker`         | Kafka 4.0 KRaft (`:9092` internal, `:29092` host)             |
| `schema-registry`| Confluent Schema Registry (`:8081`) — Avro                    |
| `kafka-connect`  | `cp-kafka-connect:8.0.0`, installs Iceberg 1.11.0 from a local zip |
| `kcat`           | Consume/inspect Kafka with Avro deserialisation               |
| `duckdb`         | Query Iceberg tables (verification)                           |

`apache/iceberg-rest-fixture:1.10.1` is used because `tabulario/iceberg-rest:latest` is pinned to Iceberg 1.6 and doesn't understand the v3 `variant` type. The 1.10.1 fixture image speaks the same env-var config and supports format-version up to v4.

## Prerequisites

The **Iceberg Kafka Connect runtime zip for 1.11.0** must be on the host. Default path: `~/Downloads/iceberg-kafka-connect-runtime-1.11.0.zip`.

Override with `ICEBERG_KC_ZIP`:

```sh
ICEBERG_KC_ZIP=/abs/path/to/zip docker compose up -d
```

## Quick start: `./test.sh`

Runs the full test suite end-to-end (~5 min):

```sh
./test.sh
```

This brings up a fresh stack, asserts the plugin loaded with `version: "1.11.0"`, runs two scenarios, and reports PASS/FAIL.

### TEST 1 — basic flat schema → `demo.events`

- Schema (Avro): `id long, user string, action string, ts timestamp-millis`
- Connector auto-creates the table
- 10 records produced, asserts `count(*) == 10` via DuckDB

### TEST 2 — VARIANT type → `demo.events_variant`

- Pre-creates `demo.events_variant` with format-version 3 + a `variant` column via the REST catalog
- Avro schema includes a nested `metadata` record (`session_id`, `device`, `tags[]`)
- 5 records produced, connector's `RecordConverter` routes the nested struct → `Variant.of(...)` → Parquet
- Asserts (a) a Parquet data file exists in SeaweedFS and (b) the coordinator logged `committed to 1 table(s)` for `iceberg-sink-variant`

**Why not query the variant column with DuckDB?** DuckDB's iceberg extension doesn't read v3 variant columns yet ("Unrecognized primitive type: variant"). Reading variant requires Spark or PyIceberg with a current Iceberg version.

## Manual walk-through

If you want to drive it step by step:

```sh
# 1. Bring up stack
docker compose up -d

# 2. Wait for kafka-connect REST
until curl -sf http://localhost:8083/ > /dev/null; do sleep 2; done

# 3. Confirm plugin version
curl -s http://localhost:8083/connector-plugins | jq '.[] | select(.class | contains("Iceberg"))'

# 4. POST connector
curl -X POST -H "Content-Type: application/json" --data @connector.json http://localhost:8083/connectors

# 5. Produce 10 Avro records (uses kafka-avro-console-producer from the SR container)
docker compose exec -T schema-registry \
  kafka-avro-console-producer --bootstrap-server broker:9092 --topic events \
    --property schema.registry.url=http://schema-registry:8081 \
    --property value.schema="$(cat schema.avsc)" \
  < sample-events.jsonl

# 6. Wait ~2 min for the connector to converge and commit
docker compose logs -f kafka-connect | grep "committed to 1 table"   # Ctrl-C when it appears

# 7. Query via DuckDB
docker compose exec -T duckdb duckdb -c "
INSTALL iceberg;        LOAD iceberg;
INSTALL httpfs;         LOAD httpfs;
CREATE SECRET seaweed (TYPE S3, KEY_ID 'admin', SECRET 'password', ENDPOINT 'seaweedfs:9000', URL_STYLE 'path', USE_SSL false, REGION 'us-east-1');
ATTACH '' AS lake (TYPE iceberg, ENDPOINT 'http://iceberg-rest:8181', AUTHORIZATION_TYPE 'none');
SELECT count(*) FROM lake.demo.events;
SELECT * FROM lake.demo.events ORDER BY id;
"

# 8. Tear down
docker compose down -v
```

## File map

| File                         | Purpose                                              |
|------------------------------|------------------------------------------------------|
| `docker-compose.yml`         | The stack                                            |
| `connector.json`             | Basic sink config (auto-creates `demo.events`)       |
| `connector-variant.json`     | Variant sink config (writes to pre-created table)    |
| `schema.avsc`                | Avro schema for the basic test                       |
| `schema-variant.avsc`        | Avro schema with nested `metadata` record            |
| `sample-events.jsonl`        | 10 records for the basic test                        |
| `sample-events-variant.jsonl`| 5 records for the variant test                       |
| `create-variant-table.json`  | REST catalog request body to pre-create variant table |
| `test.sh`                    | Automated E2E runner                                 |

## Gotchas

- **Connector commit timing**: with `commit.interval-ms=5000` and `commit.timeout-ms=15000`, the connector's coordinator/worker handshake takes 60–120s to converge before the first successful commit. `commit.timeout-ms` shorter than ~10s causes "committed to 0 table(s)" forever — the worker can't write+ack within the window.
- **DuckDB iceberg REST ATTACH syntax**: `ATTACH '' AS lake (TYPE iceberg, ENDPOINT '…', AUTHORIZATION_TYPE 'none')` — URL goes in `ENDPOINT`, not the first arg, and you need `AUTHORIZATION_TYPE 'none'` because DuckDB defaults to OAuth2.
- **duckdb image has no shell**: `docker compose exec duckdb /bin/sh -c …` fails. Call `duckdb` directly.
- **VARIANT requires format-version 3**: the catalog rejects `variant` columns on the default v2. Pre-create the table with `"properties": {"format-version": "3"}`.
- **`localhost` in containers may resolve IPv6 first** while services bind IPv4 only. SeaweedFS healthcheck uses `127.0.0.1` explicitly.
- **Sticky partitioner**: null keys + default partitioner sends all records to one Kafka partition. Fine for testing; relevant if reasoning about multi-partition flow.
