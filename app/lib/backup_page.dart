import 'dart:io';

import 'package:flutter/material.dart';

import 'backup.dart';
import 'chat_engine.dart';
import 'l10n.dart';
import 'usage.dart';

/// Shortest passphrase accepted for a new backup, in characters. A backup
/// file can be tried against guesses for as long as someone holds it, and
/// what stands between a guess and the key is one pass of Argon2id: the
/// passphrase has to carry the rest. A backup made before this was 12 opens
/// with whatever it was saved with: nothing is asked of a passphrase that
/// opens one.
const _minPassphrase = 12;

/// Ask for a passphrase: twice for a new backup, once to open one.
Future<String?> _askPassphrase(BuildContext context, {required bool fresh}) =>
    showDialog<String>(
      context: context,
      builder: (context) => _PassphraseDialog(fresh: fresh),
    );

class _PassphraseDialog extends StatefulWidget {
  const _PassphraseDialog({required this.fresh});

  final bool fresh;

  @override
  State<_PassphraseDialog> createState() => _PassphraseDialogState();
}

class _PassphraseDialogState extends State<_PassphraseDialog> {
  final _first = TextEditingController();
  final _second = TextEditingController();
  bool _show = false;
  String? _error;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  void _done() {
    final value = _first.text;
    if (widget.fresh && value.runes.length < _minPassphrase) {
      setState(() => _error = tr.pgAtLeastChars(_minPassphrase));
    } else if (widget.fresh && value != _second.text) {
      setState(() => _error = tr.pgNoMatch);
    } else if (value.isEmpty) {
      setState(() => _error = tr.pgEnterPassphrase);
    } else {
      Navigator.of(context).pop(value);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.fresh ? tr.pgChoosePassphrase : tr.pgPassphrase),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.fresh ? tr.pgBackupEncryptedWith : tr.pgPassphraseChosen),
        const SizedBox(height: 12),
        TextField(
          controller: _first,
          autofocus: true,
          obscureText: !_show,
          enableSuggestions: false,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: tr.pgPassphrase,
            helperText: widget.fresh
                ? tr.pgPassphraseAdvice(_minPassphrase)
                : null,
            helperMaxLines: 3,
            errorText: widget.fresh ? null : _error,
            suffixIcon: IconButton(
              tooltip: _show ? tr.pgHide : tr.pgShow,
              icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
              onPressed: () => setState(() => _show = !_show),
            ),
          ),
          onSubmitted: widget.fresh ? null : (_) => _done(),
        ),
        if (widget.fresh)
          TextField(
            controller: _second,
            obscureText: !_show,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: tr.pgOnceMore,
              errorText: _error,
            ),
            onSubmitted: (_) => _done(),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(tr.pgCancel),
      ),
      FilledButton(onPressed: _done, child: Text(tr.pgContinue)),
    ],
  );
}

/// A dialog that cannot be dismissed, shown while [work] runs.
Future<T> _busy<T>(
  BuildContext context,
  String label,
  Future<T> Function() work,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(width: 20),
            Expanded(child: Text(label)),
          ],
        ),
      ),
    ),
  );
  try {
    return await work();
  } finally {
    navigator.pop();
  }
}

String _problem(Object e) => e is BackupException
    ? e.message
    : e is FileSystemException
    ? tr.pgFileNotReadWritten
    : tr.pgDidNotWork('$e');

/// Choose a backup, ask for its passphrase and restore it. Returns whether
/// the phone now holds what the backup held.
Future<bool> restoreFlow(BuildContext context, ChatEngine engine) async {
  final messenger = ScaffoldMessenger.of(context);
  final picked = await engine.pickBackup();
  if (picked == null || !context.mounted) return false;
  final (path, name) = picked;
  if (engine.conversations.isNotEmpty) {
    final n = engine.conversations.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded),
        title: Text(tr.pgReplaceTitle),
        content: Text(tr.pgRestoreReplaces(name, n)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(tr.pgCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(tr.pgReplace),
          ),
        ],
      ),
    );
    if (!(ok ?? false) || !context.mounted) return false;
  }
  final passphrase = await _askPassphrase(context, fresh: false);
  if (passphrase == null || !context.mounted) return false;
  try {
    await _busy(
      context,
      tr.pgRestoring,
      () => engine.restoreBackup(path, passphrase),
    );
  } on Object catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(_problem(e))));
    return false;
  }
  final n = engine.conversations.length;
  messenger.showSnackBar(SnackBar(content: Text(tr.pgRestored(n))));
  return true;
}

/// Settings → Backup
class BackupPage extends StatefulWidget {
  const BackupPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  bool _withMedia = true;
  (int, int)? _sizes;
  String? _saved;

  @override
  void initState() {
    super.initState();
    widget.engine.backupSizes().then((s) {
      if (mounted) setState(() => _sizes = s);
    }, onError: (Object _) {});
  }

  Future<void> _save() async {
    final messenger = ScaffoldMessenger.of(context);
    final passphrase = await _askPassphrase(context, fresh: true);
    if (passphrase == null || !mounted) return;
    try {
      final name = await _busy(
        context,
        tr.pgSavingBackup,
        () => widget.engine.saveBackup(passphrase, withMedia: _withMedia),
      );
      if (mounted) setState(() => _saved = name);
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(_problem(e))));
    }
  }

  Future<void> _restore() async {
    final navigator = Navigator.of(context);
    if (await restoreFlow(context, widget.engine)) {
      // Every page under this one shows what is no longer there
      navigator.popUntil((route) => route.isFirst);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final sizes = _sizes;
    final saved = _saved;
    Widget note(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 7, right: 10),
            child: Icon(Icons.circle, size: 6, color: scheme.onSurfaceVariant),
          ),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
    return Scaffold(
      appBar: AppBar(title: Text(tr.pgBackup)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Text(tr.pgBackupIntro, style: theme.textTheme.bodyLarge),
            ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              title: Text(tr.pgIncludeMedia),
              subtitle: Text(
                sizes == null
                    ? tr.pgMediaSentReceived
                    : tr.pgBackupSize(
                        usageBytes(_withMedia ? sizes.$2 : sizes.$1),
                      ),
              ),
              value: _withMedia,
              onChanged: (v) => setState(() => _withMedia = v),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: FilledButton.icon(
                onPressed: _save,
                icon: const Icon(Icons.save_alt),
                label: Text(tr.pgSaveBackup),
              ),
            ),
            if (saved != null)
              Container(
                margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Text(
                  tr.pgBackupSaved(saved),
                  style: TextStyle(color: scheme.onSecondaryContainer),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
              child: OutlinedButton.icon(
                onPressed: _restore,
                icon: const Icon(Icons.restore),
                label: Text(tr.pgRestoreBackup),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 28, 24, 8),
              child: Text(tr.pgGoodToKnow, style: theme.textTheme.titleSmall),
            ),
            note(tr.pgBackupNoteAccess),
            note(tr.pgBackupNoteOnePhone),
            note(tr.pgBackupNoteAfter),
            note(tr.pgBackupNoteGroups),
          ],
        ),
      ),
    );
  }
}
