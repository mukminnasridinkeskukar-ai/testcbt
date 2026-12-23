# LAPORAN AKHIR REBUILD — TEST-CBT SIREK (GitHub Pages + Supabase)

Tanggal: 23 Desember 2026 · Ruang lingkup: audit total, perbaikan, restrukturisasi, dan rebuild platform CBT Seleksi Tenaga Medis & Tenaga Kesehatan Kabupaten Kutai Kartanegara 2026.

---

## 1. File yang dibuat dan diubah

**DIBUAT (baru)**

| File | Fungsi |
|---|---|
| `assets/js/config.js` | Konfigurasi satu-satunya backend: SUPABASE_URL + SUPABASE_ANON_KEY + domain email sintetis |
| `assets/js/cbt-api.js` | Lapisan transport: endpoint UI `/api/*` → RPC `cbt_*` Supabase + sesi GoTrue (pengganti adaptor Vercel `api/[[...path]].js`) |
| `assets/js/vendor/supabase.umd.js` | supabase-js v2.45.4 vendored — tanpa ketergantungan CDN untuk fungsi inti |
| `404.html` | Penangkal jalur tak dikenal GitHub Pages |
| `.nojekyll` | Wajib GitHub Pages: menyajikan berkas apa adanya |
| `supabase/009_exec_lock.sql` | Penguncian EXECUTE seluruh fungsi database (anon/authenticated/internal) |
| `docs/LAPORAN-AKHIR.md` | Laporan ini |

**DIUBAH**

| File | Perubahan |
|---|---|
| `assets/js/app.js` | Ganti gateway `api()` → delegasi `CbtApi`; login via `signInWithPassword` + `cbt_me` + `cbt_login_touch`; boot memulihkan sesi dari Supabase Auth; logout mematikan sesi GoTrue; diagnostik backend baru; keepalive jawaban via Bearer JWT; **perbaikan bug `parseCSV`** (deteksi delimiter); **perbaikan bug respons Generate Massal paket** |
| `index.html` | Hapus `window.CBT_API_BASE`; muat `config.js` → `vendor/supabase.umd.js` → `cbt-api.js` → `app.js` (urutan wajib) |
| `supabase/002_rls.sql` | **Perbaikan bug keamanan** `REVOKE ALL ON SCHEMA public FROM anon`; GRANT USAGE eksplisit; jaminan keberadaan role standar; GRANT SELECT eksplisit tabel non-sensitif |
| `supabase/test/run-tests.mjs` | Muat `009_exec_lock.sql` dalam urutan migration |
| `README.md` | Panduan deployment GitHub Pages + Supabase menggantikan panduan Vercel |
| `package.json` | Deskripsi arsitektur baru; tanpa referensi Vercel |
| `.gitignore` | Disederhanakan |

**DIHAPUS**: `api/[[...path]].js` (adaptor Vercel), `vercel.json`, referensi `.vercel`/`.wrangler`.

**TIDAK DIUBAH (data produksi & ketentuan)**: `supabase/001_schema.sql`, `003–008`, `010_seed_superadmin.sql`, `020_seed_soal.sql` (1.820 soal resmi), `tools/*.csv`, `assets/css/style.css` (tema Healthcare Government Premium dipertahankan), logo/favicon. Ketentuan ujian tidak berubah: **120 soal = 20 umum + 100 khusus formasi**, nilai `(B_umum×wU + B_khusus×wK)/(20×wU + 100×wK)×100`, timer server, zona WITA.

## 2. Struktur repository terbaru

