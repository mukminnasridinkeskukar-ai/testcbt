# TEST-CBT SIREK — GitHub Pages + Supabase

Platform Computer Based Test resmi **Seleksi Tenaga Medis dan Tenaga Kesehatan Kabupaten Kutai Kartanegara (2026)**.

Arsitektur: **GitHub (repository) + GitHub Pages (hosting frontend statis) + Supabase (satu-satunya backend)**. Tidak ada Vercel, Cloudflare, Firebase, Neon, Railway, Render, ataupun kode server lain — seluruh logika bisnis, validasi, otorisasi, penilaian, dan penguncian ujian berada di database Supabase (fungsi `cbt_*` SECURITY DEFINER + Row Level Security), sehingga frontend statis pun tetap aman.

## Arsitektur

| Lapisan | Teknologi | Peran |
|---|---|---|
| Repository | GitHub | Satu-satunya sumber kode |
| Hosting frontend | **GitHub Pages** (statis) | HTML + CSS + JS — tanpa kode server |
| Transport | `assets/js/cbt-api.js` | Menerjemahkan pemanggilan UI → RPC Supabase (pengganti adaptor Vercel lama) |
| Backend | **Supabase PostgreSQL** | Seluruh logika: fungsi `cbt_*` (SECURITY DEFINER) + **RLS** |
| Autentikasi | **Supabase Auth** (GoTrue) | Login **EMAIL** (peserta) / username (panitia); password bcrypt milik GoTrue — persis isian Superadmin; sesi dikelola `supabase-js` (token disimpan oleh SDK di localStorage — mekanisme standar Supabase Auth agar sesi bertahan saat refresh; **tidak ada data aplikasi** di browser) |
| Penjadwal | **Supabase pg_cron** (di dalam database) | Finalisasi ujian kedaluwarsa tiap 1 menit — tanpa cron eksternal |

## Struktur

```
├── index.html              # Aplikasi (SPA)
├── 404.html                # Penangkal jalur tak dikenal (GitHub Pages)
├── .nojekyll               # Wajib: GitHub Pages menyajikan berkas apa adanya
├── assets/
│   ├── css/style.css       # Tema "Healthcare Government Premium" (navy/teal)
│   ├── images/             # Logo & favicon
│   └── js/
│       ├── config.js       # KONFIGURASI SATU-SATUNYA: Supabase URL + Anon Key
│       ├── vendor/supabase.umd.js  # supabase-js v2 (vendored — tanpa CDN)
│       ├── vendor/chart.umd.min.js # Chart.js (vendored — tanpa CDN)
│       ├── cbt-api.js      # Transport: endpoint UI → RPC Supabase + sesi GoTrue
│       └── app.js          # UI aplikasi (login, dashboard peserta, ruang ujian, panel superadmin)
├── supabase/
│   ├── 001_schema.sql      # Skema tabel (idempoten)
│   ├── 002_rls.sql         # RLS + GRANT/REVOKE + penguncian EXECUTE fungsi
│   ├── 003_rpc_core.sql    # Helper + sesi + mesin ujian (provisi akun EMAIL)
│   ├── 004_rpc_peserta.sql # Autosave/heartbeat/finish/hasil (lazy-finalisasi)
│   ├── 005_rpc_admin_people.sql  # Peserta (email+password login) + impor CSV MERGE + formasi
│   ├── 006_rpc_admin_bank.sql    # Akun admin + bank soal + impor/export
│   ├── 007_rpc_admin_ops.sql     # Paket, jadwal, hasil, dashboard, reset ujian + pemantauan cron
│   ├── 008_cron.sql        # pg_cron: finalisasi otomatis tiap 1 menit + kebersihan riwayat
│   ├── 009_exec_lock.sql   # Kunci EXECUTE fungsi internal
│   ├── 010_seed_superadmin.sql   # Akun superadmin awal (GANTI password!)
│   ├── 011_email_login_migration.sql # MIGRASI EMAIL-LOGIN + index (aman, tanpa hapus data)
│   ├── 020_seed_soal.sql   # Bank soal resmi 1.820 soal (20 umum + 100 × 18 formasi)
│   └── test/               # Pengujian end-to-end PostgreSQL lokal (PGlite)
└── tools/                  # Template CSV impor peserta & soal
```

## Deployment (GitHub Pages + Supabase)

### 1. Supabase — siapkan database

