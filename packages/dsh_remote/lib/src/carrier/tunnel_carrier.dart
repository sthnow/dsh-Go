// SPDX-FileCopyrightText: 2026 DSH Remote contributors
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.
// dsh_client carrier over an authenticated ds-harness-remote connection: maps
// DshRpc / DshMux onto the Typert Remote tunnel RPCs (`harness.remote.call`,
// `harness.remote.stream.open|close`, `harness.remote.transfer.*`) and events
// (`harness.remote.frame`, `harness.remote.stream.closed`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:dsh_client/dsh_client.dart';

import '../channel/rpc_client.dart';
import '../state.dart';
import '../transport/transport.dart';
import '../util/bytes.dart';

part 'remote_endpoints.dart';
part 'projection_wire.dart';
part 'workspace_download.dart';

/// Omit binary results from diagnostics, including base64 on older Hosts.
const Set<String> base64ResultEndpoints = {
  'workspaceFiles/readBytes',
  'officeToPdf/render',
  'officeKit/render',
  agentBackendsImageEndpoint,
};

String _hostEndpoint(String endpoint, String? version) {
  final relocation = switch (endpoint) {
    'models/catalog' => ('0.2.3-alpha.4', 'session/modelCatalog'),
    'models/initializeDefaultModel' => ('0.2.3-alpha.4', 'session/initializeDefaultModel'),
    'officeKit/render' => ('0.2.2-rc.2', 'officeToPdf/render'),
    'officeKit/generation' => ('0.2.2-rc.2', 'officeToPdf/generation'),
    _ => null,
  };
  // Old Host plugins reject unknown names before the Gateway can report a
  // missing endpoint. Use this connection's authenticated descriptor first.
  if (relocation == null || (version != null && compareSemver(version, relocation.$1) >= 0)) return endpoint;
  return relocation.$2;
}

/// Requests above this go through `harness.remote.transfer.*`.
const int directRemoteCallBytes = 2 * 1024 * 1024;

/// Decoded bytes per transfer chunk.
const int remoteTransferChunkBytes = 512 * 1024;

/// Largest transferred request or response.
const int maxRemoteTransferBytes = 288 * 1024 * 1024;

/// Namespace evidence from the authenticated session; contains no credential.
typedef RemoteCacheOwner = ({
  String origin,
  String deviceId,
  String account,
  String? provider,
  String hostKey,
  String membershipId,
});

/// One live, authenticated connection to a Host, after
/// `harness.transport.describe`.
class RemoteHostSession {
  RemoteHostSession({
    required this.rpc,
    required this.capabilities,
    this.workspaceTypes,
    this.harnessVersion,
    this.hasDsh = true,
    this.gatewayId,
    this.transport = 'relay',
    this.networkDiagnostics,
    this.inspectNetwork,
    this.cacheOwner,
    this.compactHistory,
  });

  final RemoteRpcClient rpc;

  /// `harness.transport.describe` capabilities (`harness.remote.v3`,
  /// `harness.remote.transfer.v1`, `remote.history.compact.v1`,
  /// `harness.terminal.v1`, `dshgo.agents-only.v1`, ...).
  final List<String> capabilities;
  final _projections = _ProjectionWire();
  final _restore = _RestorePriority();
  final Object? workspaceTypes;

  /// Fresh authorized descriptor for this connection, never a cached listing.
  final String? harnessVersion;

  /// False when the Host runs agents-only (no local DSH engine).
  final bool hasDsh;

  /// Agent-host gateway identity reported by `harness.transport.describe`, if any.
  final String? gatewayId;
  final String transport;
  final RemoteCacheOwner? cacheOwner;
  final bool? compactHistory;

  /// Initial payload-free snapshot; [inspectNetwork] refreshes native stats
  /// on demand without sending a health probe or starting a polling timer.
  final RemoteNetworkDiagnostics? networkDiagnostics;
  final Future<RemoteNetworkDiagnostics> Function()? inspectNetwork;

  // Generic transfer support is not evidence of file receipt support.
  bool _hasIssuedReceipt = false;

  bool get supportsTransfer => capabilities.contains('harness.remote.transfer.v1');
  bool get supportsStreamTransfer => capabilities.contains('harness.remote.stream.transfer.v1');

  bool get isClosed => rpc.isClosed;

  Future<void> close() => rpc.close();
}

/// Opens a [RemoteHostSession]; throws [RemoteConnectException].
/// [previous] is the failure of the last attempt (e.g. `TOKEN_EXPIRED`
/// asks the opener to refresh the access token first).
typedef RemoteSessionOpener = Future<RemoteHostSession> Function(RemoteFailure? previous);

