part of 'read_list_identity.dart';

typedef _Pairing = ({String key, String? generation, String relayDigest});
typedef _PairedCacheProof = ({
  _Pairing pairing,
  ReadListIdentity identity,
  RemoteCacheOwner? relay,
  String? relayHostId,
});

const _pairedDiskBindingPrefix = 'remote_cache_paired.';

String _pairedDiskBindingKey(String hostId) => '$_pairedDiskBindingPrefix$hostId';

bool _validDigest(Object? value) => value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

Future<Map<String, Object?>?> _readPairedDiskBinding(String hostId) async {
  try {
    final raw = (await SharedPreferences.getInstance()).getString(_pairedDiskBindingKey(hostId));
    final decoded = raw == null ? null : jsonDecode(raw);
    return decoded is Map ? decoded.map((key, value) => MapEntry('$key', value)) : null;
  } on Object {
    return null;
  }
}

// Supersede queued writes, but wait for a write already sent to the platform:
// its completion must not restore the binding after a rejection removed it.
final _pendingBindings = <String, Future<void>>{};

Future<void> _writePairedBinding(String id, String? value) async {
  final previous = _pendingBindings[id];
  final done = Completer<void>();
  final ticket = _pendingBindings[id] = done.future;
  try {
    if (previous != null) await previous;
    final prefs = await SharedPreferences.getInstance();
    if (!identical(_pendingBindings[id], ticket)) return;
    final key = _pairedDiskBindingKey(id);
    if (value == null) {
      if (prefs.containsKey(key)) await prefs.remove(key);
    } else if (prefs.getString(key) != value) {
      await prefs.setString(key, value);
    }
  } on Object {
    // Cache metadata must not interrupt the live connection.
  } finally {
    if (identical(_pendingBindings[id], ticket)) _pendingBindings.remove(id);
    done.complete();
  }
}

void _clearPairedDiskBinding(String id) => unawaited(_writePairedBinding(id, null));

String _accountDigest(String? account) => ReadListIdentity.of(['relay-account', account]).digest;
String _relayDigest(String? relay) => ReadListIdentity.of(['paired-relay', relay]).digest;

void _persistPairedDiskBinding(HostRef host, _Pairing pairing, Map<String, Object?> route) {
  final encoded = jsonEncode({
    'key': pairing.key,
    'generation': pairing.generation,
    'pairedRelayDigest': pairing.relayDigest,
    'route': route['kind'],
    route['kind'] as String: route,
  });
  unawaited(_writePairedBinding(host.id, encoded));
}

// Live access requires a proof seen by this app process. Cold disk data may
// use the persisted display binding, but never grants a live read authority.
final _pairedCacheProofs = Provider((ref) => <String, _PairedCacheProof>{});

final _pairedDiskIdentityProvider = FutureProvider.autoDispose.family<ReadListIdentity?, HostRef>((ref, host) async {
  if (!ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData))) return null;
  final computers = ref.watch(computersProvider);
  final pairing = computers.loaded ? computers.byId(host.id) : null;
  if (pairing == null || _pendingBindings.containsKey(host.id)) return null;
  if (_pairedCacheAccessRejected(ref, host)) {
    _clearPairedDiskBinding(host.id);
    return null;
  }
  final saved = await _readPairedDiskBinding(host.id);
  if (!ref.mounted ||
      _pendingBindings.containsKey(host.id) ||
      saved == null ||
      saved['key'] != pairing.key ||
      saved['generation'] != pairing.cacheGeneration ||
      saved['pairedRelayDigest'] != _relayDigest(pairing.relay) ||
      !_validDigest(saved['gateway'] is Map ? (saved['gateway'] as Map)['identity'] : null) &&
          !_validDigest(saved['relay'] is Map ? (saved['relay'] as Map)['identity'] : null)) {
    return null;
  }
  final kind = saved['route'];
  if (kind == 'gateway' && saved['gateway'] is Map) {
    final route = (saved['gateway'] as Map).map((key, value) => MapEntry('$key', value));
    final authority = route['authority'];
    final identity = route['identity'];
    if (authority is! String || !_validDigest(identity)) return null;
    final expected = ReadListIdentity.of([
      'paired-cache-gateway-v1',
      host.id,
      pairing.key,
      pairing.cacheGeneration,
      authority,
    ]);
    return expected.digest == identity ? expected : null;
  }
  if (kind != 'relay' || saved['relay'] is! Map) return null;
  final route = (saved['relay'] as Map).map((key, value) => MapEntry('$key', value));
  final relayHostId = route['relayHostId'];
  final origin = route['origin'];
  final deviceId = route['deviceId'];
  final accountDigest = route['accountDigest'];
  final provider = route['provider'];
  final hostKey = route['hostKey'];
  final membershipId = route['membershipId'];
  final hostVersion = route['hostVersion'];
  final identity = route['identity'];
  if ([relayHostId, origin, deviceId, hostKey, membershipId, hostVersion].any((value) => value is! String) ||
      !_validDigest(accountDigest) ||
      provider is! String? ||
      !_validDigest(identity)) {
    return null;
  }
  final backend = ref.watch(relayBackendProvider);
  if (backend is! RelayCachePinBackend) return null;
  final server = ref.watch(relayServerProvider) ?? defaultRelayServer;
  if (server != origin) return null;
  final accountState = ref.watch(relayAccountProvider);
  final account = accountState.value;
  if (accountState.isLoading ||
      accountState.hasError ||
      account == null ||
      account.loggingIn ||
      account.loggingOut ||
      account.user == null) {
    return null;
  }
  final user = await backend.currentUser();
  if (!ref.mounted ||
      _pairedCacheAccessRejected(ref, host) ||
      user == null ||
      user.id != deviceId ||
      user.accountId == null ||
      _accountDigest(user.accountId) != accountDigest ||
      user.provider != provider) {
    return null;
  }
  final accountId = user.accountId;
  if (accountId == null) return null;
  final pin = await (backend as RelayCachePinBackend).pinnedHostIdentityForCache(relayHostId as String);
  if (!ref.mounted || _pairedCacheAccessRejected(ref, host) || pin != hostKey) return null;
  if (!account.ownsSession(server, relayHostId, (
    origin: origin as String,
    deviceId: deviceId as String,
    account: accountId,
    provider: provider,
    hostKey: hostKey,
    membershipId: membershipId as String,
  ))) {
    return null;
  }
  final expected = ReadListIdentity.of([
    'paired-cache-relay-v1',
    host.id,
    pairing.key,
    pairing.cacheGeneration,
    relayHostId,
    origin,
    deviceId,
    accountId,
    provider,
    membershipId,
    hostVersion,
  ]);
  return expected.digest == identity ? expected : null;
});

