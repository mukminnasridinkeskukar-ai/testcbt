-- =====================================================================
-- TEST-CBT SIREK :: 005_rpc_admin_people.sql — SUPERADMIN: PESERTA & FORMASI
-- Semua fungsi diawali cbt_guard_admin(): hanya SUPERADMIN aktif.
-- Impor CSV: validasi per baris; baris gagal tidak menggugurkan baris
-- lain; laporan gagal per baris; tanpa duplikat; tanpa hapus data lama
-- kecuali superadmin eksplisit memilih.
-- =====================================================================

-- =====================================================================
-- PESERTA: daftar (pencarian, filter, paginasi)
-- PATCH AUDIT PERFORMA: photo_data base64 DIHAPUS dari payload daftar
-- (20 baris × ±100KB per halaman membebani query/JSON saat ratusan
-- peserta); diganti flag has_photo — foto penuh tetap tersedia via
-- cbt_admin_participant_get. Pencarian kini mencakup email login.
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participants_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 20, p_search text DEFAULT '',
  p_formation_id uuid DEFAULT NULL, p_status text DEFAULT '', p_exam_status text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(5, LEAST(COALESCE(p_per_page,20), 500));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT p.id, p.user_id, p.full_name, p.nik, p.participant_code, u.username,
           p.formation_id, f.name AS formation_name, u.is_active, p.phone, p.email,
           (p.photo_data IS NOT NULL) AS has_photo, p.status, u.last_login_at,
           CASE
             WHEN NOT EXISTS (SELECT 1 FROM schedule_participants sp
                              JOIN exam_schedules s ON s.id = sp.schedule_id AND s.deleted_at IS NULL
                              WHERE sp.participant_id = p.id) THEN 'BELUM_DIJADWALKAN'
             ELSE COALESCE((
               SELECT CASE WHEN pe.status = 'BERLANGSUNG' THEN 'SEDANG_BERLANGSUNG' ELSE pe.status END
               FROM participant_exams pe
               WHERE pe.participant_id = p.id AND pe.status IN ('BERLANGSUNG','SELESAI','WAKTU_HABIS')
               ORDER BY pe.created_at DESC LIMIT 1), 'TERJADWAL')
           END AS exam_disp
    FROM participants p
    JOIN users u ON u.id = p.user_id
    LEFT JOIN formations f ON f.id = p.formation_id
    WHERE p.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%'
           OR p.participant_code ILIKE '%'||p_search||'%' OR u.username ILIKE '%'||p_search||'%'
           OR p.email ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id)
      AND (COALESCE(p_status,'') = '' OR p.status = p_status)
  ),
  filtered AS (SELECT * FROM base WHERE (COALESCE(p_exam_status,'') = '' OR exam_disp = p_exam_status))
  SELECT count(*) INTO v_total FROM filtered;

  WITH base AS (
    SELECT p.id, p.user_id, p.full_name, p.nik, p.participant_code, u.username,
           p.formation_id, f.name AS formation_name, u.is_active, p.phone, p.email,
           (p.photo_data IS NOT NULL) AS has_photo, p.status, u.last_login_at,
           CASE
             WHEN NOT EXISTS (SELECT 1 FROM schedule_participants sp
                              JOIN exam_schedules s ON s.id = sp.schedule_id AND s.deleted_at IS NULL
                              WHERE sp.participant_id = p.id) THEN 'BELUM_DIJADWALKAN'
             ELSE COALESCE((
               SELECT CASE WHEN pe.status = 'BERLANGSUNG' THEN 'SEDANG_BERLANGSUNG' ELSE pe.status END
               FROM participant_exams pe
               WHERE pe.participant_id = p.id AND pe.status IN ('BERLANGSUNG','SELESAI','WAKTU_HABIS')
               ORDER BY pe.created_at DESC LIMIT 1), 'TERJADWAL')
           END AS exam_disp
    FROM participants p
    JOIN users u ON u.id = p.user_id
    LEFT JOIN formations f ON f.id = p.formation_id
    WHERE p.deleted_at IS NULL
      AND (COALESCE(btrim(p_search),'') = ''
           OR p.full_name ILIKE '%'||p_search||'%' OR p.nik ILIKE '%'||p_search||'%'
           OR p.participant_code ILIKE '%'||p_search||'%' OR u.username ILIKE '%'||p_search||'%'
           OR p.email ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR p.formation_id = p_formation_id)
      AND (COALESCE(p_status,'') = '' OR p.status = p_status)
  ),
  filtered AS (SELECT * FROM base WHERE (COALESCE(p_exam_status,'') = '' OR exam_disp = p_exam_status)),
  page_rows AS (SELECT * FROM filtered ORDER BY full_name LIMIT v_per OFFSET v_off)
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', id, 'user_id', user_id, 'full_name', full_name, 'nik', nik,
      'participant_code', participant_code, 'username', username,
      'formation_id', formation_id, 'formation_name', formation_name,
      'is_active', is_active, 'phone', phone, 'email', email,
      'has_photo', has_photo, 'status', status, 'last_login_at', last_login_at,
      'exam_disp', exam_disp) ORDER BY full_name), '[]'::jsonb)
    INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

