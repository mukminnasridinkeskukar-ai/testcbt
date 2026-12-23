-- =====================================================================
-- TEST-CBT SIREK :: 006_rpc_admin_bank.sql — SUPERADMIN: AKUN ADMIN & BANK SOAL
-- =====================================================================

-- =====================================================================
-- AKUN SUPERADMIN: daftar / simpan / hapus / reset password
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_admins_list()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; items jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', u.id, 'username', u.username, 'full_name', u.full_name,
      'email', u.email, 'is_active', u.is_active, 'last_login_at', u.last_login_at)
    ORDER BY u.username), '[]'::jsonb) INTO items
  FROM users u WHERE u.role = 'SUPERADMIN' AND u.deleted_at IS NULL;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('items', items));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_admin_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; v_id uuid := NULLIF(p_body->>'id','')::uuid; v_uname text := lower(btrim(COALESCE(p_body->>'username','')));
        v_email text := lower(btrim(COALESCE(p_body->>'email','')));
        u users%ROWTYPE; v_active int; v_password text := p_body->>'password';
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF NOT cbt_valid_email(p_body->>'email') THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Format email tidak valid.');
  END IF;

  IF v_id IS NULL THEN
    IF v_uname = '' OR COALESCE(p_body->>'full_name','') = '' THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Username dan nama wajib diisi.');
    END IF;
    IF COALESCE(v_password,'') = '' OR length(v_password) < 6 THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password wajib (minimal 6 karakter).');
    END IF;
    IF EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','USERNAME_TAKEN','message','Username sudah dipakai.');
    END IF;
    IF v_email <> '' AND EXISTS (SELECT 1 FROM users WHERE lower(email) = v_email AND deleted_at IS NULL) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','EMAIL_TAKEN','message','Email sudah dipakai.');
    END IF;
    -- Superadmin: email login = email nyata bila diisi; bila kosong, email
    -- sintetis dari username (login tetap memakai username).
    v_id := cbt_provision_auth_user(v_uname, v_password, 'SUPERADMIN', p_body->>'full_name', v_email);
    INSERT INTO users (id, username, role, full_name, email, is_active)
      VALUES (v_id, v_uname, 'SUPERADMIN', p_body->>'full_name', NULLIF(v_email,''), true);
    PERFORM cbt_audit('ADMIN_CREATE', 'users', v_id, jsonb_build_object('username', v_uname));
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', v_id, 'created', true));
  ELSE
    SELECT * INTO u FROM users WHERE id = v_id AND role='SUPERADMIN' AND deleted_at IS NULL LIMIT 1;
    IF u.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Akun tidak ditemukan.'); END IF;
    IF EXISTS (SELECT 1 FROM users WHERE lower(username) = v_uname AND deleted_at IS NULL AND id <> v_id) THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','USERNAME_TAKEN','message','Username sudah dipakai.');
    END IF;
    IF COALESCE(v_password,'') <> '' AND length(v_password) < 6 THEN
      RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password minimal 6 karakter.');
    END IF;
    UPDATE users SET username = v_uname, full_name = COALESCE(NULLIF(p_body->>'full_name',''), full_name),
                     email = CASE WHEN p_body ? 'email' THEN NULLIF(v_email,'') ELSE email END,
                     is_active = COALESCE((p_body->>'is_active')::boolean, is_active)
      WHERE id = v_id;
    -- PATCH KRITIS (paritas dengan perbaikan peserta): ubah username/email
    -- admin kini ikut memperbarui identitas auth GoTrue — sebelumnya hanya
    -- tabel profil yang berubah sehingga login admin rusak setelah edit.
    DECLARE v_new_auth_email text;
    BEGIN
      v_new_auth_email := COALESCE(NULLIF(v_email,''), CASE WHEN v_uname <> '' THEN cbt_auth_email(v_uname) ELSE NULL END);
      IF v_new_auth_email IS NOT NULL THEN
        PERFORM cbt_set_auth_email(v_id, v_new_auth_email);
      END IF;
    END;
    IF COALESCE(v_password,'') <> '' THEN
      PERFORM cbt_set_auth_password(v_id, v_password);
    END IF;
    PERFORM cbt_audit('ADMIN_UPDATE', 'users', v_id, jsonb_build_object('username', v_uname));
    RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', v_id, 'created', false));
  END IF;
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_admin_delete(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; v_active int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF p_id = g.id THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','SELF_DELETE','message','Anda tidak dapat menghapus akun sendiri.');
  END IF;
  SELECT count(*) INTO v_active FROM users WHERE role='SUPERADMIN' AND is_active AND deleted_at IS NULL;
  UPDATE users SET deleted_at = now() WHERE id = p_id AND role='SUPERADMIN' AND is_active;
  GET DIAGNOSTICS v_active = ROW_COUNT;
  IF v_active = 0 THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','NOT_FOUND','message','Akun tidak ditemukan atau sudah nonaktif.');
  END IF;
  PERFORM cbt_audit('ADMIN_DELETE', 'users', p_id, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('deleted', true));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_admin_reset_password(p_id uuid, p_password text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF COALESCE(p_password,'') = '' OR length(p_password) < 6 THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Password minimal 6 karakter.');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM users WHERE id = p_id AND role='SUPERADMIN' AND deleted_at IS NULL) THEN
    RETURN jsonb_build_object('ok',false,'status',404,'error','NOT_FOUND','message','Akun tidak ditemukan.');
  END IF;
  PERFORM cbt_set_auth_password(p_id, p_password);
  PERFORM cbt_audit('ADMIN_RESET_PASSWORD', 'users', p_id, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('reset', true));
END $$;

-- =====================================================================
-- BANK SOAL: daftar / simpan / hapus / impor / export
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_questions_list(
  p_page int DEFAULT 1, p_per_page int DEFAULT 20, p_type text DEFAULT '',
  p_search text DEFAULT '', p_formation_id uuid DEFAULT NULL,
  p_difficulty text DEFAULT '', p_active text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; v_per int; v_page int; v_off int; items jsonb; v_total int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  v_per := GREATEST(5, LEAST(COALESCE(p_per_page,20), 500));
  v_page := GREATEST(1, COALESCE(p_page,1)); v_off := (v_page-1)*v_per;

  WITH base AS (
    SELECT q.id, q.type, q.formation_id, q.kode_soal, q.question_text, q.question_image,
           q.difficulty, q.correct_label, q.explanation, q.is_active, q.created_at,
           f.name AS formation_name,
           (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', o.label, 'text', o.option_text, 'image', o.option_image)
                     ORDER BY o.sort_order), '[]'::jsonb)
            FROM question_options o WHERE o.question_id = q.id) AS options
    FROM questions q LEFT JOIN formations f ON f.id = q.formation_id
    WHERE q.deleted_at IS NULL
      AND (COALESCE(p_type,'') = '' OR q.type = p_type)
      AND (COALESCE(btrim(p_search),'') = '' OR q.question_text ILIKE '%'||p_search||'%' OR q.kode_soal ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR q.formation_id = p_formation_id)
      AND (COALESCE(p_difficulty,'') = '' OR q.difficulty = p_difficulty)
      AND (COALESCE(p_active,'') = '' OR q.is_active = (p_active = '1'))
  )
  SELECT count(*) INTO v_total FROM base;

  WITH base AS (
    SELECT q.id, q.type, q.formation_id, q.kode_soal, q.question_text, q.question_image,
           q.difficulty, q.correct_label, q.explanation, q.is_active, q.created_at,
           f.name AS formation_name,
           (SELECT COALESCE(jsonb_agg(jsonb_build_object('label', o.label, 'text', o.option_text, 'image', o.option_image)
                     ORDER BY o.sort_order), '[]'::jsonb)
            FROM question_options o WHERE o.question_id = q.id) AS options
    FROM questions q LEFT JOIN formations f ON f.id = q.formation_id
    WHERE q.deleted_at IS NULL
      AND (COALESCE(p_type,'') = '' OR q.type = p_type)
      AND (COALESCE(btrim(p_search),'') = '' OR q.question_text ILIKE '%'||p_search||'%' OR q.kode_soal ILIKE '%'||p_search||'%')
      AND (p_formation_id IS NULL OR q.formation_id = p_formation_id)
      AND (COALESCE(p_difficulty,'') = '' OR q.difficulty = p_difficulty)
      AND (COALESCE(p_active,'') = '' OR q.is_active = (p_active = '1'))
  ), page_rows AS (SELECT * FROM base ORDER BY created_at DESC, id LIMIT v_per OFFSET v_off)
  -- PATCH AUDIT: 'options' memakai kolom yang sudah dihitung benar di CTE base
  -- (subquery lama "WHERE o.question_id = id" ter-resolve ke o.id → selalu
  -- false → daftar soal selalu menampilkan pilihan kosong).
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'id', id, 'type', type, 'formation_id', formation_id, 'formation_name', formation_name,
      'kode_soal', kode_soal, 'question_text', question_text, 'question_image', question_image,
      'difficulty', difficulty, 'correct_label', correct_label, 'explanation', explanation,
      'is_active', is_active,
      'options', options) ORDER BY created_at DESC), '[]'::jsonb)
    INTO items FROM page_rows;

  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'items', items, 'total', v_total, 'page', v_page, 'per_page', v_per));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_question_save(p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; q_id uuid := NULLIF(p_body->>'id','')::uuid;
        v_type text := COALESCE(p_body->>'type','UMUM');
        v_formation uuid := NULLIF(p_body->>'formation_id','')::uuid;
        v_key text := upper(COALESCE(p_body->>'correct_label',''));
        v_opts jsonb := COALESCE(p_body->'options','{}'::jsonb);
        l text; v_used int; v_locked int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  IF v_type NOT IN ('UMUM','KHUSUS') THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Tipe soal UMUM/KHUSUS.');
  END IF;
  IF v_type = 'KHUSUS' AND v_formation IS NULL THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Soal khusus wajib memilih formasi.');
  END IF;
  IF COALESCE(p_body->>'question_text','') = '' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Pertanyaan wajib diisi.');
  END IF;
  IF v_key NOT IN ('A','B','C','D','E') THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Kunci jawaban harus A–E.');
  END IF;
  -- minimal pilihan A dan B terisi
  IF COALESCE(btrim(COALESCE(v_opts->>'A','')),'') = '' OR COALESCE(btrim(COALESCE(v_opts->>'B','')),'') = '' THEN
    RETURN jsonb_build_object('ok',false,'status',400,'error','VALIDATION','message','Pilihan A dan B wajib diisi.');
  END IF;

  IF q_id IS NULL THEN
    INSERT INTO questions (category_id, type, formation_id, kode_soal, question_text, question_image,
                           difficulty, correct_label, explanation, is_active, created_by)
    VALUES (
      COALESCE(
        (SELECT id FROM question_categories WHERE type='UMUM' AND deleted_at IS NULL LIMIT 1),
        (SELECT id FROM question_categories WHERE type='KHUSUS' AND formation_id = v_formation AND deleted_at IS NULL LIMIT 1)),
      v_type, v_formation, NULLIF(btrim(COALESCE(p_body->>'kode_soal','')),''), p_body->>'question_text',
      p_body->'question_image', COALESCE(p_body->>'difficulty','SEDANG'), v_key,
      p_body->'explanation', COALESCE((p_body->>'is_active')::boolean, true), g.id)
    RETURNING id INTO q_id;
    FOR l IN SELECT jsonb_object_keys(v_opts) LOOP
      IF COALESCE(btrim(COALESCE(v_opts->>l,'')),'') <> '' THEN
        INSERT INTO question_options (question_id, label, option_text, sort_order)
          VALUES (q_id, l, v_opts->>l, ascii(l) - ascii('A'));
      END IF;
    END LOOP;
    PERFORM cbt_audit('QUESTION_CREATE', 'questions', q_id, jsonb_build_object('type', v_type));
  ELSE
    -- tidak boleh mengubah soal yang sudah masuk paket terkunci/snapshot
    SELECT count(*) INTO v_used FROM package_questions pq
      JOIN question_packages pkg ON pkg.id = pq.package_id
      WHERE pq.question_id = q_id AND pkg.status = 'TERKUNCI' AND pkg.deleted_at IS NULL;
    SELECT count(*) INTO v_locked FROM participant_exam_questions WHERE question_id = q_id;
    IF v_used > 0 OR v_locked > 0 THEN
      RETURN jsonb_build_object('ok',false,'status',409,'error','IN_USE','message',
        'Soal sudah dipakai dalam paket terkunci/snapshot ujian — tidak dapat diubah. Nonaktifkan dan buat soal baru.');
    END IF;
    UPDATE questions SET
      type = v_type, formation_id = v_formation,
      kode_soal = COALESCE(NULLIF(btrim(COALESCE(p_body->>'kode_soal','')),''), kode_soal),
      question_text = p_body->>'question_text',
      question_image = p_body->'question_image',
      difficulty = COALESCE(p_body->>'difficulty','SEDANG'),
      correct_label = v_key,
      explanation = p_body->'explanation',
      is_active = COALESCE((p_body->>'is_active')::boolean, is_active)
    WHERE id = q_id;
    DELETE FROM question_options WHERE question_id = q_id;
    FOR l IN SELECT jsonb_object_keys(v_opts) LOOP
      IF COALESCE(btrim(COALESCE(v_opts->>l,'')),'') <> '' THEN
        INSERT INTO question_options (question_id, label, option_text, sort_order)
          VALUES (q_id, l, v_opts->>l, ascii(l) - ascii('A'));
      END IF;
    END LOOP;
    PERFORM cbt_audit('QUESTION_UPDATE', 'questions', q_id, jsonb_build_object('type', v_type));
  END IF;
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('id', q_id));
END $$;

