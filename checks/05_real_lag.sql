-- 05. Lag per transaction, not Seconds_Behind_Source.
-- Run on a replica (works on intermediate replicas too). MySQL 8.0 and 8.4.
--
-- ORIGINAL_COMMIT_TIMESTAMP is the commit time on the server where the
-- transaction was born, so the number stays meaningful across relay chains.

SELECT CHANNEL_NAME, WORKER_ID,
       LAST_APPLIED_TRANSACTION,
       TIMESTAMPDIFF(MICROSECOND,
                     LAST_APPLIED_TRANSACTION_ORIGINAL_COMMIT_TIMESTAMP,
                     LAST_APPLIED_TRANSACTION_END_APPLY_TIMESTAMP) / 1e6 AS end_to_end_lag_s,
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
-- Received but not applied -> the applier is the bottleneck (most common).
-- Not even received        -> look at the network or the source.