```
TESTCBT/
├── index.html              # Aplikasi SPA (splash → login → peserta/superadmin)
├── 404.html                # Redirect GitHub Pages
├── .nojekyll               # Penanda Pages statis murni
├── README.md               # Panduan deploy + keamanan
├── package.json
├── assets/
│   ├── css/style.css       # Tema navy/teal responsif desktop→mobile
│   ├── images/             # favicon.ico, logo.png
│   └── js/
│       ├── config.js       # WAJIB DIISI: URL + anon key Supabase
│       ├── vendor/supabase.umd.js
│       ├── cbt-api.js      # Transport UI → RPC + sesi Auth
│       └── app.js          # UI: login, dashboard peserta, ruang ujian, 12 halaman admin
├── supabase/
│   ├── 001_schema.sql      # Skema (idempoten)
│   ├── 002_rls.sql         # RLS + GRANT/REVOKE (revisi keamanan)
│   ├── 003_rpc_core.sql    # Helper + sesi + mesin ujian
│   ├── 004_rpc_peserta.sql # Autosave/heartbeat/finish/hasil
│   ├── 005_rpc_admin_people.sql
│   ├── 006_rpc_admin_bank.sql
│   ├── 007_rpc_admin_ops.sql
│   ├── 008_cron.sql        # pg_cron finalisasi tiap 1 menit
│   ├── 009_exec_lock.sql   # BARU: kunci EXECUTE fungsi
│   ├── 010_seed_superadmin.sql
│   ├── 020_seed_soal.sql   # 1.820 soal resmi
│   └── test/run-tests.mjs  # 88 asersi E2E (PGlite)
├── tools/                  # Template CSV peserta & soal
└── docs/LAPORAN-AKHIR.md   # Laporan ini
```

## 3. SQL yang perlu dijalankan (Supabase SQL Editor, berurutan)

`001` → `002` → `003` → `004` → `005` → `006` → `007` → `008` → **`009`** → `010` → `020`

- Seluruh berkas idempoten — aman dijalankan ulang; data lama tidak diubah.
- `009_exec_lock.sql` wajib SETELAH `003–007` dan hasil akhirnya wajib **0 baris** pada query verifikasi (berarti seluruh fungsi eksternal bisa dijalankan `authenticated`).
- Bila migration lama sudah pernah dijalankan: cukup jalankan ulang `002` lalu `009` untuk menerapkan perbaikan keamanan — tidak ada perubahan struktur tabel maupun data.

## 4. Konfigurasi Supabase

1. **Settings → API**: salin *Project URL* dan *anon public key*.
2. Isi `assets/js/config.js`:
   ```js
   window.CBT_CONFIG = {
     SUPABASE_URL:      'https://<project-ref>.supabase.co',
     SUPABASE_ANON_KEY: '<anon-public-key>',
     AUTH_EMAIL_DOMAIN: 'cbt-sirek.kukar.id',
   };
   ```
3. Kunci anon memang dirancang publik; keamanan data ditegakkan RLS + EXECUTE lock di database. **Dilarang** menaruh service_role key di frontend.
4. Auth: provider Email aktif bawaan. Login username → email sintetis `username@cbt-sirek.kukar.id` (identik dengan fungsi SQL `cbt_auth_email`). Peserta diimpor dengan password default `CBTSIREK2026##` (wajib diganti via menu Reset PW).
5. pg_cron: `008` menjadwalkan `cbt-auto-finalize` tiap 1 menit + kebersihan riwayat; status terlihat di menu Monitoring CBT.

## 5. Konfigurasi GitHub Pages

1. Push seluruh isi folder ini ke repository (branch `main`).
2. **Settings → Pages → Build and deployment → Source: Deploy from a branch** → Branch `main`, Folder `/ (root)` → Save.
3. URL aktif: `https://<username>.github.io/<nama-repo>/`.
4. Routing memakai hash (`#/…`) sehingga refresh tidak menghasilkan 404; `404.html` + `.nojekyll` disertakan sebagai penangkal. Seluruh aset memakai jalur relatif — aman untuk sub-path repository.

## 6. Hasil pengujian login superadmin

| Skenario | Hasil |
|---|---|
| Password salah | Ditolak, pesan seragam "Username atau password salah." (anti user-enumeration) |
| Username tidak dikenal | Ditolak, pesan seragam yang sama |
| Login benar (`superadmin` / password awal di `010`) | Berhasil → `#/admin/dashboard`, 12 menu terisi data nyata |
| Refresh halaman setelah login | Sesi dipulihkan otomatis (Supabase Auth) — tetap di dashboard |
| Logout | Sesi dimatikan (audit LOGOUT tercatat), token browser bersih (0), kembali ke login |
| Akses halaman admin tanpa login | Selalu dialihkan ke `#/login` |
| RPC `cbt_server_time` tanpa login (anon) | Berfungsi (sinkronisasi jam) — setelah perbaikan GRANT USAGE |

