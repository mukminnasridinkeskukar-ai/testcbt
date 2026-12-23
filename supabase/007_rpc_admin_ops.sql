-- =====================================================================
-- TEST-CBT SIREK :: 007_rpc_admin_ops.sql — SUPERADMIN (bagian 2)
-- Paket soal, jadwal, hasil, dashboard, monitoring, pengaturan,
-- audit log, backup, dan RESET UJIAN beraudit (fitur wajib spesifikasi).
-- =====================================================================

-- =====================================================================
-- PAKET SOAL: daftar / detail / simpan / kunci / buka / generate massal
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_packages_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 20, p_search text DEFAULT '', p_formation_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(5, LEAST(COALESCE(p_per_page,20), 500));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT p.id AS participant_id, p.full_name, p.participant_code, f.name AS formation_name,
           pkg.id AS package_id, pkg.status AS package_status, pkg.general_count, pkg.specific_count,
           EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status = 'BERLANGSUNG') AS exam_started
    FROM participants p
    JOIN users u ON u.id = p.user_id
    LEFT JOIN formations f ON f.id = p.formation_id
    LEFT JOIN question_packages pkg ON pkg.participant_id = p.id AND pkg.deleted_at IS NULL
    WHERE p.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id))
  SELECT count(*) INTO v_total FROM base;

  WITH base AS (
    SELECT p.id AS participant_id, p.full_name, p.participant_code, f.name AS formation_name,
           pkg.id AS package_id, pkg.status AS package_status, pkg.general_count, pkg.specific_count,
           EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status = 'BERLANGSUNG') AS exam_started
    FROM participants p
    JOIN users u ON u.id = p.user_id
    LEFT JOIN formations f ON f.id = p.formation_id
    LEFT JOIN question_packages pkg ON pkg.participant_id = p.id AND pkg.deleted_at IS NULL
    WHERE p.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id)),
  page_rows AS (SELECT * FROM base ORDER BY full_name LIMIT v_per OFFSET v_off)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'participant_id', participant_id, 'full_name', full_name, 'participant_code', participant_code,
      'formation_name', formation_name, 'package_id', package_id, 'package_status', package_status,
      'general_count', general_count, 'specific_count', specific_count, 'exam_started', exam_started)
    ORDER BY full_name), '[]'::jsonb) INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_package_get(p_participant_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p participants%ROWTYPE; pkg question_packages%ROWTYPE; qs jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_participant_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;
  qs := '[]'::jsonb;
  IF pkg.id IS NOT NULL THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('question_id', pq.question_id, 'type', q.type)
        ORDER BY pq.sort_order), '[]'::jsonb) INTO qs
    FROM package_questions pq
    JOIN questions q ON q.id = pq.question_id
    WHERE pq.package_id = pkg.id;
  END IF;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'participant', jsonb_build_object('id', p.id, 'full_name', p.full_name, 'participant_code', p.participant_code,
      'formation_id', p.formation_id,
      'formation_name', (SELECT name FROM formations WHERE id = p.formation_id)),
    'bank', jsonb_build_object(
      'umum', (SELECT count(*) FROM questions WHERE type='UMUM' AND deleted_at IS NULL AND is_active),
      'khusus', (SELECT count(*) FROM questions WHERE type='KHUSUS' AND formation_id = p.formation_id AND deleted_at IS NULL AND is_active)),
    'package', CASE WHEN pkg.id IS NULL THEN NULL ELSE jsonb_build_object(
      'id', pkg.id, 'status', pkg.status, 'general_count', pkg.general_count,
      'specific_count', pkg.specific_count, 'locked_at', pkg.locked_at) END,
    'exam_started', EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status = 'BERLANGSUNG'),
    'questions', qs));
END $$;

