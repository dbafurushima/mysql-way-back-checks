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
