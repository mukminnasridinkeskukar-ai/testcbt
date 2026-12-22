# LAPORAN AUDIT FORENSIK — TEST-CBT SIREK
**Audit menyeluruh seluruh file & folder · Pembersihan · Optimalisasi · Pengujian ulang**
Tanggal: 23 Desember 2026 · Auditor: sesi audit forensik lanjutan (pasca-rebuild v2.0)

Metode audit: (1) inventaris penuh berkas repo + verifikasi kondisi **repository live**
(GitHub Pages) melalui pengunduhan file ter-deploy dan probing 161 path file sistem lama;
(2) pemeriksaan per file + cross-reference antarfile (route RPC ↔ fungsi SQL, pemanggilan
api() ↔ ROUTES, referensi asset); (3) sweep keamanan pola secret; (4) pembersihan &
perbaikan nyata; (5) pengujian ulang di 4 lapis: PostgreSQL nyata (PGlite) 88+10 asersi,
Supabase produksi via REST (10 skenario), browser sungguhan (alur login/logout/protect/
mobile), dan kompatibilitas GitHub Pages live.

---

## 1–4. JUMLAH FILE & FOLDER (SEBELUM → SESUDAH)

| Objek | Sebelum audit | Sesudah audit |
|---|---|---|
| File (repo) | 34 | **35** (tambah 1: `supabase/test/package.json` — merapikan harness; `node_modules` tidak ikut repo) |
| Folder (repo) | 10 | 10 |
| Ukuran repo | ±3.624 KB | **±3.648 KB** (+24 KB = package.json test; komponen terbesar tetap `020_seed_soal.sql` 2.924 KB = 1.820 soal resmi, tidak boleh dikompres) |
| Ukuran paket zip deploy | — | **588 KB** (terkompres) |
| Sandbox (di luar repo) | berisi duplikat usang `work/rebuild/TESTCBT` (salinan pra-perbaikan) | duplikat **dihapus**; `work/audit/` (arsip sistem lama, acuan audit) dipertahankan |

Catatan: jumlah file repo naik 1 bukan karena sampah, tetapi karena dependency
`@electric-sql/pglite` harness test kini dideklarasikan resmi (sebelumnya ad-hoc).
File apa pun **tidak dihapus dari repo** — seluruh 34 file asli terverifikasi
dipakai sistem (lihat §5); pembersihan nyata terjadi pada isi file (dead code,
bug, konfigurasi usang) dan pada sandbox duplikat.

## 5. DAFTAR FILE YANG DIPERTAHANKAN (semua 35, dengan fungsi terverifikasi)

| File | Fungsi (bukti pemeriksaan) |
|---|---|
| `index.html` | Shell SPA; urutan script defer benar; semua path relatif |
| `404.html` | Penangkal refresh path langsung (diperbaiki — §12) |
| `.nojekyll` | Wajib GitHub Pages (mencegah pemrosesan Jekyll) — live 200 |
| `.gitattributes`, `.gitignore` | Normalisasi LF; mengecualikan node_modules/.env |
| `README.md` | Dokumentasi arsitektur — akurat, tidak ada klaim platform lain |
| `package.json` | Metadata proyek; dependency tak-terpakai dihapus (§10) |
| `assets/css/style.css` | Satu-satunya stylesheet (dipakai index.html) |
| `assets/images/logo.png` (16 KB), `favicon.ico` (8 KB) | Identitas; ukuran kecil, tidak perlu kompresi |
| `assets/js/config.js` | SATU-SATUNYA konfigurasi backend (URL + anon key + domain) |
| `assets/js/vendor/supabase.umd.js` (112 KB) | supabase-js di-vendor — tanpa CDN untuk fungsi inti |
| `assets/js/cbt-api.js` | Transport RPC (51 fungsi) + guard konfigurasi |
| `assets/js/app.js` | Seluruh logika UI (router hash, 2 dashboard, CBT) |
| `supabase/001–010, 020` (11 SQL) | Skema, RLS, RPC, cron, exec-lock, seed superadmin & soal — seluruhnya idempoten |
| `supabase/test/run-tests.mjs` (+stub×2, verify-exec-lock.mjs, results.json, package.json) | Suite 88 asersi + 17 asersi exec-lock + bukti hasil |
| `tools/*.csv` (3) | Template impor peserta & soal (kolom identik parser app.js) |
| `docs/LAPORAN-AKHIR.md` | Laporan rebuild + perbaikan pasca-deploy |

