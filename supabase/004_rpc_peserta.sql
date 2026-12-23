-- =====================================================================
-- TEST-CBT SIREK :: 004_rpc_peserta.sql — API UJIAN PESERTA (lanjutan)
-- Port dari routes-participant.js. Toleransi koneksi terakhir: 30 detik.
-- Semua penulisan jawaban divalidasi: kepemilikan + status BERLANGSUNG
-- + waktu server. Setelah SELESAI/WAKTU_HABIS jawaban terkunci permanen.
-- =====================================================================

-- ---------------------------------------------------------------------
-- GET /api/participant/exam — lanjutkan ujian setelah refresh
-- PATCH AUDIT: VOLATILE (bukan STABLE) — fungsi ini MEMANGGIL
-- cbt_finalize_exam/cbt_auto_finalize_expired yang MENULIS. Fungsi
-- STABLE dijalankan PostgREST dalam transaksi read-only sehingga versi
-- STABLE gagal "cannot execute INSERT in a read-only transaction"
-- di produksi tepat saat waktu habis — finalisasi lazy tidak jalan.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_exam_get() RETURNS jsonb
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; pe participant_exams%ROWTYPE; fin participant_exams%ROWTYPE;
        s jsonb; sched exam_schedules%ROWTYPE;
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan.'); END IF;

  SELECT * INTO pe FROM participant_exams WHERE participant_id = p.id AND status = 'BERLANGSUNG'
    ORDER BY created_at DESC LIMIT 1;
  IF pe.id IS NULL THEN
    -- waktu habis namun belum difinalisasi → finalisasi dulu agar status akurat
    PERFORM cbt_auto_finalize_expired(5);
    SELECT * INTO fin FROM participant_exams WHERE participant_id = p.id AND status IN ('SELESAI','WAKTU_HABIS')
      ORDER BY created_at DESC LIMIT 1;
    IF fin.id IS NOT NULL THEN
      RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
        'exam', jsonb_build_object('id', fin.id, 'status', fin.status, 'deadline_at', fin.deadline_at), 'finished', true));
    END IF;
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_NOT_ONGOING','message','Tidak ada ujian yang sedang berlangsung.');
  END IF;
  IF pe.deadline_at < now() - interval '30 seconds' THEN
    PERFORM cbt_finalize_exam(pe.id, 'WAKTU_HABIS');
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'exam', jsonb_build_object('id', pe.id, 'status', 'WAKTU_HABIS', 'deadline_at', pe.deadline_at), 'finished', true));
  END IF;

  s := cbt_get_settings();
  SELECT s2.* INTO sched FROM schedule_participants sp
    JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL
    WHERE sp.participant_id = p.id ORDER BY (s2.status = 'AKTIF') DESC, s2.start_at DESC LIMIT 1;

  RETURN jsonb_build_object('ok', true, 'data',
    jsonb_build_object(
      'exam', jsonb_build_object('id', pe.id, 'status', pe.status, 'started_at', pe.started_at, 'deadline_at', pe.deadline_at),
      'schedule', CASE WHEN NOT FOUND THEN NULL ELSE jsonb_build_object(
        'id', sched.id, 'title', sched.title, 'description', sched.description,
        'start_at', sched.start_at, 'end_at', sched.end_at, 'duration_minutes', sched.duration_minutes) END,
      'flags', CASE WHEN FOUND THEN cbt_effective_flags(sched, s) ELSE '{}'::jsonb END,
      'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
    || cbt_exam_payload(pe.id));
END $$;

-- ---------------------------------------------------------------------
-- PUT /api/participant/exam/answer — autosave jawaban (dikunci saat selesai)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_exam_answer(
  p_question uuid, p_label varchar DEFAULT NULL, p_marked boolean DEFAULT false, p_confirmed boolean DEFAULT false,
  p_ip varchar DEFAULT NULL, p_ua varchar DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; pe participant_exams%ROWTYPE; v_part uuid; answered int; v_label varchar := NULL;
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  IF p_label IS NOT NULL AND p_label <> '' THEN
    IF p_label NOT IN ('A','B','C','D','E') THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','INVALID_LABEL','message','Pilihan jawaban harus A–E.');
    END IF;
    v_label := p_label;
  END IF;

  -- Kepemilikan: soal harus milik ujian milik pemanggil
  SELECT pe2.* INTO pe FROM participant_exam_questions pq
    JOIN participant_exams pe2 ON pe2.id = pq.participant_exam_id
    JOIN participants p ON p.id = pe2.participant_id AND p.deleted_at IS NULL
    WHERE pq.id = p_question AND p.user_id = u.id LIMIT 1;
  IF pe.id IS NULL THEN
    RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Anda tidak berwenang menyimpan jawaban pada soal ini.');
  END IF;
  IF pe.status <> 'BERLANGSUNG' THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_ENDED','message','Ujian sudah selesai. Jawaban dikunci.');
  END IF;
  IF pe.deadline_at < now() - interval '30 seconds' THEN
    PERFORM cbt_finalize_exam(pe.id, 'WAKTU_HABIS');
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_ENDED','message','Waktu ujian telah habis. Jawaban terakhir yang terkirim tetap diproses.');
  END IF;

  INSERT INTO participant_answers
    (participant_exam_id, exam_question_id, selected_label, is_marked, is_confirmed, answered_at)
  VALUES (pe.id, p_question, v_label, COALESCE(p_marked,false), COALESCE(p_confirmed,false),
          CASE WHEN v_label IS NULL THEN NULL ELSE now() END)
  ON CONFLICT (participant_exam_id, exam_question_id) DO UPDATE SET
    selected_label = EXCLUDED.selected_label,
    is_marked = EXCLUDED.is_marked,
    is_confirmed = EXCLUDED.is_confirmed,
    answered_at = CASE WHEN EXCLUDED.selected_label IS NULL THEN participant_answers.answered_at ELSE now() END,
    updated_at = now();

  SELECT count(*) FILTER (WHERE selected_label IS NOT NULL) INTO answered
    FROM participant_answers WHERE participant_exam_id = pe.id;

  -- PATCH PERFORMA (audit total): audit log per-autosave DIHAPUS.
  -- 500 peserta × 120 jawaban = 60.000 tulis ganda pada audit_logs dalam
  -- satu sesi ujian — beban tulis terbesar saat serentak dan menggelembung
  -- tabel audit. Status jawaban cukup tercatat pada participant_answers
  -- (selected_label, answered_at, updated_at) + EXAM_START/EXAM_FINISH
  -- tetap teraudit. Tidak ada kehilangan informasi integritas.

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'deadline_at', pe.deadline_at, 'answered_count', answered));
END $$;

