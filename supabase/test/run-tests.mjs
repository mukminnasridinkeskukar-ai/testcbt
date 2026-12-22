// =====================================================================
// TEST-CBT SIREK :: supabase/test/run-tests.mjs
// PENGUJIAN END-TO-END LOKAL (PostgreSQL WASM / PGlite)
// Membuktikan: skema+RPC terpasang, RLS menutup akses langsung (kunci
// jawaban tidak dapat dibaca peserta), satu kesempatan ujian ditegakkan
// database, autosave/finalisasi/penilaian server-side, impor CSV, reset
// ujian beraudit, auto-finalize waktu habis.
// Jalankan: node supabase/test/run-tests.mjs
// =====================================================================
import { PGlite } from '@electric-sql/pglite';
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const SUPA = path.resolve(DIR, '..');
// Muat file SQL untuk uji LOKAL: pgcrypto & pg_cron tidak ada di PGlite —
// stub disediakan stub_auth.sql & stub_cron.sql. File produksi tidak diubah.
const P = (f) => readFileSync(path.join(SUPA, f), 'utf8')
  .replace(/CREATE EXTENSION IF NOT EXISTS pgcrypto;/g, '-- [uji lokal] pgcrypto → stub')
  .replace(/CREATE EXTENSION IF NOT EXISTS pg_cron;/g, '-- [uji lokal] pg_cron → stub');

const db = new PGlite();
let passed = 0, failed = 0; const failures = [];

/** Pecah SQL menjadi statement individual — aman terhadap $$...$$ dan ''. */
function splitSQL(sql) {
  const out = []; let cur = ''; let i = 0; let inQ = false;
  while (i < sql.length) {
    const c = sql[i];
    if (inQ) { cur += c; if (c === "'") { if (sql[i + 1] === "'") { cur += "'"; i++; } else inQ = false; } i++; continue; }
    if (c === "'") { inQ = true; cur += c; i++; continue; }
    if (c === '$') {
      const m = /^\$[A-Za-z0-9_]*\$/.exec(sql.slice(i));
      if (m) { const tag = m[0]; cur += tag; i += tag.length;
        const end = sql.indexOf(tag, i);
        if (end === -1) { cur += sql.slice(i); i = sql.length; }
        else { cur += sql.slice(i, end + tag.length); i = end + tag.length; }
        continue; }
    }
    if (c === '-' && sql[i + 1] === '-') { const nl = sql.indexOf('\n', i); cur += nl === -1 ? sql.slice(i) : sql.slice(i, nl); i = nl === -1 ? sql.length : nl; continue; }
    if (c === ';') { if (cur.trim()) out.push(cur.trim()); cur = ''; i++; continue; }
    cur += c; i++;
  }
  if (cur.trim()) out.push(cur.trim());
  return out;
}
async function execFile(sql) {
  for (const st of splitSQL(sql)) await db.query(st);
}

function expect(cond, name, extra = '') {
  if (cond) { passed++; console.log(`  ✅ ${name}`); }
  else { failed++; failures.push(name + (extra ? ` — ${extra}` : '')); console.log(`  ❌ ${name}${extra ? ' — ' + extra : ''}`); }
}
const J = (v) => (typeof v === 'string' ? JSON.parse(v) : v);
async function rpc(fn, args = []) {
  try {
    const ph = args.map((_, i) => `$${i + 1}`).join(',');
    const r = await db.query(`SELECT ${fn}(${ph}) r`, args);
    return J(r.rows[0].r);
  } catch (e) {
    return { ok: false, status: 500, error: 'THROWN', message: String(e.message || e) };
  }
}
async function setUid(uuid) {
  await db.query(`SELECT set_config('cbt.uid', $1, false)`, [uuid || '']);
}
async function asAnon(fn) {
  await setUid(null);
  return rpc(fn);
}
const q = async (sql, args = []) => (await db.query(sql, args)).rows;

