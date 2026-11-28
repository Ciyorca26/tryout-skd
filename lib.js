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
  SESSION_REPLACED: 'Akunmu sedang dipakai di perangkat lain.',
  KODE_TIDAK_VALID: 'Kode tidak ditemukan. Periksa lagi penulisannya.',
  KODE_PENUH: 'Kode ini sudah dipakai 3 akun dan tidak bisa dipakai lagi.',
  SUDAH_PUNYA_KODE: 'Akunmu sudah terhubung ke sebuah kode.',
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
async function claim(){
  const t = (crypto.randomUUID && crypto.randomUUID()) ||
    ([1e7]+-1e3+-4e3+-8e3+-1e11).replace(/[018]/g, c => (c ^ crypto.getRandomValues(new Uint8Array(1))[0] & 15 >> c / 4).toString(16));
  const { error } = await sb.rpc('claim_session', { p_token: t });
  if (error) throw toErr(error);
  ls.set(TOK, t); ls.del(CLAIM);
}
// 'login' bila belum masuk; selain itu memastikan perangkat ini punya sesi
async function ensureSession(){
  const { data: { session } } = await sb.auth.getSession();
  if (!session) return 'login';
  if (location.hash.includes('access_token')) history.replaceState(null, '', cleanUrl());
  if (ls.get(CLAIM) || !ls.get(TOK)) await claim();
  return session.user.email || '';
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
