-- 04. Never wait without a timeout.
-- Run on each hop after suspending application writes on the source.
-- Returns 0 when the set was reached, 1 when the timeout expired.

-- Wait for the delta due (new_now minus new_at_cutover), not for the global set.
-- checks/03 also returns the residual: the part of the delta still missing.
-- Waiting for the residual or for the whole delta ends at the same moment;
-- waiting for the new primary's global gtid_executed may never end, because it
-- includes history the old primary never needed.
SET @due = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:501-512';   -- delta_due from checks/03
SELECT WAIT_FOR_EXECUTED_GTID_SET(@due, 60) AS timed_out;

-- Pair it with a marker row written on the source after writes are suspended,
-- and read the marker on every hop: GTIDs prove history, the marker proves arrival.
--   INSERT INTO control.marker (id, created_at) VALUES (1001, NOW(6));   -- on the source
--   SELECT id, created_at FROM control.marker WHERE id = 1001;           -- on each hop