-- =====================================================================
-- PAKET SOAL: simpan (RANDOM / MANUAL) — port routes-admin-bank.save
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_package_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p_id uuid := NULLIF(p_body->>'participant_id','')::uuid; p participants%ROWTYPE;
        v_mode text := COALESCE(p_body->>'mode','RANDOM');
        pkg question_packages%ROWTYPE; v_g uuid[]; v_k uuid[]; v_need_g int := 20; v_need_k int := 100;
        v_formation uuid;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  IF EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status = 'BERLANGSUNG') THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_STARTED','message','Ujian sudah dimulai — paket tidak dapat diubah.');
  END IF;
  v_formation := p.formation_id;

  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;
  IF pkg.id IS NULL THEN
    INSERT INTO question_packages (participant_id, formation_id, name, created_by)
      VALUES (p.id, v_formation, 'Paket ' || p.participant_code, g.id) RETURNING * INTO pkg;
    DELETE FROM package_questions WHERE package_id = pkg.id;
  END IF;
  IF pkg.status = 'TERKUNCI' THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','LOCKED','message','Paket terkunci — buka kunci terlebih dahulu.');
  END IF;

  IF v_mode = 'RANDOM' THEN
    SELECT COALESCE(array_agg(id) FILTER (WHERE rn <= 20), '{}') INTO v_g FROM (
      SELECT id, row_number() OVER (ORDER BY random()) rn FROM questions
      WHERE type='UMUM' AND deleted_at IS NULL AND is_active) x;
    SELECT COALESCE(array_agg(id) FILTER (WHERE rn <= 100), '{}') INTO v_k FROM (
      SELECT id, row_number() OVER (ORDER BY random()) rn FROM questions
      WHERE type='KHUSUS' AND formation_id = v_formation AND deleted_at IS NULL AND is_active) x;
    IF array_length(v_g,1) < v_need_g OR array_length(v_k,1) < v_need_k THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','BANK_INSUFFICIENT','message',
        'Bank soal tidak cukup. Umum: ' || COALESCE(array_length(v_g,1),0) || '/20 · Khusus formasi: ' ||
        COALESCE(array_length(v_k,1),0) || '/100.');
    END IF;
  ELSE
    v_g := (SELECT COALESCE(array_agg(x::uuid), '{}') FROM jsonb_array_elements_text(COALESCE(p_body->'general_ids','[]'::jsonb)) x);
    v_k := (SELECT COALESCE(array_agg(x::uuid), '{}') FROM jsonb_array_elements_text(COALESCE(p_body->'specific_ids','[]'::jsonb)) x);
    IF array_length(v_g,1) <> 20 OR array_length(v_k,1) <> 100 THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','COUNT_MISMATCH','message',
        'Pilih tepat 20 soal umum dan 100 soal khusus (saat ini ' || COALESCE(array_length(v_g,1),0) || '/' ||
        COALESCE(array_length(v_k,1),0) || ').');
    END IF;
    IF EXISTS (SELECT 1 FROM questions q WHERE q.id = ANY(v_g) AND (q.type <> 'UMUM' OR q.deleted_at IS NOT NULL OR NOT q.is_active))
       OR EXISTS (SELECT 1 FROM questions q WHERE q.id = ANY(v_k) AND (q.type <> 'KHUSUS' OR q.formation_id <> v_formation OR q.deleted_at IS NOT NULL OR NOT q.is_active)) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','INVALID_SELECTION','message','Ada soal tidak valid/nonaktif/tidak sesuai jenis atau formasi.');
    END IF;
  END IF;

  DELETE FROM package_questions WHERE package_id = pkg.id;
  INSERT INTO package_questions (package_id, question_id, sort_order)
    SELECT pkg.id, q, row_number() OVER () FROM unnest(v_g || v_k) q;
  UPDATE question_packages SET status='AKTIF', general_count = COALESCE(array_length(v_g,1),0),
    specific_count = COALESCE(array_length(v_k,1),0), formation_id = v_formation, updated_at = now()
  WHERE id = pkg.id;
  PERFORM cbt_audit('PACKAGE_SAVE', 'question_packages', pkg.id,
    jsonb_build_object('mode', v_mode, 'general', COALESCE(array_length(v_g,1),0), 'specific', COALESCE(array_length(v_k,1),0)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('saved', true,
    'general_count', COALESCE(array_length(v_g,1),0), 'specific_count', COALESCE(array_length(v_k,1),0)));
END $$;

-- =====================================================================
-- PAKET SOAL: kunci (snapshot dibuat bila sudah terjadwal) / buka kunci
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_package_lock(p_participant_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p participants%ROWTYPE; pkg question_packages%ROWTYPE; s jsonb;
        snap_count int; v_sched record; v_random boolean; msg text;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_participant_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;
  IF pkg.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',409,'error','NO_PACKAGE','message','Paket belum dibuat — atur soal terlebih dahulu.'); END IF;
  IF pkg.general_count <> 20 OR pkg.specific_count <> 100 THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','COUNT_INVALID','message',
      'Komposisi harus tepat 20 umum + 100 khusus (saat ini ' || pkg.general_count || '+' || pkg.specific_count || ').');
  END IF;
  IF EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status IN ('BERLANGSUNG','SELESAI','WAKTU_HABIS')) THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_STARTED','message','Ujian sudah dimulai/selesai — paket terkunci otomatis.');
  END IF;

  s := cbt_get_settings();
  v_random := COALESCE(
    (SELECT sp.is_random_questions FROM schedule_participants spc
       JOIN exam_schedules sp ON sp.id = spc.schedule_id
       WHERE spc.participant_id = p.id ORDER BY (sp.status='AKTIF') DESC, sp.start_at DESC LIMIT 1),
    cbt_setting_bool(s,'default_is_random_questions', true));

  UPDATE question_packages SET status='TERKUNCI', locked_at=now(), updated_at=now() WHERE id = pkg.id;

  -- Pre-generate snapshot untuk semua ujian TERJADWAL peserta ini
  snap_count := 0;
  FOR v_sched IN SELECT pe.id FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status = 'TERJADWAL' LOOP
    snap_count := cbt_generate_snapshot(v_sched.id, p.id, pkg.id, v_random);
    IF snap_count <> 120 THEN
      UPDATE question_packages SET status='AKTIF', locked_at=NULL WHERE id = pkg.id;
      RETURN jsonb_build_object('ok',false,'status',409,'error','SNAPSHOT_INVALID','message',
        'Snapshot gagal (' || snap_count || '/120) — cek paket/bank soal.');
    END IF;
  END LOOP;

  msg := 'Paket dikunci (20 umum + 100 khusus).' || CASE WHEN snap_count > 0 THEN ' Snapshot soal sudah dibuat untuk ujian terjadwal.' ELSE '' END;
  PERFORM cbt_audit('PACKAGE_LOCK', 'question_packages', pkg.id, jsonb_build_object('participant', p.participant_code));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('message', msg, 'snapshot_generated', snap_count > 0));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_package_unlock(p_participant_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p participants%ROWTYPE; pkg question_packages%ROWTYPE;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_participant_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  IF EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status <> 'TERJADWAL') THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_STARTED','message','Ujian sudah dimulai — paket tidak dapat dibuka.');
  END IF;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;
  IF pkg.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',409,'error','NO_PACKAGE','message','Paket belum dibuat.'); END IF;
  UPDATE question_packages SET status='DRAFT', locked_at=NULL, updated_at=now() WHERE id = pkg.id;
  -- snapshot lama (pra-generate) dihapus agar dibuat ulang saat kunci ulang
  DELETE FROM participant_exam_questions pq
    USING participant_exams pe
    WHERE pq.participant_exam_id = pe.id
      AND pe.participant_id = p.id AND pe.status = 'TERJADWAL';
  PERFORM cbt_audit('PACKAGE_UNLOCK', 'question_packages', pkg.id, jsonb_build_object('participant', p.participant_code));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('unlocked', true));
END $$;

