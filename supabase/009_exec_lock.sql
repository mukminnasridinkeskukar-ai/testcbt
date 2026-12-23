-- =====================================================================
-- TEST-CBT SIREK :: 009_exec_lock.sql — PENGUNCIAN EXECUTE FUNGSI
-- ---------------------------------------------------------------------
-- WAJIB dijalankan SETELAH 003–007 (semua fungsi cbt_* sudah ada).
-- Idempoten: aman dijalankan ulang.
--
-- Latar belakang (temuan audit): bawaan PostgreSQL memberi EXECUTE ke
-- PUBLIC untuk fungsi baru. Tanpa penguncian ini, pemanggil yang login
-- sebagai peserta biasa dapat memanggil fungsi internal langsung lewat
-- PostgREST, antara lain:
--   * cbt_provision_auth_user  → membuat akun auth sewenang-wenang
--   * cbt_finalize_exam        → memfinalisasi ujian peserta lain
--   * cbt_set_auth_password    → mengganti password akun mana pun
--   * cbt_audit                → memalsukan jejak audit
--
-- Kebijakan:
--   1. Cabut EXECUTE dari PUBLIC untuk SEMUA fungsi di schema public.
--   2. anon          : HANYA cbt_server_time (jam server, halaman login).
--   3. authenticated : fungsi peserta + fungsi admin. Semua fungsi admin
--      dijaga cbt_guard_admin() DI DALAM database, sehingga peserta yang
--      memanggil langsung hanya menerima FORBIDDEN — tanpa kebocoran.
--      service_role juga diberi akses (tooling admin di Dashboard).
--   4. Fungsi internal (helper, snapshot, finalisasi, provisioning,
--      audit) tidak diberi EXECUTE ke klien — hanya dipanggil internal
--      oleh fungsi SECURITY DEFINER dan pg_cron (pemilik fungsi selalu
--      dapat mengeksekusi fungsi miliknya).
--
-- CATATAN TEKNIS (penting): signature argumen diambil LANGSUNG dari
-- pg_proc (pg_get_function_identity_arguments). PostgreSQL TIDAK menerima
-- wildcard "*" pada GRANT ON FUNCTION (hanya pada REVOKE) — pendekatan
-- dini dengan "fn(*)" gagal diam-diam dan memutus seluruh RPC. Dengan
-- pembacaan signature aktual, seluruh overload otomatis ikut diberi hak.
-- =====================================================================

DO $$
DECLARE r record;
BEGIN
  -- 1) Cabut EXECUTE PUBLIC dari seluruh fungsi di schema public
  EXECUTE 'REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC';

  -- 2) anon: jam server saja (untuk sinkronisasi jam halaman login)
  EXECUTE 'GRANT EXECUTE ON FUNCTION public.cbt_server_time() TO anon';

  -- 3) authenticated (+ service_role): fungsi peserta + fungsi admin
  FOR r IN
    SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(ARRAY[
        'cbt_me', 'cbt_login_touch', 'cbt_is_superadmin',
        'cbt_participant_me', 'cbt_exam_start', 'cbt_exam_get',
        'cbt_exam_answer', 'cbt_exam_heartbeat', 'cbt_exam_finish',
        'cbt_participant_result',
        'cbt_admin_participants_list', 'cbt_admin_participant_save',
        'cbt_admin_participants_export', 'cbt_admin_participants_import',
        'cbt_admin_participant_get', 'cbt_admin_participant_delete',
        'cbt_admin_participant_reset_password', 'cbt_admin_participant_toggle_active',
        'cbt_admin_formations_list', 'cbt_admin_formation_save', 'cbt_admin_formation_delete',
        'cbt_admin_admins_list', 'cbt_admin_admin_save', 'cbt_admin_admin_delete',
        'cbt_admin_admin_reset_password',
        'cbt_admin_questions_list', 'cbt_admin_question_save', 'cbt_admin_question_delete',
        'cbt_admin_questions_import', 'cbt_admin_questions_export',
        'cbt_admin_packages_list', 'cbt_admin_package_get', 'cbt_admin_package_save',
        'cbt_admin_package_lock', 'cbt_admin_package_unlock', 'cbt_admin_package_generate_formation',
        'cbt_admin_schedules_list', 'cbt_admin_schedule_save', 'cbt_admin_schedule_get',
        'cbt_admin_schedule_cancel', 'cbt_admin_schedule_status',
        'cbt_admin_results_list', 'cbt_admin_results_export', 'cbt_admin_result_get',
        'cbt_admin_dashboard', 'cbt_admin_monitoring', 'cbt_admin_settings_get',
        'cbt_admin_settings_put', 'cbt_admin_audit_list', 'cbt_admin_backup',
        'cbt_admin_exam_reset', 'cbt_admin_cron_status', 'cbt_admin_run_finalize'
      ])
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%I(%s) TO authenticated, service_role',
                   r.proname, r.args);
  END LOOP;

  -- 4) Fungsi internal: pastikan tidak dapat dijalankan klien mana pun
  FOR r IN
    SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY(ARRAY[
        'cbt_current_user', 'cbt_require_peserta', 'cbt_guard_admin',
        'cbt_digits', 'cbt_valid_email', 'cbt_get_settings',
        'cbt_setting_bool', 'cbt_setting_num', 'cbt_audit', 'cbt_effective_flags',
        'cbt_auth_email', 'cbt_provision_auth_user', 'cbt_set_auth_password',
        'cbt_set_auth_email', 'cbt_migrate_legacy_auth_email',
        'cbt_generate_snapshot', 'cbt_exam_payload', 'cbt_finalize_exam',
        'cbt_auto_finalize_expired', 'cbt_snapshot_for_schedule', 'set_updated_at'
      ])
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%I(%s) FROM PUBLIC, anon, authenticated',
                   r.proname, r.args);
  END LOOP;
END
$$;

-- ---------------------------------------------------------------------
-- Verifikasi operasional (tampak di output SQL Editor):
-- harus 0 — seluruh fungsi eksternal wajib sudah bisa dijalankan
-- authenticated. Bila ada baris, GRANT gagal → periksa daftar fungsi
-- di atas terhadap migration yang terpasang.
-- ---------------------------------------------------------------------
SELECT p.proname AS fungsi_belum_bergerbit
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
    'cbt_me', 'cbt_login_touch', 'cbt_is_superadmin', 'cbt_participant_me',
    'cbt_exam_start', 'cbt_exam_get', 'cbt_exam_answer', 'cbt_exam_heartbeat',
    'cbt_exam_finish', 'cbt_participant_result', 'cbt_admin_dashboard'
  )
  AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE');
