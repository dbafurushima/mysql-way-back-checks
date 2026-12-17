#!/usr/bin/env bash
# Source -> relay -> target: the same GTID reaches every node, the balance may not.
# Needs Docker. Usage: ./lab/run_relay_lab.sh [8.4|8.0]   (default 8.4)
# Three throwaway containers per case on a private network, no published ports, fictional data.
# Cases: control (relay matches the source), relay at 19, relay already at 17.
#
# What the lab isolates: how a relay applies and republishes one ROW event.
# What it does not simulate: the seed (all three servers start empty and are
# initialised by replication), the AWS -> OCI cutover, file/position on the
# first hop (both hops use GTID auto-position here). Each case creates new
# servers, so "same GTID" holds between the nodes of one case only.
#
# The script asserts every expectation before it prints a verdict. A failed
# query, an empty or ambiguous answer, an unhealthy channel or a value outside
# the expected table stops the lab with exit 1. Evidence (version, sale GTID,
# the sale group from SHOW BINLOG EVENTS, a copy of every binlog) is saved before
# cleanup. With mysqlbinlog available, the row images are decoded and asserted too.
set -euo pipefail
shopt -s inherit_errexit   # a failure inside $(...) stops the lab too
VER="${1:-8.4}"
WAIT_S=60
PW=lab-only-password   # throwaway lab password, never reuse it
EVIDENCE="${EVIDENCE_DIR:-./relay-lab-evidence-$(date +%Y%m%d-%H%M%S)}"

die() { echo "FAIL: $*" >&2; exit 1; }
sql() { docker exec -i -e MYSQL_PWD="$PW" "$1" mysql -uroot -N -s; }
q()   { echo "$2" | sql "$1"; }            # statements whose output is not checked
# val NODE SQL: exactly one non-empty line, or the lab stops.
val() {
  local out
  out=$(echo "$2" | sql "$1" 2>&1) || die "query failed on $1: $2 -> $out"
  [[ -n "$out" ]] || die "empty answer on $1: $2"
  [[ "$out" != *$'\n'* ]] || die "more than one row on $1: $2 -> $(echo "$out" | tr '\n' ' ')"
  printf '%s' "$out"
}
expect() { [[ "$2" == "$3" ]] || die "$1: expected '$3', observed '$2'"; }

# Expected balances: before the sale and after it, as source/relay/target.
declare -A PRE=( [control]=20/20/20 [relay19]=20/19/20 [relay17]=20/17/20 )
declare -A POST=( [control]=17/17/17 [relay19]=17/17/17 [relay17]=17/17/20 )
# Sale group in the relay / target binlog: "row" = carries a row event, "none" = GTID without a row event.
declare -A ROWS=( [control]=row/row [relay19]=row/row [relay17]=none/none )
# When mysqlbinlog is available: balance before>after in each binlog (source/relay/target).
# Each server logs the before image from its own row, so the target logs 20>17 in relay19.
declare -A IMAGES=( [control]="20>17/20>17/20>17" [relay19]="20>17/19>17/20>17" [relay17]="20>17/none/none" )

balances() { local s r t; s=$(val "$SRC" "$BAL"); r=$(val "$RLY" "$BAL"); t=$(val "$DST" "$BAL"); echo "$s/$r/$t"; }

# channel_ok NODE CHANNEL: receiver ON, coordinator ON (when present), every worker ON, no error anywhere.
channel_ok() {
  local n="$1" ch="$2" r
  r=$(val "$n" "SELECT CONCAT(SERVICE_STATE, ':', LAST_ERROR_NUMBER) FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = '$ch'")
  expect "$n receiver $ch" "$r" "ON:0"
  r=$(val "$n" "SELECT CONCAT(COUNT(*), ':', COALESCE(SUM(SERVICE_STATE <> 'ON' OR LAST_ERROR_NUMBER <> 0), 0)) FROM performance_schema.replication_applier_status_by_coordinator WHERE CHANNEL_NAME = '$ch'")
  [[ "${r#*:}" == "0" ]] || die "$n coordinator $ch unhealthy ($r)"
  r=$(val "$n" "SELECT CONCAT(COUNT(*), ':', COALESCE(SUM(SERVICE_STATE <> 'ON' OR LAST_ERROR_NUMBER <> 0), 0)) FROM performance_schema.replication_applier_status_by_worker WHERE CHANNEL_NAME = '$ch'")
  [[ "${r%%:*}" -ge 1 && "${r#*:}" == "0" ]] || die "$n workers $ch unhealthy (workers:bad = $r)"
}

