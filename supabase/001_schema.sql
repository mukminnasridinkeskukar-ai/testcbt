-- =====================================================================
-- TEST-CBT SIREK :: 001_schema.sql — SKEMA DATABASE SUPABASE (PostgreSQL)
-- ---------------------------------------------------------------------
-- Migrasi dari sistem Cloudflare Worker + Neon ke Supabase.
-- IDEMPOTEN: aman dijalankan berulang (Supabase SQL Editor / psql).
--
-- Perubahan dari skema lama:
--   * Tabel auth `users` LAMA (password_hash bcrypt + tabel `sessions`
--     + tabel `roles`) DIGANTI Supabase Auth (GoTrue). Tabel `users`
--     kini hanya PROFIL: id = auth.users.id (1:1), TANPA kolom password.
--   * Kolom baru `questions.kode_soal` (unik, boleh NULL) untuk dukung
--     impor CSV dengan kode soal (upsert anti-duplikat).
--   * Semua tabel lain (formations, participants, questions, dst.)
--     DIPERTAHANKAN identik dengan skema lama — data existing tidak
--     berubah bentuk.
-- Semua waktu: timestamptz UTC; zona tampilan WITA (Asia/Makassar).
-- =====================================================================

-- pgcrypto untuk bcrypt saat provisioning akun (tersedia di Supabase)
CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- util updated_at
CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;

