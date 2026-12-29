import { isIPv6 as privateTurnIpv6 } from 'node:net';

const privateTurnMarker = 'a=x-dsh-private-turn:1';

function privateTurnServer() {
  const url = process.env.DSH_REMOTE_PRIVATE_TURN_URL?.trim();
  const username = process.env.DSH_REMOTE_PRIVATE_TURN_USERNAME?.trim();
  const credential = process.env.DSH_REMOTE_PRIVATE_TURN_PASSWORD;
  if (!url || url.length > 300 || !username || !credential?.trim()) return;
  const match = /^(turns?):([a-z0-9][a-z0-9.-]*|\[[a-f0-9:]+\])(?::(\d{1,5}))?(?:\?transport=(udp|tcp))?$/i.exec(url);
  if (!match) return;
  const [, scheme, host, port, transport] = match;
  if (port && (+port < 1 || +port > 65535)) return;
  if (scheme.toLowerCase() === 'turns' && transport?.toLowerCase() === 'udp') return;
  if (host.startsWith('[')) {
    if (!privateTurnIpv6(host.slice(1, -1))) return;
  } else {
    if (host.length > 253 || host.split('.').some(label => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))) return;
    if (!URL.canParse(`https://${host}`)) return;
  }
  return { urls: [url.toLowerCase()], username, credential };
}

// An invalid reserved marker must never turn into a public TURN request.
function privateTurnOffer(sdp) {
  const markers = [...sdp.matchAll(/^[ \t]*a=x-dsh-private-turn[^\r\n]*(?:\r?\n|$)/gim)];
  if (!markers.length) return;
  const [marker] = markers;
  const media = sdp.search(/^m=/m);
  if (markers.length !== 1 || ![privateTurnMarker + '\r\n', privateTurnMarker + '\n'].includes(marker[0]) || media <= marker.index) return null;
  return sdp.slice(0, marker.index) + sdp.slice(marker.index + marker[0].length);
}

function privateTurnAnswer(sdp) {
  const media = sdp.search(/^m=/m);
  if (media < 0 || privateTurnOffer(sdp) !== undefined) return;
  const eol = sdp.includes('\r\n') ? '\r\n' : '\n';
  return sdp.slice(0, media) + privateTurnMarker + eol + sdp.slice(media);
}

function privateTurnLog(text) {
  const username = process.env.DSH_REMOTE_PRIVATE_TURN_USERNAME?.trim();
  const password = process.env.DSH_REMOTE_PRIVATE_TURN_PASSWORD;
  for (const secret of [username, password].filter(Boolean).sort((a, b) => b.length - a.length)) {
    text = text.replaceAll(secret, '[REDACTED]');
    text = text.replaceAll(JSON.stringify(secret).slice(1, -1), '[REDACTED]');
  }
  return text;
}
