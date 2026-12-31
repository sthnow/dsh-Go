import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/relay/relay_backend.dart' show RelayCachePinBackend;
import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/account_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_epoch.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show gatewayKeyHash;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../plugins/support/fake_plugin_host.dart';
import '../remote/support/fake_relay.dart';
import 'read_list_refresh_test.dart' show SwitchConnection, switchConnectionProvider;

class _Host extends ActiveHostController {
  _Host(this.initial);
  final HostRef initial;
  @override
  HostRef build() => initial;
}

class _PairConnection extends SwitchConnection {
  _PairConnection(super.initial);

  void reject() => state = AsyncError(const HostLinkError(HostLinkErrorKind.authFailed, 'refused'), StackTrace.current);
}

class _HeldPairingStore extends InMemorySharedPreferencesStore {
  _HeldPairingStore(super.data) : super.withData();
  final started = Completer<void>();
  final release = Completer<void>();
  final saved = Completer<void>();

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (!key.startsWith('flutter.remote_cache_paired.')) return super.setValue(type, key, value);
    started.complete();
    await release.future;
    final result = await super.setValue(type, key, value);
    saved.complete();
    return result;
  }
}

class _Hosts extends HostsController {
  _Hosts(this.initial);
  final HostsState initial;
  @override
  HostsState build() => initial;
  void set(HostsState value) => state = value;
}

class _Runtime extends LocalRuntimeController {
  _Runtime(this.initial);
  final RuntimeStatus initial;
  @override
  LocalRuntimeState build() => LocalRuntimeState(loaded: true, status: initial);
  void set(RuntimeStatus value) => state = LocalRuntimeState(loaded: true, status: value);
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true);
}

class _Account extends AccountController {
  @override
  AccountState build() => const AccountState(phase: AccountPhase.signedOut);
  @override
  bool get readListIdentityKnown => true;
  void set(AccountState value) => state = value;
}

class _Relay extends RelayAccountController {
  _Relay(this.initial);
  final RelayAccountState initial;
  @override
  Future<RelayAccountState> build() async => initial;
  void set(RelayAccountState value) => state = AsyncData(value);
}

class _Server extends RelayServerController {
  _Server(this.value);
  final String? value;
  @override
  String? build() => value;
  void set(String? value) => state = value;
}

class _PinnedRelay extends FakeRelayBackend implements RelayCachePinBackend {
  _PinnedRelay({required super.user, required super.hosts});
  String? pin = 'fixture-verified-key';

  @override
  Future<String?> pinnedHostIdentityForCache(String hostId) async => hostId == 'device' ? pin : null;
}

