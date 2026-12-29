import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../state/hosts_state.dart';
import '../../state/read_list_identity.dart';
import '../../state/settings_state.dart';

part 'remote_session_views.dart';
part 'remote_session_removal.dart';

typedef _TranscriptKey = ({String scope, String sessionId});
typedef RemoteTranscriptTail = ({List<SessionLogEvent> events, int cursor, bool? compactHistory});

enum RemoteTranscriptMode {
  offline,
  directFull,
  full,
  compact,
  unknown;

  bool accepts(bool? compactHistory) => switch (this) {
    offline => true,
    directFull => compactHistory != true,
    full => compactHistory == false,
    compact => compactHistory == true,
    unknown => false,
  };

  bool get _canSave => this != offline && this != unknown;
  bool get compactHistory => this == compact;
}

/// A display tail can survive a store generation, but a writer cannot.
class _TranscriptMemory {
  static const _maxTails = 12;
  final _tails = <_TranscriptKey, RemoteTranscriptTail>{};
  final _leases = <_TranscriptKey, Set<RemoteTranscriptLease>>{};
  final _removed = <_TranscriptKey, int>{};
  int _epoch = RemoteDataCache._clearEpoch;

  RemoteTranscriptTail? read(_TranscriptKey key) {
    final tail = _tails.remove(key);
    if (tail != null) _tails[key] = tail;
    return tail;
  }

  void put(_TranscriptKey key, RemoteTranscriptTail tail) {
    _tails.remove(key);
    _tails[key] = tail;
    if (_tails.length > _maxTails) _tails.remove(_tails.keys.first);
  }

  void invalidate(_TranscriptKey key) {
    _tails.remove(key);
    for (final lease in _leases.remove(key) ?? const <RemoteTranscriptLease>{}) {
      lease._closed = true;
    }
  }

  void clear() {
    _epoch = RemoteDataCache._clearEpoch;
    for (final leases in _leases.values) {
      for (final lease in leases) {
        lease._closed = true;
      }
    }
    _leases.clear();
    _tails.clear();
    _removed.clear();
  }
}

/// A chat's transcript storage access, bound to one store and exact scope.
class RemoteTranscriptLease {
  RemoteTranscriptLease._(this._cache, this._key, this._mode);

  final RemoteDataCache _cache;
  final _TranscriptKey _key;
  final RemoteTranscriptMode _mode;
  final _epoch = RemoteDataCache._clearEpoch;
  bool _closed = false;

  bool get enabled => !_closed && _cache.enabled && _epoch == RemoteDataCache._clearEpoch;

  void close() {
    if (_closed) return;
    _closed = true;
    final leases = _cache._transcripts._leases[_key];
    leases?.remove(this);
    if (leases?.isEmpty == true) _cache._transcripts._leases.remove(_key);
  }

  RemoteTranscriptTail? readMemory() {
    if (!enabled) return null;
    final tail = _cache._transcripts.read(_key);
    return tail != null && _mode.accepts(tail.compactHistory) ? tail : null;
  }

  Future<RemoteTranscriptTail?> read() async {
    if (!enabled) return null;
    if (readMemory() case final tail?) return tail;
    final cached = await _cache.readTranscript(_key.scope, _key.sessionId, mode: _mode);
    if (!enabled) return null;
    if (readMemory() case final newer?) return newer;
    if (cached == null) return null;
    final tail = _cache._boundTranscript(cached.events, cached.cursor, cached.compactHistory);
    _cache._transcripts.put(_key, tail);
    return tail;
  }

  /// Stage only chronological durable events tied to the confirmed cursor.
  /// The empty entry prevents falling back to old disk data after a reset.
  void stage(Iterable<SessionLogEvent> events, int cursor) {
    if (enabled && _mode._canSave) {
      _cache._transcripts.put(_key, _cache._boundTranscript(events, cursor, _mode.compactHistory));
    }
  }