-- =====================================================================
-- PESERTA: detail (untuk form edit + modal detail + riwayat ujian)
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participant_get(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; p participants%ROWTYPE; u users%ROWTYPE; pkg question_packages%ROWTYPE;
        exams jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  SELECT * INTO u FROM users WHERE id = p.user_id LIMIT 1;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', pe.id, 'schedule_title', s.title, 'status', pe.status,
      'started_at', pe.started_at, 'finished_at', pe.finished_at,
      'final_score', r.final_score, 'correct_count', r.correct_count, 'total_questions', r.total_questions)
    ORDER BY pe.created_at DESC), '[]'::jsonb)
    INTO exams
  FROM participant_exams pe
  JOIN exam_schedules s ON s.id = pe.schedule_id
  LEFT JOIN exam_results r ON r.participant_exam_id = pe.id
  WHERE pe.participant_id = p.id;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'participant', jsonb_build_object(
      'id', p.id, 'user_id', p.user_id, 'participant_code', p.participant_code, 'nik', p.nik,
      'full_name', p.full_name, 'birth_place', p.birth_place, 'birth_date', p.birth_date,
      'gender', p.gender, 'profession', p.profession, 'formation_id', p.formation_id,
      'formation_name', (SELECT name FROM formations WHERE id = p.formation_id),
      'unit_name', p.unit_name, 'phone', p.phone, 'email', p.email,
      'photo_data', p.photo_data, 'status', p.status,
      'username', u.username, 'user_email', u.email, 'last_login_at', u.last_login_at),
    'package', CASE WHEN pkg.id IS NULL THEN NULL ELSE jsonb_build_object(
      'status', pkg.status, 'general_count', pkg.general_count, 'specific_count', pkg.specific_count) END,
    'exams', exams));
END $$;

