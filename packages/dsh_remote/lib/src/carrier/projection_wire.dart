part of 'tunnel_carrier.dart';

const _projectionCapability = 'remote.session.projection.reuse.v1';
const _projectionLimit = 4 * 1024 * 1024;
typedef _Probe = void Function(String, Map<String, Object?>);

const _secondaryReads = {
  'skills/list',
  'commands/list',
  'pluginManager/listBundles',
  'settings/describe',
  'session/projections',
  'session/control',
};
const _startupEndpoints = {..._secondaryReads, 'session/list', 'session/page'};

/// Only the first restore on a selected, authenticated connection is staged.
/// A stream with no current chat, slow Host or broken snapshot must still start.
class _RestorePriority {
  final _released = Completer<void>();
  Timer? _timer;
  _Probe? _probe;
  bool _following = false;
  final _time = Stopwatch();
  bool get active => _timer != null;
  Future<void>? get pending => active ? _released.future : null;

  void start(_Probe? probe) {
    if (_timer != null || _released.isCompleted) return;
    _probe = probe;
    _time.start();
    // A cold list can take four seconds even when the local baseline hit.
    // Bound unconfirmed restores separately from the first confirmed snapshot.
    _timer = Timer(const Duration(seconds: 6), () => release('deadline'));
    probe?.call('restore_priority', {'phase': 'start'});
  }

  // Only the first online confirmation buys time. Rebuilds cannot renew it.
  void following() {
    if (_timer == null || _following) return;
    _following = true;
    _timer!.cancel();
    _timer = Timer(const Duration(seconds: 8), () => release('deadline'));
    _probe?.call('restore_priority', {'phase': 'following', 'durationMs': _time.elapsedMilliseconds});
  }

  Future<void>? waitFor(String endpoint) {
    if (_timer == null || !_secondaryReads.contains(endpoint)) return null;
    _probe?.call('restore_deferred', {'endpoint': endpoint});
    return _released.future;
  }

  void release(String reason) {
    if (_timer == null) return;
    _timer?.cancel();
    _timer = null;
    _released.complete();
    _time.stop();
    _probe?.call('restore_priority', {'phase': reason, 'durationMs': _time.elapsedMilliseconds});
    _probe = null;
  }
}

/// Keep the exact received cut private. Consumers merge their own copies and
/// may mutate nested lists. No cursor or UI projection is proof of possession.
class _Baseline {
  _Baseline(this.id, this.seq, this.digest, this.json);
  final String id;
  final int seq;
  final String digest;
  final Uint8List json;
  Map<String, Object?> get version => {'asOfSeq': seq, 'digest': digest};
}

class _Opening {
  _Opening(this.endpoint, this.id, this.known, this.activation);
  final String endpoint;
  final String? id;
  final _Baseline? known;
  final bool activation;
  Map<String, Object?> get options => {
    if (!activation) 'gzip': true,
    if (activation) 'activationOnly': true,
    if (known != null) 'known': known!.version,
    if (known != null && endpoint == 'session/control') 'sessionId': known!.id,
  };
}

/// One reference per authenticated transport session, never persisted. A
/// request pins what it offered until its opening frame, even if another wins.
class _ProjectionWire {
  _Baseline? _latest;
  _Opening? opening(String endpoint, Map<String, Object?> payload) {
    if (endpoint == 'session/control') return _Opening(endpoint, null, _latest, false);
    if (endpoint != 'session/follow') return null;
    final request = asMap(asMap(payload['args'])?['request']);
    final address = asMap(request?['address']);
    if (address?['kind'] != 'session') return null;
    final id = asString(address?['sessionId']);
    if (id == null || id.isEmpty) return null;
    final activation =
        request?['activate'] == true && request?['maxMessages'] == 1 && !request!.containsKey('sinceSeq');
    return _Opening(endpoint, id, !activation && _latest?.id == id ? _latest : null, activation);
  }

  Object? single(String id, Object? input, _Probe? probe) => _restoreBlock(id, input, null, probe, 'seed');

