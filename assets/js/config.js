// =====================================================================
// TEST-CBT SIREK :: assets/js/config.js — KONFIGURASI BACKEND
// ---------------------------------------------------------------------
// SATU-SATUNYA tempat konfigurasi backend. Berkas ini WAJIB diisi
// sebelum sistem digunakan.
//
//   SUPABASE_URL       : URL proyek Supabase (Dashboard → Settings → API
//                        → Project URL), contoh: https://abcdxyz.supabase.co
//   SUPABASE_ANON_KEY  : kunci anon / publishable (Dashboard → Settings
//                        → API → anon public). Kunci ini MEMANG DIRANCANG
//                        PUBLIK — keamanan data ditegakkan oleh Row Level
//                        Security (SQL 002) di sisi database, bukan oleh
//                        kerahasiaan kunci ini.
//
// LARANGAN MUTLAK: jangan menaruh service_role key di berkas ini atau
// di berkas frontend mana pun. Service role melewati seluruh RLS.
//
// AUTH_EMAIL_DOMAIN: domain email sintetis untuk pemetaan username →
// GoTrue (aturan yang sama dengan fungsi SQL cbt_auth_email).
// Username tanpa '@' dipetakan ke <username>@AUTH_EMAIL_DOMAIN.
// =====================================================================

window.CBT_CONFIG = {
  SUPABASE_URL:      'ISI-SUPABASE-URL-DISINI',
  SUPABASE_ANON_KEY: 'ISI-SUPABASE-ANON-KEY-DISINI',
  AUTH_EMAIL_DOMAIN: 'cbt-sirek.kukar.id',
};
