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

SessionLogEvent _event(int seq) =>
    SessionLogEvent.fromJson({'seq': seq, 'time': 1700000000000 + seq, 'type': 'session/title', 'data': {'title': 'r$seq'}});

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

  test('one host never reads another host cache', () async {
    final cache = build();
    await cache.writeSessions('relay:a', [_session('s1')]);
    expect(await cache.readSessions('relay:b'), isNull);
  });

  test('a transcript round-trips with its resume cursor and times', () async {
    final cache = build();
    await cache.writeTranscript('relay:a', 's1', [for (var seq = 1; seq <= 5; seq++) _event(seq)]);
    final tail = await cache.readTranscript('relay:a', 's1');
    expect(tail!.cursor, 5);
    expect(tail.events.map((e) => e.seq), [1, 2, 3, 4, 5]);
    expect(tail.events.first.time.millisecondsSinceEpoch, 1700000000001);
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
    final cache = RemoteDataCache(enabled: true, root: () async {
      if (first) {
        first = false;
        blocked.complete();
        await release.future;
      }
      return root;
    });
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