// ---------------------------------------------------------------------
console.log('== 0. Setup: stub auth + migrasi + seed ==');
await execFile(P('test/stub_auth.sql'));
await execFile(P('test/stub_cron.sql'));
await execFile(P('001_schema.sql'));
await execFile(P('002_rls.sql'));
await execFile(P('003_rpc_core.sql'));
await execFile(P('004_rpc_peserta.sql'));
await execFile(P('005_rpc_admin_people.sql'));
await execFile(P('006_rpc_admin_bank.sql'));
await execFile(P('007_rpc_admin_ops.sql'));
await execFile(P('008_cron.sql'));
await execFile(P('009_exec_lock.sql'));
await execFile(P('010_seed_superadmin.sql'));
const fnCount = (await db.query("SELECT count(*) n FROM pg_proc WHERE proname LIKE 'cbt_%'")).rows[0].n;
expect(fnCount >= 45, `Semua fungsi cbt_* terdaftar (${fnCount})`);
console.log('  ✅ Semua migrasi terpasang tanpa error');

// superadmin id
let adm = await q(`SELECT id, username FROM users WHERE role='SUPERADMIN' AND deleted_at IS NULL`);
expect(adm.length === 1, 'Seed superadmin: tepat 1 akun', `got ${adm.length}`);
const ADMIN = adm[0].id;

// ---------------------------------------------------------------------
console.log('== 1. Waktu & guard ==');
await setUid(null);
let r = await rpc('cbt_server_time');
expect(r.ok && !!r.data.server_time, 'cbt_server_time (publik) OK');
r = await rpc('cbt_participant_me');
expect(!r.ok && r.status === 403, 'Anonim → participant_me 403');
r = await rpc('cbt_admin_dashboard');
expect(!r.ok && r.status === 403, 'Anonim → dashboard 403');
await setUid(null);
expect(!(await rpc('cbt_admin_dashboard')).ok, 'Peserta tanpa uid → dashboard 403');

// ---------------------------------------------------------------------
console.log('== 2. Admin: formasi + impor soal CSV ==');
await setUid(ADMIN);
r = await rpc('cbt_admin_formations_list');
expect(r.ok && r.data.items.length === 0, 'Formasi awal kosong');
r = await rpc('cbt_admin_formation_save', [{ code: 'DOKUM', name: 'Dokter Umum', category: 'MEDIS', description: '' }]);
expect(r.ok, 'Buat formasi DOKUM');
r = await rpc('cbt_admin_formations_list');
let FORM = r.data.items.find((x) => x.code === 'DOKUM');
expect(!!FORM && FORM.question_count === 0, 'Formasi terbaca, 0 soal khusus');

const mkSoal = (i, kode) => ({
  kode_soal: kode || `UM-${String(i).padStart(3, '0')}`,
  kategori: 'UMUM', formasi: '',
  pertanyaan: `Soal umum pengujian nomor ${i}: mana jawaban contoh?`,
  pilihan_a: 'Pilihan A', pilihan_b: 'Pilihan B', pilihan_c: 'Pilihan C',
  pilihan_d: 'Pilihan D', pilihan_e: 'Pilihan E', kunci_jawaban: 'ABC'[(i % 3)],
  tingkat_kesulitan: 'SEDANG', pembahasan: '', status: 'YA',
});
const mkSoalK = (i) => ({
  kode_soal: `KK-${String(i).padStart(3, '0')}`,
  kategori: 'KHUSUS', formasi: 'DOKUM',
  pertanyaan: `Soal khusus dokter umum nomor ${i}: pilih yang tepat.`,
  pilihan_a: `Jawaban A ${i}`, pilihan_b: `Jawaban B ${i}`, pilihan_c: `Jawaban C ${i}`,
  pilihan_d: `Jawaban D ${i}`, pilihan_e: `Jawaban E ${i}`,
  kunci_jawaban: i % 2 === 0 ? 'D' : 'E', tingkat_kesulitan: 'SEDANG', status: 'YA',
});
const rowsSoal = [];
for (let i = 1; i <= 25; i++) rowsSoal.push(mkSoal(i));
for (let i = 1; i <= 110; i++) rowsSoal.push(mkSoalK(i));
rowsSoal.push({ kode_soal: 'BAD-1', kategori: 'UMUM', formasi: '', pertanyaan: 'Baris rusak', pilihan_a: 'A', pilihan_b: 'B', kunci_jawaban: 'X' });
r = await rpc('cbt_admin_questions_import', [rowsSoal]);
expect(r.ok && r.data.imported === 135, `Impor 135 soal valid (dapat ${r.data?.imported})`);
expect(r.data.fail_count === 1 && /kunci/i.test(r.data.failed[0].message), '1 baris gagal dengan alasan kunci tidak valid');
r = await rpc('cbt_admin_formations_list');
FORM = r.data.items.find((x) => x.code === 'DOKUM');
expect(FORM.question_count === 110, '110 soal khusus terhitung per formasi');

