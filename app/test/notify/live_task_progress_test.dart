import 'dart:io';

import 'package:dsh_app/pets/pet_mood.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/appearance_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/session_control_stream.dart';
import 'package:dsh_app/ui/theme/accent.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../packages/dsh_client/test/support/fake_dsh.dart';
import '../chat/support/session_sync_host.dart' show RealSyncHttp, waitSync;

const _target = PetTarget(HostRef.local, 'root');
final _started = DateTime.utc(2026, 12, 29);
final _run = PetRun(HostRef.local, 'root', since: _started);
const _todos = [
  {'content': 'private item', 'status': 'completed'},
  {'content': '校验签名\n  核对版本', 'status': 'in_progress'},
  {'content': 'private item 3', 'status': 'pending'},
];

Map<String, Object?> _timeline({required int updatedAt, String? active = 'task-plan'}) => {
  'activeTreeId': active,
  'trees': [
    {
      'id': 'task-plan',
      'title': 'private plan name',
      'tasks': [
        {
          'id': 'a',
          'title': 'private step A',
          'status': 'done',
          'done': [1, 1],
          'timeShare': 1,
          'updatedAt': updatedAt,
        },
        {
          'id': 'b',
          'title': 'private step B',
          'status': 'active',
          'done': [1, 3],
          'timeShare': 3,
          'updatedAt': updatedAt,
        },
      ],
    },
  ],
};

class _Local extends LocalConnectionController {
  _Local(this.client);
  final DshClient client;
  @override
  Future<HostConnection> build() async => HostConnection(client: client, isLocal: true);
}

class _Prefs extends NotifyPrefsController {
  @override
  NotifyPrefs build() => const NotifyPrefs(loaded: true);
}

class _Channel extends NotifyChannel {
  final pushes = <Map<String, Object?>>[];
  @override
  Future<void> live(LivePush push) async => pushes.add(push.toMap());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Android follows only measured progress of the selected root and drops it on reset', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final host = await FakeDsh.start();
      final connection = DshConnection(host.baseUri);
      await connection.login(FakeDsh.token);
      final client = DshClient(connection);
      await client.mux.ready();
      final streams = <(FakeMuxSocket, String)>[];
      host.onOpen = (socket, id, endpoint, _) {
        expect(endpoint, 'session/control');
        streams.add((socket, id));
        socket.item(id, {
          'type': 'baseline',
          'value': {
            'projections': {
              'root': {
                'asOfSeq': 5,
                'values': {'todos': _todos, 'timeline': _timeline(updatedAt: _started.millisecondsSinceEpoch - 1)},
              },
              'other': {
                'asOfSeq': 7,
                'values': {
                  'todos': [_todos.first],
                },
              },
            },
          },
        });
      };
      final channel = _Channel();
      final container = ProviderContainer(
        overrides: [
          operatingSystemProvider.overrideWithValue('android'),
          accentProvider.overrideWithValue(AppAccent.preset(null)),
          notifyPrefsProvider.overrideWith(_Prefs.new),
          notifyChannelProvider.overrideWithValue(channel),
          petStateProvider.overrideWithValue(const PetState(state: PetStateName.working, target: _target)),
          petSignalsProvider.overrideWithValue(PetSignals(lastInteraction: _started, runs: [_run])),
          localConnectionProvider.overrideWith(() => _Local(client)),
        ],
      );
      try {
        await container.read(localConnectionProvider.future);
        final hub = container.listen(sessionControlHubProvider(client), (_, _) {}).read();
        await waitSync(() => hub.hasResidentBaseline('root'), 'control baseline');
        container.listen(liveActivityBridgeProvider, (_, _) {});
        await waitSync(() => channel.pushes.lastOrNull?['taskProgress'] != null, 'initial checklist progress');
        expect(channel.pushes.last['taskProgress'], {'kind': 'checklist', 'value': 1, 'max': 3, 'step': '校验签名 核对版本'});
        final (socket, id) = streams.single;
        void project(int seq, String key, Object? value, {String session = 'root'}) =>
            socket.item(id, {'type': 'projection', 'sessionId': session, 'seq': seq, 'key': key, 'value': value});
        Future<void> progress(int? value, {int max = 3, String kind = 'checklist', String? step}) async {
          await waitSync(() {
            final p = channel.pushes.lastOrNull?['taskProgress'];
            return value == null ? p == null : p is Map && p['value'] == value && p['max'] == max && p['kind'] == kind;
          }, '${step ?? value ?? "unquantified"} progress');
        }

        project(6, 'todos', [_todos.first, _todos.first, _todos.last]);
        await progress(2);
        expect((channel.pushes.last['taskProgress'] as Map).containsKey('step'), isFalse);
        // An active step can change without changing the completed count.
        project(7, 'todos', [
          _todos.first,
          {'content': '核对运行时 token=abcdefgh1234567', 'status': 'in_progress'},
          _todos.last,
        ]);
        await waitSync(() {
          final p = channel.pushes.last['taskProgress'];
          return p is Map && p['step'] is String && (p['step'] as String).startsWith('核对运行时');
        }, 'updated active-step text');
        final step = (channel.pushes.last['taskProgress'] as Map)['step'] as String;
        expect(step, isNot(contains('abcdefgh1234567')));
        project(99, 'todos', [_todos.first], session: 'other');
        project(4, 'todos', [_todos.first]);
        // Next turn clears its old checklist. The old Timeline cannot replace it.
        project(8, 'todos', null);
        await progress(null, step: 'checklist cleared');
        project(9, 'timeline', _timeline(updatedAt: _started.millisecondsSinceEpoch + 1));
        await progress(50, max: 100, kind: 'timeline');
        expect((channel.pushes.last['taskProgress'] as Map)['step'], 'private step B');
        project(10, 'timeline', _timeline(updatedAt: _started.millisecondsSinceEpoch + 2, active: null));
        await progress(null, step: 'active plan cleared');
        project(11, 'todos', [_todos.first]);
        await progress(1, max: 1);
        host
          ..rejectWebSocket = true
          ..rejectedWebSocketStatus = 503;
        await socket.ws.close(1001, 'test connection loss');
        await progress(null, step: 'connection lost');
        expect(streams, hasLength(1));
        expect(host.rpcCalls, isEmpty);
      } finally {
        container.dispose();
        await client.close();
        await host.close();
      }
    }, RealSyncHttp());
  });
}
