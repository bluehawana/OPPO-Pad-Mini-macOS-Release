// SPDX-License-Identifier: BSD-2-Clause-Patent
'use strict';

const $ = (id) => document.getElementById(id);
const enc = new TextEncoder();

const state = {
  sessions: [],
  current: localStorage.getItem('remoteos.session') || '',
  ws: null,
  retry: 0,
  retryTimer: null,
  ctrl: false,
  alt: false,
  fontSize: Number(localStorage.getItem('remoteos.font')) || 14,
};

const term = new Terminal({
  fontFamily: 'ui-monospace, "SF Mono", Menlo, Consolas, monospace',
  fontSize: state.fontSize,
  cursorBlink: true,
  scrollback: 10000,
  allowProposedApi: false,
  macOptionIsMeta: true,
  theme: { background: '#101418', foreground: '#e6edf3', cursor: '#4da3ff', selectionBackground: '#264f78' },
});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);
term.open($('term'));

// ---- layout: keep the terminal above the on-screen keyboard ----
function layout() {
  const vv = window.visualViewport;
  const app = $('app');
  if (vv) {
    app.style.height = vv.height + 'px';
    app.style.top = vv.offsetTop + 'px';
  }
  try { fit.fit(); } catch (_) { /* not visible yet */ }
  sendResize();
}
if (window.visualViewport) {
  visualViewport.addEventListener('resize', layout);
  visualViewport.addEventListener('scroll', layout);
}
window.addEventListener('resize', layout);
window.addEventListener('orientationchange', () => setTimeout(layout, 200));

function setDot(kind, title) {
  const d = $('dot');
  d.className = 'dot ' + kind;
  d.title = title;
}
function notice(text) {
  const n = $('notice');
  n.textContent = text || '';
  n.hidden = !text;
}

// ---- sessions ----
async function api(method, path, body) {
  const res = await fetch(path, {
    method,
    headers: body ? { 'Content-Type': 'application/json' } : undefined,
    body: body ? JSON.stringify(body) : undefined,
  });
  if (res.status === 204) return null;
  const text = await res.text();
  let data = null;
  try { data = JSON.parse(text); } catch (_) { /* plain text error */ }
  if (!res.ok) throw new Error((data && data.error) || text.trim() || ('HTTP ' + res.status));
  return data;
}

async function refresh() {
  try {
    state.sessions = await api('GET', 'api/sessions');
  } catch (e) {
    setDot('off', 'Host not reachable');
    notice('Cannot reach the Mac. Retrying…');
    return false;
  }
  const sel = $('sessions');
  sel.replaceChildren(...state.sessions.map((s) => {
    const o = document.createElement('option');
    o.value = s.id;
    o.textContent = s.name;
    return o;
  }));
  const has = state.sessions.length > 0;
  $('empty').hidden = has;
  $('end').disabled = !has;
  sel.disabled = !has;
  if (!has) {
    state.current = '';
    closeSocket();
    setDot('on', 'Connected, no session');
    notice('');
    return true;
  }
  if (!state.sessions.some((s) => s.id === state.current)) state.current = state.sessions[state.sessions.length - 1].id;
  sel.value = state.current;
  return true;
}

function closeSocket() {
  clearTimeout(state.retryTimer);
  if (state.ws) {
    state.ws.onclose = null;
    state.ws.close();
    state.ws = null;
  }
}