// dup by kode → updated, bukan dobel
r = await rpc('cbt_admin_questions_import', [[{ ...mkSoal(1), pertanyaan: 'Soal umum pengujian nomor 1: mana jawaban contoh? (diperbarui)' }]]);
expect(r.ok && r.data.updated === 1 && r.data.imported === 0, 'Impor ulang kode sama → UPSERT (tanpa duplikat)');

// ---------------------------------------------------------------------
console.log('== 3. Admin: impor peserta CSV ==');
const rowsPes = [
  { nama_lengkap: 'Peserta Satu', nomor_handphone: '081200000001', email: '', formasi: 'DOKUM', username: '081200000001', password: '', status: 'AKTIF' },
  { nama_lengkap: 'Peserta Dua', nomor_handphone: '081200000002', email: 'dua@contoh.id', formasi: 'dokter umum', username: 'peserta2', nik: '1601010101010002', nomor_registrasi: 'REG-002' },
  { nama_lengkap: 'Duplikat', nomor_handphone: '081200000003', formasi: 'DOKUM', username: '081200000001' },
  { nama_lengkap: 'HP Rusak', nomor_handphone: 'abc', formasi: 'DOKUM', username: 'peserta4' },
];
r = await rpc('cbt_admin_participants_import', [rowsPes, false]);
const impDbg = r.ok ? '' : ` [${r.error}: ${r.message}]`;
expect(r.ok && r.data.imported === 2, `Impor 2 peserta valid (dapat ${r.data?.imported})${impDbg}`,
  r.ok ? JSON.stringify(r.data.failed.slice(0, 3)) : '');
expect(r.data.fail_count === 1 && /handphone/i.test(r.data.failed[0].message), 'Baris HP tidak valid ditolak dengan alasan');
expect(r.data.skipped === 1, 'Username duplikat dilewati (tanpa akun ganda)');
r = await rpc('cbt_admin_participants_import', [rowsPes, false]);
expect(r.data.imported === 0 && r.data.skipped >= 2, 'Impor ulang → semua dilewati (anti-duplikat)', `imported=${r.data.imported} skipped=${r.data.skipped}`);

let ps = await q(`SELECT p.id, p.user_id, u.username, p.nik, p.participant_code FROM participants p JOIN users u ON u.id = p.user_id ORDER BY u.username`);
const A = ps.find((x) => x.username === '081200000001');
const B = ps.find((x) => x.username === 'peserta2');
expect(!!A && !!B, 'Peserta A (login HP) & B tersimpan');
expect(/^98[0-9]{14}$/.test(A.nik), 'NIK sementara sintetis unik utk CSV tanpa NIK', A.nik);

// export tanpa password
r = await rpc('cbt_admin_participants_export');
expect(r.ok && !('password' in r.data.rows[0]), 'Export peserta TIDAK memuat password');

// ---------------------------------------------------------------------
console.log('== 4. RLS & kunci jawaban: akses langsung ditutup ==');
await db.exec(`BEGIN; SET LOCAL ROLE authenticated;`);
let denied = false;
try { await db.query('SELECT correct_label FROM questions LIMIT 1'); } catch { denied = true; }
expect(denied, 'Peserta TIDAK dapat SELECT tabel questions (kunci jawaban)');
denied = false;
try { await db.query('SELECT correct_label FROM participant_exam_questions LIMIT 1'); } catch { denied = true; }
expect(denied, 'Peserta TIDAK dapat SELECT snapshot soal (kunci)');
denied = false;
try { await db.query('SELECT username FROM users LIMIT 1'); } catch { denied = true; }
expect(denied, 'Peserta TIDAK dapat SELECT tabel users');
denied = false;
try { await db.query("INSERT INTO exam_results (participant_exam_id, total_questions, final_score) VALUES ('00000000-0000-0000-0000-000000000000', 1, 100)"); } catch { denied = true; }
expect(denied, 'Peserta TIDAK dapat INSERT skor (semua tulis hanya via RPC)');
await db.exec(`ROLLBACK;`);

