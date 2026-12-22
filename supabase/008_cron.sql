-- =====================================================================
-- TEST-CBT SIREK :: 008_cron.sql — MIGRASI CRON KE SUPABASE (pg_cron)
-- ---------------------------------------------------------------------
-- Menggantikan Vercel Cron `* * * * *` (TIDAK VALID di paket Hobby —
-- Hobby hanya mengizinkan cron harian). Pemeriksaan sesi CBT kini
-- berjalan DI DALAM database Supabase tiap 1 menit, tanpa Edge Function
-- tanpa kredensial tambahan (tidak perlu Vault/pg_net karena pekerjaan
-- berupa SQL langsung, bukan panggilan HTTP).
--
-- IDEMPOTEN: aman dijalankan berulang — jadwal lama diganti, bukan
-- diduplikasi. Prasyarat: 001-007 sudah dijalankan.
-- =====================================================================

-- pg_cron tersedia di Supabase (Dashboard → Database → Extensions).
CREATE EXTENSION IF NOT EXISTS pg_cron;

-- ---------------------------------------------------------------------
-- JOB 1: finalisasi otomatis sesi yang kedaluwarsa — tiap 1 menit.
-- Mengembalikan keamanan ganda:
--   * Cron HANYALAH salah satu pemicu; lazy-finalisasi juga berjalan
--     saat peserta membuka ujian/heartbeat dan saat admin membuka
--     monitoring — browser ditutup/koneksi putus tetap terfinalisasi.
--   * cbt_finalize_exam idempoten (FOR UPDATE + cek status + UNIQUE
--     exam_results) → cron ganda/bersamaan tidak menggandakan nilai.
-- ---------------------------------------------------------------------
SELECT cron.unschedule('cbt-auto-finalize')
WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'cbt-auto-finalize');

SELECT cron.schedule(
  'cbt-auto-finalize',
  '* * * * *',
  'SELECT public.cbt_auto_finalize_expired(500)'
);

-- ---------------------------------------------------------------------
-- JOB 2: kebersihanan riwayat eksekusi cron (cron.job_run_details
-- bertambah ±1.440 baris/hari) — hapus riwayat lebih tua dari 7 hari.
-- ---------------------------------------------------------------------
SELECT cron.unschedule('cbt-cron-cleanup')
WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'cbt-cron-cleanup');

SELECT cron.schedule(
  'cbt-cron-cleanup',
  '0 3 * * *',
  'DELETE FROM cron.job_run_details WHERE start_time < now() - interval ''7 days'''
);

-- ---------------------------------------------------------------------
-- Verifikasi: harus mengembalikan 2 baris aktif
-- ---------------------------------------------------------------------
SELECT jobname, schedule, active, command FROM cron.job ORDER BY jobname;