# sale_group NODE DIR NAME: save the sale group as listed by SHOW BINLOG EVENTS and a copy of the
# node's binlogs; print "row" when the group carries a row event, "none" when it does not.
# A missing or unterminated group makes the case inconclusive and stops the lab.
sale_group() {
  local n="$1" dir="$2" name="$3" f files out
  files=$(val_rows "$n" "SHOW BINARY LOGS" | awk '{print $1}')
  out="$dir/${name}_events.txt"; : > "$out"
  for f in $files; do
    echo "SHOW BINLOG EVENTS IN '$f'" | sql "$n" | awk -F'\t' -v g="GTID_NEXT= '$SALE'" '
      index($6, g) {on=1} on {print} on && ($3 == "Xid" || ($3 == "Query" && $6 == "COMMIT")) {exit}' >> "$out" \
      || die "SHOW BINLOG EVENTS failed on $n"
    MSYS_NO_PATHCONV=1 docker cp "$n:/var/lib/mysql/$f" "$dir/${name}_$f" >/dev/null || die "could not copy $f from $n"
  done
  grep -q "GTID_NEXT= '$SALE'" "$out" || die "inconclusive: sale group $SALE not found in the binlogs of $n (see $out)"
  awk -F'\t' '$3 == "Xid" || ($3 == "Query" && $6 == "COMMIT") {f=1} END {exit !f}' "$out" \
    || die "inconclusive: the sale group on $n has no end (see $out)"
  if awk -F'\t' '$3 ~ /^Update_rows/ {f=1} END {exit !f}' "$out"; then echo row; else echo none; fi
}
val_rows() { local out; out=$(echo "$2" | sql "$1") || die "query failed on $1: $2"; [[ -n "$out" ]] || die "empty answer on $1: $2"; printf '%s\n' "$out"; }

# Optional row decoding: mysqlbinlog on this host, or MYSQLBINLOG_CONTAINER=<a container that has it>.
# The official server image does not ship mysqlbinlog. Prints "BEFORE>AFTER" for balance, or "none".
decode_sale() {
  local dir="$1" name="$2" out="$1/${2}_decoded.txt" files
  files=$(ls "$dir/${name}"_binlog.[0-9]*)
  if [[ -n "${MYSQLBINLOG_CONTAINER:-}" ]]; then
    local f; for f in $files; do MSYS_NO_PATHCONV=1 docker cp "$f" "$MYSQLBINLOG_CONTAINER:/tmp/$(basename "$f")" >/dev/null; done
    MSYS_NO_PATHCONV=1 docker exec "$MYSQLBINLOG_CONTAINER" sh -c "mysqlbinlog --no-defaults --include-gtids='$SALE' -vv --base64-output=DECODE-ROWS /tmp/${name}_binlog.[0-9]*; rm -f /tmp/${name}_binlog.[0-9]*" > "$out" 2>&1 \
      || die "mysqlbinlog failed in $MYSQLBINLOG_CONTAINER"
  else
    # shellcheck disable=SC2086
    mysqlbinlog --no-defaults --include-gtids="$SALE" -vv --base64-output=DECODE-ROWS $files > "$out" 2>&1 || die "mysqlbinlog failed"
  fi
  grep -q "GTID_NEXT= '$SALE'" "$out" || die "inconclusive: decoded output of $name has no sale group (see $out)"
  if ! grep -q '^### UPDATE `shop`.`stock`' "$out"; then echo none; return; fi
  local before after
  before=$(awk '/^### WHERE/{w=1} /^### SET/{w=0} w && /@2=/{sub(/.*@2=/,""); print $1; exit}' "$out")
  after=$(awk '/^### SET/{s=1} s && /@2=/{sub(/.*@2=/,""); print $1; exit}' "$out")
  echo "${before}>${after}"
}
can_decode() { [[ -n "${MYSQLBINLOG_CONTAINER:-}" ]] || command -v mysqlbinlog >/dev/null 2>&1; }

