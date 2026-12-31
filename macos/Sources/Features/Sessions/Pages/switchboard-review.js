// The review list: every session's items (data-mode="all": the pane on the left, ⌘⇧L, or its own
// window), or the items of the session in front (data-mode="front": In this session, ⌘I).
// Switchboard sends the list with SBR.set(); the page sends what you do as {type: "review", op}.
//
// Compact first (asked 2026-12-29: "I want to have a quick sense of like how much is there here?
// What kind of things are there?"): a count per kind on top (a click filters), three views (Text,
// Pictures, Full), the reply box opens on Reply.
//
// A click anywhere on a card opens it (the whole title and what to check); again: closes it
// (asked 2026-12-30: "So whenever I click the card, expand it."). A card with a link: a click on
// its title opens the card and the page in the session's browser at once; there is no separate
// Open button (asked 2026-12-30: "If I click the title, it expands the card and loads the page in
// the browser. ... I don't want to have a separate link to open it."). Clicks on the card's
// buttons, its box and its screenshot do only their own thing.
//
// What you answered, shipped or replied to is off your list: its box is checked and it moves to
// "With the session" under your list, until the session puts it back for another look (asked
// 2026-12-30: "as soon as I'm done with something, I say, "Ship it." It should be checked off ...
// for the purposes of me, it's done. So I want to see it checked off."). Unchecking it puts it back.
//
// A link on a dev server gets a server mark (SBReviewProbe loads it in the background when its
// session is in front): starting, ready or broken, each with its own shape. A click on it starts
// the server (or checks again).
//
// Ship it (on items with something to ship): a big rubber stamp slams onto the list, then shrinks
// into a small SHIPPED mark on the card, and the session gets "Ship it! merge pr for review item …"
// (asked 2026-12-30: "Let's add a ShipIt button ... a big animation of a stamp coming in ... the
// same as saying "Merge PR" to that thing. So we make it a little bit fun here."). Only where there
// is something to ship: the session says so (`switchboard review add --ship`); an item from before
// that has an "Uncommitted:" title and waits on review has it too (asked 2026-12-30: "If it's just
// an answer to a question and there's no code change related to it, don't have a Ship It button").
//
// The microphone in the reply box: you speak, and the words go into the box as you say them
// (Switchboard's own speech recognition, SBReviewDictation; it sends SBR.dictate). A second click,
// or Enter, stops it.
//
// Options (A, B, C…) are buttons (asked 2026-12-30: "When a card like this has enumerated options
// like A, B, C, make each option clickable."). They come from the item's options, or else from its
// check text: lines like "- A (my pick): yes, …" or "- B: no, …". A click sends "Answer to review
// item ID “TITLE”: A — text" to the session; the card says "You picked A".
(() => {
  const mode = document.body.dataset.mode || 'all';
  const bridge = (op, d = {}) => { try { window.webkit.messageHandlers.sessions.postMessage({ type: 'review', op, ...d }) } catch (e) {} };
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const root = document.getElementById('rv');

  const ICON = {
    review: '<svg viewBox="0 0 24 24"><path d="M2 12s3.6-7 10-7 10 7 10 7-3.6 7-10 7S2 12 2 12z"/><circle cx="12" cy="12" r="3"/></svg>',
    decision: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M9.1 9a3 3 0 0 1 5.8 1c0 2-3 3-3 3"/><path d="M12 17h.01"/></svg>',
    planned: '<svg viewBox="0 0 24 24"><rect x="3" y="4" width="18" height="17" rx="2"/><path d="M3 9h18M8 2v4M16 2v4"/></svg>',
    working: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="M12 6v6l4 2"/></svg>',
    done: '<svg viewBox="0 0 24 24"><path d="M20 6 9 17l-5-5"/></svg>',
    fb: '<svg viewBox="0 0 24 24"><path d="m22 2-7 20-4-9-9-4z"/><path d="M22 2 11 13"/></svg>',
    reply: '<svg viewBox="0 0 24 24"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/></svg>',
    go: '<svg viewBox="0 0 24 24"><path d="M7 17 17 7"/><path d="M8 7h9v9"/></svg>',
    mic: '<svg viewBox="0 0 24 24"><rect x="9" y="2" width="6" height="12" rx="3"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><path d="M12 19v3"/></svg>',
    rec: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="6" fill="currentColor" stroke="none"/></svg>',
    stop: '<svg viewBox="0 0 24 24"><rect x="6" y="6" width="12" height="12" rx="1.5" fill="currentColor" stroke="none"/></svg>',
    play: '<svg viewBox="0 0 24 24"><path d="M6 4l14 8-14 8z"/></svg>',
    doc: '<svg viewBox="0 0 24 24"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6M8 13h8M8 17h5"/></svg>',
    text: '<svg viewBox="0 0 24 24"><path d="M4 6h16M4 12h16M4 18h10"/></svg>',
    pics: '<svg viewBox="0 0 24 24"><rect x="3" y="3" width="8" height="8" rx="1"/><rect x="13" y="3" width="8" height="8" rx="1"/><rect x="3" y="13" width="8" height="8" rx="1"/><rect x="13" y="13" width="8" height="8" rx="1"/></svg>',
    full: '<svg viewBox="0 0 24 24"><rect x="3" y="3" width="18" height="10" rx="1"/><path d="M3 17h18M3 21h12"/></svg>',
    ship: '<svg viewBox="0 0 24 24"><path d="M9 3h6v5l3 4H6l3-4z"/><path d="M4 15h16v3H4zM6 21h12"/></svg>',
    srv_ready: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><path d="m8 12 3 3 5-6"/></svg>',
    srv_starting: '<svg viewBox="0 0 24 24"><path d="M21 12a9 9 0 1 1-3-6.7"/><path d="M21 3v6h-6"/></svg>',
    srv_checking: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9" stroke-dasharray="3 3"/></svg>',
    srv_broken: '<svg viewBox="0 0 24 24"><path d="M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/><path d="M12 9v4M12 17h.01"/></svg>',
  };
  // The server mark: what each state says, and what a click does.
  const SRV = {
    ready: ['Server ready', 'Click to check again'],
    starting: ['Server starting', 'Wait: it boots'],
    checking: ['Checking the server', 'Wait'],
    broken: ['Server down', 'Switchboard tried to start it. Click to start it again'],
  };
  // The word on a card (short) and in the counts on top.
  const KIND = { decision: 'Answer', review: 'Review', planned: 'Planned', working: 'In progress' };
  const KIND_COUNT = { decision: 'needs your answer', review: 'to review', planned: 'planned', working: 'in progress' };
  const KIND_TIP = { decision: 'Needs your answer', review: 'Waits on your review', planned: 'Planned: not started', working: 'In progress' };
  const ORDER = { decision: 0, review: 1, planned: 2, working: 3 };
  const VIEWS = [['text', 'Text', 'Titles and what to check, no screenshots'], ['pics', 'Pictures', 'Screenshots and titles'], ['full', 'Full', 'Text and screenshots']];

  let D = null;
  const nodes = new Map();   // item id → its card (kept, so a half-typed feedback stays)
  const pending = {};        // item id → {text, bad} while it sends, or why it did not
  const replying = new Set();  // items whose reply box is open
  // Files for each item's reply (pictures show as small pictures in the box, as in Coach's input).
  // They go with the text as paths at its end, which the session reads.
  const atts = new Map();
  const IMG = /\.(png|jpe?g|gif|webp|heic|heif|tiff?|bmp)$/i;
  const attURL = (p, w) => 'sbreview://file/?p=' + encodeURIComponent(p) + '&w=' + w;
  const hasDraft = id => !!((nodes.get(id)?.querySelector('textarea')?.value || '').trim() || (atts.get(id) || []).length);
  const shipping = new Set();  // items whose Ship it stamp is on its way (one click sends once)
  const SHIP_RE = /^Ship it! merge pr for review item /;
  const shipped = it => (it.feedback || []).some(f => f.sent && SHIP_RE.test(f.text || ''));
  // Is there something to ship? The same rule as SBReviewItem.canShip.
  const canShip = it => typeof it.ship === 'boolean' ? it.ship : it.kind === 'review' && /^uncommitted:/i.test(it.title || '');
  const dict = {};             // item id → the box's text before this stretch of dictation
  // The options of an item: its own, or the "- A (my pick): …" lines of its check text (2 or more,
  // starting with A). `rest`: the check text without those lines.
  const OPT_RE = /^\s*[-*•]\s+\**([A-Z])\**\s*(?:\(([^)]*)\))?\s*\**\s*[:.—–]\s*(.+?)\s*$/;
  function optionsOf(it) {
    if (Array.isArray(it.options) && it.options.length) return { opts: it.options.map(o => ({ label: o.label, text: o.text, pick: !!o.pick })), rest: it.check || '' };
    const lines = String(it.check || '').split('\n'), opts = [], rest = [];
    for (const l of lines) {
      const m = l.match(OPT_RE);
      if (m) opts.push({ label: m[1], text: m[3], pick: /pick|recommend/i.test(m[2] || '') });
      else rest.push(l);
    }
    if (opts.length < 2 || opts[0].label !== 'A') return { opts: [], rest: it.check || '' };
    return { opts, rest: rest.join('\n').trim() };
  }
  // The option you picked (sent, and the session has not changed the item since).
  const ANS_RE = /^You (?:picked|changed to) (\S+)$/;
  function answered(it) {
    if (it.status !== 'feedback') return '';
    const f = (it.feedback || []).filter(x => x.sent && ANS_RE.test(x.text || '')).pop();
    return f ? f.text.match(ANS_RE)[1] : '';
  }
  function optsHTML(it, compact) {
    const { opts } = optionsOf(it);
    if (!opts.length) return '';
    const mine = answered(it), busy = !!pending[it.id];
    const rows = opts.map(o => {
      const on = mine === o.label;
      const tip = `${o.label}${o.pick ? ' (the session\'s pick)' : ''}: ${o.text}`;
      return `<button class="opt${on ? ' on' : ''}${o.pick ? ' pick' : ''}" data-opt="${esc(o.label)}" aria-pressed="${on}" title="${esc(on ? 'You picked this. ' + tip : 'Answer ' + tip)}"${busy ? ' disabled' : ''}>`
        + `<span class="opt__l">${esc(o.label)}</span>${compact ? '' : `<span class="opt__t">${esc(o.text)}</span>`}`
        + `${o.pick ? '<span class="opt__pick">My pick</span>' : ''}${on ? '<span class="opt__you">✓ You picked</span>' : ''}</button>`;
    }).join('');
    return `<div class="opts${compact ? ' opts--compact' : ''}" role="group" aria-label="Answers">${rows}</div>`;
  }
  const shipText = it => `Ship it! merge pr for review item ${it.id} “${it.title}”` + (it.url ? ` (${it.url})` : '');
  const expanded = new Set();  // open cards: the whole title and what to check
  let showDone = localStorage.getItem('rv.done') === '1';
  let showSent = localStorage.getItem('rv.sent') !== '0';
  let filter = localStorage.getItem('rv.filter') || '';
  let kindFilter = localStorage.getItem('rv.kind') || '';
  let view = localStorage.getItem('rv.view') || 'text';
  if (!VIEWS.some(v => v[0] === view)) view = 'text';

  const clock = t => new Date(t * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  const ago = t => {
    const d = Math.max(0, (D?.now || Date.now() / 1000) - t);
    if (d < 60) return 'now';
    if (d < 3600) return Math.floor(d / 60) + 'm';
    if (d < 86400) return Math.floor(d / 3600) + 'h';
    return Math.floor(d / 86400) + 'd';
  };
  const info = k => (D.sessions && D.sessions[k]) || (k === D.front && D.frontInfo) || { n: 'Session', m: '' };
  const isOpen = it => it.status !== 'done';
  const isSent = it => it.status === 'feedback';
  // Waits on you, or you just acted on it and the list holds it in its place (see freeze).
  const waits = it => it.status === 'open' || (isFrozen() && frozen.includes(it.id));
  const isWaiting = it => it.status === 'open';
  const shotFile = it => it.shot ? decodeURIComponent(String(it.shot).split('/').pop()) : '';
  // Cards show a small copy (a page holds every picture at its full size); the big view, the full one.
  const thumb = it => String(it.shot).startsWith('sbreview:') ? it.shot + (expanded.has(it.id) ? '?w=1000' : '?w=600') : it.shot;

  function stateLine(it) {
    const p = pending[it.id];
    if (p) return p;
    const fb = (it.feedback || [])[it.feedback.length - 1];
    if (it.status === 'done') return { text: it.doneBy === 'you' ? 'You checked it off.' : 'The session checked it off.' };
    if (fb && !fb.sent) return { text: 'Not sent: ' + (fb.problem || 'the session did not take it.'), bad: true };
    if (it.status === 'feedback' && fb) return { text: 'Sent ' + clock(fb.at) + (fb.text ? ': “' + fb.text + '”' : fb.video ? ': a screen recording' : '') };
    return null;
  }

  function badge(it) {
    if (it.status === 'done') return `<span class="tag tag--done" title="Done">${ICON.done}Done</span>`;
    if (it.status === 'feedback') return `<span class="tag tag--fb" title="You sent feedback; the session works on it">${ICON.fb}Sent</span>`;
    return `<span class="tag tag--${esc(it.kind)}" title="${esc(KIND_TIP[it.kind] || it.kind)}">${ICON[it.kind] || ''}${esc(KIND[it.kind] || it.kind)}</span>`;
  }

  // A card with a link: its title is the link (the page, in the session's browser).
  function titleHTML(it) {
    if (!it.url) return `<span class="it__title">${esc(it.title)}</span>`;
    return `<a class="it__title it__go" href="${esc(it.url)}" title="${esc('Open ' + it.url)}">${esc(it.title)}</a>`;
  }

  function srvHTML(it) {
    const v = it.srv;
    if (!v || !SRV[v.s]) return '';
    const [word, act] = SRV[v.s];
    const tip = `${word}${v.why ? ': ' + v.why : ''}\nChecked ${clock(v.at)}. ${act}.`;
    return `<button class="srv srv--${esc(v.s)}" data-srv="${esc(v.s)}" title="${esc(tip)}" aria-label="${esc(word + '. ' + act)}">${ICON['srv_' + v.s]}${v.s === 'broken' ? '<span>Down</span>' : ''}</button>`;
  }

  function cbHTML(it) {
    const done = it.status === 'done', sent = isSent(it), on = done || sent;
    const tip = done ? 'Open it again' : sent ? 'Off your list: the session has it. Click to put it back on your list' : 'Check it off';
    const label = done ? 'Done. Open it again' : sent ? 'Checked off, with the session. Put it back on your list' : 'Check it off';
    return `<button class="cb${sent ? ' cb--sent' : ''}" role="checkbox" aria-checked="${on}" title="${tip}" aria-label="${label}">✓</button>`;
  }

  function bodyHTML(it, withSession) {
    if (view === 'pics') {
      const pic = it.shot
        ? `<img class="it__shot" src="${esc(thumb(it))}" alt="Screenshot: ${esc(it.title)}" loading="lazy">`
        : `<div class="it__noshot" aria-hidden="true">${ICON[it.kind] || ''}</div>`;
      const more = expanded.has(it.id)
        ? `${optionsOf(it).rest ? `<p class="it__check open">${esc(optionsOf(it).rest)}</p>` : ''}`
        : '';
      return `<div class="tile__pic">${pic}<span class="tile__badge">${badge(it)}</span></div>
        <div class="tile__row">${cbHTML(it)}${titleHTML(it)}${srvHTML(it)}</div>${optsHTML(it, true)}${more}`;
    }
    const st = stateLine(it);
    const meta = [`<span class="ago" title="${esc(new Date(it.updated * 1000).toLocaleString())}">${ago(it.updated)}</span>`];
    if (withSession) meta.push(`<span>${esc(info(it.k).n)}</span>`);
    if (st) meta.push(`<span class="st${st.bad ? ' bad' : ''}">${esc(st.text)}</span>`);
    const acts = [];
    if (it.status !== 'done') {
      if (it.kind === 'planned') {
        acts.push(`<button class="qb" data-quick="start" title="Tell the session to start on it now">${ICON.play}Start now</button>`);
        acts.push(`<button class="qb" data-quick="prd" title="Ask the session for a project outline (PRD) to kick it off">${ICON.doc}Write a PRD</button>`);
      }
      const draft = hasDraft(it.id);
      if (canShip(it) && !shipped(it))
        acts.push(`<button class="qb qb--ship" data-ship title="Ship it: tell the session to merge the PR"${shipping.has(it.id) ? ' disabled' : ''}>${ICON.ship}Ship it</button>`);
      acts.push(`<button class="qb qb--reply${replying.has(it.id) ? ' on' : ''}" data-op="reply" aria-expanded="${replying.has(it.id)}">${ICON.reply}${draft && !replying.has(it.id) ? 'Reply (draft)' : 'Reply'}</button>`);
    }
    // Two rows: the title row, then what to check (one line; a click shows it all), when and what
    // happened, and the buttons.
    const mark = shipped(it) ? '<span class="shipmark" title="You said: Ship it">Shipped</span>' : '';
    let h = `<div class="it__row">${cbHTML(it)}${titleHTML(it)}${srvHTML(it)}${mark}${badge(it)}</div>`;
    const oo = optionsOf(it), checkText = oo.opts.length ? oo.rest : it.check;
    const chk = checkText ? `<p class="it__check${expanded.has(it.id) ? ' open' : ''}">${esc(checkText)}</p>` : '';
    const opts = oo.opts.length ? optsHTML(it, false) : '';
    h += `<div class="it__foot${expanded.has(it.id) ? ' open' : ''}${chk ? '' : ' nocheck'}">${chk}${opts}<div class="it__meta">${meta.join('<span class="dot">·</span>')}</div><div class="it__acts">${acts.join('')}</div></div>`;
    // Full view, or an open card: its screenshot under it.
    if ((view === 'full' || expanded.has(it.id)) && it.shot) h += `<img class="it__shot" src="${esc(thumb(it))}" alt="Screenshot: ${esc(it.title)}" loading="lazy">`;
    return h;
  }

  function card(it, withSession) {
    let n = nodes.get(it.id);
    if (!n) {
      n = document.createElement('article');
      n.dataset.id = it.id;
      n.innerHTML = `<div class="it__body"></div>
        <div class="reply" hidden>
          <div class="reply__box">
            <div class="atts" aria-label="Files to send with the reply" hidden></div>
            <textarea rows="1" placeholder="Your feedback. Enter sends. Paste or drop a picture to attach it." aria-label="Feedback"></textarea>
          </div>
          <button class="ib dict" title="Dictate: speak, and the words go in the box" aria-label="Dictate">${ICON.mic}</button>
          <button class="ib rec" title="Record the browser with your voice; click again to stop and send" aria-label="Record">${ICON.rec}</button>
        </div>`;
      const ta = n.querySelector('textarea');
      const grow = () => { ta.style.height = 'auto'; ta.style.height = Math.min(160, ta.scrollHeight + 2) + 'px' };
      ta.addEventListener('input', e => {
        if (e.inputType === 'insertFromPaste' || e.inputType === 'insertFromDrop') pullPaths(it.id, ta);
        grow();
      });
      ta.addEventListener('keydown', e => {
        if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); send(it.id) }
        if (e.key === 'Escape' && !hasDraft(it.id)) { e.preventDefault(); replying.delete(it.id); render() }
      });
      // A pasted screenshot or copied files: Switchboard gives their paths (a picture is saved as
      // a file), and they show as pictures in the box.
      ta.addEventListener('paste', e => {
        const cd = e.clipboardData;
        if (!cd || ![...cd.types].includes('Files')) return;
        e.preventDefault();
        pasteText[it.id] = cd.getData('text/plain');
        bridge('pasteFiles', { id: it.id });
      });
      n.querySelector('.dict').addEventListener('click', () => { ta.focus(); bridge('dictate', { id: it.id }) });
      n.querySelector('.rec').addEventListener('click', () => {
        const on = D.rec && D.rec.id === it.id;
        bridge('rec', { id: it.id, text: on ? ta.value.trim() : '' });
      });
      nodes.set(it.id, n);
    }
    // It was just checked off or answered: it folds (an open card closes, its reply box too).
    if (n._st && n._st !== it.status && it.status !== 'open') { expanded.delete(it.id); replying.delete(it.id) }
    n._st = it.status;
    n.className = `it it--${it.kind} v-${view}` + (it.status === 'done' ? ' is-done' : '') + (it.status === 'feedback' ? ' is-sent' : '') + (expanded.has(it.id) ? ' is-open' : '');
    n.setAttribute('aria-expanded', expanded.has(it.id));
    n.title = expanded.has(it.id) ? 'Click to show less' : 'Click to show all';
    drawAtts(n, it.id);
    const draft = hasDraft(it.id);
    const sig = JSON.stringify([it, withSession, view, Math.floor((D.now || 0) / 60), D.sessions && D.sessions[it.k], pending[it.id],
                                replying.has(it.id), expanded.has(it.id), !!draft]);
    if (n._sig !== sig) { n.querySelector('.it__body').innerHTML = bodyHTML(it, withSession); n._sig = sig }
    const recOn = !!(D.rec && D.rec.id === it.id);
    if (recOn) replying.add(it.id);   // a recording keeps its box open
    n.querySelector('.reply').hidden = view === 'pics' || it.status === 'done' || !replying.has(it.id);
    const rec = n.querySelector('.rec');
    rec.hidden = !D.rec;   // no recorder (an older Switchboard): no button
    rec.classList.toggle('on', recOn);
    rec.disabled = !!(D.rec && D.rec.id && !recOn) || !!(D.rec && D.rec.busy);
    rec.innerHTML = recOn ? `${ICON.stop}<span class="t"></span>` : ICON.rec;
    rec.title = recOn ? 'Stop the recording and send it' : (D.rec && D.rec.problem) || 'Record the browser with your voice; click again to stop and send';
    const dk = n.querySelector('.dict'), dOn = !!(D.dict && D.dict.id === it.id);
    dk.classList.toggle('on', dOn);
    dk.setAttribute('aria-pressed', dOn);
    dk.disabled = !!(D.dict && D.dict.busy && !dOn);
    const dHTML = dOn ? `${ICON.mic}<span class="t">${D.dict.busy ? 'Starting…' : 'Listening'}</span>` : ICON.mic;
    if (dk._h !== dHTML) { dk.innerHTML = dHTML; dk._h = dHTML }
    dk.title = dOn ? (D.dict.busy ? 'Starting the microphone…' : 'Listening: click to stop') : 'Dictate: speak, and the words go in the box';
    return n;
  }

  // Ship it: the stamp slams down (~250 ms), the card thuds and the message goes; the stamp stays
  // a moment, then shrinks into the card's SHIPPED mark. Reduced motion: only the mark.
  function ship(it) {
    const id = it.id;
    if (shipping.has(id) || shipped(it)) return;
    shipping.add(id);
    freeze();
    const go = () => {
      pending[id] = { text: 'Sending…' };
      // Shown at once (the list from Switchboard confirms it): the mark and "Sent: …".
      it.feedback = [...(it.feedback || []), { at: Math.floor(Date.now() / 1000), text: shipText(it), sent: true }];
      it.status = 'feedback';
      render();
      bridge('ship', { id });
    };
    if (window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches) { go(); return }
    const fly = document.createElement('div');
    fly.className = 'stampfly';
    fly.setAttribute('aria-hidden', 'true');
    fly.innerHTML = '<div class="shipstamp"><span>Ship it</span></div>';
    document.body.appendChild(fly);
    const stamp = fly.firstChild;
    setTimeout(() => {
      nodes.get(id)?.classList.add('thud');
      go();
      setTimeout(() => nodes.get(id)?.classList.remove('thud'), 320);
    }, 250);
    setTimeout(() => {
      // Into the card's mark (or its place).
      const target = nodes.get(id)?.querySelector('.shipmark') || nodes.get(id)?.querySelector('.it__row');
      const a = stamp.getBoundingClientRect();
      let dx = 0, dy = 0, sc = 0.15;
      if (target && target.isConnected) {
        const b = target.getBoundingClientRect();
        dx = (b.left + b.width / 2) - (a.left + a.width / 2);
        dy = (b.top + b.height / 2) - (a.top + a.height / 2);
        if (target.classList.contains('shipmark')) sc = Math.max(0.08, b.width / a.width);
      }
      stamp.style.animation = 'none';   // the slam's end state would hold the transform
      void stamp.offsetWidth;
      stamp.classList.add('shipstamp--away');
      stamp.style.transform = `translate(${dx}px, ${dy}px) rotate(-8deg) scale(${sc})`;
      setTimeout(() => fly.remove(), 450);
    }, 250 + 700);
  }

  const pasteText = {};

  // The tiles: a picture for an image, the name for another file; × takes it out.
  function drawAtts(n, id) {
    const list = atts.get(id) || [], box = n.querySelector('.atts'), sig = list.join('\n');
    if (box._sig === sig) return;
    box._sig = sig;
    box.hidden = !list.length;
    box.innerHTML = list.map((p, i) => {
      const name = esc(p.split('/').pop());
      const inner = IMG.test(p) ? `<img src="${esc(attURL(p, 160))}" alt="${name}" data-attzoom="${i}">`
                                : `<span class="att__file">${ICON.doc}<span>${name}</span></span>`;
      return `<span class="att${IMG.test(p) ? '' : ' att--file'}" title="${esc(p)}">${inner}<button class="att__x" data-unatt="${i}" title="Do not send this file" aria-label="Remove ${name}">×</button></span>`;
    }).join('');
  }

  function addAtts(id, paths) {
    const list = atts.get(id) || [];
    for (const p of paths || []) if (p && !list.includes(p)) list.push(p);
    atts.set(id, list);
    replying.add(id);
    render();
    nodes.get(id)?.querySelector('textarea')?.focus();
  }

  // A pasted or dropped path, alone on its line (/…/file.png, ~/…, file://…): it becomes a tile.
  function pullPaths(id, ta) {
    const found = [], keep = [];
    for (const line of ta.value.split('\n')) {
      let t = line.trim();
      if (/^file:\/\//.test(t)) { try { t = decodeURIComponent(t.replace(/^file:\/\/(localhost)?/, '')) } catch (e) {} }
      if (/^(\/|~\/)[^\n]*[^\s/]\.[A-Za-z0-9]{1,5}$/.test(t) && !/\s{2}/.test(t)) found.push(t); else keep.push(line);
    }
    if (!found.length) return;
    ta.value = keep.join('\n').replace(/^\s*\n+|\n+\s*$/g, '');
    ta.setSelectionRange(ta.value.length, ta.value.length);
    addAtts(id, found);
  }

  function send(id) {
    const n = nodes.get(id), ta = n && n.querySelector('textarea');
    if (!ta) return;
    const files = atts.get(id) || [];
    const text = [ta.value.trim(), files.join('\n')].filter(Boolean).join('\n\n');
    if (!text) return;
    if (D.dict && D.dict.id === id) { bridge('dictate', { id, stop: true }); delete dict[id] }
    ta.disabled = true;
    freeze();
    pending[id] = { text: 'Sending…' };
    render();
    bridge('feedback', { id, text });
  }

  function cards(list, withSession) {
    const c = document.createElement('div');
    c.className = 'cards cards--' + view;
    for (const it of list) c.appendChild(card(it, withSession));
    return c;
  }

  function group(k, items) {
    const g = document.createElement('section');
    g.className = 'grp';
    const s = info(k), open = items.filter(isWaiting).length;
    g.innerHTML = `<h2 class="grp__head"><button class="grp__name" data-k="${esc(k)}" title="Go to this session">${esc(s.n)}</button>${s.m ? `<span class="grp__m">${esc(s.m)}</span>` : ''}${s.o === false ? '<span class="grp__m">not running</span>' : ''}${open ? `<span class="grp__count">${open} open</span>` : ''}</h2>`;
    g.appendChild(cards(items, false));
    return g;
  }

  // After you check off, answer, ship or reply, nothing moves while you work down the list: the card
  // folds where it is, and the other cards keep their places (new ones come at the end). Calvin,
  // 2026-12-31: "It's confusing if things move ... keep the checked off where it is." The list
  // sorts again when you next come to it: it was hidden (pane closed, window in the background),
  // you changed the filter or the view, or you did nothing in it for 5 minutes.
  let frozen = null, lastActive = Date.now();
  function freeze() {
    const shown = [...root.querySelectorAll('article.it')].map(a => a.dataset.id);
    frozen = frozen ? [...frozen, ...shown.filter(id => !frozen.includes(id))] : shown;
    lastActive = Date.now();
  }
  function unfreeze() { if (frozen) { frozen = null; render() } }
  const frozenAt = id => { const i = frozen ? frozen.indexOf(id) : -1; return i < 0 ? 1e9 : i };
  const isFrozen = () => !!frozen;
  document.addEventListener('visibilitychange', () => { if (document.hidden) unfreeze() });
  for (const ev of ['mousemove', 'keydown', 'wheel']) document.addEventListener(ev, () => { lastActive = Date.now() }, { passive: true });
  setInterval(() => { if (frozen && Date.now() - lastActive > 5 * 60 * 1000) unfreeze() }, 30 * 1000);
  const sortItems = list => {
    const base = list.slice().sort((a, b) =>
      ((a.status === 'feedback') - (b.status === 'feedback')) || ((ORDER[a.kind] ?? 9) - (ORDER[b.kind] ?? 9)) || (b.updated - a.updated));
    return isFrozen() ? base.sort((a, b) => frozenAt(a.id) - frozenAt(b.id)) : base;
  };

  // The counts per kind (a click shows only that kind; again: all), and the view switch.
  function toolbar(open) {
    const n = {};
    for (const it of open) n[it.kind] = (n[it.kind] || 0) + 1;
    const kinds = Object.keys(ORDER).filter(k => n[k]);
    if (kindFilter && !n[kindFilter]) kindFilter = '';
    const chip = (k, count, word, icon, tip) => `<button class="sum__k sum__k--${k}${kindFilter === k ? ' on' : ''}" data-kind="${k}" aria-pressed="${kindFilter === k}" title="${esc(tip)}">${icon}<b>${count}</b> ${word}</button>`;
    const chips = kinds.map(k => chip(k, n[k], KIND_COUNT[k], ICON[k], kindFilter === k ? 'Show every kind' : 'Show only these'));
    const bar = document.createElement('div');
    bar.className = 'rv__tools';
    bar.innerHTML = `<div class="sum">${chips.length ? chips.join('') : '<span class="sum__none">Nothing open</span>'}</div>
      <div class="views" role="group" aria-label="View">${VIEWS.map(([v, w, tip]) => `<button class="views__b${view === v ? ' on' : ''}" data-view="${v}" aria-pressed="${view === v}" title="${tip}">${ICON[v]}<span>${w}</span></button>`).join('')}</div>`;
    return bar;
  }

  const passKind = it => !kindFilter || it.kind === kindFilter;

  function render() {
    if (!D) return;
    const focus = document.activeElement, sel = focus && focus.tagName === 'TEXTAREA' ? [focus.selectionStart, focus.selectionEnd] : null;
    const items = D.items || [];
    const out = [];
    if (mode === 'front') {
      const k = D.front;
      const mine = items.filter(it => it.k === k);
      const openAll = mine.filter(waits);
      const head = document.createElement('div');
      head.className = 'rv__head';
      head.innerHTML = `<h1>${k ? esc(info(k).n) : 'No session in front'}</h1><button class="rv__all" data-op="dock" title="Every session's list, on the left (⌘⇧L)">All sessions ⌘⇧L</button>`;
      out.push(head);
      if (openAll.length) out.push(toolbar(openAll.filter(isWaiting)));
      const open = sortItems(openAll.filter(passKind)), done = mine.filter(it => !isOpen(it) && !waits(it)).sort((a, b) => b.updated - a.updated);
      if (!openAll.length) {
        const e = document.createElement('p');
        e.className = 'rv__empty';
        e.innerHTML = k ? 'Nothing waits on you here. The session puts what you should look at on this list with <code>switchboard review add</code>.' : 'Click a session to see its list.';
        out.push(e);
      }
      if (open.length) out.push(cards(open, false));
      const sentL = mine.filter(it => isSent(it) && !waits(it)).sort((a, b) => b.updated - a.updated);
      if (sentL.length) out.push(sentBar(sentL.length));
      if (showSent && sentL.length) out.push(cards(sentL, false));
      if (done.length) out.push(doneBar(done.length));
      if (showDone && done.length) out.push(cards(done.slice(0, 30), false));
    } else {
      const openAll = items.filter(waits);
      const counts = {};
      for (const it of openAll.filter(isWaiting)) counts[it.k] = (counts[it.k] || 0) + 1;
      const keys = Object.keys(counts).sort((a, b) => info(a).n.localeCompare(info(b).n));
      if (filter && !counts[filter] && !items.some(it => it.k === filter)) filter = '';
      const bar = document.createElement('div');
      bar.className = 'rv__bar';
      bar.innerHTML = `<select aria-label="Which sessions"><option value="">All sessions (${openAll.filter(isWaiting).length} open)</option>${keys.map(k => `<option value="${esc(k)}"${k === filter ? ' selected' : ''}>${esc(info(k).n)} (${counts[k]})</option>`).join('')}${filter && !counts[filter] ? `<option value="${esc(filter)}" selected>${esc(info(filter).n)} (0)</option>` : ''}</select>`;
      out.push(bar);
      const scoped = openAll.filter(it => !filter || it.k === filter);
      if (scoped.length) out.push(toolbar(scoped.filter(isWaiting)));
      const shown = scoped.filter(passKind);
      if (!scoped.length) {
        const e = document.createElement('p');
        e.className = 'rv__empty';
        e.innerHTML = 'Nothing waits on you. Each session puts what you should look at on this list with <code>switchboard review add</code>.';
        out.push(e);
      }
      const byK = new Map();
      for (const it of shown) { if (!byK.has(it.k)) byK.set(it.k, []); byK.get(it.k).push(it) }
      const groups = [...byK.entries()].sort((a, b) => isFrozen()
        ? Math.min(...a[1].map(x => frozenAt(x.id))) - Math.min(...b[1].map(x => frozenAt(x.id)))
        : Math.max(...b[1].map(x => x.updated)) - Math.max(...a[1].map(x => x.updated)));
      for (const [k, list] of groups) out.push(group(k, sortItems(list)));
      const sentL = items.filter(it => isSent(it) && !waits(it) && (!filter || it.k === filter)).sort((a, b) => b.updated - a.updated);
      if (sentL.length) out.push(sentBar(sentL.length));
      if (showSent && sentL.length) out.push(cards(sentL, true));
      const done = items.filter(it => !isOpen(it) && !waits(it) && (!filter || it.k === filter)).sort((a, b) => b.updated - a.updated);
      if (done.length) out.push(doneBar(done.length));
      if (showDone && done.length) out.push(cards(done.slice(0, 30), true));
      if (D.mics) out.push(micBox());
    }
    // Why a recording or dictation did not start (or has no sound), above the list.
    for (const why of [D.rec && D.rec.problem, D.dict && D.dict.problem]) {
      if (!why) continue;
      const p = document.createElement('p');
      p.className = 'rv__note';
      p.setAttribute('role', 'status');
      p.textContent = why;
      out.splice(1, 0, p);
    }
    // Cards of items that are gone.
    const live = new Set(items.map(it => it.id));
    for (const id of [...nodes.keys()]) if (!live.has(id)) { nodes.delete(id); replying.delete(id); expanded.delete(id) }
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

  // What you answered, shipped or replied to: off your list, the session has it.
  function sentBar(n) {
    const b = document.createElement('button');
    b.className = 'donebar';
    b.dataset.op = 'toggleSent';
    b.setAttribute('aria-expanded', showSent);
    b.title = 'You answered, shipped or replied: the session works on these';
    b.textContent = (showSent ? '▾ With the session (' : '▸ With the session (') + n + ')';
    return b;
  }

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

  // A screenshot, big: over the whole window (Switchboard draws it), with ← → to the others shown.
  function zoom(img) {
    const shown = [...root.querySelectorAll('img.it__shot')];
    const art = img.closest('article.it');
    const files = shown.map(i => shotFile(D.items.find(x => x.id === i.closest('article.it').dataset.id) || {}));
    if (D.zoom) { bridge('zoom', { files, i: shown.indexOf(img) }); return }
    const lb = document.createElement('div');   // an older Switchboard: inside the page
    lb.className = 'lb';
    lb.innerHTML = `<img src="${esc(img.getAttribute('src').replace(/\?w=\d+$/, ''))}" alt="">`;
    lb.addEventListener('click', () => lb.remove());
    document.body.appendChild(lb);
    void art;
  }

  root.addEventListener('click', e => {
    const t = e.target;
    const art = t.closest('article.it'), id = art && art.dataset.id;
    const unatt = t.closest('[data-unatt]');
    if (unatt && id) {
      (atts.get(id) || []).splice(+unatt.dataset.unatt, 1);
      render();
      nodes.get(id)?.querySelector('textarea')?.focus();
      return;
    }
    const az = t.closest('[data-attzoom]');
    if (az && id) {
      const lb = document.createElement('div');
      lb.className = 'lb';
      lb.innerHTML = `<img src="${esc(attURL((atts.get(id) || [])[+az.dataset.attzoom] || '', 2400))}" alt="">`;
      lb.addEventListener('click', () => lb.remove());
      document.body.appendChild(lb);
      return;
    }
    const it = id && D.items.find(x => x.id === id);
    if (t.closest('.cb') && it) {
      const on = it.status === 'open';
      freeze();
      it.status = on ? 'done' : 'open';
      it.doneBy = on ? 'you' : null;
      render();
      bridge('check', { id, on });
      return;
    }
    const ob = t.closest('[data-opt]');
    if (ob && it) {
      const label = ob.dataset.opt;
      if (pending[id] || answered(it) === label) return;   // sending, or already this one
      const o = optionsOf(it).opts.find(x => x.label === label);
      if (!o) return;
      const change = !!answered(it);
      freeze();
      pending[id] = { text: 'Sending…' };
      it.status = 'feedback';
      it.feedback = [...(it.feedback || []), { at: Math.floor(Date.now() / 1000), text: (change ? 'You changed to ' : 'You picked ') + label, sent: true }];
      render();
      bridge('answer', { id, label, text: o.text });
      return;
    }
    const sh = t.closest('[data-ship]');
    if (sh && it) { ship(it); return }
    const sv = t.closest('[data-srv]');
    if (sv && it) {
      if (sv.dataset.srv === 'starting' || sv.dataset.srv === 'checking') return;
      it.srv = { s: 'starting', why: 'Starting the server…', at: Math.floor(Date.now() / 1000) };
      render();
      bridge('warm', { id });
      return;
    }
    const a = t.closest('.it__go');
    if (a && it) {
      // The page first, so it starts loading now; then the card opens (a click on an open card's
      // title keeps it open).
      e.preventDefault();
      bridge('link', { k: it.k, url: it.url });
      if (!expanded.has(id)) { expanded.add(id); render() }
      return;
    }
    const img = t.closest('.it__shot');
    if (img) { zoom(img); return }
    const q = t.closest('[data-quick]');
    if (q && it) {
      pending[id] = { text: 'Sending…' };
      render();
      bridge('quick', { id, what: q.dataset.quick });
      return;
    }
    // Anywhere else on a card: open or close it. Not its controls, and not when you selected text.
    if (it && !t.closest('button, a, textarea, input, select, .reply')) {
      if (window.getSelection && String(window.getSelection()).length) return;
      if (expanded.has(id)) expanded.delete(id); else expanded.add(id);
      render();
      return;
    }
    const name = t.closest('.grp__name');
    if (name) { bridge('open', { k: name.dataset.k }); return }
    const kb = t.closest('[data-kind]');
    if (kb) {
      kindFilter = kindFilter === kb.dataset.kind ? '' : kb.dataset.kind;
      frozen = null;
      localStorage.setItem('rv.kind', kindFilter);
      render();
      return;
    }
    const vb = t.closest('[data-view]');
    if (vb) {
      view = vb.dataset.view;
      frozen = null;
      localStorage.setItem('rv.view', view);
      render();
      return;
    }
    const op = t.closest('[data-op]');
    if (op && op.dataset.op === 'reply' && it) {
      if (replying.has(id)) replying.delete(id); else replying.add(id);
      render();
      if (replying.has(id)) nodes.get(id)?.querySelector('textarea')?.focus();
      return;
    }
    if (op && op.dataset.op === 'toggleSent') {
      showSent = !showSent;
      localStorage.setItem('rv.sent', showSent ? '1' : '0');
      render();
      return;
    }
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
      frozen = null;
      localStorage.setItem('rv.filter', filter);
      render();
    }
  });
  document.addEventListener('dragover', e => { if ([...(e.dataTransfer?.types || [])].includes('Files')) e.preventDefault() });
  document.addEventListener('drop', e => { if ([...(e.dataTransfer?.types || [])].includes('Files')) e.preventDefault() });
  document.addEventListener('keydown', e => {
    if (e.key === 'Escape') { const lb = document.querySelector('.lb'); if (lb) { lb.remove(); e.preventDefault() } }
  });

  window.SBR = {
    set(d) { D = d; render() },
    // Pasted files or a picture (their paths, from Switchboard); none: the copied text goes in.
    addFiles(id, paths) {
      const text = pasteText[id]; delete pasteText[id];
      if (paths && paths.length) { addAtts(id, paths); return }
      const ta = nodes.get(id)?.querySelector('textarea');
      if (ta && text) { ta.focus(); document.execCommand('insertText', false, text) }
    },
    // Files dropped on the page (Switchboard takes the drop): the card under the pointer, else
    // the card whose box has the keyboard, else the only open box.
    dropFiles(paths, x, y) {
      let art = document.elementFromPoint(x, y)?.closest('article.it');
      if (!art) art = document.activeElement?.closest?.('article.it');
      if (!art) { const open = [...root.querySelectorAll('article.it')].filter(a => !a.querySelector('.reply').hidden); if (open.length === 1) art = open[0] }
      if (!art) return false;
      addAtts(art.dataset.id, paths);
      return true;
    },
    // Feedback went (or did not): the box empties and closes, or says why.
    sent(id, ok, message) {
      const n = nodes.get(id), ta = n && n.querySelector('textarea');
      if (ta) { ta.disabled = false; if (ok) { ta.value = ''; ta.style.height = '' } }
      if (ok) atts.delete(id);
      if (ok) replying.delete(id);
      if (!ok) shipping.delete(id);
      delete pending[id];
      if (!ok) pending[id] = { text: 'Not sent: ' + (message || 'the session did not take it.'), bad: true };
      render();
    },
    // Dictation into an item's box: start (keep what is there), partial (this stretch's words so
    // far), final (this stretch is done; the next one adds after it), stop.
    dictate(id, phase, text) {
      const n = nodes.get(id), ta = n && n.querySelector('textarea');
      if (phase === 'stop' || !ta) { delete dict[id]; return }
      if (phase === 'start' || dict[id] === undefined) dict[id] = ta.value;
      if (phase === 'start') return;
      const base = dict[id], words = String(text || '').trim();
      ta.value = base + (base && words && !/\s$/.test(base) ? ' ' : '') + words;
      if (phase === 'final') dict[id] = ta.value;
      ta.dispatchEvent(new Event('input'));
      if (document.activeElement === ta) ta.setSelectionRange(ta.value.length, ta.value.length);
    },
    // For checks: what the page shows.
    state() {
      return JSON.stringify({ mode, front: D && D.front, filter, kindFilter, view, showDone,
                              cards: [...root.querySelectorAll('article.it')].map(a => a.dataset.id),
                              groups: [...root.querySelectorAll('.grp__name')].map(b => b.textContent),
                              chips: [...root.querySelectorAll('.sum__k')].map(b => b.textContent.trim()),
                              atts: Object.fromEntries([...atts].map(([k, v]) => [k, v.map(p => p.split('/').pop())])),
                              replies: [...root.querySelectorAll('article.it')].filter(a => !a.querySelector('.reply').hidden).map(a => a.dataset.id),
                              open: [...root.querySelectorAll('article.it.is-open')].map(a => a.dataset.id),
                              opts: Object.fromEntries([...root.querySelectorAll('article.it')].map(a => [a.dataset.id, [...a.querySelectorAll('.opt')].map(b => b.dataset.opt + (b.classList.contains('pick') ? '*' : '') + (b.classList.contains('on') ? '!' : ''))])),
                              shipped: [...root.querySelectorAll('article.it')].filter(a => a.querySelector('.shipmark')).map(a => a.dataset.id),
                              ship: [...root.querySelectorAll('article.it')].filter(a => a.querySelector('[data-ship]')).map(a => a.dataset.id),
                              dictating: [...root.querySelectorAll('article.it')].filter(a => a.querySelector('.dict.on')).map(a => a.dataset.id),
                              stamp: !!document.querySelector('.stampfly'),
                              srv: Object.fromEntries([...root.querySelectorAll('article.it')].map(a => [a.dataset.id, a.querySelector('.srv')?.dataset.srv || ''])),
                              urlsShown: root.textContent.includes('://') });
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
