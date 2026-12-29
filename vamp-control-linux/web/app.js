'use strict';

/* Vamp Control for Linux — front end.
   The Go side owns identity, pairing, the encrypted channel and video decode;
   this page renders state, maps pointer/keyboard input, and draws the Mac's
   H.264 with WebCodecs, or the engine's MJPEG stream where that is missing. */

const $ = (id) => document.getElementById(id);

const QUALITY_LABELS = { performance: 'Fast', balanced: 'Balanced', quality: 'Quality', ultra: 'Ultra' };

let appState = null;
let dismissedMessages = new Set();
let overlayKey = '';
let localDialog = null;
let screenVisible = false;
let lastSessionID = '';
let sessionEndedAt = 0;

// Local pointer state for the remote screen.
let pointerDown = false;
let pointerButton = 'left';
let pointerId = null;
let nextMove = null;
let lastPoint = null;
let inputBusy = false;
const inputQueue = [];
let presses = new Map();
let shiftDown = false;
let panelsOpen = '';

/* ---------------- Keyboard map: KeyboardEvent.code → macOS virtual keycode ---------------- */

const MAC_KEYS = {
  Backquote: 50, Digit1: 18, Digit2: 19, Digit3: 20, Digit4: 21, Digit5: 23, Digit6: 22,
  Digit7: 26, Digit8: 28, Digit9: 25, Digit0: 29, Minus: 27, Equal: 24, Backspace: 51,
  Tab: 48, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyT: 17, KeyY: 16, KeyU: 32, KeyI: 34,
  KeyO: 31, KeyP: 35, BracketLeft: 33, BracketRight: 30, Backslash: 42,
  CapsLock: 57, KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyG: 5, KeyH: 4, KeyJ: 38, KeyK: 40,
  KeyL: 37, Semicolon: 41, Quote: 39, Enter: 36, ShiftLeft: 56, KeyZ: 6, KeyX: 7, KeyC: 8,
  KeyV: 9, KeyB: 11, KeyN: 45, KeyM: 46, Comma: 43, Period: 47, Slash: 44, ShiftRight: 60,
  ControlLeft: 59, MetaLeft: 55, AltLeft: 58, Space: 49, AltRight: 61, MetaRight: 54,
  ContextMenu: 110, ControlRight: 62, ArrowLeft: 123, ArrowUp: 126, ArrowDown: 125,
  ArrowRight: 124, Home: 115, End: 119, PageUp: 116, PageDown: 121, Insert: 114,
  Delete: 117, F1: 122, F2: 120, F3: 99, F4: 118, F5: 96, F6: 97, F7: 98, F8: 100,
  F9: 101, F10: 109, F11: 103, F12: 111, F13: 105, F14: 107, F15: 113, F16: 106,
  F17: 64, F18: 79, F19: 80, F20: 90, Numpad0: 82, Numpad1: 83, Numpad2: 84, Numpad3: 85,
  Numpad4: 86, Numpad5: 87, Numpad6: 88, Numpad7: 89, Numpad8: 91, Numpad9: 92,
  NumpadDecimal: 65, NumpadMultiply: 67, NumpadAdd: 69, NumpadClear: 71, NumpadSubtract: 78,
  NumpadDivide: 75, NumpadEnter: 76, NumpadEqual: 81, IntlBackslash: 10, IntlRo: 94,
  IntlYen: 93, PrintScreen: 105, ScrollLock: 107, Pause: 113,
};

const SHORTCUTS = [
  { label: '⌘ Tab', key: 48, mods: 1, title: 'App switcher' },
  { label: '⌘ Space', key: 49, mods: 1, title: 'Spotlight' },
  { label: '⌘ W', key: 13, mods: 1, title: 'Close window' },
  { label: '⌘ Q', key: 12, mods: 1, title: 'Quit app' },
  { label: '⌘ C', key: 8, mods: 1, title: 'Copy' },
  { label: '⌘ V', key: 9, mods: 1, title: 'Paste' },
  { label: '⌘ X', key: 7, mods: 1, title: 'Cut' },
  { label: '⌘ Z', key: 6, mods: 1, title: 'Undo' },
  { label: '⌘ A', key: 0, mods: 1, title: 'Select all' },
  { label: '⌘ S', key: 1, mods: 1, title: 'Save' },
  { label: '⌘ H', key: 4, mods: 1, title: 'Hide app' },
  { label: '⌘ M', key: 46, mods: 1, title: 'Minimise' },
  { label: '⌘ ⇧ 4', key: 21, mods: 3, title: 'Screenshot selection' },
  { label: '⌃ ⌘ Q', key: 12, mods: 9, title: 'Lock the Mac' },
  { label: '⌘ `', key: 50, mods: 1, title: 'Switch windows' },
];

const SPECIAL_KEYS = [
  { label: 'Esc', key: 53 }, { label: 'Tab', key: 48 }, { label: 'Return', key: 36 },
  { label: '⌫', key: 51, title: 'Delete' }, { label: '⌦', key: 117, title: 'Forward delete' },
  { label: '←', key: 123 }, { label: '↑', key: 126 }, { label: '↓', key: 125 }, { label: '→', key: 124 },
  { label: 'Home', key: 115 }, { label: 'End', key: 119 }, { label: 'PgUp', key: 116 }, { label: 'PgDn', key: 121 },
];

function modifiersFromEvent(e) {
  let mods = 0;
  if (e.metaKey) mods |= 1;
  if (e.shiftKey) mods |= 2;
  if (e.altKey) mods |= 4;
  if (e.ctrlKey) mods |= 8;
  return mods;
}

/* ---------------- API helpers ---------------- */

async function api(path, body) {
  try {
    const res = await fetch(path, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body || {}),
    });
    let data = null;
    try { data = await res.json(); } catch (_) {}
    if (!res.ok) return { ok: false, error: (data && data.error) || 'Request failed' };
    return data || { ok: true };
  } catch (err) {
    return { ok: false, error: 'The local engine is not responding' };
  }
}

function sendInput(payload, moveFirst) {
  if (!appState || !appState.session || appState.session.viewOnly) return;
  inputQueue.push({ payload, moveFirst });
  drainInput();
}

function toast(message, ms = 3200) {
  const node = $('toast');
  if (!node) return;
  node.textContent = message;
  node.classList.remove('hidden');
  clearTimeout(toast._timer);
  toast._timer = setTimeout(() => node.classList.add('hidden'), ms);
}

function el(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined) node.textContent = text;
  return node;
}

function fingerprintChunks(fp) {
  const wrap = el('div', 'fpchunks');
  const clean = String(fp || '').toLowerCase().replace(/[^a-f0-9]/g, '');
  for (let i = 0; i < clean.length; i += 8) {
    wrap.appendChild(el('div', 'fpchunk', clean.slice(i, i + 8)));
  }
  return wrap;
}

