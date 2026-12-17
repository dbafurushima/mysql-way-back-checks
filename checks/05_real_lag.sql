-- 05. Lag per transaction, not Seconds_Behind_Source.
-- Run on a replica (works on intermediate replicas too). MySQL 8.0 and 8.4.
--
-- ORIGINAL_COMMIT_TIMESTAMP is the commit time on the server where the
-- transaction was born, so the number stays meaningful across relay chains.
-- What it measures: how long the LAST transaction each worker applied took
-- from birth to end of apply. It is not the current age of the queue: an idle
-- worker keeps showing its last value. Trust it only when both timestamps are
-- valid (not 0) and the clocks of origin and replica are synchronised.

SELECT CHANNEL_NAME, WORKER_ID,
       LAST_APPLIED_TRANSACTION,
       CASE WHEN LAST_APPLIED_TRANSACTION_ORIGINAL_COMMIT_TIMESTAMP > '1970-01-01 00:00:01'
             AND LAST_APPLIED_TRANSACTION_END_APPLY_TIMESTAMP > '1970-01-01 00:00:01' THEN
       TIMESTAMPDIFF(MICROSECOND,
                     LAST_APPLIED_TRANSACTION_ORIGINAL_COMMIT_TIMESTAMP,
                     LAST_APPLIED_TRANSACTION_END_APPLY_TIMESTAMP) / 1e6 END AS last_trx_end_to_end_s,
       APPLYING_TRANSACTION
FROM performance_schema.replication_applier_status_by_worker
ORDER BY CHANNEL_NAME, WORKER_ID;

-- Where is the delay? Received vs applied.
SELECT c.CHANNEL_NAME,
       c.SERVICE_STATE                AS receiver_state,
       c.LAST_QUEUED_TRANSACTION,
       c.LAST_ERROR_NUMBER            AS receiver_error
FROM performance_schema.replication_connection_status c
ORDER BY c.CHANNEL_NAME;
-- A transaction received but not yet applied does not name the bottleneck by
-- itself. Compare over several samples: if LAST_QUEUED_TRANSACTION keeps moving
-- while the workers' LAST_APPLIED_TRANSACTION falls behind, look at the applier;
-- if nothing new is queued while the source keeps committing, look at the
-- network or the source.
