import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/support/fake_relay.dart';
import '../workspace/support.dart' show FakeWorkspaceHost;

const _remote = HostRef.relay('mac', name: 'Mac');
const _other = HostRef.relay('pc');

Future<SharedPreferences> _seed({HostRef host = HostRef.local, bool autoConnect = true, String? legacyId}) async {
  SharedPreferences.setMockInitialValues({
    ActiveHostController.prefsKey: host.encode(),
    RemoteAutoConnectController.prefsKey: autoConnect,
    'last_session_id': ?legacyId,
  });
  // main() also warms this cache before building the UI. The tests do not
  // manufacture a cold or delayed preferences backend.
  return SharedPreferences.getInstance();
}

Future<void> _settle(ProviderContainer container) async {
  for (var i = 0; i < 16; i++) {
    await Future<void>.value();
    await container.pump();
  }
}

ProviderContainer _open({List<ChatTarget?>? viewed}) {
  final container = ProviderContainer(overrides: [activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
  addTearDown(container.dispose);
  final sub = container.listen(viewedChatProvider, (_, next) => viewed?.add(next), fireImmediately: true);
  addTearDown(sub.close);
  container.read(activeHostProvider);
  return container;
}

Future<void> _rememberRemoteSelection() async {
  final initial = _open();
  await _settle(initial);
  initial.read(activeHostProvider.notifier).select(_remote);
  initial.read(currentSessionProvider.notifier).select('remote-session');
  await initial.read(remoteAutoConnectProvider.notifier).set(false);
  await _settle(initial);
}

class _Host extends FakeWorkspaceHost {
  _Host(String id) {
    seedSession(id, id, DateTime.utc(2026));
  }

  Completer<void>? hold;
  DshException? failure;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'session/list') {
      await hold?.future;
      if (failure case final error?) throw error;
    }
    return super.call(endpoint, args, timeout: timeout);
  }
}

Future<ProviderContainer> _twoHosts(_Host a, _Host b, {List<ChatTarget?>? viewed}) async {
  await _seed();
  final backend = FakeRelayBackend(
    user: const RelayUser(id: 'phone', displayName: 'owner', accountId: 'owner'),
    hosts: [
      for (final h in [_remote, _other]) RelayHost(id: h.id, name: h.id, online: true, fingerprint: h.id),
    ],
  );
  final clients = {_remote: DshClient.withCarrier(a), _other: DshClient.withCarrier(b)};
  for (final client in clients.values) {
    addTearDown(client.close);
    await client.mux.ready();
  }
  final c = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      relayBackendProvider.overrideWithValue(backend),
      activeConnectionProvider.overrideWith((ref) {
        final host = ref.watch(activeHostProvider);
        final client = clients[host];
        return AsyncData(
          client == null ? null : HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id),
        );
      }),
    ],
  );
  addTearDown(c.dispose);
  c.listen(viewedChatProvider, (_, next) => viewed?.add(next), fireImmediately: true);
  c.listen(sessionsProvider, (_, _) {});
  await c.read(relayAccountProvider.future);
  await _settle(c);
  c.read(activeHostProvider.notifier).select(_remote);
  await c.read(sessionsProvider.future);
  c.read(currentSessionProvider.notifier).select('mac-chat');
  c.read(activeHostProvider.notifier).select(_other);
  expect(c.read(currentSessionProvider), isNull);
  await c.read(sessionsProvider.future);
  c.read(currentSessionProvider.notifier).select('pc-chat');
  return c;
}