-- =====================================================================
-- PESERTA: buat / perbarui (body jsonb dari form admin)
-- REVISI EMAIL-LOGIN (audit total — PERBAIKAN MASALAH KRITIS):
--   * Email peserta kini EMAIL LOGIN resmi: disimpan di users.email,
--     participants.email, DAN disinkronkan ke auth.users (GoTrue) —
--     sebelumnya akun auth hanya dibuat dari username sintetis sehingga
--     login dengan email selalu gagal.
--   * Password persis isian Superadmin: WAJIB saat buat (min. 6), dan
--     kini JUGA diproses saat perbarui bila diisi — sebelumnya kolom
--     password pada form edit DIABAIKAN TOTAL (akar keluhan "password
--     tidak tersimpan"). Password langsung bcrypt (GoTrue), tidak pernah
--     disimpan teks biasa, tidak pernah diubah otomatis.
--   * Mengubah username/email kini ikut memperbarui identitas auth —
--     sebelumnya hanya tabel profil yang berubah sehingga login rusak.
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participant_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; b jsonb := p_body; p_id uuid := NULLIF(b->>'id','')::uuid;
        v_email text := lower(btrim(COALESCE(b->>'email','')));
        v_uname text := lower(btrim(COALESCE(b->>'username','')));
        v_formation uuid := NULLIF(b->>'formation_id','')::uuid;
        v_auth_id uuid; v_nik text := cbt_digits(b->>'nik'); p participants%ROWTYPE;
        v_password text := b->>'password';
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;

  -- Email WAJIB untuk peserta (digunakan untuk login).
  IF v_email = '' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Email wajib diisi — email digunakan peserta untuk login.');
  END IF;
  IF NOT cbt_valid_email(v_email) OR v_email NOT LIKE '%@%.%' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Format email tidak valid.');
  END IF;
  IF v_nik <> '' AND v_nik !~ '^[0-9]{16}$' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','NIK harus 16 digit angka.');
  END IF;
  IF v_formation IS NOT NULL AND NOT EXISTS (SELECT 1 FROM formations WHERE id = v_formation AND deleted_at IS NULL) THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Formasi tidak ditemukan.');
  END IF;

  IF p_id IS NULL THEN
    -- ---------- BUAT ----------
    IF b->>'full_name' IS NULL OR btrim(b->>'full_name') = '' THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Nama lengkap wajib diisi.'); END IF;
    IF b->>'participant_code' IS NULL OR btrim(b->>'participant_code') = '' THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Nomor registrasi wajib diisi.'); END IF;
    -- Username opsional: bila kosong, diambil otomatis dari email.
    IF v_uname = '' THEN
      v_uname := regexp_replace(split_part(v_email, '@', 1), '[^a-z0-9._-]', '', 'g');
      IF v_uname = '' THEN v_uname := 'peserta'; END IF;
      v_uname := left(v_uname, 60);
      IF EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL) THEN
        DECLARE k int := 2; v_try text := v_uname;
        BEGIN
          WHILE EXISTS (SELECT 1 FROM users WHERE lower(username) = v_try AND deleted_at IS NULL) LOOP
            v_try := v_uname || '-' || k; k := k + 1;
          END LOOP;
          v_uname := v_try;
        END;
      END IF;
    END IF;
    IF EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','USERNAME_TAKEN','message','Username sudah dipakai peserta lain.');
    END IF;
    IF EXISTS (SELECT 1 FROM users WHERE lower(email) = v_email AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','EMAIL_TAKEN','message','Email sudah dipakai akun lain.');
    END IF;
    IF v_nik <> '' AND EXISTS (SELECT 1 FROM participants WHERE nik = v_nik AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','NIK_TAKEN','message','NIK sudah terdaftar pada peserta lain.');
    END IF;
    IF EXISTS (SELECT 1 FROM participants WHERE participant_code = b->>'participant_code' AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','CODE_TAKEN','message','Nomor registrasi sudah dipakai.');
    END IF;
    -- NIK kosong → NIK sintetis unik (awali 98 = sementara; tabel menuntut
    -- 16 digit) — paritas dengan impor CSV; dapat diperbarui dari data resmi.
    IF v_nik = '' THEN
      v_nik := '98' || rpad(substr(regexp_replace(md5(v_email), '[^0-9]', '', 'g'), 1, 14), 14, '0');
      WHILE EXISTS (SELECT 1 FROM participants WHERE nik = v_nik) LOOP
        v_nik := '98' || lpad((v_nik::bigint + 1)::text, 14, '0');
      END LOOP;
    END IF;
    IF COALESCE(v_password,'') = '' OR length(v_password) < 6 THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password wajib diisi (minimal 6 karakter) — persis yang disampaikan ke peserta.');
    END IF;

    -- Akun auth dibuat dengan EMAIL NYATA (p_email) — dapat dipakai login.
    v_auth_id := cbt_provision_auth_user(v_uname, v_password, 'PESERTA', btrim(b->>'full_name'), v_email);
    INSERT INTO users (id, username, role, full_name, email, is_active)
      VALUES (v_auth_id, v_uname, 'PESERTA', btrim(b->>'full_name'), v_email, true)
      RETURNING * INTO p_id;
    INSERT INTO participants (user_id, participant_code, nik, full_name, birth_place, birth_date, gender,
                              profession, formation_id, unit_name, phone, email, photo_data, status)
    VALUES (v_auth_id, b->>'participant_code', v_nik, btrim(b->>'full_name'),
            NULLIF(btrim(COALESCE(b->>'birth_place','')),''), NULLIF(b->>'birth_date','')::date,
            NULLIF(b->>'gender',''), NULLIF(btrim(COALESCE(b->>'profession','')),''),
            v_formation, NULLIF(btrim(COALESCE(b->>'unit_name','')),''),
            NULLIF(cbt_digits(b->>'phone'),''), v_email,
            b->'photo_data', COALESCE(NULLIF(b->>'status',''),'AKTIF'));
    PERFORM cbt_audit('PARTICIPANT_CREATE', 'participants', p_id, jsonb_build_object('username', v_uname, 'email', v_email));
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', p_id, 'created', true));

  ELSE
    -- ---------- PERBARUI ----------
    SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
    IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
    IF v_uname <> '' AND EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL AND id <> p.user_id) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','USERNAME_TAKEN','message','Username sudah dipakai peserta lain.');
    END IF;
    IF EXISTS (SELECT 1 FROM users WHERE lower(email) = v_email AND deleted_at IS NULL AND id <> p.user_id) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','EMAIL_TAKEN','message','Email sudah dipakai akun lain.');
    END IF;
    IF v_nik <> '' AND EXISTS (SELECT 1 FROM participants WHERE nik = v_nik AND deleted_at IS NULL AND id <> p_id) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','NIK_TAKEN','message','NIK sudah terdaftar pada peserta lain.');
    END IF;
    -- Password opsional saat perbarui; bila diisi WAJIB diproses (inilah
    -- perbaikan utama — sebelumnya diabaikan sehingga login selalu gagal).
    IF COALESCE(v_password,'') <> '' AND length(v_password) < 6 THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password minimal 6 karakter.');
    END IF;

    -- Sinkronkan email login ke TIGA tempat: users.email, auth.users
    -- (GoTrue), dan auth.identities — sebelumnya hanya users.email.
    UPDATE users SET username = COALESCE(NULLIF(v_uname,''), username),
                     email = v_email
      WHERE id = p.user_id;
    PERFORM cbt_set_auth_email(p.user_id, v_email);
    UPDATE users SET full_name = COALESCE(NULLIF(btrim(b->>'full_name',''), ''), full_name)
      WHERE id = p.user_id;
    IF COALESCE(v_password,'') <> '' THEN
      PERFORM cbt_set_auth_password(p.user_id, v_password);
    END IF;
    UPDATE participants SET
      participant_code = COALESCE(NULLIF(btrim(b->>'participant_code',''), ''), participant_code),
      nik = CASE WHEN v_nik <> '' THEN v_nik ELSE nik END,
      full_name = COALESCE(NULLIF(btrim(b->>'full_name',''), ''), full_name),
      birth_place = COALESCE(NULLIF(btrim(b->>'birth_place',''), ''), birth_place),
      birth_date = COALESCE(NULLIF(b->>'birth_date','')::date, birth_date),
      gender = COALESCE(NULLIF(b->>'gender',''), gender),
      profession = COALESCE(NULLIF(btrim(b->>'profession',''), ''), profession),
      formation_id = COALESCE(v_formation, formation_id),
      unit_name = COALESCE(NULLIF(btrim(b->>'unit_name',''), ''), unit_name),
      phone = COALESCE(NULLIF(cbt_digits(b->>'phone'),''), phone),
      email = v_email,
      photo_data = CASE WHEN b ? 'photo_data' THEN b->>'photo_data' ELSE photo_data END,
      status = COALESCE(NULLIF(b->>'status',''), status)
    WHERE id = p_id;
    PERFORM cbt_audit('PARTICIPANT_UPDATE', 'participants', p_id,
      jsonb_build_object('username', v_uname, 'email', v_email,
        'password_changed', COALESCE(v_password,'') <> ''));
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', p_id, 'created', false));
  END IF;
END $$;

-- =====================================================================
-- PESERTA: hapus (soft delete; riwayat ujian tetap tersimpan)
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participant_delete(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; p participants%ROWTYPE;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  UPDATE participants SET deleted_at = now() WHERE id = p_id;
  UPDATE users SET deleted_at = now() WHERE id = p.user_id;
  PERFORM cbt_audit('PARTICIPANT_DELETE', 'participants', p_id, jsonb_build_object('full_name', p.full_name));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('deleted', true));
END $$;

-- =====================================================================
-- PESERTA: reset password + aktif/nonaktif
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participant_reset_password(p_id uuid, p_password text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; p participants%ROWTYPE;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF COALESCE(p_password,'') = '' OR length(p_password) < 6 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password minimal 6 karakter.');
  END IF;
  SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  PERFORM cbt_set_auth_password(p.user_id, p_password);
  PERFORM cbt_audit('PARTICIPANT_RESET_PASSWORD', 'participants', p_id, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('reset', true));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_participant_toggle_active(p_id uuid, p_active boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; p participants%ROWTYPE;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT * INTO p FROM participants WHERE id = p_id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Peserta tidak ditemukan.'); END IF;
  UPDATE users SET is_active = COALESCE(p_active, NOT users.is_active), updated_at = now() WHERE id = p.user_id;
  PERFORM cbt_audit('PARTICIPANT_TOGGLE_ACTIVE', 'participants', p_id,
    jsonb_build_object('active', COALESCE(p_active, NOT (SELECT is_active FROM users WHERE id = p.user_id))));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('active', COALESCE(p_active, false)));
END $$;

-- =====================================================================
-- PESERTA: IMPOR CSV (batch jsonb dari frontend)
--   Kolom minimal : nama_lengkap, email, password, (formasi, status…)
--   Kolom tambahan: username, nik, nomor_registrasi, tempat_lahir,
--                   tanggal_lahir, jenis_kelamin, profesi, unit_formasi,
--                   nomor_handphone|nomor_hp
-- REVISI EMAIL-LOGIN (audit total — PERBAIKAN MASALAH KRITIS):
--   * EMAIL wajib & dijadikan EMAIL LOGIN: akun auth dibuat dengan email
--     nyata sehingga peserta login dengan email dari Superadmin.
--   * PASSWORD persis isi CSV — TIDAK ADA password otomatis/default lagi
--     (perilaku lama: password kosong otomatis 'CBTSIREK2026##' — DIHAPUS).
--     Akun baru tanpa password → baris GAGAL dengan alasan jelas.
--   * MERGE per baris: cocokkan dulu by email lalu username.
--       - belum ada  → akun dibuat (password wajib)
--       - sudah ada  → profil diperbarui; password diperbarui HANYA bila
--         diisi di CSV (tidak pernah diubah diam-diam)
--   * Laporan: read (baris terbaca), imported (akun baru), updated
--     (akun diperbarui), skipped (duplikat di CSV), failed per baris.
--   * Kegagalan satu baris tidak menggugurkan baris lain.
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participants_import(p_rows jsonb, p_delete_missing boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; r jsonb; i int := 0; n int := COALESCE(jsonb_array_length(p_rows),0);
        v_uname text; v_pw text; v_formation uuid; v_nik text; v_code text;
        v_phone text; v_phone_raw text; v_email text; v_seen_em text[] := '{}'; v_seen_un text[] := '{}';
        v_pid uuid; v_auth uuid; v_uid uuid; v_cur_email text; fname text;
        imported int := 0; updated int := 0; skipped int := 0; deleted int := 0;
        failed jsonb := '[]'::jsonb; ok_rows jsonb := '[]'::jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;

  FOR i IN 1..n LOOP
    r := p_rows->(i-1);
    BEGIN
      v_uname := lower(btrim(COALESCE(r->>'username','')));
      -- Password PERSIS isi CSV. Tidak ada default. Tidak ada perubahan otomatis.
      v_pw := NULLIF(btrim(COALESCE(r->>'password','')),'');
      v_phone_raw := COALESCE(r->>'nomor_handphone', r->>'nomor_hp', r->>'phone','');
      v_phone := cbt_digits(v_phone_raw);
      v_email := lower(btrim(COALESCE(r->>'email','')));
      v_nik := cbt_digits(COALESCE(r->>'nik',''));
      v_code := btrim(COALESCE(r->>'nomor_registrasi', r->>'participant_code',''));
      fname := btrim(COALESCE(r->>'formasi',''));

      -- ---- validasi per baris ----
      IF btrim(COALESCE(r->>'nama_lengkap','')) = '' THEN RAISE EXCEPTION 'nama_lengkap kosong'; END IF;
      IF v_email = '' THEN RAISE EXCEPTION 'email kosong — email wajib (digunakan untuk login)'; END IF;
      IF NOT cbt_valid_email(v_email) OR v_email NOT LIKE '%@%.%' THEN
        RAISE EXCEPTION 'email tidak valid (%)', v_email;
      END IF;
      IF btrim(v_phone_raw) <> '' AND (length(v_phone) < 9 OR length(v_phone) > 15) THEN
        RAISE EXCEPTION 'nomor handphone tidak valid (%)', v_phone;
      END IF;
      IF v_pw IS NOT NULL AND length(v_pw) < 6 THEN RAISE EXCEPTION 'password minimal 6 karakter'; END IF;
      IF v_nik <> '' AND v_nik !~ '^[0-9]{16}$' THEN RAISE EXCEPTION 'nik harus 16 digit (%)', v_nik; END IF;

      -- Duplikat di dalam CSV (email ATAU username sama muncul dua kali)
      IF v_email = ANY(v_seen_em) OR (v_uname <> '' AND v_uname = ANY(v_seen_un)) THEN
        skipped := skipped + 1;
        ok_rows := ok_rows || jsonb_build_array(jsonb_build_object('row', i, 'email', v_email, 'result', 'DUP_DI_CSV_DILEWATI'));
        CONTINUE;
      END IF;
      v_seen_em := v_seen_em || v_email;
      IF v_uname <> '' THEN v_seen_un := v_seen_un || v_uname; END IF;

      SELECT f.id INTO v_formation FROM formations f
        WHERE f.deleted_at IS NULL AND (lower(f.code) = lower(fname) OR lower(f.name) = lower(fname))
        LIMIT 1;
      IF fname <> '' AND v_formation IS NULL THEN RAISE EXCEPTION 'formasi "%" tidak ditemukan di master formasi', fname; END IF;

      -- ---- MERGE: cari akun existing (email dulu, lalu username) ----
      SELECT u.id, u.email INTO v_uid, v_cur_email FROM users u
        WHERE u.deleted_at IS NULL AND u.role = 'PESERTA'
          AND ((v_uname <> '' AND lower(u.username) = v_uname) OR lower(u.email) = v_email)
        LIMIT 1;

      IF v_uid IS NULL THEN
        -- ---------- AKUN BARU ----------
        IF v_pw IS NULL THEN
          RAISE EXCEPTION 'password kosong — wajib untuk akun baru (tidak ada password otomatis)';
        END IF;
        -- Username opsional: bila kosong, diambil otomatis dari email.
        IF v_uname = '' THEN
          v_uname := regexp_replace(split_part(v_email, '@', 1), '[^a-z0-9._-]', '', 'g');
          IF v_uname = '' THEN v_uname := 'peserta'; END IF;
          v_uname := left(v_uname, 60);
          WHILE EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL) LOOP
            v_uname := left(v_uname, 55) || '-' || substr(md5(v_email || i::text), 1, 4);
          END LOOP;
        END IF;
        IF EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL) THEN
          RAISE EXCEPTION 'username "%" sudah dipakai akun lain', v_uname;
        END IF;
        IF EXISTS (SELECT 1 FROM users WHERE lower(email) = v_email AND deleted_at IS NULL) THEN
          RAISE EXCEPTION 'email "%" sudah terdaftar pada akun lain', v_email;
        END IF;
        IF v_nik <> '' AND EXISTS (SELECT 1 FROM participants WHERE nik = v_nik AND deleted_at IS NULL) THEN
          RAISE EXCEPTION 'nik sudah terdaftar peserta lain'; END IF;

        -- nomor registrasi & NIK otomatis bila CSV minimal tanpa kolom tsb
        IF v_code = '' THEN
          v_code := 'REG-' || lpad(nextval('participants_code_seq')::text, 6, '0');
        END IF;
        IF EXISTS (SELECT 1 FROM participants WHERE participant_code = v_code AND deleted_at IS NULL) THEN
          v_code := v_code || '-' || substr(md5(v_email || now()::text), 1, 4);
        END IF;
        IF v_nik = '' THEN
          -- NIK sintetis unik digit-only (awali 98 = sementara; perbarui dari data resmi)
          v_nik := '98' || rpad(substr(regexp_replace(md5(v_email), '[^0-9]', '', 'g'), 1, 14), 14, '0');
          WHILE EXISTS (SELECT 1 FROM participants WHERE nik = v_nik) LOOP
            v_nik := '98' || lpad((v_nik::bigint + 1)::text, 14, '0');
          END LOOP;
        END IF;

        -- Akun auth DENGAN EMAIL NYATA — dapat langsung dipakai login.
        v_auth := cbt_provision_auth_user(v_uname, v_pw, 'PESERTA', btrim(r->>'nama_lengkap'), v_email);
        INSERT INTO users (id, username, role, full_name, email, is_active)
          VALUES (v_auth, v_uname, 'PESERTA', btrim(r->>'nama_lengkap'), v_email, true);
        INSERT INTO participants (user_id, participant_code, nik, full_name, birth_place, birth_date, gender,
                                  profession, formation_id, unit_name, phone, email, status)
        VALUES (v_auth, v_code, v_nik, btrim(r->>'nama_lengkap'),
                NULLIF(btrim(COALESCE(r->>'tempat_lahir','')),''), NULLIF(btrim(COALESCE(r->>'tanggal_lahir','')),'')::date,
                UPPER(NULLIF(btrim(COALESCE(r->>'jenis_kelamin','')),'')),
                NULLIF(btrim(COALESCE(r->>'profesi','')),''), v_formation,
                NULLIF(btrim(COALESCE(r->>'unit_formasi','')),''),
                NULLIF(v_phone,''), v_email,
                COALESCE(UPPER(NULLIF(btrim(COALESCE(r->>'status','')),'')), 'AKTIF'))
        RETURNING id INTO v_pid;
        imported := imported + 1;
        ok_rows := ok_rows || jsonb_build_array(jsonb_build_object('row', i, 'email', v_email, 'result', 'DIBUAT'));

      ELSE
        -- ---------- AKUN SUDAH ADA: PERBARUI ----------
        IF v_nik <> '' AND EXISTS (SELECT 1 FROM participants WHERE nik = v_nik AND deleted_at IS NULL
                                   AND user_id <> v_uid) THEN
          RAISE EXCEPTION 'nik sudah terdaftar peserta lain';
        END IF;
        UPDATE users SET
          username = COALESCE(NULLIF(v_uname,''), username),
          email = v_email,
          full_name = COALESCE(NULLIF(btrim(COALESCE(r->>'nama_lengkap','')),''), full_name),
          deleted_at = NULL,
          updated_at = now()
        WHERE id = v_uid;
        -- Email login di GoTrue ikut disinkronkan (email nyata).
        PERFORM cbt_set_auth_email(v_uid, v_email);
        -- Password HANYA bila diisi di CSV — tidak pernah diubah diam-diam.
        IF v_pw IS NOT NULL THEN
          PERFORM cbt_set_auth_password(v_uid, v_pw);
        END IF;
        UPDATE participants p SET
          full_name = COALESCE(NULLIF(btrim(COALESCE(r->>'nama_lengkap','')),''), p.full_name),
          birth_place = COALESCE(NULLIF(btrim(COALESCE(r->>'tempat_lahir','')),''), p.birth_place),
          birth_date = COALESCE(NULLIF(btrim(COALESCE(r->>'tanggal_lahir','')),'')::date, p.birth_date),
          gender = COALESCE(UPPER(NULLIF(btrim(COALESCE(r->>'jenis_kelamin','')),'')), p.gender),
          profession = COALESCE(NULLIF(btrim(COALESCE(r->>'profesi','')),''), p.profession),
          formation_id = COALESCE(v_formation, p.formation_id),
          unit_name = COALESCE(NULLIF(btrim(COALESCE(r->>'unit_formasi','')),''), p.unit_name),
          phone = COALESCE(NULLIF(v_phone,''), p.phone),
          email = v_email,
          status = COALESCE(UPPER(NULLIF(btrim(COALESCE(r->>'status','')),'')), p.status)
        WHERE p.user_id = v_uid AND p.deleted_at IS NULL;
        updated := updated + 1;
        ok_rows := ok_rows || jsonb_build_array(jsonb_build_object('row', i, 'email', v_email, 'result', 'DIPERBARUI'));
      END IF;

    EXCEPTION WHEN OTHERS THEN
      failed := failed || jsonb_build_array(jsonb_build_object(
        'row', i, 'username', COALESCE(r->>'username',''), 'email', COALESCE(r->>'email',''),
        'message', SQLERRM));
    END;
  END LOOP;

  -- Hapus peserta yang tidak ada dalam CSV — HANYA bila superadmin eksplisit memilih.
  -- Pencocokan memakai email ATAU username dari CSV.
  IF p_delete_missing THEN
    CREATE TEMP TABLE tmp_csv_ids (em text, un text) ON COMMIT DROP;
    INSERT INTO tmp_csv_ids
      SELECT DISTINCT lower(btrim(COALESCE(r2->>'email',''))), lower(btrim(COALESCE(r2->>'username','')))
      FROM jsonb_array_elements(p_rows) r2
      WHERE btrim(COALESCE(r2->>'email','')) <> '' OR btrim(COALESCE(r2->>'username','')) <> '';
    WITH gone AS (
      UPDATE users u SET deleted_at = now()
      WHERE u.role = 'PESERTA' AND u.deleted_at IS NULL
        AND NOT EXISTS (SELECT 1 FROM tmp_csv_ids t
                        WHERE (t.em <> '' AND lower(u.email) = t.em)
                           OR (t.un <> '' AND lower(u.username) = t.un))
      RETURNING 1)
    SELECT count(*) INTO deleted FROM gone;
    UPDATE participants p SET deleted_at = now()
      WHERE p.deleted_at IS NULL AND EXISTS (
        SELECT 1 FROM users u WHERE u.id = p.user_id AND u.role = 'PESERTA' AND u.deleted_at IS NOT NULL);
  END IF;

  PERFORM cbt_audit('PARTICIPANT_IMPORT', 'participants', NULL,
    jsonb_build_object('read', n, 'imported', imported, 'updated', updated, 'skipped', skipped,
                       'failed', jsonb_array_length(failed),
                       'delete_missing', COALESCE(p_delete_missing,false), 'deleted', deleted));

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'read', n, 'imported', imported, 'updated', updated, 'skipped', skipped,
    'failed', failed, 'fail_count', jsonb_array_length(failed),
    'delete_missing', COALESCE(p_delete_missing,false), 'deleted', deleted));