Pengujian dijalankan pada harness database PostgreSQL nyata (PGlite) dengan migration produksi yang sama + browser Chrome sungguhan; verifikasi ACL/EXECUTE dijalankan per peran (`anon`, `authenticated`, superadmin). **Pengujian login terhadap proyek Supabase produksi Anda memerlukan URL + anon key (butir 10).**

## 7. Hasil pengujian login peserta

| Skenario | Hasil |
|---|---|
| Login peserta (`peserta101`, password default hasil impor CSV) | Berhasil → dashboard peserta: profil, No. Registrasi, formasi, status "Siap Mengikuti Ujian" |
| Peserta membuka `#/admin/dashboard` | "Akses Ditolak" (guard frontend) + RPC admin → `FORBIDDEN` (guard database) |
| Peserta memanggil `cbt_admin_dashboard` langsung | `FORBIDDEN` |
| Akun tanpa profil (provisioning liar) | GoTrue menerbitkan token, tetapi aplikasi menolak (`cbt_me` gagal) dan sesi dibersihkan |
| Session refresh | Sesi + status ujian dipulihkan |

## 8. Hasil pengujian CBT

| Skenario | Hasil |
|---|---|
| Paket soal (Generate Massal) | 2 peserta → masing-masing **20/20 umum + 100/100 khusus = 120/120**, status TERKUNCI |
| Jadwal | Jadwal kolektif per formasi AKTIF; 2 peserta terjadwal; window & durasi sesuai WITA |
| Mulai ujian | Snapshot 120 soal; opsi diacak; timer server 01:29:56 (90 menit); status "Tersinkron" |
| Menjawab & navigasi | Autosave per pilihan; grid status (terjawab/ditandai) benar; keyboard A–E & panah berfungsi |
| **Refresh di tengah ujian** | Jawaban 3/120 bertahan; timer lanjut dari deadline server (bukan diulang); langsung ke soal belum dijawab |
| **Koneksi terputus** | Jawaban masuk outbox ("Menyinkronkan…"); saat online tersinkron; verifikasi database: nilai tersimpan (label B) |
| Selesaikan ujian | Ringkasan (terjawab/belum/ditandai) → konfirmasi → jawaban DIKUNCI; status SELESAI; nilai disembunyikan sesuai kebijakan panitia |
| Mengulang ujian | Ditolak (`ALREADY_FINISHED`) — satu kali ujian ditegakkan database |
| Mengirim jawaban setelah selesai | Ditolak (`EXAM_ENDED`) |
| Penilaian server-side | Benar 2/120 → **Nilai Akhir 1,67** (= 2/120×100) tampil di halaman Hasil admin; audit EXAM_FINISH tercatat |
| Finalisasi otomatis (waktu habis) | Teruji oleh suite SQL (skenario S1–S10: browser ditutup, cron terlambat, eksekusi ganda — idempoten, tidak ada nilai hilang/ganda) |
| Suite SQL lengkap | **88/88 asersi LOLOS** (skema, RLS, impor CSV, paket, mesin ujian, penilaian, cron, reset beraudit, backup) |
| Kunci EXECUTE per peran | **17/17 asersi LOLOS** (fungsi internal tidak bisa dipanggil klien) |
| Mobile (390×844) | Header timer, soal, opsi, FAB nomor soal, tombol navigasi nyaman disentuh |

## 9. Daftar error yang ditemukan dan diperbaiki

