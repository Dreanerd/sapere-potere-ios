// KIP_NATIVE_NET_VERSION=2
// Native iOS transport with the same Net API and event vocabulary as the
// original WebSocket client. Swift owns discovery and the direct UDP session;
// this file only exchanges JSON messages with WKWebView's script handler.

// A custom kip:// origin is not guaranteed to be a secure context in
// WKWebView, while the upstream UI uses crypto.getRandomValues for IDs.
if (!window.crypto || typeof window.crypto.getRandomValues !== 'function') {
  const fallbackCrypto = {
    getRandomValues(array) {
      for (let i = 0; i < array.length; i++) {
        array[i] = Math.floor(Math.random() * 256);
      }
      return array;
    },
  };
  try {
    Object.defineProperty(window, 'crypto', { value: fallbackCrypto, configurable: true });
  } catch {
    window.crypto = fallbackCrypto;
  }
}

const Net = (() => {
  const bridge = window.webkit
    && window.webkit.messageHandlers
    && window.webkit.messageHandlers.kipNative;
  const listeners = new Set();
  let open = false;
  let gameReady = false;
  let queue = [];
  let lastPong = 0;
  let pingTimer = 0;
  let reconnectTimer = 0;

  function emit(ev) {
    for (const fn of listeners) {
      try { fn(ev); } catch (e) { console.error(e); }
    }
  }

  function post(obj) {
    if (!bridge) return false;
    try {
      bridge.postMessage(JSON.stringify(obj));
      return true;
    } catch (e) {
      console.error('Native bridge post failed', e);
      return false;
    }
  }

  function raw(obj) {
    return post(obj);
  }

  function enqueue(item) {
    if (gameReady && raw(item)) return;
    queue.push({ item, at: Date.now() });
  }

  function flush() {
    const now = Date.now();
    const pending = queue;
    queue = [];
    for (const q of pending) {
      if (now - q.at > 15000) continue;
      if (!raw(q.item)) queue.push(q);
    }
  }

  function connect() {
    clearTimeout(reconnectTimer);
    if (!bridge) {
      open = false;
      emit({ op: 'norelay' });
      return;
    }
    // Tell Swift it may flush events queued while the page was loading, then
    // present the same "open" transition App expects from the relay client.
    post({ op: 'bridgeReady' });
    open = true;
    lastPong = Date.now();
    emit({ op: 'open' });
  }

  function lost() {
    if (!open) return;
    open = false;
    gameReady = false;
    emit({ op: 'closed', wasOpen: true });
    clearTimeout(reconnectTimer);
    reconnectTimer = setTimeout(connect, 700);
  }

  function heartbeat() {
    clearInterval(pingTimer);
    pingTimer = setInterval(() => {
      if (!open) return;
      if (Date.now() - lastPong > 25000) {
        lost();
        return;
      }
      raw({ op: 'ping', t: Date.now() });
    }, 8000);
  }

  function wake() {
    if (document.hidden) return;
    if (!open) {
      connect();
      return;
    }
    const before = lastPong;
    raw({ op: 'ping', t: Date.now() });
    setTimeout(() => {
      if (!document.hidden && open && lastPong === before) lost();
    }, 2500);
  }

  window.__kipNativeReceive = (json) => {
    lastPong = Date.now();
    let msg;
    try { msg = JSON.parse(json); } catch { return; }
    if (msg.op === 'pong') return;
    emit(msg);
  };

  document.addEventListener('visibilitychange', wake);
  window.addEventListener('pageshow', wake);
  window.addEventListener('online', wake);

  return {
    start() {
      heartbeat();
      connect();
    },
    reconnect() {
      connect();
    },
    on(fn) {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
    get open() { return open; },
    get address() { return null; },
    setAddress(addr) {
      // The relay-address card is not shown in the native app. If it ever is,
      // interpret the value as a manually entered console IP instead.
      const ip = String(addr || '').trim().replace(/:\d+$/, '');
      if (/^\d{1,3}(\.\d{1,3}){3}$/.test(ip)) raw({ op: 'connect', consoleIp: ip });
    },
    raw,
    game(m) { enqueue({ op: 'send', m }); },
    image(guid, transferId, data) { enqueue({ op: 'image', guid, transferId, imgType: 2, data }); },
    setGameReady(ready) {
      gameReady = ready;
      if (ready) flush();
    },
    clearQueue() { queue = []; },
    pendingGame() {
      const now = Date.now();
      return queue.filter((q) => q.item.op === 'send' && now - q.at <= 15000).map((q) => q.item.m);
    },
  };
})();
