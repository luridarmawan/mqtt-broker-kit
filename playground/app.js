/* ==========================================================================
   MQTT Playground - UI logic. All protocol concerns live in mqtt-client.js.
   ========================================================================== */
import { MqttSession, randomClientId, buildUrl, topicMatches, decodePayload }
  from './mqtt-client.js';

const $ = (id) => document.getElementById(id);
const MAX_LOG = 500;          // cap the log so a long session cannot exhaust tab memory
const STORE_KEY = 'mqtt-playground/profiles';
const LAST_KEY  = 'mqtt-playground/last';

/* ---------- broker presets ----------------------------------------------- */
// The local broker uses this page's own hostname, so the preset stays correct
// when the playground is opened from another machine on the same network.
const localHost = location.hostname || 'localhost';
const PRESETS = {
  'Local broker (compose)':   { protocol: 'ws',  host: localHost, port: 9001, path: '',      username: 'admin', password: '' },
  'test.mosquitto.org (ws)':  { protocol: 'ws',  host: 'test.mosquitto.org', port: 8080, path: '', username: '', password: '' },
  'test.mosquitto.org (wss)': { protocol: 'wss', host: 'test.mosquitto.org', port: 8081, path: '', username: '', password: '' },
  'HiveMQ public (wss)':      { protocol: 'wss', host: 'broker.hivemq.com',  port: 8884, path: '/mqtt', username: '', password: '' },
  'EMQX public (wss)':        { protocol: 'wss', host: 'broker.emqx.io',     port: 8084, path: '/mqtt', username: '', password: '' },
};

/* ---------- state -------------------------------------------------------- */
const subs = new Map();       // topic -> { qos, color, count, active }
const entries = [];           // every log entry, before filtering
let rx = 0, tx = 0, paused = false, hue = 0;

const session = new MqttSession({
  onStatus: setStatus,
  onMessage: onIncoming,
  onEvent: (text) => addEntry({ kind: 'event', text }),
});

/* ---------- storage helpers ---------------------------------------------- */
// localStorage can throw (private mode, site data blocked), so always guard it.
function loadJson(key, fallback) {
  try {
    const raw = localStorage.getItem(key);
    return raw ? JSON.parse(raw) : fallback;
  } catch { return fallback; }
}
function saveJson(key, value) {
  try { localStorage.setItem(key, JSON.stringify(value)); } catch { /* ignored */ }
}

/* ---------- form <-> object ---------------------------------------------- */
function readForm() {
  return {
    protocol: $('protocol').value,
    host: $('host').value.trim() || localHost,
    port: Number($('port').value) || 9001,
    path: $('path').value.trim(),
    clientId: $('clientId').value.trim() || randomClientId(),
    username: $('username').value,
    password: $('password').value,
    keepalive: Number($('keepalive').value) || 60,
    clean: $('cleanSession').checked,
    autoReconnect: $('autoReconnect').checked,
    protocolVersion: Number($('protocolVersion').value),
    will: {
      topic: $('willTopic').value.trim(),
      payload: $('willPayload').value,
      qos: Number($('willQos').value),
      retain: $('willRetain').checked,
    },
  };
}

function writeForm(cfg) {
  if (!cfg) return;
  $('protocol').value = cfg.protocol ?? 'ws';
  $('host').value = cfg.host ?? localHost;
  $('port').value = cfg.port ?? 9001;
  $('path').value = cfg.path ?? '';
  $('username').value = cfg.username ?? '';
  $('password').value = cfg.password ?? '';
  if (cfg.clientId) $('clientId').value = cfg.clientId;
  if (cfg.keepalive != null) $('keepalive').value = cfg.keepalive;
  if (cfg.clean != null) $('cleanSession').checked = cfg.clean;
  if (cfg.autoReconnect != null) $('autoReconnect').checked = cfg.autoReconnect;
  if (cfg.protocolVersion) $('protocolVersion').value = cfg.protocolVersion;
  if (cfg.will) {
    $('willTopic').value = cfg.will.topic ?? '';
    $('willPayload').value = cfg.will.payload ?? '';
    $('willQos').value = cfg.will.qos ?? 0;
    $('willRetain').checked = Boolean(cfg.will.retain);
  }
}