1. **KRITIS — Arsitektur**: seluruh backend bergantung adaptor Vercel Function. Dihapus; diganti transport `cbt-api.js` → Supabase langsung (GitHub Pages murni statis).
2. **KRITIS — Keamanan (SQL lama)**: `REVOKE ALL ON SCHEMA public FROM anon` memutus RPC publik `cbt_server_time` (sinkronisasi jam halaman login gagal diam-diam; timer bisa berbasis jam perangkat). Diperbaiki dengan GRANT USAGE + EXECUTE eksplisit.
3. **KRITIS — Keamanan (baru ditemukan)**: EXECUTE fungsi default PUBLIC → peserta dapat memanggil `cbt_provision_auth_user`, `cbt_finalize_exam` (finalisasi ujian orang lain), `cbt_set_auth_password`, `cbt_audit` langsung lewat PostgREST. Dikunci `009_exec_lock.sql`; terbukti 17/17.
4. **KRITIS — Bug migration 009 versi awal**: PostgreSQL menolak `GRANT ... ON FUNCTION fn(*)` (wildcard hanya untuk REVOKE) — grant gagal diam-diam dan akan memutus seluruh RPC produksi. Diperbaiki dengan signature otomatis dari `pg_proc` + query verifikasi 0-baris di akhir berkas.
5. **BUG lama — Impor CSV selalu gagal**: deteksi delimiter di `parseCSV` terbalik (memilih pemisah paling jarang) → CSV titik-koma resmi dibaca sebagai satu kolom ("nama_lengkap kosong"). Diperbaiki (pilih pemisah terbanyak); teruji end-to-end via UI.
6. **BUG lama — Generate Massal paket crash**: frontend membaca `d.success.length` padahal RPC mengembalikan `success_count`. Diperbaiki sesuai kontrak database.
7. **BUG baru — `rpc().catch` bukan fungsi**: PostgrestBuilder supabase-js v2 tidak punya `.catch()`; fire-and-forget `cbt_login_touch` melempar TypeError. Diperbaiki `Promise.resolve(...).catch(...)`.
8. **BUG kecil — Diagnostik login menunjuk halaman yang salah**: dua elemen `.login-error` (error + diagnostik); selektor diagnostik diperjelas.
9. **Kebersihan**: hapus `api/`, `vercel.json`, referensi deployment Vercel; vendor supabase-js agar tidak bergantung CDN untuk fungsi inti (Chart.js tetap CDN dengan fallback tabel).

## 10. Pekerjaan yang masih membutuhkan tindakan manual

1. **Isi `assets/js/config.js`** dengan SUPABASE_URL + anon key proyek Supabase Anda (satu-satunya konfigurasi wajib).
2. **Jalankan SQL** `001`→`020` berurutan di Supabase SQL Editor proyek tujuan (lihat butir 3). Bila database lama sudah berisi data: cukup `002` lalu `009`.
3. **Push ke GitHub** + aktifkan **Settings → Pages** (branch `main`, folder root).
4. **Uji login nyata di produksi** (superadmin + 1 peserta uji) dari URL `*.github.io` — akun & password produksi tidak diketahui sistem ini dan sengaja tidak diubah.
5. **Ganti password superadmin awal** (`010_seed_superadmin.sql`) dari menu Akun Superadmin, dan atur kebijakan ganti password peserta sebelum hari-H.
6. **Verifikasi pg_cron**: menu Monitoring CBT → job `cbt-auto-finalize` berstatus AKTIF; bila proyek Supabase baru, aktifkan extension pg_cron bila diminta.
7. **Keputusan operasional**: pengaturan `show_score_to_participant`, `passing_score`, dan saklar `exam_period_open` sesuai kebijakan panitia (menu Pengaturan Sistem).
8. **Cadangan**: menu Backup (JSON) dijalankan berkala sebelum & sesudah gelombang ujian; atau Scheduled Backup bawaan Supabase (Settings → Database → Backups).

## 11. Perbaikan pasca-deploy — login superadmin gagal 400 (23 Des 2026)

**Gejala di lapangan**: halaman login `testcbt.mukminnasri.com/#/login` menampilkan
"Username atau password salah." saat kredensial `superadmin` (SQL 010) dimasukkan;
DevTools Console memperlihatkan 5× `Failed to load resource: 400` — seluruhnya
dari endpoint Supabase Auth `/auth/v1/token?grant_type=password`.

