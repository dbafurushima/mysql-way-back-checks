-- 02. Replication filters do not remove GTIDs.
-- Run on any replica with filters. MySQL 8.0 and 8.4.
--
-- A transaction skipped by a filter is still recorded with its original GTID
-- (as an empty transaction). Source and replica can then report the same
-- gtid_executed and still hold different data.
-- COUNTER counts how many times a rule was used, not how many transactions it
-- discarded: an include rule such as REPLICATE_DO_DB also counts when it lets a
-- transaction through. Watch exclusion rules (REPLICATE_IGNORE_*) and any
-- counter on a channel that should have no filter at all.

SELECT CHANNEL_NAME, FILTER_NAME, FILTER_RULE, CONFIGURED_BY,
       ACTIVE_SINCE, COUNTER
FROM performance_schema.replication_applier_filters
ORDER BY CHANNEL_NAME, FILTER_NAME;

-- Global filters (--replicate-* options or CHANGE REPLICATION FILTER without a channel).
-- They have no counter here; their per-channel copies above carry the COUNTER.
SELECT FILTER_NAME, FILTER_RULE, CONFIGURED_BY, ACTIVE_SINCE
FROM performance_schema.replication_applier_global_filters;