function glyphSVG() {
  return '<svg viewBox="0 0 32 32" width="24" height="24" aria-hidden="true">' +
    '<path d="M8 8.5 L16 14 L24 8.5 L24 12 L16 24.5 L8 12 Z" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linejoin="round"/>' +
    '<circle cx="16" cy="12.8" r="1.25" fill="#34d399"/>' +
    '</svg>';
}

function relativeTime(ms) {
  if (!ms) return '';
  const delta = Date.now() - ms;
  if (delta < 60_000) return 'just now';
  if (delta < 3_600_000) return Math.floor(delta / 60_000) + ' min ago';
  if (delta < 86_400_000) return Math.floor(delta / 3_600_000) + ' h ago';
  return Math.floor(delta / 86_400_000) + ' d ago';
}

/* ---------------- State subscription ---------------- */

function connectEvents() {
  const source = new EventSource('/events');
  source.addEventListener('state', (event) => {
    try {
      applyState(JSON.parse(event.data));
    } catch (err) {
      console.error('state parse', err);
    }
  });
  source.addEventListener('clipboard', (event) => {
    try {
      handleClipboardFromHost(JSON.parse(event.data).text || '');
    } catch (_) {}
  });
  source.onerror = () => {
    // EventSource reconnects on its own; surface a quiet hint if it stays down.
  };
}

async function boot() {
  connectEvents();
  try {
    const res = await fetch('/api/state');
    if (res.ok) applyState(await res.json());
  } catch (_) {}
  bindUI();
}

/* ---------------- State application ---------------- */

function applyState(next) {
  const nextJSON = JSON.stringify(next);
  if (applyState.lastJSON === nextJSON) return;
  applyState.lastJSON = nextJSON;
  const previous = appState;
  appState = next;
  trackConnection(next, previous);
  const app = next.app || {};
  $('device-name').textContent = app.deviceName || 'Linux';
  $('foot-version').textContent = 'Vamp Control ' + (app.version || '');
  $('device-chip').title = 'This device: ' + (app.deviceName || '') + ' — click to see its fingerprint';

  renderBanner(next);
  renderHosts(next);
  renderOverlay(next);
  renderSession(next);
}

function renderBanner(state) {
  const banner = $('banner');
  let message = '';
  if (state.error) message = state.error;
  else if (state.ffmpegAvailable === false) {
    message = 'ffmpeg is missing. Install it (sudo pacman -S ffmpeg) so Vamp Control can decode the Mac’s screen.';
  } else if (state.app && state.app.openssl && /not found|install/i.test(state.app.openssl)) {
    message = 'OpenSSL is missing. Install it (sudo pacman -S openssl) so Vamp Control can open secure channels.';
  }
  if (!message || dismissedMessages.has(message)) {
    banner.classList.add('hidden');
    return;
  }
  $('banner-text').textContent = message;
  banner.classList.remove('hidden');
}

$('banner-close').addEventListener('click', () => {
  const text = $('banner-text').textContent;
  if (text) dismissedMessages.add(text);
  $('banner').classList.add('hidden');
});

function renderHosts(state) {
  const grid = $('hosts');
  const hosts = state.hosts || [];
  const busy = state.phase && state.phase !== 'idle' && state.phase !== 'error';

  // Scanning label
  const discovered = hosts.filter((h) => h.discovered).length;
  const meta = $('scan-state');
  if (!state.discoveryEnabled) meta.textContent = 'Local discovery is off';
  else if (discovered === 0) meta.textContent = 'Scanning local network…';
  else meta.textContent = discovered + (discovered === 1 ? ' Mac found' : ' Macs found');

  // Empty state only when there is nothing at all to show.
  const empty = $('empty');
  if (hosts.length === 0) {
    grid.classList.add('hidden');
    empty.classList.remove('hidden');
  } else {
    grid.classList.remove('hidden');
    empty.classList.add('hidden');
  }

  grid.textContent = '';
  for (const host of hosts) {
    grid.appendChild(hostCard(host, busy));
  }
}

function hostCard(host, busy) {
  const card = el('article', 'host-card' + (host.discovered ? '' : ' offline'));
  const top = el('div', 'host-top');
  const glyph = el('div', 'host-glyph');
  glyph.innerHTML = glyphSVG();
  const names = el('div', 'host-names');
  names.appendChild(el('div', 'host-name', host.name || 'Mac'));
  const address = host.address || (host.addresses && host.addresses[0]) || '';
  const subParts = [];
  if (host.appVersion) subParts.push('Vamp Sync ' + host.appVersion);
  if (address) subParts.push(address);
  names.appendChild(el('div', 'host-sub', subParts.join(' · ') || host.fingerprint.slice(0, 16) + '…'));
  const badges = el('div', 'host-badges');
  if (host.trusted && host.discovered) badges.appendChild(el('span', 'badge live', 'Ready'));
  else if (host.trusted) badges.appendChild(el('span', 'badge trusted', 'Trusted'));
  else if (host.discovered) badges.appendChild(el('span', 'badge verify', 'New'));
  top.append(glyph, names, badges);

  const bottom = el('div', 'host-bottom');
  const status = el('div', 'host-status');
  const dot = el('span', 'dot ' + (host.trusted && host.discovered ? 'ok' : host.discovered ? 'warn' : 'idle'));
  let statusText;
  if (host.discovered && host.trusted) statusText = 'Trusted · approved on this device';
  else if (host.discovered) statusText = 'New Mac · verify its fingerprint';
  else if (host.trusted) statusText = 'Offline' + (host.lastSeen ? ' · ' + relativeTime(host.lastSeen) : '');
  else statusText = 'Offline';
  status.append(dot, el('span', '', statusText));
  const actions = el('div', 'host-actions');

  if (host.trusted) {
    const forget = el('button', 'btn quiet', 'Forget');
    forget.type = 'button';
    forget.title = 'Forget this Mac; it will need a fresh fingerprint check';
    forget.addEventListener('click', (e) => {
      e.stopPropagation();
      openConfirm(
        'Forget ' + (host.name || 'this Mac') + '?',
        'Vamp Control will ask you to compare its fingerprint again before the next connection. The Mac keeps its own approval until you remove this device in Vamp Sync.',
        'Forget Mac',
        async () => {
          const res = await api('/api/forget', { fingerprint: host.fingerprint });
          if (!res.ok) toast(res.error || 'Could not forget the Mac');
        }
      );
    });
    actions.appendChild(forget);
  }

  const connect = el('button', 'btn primary', host.trusted ? 'Connect' : 'Verify');
  connect.type = 'button';
  connect.disabled = !!busy;
  if (busy && appState && (appState.phase === 'connecting' || appState.phase === 'connecting_data' || appState.phase === 'verifying' || appState.phase === 'waiting_approval')) {
    connect.disabled = true;
  }
  connect.addEventListener('click', (e) => {
    e.stopPropagation();
    connectHost({ hostId: host.id || '', fingerprint: host.fingerprint || '' });
  });
  actions.appendChild(connect);
  bottom.append(status, actions);
  card.append(top, bottom);
  card.addEventListener('dblclick', () => {
    if (!connect.disabled) connectHost({ hostId: host.id || '', fingerprint: host.fingerprint || '' });
  });
  return card;
}