END $$;

-- Untuk nomor registrasi otomatis impor
CREATE SEQUENCE IF NOT EXISTS participants_code_seq START 100001;

-- =====================================================================
-- PESERTA: EXPORT CSV (kolom tanpa password)
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_participants_export()
-- PATCH AUDIT: VOLATILE (bukan STABLE) — menulis audit; fungsi STABLE dijalankan
-- PostgREST dalam transaksi read-only → gagal 405 di produksi.
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; rows jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'nama_lengkap', p.full_name, 'nik', p.nik, 'nomor_registrasi', p.participant_code,
      'tempat_lahir', p.birth_place, 'tanggal_lahir', p.birth_date,
      'jenis_kelamin', p.gender, 'profesi', p.profession,
      'formasi', f.code, 'unit_formasi', p.unit_name,
      'nomor_handphone', p.phone, 'email', p.email,
      'username', u.username, 'status', p.status, 'akun_aktif', u.is_active)
    ORDER BY p.full_name), '[]'::jsonb) INTO rows
  FROM participants p JOIN users u ON u.id = p.user_id
  LEFT JOIN formations f ON f.id = p.formation_id
  WHERE p.deleted_at IS NULL;
  PERFORM cbt_audit('EXPORT_PARTICIPANTS', 'participants', NULL, jsonb_build_object('rows', COALESCE(jsonb_array_length(rows),0)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'header', jsonb_build_array('nama_lengkap','nik','nomor_registrasi','tempat_lahir','tanggal_lahir',
      'jenis_kelamin','profesi','formasi','unit_formasi','nomor_handphone','email','username','status','akun_aktif'),
    'rows', rows));