void main() {
  test('restart offline, switch both ways and restart again without ever connecting', () async {
    await _seed(host: _remote);
    final first = _open();
    await _settle(first);
    first.read(currentSessionProvider.notifier).select('mac-chat');
    first.read(activeHostProvider.notifier).select(_other);
    first.read(currentSessionProvider.notifier).select('pc-chat');
    await _settle(first);

    final second = _open();
    await _settle(second);
    expect(second.read(currentSessionProvider), 'pc-chat');
    second.read(activeHostProvider.notifier).select(_remote);
    await _settle(second);
    expect(second.read(currentSessionProvider), 'mac-chat');
    expect(second.read(warmSessionPreviewProvider)?.id, 'mac-chat');
    final third = _open();
    await _settle(third);
    expect(third.read(currentSessionProvider), 'mac-chat');
    third.read(activeHostProvider.notifier).select(_other);
    await _settle(third);
    expect(third.read(currentSessionProvider), 'pc-chat');
  });

  test('restores a per-host selection written by the previous slot encoding', () async {
    SharedPreferences.setMockInitialValues({
      ActiveHostController.prefsKey: _remote.encode(),
      RemoteAutoConnectController.prefsKey: true,
      'session_by_host.${jsonEncode({'kind': _remote.kind.name, 'id': _remote.id})}': jsonEncode({
        'host': '${_remote.kind.name}:${_remote.id}',
        'sessionId': 'legacy-slot-session',
        'scope': '',
      }),
    });
    final next = _open();
    await _settle(next);
    expect(next.read(activeHostProvider), _remote);
    expect(next.read(currentSessionProvider), 'legacy-slot-session');
  });

  test('two offline restarts and a late restore cannot replace a deliberate choice', () async {
    await _seed(host: _remote);
    final first = _open();
    await _settle(first);
    first.read(currentSessionProvider.notifier).select('old');
    await _settle(first);
    for (var i = 0; i < 2; i++) {
      final next = _open();
      await _settle(next);
      expect(next.read(currentSessionProvider), 'old');
      expect(next.read(warmSessionPreviewProvider)?.id, 'old');
    }
    final next = _open();
    await _settle(next);
    final switcher = next.read(activeHostProvider.notifier);
    switcher.select(_other);
    switcher.select(_remote);
    next.read(currentSessionProvider.notifier).select(null);
    await _settle(next);
    expect(next.read(currentSessionProvider), isNull);
    final reopened = _open();
    await _settle(reopened);
    expect(reopened.read(currentSessionProvider), isNull);
  });

  test('returning to either remote host reopens its last chat, never the other host’s', () async {
    final viewed = <ChatTarget?>[];
    final c = await _twoHosts(_Host('mac-chat'), _Host('pc-chat'), viewed: viewed);
    for (final (host, id) in [(_remote, 'mac-chat'), (_other, 'pc-chat')]) {
      c.read(activeHostProvider.notifier).select(host);
      await c.read(sessionsProvider.future);
      await _settle(c);
      expect(c.read(viewedChatProvider), (host: host, sessionId: id));
    }
    expect(
      viewed.whereType<ChatTarget>(),
      everyElement(anyOf((host: _remote, sessionId: 'mac-chat'), (host: _other, sessionId: 'pc-chat'))),
    );
  });

  test('a late list cannot replace a deliberate new chat or a later host selection', () async {
    final a = _Host('mac-chat');
    final c = await _twoHosts(a, _Host('pc-chat'));
    final hosts = c.read(activeHostProvider.notifier);
    a.hold = Completer<void>();
    hosts.select(_remote);
    await _settle(c);
    expect(c.read(sessionsProvider).isLoading, isTrue);
    expect(c.read(currentSessionProvider), 'mac-chat');
    c.read(currentSessionProvider.notifier).select(null);
    a.hold!.complete();
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
    hosts.select(_other);
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'pc-chat');
    hosts.select(_remote);
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
  });

  test('a lost session is not reopened, even if its ID appears again later', () async {
    final a = _Host('mac-chat');
    final c = await _twoHosts(a, _Host('pc-chat'));
    a.sessions.clear();
    a.hold = Completer<void>();
    c.read(activeHostProvider.notifier).select(_remote);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');
    a.hold!.complete();
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
    a.seedSession('mac-chat', 'replacement', DateTime.utc(2026));
    await c.read(sessionsProvider.notifier).refresh();
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
  });

  test('the same session chosen explicitly is not cleared by the older warm return', () async {
    final a = _Host('mac-chat');
    final c = await _twoHosts(a, _Host('pc-chat'));
    a.hold = Completer<void>();
    a.sessions.clear();
    c.read(activeHostProvider.notifier).select(_remote);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');
    c.read(currentSessionProvider.notifier).select('mac-chat');
    a.hold!.complete();
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');
  });

  test('a rejected list retires a preview, whereas a transport error keeps it read-only', () async {
    final a = _Host('mac-chat');
    final c = await _twoHosts(a, _Host('pc-chat'));
    a.hold = Completer<void>();
    a.failure = const DshTransportException('offline');
    c.read(activeHostProvider.notifier).select(_remote);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');
    a.hold!.complete();
    await expectLater(c.read(sessionsProvider.future), throwsA(isA<DshTransportException>()));
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');

    a.failure = const DshHttpException(403, 'not allowed');
    c.invalidate(sessionsProvider);
    await expectLater(c.read(sessionsProvider.future), throwsA(isA<DshHttpException>()));
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
  });

  test('the same ID under a different account must not restore an old conversation', () async {
    final c = await _twoHosts(_Host('mac-chat'), _Host('pc-chat'));
    final relay = c.read(relayBackendProvider) as FakeRelayBackend;
    relay.user = const RelayUser(id: 'phone', displayName: 'another', accountId: 'another');
    c.invalidate(relayAccountProvider);
    await c.read(relayAccountProvider.future);
    c.read(activeHostProvider.notifier).select(_remote);
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
  });

  test('an account change during a held list retires the already visible preview', () async {
    final a = _Host('mac-chat');
    final c = await _twoHosts(a, _Host('pc-chat'));
    a.hold = Completer<void>();
    c.read(activeHostProvider.notifier).select(_remote);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'mac-chat');

    final relay = c.read(relayBackendProvider) as FakeRelayBackend;
    relay.user = const RelayUser(id: 'phone', displayName: 'another', accountId: 'another');
    c.invalidate(relayAccountProvider);
    await c.read(relayAccountProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
    a.hold!.complete();
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), isNull);
  });

  test('an explicit notification target wins over a saved chat on the same host', () async {
    final a = _Host('mac-chat')..seedSession('newer', 'newer', DateTime.utc(2026));
    final c = await _twoHosts(a, _Host('pc-chat'));
    c.read(activeHostProvider.notifier).select(_remote);
    c.read(currentSessionProvider.notifier).select('newer');
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'newer');
    c.read(activeHostProvider.notifier).select(_other);
    await c.read(sessionsProvider.future);
    await _settle(c);
    c.read(activeHostProvider.notifier).select(_remote);
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(currentSessionProvider), 'newer');
  });

  test('returning to a host with its own external agent does not open a DSH session', () async {
    final c = await _twoHosts(_Host('mac-chat'), _Host('pc-chat'));
    await (await SharedPreferences.getInstance()).setString(AgentBackendChoiceController.keyFor(_remote), 'codex');
    c.read(activeHostProvider.notifier).select(_remote);
    await c.read(sessionsProvider.future);
    await _settle(c);
    expect(c.read(agentBackendChoiceProvider), 'codex');
    expect(c.read(currentSessionProvider), isNull);
  });

  test('a saved remote selection never becomes a local viewed conversation when startup connect is off', () async {
    await _seed();
    await _rememberRemoteSelection();
    final viewed = <ChatTarget?>[];
    final next = _open(viewed: viewed);
    await _settle(next);

    expect(next.read(activeHostProvider), HostRef.local);
    expect(next.read(currentSessionProvider), isNull);
    expect(viewed.whereType<ChatTarget>(), isEmpty);
  });

  test('off, local selection, then another off launch restores the local conversation', () async {
    final prefs = await _seed();
    await _rememberRemoteSelection();
    final local = _open();
    await _settle(local);
    expect(local.read(activeHostProvider), HostRef.local);
    local.read(currentSessionProvider.notifier).select('local-session');
    await _settle(local);
    // Keeping the remembered remote is existing, intentional startup behavior.
    expect(HostRef.decode(prefs.getString(ActiveHostController.prefsKey)), _remote);

    final next = _open();
    await _settle(next);
    expect(next.read(viewedChatProvider), (host: HostRef.local, sessionId: 'local-session'));
  });

  test('a local choice leaves the remote host’s own selection intact', () async {
    await _seed();
    await _rememberRemoteSelection();
    final local = _open();
    await _settle(local);
    local.read(currentSessionProvider.notifier).select('local-session');
    await local.read(remoteAutoConnectProvider.notifier).set(true);
    await _settle(local);

    final viewed = <ChatTarget?>[];
    final next = _open(viewed: viewed);
    await _settle(next);
    expect(next.read(activeHostProvider), _remote);
    expect(next.read(currentSessionProvider), 'remote-session');
    expect(viewed.whereType<ChatTarget>(), everyElement((host: _remote, sessionId: 'remote-session')));
  });

  test('legacy remote ID is not assumed local when the saved host is skipped', () async {
    await _seed(host: _remote, autoConnect: false, legacyId: 'unbound-old-id');
    final next = _open();
    await _settle(next);
    expect(next.read(activeHostProvider), HostRef.local);
    expect(next.read(currentSessionProvider), isNull);
  });

  for (final host in [HostRef.local, _remote]) {
    test('legacy compatibility with an unchanged ${host.kind.name} host', () async {
      await _seed(host: host, legacyId: 'old-id');
      final next = _open();
      await _settle(next);
      expect(next.read(viewedChatProvider), (host: host, sessionId: 'old-id'));
    });
  }

  test('legacy remote restoration waits for the actual host before publishing a viewed target', () async {
    await _seed(host: _remote, legacyId: 'old-id');
    final viewed = <ChatTarget?>[];
    final next = _open(viewed: viewed);
    await _settle(next);
    expect(next.read(viewedChatProvider), (host: _remote, sessionId: 'old-id'));
    expect(viewed.whereType<ChatTarget>(), everyElement((host: _remote, sessionId: 'old-id')));
  });

  test('an early explicit local choice stops a remembered remote conversation too', () async {
    await _seed(host: _remote, legacyId: 'old-id');
    final next = _open();
    next.read(activeHostProvider.notifier).select(HostRef.local);
    await _settle(next);
    expect(next.read(activeHostProvider), HostRef.local);
    expect(next.read(currentSessionProvider), isNull);
  });

  test('an explicit host and session before startup restoration always win', () async {
    await _seed(host: _remote, legacyId: 'old-id');
    final next = _open();
    const chosen = HostRef.ssh('work');
    next.read(activeHostProvider.notifier).select(chosen);
    next.read(currentSessionProvider.notifier).select('chosen-session');
    await _settle(next);
    expect(next.read(viewedChatProvider), (host: chosen, sessionId: 'chosen-session'));
  });

  test('new chat remains cleared across the next launch', () async {
    await _seed(legacyId: 'old-id');
    final current = _open();
    current.read(currentSessionProvider.notifier).select('new-id');
    current.read(currentSessionProvider.notifier).select(null);
    await _settle(current);
    final next = _open();
    await _settle(next);
    expect(next.read(currentSessionProvider), isNull);
  });

  test('enabling startup again without another selection restores the paired remote conversation', () async {
    await _seed();
    await _rememberRemoteSelection();
    final local = _open();
    await _settle(local);
    await local.read(remoteAutoConnectProvider.notifier).set(true);

    final next = _open();
    await _settle(next);
    expect(next.read(viewedChatProvider), (host: _remote, sessionId: 'remote-session'));
  });

  test('an explicit local new chat clears only the local selection', () async {
    await _seed();
    await _rememberRemoteSelection();
    final local = _open();
    await _settle(local);
    local.read(currentSessionProvider.notifier).select(null);
    await local.read(remoteAutoConnectProvider.notifier).set(true);
    await _settle(local);

    final next = _open();
    await _settle(next);
    expect(next.read(activeHostProvider), _remote);
    expect(next.read(currentSessionProvider), 'remote-session');
  });

  test('a relay display-name change does not change the saved conversation owner', () async {
    await _seed();
    final current = _open();
    await _settle(current);
    current.read(activeHostProvider.notifier).select(_remote);
    current.read(currentSessionProvider.notifier).select('remote-session');
    const renamed = HostRef.relay('mac', name: 'Renamed Mac');
    current.read(activeHostProvider.notifier).select(renamed);
    await _settle(current);

    final next = _open();
    await _settle(next);
    expect(next.read(activeHostProvider).name, 'Renamed Mac');
    expect(next.read(viewedChatProvider), (host: renamed, sessionId: 'remote-session'));
  });

  test('disposing a startup before preferences continuations does not publish a target', () async {
    await _seed(host: _remote, legacyId: 'old-id');
    final viewed = <ChatTarget?>[];
    final container = ProviderContainer();
    container.listen(viewedChatProvider, (_, next) => viewed.add(next), fireImmediately: true);
    container.read(activeHostProvider);
    container.dispose();
    for (var i = 0; i < 16; i++) {
      await Future<void>.value();
    }
    expect(viewed, [null]);
  });
}
