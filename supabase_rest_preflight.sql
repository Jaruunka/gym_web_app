-- Read only. No secret values, job commands, subscription data or request bodies.
-- Variant B: pg_net grants are informational. Verify actual gateway exposure separately.
BEGIN TRANSACTION READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SELECT current_database(), current_user, current_setting('server_version') AS version,
       EXISTS (SELECT FROM pg_extension WHERE extname='pg_graphql') AS graphql_installed,
       has_schema_privilege(current_user,'net','USAGE') AND
       has_function_privilege(current_user,'net.http_post(text,jsonb,jsonb,jsonb,integer)','EXECUTE') AS post_ready,
       to_regclass('public.push_subscription') AS subscriptions,
       to_regprocedure('extensions.hmac(bytea,bytea,text)') IS NOT NULL AS hmac_ready,
       EXISTS (SELECT FROM vault.decrypted_secrets WHERE name='GYM_SCHEDULER_TOKEN'
               AND length(decrypted_secret)>=32) AS scheduler_secret_ready,
       EXISTS (SELECT FROM cron.job WHERE jobname='gym-rest-timer-dispatch') AS job_exists,
       has_table_privilege(current_user,'cron.job_run_details','DELETE') AS can_clean_history;

-- Empty results do not prove safety. Gateway settings can live outside PostgreSQL.
SELECT coalesce(r.rolname::text,'ALL') AS role_name, cfg.value AS schema_setting,
       split_part(cfg.value,'=',2) ~* '\m(net|vault|cron|gym_rest|gym_rest_archive)\M' AS review_required
FROM pg_db_role_setting s LEFT JOIN pg_roles r ON r.oid=s.setrole
CROSS JOIN LATERAL unnest(s.setconfig) AS cfg(value)
WHERE s.setdatabase IN (0,(SELECT oid FROM pg_database WHERE datname=current_database()))
  AND (s.setrole=0 OR r.rolname IN ('anon','authenticated','authenticator','service_role'))
  AND split_part(cfg.value,'=',1) IN ('pgrst.db_schemas','pgrst.db_extra_search_path','search_path');

-- Review all API-callable routines and views against the recorded baseline.
SELECT p.oid::regprocedure::text AS object_name, 'routine' AS kind, p.prosecdef AS definer
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname IN ('public','graphql_public') AND p.prokind='f'
  AND (has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE'))
UNION ALL
SELECT c.oid::regclass::text,'view',NULL
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','graphql_public') AND c.relkind IN ('v','m');

SELECT r.rolname, n.nspname, p.proname, pg_get_function_identity_arguments(p.oid) AS signature,
       has_schema_privilege(r.oid,n.oid,'USAGE') AS schema_usage,
       has_function_privilege(r.oid,p.oid,'EXECUTE') AS can_execute
FROM pg_roles r CROSS JOIN pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE r.rolname IN ('postgres','anon','authenticated','authenticator','service_role')
  AND n.nspname IN ('net','vault','cron','gym_rest','public')
  AND (p.proname IN ('http_post','http_get','http_delete','create_secret','update_secret',
       'schedule','unschedule','alter_job','gym_rest_claim','gym_rest_current','gym_rest_finish')
       OR n.nspname='gym_rest')
ORDER BY 1,2,3;

SELECT r.rolname, n.nspname, c.relname,
       has_schema_privilege(r.oid,n.oid,'USAGE') AS schema_usage,
       has_table_privilege(r.oid,c.oid,'SELECT') AS can_read,
       has_table_privilege(r.oid,c.oid,'INSERT') AS can_insert,
       has_table_privilege(r.oid,c.oid,'UPDATE') AS can_update,
       has_table_privilege(r.oid,c.oid,'DELETE') AS can_delete,
       has_table_privilege(r.oid,c.oid,'TRUNCATE') AS can_truncate,
       c.relrowsecurity AS rls_enabled
FROM pg_roles r CROSS JOIN pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE r.rolname IN ('postgres','anon','authenticated','authenticator','service_role')
  AND (n.nspname,c.relname) IN (('vault','decrypted_secrets'),('vault','secrets'),
       ('net','http_request_queue'),('net','_http_response'),('public','push_subscription'),
       ('public','rest_timer'),('public','gym_workout_receipt'))
ORDER BY 1,2,3;

SELECT jobid,jobname,username,schedule,active FROM cron.job WHERE jobname='gym-rest-timer-dispatch';
COMMIT;
