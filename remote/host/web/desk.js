// SPDX-License-Identifier: BSD-2-Clause-Patent
'use strict';

const $ = (id) => document.getElementById(id);
const canvas = $('screen');
const ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });
const stage = $('stage');
const trap = $('trap');

const S = {
  ws: null, retry: 0, retryTimer: null,
  decoder: null, configKey: '', waitKey: true,
  info: null,
  trackpad: localStorage.getItem('remoteos.trackpad') === '1',
  uiScale: Number(localStorage.getItem('remoteos.uiscale')) || 0, geomW: 0,
  fill: false, panX: 0, panY: 0, scale: 1, offX: 0, offY: 0,
  mods: 0,          // sticky modifiers from the key row
  frames: 0, bytes: 0, lastStat: performance.now(),
};
const MOD = { shift: 1, ctrl: 2, alt: 4, cmd: 8 };

// ---------- status ----------
function setDot(kind, title) { const d = $('dot'); d.className = 'dot ' + kind; d.title = title; }
function notice(text, ms) {
  const n = $('notice'); n.textContent = text || ''; n.hidden = !text;
  if (text && ms) setTimeout(() => { if (n.textContent === text) n.hidden = true; }, ms);
}
function problem(title, text) {
  $('problem-title').textContent = title; $('problem-text').textContent = text; $('problem').hidden = false;
}

// ---------- layout ----------
function layout() {
  const vv = window.visualViewport, app = $('app');
  if (vv) { app.style.height = vv.height + 'px'; app.style.top = vv.offsetTop + 'px'; }
  const sw = stage.clientWidth, sh = stage.clientHeight, cw = canvas.width, ch = canvas.height;
  if (!sw || !sh || !cw) return;
  const fit = Math.min(sw / cw, sh / ch), fill = Math.max(sw / cw, sh / ch);
  S.scale = S.fill ? fill : fit;
  const w = cw * S.scale, h = ch * S.scale;
  const maxX = Math.max(0, w - sw), maxY = Math.max(0, h - sh);
  S.panX = Math.min(Math.max(S.panX, 0), maxX); S.panY = Math.min(Math.max(S.panY, 0), maxY);
  S.offX = w < sw ? (sw - w) / 2 : -S.panX;
  S.offY = h < sh ? (sh - h) / 2 : -S.panY;
  canvas.style.transform = `translate(${S.offX}px, ${S.offY}px) scale(${S.scale})`;
}
if (window.visualViewport) { visualViewport.addEventListener('resize', layout); visualViewport.addEventListener('scroll', layout); }
window.addEventListener('resize', layout);
// Rotating the device changes the stage width; the on-screen keyboard only changes its height.
let regeom = null;
function widthChanged() {
  if (!S.geomW || Math.abs(stage.clientWidth - S.geomW) < 24) return;
  clearTimeout(regeom);
  regeom = setTimeout(() => { if (Math.abs(stage.clientWidth - S.geomW) >= 24) { trap.blur(); setTimeout(connect, 150); } }, 700);
}
window.addEventListener('resize', widthChanged);

// ---------- video ----------
const hex2 = (n) => n.toString(16).padStart(2, '0');

function onConfig(buf) {
  const key = Array.from(buf, hex2).join('');
  if (key === S.configKey && S.decoder && S.decoder.state === 'configured') return;
  S.configKey = key;
  if (S.decoder && S.decoder.state !== 'closed') S.decoder.close();
  S.decoder = new VideoDecoder({
    output(frame) {
      if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
        canvas.width = frame.displayWidth; canvas.height = frame.displayHeight; layout();
      }
      ctx.drawImage(frame, 0, 0);
      frame.close();
      S.frames++;
    },
    error(e) { console.warn('decoder', e); S.configKey = ''; S.waitKey = true; send({ t: 'keyframe' }); },
  });
  S.decoder.configure({ codec: `avc1.${hex2(buf[1])}${hex2(buf[2])}${hex2(buf[3])}`, description: buf, optimizeForLatency: true });
  S.waitKey = true;
}

function onVideo(flags, pts, data) {
  S.bytes += data.byteLength;
  const d = S.decoder;
  if (!d || d.state !== 'configured') return;
  const key = (flags & 1) === 1;
  if (S.waitKey && !key) return;
  if (d.decodeQueueSize > 6 && !key) { S.waitKey = true; send({ t: 'keyframe' }); return; }
  S.waitKey = false;
  d.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: pts, data }));
}

