#!/usr/bin/env bash
# Reproduce "same GTIDs, different data" in about two minutes.
# Needs Docker. Usage: ./lab/run_lab.sh [8.4|8.0]   (default 8.4)
# Everything is local and throwaway: two containers on a private network.
set -euo pipefail
VER="${1:-8.4}"
# Unique names per run: the script never touches containers or networks it did not create.
RUN="wayback-$(date +%s)-$$"
NET="$RUN-net"; SRC="$RUN-source"; REP="$RUN-replica"
WAIT_S=60
PW=lab-only-password   # throwaway lab password, never reuse it
for name in "$SRC" "$REP"; do
  if docker container inspect "$name" >/dev/null 2>&1; then echo "Container $name already exists; refusing to touch it." >&2; exit 1; fi
done
if docker network inspect "$NET" >/dev/null 2>&1; then echo "Network $NET already exists; refusing to touch it." >&2; exit 1; fi

CREATED=()   # only what this run created is removed on exit
cleanup() {
  local c
  for c in "${CREATED[@]}"; do [[ "$c" == "$NET" ]] || docker rm -f "$c" >/dev/null 2>&1 || true; done
  if [[ " ${CREATED[*]} " == *" $NET "* ]]; then docker network rm "$NET" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
docker network create "$NET" >/dev/null; CREATED+=("$NET")

opts=(--gtid-mode=ON --enforce-gtid-consistency=ON --log-bin=binlog)
docker run -d --name "$SRC" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" \
  --server-id=1 "${opts[@]}" >/dev/null; CREATED+=("$SRC")
docker run -d --name "$REP" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" \
  --server-id=2 "${opts[@]}" --replicate-ignore-table=lab.audit >/dev/null; CREATED+=("$REP")

sql() { docker exec -i "$1" mysql -uroot -p"$PW" -N -s 2>/dev/null; }
wait_up() {
  for _ in $(seq 1 90); do echo "SELECT 1" | sql "$1" >/dev/null 2>&1 && return 0; sleep 2; done
  echo "$1 did not accept connections within 180 s." >&2; exit 1
}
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
# 0 = the replica executed the whole set; 1 = timeout; NULL or an error = no verdict. Only 0 lets the lab go on.
WAIT=$(echo "SELECT WAIT_FOR_EXECUTED_GTID_SET('$SRC_SET', $WAIT_S)" | sql "$REP" || true)
if [[ "$WAIT" != "0" ]]; then
  echo "Replica did not reach the source set within ${WAIT_S} s (WAIT_FOR_EXECUTED_GTID_SET returned '${WAIT:-error}')." >&2
  echo "SHOW REPLICA STATUS\\G" | docker exec -i "$REP" mysql -uroot -p"$PW" 2>/dev/null | grep -E 'Running:|Last_.*Error:' >&2 || true
  exit 1
fi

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
