// =====================================================================
// TEST-CBT SIREK :: assets/js/cbt-api.js — LAPISAN TRANSPORT SUPABASE
// ---------------------------------------------------------------------
// Pengganti adaptor Vercel `api/[[...path]].js` untuk hosting GitHub
// Pages (statis murni — tidak ada kode server).
//
// Peran berkas ini HANYA penerus (translator):
//   api('PUT', '/api/participant/exam/answer', {...})
//     → sb.rpc('cbt_exam_answer', { p_question:…, p_label:…, … })
//
// SELURUH logika bisnis, validasi, otorisasi, penilaian, dan penguncian
// ujian tetap berada di database Supabase (fungsi cbt_* SECURITY DEFINER
// + Row Level Security). Frontend tidak menambahkan keputusan keamanan.
//
// AUTENTIKASI:
//   * Login memakai Supabase Auth (GoTrue) — signInWithPassword dengan
//     email sintetis <username>@AUTH_EMAIL_DOMAIN (aturan identik dengan
//     fungsi SQL cbt_auth_email dan adaptor lama).
//   * Sesi dikelola supabase-js: refresh token otomatis, dan pemulihan
//     sesi saat halaman di-refresh. supabase-js menyimpan HANYA token
//     sesi di localStorage (mekanisme standar Supabase Auth di aplikasi
//     statis) — TIDAK ADA data aplikasi di penyimpanan browser; seluruh
//     data aplikasi berada di Supabase PostgreSQL.
//   * Tidak ada service_role key di berkas ini maupun di frontend lain.
//
// KONTRAK KELUARAN identik dengan adaptor lama:
//   berhasil  → nilai `data` dari amplop RPC {"ok":true,"data":…}
//   gagal     → throw ApiError(status, code, message, extra)
// =====================================================================