setInterval(() => {
  const now = performance.now(), dt = (now - S.lastStat) / 1000;
  if (S.ws && S.ws.readyState === 1) $('stats').textContent = `${Math.round(S.frames / dt)} fps · ${(S.bytes * 8 / dt / 1e6).toFixed(1)} Mbit/s`;
  else $('stats').textContent = '';
  S.frames = 0; S.bytes = 0; S.lastStat = now;
}, 1000);

// ---------- connection ----------
function send(obj) { if (S.ws && S.ws.readyState === 1) S.ws.send(JSON.stringify(obj)); }

// The Mac builds a screen with the shape of this device's stage. Small phones get
// more points than they have, so that macOS windows still fit; text is smaller there.
const UI_SCALES = [1, 1.25, 1.5, 2];
function wantedScreen() {
  const w = stage.clientWidth, h = stage.clientHeight;
  if (!w || !h) return null;
  const k = S.uiScale || Math.max(1, 600 / Math.min(w, h), 960 / Math.max(w, h));
  return { w: Math.round(w * k), h: Math.round(h * k), k };
}

function connect() {
  clearTimeout(S.retryTimer);
  if (S.ws) { const old = S.ws; S.ws = null; old.onclose = null; old.close(); }
  if (!('VideoDecoder' in window)) {
    problem('This browser cannot decode the stream', window.isSecureContext
      ? 'It has no WebCodecs video decoder. Use a current Safari or Chrome.'
      : 'Video decoding needs a secure page. Open the https:// address of the host, not a plain http:// one.');
    return;
  }
  $('problem').hidden = true;
  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const want = wantedScreen();
  S.geomW = stage.clientWidth;
  const query = want ? `?w=${want.w}&h=${want.h}` : '';
  const ws = new WebSocket(`${proto}//${location.host}${location.pathname.replace(/[^/]*$/, '')}desk${query}`);
  ws.binaryType = 'arraybuffer';
  S.ws = ws; S.waitKey = true; S.configKey = '';
  setDot('wait', 'Connecting');
  let fatal = false;
  ws.onopen = () => { S.retry = 0; setDot('on', 'Connected'); notice(''); };
  ws.onmessage = (ev) => {
    if (typeof ev.data === 'string') {
      let m; try { m = JSON.parse(ev.data); } catch (_) { return; }
      if (m.type === 'error') { fatal = true; problem('The Mac could not share its screen', m.message); }
      if (m.type === 'info') {
        S.info = m;
        if (!m.inputAccess) notice('View only: allow Accessibility for the host on the Mac to control it.', 8000);
      }
      return;
    }
    const b = new Uint8Array(ev.data);
    if (b[0] === 3) onConfig(b.slice(10));
    else if (b[0] === 1) onVideo(b[1], Number(new DataView(ev.data).getBigUint64(2)), b.subarray(10));
  };
  ws.onclose = () => {
    if (S.ws !== ws) return;
    S.ws = null; setDot('off', 'Disconnected');
    if (fatal) return;
    notice('Connection lost. Reconnecting…');
    S.retryTimer = setTimeout(connect, Math.min(8000, 300 * 2 ** S.retry++));
  };
}
$('retry').addEventListener('click', connect);
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && (!S.ws || S.ws.readyState > 1)) connect();
});
window.addEventListener('online', () => { if (!S.ws || S.ws.readyState > 1) connect(); });

// ---------- pointer input ----------
function norm(e) {
  const r = stage.getBoundingClientRect();
  const x = (e.clientX - r.left - S.offX) / (canvas.width * S.scale);
  const y = (e.clientY - r.top - S.offY) / (canvas.height * S.scale);
  return { x: Math.min(Math.max(x, 0), 1), y: Math.min(Math.max(y, 0), 1) };
}
function takeMods() { const m = S.mods; return m; }
function clearSticky() { if (S.mods) { S.mods = 0; paintMods(); } }
function click(button) {
  const m = takeMods();
  send({ t: 'btn', b: button, d: 1, m }); send({ t: 'btn', b: button, d: 0, m });
  clearSticky();
}

const touches = new Map();   // pointerId -> {x, y, sx, sy}
let g = null;                // current touch gesture
const TAP_MS = 280, HOLD_MS = 480, SLOP = 8;

