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

== Why: filter counter on the replica
REPLICATE_IGNORE_TABLE  lab.audit  2
```

Same `gtid_executed`, different data. A filtered transaction keeps its GTID (it is recorded as an empty transaction), so every GTID-based check says "in sync".

## Through a relay: same GTID, different balance

```bash
./lab/run_relay_lab.sh 8.4     # or 8.0, about three minutes
```

Source → relay → target, three throwaway containers per case. Item 7 starts at 20 and a sale takes 3. Before the sale, the relay alone is nudged outside the binlog:

```
control   | GTID covered: relay 1, target 1 | balance source 17, relay 17, target 17 | channel errors: 0
relay19   | GTID covered: relay 1, target 1 | balance source 17, relay 17, target 17 | channel errors: 0
relay17   | GTID covered: relay 1, target 1 | balance source 17, relay 17, target 20 | channel errors: 0
```

With the relay already at 17, the update changes nothing there, so the relay logs the GTID without a row event. The target receives the GTID, keeps 20, and every channel stays healthy.

Both labs use unique container and network names per run, remove only what they created, and stop with an error if `WAIT_FOR_EXECUTED_GTID_SET` times out.

## The checks

| File | Question it answers | Run on |
|---|---|---|
| [`checks/01_relay_local_gtids.sql`](checks/01_relay_local_gtids.sql) | Was anything written locally on the relay (intermediate replica)? | relay |
| [`checks/02_filters_keep_gtids.sql`](checks/02_filters_keep_gtids.sql) | Which filters exist, and have they already discarded transactions? | any replica |
| [`checks/03_rollback_coverage.sql`](checks/03_rollback_coverage.sql) | Does the old primary have everything written since the cutover? Why the naive check waits forever. | anywhere (pure GTID math) |
| [`checks/04_bounded_wait.sql`](checks/04_bounded_wait.sql) | Wait for a GTID set with a timeout, and confirm arrival with a marker row. | each hop (GTID_MODE=ON) |
| [`checks/05_real_lag.sql`](checks/05_real_lag.sql) | Real end-to-end lag per transaction, valid across relay chains. | replicas |
| [`checks/06_content_summary.sql`](checks/06_content_summary.sql) | Compare content by key range at the same logical point, NULL-safe. | both sides (template) |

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
