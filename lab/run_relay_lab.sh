#!/usr/bin/env bash
# Source -> relay -> target: the same GTID reaches every node, the balance may not.
# Needs Docker. Usage: ./lab/run_relay_lab.sh [8.4|8.0]   (default 8.4)
# Three throwaway containers on a private network, no published ports, fictional data.
# Cases: control (relay matches the source), relay at 19, relay already at 17.
set -euo pipefail
VER="${1:-8.4}"
WAIT_S=60
PW=lab-only-password   # throwaway lab password, never reuse it

sql() { docker exec -i -e MYSQL_PWD="$PW" "$1" mysql -uroot -N -s 2>/dev/null; }
q()   { echo "$2" | sql "$1"; }

run_case() {
  local CASE="$1" RUN NET SRC RLY DST c
  RUN="relaylab-$(date +%s)-$$-$CASE"; NET="$RUN-net"; SRC="$RUN-source"; RLY="$RUN-relay"; DST="$RUN-target"
  for c in "$SRC" "$RLY" "$DST"; do
    if docker container inspect "$c" >/dev/null 2>&1; then echo "Container $c already exists; refusing to touch it." >&2; exit 1; fi
  done
  if docker network inspect "$NET" >/dev/null 2>&1; then echo "Network $NET already exists; refusing to touch it." >&2; exit 1; fi
  CREATED=()
  docker network create "$NET" >/dev/null; CREATED+=("$NET")
  local opts=(--gtid-mode=ON --enforce-gtid-consistency=ON --log-bin=binlog --binlog-format=ROW
              --binlog-row-image=FULL --log-replica-updates=ON --skip-name-resolve)
  local id=1
  for c in "$SRC" "$RLY" "$DST"; do
    docker run -d --name "$c" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" --server-id=$id "${opts[@]}" >/dev/null
    CREATED+=("$c"); id=$((id + 1))
  done
  for c in "$SRC" "$RLY" "$DST"; do
    local ok=0
    for _ in $(seq 1 90); do [[ "$(q "$c" 'SELECT 1' || true)" == "1" ]] && { ok=1; break; }; sleep 2; done
    [[ $ok == 1 ]] || { echo "$c did not accept connections within 180 s." >&2; exit 1; }
  done
  if [[ "$VER" == 8.0* ]]; then RESET="RESET MASTER"; else RESET="RESET BINARY LOGS AND GTIDS"; fi
  for c in "$SRC" "$RLY" "$DST"; do q "$c" "$RESET"; done
  for c in "$SRC" "$RLY"; do
    q "$c" "SET SESSION sql_log_bin = 0; CREATE USER repl@'%' IDENTIFIED BY '$PW'; GRANT REPLICATION SLAVE ON *.* TO repl@'%';"
  done
  q "$RLY" "CHANGE REPLICATION SOURCE TO SOURCE_HOST='$SRC', SOURCE_USER='repl', SOURCE_PASSWORD='$PW', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1 FOR CHANNEL 'hop1'; START REPLICA FOR CHANNEL 'hop1';"
  q "$DST" "CHANGE REPLICATION SOURCE TO SOURCE_HOST='$RLY', SOURCE_USER='repl', SOURCE_PASSWORD='$PW', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1 FOR CHANNEL 'hop2'; START REPLICA FOR CHANNEL 'hop2';"

  wait_all() {   # every node must execute the source set; a timeout stops the lab
    local set w; set=$(q "$SRC" "SELECT @@GLOBAL.gtid_executed" | tr -d '\n')
    for c in "$RLY" "$DST"; do
      w=$(q "$c" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$set', $WAIT_S)" || true)
      [[ "$w" == "0" ]] || { echo "$c did not reach $set within ${WAIT_S} s (returned '${w:-error}')." >&2; exit 1; }
    done
  }
  q "$SRC" "CREATE DATABASE shop; CREATE TABLE shop.stock (id INT PRIMARY KEY, balance INT NOT NULL); INSERT INTO shop.stock VALUES (7, 20);"
  wait_all
  case "$CASE" in   # plant a drift on the relay only, outside the binlog, before the sale
    relay19) q "$RLY" "SET SESSION sql_log_bin = 0; UPDATE shop.stock SET balance = 19 WHERE id = 7;" ;;
    relay17) q "$RLY" "SET SESSION sql_log_bin = 0; UPDATE shop.stock SET balance = 17 WHERE id = 7;" ;;
  esac
  q "$SRC" "UPDATE shop.stock SET balance = balance - 3 WHERE id = 7;"   # the sale
  wait_all
  local set; set=$(q "$SRC" "SELECT @@GLOBAL.gtid_executed" | tr -d '\n')
  local ERRQ="SELECT COUNT(*) FROM performance_schema.replication_applier_status_by_worker WHERE LAST_ERROR_NUMBER <> 0"
  printf '%-9s | GTID covered: relay %s, target %s | balance source %s, relay %s, target %s | channel errors: %s\n' "$CASE" \
    "$(q "$RLY" "SELECT GTID_SUBSET('$set', @@GLOBAL.gtid_executed)")" \
    "$(q "$DST" "SELECT GTID_SUBSET('$set', @@GLOBAL.gtid_executed)")" \
    "$(q "$SRC" 'SELECT balance FROM shop.stock WHERE id = 7')" \
    "$(q "$RLY" 'SELECT balance FROM shop.stock WHERE id = 7')" \
    "$(q "$DST" 'SELECT balance FROM shop.stock WHERE id = 7')" \
    "$(( $(q "$RLY" "$ERRQ") + $(q "$DST" "$ERRQ") ))"
  cleanup; CREATED=()
}

CREATED=()   # only what this run created is removed
cleanup() {
  local c
  for c in "${CREATED[@]}"; do [[ "$c" == *-net ]] || docker rm -f "$c" >/dev/null 2>&1 || true; done
  for c in "${CREATED[@]}"; do [[ "$c" == *-net ]] && docker network rm "$c" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

echo "MySQL $VER: source -> relay -> target, item 7 starts at 20 and the sale takes 3."
for CASE in control relay19 relay17; do run_case "$CASE"; done
echo
echo "In relay17 the GTID crosses the chain with no error, and the target keeps 20."
echo "GTIDs prove history. Only a data comparison proves content."