function connect() {
  closeSocket();
  if (!state.current) return;
  localStorage.setItem('remoteos.session', state.current);
  const id = state.current;
  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const ws = new WebSocket(`${proto}//${location.host}${location.pathname.replace(/[^/]*$/, '')}ws?session=${encodeURIComponent(id)}`);
  ws.binaryType = 'arraybuffer';
  state.ws = ws;
  setDot('wait', 'Connecting');
  let first = true;
  ws.onopen = () => {
    state.retry = 0;
    setDot('on', 'Connected');
    notice('');
    term.reset();
    layout();
    term.focus();
  };
  ws.onmessage = (ev) => {
    if (typeof ev.data === 'string') return;
    term.write(new Uint8Array(ev.data));
    if (first) { first = false; sendResize(true); }
  };
  ws.onclose = async (ev) => {
    if (state.ws !== ws) return;
    state.ws = null;
    setDot('off', 'Disconnected');
    if (ev.reason === 'session ended') {
      notice('Session ended');
      await refresh();
      if (state.current && state.current !== id) connect();
      else setTimeout(() => notice(''), 1500);
      return;
    }
    const wait = Math.min(8000, 300 * 2 ** state.retry++);
    notice('Connection lost. Reconnecting…');
    state.retryTimer = setTimeout(async () => { if (await refresh()) connect(); else state.retryTimer = setTimeout(reconnectLoop, wait); }, wait);
  };
}
async function reconnectLoop() {
  if (await refresh()) connect();
  else state.retryTimer = setTimeout(reconnectLoop, 3000);
}

let lastSize = '';
function sendResize(force) {
  const ws = state.ws;
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const size = term.cols + 'x' + term.rows;
  if (!force && size === lastSize) return;
  lastSize = size;
  ws.send(JSON.stringify({ type: 'resize', cols: term.cols, rows: term.rows }));
}

function send(data) {
  const ws = state.ws;
  if (ws && ws.readyState === WebSocket.OPEN) ws.send(enc.encode(data));
}

// ---- input, with sticky Ctrl and Alt from the key row ----
function applyModifiers(data) {
  if (!state.ctrl && !state.alt) return data;
  let out = data;
  if (state.ctrl && data.length === 1) {
    const c = data.toUpperCase().charCodeAt(0);
    if (c >= 63 && c <= 95) out = String.fromCharCode(c === 63 ? 127 : c - 64);
    else if (data === ' ') out = '\x00';
  }
  if (state.alt) out = '\x1b' + out;
  state.ctrl = state.alt = false;
  paintModifiers();
  return out;
}
term.onData((data) => send(applyModifiers(data)));
term.onResize(() => sendResize());

const KEYS = [
  { label: 'esc', send: '\x1b' },
  { label: 'tab', send: '\t' },
  { label: 'ctrl', mod: 'ctrl' },
  { label: 'alt', mod: 'alt' },
  { gap: true },
  { label: '←', send: '\x1b[D', repeat: true }, { label: '↓', send: '\x1b[B', repeat: true },
  { label: '↑', send: '\x1b[A', repeat: true }, { label: '→', send: '\x1b[C', repeat: true },
  { gap: true },
  { label: '^C', send: '\x03' }, { label: '^D', send: '\x04' }, { label: '^Z', send: '\x1a' },
  { label: '^L', send: '\x0c' }, { label: '^R', send: '\x12' },
  { gap: true },
  { label: '⇧tab', send: '\x1b[Z' },
  { label: 'home', send: '\x1b[H' }, { label: 'end', send: '\x1b[F' },
  { label: 'pgup', send: '\x1b[5~' }, { label: 'pgdn', send: '\x1b[6~' },
  { gap: true },
  { label: '|', send: '|' }, { label: '~', send: '~' }, { label: '/', send: '/' }, { label: '-', send: '-' },
  { label: '_', send: '_' }, { label: '`', send: '`' }, { label: '$', send: '$' }, { label: '&', send: '&' },
  { gap: true },
  { label: 'paste', action: 'paste' },
];

function paintModifiers() {
  for (const b of document.querySelectorAll('#keys button[data-mod]')) {
    b.classList.toggle('held', !!state[b.dataset.mod]);
    b.setAttribute('aria-pressed', String(!!state[b.dataset.mod]));
  }
}