  Object? restore(_Opening open, Object? input, _Probe? probe) {
    final frame = asMap(input);
    if (frame == null) return input;
    if (open.endpoint == 'session/control' && frame['type'] == 'baseline') {
      final value = asMap(frame['value']);
      final blocks = asMap(value?['projections']);
      if (blocks == null) return input;
      final restored = <String, Object?>{};
      for (final entry in blocks.entries) {
        restored[entry.key] = _restoreBlock(entry.key, entry.value, open.known, probe, 'control');
      }
      return {
        ...frame,
        'value': {...value!, 'projections': restored},
      };
    }
    if (open.endpoint != 'session/follow' || frame['type'] != 'snapshot') return input;
    final tag = asMap(frame['projectionV1']);
    if (tag == null) return input;
    final header = asMap(frame['header']);
    if (header == null ||
        (header['id'] ?? header['sessionId']) != open.id ||
        (header.containsKey('sessionId') && header['sessionId'] != open.id)) {
      throw const FormatException('Unexpected projection owner');
    }
    if (open.activation && tag['activationOnly'] == true) return input;
    if (open.activation || tag['activationOnly'] == true) throw const FormatException('Unexpected activation frame');
    final copy = {...frame}..remove('projectionV1');
    final block = asMap(copy['projections']);
    if (tag['reuse'] == true && (block != null || frame['cursor'] != tag['asOfSeq'])) {
      throw const FormatException('Invalid projection reference');
    }
    if (tag['reuse'] != true && block == null) throw const FormatException('Missing projection baseline');
    copy['projections'] = _restoreBlock(
      open.id!,
      {if (block == null) 'asOfSeq': frame['cursor'], ...?block, 'projectionV1': tag},
      open.known,
      probe,
      'follow',
    );
    return copy;
  }

  Object? _restoreBlock(String id, Object? input, _Baseline? baseline, _Probe? probe, String source) {
    final block = asMap(input);
    final meta = asMap(block?['projectionV1']);
    if (meta == null) return input;
    final seq = meta['asOfSeq'], digest = meta['digest'];
    if (seq is! int ||
        seq < 0 ||
        seq != block!['asOfSeq'] ||
        digest is! String ||
        digest.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw const FormatException('Invalid projection revision');
    }
    final clock = Stopwatch()..start();
    final compressed = meta['gzipBase64'];
    final reuse = meta['reuse'] == true;
    final decoded = {...block}..remove('projectionV1');
    Uint8List raw;
    if (reuse) {
      if (compressed != null ||
          baseline == null ||
          id != baseline.id ||
          seq != baseline.seq ||
          digest != baseline.digest) {
        _latest = null;
        throw const FormatException('Projection baseline unavailable');
      }
      raw = baseline.json;
    } else if (compressed != null) {
      final length = meta['rawBytes'];
      if (length is! int ||
          length < 1 ||
          length > _projectionLimit ||
          compressed is! String ||
          compressed.length >= length ||
          asMap(block['values'])?.isNotEmpty != false) {
        throw const FormatException('Invalid compressed projection');
      }
      final sink = _BoundedProjection(length);
      final decoder = gzip.decoder.startChunkedConversion(sink);
      final bytes = base64Decode(compressed);
      for (int i = 0; i < bytes.length; i += 1024) {
        decoder.add(Uint8List.sublistView(bytes, i, i + 1024 > bytes.length ? bytes.length : i + 1024));
      }
      decoder.close();
      raw = sink.bytes.takeBytes();
      if (raw.length != length || sha256.convert(raw).toString() != digest) {
        throw const FormatException('Invalid projection data');
      }
    } else {
      if (asMap(block['values']) == null) throw const FormatException('Missing projection values');
      raw = utf8.encode(jsonEncode(block['values']));
    }
    if (reuse || compressed != null) {
      final values = asMap(jsonDecode(utf8.decode(raw)));
      if (values == null) throw const FormatException('Invalid projection values');
      decoded['values'] = values;
    }
    // Dart and JS can serialize numbers differently. Keep serving the complete
    // cut but don't advertise a cache hit when exact UTF-8 can't be reproduced.
    if (raw.length <= _projectionLimit &&
        (source != 'control' || _latest == null || _latest?.id == id) &&
        (reuse || compressed != null || sha256.convert(raw).toString() == digest)) {
      _latest = _Baseline(id, seq, digest, raw);
    }
    probe?.call('projection_decode', {
      'origin': source,
      'mode': reuse
          ? 'reuse'
          : compressed != null
          ? 'gzip'
          : 'full',
      'rawBytes': raw.length,
      'durationUs': clock.elapsedMicroseconds,
    });
    return decoded;
  }
}

class _BoundedProjection implements Sink<List<int>> {
  _BoundedProjection(this.limit);
  final int limit;
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > limit) throw const FormatException('Projection exceeds declared length');
    bytes.add(chunk);
  }

  @override
  void close() {}
}