function gestureStart(e) {
  g = { kind: 'pending', t0: performance.now(), moved: false, dragging: false, fingers: 1, hold: null, right: false };
  if (!S.trackpad) send({ t: 'abs', ...norm(e), m: S.mods });
  g.hold = setTimeout(() => {
    if (!g || g.moved || g.fingers !== 1) return;
    if (S.trackpad) { g.dragging = true; send({ t: 'btn', b: 0, d: 1, m: S.mods }); notice('Dragging', 800); }
    else { g.right = true; click(1); }
  }, HOLD_MS);
}

stage.addEventListener('pointerdown', (e) => {
  if (e.target.closest('#problem')) return;
  e.preventDefault();
  if (e.pointerType === 'mouse' || e.pointerType === 'pen') {
    stage.setPointerCapture(e.pointerId);
    send({ t: 'abs', ...norm(e), m: S.mods });
    send({ t: 'btn', b: e.button === 2 ? 1 : e.button === 1 ? 2 : 0, d: 1, m: S.mods | hwMods(e) });
    return;
  }
  stage.setPointerCapture(e.pointerId);
  touches.set(e.pointerId, { x: e.clientX, y: e.clientY, sx: e.clientX, sy: e.clientY });
  if (touches.size === 1) gestureStart(e);
  else if (g) {
    clearTimeout(g.hold);
    if (g.dragging) { send({ t: 'btn', b: 0, d: 0, m: 0 }); g.dragging = false; }
    g.fingers = Math.max(g.fingers, touches.size);
    g.kind = 'multi';
  }
});

stage.addEventListener('pointermove', (e) => {
  if (e.pointerType === 'mouse' || e.pointerType === 'pen') { send({ t: 'abs', ...norm(e), m: S.mods | hwMods(e) }); return; }
  const t = touches.get(e.pointerId);
  if (!t || !g) return;
  const dx = e.clientX - t.x, dy = e.clientY - t.y;
  t.x = e.clientX; t.y = e.clientY;
  if (!g.moved && Math.hypot(e.clientX - t.sx, e.clientY - t.sy) > SLOP) { g.moved = true; clearTimeout(g.hold); }
  if (!g.moved) return;
  if (g.kind === 'multi') {
    // Two fingers scroll the Mac; the content follows the fingers. Half per finger, as both report.
    if (S.fill && touches.size >= 3) { S.panX -= dx / touches.size; S.panY -= dy / touches.size; layout(); return; }
    send({ t: 'scroll', dx: (dx / touches.size) * 2, dy: (dy / touches.size) * 2, m: S.mods });
    return;
  }
  if (S.trackpad) {
    const speed = 1.6 * (S.info ? S.info.pointsWidth / Math.max(stage.clientWidth, 1) : 1);
    send({ t: 'rel', dx: dx * Math.max(speed, 1), dy: dy * Math.max(speed, 1), m: S.mods });
  } else {
    if (!g.dragging && !g.right) { g.dragging = true; send({ t: 'btn', b: 0, d: 1, m: S.mods }); }
    send({ t: 'abs', ...norm(e), m: S.mods });
  }
});

function touchEnd(e) {
  if (e.pointerType === 'mouse' || e.pointerType === 'pen') {
    send({ t: 'btn', b: e.button === 2 ? 1 : e.button === 1 ? 2 : 0, d: 0, m: S.mods | hwMods(e) });
    clearSticky();
    return;
  }
  if (!touches.delete(e.pointerId) || !g) return;
  if (touches.size > 0) return;
  clearTimeout(g.hold);
  const quick = performance.now() - g.t0 < TAP_MS;
  if (g.dragging) { send({ t: 'btn', b: 0, d: 0, m: S.mods }); clearSticky(); }
  else if (g.kind === 'multi') { if (!g.moved && quick && g.fingers === 2) click(1); }
  else if (!g.moved && !g.right) click(0);
  g = null;
}
stage.addEventListener('pointerup', touchEnd);
stage.addEventListener('pointercancel', (e) => {
  touches.delete(e.pointerId);
  if (g && touches.size === 0) { clearTimeout(g.hold); if (g.dragging) send({ t: 'btn', b: 0, d: 0, m: 0 }); g = null; }
});
stage.addEventListener('contextmenu', (e) => e.preventDefault());
stage.addEventListener('wheel', (e) => {
  e.preventDefault();
  const k = e.deltaMode === 1 ? 16 : 1;
  send({ t: 'scroll', dx: -e.deltaX * k, dy: -e.deltaY * k, m: S.mods | hwMods(e) });
}, { passive: false });