-- =====================================================================
-- PAKET SOAL: generate massal per formasi
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_package_generate_formation(p_formation_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p participants%ROWTYPE; res jsonb; ok int := 0; failed jsonb := '[]'::jsonb;
        bank_g int; bank_k int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT count(*) INTO bank_g FROM questions WHERE type='UMUM' AND deleted_at IS NULL AND is_active;
  SELECT count(*) INTO bank_k FROM questions WHERE type='KHUSUS' AND formation_id = p_formation_id AND deleted_at IS NULL AND is_active;
  IF bank_g < 20 OR bank_k < 100 THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','BANK_INSUFFICIENT','message',
      'Bank soal tidak cukup: umum ' || bank_g || '/20, khusus formasi ' || bank_k || '/100.');
  END IF;

  FOR p IN SELECT * FROM participants WHERE formation_id = p_formation_id AND deleted_at IS NULL AND status = 'AKTIF' LOOP
    IF EXISTS (SELECT 1 FROM participant_exams pe WHERE pe.participant_id = p.id AND pe.status IN ('BERLANGSUNG','SELESAI','WAKTU_HABIS')) THEN
      CONTINUE;
    END IF;
    res := cbt_admin_package_save(jsonb_build_object('participant_id', p.id, 'mode', 'RANDOM'));
    IF (res->>'ok')::boolean THEN
      res := cbt_admin_package_lock(p.id);
      IF (res->>'ok')::boolean THEN ok := ok + 1;
      ELSE failed := failed || jsonb_build_array(jsonb_build_object('participant_code', p.participant_code, 'reason', res->>'message')); END IF;
    ELSE
      failed := failed || jsonb_build_array(jsonb_build_object('participant_code', p.participant_code, 'reason', res->>'message'));
    END IF;
  END LOOP;

  PERFORM cbt_audit('PACKAGE_GENERATE_FORMATION', 'formations', p_formation_id,
    jsonb_build_object('success', ok, 'failed', jsonb_array_length(failed)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('success_count', ok, 'failed', failed));
END $$;

-- =====================================================================
-- JADWAL: daftar
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_schedules_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 20, p_search text DEFAULT '', p_status text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(5, LEAST(COALESCE(p_per_page,20), 200));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT s.id, s.title, s.description, s.exam_date, s.start_at, s.end_at, s.duration_minutes,
           s.status, s.cancel_reason, f.name AS formation_name,
           (SELECT count(*) FROM schedule_participants sp WHERE sp.schedule_id = s.id) AS scheduled_count,
           (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s.id AND pe.status = 'BERLANGSUNG') AS ongoing_count,
           (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s.id AND pe.status IN ('SELESAI','WAKTU_HABIS')) AS finished_count
    FROM exam_schedules s LEFT JOIN formations f ON f.id = s.formation_id
    WHERE s.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = '' OR s.title ILIKE '%'||p_search||'%')
      AND (COALESCE(p_status,'') = '' OR s.status = p_status))
  SELECT count(*) INTO v_total FROM base;

  WITH base AS (
    SELECT s.id, s.title, s.description, s.exam_date, s.start_at, s.end_at, s.duration_minutes,
           s.status, s.cancel_reason, f.name AS formation_name,
           (SELECT count(*) FROM schedule_participants sp WHERE sp.schedule_id = s.id) AS scheduled_count,
           (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s.id AND pe.status = 'BERLANGSUNG') AS ongoing_count,
           (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s.id AND pe.status IN ('SELESAI','WAKTU_HABIS')) AS finished_count
    FROM exam_schedules s LEFT JOIN formations f ON f.id = s.formation_id
    WHERE s.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = '' OR s.title ILIKE '%'||p_search||'%')
      AND (COALESCE(p_status,'') = '' OR s.status = p_status)),
  page_rows AS (SELECT * FROM base ORDER BY start_at DESC LIMIT v_per OFFSET v_off)
  SELECT COALESCE(jsonb_agg(to_jsonb(page_rows) ORDER BY start_at DESC), '[]'::jsonb) INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

-- =====================================================================
-- JADWAL: detail + peserta terjadwal
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_schedule_get(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; s exam_schedules%ROWTYPE; parts jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO s FROM exam_schedules WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF s.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Jadwal tidak ditemukan.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'participant_id', p.id, 'full_name', p.full_name, 'participant_code', p.participant_code,
      'formation_code', f.code,
      'exam_status', pe.status, 'started_at', pe.started_at, 'finished_at', pe.finished_at,
      'final_score', r.final_score)
    ORDER BY p.full_name), '[]'::jsonb) INTO parts
  FROM schedule_participants spc
  JOIN participants p ON p.id = spc.participant_id
  LEFT JOIN formations f ON f.id = p.formation_id
  LEFT JOIN participant_exams pe ON pe.participant_id = p.id AND pe.schedule_id = s.id
  LEFT JOIN exam_results r ON r.participant_exam_id = pe.id
  WHERE spc.schedule_id = s.id;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'schedule', jsonb_build_object(
      'id', s.id, 'title', s.title, 'description', s.description, 'exam_date', s.exam_date,
      'start_at', s.start_at, 'end_at', s.end_at, 'duration_minutes', s.duration_minutes,
      'status', s.status, 'cancel_reason', s.cancel_reason, 'formation_id', s.formation_id,
      'formation_name', (SELECT name FROM formations WHERE id = s.formation_id),
      'is_random_questions', s.is_random_questions, 'allow_back_navigation', s.allow_back_navigation,
      'allow_mark_review', s.allow_mark_review, 'show_score_to_participant', s.show_score_to_participant,
      'show_passing_status', s.show_passing_status),
    'participants', parts));
END $$;

