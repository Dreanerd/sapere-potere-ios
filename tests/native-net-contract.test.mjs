import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const source = fs.readFileSync(
  path.join(here, '..', 'SaperePotere', 'Web', 'native-net.js'),
  'utf8',
);

const posted = [];
const listeners = new Map();
const sandbox = {
  console,
  setTimeout,
  clearTimeout,
  setInterval: () => 1,
  clearInterval: () => {},
  document: {
    hidden: false,
    addEventListener(type, fn) { listeners.set(`document:${type}`, fn); },
  },
  window: {
    webkit: {
      messageHandlers: {
        kipNative: {
          postMessage(text) { posted.push(JSON.parse(text)); },
        },
      },
    },
    addEventListener(type, fn) { listeners.set(`window:${type}`, fn); },
  },
};
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(`${source}\nthis.Net = Net;`, sandbox);

const events = [];
const plain = (value) => JSON.parse(JSON.stringify(value));
sandbox.Net.on((event) => events.push(event));
sandbox.Net.start();
assert.deepEqual(posted.shift(), { op: 'bridgeReady' });
assert.deepEqual(plain(events.shift()), { op: 'open' });
assert.equal(sandbox.Net.open, true);

// Game messages queue until Swift has replayed/connected the session.
sandbox.Net.game({ TypeString: 'ExampleMessage', value: 1 });
assert.equal(posted.length, 0);
assert.equal(sandbox.Net.pendingGame().length, 1);
sandbox.Net.setGameReady(true);
assert.deepEqual(posted.shift(), {
  op: 'send',
  m: { TypeString: 'ExampleMessage', value: 1 },
});

sandbox.Net.image('guid-1', 2, 'aGVsbG8=');
assert.deepEqual(posted.shift(), {
  op: 'image',
  guid: 'guid-1',
  transferId: 2,
  imgType: 2,
  data: 'aGVsbG8=',
});

// Native events use exactly the relay vocabulary; pong is consumed locally.
sandbox.window.__kipNativeReceive(JSON.stringify({ op: 'pong', t: 123 }));
assert.equal(events.length, 0);
sandbox.window.__kipNativeReceive(JSON.stringify({
  op: 'status',
  state: 'connected',
  decades: false,
  sid: 'abc123',
}));
assert.equal(events[0].op, 'status');
assert.equal(events[0].state, 'connected');

sandbox.Net.raw({ op: 'discover' });
assert.deepEqual(posted.shift(), { op: 'discover' });
sandbox.Net.setAddress('192.168.1.50:8080');
assert.deepEqual(posted.shift(), { op: 'connect', consoleIp: '192.168.1.50' });

console.log('native-net contract: OK');
