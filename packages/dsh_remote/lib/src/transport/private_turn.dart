import 'dart:io' show InternetAddress, InternetAddressType;

import 'peer_connection.dart';

/// An explicitly configured TURN server. Its credentials are local to this
/// device and never go into Remote control frames or diagnostic output.
class RemotePrivateTurn {
  const RemotePrivateTurn._(this.url, this.username, this.password);

  final String url;
  final String username;
  final String password;

  static final _url = RegExp(
    r'^(turns?):([a-z0-9][a-z0-9.-]*|\[[a-f0-9:]+\])(?::([0-9]{1,5}))?(?:\?transport=(udp|tcp))?$',
    caseSensitive: false,
  );
  static final _hostLabel = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$', caseSensitive: false);

  static RemotePrivateTurn? tryParse({required String url, required String username, required String password}) {
    final endpoint = url.trim();
    final user = username.trim();
    final match = _url.firstMatch(endpoint);
    if (match == null || endpoint.length > 300 || user.isEmpty || password.trim().isEmpty) return null;
    final port = match[3] == null ? null : int.parse(match[3]!);
    if (port != null && (port < 1 || port > 65535)) return null;
    if (match[1]!.toLowerCase() == 'turns' && match[4]?.toLowerCase() == 'udp') return null;
    final host = match[2]!;
    final validHost = host.startsWith('[')
        ? InternetAddress.tryParse(host.substring(1, host.length - 1))?.type == InternetAddressType.IPv6
        : host.length <= 253 && host.split('.').every(_hostLabel.hasMatch);
    if (!validHost) return null;
    return RemotePrivateTurn._(endpoint.toLowerCase(), user, password);
  }

  RemoteIceServer get iceServer => RemoteIceServer([url], username: username, credential: password);
}