-- ---------------------------------------------------------------------
-- POST /api/participant/exam/heartbeat — sinkron waktu & koneksi
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_exam_heartbeat() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; pe participant_exams%ROWTYPE; fin participant_exams%ROWTYPE; answered int;
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan.'); END IF;

  SELECT * INTO pe FROM participant_exams WHERE participant_id = p.id AND status='BERLANGSUNG'
    ORDER BY created_at DESC LIMIT 1;
  IF pe.id IS NULL OR pe.deadline_at < now() - interval '30 seconds' THEN
    IF pe.id IS NOT NULL THEN
      PERFORM cbt_finalize_exam(pe.id, 'WAKTU_HABIS');
      RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
        'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
        'status', 'WAKTU_HABIS', 'exam_id', pe.id));
    END IF;
    SELECT * INTO fin FROM participant_exams WHERE participant_id = p.id AND status IN ('SELESAI','WAKTU_HABIS')
      ORDER BY created_at DESC LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
      'status', COALESCE(fin.status, 'TIDAK_ADA_UJIAN')));
  END IF;

  UPDATE exam_sessions SET last_seen_at = now() WHERE participant_exam_id = pe.id AND ended_at IS NULL;
  SELECT count(*) FILTER (WHERE selected_label IS NOT NULL) INTO answered
    FROM participant_answers WHERE participant_exam_id = pe.id;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'deadline_at', pe.deadline_at, 'status', 'BERLANGSUNG', 'answered_count', answered));
END $$;