// ---------- keyboard ----------
const CODES = {
  KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9, KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14,
  KeyR: 15, KeyY: 16, KeyT: 17, Digit1: 18, Digit2: 19, Digit3: 20, Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24, Digit9: 25,
  Digit7: 26, Minus: 27, Digit8: 28, Digit0: 29, BracketRight: 30, KeyO: 31, KeyU: 32, BracketLeft: 33, KeyI: 34, KeyP: 35,
  Enter: 36, KeyL: 37, KeyJ: 38, Quote: 39, KeyK: 40, Semicolon: 41, Backslash: 42, Comma: 43, Slash: 44, KeyN: 45, KeyM: 46,
  Period: 47, Tab: 48, Space: 49, Backquote: 50, Backspace: 51, Escape: 53, MetaRight: 54, MetaLeft: 55, ShiftLeft: 56,
  CapsLock: 57, AltLeft: 58, ControlLeft: 59, ShiftRight: 60, AltRight: 61, ControlRight: 62, F1: 122, F2: 120, F3: 99, F4: 118,
  F5: 96, F6: 97, F7: 98, F8: 100, F9: 101, F10: 109, F11: 103, F12: 111, Home: 115, PageUp: 116, Delete: 117, End: 119,
  PageDown: 121, ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126,
};
// Soft keyboards often leave `code` empty; these keys are then found by `key`.
const BY_KEY = { Enter: 36, Backspace: 51, Tab: 48, Escape: 53, ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126, ' ': 49 };
const CHAR_CODES = {};
for (const [k, v] of Object.entries(CODES)) {
  if (k.startsWith('Key')) CHAR_CODES[k[3].toLowerCase()] = v;
  if (k.startsWith('Digit')) CHAR_CODES[k[5]] = v;
}
Object.assign(CHAR_CODES, { ' ': 49, '-': 27, '=': 24, '[': 33, ']': 30, ';': 41, "'": 39, ',': 43, '.': 47, '/': 44, '\\': 42, '`': 50 });

function hwMods(e) { return (e.shiftKey ? 1 : 0) | (e.ctrlKey ? 2 : 0) | (e.altKey ? 4 : 0) | (e.metaKey ? 8 : 0); }
const pressed = new Map(); // event key id -> mac key code

function keyDown(e) {
  if (e.isComposing || e.keyCode === 229) return;        // an input method is composing; text arrives by input events
  const hw = hwMods(e), mods = hw | S.mods;
  const printable = e.key.length === 1;
  if (printable && !(mods & (MOD.ctrl | MOD.alt | MOD.cmd))) return;   // plain text: handled by the input event
  let code = CODES[e.code];
  if (code === undefined) code = BY_KEY[e.key];
  if (code === undefined && printable) code = CHAR_CODES[e.key.toLowerCase()];
  if (code === undefined) return;
  e.preventDefault();
  pressed.set(e.code || e.key, code);
  send({ t: 'key', c: code, d: 1, m: mods });
}
function keyUp(e) {
  const id = e.code || e.key, code = pressed.get(id);
  if (code === undefined) return;
  pressed.delete(id);
  e.preventDefault();
  send({ t: 'key', c: code, d: 0, m: hwMods(e) });
  if (code < 54 || code > 62) clearSticky();
}
window.addEventListener('keydown', keyDown);
window.addEventListener('keyup', keyUp);
window.addEventListener('blur', () => { pressed.clear(); send({ t: 'release' }); });

trap.addEventListener('beforeinput', (e) => {
  if (e.inputType === 'deleteContentBackward' && !trap.value) { tapKey(51); e.preventDefault(); }
  else if (e.inputType === 'insertLineBreak' || e.inputType === 'insertParagraph') { tapKey(36); e.preventDefault(); }
});
trap.addEventListener('input', (e) => {
  if (e.isComposing) return;
  const text = trap.value;
  trap.value = '';
  if (text) { send({ t: 'text', s: text }); clearSticky(); }
});
trap.addEventListener('compositionend', () => {
  const text = trap.value; trap.value = '';
  if (text) send({ t: 'text', s: text });
});

function tapKey(code, extraMods) {
  const m = S.mods | (extraMods || 0);
  send({ t: 'key', c: code, d: 1, m }); send({ t: 'key', c: code, d: 0, m });
  clearSticky();
}

