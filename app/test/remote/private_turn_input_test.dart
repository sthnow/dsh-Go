import 'dart:async';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/remote/private_turn_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show testApp, usePhoneView;

const url = 'turn:relay.example:3478?transport=udp';
const user = 'fixture-user';
const password = 'fixture-credential';
const bundle = '$url\r\n$user\r\n$password';

Future<MemorySecretStore> open(WidgetTester tester) async {
  usePhoneView(tester);
  SharedPreferences.setMockInitialValues({});
  final store = MemorySecretStore();
  await tester.pumpWidget(
    testApp(
      const Scaffold(body: PrivateTurnTile()),
      overrides: [operatingSystemProvider.overrideWithValue('android'), secretStoreProvider.overrideWithValue(store)],
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('private-turn-enabled')));
  await tester.pumpAndSettle();
  return store;
}

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('paste each field on demand, mask the password and save only on confirmation', (tester) async {
    final store = await open(tester);
    final clipboard = ['$url\n', user, '$password\r\n'];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': clipboard.removeAt(0)};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    expect(find.byTooltip('粘贴'), findsNWidgets(3));
    for (var i = 0; i < 3; i++) {
      await tap(tester, find.byTooltip('粘贴').at(i));
    }
    final fields = tester.widgetList<TextField>(find.byType(TextField)).toList();
    expect(fields.map((f) => f.controller!.text), [url, user, password]);
    expect(fields.last.obscureText, isTrue);
    expect(store.values, isEmpty);
    await tap(tester, find.text('保存'));
    expect(store.values.keys, [PrivateTurnSettingsController.storageKey]);
    expect(store.values.values.single, contains(password));
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  });

  testWidgets('paste all fills all three fields without saving, cancelling discards the result', (tester) async {
    final store = await open(tester);
    expect(find.text('扫码'), findsNothing);
    mockClipboard(tester, '$bundle\n');
    await tap(tester, find.text('粘贴全部'));
    expect(tester.widgetList<TextField>(find.byType(TextField)).map((f) => f.controller!.text), [url, user, password]);
    expect(store.values, isEmpty);
    await tap(tester, find.text('取消'));
    expect(store.values, isEmpty);
  });

  testWidgets('a malformed bundle leaves the current form intact', (tester) async {
    final store = await open(tester);
    mockClipboard(tester, 'https://example.org\n$user\n$password');
    await tester.enterText(find.byType(TextField).first, url);
    await tap(tester, find.text('粘贴全部'));
    expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, url);
    expect(tester.widget<TextField>(find.byType(TextField).last).controller!.text, isEmpty);
    expect(store.values, isEmpty);
  });

  testWidgets('paste all accepts LF and saves the exact credentials on confirmation', (tester) async {
    final store = await open(tester);
    mockClipboard(tester, bundle.replaceAll('\r\n', '\n'));
    await tap(tester, find.text('粘贴全部'));
    await tap(tester, find.text('保存'));
    expect(store.values.values.single, contains(password));
    expect(store.values.values.single, contains('"enabled":true'));
  });

  testWidgets('a late paste cannot overwrite typing or escape a dismissed dialog', (tester) async {
    final store = await open(tester);
    final pending = Completer<Map<String, String>>();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' ? pending.future : null,
    );
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tap(tester, find.byTooltip('粘贴').first);
    await tester.enterText(find.byType(TextField).first, url);
    pending.complete({'text': 'late'});
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, url);
    expect(store.values, isEmpty);
  });
}

void mockClipboard(WidgetTester tester, String text) {
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => call.method == 'Clipboard.getData' ? {'text': text} : null,
  );
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
}
