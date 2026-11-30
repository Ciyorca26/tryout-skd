// Fungsi bersama untuk halaman peserta & admin
const $ = id => document.getElementById(id);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const LETTERS = 'ABCDE';
const SEC = {
  TWK: {full:150, pg:65,  n:'Wawasan Kebangsaan'},
  TIU: {full:175, pg:80,  n:'Intelegensia Umum'},
  TKP: {full:225, pg:166, n:'Karakteristik Pribadi'}
};
const CONFIG_OK = typeof SUPABASE_URL === 'string' && !SUPABASE_URL.includes('XXXX') && !String(SUPABASE_ANON_KEY).startsWith('ISI_');
const sb = CONFIG_OK ? supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY) : null;

const TOK = 'skd_tok', CLAIM = 'skd_claim';
const ls = {
  get(k){ try { return localStorage.getItem(k); } catch(e){ return null; } },
  set(k,v){ try { localStorage.setItem(k,v); } catch(e){} },
  del(k){ try { localStorage.removeItem(k); } catch(e){} }
};

const MSG = {
  NOT_LOGGED_IN: 'Sesi login habis. Silakan masuk lagi.',
  SESSION_REPLACED: 'Akunmu baru saja masuk di perangkat lain.',
  KODE_TIDAK_VALID: 'Kode tidak ditemukan. Periksa lagi penulisannya.',
  KODE_PENUH: 'Kode ini sudah dipakai 3 orang. Kalau kamu sudah pernah daftar, pilih "Sudah pernah daftar".',
  SUDAH_PUNYA_KODE: 'Perangkat ini sudah terhubung ke sebuah kode. Coba lagi.',
  NAMA_TIDAK_VALID: 'Nama harus 2–30 huruf.',
  PIN_TIDAK_VALID: 'PIN harus 4–6 angka.',
  NAMA_SUDAH_ADA: 'Nama ini sudah dipakai di kode tersebut. Kalau itu kamu, pilih "Sudah pernah daftar". Kalau bukan, pakai nama lain.',
  DATA_LOGIN_SALAH: 'Kode atau nama tidak cocok. Tulis nama persis seperti saat pertama daftar.',
  TERKUNCI: 'PIN salah 5 kali. Coba lagi 15 menit lagi, atau hubungi admin untuk reset PIN.',
  PIN_SALAH: 'PIN salah.',
  ANON_OFF: 'Login peserta belum diaktifkan admin. Hubungi admin via WhatsApp.',
  BELUM_PUNYA_AKSES: 'Masukkan kode akses dulu.',
  PAKET_TIDAK_ADA: 'Paket tryout tidak ditemukan.',
  PAKET_KOSONG: 'Paket ini belum berisi soal.',
  SUDAH_DIKERJAKAN: 'Tryout ini sudah kamu kerjakan.',
  WAKTU_HABIS: 'Waktu pengerjaan sudah habis.',
  BELUM_SELESAI: 'Tryout ini belum selesai dikerjakan.',
  ATTEMPT_TIDAK_ADA: 'Data pengerjaan tidak ditemukan.',
  BUKAN_ADMIN: 'Akun ini bukan admin.',
  SUDAH_ADA_PESERTA: 'Soal paket ini tidak bisa diganti karena sudah ada peserta yang mengerjakannya. Buat paket baru.',
  JUMLAH_1_100: 'Jumlah kode harus antara 1 dan 100.',
  KURSI_TIDAK_DITEMUKAN: 'Data peserta tidak ditemukan.',
  ID_PAKET_TIDAK_VALID: 'Nomor paket tidak valid.'
};
function errCode(m){ return Object.keys(MSG).find(k => String(m).includes(k)) || ''; }
function toErr(error){
  const m = String(error && error.message || error || '');
  const c = errCode(m);
  let text = c ? MSG[c] : m.replace(/^FORMAT:\s*/, '');
  if (/failed to fetch|network/i.test(m)) text = 'Koneksi internet bermasalah. Coba lagi.';
  if (/anonymous sign-ins are disabled/i.test(m)) text = MSG.ANON_OFF;
  if (/rate limit|too many/i.test(m)) text = 'Terlalu banyak percobaan dari jaringan ini. Tunggu sebentar lalu coba lagi.';
  const e = new Error(text); e.code = c; return e;
}
async function rpc(name, args){
  const { data, error } = await sb.rpc(name, Object.assign({ p_token: ls.get(TOK) }, args || {}));
  if (error) throw toErr(error);
  return data;
}