// ---------------------------------------------------------------------
console.log('== 5. Paket soal & jadwal ==');
await setUid(ADMIN);
r = await rpc('cbt_admin_package_save', [{ participant_id: A.id, mode: 'RANDOM' }]);
expect(r.ok && r.data.general_count === 20 && r.data.specific_count === 100, 'Paket acak A: 20 umum + 100 khusus');
r = await rpc('cbt_admin_package_lock', [A.id]);
expect(r.ok, 'Kunci paket A');
r = await rpc('cbt_admin_package_save', [{ participant_id: A.id, mode: 'RANDOM' }]);
expect(!r.ok && r.error === 'LOCKED', 'Simpan pada paket terkunci ditolak');
const fmtWITA = (ms) => new Date(ms + 480 * 60000).toISOString().slice(0, 16);
const wStart = fmtWITA(Date.now() - 60 * 60000);
const wEnd = fmtWITA(Date.now() + 6 * 3600 * 60000);
r = await rpc('cbt_admin_schedule_save', [{
  title: 'Uji CBT 1', description: 'jadwal pengujian', exam_date: wStart.slice(0, 10),
  start_at: wStart, end_at: wEnd, duration_minutes: 120,
  target_mode: 'FORMATION', formation_id: FORM.id, status: 'AKTIF',
}]);
expect(r.ok, 'Buat jadwal kolektif (WITA)');
const SCHED = (await q(`SELECT id FROM exam_schedules LIMIT 1`))[0].id;

// ---------------------------------------------------------------------
console.log('== 6. Peserta A: alur ujian penuh ==');
await setUid(A.user_id);
r = await rpc('cbt_participant_me');
expect(r.ok && r.data.exam_status === 'SIAP_MENGIKUTI' && r.data.can_start === true,
  'Status SIAP_MENGIKUTI & can_start',
  r.ok ? `status=${r.data.exam_status} can_start=${r.data.can_start} pkg=${r.data.package?.status}` : `[${r.error}: ${r.message}]`);
r = await rpc('cbt_exam_start');
expect(r.ok && r.data.questions.length === 120, 'exam_start: 120 soal snapshot',
  r.ok ? '' : `[${r.error}: ${r.message}]`);
expect(!('correct_label' in r.data.questions[0]), 'Payload peserta TANPA kunci jawaban');
expect(r.data.exam.status === 'BERLANGSUNG' && !!r.data.exam.deadline_at, 'Status BERLANGSUNG + deadline server');
const examA = r.data.exam.id;
const firstQ = r.data.questions[0];

// kunci sebenarnya dibaca lewat koneksi owner (simulasi pemeriksaan admin)
const key = (await q(`SELECT correct_label FROM participant_exam_questions WHERE id=$1`, [firstQ.id]))[0].correct_label;
r = await rpc('cbt_exam_answer', [firstQ.id, key, false, true]);
expect(r.ok && r.data.answered_count === 1, 'Autosave jawaban benar #1');
const q2 = r2q(await rpc('cbt_exam_get'), 2);
r = await rpc('cbt_exam_answer', [q2.id, key === 'A' ? 'B' : 'A', true, false]);
expect(r.ok && r.data.answered_count === 2, 'Autosave jawaban salah #2 (ditandai)');
r = await rpc('cbt_exam_finish');
expect(r.ok && r.data.status === 'SELESAI' && r.data.show_score === false, 'finish → SELESAI, nilai disembunyikan (default)');
r = await rpc('cbt_exam_start');
expect(!r.ok && r.error === 'ALREADY_FINISHED', 'Ujian kedua DITOLAK (ALREADY_FINISHED) — satu kali saja');
r = await rpc('cbt_exam_answer', [firstQ.id, 'A', false, false]);
expect(!r.ok && r.error === 'EXAM_ENDED', 'Ubah jawaban setelah selesai DITOLAK (terkunci)');
r = await rpc('cbt_participant_result');
expect(r.ok && r.data.score_visible === false, 'Hasil peserta: nilai disembunyikan sesuai kebijakan');
await setUid(ADMIN);
r = await rpc('cbt_admin_results_list');
const rowA = r.data.items.find((x) => x.exam_id === examA);
expect(rowA && rowA.correct_count === 1 && Number(rowA.final_score) === 0.83, 'Skor server-side: 1 benar → 0.83 (1/120×100)', rowA?.final_score);
expect(rowA.marked_count === 1, 'Tanda tinjau tercatat');

