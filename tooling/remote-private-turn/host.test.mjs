// Run via build.py. Import the candidate's real control and RTC code, replacing
// only external I/O. No socket, TURN service, or installed DSH profile is used.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { setImmediate as tick } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';
import { readFileSync, writeFileSync, unlinkSync } from 'node:fs';

const entry = process.env.DSH_TURN_TEST_ENTRY;
const { HostServerConnection } = await import(pathToFileURL(entry));
const version = '0.6.13-sthnow.2';
const marker = 'a=x-dsh-private-turn:1';
const url = 'turn:host.invalid:3478?transport=udp';
const username = 'fake-username-probe';
const credential = 'fake-password-probe';
const env = {
  DSH_REMOTE_PRIVATE_TURN_URL: url,
  DSH_REMOTE_PRIVATE_TURN_USERNAME: username,
  DSH_REMOTE_PRIVATE_TURN_PASSWORD: credential,
};
const sdp = 'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:0\r\n';
const marked = sdp.replace('m=', marker + '\r\nm=');
const offer = { connectionId: 'conn', targetDeviceId: 'host', sdp: marked };
const publicServers = [{ urls: ['stun:example.invalid', 'turn:example.invalid'] }];

function configure(overrides = {}) {
  for (const [key, value] of Object.entries({ ...env, ...overrides })) {
    if (value == null) delete process.env[key];
    else process.env[key] = value;
  }
}

function setup(t, { forceRelay = false, backend = true, fail = false, answer = sdp, preferred = ['turn', 'relay'] } = {}) {
  const frames = [], logs = [], configs = [], remote = [], local = [];
  let requests = 0, factoryLoads = 0;
  const socket = { readyState: 1, send: data => frames.push(JSON.parse(data)) };
  const api = {
    baseUrl: 'https://example.invalid',
    discoverHostGateway: async () => undefined,
    authenticate: async () => ({ accessToken: 'test-token' }),
    turnCredentials: async () => { requests++; return publicServers; },
  };
  const logger = Object.fromEntries(['warn', 'info', 'debug', 'error'].map(level => [level, (...args) => logs.push(args)]));
  const peer = {
    setRemoteDescription: async desc => remote.push(desc),
    createAnswer: async () => ({ type: 'answer', sdp: answer }),
    setLocalDescription: async desc => local.push(desc),
    close() {},
  };
  const provider = backend ? async () => {
    factoryLoads++;
    return { create: config => {
      configs.push(config);
      if (fail) throw Error(`${username} ${credential}`);
      return peer;
    } };
  } : undefined;
  const host = new HostServerConnection({ forceRelay, reconnect: { enabled: false } },
    { deviceId: 'host' }, {}, api, {}, logger, () => socket, provider);
  host.stopped = false;
  host.socket = socket;
  host.negotiatedCapabilities = ['transport.turn', 'transport.relay'];
  const tunnel = { connectionId: 'conn', peer: { deviceId: 'peer' }, transport: 'negotiating', preferredTransports: preferred };
  host.tunnels.set('conn', tunnel);
  t.after(async () => {
    host.stopped = true;
    await tunnel.rtc?.close();
    for (const secret of [username, credential]) {
      assert.equal(JSON.stringify([frames, logs]).includes(secret), false, 'Secret reached a frame or log');
    }
  });
  return { host, socket, tunnel, configs, frames, logs, peer, remote, local, requests: () => requests, loads: () => factoryLoads };
}

async function hello(t, options) {
  const { host, socket, frames } = setup(t, options);
  host.tunnels.clear();
  const connecting = host.connectOnce(false);
  await tick();
  try {
    socket.onopen();
    assert.equal(frames[0].type, 'hello');
    assert.equal(frames[0].payload.role, 'host');
    return frames[0].payload;
  } finally {
    host.stopped = true;
    socket.onclose({ code: 1000, reason: '' });
    await connecting;
  }
}

test('Only configured, TURN-capable host hello advertises the version hint', async t => {
  for (const endpoint of [url, 'turns:host.invalid:5349?transport=tcp', 'turn:[2001:db8::1]:3478']) {
    configure({ DSH_REMOTE_PRIVATE_TURN_URL: endpoint });
    const payload = await hello(t);
    assert.equal(payload.clientVersion, `${version}+private.turn.v1`);
    assert.ok(payload.capabilities.includes('transport.turn'));
  }
  for (const options of [{ forceRelay: true }, { backend: false }]) {
    const payload = await hello(t, options);
    assert.equal(payload.clientVersion, version);
    assert.equal(payload.capabilities.includes('transport.turn'), false);
  }
});

test('Missing or invalid settings neither advertise nor start RTC or fetch any credentials', async t => {
  const invalid = [undefined, ' ', 'stun:host.invalid', 'turn:user@host.invalid', 'turn:host.invalid:0',
    'turn:host.invalid:65536', 'turn:host.invalid/path', 'turn:host.invalid?transport=ftp',
    'turns:host.invalid?transport=udp', 'turn:[:::]', 'turn:host..invalid', 'turn:999.999.999.999'];
  for (const bad of [...invalid.map(value => ({ DSH_REMOTE_PRIVATE_TURN_URL: value })),
    { DSH_REMOTE_PRIVATE_TURN_USERNAME: ' ' }, { DSH_REMOTE_PRIVATE_TURN_PASSWORD: undefined }]) {
    configure(bad);
    assert.equal((await hello(t)).clientVersion, version);
    const f = setup(t);
    await f.host.handleSignalOffer(offer);
    assert.deepEqual([f.loads(), f.requests(), f.frames.length, f.configs.length], [0, 0, 0, 0]);
  }
});

