import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemotePrivateTurn;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('private TURN is off until configured and does not load credentials after disabling it', () async {
    final store = MemorySecretStore();
    ProviderContainer open() {
      final c = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(store)]);
      addTearDown(c.dispose);
      return c;
    }

    final container = open();
    final defaults = await container.read(privateTurnSettingsProvider.future);
    expect(defaults.enabled, isFalse);
    expect(defaults.active, isNull);
    final settings = container.read(privateTurnSettingsProvider.notifier);
    await expectLater(settings.save(enabled: true), throwsStateError);
    expect(store.values, isEmpty);

    await settings.save(
      enabled: true,
      config: RemotePrivateTurn.tryParse(url: 'turn:relay.example:3478', username: 'fixture', password: 'fixture-secret'),
    );
    expect((await open().read(privateTurnSettingsProvider.future)).active?.url, 'turn:relay.example:3478');
    await settings.save(enabled: false);
    final after = await open().read(privateTurnSettingsProvider.future);
    expect(after.configured, isTrue);
    expect(after.active, isNull);
    expect(store.values.keys, [PrivateTurnSettingsController.storageKey]);
  });

  test('bad saved records leave automatic routing in place', () async {
    final c = ProviderContainer(overrides: [
      secretStoreProvider.overrideWithValue(MemorySecretStore({PrivateTurnSettingsController.storageKey: '{'})),
    ]);
    addTearDown(c.dispose);
    expect((await c.read(privateTurnSettingsProvider.future)).active, isNull);
  });
}
