-- =====================================================================
-- TEST-CBT SIREK :: supabase/test/stub_auth.sql
-- STUB KHUSUS PENGUJIAN LOKAL (PGlite) — TIDAK dijalankan di Supabase.
-- Meniru subset skema auth GoTrue (auth.users, auth.identities,
-- auth.refresh_tokens) + auth.uid() berbasis setting sesi + stub
-- pgcrypto (crypt/gen_salt). Di Supabase asli, semua ini sudah ada.
-- Identitas pemanggil diatur via: SET cbt.uid = '<uuid>'
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS auth;

CREATE TABLE IF NOT EXISTS auth.users (
  instance_id           uuid,
  id                    uuid PRIMARY KEY,
  aud                   varchar(255),
  role                  text,
  email                 text UNIQUE,
  encrypted_password    text,
  email_confirmed_at    timestamptz,
  raw_app_meta_data     jsonb,
  raw_user_meta_data    jsonb,
  created_at            timestamptz DEFAULT now(),
  updated_at            timestamptz DEFAULT now(),
  confirmation_token    text DEFAULT '',
  recovery_token        text DEFAULT '',
  email_change_token_new text DEFAULT '',
  email_change          varchar(255) DEFAULT ''
);

-- Skema GoTrue ASLI (hosted Supabase): identities.id VARCHAR, dan
-- refresh_tokens.user_id VARCHAR (tanpa FK — tipe tak sepadan dgn uuid).
CREATE TABLE IF NOT EXISTS auth.identities (
  id            varchar PRIMARY KEY,
  user_id       uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  provider_id   text NOT NULL,
  provider      text NOT NULL,
  identity_data jsonb NOT NULL,
  last_sign_in_at timestamptz,
  created_at    timestamptz DEFAULT now(),
  updated_at    timestamptz DEFAULT now()
);

CREATE TABLE IF NOT EXISTS auth.refresh_tokens (
  id        bigserial PRIMARY KEY,
  user_id   varchar,
  token     text,
  revoked   boolean DEFAULT false,
  created_at timestamptz DEFAULT now()
);

CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid
LANGUAGE plpgsql STABLE AS $$
DECLARE v text := current_setting('cbt.uid', true);
BEGIN
  IF v IS NULL OR v = '' THEN RETURN NULL; END IF;
  RETURN v::uuid;
EXCEPTION WHEN OTHERS THEN RETURN NULL;
END $$;

-- Stub pgcrypto (hanya lokal; Supabase memakai bcrypt asli)
CREATE OR REPLACE FUNCTION crypt(pw text, salt text) RETURNS text
LANGUAGE sql IMMUTABLE AS $crypt$ SELECT 'stub$' || md5(coalesce(pw,'')) $crypt$;
CREATE OR REPLACE FUNCTION gen_salt(type text, iter int DEFAULT 10) RETURNS text
LANGUAGE sql IMMUTABLE AS $gsalt$ SELECT 'stub' || iter::text $gsalt$;

-- Peran pengujian
DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
END $roles$;
GRANT authenticated TO postgres;
GRANT anon TO postgres;
GRANT USAGE ON SCHEMA public TO authenticated, anon;
