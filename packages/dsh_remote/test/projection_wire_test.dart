import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';

void main() {
  late FakeRemoteServer server;
  late FakeRemoteHost host;
  late RemoteAccount account;
  setUp(() async {
    server = await FakeRemoteServer.start();
    host = await FakeRemoteHost.start(server);
    account = RemoteAccount(secrets: MemorySecretStore(), serverUrl: server.url);
    await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
  });
  tearDown(() async {
    await account.close();
    await host.close();
    await server.close();
  });
  const addr = {'kind': 'session', 'sessionId': 'A'};
  const request = {
    'request': {'address': addr, 'sinceSeq': 7},
  };
  final values = {
    'title': 'virtual',
    'timeline': {'test': '字' * 35000},
  };
  final raw = utf8.encode(jsonEncode(values));
  final known = {'asOfSeq': 7, 'digest': sha256.convert(raw).toString()};
  final packed = {...known, 'gzipBase64': base64Encode(gzip.encode(raw)), 'rawBytes': raw.length};
  final base = {'asOfSeq': 7, 'values': <String, Object?>{}};
  test('invalid digest, oversized declaration and wrong revision never yield a usable baseline', () async {
    host.capabilities.add('remote.session.projection.reuse.v1');
    final client = await account.connectHost((await account.listHosts()).single);
    for (final bad in [
      {...packed, 'rawBytes': 4194305},
      {...packed, 'asOfSeq': 8},
      {...packed, 'digest': 'b' * 64},
    ]) {
      host.onOpen = (s) {
        s.push({...followSnapshot('A', cursor: 7), 'projections': base, 'projectionV1': bad});
        s.complete();
      };
      await expectLater(client.mux.open('session/follow', request).items.first, throwsA(isA<DshRemoteException>()));
    }
    await client.close();
  });
  test('activation receipt cannot confirm another conversation or an ordinary watch', () async {
    host.capabilities.add('remote.session.projection.reuse.v1');
    final client = await account.connectHost((await account.listHosts()).single);
    const activate = {
      'request': {'address': addr, 'activate': true, 'maxMessages': 1},
    };
    for (final owner in [
      null,
      {'id': 'B'},
      {'id': 'A', 'sessionId': 'B'},
    ]) {
      host.onOpen = (s) {
        s.push({
          'type': 'snapshot',
          if (owner != null) 'header': owner,
          'projectionV1': {'activationOnly': true},
        });
        s.complete();
      };
      await expectLater(client.mux.open('session/follow', activate).items.first, throwsA(isA<DshRemoteException>()));
    }
    host.onOpen = (s) {
      s.push({
        'type': 'snapshot',
        'header': {'id': 'A'},
        'projectionV1': {'activationOnly': true},
      });
      s.complete();
    };
    await expectLater(client.mux.open('session/follow', request).items.first, throwsA(isA<DshRemoteException>()));
    await client.close();
  });
  test('packed desktop bridge baseline, resumed follow, revision miss and activation interoperate', () async {
    final fixture = jsonDecode(await File('test/support/host_projection_v1.json').readAsString()) as Map;
    host.capabilities.add(fixture['capability'] as String);
    final client = await account.connectHost((await account.listHosts()).single);
    for (final step in ['control', 'follow', 'changed', 'activation']) {
      final block = fixture[step] as Map;
      final params = block['request'] as Map;
      final first = params['payload'] as Map;
      host.onOpen = (s) {
        s.push(block['response']);
        s.complete();
      };
      final item =
          await client.mux
                  .open(params['endpoint'] as String, (first['args'] as Map).cast<String, Object?>())
                  .items
                  .first
              as Map;
      expect(host.openedStreamParams.last['payload'], first, reason: step);
      if (step == 'activation') {
        expect(item['type'], 'snapshot');
        expect(item['header']['id'], 'A');
        expect(item.containsKey('projections'), isFalse);
        continue;
      }
      final proj = step == 'control' ? item['value']['projections']['A'] : item['projections'];
      expect(proj['values']['timeline'], step == 'changed' ? '新值' : '虚构消息' * 25000, reason: step);
      expect(proj.containsKey('projectionV1'), isFalse);
    }
    await client.close();
  });
  test('control seeds a pinned follow, and the revision is never shared with another session', () async {
    host.capabilities.add('remote.session.projection.reuse.v1');
    host.onOpen = (s) {
      if (s.endpoint == 'session/control') {
        s.push({
          'type': 'baseline',
          'value': {
            'projections': {
              'A': {...base, 'projectionV1': packed},
            },
          },
        });
      } else {
        s.push({
          ...followSnapshot('A', cursor: 7)..remove('projections'),
          'projectionV1': {...known, 'reuse': true},
        });
      }
      s.complete();
    };
    final client = await account.connectHost((await account.listHosts()).single);
    final control = await client.mux.open('session/control', const {}).items.first as Map;
    expect(control['value']['projections']['A']['values'], values);
    control['value']['projections']['A']['values']['title'] = 'changed';
    final snap = await client.mux.open('session/follow', request).items.first as Map;
    expect(snap['projections']['values'], values);
    expect(host.openedStreamParams.last['payload'], {
      'args': request,
      'projectionV1': {'gzip': true, 'known': known},
    });
    await expectLater(
      client.mux
          .open('session/follow', {
            'request': {
              'address': {'kind': 'session', 'sessionId': 'B'},
            },
          })
          .items
          .first,
      throwsA(isA<DshRemoteException>()),
    );
    expect((host.openedStreamParams.last['payload'] as Map)['projectionV1'], {'gzip': true});
    await client.close();
  });
  test('remote restore lets the confirmed follow precede optional reads and cancels a deferred stream', () async {
    host.handlers['session/projections'] = (_) => {'ok': true, 'value': base};
    host.onOpen = (s) {
      if (s.endpoint == 'session/follow') s.push(followSnapshot('A'));
    };
    final client = await account.connectHost((await account.listHosts()).single);
    await client.mux.ready();
    final carrier = client.remoteCarrier!;
    final trace = <(String, Map<String, Object?>)>[];
    carrier.syncProbe = (stage, fields) => trace.add((stage, fields));
    carrier.prioritizeRestore();
    final extra = client.projections('A');
    final control = client.mux.open('session/control', const {});
    final sub = control.items.listen((_) {});
    await client.mux.open('session/follow', request).items.first;
    expect(host.calls.where((c) => c.$1 == 'session/projections'), isEmpty);
    expect(host.openedStreamParams.where((m) => m['endpoint'] == 'session/control'), isEmpty);
    await sub.cancel();
    carrier.restoreFinished();
    await extra;
    expect(host.openedStreamParams.where((m) => m['endpoint'] == 'session/control'), isEmpty);
    expect(trace.map((entry) => entry.$1), containsAll(['restore_priority', 'stream_received', 'rpc_received']));
    final started = trace.singleWhere((entry) => entry.$1 == 'stream_start');
    final ack = trace.singleWhere((entry) => entry.$1 == 'stream_open_ack');
    final received = trace.singleWhere((entry) => entry.$1 == 'stream_received');
    expect(ack.$2['request'], started.$2['request']);
    expect(received.$2['request'], started.$2['request']);
    expect(received.$2, containsPair('fragments', 1));
    expect(received.$2['arrivalUs'], isNonNegative);
    await client.close();
  });

  for (final abandon in [true, false]) {
    test('startup reads proceed without a confirmed follow; abandon=$abandon', () async {
      host.handlers['session/projections'] = (_) => {'ok': true, 'value': base};
      final client = await account.connectHost((await account.listHosts()).single);
      await client.mux.ready();
      final carrier = client.remoteCarrier!;
      final released = <Object?>[];
      carrier.syncProbe = (stage, fields) {
        if (stage == 'restore_priority' && fields['phase'] != 'start') released.add(fields['phase']);
      };
      carrier.prioritizeRestore();
      final pending = carrier.pendingRestore!;
      final extra = client.projections('A');
      expect(host.calls.where((c) => c.$1 == 'session/projections'), isEmpty);
      if (abandon) carrier.abandonRestore();
      await pending.timeout(const Duration(seconds: 8));
      expect(await extra, isNotNull);
      expect(released, [abandon ? 'abandoned' : 'deadline']);
      expect(carrier.pendingRestore, isNull);
      await client.close();
    });
  }
  test('late confirmation gets a separate bounded snapshot budget even if no snapshot arrives', () async {
    final client = await account.connectHost((await account.listHosts()).single);
    await client.mux.ready();
    final carrier = client.remoteCarrier!;
    carrier.prioritizeRestore();
    final gate = carrier.pendingRestore!;
    await expectLater(gate.timeout(const Duration(seconds: 4)), throwsA(isA<TimeoutException>()));
    carrier.restoreFollowing();
    expect(carrier.pendingRestore, same(gate));
    await expectLater(gate.timeout(const Duration(seconds: 5)), throwsA(isA<TimeoutException>()));
    carrier.restoreFollowing();
    await gate.timeout(const Duration(seconds: 5));
    expect(carrier.pendingRestore, isNull);
    await client.close();
  });

  test('unadvertised hosts and ordinary short watches retain the full request', () async {
    host.onOpen = (s) {
      s.push(followSnapshot('A'));
      s.complete();
    };
    final client = await account.connectHost((await account.listHosts()).single);
    await client.mux.open('session/follow', request).items.first;
    expect(host.openedStreamParams.last['payload'], {'args': request});
    await client.close();
  });
}
