// =====================================================================
// TEST-CBT SIREK :: supabase/test/verify-42725-fix.mjs
// Reproduksi & verifikasi ERROR 42725 ("function cbt_provision_auth_user
// (...) is not unique") yang terjadi saat menjalankan 010 di database
// produksi yang memuat overload legacy 4-argumen dari SQL pra-audit.
//
// Simulasi = database produksi pengguna:
//   1) migrasi revisi 001→003 terpasang (signature kanonik 5 argumen)
//   2) overload legacy 4-argumen dari SQL lama MASIH ADA
// Urutan pengujian:
//   A. panggilan 4-argumen literal   → HARUS gagal 42725 (reproduksi)
//   B. panggilan 5-argumen eksplisit → HARUS berhasil (patch 010)
//   C. blok pembersih dari 003       → HARUS menghapus tepat 1 overload
//   D. panggilan 4-argumen literal ulang → HARUS berhasil (via DEFAULT)
//   E. isi lengkap 010 (INSERT users + verifikasi) → HARUS 1 baris aktif
//   F. idempotensi: jalankan blok pembersih + 010 sekali lagi → aman
// Jalankan: node supabase/test/verify-42725-fix.mjs
// =====================================================================
import { PGlite } from '@electric-sql/pglite';
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const SUPA = path.resolve(DIR, '..');
const P = (f) => readFileSync(path.join(SUPA, f), 'utf8')
  .replace(/CREATE EXTENSION IF NOT EXISTS pgcrypto;/g, '-- [uji lokal] pgcrypto → stub')
  .replace(/CREATE EXTENSION IF NOT EXISTS pg_cron;/g, '-- [uji lokal] pg_cron → stub');

const db = new PGlite();
let passed = 0, failed = 0; const failures = [];
function expect(cond, name, extra = '') {
  if (cond) { passed++; console.log(`  ✅ ${name}`); }
  else { failed++; failures.push(name + (extra ? ` — ${extra}` : '')); console.log(`  ❌ ${name}${extra ? ' — ' + extra : ''}`); }
}
const q = async (sql, args = []) => (await db.query(sql, args)).rows;

// Pecah SQL menjadi statement individual — aman terhadap $$...$$ dan ''.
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
async function execFile(sql) { for (const st of splitSQL(sql)) await db.query(st); }

console.log('== 0. Setup: stub auth + migrasi 001→003 (kanonik 5 argumen) ==');
await execFile(P('test/stub_auth.sql'));
await execFile(P('test/stub_cron.sql'));
await execFile(P('001_schema.sql'));
await execFile(P('002_rls.sql'));
await execFile(P('003_rpc_core.sql'));
const pre = await q(`SELECT count(*) n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public' AND p.proname='cbt_provision_auth_user'`);
expect(pre[0].n === 1, 'Patch di 003: pemasangan segar hanya menghasilkan 1 signature kanonik', `aktual=${pre[0].n}`);

console.log('== 1. Simulasi DB produksi: tambahkan overload LEGACY 4-argumen ==');
// Body forwarding — cukup untuk simulasi resolusi signature produksi.
await db.query(`
CREATE FUNCTION cbt_provision_auth_user(
  p_username text, p_password text, p_role text, p_full_name text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, extensions AS $$
BEGIN
  RETURN public.cbt_provision_auth_user(p_username, p_password, p_role, p_full_name, NULL);
END $$;`);
const overloads = await q(`SELECT pg_get_functiondef(p.oid) def
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public' AND p.proname='cbt_provision_auth_user'`);
expect(overloads.length === 2, 'DB berisi 2 overload (kanonik + legacy)', `aktual=${overloads.length}`);

console.log('== 2a. Reproduksi error pengguna: panggilan 4-argumen literal ==');
let errA = '';
try { await db.query(`SELECT cbt_provision_auth_user('superadmin', 'CBTSIREK2026##', 'SUPERADMIN', 'Superadmin Utama')`); }
catch (e) { errA = String(e.message || e); }
expect(/is not unique|42725/i.test(errA), 'Reproduksi: 4 argumen literal → ERROR 42725', errA || 'TIDAK error?!');

console.log('== 2b. Patch 010: panggilan 5-argumen eksplisit + cast ::text ==');
const rB = await q(`SELECT cbt_provision_auth_user('superadmin'::text, 'CBTSIREK2026##'::text,
                    'SUPERADMIN'::text, 'Superadmin Utama'::text, NULL::text) id`);
expect(rB.length === 1 && rB[0].id, '5 argumen eksplisit → unik, akun dibuat');
const authRow = await q(`SELECT email, raw_user_meta_data->>'role' role
  FROM auth.users WHERE lower(email)='superadmin@cbt-sirek.kukar.id'`);
expect(authRow.length === 1 && authRow[0].role === 'SUPERADMIN',
  'auth.users terisi: superadmin@cbt-sirek.kukar.id (role SUPERADMIN)');

