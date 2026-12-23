-- =====================================================================
-- TEST-CBT SIREK :: 003_rpc_core.sql — FUNGSI INTI + MESIN UJIAN PESERTA
-- ---------------------------------------------------------------------
-- Port 1:1 dari backend/src/exam-engine.js + routes-participant.js.
-- Semua fungsi SECURITY DEFINER (pemilik: postgres) dan MEMVALIDASI
-- identitas pemanggil via auth.uid() — peserta hanya dapat menyentuh
-- data miliknya; kunci jawaban tidak pernah keluar dari database.
-- Kontrak keluaran: jsonb {"ok":true,"data":...} atau
--                  {"ok":false,"status":409,"error":"CODE","message":"..."}
-- =====================================================================

-- pgcrypto wajib aktif (bcrypt password auth.users). Di Supabase ekstensi
-- ini terpasang di schema `extensions` — karena itu kedua fungsi provision
-- password di bawah memuat `extensions` dalam SET search_path-nya, agar
-- crypt()/gen_salt() selalu dapat diresolusi saat CREATE maupun CALL.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------------
-- HELPERS
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_current_user()
RETURNS users LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth, extensions AS $$
  SELECT * FROM users WHERE id = auth.uid() AND deleted_at IS NULL LIMIT 1
$$;

CREATE OR REPLACE FUNCTION cbt_require_peserta()
RETURNS users LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth, extensions AS $$
DECLARE u users;
BEGIN
  SELECT * INTO u FROM users WHERE id = auth.uid() AND deleted_at IS NULL LIMIT 1;
  IF u.id IS NULL THEN
    RETURN NULL;  -- pemanggil menilai NULL → 401
  END IF;
  IF u.role <> 'PESERTA' THEN
    RETURN NULL;  -- bukan peserta → dipetakan 403 oleh pemanggil
  END IF;
  RETURN u;
END $$;

CREATE OR REPLACE FUNCTION cbt_is_superadmin() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth, extensions AS $$
  SELECT EXISTS (SELECT 1 FROM users
                 WHERE id = auth.uid() AND role = 'SUPERADMIN'
                   AND is_active = true AND deleted_at IS NULL)
$$;

-- Guard superadmin: kembalikan baris user bila valid; NULL jika bukan.
CREATE OR REPLACE FUNCTION cbt_guard_admin() RETURNS users
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth, extensions AS $$
DECLARE u users;
BEGIN
  SELECT * INTO u FROM users WHERE id = auth.uid() AND role = 'SUPERADMIN'
    AND is_active = true AND deleted_at IS NULL LIMIT 1;
  RETURN u;
END $$;

