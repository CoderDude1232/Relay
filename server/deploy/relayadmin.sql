-- The relayadmin Postgres role (docs/ADMIN_PANEL.md). Run once as the
-- postgres superuser, after a relayd with the admin tables has started:
--
--   sudo -u postgres psql -d relay -v ON_ERROR_STOP=1 -f relayadmin.sql
--
-- It connects with peer authentication as the relayadmin system user, so it
-- has no password. It gets counts through two views (which run with relayd's
-- rights) and its own three tables, and nothing else: no account, key,
-- queue, attachment or report rows.

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'relayadmin') THEN
        CREATE ROLE relayadmin LOGIN;
    END IF;
END
$$;

GRANT CONNECT ON DATABASE relay TO relayadmin;
GRANT USAGE ON SCHEMA public TO relayadmin;

GRANT SELECT ON admin_totals, admin_signups_by_day TO relayadmin;

-- Append-only: no UPDATE, DELETE or TRUNCATE.
GRANT SELECT, INSERT ON admin_audit TO relayadmin;
GRANT USAGE ON SEQUENCE admin_audit_id_seq TO relayadmin;

-- UPDATE only for the signature counter and last use.
GRANT SELECT, INSERT, UPDATE ON admin_passkeys TO relayadmin;

-- DELETE spends an enrolment link.
GRANT SELECT, INSERT, DELETE ON admin_enroll_tokens TO relayadmin;

-- Stage 2: the report queue. Read through the two views; the only write is
-- a report's status (column grants; the CHECK constraint limits the values).
GRANT SELECT ON admin_reports, admin_report_content TO relayadmin;
GRANT SELECT (id, status), UPDATE (status) ON reports TO relayadmin;

-- Stage 3b: appeals from banned iPhones, read-only (no token or secret).
-- Approving and declining go through relayd's admin socket.
GRANT SELECT ON admin_appeals TO relayadmin;


-- Blocking a reported account's devices: their ids, dates and state (no
-- tokens). The block itself goes through relayd's admin socket.
GRANT SELECT ON admin_report_devices TO relayadmin;

-- Attachments forwarded with reports: descriptions, and the copies kept
-- (never for child-safety reports). Read only after Show content.
GRANT SELECT ON admin_report_attachments, admin_report_attachment_data TO relayadmin;

-- Known fingerprints of child abuse and terrorist material: the list itself
-- (add, and remove by setting removed_at; rows are never deleted) and which
-- reported files match it. Every change is in the audit log too.
GRANT SELECT, INSERT ON known_hashes TO relayadmin;
GRANT UPDATE (removed_at) ON known_hashes TO relayadmin;
GRANT USAGE ON SEQUENCE known_hashes_id_seq TO relayadmin;
GRANT SELECT ON admin_report_matches TO relayadmin;

-- The Mail tab: read the domain's mail (relayd writes it) and change a
-- received message's status. Replies go through relayd's admin socket.
GRANT SELECT ON mail_messages TO relayadmin;
GRANT UPDATE (status) ON mail_messages TO relayadmin;