const ssh = SshHostConfig(
  id: 'same-id',
  name: 'Work',
  host: 'example.invalid',
  user: 'user',
  hostKeyType: 'ssh-ed25519',
  hostKeyFingerprint: 'SHA256:pinned',
  workingDirectory: '/workspace/a',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  ProviderContainer container(List<Override> overrides) {
    final c = ProviderContainer(
      overrides: [activeConnectionProvider.overrideWithValue(const AsyncData(null)), ...overrides],
    );
    addTearDown(c.dispose);
    return c;
  }

  test('a verified pairing keeps its own cache on return and retires it on refusal', () async {
    final pairing = PairedComputer.fromJson({'name': 'Desk', 'key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'})!;
    final host = HostRef.computer(gatewayKeyHash(pairing.key));
    SharedPreferences.setMockInitialValues({ComputersController.prefsKey: '[{"name":"Desk","key":"${pairing.key}"}]'});
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    await client.mux.ready();
    HostConnection verified({String? authority = 'verified-instance-a', bool hasDsh = true}) => HostConnection(
      client: client,
      isLocal: false,
      kind: HostKind.computer,
      hostId: host.id,
      hasDsh: hasDsh,
      verifiedPairing: (key: pairing.key, generation: pairing.cacheGeneration),
      gatewayCacheAuthority: authority,
    );
    final fixture = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(host)),
        switchConnectionProvider.overrideWith(() => _PairConnection(null)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
        settingsProvider.overrideWith(_Settings.new),
      ],
    );
    addTearDown(fixture.dispose);
    final computers = fixture.read(computersProvider.notifier);
    await computers.ready;
    final connection = fixture.read(switchConnectionProvider.notifier) as _PairConnection;
    expect(fixture.read(remoteCacheScopeProvider), isEmpty, reason: 'a saved name and key alone are not a cold grant');
    connection.set(verified(authority: null));
    expect(fixture.read(remoteCacheScopeProvider), isEmpty);
    connection.set(verified());
    final first = fixture.read(remoteCacheScopeProvider);
    final firstList = fixture.read(readListIdentityProvider);
    expect(first, isNotEmpty, reason: 'the authenticated pairing can keep a local copy');
    expect(firstList, isNotNull);
    connection.set(null);
    expect(fixture.read(remoteCacheScopeProvider), first);
    expect(fixture.read(readListIdentityProvider), firstList);
    await computers.rename(host.id, 'Renamed');
    expect(fixture.read(remoteCacheScopeProvider), first);
    connection.set(verified(authority: 'verified-instance-b'));
    expect(fixture.read(remoteCacheScopeProvider), isNot(first));
    expect(fixture.read(remoteCacheScopeProvider), isNotEmpty);
    connection.reject();
    expect(fixture.read(remoteCacheScopeProvider), isEmpty);
    expect(fixture.read(readListIdentityProvider), isNull);
    connection.set(null);
    expect(fixture.read(remoteCacheScopeProvider), isEmpty, reason: 'a retry cannot revive a denied snapshot');
    connection.set(verified());
    expect(fixture.read(remoteCacheScopeProvider), first, reason: 'a new authorized proof can reopen its own snapshot');
    connection.set(verified(hasDsh: false));
    expect(fixture.read(remoteCacheScopeProvider), isEmpty);
  });

  test('changing only a paired relay token revokes the in-process cache proof', () async {
    final pairing = PairedComputer.fromJson({
      'name': 'Desk',
      'key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      'relay': 'https://relay.example.com',
    })!;
    final host = HostRef.computer(pairing.id);
    SharedPreferences.setMockInitialValues({ComputersController.prefsKey: '[${jsonEncode(pairing.toJson())}]'});
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    await client.mux.ready();
    final fixture = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(host)),
        switchConnectionProvider.overrideWith(() => _PairConnection(null)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
        settingsProvider.overrideWith(_Settings.new),
        secretStoreProvider.overrideWithValue(MemorySecretStore()),
      ],
    );
    addTearDown(fixture.dispose);
    await fixture.read(computersProvider.notifier).ready;
    final connection = fixture.read(switchConnectionProvider.notifier) as _PairConnection;
    connection.set(
      HostConnection(
        client: client,
        isLocal: false,
        kind: HostKind.computer,
        hostId: host.id,
        hasDsh: true,
        verifiedPairing: (key: pairing.key, generation: pairing.cacheGeneration),
        gatewayCacheAuthority: 'token-rotation-instance',
      ),
    );
    expect(fixture.read(remoteCacheScopeProvider), isNotEmpty);
    await fixture.read(computersProvider.notifier).updateRelay(host.id, relayToken: 'new-token');
    expect(fixture.read(remoteCacheScopeProvider), isEmpty);
  });

  test('a rejected pairing clears its disk binding before a cold restart', () async {
    final pairing = PairedComputer.fromJson({'name': 'Desk', 'key': 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCA'})!;
    final host = HostRef.computer(pairing.id);
    final original = SharedPreferencesStorePlatform.instance;
    final store = _HeldPairingStore({
      'flutter.${ComputersController.prefsKey}': '[{"name":"Desk","key":"${pairing.key}"}]',
    });
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() {
      if (!store.release.isCompleted) store.release.complete();
      SharedPreferencesStorePlatform.instance = original;
    });
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    await client.mux.ready();
    HostConnection verified = HostConnection(
      client: client,
      isLocal: false,
      kind: HostKind.computer,
      hostId: host.id,
      hasDsh: true,
      verifiedPairing: (key: pairing.key, generation: pairing.cacheGeneration),
      gatewayCacheAuthority: 'rejected-instance',
    );
    final live = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(host)),
        switchConnectionProvider.overrideWith(() => _PairConnection(null)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
        settingsProvider.overrideWith(_Settings.new),
      ],
    );
    addTearDown(live.dispose);
    await live.read(computersProvider.notifier).ready;
    final connection = live.read(switchConnectionProvider.notifier) as _PairConnection;
    connection.set(verified);
    live.listen(remoteCacheScopeProvider, (_, _) {});
    expect(live.read(remoteCacheScopeProvider), isNotEmpty);
    final prefs = await SharedPreferences.getInstance();
    await store.started.future.timeout(const Duration(seconds: 2));
    final key = 'remote_cache_paired.${host.id}';
    expect(prefs.containsKey(key), isTrue);
    connection.reject();
    await live.pump();
    expect(live.read(remoteCacheScopeProvider), isEmpty);
    await Future<void>.delayed(Duration.zero);
    store.release.complete();
    await store.saved.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);
    await prefs.reload();
    expect(prefs.containsKey(key), isFalse, reason: 'the delayed write must not resurrect a rejected binding');
    final cold = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(host)),
        activeConnectionProvider.overrideWithValue(const AsyncData(null)),
        settingsProvider.overrideWith(_Settings.new),
      ],
    );
    addTearDown(cold.dispose);
    cold.listen(remoteCacheScopeProvider, (_, _) {});
    await cold.read(computersProvider.notifier).ready;
    await cold.pump();
    await cold.pump();
    expect(cold.read(remoteCacheScopeProvider), isEmpty);
  });

  test('a paired gateway binding survives a fresh process for display cache only', () async {
    final pairing = PairedComputer.fromJson({'name': 'Desk', 'key': 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA'})!;
    final host = HostRef.computer(pairing.id);
    SharedPreferences.setMockInitialValues({ComputersController.prefsKey: '[{"name":"Desk","key":"${pairing.key}"}]'});
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    await client.mux.ready();
    final live = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(host)),
        switchConnectionProvider.overrideWith(() => _PairConnection(null)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
        settingsProvider.overrideWith(_Settings.new),
      ],
    );
    addTearDown(live.dispose);
    final computers = live.read(computersProvider.notifier);
    await computers.ready;
    final connection = live.read(switchConnectionProvider.notifier) as _PairConnection;
    connection.set(
      HostConnection(
        client: client,
        isLocal: false,
        kind: HostKind.computer,
        hostId: host.id,
        hasDsh: true,
        verifiedPairing: (key: pairing.key, generation: pairing.cacheGeneration),
        gatewayCacheAuthority: 'authority-for-display-only',
      ),
    );
    final scope = live.read(remoteCacheScopeProvider);
    expect(scope, isNotEmpty);
    for (var i = 0; i < 20; i++) {
      if ((await SharedPreferences.getInstance()).getKeys().any((key) => key.startsWith('remote_cache_paired.'))) break;
      await Future<void>.delayed(Duration.zero);
    }

    Future<ProviderContainer> reopen() async {
      final cold = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _Host(host)),
          switchConnectionProvider.overrideWith(() => _PairConnection(null)),
          activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
          settingsProvider.overrideWith(_Settings.new),
        ],
      );
      addTearDown(cold.dispose);
      cold.listen(remoteDiskIdentityProvider, (_, _) {});
      for (var i = 0; i < 30 && cold.read(remoteCacheScopeProvider).isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await cold.pump();
      }
      return cold;
    }

    final cold = await reopen();
    expect(cold.read(remoteCacheScopeProvider), scope);
    expect(cold.read(readListLiveConnectionProvider), isNull);
    expect(
      cold.read(readListIdentityProvider),
      isNull,
      reason: 'offline disk binding never grants live read authority',
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      ComputersController.prefsKey,
      '[{"name":"Desk","key":"${pairing.key}","relay":"https://other.example.com"}]',
    );
    expect((await reopen()).read(remoteCacheScopeProvider), isEmpty, reason: 'a changed route is not the saved route');
    await prefs.setString(
      ComputersController.prefsKey,
      '[{"name":"Desk","key":"${pairing.key}","cacheGeneration":"new-pair"}]',
    );
    expect((await reopen()).read(remoteCacheScopeProvider), isEmpty, reason: 'pairing again revokes the old binding');

    final retry = cold.read(switchConnectionProvider.notifier) as _PairConnection;
    retry.reject();
    expect(cold.read(remoteCacheScopeProvider), isEmpty);
    retry.set(null);
    expect(cold.read(remoteCacheScopeProvider), isEmpty, reason: 'a retry cannot reuse the completed disk read');
    await cold.pump();
    expect(cold.read(remoteCacheScopeProvider), isEmpty);
    expect(prefs.containsKey('remote_cache_paired.${host.id}'), isFalse);
  });

  test('unknown, unloaded and unpinned SSH identities fail closed', () {
    final hosts = _Hosts(const HostsState());
    final c = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
      hostsProvider.overrideWith(() => hosts),
    ]);
    expect(c.read(readListIdentityProvider), isNull);
    hosts.set(const HostsState(loaded: true));
    expect(c.read(readListIdentityProvider), isNull);
    hosts.set(HostsState(loaded: true, ssh: [ssh.copyWith(hostKeyFingerprint: () => null)]));
    expect(c.read(readListIdentityProvider), isNull);
    hosts.set(const HostsState(loaded: true, ssh: [ssh]));
    expect(c.read(readListIdentityProvider), isNotNull);
  });

  test('SSH connection configuration, pinned key and cwd are distinct under same id', () {
    final hosts = _Hosts(const HostsState(loaded: true, ssh: [ssh]));
    final c = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
      hostsProvider.overrideWith(() => hosts),
    ]);
    final first = c.read(readListIdentityProvider)!;
    for (final changed in [
      ssh.copyWith(user: 'someone-else'),
      ssh.copyWith(launchCommand: 'dsh other-profile'),
      ssh.copyWith(hostKeyFingerprint: () => 'SHA256:new-key'),
      ssh.copyWith(workingDirectory: () => '/workspace/b'),
    ]) {
      hosts.set(HostsState(loaded: true, ssh: [changed]));
      expect(c.read(readListIdentityProvider), isNot(first));
    }
    hosts.set(HostsState(loaded: true, ssh: [ssh.copyWith(name: 'Renamed only')]));
    expect(c.read(readListIdentityProvider), first, reason: 'a label is not the source');
  });

  test('SSH resolved cwd is preserved only for its exact config across client loss', () async {
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    final hosts = _Hosts(const HostsState(loaded: true, ssh: [ssh]));
    HostConnection connection(String? cwd) =>
        HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'same-id', workingDirectory: cwd);
    final c = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
        hostsProvider.overrideWith(() => hosts),
        switchConnectionProvider.overrideWith(() => SwitchConnection(connection('/resolved/a'))),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
      ],
    );
    addTearDown(c.dispose);
    final first = c.read(readListIdentityProvider);
    expect(first, isNotNull);
    c.read(switchConnectionProvider.notifier).set(null);
    expect(c.read(readListIdentityProvider), first);
    c.read(switchConnectionProvider.notifier).set(connection('/resolved/b'));
    expect(c.read(readListIdentityProvider), isNot(first));
    c.read(switchConnectionProvider.notifier).set(connection(null));
    expect(c.read(readListIdentityProvider), isNull, reason: 'configured cwd has no verified resolution');
    c.read(switchConnectionProvider.notifier).set(null);
    hosts.set(HostsState(loaded: true, ssh: [ssh.copyWith(workingDirectory: () => '/another')]));
    expect(c.read(readListIdentityProvider), isNot(first));
    hosts.set(HostsState(loaded: true, ssh: [ssh.copyWith(hostKeyFingerprint: () => '   ')]));
    expect(c.read(readListIdentityProvider), isNull);
  });

  test('credential generation separates identical SSH configs without reading secret values', () async {
    final c = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
      secretStoreProvider.overrideWithValue(MemorySecretStore()),
    ]);
    final hosts = c.read(hostsProvider.notifier);
    await hosts.ready;
    await hosts.saveSsh(ssh, secrets: const SshSecrets(password: 'FIRST-SECRET'));
    final first = c.read(readListIdentityProvider)!;
    final epoch = c.read(readListCredentialEpochProvider);
    await hosts.saveSsh(ssh, secrets: const SshSecrets(password: 'SECOND-SECRET'));
    expect(c.read(readListCredentialEpochProvider), greaterThan(epoch));
    expect(c.read(readListIdentityProvider), isNot(first));
    expect(c.read(readListIdentityProvider)!.digest, matches(RegExp(r'^[0-9a-f]{64}$')));
  });

  test('local source survives start/stop/token changes, not mode/version/reset', () {
    const running = RuntimeStatus(phase: RuntimePhase.running, installedVersion: 'v1', token: 'one');
    final runtime = _Runtime(running);
    final c = container([
      activeHostProvider.overrideWith(() => _Host(HostRef.local)),
      localRuntimeProvider.overrideWith(() => runtime),
      localReadListRootProvider.overrideWithValue(const AsyncData('/canonical/rootfs')),
      settingsProvider.overrideWith(_Settings.new),
      accountProvider.overrideWith(_Account.new),
    ]);
    final first = c.read(readListIdentityProvider)!;
    for (final phase in [RuntimePhase.stopping, RuntimePhase.installed, RuntimePhase.starting, RuntimePhase.running]) {
      runtime.set(RuntimeStatus(phase: phase, installedVersion: 'v1', token: 'new-token'));
      expect(c.read(readListIdentityProvider), first);
    }
    runtime.set(const RuntimeStatus(phase: RuntimePhase.running, installedVersion: 'v1', mode: EngineMode.safe));
    expect(c.read(readListIdentityProvider), isNot(first));
    runtime.set(const RuntimeStatus(phase: RuntimePhase.running, installedVersion: 'v2'));
    expect(c.read(readListIdentityProvider), isNot(first));
    runtime.set(const RuntimeStatus(phase: RuntimePhase.installing, installedVersion: 'v1'));
    expect(c.read(readListIdentityProvider), isNull);
    runtime.set(running);
    expect(c.read(readListIdentityProvider), isNot(first), reason: 'same-version reinstall is a new root generation');
  });

  test('unresolved root/account is not assumed to be a local signed-out identity', () {
    final account = _Account();
    final c = container([
      activeHostProvider.overrideWith(() => _Host(HostRef.local)),
      localRuntimeProvider.overrideWith(
        () => _Runtime(const RuntimeStatus(phase: RuntimePhase.running, installedVersion: 'v')),
      ),
      localReadListRootProvider.overrideWithValue(const AsyncData('/rootfs')),
      settingsProvider.overrideWith(_Settings.new),
      accountProvider.overrideWith(() => account),
    ]);
    expect(c.read(readListIdentityProvider), isNotNull);
    account.set(const AccountState(phase: AccountPhase.unknown));
    expect(c.read(readListIdentityProvider), isNull);
    account.set(const AccountState(phase: AccountPhase.signingIn));
    expect(c.read(readListIdentityProvider), isNull);
  });

  test('relay disk owner survives a fresh container without inheriting its live epoch', () async {
    const owner = RelayAccountState(
      available: true,
      user: RelayUser(id: 'owner', displayName: 'User', provider: 'github'),
      hosts: [RelayHost(id: 'device', name: 'Device', online: false, fingerprint: 'pinned', harnessVersion: 'v1')],
    );
    Future<ProviderContainer> open() async {
      final c = container([
        activeHostProvider.overrideWith(() => _Host(const HostRef.relay('device'))),
        relayServerProvider.overrideWith(() => _Server(null)),
        relayAccountProvider.overrideWith(() => _Relay(owner)),
      ]);
      await c.read(relayAccountProvider.future);
      return c;
    }

    final warm = await open();
    final live = warm.read(readListIdentityProvider)!;
    warm.read(readListCredentialEpochProvider.notifier).advance();
    expect(warm.read(readListIdentityProvider), isNot(live));
    final disk = warm.read(remoteDiskIdentityProvider)!;
    final cold = await open();
    expect(cold.read(remoteDiskIdentityProvider), disk);
    (cold.read(relayAccountProvider.notifier) as _Relay).set(
      owner.copyWith(
        user: () => const RelayUser(id: 'other', displayName: 'User', provider: 'github'),
      ),
    );
    expect(cold.read(remoteDiskIdentityProvider), isNot(disk));
  });

  test('relay cold start can verify cache ownership without the remote directory', () async {
    const user = RelayUser(id: 'same-phone', displayName: 'Fixture', accountId: 'account-a', provider: 'github');
    const host = RelayHost(
      id: 'device',
      name: 'Fixture',
      online: true,
      fingerprint: 'fixture-fingerprint',
      identityKey: 'fixture-verified-key',
      harnessVersion: 'v1',
    );
    ProviderContainer open(_PinnedRelay backend) => container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.relay('device'))),
      settingsProvider.overrideWith(_Settings.new),
      relayBackendProvider.overrideWithValue(backend),
      relayServerProvider.overrideWith(() => _Server(null)),
    ]);
    Future<String> settle(ProviderContainer c) async {
      c.listen(remoteCacheScopeProvider, (_, _) {});
      for (var i = 0; i < 30; i++) {
        final scope = c.read(remoteCacheScopeProvider);
        if (scope.isNotEmpty) return scope;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await c.pump();
      }
      return c.read(remoteCacheScopeProvider);
    }

    final online = open(_PinnedRelay(user: user, hosts: [host]));
    await online.read(relayAccountProvider.future);
    final key = await settle(online);
    expect(key, isNotEmpty);
    await Future<void>.delayed(Duration.zero);
    expect((await SharedPreferences.getInstance()).getKeys().any((k) => k.startsWith('remote_cache_owner.')), isTrue);

    _PinnedRelay offline(RelayUser? current) =>
        _PinnedRelay(user: current, hosts: [])..listError = StateError('offline');
    expect(await settle(open(offline(user))), key);
    expect(await settle(open(offline(user)..pin = 'new-pin')), isEmpty);
    expect(await settle(open(offline(null))), isEmpty);
    expect(
      await settle(
        open(
          offline(const RelayUser(id: 'same-phone', displayName: 'Other', accountId: 'account-b', provider: 'github')),
        ),
      ),
      isEmpty,
    );
    expect(
      await settle(open(_PinnedRelay(user: user, hosts: []))),
      isEmpty,
      reason: 'a successful directory with no such membership is not an offline miss',
    );
  });

  test('SSH cold boot restores only the verified config and resolved path', () async {
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    final secrets = MemorySecretStore();
    final c = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
      settingsProvider.overrideWith(_Settings.new),
      secretStoreProvider.overrideWithValue(secrets),
      readListLiveConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider).value),
    ]);
    final hosts = c.read(hostsProvider.notifier);
    await hosts.ready;
    await hosts.saveSsh(ssh, secrets: const SshSecrets(password: 'fixture-one'));
    final verified = c.read(hostsProvider).sshById(ssh.id);
    final connection = HostConnection(
      client: client,
      isLocal: false,
      kind: HostKind.ssh,
      hostId: ssh.id,
      workingDirectory: '/resolved/a',
      verifiedSshConfig: verified,
    );
    c.read(switchConnectionProvider.notifier).set(connection);
    final live = c.read(remoteDiskIdentityProvider);
    expect(live, isNotNull);
    await Future<void>.delayed(Duration.zero);
    final cold = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.ssh('same-id'))),
      secretStoreProvider.overrideWithValue(secrets),
    ]);
    cold.listen(remoteDiskIdentityProvider, (_, _) {});
    await cold.read(hostsProvider.notifier).ready;
    cold.read(remoteDiskIdentityProvider);
    await Future<void>.delayed(Duration.zero);
    await cold.pump();
    expect(cold.read(remoteDiskIdentityProvider), live);

    await hosts.saveSsh(ssh, secrets: const SshSecrets(password: 'fixture-two'));
    expect(c.read(remoteDiskIdentityProvider), isNull, reason: 'the old client cannot stamp new credentials');
    c.read(switchConnectionProvider.notifier).set(null);
    c.read(remoteDiskIdentityProvider);
    await Future<void>.delayed(Duration.zero);
    expect(c.read(remoteDiskIdentityProvider), isNull, reason: 'the previous directory proof cannot reopen the cache');
  });

  test('relay server/account/pinned device fingerprint all isolate snapshots', () async {
    RelayAccountState relay({
      String user = 'u',
      String key = 'key',
      String? version,
      RelayTrust trust = RelayTrust.pinned,
    }) => RelayAccountState(
      available: true,
      user: RelayUser(id: user, displayName: 'User'),
      hosts: [
        RelayHost(id: 'device', name: 'Device', online: true, fingerprint: key, trust: trust, harnessVersion: version),
      ],
    );
    final account = _Relay(relay());
    final server = _Server('https://relay-one.example.com');
    final c = container([
      activeHostProvider.overrideWith(() => _Host(const HostRef.relay('device'))),
      relayServerProvider.overrideWith(() => server),
      relayAccountProvider.overrideWith(() => account),
    ]);
    expect(c.read(readListIdentityProvider), isNull);
    await c.read(relayAccountProvider.future);
    final first = c.read(readListIdentityProvider)!;
    server.set('https://relay-two.example.com');
    expect(c.read(readListIdentityProvider), isNot(first));
    server.set('https://relay-one.example.com');
    account.set(relay(user: 'another-account'));
    expect(c.read(readListIdentityProvider), isNot(first));
    account.set(relay(version: 'v2'));
    expect(c.read(readListIdentityProvider), isNot(first));
    account.set(relay(key: 'new-key'));
    expect(c.read(readListIdentityProvider), isNot(first));
    for (final trust in [RelayTrust.unknown, RelayTrust.unpinned, RelayTrust.keyChanged]) {
      account.set(relay(trust: trust));
      expect(c.read(readListIdentityProvider), isNull);
    }
  });

  test('unknown SSH local fallback and AsyncLoading previous client are not live proof', () async {
    final client = DshClient.withCarrier(FakePluginCarrier());
    addTearDown(client.close);
    final local = HostConnection(client: client, isLocal: true);
    expect(readListConnection(AsyncData(local), const HostRef.ssh('missing')), isNull);
    expect(readListConnection(AsyncData(local), HostRef.local), same(local));
    expect(readListConnection(const AsyncLoading<HostConnection?>(), HostRef.local), isNull);
    final sshConnection = HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'one');
    expect(readListConnection(AsyncData(sshConnection), const HostRef.ssh('two')), isNull);
    expect(readListConnection(AsyncData(sshConnection), const HostRef.ssh('one')), same(sshConnection));
  });
}