function r2q(rr, no) { return rr.data.questions.find((x) => x.no === no); }

// ---------------------------------------------------------------------
console.log('== 7. Auto-finalize waktu habis (peserta B) ==');
await setUid(ADMIN);
await rpc('cbt_admin_package_save', [{ participant_id: B.id, mode: 'RANDOM' }]);
await rpc('cbt_admin_package_lock', [B.id]);
await setUid(B.user_id);
let rb = await rpc('cbt_exam_start');
expect(rb.ok, 'Peserta B mulai ujian');
await q(`UPDATE participant_exams SET deadline_at = now() - interval '2 minutes' WHERE id=$1`, [rb.data.exam.id]);
await setUid(ADMIN);
r = await rpc('cbt_auto_finalize_expired', [10]);
expect(r.ok && r.data.finalized.length === 1, 'Auto-finalize: 1 ujian waktu habis');
await setUid(B.user_id);
r = await rpc('cbt_exam_heartbeat');
expect(r.ok && r.data.status === 'WAKTU_HABIS', 'Heartbeat peserta B: WAKTU_HABIS');
r = await rpc('cbt_exam_start');
expect(!r.ok && r.error === 'ALREADY_FINISHED', 'Peserta B tidak dapat mengulang');

// ---------------------------------------------------------------------
console.log('== 8. Saklar periode & reset ujian beraudit ==');
await setUid(ADMIN);
r = await rpc('cbt_admin_settings_put', [{ exam_period_open: false }]);
expect(r.ok, 'Saklar periode ditutup');
r = await rpc('cbt_admin_settings_put', [{ exam_period_open: false }]); // idempoten
await setUid(ADMIN);
r = await rpc('cbt_admin_exam_reset', [examA, '']);
expect(!r.ok && /alasan/i.test(r.message), 'Reset tanpa alasan DITOLAK');
r = await rpc('cbt_admin_exam_reset', [examA, 'Peserta bermasalah jaringan — diizinkan ulang panitia']);
expect(r.ok, 'Reset ujian A dengan alasan');
const auditRow = (await q(`SELECT action, detail, (SELECT username FROM users u WHERE u.id = a.user_id) actor FROM audit_logs a WHERE action='EXAM_RESET' ORDER BY created_at DESC LIMIT 1`))[0];
expect(auditRow && auditRow.actor === 'superadmin' && /jaringan/.test(auditRow.detail.reason), 'Audit reset: alasan + identitas admin tercatat');
await rpc('cbt_admin_settings_put', [{ exam_period_open: true }]);
await setUid(A.user_id);
r = await rpc('cbt_participant_me');
expect(r.data.exam_status === 'SIAP_MENGIKUTI', 'Setelah reset: kembali SIAP_MENGIKUTI');
r = await rpc('cbt_exam_start');
expect(r.ok && r.data.questions.length === 120, 'Setelah reset: peserta dapat mengikuti ujian ulang (otorisasi admin)');
await rpc('cbt_exam_finish');

// ---------------------------------------------------------------------
console.log('== 9. Dashboard, monitoring, hasil, audit, backup ==');
await setUid(ADMIN);
r = await rpc('cbt_admin_dashboard');
const st = r.data.stats;
expect(st.total_participants === 2 && st.finished === 2 && st.q_umum === 25, 'Dashboard statistik tepat', JSON.stringify(st));
r = await rpc('cbt_admin_monitoring');
expect(r.ok && typeof r.data.summary.selesai === 'number', 'Monitoring OK');
r = await rpc('cbt_admin_results_list');
expect(r.data.items.length === 2, 'Daftar hasil berisi 2');
r = await rpc('cbt_admin_results_export');
expect(r.data.rows.length === 2 && r.data.rows[0].nilai_akhir !== undefined, 'Export hasil CSV OK');
r = await rpc('cbt_admin_questions_export');
expect(r.data.rows.length === 135, 'Export bank soal CSV OK (135)');
r = await rpc('cbt_admin_audit_list', [1, 30, 'EXAM_RESET', '']);
expect(r.ok && r.data.items.length === 1, 'Filter audit EXAM_RESET berfungsi');
r = await rpc('cbt_admin_backup');
expect(r.ok && r.data.counts.participants === 2 && Array.isArray(r.data.exams), 'Backup JSON lengkap');
r = await rpc('cbt_admin_settings_get');
expect(typeof r.data.settings.exam_period_open === 'boolean' || r.data.settings.exam_period_open === true, 'Settings terbaca ter-parsing');