// ---------- key row ----------
const KEYS = [
  { label: '⌘', mod: 'cmd' }, { label: '⌃', mod: 'ctrl' }, { label: '⌥', mod: 'alt' }, { label: '⇧', mod: 'shift' },
  { gap: true },
  { label: 'esc', code: 53 }, { label: 'tab', code: 48 }, { label: '⌫', code: 51, repeat: true }, { label: '⏎', code: 36 },
  { gap: true },
  { label: '←', code: 123, repeat: true }, { label: '↓', code: 125, repeat: true }, { label: '↑', code: 126, repeat: true }, { label: '→', code: 124, repeat: true },
  { gap: true },
  { label: '⌘C', code: 8, mods: 8 }, { label: '⌘V', code: 9, mods: 8 }, { label: '⌘Z', code: 6, mods: 8 }, { label: '⌘A', code: 0, mods: 8 },
  { label: '⌘W', code: 13, mods: 8 }, { label: '⌘Q', code: 12, mods: 8 },
  { gap: true },
  { label: '⌘Tab', code: 48, mods: 8 }, { label: '⌘Space', code: 49, mods: 8 }, { label: 'Mission', code: 126, mods: 2 },
  { label: '◀ Space', code: 123, mods: 2 }, { label: 'Space ▶', code: 124, mods: 2 },
  { gap: true },
  { label: 'right click', action: 'right' },
];
function paintMods() {
  for (const b of document.querySelectorAll('#keys button[data-mod]')) {
    const on = !!(S.mods & MOD[b.dataset.mod]);
    b.classList.toggle('held', on); b.setAttribute('aria-pressed', String(on));
  }
}
function buildKeys() {
  const nav = $('keys');
  for (const k of KEYS) {
    if (k.gap) { const s = document.createElement('span'); s.className = 'gap'; nav.append(s); continue; }
    const b = document.createElement('button');
    b.type = 'button'; b.textContent = k.label; b.tabIndex = -1;
    if (k.mod) b.dataset.mod = k.mod;
    let timer = null, moved = false, startX = 0;
    const fire = () => {
      if (k.mod) { S.mods ^= MOD[k.mod]; paintMods(); }
      else if (k.action === 'right') click(1);
      else tapKey(k.code, k.mods);
    };
    const stop = () => { clearTimeout(timer); clearInterval(timer); timer = null; };
    b.addEventListener('pointerdown', (e) => {
      e.preventDefault(); moved = false; startX = e.clientX;   // preventDefault keeps the on-screen keyboard up
      if (k.repeat) { fire(); timer = setTimeout(() => { timer = setInterval(fire, 70); }, 350); }
    });
    b.addEventListener('pointermove', (e) => { if (Math.abs(e.clientX - startX) > 8) { moved = true; stop(); } });
    b.addEventListener('pointerup', (e) => { e.preventDefault(); const rep = k.repeat; stop(); if (!rep && !moved) fire(); });
    b.addEventListener('pointercancel', stop);
    b.addEventListener('pointerleave', stop);
    nav.append(b);
  }
}

// ---------- header ----------
function paintMode() { const b = $('mode'); b.textContent = S.trackpad ? 'Trackpad' : 'Touch'; b.setAttribute('aria-pressed', String(S.trackpad)); }
$('mode').addEventListener('click', () => {
  S.trackpad = !S.trackpad; localStorage.setItem('remoteos.trackpad', S.trackpad ? '1' : '0'); paintMode();
  notice(S.trackpad ? 'Trackpad: slide to move, tap to click, hold then slide to drag' : 'Touch: tap to click, drag to drag, hold for right click', 2500);
});
$('kbd').addEventListener('pointerdown', (e) => {
  e.preventDefault();
  if (document.activeElement === trap) trap.blur(); else trap.focus({ preventScroll: true });
});
$('zoom').addEventListener('click', () => {
  S.fill = !S.fill; $('zoom').textContent = S.fill ? 'Fill' : 'Fit'; $('zoom').setAttribute('aria-pressed', String(S.fill)); layout();
  if (S.fill) notice('Fill: slide three fingers to pan', 2500);
});

function paintSize() { $('size').textContent = S.uiScale ? `Size ${S.uiScale}×` : 'Size auto'; }
$('size').addEventListener('click', () => {
  const i = UI_SCALES.indexOf(S.uiScale);
  S.uiScale = i === UI_SCALES.length - 1 ? 0 : UI_SCALES[i + 1];
  localStorage.setItem('remoteos.uiscale', String(S.uiScale));
  paintSize();
  notice('Resizing the Mac screen…', 1500);
  trap.blur(); setTimeout(connect, 150);
});
paintSize();

buildKeys(); paintMods(); paintMode(); layout(); connect();
