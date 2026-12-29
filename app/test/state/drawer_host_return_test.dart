import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_cache.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../workspace/support.dart' show FakeWorkspaceHost;

const _a = HostRef.ssh('a');
const _b = HostRef.ssh('b');
const _aWorkspace = 'ws-1';
const _bWorkspace = 'ws-2';
const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');

SshHostConfig _config(HostRef host) => SshHostConfig(
  id: host.id,
  name: host.id,
  host: '${host.id}.invalid',
  user: 'fixture',
  hostKeyType: 'ssh-ed25519',
  hostKeyFingerprint: 'SHA256:fixture-${host.id}',
  workingDirectory: '/${host.id}/work',
);

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true);
}

class _WireHost extends FakeWorkspaceHost implements SessionListSyncCarrier {
  _WireHost(String id, this.revision, {bool otherWorkspaceFirst = false}) {
    // B also has ws-1 but its saved selection is ws-2. A reused selection
    // would show an unrelated row even though the Host identity was correct.
    if (otherWorkspaceFirst) seedWorkspace('/$id/other', sessionIds: ['$id-unrelated']);
    seedWorkspace('/$id/work', title: '$id work', sessionIds: ['$id-selected']);
    seedSession('$id-selected', '$id selected', DateTime.utc(2026));
    seedSession('$id-unrelated', '$id unrelated', DateTime.utc(2026));
  }

  final String revision;
  final bases = <String?>[];
  Completer<void>? requested;
  Completer<void>? release;

  @override
  Set<String> get peerCapabilities => {SessionListSyncCarrier.capability};

  @override
  Future<RpcResult> callSessionListSync(String? base) async {
    bases.add(base);
    requested?.complete();
    await release?.future;
    return RpcOk({
      'items': sessions,
      'listSync': {'revision': revision, 'count': sessions.length},
    });
  }
}