/* ---------------- Automatic reconnect ---------------- */

let reconnectTarget = null;
let wantConnected = false;
let hadSession = false;
let reconnectTimer = 0;
let reconnectBusy = false;
let reconnectTries = 0;
let reconnectNoticeShown = false;

function beginConnecting(req) {
  if (req.hostId || req.fingerprint) reconnectTarget = { hostId: req.hostId || '', fingerprint: req.fingerprint || '' };
  else if (req.address) reconnectTarget = { address: req.address };
  wantConnected = true;
  hadSession = false;
  reconnectTries = 0;
  reconnectNoticeShown = false;
  clearReconnect();
}

function connectFailed(error) {
  if (isTransientError(error)) scheduleReconnect();
  else wantConnected = false;
}

function clearReconnect() {
  clearTimeout(reconnectTimer);
  reconnectTimer = 0;
}

function stopConnecting() {
  wantConnected = false;
  hadSession = false;
  reconnectTries = 0;
  clearReconnect();
}

function cancelConnect() {
  stopConnecting();
  api('/api/cancel');
}

function isTransientError(message) {
  return !!message && /lost|Could not reach|No answer|ended the connection|decoder could not start|Could not open the secure screen channel|already in progress|already in a session|timed out|timeout/i.test(message);
}

function canReconnect() {
  if (!wantConnected || !reconnectTarget || !appState || appState.session) return false;
  if (appState.pendingConfirmation || appState.waiting) return false;
  return !appState.phase || appState.phase === 'idle' || appState.phase === 'error';
}

function scheduleReconnect() {
  if (reconnectTimer || reconnectBusy || !canReconnect()) return;
  if (!hadSession && reconnectTries >= 4) {
    wantConnected = false;
    return;
  }
  const delay = Math.min(1000 * 2 ** reconnectTries, 10000);
  reconnectTries += 1;
  reconnectTimer = setTimeout(runReconnect, delay);
}

async function runReconnect() {
  reconnectTimer = 0;
  if (!canReconnect()) return;
  reconnectBusy = true;
  const res = await api('/api/connect', reconnectTarget);
  reconnectBusy = false;
  if (res.ok) return;
  if (wantConnected && (hadSession || isTransientError(res.error))) scheduleReconnect();
  else wantConnected = false;
}

function trackConnection(next, previous) {
  const session = next.session;
  if (session) {
    hadSession = true;
    wantConnected = true;
    reconnectTries = 0;
    clearReconnect();
    if (session.hostID || session.hostFingerprint) {
      reconnectTarget = { hostId: session.hostID || '', fingerprint: session.hostFingerprint || '' };
    }
    if (reconnectNoticeShown) {
      reconnectNoticeShown = false;
      toast('Reconnected');
    }
    return;
  }
  if (next.pendingConfirmation || next.waiting) {
    clearReconnect();
    return;
  }
  if (!wantConnected || (next.phase !== 'error' && next.phase !== 'idle')) return;
  if (previous && previous.session) {
    if (!reconnectNoticeShown) {
      reconnectNoticeShown = true;
      toast(next.error ? 'Connection lost — reconnecting…' : 'Reconnecting…', 3500);
    }
    scheduleReconnect();
  } else if (isTransientError(next.error)) {
    scheduleReconnect();
  } else if (!reconnectBusy && next.phase === 'error' && reconnectTries > 0) {
    wantConnected = false;
  }
}

async function connectHost(req) {
  if (appState && appState.phase && appState.phase !== 'idle' && appState.phase !== 'error') return;
  dismissedMessages.clear();
  beginConnecting(req);
  const res = await api('/api/connect', req);
  if (!res.ok) {
    toast(res.error || 'Could not connect');
    connectFailed(res.error);
  }
}

function renderOverlay(state) {
  // Local dialogs (forget confirmation, device fingerprint) win over engine
  // dialogs so the user is never interrupted mid-decision.
  if (localDialog) {
    renderLocalDialog();
    return;
  }
  const overlay = $('overlay');
  if (state.pendingConfirmation) {
    const c = state.pendingConfirmation;
    const key = 'confirm:' + c.fingerprint + ':' + c.hostName;
    if (overlayKey !== key) {
      overlayKey = key;
      renderConfirmDialog(c);
    }
    overlay.classList.remove('hidden');
    return;
  }
  const busyPhases = ['connecting', 'verifying', 'connecting_data', 'waiting_approval'];
  if (busyPhases.includes(state.phase)) {
    const key = 'busy:' + state.phase + ':' + (state.waiting ? state.waiting.hostName : '');
    if (overlayKey !== key) {
      overlayKey = key;
      renderConnectingDialog(state);
    }
    overlay.classList.remove('hidden');
    return;
  }
  overlayKey = '';
  overlay.classList.add('hidden');
  overlay.textContent = '';
}

function renderConfirmDialog(confirmation) {
  const overlay = $('overlay');
  overlay.textContent = '';
  const dialog = el('div', 'dialog');
  const meta = el('div', 'meta-label', confirmation.olderSync ? 'Older Vamp Sync' : 'Check the code');
  const title = el('h2', 'dialog-title', confirmation.olderSync ? 'Older Vamp Sync on ' + confirmation.hostName : 'Is this your Mac?');
  title.id = 'overlay-title';
  const copy = el('p', 'dialog-copy', confirmation.olderSync
    ? 'It can’t prove its identity before pairing. Update Vamp Sync on that Mac, or connect anyway.'
    : 'Compare this with the Host fingerprint in Vamp Sync on ' + confirmation.hostName + '. Continue only if every group matches.');
  dialog.append(meta, title, copy);
  if (confirmation.fingerprint) dialog.appendChild(fingerprintChunks(confirmation.fingerprint));
  const actions = el('div', 'dialog-actions');
  const cancel = el('button', 'btn glass', 'Cancel');
  cancel.type = 'button';
  cancel.addEventListener('click', () => {
    stopConnecting();
    api('/api/confirm', { accept: false });
  });
  const ok = el('button', 'btn primary', confirmation.olderSync ? 'Connect Anyway' : 'It Matches');
  ok.type = 'button';
  ok.addEventListener('click', () => api('/api/confirm', { accept: true }));
  actions.append(cancel, ok);
  dialog.appendChild(actions);
  overlay.appendChild(dialog);
  // Never default Enter to confirming a fingerprint nobody looked at.
  cancel.focus();
}