## 6. DAFTAR FILE YANG DIPERBAIKI (9 file + 3 file SQL)

| File | Perbaikan |
|---|---|
| `assets/js/app.js` | **Bug tombol Backup mati**: `api('POST','/api/admin/backup')` → `GET` (route hanya GET; POST = 404 "Endpoint tidak dikenal" di produksi). Dead code `pageHead()` dihapus. Kunci opsi modal edit soal `.option_text` → `.text` (selaras kontrak payload). |
| `supabase/006_rpc_admin_bank.sql` | **Bug produksi #1**: `cbt_admin_questions_list` — CTE `base` tidak memilih `q.created_at` padahal `page_rows` `ORDER BY created_at` → error `column "created_at" does not exist` (Bank Soal mati total di produksi). **Bug tersembunyi #2**: subquery opsi `WHERE o.question_id = id` ter-resolve ke `o.id` (selalu false) → pilihan selalu `[]` di daftar soal; kini memakai kolom `options` dari CTE dengan kontrak kanonik `label/text/image`. |
| `supabase/005_rpc_admin_people.sql` | `cbt_admin_participants_export`: STABLE → **VOLATILE** (menulis audit; fungsi STABLE dijalankan PostgREST dalam transaksi read-only → 405 di produksi; tombol Export CSV peserta mati). |
| `supabase/006_rpc_admin_bank.sql` | `cbt_admin_questions_export`: STABLE → **VOLATILE** (penyebab yang sama). |
| `supabase/007_rpc_admin_ops.sql` | `cbt_admin_results_export`: STABLE → **VOLATILE** (penyebab yang sama). |
| `404.html` | **Bug redirect loop**: redirect pathname-relatif untuk path bersarang berputar 404→redirect→404; kini aman ke `location.origin + '/index.html'` (user site → base selalu root). |
| `index.html` | `og:image` relatif → URL absolut + tambah `og:url` (social scraper). |
| `assets/css/style.css` | Header komentar usang "Cloudflare Pages edition" → "GitHub Pages edition". |
| `assets/js/config.js`, `assets/js/cbt-api.js` | (dari perbaikan pasca-deploy, kini terverifikasi ter-deploy) `AUTH_EMAIL_DOMAIN: 'cbt-sirek.kukar.id'` + guard `authDomainOk()`/`configProblem()`. |
| `package.json` | Dependency tak-terpakai `@supabase/supabase-js` dihapus (frontend memakai vendor); deskripsi diperjelas. |
| `tools/*.csv` | Normalisasi CRLF → LF ( konsisten `.gitattributes`; kebal karakter `\r` di kolom terakhir). |
| `docs/LAPORAN-AKHIR.md` | Perintah verifikasi exec-lock menunjuk path yang benar (`supabase/test/verify-exec-lock.mjs`). |

## 7–8. FILE YANG DIHAPUS & ALASANNYA

**Di dalam repo: tidak ada file yang dihapus** — audit referensi menyeluruh
(route-table ↔ SQL, pemanggilan api(), asset link, CSS class) menunjukkan seluruh
34 file asli dipakai; menghapus file apa pun akan memutus sistem.
Yang dihapus adalah **isi** yang mati: fungsi `pageHead()` (0 referensi), dependency
tak-terpakai, komentar konfigurasi usang.

**Di luar repo (sandbox kerja):** duplikat usang `work/rebuild/TESTCBT` dihapus
(salinan pra-perbaikan yang berbeda 8 file dengan versi final — berisiko tertukar);
`node_modules/` + `package-lock.json` sementara tidak ikut paket zip (hasil install,
dijalankan ulang kapan saja via `npm i`).

## 9. KONFIGURASI LAMA YANG DIHILANGKAN

