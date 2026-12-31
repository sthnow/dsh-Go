import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../diagnostics/sync_diagnostics.dart';
import '../remote/cache/remote_data_cache.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'read_list_epoch.dart';

enum ListConsumer { background, alerts, runs, drawer, refresh }

final sessionListReadsProvider = Provider((ref) {
  final reads = SessionListReads(ref);
  ref.onDispose(reads.invalidate);
  return reads;
});

/// One confirmed, unfiltered network read, never a display cache or a durable permission.
class SessionListReads {
  SessionListReads(this._ref) : _diagnostics = _ref.read(syncDiagnosticsProvider);
  final Ref _ref;
  final SyncDiagnostics _diagnostics;
  int _serial = 0;
  _Read? _pending;

  void invalidate() {
    _pending?.close();
    _pending = null;
  }

  Future<List<SessionSummary>> rows(DshClient client, ListConsumer source) async => (await read(client, source)).rows;

  Future<SessionListSnapshot> read(DshClient client, ListConsumer source) async {
    final generation = client.mux.generation;
    final host = _ref.read(activeHostProvider);
    final connection = _ref.read(activeConnectionProvider).value;
    final selected =
        identical(connection?.client, client) && connection?.kind == host.kind && connection?.hostId == host.id;
    // A passive listener can still be attached to the retiring host during a switch.
    if (!selected && source != ListConsumer.drawer && source != ListConsumer.refresh) {
      return SessionListSnapshot(rows: await client.listSessions());
    }
    final epoch = _ref.read(readListCredentialEpochProvider);
    final scope = _ref.read(remoteCacheScopeProvider);
    final disk = _ref.read(remoteDataCacheProvider);
    final prior = _pending;
    final share =
        selected && !host.isLocal && !host.isThisComputer && generation != null && source != ListConsumer.refresh;
    if (share &&
        prior != null &&
        identical(prior.client, client) &&
        identical(prior.generation, generation) &&
        prior.host == host &&
        prior.epoch == epoch &&
        prior.scope == scope &&
        identical(prior.disk, disk) &&
        prior.sources.add(source)) {
      _diagnostics.record('list_consumer', {
        'origin': source.name,
        'request': prior.id,
        'action': prior.finished ? 'reuse' : 'join',
      });
      return source == ListConsumer.drawer
          ? prior.result
          : _confirm(prior.result, client, generation, epoch, scope, disk, host);
    }
    invalidate();
    final id = ++_serial;
    _diagnostics.record('list_consumer', {'origin': source.name, 'request': id, 'action': 'send'});
    // The drawer has its own sequence and retirement fences (including the
    // offline preview). Do not turn an obsolete build into a connection error.
    final result = _fetch(client, scope, disk, generation, epoch);
    if (!share) return result;
    final flight = _Read(id, client, generation, host, epoch, scope, disk, {source}, result);
    _pending = flight;
    void retire() {
      if (identical(_pending, flight)) invalidate();
    }

    flight.events = client.hostEvents.listen(
      (event) {
        if (event is HostReadyEvent ||
            event is SessionAddedEvent ||
            event is SessionRemovedEvent ||
            event is SessionStatusEvent ||
            event is SessionActivityEvent ||
            event is CredentialUpdatedEvent ||
            event is UnknownHostEvent && event.event == 'credentials/record-updated') {
          retire();
        }
      },
      onError: (_) => retire(),
      onDone: retire,
    );
    try {
      final confirmed = source == ListConsumer.drawer
          ? await result
          : await _confirm(result, client, generation, epoch, scope, disk, host);
      // Android's active-link callback can arrive one frame after the other subscribers.
      if (identical(_pending, flight)) {
        flight.finished = true;
        flight.timer = Timer(const Duration(milliseconds: 900), retire);
      }
      return confirmed;
    } catch (_) {
      retire();
      rethrow;
    }
  }

  Future<SessionListSnapshot> _confirm(
    Future<SessionListSnapshot> result,
    DshClient client,
    MuxGeneration? generation,
    int epoch,
    String scope,
    RemoteDataCache disk,
    HostRef host,
  ) async {
    final confirmed = await result;
    if (!_ref.mounted ||
        _ref.read(activeHostProvider) != host ||
        !identical(disk, _ref.read(remoteDataCacheProvider)) ||
        scope != _ref.read(remoteCacheScopeProvider) ||
        epoch != _ref.read(readListCredentialEpochProvider) ||
        generation != null && !identical(generation, client.mux.generation)) {
      throw const DshClosedException('Session list owner changed');
    }
    return confirmed;
  }

  Future<SessionListSnapshot> _fetch(
    DshClient client,
    String scope,
    RemoteDataCache disk,
    MuxGeneration? generation,
    int epoch,
  ) async {
    final started = Stopwatch()..start();
    final base = scope.isNotEmpty && disk.enabled && client.supportsSessionListDelta
        ? await disk.readSessionSnapshot(scope)
        : null;
    _diagnostics.record('list_cache_read', {
      'enabled': disk.enabled,
      'delta': client.supportsSessionListDelta,
      'durationMs': started.elapsedMilliseconds,
      'hit': base != null,
    });
    if (!_ref.mounted ||
        !identical(disk, _ref.read(remoteDataCacheProvider)) ||
        scope != _ref.read(remoteCacheScopeProvider) ||
        epoch != _ref.read(readListCredentialEpochProvider) ||
        generation != null && !identical(generation, client.mux.generation)) {
      throw const DshClosedException('Session list owner changed');
    }
    final network = Stopwatch()..start();
    _diagnostics.record('list_rpc_start', {'baseline': base != null});
    try {
      final result = scope.isEmpty
          ? SessionListSnapshot(rows: await client.listSessions())
          : await client.syncSessionList(base: base);
      _diagnostics.record('list_rpc_result', {
        'durationMs': network.elapsedMilliseconds,
        'rows': result.rows.length,
        'versioned': result.revision != null,
      });
      return result;
    } on Object {
      _diagnostics.record('list_rpc_failed', {'durationMs': network.elapsedMilliseconds});
      rethrow;
    }
  }
}

class _Read {
  _Read(this.id, this.client, this.generation, this.host, this.epoch, this.scope, this.disk, this.sources, this.result);
  final DshClient client;
  final int id;
  final MuxGeneration generation;
  final HostRef host;
  final int epoch;
  final String scope;
  final RemoteDataCache disk;
  final Set<ListConsumer> sources;
  final Future<SessionListSnapshot> result;
  bool finished = false;
  Timer? timer;
  late final StreamSubscription<HostEvent> events;

  void close() {
    timer?.cancel();
    unawaited(events.cancel());
  }
}