-- Angka saja (pembersih nomor HP/NIK)
CREATE OR REPLACE FUNCTION cbt_digits(t text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT regexp_replace(COALESCE(t,''), '[^0-9]', '', 'g') $$;

-- Validasi email longgar (kosong = lolos)
CREATE OR REPLACE FUNCTION cbt_valid_email(t text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$ SELECT t IS NULL OR t = '' OR lower(btrim(t)) ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' $$;

CREATE OR REPLACE FUNCTION cbt_get_settings() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE s jsonb; k record;
BEGIN
  SELECT '{}'::jsonb INTO s;
  FOR k IN SELECT setting_key, setting_value FROM exam_settings LOOP
    s := jsonb_set(s, ARRAY[k.setting_key], k.setting_value, true);
  END LOOP;
  RETURN s;
END $$;

CREATE OR REPLACE FUNCTION cbt_setting_bool(s jsonb, k text, d boolean DEFAULT false)
RETURNS boolean LANGUAGE sql IMMUTABLE AS
$$ SELECT COALESCE((s ->> k)::boolean, d) $$;

CREATE OR REPLACE FUNCTION cbt_setting_num(s jsonb, k text, d numeric DEFAULT 1)
RETURNS numeric LANGUAGE sql IMMUTABLE AS
$$ SELECT COALESCE((s ->> k)::numeric, d) $$;

CREATE OR REPLACE FUNCTION cbt_audit(
  p_action varchar, p_entity_type varchar DEFAULT NULL, p_entity_id uuid DEFAULT NULL,
  p_detail jsonb DEFAULT '{}', p_ip varchar DEFAULT NULL, p_ua varchar DEFAULT NULL,
  p_user uuid DEFAULT NULL, p_participant uuid DEFAULT NULL)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO audit_logs (user_id, participant_id, action, entity_type, entity_id, detail, ip_address, user_agent)
  VALUES (COALESCE(p_user, auth.uid()), p_participant, p_action, p_entity_type, p_entity_id, COALESCE(p_detail,'{}'::jsonb), p_ip, p_ua)
$$;

-- Gabungkan override jadwal dengan pengaturan global (effectiveFlags)
CREATE OR REPLACE FUNCTION cbt_effective_flags(sched exam_schedules, s jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN jsonb_build_object(
    'is_random_questions',        COALESCE(sched.is_random_questions,        cbt_setting_bool(s,'default_is_random_questions', true)),
    'allow_back_navigation',      COALESCE(sched.allow_back_navigation,      cbt_setting_bool(s,'default_allow_back_navigation', true)),
    'allow_mark_review',          COALESCE(sched.allow_mark_review,          cbt_setting_bool(s,'default_allow_mark_review', true)),
    'show_score_to_participant',  COALESCE(sched.show_score_to_participant,  cbt_setting_bool(s,'default_show_score_to_participant', false)),
    'show_passing_status',        COALESCE(sched.show_passing_status,        cbt_setting_bool(s,'default_show_passing_status', false)));
END $$;

-- Waktu server (dipakai frontend untuk sinkronisasi jam)
CREATE OR REPLACE FUNCTION cbt_server_time() RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object('ok', true, 'data', jsonb_build_object('server_time', to_char(now() AT TIME ZONE 'utc', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')))
$$;

-- ---------------------------------------------------------------------
-- SESI: info pengguna saat ini (GET /api/auth/me) — dipakai adaptor
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_me() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE;
BEGIN
  SELECT * INTO u FROM users WHERE id = auth.uid() AND deleted_at IS NULL LIMIT 1;
  IF u.id IS NULL THEN
    RETURN jsonb_build_object('ok',false,'status',401,'error','UNAUTHENTICATED','message','Sesi tidak valid.');
  END IF;
  IF NOT u.is_active THEN
    RETURN jsonb_build_object('ok',false,'status',403,'error','ACCOUNT_INACTIVE','message','Akun dinonaktifkan. Hubungi panitia.');
  END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'user', jsonb_build_object(
      'id', u.id, 'username', u.username, 'role', u.role,
      'full_name', u.full_name, 'fullName', u.full_name,
      'email', u.email, 'is_active', u.is_active,
      -- email login aktual di GoTrue (identitas Supabase Auth)
      'login_email', (SELECT email FROM auth.users WHERE id = u.id)),
    'participant', CASE WHEN p.id IS NULL THEN NULL ELSE jsonb_build_object(
      'id', p.id, 'participant_code', p.participant_code, 'full_name', p.full_name) END,
    'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')));
END $$;

-- Catat login berhasil (last_login_at + audit) — dipanggil adaptor setelah GoTrue OK
CREATE OR REPLACE FUNCTION cbt_login_touch(p_ok boolean, p_ip varchar DEFAULT NULL, p_ua varchar DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE u users;
BEGIN
  SELECT * INTO u FROM users WHERE id = auth.uid() AND deleted_at IS NULL LIMIT 1;
  IF u.id IS NULL THEN RETURN; END IF;
  IF COALESCE(p_ok, true) THEN
    UPDATE users SET last_login_at = now() WHERE id = u.id;
    PERFORM cbt_audit('LOGIN_OK', 'users', u.id, jsonb_build_object('username', u.username), p_ip, p_ua, u.id,
      (SELECT id FROM participants WHERE user_id = u.id AND deleted_at IS NULL));
  ELSE
    PERFORM cbt_audit('LOGOUT', 'users', u.id, jsonb_build_object('username', u.username), p_ip, p_ua, u.id,
      (SELECT id FROM participants WHERE user_id = u.id AND deleted_at IS NULL));
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- PROVISIONING AKUN SUPABASE AUTH (dipanggil fungsi admin)
-- ---------------------------------------------------------------------
-- Pemetaan username → email sintetis deterministik (aturan yang SAMA
-- dipakai adaptor login): bila identifier mengandung '@' dipakai apa
-- adanya, selain itu <username>@cbt-sirek.kukar.id. Dipakai hanya untuk
-- akun TANPA email (superadmin/panitia & peserta legacy sebelum
-- migrasi email) — peserta baru SELALU memakai email nyata.
CREATE OR REPLACE FUNCTION cbt_auth_email(p_username text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN position('@' in lower(btrim(p_username))) > 0
              THEN lower(btrim(p_username))
              ELSE lower(btrim(p_username)) || '@cbt-sirek.kukar.id' END
$$;

-- REVISI EMAIL-LOGIN (audit total 2026): email login peserta kini adalah
-- EMAIL NYATA isi Superadmin (kolom p_email). Pemetaan username → email
-- sintetis (cbt_auth_email) hanya dipakai BILA p_email kosong — untuk
-- akun superadmin/panitia dan peserta legacy sebelum migrasi email.
-- Tanda tangan mundur-kompatibel: parameter lama (username, password,
-- role, full_name) tidak berubah posisi; email ditambah di urutan ke-5.
-- Password diproses bcrypt (crypt + gen_salt('bf')) — IDENTIK dengan
-- mekanisme GoTrue Supabase — TIDAK PERNAH disimpan sebagai teks biasa.
CREATE OR REPLACE FUNCTION cbt_provision_auth_user(
  p_username text, p_password text, p_role text, p_full_name text DEFAULT NULL, p_email text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, extensions AS $$
DECLARE
  v_email text;
  v_id    uuid;
BEGIN
  IF COALESCE(p_password,'') = '' THEN
    RAISE EXCEPTION 'password wajib diisi (tidak boleh kosong/otomatis)';
  END IF;
  -- Email login: EMAIL NYATA bila diberikan; sintetis hanya sebagai fallback.
  v_email := lower(btrim(COALESCE(p_email,'')));
  IF v_email = '' THEN v_email := cbt_auth_email(p_username); END IF;

  SELECT id INTO v_id FROM auth.users WHERE lower(email) = v_email LIMIT 1;
  IF v_id IS NULL THEN
    INSERT INTO auth.users (instance_id, id, aud, role, email,
                            encrypted_password, email_confirmed_at,
                            raw_app_meta_data, raw_user_meta_data,
                            created_at, updated_at, confirmation_token, recovery_token,
                            email_change_token_new, email_change)
    VALUES ('00000000-0000-0000-0000-000000000000', gen_random_uuid(), 'authenticated', 'authenticated',
            v_email, crypt(p_password, gen_salt('bf', 10)), now(),
            '{"provider":"email","providers":["email"]}'::jsonb,
            jsonb_build_object('username', p_username, 'role', p_role, 'full_name', p_full_name),
            now(), now(), '', '', '', '')
    RETURNING id INTO v_id;

    -- auth.identities.id: varchar pada Supabase modern, uuid pada proyek
    -- lama. Pilih cabang sesuai tipe kolom aktual — plpgsql memvalidasi
    -- cabang hanya saat dieksekusi, sehingga keduanya bisa berdampingan.
    IF (SELECT data_type = 'uuid' FROM information_schema.columns
        WHERE table_schema = 'auth' AND table_name = 'identities'
          AND column_name = 'id') THEN
      INSERT INTO auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
      VALUES (gen_random_uuid(), v_id, v_id::text, 'email',
              jsonb_build_object('sub', v_id::text, 'email', v_email), now(), now(), now());
    ELSE
      INSERT INTO auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
      VALUES (gen_random_uuid()::text, v_id, v_id::text, 'email',
              jsonb_build_object('sub', v_id::text, 'email', v_email), now(), now(), now());
    END IF;
  ELSE
    -- Pengguna auth sudah ada (mis. impor ulang): pastikan password &
    -- metadata sinkron dengan isian Superadmin — persis, tanpa perubahan.
    UPDATE auth.users SET encrypted_password = crypt(p_password, gen_salt('bf', 10)),
                          email_confirmed_at = COALESCE(email_confirmed_at, now()),
                          raw_user_meta_data = jsonb_build_object('username', p_username, 'role', p_role, 'full_name', p_full_name),
                          updated_at = now()
    WHERE id = v_id;
  END IF;
  RETURN v_id;
END $$;

-- [PATCH 42725 — ditemukan saat deployment produksi 23 Des 2026]
-- Database lama (pra-audit) menyimpan signature LEGACY 4 argumen
-- cbt_provision_auth_user(text,text,text,text). CREATE OR REPLACE dengan
-- jumlah argumen BERBEDA tidak menggantinya — ia MENAMBAH overload baru,
-- sehingga dua overload hidup berdampingan dan setiap panggilan 4 argumen
-- ambigu: ERROR 42725 "function cbt_provision_auth_user(...) is not
-- unique" (menjadikan 010_seed_superadmin.sql gagal). Blok idempoten ini
-- menyisakan HANYA signature kanonik (text,text,text,text,text).
DO $drop_legacy_overload$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'cbt_provision_auth_user'
      AND COALESCE(
            (SELECT array_agg(x::regtype::text ORDER BY ord)
             FROM unnest(p.proargtypes) WITH ORDINALITY AS t(x, ord)),
            ARRAY[]::text[])
          <> ARRAY['text','text','text','text','text']::text[]
  LOOP
    EXECUTE 'DROP FUNCTION ' || r.sig::text;
    RAISE NOTICE 'cbt_provision_auth_user: overload legacy dihapus (%)', r.sig::text;
  END LOOP;
END $drop_legacy_overload$;

-- Perbarui email login di auth.users + auth.identities (GoTrue membaca
-- email dari kedua tempat). Dipakai saat Superadmin mengubah email/username.
CREATE OR REPLACE FUNCTION cbt_set_auth_email(p_auth_id uuid, p_email text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE v_email text := lower(btrim(COALESCE(p_email,'')));
BEGIN
  IF v_email = '' OR v_email NOT LIKE '%@%.%' OR position(' ' in v_email) > 0 THEN
    RAISE EXCEPTION 'email login tidak valid: "%"', v_email;
  END IF;
  UPDATE auth.users SET email = v_email,
                        email_confirmed_at = COALESCE(email_confirmed_at, now()),
                        updated_at = now()
  WHERE id = p_auth_id;
  UPDATE auth.identities SET identity_data = jsonb_set(identity_data, '{email}', to_jsonb(v_email), true),
                             updated_at = now()
  WHERE user_id = p_auth_id AND provider = 'email';
END $$;

-- Ganti password pengguna + cabut semua refresh token (sesi lama mati)
CREATE OR REPLACE FUNCTION cbt_set_auth_password(p_auth_id uuid, p_password text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public, auth, extensions AS $$
  UPDATE auth.users SET encrypted_password = crypt(p_password, gen_salt('bf', 10)), updated_at = now()
  WHERE id = p_auth_id;
  -- auth.refresh_tokens.user_id pada skema GoTrue asli bertipe varchar
  -- (bukan uuid) — p_auth_id di-cast eksplisit ke text.
  DELETE FROM auth.refresh_tokens WHERE user_id = p_auth_id::text;
$$;

-- ---------------------------------------------------------------------
-- PESERTA: snapshot soal (port generateSnapshotForExam)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_generate_snapshot(p_exam uuid, p_participant uuid, p_pkg uuid, p_random boolean)
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_count int;
BEGIN
  DELETE FROM participant_exam_questions WHERE participant_exam_id = p_exam;
  IF p_random THEN
    INSERT INTO participant_exam_questions
      (participant_exam_id, question_id, no, question_type, question_text, question_image, options, correct_label, difficulty)
    SELECT p_exam, q.id,
           row_number() OVER (ORDER BY random())::int,
           q.type, q.question_text, q.question_image,
           (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', o.label, 'text', o.option_text, 'image', o.option_image)
                     ORDER BY random()), '[]'::jsonb)
            FROM question_options o WHERE o.question_id = q.id),
           q.correct_label, q.difficulty
    FROM question_packages pkg
    JOIN package_questions pkq ON pkq.package_id = pkg.id
    JOIN questions q ON q.id = pkq.question_id AND q.deleted_at IS NULL AND q.is_active = true
    WHERE pkg.participant_id = p_participant AND pkg.id = p_pkg AND pkg.status = 'TERKUNCI' AND pkg.deleted_at IS NULL;
  ELSE
    INSERT INTO participant_exam_questions
      (participant_exam_id, question_id, no, question_type, question_text, question_image, options, correct_label, difficulty)
    SELECT p_exam, q.id,
           row_number() OVER (ORDER BY pkq.sort_order)::int,
           q.type, q.question_text, q.question_image,
           (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', o.label, 'text', o.option_text, 'image', o.option_image)
                     ORDER BY o.sort_order), '[]'::jsonb)
            FROM question_options o WHERE o.question_id = q.id),
           q.correct_label, q.difficulty
    FROM question_packages pkg
    JOIN package_questions pkq ON pkq.package_id = pkg.id
    JOIN questions q ON q.id = pkq.question_id AND q.deleted_at IS NULL AND q.is_active = true
    WHERE pkg.participant_id = p_participant AND pkg.id = p_pkg AND pkg.status = 'TERKUNCI' AND pkg.deleted_at IS NULL;
  END IF;
  SELECT count(*) INTO v_count FROM participant_exam_questions WHERE participant_exam_id = p_exam;
  RETURN v_count;
END $$;

-- Payload soal peserta — TANPA kunci jawaban (port examPayload)
CREATE OR REPLACE FUNCTION cbt_exam_payload(p_exam uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT jsonb_build_object(
    'questions', COALESCE(jsonb_agg(q ORDER BY (q->>'no')::int), '[]'::jsonb),
    'answered_count', (SELECT count(*) FILTER (WHERE a.selected_label IS NOT NULL) FROM participant_exam_questions pq
                        LEFT JOIN participant_answers a ON a.exam_question_id = pq.id WHERE pq.participant_exam_id = p_exam),
    'marked_count',   (SELECT count(*) FILTER (WHERE a.is_marked) FROM participant_exam_questions pq
                        LEFT JOIN participant_answers a ON a.exam_question_id = pq.id WHERE pq.participant_exam_id = p_exam),
    'total_questions',(SELECT count(*) FROM participant_exam_questions pq WHERE pq.participant_exam_id = p_exam))
  FROM (
    SELECT jsonb_build_object('id', pq.id, 'no', pq.no, 'type', pq.question_type, 'text', pq.question_text,
             'image', pq.question_image, 'options', pq.options, 'difficulty', pq.difficulty,
             'selected_label', a.selected_label, 'is_marked', COALESCE(a.is_marked, false), 'is_confirmed', COALESCE(a.is_confirmed, false)) q
    FROM participant_exam_questions pq
    LEFT JOIN participant_answers a ON a.exam_question_id = pq.id
    WHERE pq.participant_exam_id = p_exam
  ) t
$$;

-- ---------------------------------------------------------------------
-- PESERTA: dashboard (GET /api/participant/me)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_participant_me() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; sched exam_schedules%ROWTYPE; pe participant_exams%ROWTYPE;
        pkg question_packages%ROWTYPE; s jsonb; flags jsonb; exam_status text; can_start boolean;
        has_sched boolean := false; sched_active boolean := false; has_pkg boolean := false;
        now_ts timestamptz := now();
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan. Hubungi panitia.'); END IF;

  s := cbt_get_settings();
  SELECT s2.* INTO sched FROM schedule_participants sp
    JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL
    WHERE sp.participant_id = p.id AND s2.status = 'AKTIF' ORDER BY s2.start_at DESC LIMIT 1;
  IF NOT FOUND THEN
    SELECT s2.* INTO sched FROM schedule_participants sp
      JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL
      WHERE sp.participant_id = p.id AND s2.status <> 'DIBATALKAN' ORDER BY s2.start_at DESC LIMIT 1;
  END IF;
  has_sched := FOUND;
  sched_active := has_sched AND sched.status = 'AKTIF';

  IF has_sched THEN SELECT * INTO pe FROM participant_exams WHERE participant_id = p.id AND schedule_id = sched.id AND status <> 'DIBATALKAN' LIMIT 1; END IF;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND deleted_at IS NULL LIMIT 1;
  has_pkg := FOUND;

  flags := CASE WHEN has_sched THEN cbt_effective_flags(sched, s) ELSE
    jsonb_build_object('is_random_questions', cbt_setting_bool(s,'default_is_random_questions',true),
      'allow_back_navigation', cbt_setting_bool(s,'default_allow_back_navigation',true),
      'allow_mark_review', cbt_setting_bool(s,'default_allow_mark_review',true),
      'show_score_to_participant', cbt_setting_bool(s,'default_show_score_to_participant',false),
      'show_passing_status', cbt_setting_bool(s,'default_show_passing_status',false)) END;

  IF NOT has_sched THEN exam_status := 'BELUM_DIJADWALKAN';
  ELSIF pe.id IS NOT NULL THEN
    exam_status := CASE pe.status WHEN 'BERLANGSUNG' THEN 'SEDANG_BERLANGSUNG' WHEN 'SELESAI' THEN 'SELESAI' WHEN 'WAKTU_HABIS' THEN 'WAKTU_HABIS' ELSE NULL END;
  END IF;
  IF exam_status IS NULL THEN
    exam_status := CASE WHEN sched_active AND has_pkg AND pkg.status = 'TERKUNCI' THEN 'SIAP_MENGIKUTI' ELSE 'TERJADWAL' END;
  END IF;

  can_start := sched_active AND cbt_setting_bool(s,'exam_period_open',true) AND p.status = 'AKTIF'
    AND (pe.id IS NULL OR pe.status IN ('TERJADWAL','BERLANGSUNG')) AND has_pkg AND pkg.status = 'TERKUNCI';
  can_start := COALESCE(can_start AND (sched_active AND now_ts >= sched.start_at AND now_ts < sched.end_at OR pe.status = 'BERLANGSUNG'), false);

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'participant', jsonb_build_object(
      'id', p.id, 'participant_code', p.participant_code, 'full_name', p.full_name, 'nik', p.nik,
      'birth_place', p.birth_place, 'birth_date', p.birth_date, 'gender', p.gender,
      'profession', p.profession, 'unit_name', p.unit_name, 'phone', p.phone, 'email', p.email,
      'photo_data', p.photo_data, 'status', p.status,
      'formation', CASE WHEN p.formation_id IS NULL THEN NULL ELSE
        (SELECT jsonb_build_object('id', f.id, 'code', f.code, 'name', f.name, 'category', f.category)
         FROM formations f WHERE f.id = p.formation_id) END),
    'schedule', CASE WHEN NOT has_sched THEN NULL ELSE jsonb_build_object(
      'id', sched.id, 'title', sched.title, 'description', sched.description,
      'exam_date', sched.exam_date, 'start_at', sched.start_at, 'end_at', sched.end_at,
      'duration_minutes', sched.duration_minutes, 'status', sched.status) END,
    'exam', CASE WHEN pe.id IS NULL THEN NULL ELSE jsonb_build_object(
      'id', pe.id, 'status', pe.status, 'started_at', pe.started_at,
      'deadline_at', pe.deadline_at, 'finished_at', pe.finished_at) END,
    'package', CASE WHEN NOT has_pkg THEN NULL ELSE jsonb_build_object(
      'status', pkg.status, 'general_count', pkg.general_count, 'specific_count', pkg.specific_count) END,
    'flags', flags, 'exam_status', exam_status,
    'can_start', can_start,
    'start_window', CASE WHEN NOT has_sched THEN NULL ELSE jsonb_build_object('start_at', sched.start_at, 'end_at', sched.end_at) END));
END $$;

-- ---------------------------------------------------------------------
-- PESERTA: mulai / lanjutkan ujian (port startExam — transaksional)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_exam_start(p_ip varchar DEFAULT NULL, p_ua varchar DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE u users; p participants%ROWTYPE; sched exam_schedules%ROWTYPE; pkg question_packages%ROWTYPE;
        pe participant_exams%ROWTYPE; s jsonb; flags jsonb; resumed boolean := false;
        v_deadline timestamptz; v_count int; now_ts timestamptz := now();
BEGIN
  u := cbt_require_peserta();
  IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Akses hanya untuk peserta.'); END IF;
  s := cbt_get_settings();
  IF NOT cbt_setting_bool(s,'exam_period_open',true) THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','PERIOD_CLOSED','message','Periode ujian sedang ditutup oleh panitia.');
  END IF;
  SELECT * INTO p FROM participants WHERE user_id = u.id AND deleted_at IS NULL LIMIT 1;
  IF p.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','PROFILE_MISSING','message','Profil peserta tidak ditemukan.'); END IF;
  IF p.status <> 'AKTIF' THEN RETURN jsonb_build_object('ok',false,'status',403,'error','ACCOUNT_INACTIVE','message','Akun peserta tidak aktif.'); END IF;

  SELECT s2.* INTO sched FROM schedule_participants sp
    JOIN exam_schedules s2 ON s2.id = sp.schedule_id AND s2.deleted_at IS NULL
    WHERE sp.participant_id = p.id AND s2.status = 'AKTIF' ORDER BY s2.start_at DESC LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','SCHEDULE_NOT_FOUND','message','Anda belum dijadwalkan pada sesi ujian yang aktif.');
  END IF;
  IF now_ts < sched.start_at THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','NOT_STARTED_YET','message','Ujian belum dimulai. Tunggu hingga jadwal pelaksanaan.','start_at',sched.start_at);
  END IF;
  IF now_ts >= sched.end_at THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','WINDOW_ENDED','message','Periode pelaksanaan ujian telah berakhir.');
  END IF;
  SELECT * INTO pkg FROM question_packages WHERE participant_id = p.id AND status = 'TERKUNCI' AND deleted_at IS NULL LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','PACKAGE_NOT_LOCKED','message','Paket soal Anda belum ditetapkan/dikunci oleh panitia. Hubungi operator CBT.');
  END IF;
  flags := cbt_effective_flags(sched, s);

  -- Transaksional: kunci baris ujian (race-condition safe)
  PERFORM 1 FROM participant_exams WHERE participant_id = p.id AND schedule_id = sched.id FOR UPDATE;
  SELECT * INTO pe FROM participant_exams WHERE participant_id = p.id AND schedule_id = sched.id LIMIT 1;
  IF NOT FOUND THEN
    INSERT INTO participant_exams (participant_id, schedule_id, status) VALUES (p.id, sched.id, 'TERJADWAL') RETURNING * INTO pe;
  END IF;
  IF pe.status IN ('SELESAI','WAKTU_HABIS') THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','ALREADY_FINISHED','message','Ujian Anda sudah selesai dan tidak dapat diulang.');
  END IF;

  resumed := pe.status = 'BERLANGSUNG';
  IF NOT resumed THEN
    v_deadline := LEAST(now_ts + make_interval(mins => sched.duration_minutes), sched.end_at);
    SELECT count(*) INTO v_count FROM participant_exam_questions WHERE participant_exam_id = pe.id;
    IF v_count = 0 THEN
      v_count := cbt_generate_snapshot(pe.id, p.id, pkg.id, (flags->>'is_random_questions')::boolean);
      IF v_count <> 120 THEN
        RETURN jsonb_build_object('ok',false,'status',409,'error','PACKAGE_INVALID',
          'message','Paket soal tidak valid (jumlah ' || v_count || '/120). Hubungi panitia untuk memperbaiki paket soal.');
      END IF;
    END IF;
    UPDATE participant_exams SET status='BERLANGSUNG', started_at=now(), deadline_at=v_deadline, package_id=pkg.id, updated_at=now()
      WHERE id = pe.id AND status='TERJADWAL' RETURNING * INTO pe;
    INSERT INTO exam_sessions (participant_exam_id, ip_address, user_agent) VALUES (pe.id, p_ip, p_ua);
    resumed := false;
  END IF;

  PERFORM cbt_audit(CASE WHEN resumed THEN 'EXAM_RESUME' ELSE 'EXAM_START' END,
    'participant_exam', pe.id,
    jsonb_build_object('schedule_id', sched.id, 'deadline_at', pe.deadline_at), p_ip, p_ua, u.id, p.id);

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'exam', jsonb_build_object('id', pe.id, 'status', pe.status, 'started_at', pe.started_at, 'deadline_at', pe.deadline_at),
    'schedule', jsonb_build_object('id', sched.id, 'title', sched.title, 'description', sched.description,
      'start_at', sched.start_at, 'end_at', sched.end_at, 'duration_minutes', sched.duration_minutes),
    'flags', flags, 'server_time', to_char(now() AT TIME ZONE 'utc','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
    || cbt_exam_payload(pe.id));
END $$;

-- ---------------------------------------------------------------------
-- PESERTA: finalisasi + penilaian (port finalizeExam — atomik, idempoten)
--   Nilai = (benar_umum*wU + benar_khusus*wK) / (20*wU + 100*wK) × 100
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION cbt_finalize_exam(p_exam uuid, p_reason varchar)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE s jsonb; wU numeric; wK numeric; pe participant_exams%ROWTYPE; existing exam_results%ROWTYPE;
        total int; g int := 0; sc int := 0; correct int := 0; wrong int := 0; unanswered int := 0; marked int := 0;
        r exam_results%ROWTYPE; final_score numeric; new_status varchar;
BEGIN
  s := cbt_get_settings();
  wU := GREATEST(0.0001, cbt_setting_num(s,'weight_general',1));
  wK := GREATEST(0.0001, cbt_setting_num(s,'weight_specific',1));

  SELECT * INTO pe FROM participant_exams WHERE id = p_exam FOR UPDATE;
  IF pe.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','EXAM_NOT_FOUND','message','Data ujian tidak ditemukan.'); END IF;
  IF pe.status IN ('SELESAI','WAKTU_HABIS') THEN
    SELECT * INTO existing FROM exam_results WHERE participant_exam_id = p_exam LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'already', true, 'status', pe.status,
      'summary', CASE WHEN existing.id IS NULL THEN NULL ELSE to_jsonb(existing) END);
  END IF;
  IF pe.status <> 'BERLANGSUNG' THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','EXAM_NOT_ONGOING','message','Ujian tidak sedang berlangsung.');
  END IF;

  SELECT count(*),
         count(*) FILTER (WHERE a.selected_label = pq.correct_label),
         count(*) FILTER (WHERE a.selected_label IS NOT NULL AND a.selected_label <> pq.correct_label),
         count(*) FILTER (WHERE a.selected_label IS NULL),
         count(*) FILTER (WHERE COALESCE(a.is_marked, false)),
         count(*) FILTER (WHERE a.selected_label = pq.correct_label AND pq.question_type = 'UMUM'),
         count(*) FILTER (WHERE a.selected_label = pq.correct_label AND pq.question_type = 'KHUSUS')
    INTO total, correct, wrong, unanswered, marked, g, sc
  FROM participant_exam_questions pq
  LEFT JOIN participant_answers a ON a.exam_question_id = pq.id
  WHERE pq.participant_exam_id = p_exam;

  final_score := CASE WHEN total = 0 THEN 0 ELSE ((g*wU + sc*wK) / (CASE WHEN total=120 THEN 20*wU + 100*wK ELSE total END)) * 100 END;
  INSERT INTO exam_results
    (participant_exam_id, total_questions, correct_count, wrong_count, unanswered_count, marked_count,
     correct_general, correct_specific, score_general, score_specific, final_score, scoring_mode)
  VALUES (p_exam, total, correct, wrong, unanswered, marked, g, sc,
          ROUND((g/20.0)*100, 2), ROUND((sc/100.0)*100, 2), ROUND(final_score, 2),
          COALESCE(s->>'scoring_mode','SIMPLE'))
  ON CONFLICT (participant_exam_id) DO UPDATE SET
    total_questions=EXCLUDED.total_questions, correct_count=EXCLUDED.correct_count,
    wrong_count=EXCLUDED.wrong_count, unanswered_count=EXCLUDED.unanswered_count,
    marked_count=EXCLUDED.marked_count, correct_general=EXCLUDED.correct_general,
    correct_specific=EXCLUDED.correct_specific, score_general=EXCLUDED.score_general,
    score_specific=EXCLUDED.score_specific, final_score=EXCLUDED.final_score,
    scoring_mode=EXCLUDED.scoring_mode, updated_at=now()
  RETURNING * INTO r;

  new_status := CASE WHEN p_reason = 'WAKTU_HABIS' THEN 'WAKTU_HABIS' ELSE 'SELESAI' END;
  UPDATE participant_exams SET status=new_status, finished_at=now(), finalize_reason=p_reason, updated_at=now() WHERE id=p_exam;
  UPDATE exam_sessions SET ended_at=now(), ended_reason=p_reason WHERE participant_exam_id=p_exam AND ended_at IS NULL;

  RETURN jsonb_build_object('ok', true, 'already', false, 'status', new_status, 'summary', to_jsonb(r),
    'counts', jsonb_build_object('total', total, 'answered', correct+wrong, 'unanswered', unanswered,
      'marked', marked, 'correct', correct, 'wrong', wrong, 'general_correct', g, 'specific_correct', sc));
END $$;

-- Finalisasi otomatis seluruh ujian lewat waktu (pg_cron tiap 1 menit,
-- lazy peserta, dan trigger admin). ANTREAN TAHAN GAGAL: kesalahan pada
-- SATU ujian TIDAK menghentikan ujian lain (BEGIN/EXCEPTION per baris);
-- setiap hasil (sukses/gagal) tercatat di audit_logs sehingga dashboard
-- dapat menampilkan "Finalisasi tertunda" dan "Gagal diproses".
-- Idempoten & aman bersamaan: cbt_finalize_exam memakai FOR UPDATE +
-- cek status + UNIQUE(participant_exam_id) pada exam_results.
CREATE OR REPLACE FUNCTION cbt_auto_finalize_expired(p_limit int DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r record; res jsonb; done jsonb := '[]'::jsonb; failed jsonb := '[]'::jsonb;
BEGIN
  FOR r IN SELECT id FROM participant_exams
           WHERE status='BERLANGSUNG' AND deadline_at < now() - interval '30 seconds'
           ORDER BY deadline_at LIMIT GREATEST(1, LEAST(COALESCE(p_limit,50), 500)) LOOP
    BEGIN
      res := cbt_finalize_exam(r.id, 'WAKTU_HABIS');
      IF (res->>'ok')::boolean THEN
        done := done || jsonb_build_array(jsonb_build_object('id', r.id, 'final_score', res->'summary'->>'final_score'));
        PERFORM cbt_audit('AUTO_FINALIZE_OK', 'participant_exam', r.id,
          jsonb_build_object('reason', 'WAKTU_HABIS', 'final_score', res->'summary'->>'final_score'));
      ELSE
        failed := failed || jsonb_build_array(jsonb_build_object('id', r.id, 'reason', res->>'message'));
        PERFORM cbt_audit('AUTO_FINALIZE_FAIL', 'participant_exam', r.id,
          jsonb_build_object('reason', res->>'message'));
      END IF;
    EXCEPTION WHEN OTHERS THEN
      failed := failed || jsonb_build_array(jsonb_build_object('id', r.id, 'reason', SQLERRM));
      PERFORM cbt_audit('AUTO_FINALIZE_FAIL', 'participant_exam', r.id,
        jsonb_build_object('reason', SQLERRM));
    END;
  END LOOP;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('finalized', done, 'failed', failed));
END $$;
