#!/usr/bin/env bash
# E2E test for the Iceberg Kafka Connect sink (1.11.0 archive).
# Brings up a fresh stack, runs two scenarios (basic + VARIANT), asserts row counts.
# Usage: ./test.sh

set -euo pipefail

cd "$(dirname "$0")"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
red()    { printf '\033[31m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
phase()  { printf '\n\033[1;34m== %s ==\033[0m\n' "$*"; }
fail()   { red "FAIL: $*"; exit 1; }

# Wait until a command returns success, up to N seconds. Args: <timeout_s> <description> <cmd...>
wait_for() {
  local timeout=$1; local desc=$2; shift 2
  local elapsed=0
  while (( elapsed < timeout )); do
    if "$@" >/dev/null 2>&1; then green "  ${desc} ready (${elapsed}s)"; return 0; fi
    sleep 2; elapsed=$(( elapsed + 2 ))
  done
  fail "${desc} did not become ready within ${timeout}s"
}

# duckdb -c wrapper that returns clean stdout. Always exits 0 — callers must
# inspect the result string. Suppresses "table doesn't exist" errors during
# polling so set -euo pipefail doesn't kill the loop.
duck() {
  docker compose exec -T duckdb duckdb -noheader -list -c "
INSTALL iceberg;        LOAD iceberg;
INSTALL httpfs;         LOAD httpfs;
CREATE SECRET seaweed (TYPE S3, KEY_ID 'admin', SECRET 'password', ENDPOINT 'seaweedfs:9000', URL_STYLE 'path', USE_SSL false, REGION 'us-east-1');
ATTACH '' AS lake (TYPE iceberg, ENDPOINT 'http://iceberg-rest:8181', AUTHORIZATION_TYPE 'none');
$1
" 2>/dev/null || true
}

# Poll the table count until it reaches the expected value, or timeout.
wait_for_rows() {
  local table=$1; local expected=$2; local timeout=$3
  local elapsed=0 actual=0
  while (( elapsed < timeout )); do
    actual=$(duck "SELECT count(*) FROM ${table};" | tail -1 | tr -d '[:space:]')
    # When the table doesn't exist yet, duckdb's last stdout line is "true"
    # (from CREATE SECRET). Treat any non-numeric result as 0 and keep polling.
    [[ "$actual" =~ ^[0-9]+$ ]] || actual=0
    if [[ "$actual" == "$expected" ]]; then green "  ${table} reached ${expected} rows (${elapsed}s)"; return 0; fi
    sleep 3; elapsed=$(( elapsed + 3 ))
  done
  fail "${table} reached only ${actual} rows after ${timeout}s (expected ${expected})"
}

# Variant tables can't be read by DuckDB's iceberg extension. Instead, poll
# SeaweedFS for at least one parquet data file under the given namespace/table.
wait_for_data_files() {
  local namespace=$1; local table=$2; local timeout=$3
  local elapsed=0 count=0
  while (( elapsed < timeout )); do
    count=$(docker compose exec -T mc mc ls --recursive "seaweedfs/warehouse/${namespace}/${table}/data/" 2>/dev/null | grep -c '\.parquet$' || true)
    if (( count > 0 )); then green "  ${namespace}.${table} has ${count} data file(s) (${elapsed}s)"; return 0; fi
    sleep 3; elapsed=$(( elapsed + 3 ))
  done
  fail "${namespace}.${table} has no data files after ${timeout}s"
}

# ----------------------------------------------------------------------------
# 0. Fresh stack
# ----------------------------------------------------------------------------
phase "Bringing up a fresh stack"
docker compose down -v >/dev/null 2>&1 || true
docker compose up -d >/dev/null

wait_for 60 "kafka-connect REST"     curl -sf http://localhost:8083/
wait_for 60 "iceberg-rest catalog"   curl -sf http://localhost:8181/v1/config

# ----------------------------------------------------------------------------
# 1. Assert the plugin loaded with the right version
# ----------------------------------------------------------------------------
phase "Verifying connector plugin"
plugin_json=$(curl -s http://localhost:8083/connector-plugins | jq '.[] | select(.class == "org.apache.iceberg.connect.IcebergSinkConnector")')
echo "$plugin_json" | jq .
plugin_version=$(echo "$plugin_json" | jq -r .version)
[[ "$plugin_version" == "1.11.0" ]] || fail "Connector plugin version is '${plugin_version}', expected '1.11.0'"
green "  Plugin version = 1.11.0"

# ----------------------------------------------------------------------------
# 2. TEST: basic flat schema → demo.events
# ----------------------------------------------------------------------------
phase "TEST 1: basic flat schema → demo.events"
curl -s -X POST -H "Content-Type: application/json" --data @connector.json http://localhost:8083/connectors >/dev/null
wait_for 30 "iceberg-sink RUNNING" bash -c \
  '[[ $(curl -s http://localhost:8083/connectors/iceberg-sink/status | jq -r .connector.state) == "RUNNING" ]]'

yellow "  Producing 10 records..."
docker compose exec -T schema-registry \
  kafka-avro-console-producer \
    --bootstrap-server broker:9092 \
    --topic events \
    --property schema.registry.url=http://schema-registry:8081 \
    --property value.schema="$(cat schema.avsc)" \
  < sample-events.jsonl >/dev/null 2>&1

yellow "  Waiting for commit (typically 60-90s — coordinator/worker handshake spans several commit cycles)..."
wait_for_rows "lake.demo.events" "10" 300

yellow "  Sample rows:"
duck "SELECT id, user, action FROM lake.demo.events ORDER BY id LIMIT 3;"

# ----------------------------------------------------------------------------
# 3. TEST: VARIANT type → demo.events_variant
# ----------------------------------------------------------------------------
phase "TEST 2: VARIANT type → demo.events_variant"

yellow "  Pre-creating demo.events_variant with a VARIANT column..."
http_status=$(curl -s -o /tmp/variant-create.out -w '%{http_code}' \
  -X POST -H "Content-Type: application/json" \
  --data @create-variant-table.json \
  http://localhost:8181/v1/namespaces/demo/tables)
if [[ "$http_status" != "200" && "$http_status" != "201" ]]; then
  cat /tmp/variant-create.out
  fail "create-table returned HTTP ${http_status}"
fi
green "  Table created (HTTP ${http_status})"

curl -s -X POST -H "Content-Type: application/json" --data @connector-variant.json http://localhost:8083/connectors >/dev/null
wait_for 30 "iceberg-sink-variant RUNNING" bash -c \
  '[[ $(curl -s http://localhost:8083/connectors/iceberg-sink-variant/status | jq -r .connector.state) == "RUNNING" ]]'

yellow "  Producing 5 records with nested metadata (→ VARIANT)..."
docker compose exec -T schema-registry \
  kafka-avro-console-producer \
    --bootstrap-server broker:9092 \
    --topic events-variant \
    --property schema.registry.url=http://schema-registry:8081 \
    --property value.schema="$(cat schema-variant.avsc)" \
  < sample-events-variant.jsonl >/dev/null 2>&1

yellow "  Waiting for variant data files in SeaweedFS (DuckDB's iceberg extension can't read v3 variant columns yet)..."
wait_for_data_files "demo" "events_variant" 300

yellow "  Verifying connector reported committed-to-1-table for variant sink:"
if docker compose logs kafka-connect 2>&1 | grep -q "Coordinator iceberg-sink-variant-0 completed commit .* committed to 1 table"; then
  green "  Coordinator reported committed to 1 table"
else
  fail "Coordinator did not report a successful commit for variant sink"
fi

yellow "  Parquet files written for variant table:"
docker compose exec -T mc mc ls --recursive seaweedfs/warehouse/demo/events_variant/data/ 2>/dev/null | head -3 || true

# ----------------------------------------------------------------------------
# Done
# ----------------------------------------------------------------------------
phase "PASS"
green "Both tests passed. Stack is left running so you can inspect."
green "Tear down with:  docker compose down -v"