Iterable<String>? _ids(DrawerScope? scope) => scope?.sessions.map((row) => row.sessionId);

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  test('A → B → A restores only A’s selected workspace before the list reply', () async {
    final configs = {
      for (final host in [_a, _b]) host: _config(host),
    };
    SharedPreferences.setMockInitialValues({
      HostsController.prefsKey: jsonEncode([for (final config in configs.values) config.toJson()]),
      WorkspacePrefsController.keyFor(_a): '{"selected":"$_aWorkspace"}',
      WorkspacePrefsController.keyFor(_b): '{"selected":"$_bWorkspace"}',
    });
    final tmp = await Directory.systemTemp.createTemp('drawer-host-return-');
    final disk = RemoteDataCache(enabled: true, root: () async => Directory('${tmp.path}/remote-cache'));
    messenger.setMockMethodCallHandler(_pathProvider, (call) async => tmp.path);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(_pathProvider, null);
      await disk.clear();
      await tmp.delete(recursive: true);
    });

    final a = _WireHost('A', '11111111-1111-4111-8111-111111111111');
    final b = _WireHost('B', '22222222-2222-4222-8222-222222222222', otherWorkspaceFirst: true);
    final wires = {_a: a, _b: b};
    final clients = {for (final entry in wires.entries) entry.key: DshClient.withCarrier(entry.value)};
    for (final client in clients.values) {
      addTearDown(client.close);
      await client.mux.ready();
    }
    final connections = {
      for (final host in [_a, _b])
        host: HostConnection(
          client: clients[host]!,
          isLocal: false,
          kind: HostKind.ssh,
          hostId: host.id,
          workingDirectory: configs[host]!.workingDirectory,
          verifiedSshConfig: configs[host],
        ),
    };
    final c = ProviderContainer(
      overrides: [
        defaultHostProvider.overrideWithValue(_a),
        activeConnectionProvider.overrideWith((ref) => AsyncData(connections[ref.watch(activeHostProvider)])),
        settingsProvider.overrideWith(_Settings.new),
        dsBotOwnedSessionsProvider.overrideWithValue(const {}),
      ],
    );
    addTearDown(c.dispose);
    final selection = c.read(activeHostProvider.notifier);
    await selection.ready;
    await c.read(hostsProvider.notifier).ready;
    c.listen(drawerScopeProvider, (_, _) {});

    Future<void> loaded(String selectedWorkspace) async {
      expect(await c.read(workspacePrefsProvider.notifier).selection(), selectedWorkspace);
      await c.read(sessionsProvider.future);
      await c.pump();
    }

    await loaded(_aWorkspace);
    expect(_ids(c.read(drawerScopeProvider)), ['A-selected']);
    expect(c.read(drawerScopeProvider)?.readOnly, isFalse);
    final identityA = c.read(readListIdentityProvider)!;
    final diskA = c.read(remoteCacheScopeProvider);
    expect(diskA, RemoteDataCache.scopedKey(_a, c.read(remoteDiskIdentityProvider)!));
    await disk.writeAttachment(diskA, 'test-write-barrier', Uint8List(0));
    expect((await disk.readSessionSnapshot(diskA))?.revision, a.revision);
    expect((await disk.readWorkspaceView(diskA, _aWorkspace))?.sessions.single.sessionId, 'A-selected');
    final memory = c.read(readListCacheProvider);
    final memoryA = memory.get<CachedSessions>(readListKey(identityA, ReadListKind.sessions, 'workspace:$_aWorkspace'));
    expect(memoryA?.sessions.single.sessionId, 'A-selected');

    b.requested = Completer<void>();
    b.release = Completer<void>();
    try {
      selection.select(_b);
      expect(c.read(drawerScopeProvider), isNull, reason: 'unseen B cannot display A’s rows');
      await b.requested!.future.timeout(const Duration(seconds: 2));
      expect(c.read(drawerScopeProvider), isNull);
      expect(b.bases, [null], reason: 'unseen B must not send A’s list version');
    } finally {
      b.release!.complete();
      await loaded(_bWorkspace);
    }
    expect(_ids(c.read(drawerScopeProvider)), ['B-selected']);
    final identityB = c.read(readListIdentityProvider)!;
    final diskB = c.read(remoteCacheScopeProvider);
    expect(identityB, isNot(identityA));
    expect(diskB, RemoteDataCache.scopedKey(_b, c.read(remoteDiskIdentityProvider)!));
    expect(diskB, isNot(diskA));
    final memoryB = memory.get<CachedSessions>(readListKey(identityB, ReadListKind.sessions, 'workspace:$_bWorkspace'));
    expect(memoryB?.sessions.single.sessionId, 'B-selected');
    expect(memoryB?.workspaceVersion, isNot(memoryA?.workspaceVersion));
    await disk.writeAttachment(diskB, 'test-write-barrier', Uint8List(0));
    expect((await disk.readSessionSnapshot(diskB))?.revision, b.revision);
    expect((await disk.readWorkspaceView(diskB, _aWorkspace))?.sessions.single.sessionId, 'B-unrelated');

    a.requested = Completer<void>();
    a.release = Completer<void>();
    try {
      selection.select(_a);
      expect(c.read(readListIdentityProvider), identityA);
      expect(c.read(remoteCacheScopeProvider), diskA);
      final retained = c.read(drawerScopeProvider);
      expect(_ids(retained), ['A-selected'], reason: 'returning A must not blank its known selection');
      expect(retained?.workspaceLabel, 'A work');
      expect(retained?.scoped, isTrue);
      expect(retained?.readOnly, isTrue);
      expect(retained?.status, ReadListStatus.updating);
      await a.requested!.future.timeout(const Duration(seconds: 2));
      expect(a.bases, [null, a.revision]);
      expect(_ids(c.read(drawerScopeProvider)), ['A-selected']);
      expect(c.read(drawerScopeProvider)?.readOnly, isTrue);
    } finally {
      a.release!.complete();
      await loaded(_aWorkspace);
    }
    expect(c.read(drawerScopeProvider)?.readOnly, isFalse);
    expect(a.bases, [null, a.revision]);
    expect(b.bases, [null]);
  });
}