-- =====================================================================
-- JADWAL: simpan (buat/edit). Input jam = WITA ("YYYY-MM-DDTHH:mm")
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_schedule_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; s_id uuid := NULLIF(p_body->>'id','')::uuid; s exam_schedules%ROWTYPE;
        v_start timestamptz; v_end timestamptz;
        v_mode text := COALESCE(p_body->>'target_mode','FORMATION');
        v_formation uuid := NULLIF(p_body->>'formation_id','')::uuid;
        v_ids uuid[]; v_dur int := COALESCE((p_body->>'duration_minutes')::int, 120);
        v_conflicts int; v_n int; v_started int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF COALESCE(btrim(COALESCE(p_body->>'title','')),'') = '' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Judul jadwal wajib diisi.');
  END IF;
  BEGIN
    v_start := (p_body->>'start_at')::timestamp AT TIME ZONE 'Asia/Makassar';
    v_end   := (p_body->>'end_at')::timestamp AT TIME ZONE 'Asia/Makassar';
  EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Format waktu tidak valid (gunakan WITA: YYYY-MM-DD HH:mm).');
  END;
  IF v_end <= v_start THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Batas akhir harus setelah jam mulai.');
  END IF;
  IF v_dur < 1 OR v_dur > 600 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Durasi 1–600 menit.');
  END IF;

  IF v_mode = 'FORMATION' THEN
    IF v_formation IS NULL THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Pilih formasi untuk mode kolektif.');
    END IF;
    SELECT COALESCE(array_agg(id),'{}') INTO v_ids FROM participants
      WHERE formation_id = v_formation AND deleted_at IS NULL AND status = 'AKTIF';
  ELSE
    v_ids := (SELECT COALESCE(array_agg(x::uuid),'{}') FROM jsonb_array_elements_text(COALESCE(p_body->'participant_ids','[]'::jsonb)) x);
  END IF;
  v_n := COALESCE(array_length(v_ids,1),0);
  IF v_n = 0 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','NO_TARGET','message','Tidak ada peserta target (formasi kosong / belum memilih peserta).');
  END IF;
  IF EXISTS (SELECT 1 FROM participants p WHERE p.id = ANY(v_ids) AND (p.deleted_at IS NOT NULL OR p.status <> 'AKTIF')) THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Ada peserta target yang tidak aktif/tidak ditemukan.');
  END IF;

  IF s_id IS NULL THEN
    -- konflik jendela waktu pada jadwal AKTIF lain untuk peserta target
    SELECT count(DISTINCT sp.participant_id) INTO v_conflicts
      FROM schedule_participants sp
      JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL AND s2.status = 'AKTIF'
      WHERE sp.participant_id = ANY(v_ids) AND s2.start_at < v_end AND s2.end_at > v_start;
    IF v_conflicts > 0 THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','TIME_CONFLICT','message',
        v_conflicts || ' peserta sudah terjadwal pada jadwal AKTIF lain dengan jendela waktu beririsan.');
    END IF;
    INSERT INTO exam_schedules (title, description, exam_date, start_at, end_at, duration_minutes,
                                formation_id, status, is_random_questions, allow_back_navigation,
                                allow_mark_review, show_score_to_participant, show_passing_status, created_by)
    VALUES (btrim(p_body->>'title'), p_body->>'description', COALESCE(NULLIF(p_body->>'exam_date','')::date, (v_start AT TIME ZONE 'Asia/Makassar')::date),
            v_start, v_end, v_dur, CASE WHEN v_mode='FORMATION' THEN v_formation ELSE NULL END,
            COALESCE(p_body->>'status','DRAFT'),
            NULLIF(p_body->>'is_random_questions','null')::boolean, NULLIF(p_body->>'allow_back_navigation','null')::boolean,
            NULLIF(p_body->>'allow_mark_review','null')::boolean, NULLIF(p_body->>'show_score_to_participant','null')::boolean,
            NULLIF(p_body->>'show_passing_status','null')::boolean, g.id)
    RETURNING * INTO s;
    INSERT INTO schedule_participants (schedule_id, participant_id)
      SELECT s.id, t FROM unnest(v_ids) t ON CONFLICT DO NOTHING;
    -- baris ujian TERJADWAL + snapshot bila paket terkunci
    INSERT INTO participant_exams (participant_id, schedule_id, status)
      SELECT p.id, s.id, 'TERJADWAL' FROM participants p WHERE p.id = ANY(v_ids) ON CONFLICT DO NOTHING;
    PERFORM 1;
    PERFORM cbt_snapshot_for_schedule(s.id);
    PERFORM cbt_audit('SCHEDULE_CREATE', 'exam_schedules', s.id, jsonb_build_object('title', s.title, 'targets', v_n));
  ELSE
    SELECT * INTO s FROM exam_schedules WHERE id = s_id AND deleted_at IS NULL LIMIT 1;
    IF s.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Jadwal tidak ditemukan.'); END IF;
    SELECT count(*) INTO v_started FROM participant_exams WHERE schedule_id = s_id AND status <> 'TERJADWAL';
    IF v_started > 0 THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_STARTED','message','Ada peserta yang sudah memulai ujian — jadwal tidak dapat diubah.');
    END IF;
    UPDATE exam_schedules SET
      title = btrim(p_body->>'title'), description = p_body->'description',
      exam_date = COALESCE(NULLIF(p_body->>'exam_date','')::date, exam_date),
      start_at = v_start, end_at = v_end, duration_minutes = v_dur,
      formation_id = CASE WHEN v_mode='FORMATION' THEN v_formation ELSE NULL END,
      status = COALESCE(p_body->>'status', status),
      is_random_questions = NULLIF(p_body->>'is_random_questions','null')::boolean,
      allow_back_navigation = NULLIF(p_body->>'allow_back_navigation','null')::boolean,
      allow_mark_review = NULLIF(p_body->>'allow_mark_review','null')::boolean,
      show_score_to_participant = NULLIF(p_body->>'show_score_to_participant','null')::boolean,
      show_passing_status = NULLIF(p_body->>'show_passing_status','null')::boolean,
      updated_at = now()
    WHERE id = s_id;
    -- segarkan target & snapshot
    DELETE FROM schedule_participants WHERE schedule_id = s_id;
    INSERT INTO schedule_participants (schedule_id, participant_id)
      SELECT s_id, t FROM unnest(v_ids) t ON CONFLICT DO NOTHING;
    DELETE FROM participant_exams WHERE schedule_id = s_id AND status = 'TERJADWAL';
    INSERT INTO participant_exams (participant_id, schedule_id, status)
      SELECT p.id, s_id, 'TERJADWAL' FROM participants p WHERE p.id = ANY(v_ids) ON CONFLICT DO NOTHING;
    DELETE FROM participant_exam_questions WHERE participant_exam_id IN (SELECT id FROM participant_exams WHERE schedule_id = s_id);
    PERFORM cbt_snapshot_for_schedule(s_id);
    PERFORM cbt_audit('SCHEDULE_UPDATE', 'exam_schedules', s_id, jsonb_build_object('title', btrim(p_body->>'title'), 'targets', v_n));
  END IF;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', s.id));
END $$;

