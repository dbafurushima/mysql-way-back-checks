-- 03. Does the old primary hold the GTID delta written since the move?
-- Pure GTID arithmetic: runs on any MySQL 8.0 / 8.4 server, no data needed.
-- Scope: one GTID set on one server. It says nothing about the relay, about
-- row content or about writers being isolated; those are separate checks.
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
SET @due = GTID_SUBTRACT(@new_now, @new_at_cutover);                     -- delta due: 501-512
SELECT @due                                AS delta_due,
       GTID_SUBTRACT(@due, @old_primary)   AS residual_missing_on_rds,
       GTID_SUBSET(@due, @old_primary)     AS delta_gtid_covered_on_rds;
-- Expected: delta_due = ...:501-512, residual = ...:512, covered = 0.
-- Wait for the residual (checks/04), then re-check. Covered = 1 is necessary,
-- not sufficient: also check the relay hop, the marker and the content.

-- Real use: replace the literals with @@GLOBAL.gtid_executed captured on each side.
