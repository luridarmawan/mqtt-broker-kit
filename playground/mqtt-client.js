/* ==========================================================================
   Thin wrapper around MQTT.js.
   All protocol concerns live here; app.js only deals with the DOM.

   Important: browsers CANNOT speak raw MQTT over TCP. The only transport
   available to them is MQTT over WebSocket (ws:// or wss://), so the target
   broker must expose a websocket listener.
   ========================================================================== */

// mqtt.min.js is loaded via a classic <script> tag and defines the global `mqtt`
const mqtt = globalThis.mqtt;

export function randomClientId(prefix = 'playground') {
  return `${prefix}-${Math.random().toString(16).slice(2, 8)}`;
}

export function buildUrl({ protocol, host, port, path }) {
  const p = path && path !== '/' ? (path.startsWith('/') ? path : `/${path}`) : '';
  return `${protocol}://${host}:${port}${p}`;
}

/** Match a topic against an MQTT filter (supports + and #). */
export function topicMatches(filter, topic) {
  const f = filter.split('/');
  const t = topic.split('/');
  for (let i = 0; i < f.length; i++) {
    if (f[i] === '#') return true;
    if (i >= t.length) return false;
    if (f[i] !== '+' && f[i] !== t[i]) return false;
  }
  return f.length === t.length;
}

/** Turn a payload into text; fall back to a hex dump when it is not sensible text. */
export function decodePayload(bytes) {
  const buf = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(buf);
  } catch {
    return { text: hexPreview(buf), binary: true, size: buf.length };
  }
  // Control bytes (other than tab, newline, CR) mean the payload is binary, not text.
  // Checked on the raw bytes so this source file stays free of control characters.
  if (hasControlBytes(buf)) {
    return { text: hexPreview(buf), binary: true, size: buf.length };
  }
  return { text, binary: false, size: buf.length };
}

function hexPreview(buf, max = 256) {
  const slice = buf.subarray(0, max);
  const hex = Array.from(slice, (b) => b.toString(16).padStart(2, '0')).join(' ');
  return `<binary, ${buf.length} bytes>\n${hex}${buf.length > max ? ' …' : ''}`;
}

function hasControlBytes(buf) {
  for (let i = 0; i < buf.length; i++) {
    const b = buf[i];
    if (b < 0x20 && b !== 0x09 && b !== 0x0a && b !== 0x0d) return true;
  }
  return false;
}

export class MqttSession {
  /**
   * @param {{onStatus:Function, onMessage:Function, onEvent:Function}} handlers
   */
  constructor(handlers) {
    this.h = handlers;
    this.client = null;
    this.url = '';
  }

  get connected() {
    return Boolean(this.client && this.client.connected);
  }

  connect(cfg) {
    this.disconnect();

    if (!mqtt || typeof mqtt.connect !== 'function') {
      this.h.onStatus('error', 'vendor/mqtt.min.js failed to load');
      return;
    }

    this.url = buildUrl(cfg);
    const options = {
      clientId: cfg.clientId,
      keepalive: cfg.keepalive,
      clean: cfg.clean,
      protocolVersion: cfg.protocolVersion,
      connectTimeout: 10000,
      reconnectPeriod: cfg.autoReconnect ? 3000 : 0,
      manualConnect: false,
    };
    if (cfg.username) options.username = cfg.username;
    if (cfg.password) options.password = cfg.password;
    if (cfg.will && cfg.will.topic) {
      options.will = {
        topic: cfg.will.topic,
        payload: cfg.will.payload || '',
        qos: cfg.will.qos,
        retain: cfg.will.retain,
      };
    }

    this.h.onStatus('connecting', this.url);

    let client;
    try {
      client = mqtt.connect(this.url, options);
    } catch (err) {
      this.h.onStatus('error', err && err.message ? err.message : String(err));
      return;
    }
    this.client = client;

    client.on('connect', (packet) => {
      const sp = packet && packet.sessionPresent ? ' (session present)' : '';
      this.h.onStatus('online', this.url + sp);
    });
    client.on('reconnect', () => this.h.onStatus('connecting', 'reconnecting…'));
    client.on('close', () => {
      // 'close' also fires between reconnect attempts
      if (!this.client) return;
      this.h.onStatus(options.reconnectPeriod ? 'connecting' : 'offline', 'connection closed');
    });
    client.on('offline', () => this.h.onEvent('client went offline'));
    client.on('error', (err) => {
      this.h.onStatus('error', normalizeError(err, this.url));
    });
    client.on('message', (topic, payload, packet) => {
      this.h.onMessage({
        topic,
        payload,
        qos: packet.qos,
        retain: Boolean(packet.retain),
        dup: Boolean(packet.dup),
      });
    });
  }

  disconnect() {
    if (!this.client) return;
    const c = this.client;
    this.client = null;
    try {
      c.end(true);
    } catch { /* ignored: the client may already be closed */ }
    this.h.onStatus('offline', 'disconnected by user');
  }

  subscribe(topic, qos) {
    return new Promise((resolve, reject) => {
      if (!this.connected) return reject(new Error('not connected'));
      this.client.subscribe(topic, { qos }, (err, granted) => {
        if (err) return reject(err);
        // granted[].qos === 128 means the broker REFUSED the subscription (usually ACL)
        const g = granted && granted[0];
        if (g && g.qos === 128) return reject(new Error('refused by broker (check ACL/permissions)'));
        resolve(g ? g.qos : qos);
      });
    });
  }

  unsubscribe(topic) {
    return new Promise((resolve, reject) => {
      if (!this.connected) return resolve();
      this.client.unsubscribe(topic, (err) => (err ? reject(err) : resolve()));
    });
  }

  publish(topic, payload, { qos, retain }) {
    return new Promise((resolve, reject) => {
      if (!this.connected) return reject(new Error('not connected'));
      this.client.publish(topic, payload, { qos, retain }, (err) =>
        err ? reject(err) : resolve()
      );
    });
  }
}

function normalizeError(err, url) {
  const msg = err && err.message ? err.message : String(err);
  // Browsers hide the details of a failed WebSocket handshake for security reasons,
  // so the raw message is rarely helpful on its own. Add the useful hints.
  if (/websocket|WebSocket|ECONNREFUSED|failed/i.test(msg)) {
    return `${msg} — make sure the broker has a websocket listener and that ${url} is correct. ` +
           `If this page is served over https, the connection must use wss://.`;
  }
  if (/Not authorized|Connection refused: Not authorized/i.test(msg)) {
    return `${msg} — wrong username/password, or anonymous access is disabled.`;
  }
  return msg;
}