function renderConnectingDialog(state) {
  const overlay = $('overlay');
  overlay.textContent = '';
  const dialog = el('div', 'dialog');

  if (state.waiting) {
    const w = state.waiting;
    dialog.appendChild(el('div', 'meta-label', 'One‑time approval'));
    const title = el('h2', 'dialog-title', 'Approve on ' + w.hostName);
    title.id = 'overlay-title';
    dialog.appendChild(title);
    dialog.appendChild(el('p', 'dialog-copy', 'Vamp Sync on ' + w.hostName + ' is asking to approve a new device. Check that it shows this device and the same fingerprint, then approve it on the Mac.'));
    const box = el('div', 'waiting-fp');
    box.appendChild(el('div', 'device-name-inline', w.deviceName || 'Linux'));
    if (w.fingerprint) box.appendChild(fingerprintChunks(w.fingerprint));
    box.appendChild(el('div', 'fp-label', 'This device’s fingerprint'));
    dialog.appendChild(box);
    const actions = el('div', 'dialog-actions');
    const cancel = el('button', 'btn glass', 'Cancel');
    cancel.type = 'button';
    cancel.addEventListener('click', cancelConnect);
    actions.appendChild(cancel);
    dialog.appendChild(actions);
    overlay.appendChild(dialog);
    return;
  }

  const sp = el('div', 'spinner big');
  const title = el('h2', 'dialog-title', state.phase === 'connecting_data' ? 'Opening the screen channel…' : 'Connecting…');
  title.id = 'overlay-title';
  const copy = el('p', 'dialog-copy', state.phase === 'connecting_data'
    ? 'Securing the video link to the Mac.'
    : 'Contacting the Mac and verifying its fingerprint.');
  const actions = el('div', 'dialog-actions');
  const cancel = el('button', 'btn glass', 'Cancel');
  cancel.type = 'button';
  cancel.addEventListener('click', cancelConnect);
  actions.appendChild(cancel);
  dialog.append(sp, title, copy, actions);
  overlay.appendChild(dialog);
}

function renderLocalDialog() {
  const overlay = $('overlay');
  overlayKey = '';
  overlay.textContent = '';
  const d = localDialog;
  const dialog = el('div', 'dialog');
  const meta = el('div', 'meta-label', d.meta || '');
  const title = el('h2', 'dialog-title', d.title);
  title.id = 'overlay-title';
  const copy = el('p', 'dialog-copy', d.copy || '');
  dialog.append(...[meta, title, copy].filter(Boolean));
  if (d.fingerprint) dialog.appendChild(fingerprintChunks(d.fingerprint));
  const actions = el('div', 'dialog-actions');
  const close = el('button', 'btn glass', d.closeLabel || 'Cancel');
  close.type = 'button';
  close.addEventListener('click', closeLocalDialog);
  actions.appendChild(close);
  if (d.actionLabel) {
    const ok = el('button', 'btn ' + (d.danger ? 'primary' : 'primary'), d.actionLabel);
    ok.type = 'button';
    ok.addEventListener('click', async () => {
      const fn = d.onConfirm;
      closeLocalDialog();
      if (fn) await fn();
    });
    actions.appendChild(ok);
  }
  dialog.appendChild(actions);
  overlay.appendChild(dialog);
  overlay.classList.remove('hidden');
  (d.actionLabel ? actions.lastChild : close).focus();
}

function openConfirm(title, copy, actionLabel, onConfirm) {
  localDialog = { meta: 'Please confirm', title, copy, actionLabel, onConfirm };
  renderOverlay(appState || {});
}

function closeLocalDialog() {
  localDialog = null;
  renderOverlay(appState || {});
}

function showDeviceFingerprint() {
  if (!appState || !appState.app) return;
  localDialog = {
    meta: 'This device',
    title: appState.app.deviceName || 'Linux',
    copy: 'Vamp Sync shows this fingerprint when it asks to approve this device. Compare every group before approving on the Mac.',
    fingerprint: appState.app.fingerprint,
    actionLabel: '',
  };
  renderOverlay(appState);
}

$('device-chip').addEventListener('click', showDeviceFingerprint);
$('foot-fingerprint').addEventListener('click', showDeviceFingerprint);

/* ---------------- Session rendering ---------------- */

function renderSession(state) {
  const session = state.session;
  const section = $('session');
  if (!session) {
    if (screenVisible) screenVisible = false;
    section.classList.add('hidden');
    document.body.classList.remove('in-session');
    closeStream();
    $('screen').classList.remove('visible');
    $('waiting-video').classList.remove('gone');
    lastSessionID = '';
    sessionEndedAt = Date.now();
    closePanels();
    releaseLocalInput();
    return;
  }
  section.classList.remove('hidden');
  document.body.classList.add('in-session');

  if (session.sessionID !== lastSessionID) {
    lastSessionID = session.sessionID;
    openStream(session.sessionID);
    $('screen').classList.remove('visible');
    screenVisible = false;
    $('waiting-video').classList.remove('gone');
    $('session-hint').classList.remove('gone');
    closePanels();
    setTimeout(() => { if (appState && appState.session) focusStage(); }, 60);
  }

  $('session-host').textContent = session.hostName || 'Mac';
  updateStats(session);

  const videoReady = !!session.hasVideo && (session.streamWidth > 0 || session.videoWidth > 0);
  if (videoReady && !screenVisible) {
    screenVisible = true;
    $('screen').classList.add('visible');
    $('waiting-video').classList.add('gone');
    setTimeout(() => $('session-hint').classList.add('gone'), 5500);
  } else if (!videoReady && screenVisible) {
    screenVisible = false;
    $('screen').classList.remove('visible');
    $('waiting-video').classList.remove('gone');
  }
  const waitingText = $('waiting-text');
  if (!videoReady) {
    waitingText.textContent = session.statusMessage || (session.controlEnabled === false ? 'Waiting for the Mac’s screen…' : 'Waiting for the Mac’s screen…');
  }

  // session-notice from the engine (display switch failure, host errors)
  const notice = $('notice');
  if (session.statusMessage) {
    notice.textContent = session.statusMessage;
    notice.classList.remove('hidden');
  } else {
    notice.classList.add('hidden');
  }

  // Locked Mac overlay
  $('locked-overlay').classList.toggle('hidden', session.lockState !== 'lockedOrLoginWindow');

  // View only state
  const viewBtn = $('viewonly-btn');
  viewBtn.setAttribute('aria-pressed', session.viewOnly ? 'true' : 'false');
  viewBtn.title = session.viewOnly ? 'View only — click to send input again' : 'View only — stop sending mouse and keyboard input';
  $('stage').classList.toggle('controlling', !session.viewOnly);
  $('stage').classList.toggle('viewonly', !!session.viewOnly);
  // An older host draws its own pointer into the picture; do not show two.
  $('stage').style.cursor = session.viewOnly || session.cursorless ? 'default' : 'none';

  // Quality select (do not fight an open dropdown)
  const quality = $('quality-select');
  if (document.activeElement !== quality && quality.value !== session.quality) {
    quality.value = session.quality || 'balanced';
  }

  // Displays
  const displays = session.displays || [];
  const wrap = $('display-wrap');
  const select = $('display-select');
  if (displays.length > 1) {
    wrap.classList.remove('hidden');
    const signature = displays.map((d) => d.id + ':' + d.name).join('|');
    if (select.dataset.signature !== signature) {
      select.dataset.signature = signature;
      select.textContent = '';
      for (const d of displays) {
        const option = document.createElement('option');
        option.value = d.id;
        option.textContent = d.name + (d.isPrimary ? ' (Primary)' : '') + ' · ' + Math.round(d.width) + '×' + Math.round(d.height);
        select.appendChild(option);
      }
    }
    if (document.activeElement !== select && session.selectedDisplayID) {
      select.value = session.selectedDisplayID;
    }
  } else {
    wrap.classList.add('hidden');
  }
}

