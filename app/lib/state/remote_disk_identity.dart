part of 'read_list_identity.dart';

typedef _Binding = ({String slot, ReadListIdentity owner});
final _diskDigest = RegExp(r'^[0-9a-f]{64}$');

String _bindingKey(_Binding binding) => 'remote_cache_owner.${binding.slot}';

Future<ReadListIdentity?> _loadBinding(_Binding binding) async {
  final saved = (await SharedPreferences.getInstance()).getString(_bindingKey(binding));
  final parts = saved?.split(':');
  if (parts == null || parts.length != 2 || parts.first != binding.owner.digest || !_diskDigest.hasMatch(parts.last)) {
    return null;
  }
  return ReadListIdentity(parts.last);
}

final _savedDiskIdentity = FutureProvider.autoDispose.family<ReadListIdentity?, _Binding>((ref, binding) async {
  try {
    return await _loadBinding(binding);
  } on Object {
    return null;
  }
});

void _recordBinding(Ref ref, _Binding binding, ReadListIdentity identity) {
  if (!ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData))) return;
  unawaited(() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final key = _bindingKey(binding);
      final value = '${binding.owner.digest}:${identity.digest}';
      if (prefs.getString(key) != value && await prefs.setString(key, value) && ref.mounted) {
        ref.invalidate(_savedDiskIdentity(binding));
      }
    } on Object {
      // A failed write only loses cold-start recovery, not the live connection.
    }
  }());
}

ReadListIdentity? _sshOwner(SshHostConfig config) {
  final pin = config.hostKeyFingerprint;
  final pinType = config.hostKeyType;
  if (config.dshMode == SshDshMode.none ||
      pin == null ||
      pin.trim().isEmpty ||
      pin.length > 512 ||
      pinType == null ||
      pinType.trim().isEmpty ||
      pinType.length > 128 ||
      config.id.length > 256 ||
      config.connectionKey.length > 8192 ||
      (config.workingDirectory?.length ?? 0) > 4096 ||
      config.cacheGeneration?.startsWith('pending:') == true) {
    return null;
  }
  return ReadListIdentity.of([
    'ssh-disk',
    config.id,
    config.connectionKey,
    config.workingDirectory,
    pinType,
    pin,
    config.cacheGeneration,
  ]);
}

_Binding? _relayBinding(String server, RelayUser user, String hostId, String? pin) {
  if (pin == null ||
      pin.trim().isEmpty ||
      pin.length > 512 ||
      server.length > 4096 ||
      user.id.isEmpty ||
      user.id.length > 256 ||
      (user.accountId?.length ?? 0) > 512 ||
      hostId.length > 256) {
    return null;
  }
  return (
    slot: ReadListIdentity.of(['relay-cache-slot', server, hostId]).digest,
    owner: ReadListIdentity.of(['relay-disk', server, user.id, user.accountId, user.provider, hostId, pin]),
  );
}

final _relayOfflineIdentity = FutureProvider.autoDispose
    .family<ReadListIdentity?, ({RelayBackend backend, String server, String hostId})>((ref, input) async {
      final backend = input.backend;
      if (backend is! RelayCachePinBackend) return null;
      try {
        // Do not look up the default account before a saved server selection loads.
        final ready = ref.read(relayServerProvider.notifier).ready;
        await ready;
        if (!ref.mounted || (ref.read(relayServerProvider) ?? defaultRelayServer) != input.server) return null;
        final user = await backend.currentUser();
        if (!ref.mounted || user == null) return null;
        final pin = await (backend as RelayCachePinBackend).pinnedHostIdentityForCache(input.hostId);
        if (!ref.mounted) return null;
        final binding = _relayBinding(input.server, user, input.hostId, pin);
        if (binding == null) return null;
        return await _loadBinding(binding);
      } on Object {
        return null;
      }
    });

/// Disk ownership is stable across launches. Live acceptance still uses the
/// in-process generation in readListIdentityProvider, never this offline hint.
final remoteDiskIdentityProvider = Provider<ReadListIdentity?>((ref) {
  final selected = ref.watch(activeHostProvider);
  if (selected.isLocal || selected.isThisComputer) return null;
  if (selected.kind == HostKind.computer) {
    final live = ref.watch(_pairedCacheIdentityProvider);
    if (_pairedCacheAccessRejected(ref, selected)) return null;
    if (live != null) return live;
    if (ref.watch(readListLiveConnectionProvider) != null) return null;
    // A cold process has no in-memory pairing proof. The persisted binding is
    // display-only and independently rechecks the paired key, route identity,
    // and (for Relay) the current signed-in account before exposing a scope.
    return ref.watch(_pairedDiskIdentityProvider(selected)).asData?.value;
  }
  // A known rejection is not the same as a directory or connection timeout.
  final failure = ref.watch(activeConnectionProvider.select((connection) => connection.error));
  if (isCacheAccessRejected(failure)) {
    return null;
  }
  switch (selected.kind) {
    case HostKind.ssh:
      final config = ref.watch(hostsProvider).sshById(selected.id);
      if (config == null) return null;
      final owner = _sshOwner(config);
      if (owner == null) return null;
      final binding = (slot: ReadListIdentity.of(['ssh-cache-slot', selected.id]).digest, owner: owner);
      final connection = ref.watch(readListLiveConnectionProvider);
      if (connection == null) return ref.watch(_savedDiskIdentity(binding)).asData?.value;
      final verified = connection.verifiedSshConfig;
      if (verified == null || _sshOwner(verified) != owner) return null;
      final cwd = connection.workingDirectory;
      if (cwd == null && (config.workingDirectory?.trim().isNotEmpty ?? false) || (cwd?.length ?? 0) > 4096) {
        return null;
      }
      final identity = ReadListIdentity.of([owner.digest, 'resolved-cwd', cwd]);
      _recordBinding(ref, binding, identity);
      return identity;
    case HostKind.relay:
      final account = ref.watch(relayAccountProvider);
      final state = account.value;
      if (account.hasError || state?.loggingIn == true || state?.loggingOut == true) return null;
      final server = ref.watch(relayServerProvider) ?? defaultRelayServer;
      if (!account.isLoading) {
        final user = state?.user;
        if (user == null) return null;
        final host = state!.hostById(selected.id);
        if (host != null) {
          if (host.trust != RelayTrust.pinned || (host.harnessVersion?.length ?? 0) > 256) return null;
          if (!_relayMatchesLiveSession(ref, selected, state, server)) return null;
          final binding = _relayBinding(server, user, host.id, host.identityKey ?? host.fingerprint);
          if (binding == null) return null;
          final identity = ReadListIdentity.of([binding.owner.digest, host.harnessVersion, ?host.membershipId]);
          _recordBinding(ref, binding, identity);
          return identity;
        }
        if (!state.hostsFailed) return null;
      }
      final backend = ref.watch(relayBackendProvider);
      final offline = ref.watch(_relayOfflineIdentity((backend: backend, server: server, hostId: selected.id)));
      return offline.isLoading ? null : offline.asData?.value;
    case HostKind.local:
    case HostKind.computer:
      return null;
  }
});
