part of 'hosts_state.dart';

class PrivateTurnSettings {
  const PrivateTurnSettings._({this.enabled = false, RemotePrivateTurn? config}) : _config = config;

  final bool enabled;
  final RemotePrivateTurn? _config;

  bool get configured => _config != null;
  RemotePrivateTurn? get active => enabled ? _config : null;
}

/// The toggle and its credentials are one secure record. Keeping it out of
/// SharedPreferences also keeps it out of ordinary preference exports.
class PrivateTurnSettingsController extends AsyncNotifier<PrivateTurnSettings> {
  static const storageKey = 'private-turn.v1';

  @override
  Future<PrivateTurnSettings> build() async {
    final store = ref.watch(secretStoreProvider);
    try {
      final raw = await store.read(storageKey);
      final data = raw == null ? null : jsonDecode(raw);
      if (data case {
        'url': final String url,
        'username': final String username,
        'password': final String password,
        'enabled': final bool enabled,
      }) {
        final config = RemotePrivateTurn.tryParse(url: url, username: username, password: password);
        if (config != null) return PrivateTurnSettings._(enabled: enabled, config: config);
      }
    } on Object {
      // An unavailable optional secret leaves automatic routing unchanged.
    }
    return const PrivateTurnSettings._();
  }

  Future<void> save({required bool enabled, RemotePrivateTurn? config}) async {
    final owner = ref;
    final store = owner.read(secretStoreProvider);
    final current = await future;
    if (!owner.mounted) return;
    final next = config ?? current._config;
    if (next == null) {
      if (!enabled) return;
      throw StateError('Private TURN is not configured');
    }
    await store.write(storageKey, jsonEncode({
      'enabled': enabled,
      'url': next.url,
      'username': next.username,
      'password': next.password,
    }));
    if (owner.mounted) state = AsyncData(PrivateTurnSettings._(enabled: enabled, config: next));
  }
}

final privateTurnSettingsProvider = AsyncNotifierProvider<PrivateTurnSettingsController, PrivateTurnSettings>(
  PrivateTurnSettingsController.new,
);