CREATE OR REPLACE FUNCTION cbt_admin_question_delete(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; v_used int; v_locked int;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT count(*) INTO v_used FROM package_questions pq
    JOIN question_packages pkg ON pkg.id = pq.package_id
    WHERE pq.question_id = p_id AND pkg.status = 'TERKUNCI' AND pkg.deleted_at IS NULL;
  SELECT count(*) INTO v_locked FROM participant_exam_questions WHERE question_id = p_id;
  IF v_used > 0 OR v_locked > 0 THEN
    RETURN jsonb_build_object('ok',false,'status',409,'error','IN_USE','message',
      'Soal sudah dipakai dalam paket terkunci/snapshot ujian — tidak dapat dihapus. Nonaktifkan saja.');
  END IF;
  UPDATE questions SET deleted_at = now() WHERE id = p_id;
  PERFORM cbt_audit('QUESTION_DELETE', 'questions', p_id, '{}');
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object('deleted', true));
END $$;

-- =====================================================================
-- BANK SOAL: IMPOR CSV (per baris; kolom sesuai template:
-- kode_soal, kategori, formasi, pertanyaan, gambar_url, pilihan_a..e,
-- kunci_jawaban|kunci, tingkat_kesulitan|bobot, pembahasan, status)
-- kode_soal diisi → UPSERT (perbarui soal dgn kode sama, tanpa duplikat)
-- =====================================================================
CREATE OR REPLACE FUNCTION cbt_admin_questions_import(p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE g users; r jsonb; i int := 0; n int := COALESCE(jsonb_array_length(p_rows),0);
        v_type text; v_form text; v_formation uuid; v_cat uuid; v_key text; v_diff text;
        v_status boolean; v_kode text; v_qid uuid; v_dup int;
        imported int := 0; updated int := 0; failed jsonb := '[]'::jsonb;
        v_seen text[] := '{}';
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;

  FOR i IN 1..n LOOP
    r := p_rows->(i-1);
    BEGIN
      v_form := btrim(COALESCE(r->>'formasi',''));
      v_type := upper(btrim(COALESCE(r->>'kategori','')));
      v_key := upper(btrim(COALESCE(r->>'kunci_jawaban', r->>'kunci','')));
      v_kode := NULLIF(btrim(COALESCE(r->>'kode_soal','')),'');
      v_diff := upper(btrim(COALESCE(r->>'tingkat_kesulitan','')));

      IF btrim(COALESCE(r->>'pertanyaan','')) = '' THEN RAISE EXCEPTION 'pertanyaan kosong'; END IF;
      IF v_type = '' THEN
        v_type := CASE WHEN v_form = '' THEN 'UMUM' ELSE 'KHUSUS' END;
      ELSIF v_type NOT IN ('UMUM','KHUSUS') THEN
        RAISE EXCEPTION 'kategori harus UMUM/KHUSUS (%)', v_type;
      END IF;
      IF v_key NOT IN ('A','B','C','D','E') THEN RAISE EXCEPTION 'kunci jawaban harus A–E (%)', v_key; END IF;
      IF COALESCE(btrim(COALESCE(r->>'pilihan_a','')),'') = '' OR COALESCE(btrim(COALESCE(r->>'pilihan_b','')),'') = '' THEN
        RAISE EXCEPTION 'pilihan_a dan pilihan_b wajib diisi';
      END IF;
      -- bobot numerik 1/2/3 → tingkat kesulitan
      IF v_diff = '' AND COALESCE(btrim(COALESCE(r->>'bobot','')),'') <> '' THEN
        v_diff := CASE btrim(r->>'bobot') WHEN '1' THEN 'MUDAH' WHEN '2' THEN 'SEDANG' WHEN '3' THEN 'SULIT' ELSE 'SEDANG' END;
      END IF;
      IF v_diff = '' THEN v_diff := 'SEDANG'; END IF;
      IF v_diff NOT IN ('MUDAH','SEDANG','SULIT') THEN RAISE EXCEPTION 'tingkat kesulitan MUDAH/SEDANG/SULIT (%)', v_diff; END IF;

      IF v_type = 'KHUSUS' THEN
        IF v_form = '' THEN RAISE EXCEPTION 'soal khusus wajib mengisi kolom formasi'; END IF;
        SELECT f.id INTO v_formation FROM formations f
          WHERE f.deleted_at IS NULL AND (lower(f.code) = lower(v_form) OR lower(f.name) = lower(v_form)) LIMIT 1;
        IF v_formation IS NULL THEN RAISE EXCEPTION 'formasi "%" tidak ditemukan', v_form; END IF;
        SELECT c.id INTO v_cat FROM question_categories c
          WHERE c.type='KHUSUS' AND c.formation_id = v_formation AND c.deleted_at IS NULL LIMIT 1;
        IF v_cat IS NULL THEN
          INSERT INTO question_categories (name, type, formation_id)
            SELECT f.name, 'KHUSUS', f.id FROM formations f WHERE f.id = v_formation
            RETURNING id INTO v_cat;
        END IF;
      ELSE
        v_formation := NULL;
        SELECT c.id INTO v_cat FROM question_categories c WHERE c.type='UMUM' AND c.deleted_at IS NULL LIMIT 1;
      END IF;

      IF v_kode IS NOT NULL AND v_kode = ANY(v_seen) THEN RAISE EXCEPTION 'kode_soal duplikat di dalam CSV (%)', v_kode; END IF;
      IF v_kode IS NOT NULL THEN v_seen := v_seen || v_kode; END IF;

      v_status := CASE upper(btrim(COALESCE(r->>'status_aktif', r->>'status','YA')))
                    WHEN 'TIDAK' THEN false WHEN 'N' THEN false WHEN 'NONAKTIF' THEN false WHEN '0' THEN false ELSE true END;

      SELECT id INTO v_qid FROM questions
        WHERE (v_kode IS NOT NULL AND kode_soal = v_kode AND deleted_at IS NULL)
           OR (v_kode IS NULL AND false) LIMIT 1;
      IF v_qid IS NULL AND v_kode IS NULL THEN
        -- deteksi duplikat by teks (kategori sama)
        SELECT count(*) INTO v_dup FROM questions
          WHERE category_id = v_cat AND deleted_at IS NULL
            AND regexp_replace(question_text, '\s+', ' ', 'g') = regexp_replace(btrim(r->>'pertanyaan'), '\s+', ' ', 'g');
        IF v_dup > 0 THEN
          failed := failed || jsonb_build_array(jsonb_build_object('row', i, 'message',
            'Soal duplikat (teks identik sudah ada di bank) — dilewati'));
          CONTINUE;
        END IF;
      END IF;

      IF v_qid IS NOT NULL THEN
        -- UPSERT by kode_soal
        UPDATE questions SET category_id = v_cat, type = v_type, formation_id = v_formation,
               question_text = btrim(r->>'pertanyaan'), question_image = NULLIF(btrim(COALESCE(r->>'gambar_url','')),''),
               difficulty = v_diff, correct_label = v_key,
               explanation = NULLIF(btrim(COALESCE(r->>'pembahasan','')),''), is_active = v_status
        WHERE id = v_qid;
        DELETE FROM question_options WHERE question_id = v_qid;
        imported := imported; updated := updated + 1;
        INSERT INTO question_options (question_id, label, option_text, sort_order)
        SELECT v_qid, lbl, txt, ascii(lbl) - ascii('A')
        FROM (VALUES
          ('A', btrim(COALESCE(r->>'pilihan_a',''))), ('B', btrim(COALESCE(r->>'pilihan_b',''))),
          ('C', btrim(COALESCE(r->>'pilihan_c',''))), ('D', btrim(COALESCE(r->>'pilihan_d',''))),
          ('E', btrim(COALESCE(r->>'pilihan_e','')))) AS o(lbl, txt)
        WHERE txt <> '';
      ELSE
        INSERT INTO questions (category_id, type, formation_id, kode_soal, question_text, question_image,
                               difficulty, correct_label, explanation, is_active, created_by)
        VALUES (v_cat, v_type, v_formation, v_kode, btrim(r->>'pertanyaan'),
                NULLIF(btrim(COALESCE(r->>'gambar_url','')),''), v_diff, v_key,
                NULLIF(btrim(COALESCE(r->>'pembahasan','')),''), v_status, g.id)
        RETURNING id INTO v_qid;
        INSERT INTO question_options (question_id, label, option_text, sort_order)
        SELECT v_qid, lbl, txt, ascii(lbl) - ascii('A')
        FROM (VALUES
          ('A', btrim(COALESCE(r->>'pilihan_a',''))), ('B', btrim(COALESCE(r->>'pilihan_b',''))),
          ('C', btrim(COALESCE(r->>'pilihan_c',''))), ('D', btrim(COALESCE(r->>'pilihan_d',''))),
          ('E', btrim(COALESCE(r->>'pilihan_e','')))) AS o(lbl, txt)
        WHERE txt <> '';
        imported := imported + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      failed := failed || jsonb_build_array(jsonb_build_object('row', i, 'message', SQLERRM));
    END;
  END LOOP;

  PERFORM cbt_audit('QUESTION_IMPORT', 'questions', NULL,
    jsonb_build_object('imported', imported, 'updated', updated, 'failed', jsonb_array_length(failed)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'imported', imported, 'updated', updated, 'failed', failed,
    'fail_count', jsonb_array_length(failed)));
END $$;

-- BANK SOAL: export CSV (termasuk kunci — HANYA superadmin)
-- PATCH AUDIT: VOLATILE (bukan STABLE) — fungsi ini menulis audit (cbt_audit);
-- PostgREST menjalankan fungsi STABLE dalam transaksi read-only sehingga
-- versi STABLE selalu gagal 405 "cannot execute INSERT in a read-only
-- transaction" di produksi.
CREATE OR REPLACE FUNCTION cbt_admin_questions_export()
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE g users; rows jsonb;
BEGIN
  g := cbt_guard_admin();
  IF g.id IS NULL THEN RETURN jsonb_build_object('ok',false,'status',403,'error','FORBIDDEN','message','Hanya Superadmin.'); END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'kode_soal', q.kode_soal, 'kategori', q.type, 'formasi', COALESCE(f.code,''),
      'pertanyaan', q.question_text,
      'pilihan_a', (SELECT o.option_text FROM question_options o WHERE o.question_id = q.id AND o.label='A'),
      'pilihan_b', (SELECT o.option_text FROM question_options o WHERE o.question_id = q.id AND o.label='B'),
      'pilihan_c', (SELECT o.option_text FROM question_options o WHERE o.question_id = q.id AND o.label='C'),
      'pilihan_d', (SELECT o.option_text FROM question_options o WHERE o.question_id = q.id AND o.label='D'),
      'pilihan_e', (SELECT o.option_text FROM question_options o WHERE o.question_id = q.id AND o.label='E'),
      'kunci_jawaban', q.correct_label, 'tingkat_kesulitan', q.difficulty,
      'pembahasan', COALESCE(q.explanation,''), 'status', CASE WHEN q.is_active THEN 'YA' ELSE 'TIDAK' END)
    ORDER BY q.type, f.code, q.created_at), '[]'::jsonb) INTO rows
  FROM questions q LEFT JOIN formations f ON f.id = q.formation_id
  WHERE q.deleted_at IS NULL;
  PERFORM cbt_audit('EXPORT_QUESTIONS', 'questions', NULL, jsonb_build_object('rows', COALESCE(jsonb_array_length(rows),0)));
  RETURN jsonb_build_object('ok', true, 'data', jsonb_build_object(
    'header', jsonb_build_array('kode_soal','kategori','formasi','pertanyaan','pilihan_a','pilihan_b',
      'pilihan_c','pilihan_d','pilihan_e','kunci_jawaban','tingkat_kesulitan','pembahasan','status'),
    'rows', rows));
END $$;