// ---------------------------------------------------------------------
console.log('== 10. Akun superadmin kedua + guard ==');
r = await rpc('cbt_admin_admin_save', [{ username: 'admin2', password: 'Rahasia99', full_name: 'Admin Kedua' }]);
expect(r.ok, 'Tambah superadmin kedua');
r = await rpc('cbt_admin_admin_save', [{ username: 'admin2', password: 'Rahasia99', full_name: 'Admin Kedua' }]);
expect(!r.ok && r.error === 'USERNAME_TAKEN', 'Username admin duplikat ditolak');
r = await rpc('cbt_admin_admin_delete', [ADMIN]);
expect(!r.ok && r.error === 'SELF_DELETE', 'Hapus akun sendiri DITOLAK');

// ---------------------------------------------------------------------
console.log('== 11. Migrasi cron → pg_cron: 10 skenario wajib ==');
await setUid(ADMIN);
r = await rpc('cbt_admin_cron_status');
expect(r.ok && r.data.job && r.data.job.schedule === '* * * * *' && r.data.job.active === true,
  '008_cron: job finalisasi terjadwal tiap 1 menit & AKTIF', JSON.stringify(r.data?.job));
const cronJobs = await q(`SELECT jobname FROM cron.job ORDER BY jobname`);
expect(cronJobs.length === 2 && cronJobs[1].jobname === 'cbt-cron-cleanup', 'Job cleanup riwayat cron terpasang (anti tumbuh tanpa batas)');

// RLS tambahan: peserta tidak boleh mengubah waktu/status ujian langsung
await db.exec(`BEGIN; SET LOCAL ROLE authenticated;`);
let denied2 = false;
try { await db.query(`UPDATE participant_exams SET status='TERJADWAL', deadline_at = now() + interval '1 day'`); } catch { denied2 = true; }
expect(denied2, 'Peserta TIDAK dapat mengubah status/waktu ujian langsung (UPDATE ditolak)');
await db.exec(`ROLLBACK;`);

// Skenario 1-2 (H.1, H.2): peserta mulai ujian & mengerjakan
await setUid(ADMIN);
await rpc('cbt_admin_exam_reset', [examA, 'Simulasi cron: siapkan ujian segar']);
await setUid(A.user_id);
r = await rpc('cbt_exam_start');
expect(r.ok && r.data.questions.length === 120, 'S1: peserta memulai ujian', r.ok ? '' : `[${r.error}: ${r.message}]`);
const examCron = r.data.exam.id;
const dq = (await q(`SELECT started_at, deadline_at FROM participant_exams WHERE id=$1`, [examCron]))[0];
expect(!!dq.started_at && !!dq.deadline_at, 'S2: waktu mulai & berakhir TERSIMPAN DI DATABASE (bukan jam perangkat)');
const qid0 = r.data.questions[0].id;
r = await rpc('cbt_exam_answer', [qid0, 'A', false, true]);
expect(r.ok && r.data.answered_count === 1, 'S2b: peserta mengerjakan soal (autosave)');

// Skenario 3-5 (H.3, H.4, H.5): waktu habis; browser DITUTUP & koneksi
// TERPUTUS — tidak ada lagi request dari peserta. Waktu maju melewati
// deadline; hanya pg_cron yang bekerja.
await q(`UPDATE participant_exams SET deadline_at = now() - interval '2 minutes' WHERE id=$1`, [examCron]);
await setUid(ADMIN);
r = await rpc('cbt_auto_finalize_expired', [500]);
expect(r.ok && r.data.finalized.length === 1 && r.data.failed.length === 0,
  'S3-5: cron memfinalisasi ujian yang ditinggal peserta (browser tutup/koneksi putus)',
  JSON.stringify(r.data));
