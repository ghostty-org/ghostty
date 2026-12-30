// The review list: every session's items (data-mode="all": the pane on the left, ⌘⇧L, or its own
// window), or the items of the session in front (data-mode="front": In this session, ⌘I).
// Switchboard sends the list with SBR.set(); the page sends what you do as {type: "review", op}.
(() => {
  const mode = document.body.dataset.mode || 'all';
  const bridge = (op, d = {}) => { try { window.webkit.messageHandlers.sessions.postMessage({ type: 'review', op, ...d }) } catch (e) {} };
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const root = document.getElementById('rv');

  const ICON = {
    review: '<svg viewBox="0 0 24 24"><path d="M2 12s3.6-7 10-7 10 7 10 7-3.6 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/></svg>',
    decision: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M9.1 9a3 3 0 0 1 5.8 1c0 2-3 3-3 3"/><path d="M12 17h.01"/></svg>',
    working: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M12 6v6l4 2"/></svg>',
    done: '<svg viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>',
    fb: '<svg viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4z"/><path d="M22 2 11 13"/></svg>',
    link: '<svg viewBox="0 0 24 24"><path d="M15 3h6v6"/><path d="M10 14 21 3"/><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/></svg>',
    mic: '<svg viewBox="0 0 24 24"><rect x="9" y="2" width="6" height="12" rx="3"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><path d="M12 19v3"/></svg>',
    rec: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="6" fill="currentColor" stroke="none"/></svg>',
    stop: '<svg viewBox="0 0 24 24"><rect x="6" y="6" width="12" height="12" rx="1.5" fill="currentColor" stroke="none"/></svg>',
  };
  const KIND = { review: 'To review', decision: 'Needs your answer', working: 'In the works' };
  const ORDER = { decision: 0, review: 1, working: 2 };

  let D = null;
  const nodes = new Map();   // item id → its card (kept, so a half-typed feedback stays)
  const pending = {};        // item id → {text, bad} while it sends, or why it did not
  let showDone = localStorage.getItem('rv.done') === '1';
  let filter = localStorage.getItem('rv.filter') || '';

  const clock = t => new Date(t * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  const ago = t => {
    const d = Math.max(0, (D?.now || Date.now() / 1000) - t);
    if (d < 60) return 'now';
    if (d < 3600) return Math.floor(d / 60) + 'm';
    if (d < 86400) return Math.floor(d / 3600) + 'h';
    return Math.floor(d / 86400) + 'd';
  };
  const shortURL = u => {
    try {
      const x = new URL(u);
      const q = [...x.searchParams.keys()].filter(k => k !== 'autologin_user' && k !== 'sb');
      return x.host + (x.pathname === '/' ? '' : x.pathname) + (q.length ? '?…' : '');
    } catch (e) { return u }
  };
  const info = k => (D.sessions && D.sessions[k]) || (k === D.front && D.frontInfo) || { n: 'Session', m: '' };
  const isOpen = it => it.status !== 'done';

  function stateLine(it) {
    const p = pending[it.id];
    if (p) return p;
    const fb = (it.feedback || [])[it.feedback.length - 1];
    if (it.status === 'done') return { text: it.doneBy === 'you' ? 'You checked it off.' : 'The session checked it off.' };
    if (fb && !fb.sent) return { text: 'Not sent: ' + (fb.problem || 'the session did not take it.'), bad: true };
    if (it.status === 'feedback' && fb) return { text: 'Feedback sent ' + clock(fb.at) + '. The session works on it.' };
    return null;
  }

  function bodyHTML(it, withSession) {
    const done = it.status === 'done';
    const tags = [];
    if (done) tags.push(`<span class="tag tag--done">${ICON.done}Done</span>`);
    else tags.push(`<span class="tag tag--${it.kind}">${ICON[it.kind] || ''}${KIND[it.kind] || it.kind}</span>`);
    if (it.status === 'feedback') tags.push(`<span class="tag tag--fb">${ICON.fb}Feedback sent</span>`);
    if (withSession) tags.push(`<span class="grp__m">${esc(info(it.k).n)}</span>`);
    let h = `<div class="it__top">
      <button class="cb" role="checkbox" aria-checked="${done}" title="${done ? 'Open it again' : 'Check it off'}" aria-label="${done ? 'Done. Open it again' : 'Check it off'}">✓</button>
      <div class="it__main">
        <div class="it__tags">${tags.join('')}<span class="ago" title="${esc(new Date(it.updated * 1000).toLocaleString())}">${ago(it.updated)}</span></div>
        <h3 class="it__title">${esc(it.title)}</h3>
        ${it.check ? `<p class="it__check">${esc(it.check)}</p>` : ''}
        ${it.url ? `<a class="it__url" href="${esc(it.url)}" title="${esc(it.url)}">${ICON.link}<span>${esc(shortURL(it.url))}</span></a>` : ''}
      </div>
    </div>`;
    if (it.shot) h += `<img class="it__shot" src="${esc(it.shot)}" alt="Screenshot: ${esc(it.title)}" loading="lazy">`;
    const fb = it.feedback || [];
    if (fb.length) {
      h += '<ol class="fb">' + fb.slice(-5).map(f => `<li class="${f.sent ? '' : 'bad'}"><small>You, ${esc(clock(f.at))}${f.sent ? '' : ' (not sent)'}${f.video ? ', with a screen recording' : ''}</small>${esc(f.text || '(a screen recording)')}</li>`).join('') + '</ol>';
    }
    return h;
  }

  function card(it, withSession) {
    let n = nodes.get(it.id);
    if (!n) {
      n = document.createElement('article');
      n.dataset.id = it.id;
      n.innerHTML = `<div class="it__body"></div>
        <div class="reply">
          <textarea rows="1" placeholder="Your feedback. Enter sends." aria-label="Feedback"></textarea>
          <button class="ib mic" title="Dictate: speak, and the words go in the box" aria-label="Dictate">${ICON.mic}</button>
          <button class="ib rec" title="Record the browser with your voice; click again to stop and send" aria-label="Record">${ICON.rec}</button>
        </div>
        <div class="it__state" hidden></div>`;
      const ta = n.querySelector('textarea');
      const grow = () => { ta.style.height = 'auto'; ta.style.height = Math.min(160, ta.scrollHeight + 2) + 'px' };
      ta.addEventListener('input', grow);
      ta.addEventListener('keydown', e => {
        if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(it.id) }
      });
      n.querySelector('.mic').addEventListener('click', () => { ta.focus(); bridge('dictate', { id: it.id }) });
      n.querySelector('.rec').addEventListener('click', () => {
        const on = D.rec && D.rec.id === it.id;
        bridge('rec', { id: it.id, text: on ? ta.value.trim() : '' });
      });
      nodes.set(it.id, n);
    }
    n.className = `it it--${it.kind}` + (it.status === 'done' ? ' is-done' : '');
    const sig = JSON.stringify([it, withSession, Math.floor((D.now || 0) / 60), D.sessions && D.sessions[it.k]]);
    if (n._sig !== sig) { n.querySelector('.it__body').innerHTML = bodyHTML(it, withSession); n._sig = sig }
    n.querySelector('.reply').hidden = it.status === 'done';
    const rec = n.querySelector('.rec'), recOn = D.rec && D.rec.id === it.id;
    rec.hidden = !D.rec;   // no recorder (an older Switchboard): no button
    rec.classList.toggle('on', !!recOn);
    rec.disabled = !!(D.rec && D.rec.id && !recOn) || !!(D.rec && D.rec.busy);
    rec.innerHTML = recOn ? `${ICON.stop}<span class="t"></span>` : ICON.rec;
    rec.title = recOn ? 'Stop the recording and send it' : (D.rec && D.rec.problem) || 'Record the browser with your voice; click again to stop and send';
    const st = stateLine(it), el = n.querySelector('.it__state');
    el.hidden = !st;
    if (st) { el.textContent = st.text; el.classList.toggle('bad', !!st.bad) }
    return n;
  }

  function send(id) {
    const n = nodes.get(id), ta = n && n.querySelector('textarea');
    if (!ta) return;
    const text = ta.value.trim();
    if (!text) return;
    ta.disabled = true;
    pending[id] = { text: 'Sending…' };
    render();
    bridge('feedback', { id, text });
  }

  function group(k, items) {
    const g = document.createElement('section');
    g.className = 'grp';
    const s = info(k), open = items.filter(isOpen).length;
    g.innerHTML = `<h2 class="grp__head"><button class="grp__name" data-k="${esc(k)}" title="Go to this session">${esc(s.n)}</button>${s.m ? `<span class="grp__m">${esc(s.m)}</span>` : ''}${s.o === false ? '<span class="grp__m">not running</span>' : ''}<span class="grp__count">${open} open</span></h2>`;
    for (const it of items) g.appendChild(card(it, false));
    return g;
  }

  const sortItems = list => list.slice().sort((a, b) =>
    ((a.status === 'feedback') - (b.status === 'feedback')) || ((ORDER[a.kind] ?? 9) - (ORDER[b.kind] ?? 9)) || (b.updated - a.updated));

  function render() {
    if (!D) return;
    const focus = document.activeElement, sel = focus && focus.tagName === 'TEXTAREA' ? [focus.selectionStart, focus.selectionEnd] : null;
    const items = D.items || [];
    const out = [];
    if (mode === 'front') {
      const k = D.front;
      const mine = items.filter(it => it.k === k);
      const open = sortItems(mine.filter(isOpen)), done = mine.filter(it => !isOpen(it)).sort((a, b) => b.updated - a.updated);
      const head = document.createElement('div');
      head.className = 'rv__head';
      head.innerHTML = `<h1>${k ? esc(info(k).n) : 'No session in front'}</h1><button class="rv__all" data-op="dock" title="Every session's list, on the left (⌘⇧L)">All sessions ⌘⇧L</button>`;
      out.push(head);
      if (!open.length) {
        const e = document.createElement('p');
        e.className = 'rv__empty';
        e.innerHTML = k ? 'Nothing waits on you here. The session puts what you should look at on this list with <code>switchboard review add</code>.' : 'Click a session to see its list.';
        out.push(e);
      }
      for (const it of open) out.push(card(it, false));
      if (done.length) out.push(doneBar(done.length));
      if (showDone) for (const it of done.slice(0, 30)) out.push(card(it, false));
    } else {
      const open = items.filter(isOpen);
      const counts = {};
      for (const it of open) counts[it.k] = (counts[it.k] || 0) + 1;
      const keys = Object.keys(counts).sort((a, b) => info(a).n.localeCompare(info(b).n));
      if (filter && !counts[filter] && !items.some(it => it.k === filter)) filter = '';
      const bar = document.createElement('div');
      bar.className = 'rv__bar';
      bar.innerHTML = `<select aria-label="Which sessions"><option value="">All sessions (${open.length} open)</option>${keys.map(k => `<option value="${esc(k)}"${k === filter ? ' selected' : ''}>${esc(info(k).n)} (${counts[k]})</option>`).join('')}${filter && !counts[filter] ? `<option value="${esc(filter)}" selected>${esc(info(filter).n)} (0)</option>` : ''}</select>`;
      out.push(bar);
      const shown = open.filter(it => !filter || it.k === filter);
      if (!shown.length) {
        const e = document.createElement('p');
        e.className = 'rv__empty';
        e.innerHTML = 'Nothing waits on you. Each session puts what you should look at on this list with <code>switchboard review add</code>.';
        out.push(e);
      }
      const byK = new Map();
      for (const it of shown) { if (!byK.has(it.k)) byK.set(it.k, []); byK.get(it.k).push(it) }
      const groups = [...byK.entries()].sort((a, b) => Math.max(...b[1].map(x => x.updated)) - Math.max(...a[1].map(x => x.updated)));
      for (const [k, list] of groups) out.push(group(k, sortItems(list)));
      const done = items.filter(it => !isOpen(it) && (!filter || it.k === filter)).sort((a, b) => b.updated - a.updated);
      if (done.length) out.push(doneBar(done.length));
      if (showDone) for (const it of done.slice(0, 30)) out.push(card(it, true));
      if (D.mics) out.push(micBox());
    }
    // Why a recording did not start (or has no sound), above the list.
    if (D.rec && D.rec.problem) {
      const p = document.createElement('p');
      p.className = 'rv__note';
      p.setAttribute('role', 'status');
      p.textContent = D.rec.problem;
      out.splice(mode === 'front' ? 1 : 1, 0, p);
    }
    // Cards of items that are gone.
    const live = new Set(items.map(it => it.id));
    for (const id of [...nodes.keys()]) if (!live.has(id)) nodes.delete(id);
    root.replaceChildren(...out);
    if (focus && focus.isConnected && document.activeElement !== focus) {
      focus.focus();
      if (sel) try { focus.setSelectionRange(sel[0], sel[1]) } catch (e) {}
    }
    tick();
  }

  // The microphones for recordings, in your order: the first one connected records your voice.
  let micsOpen = localStorage.getItem('rv.mics') === '1';
  function micBox() {
    const m = D.mics, order = m.order || [], connected = m.connected || [];
    const has = name => connected.some(c => c.toLowerCase().includes(name.toLowerCase()));
    const box = document.createElement('section');
    box.className = 'mics';
    const head = `<button class="donebar" data-op="toggleMics" aria-expanded="${micsOpen}">${micsOpen ? '▾' : '▸'} Microphone for recordings${m.using ? ': ' + esc(m.using) : ''}</button>`;
    if (!micsOpen) { box.innerHTML = head; return box }
    const rows = order.map((name, i) => {
      const using = m.using && m.using.toLowerCase().includes(name.toLowerCase());
      const state = using ? '<span class="mic__st mic__st--use">● In use</span>' : has(name) ? '<span class="mic__st">Connected</span>' : '<span class="mic__st mic__st--off">Not connected</span>';
      return `<li class="mic" data-i="${i}"><span class="mic__n">${i + 1}.</span><span class="mic__name">${esc(name)}</span>${state}
        <button class="mic__b" data-mic="up" ${i === 0 ? 'disabled' : ''} title="Move up" aria-label="Move ${esc(name)} up">↑</button>
        <button class="mic__b" data-mic="down" ${i === order.length - 1 ? 'disabled' : ''} title="Move down" aria-label="Move ${esc(name)} down">↓</button>
        <button class="mic__b" data-mic="rm" title="Remove" aria-label="Remove ${esc(name)}">×</button></li>`;
    }).join('');
    const extra = connected.filter(c => !order.some(n => c.toLowerCase().includes(n.toLowerCase())));
    const add = extra.length ? `<select class="mic__add" aria-label="Add a microphone"><option value="">Add a connected microphone…</option>${extra.map(c => `<option value="${esc(c)}">${esc(c)}</option>`).join('')}</select>` : '';
    box.innerHTML = `${head}<p class="mics__help">The first connected microphone in this list records your voice. A name matches every microphone whose name contains it.</p><ol class="mics__list">${rows}</ol>${add}`;
    return box;
  }
  function setMics(order) { D.mics.order = order; render(); bridge('mics', { order }) }

  function doneBar(n) {
    const b = document.createElement('button');
    b.className = 'donebar';
    b.dataset.op = 'toggleDone';
    b.textContent = (showDone ? '▾ Hide done (' : '▸ Show done (') + n + ')';
    return b;
  }

  // The recording's time on its stop button.
  function tick() {
    if (!D || !D.rec || !D.rec.id || !D.rec.since) return;
    const n = nodes.get(D.rec.id), t = n && n.querySelector('.rec .t');
    if (!t) return;
    const s = Math.max(0, Math.floor(Date.now() / 1000 - D.rec.since));
    t.textContent = Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0');
  }
  setInterval(tick, 1000);

  root.addEventListener('click', e => {
    const t = e.target;
    const art = t.closest('article.it'), id = art && art.dataset.id;
    const it = id && D.items.find(x => x.id === id);
    if (t.closest('.cb') && it) {
      const on = it.status !== 'done';
      it.status = on ? 'done' : 'open';
      it.doneBy = on ? 'you' : null;
      render();
      bridge('check', { id, on });
      return;
    }
    const a = t.closest('.it__url');
    if (a && it) { e.preventDefault(); bridge('link', { k: it.k, url: it.url }); return }
    const img = t.closest('.it__shot');
    if (img) {
      const lb = document.createElement('div');
      lb.className = 'lb';
      lb.innerHTML = `<img src="${esc(img.getAttribute('src'))}" alt="">`;
      lb.addEventListener('click', () => lb.remove());
      document.body.appendChild(lb);
      return;
    }
    const name = t.closest('.grp__name');
    if (name) { bridge('open', { k: name.dataset.k }); return }
    const op = t.closest('[data-op]');
    if (op && op.dataset.op === 'toggleDone') {
      showDone = !showDone;
      localStorage.setItem('rv.done', showDone ? '1' : '0');
      render();
      return;
    }
    if (op && op.dataset.op === 'dock') bridge('dock');
    if (op && op.dataset.op === 'toggleMics') {
      micsOpen = !micsOpen;
      localStorage.setItem('rv.mics', micsOpen ? '1' : '0');
      render();
      return;
    }
    const mb = t.closest('[data-mic]');
    if (mb && D.mics) {
      const i = +mb.closest('.mic').dataset.i, o = D.mics.order.slice();
      if (mb.dataset.mic === 'rm') o.splice(i, 1);
      else { const j = mb.dataset.mic === 'up' ? i - 1 : i + 1; [o[i], o[j]] = [o[j], o[i]] }
      setMics(o);
    }
  });
  root.addEventListener('change', e => {
    if (e.target.classList.contains('mic__add')) {
      if (e.target.value) setMics([...D.mics.order, e.target.value]);
      return;
    }
    if (e.target.tagName === 'SELECT') {
      filter = e.target.value;
      localStorage.setItem('rv.filter', filter);
      render();
    }
  });
  document.addEventListener('keydown', e => {
    if (e.key === 'Escape') { const lb = document.querySelector('.lb'); if (lb) { lb.remove(); e.preventDefault() } }
  });

  window.SBR = {
    set(d) { D = d; render() },
    // Feedback went (or did not): the box empties, or says why.
    sent(id, ok, message) {
      const n = nodes.get(id), ta = n && n.querySelector('textarea');
      if (ta) { ta.disabled = false; if (ok) { ta.value = ''; ta.style.height = '' } }
      delete pending[id];
      if (!ok) pending[id] = { text: 'Not sent: ' + (message || 'the session did not take it.'), bad: true };
      render();
    },
    // For checks: what the page shows.
    state() {
      return JSON.stringify({ mode, front: D && D.front, filter, showDone, cards: [...root.querySelectorAll('article.it')].map(a => a.dataset.id),
                              groups: [...root.querySelectorAll('.grp__name')].map(b => b.textContent) });
    },
  };
  // In this session (⌘I) gets the sessions with SB.setData when they change: ask for the list again
  // (the session in front may be another one now).
  let asked = 0;
  window.SB = window.SB || {};
  window.SB.setData = () => {
    const now = Date.now();
    if (now - asked < 400) return;
    asked = now;
    bridge('hello', { mode });
  };
  try { window.webkit.messageHandlers.sessions.postMessage({ type: 'ready' }) } catch (e) {}
  bridge('hello', { mode });
})();