// --- Login & sesi perangkat ---
function cleanUrl(){ return location.origin + location.pathname; }
async function signIn(){
  ls.set(CLAIM, '1');
  const { error } = await sb.auth.signInWithOAuth({ provider: 'google', options: { redirectTo: cleanUrl() } });
  if (error) toast(toErr(error).message);
}
async function signOut(){
  await sb.auth.signOut();
  ls.del(TOK); location.href = cleanUrl();
}
function newToken(){
  return (crypto.randomUUID && crypto.randomUUID()) ||
    ([1e7]+-1e3+-4e3+-8e3+-1e11).replace(/[018]/g, c => (c ^ crypto.getRandomValues(new Uint8Array(1))[0] & 15 >> c / 4).toString(16));
}
// Admin: sesi perangkat untuk akun Google
async function claim(){
  const t = newToken();
  const { error } = await sb.rpc('claim_session', { p_token: t });
  if (error) throw toErr(error);
  ls.set(TOK, t); ls.del(CLAIM);
}
// Peserta: masuk tanpa akun (sesi tamu Supabase) lalu kunci ke kursi lewat kode + nama + PIN
async function guestSession(fresh){
  const { data: { session } } = await sb.auth.getSession();
  if (session && !fresh && session.user.is_anonymous) return;
  if (session) await sb.auth.signOut({ scope: 'local' });
  const { error } = await sb.auth.signInAnonymously();
  if (error) throw toErr(error);
}
async function seatAuth(mode, code, name, pin){
  for (let i = 0; i < 2; i++){
    await guestSession(i > 0);
    const t = newToken();
    const { data, error } = await sb.rpc(mode === 'join' ? 'join_seat' : 'login_seat', { p_token: t, p_code: code, p_name: name, p_pin: pin });
    if (error){ const e = toErr(error); if (e.code === 'SUDAH_PUNYA_KODE' && i === 0) continue; throw e; }
    if (data && data.ok === false){
      const e = new Error(data.error === 'TERKUNCI' ? MSG.TERKUNCI : `PIN salah. Sisa ${data.left} percobaan sebelum terkunci 15 menit.`);
      e.code = data.error; throw e;
    }
    ls.set(TOK, t);
    return data;
  }
}
// 'login' bila belum masuk; selain itu memastikan perangkat ini punya sesi
async function ensureSession(admin){
  const { data: { session } } = await sb.auth.getSession();
  if (!session) return 'login';
  if (admin){
    if (session.user.is_anonymous) return 'login';
    if (location.hash.includes('access_token')) history.replaceState(null, '', cleanUrl());
    if (ls.get(CLAIM) || !ls.get(TOK)) await claim();
    return session.user.email || '';
  }
  if (!session.user.is_anonymous || !ls.get(TOK)) return 'login';   // pengunjung/admin Google: tampilkan landing
  return 'ok';
}

// --- UI kecil ---
let toastT;
function toast(m){
  let t = $('toast');
  if (!t){ t = document.createElement('div'); t.id = 'toast'; t.className = 'toast'; t.setAttribute('role','status'); document.body.appendChild(t); }
  t.textContent = m; t.classList.remove('hide');
  clearTimeout(toastT); toastT = setTimeout(() => t.classList.add('hide'), 4200);
}
function ask(title, body, okText){
  return new Promise(res => {
    const m = document.createElement('div');
    m.className = 'modal';
    m.innerHTML = `<div class="card" role="dialog" aria-modal="true"><h2></h2><p class="muted"></p><div class="row"><button class="btn" data-v="0">Batal</button><button class="btn pri" data-v="1"></button></div></div>`;
    m.querySelector('h2').textContent = title;
    m.querySelector('p').textContent = body;
    m.querySelector('[data-v="1"]').textContent = okText || 'Ya';
    m.addEventListener('click', e => { const b = e.target.closest('button'); if (!b) return; m.remove(); res(b.dataset.v === '1'); });
    document.body.appendChild(m);
    m.querySelector('[data-v="1"]').focus();
  });
}
async function copy(text){
  try { await navigator.clipboard.writeText(text); toast('Disalin'); }
  catch(e){ toast('Gagal menyalin, blok dan salin manual'); }
}

// --- Link beli tryout: diambil dari katalog produk (bisa diubah di admin) ---
let _buyUrl = null;
async function tryoutBuyUrl(){
  if (_buyUrl) return _buyUrl;
  try {
    const r = await fetch(`${SUPABASE_URL}/rest/v1/rpc/store_products`, { method: 'POST',
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${SUPABASE_ANON_KEY}`, 'Content-Type': 'application/json' }, body: '{}' });
    const list = await r.json();
    const p = Array.isArray(list) && list.find(x => x.category === 'tryout' && x.buy_url);
    _buyUrl = (p && p.buy_url) || BUY_URL;
  } catch(e){ _buyUrl = BUY_URL; }
  return _buyUrl;
}
async function setBuyLinks(){
  const els = document.querySelectorAll('.js-buy'); if (!els.length) return;
  els.forEach(a => a.href = BUY_URL);
  const u = await tryoutBuyUrl(); els.forEach(a => a.href = u);
}
