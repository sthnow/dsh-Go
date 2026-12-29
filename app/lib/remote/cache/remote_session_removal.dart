part of 'remote_data_cache.dart';

Directory _images(Directory dir, String id) => Directory('${dir.path}/images/${RemoteDataCache._digest(id)}');

File _image(Directory dir, String attachment, String? id) =>
    File('${id == null ? dir.path : _images(dir, id).path}/${RemoteDataCache._digest(attachment)}.bin');

Future<Set<String>> _removed(Directory dir) async {
  final file = File('${dir.path}/removed.json');
  if (!await file.exists()) return <String>{};
  return (jsonDecode(await file.readAsString()) as List).cast<String>().toSet();
}

Future<bool> _isRemoved(Directory dir, String? id) async =>
    id != null && (await _removed(dir)).contains(RemoteDataCache._digest(id));

bool _containsRemoved(List<SessionSummary> rows, Set<String> removed) =>
    removed.isNotEmpty && rows.any((row) => removed.contains(RemoteDataCache._digest(row.sessionId)));

_Views _filtered(List<SessionSummary> all, Map<String, RemoteSessionView> scopes, Set<String> removed) {
  if (removed.isEmpty) return (all: all, workspaces: scopes);
  List<SessionSummary> keep(List<SessionSummary> rows) =>
      rows.where((s) => !removed.contains(RemoteDataCache._digest(s.sessionId))).toList();
  return (
    all: keep(all),
    workspaces: {
      for (final e in scopes.entries)
        e.key: RemoteSessionView(
          sessions: keep(e.value.sessions),
          workspaceVersion: e.value.workspaceVersion,
          label: e.value.label,
        ),
    },
  );
}

extension _SessionRemoval on RemoteDataCache {
  Future<void> _removeSession(Directory base, Directory dir, String hostKey, String id) async {
    final digest = RemoteDataCache._digest(id);
    final removed = await _removed(dir);
    // Commit the fence before touching any cache. A kill mid-cleanup must leave
    // a miss, never a stale display row or a partially modified revision.
    if (removed.add(digest)) {
      final marker = File('${dir.path}/removed.json.tmp');
      await marker.writeAsString(jsonEncode(removed.toList()), flush: true);
      await marker.rename('${dir.path}/removed.json');
      RemoteDataCache._changes.add(hostKey);
    }
    _cursors.remove(RemoteDataCache._cursorKey(hostKey, id));
    await _dropSnapshot(dir);
    final transcript = File('${dir.path}/$digest.jsonl');
    if (await transcript.exists()) await transcript.delete();
    final images = _images(dir, id);
    if (await images.exists()) await images.delete(recursive: true);
    final index = File('${base.path}/index.json');
    if (await index.exists()) {
      final entries = jsonDecode(await index.readAsString()) as Map;
      if (entries.remove(RemoteDataCache._cursorKey(hostKey, id)) != null) {
        final tmp = File('${index.path}.tmp');
        await tmp.writeAsString(jsonEncode(entries));
        await tmp.rename(index.path);
      }
    }
    final display = File('${dir.path}/sessions.json');
    if (!await display.exists()) return;
    try {
      final data = _decodeViews(jsonDecode(await display.readAsString()), maxSessions);
      final views = _filtered(data.all, data.workspaces, removed);
      final tmp = File('${display.path}.tmp');
      await tmp.writeAsString(jsonEncode(_encodeViews(views.all, views.workspaces, maxSessions)));
      await tmp.rename(display.path);
    } on FormatException {
      await display.delete();
    }
  }
}