/* ---------- status ------------------------------------------------------- */
function setStatus(state, detail) {
  const labels = { online: 'connected', connecting: 'connecting…', offline: 'disconnected', error: 'error' };
  $('statusDot').dataset.state = state;
  $('statusText').textContent = labels[state] || state;
  $('brokerLabel').textContent = state === 'offline' ? '' : session.url;

  const online = state === 'online';
  $('btnConnect').disabled = online || state === 'connecting';
  $('btnDisconnect').disabled = !online && state !== 'connecting';
  $('btnSubscribe').disabled = !online;
  $('btnPublish').disabled = !online;

  const errBox = $('connError');
  if (state === 'error') {
    errBox.textContent = detail || 'failed to connect';
    errBox.hidden = false;
  } else {
    errBox.hidden = true;
  }

  addEntry({ kind: 'event', text: `${labels[state] || state}${detail ? ' — ' + detail : ''}` });

  if (state === 'offline' || state === 'error') {
    // Subscriptions die with the connection; mark them so the list is not misleading.
    for (const s of subs.values()) s.active = false;
    renderSubs();
  } else if (online) {
    resubscribeAll();
  }
}

// After a reconnect the broker only remembers subscriptions when clean=false.
// Re-issue all of them so the playground behaves consistently either way.
async function resubscribeAll() {
  for (const [topic, s] of subs) {
    try {
      await session.subscribe(topic, s.qos);
      s.active = true;
    } catch (err) {
      s.active = false;
      addEntry({ kind: 'event', text: `failed to re-subscribe ${topic}: ${err.message}` });
    }
  }
  renderSubs();
}

/* ---------- log ---------------------------------------------------------- */
function addEntry(entry) {
  entry.ts = new Date();
  entries.push(entry);
  if (entries.length > MAX_LOG) entries.splice(0, entries.length - MAX_LOG);
  if (!paused) renderLog();
}

function onIncoming(msg) {
  rx += 1;
  $('cntRx').textContent = rx;
  for (const [filter, s] of subs) {
    if (topicMatches(filter, msg.topic)) s.count += 1;
  }
  renderSubs();
  const decoded = decodePayload(msg.payload);
  addEntry({
    kind: 'msg', dir: 'rx', topic: msg.topic, qos: msg.qos,
    retain: msg.retain, dup: msg.dup, text: decoded.text,
    binary: decoded.binary, size: decoded.size,
  });
}

function visibleEntries() {
  const q = $('logFilter').value.trim().toLowerCase();
  const dir = $('logDirection').value;
  return entries.filter((e) => {
    if (dir !== 'all' && e.dir !== dir) return false;
    if (!q) return true;
    return (e.topic || '').toLowerCase().includes(q) ||
           (e.text || '').toLowerCase().includes(q);
  });
}

