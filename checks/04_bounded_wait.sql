-- 04. Never wait without a timeout.
-- Run on each hop after suspending application writes on the source.
-- Returns 0 when the set was reached, 1 when the timeout expired.

SET @due = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:41-47';   -- compute with checks/03
SELECT WAIT_FOR_EXECUTED_GTID_SET(@due, 60) AS timed_out;

-- Pair it with a marker row written on the source after writes are suspended,
-- and read the marker on every hop: GTIDs prove history, the marker proves arrival.
--   INSERT INTO control.marker (id, created_at) VALUES (1001, NOW(6));   -- on the source
--   SELECT id, created_at FROM control.marker WHERE id = 1001;           -- on each hop