test('Private session marker is stripped, local relay-only config used, answer marked once', async t => {
  configure({ DSH_REMOTE_PRIVATE_TURN_USERNAME: ` ${username} ` });
  for (const eol of ['\r\n', '\n']) {
    const raw = sdp.replaceAll('\r\n', eol);
    const tagged = marked.replaceAll('\r\n', eol);
    const f = setup(t, { answer: raw });
    await f.host.handleFrame({ type: 'signal.offer', payload: { ...offer, sdp: tagged } });
    await tick();
    assert.equal(f.requests(), 0);
    assert.equal(f.configs.length, 1);
    assert.equal(f.configs[0].iceTransportPolicy, 'relay');
    assert.equal(JSON.stringify(f.configs[0].iceServers) === JSON.stringify([{ urls: [url], username, credential }]), true);
    assert.deepEqual(f.remote, [{ type: 'offer', sdp: raw }]);
    assert.deepEqual(f.local, [{ type: 'answer', sdp: raw }]);
    assert.deepEqual(f.frames.map(x => [x.type, x.payload]), [['signal.answer', {
      connectionId: 'conn', targetDeviceId: 'peer', sdp: tagged,
    }]]);
    const candidate = { candidate: 'candidate:1 1 udp 1 192.0.2.1 5000 typ relay', sdpMid: '0' };
    f.peer.onicecandidate({ candidate });
    assert.deepEqual(f.frames.at(-1).payload.candidate, candidate);
    await f.host.handleSignalOffer(offer);
    assert.equal(f.configs.length, 1);
  }
});

test('Unauthorized, stale, unnegotiated, disallowed, and malformed offers cannot start RTC', async t => {
  configure();
  for (const [options, change, payload] of [
    [{}, {}, { connectionId: 'missing' }], [{}, {}, { targetDeviceId: 'other' }],
    [{}, { negotiatedCapabilities: ['transport.lan'] }], [{ preferred: ['lan', 'relay'] }],
    [{ forceRelay: true }], [{ backend: false }], [{}, { stopped: true }],
  ]) {
    const f = setup(t, options);
    Object.assign(f.host, change);
    await f.host.handleSignalOffer({ ...offer, ...payload });
    assert.deepEqual([f.requests(), f.configs.length, f.frames.length], [0, 0, 0]);
  }
  const f = setup(t);
  for (const text of [marked + marker + '\r\n', sdp + marker + '\r\n', marker + '\r\n',
    marked.replace(marker, marker + ' '), marked.replace(marker, marker.toUpperCase()), marked.replace(marker, 'a=x-dsh-private-turn:2')]) {
    await f.host.handleSignalOffer({ ...offer, sdp: text });
  }
  assert.deepEqual([f.requests(), f.loads(), f.frames.length], [0, 0, 0]);
  f.tunnel.transport = 'relay';
  await f.host.handleSignalOffer(offer);
  assert.equal(f.loads(), 0);
});

test('Regular offers keep public TURN, STUN-only filtering, and unchanged SDP', async t => {
  configure();
  for (const preferred of [['turn', 'relay'], ['lan', 'p2p', 'relay']]) {
    const f = setup(t, { preferred });
    await f.host.handleSignalOffer({ ...offer, sdp });
    await tick();
    assert.equal(f.requests(), 1);
    assert.equal(f.configs[0].iceTransportPolicy, undefined);
    assert.deepEqual(f.configs[0].iceServers, preferred.includes('turn') ? publicServers : [{ urls: ['stun:example.invalid'] }]);
    assert.equal(f.remote[0].sdp, sdp);
    assert.equal(f.frames[0].payload.sdp, sdp);
  }
});

test('No private acknowledgement for backend failure or malformed answer', async t => {
  configure();
  for (const options of [{ fail: true }, { answer: marked }, { answer: 'v=0\r\n' }]) {
    const f = setup(t, options);
    await f.host.handleSignalOffer(offer);
    await tick();
    assert.equal(f.requests(), 0);
    assert.equal(f.frames.length, 0);
    if (options.fail) assert.equal(f.logs.length, 1);
  }
});

test('SafeLogger and bundled Werift DEBUG cannot print raw ICE credentials', async () => {
  configure();
  // Expose private log functions only in this disposable test copy.
  const path = entry + '.logs.mjs';
  writeFileSync(path, readFileSync(entry, 'utf8') + '\nexport { SafeLogger, init_lib, parseIceServers, debug };\n');
  const captured = [];
  const original = console.error;
  console.error = (...args) => captured.push(args);
  try {
    const mod = await import(pathToFileURL(path));
    mod.init_lib();
    mod.debug.enable('*');
    const logger = new mod.SafeLogger({ warn: text => captured.push(text) });
    logger.warn(`failed: ${username}`, { reason: credential });
    mod.parseIceServers([{ urls: [url], username, credential }]);
    assert.equal(captured.length, 1);
    assert.equal(captured[0].includes('[REDACTED]'), true);
    for (const secret of [username, credential]) assert.equal(JSON.stringify(captured).includes(secret), false);
  } finally {
    console.error = original;
    unlinkSync(path);
  }
});
