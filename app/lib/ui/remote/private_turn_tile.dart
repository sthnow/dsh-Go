import 'package:dsh_remote/dsh_remote.dart' show RemotePrivateTurn;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../common/app_dialog.dart';
import '../common/field_paste.dart';
import '../settings/settings_widgets.dart';
import '../theme/app_icons.dart';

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

class _PrivateTurnDialog extends ConsumerStatefulWidget {
  const _PrivateTurnDialog();

  @override
  ConsumerState<_PrivateTurnDialog> createState() => _PrivateTurnDialogState();
}

class _PrivateTurnDialogState extends ConsumerState<_PrivateTurnDialog> with FieldPaste<_PrivateTurnDialog> {
  final _url = TextEditingController();
  final _user = TextEditingController();
  final _password = TextEditingController();
  String? _error;
  int _revision = 0;

  void _edited(String _) {
    _revision++;
    if (_error != null) setState(() => _error = null);
  }

  Future<void> _paste([TextEditingController? target]) async {
    final revision = ++_revision;
    String? value;
    try {
      value = await readClipboard();
    } on Object {
      if (mounted && revision == _revision) setState(() => _error = context.l10n.statePasteFailed);
      return;
    }
    if (!mounted || revision != _revision || ModalRoute.of(context)?.isCurrent != true) return;
    final text = value?.replaceFirst(RegExp(r'[\r\n]+$'), '');
    if (text == null || text.isEmpty) {
      setState(() => _error = context.l10n.statePasteEmpty);
      return;
    }
    final lines = text.split(RegExp(r'\r\n|\r|\n'));
    if (target != null && lines.length == 1) {
      final field = target == _password ? text : text.trim();
      target.value = TextEditingValue(
        text: field,
        selection: TextSelection.collapsed(offset: field.length),
      );
    } else {
      final config = lines.length == 3
          ? RemotePrivateTurn.tryParse(url: lines[0], username: lines[1], password: lines[2])
          : null;
      if (config == null) {
        setState(() => _error = context.l10n.remotePrivateTurnInvalid);
        return;
      }
      _url.text = config.url;
      _user.text = config.username;
      _password.text = config.password;
    }
    _edited(text);
  }

  Widget _pasteButton(TextEditingController target) => IconButton(
    tooltip: context.l10n.commonPaste,
    icon: const Icon(AppIcons.paste, size: 20),
    onPressed: () => _paste(target),
  );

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
      setState(() => _error = context.l10n.remotePrivateTurnInvalid);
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
        spacing: 10,
        children: [
          OutlinedButton.icon(
            onPressed: _paste,
            icon: const Icon(AppIcons.paste),
            label: Text(l10n.remotePrivateTurnPasteAll),
          ),
          TextField(
            controller: _url,
            onChanged: _edited,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: l10n.remoteServerAddress,
              hintText: 'turn:relay.example.com:3478',
              suffixIcon: _pasteButton(_url),
            ),
          ),
          TextField(
            controller: _user,
            onChanged: _edited,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: l10n.remoteUsername, suffixIcon: _pasteButton(_user)),
          ),
          TextField(
            controller: _password,
            onChanged: _edited,
            obscureText: true,
            enableIMEPersonalizedLearning: false,
            autocorrect: false,
            enableSuggestions: false,
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(labelText: l10n.remotePassword, suffixIcon: _pasteButton(_password)),
          ),
          if (_error case final message?) Text(message),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: _save, child: Text(l10n.commonSave)),
      ],
    );
  }
}
