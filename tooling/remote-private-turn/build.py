"""Build from the exact R4 archive. Run: python -B build.py <R4.tgz> [output-directory]."""
import argparse
from copy import copy
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile


HERE = Path(__file__).resolve().parent
BASE = '92ca44aa5e8fbb15da5945b78d6e797035812cb81d9cc513424f4dc25c12b50a'
OLD = '0.6.13-cache.1'
VERSION = '0.6.13-sthnow.2'
ENTRY = 'package/dist/index.js'
MANIFESTS = ('package/package.json', 'package/dsh-plugin.json')


def replace(text, old, new):
    count = text.count(old)
    if count != 1:
        raise ValueError(f'Expected one anchor, found {count}: {old[:100]}')
    return text.replace(old, new)


def overlay(text):
    helper = (HERE / 'private-turn.mjs').read_text(encoding='utf-8').rstrip()
    version = f'var PLUGIN_VERSION = "{OLD}";'
    text = replace(text, version, f'var PLUGIN_VERSION = "{VERSION}";\n{helper}')
    # The bundled Werift DEBUG writer bypasses SafeLogger and prints raw ICE
    # options, including nested TURN credentials. Do not pass them to console.
    debug = 'function emit(namespace, args) {'
    text = replace(text, debug, debug + '''
  if (namespace.startsWith("werift") && privateTurnServer()) return;''')
    log = 'this.sink[level](`[ds-harness-remote] ${message}${safeFields}`);'
    text = replace(text, log, 'this.sink[level](privateTurnLog(`[ds-harness-remote] ${message}${safeFields}`));')
    text = replace(text, '''          clientVersion: PLUGIN_VERSION,
          ...this.harnessVersion''', '''          clientVersion: !this.config.forceRelay && offeredCapabilities.includes("transport.turn") && privateTurnServer()
            ? `${PLUGIN_VERSION}+private.turn.v1` : PLUGIN_VERSION,
          ...this.harnessVersion''')
    count = '    tunnel.rtcOfferCount = (tunnel.rtcOfferCount ?? 0) + 1;'
    text = replace(text, count, '''    const stripped = privateTurnOffer(payload.sdp);
    const privateTurn = stripped !== void 0;
    const server = privateTurn ? privateTurnServer() : void 0;
    if (privateTurn && (stripped === null || !server || this.stopped || tunnel.transport !== "negotiating" ||
        !this.negotiatedCapabilities.includes("transport.turn") || !tunnel.preferredTransports.includes("turn"))) return;
''' + count)
    text = replace(text, '''    let iceServers = [];
    let iceFetchFailed = false;
    try {
      iceServers = await this.api.turnCredentials(tunnel.connectionId, this.gatewayBaseUrl);''', '''    let iceServers = privateTurn ? [server] : [];
    let iceFetchFailed = false;
    try {
      if (!privateTurn) iceServers = await this.api.turnCredentials(tunnel.connectionId, this.gatewayBaseUrl);''')
    text = replace(text, '    warnIfNoStunIceServer(this.logger, iceServers, {',
                   '    if (!privateTurn) warnIfNoStunIceServer(this.logger, iceServers, {')
    text = replace(text, '''    const rtc = new DshRtcDataChannelTransport({
      role: "responder",
      factory: this.rtcFactory,
      iceServers,
      onSignal: (signal) => this.sendRtcSignal(tunnel, signal),''', '''    const rtcOptions = {
      role: "responder",
      factory: this.rtcFactory,
      iceServers,
      ...privateTurn ? { iceTransportPolicy: "relay" } : {},
      onSignal: (signal) => this.sendRtcSignal(tunnel, signal, privateTurn),''')
    text = replace(text, '''    });
    tunnel.rtc = rtc;
    rtc.onMessage((data2) => tunnel.channel?.receive(void 0, data2));''', '''    };
    let rtc;
    try {
      rtc = new DshRtcDataChannelTransport(rtcOptions);
    } catch (error62) {
      if (!privateTurn) throw error62;
      this.logger.warn("private TURN RTC creation failed", { connectionId: shortId3(tunnel.connectionId) });
      return;
    }
    tunnel.rtc = rtc;
    rtc.onMessage((data2) => tunnel.channel?.receive(void 0, data2));''')
    text = replace(text, '    rtc.handleSignal({ type: "offer", sdp: payload.sdp });',
                   '    rtc.handleSignal({ type: "offer", sdp: privateTurn ? stripped : payload.sdp });')
    text = replace(text, '''  sendRtcSignal(tunnel, signal) {
    if (signal.type === "answer") {
      this.sendControl("signal.answer", {
        connectionId: tunnel.connectionId,
        targetDeviceId: tunnel.peer.deviceId,
        sdp: signal.sdp''', '''  sendRtcSignal(tunnel, signal, privateTurn) {
    if (signal.type === "answer") {
      const sdp = privateTurn ? privateTurnAnswer(signal.sdp) : signal.sdp;
      if (sdp === void 0) return;
      this.sendControl("signal.answer", {
        connectionId: tunnel.connectionId,
        targetDeviceId: tunnel.peer.deviceId,
        sdp''')
    return text