- `vercel.json` dan `api/[[...path]].js` (adaptor Vercel): **tidak ada di deploy**
  (probing live = 404) dan tidak ada di repo. Bersih sejak rebuild.
- Komentar "Cloudflare Pages edition" di `style.css` — diperbaiki.
- **DNS produksi (temuan live):** `testcbt.mukminnasri.com` masih memiliki record
  ganda — `CNAME mukminnasridinkeskukar-ai.github.io` (GitHub Pages, benar) **dan**
  `CNAME cname.vercel-dns.com` (76.76.21.241, sisa hosting lama). Resolver
  membolak-balik: sebagian request dijawab `server: GitHub.com`, sebagian
  `server: Vercel` + `x-vercel-error: NOT_FOUND` → aset kadang 404 acak.
  **Tindakan pengguna wajib**: hapus record `testcbt` → `cname.vercel-dns.com`
  di panel DNS (Domainesia), sisakan hanya CNAME GitHub Pages.

## 10. DEPENDENSI YANG DIHAPUS

- `@supabase/supabase-js` dari `package.json` root — tidak pernah diimpor
  (frontend memakai `assets/js/vendor/supabase.umd.js`); harness test memakai
  `@electric-sql/pglite` yang kini dideklarasikan resmi di `supabase/test/package.json`.
- `node_modules` (31 MB, 335 file) tidak ikut repo/zip — sesuai `.gitignore`.

## 11. TEMUAN KEAMANAN

| Pemeriksaan | Hasil |
|---|---|
| Sweep secret (service_role, api key, private key, token) di seluruh file | **0 temuan** — hanya komentar peringatan |
| Satu-satunya JWT di frontend | `config.js` anon key — payload terverifikasi `"role":"anon"` (dirancang publik) |
| Password seed | `010` memuat password awal superadmin (dokumentasi resmi; WAJIB diganti dari menu Akun Superadmin) |
| RLS | 17/17 tabel ENABLE RLS (loop dinamis 002); kebijakan self-scope; tabel sensitif (users, participants, questions, exam_results, audit_logs) TIDAK diberi GRANT SELECT langsung |
| Uji nyata REST produksi | SELECT langsung 5 tabel sensitif (dengan JWT superadmin) = **403 42501 permission denied**; INSERT `exam_results` = **403** — manipulasi nilai via REST mustahil |
| EXECUTE lock (009) | RPC admin sebagai anon = **401**; RPC peserta dipanggil superadmin = ditolak guard |
| localStorage/sessionStorage | **0 penggunaan kode** (hanya token sesi Supabase Auth oleh supabase-js — mekanisme standar) |
| Riwayat Git | Tidak ada secret ter-commit (anon key bukan secret) → **rotasi kredensial tidak diperlukan** |

## 12. TEMUAN KESALAHAN KODE (semua diperbaiki + teruji)

1. `cbt_admin_questions_list` — kolom `created_at` tidak ada di CTE (Bank Soal mati di produksi).
2. Subquery opsi soal salah resolusi nama (`o.question_id = id` → `o.id`) — pilihan selalu kosong di daftar soal admin.
3. `cbt_admin_participants_export`, `cbt_admin_questions_export`, `cbt_admin_results_export` — STABLE + menulis audit → 405 read-only di PostgREST (3 tombol Export mati).
4. Tombol Backup memanggil POST padahal route GET → 404 (mati di produksi).
5. `404.html` redirect loop path bersarang.
6. Dead code `pageHead()`; CRLF template CSV; `og:image` relatif; komentar Cloudflare; referensi path salah di lampiran docs.
7. (Sebelumnya, terverifikasi sudah ter-deploy) `AUTH_EMAIL_DOMAIN` salah + guard baru.

## 13. HASIL PENGUJIAN LOGIN (nyata)

**Backend produksi (10/10 PASS)** — waktu server anon OK; login `superadmin`
(SQL 010) sukses → token; password salah & username tidak dikenal → 400
`invalid_credentials` (pesan seragam, anti user-enumeration); `cbt_me` →
SUPERADMIN aktif; dashboard admin OK; RPC admin sebagai anon ditolak;
SELECT tabel users terkunci; INSERT nilai ditolak; guard peserta menolak non-peserta.