-- Snapshot untuk seluruh peserta TERJADWAL berpaket TERKUNCI pada jadwal
CREATE OR REPLACE FUNCTION cbt_snapshot_for_schedule(p_schedule uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE s jsonb; v_random boolean; pe record; v_cnt int;
BEGIN
  s := cbt_get_settings();
  SELECT COALESCE(sc.is_random_questions, cbt_setting_bool(s,'default_is_random_questions', true))
    INTO v_random FROM exam_schedules sc WHERE sc.id = p_schedule;
  FOR pe IN SELECT id, participant_id FROM participant_exams WHERE schedule_id = p_schedule AND status='TERJADWAL' LOOP
    IF EXISTS (SELECT 1 FROM question_packages pkg WHERE pkg.participant_id = pe.participant_id AND pkg.status='TERKUNCI' AND pkg.deleted_at IS NULL) THEN
      v_cnt := cbt_generate_snapshot(pe.id, pe.participant_id,
        (SELECT id FROM question_packages WHERE participant_id = pe.participant_id AND status='TERKUNCI' AND deleted_at IS NULL LIMIT 1),
        v_random);
    END IF;
  END LOOP;
END $$;

-- JADWAL: batalkan (dengan alasan — tercatat di audit + detail jadwal)
CREATE OR REPLACE FUNCTION cbt_admin_schedule_cancel(p_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF COALESCE(btrim(COALESCE(p_reason,'')),'') = '' OR length(btrim(p_reason)) < 5 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Alasan pembatalan wajib (minimal 5 karakter).');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM exam_schedules WHERE id = p_id AND deleted_at IS NULL AND status IN ('DRAFT','AKTIF')) THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','INVALID_STATE','message','Jadwal tidak dapat dibatalkan.');
  END IF;
  UPDATE exam_schedules SET status='DIBATALKAN', cancel_reason = btrim(p_reason), updated_at=now() WHERE id = p_id;
  UPDATE participant_exams SET status='DIBATALKAN', updated_at=now()
    WHERE schedule_id = p_id AND status = 'TERJADWAL';
  PERFORM cbt_audit('SCHEDULE_CANCEL', 'exam_schedules', p_id, jsonb_build_object('reason', btrim(p_reason)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('cancelled', true));
END $$;

-- JADWAL: ubah status (AKTIF / DRAFT / SELESAI)
CREATE OR REPLACE FUNCTION cbt_admin_schedule_status(p_id uuid, p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF p_status NOT IN ('DRAFT','AKTIF','SELESAI') THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Status tidak valid.');
  END IF;
  UPDATE exam_schedules SET status = p_status, updated_at = now() WHERE id = p_id AND deleted_at IS NULL AND status <> 'DIBATALKAN';
  PERFORM cbt_audit('SCHEDULE_STATUS', 'exam_schedules', p_id, jsonb_build_object('status', p_status));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('status', p_status));
END $$;

-- =====================================================================
-- HASIL: daftar / detail / export
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_results_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 20, p_search text DEFAULT '',
  p_formation_id uuid DEFAULT NULL, p_schedule_id uuid DEFAULT NULL, p_status text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(5, LEAST(COALESCE(p_per_page,20), 500));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT pe.id AS exam_id, p.full_name, p.participant_code, p.nik, f.name AS formation_name,
           s.title AS schedule_title, pe.status, r.total_questions, r.correct_count, r.wrong_count,
           r.unanswered_count, r.marked_count, r.score_general, r.score_specific, r.final_score, r.scoring_mode
    FROM participant_exams pe
    JOIN participants p ON p.id = pe.participant_id
    JOIN exam_schedules s ON s.id = pe.schedule_id
    LEFT JOIN formations f ON f.id = p.formation_id
    JOIN exam_results r ON r.participant_exam_id = pe.id
    WHERE pe.status IN ('SELESAI','WAKTU_HABIS')
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id)
      AND (p_schedule_id IS NULL OR pe.schedule_id = p_schedule_id)
      AND (COALESCE(p_status,'') = '' OR pe.status = p_status))
  SELECT count(*) INTO v_total FROM base;

  WITH base AS (
    SELECT pe.id AS exam_id, p.full_name, p.participant_code, p.nik, f.name AS formation_name,
           s.title AS schedule_title, pe.status, r.total_questions, r.correct_count, r.wrong_count,
           r.unanswered_count, r.marked_count, r.score_general, r.score_specific, r.final_score, r.scoring_mode
    FROM participant_exams pe
    JOIN participants p ON p.id = pe.participant_id
    JOIN exam_schedules s ON s.id = pe.schedule_id
    LEFT JOIN formations f ON f.id = p.formation_id
    JOIN exam_results r ON r.participant_exam_id = pe.id
    WHERE pe.status IN ('SELESAI','WAKTU_HABIS')
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id)
      AND (p_schedule_id IS NULL OR pe.schedule_id = p_schedule_id)
      AND (COALESCE(p_status,'') = '' OR pe.status = p_status)),
  page_rows AS (SELECT * FROM base ORDER BY final_score DESC LIMIT v_per OFFSET v_off)
  SELECT COALESCE(jsonb_agg(to_jsonb(page_rows)), '[]'::jsonb) INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_result_get(p_exam_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; qs jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF NOT EXISTS (
    SELECT 1 FROM participant_exams pe
    JOIN participants p ON p.id = pe.participant_id
    JOIN exam_results r ON r.participant_exam_id = pe.id
    WHERE pe.id = p_exam_id AND pe.status IN ('SELESAI','WAKTU_HABIS')) THEN
    RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Hasil tidak ditemukan / ujian belum selesai.');
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'no', pq.no, 'question_type', pq.question_type, 'question_text', pq.question_text,
      'selected_label', a.selected_label, 'correct_label', pq.correct_label,
      'is_correct', (a.selected_label = pq.correct_label), 'is_marked', COALESCE(a.is_marked,false))
    ORDER BY pq.no), '[]'::jsonb) INTO qs
  FROM participant_exam_questions pq
  LEFT JOIN participant_answers a ON a.exam_question_id = pq.id
  WHERE pq.participant_exam_id = p_exam_id;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'exam', (
      SELECT jsonb_build_object(
        'exam_id', pe.id, 'full_name', p.full_name, 'participant_code', p.participant_code,
        'nik', p.nik, 'photo_data', p.photo_data, 'formation_name', f.name,
        'schedule_title', s.title, 'status', pe.status, 'finalize_reason', pe.finalize_reason,
        'started_at', pe.started_at, 'finished_at', pe.finished_at,
        'total_questions', r.total_questions, 'correct_count', r.correct_count,
        'wrong_count', r.wrong_count, 'unanswered_count', r.unanswered_count,
        'marked_count', r.marked_count, 'score_general', r.score_general,
        'score_specific', r.score_specific, 'final_score', r.final_score, 'scoring_mode', r.scoring_mode)
      FROM participant_exams pe
      JOIN participants p ON p.id = pe.participant_id
      JOIN exam_schedules s ON s.id = pe.schedule_id
      LEFT JOIN formations f ON f.id = p.formation_id
      JOIN exam_results r ON r.participant_exam_id = pe.id
      WHERE pe.id = p_exam_id),
    'questions', qs));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_results_export()