bool _stillOwnsFallback(Ref ref, RemoteCacheOwner proof, String hostId) {
  final state = ref.watch(relayAccountProvider).asData?.value;
  final server = ref.watch(relayServerProvider) ?? defaultRelayServer;
  return state != null &&
      !state.loggingIn &&
      !state.loggingOut &&
      state.hostById(hostId)?.trust == RelayTrust.pinned &&
      state.ownsSession(server, hostId, proof);
}

bool _pairedCacheAccessRejected(Ref ref, HostRef host) {
  final active = ref.watch(activeConnectionProvider);
  if (isCacheAccessRejected(active.error)) return true;
  if (ref.exists(hostLinkProvider(host))) {
    final link = ref.watch(hostLinkProvider(host));
    final status = link?.status;
    ref.watch(hostLinkStatusProvider(host));
    if (link is UnifiedComputerLink && link.cacheAccessRejected) return true;
    if (isCacheAccessRejected(status?.error)) return true;
  }
  final observed = active.asData?.value;
  return observed != null &&
      (observed.kind != HostKind.computer ||
          observed.hostId != host.id ||
          !observed.hasDsh ||
          observed.client.mux.state == DshConnectionState.unauthorized);
}

final _pairedCacheIdentityProvider = Provider<ReadListIdentity?>((ref) {
  final selected = ref.watch(activeHostProvider);
  final id = selected.id;
  if (selected.kind != HostKind.computer || selected.isThisComputer) return null;
  final cache = ref.watch(_pairedCacheProofs);
  ReadListIdentity? retire({bool clearDisk = false}) {
    cache.remove(id);
    if (clearDisk) _clearPairedDiskBinding(id);
    return null;
  }

  if (!ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData))) return retire();
  if (_pairedCacheAccessRejected(ref, selected)) return retire(clearDisk: true);
  final pairing = ref.watch(
    computersProvider.select((s) {
      final saved = s.loaded ? s.byId(id) : null;
      return saved == null
          ? null
          : (key: saved.key, generation: saved.cacheGeneration, relayDigest: _relayDigest(saved.relay));
    }),
  );
  if (pairing == null) return retire();
  final status = ref.exists(hostLinkProvider(selected)) ? ref.watch(hostLinkProvider(selected))?.status : null;
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection != null && (status == null || status.isConnected) && connection.client.mux.generation != null) {
    if (connection.verifiedPairing != (key: pairing.key, generation: pairing.generation)) {
      return retire(clearDisk: true);
    }
    final carrier = connection.client.remoteCarrier;
    final ReadListIdentity identity;
    RemoteCacheOwner? relay;
    if (carrier == null) {
      final authority = connection.gatewayCacheAuthority;
      if (authority == null) return retire(clearDisk: true);
      identity = ReadListIdentity.of(['paired-cache-gateway-v1', id, pairing.key, pairing.generation, authority]);
      _persistPairedDiskBinding(selected, pairing, {
        'kind': 'gateway',
        'authority': authority,
        'identity': identity.digest,
      });
    } else {
      relay = carrier.session?.cacheOwner;
      if (relay == null || relay.hostKey != pairing.key || !_stillOwnsFallback(ref, relay, carrier.hostId)) {
        return retire(clearDisk: true);
      }
      identity = ReadListIdentity.of([
        'paired-cache-relay-v1',
        id,
        pairing.key,
        pairing.generation,
        carrier.hostId,
        relay.origin,
        relay.deviceId,
        relay.account,
        relay.provider,
        relay.membershipId,
        carrier.hostVersion,
      ]);
      _persistPairedDiskBinding(selected, pairing, {
        'kind': 'relay',
        'relayHostId': carrier.hostId,
        'origin': relay.origin,
        'deviceId': relay.deviceId,
        'accountDigest': _accountDigest(relay.account),
        'provider': relay.provider,
        'hostKey': relay.hostKey,
        'membershipId': relay.membershipId,
        'hostVersion': carrier.hostVersion,
        'identity': identity.digest,
      });
    }
    cache.remove(id);
    cache[id] = (pairing: pairing, identity: identity, relay: relay, relayHostId: carrier?.hostId);
    while (cache.length > 32) {
      cache.remove(cache.keys.first);
    }
    return identity;
  }
  final previous = cache[id];
  if (previous == null) return null;
  if (previous.pairing != pairing) return retire(clearDisk: true);
  final relay = previous.relay;
  if (relay != null && !_stillOwnsFallback(ref, relay, previous.relayHostId!)) return retire(clearDisk: true);
  return previous.identity;
});