run_case() {
  local CASE="$1" RUN NET c id
  RUN="relaylab-$(date +%s)-$$-$CASE"; NET="$RUN-net"; SRC="$RUN-source"; RLY="$RUN-relay"; DST="$RUN-target"
  for c in "$SRC" "$RLY" "$DST"; do
    if docker container inspect "$c" >/dev/null 2>&1; then die "container $c already exists; refusing to touch it"; fi
  done
  if docker network inspect "$NET" >/dev/null 2>&1; then die "network $NET already exists; refusing to touch it"; fi
  CREATED=()
  docker network create "$NET" >/dev/null; CREATED+=("$NET")
  local opts=(--gtid-mode=ON --enforce-gtid-consistency=ON --log-bin=binlog --binlog-format=ROW
              --binlog-row-image=FULL --log-replica-updates=ON --skip-name-resolve)
  id=1
  for c in "$SRC" "$RLY" "$DST"; do
    docker run -d --name "$c" --network "$NET" -e MYSQL_ROOT_PASSWORD="$PW" "mysql:$VER" --server-id=$id "${opts[@]}" >/dev/null
    CREATED+=("$c"); id=$((id + 1))
  done
  for c in "$SRC" "$RLY" "$DST"; do
    local ok=0
    for _ in $(seq 1 90); do [[ "$(q "$c" 'SELECT 1' 2>/dev/null || true)" == "1" ]] && { ok=1; break; }; sleep 2; done
    [[ $ok == 1 ]] || die "$c did not accept connections within 180 s"
  done
  if [[ "$VER" == 8.0* ]]; then RESET="RESET MASTER"; else RESET="RESET BINARY LOGS AND GTIDS"; fi
  for c in "$SRC" "$RLY" "$DST"; do q "$c" "$RESET"; done
  for c in "$SRC" "$RLY"; do
    q "$c" "SET SESSION sql_log_bin = 0; CREATE USER repl@'%' IDENTIFIED BY '$PW'; GRANT REPLICATION SLAVE ON *.* TO repl@'%';"
  done
  q "$RLY" "CHANGE REPLICATION SOURCE TO SOURCE_HOST='$SRC', SOURCE_USER='repl', SOURCE_PASSWORD='$PW', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1 FOR CHANNEL 'hop1'; START REPLICA FOR CHANNEL 'hop1';"
  q "$DST" "CHANGE REPLICATION SOURCE TO SOURCE_HOST='$RLY', SOURCE_USER='repl', SOURCE_PASSWORD='$PW', SOURCE_AUTO_POSITION=1, GET_SOURCE_PUBLIC_KEY=1 FOR CHANNEL 'hop2'; START REPLICA FOR CHANNEL 'hop2';"

  wait_all() {   # relay and target must execute the whole source set and cover it
    local set w
    set=$(val "$SRC" "SELECT REPLACE(@@GLOBAL.gtid_executed, '\n', '')")
    for c in "$RLY" "$DST"; do
      w=$(val "$c" "SELECT WAIT_FOR_EXECUTED_GTID_SET('$set', $WAIT_S)")
      expect "$c wait for $set" "$w" "0"
      w=$(val "$c" "SELECT GTID_SUBSET('$set', @@GLOBAL.gtid_executed)")
      expect "$c covers source" "$w" "1"
    done
  }
  BAL="SELECT balance FROM shop.stock WHERE id = 7"
  q "$SRC" "CREATE DATABASE shop; CREATE TABLE shop.stock (id INT PRIMARY KEY, balance INT NOT NULL); INSERT INTO shop.stock VALUES (7, 20);"
  wait_all
  case "$CASE" in   # plant a drift on the relay only, outside the binlog, before the sale
    relay19) q "$RLY" "SET SESSION sql_log_bin = 0; UPDATE shop.stock SET balance = 19 WHERE id = 7;" ;;
    relay17) q "$RLY" "SET SESSION sql_log_bin = 0; UPDATE shop.stock SET balance = 17 WHERE id = 7;" ;;
  esac
  local pre; pre=$(balances)
  expect "$CASE preparation (source/relay/target)" "$pre" "${PRE[$CASE]}"

  local before after
  before=$(val "$SRC" "SELECT REPLACE(@@GLOBAL.gtid_executed, '\n', '')")
  q "$SRC" "UPDATE shop.stock SET balance = balance - 3 WHERE id = 7;"   # the sale
  after=$(val "$SRC" "SELECT REPLACE(@@GLOBAL.gtid_executed, '\n', '')")
  SALE=$(val "$SRC" "SELECT GTID_SUBTRACT('$after', '$before')")   # one writer, one statement: one GTID
  [[ "$SALE" =~ ^[0-9a-f-]{36}:[0-9]+$ ]] || die "the sale did not produce exactly one GTID (got '$SALE')"
  wait_all
  channel_ok "$RLY" hop1
  channel_ok "$DST" hop2
  local got; got=$(balances)
  expect "$CASE after the sale (source/relay/target)" "$got" "${POST[$CASE]}"

  local dir="$EVIDENCE/$CASE"; mkdir -p "$dir"
  local v; v=$(val "$SRC" "SELECT VERSION()"); echo "$v" > "$dir/version.txt"
  echo "$SALE" > "$dir/sale_gtid.txt"
  local gs gr gt img="not decoded (no mysqlbinlog)"
  gs=$(sale_group "$SRC" "$dir" source); gr=$(sale_group "$RLY" "$dir" relay); gt=$(sale_group "$DST" "$dir" target)
  expect "$CASE source sale group" "$gs" "row"
  expect "$CASE sale group in relay/target binlog" "$gr/$gt" "${ROWS[$CASE]}"
  if can_decode; then
    local is ir it
    is=$(decode_sale "$dir" source); ir=$(decode_sale "$dir" relay); it=$(decode_sale "$dir" target)
    img="$is/$ir/$it"
    expect "$CASE row images source/relay/target" "$img" "${IMAGES[$CASE]}"
  fi

  printf '%-8s | before %-8s | after %-8s | sale %s | relay/target group %-9s | images %s | hop1, hop2 healthy\n' \
    "$CASE" "${PRE[$CASE]}" "$got" "${SALE#*:}" "$gr/$gt" "$img"
  cleanup; CREATED=()
}

CREATED=()   # only what this run created is removed
cleanup() {
  local c
  for c in "${CREATED[@]}"; do [[ "$c" == *-net ]] || docker rm -f "$c" >/dev/null 2>&1 || true; done
  for c in "${CREATED[@]}"; do [[ "$c" == *-net ]] && docker network rm "$c" >/dev/null 2>&1 || true; done
}
trap cleanup EXIT

mkdir -p "$EVIDENCE"
echo "MySQL $VER: source -> relay -> target, item 7 starts at 20 and the sale takes 3."
echo "Balances are source/relay/target. Evidence: $EVIDENCE"
can_decode || echo "mysqlbinlog not found: row images will not be decoded (set MYSQLBINLOG_CONTAINER or install it)."
for CASE in control relay19 relay17; do run_case "$CASE"; done
echo
echo "All expectations held. In relay17 the sale GTID crossed both hops with healthy channels,"
echo "the relay logged it without a row event, and the target kept 20."
echo "GTIDs prove history. Only a data comparison proves content."
