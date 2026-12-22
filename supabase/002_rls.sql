-- =====================================================================
-- TEST-CBT SIREK :: 002_rls.sql — KEAMANAN: RLS + GRANT/REVOKE
-- ---------------------------------------------------------------------
-- Prinsip:
--   1. RLS AKTIF di SELURUH tabel publik.
--   2. anon & authenticated TIDAK diberi hak INSERT/UPDATE/DELETE apa pun
--      — semua penulisan hanya melalui fungsi RPC SECURITY DEFINER yang
--      memeriksa identitas & peran (auth.uid()) di sisi DATABASE.
--   3. SELECT langsung hanya pada data milik sendiri / non-sensitif
--      (dikekakan kebijakan RLS di bawah). Tabel berisi KUNCI JAWABAN
--      (questions, participant_exam_questions) TIDAK DIBERIKAN SELECT
--      langsung sama sekali → kunci jawaban mustahil diambil peserta
--      lewat API manapun.
--   4. peserta tidak dapat mengubah status ujian / skor / jawaban
--      peserta lain: tidak ada hak tulis langsung + RPC memvalidasi
--      kepemilikan & status.
--   5. (REVISI GitHub Pages) EXECUTE fungsi dikunci eksplisit:
--      secara bawaan PostgreSQL memberi EXECUTE ke PUBLIC — tanpa
--      pembatasan ini peserta dapat memanggil fungsi internal langsung
--      lewat PostgREST (mis. cbt_provision_auth_user, cbt_finalize_exam).
--      Hanya fungsi yang MEMANG ditujukan untuk klien yang diberi EXECUTE;
--      seluruh fungsi admin tetap aman karena dijaga cbt_guard_admin()
--      di dalam database.
--   6. (REVISI GitHub Pages) USAGE schema public untuk anon dikembalikan
--      HANYA sebatas akses schema — tanpa itu RPC publik cbt_server_time
--      (sinkronisasi jam halaman login) gagal "permission denied".
-- =====================================================================

-- ---------------------------------------------------------------------
-- Peran standar Supabase — jaminan keberadaan (idempoten).
-- Di proyek Supabase asli ketiga peran ini selalu sudah ada (IF hanya
-- berlaku di lingkungan lokal seperti PGlite untuk pengujian).
-- ---------------------------------------------------------------------
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END
$roles$;

-- ---------------------------------------------------------------------
-- Aktifkan RLS di seluruh tabel
-- ---------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'users','formations','participants','question_categories','questions',
    'question_options','exam_settings','exam_schedules','schedule_participants',
    'question_packages','package_questions','participant_exams','exam_sessions',
    'participant_exam_questions','participant_answers','exam_results','audit_logs'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    -- TIDAK memakai FORCE: fungsi SECURITY DEFINER (pemilik postgres)
    -- harus dapat mengakses data; anon/authenticated tetap tunduk RLS.
  END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- Cabut SEMUA hak tulis langsung dari anon & authenticated.
-- (Fungsi RPC berjalan sebagai pemilik = postgres → tetap penuh.)
-- ---------------------------------------------------------------------
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
-- USAGE schema: WAJIB untuk keduanya — anon memanggil cbt_server_time
-- (sinkronisasi jam sebelum login); authenticated memanggil RPC sesi
-- perannya. TANPA USAGE, PostgREST menolak seluruh panggilan schema ini.
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;

-- SELECT langsung: cabut pada tabel sensitif (kunci jawaban, audit, pengaturan)
REVOKE SELECT ON public.questions, public.participant_exam_questions,
              public.audit_logs, public.exam_settings, public.question_categories
              FROM anon, authenticated;

-- GRANT SELECT eksplisit untuk authenticated PADA TABEL yang memang
-- boleh dibaca langsung (baris tetap disaring kebijakan RLS di bawah).
-- Eksplisit agar perilaku identik di lingkungan mana pun — tidak
-- bergantung pada default privilege bawaan Supabase.
--   * users, participants → TIDAK diberi SELECT langsung (identitas &
--     data pribadi peserta hanya keluar via RPC cbt_me/cbt_participant_me)
--   * questions, participant_exam_questions, audit_logs, exam_settings,
--     question_categories → TIDAK diberi SELECT (kunci jawaban & data
--     sensitif hanya keluar melalui RPC SECURITY DEFINER).
GRANT SELECT ON public.formations, public.question_options,
              public.exam_schedules, public.schedule_participants,
              public.question_packages, public.participant_exams,
              public.participant_answers, public.exam_results
              TO authenticated;

-- ---------------------------------------------------------------------
-- Kebijakan RLS (defensif-lapis-2; jalur normal tetap lewat RPC)
-- ---------------------------------------------------------------------
DROP POLICY IF EXISTS users_self_read ON public.users;
CREATE POLICY users_self_read ON public.users
  FOR SELECT TO authenticated USING (id = auth.uid());

DROP POLICY IF EXISTS participants_self_read ON public.participants;
CREATE POLICY participants_self_read ON public.participants
  FOR SELECT TO authenticated USING (user_id = auth.uid());

DROP POLICY IF EXISTS formations_read ON public.formations;
CREATE POLICY formations_read ON public.formations
  FOR SELECT TO authenticated USING (deleted_at IS NULL);

DROP POLICY IF EXISTS options_read ON public.question_options;
CREATE POLICY options_read ON public.question_options
  FOR SELECT TO authenticated USING (true);  -- teks pilihan aman; kunci ada di tabel questions

DROP POLICY IF EXISTS schedules_read ON public.exam_schedules;
CREATE POLICY schedules_read ON public.exam_schedules
  FOR SELECT TO authenticated USING (deleted_at IS NULL);

DROP POLICY IF EXISTS sched_part_read ON public.schedule_participants;
CREATE POLICY sched_part_read ON public.schedule_participants
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM participants p WHERE p.id = schedule_participants.participant_id AND p.user_id = auth.uid()));

DROP POLICY IF EXISTS exams_self_read ON public.participant_exams;
CREATE POLICY exams_self_read ON public.participant_exams
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM participants p WHERE p.id = participant_exams.participant_id AND p.user_id = auth.uid()));

DROP POLICY IF EXISTS packages_self_read ON public.question_packages;
CREATE POLICY packages_self_read ON public.question_packages
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM participants p WHERE p.id = question_packages.participant_id AND p.user_id = auth.uid()));

DROP POLICY IF EXISTS answers_self_read ON public.participant_answers;
CREATE POLICY answers_self_read ON public.participant_answers
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM participant_exams pe JOIN participants p ON p.id = pe.participant_id
    WHERE pe.id = participant_answers.participant_exam_id AND p.user_id = auth.uid()));

DROP POLICY IF EXISTS results_self_read ON public.exam_results;
CREATE POLICY results_self_read ON public.exam_results
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM participant_exams pe JOIN participants p ON p.id = pe.participant_id
    WHERE pe.id = exam_results.participant_exam_id AND p.user_id = auth.uid()));

-- ---------------------------------------------------------------------
-- Executable check: peserta TIDAK BOLEH SELECT tabel kunci jawaban.
-- (REVOKE di atas berlaku; pembuktian otomatis ada di supabase/test/run-tests.mjs)
--
-- PENGUNCIAN EXECUTE FUNGSI dilakukan pada berkas TERPISAH
-- supabase/009_exec_lock.sql yang WAJIB dijalankan SETELAH 003–007
-- (semua fungsi harus sudah ada ketika EXECUTE diberikan).
-- ---------------------------------------------------------------------
