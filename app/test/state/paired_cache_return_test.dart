// Only the gateway road and the remote Hosts are fixtures. The app selects the
// paired computer, logs into DSH, verifies its owner and reads the drawer/chat
// using the same providers as the phone. No cache identity is overridden.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_app/remote/computer/computer_road.dart';
import 'package:dsh_app/remote/computer/unified_computer_link.dart';
import 'package:dsh_app/remote/relay/dsh_remote_backend.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/bots_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show GatewayException, RemoteDshClient;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../packages/dsh_client/test/support/fake_dsh.dart';
import '../../../packages/dsh_remote/test/support/fake_remote.dart';
import '../chat/support/session_sync_host.dart';
import '../remote/support/fake_relay.dart';

const _session = 'shared-id';
final _chat = chatProvider(_session);

class _AccountFeed extends RelayAccountController {
  void publish(RelayAccountState next) => state = AsyncData(next);
}

class _Desk {
  _Desk(this.host, this.agents, this.label);
  final FakeDsh host;
  final HttpServer agents;
  final String label;
  final follows = <int?>[];
  final dial = Completer<void>();
  final list = Completer<void>();
  var hold = false;
  var requested = false;

  static Future<_Desk> start(String label) async {
    final host = await FakeDsh.start();
    final agents = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final desk = _Desk(host, agents, label);
    addTearDown(() async {
      if (!desk.dial.isCompleted) desk.dial.complete();
      if (!desk.list.isCompleted) desk.list.complete();
      await agents.close(force: true);
      await host.close();
    });
    agents.listen((request) async {
      final payload = request.uri.path == '/dsh-go/v1/dsh'
          ? {'installed': true, 'running': true, 'port': host.port, 'token': FakeDsh.token}
          : {'v': 1, 'version': '2.3.3'};
      request.response.write(jsonEncode(payload));
      await request.response.close();
    });
    host.handlers['session/list'] = (_) => {
      'ok': true,
      'value': {
        'items': [
          {
            'sessionId': _session,
            'updatedAt': 1792700000000,
            'running': false,
            'blank': false,
            'projections': {
              'kind': 'sequenced',
              'asOfSeq': 1,
              'values': {'title': label},
            },
          },
        ],
      },
    };
    host.beforeRpc = (endpoint, _) async {
      if (endpoint == 'session/list' && desk.hold) {
        desk.requested = true;
        await desk.list.future;
      }
    };
    host.onOpen = (socket, id, endpoint, payload) {
      if (endpoint == 'workspace/follow') {
        socket.item(id, {
          'type': 'baseline',
          'value': {'items': [], 'archivedSessionIds': [], 'pinnedSessionIds': []},
        });
      }
      if (endpoint != 'session/follow') return;
      desk.follows.add(((payload['args'] as Map)['request'] as Map)['sinceSeq'] as int?);
      if (desk.hold) return;
      socket.item(id, {
        ...syncSnapshot(1),
        'header': {...syncSnapshot(1)['header']! as Map, 'id': _session},
        'cursor': 1,
        'records': [
          {
            'type': 'event',
            'event': {'seq': 1, 'time': 1792700000001, 'type': 'user/message', 'data': syncItem(label)},
          },
        ],
      });
    };
    return desk;
  }