**Browser sungguhan (paket hasil audit, lokal):** halaman termuat 0 error console;
password salah → "Username atau password salah."; login benar → `#/admin/dashboard`
dengan data nyata; refresh → sesi bertahan; menu Monitoring/Akun Peserta/Formasi/Soal
terbuka; tombol Backup → toast "✓ Backup diunduh"; Keluar → `#/login`; akses
`#/admin/dashboard` tanpa sesi → otomatis `#/login`; viewport 390×844 → layout
mobile rapi (screenshot diverifikasi).

## 14. HASIL PENGUJINGAN CBT

- Suite SQL resmi: **88/88 asersi PASS** (termasuk paket 20 umum + 100 formasi
  = 120 soal, satu sesi ujian, autosave, refresh, koneksi terputus, finalisasi
  server-side, cron idempoten, reset beraudit).
- Suite patch audit: **10/10 PASS** (questions_list, urutan created_at, opsi
  label/text/image, 3 export VOLATILE + audit tercatat).
- Live produksi: dashboard/monitoring/formasi (18 formasi nyata)/audit/settings OK;
  halaman Bank Soal **akan pulih setelah SQL 005–007 dijalankan ulang** (butir 17-a).
- Ketentuan ujian tidak berubah: 20 + 100 = 120 soal, satu sesi per peserta,
  timer server, penilaian server-side.

## 15. HASIL PENGUJIAN GITHUB PAGES (live)

- 18 file inti ter-deploy = identik paket audit (kecuali 6 file perbaikan yang
  perlu push — butir 17-a); `.nojekyll`, `404.html`, hash-routing OK.
- Seluruh asset path relatif; script defer berurutan; Chart.js CDN dengan
  fallback grafik bar di app.js; supabase-js di-vendor.
- Probing 161 path file sistem lama: tidak ada sisa file lama yang ter-serve;
  `vercel.json`/`api/` = 404 di Pages.
- Satuan risiko tersisa: **record DNS Vercel ganda** (butir 9) — non-kode.

## 16. UKURAN REPOSITORY SEBELUM → SESUDAH

| Ukuran | Sebelum | Sesudah |
|---|---|---|
| Repo (isi kerja) | ±3.624 KB / 34 file | ±3.648 KB / 35 file |
| Zip deploy terkompres | — | **588 KB** |
| Sandbox kerja | berisi duplikat usang | duplikat dihapus |
| Gambar | logo 16 KB, favicon 8 KB | tidak dikompres ulang (sudah kecil; kompresi berisiko) |

## 17. KENDALA / TINDAKAN YANG MASIH PERLU PENGGUNA

1. **Push hasil audit ke GitHub** — commit 9 file yang berubah
   (app.js, 404.html, index.html, style.css, package.json, 3 CSV, docs) →
   Pages membangun ulang otomatis.
2. **Jalankan ulang SQL 005 → 006 → 007** di Supabase SQL Editor (idempoten,
   `CREATE OR REPLACE FUNCTION` saja — nol perubahan tabel/data) untuk memulihkan
   5 bug produksi: Bank Soal (daftar soal + opsi) dan 3 tombol Export CSV.
   Setelah itu halaman Soal Umum/Khusus akan menampilkan 20/1.800 soal seed.
3. **Hapus record DNS `testcbt → cname.vercel-dns.com`** (Domainesia) —
   tinggal CNAME GitHub Pages; menghilangkan 404 acak & ketergantungan Vercel.
4. Repository GitHub bersifat **private** sehingga audit live dilakukan lewat
   file ter-deploy + tarball gagal — tidak mengubah hasil, tetapi push tetap
   harus dilakukan pengguna.
5. Ganti password superadmin awal & password default peserta sebelum hari-H
   (menu yang tersedia; kebijakan sebelumnya tetap berlaku).

---
*Seluruh klaim di laporan ini didukung bukti eksekusi: suite PGlite 88/88 +
10/10, uji REST produksi 10/10, sesi browser sungguhan, dan probing live
GitHub Pages — tanpa asumsi tanpa pengujian.*