def members(archive):
    with tarfile.open(fileobj=io.BytesIO(archive), mode='r:gz') as tar:
        files = tar.getmembers()
        if len(files) != 21 or len({f.name for f in files}) != 21 or not all(f.isfile() for f in files):
            raise ValueError('Expected 21 distinct regular files')
        return {f.name: (f, tar.extractfile(f).read()) for f in files}


def build(source):
    if hashlib.sha256(source).hexdigest() != BASE:
        raise ValueError('R4 SHA256 mismatch')
    original = members(source)
    patched = {ENTRY: overlay(original[ENTRY][1].decode()).encode()}
    for name in MANIFESTS:
        text = original[name][1].decode()
        patched[name] = replace(text, f'"version": "{OLD}"', f'"version": "{VERSION}"').encode()
        if json.loads(patched[name]) != {**json.loads(text), 'version': VERSION}:
            raise ValueError(f'Unexpected metadata change: {name}')
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode='w', format=tarfile.USTAR_FORMAT) as tar:
        for name, (info, content) in original.items():
            data = patched.get(name, content)
            member = copy(info)
            member.size = len(data)
            tar.addfile(member, io.BytesIO(data))
    result = gzip.compress(stream.getvalue(), mtime=0)
    actual = members(result)
    if list(actual) != list(original):
        raise ValueError('Member set or order changed')
    for name, (info, data) in actual.items():
        before, content = original[name]
        metadata = {**before.get_info(), 'size': len(data), 'chksum': info.chksum}
        if info.get_info() != metadata or data != patched.get(name, content) or (data != content) != (name in patched):
            raise ValueError(f'Readback mismatch: {name}')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('output', type=Path, nargs='?', default=HERE.parents[2] / 'releases/dsh-remote-private-turn')
    args = parser.parse_args()
    result = build(args.source.read_bytes())
    archive = args.output / f'ds-harness-remote-{VERSION}.tgz'
    args.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output) as scratch:
        files = members(result)
        for name in (ENTRY, *MANIFESTS):
            dest = Path(scratch) / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(files[name][1])
        entry = Path(scratch) / ENTRY
        subprocess.run(['node', '--check', str(entry)], check=True)
        test_env = {k: v for k, v in os.environ.items() if not k.startswith('DSH_REMOTE_PRIVATE_TURN_')}
        test_env['DSH_TURN_TEST_ENTRY'] = str(entry)
        subprocess.run(['node', '--test', str(HERE / 'host.test.mjs')], env=test_env, check=True)
    if archive.exists() and archive.read_bytes() != result:
        raise ValueError('Refusing to replace an existing different archive with the same version')
    if not archive.exists():
        archive.write_bytes(result)
    if archive.read_bytes() != result:
        raise ValueError('Archive write verification failed')
    print(f'{archive} {len(result)} bytes sha256={hashlib.sha256(result).hexdigest()}')
    print(f'Pinned R4 {BASE}: 21 regular files, 18 unchanged; changed: {ENTRY}, {", ".join(MANIFESTS)}')


if __name__ == '__main__':
    main()