  ComputerRoad road() => LoopbackRoad(() async {
    if (hold) await dial.future;
    return AgentHostPlace(port: agents.port, token: 'fixture');
  });
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final a = PairedComputer.fromJson({'name': 'Desk', 'key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'})!;
  final b = PairedComputer.fromJson({'name': 'Desk', 'key': 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA'})!;
  final hostA = HostRef.computer(a.id), hostB = HostRef.computer(b.id);

  test('a fresh process opens each paired transcript before dialing, then follows only the confirmed chat', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final root = await Directory.systemTemp.createTemp('paired-restart-');
      messenger.setMockMethodCallHandler(paths, (_) async => root.path);
      addTearDown(() async {
        messenger.setMockMethodCallHandler(paths, null);
        await root.delete(recursive: true);
      });
      final deskA = await _Desk.start('A'), deskB = await _Desk.start('B');
      SharedPreferences.setMockInitialValues({
        ComputersController.prefsKey: jsonEncode([a.toJson(), b.toJson()]),
      });
      final store = MemorySecretStore();
      Future<ProviderContainer> launch() async {
        final c = ProviderContainer(
          overrides: [
            secretStoreProvider.overrideWithValue(store),
            networkKicksProvider.overrideWithValue(const Stream.empty()),
            relayBackendProvider.overrideWithValue(FakeRelayBackend(available: false)),
            computerRoadProvider.overrideWith((ref, host) => (host == hostA ? deskA : deskB).road()),
            dsBotOwnedSessionsProvider.overrideWithValue(const {}),
          ],
        );
        c.listen(currentSessionProvider, (_, _) {});
        await c.read(activeHostProvider.notifier).ready;
        await c.read(computersProvider.notifier).ready;
        await waitSync(() => c.read(settingsProvider).loaded, 'settings');
        c.listen(drawerScopeProvider, (_, _) {});
        c.listen(_chat, (_, _) {});
        return c;
      }

      final first = await launch();
      final disk = RemoteDataCache(enabled: true, root: () async => Directory('${root.path}/remote-cache'));
      for (final host in [hostA, hostB]) {
        first.read(activeHostProvider.notifier).select(host);
        final label = host == hostA ? 'A' : 'B';
        await waitSync(
          () =>
              first.read(_chat).controlReady &&
              first.read(drawerScopeProvider)?.readOnly == false &&
              first.read(drawerScopeProvider)?.sessions.firstOrNull?.title == label,
          'ready $label',
        );
        first.read(currentSessionProvider.notifier).select(_session);
        await first.pump();
        final key = first.read(remoteCacheScopeProvider);
        for (
          var i = 0;
          i < 100 && (await disk.readTranscript(key, _session) == null || await disk.readSessions(key) == null);
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await disk.readTranscript(key, _session), isNotNull, reason: 'persisted body $label');
        expect((await disk.readSessions(key))?.firstOrNull?.title, label);
      }
      first.dispose();
      deskA.hold = deskB.hold = true;
      final next = await launch();
      addTearDown(next.dispose);
      for (final (host, title) in [(hostB, 'B'), (hostA, 'A'), (hostB, 'B')]) {
        next.read(activeHostProvider.notifier).select(host);
        await waitSync(() => next.read(currentSessionProvider) == _session, 'selection $title');
        await waitSync(() => next.read(remoteCacheScopeProvider).isNotEmpty, 'scope $title');
        await waitSync(
          () =>
              next.read(_chat).title == title &&
              next.read(_chat).items.whereType<UserChatItem>().any((m) => m.text == title),
          'offline $title',
        );
        expect(next.read(_chat).controlReady, isFalse);
        expect(next.read(warmSessionPreviewProvider)?.id, _session);
        expect(next.read(_chat).items.whereType<UserChatItem>().map((m) => m.text), [title]);
        expect(deskA.follows, [null]);
        expect(deskB.follows, [null]);
      }
      deskB.dial.complete();
      await waitSync(() => deskB.requested, 'awaiting authority');
      expect(deskB.follows, [null]);
      deskB.list.complete();
      await waitSync(() => deskB.follows.length == 2, 'confirmed');
      expect(deskB.follows, [null, 1]);
    }, RealSyncHttp());
  });

  test('the exact list and body survive A → B → A before dialing or receiving a reply', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final root = await Directory.systemTemp.createTemp('paired-return-');
      messenger.setMockMethodCallHandler(paths, (_) async => root.path);
      final disk = RemoteDataCache(enabled: true, root: () async => Directory('${root.path}/remote-cache'));
      addTearDown(() async {
        await disk.clear();
        messenger.setMockMethodCallHandler(paths, null);
        await root.delete(recursive: true);
      });
      final deskA = await _Desk.start('A'), deskB = await _Desk.start('B');
      SharedPreferences.setMockInitialValues({
        ComputersController.prefsKey: jsonEncode([a.toJson(), b.toJson()]),
      });
      final c = ProviderContainer(
        overrides: [
          secretStoreProvider.overrideWithValue(MemorySecretStore()),
          networkKicksProvider.overrideWithValue(const Stream.empty()),
          relayBackendProvider.overrideWithValue(FakeRelayBackend(available: false)),
          computerRoadProvider.overrideWith((ref, host) => (host == hostA ? deskA : deskB).road()),
          dsBotOwnedSessionsProvider.overrideWithValue(const {}),
        ],
      );
      addTearDown(c.dispose);
      final selection = c.read(activeHostProvider.notifier);
      await selection.ready;
      await c.read(computersProvider.notifier).ready;
      await waitSync(() => c.read(settingsProvider).loaded, 'settings');
      selection.select(hostA);
      c.listen(drawerScopeProvider, (_, _) {});
      c.listen(_chat, (_, _) {});
      String? title() => c.read(drawerScopeProvider)?.sessions.firstOrNull?.title;
      Iterable<String> body() => c.read(_chat).items.whereType<UserChatItem>().map((message) => message.text);
      Future<void> confirmed(String label) => waitSync(
        () => title() == label && c.read(drawerScopeProvider)?.readOnly == false && c.read(_chat).controlReady,
        label,
      );

      await confirmed('A');
      final scopeA = c.read(remoteCacheScopeProvider);
      expect(scopeA, isNotEmpty);
      expect(body(), ['A']);
      expect(deskA.follows, [null]);
      c.read(currentSessionProvider.notifier).select(_session);
      selection.select(hostB);
      expect(c.read(currentSessionProvider), isNull);
      expect(title(), isNull);
      expect(body(), isEmpty);
      await confirmed('B');
      expect(c.read(remoteCacheScopeProvider), isNot(scopeA));
      expect(body(), ['B']);
      expect(deskB.follows, [null]);

      deskA.hold = true;
      selection.select(hostA);
      expect(c.read(remoteCacheScopeProvider), scopeA);
      expect(title(), 'A');
      expect(c.read(drawerScopeProvider)!.readOnly, isTrue);
      expect(body(), ['A']);
      expect(c.read(_chat).controlReady, isFalse);
      expect(c.read(_chat).loading, isFalse);
      await waitSync(() => c.read(currentSessionProvider) == _session, 'local warm selection');
      expect(c.read(currentSessionProvider), _session);
      deskA.dial.complete();
      await waitSync(() => deskA.requested, 'held A list request');
      await c.pump();
      expect(c.read(remoteCacheScopeProvider), scopeA);
      expect(deskA.follows, [null], reason: 'after dialing, the warm chat still uses only its cached transcript');
      expect(title(), 'A');
      expect(body(), ['A']);
      expect(c.read(_chat).controlReady, isFalse);
      expect(c.read(drawerScopeProvider)!.readOnly, isTrue);
      deskA.list.complete();
      await c.read(sessionsProvider.future);
      await waitSync(() => deskA.follows.length == 2, 'A follow after list confirmation');
      expect(deskA.follows, [null, 1]);
      final previous = c.read(remoteDataCacheProvider);
      await c.read(settingsProvider.notifier).setCacheRemoteData(false);
      expect(c.read(remoteCacheScopeProvider), isEmpty);
      expect(c.read(remoteDataCacheProvider).enabled, isFalse);
      expect(previous.enabled, isFalse);
      expect((await SharedPreferences.getInstance()).getBool('cache_remote_data'), isFalse);
      expect(await disk.readTranscript(scopeA, _session), isNull);
      expect(await disk.readSessions(scopeA), isNull);
      expect(body(), isEmpty, reason: 'a held follow is not a new confirmation');
      await c.read(settingsProvider.notifier).setCacheRemoteData(true);
      expect(c.read(remoteCacheScopeProvider), scopeA);
      expect(body(), isEmpty);
      await waitSync(() => deskA.follows.last == null, 'a fresh follow after disabling the cache');
      expect(c.read(_chat).controlReady, isFalse);
    }, RealSyncHttp());
  });

  for (final paired in [true, false]) {
    final route = paired ? 'same-key fallback' : 'direct Relay selection';
    test('$route: a successful first pin admits its cache without another directory fetch', () {
      return HttpOverrides.runWithHttpOverrides(() async {
        final server = await FakeRemoteServer.start();
        addTearDown(server.close);
        final peer = await FakeRemoteHost.start(server);
        addTearDown(peer.close);
        final pair = PairedComputer.fromJson({'name': 'Same key', 'key': peer.keys.publicKeyBase64Url})!;
        final host = paired ? HostRef.computer(pair.id) : HostRef.relay(peer.deviceId);
        final secrets = MemorySecretStore();
        final backend = DshRemoteRelayBackend(secrets: secrets, serverUrl: server.url, direct: false);
        addTearDown(backend.close);
        await backend.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
        SharedPreferences.setMockInitialValues({
          if (paired) ComputersController.prefsKey: jsonEncode([pair.toJson()]),
          RelayServerController.prefsKey: server.url.origin,
        });
        final c = ProviderContainer(
          overrides: [
            secretStoreProvider.overrideWithValue(secrets),
            relayBackendProvider.overrideWithValue(backend),
            relayAccountProvider.overrideWith(_AccountFeed.new),
            networkKicksProvider.overrideWithValue(const Stream.empty()),
            computerRoadProvider.overrideWith(
              (ref, host) => LoopbackRoad(() async => throw const GatewayException('unreachable')),
            ),
          ],
        );
        addTearDown(c.dispose);
        await c.read(computersProvider.notifier).ready;
        await c.read(relayServerProvider.notifier).ready;
        await c.read(activeHostProvider.notifier).ready;
        final account = await c.read(relayAccountProvider.future);
        expect(account.hosts.single.trust, RelayTrust.unpinned);
        if (!paired) backend.approveHost(account.hosts.single);
        await waitSync(() => c.read(settingsProvider).loaded, 'settings');
        c.read(activeHostProvider.notifier).select(host);
        c.listen(remoteCacheScopeProvider, (_, _) {});
        final connection = (await c.read(remoteConnectionProvider(host).future))!;
        if (paired) expect((c.read(hostLinkProvider(host))! as UnifiedComputerLink).usingFallback, isTrue);
        expect(connection.client.remoteCarrier!.session!.cacheOwner!.hostKey, pair.key);
        final scope = c.read(remoteCacheScopeProvider);
        expect(scope, isNotEmpty);
        expect(c.read(readListIdentityProvider), isNotNull);
        expect(c.read(relayAccountProvider).value!.hosts.single.trust, RelayTrust.pinned);
        await c.read(relayAccountProvider.notifier).refresh();
        expect(c.read(relayAccountProvider).value!.hosts.single.trust, RelayTrust.pinned);
        expect(c.read(remoteCacheScopeProvider), scope);
        final verified = c.read(relayAccountProvider).value!;
        final feed = c.read(relayAccountProvider.notifier) as _AccountFeed;
        final existing = verified.hosts.single;
        for (final changed in [
          verified.copyWith(
            user: () => const RelayUser(id: 'new-device', accountId: 'new-account', displayName: 'Other'),
          ),
          verified.copyWith(
            hosts: [
              RelayHost(
                id: existing.id,
                name: existing.name,
                online: true,
                fingerprint: existing.fingerprint,
                identityKey: existing.identityKey,
                membershipId: 'new-membership',
              ),
            ],
          ),
        ]) {
          feed.publish(changed);
          expect(c.read(remoteCacheScopeProvider), isEmpty, reason: 'a previous client cannot write into a new owner');
          expect(c.read(readListIdentityProvider), isNull);
          feed.publish(verified);
          expect(c.read(remoteCacheScopeProvider), scope);
        }
        final logout = c.read(relayAccountProvider.notifier).logout();
        expect(
          c.read(remoteCacheScopeProvider),
          isEmpty,
          reason: 'the old proof cannot be used while logout is pending',
        );
        expect(c.read(readListIdentityProvider), isNull);
        await logout;
        expect(c.read(remoteCacheScopeProvider), isEmpty);
        expect(server.protocolErrors, isEmpty);
      }, RealSyncHttp());
    });
  }

  test('an old client retained in AsyncLoading cannot fetch or cache another computer’s image', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final peer = await FakeDsh.start();
      addTearDown(peer.close);
      const image = ImageAttachment(attachmentId: 'same-image', mediaType: 'image/png');
      peer.handlers['session/attachment'] = (_) => {
        'ok': true,
        'value': {'attachment': image.toJson(), 'data': 'AQ=='},
      };
      final client = await DshClient.connect(baseUri: peer.baseUri, token: FakeDsh.token);
      addTearDown(client.close);
      final previous = HostConnection(client: client, isLocal: false, kind: HostKind.computer, hostId: hostB.id);
      final pending = Completer<HostConnection?>();
      var reconnecting = false;
      final link = FutureProvider<HostConnection?>((ref) => reconnecting ? pending.future : previous);
      final root = await Directory.systemTemp.createTemp('paired-attachment-');
      addTearDown(() => root.delete(recursive: true));
      final disk = RemoteDataCache(enabled: true, root: () async => root);
      final c = ProviderContainer(
        overrides: [
          defaultHostProvider.overrideWithValue(hostA),
          activeConnectionProvider.overrideWith((ref) => ref.watch(link)),
          remoteCacheScopeProvider.overrideWithValue('verified-a'),
          remoteDataCacheProvider.overrideWithValue(disk),
        ],
      );
      addTearDown(c.dispose);
      expect(await c.read(link.future), same(previous));
      reconnecting = true;
      c.invalidate(link);
      final loading = c.read(activeConnectionProvider);
      expect(loading.isLoading, isTrue);
      expect(loading.value, same(previous));
      final future = c.read(sessionImageProvider((_session, image)).future);
      await expectLater(future, throwsStateError);
      expect(peer.rpcCalls, isEmpty);
      await disk.clearSessionSnapshot('verified-a');
      expect(await disk.readAttachment('verified-a', '$_session/same-image', sessionId: _session), isNull);
    }, RealSyncHttp());
  });
}
