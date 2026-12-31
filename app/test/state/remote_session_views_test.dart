import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/session_list_reads.dart';
import 'package:dsh_app/state/image_snapshots.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/read_list_epoch.dart';
import 'package:dsh_app/state/session_deletion_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../plugins/support/fake_plugin_host.dart' show FakePluginCarrier;
import 'read_list_refresh_test.dart' show ListHost, SwitchWorkspacePrefs, SwitchWorkspaces, listOverrides;

const _key = 'remote-session-views-fixture';
const _work = Workspace(workspaceId: 'w', path: '/fixtures/w', title: 'Fixture work', sessionIds: ['A-0']);
const _other = Workspace(workspaceId: 'b', path: '/fixtures/b', title: 'Fixture other', sessionIds: ['A-1']);
const _ready = WorkspacesState(status: WorkspacesStatus.ready, workspaces: [_work, _other]);
const _revision = '11111111-1111-4111-8111-111111111111';

class _RemoteSelection extends ActiveHostController {
  @override
  HostRef build() => const HostRef.relay('fixture');
}

class _UnchangedCarrier extends FakePluginCarrier implements SessionListSyncCarrier {
  final bases = <String?>[];

  @override
  Set<String> get peerCapabilities => {SessionListSyncCarrier.capability};

  @override
  Future<RpcResult> callSessionListSync(String? base) async {
    bases.add(base);
    return RpcOk(
      base == _revision
          ? {
              'items': [],
              'listSync': {'base': _revision, 'revision': _revision, 'count': 2, 'removed': [], 'positions': []},
            }
          : {
              ...ListHost.sessions('A', count: 2),
              'listSync': {'revision': _revision, 'count': 2},
            },
    );
  }
}

class _DeleteAck implements SessionDeletionBackend {
  final calls = <String>[];

  @override
  Future<bool> supported(DshClient client) async => true;

  @override
  Future<void> delete(DshClient client, String sessionId) async => calls.add(sessionId);
}

class _NoSnapshots extends ImageSnapshots {
  @override
  Future<void> removeSession(String host, String sessionId) async {}
}

