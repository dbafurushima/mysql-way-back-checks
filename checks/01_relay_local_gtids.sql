-- 01. No GTID may be born on a relay (intermediate replica).
-- Run on the relay. MySQL 8.0 and 8.4.
--
-- If the relay's own server_uuid appears in gtid_executed, something was written
-- locally with binary logging on (a GRANT, a CREATE USER, a hot fix...).
-- That GTID flows downstream and never exists on the source, so any later
-- "does the old primary have everything?" check can never close.

SELECT @@server_uuid AS relay_uuid,
       LOCATE(@@server_uuid, @@GLOBAL.gtid_executed) > 0 AS relay_has_local_gtids,
       @@GLOBAL.gtid_executed AS executed_set;

-- Stronger check: paste the union of the sources' gtid_executed below.
-- Anything left over was born here (or came from an unexpected source).
SET @from_sources = '';   -- e.g. 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa:1-500'
SELECT GTID_SUBTRACT(@@GLOBAL.gtid_executed, @from_sources) AS not_from_sources;

-- Maintenance on the relay without creating GTIDs (session only):
--   SET SESSION sql_log_bin = 0;   -- requires SYSTEM_VARIABLES_ADMIN or SESSION_VARIABLES_ADMIN
--   ... DCL ...
--   SET SESSION sql_log_bin = 1;
-- Keep super_read_only = ON on the relay and alert when relay_has_local_gtids = 1.