function updateStats(session) {
  const stats = $('session-stats');
  const parts = [];
  const w = session.videoWidth || Math.round(session.streamWidth || 0);
  const h = session.videoHeight || Math.round(session.streamHeight || 0);
  if (w && h) parts.push(w + '×' + h);
  if (session.hasVideo) parts.push((session.fps ? session.fps.toFixed(0) : '0') + ' fps');
  if (session.rttMs) parts.push(Math.round(session.rttMs) + ' ms');
  stats.textContent = parts.join(' · ');
  stats.title = parts.length
    ? `Stream ${w}×${h} · ${session.mbps ? session.mbps.toFixed(1) + ' Mbps avg' : ''} · ${session.frames || 0} frames`
    : '';
}

/* ---------------- Video ---------------- */

// The engine forwards the host's H.264 as [4-byte length][1-byte key flag]
// [Annex-B access unit]. WebCodecs decodes it here; when that is missing or
// keeps failing, the engine decodes and sends MJPEG instead.
const nativeScreen = $('native-screen');
const nativePaint = nativeScreen.getContext('2d', { alpha: false, desynchronized: true });
let stream = null;
let streamRetryTimer = 0;
let nativeFailures = 0;

function closeStream() {
  clearTimeout(streamRetryTimer);
  const old = stream;
  stream = null;
  if (old) {
    clearTimeout(old.watchdog);
    old.abort.abort();
    closeDecoder(old);
  }
  nativeScreen.classList.remove('visible');
  $('screen').removeAttribute('src');
}

function closeDecoder(target) {
  if (target.decoder && target.decoder.state !== 'closed') target.decoder.close();
  target.decoder = null;
  target.parameters = '';
}

function openStream(sid) {
  closeStream();
  if (!window.VideoDecoder || nativeFailures > 2) {
    $('screen').src = '/stream.mjpg?sid=' + encodeURIComponent(sid) + '&_=' + Date.now();
    return;
  }
  const current = { sid, abort: new AbortController(), decoder: null, parameters: '', painted: false, watchdog: 0 };
  stream = current;
  readNativeStream(current).catch(() => {}).then(() => retryStream(current));
}

function retryStream(current) {
  if (stream !== current) return;
  if (!current.painted) nativeFailures += 1;
  closeStream();
  retryLater(current.sid, 200);
}

function retryLater(sid, delay) {
  clearTimeout(streamRetryTimer);
  streamRetryTimer = setTimeout(() => {
    if (appState && appState.session && appState.session.sessionID === sid) openStream(sid);
  }, delay);
}

$('screen').addEventListener('error', () => {
  if (!stream && appState && appState.session) retryLater(appState.session.sessionID, 700);
});

async function readNativeStream(current) {
  const res = await fetch('/stream.h264', { signal: current.abort.signal, cache: 'no-store' });
  if (!res.ok || !res.body) return;
  const reader = res.body.getReader();
  let pending = new Uint8Array(0);
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return;
    const joined = new Uint8Array(pending.length + value.length);
    joined.set(pending);
    joined.set(value, pending.length);
    pending = joined;
    while (pending.length >= 5) {
      const size = new DataView(pending.buffer, pending.byteOffset).getUint32(0);
      if (pending.length < 5 + size) break;
      decodeUnit(current, pending[4] === 1, pending.slice(5, 5 + size));
      pending = pending.subarray(5 + size);
    }
  }
}

// Returns the H.264 sequence parameter set of an Annex-B unit, if it has one.
function sequenceParameters(data) {
  for (let i = 0; i + 6 < data.length; i += 1) {
    if (data[i] === 0 && data[i + 1] === 0 && data[i + 2] === 1 && (data[i + 3] & 31) === 7) {
      let end = i + 4;
      while (end + 2 < data.length && !(data[end] === 0 && data[end + 1] === 0 && data[end + 2] <= 1)) end += 1;
      return data.subarray(i + 3, end);
    }
  }
  return null;
}

function decodeUnit(current, key, data) {
  if (key) {
    const sps = sequenceParameters(data);
    const parameters = sps ? sps.join() : current.parameters;
    if (sps && (!current.decoder || parameters !== current.parameters)) {
      closeDecoder(current);
      current.parameters = parameters;
      current.decoder = new VideoDecoder({
        output: (frame) => paintFrame(current, frame),
        error: () => retryStream(current),
      });
      const hex = (n) => n.toString(16).padStart(2, '0');
      current.decoder.configure({ codec: 'avc1.' + hex(sps[1]) + hex(sps[2]) + hex(sps[3]), optimizeForLatency: true });
      if (!current.painted && !current.watchdog) current.watchdog = setTimeout(() => retryStream(current), 3000);
    }
  }
  if (!current.decoder) return;
  current.decoder.decode(new EncodedVideoChunk({ type: key ? 'key' : 'delta', timestamp: performance.now() * 1000, data }));
}

function paintFrame(current, frame) {
  if (stream === current) {
    if (nativeScreen.width !== frame.displayWidth || nativeScreen.height !== frame.displayHeight) {
      nativeScreen.width = frame.displayWidth;
      nativeScreen.height = frame.displayHeight;
    }
    nativePaint.drawImage(frame, 0, 0);
    if (!current.painted) {
      current.painted = true;
      nativeFailures = 0;
      clearTimeout(current.watchdog);
      nativeScreen.classList.add('visible');
    }
  }
  frame.close();
}

/* ---------------- Overlay wiring ---------------- */

$('add-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const input = $('address-input');
  const value = input.value.trim();
  if (!value) return;
  const req = { address: value };
  beginConnecting(req);
  const res = await api('/api/connect', req);
  if (!res.ok) {
    toast(res.error || 'Enter a Mac address like 192.168.1.20:9471');
    connectFailed(res.error);
    return;
  }
  input.value = '';
  input.dispatchEvent(new Event('input'));
});

function updateAddButton() {
  const btn = $('add-btn');
  const value = $('address-input').value.trim();
  if (btn) btn.disabled = value.length === 0;
}
$('address-input').addEventListener('input', updateAddButton);
updateAddButton();