  Future<void> persist(Iterable<SessionLogEvent> events, int cursor) {
    if (!enabled || !_mode._canSave) return Future<void>.value();
    final tail = _cache._boundTranscript(events, cursor, _mode.compactHistory);
    return _cache.writeTranscript(_key.scope, _key.sessionId, tail.events, compactHistory: tail.compactHistory);
  }
}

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
  static String scopedKey(HostRef host, ReadListIdentity identity) => 'v3:${hostKey(host)}:${identity.digest}';
  static const maxSessionSyncRows = 2048;
  static const maxWorkspaceViews = 32;

  RemoteDataCache({
    required this._enabled,
    Future<Directory> Function()? root,
    this.maxSessions = 200,
    this.maxEvents = 400,
    this.maxTranscriptBytes = 512 * 1024,
    this.maxAttachmentBytes = 8 * 1024 * 1024,
  }) : _root = root ?? _supportRoot;

  /// The "本地保存远程数据" preference. Disabled means every method is a no-op.
  bool get enabled => _enabled && !_revoked;
  final bool _enabled;
  bool _revoked = false;
  void revoke() => _revoked = true;

  // Keep all generations in this isolate behind the same deletion barrier.
  // A queued callback must still own its store when its turn arrives.
  static Future<void> _pending = Future<void>.value();
  static final _changes = StreamController<String>.broadcast();
  Stream<String> get sessionViewChanges => _changes.stream;
  static int _clearEpoch = 0;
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
  _TranscriptMemory _transcripts = _TranscriptMemory();

  RemoteTranscriptLease openTranscript(
    String scope,
    String sessionId, {
    RemoteTranscriptMode mode = RemoteTranscriptMode.directFull,
  }) {
    if (_transcripts._epoch != _clearEpoch) _transcripts.clear();
    final key = (scope: scope, sessionId: sessionId);
    final lease = RemoteTranscriptLease._(this, key, mode);
    if (!enabled || scope.isEmpty || mode == RemoteTranscriptMode.unknown || _transcripts._removed.containsKey(key)) {
      lease._closed = true;
    } else {
      (_transcripts._leases[key] ??= {}).add(lease);
    }
    return lease;
  }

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

  static String _cursorKey(String hostKey, String sessionId) => '${_digest(hostKey)}/${_digest(sessionId)}';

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
        if (key is String && value is int) _cursors.putIfAbsent(key, () => value);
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

  // Each store has a partial in-memory index. Merge just this cursor with the
  // last committed index inside the common write queue, including on reset.
  Future<void> _updateIndex(String key, int? cursor) async {
    final base = await _base();
    if (!enabled || base == null) return;
    try {
      final file = File('${base.path}/index.json');
      final entries = <String, int>{};
      if (await file.exists()) {
        try {
          final raw = jsonDecode(await file.readAsString());
          if (raw is Map) {
            for (final entry in raw.entries) {
              if (entry.key is String && entry.value is int) entries[entry.key as String] = entry.value as int;
            }
          }
        } on FormatException {
          // A damaged index cannot invalidate the independent transcript files.
        }
      }
      if (entries[key] == cursor) return;
      if (cursor == null) {
        entries.remove(key);
      } else {
        entries[key] = cursor;
      }
      await _replace(file.path, utf8.encode(jsonEncode(entries)));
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
  Future<bool> _replace(String path, List<int> bytes) async {
    if (!enabled) return false;
    final temp = File('$path.tmp');
    await temp.writeAsBytes(bytes, flush: false);
    await temp.rename(path);
    return true;
  }

  Future<bool> _saveList(String path, Map<String, Object?> data) => _saveIfChanged(path, utf8.encode(jsonEncode(data)));

  Future<bool> _saveIfChanged(String path, List<int> bytes) async {
    final file = File(path);
    if (await file.exists() && listEquals(await file.readAsBytes(), bytes)) return false;
    return _replace(path, bytes);
  }

  Future<List<SessionSummary>?> readSessions(String hostKey) async => (await _readViews(hostKey))?.all;

  Future<RemoteSessionView?> readWorkspaceView(String hostKey, String workspaceId) async =>
      (await _readViews(hostKey))?.workspaces[workspaceId];

  Future<_Views?> _readViews(String hostKey) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/sessions.json');
      if (!await file.exists()) return null;
      final views = _decodeViews(jsonDecode(await file.readAsString()), maxSessions);
      final removed = await _removed(dir);
      return enabled ? _filtered(views.all, views.workspaces, removed) : null;
    } on Object {
      return null;
    }
  }

  /// Complete bounded baseline used only by the versioned list protocol. The
  /// display file remains capped at [maxSessions]; this separate file keeps
  /// enough metadata to apply Host-side additions, renames and removals.
  Future<SessionListSnapshot?> readSessionSnapshot(String hostKey) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/session-sync.json');
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      final map = decoded is Map ? decoded : null;
      final revision = map?['revision'] is String ? map!['revision'] as String : null;
      final rows = map?['sessions'] is List ? map!['sessions'] as List : null;
      if (!enabled || map?['version'] != 1 || revision == null || !_revision.hasMatch(revision)) return null;
      final parsed = _decodeRows(rows, maxSessionSyncRows);
      if (_containsRemoved(parsed, await _removed(dir)) || !enabled) return null;
      return SessionListSnapshot(rows: parsed, revision: revision);
    } on Object {
      return null;
    }
  }

  Future<void> writeSessionSnapshot(String hostKey, SessionListSnapshot snapshot) => _write(() async {
    final dir = await _dir(hostKey);
    if (dir == null) return;
    try {
      final revision = snapshot.revision;
      if (revision == null ||
          !_revision.hasMatch(revision) ||
          snapshot.rows.length > maxSessionSyncRows ||
          !_validRows(snapshot.rows) ||
          snapshot.rows.any((s) => s.raw['sessionId'] != s.sessionId) ||
          _containsRemoved(snapshot.rows, await _removed(dir))) {
        await _dropSnapshot(dir);
        return;
      }
      await _saveList('${dir.path}/session-sync.json', {
        'version': 1,
        'revision': snapshot.revision,
        'sessions': [for (final session in snapshot.rows) session.raw],
      });
    } on Object {
      // Best effort; the display cache is independent.
    }
  });

  Future<void> clearSessionSnapshot(String hostKey) => _write(() async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null || !enabled) return;
    await _dropSnapshot(dir);
  });

  Future<void> _dropSnapshot(Directory dir) async {
    final file = File('${dir.path}/session-sync.json');
    if (await file.exists()) await file.delete();
  }

  Future<void> writeSessions(String hostKey, List<SessionSummary> sessions) =>
      writeSessionViews(hostKey, sessions, const {});

  Future<void> writeSessionViews(String hostKey, List<SessionSummary> all, Map<String, RemoteSessionView> workspaces) =>
      _write(() async {
        final dir = await _dir(hostKey);
        if (dir == null) return;
        final views = _filtered(all, workspaces, await _removed(dir));
        if (await _saveList('${dir.path}/sessions.json', _encodeViews(views.all, views.workspaces, maxSessions))) {
          _changes.add(hostKey);
        }
      });

  /// While the inventory is pending, a confirmed registry can remove rows or
  /// retire a changed workspace, but it cannot infer newly visible sessions.
  Future<void> reconcileSessionViews(String hostKey, Set<String> archived, Map<String, String> versions) =>
      _write(() async {
        final views = await _readViews(hostKey);
        if (views == null) return;
        final dir = await _dir(hostKey, create: false);
        if (dir == null) return;
        final reconciled = _filtered(
          views.all,
          {
            for (final entry in views.workspaces.entries)
              if (versions[entry.key] == entry.value.workspaceVersion) entry.key: entry.value,
          },
          {for (final id in archived) _digest(id)},
        );
        if (await _saveList(
          '${dir.path}/sessions.json',
          _encodeViews(reconciled.all, reconciled.workspaces, maxSessions),
        )) {
          _changes.add(hostKey);
        }
      });

  /// The cached tail of one transcript, oldest first, with the sequence a
  /// follow can resume from.
  Future<RemoteTranscriptTail?> readTranscript(
    String hostKey,
    String sessionId, {
    RemoteTranscriptMode mode = RemoteTranscriptMode.offline,
  }) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = File('${dir.path}/${_digest(sessionId)}.jsonl');
      if (!await file.exists()) return null;
      final events = <SessionLogEvent>[];
      bool? compactHistory;
      for (final line in const LineSplitter().convert(await file.readAsString())) {
        if (line.isEmpty) continue;
        final decoded = jsonDecode(line);
        if (decoded case {'compactHistory': final bool marker} when events.isEmpty && compactHistory == null) {
          compactHistory = marker;
          continue;
        }
        final event = SessionLogEvent.fromJson(decoded);
        if (event.seq < 0 || (events.isNotEmpty && event.seq != events.last.seq + 1)) return null;
        events.add(event);
      }
      if (events.isEmpty || !mode.accepts(compactHistory) || await _isRemoved(dir, sessionId) || !enabled) return null;
      _cursors[_cursorKey(hostKey, sessionId)] = events.last.seq;
      return (events: events, cursor: events.last.seq, compactHistory: compactHistory);
    } on Object {
      return null;
    }
  }

  Future<void> writeTranscript(
    String hostKey,
    String sessionId,
    Iterable<SessionLogEvent> events, {
    bool? compactHistory,
  }) {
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
        final key = _cursorKey(hostKey, sessionId);
        _cursors.remove(key);
        await _updateIndex(key, null);
      });
    }
    return _write(() async {
      final dir = await _dir(hostKey);
      if (dir == null || await _isRemoved(dir, sessionId)) return;
      try {
        final lines = [for (final event in tail) _eventLine(event)];
        // Keep the newest lines inside the byte budget.
        var bytes = lines.fold<int>(0, (sum, line) => sum + utf8.encode(line).length + 1);
        var first = 0;
        while (bytes > maxTranscriptBytes && first < lines.length - 1) {
          bytes -= utf8.encode(lines[first]).length + 1;
          first++;
        }
        // The marker and its matching events must publish in the same rename.
        final header = compactHistory == null ? '' : '${jsonEncode({'compactHistory': compactHistory})}\n';
        await _saveIfChanged(
          '${dir.path}/${_digest(sessionId)}.jsonl',
          utf8.encode('$header${lines.sublist(first).join('\n')}\n'),
        );
        if (!enabled) return;
        final key = _cursorKey(hostKey, sessionId);
        _cursors[key] = tail.last.seq;
        await _updateIndex(key, tail.last.seq);
      } on Object {
        // Best effort.
      }
    });
  }

  static String _eventLine(SessionLogEvent event) =>
      jsonEncode({'seq': event.seq, 'time': event.time.millisecondsSinceEpoch, 'type': event.type, 'data': event.data});

  final _eventBytes = Expando<int>();

  RemoteTranscriptTail _boundTranscript(Iterable<SessionLogEvent> events, int cursor, bool? compactHistory) {
    // Walk at most one tail even if the live chat has paged in years of history.
    final recent =
        (events is SessionLogView
                ? events.eventsFrom(cursor - maxEvents + 1)
                : events.skip(events.length > maxEvents ? events.length - maxEvents : 0))
            .takeWhile((event) => event.seq <= cursor)
            .toList(growable: false);
    var first = recent.length;
    var seq = cursor;
    var bytes = 0;
    while (first > 0 && seq >= 0) {
      final event = recent[first - 1];
      if (event.seq != seq) break;
      bytes += _eventBytes[event] ??= utf8.encode(_eventLine(event)).length + 1;
      if (bytes > maxTranscriptBytes) break;
      first--;
      seq--;
    }
    if (first == recent.length) return (events: const [], cursor: -1, compactHistory: compactHistory);
    return (events: List.unmodifiable(recent.skip(first)), cursor: cursor, compactHistory: compactHistory);
  }

  Future<Uint8List?> readAttachment(String hostKey, String attachmentId, {String? sessionId}) async {
    final dir = await _dir(hostKey, create: false);
    if (dir == null) return null;
    try {
      final file = _image(dir, attachmentId, sessionId);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return !await _isRemoved(dir, sessionId) && enabled ? bytes : null;
    } on Object {
      return null;
    }
  }

  Future<void> writeAttachment(String hostKey, String attachmentId, Uint8List bytes, {String? sessionId}) =>
      _write(() async {
        if (bytes.length > maxAttachmentBytes) return;
        final dir = await _dir(hostKey);
        if (dir == null) return;
        try {
          if (await _isRemoved(dir, sessionId)) return;
          final file = _image(dir, attachmentId, sessionId);
          if (sessionId != null) await file.parent.create(recursive: true);
          await _replace(file.path, bytes);
        } on Object {
          // Best effort.
        }
      });

  /// Capture before the Host request. An ACK may outlive the originating provider.
  Future<void> Function(String sessionId) captureSessionRemoval(String hostKey) {
    if (!enabled || hostKey.isEmpty) return (_) async {};
    final epoch = _clearEpoch;
    return (id) {
      if (epoch != _clearEpoch || id.isEmpty) return Future<void>.value();
      final key = (scope: hostKey, sessionId: id);
      _transcripts.invalidate(key);
      final attempt = (_transcripts._removed[key] ?? 0) + 1;
      _transcripts._removed[key] = attempt;
      final removal = _pending.then((_) async {
        final base = await _root();
        final dir = await Directory('${base.path}/hosts/${_digest(hostKey)}').create(recursive: true);
        await _removeSession(base, dir, hostKey, id);
        if (epoch == _clearEpoch && _transcripts._removed[key] == attempt) _transcripts._removed.remove(key);
      });
      _pending = removal.catchError((Object _) {});
      return removal;
    };
  }

  /// Drops every cached Host (turning the preference off).
  Future<void> clear() {
    _clearEpoch++;
    revoke();
    _cursors.clear();
    _transcripts.clear();
    final removal = _pending.then((_) async {
      final dir = await _root();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    // Propagate a real deletion failure to the caller without poisoning the queue.
    _pending = removal.catchError((Object _) {});
    return removal;
  }
}

/// Unknown owners and older volatile keys cannot seed the new disk schema.
final remoteCacheScopeProvider = Provider<String>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isLocal || host.isThisComputer) return '';
  final identity = ref.watch(remoteDiskIdentityProvider);
  return identity == null ? '' : RemoteDataCache.scopedKey(host, identity);
});

final remoteDataCacheProvider = Provider<RemoteDataCache>((ref) {
  final scope = ref.watch(remoteCacheScopeProvider);
  // Local conversations have no remote owner. Loading the remote preference
  // must not restart an already open local follow or retire its control epoch.
  final enabled = scope.isNotEmpty && ref.watch(settingsProvider.select((s) => s.loaded && s.cacheRemoteData));
  final cache = RemoteDataCache(enabled: enabled).._transcripts = ref.watch(_transcriptMemoryProvider);
  ref.onDispose(cache.revoke);
  return cache;
});

// Shared by this container only, not by other profiles or in-process tests.
final _transcriptMemoryProvider = Provider((ref) {
  final memory = _TranscriptMemory();
  ref.onDispose(memory.clear);
  return memory;
});