/// [DshCarrier] over ds-harness-remote. Unary calls become
/// `harness.remote.call`; each [DshMux] link is one secure connection whose
/// logical streams map to `harness.remote.stream.*`. A lost data plane or
/// refused recovery is reported as link loss, so [DshMux] reconnects (new
/// connection, new `$events` generation, streams reopened) with its backoff.
/// Lease-backed Control recovery keeps this link and its existing streams.
///
/// Differences from the local carrier that callers see:
/// * only [harnessRemoteAllowlist] endpoints (others: `METHOD_NOT_ALLOWED`);
/// * workspace files use the separate [WorkspaceUploadCarrier] protocol;
/// * no uplink items on streams ([supportsUplink] is false);
/// * requests above 2 MiB use chunked transfers (Host must declare
///   `harness.remote.transfer.v1`); the message limit starts at 4 MiB;
/// * Host / tunnel refusals (`METHOD_NOT_ALLOWED`, `RPC_TIMEOUT`,
///   `RATE_LIMITED`, ...) surface as `{ok: false}` [DshRemoteException]s.
class RemoteTunnelCarrier extends DshCarrier
    with _WorkspaceDownload
    implements WorkspaceUploadCarrier, InlineFileUploadCarrier, SessionListCarrier, SessionListSyncCarrier {
  RemoteTunnelCarrier({
    required this.hostId,
    required RemoteSessionOpener open,
    this.callTimeout = const Duration(seconds: 65),
    this.streamControlTimeout = const Duration(seconds: 15),
    this.healthInterval = const Duration(seconds: 25),
    this.healthTimeout = const Duration(seconds: 10),
    DshTracer? tracer,
  }) : _open = open,
       _tracer = tracer;

  final String hostId;
  void Function(String stage, Map<String, Object?> fields)? syncProbe;
  int _diagnosticRequest = 0;

  /// Only a selected remote conversation can reserve the initial receive window.
  void prioritizeRestore() => _session?._restore.start(syncProbe);
  Future<void>? get pendingRestore => _session?._restore.pending;
  void restoreFollowing() => _session?._restore.following();
  void restoreFinished() => _session?._restore.release('snapshot');
  void abandonRestore() => _session?._restore.release('abandoned');
  final RemoteSessionOpener _open;

  /// Ordinary unary deadline. Speech recognition has its own budget.
  @override
  final Duration callTimeout;
  final Duration streamControlTimeout;

  /// `harness.transport.describe` health probe cadence and deadline. The
  /// periodic probe is skipped while the Host keeps sending: a busy channel is
  /// a live one, and a probe queued behind a large transfer on a slow link
  /// could time out and tear down a healthy connection.
  final Duration healthInterval;
  final Duration healthTimeout;
  final DshTracer? _tracer;

  RemoteHostSession? _session;
  bool? _negotiatedCompactHistory;
  Future<RemoteHostSession>? _opening;
  Timer? _health;
  Future<bool>? _probing;
  bool _closed = false;
  RemoteFailure? _lastFailure;
  final StreamController<RemoteFailure> _failures = StreamController.broadcast();
  final StreamController<RemoteHostSession> _sessions = StreamController.broadcast();

  @override
  String get kind => 'remote-relay';

  @override
  String? get hostVersion => _session?.isClosed == false ? _session?.harnessVersion : null;

  @override
  DshTracer? get tracer => _tracer;

  @override
  bool get supportsUplink => false;

  @override
  bool allowsEndpoint(String endpoint) => harnessRemoteAllowlist.contains(endpoint);

  @override
  bool canSendInlineFile(Map<String, Object?> args, int encodedDataBytes) {
    final live = _session;
    if (live != null &&
        !live.isClosed &&
        live.supportsTransfer &&
        (!supportsWorkspaceUpload || live._hasIssuedReceipt)) {
      return true;
    }
    final overhead = utf8ByteLength(jsonEncode(_request('fileUploads/upload', args)));
    return overhead + encodedDataBytes <= directRemoteCallBytes;
  }

  @override
  bool get supportsWorkspaceUpload =>
      !_closed && _session?.isClosed == false && _session!.capabilities.contains('workspace.upload.v1');

  // Absolute protocol bound only. The Host authoritatively checks its current
  // path and supported limit; do not infer either from a claimed P2P session.
  @override
  int get maxWorkspaceUploadBytes => 1024 * 1024 * 1024;

  /// The live connection, if any.
  @override
  RemoteHostSession? get session => _session;

  /// False when the live Host session declared agents-only (no local DSH).
  bool get hasDsh => _session?.hasDsh ?? true;

  /// Agent-host gateway identity reported by the live session, if any.
  String? get gatewayId => _session?.gatewayId;

  /// Capabilities of the live (or last) Host connection.
  List<String> get capabilities => _lastCapabilities;

  /// The representation actually acknowledged for this client, not the switch
  /// which applies to the next connection. Retained during reconnect.
  bool? get negotiatedCompactHistory => _negotiatedCompactHistory;

  @override
  Set<String>? get peerCapabilities => _lastCapabilities.isEmpty ? null : _lastCapabilities.toSet();
  List<String> _lastCapabilities = const [];

  RemoteFailure? get lastFailure => _lastFailure;

  /// Every failed attempt or dropped connection.
  Stream<RemoteFailure> get failures => _failures.stream;

  /// Every newly established connection.
  Stream<RemoteHostSession> get sessions => _sessions.stream;

  bool get isClosed => _closed;

  // ---------------------------------------------------------------------------
  // Connection state (derived from the attached mux + carrier failures)

  final StreamController<RemoteConnectionState> _states = StreamController.broadcast();
  RemoteConnectionState? _state;
  StreamSubscription<DshConnectionState>? _muxStates;
  StreamSubscription<RemoteFailure>? _failureStates;

  /// connecting / connected / reconnecting / failed / closed, with the
  /// failure behind each non-connected state. Requires [attachMux].
  Stream<RemoteConnectionState> get states => _states.stream;

  RemoteConnectionState? get state => _state;

  DshMux? _mux;

  /// Derives [states] from [mux] (the [DshClient.mux] using this carrier).
  void attachMux(DshMux mux) {
    _mux = mux;
    _muxStates?.cancel();
    _failureStates?.cancel();
    void update([Object? _]) => _deriveState(mux);
    _muxStates = mux.states.listen(update);
    _failureStates = failures.listen(update);
    update();
  }

  void _deriveState(DshMux mux) {
    final phase = switch (mux.state) {
      DshConnectionState.idle => null,
      DshConnectionState.connecting => RemoteConnectionPhase.connecting,
      DshConnectionState.connected => RemoteConnectionPhase.connected,
      DshConnectionState.reconnecting => RemoteConnectionPhase.reconnecting,
      DshConnectionState.unauthorized => RemoteConnectionPhase.failed,
      DshConnectionState.closed => RemoteConnectionPhase.closed,
    };
    if (phase == null) return;
    RemoteFailure? failure;
    if (phase != RemoteConnectionPhase.connected && phase != RemoteConnectionPhase.closed) {
      failure = _lastFailure ?? _failureFromError(mux.lastError);
    }
    final previous = _state;
    if (previous != null && previous.phase == phase && previous.failure?.code == failure?.code) {
      return;
    }
    final next = RemoteConnectionState(
      phase,
      hostId: hostId,
      failure: failure,
      transport: phase == RemoteConnectionPhase.connected ? (_session?.transport ?? 'relay') : null,
      at: DateTime.now(),
    );
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  static RemoteFailure? _failureFromError(Object? error) => switch (error) {
    null => null,
    DshCarrierRefusedException(:final code, :final message) => RemoteFailure(code, message, retryable: false),
    DshTransportException(:final cause) when cause is RemoteFailure => cause,
    DshException(:final message) => RemoteFailure('CONNECTION_FAILED', message, retryable: true),
    _ => RemoteFailure('CONNECTION_FAILED', '$error', retryable: true),
  };

  // ---------------------------------------------------------------------------
  // Session management

  Future<RemoteHostSession> _ensureSession() {
    if (_closed) return Future.error(const DshClosedException('remote carrier closed'));
    final current = _session;
    if (current != null && !current.isClosed) return Future.value(current);
    return _opening ??= _openSession().whenComplete(() => _opening = null);
  }

  Future<RemoteHostSession> _openSession() async {
    // A terminal failure (identity mismatch, replaced by another client,
    // signed out, ...) sticks until [reconnect]: never fight over the
    // connection or retry into a refused identity.
    final sticky = _lastFailure;
    if (sticky != null && !sticky.retryable) throw _toDshException(sticky);
    final RemoteHostSession session;
    try {
      session = await _open(_lastFailure);
    } on RemoteConnectException catch (error) {
      _recordFailure(error.failure);
      throw _toDshException(error.failure);
    }
    if (_closed) {
      unawaited(session.close());
      throw const DshClosedException('remote carrier closed');
    }
    _session = session;
    unawaited(session.rpc.done.then((_) => session._restore.release('closed')));
    _negotiatedCompactHistory = session.compactHistory;
    _lastFailure = null;
    _lastCapabilities = session.capabilities;
    unawaited(
      session.rpc.done.then((reason) {
        if (_session == session) {
          _session = null;
          _health?.cancel();
          if (reason.code != 'CLIENT_CLOSED') {
            _recordFailure(RemoteFailure(reason.code, reason.message, retryable: reason.retryable));
          }
        }
      }),
    );
    _startHealth(session);
    if (!_sessions.isClosed) _sessions.add(session);
    return session;
  }

  void _recordFailure(RemoteFailure failure) {
    _lastFailure = failure;
    if (!_failures.isClosed) _failures.add(failure);
  }

  void _startHealth(RemoteHostSession session) {
    _health?.cancel();
    _health = Timer.periodic(healthInterval, (_) {
      if (_session == session && !session.isClosed && session.rpc.sinceInbound >= healthInterval) unawaited(probe());
    });
  }

  /// Checks an established tunnel now; simultaneous checks share one RPC.
  Future<bool> probe({Duration? timeout}) {
    final session = _session;
    if (session == null) return Future.value(true);
    session.rpc.channel.checkControlHealth();
    return _probing ??= _check(session, timeout ?? healthTimeout).whenComplete(() => _probing = null);
  }

  Future<bool> _check(RemoteHostSession session, Duration timeout) async {
    try {
      await session.rpc.call('harness.transport.describe', const <String, Object?>{}, timeout: timeout);
    } on RemoteRpcException catch (error) {
      if (!error.isLocal || _session != session) return true; // a Host answer is a healthy channel
      if (error.code == 'RATE_LIMITED') return true; // No RPC slot was available to send the probe.
      _recordFailure(RemoteFailure('CONNECTION_FAILED', 'Health check failed: ${error.message}', retryable: true));
      await session.close();
      return false;
    }
    return true;
  }

  /// Clears a terminal failure and reconnects now (after the user fixed
  /// the cause: signed in again, re-trusted the Host, or wants this device
  /// to take the connection back).
  void reconnect() {
    _lastFailure = null;
    final mux = _mux;
    if (mux != null) {
      mux.reconnect();
    } else {
      final session = _session;
      if (session != null) unawaited(_closeSession(session));
    }
  }

  Future<void> _closeSession(RemoteHostSession session) async {
    if (_session == session) {
      _session = null;
      _health?.cancel();
    }
    await session.close();
  }

  static DshException _toDshException(RemoteFailure failure) => failure.retryable
      ? DshTransportException('${failure.code}: ${failure.message}', failure)
      : DshCarrierRefusedException(failure.code, failure.message);

  // ---------------------------------------------------------------------------
  // Unary calls

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) =>
      _call(endpoint, args, timeout: timeout);

  @override
  Future<RpcResult> callSessionList(SessionArchiveFilter archivedFilter) =>
      _call('session/list', const {'_request': <String, Object?>{}}, archivedFilter: archivedFilter);

  @override
  Future<RpcResult> callSessionListSync(String? revision) =>
      _call('session/list', const {'_request': <String, Object?>{}}, listSync: true, listSyncRevision: revision);

  static Map<String, Object?> _request(String endpoint, Map<String, Object?> args) => {
    'endpoint': endpoint,
    'payload': {'args': args},
  };

  Future<RpcResult> _call(
    String endpoint,
    Map<String, Object?> args, {
    Duration? timeout,
    SessionArchiveFilter? archivedFilter,
    bool listSync = false,
    String? listSyncRevision,
  }) async {
    if (!allowsEndpoint(endpoint) || _streamEndpoints.contains(endpoint)) {
      return RpcError(
        DshRemoteException('METHOD_NOT_ALLOWED', 'The endpoint $endpoint is not available over ds-harness-remote.', {
          'endpoint': endpoint,
        }),
      );
    }
    final speech = endpoint == 'speech/transcribe';
    final clock = speech && timeout != null ? (Stopwatch()..start()) : null;
    final session = await _ensureSession();
    endpoint = _hostEndpoint(endpoint, session.harnessVersion);
    final deferred = session._restore.waitFor(endpoint);
    if (deferred != null) {
      await deferred;
      if (_closed || !identical(_session, session) || session.isClosed) {
        throw const DshClosedException('Startup connection changed');
      }
    }
    final tracked = syncProbe != null && _startupEndpoints.contains(endpoint);
    final timing = tracked ? (Stopwatch()..start()) : null;
    final trace = tracked ? ++_diagnosticRequest : null;
    if (tracked) syncProbe?.call('rpc_start', {'endpoint': endpoint, 'request': trace});
    final request = _request(endpoint, args);
    final seed = endpoint == 'session/projections' && session.capabilities.contains(_projectionCapability);
    if (seed) {
      request['payload'] = {
        'args': args,
        'projectionV1': const {'gzip': true},
      };
    }
    if (archivedFilter != null && session.capabilities.contains(SessionArchiveFilter.capability)) {
      request['archivedFilter'] = archivedFilter.name;
    }
    if (listSync) {
      if (!session.capabilities.contains(SessionListSyncCarrier.capability)) {
        return const RpcError(DshRemoteException('METHOD_NOT_ALLOWED', 'Versioned session lists are unavailable.'));
      }
      request['listSync'] = {'revision': ?listSyncRevision};
    }
    final privatePayload = speech || endpoint == 'fileUploads/upload' || endpoint == agentBackendsCallEndpoint;
    _tracer?.call(DshTraceEntry('out', 'rpc', {'endpoint': endpoint, if (!privatePayload) 'args': args}));
    final isDsBotCall = endpoint == DsBotRpcTransport.callEndpoint;
    final forceTransfer = isDsBotCall && args['endpoint'] == 'state' && session.supportsTransfer;
    Uint8List? encoded;
    if (forceTransfer || _mayExceedJsonBytes(request, directRemoteCallBytes)) {
      encoded = utf8.encode(jsonEncode(request));
    }
    Object? response;
    try {
      if (endpoint == 'workspaceFiles/readBytes' &&
          _isCompleteWorkspaceRead(args) &&
          session.capabilities.contains('workspace.read.binary.v1')) {
        response = await _readWorkspaceBinary(session, args, timeout ?? callTimeout);
      } else if ((encoded != null && encoded.length > directRemoteCallBytes) || forceTransfer) {
        // A Bot state request may initialize the Bot. Choose transfer before dispatch.
        response = await _callTransferred(session, endpoint, encoded!, timeout, clock: clock);
      } else {
        try {
          final budget = clock != null
              ? _remaining(timeout!, clock)
              : timeout ?? (speech ? _speechTimeout : callTimeout);
          if (timing != null) {
            session.rpc.measureReply(
              request,
              (bytes, decodeUs) => syncProbe?.call('rpc_received', {
                'endpoint': endpoint,
                'request': trace,
                'bytes': bytes,
                'decodeUs': decodeUs,
                'durationMs': timing.elapsedMilliseconds,
              }),
            );
          }
          response = await session.rpc.call('harness.remote.call', request, timeout: budget);
        } on RemoteRpcException catch (error) {
          if (!error.isLocal && _dispatchRefusals.contains(error.code)) {
            return _foldRpcFailure(endpoint, error, direct: true);
          }
          if (error.isLocal ||
              error.code != 'RESPONSE_TOO_LARGE' ||
              !session.supportsTransfer ||
              !_canReplay(endpoint, args)) {
            rethrow;
          }
          // RESPONSE_TOO_LARGE means the first dispatch already ran. Replay
          // only the read-only request through transfer, but preserve the
          // listSync marker so a large list cannot silently become an
          // unversioned full read during replay.
          final replayRequest = listSync
              ? (_request(endpoint, args)..['listSync'] = {'revision': ?listSyncRevision})
              : request;
          final replayBytes = encoded ?? utf8.encode(jsonEncode(replayRequest));
          response = await _callTransferred(session, endpoint, replayBytes, timeout);
        }
      }
    } on RemoteRpcException catch (error) {
      final result = _foldRpcFailure(endpoint, error);
      _tracer?.call(DshTraceEntry('in', 'rpc', {'endpoint': endpoint, 'error': error.code}));
      return result;
    }
    if (seed) {
      if (!identical(_session, session) || session.isClosed) {
        throw const DshClosedException('Projection connection changed');
      }
      final body = asMap(response);
      final id = asString(asMap(args['request'])?['sessionId']);
      if (id != null && body?['ok'] == true && body?['value'] != null) {
        response = {...body!, 'value': session._projections.single(id, body['value'], syncProbe)};
      }
    }
    final result = _parseResult(endpoint, response);
    if (endpoint == 'fileUploads/upload' && result is RpcOk) {
      final receipt = asString(asMap(result.value)?['receiptId']);
      if (receipt != null && receipt.trim().isNotEmpty) session._hasIssuedReceipt = true;
    }
    _tracer?.call(
      DshTraceEntry('in', 'rpc', {
        'endpoint': endpoint,
        if (!privatePayload && !base64ResultEndpoints.contains(endpoint)) 'body': response,
      }),
    );
    return result;
  }

  static const _speechTimeout = Duration(minutes: 3);
  static const _dispatchRefusals = {'METHOD_NOT_ALLOWED', 'gateway/invocation-unavailable'};

  static Duration _remaining(Duration total, Stopwatch clock) {
    final left = total - clock.elapsed;
    if (left <= Duration.zero) {
      throw const RemoteRpcException('RPC_TIMEOUT', 'The remote call timed out.', isLocal: true, retryable: true);
    }
    return left;
  }

  /// Host refusals become `{ok: false}`; local deadline/loss become
  /// [DshTransportException] (the call's outcome is unknown: do not blindly
  /// retry mutations).
  @override
  RpcError _foldRpcFailure(String endpoint, RemoteRpcException error, {bool direct = false}) {
    if (error.isLocal && error.code != 'FRAME_TOO_LARGE' && error.code != 'RATE_LIMITED') {
      throw DshTransportException(
        error.code == 'RPC_TIMEOUT'
            ? '$endpoint timed out over the remote tunnel'
            : 'remote connection lost during $endpoint: ${error.message}',
        error,
      );
    }
    final details = asMapOrEmpty(error.details);
    // An RPC error from transfer.* names a failed transport step, not a
    // pre-dispatch rejection of the enclosed operation. Keep its real code.
    final indirectRefusal = !direct && _dispatchRefusals.contains(error.code);
    return RpcError(
      DshRemoteException(error.code, error.message, {
        if (direct && error.code == 'METHOD_NOT_ALLOWED') 'endpoint': endpoint,
        for (final entry in details.entries)
          if (!indirectRefusal || entry.key != 'endpoint') entry.key: entry.value,
        'remote': true,
        if (error.retryable) 'retryable': true,
      }),
    );
  }

  RpcResult _parseResult(String endpoint, Object? response) {
    final map = asMap(response);
    if (map == null) throw DshProtocolException('$endpoint: invalid remote Gateway result');
    if (map['ok'] == true) {
      return RpcOk(
        map['value'],
        attachments: map['attachments'] is List ? (map['attachments'] as List).cast<Object?>() : const [],
      );
    }
    final error = asMap(map['error']);
    if (map['ok'] == false && error != null && error['code'] is String && error['message'] is String) {
      return RpcError(DshRemoteException(error['code'] as String, error['message'] as String, _serviceDetails(error)));
    }
    throw DshProtocolException('$endpoint: invalid remote Gateway failure');
  }

  Future<Object?> _callTransferred(
    RemoteHostSession session,
    String endpoint,
    Uint8List encoded,
    Duration? timeout, {
    Stopwatch? clock,
  }) async {
    if (!session.supportsTransfer) {
      throw RemoteRpcException(
        'FRAME_TOO_LARGE',
        '$endpoint needs a chunked transfer, which this Host does not support.',
        isLocal: true,
      );
    }
    if (encoded.length > maxRemoteTransferBytes) {
      throw const RemoteRpcException(
        'FRAME_TOO_LARGE',
        'The request exceeds the 288 MiB transfer limit.',
        isLocal: true,
      );
    }
    final rpc = session.rpc;
    final transferId = uuidV7();
    final totalChunks = (encoded.length + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes;
    final speech = endpoint == 'speech/transcribe';
    // The Host starts recognition at commit, after the audio upload.
    final total = timeout ?? _speechTimeout + Duration(seconds: totalChunks > 30 ? totalChunks * 2 : 60);
    final watch = clock ?? (speech ? (Stopwatch()..start()) : null);
    Duration budget({bool commit = false}) {
      if (watch == null) return timeout ?? callTimeout;
      final left = _remaining(total, watch);
      if (commit) return left;
      return left < callTimeout ? left : callTimeout;
    }

    try {
      await rpc.call('harness.remote.transfer.open', {
        'transferId': transferId,
        'totalBytes': encoded.length,
        'totalChunks': totalChunks,
      }, timeout: budget());
      for (var index = 0; index < totalChunks; index++) {
        final start = index * remoteTransferChunkBytes;
        final end = start + remoteTransferChunkBytes < encoded.length
            ? start + remoteTransferChunkBytes
            : encoded.length;
        await rpc.call('harness.remote.transfer.chunk', {
          'transferId': transferId,
          'index': index,
          'data': base64Encode(Uint8List.sublistView(encoded, start, end)),
        }, timeout: budget());
      }
      final committed = asMapOrEmpty(
        await rpc.call('harness.remote.transfer.commit', {'transferId': transferId}, timeout: budget(commit: true)),
      );
      if (committed['kind'] == 'inline') return committed['response'];
      final totalBytes = asInt(committed['totalBytes']);
      final responseChunks = asInt(committed['totalChunks']);
      if (committed['kind'] != 'chunked' ||
          committed['transferId'] != transferId ||
          totalBytes == null ||
          totalBytes <= 0 ||
          totalBytes > maxRemoteTransferBytes ||
          responseChunks != (totalBytes + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes) {
        throw DshProtocolException('$endpoint: invalid remote transfer descriptor');
      }
      final out = BytesBuilder(copy: false);
      for (var index = 0; index < responseChunks!; index++) {
        final chunk = asMapOrEmpty(
          await rpc.call('harness.remote.transfer.read', {'transferId': transferId, 'index': index}, timeout: budget()),
        );
        final data = asString(chunk['data']);
        if (chunk['transferId'] != transferId || chunk['index'] != index || data == null) {
          throw DshProtocolException('$endpoint: out-of-order remote transfer chunk');
        }
        final Uint8List bytes;
        try {
          bytes = base64Decode(data);
        } on FormatException {
          throw DshProtocolException('$endpoint: malformed remote transfer chunk');
        }
        final remaining = totalBytes - index * remoteTransferChunkBytes;
        final expected = remaining < remoteTransferChunkBytes ? remaining : remoteTransferChunkBytes;
        if (bytes.length != expected || !isCanonicalStandardBase64(data, bytes.length)) {
          throw DshProtocolException('$endpoint: non-canonical remote transfer chunk');
        }
        out.add(bytes);
      }
      final bytes = out.takeBytes();
      final decoded = bytes.length > _decodeTransferInBackgroundBytes
          ? await _decodeLargeTransfer(bytes, tryDecodeJson)
          : tryDecodeJson(utf8.decode(bytes));
      if (decoded == null) throw DshProtocolException('$endpoint: remote transfer is not JSON');
      return decoded;
    } finally {
      // An open timeout can follow allocation on the Host. Closing a missing
      // UUID is harmless; keep cleanup on this request's original connection.
      unawaited(
        rpc
            .call('harness.remote.transfer.close', {'transferId': transferId}, timeout: const Duration(seconds: 5))
            .then((_) {}, onError: (Object _) {}),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Workspace files (independent top-level RPCs, not Gateway endpoints).
  // Wire contract: plugin 0.6.2, ds-harness-remote commit 479b943.

  @override
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(String sessionId, List<int> bytes, {required String name}) async {
    final session = _session;
    if (!supportsWorkspaceUpload || session == null) {
      throw const DshRemoteException(
        'WORKSPACE_UPLOAD_UNSUPPORTED',
        'The live Host connection does not support workspace uploads.',
      );
    }
    if (sessionId.isEmpty || sessionId.length > 512) {
      throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload session.');
    }
    if (!_safeWorkspaceUploadName(name)) {
      throw const DshRemoteException('UPLOAD_INVALID_NAME', 'Invalid workspace upload file name.');
    }
    final totalBytes = bytes.length;
    if (totalBytes > maxWorkspaceUploadBytes) {
      throw const DshRemoteException(
        'WORKSPACE_UPLOAD_TOO_LARGE',
        'Workspace uploads exceed the 1 GiB protocol limit.',
      );
    }
    final uploadId = uuidV7();
    final scope = <String, Object?>{'sessionId': sessionId, 'uploadId': uploadId};
    var committed = false;
    try {
      final opened = asMap(
        await _workspaceUploadCall(session, 'workspace.upload.open', {
          ...scope,
          'name': name,
          'totalBytes': totalBytes,
        }),
      );
      final chunkBytes = opened?['chunkBytes'];
      if (opened?['uploadId'] != uploadId || chunkBytes is! int || chunkBytes < 1 || chunkBytes > 64 * 1024) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      for (var offset = 0; offset < totalBytes;) {
        final end = offset + chunkBytes < totalBytes ? offset + chunkBytes : totalBytes;
        final List<int> chunk;
        if (bytes is Uint8List) {
          chunk = Uint8List.sublistView(bytes, offset, end);
        } else {
          final slice = bytes.sublist(offset, end);
          if (slice.any((byte) => byte < 0 || byte > 255)) {
            throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload bytes.');
          }
          chunk = slice;
        }
        final ack = asMap(
          await _workspaceUploadCall(session, 'workspace.upload.chunk', {
            ...scope,
            'offset': offset,
            'data': base64Encode(chunk),
          }),
        );
        if (ack?['uploadId'] != uploadId || ack?['receivedBytes'] != end || ack?['receivedBytes'] is! int) {
          throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload chunk acknowledgement.');
        }
        offset = end;
      }
      final result = asMap(await _workspaceUploadCall(session, 'workspace.upload.commit', scope));
      final finalName = result?['name'];
      if (finalName is! String ||
          // The Host may append the longest collision suffix, ' (9999)'.
          !_safeWorkspaceUploadName(finalName, maxBytes: 227) ||
          result?['path'] != './$finalName' ||
          result?['bytes'] != totalBytes ||
          result?['bytes'] is! int) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload commit result.');
      }
      committed = true;
      return WorkspaceUploadedFile(name: finalName, path: './$finalName', bytes: totalBytes);
    } finally {
      if (!committed) {
        // Even an open timeout can leave an allocation. Never reconnect or
        // replay a mutation; abort only this UUID on its original connection.
        unawaited(
          session.rpc
              .call('workspace.upload.abort', scope, timeout: const Duration(seconds: 5))
              .then((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  Future<Object?> _workspaceUploadCall(RemoteHostSession session, String method, Map<String, Object?> params) async {
    void checkConnection() {
      if (_closed || _session != session || session.isClosed) {
        throw const RemoteRpcException('TRANSPORT_CLOSED', 'The workspace upload connection ended.', isLocal: true);
      }
    }

    try {
      checkConnection();
      final result = await session.rpc.call(method, params, timeout: callTimeout);
      checkConnection();
      return result;
    } on RemoteRpcException catch (error) {
      throw _foldRpcFailure(method, error).error;
    }
  }

  static final RegExp _unsafeWorkspaceNameChars = RegExp(r'[\x00-\x1f\x7f/\\<>:"|?*]');
  static final RegExp _reservedWorkspaceName = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)',
    caseSensitive: false,
  );

  static bool _safeWorkspaceUploadName(String name, {int maxBytes = 220}) =>
      name.isNotEmpty &&
      utf8ByteLength(name) <= maxBytes &&
      name != '.' &&
      name != '..' &&
      !_unsafeWorkspaceNameChars.hasMatch(name) &&
      !name.endsWith('.') &&
      !name.endsWith(' ') &&
      !name.startsWith('.dsh-upload-') &&
      !_reservedWorkspaceName.hasMatch(name);

  // ---------------------------------------------------------------------------
  // Links

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final session = await _ensureSession();
    return _TunnelLink(this, session);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _health?.cancel();
    final session = _session;
    _session = null;
    await session?.close();
    // Let the mux's final `closed` state through before detaching.
    await Future<void>.delayed(Duration.zero);
    await _muxStates?.cancel();
    await _failureStates?.cancel();
    if (_state?.phase != RemoteConnectionPhase.closed && !_states.isClosed) {
      _state = RemoteConnectionState(RemoteConnectionPhase.closed, hostId: hostId, at: DateTime.now());
      _states.add(_state!);
    }
    // Stop publishing now; paused observers own delivery of their final events.
    // Waiting for their done notification would hold up logout and Host changes.
    unawaited(_failures.close());
    unawaited(_sessions.close());
    unawaited(_states.close());
  }
}

/// Remote-specific views of a [DshClient] built by `RemoteAccount.connectHost`.
extension RemoteDshClient on DshClient {
  /// The tunnel carrier, or `null` for a local client.
  RemoteTunnelCarrier? get remoteCarrier => switch (carrier) {
    final RemoteTunnelCarrier remote => remote,
    _ => null,
  };

  bool get isRemote => carrier is RemoteTunnelCarrier;

  /// Connection states of a remote client (`null` for a local one).
  Stream<RemoteConnectionState>? get remoteStates => remoteCarrier?.states;
}

// A service's arbitrary details cannot establish a tunnel-level refusal.
Map<String, Object?> _serviceDetails(Map<String, Object?> error) {
  final details = asMapOrEmpty(error['details']);
  if (error['code'] != 'METHOD_NOT_ALLOWED' || details['remote'] != true) return details;
  return {...details}..remove('remote');
}

/// One secure connection seen as a mux link.
class _TunnelLink implements DshMuxLink {
  _TunnelLink(this._carrier, this._session);

  final RemoteTunnelCarrier _carrier;
  final RemoteHostSession _session;
  final Set<String> _streams = {};
  final _openings = <String, _Opening>{};
  final _initialFrames = <String, ({String label, Stopwatch clock, int request})>{};
  final _deferred = <String>{};
  final Map<String, Future<void>> _pendingFrames = {};
  StreamSubscription<RemoteEvent>? _events;
  DshMuxFrameHandler? _onFrame;
  DshMuxLossHandler? _onLost;
  bool _closed = false;

  RemoteRpcClient get _rpc => _session.rpc;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    _onFrame = onFrame;
    _onLost = onLost;
    _events = _rpc.events.listen(_queueEvent);
    unawaited(
      _rpc.done.then((reason) {
        _lose(
          DshCarrierLostException('remote connection closed (${reason.code}): ${reason.message}'),
          reason.code == 'CLIENT_CLOSED' ? null : DshTransportException('${reason.code}: ${reason.message}', reason),
        );
      }),
    );
  }

  void _lose(DshCarrierLostException failure, Object? cause) {
    if (_closed) return;
    _closed = true;
    unawaited(_events?.cancel());
    _onLost?.call(failure, cause);
  }

  void _emit(Map<String, Object?> frame) {
    if (_closed) return;
    _carrier.tracer?.call(DshTraceEntry('in', 'mux', frame));
    _onFrame?.call(frame);
  }

  void _queueEvent(RemoteEvent event) {
    final streamId = asString(asMap(event.data)?['streamId']);
    if (_closed || streamId == null || !_streams.contains(streamId)) return;
    // Preserve frame/close ordering within one stream without blocking other
    // streams while a large history item is downloaded.
    final arrivedUs = _initialFrames[streamId]?.clock.elapsedMicroseconds;
    final pending = (_pendingFrames[streamId] ?? Future<void>.value())
        .then((_) => _onEvent(event, arrivedUs))
        .catchError((Object error) {
          if (_closed || !_streams.remove(streamId)) return;
          _initialFrames.remove(streamId);
          _closeRemote(streamId);
          _emit({
            'type': 'error',
            'streamId': streamId,
            'error': {
              'code': error is RemoteRpcException ? error.code : 'INVALID_MESSAGE',
              'message': error is RemoteRpcException
                  ? 'Remote stream transfer failed: ${error.code}'
                  : 'Invalid remote frame',
              'details': const <String, Object?>{},
            },
          });
        });
    _pendingFrames[streamId] = pending;
    unawaited(
      pending.then((_) {
        if (identical(_pendingFrames[streamId], pending)) _pendingFrames.remove(streamId);
      }),
    );
  }

  Future<Map<String, Object?>> _readFrame(String streamId, Map<String, Object?> data) async {
    final descriptor = asMap(data['transfer']);
    final id = asString(descriptor?['transferId']);
    if (!_session.supportsStreamTransfer ||
        data.containsKey('value') ||
        descriptor == null ||
        id == null ||
        !RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$').hasMatch(id)) {
      throw const DshProtocolException('Unnegotiated or ambiguous remote stream transfer');
    }
    try {
      final bytes = asInt(descriptor['totalBytes']);
      final chunks = asInt(descriptor['totalChunks']);
      if (descriptor['kind'] != 'chunked' ||
          bytes == null ||
          bytes <= 0 ||
          bytes > maxRemoteTransferBytes ||
          chunks != (bytes + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes) {
        throw const DshProtocolException('Invalid remote stream transfer descriptor');
      }
      final watch = Stopwatch()..start();
      final out = BytesBuilder(copy: false);
      for (var index = 0; index < chunks!; index++) {
        if (_closed || !_streams.contains(streamId)) throw const DshClosedException('Stream cancelled');
        final remainingTime = _carrier.callTimeout - watch.elapsed;
        if (remainingTime <= Duration.zero) throw const DshProtocolException('Remote stream transfer timed out');
        final chunk = asMapOrEmpty(
          await _rpc.call('harness.remote.transfer.read', {'transferId': id, 'index': index}, timeout: remainingTime),
        );
        final text = asString(chunk['data']);
        if (chunk['transferId'] != id || chunk['index'] != index || text == null) {
          throw const DshProtocolException('Out-of-order remote stream transfer');
        }
        final decoded = base64Decode(text);
        final remaining = bytes - index * remoteTransferChunkBytes;
        final expected = remaining < remoteTransferChunkBytes ? remaining : remoteTransferChunkBytes;
        if (decoded.length != expected || !isCanonicalStandardBase64(text, decoded.length)) {
          throw const DshProtocolException('Invalid remote stream transfer chunk');
        }
        out.add(decoded);
      }
      final payload = out.takeBytes();
      final frame = asMap(
        payload.length > _decodeTransferInBackgroundBytes
            ? await _decodeLargeTransfer(payload, jsonDecode)
            : jsonDecode(utf8.decode(payload)),
      );
      if (frame == null ||
          frame['streamId'] != streamId ||
          frame['hasValue'] != true ||
          frame.containsKey('transfer')) {
        throw const DshProtocolException('Invalid transferred remote stream frame');
      }
      return frame;
    } finally {
      // Releases Host backpressure even on malformed data or cancellation.
      try {
        await _rpc.call('harness.remote.transfer.close', {'transferId': id}, timeout: const Duration(seconds: 5));
      } on Object {
        /* The connection may already have gone away. */
      }
    }
  }

  Future<void> _onEvent(RemoteEvent event, int? arrivedUs) async {
    if (_closed) return;
    final data = asMap(event.data);
    final streamId = asString(data?['streamId']);
    if (streamId == null || !_streams.contains(streamId)) return;
    switch (event.event) {
      case 'harness.remote.frame':
        if (data!['hasValue'] != true) return;
        final frame = data.containsKey('transfer') ? await _readFrame(streamId, data) : data;
        if (_closed || !_streams.contains(streamId)) return;
        final first = _initialFrames.remove(streamId);
        if (first != null) {
          _carrier.syncProbe?.call('stream_received', {
            'endpoint': first.label,
            'request': first.request,
            'durationMs': first.clock.elapsedMilliseconds,
            'arrivalUs': arrivedUs,
            'bytes': event.encodedBytes,
            'decodeUs': event.decodeUs,
            'chunked': data.containsKey('transfer'),
            if (event.inboundTiming case final inbound?) ...{
              'fragments': inbound.fragments,
              'assemblyUs': inbound.assemblyUs,
            },
          });
        }
        final opening = _openings.remove(streamId);
        final value = opening == null
            ? frame['value']
            : _session._projections.restore(opening, frame['value'], _carrier.syncProbe);
        _emit({'type': 'item', 'streamId': streamId, 'value': value});
      case 'harness.remote.stream.closed':
        _initialFrames.remove(streamId);
        _openings.remove(streamId);
        _streams.remove(streamId);
        switch (data!['reason']) {
          case 'failed':
            final failure = asMapOrEmpty(data['failure']);
            _emit({
              'type': 'error',
              'streamId': streamId,
              'error': {
                'code': asString(failure['code']) ?? 'internal',
                'message': asString(failure['message']) ?? 'The remote Harness stream failed.',
                'details': _serviceDetails(failure),
              },
            });
          case 'peer-disconnected':
            // The Host tore down this connection's streams: treat as loss.
            _lose(const DshCarrierLostException('remote Host disconnected the stream'), null);
            unawaited(_carrier._closeSession(_session));
          default: // completed, cancelled
            _emit({'type': 'end', 'streamId': streamId});
        }
    }
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (_closed) return;
    if (!_streamEndpoints.contains(endpoint) || !_carrier.allowsEndpoint(endpoint)) {
      scheduleMicrotask(
        () => _emit({
          'type': 'error',
          'streamId': streamId,
          'error': {
            'code': 'METHOD_NOT_ALLOWED',
            'message': 'The stream $endpoint is not available over ds-harness-remote.',
            'details': {'endpoint': endpoint},
          },
        }),
      );
      return;
    }
    final gate = _session._restore.waitFor(endpoint);
    if (gate != null) {
      _deferred.add(streamId);
      unawaited(
        gate.then((_) {
          if (_deferred.remove(streamId) && !_closed && !_session.isClosed) open(streamId, endpoint, payload);
        }),
      );
      return;
    }
    _streams.add(streamId);
    endpoint = _hostEndpoint(endpoint, _session.harnessVersion);
    ({String label, Stopwatch clock, int request})? openingTrace;
    if (_carrier.syncProbe != null && (endpoint == 'session/control' || endpoint == 'session/follow')) {
      final label = asMap(asMap(payload['args'])?['request'])?['activate'] == true ? 'activation' : endpoint;
      _rpc.channel.measureInbound = true;
      openingTrace = (label: label, clock: Stopwatch()..start(), request: ++_carrier._diagnosticRequest);
      _initialFrames[streamId] = openingTrace;
      _carrier.syncProbe?.call('stream_start', {'endpoint': label, 'request': openingTrace.request});
    }
    if (_session.capabilities.contains(_projectionCapability)) {
      final opening = _session._projections.opening(endpoint, payload);
      if (opening != null) {
        _openings[streamId] = opening;
        payload = {...payload, 'projectionV1': opening.options};
      }
    }
    _rpc
        .call('harness.remote.stream.open', {
          'streamId': streamId,
          'endpoint': endpoint,
          'payload': payload,
          if (_session.supportsStreamTransfer) 'transferFrames': true,
        }, timeout: _carrier.streamControlTimeout)
        .then(
          (_) {
            if (_closed || !_streams.contains(streamId) || openingTrace == null) return;
            final trace = openingTrace;
            _carrier.syncProbe?.call('stream_open_ack', {
              'endpoint': trace.label,
              'request': trace.request,
              'durationMs': trace.clock.elapsedMilliseconds,
            });
          },
          onError: (Object error) {
            if (!_streams.remove(streamId)) return;
            if (error is RemoteRpcException && error.isTransportClosed) {
              return; // link loss reports it
            }
            // The Host registers the stream before answering: release the slot.
            _closeRemote(streamId);
            final code = error is RemoteRpcException ? error.code : 'internal';
            final message = error is RemoteRpcException ? error.message : '$error';
            _emit({
              'type': 'error',
              'streamId': streamId,
              'error': {
                'code': code,
                'message': message,
                'details': {
                  if (error is RemoteRpcException && !error.isLocal && code == 'METHOD_NOT_ALLOWED') ...{
                    'endpoint': endpoint,
                    'remote': true,
                  },
                  if (error is RemoteRpcException) ...asMapOrEmpty(error.details),
                },
              },
            });
          },
        );
  }

  void _closeRemote(String streamId) {
    _initialFrames.remove(streamId);
    _openings.remove(streamId);
    if (_rpc.isClosed) return;
    _rpc
        .call('harness.remote.stream.close', {'streamId': streamId}, timeout: _carrier.streamControlTimeout)
        .then((_) {}, onError: (Object _) {});
  }

  @override
  void cancel(String streamId) {
    _deferred.remove(streamId);
    if (!_streams.remove(streamId)) return;
    _closeRemote(streamId);
  }

  @override
  void sendItem(String streamId, Object? value) => throw UnsupportedError('ds-harness-remote streams have no uplink');

  @override
  void endUplink(String streamId) => throw UnsupportedError('ds-harness-remote streams have no uplink');

  @override
  Future<void> close(int code, String reason) async {
    if (_closed) return;
    _closed = true;
    // A link the mux abandons (ready timeout, $events closed, reconnect(),
    // client close) takes its connection with it; the next link is fresh.
    // Detach the session before the first await so an immediate reconnect
    // cannot pick up this closing one.
    final closing = _carrier._closeSession(_session);
    await _events?.cancel();
    await closing;
  }
}

const _decodeTransferInBackgroundBytes = 256 * 1024;

/// Returns `false` only when `utf8.encode(jsonEncode(value)).length` is
/// provably `<= limit` and `value` consists solely of standard JSON values.
/// Any non-standard value, non-finite double, deep nesting, or size upper bound
/// exceeding [limit] returns `true` so the caller performs exact encoding.
bool _mayExceedJsonBytes(Object? value, int limit) {
  var remaining = limit;
  bool walk(Object? node, int depth) {
    if (depth > 64) return true;
    if (node == null) {
      remaining -= 4;
      return remaining < 0;
    }
    if (node is bool) {
      remaining -= 5;
      return remaining < 0;
    }
    if (node is int) {
      remaining -= 21;
      return remaining < 0;
    }
    if (node is double) {
      if (!node.isFinite) return true;
      remaining -= 25;
      return remaining < 0;
    }
    if (node is String) {
      // Every UTF-16 code unit encodes to at most 6 bytes (`\uXXXX`) in JSON.
      remaining -= 2 + node.length * 6;
      return remaining < 0;
    }
    if (node is List) {
      remaining -= 2 + node.length;
      if (remaining < 0) return true;
      for (final item in node) {
        if (walk(item, depth + 1)) return true;
      }
      return false;
    }
    if (node is Map) {
      remaining -= 2 + node.length * 2;
      if (remaining < 0) return true;
      for (final entry in node.entries) {
        final key = entry.key;
        if (key is! String) return true;
        remaining -= 2 + key.length * 6;
        if (remaining < 0) return true;
        if (walk(entry.value, depth + 1)) return true;
      }
      return false;
    }
    return true;
  }

  return walk(value, 0);
}

Future<T> _decodeLargeTransfer<T>(Uint8List bytes, T Function(String) decode) =>
    Isolate.run(() => decode(utf8.decode(bytes)), debugName: 'dsh-transfer-json');
