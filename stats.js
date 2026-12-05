// Statistik pengunjung Ciyostore (tanpa data pribadi). Butuh config.js dimuat lebih dulu.
(function(){
  if (typeof SUPABASE_URL !== 'string' || !SUPABASE_URL.startsWith('https')) return;
  if (/^(localhost|127\.)/.test(location.hostname) && typeof LOCAL === 'undefined') return;
  const st = {
    get(s, k){ try { return s.getItem(k); } catch(e){ return null; } },
    set(s, k, v){ try { s.setItem(k, v); } catch(e){} }
  };
  let vid = st.get(localStorage, 'cs_vid');
  if (!vid){ vid = (crypto.randomUUID ? crypto.randomUUID() : String(Math.random()).slice(2) + Date.now()); st.set(localStorage, 'cs_vid', vid); }

  // asal pengunjung: ?src=… / utm_source, lalu referrer; disimpan selama sesi
  function detect(){
    const q = new URLSearchParams(location.search);
    const s = q.get('src') || q.get('utm_source');
    if (s) return s.toLowerCase().replace(/[^a-z0-9_-]/g, '').slice(0, 30);
    let h = '';
    try { h = document.referrer ? new URL(document.referrer).hostname : ''; } catch(e){}
    if (!h || h === location.hostname) return '';
    if (/instagram/.test(h)) return 'instagram';
    if (/tiktok/.test(h)) return 'tiktok';
    if (/whatsapp|wa\.me|l\.wl\.co/.test(h)) return 'whatsapp';
    if (/facebook|fb\./.test(h)) return 'facebook';
    if (/google/.test(h)) return 'google';
    if (/lynk/.test(h)) return 'lynk';
    if (/youtube|youtu\.be/.test(h)) return 'youtube';
    if (/twitter|x\.com|t\.co/.test(h)) return 'x';
    return h.replace(/^www\./, '').slice(0, 30);
  }
  let src = st.get(sessionStorage, 'cs_src');
  if (src === null){ src = detect() || 'langsung'; st.set(sessionStorage, 'cs_src', src); }
  else { const d = detect(); if (d){ src = d; st.set(sessionStorage, 'cs_src', d); } }

  function send(event, label){
    const body = JSON.stringify({ p_event: event, p_path: location.pathname || '/', p_source: src, p_label: label || null, p_vid: vid });
    try {
      fetch(`${SUPABASE_URL}/rest/v1/rpc/track`, { method: 'POST', keepalive: true,
        headers: { apikey: SUPABASE_ANON_KEY, Authorization: `Bearer ${SUPABASE_ANON_KEY}`, 'Content-Type': 'application/json' }, body }).catch(() => {});
    } catch(e){}
  }
  window.csTrack = send;
  send('view');

  document.addEventListener('click', e => {
    const a = e.target.closest && e.target.closest('a[href]'); if (!a) return;
    const href = a.href || '';
    const card = a.closest('[data-track], .card, .svc, .bundle, .pcard, #toBox, #svcBox, .to, .price');
    const ttl = card && card.querySelector('h4, h3, h2, b');
    const name = (a.dataset.track || (card && card.dataset.track) || (ttl && ttl.textContent) || a.textContent || '').trim().slice(0, 80);
    if (/lynk\.id/.test(href)) send('buy', name);
    else if (/wa\.me|whatsapp/.test(href)) send('wa', name || 'WhatsApp');
    else if (/canva\.site/.test(href)) send('preview', name);
    else if (/gratis\.html/.test(href)) send('free', (a.textContent || '').trim().slice(0, 60));
  }, true);
})();
