-- =====================================================================
-- TEST-CBT SIREK :: supabase/test/stub_cron.sql
-- STUB KHUSUS PENGUJIAN LOKAL (PGlite) — TIDAK dijalankan di Supabase.
-- Meniru subset pg_cron (cron.job, cron.job_run_details, schedule/
-- unschedule) agar migration 008_cron.sql dan fungsi monitoring dapat
-- dieksekusi & diuji di PostgreSQL lokal tanpa ekstensi pg_cron.
-- Di Supabase asli, pg_cron asli menyediakan semuanya.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS cron;

CREATE TABLE IF NOT EXISTS cron.job (
  jobid   bigserial PRIMARY KEY,
  jobname text UNIQUE,
  schedule text NOT NULL,
  command  text NOT NULL,
  active   boolean NOT NULL DEFAULT true
);

CREATE TABLE IF NOT EXISTS cron.job_run_details (
  runid          bigserial PRIMARY KEY,
  jobid          bigint,
  status         text,          -- succeeded | failed | running
  return_message text,
  start_time     timestamptz DEFAULT now(),
  end_time       timestamptz
);

CREATE OR REPLACE FUNCTION cron.schedule(p_jobname text, p_schedule text, p_command text)
RETURNS bigint LANGUAGE plpgsql AS $stub$
DECLARE v_id bigint;
BEGIN
  SELECT jobid INTO v_id FROM cron.job WHERE jobname = p_jobname;
  IF v_id IS NULL THEN
    INSERT INTO cron.job (jobname, schedule, command)
      VALUES (p_jobname, p_schedule, p_command) RETURNING jobid INTO v_id;
  ELSE
    UPDATE cron.job SET schedule = p_schedule, command = p_command WHERE jobid = v_id;
  END IF;
  RETURN v_id;
END $stub$;

CREATE OR REPLACE FUNCTION cron.unschedule(p_jobname text)
RETURNS boolean LANGUAGE plpgsql AS $stub$
DECLARE v_id bigint;
BEGIN
  SELECT jobid INTO v_id FROM cron.job WHERE jobname = p_jobname;
  IF v_id IS NOT NULL THEN DELETE FROM cron.job WHERE jobid = v_id; RETURN true; END IF;
  RETURN false;
END $stub$;
