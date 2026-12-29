import 'package:dsh_app/pets/pet_mood.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support.dart';

class _Local extends LocalConnectionController {
  _Local(this.connection);
  final HostConnection connection;

  @override
  Future<HostConnection?> build() async => connection;
}

class _Channel extends FakeNotifyChannel {
  final pushes = <LivePush>[];

  @override
  Future<void> live(LivePush push) async => pushes.add(push);
}

class _Signals extends Notifier<PetSignals> {
  @override
  PetSignals build() => PetSignals(lastInteraction: DateTime(2026, 12, 29));

  void set({List<PetRun> runs = const [], List<PetPending> pending = const []}) {
    state = PetSignals(lastInteraction: state.lastInteraction, runs: runs, pending: pending);
  }
}

final _signals = NotifierProvider<_Signals, PetSignals>(_Signals.new);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android bridge retains the actual last turn while runs and requests keep priority', () async {
    SharedPreferences.setMockInitialValues({});
    final source = FakeAlertSource()..sessions = [session('a', title: '结果会话'), session('b', title: '其他任务')];
    final connection = fakeHostConnection();
    final channel = _Channel();
    final c = ProviderContainer(
      overrides: [
        operatingSystemProvider.overrideWithValue('android'),
        localConnectionProvider.overrideWith(() => _Local(connection)),
        activeConnectionProvider.overrideWithValue(AsyncData(connection)),
        alertSourceFactoryProvider.overrideWithValue((_) => source),
        notifyChannelProvider.overrideWithValue(channel),
        petSignalsProvider.overrideWith((ref) => ref.watch(_signals)),
        petStateProvider.overrideWithValue(const PetState(state: PetStateName.working)),
      ],
    );
    addTearDown(c.dispose);
    c.read(appForegroundProvider.notifier).set(false);
    c.listen(chatAlertsProvider, (_, _) {});
    c.listen(liveActivityBridgeProvider, (_, _) {});
    await settle();

    LiveActivity? current() => channel.pushes.last.activity;
    final signals = c.read(_signals.notifier);
    signals.set(runs: const [PetRun(HostRef.local, 'a')]);
    await c.pump();
    expect(current()?.kind, LiveKind.running);

    signals.set();
    await c.pump();
    expect(current(), isNull, reason: 'a missing run alone is not a result');

    Future<void> finish(int seq, String kind) async {
      source.outcomes['a'] = outcome(seq, kind, reply: 'private reply', cause: kind == 'aborted' ? 'user' : null);
      source.emit(const SessionStatusEvent('a', true));
      source.emit(const SessionStatusEvent('a', false));
      await settle();
    }

    await finish(21, 'completed');
    expect(current()?.kind.name, 'done');
    expect(current()?.title, '结果会话');
    expect(current()?.text, isNot(contains('private reply')));
    final first = current()?.toMap()['resultId'];
    expect(first, isA<String>());

    signals.set(runs: const [PetRun(HostRef.local, 'b')]);
    await c.pump();
    expect(current()?.kind, LiveKind.running);
    signals.set(
      runs: const [PetRun(HostRef.local, 'b')],
      pending: const [PetPending(host: HostRef.local, sessionId: 'b', key: 'question-1', question: true)],
    );
    await c.pump();
    expect(current()?.kind, LiveKind.waiting);
    expect(current()?.toMap()['question'], isTrue);
    await finish(22, 'aborted');
    expect(current()?.kind, LiveKind.waiting);

    signals.set();
    await c.pump();
    expect(current()?.kind.name, 'stopped');
    expect(current()?.toMap()['resultId'], isNot(first));
    expect(channel.pushes.last.toMap(), isNot(contains('taskProgress')));
    expect(channel.pushes.last.toMap()['showLockedTitle'], isFalse);
    await c.read(notifyPrefsProvider.notifier).setLiveLockScreenTitle(true);
    await c.pump();
    expect(channel.pushes.last.toMap()['showLockedTitle'], isTrue);
    expect((await SharedPreferences.getInstance()).getBool('notify_live_lock_screen_title'), isTrue);
    await c.read(notifyPrefsProvider.notifier).setFailed(false);
    await c.pump();
    expect(current(), isNull);
    await c.read(notifyPrefsProvider.notifier).setFailed(true);
    await c.pump();
    expect(current(), isNull, reason: 're-enabling the category does not replay a result');
  });
}
