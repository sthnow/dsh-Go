import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../notify/live_activity.dart';
import '../pets/pet_state.dart';
import 'notify_state.dart';

typedef AndroidLiveResult = ({String id, PetTarget target, String title, AlertKind kind, String? endKind});

extension AndroidLiveResultActivity on AndroidLiveResult {
  LiveActivity get activity {
    final l10n = appL10n;
    final (liveKind, status, chip, focusChip, mood) = switch (kind) {
      AlertKind.done => (
        LiveKind.done,
        l10n.commonCompleted,
        l10n.liveChipDone,
        l10n.liveFocusChipDone,
        PetStateName.attention,
      ),
      AlertKind.stopped => (LiveKind.stopped, l10n.commonStopped, l10n.commonStopped, l10n.liveStop, PetStateName.idle),
      _ => (LiveKind.failed, l10n.statePetFailed, l10n.liveChipFailed, l10n.liveFocusChipFailed, PetStateName.error),
    };
    final line = switch (endKind) {
      'max-tokens' => l10n.stateAlertOutputLimit,
      'interrupted' => l10n.stateAlertEngineRestarted,
      _ => status,
    };
    return LiveActivity(
      kind: liveKind,
      title: title,
      text: line,
      chip: chip,
      focusChip: focusChip,
      publicText: line,
      mood: mood,
      target: target,
      resultId: id,
    );
  }
}

final androidLiveResultProvider = NotifierProvider<AndroidLiveResultController, AndroidLiveResult?>(
  AndroidLiveResultController.new,
);

/// The verified outcome is independent of the pet's transient animation and selection.
class AndroidLiveResultController extends Notifier<AndroidLiveResult?> {
  static int _serial = 0;

  @override
  AndroidLiveResult? build() {
    ref.listen(notifyPrefsProvider, (_, prefs) {
      final current = state;
      if (current != null && (!prefs.live || !prefs.allows(current.kind))) state = null;
    });
    return null;
  }

  void offer(ChatAlert alert) {
    final prefs = ref.read(notifyPrefsProvider);
    if (alert.endSeq == null || alert.kind.attention || !prefs.live || !prefs.allows(alert.kind)) return;
    // The tracker also uses failed for an engine restart. That's an interruption, not success.
    final kind = alert.turnEndKind == 'interrupted' ? AlertKind.stopped : alert.kind;
    state = (
      id: '${DateTime.now().microsecondsSinceEpoch}-${++_serial}',
      target: PetTarget(alert.host, alert.sessionId),
      title: alert.title,
      kind: kind,
      endKind: alert.turnEndKind,
    );
  }

  void clear([PetTarget? target]) {
    if (state != null && (target == null || state!.target == target)) state = null;
  }
}
