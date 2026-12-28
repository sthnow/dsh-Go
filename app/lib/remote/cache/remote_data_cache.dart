import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../state/hosts_state.dart';
import '../../state/read_list_identity.dart';
import '../../state/settings_state.dart';

/// On-disk copy of one Host's display data: the session list, each transcript
/// tail and cached attachment bytes.
///
/// Everything here is a *display* cache: it makes the first frame warm and lets
/// a follow resume from the last cached sequence instead of replacing the log.
/// The Host always stays authoritative — a read miss or a stale entry only costs
/// one round trip, never correctness. Nothing secret (credentials, headers) is
/// written; keys are digests so ids never appear on disk.
class RemoteDataCache {
  /// Cache key for one Host selection; the name shown in the UI is not part
  /// of it, so renaming a Host keeps its cache.
  static String hostKey(HostRef host) => '${host.kind.name}:${host.id}';
  static String scopedKey(HostRef host, ReadListIdentity identity) => 'v2:${hostKey(host)}:${identity.digest}';

  RemoteDataCache({
    required bool enabled,
    Future<Directory> Function()? root,
    this.maxSessions = 200,
    this.maxEvents = 400,
    this.maxTranscriptBytes = 512 * 1024,
    this.maxAttachmentBytes = 8 * 1024 * 1024,
  }) : _enabled = enabled, _root = root ?? _supportRoot;

  /// The "本地保存远程数据" preference. Disabled means every method is a no-op.
  bool get enabled => _enabled && !_revoked;
  final bool _enabled;
  bool _revoked = false;
  void revoke() => _revoked = true;

  // Keep all generations in this isolate behind the same deletion barrier.
  // A queued callback must still own its store when its turn arrives.
  static Future<void> _pending = Future<void>.value();
  Future<void> _write(Future<void> Function() action) {
    if (!enabled) return Future<void>.value();
    return _pending = _pending.then((_) async {
      if (!enabled) return;
      try {
        await action();
      } on Object {
        // Cache misses cost a new snapshot, not an interrupted chat.
      }
    });
  }

  final Future<Directory> Function() _root;

  /// Rows kept in the cached list (most recent first).
  final int maxSessions;

  /// Events kept in a cached transcript tail.
  final int maxEvents;
  final int maxTranscriptBytes;
  final int maxAttachmentBytes;

  static Future<Directory> _supportRoot() async =>
      Directory('${(await getApplicationSupportDirectory()).path}/remote-cache');

  static String _digest(String value) => sha256.convert(utf8.encode(value)).toString().substring(0, 32);

  /// Where a follow can resume one transcript, keyed by digests only.
  final Map<String, int> _cursors = {};
  bool _hydrated = false;

  static String _cursorKey(String hostKey, String sessionId) =>
      '${_digest(hostKey)}/${_digest(sessionId)}';

  /// The last cached sequence of one transcript, without touching the disk.
  ///
  /// A follow asks this before it opens: a hit resumes from there, and a miss
  /// (a cold index, or a transcript never cached) costs exactly one full read.
  int? cachedCursor(String hostKey, String sessionId) {
    if (!enabled) return null;
    return _cursors[_cursorKey(hostKey, sessionId)];
  }

