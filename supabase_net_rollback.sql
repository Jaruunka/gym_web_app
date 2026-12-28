-- UNUSED FALLBACK ONLY (variant A). Never run for variant B or for a timer rollback.
-- Only before phase 3 or after its removal. Restore effective ACL entries,
-- including original grantors. NULL vs explicit default representation may differ.
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = pg_catalog, pg_temp;
SELECT pg_advisory_xact_lock(7199,1);
DO $$
BEGIN
  IF current_user <> 'postgres' OR current_database() <> 'postgres'
     OR to_regnamespace('gym_rest') IS NOT NULL
     OR EXISTS (SELECT FROM cron.job WHERE jobname='gym-rest-timer-dispatch')
     OR NOT EXISTS (SELECT FROM pg_extension WHERE extname='pg_net' AND extversion='0.20.0')
     OR EXISTS (SELECT FROM pg_attribute WHERE attrelid IN
          ('net._http_response'::regclass,'net.http_request_queue'::regclass)
          AND cardinality(attacl)>0)
  THEN RAISE EXCEPTION 'Check role, database, phase 3, extension version and column grants'; END IF;
END $$;

DO $$
DECLARE g record;
BEGIN
  IF (SELECT nspowner FROM pg_namespace WHERE nspname='gym_net_guard') IS DISTINCT FROM 'postgres'::regrole::oid
     OR EXISTS (SELECT FROM pg_class WHERE relnamespace='gym_net_guard'::regnamespace
                AND relowner <> 'postgres'::regrole)
  THEN RAISE EXCEPTION 'Missing or untrusted ACL archive'; END IF;
  IF EXISTS ((TABLE gym_net_guard.live EXCEPT TABLE gym_net_guard.hardened)
             UNION ALL (TABLE gym_net_guard.hardened EXCEPT TABLE gym_net_guard.live))
  THEN RAISE EXCEPTION 'ACL mismatch'; END IF;
  FOR g IN TABLE gym_net_guard.hardened EXCEPT TABLE gym_net_guard.original
  LOOP
    IF g.is_grantable OR g.recipient NOT IN ('postgres','service_role','supabase_functions_admin','supabase_admin')
    THEN RAISE EXCEPTION 'Unexpected replacement grant'; END IF;
    EXECUTE format('REVOKE %s ON %s %s FROM %s RESTRICT',g.priv,g.kind,g.ident,g.recipient);
  END LOOP;
  FOR g IN TABLE gym_net_guard.original EXCEPT TABLE gym_net_guard.hardened
  LOOP
    IF g.is_grantable OR g.recipient NOT IN ('PUBLIC','anon','authenticated','authenticator')
    THEN RAISE EXCEPTION 'Unexpected original grant'; END IF;
    EXECUTE format('GRANT %s ON %s %s TO %s',g.priv,g.kind,g.ident,g.recipient);
  END LOOP;
  IF EXISTS ((TABLE gym_net_guard.live EXCEPT TABLE gym_net_guard.original)
             UNION ALL (TABLE gym_net_guard.original EXCEPT TABLE gym_net_guard.live))
  THEN RAISE EXCEPTION 'ACL mismatch'; END IF;
END $$;
DROP TABLE gym_net_guard.hardened, gym_net_guard.original;
DROP VIEW gym_net_guard.live;
DROP VIEW gym_net_guard.objects;
DROP SCHEMA gym_net_guard RESTRICT;
COMMIT;
