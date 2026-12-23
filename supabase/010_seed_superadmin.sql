-- =====================================================================
-- TEST-CBT SIREK :: 010_seed_superadmin.sql — AKUN SUPERADMIN AWAL
-- ---------------------------------------------------------------------
-- Idempoten: aman dijalankan berulang; akun yang sudah ada TIDAK
-- ditimpa passwordnya.
--
-- PENTING:
--   * GANTI password awal di baris bertanda GANTI sebelum menjalankan,
--     ATAU login lalu ganti password dari menu Akun Superadmin.
--   * REVISI EMAIL-LOGIN: password peserta TIDAK ADA yang otomatis —
--     setiap password peserta ditetapkan sendiri oleh Superadmin saat
--     membuat/impor akun (persis isian, tanpa perubahan).
-- =====================================================================

-- Akun superadmin pertama
-- [PATCH 42725]: panggil dengan 5 argumen EKSPLISIT + cast ::text.
-- Bila database masih memuat overload legacy 4-argumen dari SQL lama,
-- panggilan 4 argumen menjadi ambigu (ERROR 42725 "is not unique");
-- panggilan 5 argumen selalu menunjuk signature kanonik secara unik.
SELECT cbt_provision_auth_user('superadmin'::text, 'CBTSIREK2026##'::text,
                               'SUPERADMIN'::text, 'Superadmin Utama'::text, NULL::text);

INSERT INTO users (id, username, role, full_name, email, is_active)
SELECT id, 'superadmin', 'SUPERADMIN', 'Superadmin Utama', NULL, true
FROM auth.users WHERE lower(email) = cbt_auth_email('superadmin')
ON CONFLICT (id) DO NOTHING;

-- Verifikasi: harus mengembalikan 1 baris superadmin aktif
SELECT u.username, u.role, u.is_active, u.full_name
FROM users u WHERE u.role = 'SUPERADMIN' AND u.deleted_at IS NULL;
