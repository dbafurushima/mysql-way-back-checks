#!/usr/bin/env bash
# Reproduce "same GTIDs, different data" in about two minutes.
# Needs Docker. Usage: ./lab/run_lab.sh [8.4|8.0]   (default 8.4)
# Everything is local and throwaway: two containers on a private network.
set -euo pipefail
VER="${1:-8.4}"
NET=wayback-net; SRC=wayback-source; REP=wayback-replica
PW=lab-only-password   # throwaway lab password, never reuse it

cleanup() { docker rm -f "$SRC" "$REP" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
docker network create "$NET" >/dev/null

opts=(--gtid-mode=ON --enforce-gtid-consistency=ON --log-bin=binlog)
docker run -d --name "$SRC" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" \
  --server-id=1 "${opts[@]}" >/dev/null
docker run -d --name "$REP" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" \
  --server-id=2 "${opts[@]}" --replicate-ignore-table=lab.audit >/dev/null

sql() { docker exec -i "$1" mysql -uroot -p"$PW" -N -s 2>/dev/null; }
wait_up() { until echo "SELECT 1" | sql "$1" >/dev/null 2>&1; do sleep 2; done; }
echo "Starting MySQL $VER source and replica..."; wait_up "$SRC"; wait_up "$REP"
# The image's init scripts already wrote a few local transactions; start both servers clean.
if [[ "$VER" == 8.0* ]]; then RESET="RESET MASTER"; else RESET="RESET BINARY LOGS AND GTIDS"; fi
echo "$RESET" | sql "$SRC"; echo "$RESET" | sql "$REP"

sql "$SRC" <<'SQL'
CREATE USER repl@'%' IDENTIFIED WITH caching_sha2_password BY 'lab-only-password';
GRANT REPLICATION SLAVE ON *.* TO repl@'%';
SQL
sql "$REP" <<SQL
CHANGE REPLICATION SOURCE TO SOURCE_HOST='$SRC', SOURCE_USER='repl',
  SOURCE_PASSWORD='$PW', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1;
START REPLICA;
SQL

sql "$SRC" <<'SQL'
CREATE DATABASE lab;
CREATE TABLE lab.stock (id INT PRIMARY KEY, balance INT);
CREATE TABLE lab.audit (id INT AUTO_INCREMENT PRIMARY KEY, note VARCHAR(50));
INSERT INTO lab.stock VALUES (1, 20), (2, 30);
INSERT INTO lab.audit (note) VALUES ('sale 1'), ('sale 2'), ('sale 3');
UPDATE lab.stock SET balance = balance - 3 WHERE id = 1;
SQL

SRC_SET=$(echo "SELECT @@GLOBAL.gtid_executed" | sql "$SRC" | sed 's/\\n//g' | tr -d '\n')
echo "SELECT WAIT_FOR_EXECUTED_GTID_SET('$SRC_SET', 60)" | sql "$REP" >/dev/null

echo
echo "== History (GTIDs)"
echo "source : $SRC_SET"
echo "replica: $(echo "SELECT @@GLOBAL.gtid_executed" | sql "$REP" | sed 's/\\n//g' | tr -d '\n')"
echo "replica covers source? $(echo "SELECT GTID_SUBSET('$SRC_SET', @@GLOBAL.gtid_executed)" | sql "$REP")"
echo
echo "== Content"
echo "source  rows in lab.audit: $(echo 'SELECT COUNT(*) FROM lab.audit' | sql "$SRC")"
echo "replica rows in lab.audit: $(echo 'SELECT COUNT(*) FROM lab.audit' | sql "$REP" || echo 'table does not exist')"
echo
echo "== Why: filter counter on the replica"
echo "SELECT CHANNEL_NAME, FILTER_NAME, FILTER_RULE, COUNTER FROM performance_schema.replication_applier_filters" | sql "$REP"
echo
echo "GTIDs prove history. Only a data comparison proves content."