const finRow = (await q(`SELECT status, finished_at FROM participant_exams WHERE id=$1`, [examCron]))[0];
expect(finRow.status === 'WAKTU_HABIS' && !!finRow.finished_at, 'S3b: status WAKTU_HABIS + waktu penyelesaian tercatat');
const resRow = (await q(`SELECT count(*) n FROM exam_results WHERE participant_exam_id=$1`, [examCron]))[0];
expect(resRow.n === 1, 'S3c: nilai dihitung & tersimpan server-side (jawaban tidak hilang)');
const okAudit = (await q(`SELECT count(*) n FROM audit_logs WHERE action='AUTO_FINALIZE_OK' AND entity_id=$1`, [examCron]))[0];
expect(okAudit.n === 1, 'S3d: finalisasi cron tercatat di audit log');

// Skenario 6 (H.6): peserta mencoba mengirim jawaban SETELAH waktu habis
await setUid(A.user_id);
r = await rpc('cbt_exam_answer', [qid0, 'B', false, false]);
expect(!r.ok && r.error === 'EXAM_ENDED', 'S6: kirim jawaban setelah waktu habis DITOLAK', JSON.stringify(r));
r = await rpc('cbt_exam_start');
expect(!r.ok && r.error === 'ALREADY_FINISHED', 'S6b: ujian tidak dapat dimulai kembali');

// Skenario 7 (H.7): cron TERLAMBAT — peserta B kembali duluan, lazy-finalisasi
// mengambil alih sebelum cron sempat berjalan.
await setUid(ADMIN);
await rpc('cbt_admin_exam_reset', [(await q(`SELECT pe.id FROM participant_exams pe JOIN participants p ON p.id=pe.participant_id WHERE p.id=$1`, [B.id]))[0].id, 'Simulasi cron terlambat']);
await setUid(B.user_id);
r = await rpc('cbt_exam_start');
const examLate = r.data.exam.id;
await q(`UPDATE participant_exams SET deadline_at = now() - interval '5 minutes' WHERE id=$1`, [examLate]);
r = await rpc('cbt_exam_heartbeat'); // satu-satunya aktivitas peserta; cron belum jalan
expect(r.ok && r.data.status === 'WAKTU_HABIS', 'S7: lazy-finalisasi mengambil alih walau cron terlambat', JSON.stringify(r.data));
await setUid(ADMIN);
r = await rpc('cbt_auto_finalize_expired', [500]);
expect(r.ok && r.data.finalized.length === 0, 'S7b: cron yang akhirnya jalan tidak menduplikasi apa pun', JSON.stringify(r.data));

// Skenario 8 (H.8): cron berjalan DUA KALI
r = await rpc('cbt_auto_finalize_expired', [500]);
expect(r.ok && r.data.finalized.length === 0 && r.data.failed.length === 0, 'S8a: eksekusi kedua → kosong (idempoten)');
const resCount = (await q(`SELECT count(*) n FROM exam_results`))[0].n;
await rpc('cbt_auto_finalize_expired', [500]);
const resCount2 = (await q(`SELECT count(*) n FROM exam_results`))[0].n;
expect(resCount === resCount2, 'S8b: jumlah baris hasil tidak bertambah setelah cron berulang');

// Skenario 9 (H.9): dua proses finalisasi BERSAMAAN pada ujian yang sama
await rpc('cbt_admin_exam_reset', [examCron, 'Simulasi finalisasi ganda']);
await setUid(A.user_id);
await rpc('cbt_exam_start');
await q(`UPDATE participant_exams SET deadline_at = now() - interval '1 minute' WHERE id=$1`, [examCron]);
let f1 = await rpc('cbt_finalize_exam', [examCron, 'WAKTU_HABIS']);
let f2 = await rpc('cbt_finalize_exam', [examCron, 'WAKTU_HABIS']);
expect((f1.ok && !f1.already) && (f2.ok && f2.already === true), 'S9: finalisasi kedua → already=true (FOR UPDATE + cek status)', JSON.stringify({ f1: f1.ok, f2: f2.ok, already: f2.already }));
const dupN = (await q(`SELECT count(*) n FROM exam_results WHERE participant_exam_id=$1`, [examCron]))[0].n;
expect(dupN === 1, 'S9b: tepat SATU baris nilai — tidak tergandakan');

// Riwayat kegagalan cron terbaca (simulasi histori pg_cron)
await setUid(ADMIN);
await q(`INSERT INTO cron.job_run_details (jobid, status, start_time, end_time) VALUES
  ((SELECT jobid FROM cron.job WHERE jobname='cbt-auto-finalize'), 'succeeded', now() - interval '2 minute', now() - interval '2 minute' + interval '3 second'),
  ((SELECT jobid FROM cron.job WHERE jobname='cbt-auto-finalize'), 'failed',    now() - interval '1 minute', now() - interval '1 minute' + interval '3 second')`);
