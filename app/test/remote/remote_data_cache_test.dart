import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/remote/cache/remote_data_cache.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

SessionSummary _session(String id, {int updatedAt = 1000}) => SessionSummary.fromJson({
  'sessionId': id,
  'updatedAt': updatedAt,
  'running': false,
  'blank': false,
  'agentAvailable': true,
  'cwd': '/work',
  'projections': {
    'asOfSeq': 1,
    'values': {'title': 'title $id'},
  },
});

SessionLogEvent _event(int seq) => SessionLogEvent.fromJson({
  'seq': seq,
  'time': 1700000000000 + seq,
  'type': 'session/title',
  'data': {'title': 'r$seq'},
});

void main() {
  late Directory root;

  RemoteDataCache build({bool enabled = true, int maxEvents = 400, int maxTranscriptBytes = 512 * 1024}) =>
      RemoteDataCache(
        enabled: enabled,
        root: () async => root,
        maxEvents: maxEvents,
        maxTranscriptBytes: maxTranscriptBytes,
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('remote-cache-test');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('the session list round-trips with its projections', () async {
    final cache = build();
    await cache.writeSessions('relay:a', [_session('s1', updatedAt: 7), _session('s2', updatedAt: 9)]);
    final rows = await cache.readSessions('relay:a');
    expect(rows!.map((s) => s.sessionId), ['s1', 's2']);
    expect(rows.first.title, 'title s1');
    expect(rows.last.updatedAt.millisecondsSinceEpoch, 9);
  });

  test('display persists an effective title independently of the raw baseline', () async {
    final row = _session('s').copyWith(projections: const SessionProjections(2, {'title': 'renamed'}));
    await build().writeSessions('a', [row]);
    expect((await build().readSessions('a'))!.single.title, 'renamed');
    expect(SessionSummary.fromJson(row.raw).title, 'title s');
  });

  test('the versioned session baseline round-trips independently of the display cap', () async {
    final cache = build();
    final snapshot = SessionListSnapshot(
      rows: [_session('s1', updatedAt: 7), _session('s2', updatedAt: 9)],
      revision: '11111111-1111-4111-8111-111111111111',
    );
    await cache.writeSessionSnapshot('relay:a', snapshot);
    final restored = await cache.readSessionSnapshot('relay:a');
    expect(restored!.revision, snapshot.revision);
    expect(restored.rows.map((s) => s.sessionId), ['s1', 's2']);
    expect(restored.rows.last.title, 'title s2');
    await cache.clearSessionSnapshot('relay:a');
    expect(await cache.readSessionSnapshot('relay:a'), isNull);
  });

  test('workspace views have independent caps and a batch replaces omitted scopes', () async {
    final cache = RemoteDataCache(enabled: true, root: () async => root, maxSessions: 1);
    final all = [_session('s'), _session('t')];
    final view = RemoteSessionView(sessions: all.reversed.toList(), workspaceVersion: 'version', label: 'work');
    await cache.writeSessionViews('a', all, {for (var i = 0; i < 33; i++) 'w$i': view});
    expect((await build().readSessions('a'))!.single.sessionId, 's');
    final cold = await build().readWorkspaceView('a', 'w31');
    expect(cold!.sessions.single.sessionId, 't');
    expect(cold.label, 'work');
    expect(cold.workspaceVersion, 'version');
    expect(await build().readWorkspaceView('a', 'w32'), isNull);
    await cache.writeSessionViews('a', [], {});
    expect(await build().readSessions('a'), isEmpty);
    expect(await build().readWorkspaceView('a', 'w31'), isNull);
  });

  test('one host never reads another host cache', () async {
    final cache = build();
    await cache.writeSessions('relay:a', [_session('s1')]);
    expect(await cache.readSessions('relay:b'), isNull);
  });

  test('unchanged display and sync snapshots do not replace disk files', () async {
    Future<void> publish() async {
      final cache = build();
      final rows = [_session('s')];
      await cache.writeSessions('a', rows);
      await cache.writeSessionSnapshot(
        'a',
        SessionListSnapshot(rows: rows, revision: '11111111-1111-4111-8111-111111111111'),
      );
    }

    await publish();
    final files = await root.list(recursive: true).where((f) => f is File).cast<File>().toList();
    expect(files, hasLength(2));
    final stamp = DateTime.utc(2001);
    for (final file in files) {
      await file.setLastModified(stamp);
    }
    await publish();
    for (final file in files) {
      expect((await file.lastModified()).toUtc(), stamp, reason: file.path);
    }
  });

  test('invalid new baseline invalidates the previous revision', () async {
    final cache = build();
    const revision = '11111111-1111-4111-8111-111111111111';
    for (final next in [
      SessionListSnapshot(rows: [_session('s')]),
      SessionListSnapshot(rows: [_session('s')], revision: 'garbage'),
      SessionListSnapshot(rows: [_session('s'), _session('s')], revision: revision),
      SessionListSnapshot(rows: [_session('')], revision: revision),
      SessionListSnapshot(
        rows: List.generate(RemoteDataCache.maxSessionSyncRows + 1, (i) => _session('$i')),
        revision: revision,
      ),
    ]) {
      await cache.writeSessionSnapshot('a', SessionListSnapshot(rows: [_session('old')], revision: revision));
      await cache.writeSessionSnapshot('a', next);
      expect(await build().readSessionSnapshot('a'), isNull);
      expect(await root.list(recursive: true).where((f) => f is File).isEmpty, isTrue);
    }
  });

  test('a transcript round-trips with its resume cursor and times', () async {
    final cache = build();
    await cache.writeTranscript('relay:a', 's1', [for (var seq = 1; seq <= 5; seq++) _event(seq)]);
    final tail = await cache.readTranscript('relay:a', 's1');
    expect(tail!.cursor, 5);
    expect(tail.events.map((e) => e.seq), [1, 2, 3, 4, 5]);
    expect(tail.events.first.time.millisecondsSinceEpoch, 1700000000001);
  });

  test('an ACK after a switch fences stale data across scopes and cold writers', () async {
    final cache = build();
    final changes = <String>[];
    final sub = cache.sessionViewChanges.listen(changes.add);
    addTearDown(sub.cancel);
    final rows = [_session('x'), _session('y')];
    final views = {'w': RemoteSessionView(sessions: rows, workspaceVersion: 'digest', label: '')};
    final baseline = SessionListSnapshot(rows: rows, revision: '11111111-1111-4111-8111-111111111111');
    final bytes = Uint8List.fromList([8]);
    Future<void> populate(RemoteDataCache store) async {
      await store.writeSessionViews('a', rows, views);
      await store.writeSessionSnapshot('a', baseline);
      await store.writeTranscript('a', 'x', [_event(1)]);
      await store.writeAttachment('a', 'image', bytes, sessionId: 'x');
    }

    await populate(cache);
    await cache.writeSessionViews('a', rows, views);
    expect(changes, ['a']);
    await cache.writeAttachment('a', 'image', bytes, sessionId: 'y');
    await cache.writeTranscript('b', 'x', [_event(2)]);
    final remove = cache.captureSessionRemoval('a');
    cache.revoke();
    final other = build();
    await Future.wait([remove('x'), populate(other)]);
    final cold = build();
    await cold.hydrate();
    expect(cold.cachedCursor('a', 'x'), isNull);
    expect((await cold.readSessions('a'))!.single.sessionId, 'y');
    expect((await cold.readWorkspaceView('a', 'w'))!.sessions.single.sessionId, 'y');
    expect(await cold.readSessionSnapshot('a'), isNull);
    expect(await cold.readTranscript('a', 'x'), isNull);
    expect(await cold.readAttachment('a', 'image', sessionId: 'x'), isNull);
    expect(await cold.readAttachment('a', 'image', sessionId: 'y'), [8]);
    expect((await cold.readTranscript('b', 'x'))!.cursor, 2);
    expect(changes, ['a', 'a']);
    final files = await root.list(recursive: true).where((f) => f is File).toList();
    expect(files.where((f) => f.path.endsWith('.bin')), hasLength(1));
    expect(files.where((f) => f.path.endsWith('.jsonl')), hasLength(1));
  });

  test('session removal is inert when disabled or fenced by clear', () async {
    final cache = build();
    final remove = cache.captureSessionRemoval('a');
    await cache.clear();
    await remove('x');
    await build(enabled: false).captureSessionRemoval('a')('x');
    expect(await root.exists(), isFalse);
  });

  test('a transcript keeps only its newest events', () async {
    final cache = build(maxEvents: 3);
    await cache.writeTranscript('relay:a', 's1', [for (var seq = 1; seq <= 5; seq++) _event(seq)]);
    final tail = await cache.readTranscript('relay:a', 's1');
    expect(tail!.events.map((e) => e.seq), [3, 4, 5]);
    expect(tail.cursor, 5);
  });

  test('a transcript also stays inside its byte budget', () async {
    final cache = build(maxTranscriptBytes: 200);
    await cache.writeTranscript('relay:a', 's1', [for (var seq = 1; seq <= 20; seq++) _event(seq)]);
    final tail = await cache.readTranscript('relay:a', 's1');
    expect(tail!.cursor, 20);
    expect(tail.events.length, lessThan(20));
    expect(tail.events.last.seq, 20);
  });

  test('the hot cache keeps a bounded contiguous suffix ending at the confirmed cursor', () async {
    final cache = build(maxEvents: 3, maxTranscriptBytes: 160);
    final lease = cache.openTranscript('a', 's');
    lease.stage([_event(1), _event(4), _event(5), _event(6), _event(7)], 6);
    expect(lease.readMemory()!.events.map((event) => event.seq), [5, 6]);
    expect(lease.readMemory()!.cursor, 6);
    lease.stage([_event(4), _event(6)], 7);
    expect(lease.readMemory()!.cursor, -1, reason: 'The actual base must reach the resume cursor');
    for (var i = 0; i < 12; i++) {
      final other = cache.openTranscript('a', '$i');
      other.stage([_event(1)], 1);
      other.close();
    }
    expect(lease.readMemory(), isNull, reason: 'The hot cache does not retain every conversation');
  });

  test('an acknowledged deletion invalidates warm readers and writers before disk cleanup', () async {
    final cache = build();
    final a = cache.openTranscript('a', 'same');
    final b = cache.openTranscript('b', 'same');
    a.stage([_event(1)], 1);
    b.stage([_event(2)], 2);
    await a.persist([_event(1)], 1);
    final remove = cache.captureSessionRemoval('a');
    final cleanup = remove('same');
    expect(a.readMemory(), isNull);
    expect(cache.openTranscript('a', 'same').enabled, isFalse);
    expect(b.readMemory()!.cursor, 2);
    await cleanup;
    expect(a.enabled, isFalse);
    a.stage([_event(3)], 3);
    await a.persist([_event(3)], 3);
    expect(cache.openTranscript('a', 'same').readMemory(), isNull);
    expect(await build().readTranscript('a', 'same'), isNull);
  });

  test('a suspended disk read cannot replace a newer staged tail', () async {
    await build().writeTranscript('a', 's', [_event(1)]);
    final started = Completer<void>();
    final release = Completer<void>();
    final cache = RemoteDataCache(
      enabled: true,
      root: () async {
        started.complete();
        await release.future;
        return root;
      },
    );
    final reader = cache.openTranscript('a', 's');
    final read = reader.read();
    await started.future;
    cache.openTranscript('a', 's').stage([_event(2)], 2);
    release.complete();
    expect((await read)!.cursor, 2);
    expect(reader.readMemory()!.cursor, 2);
  });

  test('clear discards the staged tail and refuses writes from its old lease', () async {
    final cache = build();
    final old = cache.openTranscript('a', 's');
    old.stage([_event(1)], 1);
    final cleared = build().clear();
    expect(old.readMemory(), isNull);
    expect(old.enabled, isFalse);
    old.stage([_event(2)], 2);
    await old.persist([_event(2)], 2);
    await cleared;
    expect(cache.openTranscript('a', 's').readMemory(), isNull);
    expect(await build().readTranscript('a', 's'), isNull);
  });

  test('only a matching negotiated history can seed an online resume', () async {
    final cache = build();
    await cache.writeTranscript('a', 's', [_event(1)]);
    final relayFull = cache.openTranscript('a', 's', mode: RemoteTranscriptMode.full);
    expect(await relayFull.read(), isNull, reason: 'The old file may have come from compact Relay history');
    final direct = cache.openTranscript('a', 's');
    expect((await direct.read())!.cursor, 1);

    final compact = cache.openTranscript('a', 's', mode: RemoteTranscriptMode.compact);
    compact.stage([_event(2)], 2);
    await compact.persist([_event(2)], 2);
    expect(compact.readMemory()!.cursor, 2);
    expect(direct.readMemory(), isNull);
    expect(await direct.read(), isNull);
    expect(await relayFull.read(), isNull);
    final cold = build();
    final offline = cold.openTranscript('a', 's', mode: RemoteTranscriptMode.offline);
    expect((await offline.read())!.cursor, 2, reason: 'Offline display is read-only and cannot send a cursor');
    expect((await cold.openTranscript('a', 's', mode: RemoteTranscriptMode.compact).read())!.cursor, 2);

    await relayFull.persist([_event(3)], 3);
    expect((await build().openTranscript('a', 's', mode: RemoteTranscriptMode.full).read())!.cursor, 3);
    expect((await build().openTranscript('a', 's').read())!.cursor, 3);
    await cache.captureSessionRemoval('a')('s');
    expect(await build().openTranscript('a', 's', mode: RemoteTranscriptMode.offline).read(), isNull);
  });

  test('a fresh instance resumes from the index before reading any transcript', () async {
    await build().writeTranscript('relay:a', 's1', [for (var seq = 1; seq <= 4; seq++) _event(seq)]);
    final fresh = build();
    // A follow asks this synchronously, so it must be there without a read.
    expect(fresh.cachedCursor('relay:a', 's1'), isNull);
    await fresh.hydrate();
    expect(fresh.cachedCursor('relay:a', 's1'), 4);
    expect(fresh.cachedCursor('relay:b', 's1'), isNull);
    await fresh.clear();
    expect(fresh.cachedCursor('relay:a', 's1'), isNull);
  });

  test('a new scope updates only its own cursor, and an unchanged tail leaves both files alone', () async {
    await build().writeTranscript('a', 'same', [_event(1)], compactHistory: false);
    await build().writeTranscript('b', 'same', [_event(2)], compactHistory: false);
    final cold = build();
    await cold.hydrate();
    expect(cold.cachedCursor('a', 'same'), 1);
    expect(cold.cachedCursor('b', 'same'), 2);
    final files = await root.list(recursive: true).where((f) => f is File).cast<File>().toList();
    final stamp = DateTime.utc(2001);
    for (final file in files) {
      await file.setLastModified(stamp);
    }
    await build().writeTranscript('a', 'same', [_event(1)], compactHistory: false);
    for (final file in files) {
      expect((await file.lastModified()).toUtc(), stamp, reason: file.path);
    }
    await build().writeTranscript('a', 'same', const []);
    final afterReset = build();
    await afterReset.hydrate();
    expect(afterReset.cachedCursor('a', 'same'), isNull);
    expect(afterReset.cachedCursor('b', 'same'), 2);
  });

  test('attachment bytes round-trip and clear() empties the cache', () async {
    final cache = build();
    await cache.writeAttachment('relay:a', 's1/img1', Uint8List.fromList([1, 2, 3, 250]));
    expect(await cache.readAttachment('relay:a', 's1/img1'), [1, 2, 3, 250]);
    await cache.clear();
    expect(await cache.readAttachment('relay:a', 's1/img1'), isNull);
    expect(await cache.readSessions('relay:a'), isNull);
  });

  test('clear fences a suspended write and late callbacks using the old store', () async {
    final blocked = Completer<void>();
    final release = Completer<void>();
    var first = true;
    final cache = RemoteDataCache(
      enabled: true,
      root: () async {
        if (first) {
          first = false;
          blocked.complete();
          await release.future;
        }
        return root;
      },
    );
    final write = cache.writeTranscript('relay:a', 's', [_event(1)]);
    await blocked.future;
    final cleared = cache.clear();
    release.complete();
    await Future.wait([write, cleared]);
    await cache.writeAttachment('relay:a', 'late', Uint8List.fromList([42]));
    final fresh = build();
    expect(await fresh.readAttachment('relay:a', 'late'), isNull);
    expect(await fresh.readTranscript('relay:a', 's'), isNull);
  });

  test('a damaged local prefix cannot advertise a cursor past missing events', () async {
    final cache = build();
    await cache.writeTranscript('relay:a', 's', [_event(4), _event(6)]);
    expect(await cache.readTranscript('relay:a', 's'), isNull);
  });

  test('an authoritative empty history invalidates the previous disk tail', () async {
    final cache = build();
    await cache.writeTranscript('relay:a', 'reset', [_event(1), _event(2)]);
    await cache.writeTranscript('relay:a', 'reset', const []);
    expect(await build().readTranscript('relay:a', 'reset'), isNull);
    final fresh = build();
    await fresh.hydrate();
    expect(fresh.cachedCursor('relay:a', 'reset'), isNull);
  });

  test('reenabling after clear preserves the new generation but refuses stale writes', () async {
    final old = build();
    await old.writeAttachment('relay:a', 'x', Uint8List.fromList([5]));
    final removed = old.clear();
    final fresh = build();
    await fresh.writeAttachment('relay:a', 'x', Uint8List.fromList([8]));
    await removed;
    await old.writeAttachment('relay:a', 'x', Uint8List.fromList([99]));
    expect(await fresh.readAttachment('relay:a', 'x'), [8]);
  });

  test('a failed clear is reported and does not poison later writes', () async {
    final failing = RemoteDataCache(enabled: true, root: () async => throw const FileSystemException('unavailable'));
    await expectLater(failing.clear(), throwsA(isA<FileSystemException>()));
    final cache = build();
    await cache.writeSessions('relay:a', [_session('s')]);
    expect((await cache.readSessions('relay:a'))!.single.sessionId, 's');
  });

  test('a disabled cache writes and reads nothing', () async {
    final cache = build(enabled: false);
    await cache.writeSessions('relay:a', [_session('s1')]);
    await cache.writeTranscript('relay:a', 's1', [_event(1)]);
    await cache.writeAttachment('relay:a', 's1/img1', Uint8List.fromList([1]));
    expect(await cache.readSessions('relay:a'), isNull);
    expect(await cache.readTranscript('relay:a', 's1'), isNull);
    expect(await cache.readAttachment('relay:a', 's1/img1'), isNull);
    expect(await root.list().toList(), isEmpty);
  });
}