(function () {
  'use strict';

  const cfg = window.CBT_CONFIG || {};

  class ApiError extends Error {
    constructor(status, code, message, extra) {
      super(message || code);
      this.status = status; this.code = code; this.extra = extra || {};
    }
  }

  const SUPA_URL = String(cfg.SUPABASE_URL || '').replace(/\/+$/, '');
  const SUPA_KEY = String(cfg.SUPABASE_ANON_KEY || '');
  const AUTH_DOMAIN = String(cfg.AUTH_EMAIL_DOMAIN || 'cbt-sirek.kukar.id');

  const PLACEHOLDER = /^(ISI-|$)/i;
  // AUTH_EMAIL_DOMAIN wajib berupa DOMAIN (mis. "cbt-sirek.kukar.id"),
  // BUKAN alamat e-mail lengkap. Kesalahan umum: mengisi field ini dengan
  // e-mail (mengandung "@") → username dipetakan ke e-mail sintetis yang
  // tidak pernah ada di Supabase Auth → login selalu 400 invalid_credentials
  // padahal akun & password benar. Guard ini membuat kesalahan tersebut
  // muncul sebagai pesan konfigurasi yang jelas, bukan "password salah".
  function authDomainOk() {
    const d = String(AUTH_DOMAIN || '').trim();
    return !d.includes('@') && /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/i.test(d);
  }
  function configProblem() {
    if (!/^https:\/\/.+/.test(SUPA_URL) && !/^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(SUPA_URL)) {
      return 'SUPABASE_URL belum benar (harus https://<ref>.supabase.co).';
    }
    if (SUPA_KEY.length <= 20 || PLACEHOLDER.test(SUPA_KEY)) {
      return 'SUPABASE_ANON_KEY belum diisi (Dashboard Supabase → Settings → API → anon public).';
    }
    if (!authDomainOk()) {
      return `AUTH_EMAIL_DOMAIN harus DOMAIN e-mail sintetis, identik dengan fungsi SQL cbt_auth_email (mis. 'cbt-sirek.kukar.id') — BUKAN alamat e-mail. Nilai saat ini "${AUTH_DOMAIN}" mengandung '@' sehingga login selalu gagal.`;
    }
    return null;
  }
  function configured() {
    return configProblem() === null;
  }

  // Identitas login: EMAIL (peserta) / username (panitia) → email GoTrue.
  // REVISI EMAIL-LOGIN: peserta login dengan email nyata isi Superadmin;
  // input tanpa '@' dipetakan ke domain sintetis (akun panitia & legacy).
  function authEmail(u) {
    const s = String(u || '').trim().toLowerCase();
    return s.includes('@') ? s : `${s}@${AUTH_DOMAIN}`;
  }

  let sb = null;
  function client() {
    if (!sb) {
      if (!window.supabase || !window.supabase.createClient) {
        throw new ApiError(500, 'SDK_MISSING', 'Pustaka supabase-js gagal dimuat (assets/js/vendor/supabase.umd.js).');
      }
      sb = window.supabase.createClient(SUPA_URL, SUPA_KEY, {
        auth: {
          persistSession: true,        // sesi bertahan saat halaman di-refresh
          autoRefreshToken: true,      // refresh token diperbarui otomatis
          detectSessionInUrl: false,
        },
      });
    }
    return sb;
  }

  // ---------------------------------------------------------------------
  // Peta endpoint REST lama → fungsi RPC + named args (kontrak SQL 003–007)
  // ---------------------------------------------------------------------
  const num = (v, d) => { const n = parseInt(v, 10); return Number.isFinite(n) ? n : d; };
  const orNull = (v) => (v && v !== 'null' ? v : null);

  const ROUTES = [
    // ---------- PESERTA ----------
    { m: 'GET',  p: /^\/api\/participant\/me$/,               fn: 'cbt_participant_me',            args: () => ({}) },
    { m: 'POST', p: /^\/api\/participant\/exam\/start$/,      fn: 'cbt_exam_start',                args: (_q, _b) => ({ p_ip: null, p_ua: ua() }) },
    { m: 'GET',  p: /^\/api\/participant\/exam$/,             fn: 'cbt_exam_get',                  args: () => ({}) },
    { m: 'PUT',  p: /^\/api\/participant\/exam\/answer$/,     fn: 'cbt_exam_answer',               args: (_q, b) => ({ p_question: b.exam_question_id, p_label: b.selected_label ?? null, p_marked: !!b.is_marked, p_confirmed: !!b.is_confirmed, p_ip: null, p_ua: ua() }) },
    { m: 'POST', p: /^\/api\/participant\/exam\/heartbeat$/,  fn: 'cbt_exam_heartbeat',            args: () => ({}) },
    { m: 'POST', p: /^\/api\/participant\/exam\/finish$/,     fn: 'cbt_exam_finish',               args: (_q, _b) => ({ p_ip: null, p_ua: ua() }) },
    { m: 'GET',  p: /^\/api\/participant\/result$/,           fn: 'cbt_participant_result',        args: () => ({}) },
    // ---------- ADMIN: peserta ----------
    { m: 'GET',  p: /^\/api\/admin\/participants$/,           fn: 'cbt_admin_participants_list',   args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 20), p_search: q.get('search') || '', p_formation_id: orNull(q.get('formation_id')), p_status: q.get('status') || '', p_exam_status: q.get('exam_status') || '' }) },
    { m: 'POST', p: /^\/api\/admin\/participants$/,           fn: 'cbt_admin_participant_save',    args: (_q, b) => ({ p_body: b }) },
    { m: 'GET',  p: /^\/api\/admin\/participants\/export$/,   fn: 'cbt_admin_participants_export', args: () => ({}) },
    { m: 'POST', p: /^\/api\/admin\/participants\/import$/,   fn: 'cbt_admin_participants_import', args: (_q, b) => ({ p_rows: b.rows || [], p_delete_missing: !!b.delete_missing }) },
    { m: 'GET',  p: /^\/api\/admin\/participants\/([\w-]{36})$/, fn: 'cbt_admin_participant_get',  args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    { m: 'PUT',  p: /^\/api\/admin\/participants\/([\w-]{36})$/, fn: 'cbt_admin_participant_save', args: (_q, b, mm) => ({ p_body: { ...b, id: mm[1] } }) },
    { m: 'DELETE', p: /^\/api\/admin\/participants\/([\w-]{36})$/, fn: 'cbt_admin_participant_delete', args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/participants\/([\w-]{36})\/reset-password/, fn: 'cbt_admin_participant_reset_password', args: (_q, b, mm) => ({ p_id: mm[1], p_password: b.password }) },
    { m: 'POST', p: /^\/api\/admin\/participants\/([\w-]{36})\/toggle-active/, fn: 'cbt_admin_participant_toggle_active', args: (_q, b, mm) => ({ p_id: mm[1], p_active: !!b.active }) },
    // ---------- ADMIN: formasi ----------
    { m: 'GET',  p: /^\/api\/admin\/formations$/,             fn: 'cbt_admin_formations_list',     args: (q) => ({ p_active_only: q.get('active') === '1' }) },
    { m: 'POST', p: /^\/api\/admin\/formations$/,             fn: 'cbt_admin_formation_save',      args: (_q, b) => ({ p_body: b }) },
    { m: 'PUT',  p: /^\/api\/admin\/formations\/([\w-]{36})$/, fn: 'cbt_admin_formation_save',     args: (_q, b, mm) => ({ p_body: { ...b, id: mm[1] } }) },
    { m: 'DELETE', p: /^\/api\/admin\/formations\/([\w-]{36})$/, fn: 'cbt_admin_formation_delete', args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    // ---------- ADMIN: akun superadmin ----------
    { m: 'GET',  p: /^\/api\/admin\/admins$/,                 fn: 'cbt_admin_admins_list',         args: () => ({}) },
    { m: 'POST', p: /^\/api\/admin\/admins$/,                 fn: 'cbt_admin_admin_save',          args: (_q, b) => ({ p_body: b }) },
    { m: 'PUT',  p: /^\/api\/admin\/admins\/([\w-]{36})$/,    fn: 'cbt_admin_admin_save',          args: (_q, b, mm) => ({ p_body: { ...b, id: mm[1] } }) },
    { m: 'DELETE', p: /^\/api\/admin\/admins\/([\w-]{36})$/,  fn: 'cbt_admin_admin_delete',        args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/admins\/([\w-]{36})\/reset-password/, fn: 'cbt_admin_admin_reset_password', args: (_q, b, mm) => ({ p_id: mm[1], p_password: b.password }) },
    // ---------- ADMIN: bank soal ----------
    { m: 'GET',  p: /^\/api\/admin\/questions$/,              fn: 'cbt_admin_questions_list',      args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 20), p_type: q.get('type') || '', p_search: q.get('search') || '', p_formation_id: orNull(q.get('formation_id')), p_difficulty: q.get('difficulty') || '', p_active: q.get('active') || '' }) },
    { m: 'POST', p: /^\/api\/admin\/questions$/,              fn: 'cbt_admin_question_save',       args: (_q, b) => ({ p_body: b }) },
    { m: 'PUT',  p: /^\/api\/admin\/questions\/([\w-]{36})$/, fn: 'cbt_admin_question_save',       args: (_q, b, mm) => ({ p_body: { ...b, id: mm[1] } }) },
    { m: 'DELETE', p: /^\/api\/admin\/questions\/([\w-]{36})$/, fn: 'cbt_admin_question_delete',  args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/questions\/import$/,      fn: 'cbt_admin_questions_import',    args: (_q, b) => ({ p_rows: b.rows || [] }) },
    { m: 'GET',  p: /^\/api\/admin\/questions\/export$/,      fn: 'cbt_admin_questions_export',    args: () => ({}) },
    // ---------- ADMIN: paket soal ----------
    { m: 'GET',  p: /^\/api\/admin\/packages$/,               fn: 'cbt_admin_packages_list',       args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 20), p_search: q.get('search') || '', p_formation_id: orNull(q.get('formation_id')) }) },
    { m: 'GET',  p: /^\/api\/admin\/packages\/([\w-]{36})$/,  fn: 'cbt_admin_package_get',         args: (_q, _b, mm) => ({ p_participant_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/packages\/save$/,         fn: 'cbt_admin_package_save',        args: (_q, b) => ({ p_body: b }) },
    { m: 'POST', p: /^\/api\/admin\/packages\/([\w-]{36})\/lock$/, fn: 'cbt_admin_package_lock',    args: (_q, _b, mm) => ({ p_participant_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/packages\/([\w-]{36})\/unlock$/, fn: 'cbt_admin_package_unlock', args: (_q, _b, mm) => ({ p_participant_id: mm[1] }) },
    { m: 'POST', p: /^\/api\/admin\/packages\/generate-formation$/, fn: 'cbt_admin_package_generate_formation', args: (_q, b) => ({ p_formation_id: b.formation_id }) },
    // ---------- ADMIN: jadwal ----------
    { m: 'GET',  p: /^\/api\/admin\/schedules$/,              fn: 'cbt_admin_schedules_list',      args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 20), p_search: q.get('search') || '', p_status: q.get('status') || '' }) },
    { m: 'POST', p: /^\/api\/admin\/schedules$/,              fn: 'cbt_admin_schedule_save',       args: (_q, b) => ({ p_body: b }) },
    { m: 'GET',  p: /^\/api\/admin\/schedules\/([\w-]{36})$/, fn: 'cbt_admin_schedule_get',        args: (_q, _b, mm) => ({ p_id: mm[1] }) },
    { m: 'PUT',  p: /^\/api\/admin\/schedules\/([\w-]{36})$/, fn: 'cbt_admin_schedule_save',       args: (_q, b, mm) => ({ p_body: { ...b, id: mm[1] } }) },
    { m: 'POST', p: /^\/api\/admin\/schedules\/([\w-]{36})\/cancel$/, fn: 'cbt_admin_schedule_cancel', args: (_q, b, mm) => ({ p_id: mm[1], p_reason: b.reason }) },
    { m: 'POST', p: /^\/api\/admin\/schedules\/([\w-]{36})\/status$/, fn: 'cbt_admin_schedule_status', args: (_q, b, mm) => ({ p_id: mm[1], p_status: b.status }) },
    // ---------- ADMIN: hasil ----------
    { m: 'GET',  p: /^\/api\/admin\/results$/,                fn: 'cbt_admin_results_list',        args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 20), p_search: q.get('search') || '', p_formation_id: orNull(q.get('formation_id')), p_schedule_id: orNull(q.get('schedule_id')), p_status: q.get('status') || '' }) },
    { m: 'GET',  p: /^\/api\/admin\/results\/export$/,        fn: 'cbt_admin_results_export',      args: () => ({}) },
    { m: 'GET',  p: /^\/api\/admin\/results\/([\w-]{36})$/,   fn: 'cbt_admin_result_get',          args: (_q, _b, mm) => ({ p_exam_id: mm[1] }) },
    // ---------- ADMIN: lainnya ----------
    { m: 'GET',  p: /^\/api\/admin\/dashboard$/,              fn: 'cbt_admin_dashboard',           args: () => ({}) },
    { m: 'GET',  p: /^\/api\/admin\/monitoring$/,             fn: 'cbt_admin_monitoring',          args: () => ({}) },
    { m: 'GET',  p: /^\/api\/admin\/settings$/,               fn: 'cbt_admin_settings_get',        args: () => ({}) },
    { m: 'PUT',  p: /^\/api\/admin\/settings$/,               fn: 'cbt_admin_settings_put',        args: (_q, b) => ({ p_body: b }) },
    { m: 'GET',  p: /^\/api\/admin\/audit-logs$/,             fn: 'cbt_admin_audit_list',          args: (q) => ({ p_page: num(q.get('page'), 1), p_per_page: num(q.get('per_page'), 30), p_action: q.get('action') || '', p_search: q.get('search') || '' }) },
    { m: 'GET',  p: /^\/api\/admin\/backup$/,                 fn: 'cbt_admin_backup',              args: () => ({}) },
    { m: 'POST', p: /^\/api\/admin\/exams\/([\w-]{36})\/reset$/, fn: 'cbt_admin_exam_reset',       args: (_q, b, mm) => ({ p_exam_id: mm[1], p_reason: b.reason }) },
    // ---------- ADMIN: cron & finalisasi otomatis ----------
    { m: 'GET',  p: /^\/api\/admin\/cron\/status$/,           fn: 'cbt_admin_cron_status',         args: () => ({}) },
    { m: 'POST', p: /^\/api\/admin\/cron\/run$/,              fn: 'cbt_admin_run_finalize',        args: () => ({}) },
    // ---------- PUBLIK ----------
    { m: 'GET',  p: /^\/api\/time$/,                          fn: 'cbt_server_time',               args: () => ({}) },
  ];

  function ua() {
    try { return (navigator.userAgent || '').slice(0, 280) || null; } catch { return null; }
  }

  // ---------------------------------------------------------------------
  // Inti: panggilan RPC dengan penanganan error yang identik adaptor lama
  // ---------------------------------------------------------------------
  let onUnauthorized = null;   // hook dari app.js (clearSession + redirect)
  function sessionExpired() {
    if (onUnauthorized) { try { onUnauthorized(); } catch { /* diam */ } }
  }

  async function callRpc(fn, args) {
    const c = client();
    const { data, error } = await c.rpc(fn, args || {});
    if (error) {
      const msg = String(error.message || '');
      const status = error.status || 0;
      // JWT kedaluwarsa / tidak valid → sesi berakhir (401)
      if (status === 401 || status === 403 && /JWT|expired|invalid/i.test(msg) || /PGRST30[12]/.test(error.code || '')) {
        sessionExpired();
        throw new ApiError(401, 'UNAUTHENTICATED', 'Sesi berakhir. Silakan login ulang.');
      }
      throw new ApiError(500, 'RPC', msg || 'Panggilan database gagal.');
    }
    return data;
  }

  function throwEnvelope(R) {
    // Amplop gagal dari fungsi SQL: {"ok":false,"status":409,"error":"…","message":"…", …}
    throw new ApiError((R && R.status) || 400, (R && R.error) || 'ERROR',
      (R && R.message) || 'Terjadi kesalahan.', R || {});
  }

  async function api(method, path, body, opts = {}) {
    if (!configured()) {
      throw new ApiError(500, 'CONFIG',
        `Konfigurasi backend belum benar: ${configProblem()} Perbaiki assets/js/config.js lalu muat ulang halaman.`);
    }
    const [pathOnly, queryStr] = String(path).split('?');
    const norm = pathOnly.replace(/\/+$/, '') || '/api';
    const q = new URLSearchParams(queryStr || '');

    // ---------- PUBLIK / AUTH KHUSUS ----------
    if (norm === '/api/time') {
      const R = await callRpc('cbt_server_time', {});
      return R && R.data !== undefined ? R.data : R;
    }

    // ---------- TERPROTEKSI ----------
    const route = ROUTES.find((r) => r.p.test(norm) && r.m === method);
    if (!route) throw new ApiError(404, 'NOT_FOUND', 'Endpoint tidak dikenal.');

    let R;
    try {
      R = await callRpc(route.fn, route.args(q, body || {}, norm.match(route.p) || []));
    } catch (e) {
      if (e instanceof ApiError) throw e;
      throw new ApiError(0, 'OFFLINE', 'Tidak dapat terhubung ke server. Periksa koneksi internet.', { cause: String(e && e.message || e) });
    }
    if (!R || R.ok !== true) throwEnvelope(R);
    return R.data !== undefined ? R.data : R;
  }

  // ---------------------------------------------------------------------
  // AUTH: login / restore / logout / health
  // ---------------------------------------------------------------------
  async function login(username, password) {
    if (!configured()) {
      throw new ApiError(500, 'CONFIG',
        `Konfigurasi backend belum benar: ${configProblem()} Perbaiki assets/js/config.js lalu muat ulang halaman.`);
    }
    const c = client();
    const email = authEmail(username);
    const { data, error } = await c.auth.signInWithPassword({ email, password: String(password || '') });
    if (error || !data || !data.session) {
      // Batas laju Supabase Auth (mis. ratusan peserta login serentak dari
      // satu jaringan) → 429: pesan jelas + MUNGKIN dicoba lagi, bukan
      // "password salah" yang menyesatkan.
      if (error && error.status === 429) {
        throw new ApiError(429, 'RATE_LIMIT',
          'Terlalu banyak percobaan login dalam waktu singkat. Tunggu ±30 detik lalu coba lagi. (Jika terjadi saat serentak, panitia harus menaikkan Rate Limit Auth di Dashboard Supabase.)');
      }
      // Pesan seragam — mencegah pengintaian keberadaan akun (user enumeration)
      throw new ApiError(401, 'LOGIN_FAIL', 'Email atau password salah.');
    }
    const { data: me } = await c.rpc('cbt_me');
    const meR = me;
    if (!meR || meR.ok !== true) {
      // akun nonaktif / profil hilang → tolak & matikan sesi
      await c.auth.signOut().catch(() => {});
      throw new ApiError(meR && meR.status === 403 ? 403 : 401,
        (meR && meR.error) || 'LOGIN_FAIL', (meR && meR.message) || 'Login gagal.');
    }
    // rpc() mengembalikan PostgrestBuilder (thenable tanpa .catch) —
    // bungkus Promise.resolve agar fire-and-forget tetap aman.
    Promise.resolve(c.rpc('cbt_login_touch', { p_ok: true, p_ip: null, p_ua: ua() })).catch(() => {});
    return meR.data;
  }

  async function restoreSession() {
    if (!configured()) return null;
    const c = client();
    const { data } = await c.auth.getSession();
    if (!data || !data.session) return null;
    const { data: me } = await c.rpc('cbt_me');
    if (me && me.ok === true) return me.data;
    await c.auth.signOut().catch(() => {});
    return null;
  }

  async function logout() {
    if (!configured()) return;
    const c = client();
    try { await c.rpc('cbt_login_touch', { p_ok: false, p_ip: null, p_ua: ua() }); } catch { /* diam */ }
    await c.auth.signOut().catch(() => {});
  }

  async function healthCheck() {
    // Menggantikan /api/health: periksa konfigurasi + RPC waktu server.
    if (!configured()) {
      return { ok: false, message: `Konfigurasi backend belum lengkap: ${configProblem()} Buka assets/js/config.js, perbaiki, lalu muat ulang halaman.` };
    }
    try {
      const R = await callRpc('cbt_server_time', {});
      if (R && R.ok === true && R.data && R.data.server_time) return { ok: true, message: '' };
      return { ok: false, message: 'Database menjawab tetapi bentuk RPC tidak dikenal — pastikan migration SQL 001–010 sudah dijalankan berurutan di Supabase SQL Editor.' };
    } catch (e) {
      if (e && e.code === 'OFFLINE') {
        return { ok: false, message: 'Tidak dapat terhubung ke Supabase — periksa koneksi internet Anda atau URL proyek di assets/js/config.js.' };
      }
      return { ok: false, message: `Koneksi ke Supabase terbuka tetapi RPC gagal (${e && e.message ? e.message : 'tidak diketahui'}) — jalankan SQL 001–010 berurutan di Supabase SQL Editor.` };
    }
  }

  // ---------------------------------------------------------------------
  // Keepalive penutupan halaman: kirim jawaban tertunda saat pagehide
  // (menggantikan fetch cookie lama — memakai Bearer JWT ke PostgREST)
  // ---------------------------------------------------------------------
  async function getSessionToken() {
    if (!configured()) return null;
    try {
      const c = client();
      const { data } = await c.auth.getSession();
      return data && data.session ? data.session.access_token : null;
    } catch { return null; }
  }

  function keepaliveAnswer(outbox) {
    const E = outbox || {};
    const ids = Object.keys(E);
    if (!ids.length) return;
    getSessionToken().then((token) => {
      if (!token) return;
      for (const qid of ids) {
        const it = E[qid];
        try {
          fetch(`${SUPA_URL}/rest/v1/rpc/cbt_exam_answer`, {
            method: 'POST',
            keepalive: true,
            headers: {
              'Content-Type': 'application/json',
              apikey: SUPA_KEY,
              Authorization: `Bearer ${token}`,
            },
            body: JSON.stringify({
              p_question: qid,
              p_label: it.label ?? null,
              p_marked: !!it.marked,
              p_confirmed: !!it.confirmed,
              p_ip: null,
              p_ua: ua(),
            }),
          }).catch(() => {});
        } catch { /* best-effort */ }
      }
    });
  }

  window.CbtApi = {
    ApiError,
    api,
    login,
    logout,
    restoreSession,
    healthCheck,
    keepaliveAnswer,
    authEmail,
    configured,
    setUnauthorizedHandler: (fn) => { onUnauthorized = fn; },
  };
})();
