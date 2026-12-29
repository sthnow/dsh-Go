import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../notify/live_activity.dart';
import '../notify/notify_channel.dart' show LiveTaskProgress;
import '../pets/pet_signals.dart';
import '../share_code/conversation_redact.dart' show redactText;
import 'connection_state.dart';
import 'hosts_state.dart';
import 'read_list_identity.dart' show readListConnection;
import 'session_control_stream.dart';
import 'timeline_state.dart';

LiveTaskProgress? liveTaskProgressOf(Ref ref, LiveActivity? activity) {
  if (activity == null || (activity.kind != LiveKind.running && activity.kind != LiveKind.waiting)) return null;
  final target = activity.target;
  if (target == null) return null;
  final host = target.host;
  // Only follow a connection the pet already uses. Watching a new connection
  // here could start an engine just to fill a notification.
  final connection = host.isLocal ? localConnectionProvider : activeConnectionProvider;
  if (!ref.exists(connection) || (!host.isLocal && ref.watch(activeHostProvider) != host)) return null;
  final client = readListConnection(ref.watch(connection), host)?.client;
  if (client == null) return null;
  final run = ref
      .watch(petSignalsProvider)
      .runs
      .where((r) => !r.subagent && r.host == host && r.sessionId == target.sessionId && r.root == target.sessionId)
      .firstOrNull;
  if (run == null) return null;
  return ref.watch(_progress((client, run.sessionId, run.since))).value;
}

final _progress = StreamProvider.autoDispose.family<LiveTaskProgress?, (DshClient, String, DateTime?)>((ref, scope) {
  final (client, sessionId, since) = scope;
  final hub = ref.watch(sessionControlHubProvider(client));
  final stream = StreamController<LiveTaskProgress?>();
  var checklistSeq = -1;
  var timelineSeq = -1;
  LiveTaskProgress? checklist;
  LiveTaskProgress? timeline;
  LiveTaskProgress? last;
  void publish() {
    final progress = checklist ?? timeline;
    if (progress == last) return;
    last = progress;
    stream.add(progress);
  }

  final cancel = hub.subscribe(
    sessionId,
    (update) {
      switch (update) {
        case SessionControlBaseline(:final projections):
          final mine = projections[sessionId];
          checklistSeq = timelineSeq = mine?.asOfSeq ?? -1;
          checklist = _checklist(mine?.values['todos']);
          timeline = _timeline(mine?.values['timeline'], since);
        case SessionControlProjection(:final key, :final value, :final seq):
          if (key == 'todos' && seq > checklistSeq) {
            checklistSeq = seq;
            checklist = _checklist(value);
          } else if (key == 'timeline' && seq > timelineSeq) {
            timelineSeq = seq;
            timeline = _timeline(value, since);
          }
      }
      publish();
    },
    onReset: () {
      checklistSeq = timelineSeq = -1;
      checklist = timeline = null;
      publish();
    },
  );
  ref.onDispose(() {
    cancel();
    unawaited(stream.close());
  });
  return stream.stream;
});

LiveTaskProgress? _checklist(Object? value) {
  if (value is! List || value.isEmpty) return null;
  var done = 0;
  String? step;
  for (final row in value) {
    if (row is! Map || row['content'] is! String) return null;
    switch (row['status']) {
      case 'completed':
        done++;
      case 'in_progress':
        step ??= _stepPreview(row['content'] as String);
      case 'pending':
        break;
      default:
        return null;
    }
  }
  return (value: done, max: value.length, kind: 'checklist', step: step);
}

LiveTaskProgress? _timeline(Object? value, DateTime? since) {
  if (since == null) return null;
  try {
    final view = TimelineView.fromJson(value);
    final active = view?.activeTreeId;
    final tree = active == null ? null : view?.tree(active);
    // The UI may show a historical plan. The island only uses one touched
    // during the running turn; if the cut cannot establish that, stay unknown.
    if (tree == null || tree.updatedAt < since.millisecondsSinceEpoch) return null;
    final measure = measureTimeline(tree)[null];
    if (measure == null || !measure.progress.isFinite) return null;
    return (
      value: timelinePercent(measure.progress),
      max: 100,
      kind: 'timeline',
      step: _stepPreview(tree.working.firstOrNull?.title),
    );
  } on TypeError {
    // Malformed projection data must not stop the shared notification stream.
    return null;
  }
}

final _stepWhitespace = RegExp(r'[\s\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]+');

String? _stepPreview(String? raw) {
  if (raw == null) return null;
  // Mask before clipping; a cutoff could otherwise hide the end of a secret
  // from the redactor while still putting its beginning in the notification.
  final preview = redactText(raw).replaceAll(_stepWhitespace, ' ').trim();
  if (preview.isEmpty) return null;
  final chars = preview.characters;
  return chars.length > 64 ? '${chars.take(63)}…' : preview;
}