function renderLog() {
  const list = $('log');
  const shown = visibleEntries();
  const frag = document.createDocumentFragment();

  for (const e of shown) {
    const li = document.createElement('li');

    const time = document.createElement('span');
    time.className = 'time';
    time.textContent = e.ts.toLocaleTimeString('en-GB', { hour12: false }) +
      '.' + String(e.ts.getMilliseconds()).padStart(3, '0');
    li.appendChild(time);

    if (e.kind === 'event') {
      li.className = 'event';
      const dir = document.createElement('span');
      dir.className = 'dir';
      dir.textContent = '••';
      li.appendChild(dir);
      const head = document.createElement('span');
      head.className = 'head';
      head.textContent = e.text;
      li.appendChild(head);
    } else {
      const dir = document.createElement('span');
      dir.className = `dir ${e.dir}`;
      dir.textContent = e.dir.toUpperCase();
      li.appendChild(dir);

      const head = document.createElement('span');
      head.className = 'head';
      const topic = document.createElement('span');
      topic.className = 'topic';
      topic.textContent = e.topic;
      head.appendChild(topic);
      head.appendChild(badge(`QoS ${e.qos}`));
      if (e.retain) head.appendChild(badge('retained'));
      if (e.dup) head.appendChild(badge('dup'));
      if (e.binary) head.appendChild(badge('binary'));
      head.appendChild(badge(`${e.size} B`));
      li.appendChild(head);

      const pre = document.createElement('pre');
      pre.className = 'payload';
      pre.textContent = prettyIfJson(e.text);
      li.appendChild(pre);
    }
    frag.appendChild(li);
  }

  list.replaceChildren(frag);
  $('logInfo').textContent =
    `${shown.length} of ${entries.length} entries${entries.length >= MAX_LOG ? ` (capped at ${MAX_LOG})` : ''}`;

  if ($('logAutoscroll').checked) list.scrollTop = list.scrollHeight;
}

function badge(text) {
  const b = document.createElement('span');
  b.className = 'badge';
  b.textContent = text;
  return b;
}

function prettyIfJson(text) {
  const t = (text || '').trim();
  if (!t || (t[0] !== '{' && t[0] !== '[')) return text;
  try { return JSON.stringify(JSON.parse(t), null, 2); } catch { return text; }
}

/* ---------- subscriptions ------------------------------------------------ */
function renderSubs() {
  const ul = $('subList');
  const frag = document.createDocumentFragment();

  for (const [topic, s] of subs) {
    const li = document.createElement('li');

    const sw = document.createElement('span');
    sw.className = 'swatch';
    sw.style.background = s.color;
    li.appendChild(sw);

    const t = document.createElement('span');
    t.className = 'topic';
    t.textContent = topic;
    li.appendChild(t);

    li.appendChild(badge(`QoS ${s.qos}`));
    li.appendChild(badge(`${s.count} msg`));
    if (!s.active) li.appendChild(badge('inactive'));

    const btn = document.createElement('button');
    btn.className = 'ghost icon-btn';
    btn.textContent = 'unsub';
    btn.addEventListener('click', () => removeSub(topic));
    li.appendChild(btn);

    frag.appendChild(li);
  }
  ul.replaceChildren(frag);
}

async function removeSub(topic) {
  try { await session.unsubscribe(topic); }
  catch (err) { addEntry({ kind: 'event', text: `failed to unsubscribe ${topic}: ${err.message}` }); }
  subs.delete(topic);
  renderSubs();
}

/* ---------- profiles ----------------------------------------------------- */
function renderProfiles() {
  const store = loadJson(STORE_KEY, {});
  const ul = $('profileList');
  const frag = document.createDocumentFragment();

  for (const name of Object.keys(store).sort()) {
    const li = document.createElement('li');

    const n = document.createElement('span');
    n.className = 'name';
    n.textContent = name;
    li.appendChild(n);

    const load = document.createElement('button');
    load.className = 'ghost icon-btn';
    load.textContent = 'load';
    load.addEventListener('click', () => writeForm(store[name]));
    li.appendChild(load);

    const del = document.createElement('button');
    del.className = 'ghost icon-btn';
    del.textContent = 'delete';
    del.addEventListener('click', () => {
      const s = loadJson(STORE_KEY, {});
      delete s[name];
      saveJson(STORE_KEY, s);
      renderProfiles();
    });
    li.appendChild(del);

    frag.appendChild(li);
  }
  ul.replaceChildren(frag);
}

