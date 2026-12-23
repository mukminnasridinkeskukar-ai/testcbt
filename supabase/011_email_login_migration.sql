-- =====================================================================
-- TEST-CBT SIREK :: 011_email_login_migration.sql
-- MIGRASI AMAN: LOGIN PESERTA BERBASIS EMAIL + OPTIMALISASI DATABASE
-- ---------------------------------------------------------------------
-- WAJIB dijalankan SETELAH 001–010 (urutan penuh). IDEMPOTEN & AMAN
-- TERHADAP DATA PRODUKSI:
--   * TIDAK menghapus/reset data apa pun.
--   * Struktur hanya DITAMBAH (index unik + index performa).
--   * Perbaikan email legacy bersifat ADDITIVE: email login GoTrue akun
--     peserta lama yang SEBELUMNYA berbasis username-sintetis dialihkan
--     ke email nyata (isi Superadmin) sehingga sesuai aturan baru
--     "peserta login dengan email". Tidak ada baris yang dihapus.
--
-- Jalankan ulang setelah 009_exec_lock.sql bila fungsi di-CREATE OR
-- REPLACE kembali (hak EXECUTE internal ikut dikunci ulang).
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. KEBERSIHAN DATA (tanpa menghapus apa pun):
--    email kosong/'-' dinormalkan menjadi NULL agar index unik valid.
-- ---------------------------------------------------------------------
UPDATE users SET email = NULL
WHERE email IS NOT NULL AND btrim(email) IN ('', '-', '--');

-- ---------------------------------------------------------------------
-- 2. INDEX UNIK EMAIL LOGIN (partial — NULL & akun terhapus dikecualikan).
--    Dibuat defensif: bila data produksi mengandung duplikat email,
--    index dilewati dengan NOTICE (tidak gagal, tidak mengubah data).
--    Duplikasi email wajib dibereskan Superadmin via menu Peserta.
-- ---------------------------------------------------------------------
DO $$
DECLARE v_dup int;
BEGIN
  SELECT count(*) INTO v_dup FROM (
    SELECT lower(email) FROM users
    WHERE email IS NOT NULL AND deleted_at IS NULL
    GROUP BY lower(email) HAVING count(*) > 1) d;
  IF v_dup > 0 THEN
    RAISE NOTICE 'UNIQUE EMAIL DITUNDA: ada % email ganda pada tabel users. Perbaiki lewat menu Manajemen Akun Peserta, lalu jalankan 011 lagi.', v_dup;
  ELSE
    CREATE UNIQUE INDEX IF NOT EXISTS users_email_uidx
      ON users (lower(email)) WHERE email IS NOT NULL AND deleted_at IS NULL;
  END IF;
END $$;

-- Index pendukung pencarian/lookup email peserta (impor & daftar)
CREATE INDEX IF NOT EXISTS participants_email_idx
  ON participants (lower(email)) WHERE deleted_at IS NULL AND email IS NOT NULL;

-- ---------------------------------------------------------------------
-- 3. INDEX PERFORMA UNTUK RATUSAN PESERTA SERENTAK
-- ---------------------------------------------------------------------
-- Dashboard/monitoring: hitung kegagalan finalisasi 24 jam terakhir
CREATE INDEX IF NOT EXISTS audit_logs_action_time_idx
  ON audit_logs (action, created_at DESC);

-- Heartbeat: perbarui sesi yang masih terbuka (partial index kecil)
CREATE INDEX IF NOT EXISTS exam_sessions_open_idx
  ON exam_sessions (participant_exam_id) WHERE ended_at IS NULL;

-- Auto-finalize & monitoring: ujian BERLANGSUNG mendekati deadline
CREATE INDEX IF NOT EXISTS participant_exams_status_deadline_idx
  ON participant_exams (status, deadline_at);

-- Pencarian peserta ILIKE prefix / ORDER BY nama pada daftar besar
CREATE INDEX IF NOT EXISTS participants_code_idx
  ON participants (participant_code) WHERE deleted_at IS NULL;

-- ---------------------------------------------------------------------
-- 4. REPAIR EMAIL LOGIN PESERTA LEGACY (aman, tanpa hapus data):
--    Akun peserta lama dibuat dengan email GoTrue SINTETIS
--    (<username>@cbt-sirek.kukar.id) walaupun email nyata tersimpan di
--    profil. Sesuai aturan baru, email login dialihkan ke email nyata:
--      - hanya bila profil punya email valid,
--      - hanya bila email tsb TIDAK sedang dipakai akun auth lain,
--      - setiap perubahan tercatat di audit_logs.
--    Hasil: peserta lama login dengan EMAIL NYATA (password tetap sama).
--    Fungsi ini juga mengembalikan laporan bila dijalankan manual.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_migrate_legacy_auth_email()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE r record; moved int := 0; skipped int := 0; coll int := 0; done jsonb := '[]'::jsonb;
BEGIN
  FOR r IN
    SELECT u.id, u.username, u.email, a.email AS auth_email
    FROM users u
    JOIN auth.users a ON a.id = u.id
    WHERE u.role = 'PESERTA' AND u.deleted_at IS NULL
      AND u.email IS NOT NULL
      AND lower(u.email) <> lower(a.email)
  LOOP
    IF EXISTS (SELECT 1 FROM auth.users a2
               WHERE lower(a2.email) = lower(r.email) AND a2.id <> r.id) THEN
      coll := coll + 1;
      done := done || jsonb_build_array(jsonb_build_object(
        'username', r.username, 'email', r.email, 'result', 'DILEWATI_EMAIL_DIPAKAI_LAIN'));
      CONTINUE;
    END IF;
    BEGIN
      PERFORM cbt_set_auth_email(r.id, r.email);
      moved := moved + 1;
      done := done || jsonb_build_array(jsonb_build_object(
        'username', r.username, 'email', r.email, 'result', 'DIPINDAHKAN'));
      PERFORM cbt_audit('AUTH_EMAIL_MIGRATED', 'users', r.id,
        jsonb_build_object('username', r.username, 'from', r.auth_email, 'to', r.email));
    EXCEPTION WHEN OTHERS THEN
      skipped := skipped + 1;
      done := done || jsonb_build_array(jsonb_build_object(
        'username', r.username, 'email', r.email, 'result', SQLERRM));
    END;
  END LOOP;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'migrated', moved, 'skipped', skipped, 'email_collisions', coll, 'rows', done));
END $$;

SELECT * FROM cbt_migrate_legacy_auth_email();

-- ---------------------------------------------------------------------
-- 5. VERIFIKASI (tampak di output SQL Editor):
--    a. Fungsi yang menulis TIDAK boleh STABLE (bug read-only 405).
--    b. Index unik email terpasang.
-- ---------------------------------------------------------------------
SELECT proname AS fungsi_menulis_bermarker_stable_harus_volatile
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND proname IN ('cbt_exam_get','cbt_admin_monitoring',
                  'cbt_admin_participants_export','cbt_admin_questions_export')
  AND provolatile <> 'v';

SELECT indexname FROM pg_indexes
WHERE schemaname = 'public' AND indexname IN
  ('users_email_uidx','participants_email_idx','audit_logs_action_time_idx',
   'exam_sessions_open_idx','participant_exams_status_deadline_idx','participants_code_idx');