r = await rpc('cbt_admin_cron_status');
expect(r.ok && r.data.runs.length === 2 && r.data.last_failure !== null, 'Monitoring cron: riwayat eksekusi + kegagalan terbaca',
  r.ok ? JSON.stringify(r.data.runs) : `[${r.error}: ${r.message}]`);

// Skenario 10 (H.10): superadmin memeriksa hasil akhir
await setUid(ADMIN);
r = await rpc('cbt_admin_monitoring');
expect(r.ok && r.data.summary.pending_finalize === 0 && 'failed_finalize_24h' in r.data.summary,
  'S10a: monitoring menampilkan Finalisasi Tertunda & Gagal Diproses', JSON.stringify(r.data.summary));
r = await rpc('cbt_admin_dashboard');
expect('pending_finalize' in r.data.stats && 'failed_finalize_24h' in r.data.stats, 'S10b: dashboard punya kedua status baru');
r = await rpc('cbt_admin_results_list');
const cronScore = r.data.items.find((x) => x.exam_id === examCron);
expect(r.data.items.length === 2 && cronScore && cronScore.final_score !== null,
  'S10c: superadmin melihat hasil akhir; tidak ada peserta kehilangan nilai', JSON.stringify(r.data.items?.length));
r = await rpc('cbt_admin_run_finalize');
expect(r.ok && r.data.finalized.length === 0, 'S10d: tombol manual "Jalankan Finalisasi" berfungsi (idempoten)');

// ---------------------------------------------------------------------
// ---------------------------------------------------------------------
console.log('== 12. Provisioning akun auth (skema GoTrue asli: varchar) ==');
// cbt_provision_auth_user menulis auth.users + auth.identities (id VARCHAR);
// cbt_set_auth_password mengganti password + mencabut refresh_tokens
// (user_id VARCHAR) — meniru persis skema hosted Supabase.
const prov = await q(`SELECT cbt_provision_auth_user($1,$2,$3,$4) id`,
  ['provisi_test', 'Provision123', 'PESERTA', 'Peserta Provisi']);
const provId = prov[0]?.id;
const nUsers = (await q(`SELECT count(*) n FROM auth.users`))[0].n;
expect(!!provId && nUsers >= 1, 'S12a: provision membuat pengguna auth', JSON.stringify(prov));
const idn = (await q(`SELECT count(*) n FROM auth.identities WHERE user_id=$1`, [provId]))[0].n;
expect(idn === 1, 'S12b: auth.identities (id varchar) terisi tepat 1 baris', `idn=${idn}`);
await q(`INSERT INTO auth.refresh_tokens (user_id, token) VALUES ($1, 'tok-abc')`, [provId]);
await q(`SELECT cbt_set_auth_password($1,$2)`, [provId, 'PasswordBaru456']);
const tk = (await q(`SELECT count(*) n FROM auth.refresh_tokens WHERE user_id=$1`, [provId]))[0].n;
const pw = (await q(`SELECT encrypted_password FROM auth.users WHERE id=$1`, [provId]))[0].encrypted_password;
expect(tk === 0 && String(pw).startsWith('stub'), 'S12c: ganti password + cabut refresh token (user_id varchar)', JSON.stringify({ tk, pw: String(pw).slice(0, 8) }));
await q(`SELECT cbt_provision_auth_user($1,$2,$3,$4)`,
  ['provisi_test', 'Provision123', 'PESERTA', 'Peserta Provisi']);
const idn2 = (await q(`SELECT count(*) n FROM auth.identities WHERE user_id=$1`, [provId]))[0].n;
expect(idn2 === 1, 'S12d: provisi ulang → tidak menduplikasi identitas', `idn2=${idn2}`);

console.log(`\n===== HASIL: ${passed} PASSED, ${failed} FAILED =====`);
if (failures.length) failures.forEach((f) => console.log('  ✗ ' + f));
writeFileSync(path.join(DIR, 'results.json'), JSON.stringify({ passed, failed, failures }, null, 2));
process.exit(failed ? 1 : 0);