/* ---------- wiring ------------------------------------------------------- */
function init() {
  const sel = $('preset');
  for (const name of Object.keys(PRESETS)) {
    const opt = document.createElement('option');
    opt.value = name;
    opt.textContent = name;
    sel.appendChild(opt);
  }
  sel.addEventListener('change', () => {
    const p = PRESETS[sel.value];
    if (p) writeForm({ ...p, clientId: randomClientId() });
  });

  $('clientId').value = randomClientId();
  writeForm(loadJson(LAST_KEY, PRESETS['Local broker (compose)']));

  $('btnNewId').addEventListener('click', () => { $('clientId').value = randomClientId(); });

  $('btnConnect').addEventListener('click', () => {
    const cfg = readForm();
    saveJson(LAST_KEY, cfg);
    session.connect(cfg);
  });
  $('btnDisconnect').addEventListener('click', () => session.disconnect());

  $('btnSubscribe').addEventListener('click', async () => {
    const topic = $('subTopic').value.trim();
    if (!topic) return;
    const qos = Number($('subQos').value);
    try {
      const granted = await session.subscribe(topic, qos);
      hue = (hue + 67) % 360;
      subs.set(topic, {
        qos: granted, count: subs.get(topic)?.count ?? 0,
        color: `hsl(${hue} 70% 55%)`, active: true,
      });
      $('subTopic').value = '';
      renderSubs();
      addEntry({ kind: 'event', text: `subscribed to ${topic} (QoS ${granted})` });
    } catch (err) {
      addEntry({ kind: 'event', text: `failed to subscribe to ${topic}: ${err.message}` });
    }
  });
  $('subTopic').addEventListener('keydown', (e) => {
    if (e.key === 'Enter') $('btnSubscribe').click();
  });

  $('btnPublish').addEventListener('click', async () => {
    const topic = $('pubTopic').value.trim();
    const errBox = $('pubError');
    errBox.hidden = true;
    if (!topic) { errBox.textContent = 'topic is required'; errBox.hidden = false; return; }
    if (/[+#]/.test(topic)) {
      errBox.textContent = 'a publish topic cannot contain the + or # wildcard';
      errBox.hidden = false;
      return;
    }
    const payload = $('pubPayload').value;
    const qos = Number($('pubQos').value);
    const retain = $('pubRetain').checked;
    try {
      await session.publish(topic, payload, { qos, retain });
      tx += 1;
      $('cntTx').textContent = tx;
      addEntry({
        kind: 'msg', dir: 'tx', topic, qos, retain, dup: false,
        text: payload, binary: false,
        size: new TextEncoder().encode(payload).length,
      });
    } catch (err) {
      errBox.textContent = err.message;
      errBox.hidden = false;
    }
  });

  $('btnFormatJson').addEventListener('click', () => {
    const box = $('pubPayload');
    const errBox = $('pubError');
    try {
      box.value = JSON.stringify(JSON.parse(box.value), null, 2);
      errBox.hidden = true;
    } catch (err) {
      errBox.textContent = `payload is not valid JSON: ${err.message}`;
      errBox.hidden = false;
    }
  });

  $('btnSaveProfile').addEventListener('click', () => {
    const name = $('profileName').value.trim();
    if (!name) return;
    const store = loadJson(STORE_KEY, {});
    store[name] = readForm();
    saveJson(STORE_KEY, store);
    $('profileName').value = '';
    renderProfiles();
  });

  $('logFilter').addEventListener('input', renderLog);
  $('logDirection').addEventListener('change', renderLog);
  $('btnClear').addEventListener('click', () => { entries.length = 0; renderLog(); });
  $('btnPause').addEventListener('click', () => {
    paused = !paused;
    $('btnPause').textContent = paused ? 'resume' : 'pause';
    if (!paused) renderLog();
  });
  $('btnExport').addEventListener('click', exportLog);

  renderProfiles();
  renderSubs();
  renderLog();
  setStatus('offline', '');
}

function exportLog() {
  const data = entries.map((e) => ({
    time: e.ts.toISOString(),
    kind: e.kind,
    direction: e.dir || null,
    topic: e.topic || null,
    qos: e.qos ?? null,
    retain: e.retain ?? null,
    payload: e.text ?? null,
  }));
  const blob = new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = `mqtt-log-${new Date().toISOString().replace(/[:.]/g, '-')}.json`;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}

init();
