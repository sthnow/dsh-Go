import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

import 'support/fake_dsh.dart';
import 'support/history_fill_harness.dart' show historyFrame, historySnapshot;

/// A watch opened with [WatchOptions.sinceSeq] merges into what the caller
/// already has instead of replacing it: that is what lets the app resume a
/// transcript it read back from disk.
class _Opened {
  _Opened(this.host, this.client, this.sub, this.snapshots, this.requests, this.followRequests, this.errors);

  final FakeDsh host;
  final DshClient client;
  final StreamSubscription<DshEvent> sub;
  final List<SessionSnapshotEvent> snapshots;
  final List<Map<String, Object?>> requests;
  final List<Map<String, Object?>> followRequests;
  final List<Object> errors;

  Future<void> close() async {
    await sub.cancel();
    await client.close();
    await host.close();
  }
}

SessionLogEvent _event(int seq) => SessionLogEvent.fromJson(historyFrame(seq)['event']);

Future<_Opened> _open({
  required int cursor,
  required List<Map<String, Object?>> records,
  int? sinceSeq,
  bool includeSyncEvents = false,
  Map<int, List<Map<String, Object?>>> pages = const {},
  bool pageHasMore = false,
}) async {
  final host = await FakeDsh.start();
  final connection = DshConnection(host.baseUri);
  await connection.login(FakeDsh.token);
  final client = DshClient(connection);
  final requests = <Map<String, Object?>>[];
  final followRequests = <Map<String, Object?>>[];
  final snapshots = <SessionSnapshotEvent>[];
  final errors = <Object>[];
  final first = Completer<SessionSnapshotEvent>();
  host.handlers['session/page'] = (args) {
    final request = Map<String, Object?>.from(args['request']! as Map);
    requests.add(request);
    return {
      'ok': true,
      'value': {'records': pages[request['beforeSeq']! as int] ?? const <Map<String, Object?>>[], 'hasMore': pageHasMore},
    };
  };
  host.onOpen = (socket, id, endpoint, payload) {
    if (endpoint != 'session/follow') return;
    followRequests.add(Map<String, Object?>.from((payload['args']! as Map)['request']! as Map));
    socket.item(id, historySnapshot(cursor, records));
  };
  final sub = client
      .watch(
        's',
        options: WatchOptions(sinceSeq: sinceSeq, includeSyncEvents: includeSyncEvents, includeHostEvents: false),
      )
      .listen(
        (event) {
          if (event is! SessionSnapshotEvent) return;
          snapshots.add(event);
          if (!first.isCompleted) first.complete(event);
        },
        onError: errors.add,
      );
  try {
    await Future.any<Object?>([
      first.future,
      Future<SessionSnapshotEvent>.delayed(
        const Duration(seconds: 20),
        () => throw TimeoutException('no snapshot'),
      ),
    ]);
  } on Object {
    await sub.cancel();
    await client.close();
    await host.close();
    rethrow;
  }
  return _Opened(host, client, sub, snapshots, requests, followRequests, errors);
}

// Drop the actual loopback WebSocket under a single watch. Recreating the
// watch here would test disk resume instead of the mux generation transition.
Future<void> _reconnect({
  required WatchOptions options,
  required Map<String, Object?> next,
  required void Function(List<Map<String, Object?>> requests, SessionSnapshotEvent first, SessionSnapshotEvent second) check,
  int? liveSeq,
}) async {
  final host = await FakeDsh.start();
  addTearDown(host.close);
  final client = await DshClient.connect(baseUri: host.baseUri, token: FakeDsh.token);
  addTearDown(client.close);
  final requests = <Map<String, Object?>>[];
  host.onOpen = (socket, id, endpoint, payload) {
    if (endpoint != 'session/follow') return;
    requests.add(Map<String, Object?>.from((payload['args']! as Map)['request']! as Map));
    socket.item(id, requests.length == 1 ? historySnapshot(4, [for (var i = 1; i <= 4; i++) historyFrame(i)]) : next);
    if (requests.length == 1 && liveSeq != null) socket.item(id, historyFrame(liveSeq));
  };
  final snapshots = StreamIterator(
    client.watch('s', options: options).where((e) => e is SessionSnapshotEvent || e is SessionLogEvent),
  );
  addTearDown(snapshots.cancel);
  Future<SessionSnapshotEvent> receive() async {
    expect(await snapshots.moveNext().timeout(const Duration(seconds: 10)), isTrue);
    return snapshots.current as SessionSnapshotEvent;
  }

  final first = await receive();
  if (liveSeq != null) {
    expect(await snapshots.moveNext().timeout(const Duration(seconds: 10)), isTrue);
    expect((snapshots.current as SessionLogEvent).seq, liveSeq);
  }
  await host.sockets.single.ws.close();
  final second = await receive();
  expect(requests, hasLength(2));
  check(requests, first, second);
}

