// =====================================================================
// supabase/test/verify-exec-lock.mjs
// Validasi penguncian EXECUTE fungsi (009_exec_lock.sql):
//   * authenticated BOLEH memanggil fungsi peserta/admin (guard internal)
//   * authenticated/anon DITOLAK memanggil fungsi internal
//   * anon hanya boleh cbt_server_time
// Jalankan: cd supabase/test && npm i @electric-sql/pglite && node verify-exec-lock.mjs
// =====================================================================
import { PGlite } from '@electric-sql/pglite';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const DIR = path.dirname(fileURLToPath(import.meta.url));
const SUPA = path.resolve(DIR, "..");
const P = (f) => readFileSync(path.join(SUPA, f), 'utf8')
  .replace(/CREATE EXTENSION IF NOT EXISTS pgcrypto;/g, '')
  .replace(/CREATE EXTENSION IF NOT EXISTS pg_cron;/g, '');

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

const db = new PGlite();
for (const f of ['test/stub_auth.sql','test/stub_cron.sql','001_schema.sql','002_rls.sql','003_rpc_core.sql','004_rpc_peserta.sql','005_rpc_admin_people.sql','006_rpc_admin_bank.sql','007_rpc_admin_ops.sql','008_cron.sql','009_exec_lock.sql','010_seed_superadmin.sql']) {
  for (const st of splitSQL(P(f))) await db.query(st);
}

let pass = 0, fail = 0;
function expect(cond, name) {
  if (cond) { pass++; console.log(`  PASS ${name}`); }
  else { fail++; console.log(`  FAIL ${name}`); }
}

async function asRole(role, uid, fn, args = {}) {
  // Jalankan RPC dalam peran tertentu (SET ROLE) — meniru PostgREST
  try {
    await db.query(`SELECT set_config('role', $1, false)`, [role]);
    await db.query(`SELECT set_config('cbt.uid', $1, false)`, [uid || '']);
    const keys = Object.keys(args);
    const ph = keys.map((k) => `${k} => $${keys.indexOf(k) + 1}`).join(', ');
    const r = await db.query(`SELECT public.${fn}(${ph}) AS result`, keys.map((k) => args[k]));
    await db.query(`RESET ROLE;`);
    return { ok: true, data: r.rows[0]?.result };
  } catch (e) {
    await db.query(`RESET ROLE;`).catch(() => {});
    return { ok: false, error: String(e.message || e) };
  }
}

// superadmin uid
const adm = (await db.query(`SELECT id FROM users WHERE role='SUPERADMIN' LIMIT 1`)).rows[0].id;
// peserta pembanding (tanpa profil): uid dummy
const dummy = '00000000-0000-0000-0000-0000000000aa';

console.log('== authenticated (peserta) ==');
let r = await asRole('authenticated', dummy, 'cbt_participant_me');
expect(r.ok && r.data.ok === false && r.data.error === 'FORBIDDEN', 'cbt_participant_me: EXECUTE diizinkan, guard FORBIDDEN utk non-peserta');
r = await asRole('authenticated', dummy, 'cbt_admin_dashboard');
expect(r.ok && r.data.ok === false && r.data.error === 'FORBIDDEN', 'cbt_admin_dashboard: EXECUTE diizinkan, guard FORBIDDEN');
r = await asRole('authenticated', dummy, 'cbt_finalize_exam', { p_exam: '00000000-0000-0000-0000-000000000000', p_reason: 'PESERTA' });
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_finalize_exam (internal): DITOLAK permission denied');
r = await asRole('authenticated', dummy, 'cbt_provision_auth_user', { p_username: 'hacker', p_password: '12345678', p_role: 'SUPERADMIN' });
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_provision_auth_user (internal): DITOLAK');
r = await asRole('authenticated', dummy, 'cbt_set_auth_password', { p_auth_id: '00000000-0000-0000-0000-000000000000', p_password: '12345678' });
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_set_auth_password (internal): DITOLAK');
r = await asRole('authenticated', dummy, 'cbt_audit', { p_action: 'FAKE' });
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_audit (internal): DITOLAK — tidak bisa memalsukan log');
r = await asRole('authenticated', dummy, 'cbt_generate_snapshot', { p_exam: '00000000-0000-0000-0000-000000000000', p_participant: '00000000-0000-0000-0000-000000000000', p_pkg: '00000000-0000-0000-0000-000000000000', p_random: true });
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_generate_snapshot (internal): DITOLAK');

console.log('== anon ==');
r = await asRole('anon', null, 'cbt_server_time');
expect(r.ok && r.data.ok === true, 'cbt_server_time: anon diizinkan (sinkronisasi jam login)');
r = await asRole('anon', null, 'cbt_me');
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_me: anon DITOLAK');
r = await asRole('anon', null, 'cbt_participant_me');
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_participant_me: anon DITOLAK');
r = await asRole('anon', null, 'cbt_admin_participants_list');
expect(!r.ok && /permission denied/i.test(r.error), 'cbt_admin_participants_list: anon DITOLAK');

console.log('== superadmin (via authenticated + uid admin) ==');
r = await asRole('authenticated', adm, 'cbt_admin_dashboard');
expect(r.ok && r.data.ok === true, 'cbt_admin_dashboard: superadmin boleh');
r = await asRole('authenticated', adm, 'cbt_is_superadmin');
expect(r.ok && r.data === true, 'cbt_is_superadmin: true untuk admin');

console.log('== SELECT langsung tabel (RLS, peran authenticated) ==');
async function selAs(role, uid, sql, args = []) {
  try {
    await db.query(`SELECT set_config('role', $1, false)`, [role]);
    await db.query(`SELECT set_config('cbt.uid', $1, false)`, [uid || '']);
    const r = await db.query(sql, args);
    await db.query(`RESET ROLE;`);
    return { n: r.rows.length };
  } catch (e) { await db.query(`RESET ROLE;`).catch(() => {}); return { err: String(e.message || e) }; }
}
let s = await selAs('authenticated', dummy, 'SELECT count(*) c FROM questions');
expect(s.err && /permission denied/i.test(s.err), 'SELECT questions (kunci jawaban): DITOLAK');
s = await selAs('authenticated', dummy, 'SELECT count(*) c FROM participant_exam_questions');
expect(s.err && /permission denied/i.test(s.err), 'SELECT snapshot soal (kunci): DITOLAK');
s = await selAs('authenticated', dummy, 'SELECT count(*) c FROM users');
expect(s.err && /permission denied/i.test(s.err), 'SELECT users: DITOLAK (identitas hanya via RPC)');
s = await selAs('authenticated', dummy, 'SELECT count(*) c FROM formations');
expect(!s.err && s.n === 1, 'SELECT formations (non-sensitif): diizinkan RLS');

console.log(`\n===== HASIL: ${pass} PASSED, ${fail} FAILED =====`);
process.exit(fail ? 1 : 0);
