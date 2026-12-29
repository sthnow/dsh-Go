part of 'remote_data_cache.dart';

class RemoteSessionView {
  const RemoteSessionView({required this.sessions, required this.workspaceVersion, required this.label});
  final List<SessionSummary> sessions;
  final String workspaceVersion;
  final String label;
}

typedef _Views = ({List<SessionSummary> all, Map<String, RemoteSessionView> workspaces});
// Match the client's session/list sync envelope, not the display metadata.
final _revision = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

bool _validRows(List<SessionSummary> rows) {
  final ids = <String>{};
  return rows.every((s) => s.sessionId.isNotEmpty && ids.add(s.sessionId));
}

List<SessionSummary> _decodeRows(Object? data, int cap) {
  if (data is! List || data.length > cap) throw const FormatException();
  final rows = data.map(SessionSummary.fromJson).toList();
  if (!_validRows(rows)) throw const FormatException();
  return rows;
}

_Views _decodeViews(Object? data, int cap) {
  if (data is! Map || data['version'] != 2) throw const FormatException();
  final scopes = data['workspaces'] as Map<String, dynamic>;
  if (scopes.length > RemoteDataCache.maxWorkspaceViews) throw const FormatException();
  final views = <String, RemoteSessionView>{};
  for (final entry in scopes.entries) {
    final scope = entry.value as Map;
    final version = scope['workspaceVersion'] as String;
    if (entry.key.isEmpty || version.isEmpty) throw const FormatException();
    views[entry.key] = RemoteSessionView(
      workspaceVersion: version,
      label: scope['label'] as String,
      sessions: _decodeRows(scope['sessions'], cap),
    );
  }
  return (all: _decodeRows(data['sessions'], cap), workspaces: views);
}

Map<String, Object?> _encodeViews(List<SessionSummary> all, Map<String, RemoteSessionView> views, int cap) {
  List<Map<String, Object?>> display(List<SessionSummary> sessions) {
    final rows = sessions.take(cap).toList();
    if (!_validRows(rows)) throw const FormatException();
    // copyWith keeps the Host's raw map, including a potentially stale title.
    return [
      for (final s in rows)
        {
          'sessionId': s.sessionId,
          'updatedAt': s.updatedAt.millisecondsSinceEpoch,
          'blank': s.blank,
          'origin': ?s.origin,
          'projections': {
            'values': {'title': ?s.title},
          },
        },
    ];
  }

  return {
    'version': 2,
    'sessions': display(all),
    'workspaces': {
      for (final id in (views.keys.take(RemoteDataCache.maxWorkspaceViews).toList()..sort()))
        if (id.isNotEmpty && views[id]!.workspaceVersion.isNotEmpty)
          id: {
            'workspaceVersion': views[id]!.workspaceVersion,
            'label': views[id]!.label,
            'sessions': display(views[id]!.sessions),
          },
    },
  };
}