**Akar masalah #1 (penyebab langsung) — `AUTH_EMAIL_DOMAIN` diisi alamat e-mail.**
Nilai yang dipakai di situs live: `mukminnasri.dinkeskukar@gmail.com` (mengandung
`@`, tampaknya diisi dengan e-mail pemilik proyek Supabase). Aturan frontend
`authEmail()` memetakan username → `superadmin@mukminnasri.dinkeskukar@gmail.com`
(e-mail sintetis yang **tidak pernah ada** di Supabase Auth), padahal akun dibuat
oleh SQL 003/010 sebagai `superadmin@cbt-sirek.kukar.id`. GoTrue menolak dengan
400 `invalid_credentials` — pesannya identik dengan password salah (by design,
anti user-enumeration), sehingga tidak tampak bahwa yang salah adalah e-mailnya.

**Bukti diagnostik (dipanggil langsung ke proyek Supabase produksi)**:

| Percobaan | E-mail yang dikirim | Hasil |
|---|---|---|
| 1 — seperti situs live | `superadmin@mukminnasri.dinkeskukar@gmail.com` | **400** `invalid_credentials` (reproduksi persis error user) |
| 2 — sesuai `cbt_auth_email` SQL 003 | `superadmin@cbt-sirek.kukar.id` | **200** — token diterbitkan |
| 3 — RPC `cbt_me` dengan token percobaan 2 | — | `ok:true` — role `SUPERADMIN`, `is_active:true` |

Kesimpulan: akun, password, dan seluruh pipeline login **benar dan berfungsi**;
hanya 1 baris konfigurasi frontend yang salah.

**Perbaikan yang diterapkan pada paket ini**:

1. `assets/js/config.js` → `AUTH_EMAIL_DOMAIN: 'cbt-sirek.kukar.id'` (nilai yang
   identik dengan fungsi `cbt_auth_email` di SQL 003). Gunakan **persis** nilai ini
   kecuali fungsi SQL tersebut diubah secara sadar — keduanya wajib identik.
2. `assets/js/cbt-api.js` → guard baru `authDomainOk()` + `configProblem()`: bila
   `AUTH_EMAIL_DOMAIN` berisi `@` atau formatnya bukan domain, aplikasi kini
   menolak dengan pesan konfigurasi yang eksplisit (menyebut nilai yang salah)
   alih-alih "Username atau password salah." — kesalahan serupa tidak akan
   membingungkan lagi.
3. **Wajib oleh pengguna**: commit perubahan `assets/js/config.js` (paling sedikit
   1 baris) ke repository GitHub → Pages membangun ulang otomatis (~1 menit) →
   hard-refresh browser (Ctrl+Shift+R) agar cache config.js baru terambil.

**Akar masalah #2 (tertemu saat diagnosa) — DNS domain ganda (GitHub Pages + Vercel).**

`testcbt.mukminnasri.com` punya **dua record konflik** di DNS (nameserver
`dnsx1–4.domainesia.com`): `CNAME mukminnasridinkeskukar-ai.github.io` (GitHub
Pages — benar) **dan** `CNAME cname.vercel-dns.com` (sisa hosting lama). Resolver
membolak-balik keduanya: sebagian request dijawab `server: GitHub.com` (aplikasi
baru), sebagian `server: Vercel` + `x-vercel-error: NOT_FOUND` (sisa sistem lama).
Efeknya, aset kadang 404 acak. **Tindakan**: di panel DNS Domainesia, hapus record
`testcbt` yang menunjuk ke `cname.vercel-dns.com` / `76.76.21.241` / `66.33.60.129`,
sisakan hanya CNAME ke `mukminnasridinkeskukar-ai.github.io`. Ini sekaligus
menghapus ketergantungan Vercel (melanggar batasan arsitektur bila dibiarkan).

---

## 12. Perbaikan pasca-deploy — SQL 010 gagal ERROR 42725 (23 Des 2026)

**Gejala di lapangan**: saat menjalankan `010_seed_superadmin.sql` di Supabase SQL
Editor produksi muncul:

```
ERROR:  42725: function cbt_provision_auth_user(unknown, unknown, unknown, unknown) is not unique
LINE 16: SELECT cbt_provision_auth_user('superadmin', 'CBTSIREK2026##', 'SUPERADMIN', 'Superadmin Utama');
HINT:  Could not choose a best candidate function. You might need to add explicit type casts.
```

