#!/usr/bin/env bash
# Reproduce "same GTIDs, different data" in about two minutes.
# Needs Docker. Usage: ./lab/run_lab.sh [8.4|8.0]   (default 8.4)
# Everything is local and throwaway: two containers on a private network.
set -euo pipefail
shopt -s inherit_errexit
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

SRC_SET=$(echo "SELECT REPLACE(@@GLOBAL.gtid_executed, '\\n', '')" | sql "$SRC")
[[ -n "$SRC_SET" ]] || { echo "Could not read the source GTID set." >&2; exit 1; }
# 0 = the replica executed the whole set; 1 = timeout; NULL or an error = no verdict. Only 0 lets the lab go on.
WAIT=$(echo "SELECT WAIT_FOR_EXECUTED_GTID_SET('$SRC_SET', $WAIT_S)" | sql "$REP" || true)
if [[ "$WAIT" != "0" ]]; then
  echo "Replica did not reach the source set within ${WAIT_S} s (WAIT_FOR_EXECUTED_GTID_SET returned '${WAIT:-error}')." >&2
  echo "SHOW REPLICA STATUS\\G" | docker exec -i "$REP" mysql -uroot -p"$PW" 2>/dev/null | grep -E 'Running:|Last_.*Error:' >&2 || true
  exit 1
fi

# Every value below is read into a variable, checked, and only then printed.
die() { echo "FAIL: $*" >&2; exit 1; }
val() {   # val NODE SQL: exactly one non-empty line, or the lab stops
  local out
  out=$(echo "$2" | sql "$1") || die "query failed on $1: $2"
  [[ -n "$out" && "$out" != *$'\n'* ]] || die "expected one value on $1: $2 -> '$out'"
  printf '%s' "$out"
}
REP_SET=$(val "$REP" "SELECT REPLACE(@@GLOBAL.gtid_executed, '\n', '')")
COVERS=$(val "$REP" "SELECT GTID_SUBSET('$SRC_SET', @@GLOBAL.gtid_executed)")
SRC_ROWS=$(val "$SRC" "SELECT COUNT(*) FROM lab.audit")
REP_TABLES=$(val "$REP" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'lab' AND table_name = 'audit'")
FILTER=$(val "$REP" "SELECT CONCAT(FILTER_NAME, ' ', FILTER_RULE, ' ', COUNTER) FROM performance_schema.replication_applier_filters WHERE FILTER_NAME = 'REPLICATE_IGNORE_TABLE'")
[[ "$COVERS" == "1" ]]    || die "replica does not cover the source set (GTID_SUBSET = $COVERS)"
[[ "$SRC_ROWS" == "3" ]]  || die "source should have 3 rows in lab.audit, has $SRC_ROWS"
[[ "$REP_TABLES" == "0" ]] || die "lab.audit exists on the replica; the filter did not act as expected"
[[ "${FILTER##* }" -ge 1 ]] || die "filter counter did not move: $FILTER"

echo
echo "== History (GTIDs)"
echo "source : $SRC_SET"
echo "replica: $REP_SET"
echo "replica covers source? $COVERS"
echo
echo "== Content"
echo "source  rows in lab.audit: $SRC_ROWS"
echo "replica rows in lab.audit: table does not exist"
echo
echo "== Why: filter counter on the replica (rule usage, not discards)"
echo "$FILTER"
echo
echo "All expectations held. GTIDs prove history. Only a data comparison proves content."