/* ---------------- Session controls ---------------- */

$('disconnect-btn').addEventListener('click', async () => {
  releaseLocalInput();
  stopConnecting();
  await api('/api/disconnect');
});

$('quality-select').addEventListener('change', async (e) => {
  const res = await api('/api/quality', { preset: e.target.value });
  if (!res.ok) toast(res.error || 'Could not change quality');
  else toast('Quality change queued (may take up to 10 seconds)');
  e.target.blur();
});

$('display-select').addEventListener('change', async (e) => {
  const res = await api('/api/display', { displayID: e.target.value });
  if (!res.ok) toast(res.error || 'Could not switch displays');
  e.target.blur();
});

$('viewonly-btn').addEventListener('click', async () => {
  if (!appState || !appState.session) return;
  releaseLocalInput();
  // Let held keys and buttons go up before the engine starts blocking input.
  while (inputBusy) await new Promise((r) => setTimeout(r, 5));
  await api('/api/viewonly', { viewOnly: !appState.session.viewOnly });
  focusStage();
});

$('fullscreen-btn').addEventListener('click', async () => {
  try {
    if (document.fullscreenElement) await document.exitFullscreen();
    else await document.documentElement.requestFullscreen();
  } catch (_) {}
  focusStage();
});

$('keys-btn').addEventListener('click', () => togglePanel('keys'));
$('clipboard-btn').addEventListener('click', () => togglePanel('clipboard'));

function togglePanel(name) {
  if (panelsOpen === name) {
    closePanels();
    focusStage();
    return;
  }
  closePanels();
  panelsOpen = name;
  if (name === 'keys') {
    renderKeysPanel();
    $('keys-panel').classList.remove('hidden');
  } else {
    renderClipboardPanel();
    $('clipboard-panel').classList.remove('hidden');
  }
  syncPanelButtons();
}

function closePanels() {
  panelsOpen = '';
  $('keys-panel').classList.add('hidden');
  $('clipboard-panel').classList.add('hidden');
  syncPanelButtons();
}

function syncPanelButtons() {
  for (const name of ['keys', 'clipboard']) {
    const open = panelsOpen === name;
    $(name + '-btn').classList.toggle('active', open);
    $(name + '-btn').setAttribute('aria-expanded', open ? 'true' : 'false');
  }
}

function renderKeysPanel() {
  const panel = $('keys-panel');
  panel.textContent = '';
  const head = el('div', 'panel-head');
  head.appendChild(el('div', 'panel-title', 'Keys & Mac shortcuts'));
  const close = el('button', 'btn quiet', 'Close');
  close.type = 'button';
  close.style.color = 'rgba(245,245,242,.6)';
  close.addEventListener('click', () => { closePanels(); focusStage(); });
  head.appendChild(close);
  panel.appendChild(head);

  panel.appendChild(el('div', 'key-section-label', 'Mac shortcuts'));
  const grid = el('div', 'key-grid');
  for (const s of SHORTCUTS) {
    const chip = el('button', 'key-chip', s.label);
    chip.type = 'button';
    chip.title = s.title || '';
    chip.addEventListener('click', () => {
      sendInput({ type: 'key', keyCode: s.key, action: 'down', modifiers: s.mods });
      setTimeout(() => sendInput({ type: 'key', keyCode: s.key, action: 'up', modifiers: s.mods }), 55);
    });
    grid.appendChild(chip);
  }
  panel.appendChild(grid);

  panel.appendChild(el('div', 'key-section-label', 'Special keys'));
  const grid2 = el('div', 'key-grid');
  for (const s of SPECIAL_KEYS) {
    const chip = el('button', 'key-chip mono', s.label);
    chip.type = 'button';
    if (s.title) chip.title = s.title;
    chip.addEventListener('click', () => {
      sendInput({ type: 'key', keyCode: s.key, action: 'down', modifiers: 0 });
      setTimeout(() => sendInput({ type: 'key', keyCode: s.key, action: 'up', modifiers: 0 }), 55);
    });
    grid2.appendChild(chip);
  }
  panel.appendChild(grid2);
}

let clipboardStatusText = '';
function renderClipboardPanel() {
  const panel = $('clipboard-panel');
  panel.textContent = '';
  const head = el('div', 'panel-head');
  head.appendChild(el('div', 'panel-title', 'Clipboard'));
  const close = el('button', 'btn quiet', 'Close');
  close.type = 'button';
  close.style.color = 'rgba(245,245,242,.6)';
  close.addEventListener('click', () => { closePanels(); focusStage(); });
  head.appendChild(close);
  panel.appendChild(head);
  panel.appendChild(el('p', 'panel-hint', 'Plain text only. Paste to Mac sends the text below to the Mac’s clipboard. Copy from Mac fetches the Mac’s current clipboard into this field.'));

  const area = document.createElement('textarea');
  area.className = 'clip-area';
  area.id = 'clipboard-text';
  area.spellcheck = false;
  area.placeholder = 'Type or paste text to send to the Mac…';
  panel.appendChild(area);

  const actions = el('div', 'clip-actions');
  const send = el('button', 'btn primary', 'Paste to Mac');
  send.type = 'button';
  send.addEventListener('click', async () => {
    const text = area.value;
    if (!text) return;
    const res = await api('/api/clipboard', { text });
    if (res.ok) {
      clipboardStatusText = 'Sent to the Mac';
      updateClipboardStatus();
    } else toast(res.error || 'Could not send clipboard');
  });
  const pull = el('button', 'btn', 'Copy from Mac');
  pull.type = 'button';
  pull.addEventListener('click', async () => {
    const res = await api('/api/clipboard/request');
    if (!res.ok) toast(res.error || 'Could not request the Mac clipboard');
    else {
      clipboardStatusText = 'Waiting for the Mac…';
      updateClipboardStatus();
    }
  });
  const localPaste = el('button', 'btn', 'Read my clipboard');
  localPaste.type = 'button';
  localPaste.addEventListener('click', async () => {
    try {
      area.value = await navigator.clipboard.readText();
      clipboardStatusText = 'Loaded from this computer';
      updateClipboardStatus();
    } catch (_) {
      toast('Press Ctrl+V in the field to paste from this computer');
    }
  });
  const status = el('span', 'clip-status', clipboardStatusText);
  status.id = 'clipboard-status';
  actions.append(send, pull, localPaste, status);
  panel.appendChild(actions);
  area.focus();
}

function updateClipboardStatus() {
  const node = $('clipboard-status');
  if (node) node.textContent = clipboardStatusText;
}