-- PATCH AUDIT: VOLATILE (bukan STABLE) — menulis audit; fungsi STABLE dijalankan
-- PostgREST dalam transaksi read-only → gagal 405 di produksi.
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; rows jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'nama_lengkap', p.full_name, 'nomor_registrasi', p.participant_code, 'nik', p.nik,
      'formasi', COALESCE(f.code,''), 'jadwal', s.title, 'status', pe.status,
      'total_soal', r.total_questions, 'benar', r.correct_count, 'salah', r.wrong_count,
      'kosong', r.unanswered_count, 'nilai_umum', r.score_general,
      'nilai_khusus', r.score_specific, 'nilai_akhir', r.final_score,
      'mulai', pe.started_at, 'selesai', pe.finished_at)
    ORDER BY r.final_score DESC), '[]'::jsonb) INTO rows
  FROM participant_exams pe
  JOIN participants p ON p.id = pe.participant_id
  JOIN exam_schedules s ON s.id = pe.schedule_id
  LEFT JOIN formations f ON f.id = p.formation_id
  JOIN exam_results r ON r.participant_exam_id = pe.id
  WHERE pe.status IN ('SELESAI','WAKTU_HABIS');
  PERFORM cbt_audit('EXPORT_RESULTS', 'participant_exams', NULL, jsonb_build_object('rows', COALESCE(jsonb_array_length(rows),0)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'header', jsonb_build_array('nama_lengkap','nomor_registrasi','nik','formasi','jadwal','status',
      'total_soal','benar','salah','kosong','nilai_umum','nilai_khusus','nilai_akhir','mulai','selesai'),
    'rows', rows));
END $$;

-- =====================================================================
-- DASHBOARD + MONITORING
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_dashboard()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; s jsonb := '{}'::jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;

  s := s || jsonb_build_object('stats', (
    SELECT jsonb_build_object(
      'total_participants', (SELECT count(*) FROM participants WHERE deleted_at IS NULL),
      'active_accounts', (SELECT count(*) FROM participants p JOIN users u ON u.id = p.user_id WHERE p.deleted_at IS NULL AND u.is_active),
      'scheduled', (SELECT count(*) FROM participant_exams WHERE status = 'TERJADWAL'),
      'not_yet', (SELECT count(*) FROM participant_exams WHERE status IN ('TERJADWAL','DIBATALKAN')),
      'ongoing', (SELECT count(*) FROM participant_exams WHERE status = 'BERLANGSUNG'),
      'finished', (SELECT count(*) FROM participant_exams WHERE status IN ('SELESAI','WAKTU_HABIS')),
      'pending_finalize', (SELECT count(*) FROM participant_exams
                            WHERE status = 'BERLANGSUNG' AND deadline_at < now() - interval '30 seconds'),
      'failed_finalize_24h', (SELECT count(*) FROM audit_logs
                               WHERE action = 'AUTO_FINALIZE_FAIL' AND created_at > now() - interval '24 hours'),
      'q_umum', (SELECT count(*) FROM questions WHERE type='UMUM' AND deleted_at IS NULL AND is_active),
      'q_khusus', (SELECT count(*) FROM questions WHERE type='KHUSUS' AND deleted_at IS NULL AND is_active),
      'formations', (SELECT count(*) FROM formations WHERE deleted_at IS NULL AND is_active),
      'avg_score', (SELECT ROUND(AVG(final_score),2)::float8 FROM exam_results))));

  s := s || jsonb_build_object('charts', jsonb_build_object(
    'by_formation', (SELECT COALESCE(jsonb_agg(jsonb_build_object('name', f.name, 'total', c) ORDER BY c DESC), '[]'::jsonb)
      FROM formations f
      LEFT JOIN LATERAL (SELECT count(*) c FROM participants p WHERE p.formation_id = f.id AND p.deleted_at IS NULL) x ON true
      WHERE f.deleted_at IS NULL),
    'by_status', (SELECT COALESCE(jsonb_agg(jsonb_build_object('status', st, 'total', c) ORDER BY c DESC), '[]'::jsonb)
      FROM (VALUES ('TERJADWAL'),('BERLANGSUNG'),('SELESAI'),('WAKTU_HABIS'),('DIBATALKAN')) v(st)
      CROSS JOIN LATERAL (SELECT count(*) c FROM participant_exams pe WHERE pe.status = v.st) x),
    'score_distribution', (SELECT COALESCE(jsonb_agg(jsonb_build_object('bucket', b, 'total', c) ORDER BY b), '[]'::jsonb)
      FROM generate_series(1,10) b
      CROSS JOIN LATERAL (SELECT count(*) c FROM exam_results WHERE (final_score::int / 10) + 1 = b OR (final_score = 100 AND b = 10)) x),
    'results_by_formation', (SELECT COALESCE(jsonb_agg(jsonb_build_object('name', f.name, 'avg_score', avg_s) ORDER BY avg_s DESC NULLS LAST), '[]'::jsonb)
      FROM formations f
      LEFT JOIN LATERAL (SELECT ROUND(AVG(r.final_score),2)::float8 avg_s FROM exam_results r
        JOIN participant_exams pe ON pe.id = r.participant_exam_id
        JOIN participants p ON p.id = pe.participant_id WHERE p.formation_id = f.id) x ON true
      WHERE f.deleted_at IS NULL),
    'by_schedule', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'title', s2.title, 'status', s2.status,
        'scheduled', (SELECT count(*) FROM schedule_participants sp WHERE sp.schedule_id = s2.id),
        'ongoing', (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s2.id AND pe.status='BERLANGSUNG'),
        'finished', (SELECT count(*) FROM participant_exams pe WHERE pe.schedule_id = s2.id AND pe.status IN ('SELESAI','WAKTU_HABIS')),
        'avg_score', (SELECT ROUND(AVG(r.final_score),2)::float8 FROM participant_exams pe
                      JOIN exam_results r ON r.participant_exam_id = pe.id WHERE pe.schedule_id = s2.id))
      ORDER BY s2.start_at DESC), '[]'::jsonb)
      FROM exam_schedules s2 WHERE s2.deleted_at IS NULL)));

  RETURN jsonb_build_object('ok', true, 'data', s);
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_monitoring()
-- PATCH AUDIT: VOLATILE (bukan STABLE) — memanggil cbt_auto_finalize_expired
-- yang MENULIS. Versi STABLE gagal read-only transaction di PostgREST:
-- halaman monitoring tidak pernah bisa memfinalisasi ujian kedaluwarsa.
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; out jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  PERFORM cbt_auto_finalize_expired(50);

  out := jsonb_build_object(
    'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'summary', jsonb_build_object(
      'ongoing', (SELECT count(*) FROM participant_exams WHERE status='BERLANGSUNG'),
      'pending', (SELECT count(*) FROM participant_exams WHERE status='TERJADWAL'),
      'selesai', (SELECT count(*) FROM participant_exams WHERE status='SELESAI'),
      'waktu_habis', (SELECT count(*) FROM participant_exams WHERE status='WAKTU_HABIS'),
      'pending_finalize', (SELECT count(*) FROM participant_exams
                            WHERE status='BERLANGSUNG' AND deadline_at < now() - interval '30 seconds'),
      'failed_finalize_24h', (SELECT count(*) FROM audit_logs
                               WHERE action='AUTO_FINALIZE_FAIL' AND created_at > now() - interval '24 hours')),
    'ongoing', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'full_name', p.full_name, 'participant_code', p.participant_code,
        'formation_name', f.name, 'schedule_title', s.title,
        'started_at', pe.started_at, 'deadline_at', pe.deadline_at,
        'total_questions', (SELECT count(*) FROM participant_exam_questions pq WHERE pq.participant_exam_id = pe.id),
        'answered', (SELECT count(*) FILTER (WHERE a.selected_label IS NOT NULL) FROM participant_answers a
                     WHERE a.participant_exam_id = pe.id),
        'last_seen', (SELECT MAX(es.last_seen_at) FROM exam_sessions es WHERE es.participant_exam_id = pe.id AND es.ended_at IS NULL))
      ORDER BY pe.deadline_at), '[]'::jsonb)
      FROM participant_exams pe
      JOIN participants p ON p.id = pe.participant_id
      LEFT JOIN formations f ON f.id = p.formation_id
      JOIN exam_schedules s ON s.id = pe.schedule_id
      WHERE pe.status = 'BERLANGSUNG'),
    'recent_finished', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'full_name', p.full_name, 'participant_code', p.participant_code,
        'formation_name', f.name, 'schedule_title', s.title, 'status', pe.status,
        'final_score', r.final_score, 'finished_at', pe.finished_at)
      ORDER BY pe.finished_at DESC), '[]'::jsonb)
      FROM participant_exams pe
      JOIN participants p ON p.id = pe.participant_id
      LEFT JOIN formations f ON f.id = p.formation_id
      JOIN exam_schedules s ON s.id = pe.schedule_id
      LEFT JOIN exam_results r ON r.participant_exam_id = pe.id
      WHERE pe.status IN ('SELESAI','WAKTU_HABIS')));

  RETURN jsonb_build_object('ok', true, 'data', out);
