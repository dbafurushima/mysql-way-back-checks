-- 06. Compare content, not only history.
-- Run the SAME query on both sides, at the SAME logical point
-- (same gtid_executed on both, writes suspended), per key range.
-- Avoid CHECKSUM TABLE across versions: its value depends on the row format.

SET SESSION time_zone = '+00:00';   -- temporal values rendered the same way on both sides

SELECT COUNT(*) AS row_count,
       SUM(CRC32(CONCAT_WS('#', id, item, balance, updated_at,
           CONCAT(ISNULL(item), ISNULL(balance), ISNULL(updated_at))))) AS summary
FROM stock                     -- replace with your table and columns
WHERE id BETWEEN 1 AND 50000;  -- iterate over primary key ranges

-- Why the ISNULL markers: CONCAT_WS skips NULLs, so ('a', NULL, 'b') and
-- ('a', 'b', NULL) would produce the same string without them.
SELECT CONCAT_WS('#', 'a', NULL, 'b') AS first_value,
       CONCAT_WS('#', 'a', 'b', NULL) AS second_value;

-- Text columns that may contain the delimiter need more: ('a#b', 'c') and
-- ('a', 'b#c') both become 'a#b#c'. Encode each field as null flag, byte length
-- and value, e.g. CONCAT(ISNULL(item), ':', LENGTH(item), ':', item).

-- A matching summary is triage, not proof. CRC32 is 32 bits and linear, so two
-- different rows can collide. Same id, balance and timestamp, different item:
SELECT CRC32(CONCAT_WS('#', 7, 'CU31WD7G4', 17, '2026-12-17 10:00:00.000000', '000')) AS side_a,
       CRC32(CONCAT_WS('#', 7, 'WKYX0ILH3', 17, '2026-12-17 10:00:00.000000', '000')) AS side_b;
-- Both return 3332604510 (MySQL 8.4.13). SHA2(..., 256) of the same strings differs.

-- Report one of four verdicts per range:
--   divergent                 a difference was found
--   no divergence detected    summaries matched (a collision is still possible)
--   proven equal in range     rows compared by key and column
--   inconclusive              interrupted read, unread range, or the measured server changed
-- Inconclusive never counts as equal.