function handleClipboardFromHost(text) {
  clipboardStatusText = 'Copied from the Mac';
  const area = $('clipboard-text');
  if (area) {
    area.value = text;
    updateClipboardStatus();
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(text).then(() => {
      if (!panelsOpen || panelsOpen !== 'clipboard') toast('Copied the Mac’s clipboard to this computer');
    }).catch(() => {
      if (panelsOpen !== 'clipboard') {
        openConfirm('Clipboard from the Mac', 'This computer refused automatic clipboard access. Open Clipboard and copy the text from the field.', '', null);
      }
    });
  }
  if (panelsOpen !== 'clipboard') togglePanel('clipboard');
}

/* ---------------- Input mapping ---------------- */

function currentMapping() {
  const session = appState && appState.session;
  if (!session) return null;
  const m = session.mapping;
  if (m) return m;
  if (session.selectedDisplayID) {
    const d = (session.displays || []).find((x) => x.id === session.selectedDisplayID);
    if (d) {
      return {
        displayID: d.id, captureX: 0, captureY: 0, captureW: d.width, captureH: d.height,
        streamWidth: session.videoWidth || session.streamWidth || d.width,
        streamHeight: session.videoHeight || session.streamHeight || d.height,
        logicalWidth: d.width, logicalHeight: d.height, rotation: 0,
      };
    }
  }
  return null;
}

// With clamp, a point outside the picture is moved to its nearest edge, so a
// drag that leaves the picture still ends where the user expects.
function mapClientPoint(clientX, clientY, clamp) {
  const m = currentMapping();
  const stage = $('stage');
  if (!m || !stage) return null;
  const session = appState.session;
  const decoded = session.videoWidth > 0 && session.videoHeight > 0;
  const sw = decoded ? session.videoWidth : m.streamWidth || session.streamWidth || 0;
  const sh = decoded ? session.videoHeight : m.streamHeight || session.streamHeight || 0;
  if (!(sw > 0 && sh > 0)) return null;
  const rect = stage.getBoundingClientRect();
  const scale = Math.min(rect.width / sw, rect.height / sh);
  const w = sw * scale;
  const h = sh * scale;
  const ox = rect.left + (rect.width - w) / 2;
  const oy = rect.top + (rect.height - h) / 2;
  let nxView = (clientX - ox) / w;
  let nyView = (clientY - oy) / h;
  if (clamp) {
    nxView = Math.min(1, Math.max(0, nxView));
    nyView = Math.min(1, Math.max(0, nyView));
  } else if (nxView < 0 || nxView > 1 || nyView < 0 || nyView > 1) return null;

  // Match DisplayMappingEngine: a rotated display whose stream aspect follows
  // the rotated capture needs the normalized point rotated back.
  const cw = m.captureW || m.logicalWidth || sw;
  const ch = m.captureH || m.logicalHeight || sh;
  if (!(cw > 0 && ch > 0)) return null;
  const rotation = ((Math.round(m.rotation || 0) % 360) + 360) % 360;
  const streamAspect = sw / sh;
  const captureAspect = cw / ch;
  const rotatedAspect = ch / cw;
  const quarterNeedsTransform = Math.abs(streamAspect - rotatedAspect) + 0.01 < Math.abs(streamAspect - captureAspect);
  let nx = nxView;
  let ny = nyView;
  if (rotation === 90 && quarterNeedsTransform) {
    nx = nyView; ny = 1 - nxView;
  } else if (rotation === 270 && quarterNeedsTransform) {
    nx = 1 - nyView; ny = nxView;
  } else if (rotation === 180) {
    nx = 1 - nxView; ny = 1 - nyView;
  }
  return {
    x: (m.captureX || 0) + nx * cw,
    y: (m.captureY || 0) + ny * ch,
    displayID: m.displayID || appState.session.selectedDisplayID,
  };
}

// Input goes out one event at a time and in order: a click never overtakes the
// move before it, and a key-up never overtakes its key-down. Only the newest
// waiting move is kept.
async function sendInOrder(payload) {
  if (!appState || !appState.session) return;
  try {
    await fetch('/api/input', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload),
      keepalive: true,
    });
  } catch (_) {}
}

function moveTo(p) {
  return { type: 'move', x: p.x, y: p.y, displayID: p.displayID };
}

async function drainInput() {
  if (inputBusy) return;
  inputBusy = true;
  while (inputQueue.length || nextMove) {
    if (inputQueue.length) {
      const { payload, moveFirst } = inputQueue.shift();
      if (moveFirst) await sendInOrder(moveFirst);
      await sendInOrder(payload);
    } else {
      const p = nextMove;
      nextMove = null;
      await sendInOrder(moveTo(p));
    }
  }
  inputBusy = false;
}

function queueMove(p) {
  if (!appState || !appState.session || appState.session.viewOnly) return;
  nextMove = p;
  drainInput();
}

function queueButton(action, p) {
  nextMove = null;
  const at = p ? { x: p.x, y: p.y, displayID: p.displayID } : {};
  sendInput({ type: 'button', button: pointerButton, action, ...at });
}

function focusStage() {
  const stage = $('stage');
  if (stage && appState && appState.session) {
    try { stage.focus({ preventScroll: true }); } catch (_) { stage.focus(); }
  }
}

function bindStage() {
  const stage = $('stage');

  stage.addEventListener('pointerdown', (e) => {
    if (!appState || !appState.session) return;
    if (panelsOpen) { closePanels(); }
    focusStage();
    if (appState.session.viewOnly) return;
    if (e.button !== 0 && e.button !== 1 && e.button !== 2) return;
    // A press on the letterbox bars is not a click on the Mac.
    const p = mapClientPoint(e.clientX, e.clientY, false);
    if (!p) return;
    e.preventDefault();
    lastPoint = p;
    pointerDown = true;
    pointerButton = e.button === 0 ? 'left' : e.button === 1 ? 'middle' : 'right';
    pointerId = e.pointerId;
    try { stage.setPointerCapture(e.pointerId); } catch (_) {}
    queueButton('down', p);
    $('session-hint').classList.add('gone');
  });

  stage.addEventListener('pointermove', (e) => {
    const session = appState && appState.session;
    if (!session || session.viewOnly) return;
    if (e.pointerType === 'touch' && !pointerDown) return;
    const p = mapClientPoint(e.clientX, e.clientY, pointerDown);
    if (!p) return;
    lastPoint = p;
    queueMove(p);
  });

  const releasePointer = (e) => {
    const session = appState && appState.session;
    if (!pointerDown) return;
    if (e.pointerId !== undefined && pointerId !== null && e.pointerId !== pointerId) return;
    pointerDown = false;
    const id = pointerId;
    pointerId = null;
    try { stage.releasePointerCapture(id); } catch (_) {}
    if (!session) return;
    lastPoint = mapClientPoint(e.clientX, e.clientY, true) || lastPoint;
    queueButton('up', lastPoint);
  };
  stage.addEventListener('pointerup', releasePointer);
  stage.addEventListener('pointercancel', releasePointer);
  stage.addEventListener('lostpointercapture', releasePointer);

  stage.addEventListener('wheel', (e) => {
    if (!appState || !appState.session || appState.session.viewOnly) return;
    if (panelsOpen) return;
    e.preventDefault();
    let dx = e.deltaX;
    let dy = e.deltaY;
    if (e.deltaMode === 1) {
      dx *= 16; dy *= 16;
    } else if (e.deltaMode === 2) {
      dx *= 400; dy *= 400;
    }
    const p = mapClientPoint(e.clientX, e.clientY, true);
    const moveFirst = p && moveTo(p);
    if (e.deltaMode !== 0 || (Number.isInteger(dy) && Math.abs(dy) >= 50 && Number.isInteger(dx) && dx === 0)) {
      // Mouse wheel: the host expects line units for non-precise scrolling.
      const linesY = Math.abs(dy) >= 50 ? dy / 100 : dy / 16;
      const linesX = Math.abs(dx) >= 50 ? dx / 100 : dx / 16;
      sendInput({ type: 'scroll', dx: -linesX, dy: -linesY, precise: false }, moveFirst);
    } else {
      sendInput({ type: 'scroll', dx: -dx, dy: -dy, precise: true }, moveFirst);
    }
    $('session-hint').classList.add('gone');
  }, { passive: false });

  stage.addEventListener('contextmenu', (e) => e.preventDefault());
}