END $$;

-- =====================================================================
-- PENGATURAN / AUDIT / BACKUP
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_settings_get()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; s jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  s := cbt_get_settings();
  -- parsing tipe: boolean/number/null sesuai frontend
  s := jsonb_set(s, '{passing_score}',
    CASE WHEN s->>'passing_score' IS NULL OR s->>'passing_score' = 'null' THEN 'null'::jsonb ELSE (s->>'passing_score')::numeric::text::jsonb END, true);
  s := jsonb_set(s, '{weight_general}', (s->>'weight_general')::numeric::text::jsonb, true);
  s := jsonb_set(s, '{weight_specific}', (s->>'weight_specific')::numeric::text::jsonb, true);
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('settings', s));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_settings_put(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; k text; v text; allowed text[] := ARRAY[
  'scoring_mode','weight_general','weight_specific','passing_score','exam_period_open',
  'default_is_random_questions','default_allow_back_navigation','default_allow_mark_review',
  'default_show_score_to_participant','default_show_passing_status'];
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  FOR k, v IN SELECT * FROM jsonb_each_text(p_body) LOOP
    IF NOT (k = ANY(allowed)) THEN CONTINUE; END IF;
    UPDATE exam_settings SET setting_value =
        CASE
          WHEN v IS NULL THEN 'null'::jsonb
          WHEN k IN ('weight_general','weight_specific','passing_score') THEN to_jsonb(v::numeric)
          WHEN k = 'scoring_mode' THEN to_jsonb(v)
          ELSE to_jsonb((v IN ('true','TRUE','1')))
        END,
      updated_by = g.id, updated_at = now()
    WHERE setting_key = k;
  END LOOP;
  PERFORM cbt_audit('SETTINGS_UPDATE', 'exam_settings', NULL, p_body);
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('settings', cbt_get_settings()));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_audit_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 30, p_action text DEFAULT '', p_search text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(10, LEAST(COALESCE(p_per_page,30), 200));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT a.id, a.created_at, a.action, a.entity_type, a.entity_id, a.detail, a.ip_address,
           u.username, p.participant_code
    FROM audit_logs a
    LEFT JOIN users u ON u.id = a.user_id
    LEFT JOIN participants p ON p.id = a.participant_id
    WHERE (COALESCE(p_action,'') = '' OR a.action = p_action)
      AND (COALESCE(btrim(p_search),'') = ''
           OR u.username ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%'
           OR a.detail::text ILIKE '%'||p_search||'%'))
  SELECT count(*) INTO v_total FROM base;

  WITH base AS (
    SELECT a.id, a.created_at, a.action, a.entity_type, a.entity_id, a.detail, a.ip_address,
           u.username, p.participant_code
    FROM audit_logs a
    LEFT JOIN users u ON u.id = a.user_id
    LEFT JOIN participants p ON p.id = a.participant_id
    WHERE (COALESCE(p_action,'') = '' OR a.action = p_action)
      AND (COALESCE(btrim(p_search),'') = ''
           OR u.username ILIKE '%'||p_search||'%' OR p.participant_code ILIKE '%'||p_search||'%'
           OR a.detail::text ILIKE '%'||p_search||'%')),
  page_rows AS (SELECT * FROM base ORDER BY created_at DESC LIMIT v_per OFFSET v_off)
  SELECT COALESCE(jsonb_agg(to_jsonb(page_rows) ORDER BY created_at DESC), '[]'::jsonb) INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_backup()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  PERFORM cbt_audit('BACKUP_EXPORT', 'system', NULL, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'exported_at', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'formations', (SELECT COALESCE(jsonb_agg(to_jsonb(f)), '[]'::jsonb) FROM (SELECT * FROM formations ORDER BY code) f),
    'participants', (SELECT COALESCE(jsonb_agg(to_jsonb(x)), '[]'::jsonb) FROM (SELECT p.*, u.username FROM participants p JOIN users u ON u.id = p.user_id WHERE p.deleted_at IS NULL ORDER BY p.full_name) x),
    'questions', (SELECT COALESCE(jsonb_agg(to_jsonb(x)), '[]'::jsonb) FROM (
        SELECT q.id, q.type, q.formation_id, q.kode_soal, q.question_text, q.difficulty,
               q.correct_label, q.explanation, q.is_active,
               (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', o.label, 'option_text', o.option_text) ORDER BY o.sort_order), '[]'::jsonb)
                FROM question_options o WHERE o.question_id = q.id) AS options
        FROM questions q WHERE q.deleted_at IS NULL) x),
    'schedules', (SELECT COALESCE(jsonb_agg(to_jsonb(s)), '[]'::jsonb) FROM (SELECT * FROM exam_schedules WHERE deleted_at IS NULL ORDER BY start_at DESC) s),
    'exams', (SELECT COALESCE(jsonb_agg(to_jsonb(pe)), '[]'::jsonb) FROM (SELECT * FROM participant_exams ORDER BY created_at DESC) pe),
    'results', (SELECT COALESCE(jsonb_agg(to_jsonb(r)), '[]'::jsonb) FROM (SELECT * FROM exam_results ORDER BY created_at DESC) r),
    'settings', cbt_get_settings(),
    'counts', jsonb_build_object(
      'participants', (SELECT count(*) FROM participants WHERE deleted_at IS NULL),
      'questions', (SELECT count(*) FROM questions WHERE deleted_at IS NULL))));