-- ---------------------------------------------------------------------
-- POST /api/participant/exam/finish — finalisasi oleh peserta
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_exam_finish(p_ip varchar DEFAULT NULL, p_ua varchar DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; pe participant_exams%ROWTYPE; fin participant_exams%ROWTYPE;
        res jsonb; s jsonb; sched exam_schedules%ROWTYPE; flags jsonb; overdue boolean;
        summary jsonb;
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan.'); END IF;

  SELECT * INTO pe FROM participant_exams WHERE participant_id = p.id AND status='BERLANGSUNG'
    ORDER BY created_at DESC LIMIT 1;
  IF pe.id IS NULL THEN
    SELECT * INTO fin FROM participant_exams WHERE participant_id = p.id AND status IN ('SELESAI','WAKTU_HABIS')
      ORDER BY created_at DESC LIMIT 1;
    IF fin.id IS NOT NULL THEN
      RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('status', fin.status, 'already', true));
    END IF;
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_NOT_ONGOING','message','Tidak ada ujian yang sedang berlangsung.');
  END IF;

  overdue := pe.deadline_at < now() - interval '30 seconds';
  res := cbt_finalize_exam(pe.id, CASE WHEN overdue THEN 'WAKTU_HABIS' ELSE 'PESERTA' END);
  IF NOT (res->>'ok')::boolean THEN RETURN res; END IF;
  PERFORM cbt_audit(CASE WHEN overdue THEN 'EXAM_AUTO_FINALIZE' ELSE 'EXAM_FINISH' END,
    'participant_exam', pe.id, jsonb_build_object('reason', CASE WHEN overdue THEN 'WAKTU_HABIS' ELSE 'PESERTA' END,
      'final_score', res->'summary'->>'final_score'), p_ip, p_ua, u.id, p.id);

  s := cbt_get_settings();
  SELECT s2.* INTO sched FROM schedule_participants sp
    JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL
    WHERE sp.participant_id = p.id ORDER BY (s2.status = 'AKTIF') DESC, s2.start_at DESC LIMIT 1;
  flags := CASE WHEN FOUND THEN cbt_effective_flags(sched, s) ELSE '{}'::jsonb END;

  summary := jsonb_build_object(
    'status', res->>'status',
    'total_questions', COALESCE((res->'summary'->>'total_questions')::int, 0),
    'answered', COALESCE(((res->'summary'->>'correct_count')::int + (res->'summary'->>'wrong_count')::int), 0),
    'unanswered', COALESCE((res->'summary'->>'unanswered_count')::int, 0),
    'marked', COALESCE((res->'summary'->>'marked_count')::int, 0),
    'show_score', COALESCE((flags->>'show_score_to_participant')::boolean, false));
  RETURN jsonb_build_object('ok', true, 'data', summary);
END $$;

-- ---------------------------------------------------------------------
-- GET /api/participant/result — hasil sesuai kebijakan panitia
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_participant_result() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; r record; s jsonb; show_score boolean; show_passing boolean;
        e exam_results%ROWTYPE; passing text;
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan.'); END IF;

  SELECT pe.id, pe.status, pe.started_at, pe.finished_at, s2.id AS schedule_id, s2.title AS schedule_title,
         s2.show_score_to_participant, s2.show_passing_status
    INTO r FROM participant_exams pe
    JOIN exam_schedules s2 ON s2.id = pe.schedule_id
    WHERE pe.participant_id = p.id AND pe.status IN ('SELESAI','WAKTU_HABIS')
    ORDER BY pe.created_at DESC LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok',false,'status',404,'error','RESULT_NOT_READY','message','Ujian belum selesai. Hasil akan tersedia setelah ujian berakhir.');
  END IF;

  s := cbt_get_settings();
  show_score := COALESCE(r.show_score_to_participant, cbt_setting_bool(s,'default_show_score_to_participant', false));
  show_passing := COALESCE(r.show_passing_status, cbt_setting_bool(s,'default_show_passing_status', false));

  IF NOT show_score THEN
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'status', r.status, 'schedule_title', r.schedule_title, 'finished_at', r.finished_at,
      'score_visible', false, 'message', 'Ujian selesai. Hasil akan diumumkan oleh panitia sesuai ketentuan.'));
  END IF;

  SELECT * INTO e FROM exam_results WHERE participant_exam_id = r.id LIMIT 1;
  IF e.id IS NULL THEN
    RETURN jsonb_build_object('ok',false,'status',404,'error','RESULT_NOT_READY','message','Hasil belum diproses.');
  END IF;
  passing := NULL;
  IF show_passing AND (s->>'passing_score') IS NOT NULL AND (s->>'passing_score') <> 'null' THEN
    passing := CASE WHEN e.final_score >= (s->>'passing_score')::numeric THEN 'LULUS' ELSE 'TIDAK_LULUS' END;
  END IF;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'status', r.status, 'schedule_title', r.schedule_title, 'started_at', r.started_at, 'finished_at', r.finished_at,
    'score_visible', true, 'total_questions', e.total_questions, 'correct_count', e.correct_count,
    'wrong_count', e.wrong_count, 'unanswered_count', e.unanswered_count,
    'score_general', e.score_general, 'score_specific', e.score_specific, 'final_score', e.final_score,
    'passing', passing));
END $$;
