-- First turn off GYM_REST_ENABLED and deploy the previous Flask version.
-- Do not remove extensions, Vault credentials, shared push subscriptions or workouts.
-- Retain receipts and timer rows privately for inspection. No DROP CASCADE.
BEGIN;
SET LOCAL lock_timeout='3s';
SET LOCAL search_path=pg_catalog;
SELECT pg_advisory_xact_lock(7199,1);
DO $$
DECLARE j bigint;
BEGIN
  IF current_user <> 'postgres' THEN RAISE EXCEPTION 'Unexpected role'; END IF;
  SELECT c.jobid INTO STRICT j FROM cron.job c JOIN gym_rest.scheduler s ON s.job_id=c.jobid
    WHERE c.jobname='gym-rest-timer-dispatch' AND c.username=current_user
      AND c.command='SELECT gym_rest.tick()';
  PERFORM cron.alter_job(job_id := j, active := false);
  IF NOT cron.unschedule(j) THEN RAISE EXCEPTION 'Unexpected Cron state'; END IF;
  DELETE FROM cron.job_run_details WHERE jobid=j;
END $$;
CREATE SCHEMA gym_rest_archive;
REVOKE ALL ON SCHEMA gym_rest_archive FROM PUBLIC, anon, authenticated, authenticator, service_role;
DROP FUNCTION public.gym_rest_claim(uuid), public.gym_rest_current(uuid), public.gym_rest_finish(uuid,integer);
DROP FUNCTION gym_rest.tick();
DROP FUNCTION gym_rest.sync_cron();
DROP TABLE gym_rest.scheduler;
DROP SCHEMA gym_rest;
UPDATE public.rest_timer SET status='cancelled',dispatch_id=NULL,ends_ms=NULL;
ALTER TABLE public.rest_timer DROP CONSTRAINT rest_timer_subscription_id_fkey;
ALTER TABLE public.rest_timer SET SCHEMA gym_rest_archive;
ALTER TABLE public.gym_workout_receipt SET SCHEMA gym_rest_archive;
NOTIFY pgrst, 'reload schema';
COMMIT;