void main() {
  test('rollback on the second follow replaces an already resumed transcript', () async {
    await _reconnect(
      options: const WatchOptions(sinceSeq: 2, includeSyncEvents: true, includeHostEvents: false),
      next: historySnapshot(2, [historyFrame(1), historyFrame(2)]),
      check: (requests, first, second) {
        final transcript = ChatTranscript()..seedTail([_event(1), _event(2)]);
        transcript.apply(first);
        expect(transcript.cursor, 4);
        expect(requests.map((r) => r['sinceSeq']), [2, 4]);
        transcript.apply(second);
        expect(transcript.events.map((e) => e.seq), [1, 2]);
        expect(second.isResync, isFalse);
        expect(transcript.cursor, 2);
      },
    );
  });

  test('a cold first open opts into later resume with an empty delta', () async {
    await _reconnect(
      options: const WatchOptions(resumeHistory: true, includeSyncEvents: true, includeHostEvents: false),
      next: {...historySnapshot(4, []), 'resumedFromSeq': 4},
      check: (requests, first, second) {
        expect(requests.first, isNot(contains('sinceSeq')));
        expect(first.isResync, isFalse);
        expect(requests.last['sinceSeq'], 4);
        final transcript = ChatTranscript()..apply(first)..apply(second);
        expect(transcript.events.map((e) => e.seq), [1, 2, 3, 4]);
        expect(second.isResync, isTrue);
        expect(second.events, isEmpty);
      },
    );
  });

  test('a new conversation with no records is a valid baseline, including after rollback', () async {
    await _reconnect(
      options: const WatchOptions(resumeHistory: true, includeHostEvents: false),
      next: historySnapshot(0, []),
      check: (requests, first, second) {
        final transcript = ChatTranscript()..apply(first)..apply(second);
        expect(second.isResync, isFalse);
        expect(transcript.events, isEmpty);
        expect(transcript.cursor, 0);
      },
    );
  });

  test('zero is not a seeded transcript', () async {
    final opened = await _open(cursor: 3, records: [historyFrame(1), historyFrame(2), historyFrame(3)], sinceSeq: 0);
    try {
      expect(opened.followRequests.single, isNot(contains('sinceSeq')));
      expect(opened.snapshots.single.isResync, isFalse);
    } finally {
      await opened.close();
    }
  });

  test('an opted-in reconnect uses the newest live log sequence, not the snapshot cursor', () async {
    await _reconnect(
      options: const WatchOptions(resumeHistory: true, includeHostEvents: false),
      liveSeq: 5,
      next: {...historySnapshot(6, [historyFrame(6)]), 'resumedFromSeq': 5},
      check: (requests, first, second) {
        expect(requests.map((r) => r['sinceSeq']), [null, 5]);
        expect(second.isResync, isTrue);
        expect(second.events.map((e) => e.seq), [6]);
      },
    );
  });

  test('default watch keeps the legacy request on reconnect', () async {
    await _reconnect(
      options: const WatchOptions(includeHostEvents: false),
      next: historySnapshot(5, [historyFrame(4), historyFrame(5)]),
      check: (requests, first, second) {
        expect(requests.every((r) => !r.containsKey('sinceSeq')), isTrue);
        expect(second.isResync, isTrue);
        expect(second.cursor, 5);
      },
    );
  });

  test('same cursor keeps disk history without a page or a repeated record', () async {
    final opened = await _open(cursor: 6, records: [], sinceSeq: 6);
    try {
      final transcript = ChatTranscript()..seedTail([_event(5), _event(6)]);
      final snapshot = opened.snapshots.single;
      expect(snapshot.events, isEmpty);
      expect(opened.requests, isEmpty);
      transcript.apply(snapshot);
      expect(transcript.events.map((e) => e.seq), [5, 6]);
      expect(transcript.hasMoreHistory, isTrue);
    } finally {
      await opened.close();
    }
  });

  test('a first visit omits the cursor for unmodified Hosts', () async {
    final opened = await _open(cursor: 3, records: [historyFrame(3)]);
    try {
      expect(opened.followRequests.single, isNot(contains('sinceSeq')));
      expect(opened.snapshots.single.isResync, isFalse);
    } finally {
      await opened.close();
    }
  });

  test('a contiguous snapshot resyncs from the cached cursor without a page', () async {
    final opened = await _open(cursor: 8, records: [historyFrame(7), historyFrame(8)], sinceSeq: 6);
    try {
      final snapshot = opened.snapshots.single;
      expect(snapshot.isResync, isTrue);
      expect(snapshot.cursor, 8);
      expect(snapshot.events.map((e) => e.seq), [7, 8]);
      expect(opened.followRequests.single['sinceSeq'], 6);
      expect(opened.requests, isEmpty);
    } finally {
      await opened.close();
    }
    expect(opened.errors, isEmpty);
  });

  test('the gap between the cached cursor and the snapshot is filled, not replaced', () async {
    final opened = await _open(
      cursor: 10,
      records: [historyFrame(10)],
      sinceSeq: 6,
      pages: {
        10: [historyFrame(7), historyFrame(8), historyFrame(9)],
      },
    );
    try {
      final snapshot = opened.snapshots.single;
      expect(snapshot.isResync, isTrue);
      expect(snapshot.events.map((e) => e.seq), [7, 8, 9, 10]);
      expect(opened.requests.single['beforeSeq'], 10);
      expect(opened.requests.single['throughSeq'], 10);
    } finally {
      await opened.close();
    }
    expect(opened.errors, isEmpty);
  });

  test('a cached cursor older than history retention resyncs without the partial fill', () async {
    final opened = await _open(
      cursor: 10,
      records: [historyFrame(10)],
      sinceSeq: 6,
      pages: {
        10: [historyFrame(8), historyFrame(9)],
      },
    );
    try {
      final snapshot = opened.snapshots.single;
      expect(snapshot.isResync, isFalse);
      expect(snapshot.events.map((e) => e.seq), [10]);
      expect(opened.requests, hasLength(1));
    } finally {
      await opened.close();
    }
    expect(opened.errors, isEmpty);
  });

  for (final includeSyncEvents in [false, true]) {
    test('pagination with an internal hole cannot merge cached history (sync: $includeSyncEvents)', () async {
      final opened = await _open(
        cursor: 10,
        records: [historyFrame(10)],
        sinceSeq: 6,
        includeSyncEvents: includeSyncEvents,
        pageHasMore: true,
        pages: {
          10: [historyFrame(7), historyFrame(9)],
        },
      );
      try {
        final snapshot = opened.snapshots.single;
        final transcript = ChatTranscript()..seedTail([_event(5), _event(6)])..apply(snapshot);
        expect(snapshot.isResync, isFalse);
        expect(transcript.events.map((e) => e.seq), [10]);
        expect(opened.requests.map((r) => r['beforeSeq']), [10]);
        expect(opened.followRequests, hasLength(1));
      } finally {
        await opened.close();
      }
      expect(opened.errors, isEmpty);
    });
  }

  for (final recovers in [true, false]) {
    test('an internal snapshot gap forces a cursorless baseline (recovers: $recovers)', () async {
      final host = await FakeDsh.start();
      addTearDown(host.close);
      final client = await DshClient.connect(
        baseUri: host.baseUri,
        token: FakeDsh.token,
        muxOptions: const MuxOptions(retryCaps: [Duration(milliseconds: 10)]),
      );
      addTearDown(client.close);
      final requestedCursors = <Object?>[];
      host.onOpen = (socket, id, endpoint, payload) {
        if (endpoint != 'session/follow') return;
        requestedCursors.add(((payload['args']! as Map)['request']! as Map)['sinceSeq']);
        final records = requestedCursors.length == 1 || !recovers
            ? [historyFrame(7), historyFrame(9)]
            : [historyFrame(7), historyFrame(8), historyFrame(9)];
        socket.item(id, historySnapshot(9, records));
      };
      final first = client
          .watch('s', options: const WatchOptions(sinceSeq: 6, includeHostEvents: false, includeSyncEvents: true))
          .where((event) => event is SessionSnapshotEvent)
          .first
          .timeout(const Duration(seconds: 10));
      if (recovers) {
        final snapshot = await first as SessionSnapshotEvent;
        final transcript = ChatTranscript()..seedTail([_event(5), _event(6)])..apply(snapshot);
        expect(snapshot.isResync, isFalse);
        expect(transcript.events.map((e) => e.seq), [7, 8, 9]);
        expect(requestedCursors, [6, null]);
      } else {
        await expectLater(first, throwsA(isA<DshProtocolException>()));
        expect(requestedCursors, [6, null, null, null, null, null]);
      }
    });
  }

  test('a replaced Host log drops the cached cursor instead of merging', () async {
    final opened = await _open(
      cursor: 3,
      records: [for (var seq = 1; seq <= 3; seq++) historyFrame(seq)],
      sinceSeq: 9,
    );
    try {
      final snapshot = opened.snapshots.single;
      expect(snapshot.isResync, isFalse);
      expect(snapshot.events.map((e) => e.seq), [1, 2, 3]);
      expect(opened.requests, isEmpty);
    } finally {
      await opened.close();
    }
    expect(opened.errors, isEmpty);
  });

  test('a seeded transcript keeps its cached tail across the resync snapshot', () async {
    final opened = await _open(cursor: 8, records: [historyFrame(7), historyFrame(8)], sinceSeq: 6);
    try {
      final transcript = ChatTranscript()..seedTail([for (var seq = 1; seq <= 6; seq++) _event(seq)]);
      transcript.apply(opened.snapshots.single);
      expect(transcript.events.map((e) => e.seq), [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(transcript.cursor, 8);
    } finally {
      await opened.close();
    }
  });
}
