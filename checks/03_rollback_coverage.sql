-- 03. Is the old primary still a valid way back?
-- Pure GTID arithmetic: runs on any MySQL 8.0 / 8.4 server, no data needed.
--
-- Scenario: writes moved to a new primary (UUID bbbb...). The old primary
-- follows it through reverse replication. Before sending writes back,
-- prove the old primary has every transaction written since the move.

SET @new_at_cutover = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:1-500';  -- new primary when writes opened
SET @new_now        = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:1-512';  -- new primary, writes suspended
SET @old_primary    = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:1-47,bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb:501-511';

-- Naive question: does the old primary have everything the new one knows?
-- It includes history the old primary never needed (1-500), so a
-- WAIT_FOR_EXECUTED_GTID_SET on this set would never return.
SELECT GTID_SUBTRACT(@new_now, @old_primary) AS naive_missing;

-- Right question: everything written since writes opened on the new primary.
SELECT GTID_SUBTRACT(GTID_SUBTRACT(@new_now, @new_at_cutover), @old_primary) AS missing_on_old_primary,
       GTID_SUBSET(GTID_SUBTRACT(@new_now, @new_at_cutover), @old_primary)   AS safe_to_go_back;
-- Expected: missing = ...:512, safe_to_go_back = 0  -> wait for 512, then re-check.

-- Real use: replace the literals with @@GLOBAL.gtid_executed captured on each side.
