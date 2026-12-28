-- UNUSED FALLBACK ONLY (variant A). Do not run for variant B. Requires a new ACL review.
-- Review audit first, including invoker webhooks, PUBLIC and SET ROLE paths.
-- Run only during a grant/extension maintenance freeze. No concurrent role changes.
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

CREATE SCHEMA gym_net_guard;
REVOKE ALL ON SCHEMA gym_net_guard FROM PUBLIC, anon, authenticated, authenticator, service_role;

-- Store normalized grants, never queue contents. Include every overload.
CREATE VIEW gym_net_guard.objects AS
SELECT 'TABLE'::text AS kind, oid AS obj, oid::regclass::text AS ident,
       relowner AS owner_id, coalesce(relacl,acldefault('r',relowner)) AS acl
FROM pg_class WHERE relnamespace='net'::regnamespace
  AND relname IN ('http_request_queue','_http_response')
UNION ALL
SELECT 'FUNCTION',oid,oid::regprocedure::text,proowner,coalesce(proacl,acldefault('f',proowner))
FROM pg_proc WHERE pronamespace='net'::regnamespace AND prokind='f'
  AND proname IN ('http_post','http_get','http_delete');

CREATE VIEW gym_net_guard.live AS
SELECT o.kind,o.obj,o.ident,o.owner_id,a.grantor,a.grantee,
       CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE quote_ident(r.rolname) END AS recipient,
       a.privilege_type AS priv,a.is_grantable
FROM gym_net_guard.objects o CROSS JOIN LATERAL aclexplode(o.acl) a
LEFT JOIN pg_roles r ON r.oid=a.grantee;

CREATE TABLE gym_net_guard.original AS TABLE gym_net_guard.live;
CREATE TEMP VIEW net_effective AS
SELECT r.oid AS rid,r.rolname,b.*
FROM pg_roles r CROSS JOIN
 (SELECT DISTINCT kind,obj,ident,priv FROM gym_net_guard.original) b
WHERE has_schema_privilege(r.oid,'net','USAGE')
  AND CASE WHEN kind='TABLE' THEN has_table_privilege(r.oid,obj,priv)
           ELSE has_function_privilege(r.oid,obj,priv) END;
CREATE TEMP TABLE net_previous ON COMMIT DROP AS TABLE pg_temp.net_effective;

DO $$
DECLARE g record;
BEGIN
  IF NOT has_schema_privilege('postgres','net','USAGE')
     OR NOT has_function_privilege('postgres','net.http_post(text,jsonb,jsonb,jsonb,integer)','EXECUTE')
     OR (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','authenticator','service_role'))<>4
     OR EXISTS (SELECT FROM gym_net_guard.objects o WHERE NOT EXISTS (
       SELECT FROM pg_depend d JOIN pg_extension e ON e.oid=d.refobjid
       WHERE d.classid=CASE o.kind WHEN 'TABLE' THEN 'pg_class'::regclass ELSE 'pg_proc'::regclass END
         AND d.objid=o.obj AND d.refclassid='pg_extension'::regclass AND d.deptype='e' AND e.extname='pg_net'))
  THEN RAISE EXCEPTION 'Unexpected objects, roles or scheduler access'; END IF;

  FOR g IN SELECT * FROM gym_net_guard.original
    WHERE recipient IN ('PUBLIC','anon','authenticated','authenticator')
  LOOP
    IF g.is_grantable OR NOT pg_has_role(current_user,g.grantor,'USAGE')
    THEN RAISE EXCEPTION 'Grant option or different grantor on %; review with owner',g.ident; END IF;
    EXECUTE format('REVOKE %s ON %s %s FROM %s RESTRICT',g.priv,g.kind,g.ident,g.recipient);
  END LOOP;

  -- Only replace already usable rights lost through PUBLIC for known trusted roles.
  FOR g IN TABLE pg_temp.net_previous EXCEPT TABLE pg_temp.net_effective
  LOOP
    CONTINUE WHEN g.rolname IN ('anon','authenticated','authenticator');
    IF g.rolname NOT IN ('postgres','service_role','supabase_functions_admin','supabase_admin')
    THEN RAISE EXCEPTION 'Review affected role % on %',g.rolname,g.ident; END IF;
    EXECUTE format('GRANT %s ON %s %s TO %I',g.priv,g.kind,g.ident,g.rolname);
  END LOOP;

  IF EXISTS (SELECT FROM pg_roles r CROSS JOIN gym_net_guard.objects o
      WHERE r.rolname IN ('anon','authenticated','authenticator')
      AND CASE WHEN kind='TABLE' THEN has_table_privilege(r.oid,obj,
         'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER,REFERENCES,MAINTAIN')
         ELSE has_function_privilege(r.oid,obj,'EXECUTE') END)
     OR EXISTS (SELECT * FROM pg_temp.net_previous WHERE rolname NOT IN ('anon','authenticated','authenticator')
                EXCEPT TABLE pg_temp.net_effective)
     OR EXISTS (TABLE pg_temp.net_effective EXCEPT TABLE pg_temp.net_previous)
  THEN RAISE EXCEPTION 'Inherited rights, ineffective revoke or unexpected impact'; END IF;
END $$;
DROP VIEW pg_temp.net_effective;
CREATE TABLE gym_net_guard.hardened AS TABLE gym_net_guard.live;
REVOKE ALL ON ALL TABLES IN SCHEMA gym_net_guard FROM PUBLIC, anon, authenticated, authenticator, service_role;
COMMIT;