END $$;

-- =====================================================================
-- FORMASI: daftar / simpan / hapus
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_formations_list(p_active_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; items jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', f.id, 'code', f.code, 'name', f.name, 'category', f.category,
      'description', f.description, 'is_active', f.is_active,
      'participant_count', (SELECT count(*) FROM participants p WHERE p.formation_id = f.id AND p.deleted_at IS NULL),
      'question_count', (SELECT count(*) FROM questions q WHERE q.formation_id = f.id AND q.deleted_at IS NULL AND q.is_active))
    ORDER BY f.code), '[]'::jsonb) INTO items
  FROM formations f WHERE f.deleted_at IS NULL AND (NOT COALESCE(p_active_only,false) OR f.is_active);
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('items', items));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_formation_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; f_id uuid := NULLIF(p_body->>'id','')::uuid; v_code text := upper(btrim(COALESCE(p_body->>'code','')));
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF f_id IS NULL THEN
    IF v_code = '' OR COALESCE(p_body->>'name','') = '' THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Kode dan nama formasi wajib diisi.');
    END IF;
    IF EXISTS (SELECT 1 FROM formations WHERE code = v_code AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','CODE_TAKEN','message','Kode formasi sudah dipakai.');
    END IF;
    INSERT INTO formations (code, name, category, description)
      VALUES (v_code, p_body->>'name', COALESCE(p_body->>'category','KESEHATAN'), p_body->>'description')
      RETURNING id INTO f_id;
    -- kategori soal khusus otomatis
    INSERT INTO question_categories (name, type, formation_id)
      SELECT p_body->>'name', 'KHUSUS', f_id
      WHERE NOT EXISTS (SELECT 1 FROM question_categories WHERE type='KHUSUS' AND formation_id = f_id AND deleted_at IS NULL);
    PERFORM cbt_audit('FORMATION_CREATE', 'formations', f_id, jsonb_build_object('code', v_code));
  ELSE
    UPDATE formations SET
      name = COALESCE(NULLIF(p_body->>'name',''), name),
      category = COALESCE(NULLIF(p_body->>'category',''), category),
      description = p_body->'description',
      is_active = COALESCE((p_body->>'is_active')::boolean, is_active)
    WHERE id = f_id AND deleted_at IS NULL;
    PERFORM cbt_audit('FORMATION_UPDATE', 'formations', f_id, '{}');
  END IF;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', f_id));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_formation_delete(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; used int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT (SELECT count(*) FROM participants WHERE formation_id = p_id AND deleted_at IS NULL)
       + (SELECT count(*) FROM questions WHERE formation_id = p_id AND deleted_at IS NULL) INTO used;
  IF used > 0 THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','IN_USE','message',
      'Formasi tidak dapat dihapus karena masih dipakai ' || used || ' data (peserta/soal). Nonaktifkan saja.');
  END IF;
  UPDATE formations SET deleted_at = now() WHERE id = p_id;
  UPDATE question_categories SET deleted_at = now() WHERE formation_id = p_id;
  PERFORM cbt_audit('FORMATION_DELETE', 'formations', p_id, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('deleted', true));
END $$;