/* ---------------- Keyboard ---------------- */

let captureKeys = false;

function shouldCaptureKeys(e) {
  if (!appState || !appState.session) return false;
  if (localDialog) return false;
  if (panelsOpen) {
    // Let Escape close the panel; don't send keys while a panel has focus.
    return false;
  }
  const active = document.activeElement;
  if (active && (active.tagName === 'SELECT' || active.tagName === 'INPUT' || active.tagName === 'TEXTAREA')) return false;
  return active === $('stage') || active === document.body || active === null;
}

function tapCommandKey(keyCode) {
  sendInput({ type: 'key', keyCode, action: 'down', modifiers: 1 });
  setTimeout(() => sendInput({ type: 'key', keyCode, action: 'up', modifiers: 1 }), 55);
}

// Ctrl+C and Ctrl+V copy and paste between the two computers.
async function shareClipboard(code) {
  if (code === 'KeyV') {
    try {
      const text = await navigator.clipboard.readText();
      if (text) await api('/api/clipboard', { text });
    } catch (_) {
      toast('Allow clipboard access to paste from this computer');
    }
    setTimeout(() => tapCommandKey(9), 40);
    return;
  }
  tapCommandKey(8);
  setTimeout(async () => {
    const res = await api('/api/clipboard/request');
    if (!res.ok) toast(res.error || 'Could not copy from the Mac');
  }, 160);
}

window.addEventListener('keydown', (e) => {
  if (e.repeat || !e.ctrlKey || e.metaKey || e.altKey || e.shiftKey) return;
  if (e.code !== 'KeyC' && e.code !== 'KeyV') return;
  if (!shouldCaptureKeys(e) || appState.session.viewOnly) return;
  e.preventDefault();
  e.stopImmediatePropagation();
  shareClipboard(e.code);
}, true);

document.addEventListener('keydown', (e) => {
  if (localDialog) {
    if (e.key === 'Escape') { closeLocalDialog(); e.preventDefault(); }
    return;
  }
  if (panelsOpen && e.key === 'Escape') {
    closePanels();
    focusStage();
    e.preventDefault();
    return;
  }
  if (e.key === 'Escape' && panelsOpen) return;
  if (!shouldCaptureKeys(e)) return;
  const session = appState.session;
  const code = e.code;
  const macKey = MAC_KEYS[code];
  if (macKey === undefined) {
    // Unmapped printable key without command/control: send it as text so
    // international layouts still produce the right character.
    if (e.key && e.key.length === 1 && !e.metaKey && !e.ctrlKey && !e.altKey && !session.viewOnly) {
      e.preventDefault();
      sendInput({ type: 'text', text: (e.shiftKey && e.key.length === 1) ? e.key : e.key });
    }
    return;
  }
  e.preventDefault();
  if (e.repeat) return;
  if (session.viewOnly) return;
  const mods = modifiersFromEvent(e);
  if (code === 'ShiftLeft' || code === 'ShiftRight') shiftDown = true;
  presses.set(code, { key: macKey, mods });
  sendInput({ type: 'key', keyCode: macKey, action: 'down', modifiers: mods });
});

document.addEventListener('keyup', (e) => {
  if (!appState || !appState.session) return;
  if (panelsOpen || localDialog) return;
  const active = document.activeElement;
  if (active && (active.tagName === 'SELECT' || active.tagName === 'INPUT' || active.tagName === 'TEXTAREA')) return;
  const session = appState.session;
  const code = e.code;
  const macKey = MAC_KEYS[code];
  if (macKey === undefined) return;
  if (!presses.has(code) && !e.metaKey && !e.ctrlKey && !e.altKey && !e.shiftKey) return;
  const pressed = presses.get(code);
  presses.delete(code);
  if (code === 'ShiftLeft' || code === 'ShiftRight') shiftDown = false;
  if (session.viewOnly) return;
  if (!pressed) return;
  // Release with the modifier state at key-up time so the host clears flags
  // after the modifier itself was released (e.g. Cmd+C: C down, C up, Cmd up).
  const mods = modifiersFromEvent(e);
  sendInput({ type: 'key', keyCode: pressed.key, action: 'up', modifiers: mods });
});

function releaseLocalInput() {
  // Never leave a key or mouse button held on the Mac when focus or the
  // session goes away.
  if (!appState || !appState.session) {
    presses.clear();
    pointerDown = false;
    pointerId = null;
    nextMove = null;
    return;
  }
  if (presses.size > 0) {
    for (const [, info] of presses) {
      sendInput({ type: 'key', keyCode: info.key, action: 'up', modifiers: 0 });
    }
    presses.clear();
  }
  if (pointerDown) {
    pointerDown = false;
    pointerId = null;
    queueButton('up', lastPoint);
  }
}

window.addEventListener('blur', () => releaseLocalInput());
document.addEventListener('visibilitychange', () => {
  if (document.hidden) releaseLocalInput();
});

/* ---------------- Focus & chrome behaviour ---------------- */

function bindUI() {
  bindStage();
  const stage = $('stage');
  stage.addEventListener('focus', () => { captureKeys = true; });

  document.addEventListener('pointerdown', (e) => {
    if (!appState || !appState.session) return;
    if (panelsOpen) {
      const panel = panelsOpen === 'keys' ? $('keys-panel') : $('clipboard-panel');
      const inPanel = panel.contains(e.target);
      const inBtn = e.target.closest && (e.target.closest('#keys-btn') || e.target.closest('#clipboard-btn'));
      const inToolbar = e.target.closest && e.target.closest('#toolbar');
      if (!inPanel && !inBtn && !inToolbar) closePanels();
    }
  });

}

boot();