-- ---------------------------------------------------------------------
-- users — PROFIL akun (kredensial dikelola Supabase Auth di auth.users)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS users (
  id            uuid PRIMARY KEY,          -- = auth.users.id (1:1)
  username      varchar(64) NOT NULL,
  role          varchar(20) NOT NULL CHECK (role IN ('SUPERADMIN', 'PESERTA')),
  full_name     varchar(150),
  email         varchar(150),
  is_active     boolean     NOT NULL DEFAULT true,
  last_login_at timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  deleted_at    timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS users_username_uidx ON users (lower(username)) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS users_role_idx ON users (role);

-- ---------------------------------------------------------------------
-- formations / participants / question_*  — identik dengan skema lama
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS formations (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code        varchar(30)  NOT NULL UNIQUE,
  name        varchar(150) NOT NULL,
  category    varchar(20)  NOT NULL DEFAULT 'KESEHATAN'
              CHECK (category IN ('MEDIS', 'KESEHATAN')),
  description varchar(300),
  is_active   boolean      NOT NULL DEFAULT true,
  created_at  timestamptz  NOT NULL DEFAULT now(),
  updated_at  timestamptz  NOT NULL DEFAULT now(),
  deleted_at  timestamptz
);
CREATE INDEX IF NOT EXISTS formations_active_idx ON formations (is_active) WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS participants (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id            uuid         NOT NULL UNIQUE REFERENCES users(id),
  participant_code   varchar(40)  NOT NULL UNIQUE,
  nik                varchar(16)  NOT NULL UNIQUE CHECK (nik ~ '^[0-9]{16}$'),
  full_name          varchar(150) NOT NULL,
  birth_place        varchar(100),
  birth_date         date,
  gender             varchar(1)   CHECK (gender IN ('L', 'P')),
  profession         varchar(100),
  formation_id       uuid         REFERENCES formations(id),
  unit_name          varchar(150),
  phone              varchar(25),
  email              varchar(150),
  photo_data         text,
  status             varchar(15)  NOT NULL DEFAULT 'AKTIF'
                     CHECK (status IN ('AKTIF', 'NONAKTIF')),
  created_at         timestamptz  NOT NULL DEFAULT now(),
  updated_at         timestamptz  NOT NULL DEFAULT now(),
  deleted_at         timestamptz
);
CREATE INDEX IF NOT EXISTS participants_formation_idx ON participants (formation_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS participants_name_idx ON participants (lower(full_name)) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS participants_status_idx ON participants (status) WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS question_categories (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name         varchar(150) NOT NULL,
  type         varchar(10)  NOT NULL CHECK (type IN ('UMUM', 'KHUSUS')),
  formation_id uuid REFERENCES formations(id),
  description  varchar(300),
  is_active    boolean      NOT NULL DEFAULT true,
  created_at   timestamptz  NOT NULL DEFAULT now(),
  updated_at   timestamptz  NOT NULL DEFAULT now(),
  deleted_at   timestamptz,
  CONSTRAINT qcat_khusus_needs_formation CHECK (type = 'UMUM' OR formation_id IS NOT NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS qcat_formation_uidx ON question_categories (formation_id)
  WHERE type = 'KHUSUS' AND deleted_at IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS qcat_umum_uidx ON question_categories (type)
  WHERE type = 'UMUM' AND deleted_at IS NULL;

INSERT INTO question_categories (name, type, description)
SELECT 'Soal Umum', 'UMUM', 'Kategori soal umum untuk seluruh peserta'
WHERE NOT EXISTS (SELECT 1 FROM question_categories WHERE type = 'UMUM' AND deleted_at IS NULL);

CREATE TABLE IF NOT EXISTS questions (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category_id    uuid         NOT NULL REFERENCES question_categories(id),
  type           varchar(10)  NOT NULL CHECK (type IN ('UMUM', 'KHUSUS')),
  formation_id   uuid         REFERENCES formations(id),
  kode_soal      varchar(40)  UNIQUE,                 -- BARU: kode unik untuk impor CSV
  question_text  text         NOT NULL,
  question_image text,
  difficulty     varchar(10)  NOT NULL DEFAULT 'SEDANG'
                 CHECK (difficulty IN ('MUDAH', 'SEDANG', 'SULIT')),
  correct_label  varchar(1)   NOT NULL CHECK (correct_label IN ('A','B','C','D','E')),
  explanation    text,
  is_active      boolean      NOT NULL DEFAULT true,
  created_by     uuid         REFERENCES users(id),
  created_at     timestamptz  NOT NULL DEFAULT now(),
  updated_at     timestamptz  NOT NULL DEFAULT now(),
  deleted_at     timestamptz,
  CONSTRAINT q_khusus_needs_formation CHECK (type = 'UMUM' OR formation_id IS NOT NULL)
);
-- Tabel lama sudah ada? tambahkan kolom baru secara idempotent (migrasi dari Neon):
ALTER TABLE questions ADD COLUMN IF NOT EXISTS kode_soal varchar(40);
CREATE UNIQUE INDEX IF NOT EXISTS questions_kode_uidx ON questions (kode_soal) WHERE kode_soal IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS questions_bank_idx ON questions (type, formation_id, is_active) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS questions_category_idx ON questions (category_id) WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS question_options (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  question_id  uuid NOT NULL REFERENCES questions(id) ON DELETE CASCADE,
  label        varchar(1) NOT NULL CHECK (label IN ('A','B','C','D','E')),
  option_text  text       NOT NULL,
  option_image text,
  sort_order   int        NOT NULL DEFAULT 0,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (question_id, label)
);
CREATE INDEX IF NOT EXISTS question_options_q_idx ON question_options (question_id);

-- ---------------------------------------------------------------------
-- exam_settings — pengaturan global (identik)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS exam_settings (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  setting_key   varchar(60) NOT NULL UNIQUE,
  setting_value jsonb       NOT NULL,
  description   varchar(200),
  updated_by    uuid        REFERENCES users(id),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

INSERT INTO exam_settings (setting_key, setting_value, description) VALUES
  ('scoring_mode',                    '"SIMPLE"', 'Mode penilaian: SIMPLE atau WEIGHTED'),
  ('weight_general',                  '1',        'Bobot soal umum (mode WEIGHTED)'),
  ('weight_specific',                 '1',        'Bobot soal khusus (mode WEIGHTED)'),
  ('default_is_random_questions',     'true',     'Urutan soal diacak (default jadwal)'),
  ('default_allow_back_navigation',   'true',     'Peserta boleh kembali ke soal sebelumnya'),
  ('default_allow_mark_review',       'true',     'Peserta boleh menandai soal untuk ditinjau'),
  ('default_show_score_to_participant','false',   'Nilai ditampilkan ke peserta setelah ujian'),
  ('default_show_passing_status',     'false',    'Status kelulusan ditampilkan ke peserta'),
  ('passing_score',                   'null',     'Nilai ambang lulus (null = tidak ditetapkan)'),
  ('exam_period_open',                'true',     'Periode ujian dibuka (saklar global)')
ON CONFLICT (setting_key) DO NOTHING;

-- ---------------------------------------------------------------------
-- exam_schedules / schedule_participants / packages  — identik
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS exam_schedules (
  id                          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  title                       varchar(200) NOT NULL,
  description                 text,
  exam_date                   date         NOT NULL,
  start_at                    timestamptz  NOT NULL,
  end_at                      timestamptz  NOT NULL,
  duration_minutes            int          NOT NULL CHECK (duration_minutes BETWEEN 1 AND 600),
  formation_id                uuid         REFERENCES formations(id),
  status                      varchar(12)  NOT NULL DEFAULT 'DRAFT'
                              CHECK (status IN ('DRAFT','AKTIF','DIBATALKAN','SELESAI')),
  cancel_reason               text,
  is_random_questions         boolean,
  allow_back_navigation       boolean,
  allow_mark_review           boolean,
  show_score_to_participant   boolean,
  show_passing_status         boolean,
  created_by                  uuid         REFERENCES users(id),
  created_at                  timestamptz  NOT NULL DEFAULT now(),
  updated_at                  timestamptz  NOT NULL DEFAULT now(),
  deleted_at                  timestamptz,
  CONSTRAINT sched_window CHECK (end_at > start_at)
);
CREATE INDEX IF NOT EXISTS schedules_status_idx ON exam_schedules (status) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS schedules_start_idx  ON exam_schedules (start_at);

CREATE TABLE IF NOT EXISTS schedule_participants (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  schedule_id    uuid NOT NULL REFERENCES exam_schedules(id) ON DELETE CASCADE,
  participant_id uuid NOT NULL REFERENCES participants(id),
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (schedule_id, participant_id)
);
CREATE INDEX IF NOT EXISTS sched_participant_idx ON schedule_participants (participant_id);

CREATE TABLE IF NOT EXISTS question_packages (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_id  uuid        NOT NULL UNIQUE REFERENCES participants(id),
  formation_id    uuid        REFERENCES formations(id),
  name            varchar(200),
  status          varchar(10) NOT NULL DEFAULT 'DRAFT'
                  CHECK (status IN ('DRAFT','AKTIF','TERKUNCI')),
  general_count   int NOT NULL DEFAULT 0,
  specific_count  int NOT NULL DEFAULT 0,
  locked_at       timestamptz,
  created_by      uuid        REFERENCES users(id),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  deleted_at      timestamptz
);

CREATE TABLE IF NOT EXISTS package_questions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  package_id  uuid NOT NULL REFERENCES question_packages(id) ON DELETE CASCADE,
  question_id uuid NOT NULL REFERENCES questions(id),
  sort_order  int  NOT NULL DEFAULT 0,
  UNIQUE (package_id, question_id)
);
CREATE INDEX IF NOT EXISTS package_questions_pkg_idx ON package_questions (package_id);

-- ---------------------------------------------------------------------
-- participant_exams / exam_sessions / snapshot / jawaban / hasil
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS participant_exams (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_id  uuid NOT NULL REFERENCES participants(id),
  schedule_id     uuid NOT NULL REFERENCES exam_schedules(id),
  package_id      uuid REFERENCES question_packages(id),
  status          varchar(12) NOT NULL DEFAULT 'TERJADWAL'
                  CHECK (status IN ('TERJADWAL','BERLANGSUNG','SELESAI','WAKTU_HABIS','DIBATALKAN')),
  started_at      timestamptz,
  deadline_at     timestamptz,
  finished_at     timestamptz,
  finalize_reason varchar(12) CHECK (finalize_reason IN ('PESERTA','WAKTU_HABIS','ADMIN')),
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (participant_id, schedule_id)
);
CREATE INDEX IF NOT EXISTS participant_exams_status_idx ON participant_exams (status);
CREATE INDEX IF NOT EXISTS participant_exams_deadline_idx ON participant_exams (deadline_at)
  WHERE status = 'BERLANGSUNG';

CREATE TABLE IF NOT EXISTS exam_sessions (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_exam_id uuid NOT NULL REFERENCES participant_exams(id) ON DELETE CASCADE,
  started_at          timestamptz NOT NULL DEFAULT now(),
  last_seen_at        timestamptz NOT NULL DEFAULT now(),
  ended_at            timestamptz,
  ended_reason        varchar(20),
  ip_address          varchar(60),
  user_agent          varchar(300)
);
CREATE INDEX IF NOT EXISTS exam_sessions_pexam_idx ON exam_sessions (participant_exam_id);

CREATE TABLE IF NOT EXISTS participant_exam_questions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_exam_id uuid NOT NULL REFERENCES participant_exams(id) ON DELETE CASCADE,
  question_id     uuid        REFERENCES questions(id),
  no              int         NOT NULL,
  question_type   varchar(10) NOT NULL CHECK (question_type IN ('UMUM','KHUSUS')),
  question_text   text        NOT NULL,
  question_image  text,
  options         jsonb       NOT NULL,
  correct_label   varchar(1)  NOT NULL CHECK (correct_label IN ('A','B','C','D','E')),
  difficulty      varchar(10),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (participant_exam_id, question_id),
  UNIQUE (participant_exam_id, no)
);
CREATE INDEX IF NOT EXISTS pexam_questions_exam_idx ON participant_exam_questions (participant_exam_id, no);

CREATE TABLE IF NOT EXISTS participant_answers (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_exam_id uuid NOT NULL REFERENCES participant_exams(id) ON DELETE CASCADE,
  exam_question_id    uuid NOT NULL REFERENCES participant_exam_questions(id) ON DELETE CASCADE,
  selected_label      varchar(1) CHECK (selected_label IN ('A','B','C','D','E') OR selected_label IS NULL),
  is_marked           boolean    NOT NULL DEFAULT false,
  is_confirmed        boolean    NOT NULL DEFAULT false,
  answered_at         timestamptz,
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (participant_exam_id, exam_question_id)
);
CREATE INDEX IF NOT EXISTS participant_answers_exam_idx ON participant_answers (participant_exam_id);

CREATE TABLE IF NOT EXISTS exam_results (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  participant_exam_id uuid NOT NULL UNIQUE REFERENCES participant_exams(id) ON DELETE CASCADE,
  total_questions     int NOT NULL,
  correct_count       int NOT NULL DEFAULT 0,
  wrong_count         int NOT NULL DEFAULT 0,
  unanswered_count    int NOT NULL DEFAULT 0,
  marked_count        int NOT NULL DEFAULT 0,
  correct_general     int NOT NULL DEFAULT 0,
  correct_specific    int NOT NULL DEFAULT 0,
  score_general       numeric(6,2),
  score_specific      numeric(6,2),
  final_score         numeric(6,2) NOT NULL,
  scoring_mode        varchar(20)  NOT NULL DEFAULT 'SIMPLE',
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- audit_logs — jejak audit (identik + kolom actor utk reset ujian)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS audit_logs (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        uuid REFERENCES users(id) ON DELETE SET NULL,
  participant_id uuid REFERENCES participants(id) ON DELETE SET NULL,
  action         varchar(60) NOT NULL,
  entity_type    varchar(40),
  entity_id      uuid,
  detail         jsonb NOT NULL DEFAULT '{}',
  ip_address     varchar(60),
  user_agent     varchar(300),
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS audit_logs_created_idx ON audit_logs (created_at DESC);
CREATE INDEX IF NOT EXISTS audit_logs_action_idx  ON audit_logs (action);
CREATE INDEX IF NOT EXISTS audit_logs_user_idx    ON audit_logs (user_id);

-- ---------------------------------------------------------------------
-- Trigger updated_at untuk semua tabel utama
-- ---------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'users','formations','participants','question_categories','questions',
    'question_options','exam_settings','exam_schedules','question_packages',
    'participant_exams','exam_results'
  ] LOOP
    IF EXISTS (SELECT 1 FROM information_schema.tables
               WHERE table_schema = 'public' AND table_name = t) THEN
      EXECUTE format('DROP TRIGGER IF EXISTS trg_%s_updated_at ON %I', t, t);
      EXECUTE format('CREATE TRIGGER trg_%s_updated_at BEFORE UPDATE ON %I FOR EACH ROW EXECUTE FUNCTION set_updated_at();', t, t);
    END IF;
  END LOOP;
END
$$;
