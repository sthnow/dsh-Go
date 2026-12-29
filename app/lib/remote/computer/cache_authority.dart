import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../secret_store.dart';

/// MAC a DSH instance's login proof with a device-local key. The storage key
/// can distinguish an instance/profile change without persisting a web token
/// or a verifier that could be tested without this app's secure storage.
class GatewayCacheAuthority {
  GatewayCacheAuthority(this.store);
  final SecretStore store;
  Future<List<int>>? _key;

  Future<List<int>> _loadKey() async {
    const name = 'gateway.cache-binding-key';
    final old = await store.read(name);
    if (old != null) {
      final key = base64Decode(old);
      if (key.length != 32) throw const FormatException('Invalid local cache binding key');
      return key;
    }
    final random = Random.secure();
    final key = List<int>.generate(32, (_) => random.nextInt(256));
    await store.write(name, base64Encode(key));
    return key;
  }

  Future<String> bind(String token, int port, String home) async {
    final pending = _key ??= _loadKey();
    try {
      return Hmac(sha256, await pending).convert(utf8.encode(jsonEncode([port, home, token]))).toString();
    } catch (_) {
      if (identical(_key, pending)) _key = null;
      rethrow;
    }
  }
}