**Akar masalah — overload legacy 4 argumen tertinggal di database produksi.**
SQL pra-audit mendefinisikan `cbt_provision_auth_user(p_username text, p_password
text, p_role text, p_full_name text DEFAULT NULL)` — 4 argumen. Revisi audit
menambah parameter ke-5 `p_email text DEFAULT NULL` (untuk email login nyata
peserta). `CREATE OR REPLACE FUNCTION` dengan jumlah argumen **berbeda** tidak
menggantikan fungsi lama — ia MENAMBAH overload baru, sehingga database produksi
kini memuat dua signature sekaligus:

1. `cbt_provision_auth_user(text, text, text, text)` — legacy
2. `cbt_provision_auth_user(text, text, text, text, text)` — kanonik (2 DEFAULT)

Panggilan dengan 4 literal string valid untuk KEDUA kandidat (DEFAULT membuat
signature 5-argumen menerima 4 argumen) dan PostgreSQL tidak punya aturan
memilih → ERROR 42725. Diff seluruh signature lama vs revisi membuktikan ini
satu-satunya fungsi dengan perubahan arity; tidak ada fungsi lain yang rentan.

**Perbaikan yang diterapkan pada paket ini (dua lapis):**

1. `supabase/003_rpc_core.sql` — blok `DO $drop_legacy_overload$` idempoten
   tepat setelah definisi kanonik: menghapus SETIAP overload
   `cbt_provision_auth_user` yang argumennya bukan persis
   `(text,text,text,text,text)`, menyisakan signature kanonik. Menjalankan ulang
   003 yang sudah dipatch = pembersihan otomatis.
2. `supabase/010_seed_superadmin.sql` — panggilan kini 5 argumen EKSPLISIT dengan
   cast `::text` (`..., NULL::text`), sehingga selalu menunjuk signature kanonik
   secara unik bahkan bila overload legacy belum dihapus.

**Verifikasi (database PostgreSQL nyata, PGlite — 13/13 asersi lulus; suite
regresi penuh 114/114 tetap lulus)**:

| Skenario | Hasil |
|---|---|
| DB dengan 2 overload (kanonik + legacy) + panggilan 4-argumen literal | **Reproduksi ERROR 42725** — persis seperti laporan pengguna |
| Panggilan 5-argumen eksplisit + cast ::text (patch 010) | Berhasil unik; akun superadmin dibuat di `auth.users` (`superadmin@cbt-sirek.kukar.id`, role SUPERADMIN) |
| Blok pembersih dari 003 | Tersisa tepat 1 signature kanonik |
| Panggilan 4-argumen literal setelah pembersihan | Berhasil (resolusi via DEFAULT) |
| Isi lengkap 010 + jalankan ulang (idempotensi) | Tetap 1 superadmin aktif, tidak duplikat, tidak error |
| Regresi: `cbt_admin_participant_save` (pemanggil 5-argumen) | Berfungsi — akun auth email nyata terbentuk |
| Regresi: `cbt_me` superadmin & peserta uji | `ok:true`, role benar |
| Suite SQL penuh (114 asersi) | **114/114 LOLOS** |

**Tindakan untuk produksi** (pilih salah satu, keduanya aman dijalankan ulang):
- **Cara A (paling sederhana)**: jalankan ulang `003_rpc_core.sql` yang sudah
  dipatch → blok pembersih menghapus overload legacy secara otomatis; lalu
  jalankan `010_seed_superadmin.sql`.
- **Cara B (tanpa memuat ulang file)**: di SQL Editor jalankan
  `DROP FUNCTION IF EXISTS cbt_provision_auth_user(text, text, text, text);`
  lalu jalankan `010_seed_superadmin.sql`.

---

### Lampiran: cara mengulang pengujian otomatis

```bash
# 1) Suite SQL (114 asersi) — tanpa kredensial apa pun:
cd supabase/test && npm i @electric-sql/pglite && node run-tests.mjs

# 2) Verifikasi kunci EXECUTE per peran (dari root repo):
cd supabase/test && npm i @electric-sql/pglite && node verify-exec-lock.mjs

# 3) Verifikasi perbaikan ERROR 42725 (reproduksi + patch):
cd supabase/test && npm i @electric-sql/pglite && node verify-42725-fix.mjs
```
