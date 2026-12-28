-- PostgreSQL 17. Read-only catalog audit. Results are limited by the caller's visibility.
-- No command text, function bodies, trigger arguments, credentials or application rows.
BEGIN TRANSACTION READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;

SELECT current_database(), current_user, e.extname, e.extversion,
       e.extowner::regrole AS extension_owner, n.nspname, n.nspowner::regrole AS schema_owner
FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
WHERE e.extname IN ('pg_net','pg_cron','supabase_vault');

-- Effective rights, including those received through PUBLIC or role membership.
SELECT r.rolname, c.oid::regclass AS relation, c.relowner::regrole AS owner,
       has_schema_privilege(r.oid,c.relnamespace,'USAGE') AS schema_usage,
       has_schema_privilege(r.oid,c.relnamespace,'CREATE') AS schema_create,
       has_table_privilege(r.oid,c.oid,'SELECT') AS can_select,
       has_table_privilege(r.oid,c.oid,'INSERT') AS can_insert,
       has_table_privilege(r.oid,c.oid,'UPDATE') AS can_update,
       has_table_privilege(r.oid,c.oid,'DELETE') AS can_delete,
       has_table_privilege(r.oid,c.oid,'TRUNCATE') AS can_truncate,
       has_table_privilege(r.oid,c.oid,'REFERENCES') AS can_reference,
       has_table_privilege(r.oid,c.oid,'TRIGGER') AS can_trigger,
       has_table_privilege(r.oid,c.oid,'MAINTAIN') AS can_maintain,
       has_any_column_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,REFERENCES') AS any_column_access
FROM pg_class c CROSS JOIN pg_roles r
WHERE c.relnamespace='net'::regnamespace AND c.relkind IN ('r','p','v','m','f')
  AND (r.rolname IN ('postgres','anon','authenticated','authenticator','service_role')
       OR has_schema_privilege(r.oid,c.relnamespace,'USAGE'))
ORDER BY 2,1;

SELECT p.oid::regprocedure AS routine, p.proowner::regrole AS owner, p.prosecdef AS definer,
       r.rolname, has_schema_privilege(r.oid,p.pronamespace,'USAGE') AS schema_usage,
       has_function_privilege(r.oid,p.oid,'EXECUTE') AS can_execute
FROM pg_proc p CROSS JOIN pg_roles r
WHERE p.pronamespace='net'::regnamespace AND (r.rolname IN
    ('anon','authenticated','authenticator','postgres','service_role','supabase_functions_admin')
    OR r.rolname LIKE 'supabase%')
ORDER BY 1,4;

-- Direct ACL sources, including implicit defaults (NULL ACL) and column grants.
WITH objects(kind,object_name,owner_id,acl,implicit) AS (
  SELECT 'schema',nspname::text,nspowner,coalesce(nspacl,acldefault('n',nspowner)),nspacl IS NULL
  FROM pg_namespace WHERE nspname IN ('net','vault','cron')
  UNION ALL
  SELECT 'routine',oid::regprocedure::text,proowner,coalesce(proacl,acldefault('f',proowner)),proacl IS NULL
  FROM pg_proc WHERE pronamespace='net'::regnamespace
  UNION ALL
  SELECT 'relation',oid::regclass::text,relowner,
         coalesce(relacl,acldefault(CASE WHEN relkind='S' THEN 's'::"char" ELSE 'r'::"char" END,relowner)),
         relacl IS NULL
  FROM pg_class WHERE relnamespace='net'::regnamespace AND relkind IN ('r','p','S','v','m','f')
  UNION ALL
  SELECT 'column',format('%s.%I',c.oid::regclass,a.attname),c.relowner,a.attacl,false
  FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid
  WHERE c.relnamespace='net'::regnamespace AND a.attacl IS NOT NULL AND NOT a.attisdropped
)
SELECT kind,object_name,owner_id::regrole AS owner,implicit,
       x.grantor::regrole AS grantor,
       CASE WHEN x.grantee=0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END AS grantee,
       x.privilege_type,x.is_grantable
FROM objects CROSS JOIN LATERAL aclexplode(acl) x ORDER BY 1,2,6,7;

-- Conservative impact list. A role may retain access via another grant.
WITH targets AS (
  SELECT oid::regprocedure::text AS ident,coalesce(proacl,acldefault('f',proowner)) AS acl
  FROM pg_proc WHERE pronamespace='net'::regnamespace
    AND proname IN ('http_get','http_post','http_delete')
  UNION ALL
  SELECT oid::regclass::text,coalesce(relacl,acldefault('r',relowner))
  FROM pg_class WHERE relnamespace='net'::regnamespace
    AND relname IN ('http_request_queue','_http_response')
)
SELECT t.ident,a.privilege_type,a.grantor::regrole AS grantor,
       pg_has_role(current_user,a.grantor,'USAGE') AS grantor_rights_available,
       r.rolname AS potentially_affected,has_schema_privilege(r.oid,'net','USAGE') AS schema_usage