1. Buka proyek Supabase Anda (yang sudah ada) → **SQL Editor**.
2. Jalankan berurutan: `001` → `002` → `003` → `004` → `005` → `006` → `007` → `008` → `009` → `010` → `011` → `020`. Semua berkas idempoten (aman dijalankan ulang; data yang sudah ada tidak diubah). Berkas `009_exec_lock.sql` mengunci EXECUTE fungsi database; `011_email_login_migration.sql` memasang index email + memindahkan email login peserta lama ke email nyata (laporan tampil di output).
3. **WAJIB untuk ratusan peserta login serentak:** Dashboard → **Authentication → Rate Limits** → naikkan batas endpoint *Token (password grant)* mis. menjadi `1000` per menit (default 30/menit per IP akan menolak login serentak dari satu jaringan ujian dengan HTTP 429).
4. Catat dua nilai dari **Settings → API**:
   - **Project URL** — mis. `https://abcdxyz.supabase.co`
   - **anon public key** — kunci publik (Bukan service_role!)

### 2. Konfigurasi frontend

Edit `assets/js/config.js`:

```js
window.CBT_CONFIG = {
  SUPABASE_URL:      'https://abcdxyz.supabase.co',  // Project URL
  SUPABASE_ANON_KEY: 'eyJhbGciOi…',                  // anon public key
  AUTH_EMAIL_DOMAIN: 'cbt-sirek.kukar.id',
};
```

`SUPABASE_URL` dan `SUPABASE_ANON_KEY` bersifat publik — keamanan data ditegakkan RLS di database, bukan oleh kerahasiaan kunci ini. **Jangan pernah** menaruh service_role key di frontend.

### 3. GitHub — push + aktifkan Pages

1. Push seluruh isi folder ini ke repository (mis. `syafirahadeliaramadhani/TESTCBT`), branch `main`.
2. **Settings → Pages → Build and deployment → Source: Deploy from a branch** → Branch `main`, folder `/ (root)` → Save.
3. Aplikasi aktif di `https://<username>.github.io/<nama-repo>/`.
4. Routing memakai hash (`#/login`, `#/admin/…`, `#/peserta`) sehingga refresh tidak pernah 404; `.nojekyll` + `404.html` disertakan sebagai penangkal tambahan.

### 4. Verifikasi 2 menit

1. Buka aplikasi → halaman login tampil tanpa pesan diagnostik berarti koneksi Supabase sehat (diagnostik otomatis tampil di kartu login bila konfigurasi/database bermasalah).
2. Login `superadmin` (password awal di `010_seed_superadmin.sql` — segera ganti dari menu **Akun Superadmin**).
3. Buat/impor peserta dengan **email + password** → peserta login memakai email tsb, password persis isian Superadmin.
4. Verifikasi cron: menu **Monitoring CBT** → panel *Cron Finalisasi Otomatis* menampilkan job AKTIF + tombol jalankan manual.

## Keamanan inti

- Kunci jawaban **mustahil diakses** peserta: tabel kunci tidak diberi SELECT langsung (REVOKE) + RLS aktif; peserta hanya menerima soal tanpa kunci via RPC.
- **EXECUTE fungsi dikunci eksplisit** (SQL 002): fungsi internal (provisioning akun, finalisasi, snapshot, audit) tidak dapat dipanggil langsung dari klien; fungsi admin dijaga `cbt_guard_admin()` di dalam database.
- **Satu kali ujian**: ditegakkan CONSTRAINT + fungsi database (bukan JavaScript) — refresh, logout-login, perangkat lain, manipulasi URL → tetap `ALREADY_FINISHED`.
- Jawaban **terkunci permanen** setelah selesai; skor dihitung server; peserta tidak dapat mengubah waktu/status ujian (UPDATE langsung ditolak RLS).
- **Timer berbasis waktu server** (`cbt_server_time` + offset klien; sinkron tiap 2 menit).
- Finalisasi otomatis tahan gagal & idempoten (pg_cron 1 menit + lazy-finalisasi saat peserta/admin membuka halaman); semua hasil tercatat di `audit_logs`.
- Reset ujian hanya superadmin + alasan wajib → `audit_logs`.

## Pengujian

```bash
# 1) Suite SQL end-to-end lokal (88 asersi, tanpa kredensial apa pun):
cd supabase/test && npm i @electric-sql/pglite && node run-tests.mjs

# 2) Verifikasi kunci EXECUTE per peran (17 asersi):
cd supabase/test && node verify-exec-lock.mjs
```

## Ketentuan ujian (tidak berubah)

- 120 soal per peserta: **20 soal umum + 100 soal khusus formasi**.
- Nilai = `(benar_umum×wU + benar_khusus×wK) / (20×wU + 100×wK) × 100`.
- Timer server; jawaban tersimpan otomatis per pilihan (debounce 300 ms + retry backoff + outbox sessionStorage saat koneksi putus); koneksi kembali → sinkron ulang otomatis.
- Zona tampilan WITA (Asia/Makassar); database tersimpan UTC.