END $$;

-- =====================================================================
-- RESET UJIAN (HANYA SUPERADMIN, WAJIB ALASAN — TERCATAT AUDIT LOG)
-- Mengembalikan ujian peserta ke TERJADWAL: jawaban & hasil ujian itu
-- dihapus, snapshot dibuang agar dibuat ulang saat mulai ulang.
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_exam_reset(p_exam_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; pe participant_exams%ROWTYPE;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF COALESCE(btrim(COALESCE(p_reason,'')),'') = '' OR length(btrim(p_reason)) < 5 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Alasan reset wajib diisi (minimal 5 karakter).');
  END IF;
  SELECT * INTO pe FROM participant_exams WHERE id = p_exam_id LIMIT 1;
  IF pe.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Data ujian tidak ditemukan.'); END IF;
  IF pe.status = 'BERLANGSUNG' THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_ONGOING','message','Ujian sedang berlangsung — tunggu selesai atau batalkan jadwal.');
  END IF;

  DELETE FROM exam_results WHERE participant_exam_id = p_exam_id;
  DELETE FROM participant_answers WHERE participant_exam_id = p_exam_id;
  DELETE FROM participant_exam_questions WHERE participant_exam_id = p_exam_id;
  UPDATE participant_exams SET status='TERJADWAL', started_at=NULL, deadline_at=NULL,
         finished_at=NULL, finalize_reason=NULL, updated_at=now() WHERE id = p_exam_id;
  UPDATE exam_sessions SET ended_at=now(), ended_reason='RESET_ADMIN' WHERE participant_exam_id=p_exam_id AND ended_at IS NULL;

  PERFORM cbt_audit('EXAM_RESET', 'participant_exam', p_exam_id,
    jsonb_build_object('reason', btrim(p_reason), 'by', g.username, 'participant_id', pe.participant_id));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('reset', true));
END $$;

-- =====================================================================
-- PEMANTAUAN & KENDALI CRON (migrasi Vercel Cron → pg_cron Supabase)
-- =====================================================================

-- Status job pg_cron + riwayat eksekusi + antrean finalisasi.
-- Sumber: cron.job, cron.job_run_details (native pg_cron) dan audit
-- AUTO_FINALIZE_FAIL (kegagalan per ujian yang tidak menghentikan antrean).
CREATE OR REPLACE FUNCTION cbt_admin_cron_status()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, cron AS $$
DECLARE g users; v_job record; v_runs jsonb; last_ok timestamptz; last_fail timestamptz;
        v_pending int; v_failed int; v_ongoing int; v_habis int; v_selesai int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;

  SELECT jobname, schedule, command, active INTO v_job FROM cron.job
    WHERE jobname = 'cbt-auto-finalize' LIMIT 1;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'runid', runid, 'status', status, 'start_time', start_time,
        'end_time', end_time, 'duration_ms', EXTRACT(EPOCH FROM (end_time - start_time)) * 1000)
      ORDER BY start_time DESC), '[]'::jsonb) INTO v_runs
  FROM (SELECT runid, status, start_time, end_time FROM cron.job_run_details
        ORDER BY start_time DESC LIMIT 20) t;
  SELECT MAX(end_time) INTO last_ok FROM cron.job_run_details WHERE status = 'succeeded';
  SELECT MAX(end_time) INTO last_fail FROM cron.job_run_details WHERE status = 'failed';

  SELECT count(*) INTO v_pending FROM participant_exams
    WHERE status = 'BERLANGSUNG' AND deadline_at < now() - interval '30 seconds';
  SELECT count(*) INTO v_failed FROM audit_logs
    WHERE action = 'AUTO_FINALIZE_FAIL' AND created_at > now() - interval '24 hours';
  SELECT count(*) INTO v_ongoing FROM participant_exams WHERE status = 'BERLANGSUNG';
  SELECT count(*) INTO v_habis   FROM participant_exams WHERE status = 'WAKTU_HABIS';
  SELECT count(*) INTO v_selesai FROM participant_exams WHERE status = 'SELESAI';

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'job', CASE WHEN v_job.jobname IS NULL THEN NULL ELSE jsonb_build_object(
      'jobname', v_job.jobname, 'schedule', v_job.schedule, 'command', v_job.command,
      'active', v_job.active) END,
    'last_success', last_ok, 'last_failure', last_fail,
    'runs', v_runs,
    'queue', jsonb_build_object(
      'pending_finalize', v_pending, 'failed_finalize_24h', v_failed,
      'ongoing', v_ongoing, 'waktu_habis', v_habis, 'selesai', v_selesai)));
END $$;

-- Jalankan finalisasi otomatis SEKARANG (tombol manual di panel Cron;
-- juga dipakai bila pg_cron sementara tidak aktif — lazy tetap berjalan).
CREATE OR REPLACE FUNCTION cbt_admin_run_finalize()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; res jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  res := cbt_auto_finalize_expired(500);
  PERFORM cbt_audit('CRON_RUN_MANUAL', 'system', NULL,
    jsonb_build_object('finalized', COALESCE(jsonb_array_length(res->'data'->'finalized'),0),
                       'failed', COALESCE(jsonb_array_length(res->'data'->'failed'),0)));
  RETURN res;
END $$;