async function pasteClipboard() {
  try {
    const text = await navigator.clipboard.readText();
    if (text) term.paste(text);
  } catch (_) {
    notice('Paste was not allowed. Long-press the terminal and choose Paste.');
    setTimeout(() => notice(''), 2500);
  }
}

function buildKeys() {
  const nav = $('keys');
  for (const k of KEYS) {
    if (k.gap) { const g = document.createElement('span'); g.className = 'gap'; nav.append(g); continue; }
    const b = document.createElement('button');
    b.type = 'button';
    b.textContent = k.label;
    b.tabIndex = -1;
    if (k.mod) b.dataset.mod = k.mod;
    let timer = null, moved = false, startX = 0;
    const fire = () => {
      if (k.mod) { state[k.mod] = !state[k.mod]; paintModifiers(); }
      else if (k.action === 'paste') pasteClipboard();
      else send(applyModifiers(k.send));
    };
    const stop = () => { clearTimeout(timer); clearInterval(timer); timer = null; };
    // pointerdown + preventDefault keeps focus in the terminal, so the on-screen keyboard stays up.
    b.addEventListener('pointerdown', (e) => {
      e.preventDefault();
      moved = false; startX = e.clientX;
      if (k.repeat) {
        fire();
        timer = setTimeout(() => { timer = setInterval(fire, 60); }, 350);
      }
    });
    b.addEventListener('pointermove', (e) => { if (Math.abs(e.clientX - startX) > 8) { moved = true; stop(); } });
    b.addEventListener('pointerup', (e) => { e.preventDefault(); const wasRepeat = k.repeat; stop(); if (!wasRepeat && !moved) fire(); });
    b.addEventListener('pointercancel', stop);
    b.addEventListener('pointerleave', stop);
    nav.append(b);
  }
}

// ---- header actions ----
$('sessions').addEventListener('change', (e) => { state.current = e.target.value; connect(); });

function openDialog() {
  $('dlg-name').value = '';
  $('dlg-cwd').value = localStorage.getItem('remoteos.cwd') || '';
  $('dlg-err').hidden = true;
  $('dlg').showModal();
}
$('new').addEventListener('click', openDialog);
$('first').addEventListener('click', openDialog);
$('dlg-ok').addEventListener('click', async (e) => {
  e.preventDefault();
  const cwd = $('dlg-cwd').value.trim();
  try {
    const s = await api('POST', 'api/sessions', { name: $('dlg-name').value.trim(), cwd });
    localStorage.setItem('remoteos.cwd', cwd);
    $('dlg').close();
    state.current = s.id;
    await refresh();
    connect();
  } catch (err) {
    $('dlg-err').textContent = err.message;
    $('dlg-err').hidden = false;
  }
});

let endArmed = null;
$('end').addEventListener('click', async () => {
  const b = $('end');
  if (!state.current) return;
  if (!endArmed) {
    b.textContent = 'Really end?';
    endArmed = setTimeout(() => { endArmed = null; b.textContent = 'End'; }, 3000);
    return;
  }
  clearTimeout(endArmed); endArmed = null; b.textContent = 'End';
  try { await api('DELETE', 'api/sessions/' + encodeURIComponent(state.current)); } catch (_) { /* already gone */ }
});

function setFont(size) {
  state.fontSize = Math.max(9, Math.min(28, size));
  localStorage.setItem('remoteos.font', String(state.fontSize));
  term.options.fontSize = state.fontSize;
  layout();
}
$('smaller').addEventListener('click', () => setFont(state.fontSize - 1));
$('larger').addEventListener('click', () => setFont(state.fontSize + 1));

// Coming back from the background: mobile browsers often leave a dead socket.
document.addEventListener('visibilitychange', async () => {
  if (document.visibilityState !== 'visible') return;
  if (!state.ws || state.ws.readyState !== WebSocket.OPEN) { if (await refresh()) connect(); }
});
window.addEventListener('online', async () => { if (await refresh()) connect(); });

buildKeys();
paintModifiers();
layout();
reconnectLoop();
