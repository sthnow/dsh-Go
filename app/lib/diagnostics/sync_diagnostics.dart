import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Opt-in, content-free timing records for remote cache/sync troubleshooting.
/// It deliberately keeps only bounded numeric and enum-like fields: no session
/// ids, message text, credentials, addresses or host names are recorded.
class SyncDiagnostics {
  static const maxEntries = 200;
  static const _blockedKeys = {'sessionId', 'session_id', 'message', 'text', 'body', 'host', 'address', 'url'};

  bool enabled = const bool.fromEnvironment('DSH_SYNC_DIAGNOSTICS', defaultValue: false);
  final _entries = <Map<String, Object?>>[];

  List<Map<String, Object?>> get entries => List.unmodifiable(_entries);

  void clear() => _entries.clear();

  void record(String stage, Map<String, Object?> fields) {
    if (!enabled) return;
    final safe = <String, Object?>{'stage': stage, 'atMs': DateTime.now().millisecondsSinceEpoch};
    for (final entry in fields.entries) {
      if (_blockedKeys.contains(entry.key)) continue;
      final value = entry.value;
      if (value is num || value is bool || value == null) {
        safe[entry.key] = value;
      } else if (entry.key == 'endpoint') {
        if (value is String && _safeEndpoints.contains(value)) safe[entry.key] = value;
      } else if (value is String && value.length <= 64 && RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) {
        safe[entry.key] = value;
      }
    }
    _entries.add(safe);
    if (_entries.length > maxEntries) _entries.removeRange(0, _entries.length - maxEntries);
  }

  // Fixed categories only; an arbitrary path must not be written as a label.
  static const _safeEndpoints = {
    'session/follow',
    'session/control',
    'session/projections',
    'session/list',
    'session/page',
    'skills/list',
    'commands/list',
    'pluginManager/listBundles',
    'settings/describe',
    'activation',
  };

  String get json => const JsonEncoder.withIndent('  ').convert({'entries': entries});
}

class SyncDiagnosticsController extends Notifier<SyncDiagnostics> {
  @override
  SyncDiagnostics build() => SyncDiagnostics();
}

final syncDiagnosticsProvider = NotifierProvider<SyncDiagnosticsController, SyncDiagnostics>(
  SyncDiagnosticsController.new,
);
