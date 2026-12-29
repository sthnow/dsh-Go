part of 'read_list_identity.dart';

typedef _Pairing = ({String key, String? generation, int routeRevision});
typedef _PairedCacheProof = ({
  _Pairing pairing,
  ReadListIdentity identity,
  RemoteCacheOwner? relay,
  String? relayHostId,
});

// Before a new link is ready, only a proof seen by this app process may be
// displayed. Cold disk data is retrieved after a fresh authorization check.
final _pairedCacheProofs = Provider((ref) => <String, _PairedCacheProof>{});

bool _stillOwnsFallback(Ref ref, RemoteCacheOwner proof, String hostId) {
  final state = ref.watch(relayAccountProvider).asData?.value;
  final server = ref.watch(relayServerProvider) ?? defaultRelayServer;
  return state != null &&
      state.hostById(hostId)?.trust == RelayTrust.pinned &&
      state.ownsSession(server, hostId, proof);
}

final _pairedCacheIdentityProvider = Provider<ReadListIdentity?>((ref) {
  final selected = ref.watch(activeHostProvider);
  final id = selected.id;
  if (selected.kind != HostKind.computer || selected.isThisComputer) return null;
  final cache = ref.watch(_pairedCacheProofs);
  ReadListIdentity? retire() {
    cache.remove(id);
    return null;
  }

  if (!ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData))) return retire();
  final pairing = ref.watch(
    computersProvider.select((s) {
      final saved = s.loaded ? s.byId(id) : null;
      return saved == null
          ? null
          : (key: saved.key, generation: saved.cacheGeneration, routeRevision: s.relayRevision(id));
    }),
  );
  if (pairing == null) return retire();
  final active = ref.watch(activeConnectionProvider);
  HostLinkStatus? status;
  if (ref.exists(hostLinkProvider(selected))) {
    final link = ref.watch(hostLinkProvider(selected));
    ref.watch(hostLinkStatusProvider(selected));
    status = link?.status;
    if (link is UnifiedComputerLink && link.cacheAccessRejected) return retire();
  }
  if (isCacheAccessRejected(active.error) || isCacheAccessRejected(status?.error)) return retire();
  final observed = active.asData?.value;
  if (observed != null &&
      (observed.kind != HostKind.computer ||
          observed.hostId != id ||
          !observed.hasDsh ||
          observed.client.mux.state == DshConnectionState.unauthorized)) {
    return retire();
  }
  final connection = ref.watch(readListLiveConnectionProvider);
  if (connection != null && (status == null || status.isConnected) && connection.client.mux.generation != null) {
    if (connection.verifiedPairing != (key: pairing.key, generation: pairing.generation)) return retire();
    final carrier = connection.client.remoteCarrier;
    final ReadListIdentity identity;
    RemoteCacheOwner? relay;
    if (carrier == null) {
      final authority = connection.gatewayCacheAuthority;
      if (authority == null) return retire();
      identity = ReadListIdentity.of(['paired-cache-gateway-v1', id, pairing.key, pairing.generation, authority]);
    } else {
      relay = carrier.session?.cacheOwner;
      if (relay == null || relay.hostKey != pairing.key || !_stillOwnsFallback(ref, relay, carrier.hostId)) {
        return retire();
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
    }
    cache.remove(id);
    cache[id] = (pairing: pairing, identity: identity, relay: relay, relayHostId: carrier?.hostId);
    while (cache.length > 32) {
      cache.remove(cache.keys.first);
    }
    return identity;
  }
  final previous = cache[id];
  if (previous == null || previous.pairing != pairing) return retire();
  final relay = previous.relay;
  if (relay != null && !_stillOwnsFallback(ref, relay, previous.relayHostId!)) return retire();
  return previous.identity;
});