  /// Loads the cursor index once. It is a few hundred bytes, so a follow that
  /// opens later in the run resumes synchronously instead of waiting for it.
  Future<void> hydrate() async {
    if (!enabled || _hydrated) return;
    _hydrated = true;
    final base = await _base();
    if (!enabled || base == null) return;
    try {
      final file = File('${base.path}/index.json');
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is String && value is int) _cursors[key] = value;
      }
    } on Object {
      // A missing index only costs one full follow.
    }
  }

  Future<Directory?> _base() async {
    if (!enabled) return null;
    try {
      final root = await _root();
      return enabled ? root : null;
    } on Object {
      return null;
    }
  }

  Future<void> _writeIndex() async {
    final base = await _base();
    if (!enabled || base == null) return;
    try {
      await base.create(recursive: true);
      await _replace('${base.path}/index.json', utf8.encode(jsonEncode(_cursors)));
    } on Object {
      // Best effort: the transcript files still carry their own sequences.
    }
  }

  Future<Directory?> _dir(String hostKey, {bool create = true}) async {
    final base = await _base();
    if (base == null || !enabled) return null;
    try {
      final dir = Directory('${base.path}/hosts/${_digest(hostKey)}');
      if (!create) return dir;
      return await dir.create(recursive: true);
    } on Object {
      // A cache that cannot be written is simply absent.
      return null;
    }
  }

  /// Replaces [path] in one rename, so a kill mid-write cannot leave a
  /// truncated cache behind.
  Future<void> _replace(String path, List<int> bytes) async {
    if (!enabled) return;
    final temp = File('$path.tmp');
    await temp.writeAsBytes(bytes, flush: false);
    await temp.rename(path);
  }

  Future<List<SessionSummary>?> readSessions(String hostKey) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/sessions.json');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      final rows = decoded is Map ? decoded['sessions'] : null;
      if (!enabled || rows is! List) return null;
      return [for (final row in rows) SessionSummary.fromJson(row)];
    } on Object {
      return null;
    }
  }

  Future<void> writeSessions(String hostKey, List<SessionSummary> sessions) => _write(() async {
    final dir = await _dir(hostKey);
    if (dir == null) return;
    try {
      final rows = sessions.take(maxSessions).map((session) => session.raw).toList(growable: false);
      await _replace('${dir.path}/sessions.json', utf8.encode(jsonEncode({'version': 1, 'sessions': rows})));
    } on Object {
      // Best effort.
    }
  });

  /// The cached tail of one transcript, oldest first, with the sequence a
  /// follow can resume from.
  Future<({List<SessionLogEvent> events, int cursor})?> readTranscript(String hostKey, String sessionId) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/${_digest(sessionId)}.jsonl');
      if (!await file.exists()) return null;
      final events = <SessionLogEvent>[];
      for (final line in const LineSplitter().convert(await file.readAsString())) {
        if (line.isEmpty) continue;
        final event = SessionLogEvent.fromJson(jsonDecode(line));
        if (event.seq < 0 || (events.isNotEmpty && event.seq != events.last.seq + 1)) return null;
        events.add(event);
      }
      if (!enabled || events.isEmpty) return null;
      _cursors[_cursorKey(hostKey, sessionId)] = events.last.seq;
      return (events: events, cursor: events.last.seq);
    } on Object {
      return null;
    }
  }

  Future<void> writeTranscript(String hostKey, String sessionId, Iterable<SessionLogEvent> events) {
    if (!enabled) return Future<void>.value();
    // A transcript may include years of older pages. Snapshot only the bounded tail.
    final tail = events.length > maxEvents ? events.skip(events.length - maxEvents).toList() : events.toList();
    if (tail.isEmpty) {
      // A rollback to an empty log must not replay its old tail on cold start.
      return _write(() async {
        final dir = await _dir(hostKey, create: false);
        if (dir == null || !enabled) return;
        final file = File('${dir.path}/${_digest(sessionId)}.jsonl');
        if (await file.exists()) await file.delete();
        _cursors.remove(_cursorKey(hostKey, sessionId));
        await _writeIndex();
      });
    }
    return _write(() async {
      final dir = await _dir(hostKey);
      if (dir == null) return;
      try {
        final lines = [
          for (final event in tail)
            jsonEncode({
              'seq': event.seq,
              'time': event.time.millisecondsSinceEpoch,
              'type': event.type,
              'data': event.data,
            }),
        ];
        // Keep the newest lines inside the byte budget.
        var bytes = lines.fold<int>(0, (sum, line) => sum + utf8.encode(line).length + 1);
        var first = 0;
        while (bytes > maxTranscriptBytes && first < lines.length - 1) {
          bytes -= utf8.encode(lines[first]).length + 1;
          first++;
        }
        await _replace('${dir.path}/${_digest(sessionId)}.jsonl', utf8.encode('${lines.sublist(first).join('\n')}\n'));
        if (!enabled) return;
        _cursors[_cursorKey(hostKey, sessionId)] = tail.last.seq;
        await _writeIndex();
      } on Object {
        // Best effort.
      }
    });
  }

  Future<Uint8List?> readAttachment(String hostKey, String attachmentId) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/${_digest(attachmentId)}.bin');
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return enabled ? bytes : null;
    } on Object {
      return null;
    }
  }

  Future<void> writeAttachment(String hostKey, String attachmentId, Uint8List bytes) => _write(() async {
    if (bytes.length > maxAttachmentBytes) return;
    final dir = await _dir(hostKey);
    if (dir == null) return;
    try {
      await _replace('${dir.path}/${_digest(attachmentId)}.bin', bytes);
    } on Object {
      // Best effort.
    }
  });

  /// Drops every cached Host (turning the preference off).
  Future<void> clear() {
    revoke();
    _cursors.clear();
    final removal = _pending.then((_) async {
      final dir = await _root();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    // Propagate a real deletion failure to the caller without poisoning the queue.
    _pending = removal.catchError((Object _) {});
    return removal;
  }
}

/// A selection id is editable; disk and UI must follow the same verified identity.
/// Unknown identities cannot fall back to the old id-only paths.
final remoteCacheScopeProvider = Provider<String>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isLocal || host.isThisComputer) return '';
  final identity = ref.watch(readListIdentityProvider);
  return identity == null ? '' : RemoteDataCache.scopedKey(host, identity);
});

final remoteDataCacheProvider = Provider<RemoteDataCache>((ref) {
  final enabled = ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData));
  final scope = ref.watch(remoteCacheScopeProvider);
  final cache = RemoteDataCache(enabled: enabled && scope.isNotEmpty);
  ref.onDispose(cache.revoke);
  return cache;
});
