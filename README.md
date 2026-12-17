# mysql-way-back-checks

**GTIDs prove history. They do not prove content.**

Small, copy-paste SQL checks for one question every MySQL migration eventually faces:

> After the first write lands on the new primary, is the old primary still a valid way back?

Tested on **MySQL 8.0 and 8.4**. No tooling to install: plain SQL plus a Docker lab.

## See the problem in two minutes

```bash
./lab/run_lab.sh 8.4     # or 8.0
```

Two throwaway containers, GTID replication, one replication filter. The result:

```
== History (GTIDs)
source : f3f713ca-...:1-8
replica: f3f713ca-...:1-8
replica covers source? 1

== Content
source  rows in lab.audit: 3
replica rows in lab.audit: table does not exist

== Why: filter counter on the replica (rule usage, not discards)
REPLICATE_IGNORE_TABLE lab.audit 2

All expectations held. GTIDs prove history. Only a data comparison proves content.
```

Same `gtid_executed`, different data. A filtered transaction keeps its GTID (it is recorded as an empty transaction), so every GTID-based check says "in sync". The script reads every value into a variable and checks it before printing; any unexpected answer stops it with exit 1.

## Through a relay: same GTID, different balance

```bash
./lab/run_relay_lab.sh 8.4     # or 8.0, about three minutes
```

Source → relay → target, three throwaway containers per case. Item 7 starts at 20 and a sale takes 3. Before the sale, the relay alone is nudged outside the binlog. Balances are source/relay/target:

```
control  | before 20/20/20 | after 17/17/17 | sale 4 | relay/target group row/row   | images 20>17/20>17/20>17 | hop1, hop2 healthy
relay19  | before 20/19/20 | after 17/17/17 | sale 4 | relay/target group row/row   | images 20>17/19>17/20>17 | hop1, hop2 healthy
relay17  | before 20/17/20 | after 17/17/20 | sale 4 | relay/target group none/none | images 20>17/none/none | hop1, hop2 healthy
```

With the relay at 19, its binlog carries `19>17` under the source's GTID and the target still lands on 17. With the relay already at 17, the update changes nothing there, so the relay logs the GTID as `BEGIN`/`COMMIT` with no row event. The target receives the GTID, keeps 20, and every channel stays healthy.

What the lab isolates: how a relay applies and republishes one ROW event. What it does not simulate: a seed (all three servers start empty and are initialised by replication), a cloud cutover, or file/position on the first hop (both hops use GTID auto-position). Each case creates new servers, so "same GTID" holds between the nodes of one case.

The script checks before it reports. Every query result is read into a variable and must be exactly one value; balances are compared with the expected table before and after the sale; receiver, coordinator and workers of `hop1` and `hop2` must be `ON` with no error. Before cleanup it saves, per case, the server version, the sale GTID, the sale group from `SHOW BINLOG EVENTS` on every node and a copy of every binlog (`./relay-lab-evidence-<timestamp>`, or `EVIDENCE_DIR`). A missing or unterminated sale group is inconclusive and stops the lab. The official server image has no `mysqlbinlog`; if it is on your `PATH`, or you point `MYSQLBINLOG_CONTAINER` at a container that has it, the row images are decoded and checked too (the `images` column).

Both labs use unique container and network names per run, remove only what they created, and stop with an error if `WAIT_FOR_EXECUTED_GTID_SET` times out or any expectation fails.

## The checks

| File | Question it answers | Run on |
|---|---|---|
| [`checks/01_relay_local_gtids.sql`](checks/01_relay_local_gtids.sql) | Was anything written locally on the relay (intermediate replica)? | relay |
| [`checks/02_filters_keep_gtids.sql`](checks/02_filters_keep_gtids.sql) | Which filters exist, and have they already discarded transactions? | any replica |
| [`checks/03_rollback_coverage.sql`](checks/03_rollback_coverage.sql) | Does the old primary hold the GTID delta written since the cutover? Why the naive check waits forever. GTID coverage only: not the relay, not content, not writer isolation. | anywhere (pure GTID math) |
| [`checks/04_bounded_wait.sql`](checks/04_bounded_wait.sql) | Wait for a GTID set with a timeout, and confirm arrival with a marker row. | each hop (GTID_MODE=ON) |
| [`checks/05_real_lag.sql`](checks/05_real_lag.sql) | End-to-end time of the last transaction each worker applied, valid across relay chains (not the current queue age). | replicas |
| [`checks/06_content_summary.sql`](checks/06_content_summary.sql) | Triage content by key range at the same logical cut of the scope, NULL-safe. A match is not proof. | both sides (template) |

## Rules of thumb behind them

1. A binlog file/position belongs to the server that wrote it. Translate between hops with GTIDs; never copy coordinates.
2. No GTID may be born on a relay. Prepare accounts and time zone tables before turning on `super_read_only` (it blocks `CREATE USER` even with `sql_log_bin = 0`). Later maintenance: a short window with `super_read_only = OFF` (`read_only` stays on) and `sql_log_bin = 0`, then turn it back on. Alert on the relay's own UUID.
3. Filters are part of the contract. List them, watch `COUNTER` (rule usage, not discards), and never assume "same GTIDs" means "same rows".
4. Ask the right rollback question: `GTID_SUBTRACT(GTID_SUBTRACT(new_now, new_at_cutover), old_primary)`.
5. Every wait has a timeout. Every proof has a marker.

## Background

These checks come from a real two-stage migration (Amazon RDS for MySQL 8.0 → 8.4 with Blue/Green, then RDS 8.4 → MySQL HeatWave 8.4 on OCI through a relay, with reverse replication armed before the cutover). The full write-up, with 17 diagrams, the switchover runbook and a FAQ:

- English: https://furushima.com.br/en/blog/rds-mysql-to-heatwave-oci-blue-green-relay/
- Português: https://furushima.com.br/blog/rds-mysql-heatwave-oci-blue-green-relay/

All values in this repository are synthetic.

## Contributing

Found a case where these checks lie to you? Open an issue with the MySQL version and a minimal reproduction. That is exactly the kind of failure this repository exists to document.

## License

MIT, see [LICENSE](LICENSE).