console.log('== 2c. Blok pembersih dari 003 (kutip persis) ==');
const cleaner = `DO $drop_legacy_overload$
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
END $drop_legacy_overload$;`;
await db.query(cleaner);
const after = await q(`SELECT count(*) n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname='public' AND p.proname='cbt_provision_auth_user'`);
expect(after[0].n === 1, 'Setelah blok pembersih: tersisa 1 signature kanonik', `aktual=${after[0].n}`);

console.log('== 2d. Panggilan 4-argumen literal kini berhasil (via DEFAULT) ==');
await db.query(`SELECT cbt_provision_auth_user('p4arg', 'Password4##', 'PESERTA', 'Empat Argumen')`);
expect(true, '4 argumen literal → berhasil setelah legacy dihapus');

console.log('== 2e. Isi lengkap 010 (INSERT users + verifikasi) ==');
await execFile(P('010_seed_superadmin.sql'));
const sa = await q(`SELECT u.username, u.role, u.is_active, u.full_name
  FROM users u WHERE u.role='SUPERADMIN' AND u.deleted_at IS NULL`);
expect(sa.length === 1 && sa[0].username === 'superadmin' && sa[0].is_active === true,
  '010 selesai: 1 superadmin aktif di tabel users');

console.log('== 2f. Idempotensi: jalankan ulang blok pembersih + 010 ==');
await db.query(cleaner);
await execFile(P('010_seed_superadmin.sql'));
const sa2 = await q(`SELECT count(*) n FROM users WHERE role='SUPERADMIN' AND deleted_at IS NULL`);
expect(sa2[0].n === 1, 'Jalankan ulang: tetap 1 superadmin (tidak duplikat, tidak error)');

console.log('== 2g. Regresi pipeline peserta: create peserta via RPC admin ==');
// Muat sisa migrasi (004–008) seperti run-tests.mjs, lalu uji pemanggil
// 5-argumen internal yang tidak boleh rusak oleh penghapusan overload.
await execFile(P('004_rpc_peserta.sql'));
await execFile(P('005_rpc_admin_people.sql'));
await execFile(P('006_rpc_admin_bank.sql'));
await execFile(P('007_rpc_admin_ops.sql'));
await execFile(P('008_cron.sql'));
// Sesi superadmin wajib aktif sebelum memanggil RPC admin (cbt_guard_admin).
await q(`SELECT set_config('cbt.uid', (SELECT id::text FROM auth.users
  WHERE lower(email)='superadmin@cbt-sirek.kukar.id'), false)`);
const mkRaw = await db.query(`SELECT cbt_admin_participant_save($1) r`,
  [JSON.stringify({ full_name: 'Peserta Uji X', participant_code: 'REG-X1',
                    email: 'pesertax1@contoh.id', password: 'TestPass123##', formation_id: '' })]);
const mk = typeof mkRaw.rows[0]?.r === 'string' ? JSON.parse(mkRaw.rows[0].r) : mkRaw.rows[0]?.r;
expect(mk?.ok === true, 'cbt_admin_participant_save tetap berfungsi (pemanggil 5-argumen)',
  JSON.stringify(mk).slice(0, 200));
const px = await q(`SELECT a.email FROM auth.users a WHERE a.email='pesertax1@contoh.id'`);
expect(px.length === 1, 'Peserta uji: akun auth dengan email nyata terbentuk');

console.log('== 2h. Regresi login superadmin ==');
await q(`SELECT set_config('cbt.uid', (SELECT id::text FROM auth.users
  WHERE lower(email)='superadmin@cbt-sirek.kukar.id'), false)`);
const meRes = await q(`SELECT cbt_me() r`);
const meObj = typeof meRes[0]?.r === 'string' ? JSON.parse(meRes[0].r) : meRes[0]?.r;
expect(meObj?.ok === true && meObj?.data?.user?.role === 'SUPERADMIN', 'cbt_me → role SUPERADMIN', JSON.stringify(meObj).slice(0, 120));
// Sesi peserta uji X (email nyata) — pipeline email login end-to-end.
await q(`SELECT set_config('cbt.uid', (SELECT id::text FROM auth.users
  WHERE lower(email)='pesertax1@contoh.id'), false)`);
const meX = await q(`SELECT cbt_me() r`);
const meXObj = typeof meX[0]?.r === 'string' ? JSON.parse(meX[0].r) : meX[0]?.r;
expect(meXObj?.ok === true && meXObj?.data?.user?.role === 'PESERTA', 'cbt_me peserta uji (email nyata) → ok', JSON.stringify(meXObj).slice(0, 120));

const results = { passed, failed, failures };
writeFileSync(path.join(DIR, 'results-42725.json'), JSON.stringify(results, null, 2));
console.log(`\n${'='.repeat(70)}\nHASIL: ${passed} lulus, ${failed} gagal\n${failures.length ? failures.map(f => '  - ' + f).join('\n') : ''}`);
process.exit(failed ? 1 : 0);