void main() {
  late RemoteDataCache disk;
  late Directory root;
  late ListHost host;
  late List<ProviderContainer> containers;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('confirmed-session-views-');
    disk = RemoteDataCache(enabled: true, root: () async => root);
    host = ListHost('A');
    host.carrier.handlers['session/list'] = (_) => ListHost.sessions('A', count: 2);
    await host.client.mux.ready();
    containers = [];
  });

  tearDown(() async {
    for (final c in containers.reversed) {
      c.dispose();
    }
    await host.client.close();
    await disk.clear();
  });

  ProviderContainer open({
    bool online = true,
    String? selected,
    WorkspacesState registry = _ready,
    SessionDeletionBackend? deletions,
    HostConnection? connection,
  }) {
    final c = ProviderContainer(
      overrides: [
        ...listOverrides(
          host,
          workspaces: SwitchWorkspaces(registry),
          prefs: SwitchWorkspacePrefs(WorkspacePrefs(loaded: true, selected: selected)),
        ),
        readListLiveConnectionProvider.overrideWith(
          (ref) => online ? connection ?? ref.watch(activeConnectionProvider).value : null,
        ),
        remoteDataCacheProvider.overrideWithValue(RemoteDataCache(enabled: true, root: () async => root)),
        remoteCacheScopeProvider.overrideWithValue(_key),
        if (deletions != null) sessionDeletionBackendProvider.overrideWithValue(deletions),
        if (deletions != null) imageSnapshotsProvider.overrideWithValue(_NoSnapshots()),
      ],
    );
    containers.add(c);
    c.listen(drawerScopeProvider, (_, _) {});
    return c;
  }

  Future<void> diskBarrier() => disk.writeAttachment(_key, 'test-disk-barrier', Uint8List(0));

  Future<DrawerScope?> readRestored(ProviderContainer c) async {
    for (var i = 0; i < 50; i++) {
      final scope = c.read(drawerScopeProvider);
      if (scope != null) return scope;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await c.pump();
    }
    return c.read(drawerScopeProvider);
  }

  Iterable<String>? ids(DrawerScope? scope) => scope?.sessions.map((row) => row.sessionId);

  test('fresh offline drawer restores the selected workspace without receiving unrelated rows', () async {
    final online = open(selected: 'w');
    await online.read(sessionsProvider.future);
    expect(ids(online.read(drawerScopeProvider)), ['A-0']);
    await diskBarrier();
    final offline = open(online: false, selected: 'w', registry: const WorkspacesState());
    await offline.read(sessionsProvider.future);
    final restored = await readRestored(offline);
    expect(ids(restored), ['A-0']);
    expect(restored?.workspaceLabel, 'Fixture work');
    expect(restored?.readOnly, isTrue);
    expect(restored?.scoped, isTrue);
    final other = open(online: false, selected: 'b', registry: const WorkspacesState());
    await other.read(sessionsProvider.future);
    expect(ids(await readRestored(other)), ['A-1']);
    expect(host.carrier.argsOf('session/list'), hasLength(1));
  });

  test('late archive and restore update disk without a second session list', () async {
    final online = open(registry: const WorkspacesState(status: WorkspacesStatus.loading));
    await online.read(sessionsProvider.future);
    (online.read(workspacesProvider.notifier) as SwitchWorkspaces).set(_ready.copyWith(archivedSessionIds: ['A-0']));
    await online.pump();
    await diskBarrier();
    expect((await disk.readSessions(_key))?.map((s) => s.sessionId), ['A-1']);
    final offline = open(online: false, selected: 'w', registry: const WorkspacesState());
    await offline.read(sessionsProvider.future);
    final archived = await readRestored(offline);
    expect(archived?.readOnly, isTrue);
    expect(ids(archived), isEmpty);
    (online.read(workspacesProvider.notifier) as SwitchWorkspaces).set(_ready);
    await online.pump();
    await diskBarrier();
    expect((await disk.readSessions(_key))?.map((s) => s.sessionId), ['A-0', 'A-1']);
    final reopened = open(online: false, selected: 'w', registry: const WorkspacesState());
    await reopened.read(sessionsProvider.future);
    expect(ids(await readRestored(reopened)), ['A-0']);
    expect(host.carrier.argsOf('session/list'), hasLength(1));
  });

  test('confirmed deletion clears the cached list and transcript before the next refresh', () async {
    final backend = _DeleteAck();
    final online = open(deletions: backend);
    await online.read(sessionsProvider.future);
    await disk.writeTranscript(_key, 'A-0', [
      SessionLogEvent.fromJson({
        'seq': 1,
        'time': 1793000000000,
        'type': 'session/title',
        'data': {'title': 'Fixture'},
      }),
    ]);
    expect((await disk.readSessions(_key))?.map((s) => s.sessionId), ['A-0', 'A-1']);
    expect(await disk.readTranscript(_key, 'A-0'), isNotNull);
    final owner = SessionDeletionOwner.capture(online)!;
    addTearDown(owner.close);
    final result = await online.read(sessionDeletionProvider.notifier).delete(['A-0'], owner: owner);
    expect(result.deleted, ['A-0']);
    expect(backend.calls, ['A-0']);
    final offline = open(online: false, registry: const WorkspacesState());
    await offline.read(sessionsProvider.future);
    expect(ids(await readRestored(offline)), ['A-1']);
    expect(await disk.readTranscript(_key, 'A-0'), isNull);
    expect(host.carrier.argsOf('session/list'), hasLength(1));
  });

  test('confirmed new workspace membership wins over a cached view while the list is pending', () async {
    final online = open(selected: 'w');
    await online.read(sessionsProvider.future);
    await diskBarrier();
    final gate = Completer<Object?>();
    host.carrier.handlers['session/list'] = (_) => gate.future;
    final cold = open(
      selected: 'w',
      registry: _ready.copyWith(
        workspaces: [
          const Workspace(workspaceId: 'w', path: '/fixtures/w', title: 'Fixture work', sessionIds: ['A-1']),
        ],
      ),
    );
    final loading = cold.read(sessionsProvider.future);
    try {
      expect(await readRestored(cold), isNull);
    } finally {
      gate.complete(ListHost.sessions('A', count: 2));
      await loading;
    }
    expect(ids(cold.read(drawerScopeProvider)), ['A-1']);
  });

  test('confirmed archive invalidates the stored view even if the new session list never arrives', () async {
    final online = open(selected: 'w');
    await online.read(sessionsProvider.future);
    await diskBarrier();
    final gate = Completer<Object?>();
    host.carrier.handlers['session/list'] = (_) => gate.future;
    final cold = open(registry: _ready.copyWith(archivedSessionIds: ['A-0']));
    final loading = cold.read(sessionsProvider.future);
    try {
      await cold.pump();
      await diskBarrier();
      final offline = open(online: false, selected: 'w', registry: const WorkspacesState());
      await offline.read(sessionsProvider.future);
      expect(ids(await readRestored(offline)), isEmpty);
      expect((await disk.readSessions(_key))?.map((s) => s.sessionId), ['A-1']);
    } finally {
      gate.complete(ListHost.sessions('A', count: 2));
      await loading;
    }
  });

  test(
    'the first auxiliary reader uses the confirmed disk revision and shares the merged rows with the drawer',
    () async {
      final wire = _UnchangedCarrier();
      final client = DshClient.withCarrier(wire);
      addTearDown(client.close);
      await client.mux.ready();
      final connection = HostConnection(client: client, isLocal: false, kind: HostKind.relay, hostId: 'fixture');
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(_RemoteSelection.new),
          activeConnectionProvider.overrideWithValue(AsyncData(connection)),
          remoteDataCacheProvider.overrideWithValue(disk),
          remoteCacheScopeProvider.overrideWithValue(_key),
        ],
      );
      containers.add(container);
      final initial = await client.syncSessionList();
      await disk.writeSessionSnapshot(_key, initial);
      wire.bases.clear();
      final reads = container.read(sessionListReadsProvider);
      final running = reads.rows(client, ListConsumer.runs);
      final confirmed = reads.read(client, ListConsumer.drawer);
      final notices = reads.rows(client, ListConsumer.alerts);
      final background = reads.rows(client, ListConsumer.background);
      final result = await confirmed;
      expect(result.revision, _revision);
      expect(result.rows.map((s) => s.sessionId), ['A-0', 'A-1']);
      for (final future in [running, notices, background]) {
        expect(await future, same(result.rows));
      }
      expect(wire.bases, [_revision]);
      await reads.read(client, ListConsumer.refresh);
      expect(wire.bases, [_revision, _revision]);
    },
  );

  test('delayed background reads cannot seed a replacement credential epoch or evict its new flight', () async {
    await host.client.mux.ready();
    final conn = HostConnection(client: host.client, isLocal: false, kind: HostKind.relay, hostId: 'fixture');
    final c = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(_RemoteSelection.new),
        activeConnectionProvider.overrideWithValue(AsyncData(conn)),
        remoteDataCacheProvider.overrideWithValue(disk),
        remoteCacheScopeProvider.overrideWithValue(''),
      ],
    );
    containers.add(c);
    final reads = c.read(sessionListReadsProvider);
    final pending = <Completer<Object?>>[];
    host.carrier.handlers['session/list'] = (_) {
      final gate = Completer<Object?>();
      pending.add(gate);
      return gate.future;
    };
    final a = expectLater(reads.rows(host.client, ListConsumer.alerts), throwsA(isA<DshClosedException>()));
    final b = expectLater(reads.rows(host.client, ListConsumer.runs), throwsA(isA<DshClosedException>()));
    await Future<void>.delayed(Duration.zero);
    expect(pending, hasLength(1));
    c.read(readListCredentialEpochProvider.notifier).advance();
    final next = reads.rows(host.client, ListConsumer.background);
    pending.first.complete(ListHost.sessions('old'));
    await Future.wait([a, b]);
    final joined = reads.rows(host.client, ListConsumer.alerts);
    await Future<void>.delayed(Duration.zero);
    expect(pending, hasLength(2));
    pending.last.complete(ListHost.sessions('fresh'));
    expect((await next).single.sessionId, 'fresh-0');
    expect(await joined, same(await next));
  });

  test('an unchanged versioned response does not rewrite either disk snapshot', () async {
    final wire = _UnchangedCarrier();
    final client = DshClient.withCarrier(wire);
    addTearDown(client.close);
    await client.mux.ready();
    final c = open(connection: HostConnection(client: client, isLocal: false));
    await c.read(sessionsProvider.future);
    await diskBarrier();
    final snapshots = await root
        .list(recursive: true)
        .where((entry) {
          final name = entry.uri.pathSegments.last;
          return entry is File && (name == 'session-sync.json' || name == 'sessions.json');
        })
        .cast<File>()
        .toList();
    expect(snapshots, hasLength(2));
    for (final file in snapshots) {
      await file.setLastModified(DateTime.utc(2001));
    }
    await c.read(sessionsProvider.notifier).refresh();
    await diskBarrier();
    expect(wire.bases, [null, _revision]);
    for (final file in snapshots) {
      expect((await file.lastModified()).toUtc(), DateTime.utc(2001));
    }
  });
}
