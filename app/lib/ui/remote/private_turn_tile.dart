import 'package:dsh_remote/dsh_remote.dart' show RemotePrivateTurn;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../common/app_dialog.dart';
import '../settings/settings_widgets.dart';

class PrivateTurnTile extends ConsumerStatefulWidget {
  const PrivateTurnTile({super.key});

  @override
  ConsumerState<PrivateTurnTile> createState() => _PrivateTurnTileState();
}

class _PrivateTurnTileState extends ConsumerState<PrivateTurnTile> {
  bool _busy = false;

  Future<void> _change({required bool enabled, required bool edit}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final config = edit
          ? await showAppDialog<RemotePrivateTurn>(context: context, builder: (_) => const _PrivateTurnDialog())
          : null;
      if (!mounted || edit && config == null) return;
      await ref.read(privateTurnSettingsProvider.notifier).save(enabled: enabled, config: config);
    } on Object {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(context.l10n.commonFailedTryAgain)));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(privateTurnSettingsProvider).value;
    final l10n = context.l10n;
    return Column(
      children: [
        SettingsSwitchTile(
          key: const ValueKey('private-turn-enabled'),
          title: l10n.remotePrivateTurnPreference,
          subtitle: l10n.remotePrivateTurnHint,
          value: settings?.enabled ?? false,
          onChanged: settings == null || _busy
              ? null
              : (enabled) => _change(enabled: enabled, edit: enabled && !settings.configured),
        ),
        if (settings?.configured == true)
          SettingsTile(
            title: l10n.remotePrivateTurnEdit,
            onTap: _busy ? null : () => _change(enabled: settings!.enabled, edit: true),
          ),
      ],
    );
  }
}

class _PrivateTurnDialog extends StatefulWidget {
  const _PrivateTurnDialog();

  @override
  State<_PrivateTurnDialog> createState() => _PrivateTurnDialogState();
}

class _PrivateTurnDialogState extends State<_PrivateTurnDialog> {
  final _url = TextEditingController();
  final _user = TextEditingController();
  final _password = TextEditingController();
  bool _invalid = false;

  @override
  void dispose() {
    _url.dispose();
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  void _save() {
    final config = RemotePrivateTurn.tryParse(url: _url.text, username: _user.text, password: _password.text);
    if (config == null) {
      setState(() => _invalid = true);
    } else {
      Navigator.of(context).pop(config);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(l10n.remotePrivateTurnEdit),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _url,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: l10n.remoteServerAddress, hintText: 'turn:relay.example.com:3478'),
          ),
          TextField(
            controller: _user,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: l10n.remoteUsername),
          ),
          TextField(
            controller: _password,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(labelText: l10n.remotePassword),
          ),
          if (_invalid) Text(l10n.remotePrivateTurnInvalid),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: _save, child: Text(l10n.commonSave)),
      ],
    );
  }
}