FROM targets t CROSS JOIN LATERAL aclexplode(t.acl) a CROSS JOIN pg_roles r
WHERE a.grantee=0 AND r.rolname NOT IN ('anon','authenticated','authenticator')
ORDER BY 1,2,6 DESC,5;

-- Defaults for future objects, including global defaults.
SELECT d.defaclrole::regrole AS creator, coalesce(n.nspname::text,'GLOBAL') AS scope,
       d.defaclobjtype, x.grantor::regrole AS grantor,
       CASE WHEN x.grantee=0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END AS grantee,
       x.privilege_type,x.is_grantable
FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid=d.defaclnamespace
CROSS JOIN LATERAL aclexplode(d.defaclacl) x
WHERE d.defaclnamespace=0 OR n.nspname='net' ORDER BY 1,2,3,5;

-- All reachable membership edges, including SET-only paths (not inherited rights).
WITH RECURSIVE tree(root,member,parent,via,can_inherit,can_set,admin_option) AS (
  SELECT m.member,m.member,m.roleid,ARRAY[m.member,m.roleid],m.inherit_option,m.set_option,m.admin_option
  FROM pg_auth_members m
  WHERE m.member IN (SELECT oid FROM pg_roles WHERE rolname IN
    ('anon','authenticated','authenticator','service_role','postgres'))
  UNION ALL
  SELECT t.root,m.member,m.roleid,t.via||m.roleid,t.can_inherit AND m.inherit_option,
         t.can_set AND m.set_option,m.admin_option
  FROM tree t JOIN pg_auth_members m ON m.member=t.parent WHERE NOT m.roleid=ANY(t.via)
)
SELECT root::regrole,member::regrole,parent::regrole,cardinality(via)-1 AS depth,
       can_inherit,can_set,admin_option FROM tree ORDER BY 1,4,2,3;

-- Objects referencing the net namespace, its routines or relations.
WITH targets AS (
  SELECT 'pg_proc'::regclass AS catalog,oid FROM pg_proc WHERE pronamespace='net'::regnamespace
  UNION ALL SELECT 'pg_class'::regclass,oid FROM pg_class WHERE relnamespace='net'::regnamespace
  UNION ALL SELECT 'pg_namespace'::regclass,'net'::regnamespace::oid
)
SELECT DISTINCT pg_describe_object(d.refclassid,d.refobjid,d.refobjsubid) AS referenced,
       d.deptype,d.classid::regclass AS dependent_catalog,d.objid AS dependent_oid,
       info.type,info.schema,info.name
FROM pg_depend d JOIN targets t ON d.refclassid=t.catalog AND d.refobjid=t.oid
CROSS JOIN LATERAL pg_identify_object(d.classid,d.objid,d.objsubid) info
ORDER BY 1,2,3,4;

-- PL/pgSQL and dynamic SQL dependencies can be missing from pg_depend.
SELECT p.oid::regprocedure AS candidate,p.proowner::regrole AS owner,p.prosecdef AS definer,
       n.nspname AS schema_name
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname NOT IN ('pg_catalog','information_schema','net')
  AND p.prosrc ~* '(\mnet\M|http_(post|get|delete|request|collect_response)|_http_response|pg_net)'
ORDER BY 1;

-- All user triggers (including wrappers), never display tgargs or pg_get_triggerdef.
SELECT c.oid::regclass AS relation,c.relowner::regrole AS owner,t.tgname,t.tgenabled,
       p.oid::regprocedure AS handler,p.proowner::regrole AS handler_owner,p.prosecdef,
       (n.nspname='supabase_functions' OR p.prosrc ~* '(\mnet\M|http_|pg_net)') AS possible_webhook
FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
JOIN pg_proc p ON p.oid=t.tgfoid JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE NOT t.tgisinternal ORDER BY 1,3;

SELECT e.evtname,e.evtenabled,e.evtevent,e.evtowner::regrole AS owner,
       e.evtfoid::regprocedure AS handler
FROM pg_event_trigger e ORDER BY 1;

-- cron.job can be filtered by RLS. Job names and commands are deliberately omitted.
SELECT jobid,username,schedule,active,
       command ~* '(\mnet\M|http_|pg_net|supabase_functions)' AS possible_net_call,
       jobname='gym-rest-timer-dispatch' AS gym_scheduler
FROM cron.job ORDER BY jobid;
COMMIT;
