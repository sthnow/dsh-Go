import 'dart:async';
import 'dart:io';

import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../packages/dsh_client/test/support/fake_dsh.dart';
import '../chat/support/session_sync_host.dart';

const _a = HostRef.computer('cache-a');
const _b = HostRef.computer('cache-b');
const _session = 'same-session';
final _chat = chatProvider(_session);

ReadListIdentity _identity(HostRef host) => ReadListIdentity.of(['test-verified', host.id]);

Map<String, Object?> _message(int seq, String text) => {
  'type': 'event',
  'event': {'seq': seq, 'time': 1792700000000 + seq, 'type': 'user/message', 'data': syncItem(text)},
};

Iterable<String> _texts(ChatState state) => state.items.whereType<UserChatItem>().map((item) => item.text);

class _Peer {
  _Peer(this.host, this.client);

  final FakeDsh host;
  final DshClient client;
  final follows = <({FakeMuxSocket socket, String id, Map<String, Object?> request})>[];

  static Future<_Peer> start() async {
    final host = await FakeDsh.start();
    final connection = DshConnection(host.baseUri);
    await connection.login(FakeDsh.token);
    final client = DshClient(connection);
    final peer = _Peer(host, client);
    host.onOpen = (socket, id, endpoint, payload) {
      if (endpoint == 'session/follow') peer.follows.add((socket: socket, id: id, request: payload));
    };
    await client.mux.ready();
    return peer;
  }

  int? get sinceSeq => ((follows.last.request['args'] as Map)['request'] as Map)['sinceSeq'] as int?;

  void snapshot(int cursor, List<Map<String, Object?>> records) {
    final follow = follows.last;
    follow.socket.item(follow.id, {
      'type': 'snapshot',
      'header': {...syncSnapshot(1)['header']! as Map, 'id': _session},
      'cursor': cursor,
      'records': records,
      'hasMore': false,
      'assistantStream': {'revision': 0},
    });
  }

  Future<void> close() async {
    await client.close();
    await host.close();
  }
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('A → B → A resumes the confirmed A tail even when its queued disk write is revoked', () {
    return HttpOverrides.runWithHttpOverrides(() async {
      final root = await Directory.systemTemp.createTemp('remote-transcript-reopen-');
      final a = await _Peer.start();
      final b = await _Peer.start();
      final disk = RemoteDataCache(enabled: true, root: () async => Directory('${root.path}/remote-cache'));
      final scopeA = RemoteDataCache.scopedKey(_a, _identity(_a));
      await disk.writeTranscript(scopeA, _session, [
        SessionLogEvent.fromJson(_message(1, 'A on disk')['event']),
      ], compactHistory: false);

      // Only the path lookup for writes is held. Reads still see the old file.
      final held = Completer<void>();
      final release = Completer<void>();
      var holdNextPath = false;
      messenger.setMockMethodCallHandler(paths, (call) async {
        expect(call.method, 'getApplicationSupportDirectory');
        if (holdNextPath) {
          holdNextPath = false;
          held.complete();
          await release.future;
        }
        return root.path;
      });

      final container = ProviderContainer(
        overrides: [
          // The production cache/provider and selector run unmodified; supply the
          // verified identity and loopback transport at their respective inputs.
          remoteDiskIdentityProvider.overrideWith((ref) => _identity(ref.watch(activeHostProvider))),
          readListIdentityProvider.overrideWith((ref) => _identity(ref.watch(activeHostProvider))),
          activeConnectionProvider.overrideWith((ref) {
            final host = ref.watch(activeHostProvider);
            final peer = host == _a ? a : b;
            return AsyncData(HostConnection(client: peer.client, isLocal: false, kind: host.kind, hostId: host.id));
          }),
        ],
      );
      ChatState state() => container.read(_chat);
      void select(HostRef host) => container.read(activeHostProvider.notifier).select(host);

      try {
        select(_a);
        await waitSync(() => container.read(settingsProvider).loaded, 'settings loaded');
        expect(container.read(remoteCacheScopeProvider), scopeA);
        final old = container.read(remoteDataCacheProvider);
        expect(old.enabled, isTrue);
        expect((await disk.readTranscript(scopeA, _session))?.cursor, 1);
        expect((await old.readTranscript(scopeA, _session))?.cursor, 1);
        var screen = container.listen(_chat, (_, _) {});
        await waitSync(() => a.follows.length == 1, 'A follow with the initial disk tail');
        expect(a.sinceSeq, 1);
        holdNextPath = true;
        a.snapshot(2, [_message(2, 'A only in this process')]);
        await waitSync(() => state().controlReady, 'confirmed A snapshot');
        await held.future.timeout(const Duration(seconds: 4));
        expect(_texts(state()), ['A on disk', 'A only in this process']);
        container.read(_chat.notifier).setAutoApprove(true);

        select(_b);
        await waitSync(() => b.follows.length == 1, 'B follow');
        expect(old.enabled, isFalse, reason: 'The retired disk generation is still revoked');
        expect(await old.readTranscript(scopeA, _session), isNull);
        expect((await disk.readTranscript(scopeA, _session))!.cursor, 1, reason: 'A has not written cursor 2');
        expect(b.sinceSeq, isNull);
        expect(_texts(state()), isEmpty);
        b.snapshot(3, [_message(3, 'only B')]);
        await waitSync(() => state().controlReady, 'confirmed B snapshot');
        expect(_texts(state()), ['only B']);

        select(_a);
        await waitSync(() => a.follows.length == 2, 'returning A follow');
        expect(a.sinceSeq, 2, reason: 'A must resume after the newest confirmed tail, not the old disk file');
        expect(_texts(state()), ['A on disk', 'A only in this process']);
        expect(state().autoApprove, isFalse);
        expect(state().approvals, isEmpty);
        expect(state().controlReady, isFalse);
        a.snapshot(2, []);
        await waitSync(() => state().controlReady, 'empty A delta applied');
        expect(_texts(state()), ['A on disk', 'A only in this process']);

        // Exercise a fresh controller, not the ordinary one-minute keepAlive.
        for (var follow = 3; follow <= 4; follow++) {
          screen.close();
          container.invalidate(_chat);
          await container.pump();
          expect(container.exists(_chat), isFalse);
          screen = container.listen(_chat, (_, _) {});
          expect(_texts(state()), ['A on disk', 'A only in this process']);
          await waitSync(() => a.follows.length == follow, 'A chat reopens from the staged tail');
          expect(a.sinceSeq, 2);
          a.snapshot(2, []);
          await waitSync(() => state().controlReady, 'empty A delta on reopen');
          expect(_texts(state()), ['A on disk', 'A only in this process']);
        }
      } finally {
        release.complete();
        container.dispose();
        // A no-op queue barrier waits for all writes scheduled by the fixture.
        await disk.clearSessionSnapshot(scopeA);
        messenger.setMockMethodCallHandler(paths, null);
        await a.close();
        await b.close();
        await root.delete(recursive: true);
      }
    }, RealSyncHttp());
  });
}
