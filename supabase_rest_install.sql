-- Manual installation, PostgreSQL 17 / Supabase. Run once as postgres, never via Alembic.
-- Variant B. First verify Dashboard/API exposure and indirect access as documented
-- in REST_NOTIFICATIONS.md. SQL cannot see every gateway setting. Leave pg_net ACLs intact.
-- Pre-create Vault secret GYM_SCHEDULER_TOKEN matching Edge Secrets (ASCII, >=32 bytes).
-- No secret literals or subscription data in cron.job, pg_net or HTTP responses to cron.
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = pg_catalog;
SELECT pg_advisory_xact_lock(7199, 1);

DO $$
BEGIN
  IF current_user <> 'postgres' OR current_database() <> 'postgres'
     OR to_regclass('public.push_subscription') IS NULL
     OR NOT EXISTS (SELECT FROM pg_class WHERE oid=to_regclass('public.push_subscription') AND relrowsecurity)
     OR NOT has_schema_privilege(current_user,'net','USAGE')
     OR to_regprocedure('extensions.hmac(bytea,bytea,text)') IS NULL
     OR NOT has_table_privilege(current_user,'cron.job_run_details','DELETE')
     OR NOT has_function_privilege(current_user,'net.http_post(text,jsonb,jsonb,jsonb,integer)','EXECUTE')
     OR NOT has_function_privilege(current_user,'cron.alter_job(bigint,text,text,text,text,boolean)','EXECUTE')
     OR NOT has_function_privilege(current_user,'cron.schedule(text,text,text)','EXECUTE')
     OR NOT has_function_privilege(current_user,'cron.unschedule(bigint)','EXECUTE')
     OR EXISTS (SELECT FROM cron.job WHERE jobname='gym-rest-timer-dispatch')
     OR to_regnamespace('gym_rest_archive') IS NOT NULL THEN
    RAISE EXCEPTION 'Check project, role, pgcrypto schema, existing job or rollback archive';
  END IF;
  -- Detect database-side changes to the audited API boundary, even with quoted names.
  IF EXISTS (SELECT FROM pg_extension WHERE extname='pg_graphql')
     OR EXISTS (SELECT FROM pg_db_role_setting s CROSS JOIN LATERAL unnest(s.setconfig) AS cfg(value)
       WHERE s.setdatabase IN (0,(SELECT oid FROM pg_database WHERE datname=current_database()))
         AND (s.setrole=0 OR s.setrole IN (SELECT oid FROM pg_roles WHERE rolname IN
              ('anon','authenticated','authenticator','service_role')))
         AND split_part(cfg.value,'=',1) IN ('pgrst.db_schemas','pgrst.db_extra_search_path','search_path')
         AND split_part(cfg.value,'=',2) ~* '\m(net|vault|cron|gym_rest|gym_rest_archive)\M')
  THEN RAISE EXCEPTION 'API configuration changed; repeat variant B audit'; END IF;
  IF EXISTS (SELECT FROM pg_roles r WHERE rolname IN ('anon','authenticated','authenticator','service_role')
      AND (has_table_privilege(r.oid,'public.push_subscription','SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
        OR has_any_column_privilege(r.oid,'public.push_subscription','SELECT,INSERT,UPDATE')))
  THEN RAISE EXCEPTION 'Unexpected subscription access'; END IF;
  IF NOT EXISTS (SELECT FROM vault.decrypted_secrets WHERE name='GYM_SCHEDULER_TOKEN'
                 AND length(decrypted_secret)>=32) THEN
    RAISE EXCEPTION 'Missing scheduler credential';
  END IF;
  IF EXISTS (
    SELECT FROM pg_roles r WHERE rolname IN ('anon','authenticated','authenticator')
    AND (has_table_privilege(r.oid,'vault.decrypted_secrets','SELECT')
      OR has_table_privilege(r.oid,'vault.secrets','SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
      OR EXISTS (SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
         WHERE n.nspname IN ('vault','cron')
         AND p.proname IN ('create_secret','update_secret',
                           'alter_job','schedule','unschedule')
         AND has_schema_privilege(r.oid,n.oid,'USAGE')
         AND has_function_privilege(r.oid,p.oid,'EXECUTE')))) THEN
    RAISE EXCEPTION 'Review API grants on Vault and Cron before installation';
  END IF;
END $$;

CREATE SCHEMA gym_rest;
REVOKE ALL ON SCHEMA gym_rest FROM PUBLIC, anon, authenticated, authenticator, service_role;
CREATE TABLE public.gym_workout_receipt (
  user_id integer NOT NULL, command varchar(36) NOT NULL, PRIMARY KEY(user_id,command)
);
CREATE TABLE public.rest_timer (
  subscription_id integer PRIMARY KEY REFERENCES public.push_subscription(id) ON DELETE CASCADE,
  binding varchar(36) NOT NULL UNIQUE,
  revision bigint NOT NULL CHECK (revision >= 0),
  command varchar(36), ends_ms bigint,
  status varchar(12) NOT NULL CHECK(status IN
    ('pending','queued','sending','cancelled','disabled','expired','sent','failed','unknown')),
  dispatch_id varchar(36) UNIQUE, claimed_ms bigint,
  attempts integer NOT NULL DEFAULT 0, last_http integer,
  budget_hour bigint, used integer NOT NULL DEFAULT 0
);
CREATE INDEX gym_rest_due ON public.rest_timer(ends_ms)
  WHERE status IN ('pending','queued','sending');
ALTER TABLE public.rest_timer ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.gym_workout_receipt ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.rest_timer,public.gym_workout_receipt
  FROM PUBLIC, anon, authenticated, authenticator, service_role;

CREATE TABLE gym_rest.scheduler (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  job_id bigint NOT NULL, cleaned_at timestamptz
);
REVOKE ALL ON gym_rest.scheduler FROM PUBLIC, anon, authenticated, authenticator, service_role;

CREATE FUNCTION gym_rest.sync_cron() RETURNS void LANGUAGE plpgsql
SET search_path = pg_catalog AS $$
DECLARE j bigint; wanted boolean; running boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(7199,1);
  SELECT job_id INTO STRICT j FROM gym_rest.scheduler;
  SELECT active INTO STRICT running FROM cron.job WHERE jobid=j
    AND jobname='gym-rest-timer-dispatch' AND username='postgres';
  SELECT EXISTS (SELECT FROM public.rest_timer WHERE status IN ('pending','queued','sending'))
    INTO wanted;
  IF wanted IS DISTINCT FROM running THEN
    PERFORM cron.alter_job(job_id := j, active := wanted);
  END IF;
END $$;

CREATE FUNCTION gym_rest.tick() RETURNS void LANGUAGE plpgsql
SET search_path = pg_catalog AS $$
DECLARE t record; ms bigint; j bigint; ticket text; mac text; credential text;
BEGIN
  IF NOT pg_try_advisory_xact_lock(7199,1) THEN RETURN; END IF;
  ms := floor(extract(epoch FROM clock_timestamp())*1000)::bigint;
  -- Lazy cleanup on active ticks only, never touch another job's history.
  UPDATE gym_rest.scheduler SET cleaned_at=clock_timestamp()
    WHERE cleaned_at IS NULL OR cleaned_at < now()-interval '6 hours' RETURNING job_id INTO j;
  IF FOUND THEN
    DELETE FROM cron.job_run_details WHERE jobid=j AND start_time<now()-interval '1 day';
  END IF;
  UPDATE public.rest_timer SET status='expired'
    WHERE status IN ('pending','queued') AND ends_ms <= ms-10000;
  UPDATE public.rest_timer SET status='unknown'
    WHERE status='sending' AND claimed_ms <= ms-15000;
  -- A queued request may be lost before claim. Replace its ticket only once.
  UPDATE public.rest_timer SET status=CASE WHEN attempts<2 THEN 'pending' ELSE 'failed' END
    WHERE status='queued' AND claimed_ms <= ms-4000;
  FOR t IN SELECT subscription_id FROM public.rest_timer
      WHERE status='pending' AND ends_ms<=ms ORDER BY ends_ms LIMIT 16
      FOR UPDATE SKIP LOCKED LOOP
    BEGIN
      IF credential IS NULL THEN
        SELECT decrypted_secret INTO STRICT credential FROM vault.decrypted_secrets
          WHERE name='GYM_SCHEDULER_TOKEN' AND length(decrypted_secret)>=32;
      END IF;
      ticket := gen_random_uuid()::text;
      mac := encode(extensions.hmac(convert_to(ticket,'UTF8'),convert_to(credential,'UTF8'),'sha256'),'hex');
      UPDATE public.rest_timer SET status='queued',dispatch_id=ticket,
        claimed_ms=ms,attempts=attempts+1 WHERE subscription_id=t.subscription_id;
      PERFORM net.http_post(
        url := 'https://hrzdzhzcontrzfkgdjxt.supabase.co/functions/v1/gym-push-rest',
        body := jsonb_build_object('ticket',ticket),
        headers := jsonb_build_object('Content-Type','application/json','X-Gym-Signature',mac),
        timeout_milliseconds := 10000);
    EXCEPTION WHEN OTHERS THEN
      UPDATE public.rest_timer SET status='failed' WHERE subscription_id=t.subscription_id;
    END;
  END LOOP;
  PERFORM gym_rest.sync_cron();
END $$;

-- Only the Edge service may redeem an unpredictable, short-lived ticket.
-- No caller-supplied endpoint or user ID. Replacing the ticket invalidates old work.
CREATE FUNCTION public.gym_rest_claim(ticket uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE t public.rest_timer; s public.push_subscription; ms bigint; bucket bigint;
BEGIN
  PERFORM pg_advisory_xact_lock(7199,1);
  ms := floor(extract(epoch FROM clock_timestamp())*1000)::bigint;
  SELECT * INTO t FROM public.rest_timer WHERE dispatch_id=ticket::text
    AND status='queued' AND ends_ms<=ms AND ends_ms>ms-10000 FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO STRICT s FROM public.push_subscription WHERE id=t.subscription_id;
  bucket := ms / 3600000;
  IF (SELECT coalesce(sum(r.used),0) FROM public.rest_timer r
      JOIN public.push_subscription p ON p.id=r.subscription_id
      WHERE p.user_id=s.user_id AND r.budget_hour=bucket)>=120 THEN
    UPDATE public.rest_timer SET status='failed' WHERE subscription_id=t.subscription_id;
    RETURN NULL;
  END IF;
  UPDATE public.rest_timer SET status='sending',claimed_ms=ms,budget_hour=bucket,
    used=CASE WHEN budget_hour=bucket THEN used+1 ELSE 1 END WHERE subscription_id=t.subscription_id;
  RETURN jsonb_build_object('endpoint',s.endpoint,'keys',jsonb_build_object('auth',s.auth,'p256dh',s.p256dh),
    'deadline',t.ends_ms+10000,'revision',t.revision);
END $$;

CREATE FUNCTION public.gym_rest_current(ticket uuid) RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT EXISTS(SELECT FROM public.rest_timer WHERE dispatch_id=ticket::text
    AND status='sending' AND ends_ms+10000>extract(epoch FROM clock_timestamp())*1000)
$$;

CREATE FUNCTION public.gym_rest_finish(ticket uuid, result_code integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE t public.rest_timer;
BEGIN
  PERFORM pg_advisory_xact_lock(7199,1);
  SELECT * INTO t FROM public.rest_timer WHERE dispatch_id=ticket::text AND status='sending' FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF result_code IN (404,410) THEN
    DELETE FROM public.push_subscription WHERE id=t.subscription_id;
  ELSE
    UPDATE public.rest_timer SET last_http=result_code,
      status=CASE WHEN result_code BETWEEN 200 AND 299 THEN 'sent'
                  WHEN result_code=0 THEN 'unknown'
                  WHEN result_code=408 THEN 'expired'
                  WHEN result_code=503 AND attempts<2 THEN 'pending'
                  ELSE 'failed' END
    WHERE subscription_id=t.subscription_id;
  END IF;
  PERFORM gym_rest.sync_cron();
END $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA gym_rest FROM PUBLIC, anon, authenticated, authenticator, service_role;
REVOKE ALL ON FUNCTION public.gym_rest_claim(uuid), public.gym_rest_current(uuid),
  public.gym_rest_finish(uuid,integer) FROM PUBLIC, anon, authenticated, authenticator;
GRANT EXECUTE ON FUNCTION public.gym_rest_claim(uuid), public.gym_rest_current(uuid),
  public.gym_rest_finish(uuid,integer) TO service_role;

DO $$
DECLARE j bigint;
BEGIN
  IF EXISTS (SELECT FROM pg_roles r WHERE rolname IN ('anon','authenticated','authenticator','service_role')
        AND (has_table_privilege(r.oid,'public.rest_timer','SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
          OR has_table_privilege(r.oid,'public.gym_workout_receipt','SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
          OR has_schema_privilege(r.oid,'gym_rest','USAGE,CREATE'))) THEN
    RAISE EXCEPTION 'Unexpected inherited table or scheduler access';
  END IF;
  IF EXISTS (SELECT FROM pg_roles r CROSS JOIN pg_proc p
      WHERE r.rolname IN ('anon','authenticated','authenticator')
        AND p.pronamespace='public'::regnamespace
        AND p.proname IN ('gym_rest_claim','gym_rest_current','gym_rest_finish')
        AND has_function_privilege(r.oid,p.oid,'EXECUTE')) THEN
    RAISE EXCEPTION 'Unexpected inherited RPC access';
  END IF;
  j := cron.schedule('gym-rest-timer-dispatch','2 seconds','SELECT gym_rest.tick()');
  PERFORM cron.alter_job(job_id := j, active := false);
  INSERT INTO gym_rest.scheduler(job_id) VALUES(j);
  IF NOT EXISTS (SELECT FROM cron.job WHERE jobid=j AND NOT active) THEN
    RAISE EXCEPTION 'Cron not disabled';
  END IF;
END $$;
NOTIFY pgrst, 'reload schema';
COMMIT;
