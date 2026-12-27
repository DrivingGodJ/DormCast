// Run the shipped JS in isolation. The native Tailnet check covers the actual
// WebSocket, ICE, DTLS-SRTP and Opus exchange after this initial hello.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

function asset(root, file) {
  return fs.readFileSync(path.join(__dirname, '..', root, file), 'utf8').replaceAll('\r\n', '\n');
}
const read = file => asset('src/DormCast/wwwroot', file);
for (const name of ['app.js', 'sync.js', 'media.js', 'index.html', 'theme.js', 'style.css']) {
  assert.equal(read(name), asset('macos/Resources/wwwroot', name), 'packaged players differ in ' + name);
}
const noop = () => {};
const element = () => ({ addEventListener: noop, setAttribute: noop, classList: { toggle: noop, remove: noop } });
async function start(hostname, hash = '') {
  const elements = new Map([...read('index.html').matchAll(/ id="([^"]+)"/g)].map(m => [m[1], element()]));
  const sent = [], storage = [], connections = [];
  const document = { body: element(), getElementById: id => elements.get(id), addEventListener: noop };
  class WebSocket {
    static OPEN = 1;
    constructor(url) { connections.push(url); this.readyState = 1; queueMicrotask(() => this.onopen()); }
    send(msg) { sent.push(JSON.parse(msg)); }
  }
  const env = {
    performance, URLSearchParams, document, navigator: { userAgent: 'Web join tests' },
    location: { hash, hostname, host: hostname + ':8080', protocol: 'http:' },
    addEventListener: noop, WebSocket, RTCPeerConnection: class {},
    clearInterval, clearTimeout, setInterval: noop, setTimeout: noop,
    localStorage: { getItem(key) { storage.push(key); return null; }, setItem(key) { storage.push(key); }, removeItem: noop },
    DormCastMedia: { reset: noop, init: noop, state: noop }
  };
  env.window = env;
  vm.runInNewContext(read('sync.js') + '\n' + read('app.js'), env);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(storage.some(k => /joinToken/.test(k)), false);
  assert(!document.cookie || document.cookie.includes('max-age=0'));
  if (connections.length) assert.equal(connections[0], 'ws://' + hostname + ':8080/signal');
  return { sent, elements };
}
(async () => {
  for (const ip of ['100.64.0.1', '100.127.255.254']) {
    const { sent, elements } = await start(ip);
    assert.equal(sent[0].type, 'hello');
    assert.equal(sent[0].token, '');
    assert.equal(elements.get('networkLabel').textContent, 'Tailnet');
  }
  const key = 'a'.repeat(64);
  for (const host of ['100.63.255.255', '100.128.0.1', '192.168.1.1', 'dormcast-12345678.local']) {
    assert.equal((await start(host)).sent.length, 0);
    assert.equal((await start(host, '#join=' + key)).sent[0].token, key);
  }
  assert.equal((await start('100.90.0.1', '#join=bad')).sent.length, 0);
  assert.equal((await start('100.90.0.1', '#join=' + key)).sent[0].token, key);
  console.log('PASS shared player, LAN and Tailnet entry, legacy links, no credential persistence');
})().catch(err => { console.error(err); process.exitCode = 1; });
