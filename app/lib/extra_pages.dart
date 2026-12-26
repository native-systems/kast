// Screens for the optional second layer of encryption: the choice of a layer
// for one contact, and the user's own OpenPGP key.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';
import 'extra_layer.dart';
import 'l10n.dart';

const _pad = EdgeInsets.symmetric(horizontal: 20);

void _say(BuildContext context, String text) {
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

Future<void> _copy(BuildContext context, String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) _say(context, tr.pgPublicKeyCopied);
}

/// Ask for one or two pieces of text. Returns null when cancelled. With
/// [secret], the first is something to keep to oneself: a shared secret or
/// a private key. It is hidden as it is typed or pasted, until asked for.
Future<(String, String)?> _ask(
  BuildContext context, {
  required String title,
  required String hint,
  required String label,
  String? secondLabel,
  String? action,
  bool lines = false,
  bool secret = false,
}) => showDialog<(String, String)>(
  context: context,
  builder: (context) => _AskDialog(
    title: title,
    hint: hint,
    label: label,
    secondLabel: secondLabel,
    action: action ?? tr.pgSave,
    lines: lines,
    secret: secret,
  ),
);

class _AskDialog extends StatefulWidget {
  const _AskDialog({
    required this.title,
    required this.hint,
    required this.label,
    required this.secondLabel,
    required this.action,
    required this.lines,
    required this.secret,
  });

  final String title;
  final String hint;
  final String label;
  final String? secondLabel;
  final String action;
  final bool lines;
  final bool secret;

  @override
  State<_AskDialog> createState() => _AskDialogState();
}

class _AskDialogState extends State<_AskDialog> {
  final _first = TextEditingController();
  final _second = TextEditingController();
  late bool _hidden = widget.secret;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  /// A hidden field has one line, and a key of several lines would lose
  /// its line ends to an edit there: such a one is pasted, or shown first
  bool get _pasteOnly => _hidden && widget.lines;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.hint, style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 16),
          TextField(
            controller: _first,
            autofocus: !_pasteOnly,
            readOnly: _pasteOnly,
            obscureText: _hidden,
            // Not for the keyboard to learn
            keyboardType: widget.secret && !(widget.lines && !_hidden)
                ? TextInputType.visiblePassword
                : null,
            autocorrect: false,
            enableSuggestions: false,
            minLines: 1,
            maxLines: widget.lines && !_hidden ? 5 : 1,
            style: widget.lines
                ? const TextStyle(fontFamily: 'monospace', fontSize: 12)
                : null,
            decoration: InputDecoration(
              labelText: widget.label,
              helperText: _pasteOnly ? tr.pgHiddenPasteHint : null,
              helperMaxLines: 2,
              border: const OutlineInputBorder(),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.secret)
                    IconButton(
                      tooltip: _hidden ? tr.pgShow : tr.pgHide,
                      icon: Icon(
                        _hidden
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      onPressed: () => setState(() => _hidden = !_hidden),
                    ),
                  IconButton(
                    tooltip: tr.pgPasteFromClipboard,
                    icon: const Icon(Icons.content_paste_go),
                    onPressed: () async {
                      final data = await Clipboard.getData(
                        Clipboard.kTextPlain,
                      );
                      if (mounted) _first.text = data?.text?.trim() ?? '';
                    },
                  ),
                ],
              ),
            ),
          ),
          if (widget.secondLabel != null) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _second,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: widget.secondLabel,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(tr.pgCancel),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop((_first.text, _second.text)),
        child: Text(widget.action),
      ),
    ],
  );
}

/// Ask before a key is replaced or given up, showing which: the
/// fingerprint of the one in use as [current], of the one to come as
/// [next]. Returns whether the answer was yes.
Future<bool> _confirmKeys(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
  String? current,
  String? next,
}) async {
  Widget key(String label, String value, Key id) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: Theme.of(context).textTheme.labelMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          key: id,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(fontFamily: 'monospace'),
        ),
      ],
    ),
  );
  final sure = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(body),
            if (current != null)
              key(tr.pgKeyInUse, current, const ValueKey('key-current')),
            if (next != null)
              key(tr.pgNewKey, next, const ValueKey('key-next')),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(tr.pgCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(action),
        ),
      ],
    ),
  );
  return sure ?? false;
}

Widget _title(BuildContext context, String title) => Padding(
  padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
  child: Text(
    title,
    style: Theme.of(context).textTheme.labelLarge?.copyWith(
      color: Theme.of(context).colorScheme.primary,
      fontWeight: FontWeight.w600,
    ),
  ),
);

Widget _note(BuildContext context, String text, {bool warn = false}) {
  final scheme = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: warn ? scheme.error : scheme.onSurfaceVariant),
    ),
  );
}

Widget _fingerprint(BuildContext context, String value) => Text(
  value,
  style: Theme.of(context).textTheme.bodyMedium
      ?.copyWith(fontFamily: 'monospace'),
);

/// The second layer of encryption for one contact
class ExtraPage extends StatefulWidget {
  const ExtraPage({required this.engine, required this.conv, super.key});

  final ChatEngine engine;
  final Conversation conv;

  @override
  State<ExtraPage> createState() => _ExtraPageState();
}

class _ExtraPageState extends State<ExtraPage> {
  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conv;

  String? _ownKem;
  String? _peerFingerprint;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final own = conv.extraKind == 'mlkem'
        ? base64.encode(await engine.kemOwnPublic(conv))
        : null;
    final peer = await engine.extraPeerFingerprint(conv);
    if (mounted) {
      setState(() {
        _ownKem = own;
        _peerFingerprint = peer;
      });
    }
  }

  Future<void> _apply(String? kind, {String? secret, String? peerKey}) async {
    final error = await engine.setExtra(
      conv,
      kind,
      secret: secret,
      peerKey: peerKey,
    );
    if (!mounted) return;
    if (error != null) _say(context, error);
    await _refresh();
  }

  /// The fingerprint of a public key someone gave, or null if it is none
  Future<String?> _fingerprintOf(String kind, String key) async {
    try {
      if (kind == 'mlkem') {
        final raw = kemParse(key);
        return raw == null ? null : kemFingerprint(raw);
      }
      return (await compute(pgpPublicInfo, key)).fingerprint;
    } on Object {
      return null;
    }
  }

  /// Leaving a layer removes what was set up for it from this phone: the
  /// secret, or the contact's key. Not something for a single tap.
  Future<bool> _leave(String? kind) async {
    final now = conv.extraKind;
    if (now == null) return true;
    final current = await engine.extraPeerFingerprint(conv);
    if (!mounted) return false;
    final off = kind == null;
    final body = now == 'psk'
        ? off
              ? tr.pgExtraOffSecretLost(conv.name)
              : tr.pgExtraChangeSecretLost(conv.name)
        : conv.extraPeerKey == null
        ? off
              ? tr.pgExtraOffSetupLost(conv.name)
              : tr.pgExtraChangeSetupLost(conv.name)
        : off
        ? tr.pgExtraOffKeyLost(conv.name)
        : tr.pgExtraChangeKeyLost(conv.name);
    return _confirmKeys(
      context,
      title: off ? tr.pgTurnExtraOff : tr.pgChangeExtraKind,
      body: body,
      current: current,
      action: off ? tr.pgTurnOff : tr.pgChange,
    );
  }

  /// Set the contact's public key. Where there is one already, the two are
  /// shown side by side first: a key that arrives in the chat is easily
  /// taken, and messages are sealed for whoever holds it.
  Future<void> _setTheirKey(String kind, String key) async {
    if (conv.extraKind == kind && conv.extraPeerKey != null) {
      final next = await _fingerprintOf(kind, key);
      final current = await engine.extraPeerFingerprint(conv);
      if (!mounted) return;
      if (next == null) {
        _say(
          context,
          kind == 'pgp' ? tr.pgNotPgpPublicKey : tr.pgNotMlkemPublicKey,
        );
        return;
      }
      if (next == current) {
        _say(context, tr.pgKeyAlreadyInUse);
        return;
      }
      final sure = await _confirmKeys(
        context,
        title: tr.pgReplaceKeyTitle(conv.name),
        body: tr.pgReplaceKeyBody(conv.name),
        current: current ?? tr.pgCouldNotBeRead,
        next: next,
        action: tr.pgReplace,
      );
      if (!sure || !mounted) return;
    }
    await _apply(kind, peerKey: key);
  }

  Future<void> _choose(String? kind) async {
    if (kind == conv.extraKind) return;
    if (!await _leave(kind) || !mounted) return;
    if (kind == 'psk') {
      await _askSecret();
    } else if (kind == 'pgp' && engine.pgpKey == null) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => PgpKeyPage(engine: engine)),
      );
      if (engine.pgpKey != null) await _apply('pgp');
    } else {
      await _apply(kind);
    }
  }

  Future<void> _askSecret() async {
    final answer = await _ask(
      context,
      title: tr.pgSharedSecret,
      hint: tr.pgSharedSecretHint(conv.name),
      label: tr.pgSecret,
      secret: true,
    );
    if (answer != null) await _apply('psk', secret: answer.$1);
  }

  Future<void> _pasteTheirKey(String kind) async {
    final answer = await _ask(
      context,
      title: tr.pgTheirPublicKey(conv.name),
      hint: kind == 'pgp'
          ? tr.pgPastePgpKey(conv.name)
          : tr.pgPasteMlkemKey(conv.name),
      label: tr.pgPublicKey,
      lines: true,
    );
    if (answer != null && answer.$1.trim().isNotEmpty) {
      await _setTheirKey(kind, answer.$1);
    }
  }

  Future<void> _ownSeed() async {
    final answer = await _ask(
      context,
      title: tr.pgOwnKeyPairTitle,
      hint: tr.pgOwnSeedHint(conv.name),
      label: tr.pgSeed,
      lines: true,
      secret: true,
    );
    if (answer == null) return;
    final error = await engine.setKemSeed(conv, answer.$1);
    if (!mounted) return;
    _say(context, error ?? tr.pgKeyPairReplaced);
    await _refresh();
  }

  Future<void> _send(String key) async {
    if (engine.link != Link.online) {
      _say(context, tr.pgConnectFirstToSend);
      return;
    }
    unawaited(engine.sendKey(conv, key));
    _say(context, tr.pgPublicKeySentTo(conv.name));
  }

  List<Widget> _theirKey(String kind) {
    final sent = engine.keyTheySent(conv, kind);
    final set = conv.extraPeerKey != null;
    return [
      _title(context, tr.pgTheirPublicKey(conv.name)),
      if (set)
        ListTile(
          contentPadding: _pad,
          leading: const Icon(Icons.key_outlined),
          title: Text(tr.pgFingerprint),
          subtitle: _fingerprint(context, _peerFingerprint ?? '…'),
        )
      else
        _note(context, tr.pgKeyNotSet, warn: true),
      if (set) _note(context, tr.pgCompareFingerprint(conv.name)),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
        child: Wrap(
          spacing: 8,
          children: [
            if (sent != null)
              FilledButton.tonal(
                onPressed: () => _setTheirKey(kind, sent),
                child: Text(tr.pgUseTheirKey),
              ),
            OutlinedButton(
              onPressed: () => _pasteTheirKey(kind),
              child: Text(tr.pgPasteKey),
            ),
          ],
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final kind = conv.extraKind;
      final own = _ownKem;
      final pgp = engine.pgpInfo;
      return Scaffold(
        appBar: AppBar(title: Text(tr.pgExtraEncryption)),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              _note(context, tr.pgExtraIntro(conv.name)),
              RadioGroup<String>(
                groupValue: kind ?? 'off',
                onChanged: (v) => _choose(v == 'off' ? null : v),
                child: Column(
                  children: [
                    RadioListTile<String>(
                      value: 'off',
                      title: Text(tr.pgExtraOff),
                      subtitle: Text(tr.pgStandardOnly),
                    ),
                    RadioListTile<String>(
                      value: 'psk',
                      title: Text(tr.pgSharedSecret),
                      subtitle: Text(tr.pgSharedSecretAbout),
                    ),
                    RadioListTile<String>(
                      value: 'mlkem',
                      title: Text(tr.pgPostQuantumKeys),
                      subtitle: Text(tr.pgPostQuantumAbout),
                    ),
                    RadioListTile<String>(
                      value: 'pgp',
                      title: Text(tr.pgOpenPgpKeys),
                      subtitle: Text(tr.pgOpenPgpAbout),
                    ),
                  ],
                ),
              ),
              if (kind == 'psk') ...[
                _title(context, tr.pgSharedSecret),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.password),
                  title: Text(tr.pgSecretIsSet),
                  subtitle: Text(tr.pgSecretKept),
                  trailing: TextButton(
                    onPressed: _askSecret,
                    child: Text(tr.pgChange),
                  ),
                ),
              ],
              if (kind == 'mlkem') ...[
                _title(context, tr.pgYourPublicKey),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.key_outlined),
                  title: Text(tr.pgFingerprint),
                  subtitle: _fingerprint(
                    context,
                    own == null ? '…' : kemFingerprint(base64.decode(own)),
                  ),
                ),
                if (own != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: () => _send('$kemPrefix$own'),
                          child: Text(tr.pgSendInChat),
                        ),
                        OutlinedButton(
                          onPressed: () => _copy(context, '$kemPrefix$own'),
                          child: Text(tr.pgCopy),
                        ),
                        TextButton(
                          onPressed: _ownSeed,
                          child: Text(tr.pgUseMyKeyPair),
                        ),
                      ],
                    ),
                  ),
                ..._theirKey('mlkem'),
              ],
              if (kind == 'pgp') ...[
                _title(context, tr.pgYourOpenPgpKey),
                if (pgp == null)
                  _note(context, tr.pgNoOpenPgpKey, warn: true)
                else ...[
                  ListTile(
                    contentPadding: _pad,
                    leading: const Icon(Icons.key_outlined),
                    title: Text(pgp.user.isEmpty ? tr.pgFingerprint : pgp.user),
                    subtitle: _fingerprint(context, pgp.fingerprint),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: () => _send(pgp.publicArmored),
                          child: Text(tr.pgSendInChat),
                        ),
                        OutlinedButton(
                          onPressed: () => _copy(context, pgp.publicArmored),
                          child: Text(tr.pgCopy),
                        ),
                      ],
                    ),
                  ),
                ],
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.manage_accounts_outlined),
                  title: Text(tr.pgManageOpenPgpKey),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => PgpKeyPage(engine: engine),
                    ),
                  ),
                ),
                ..._theirKey('pgp'),
              ],
              if (kind != null) ...[
                _title(context, tr.pgGoodToKnow),
                _note(context, tr.pgLayerCovers),
                if (kind == 'mlkem') _note(context, tr.pgMlkemSize),
              ],
            ],
          ),
        ),
      );
    },
  );
}

/// The user's own OpenPGP key, used with every contact set to OpenPGP
class PgpKeyPage extends StatefulWidget {
  const PgpKeyPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<PgpKeyPage> createState() => _PgpKeyPageState();
}

class _PgpKeyPageState extends State<PgpKeyPage> {
  ChatEngine get engine => widget.engine;
  bool _busy = false;

  Future<void> _run(Future<String?> Function() work, String done) async {
    setState(() => _busy = true);
    final error = await work();
    if (!mounted) return;
    setState(() => _busy = false);
    _say(context, error ?? done);
  }

  Future<void> _create() async {
    final answer = await _ask(
      context,
      title: tr.pgCreatePgpKeyTitle,
      hint: tr.pgKeyNameHint,
      label: tr.pgNameOnKey,
      action: tr.pgCreate,
    );
    if (answer == null) return;
    await _run(() => engine.createPgpKey(answer.$1), tr.pgKeyCreated);
  }

  Future<void> _import() async {
    final answer = await _ask(
      context,
      title: tr.pgImportPrivateKey,
      hint: tr.pgImportHint,
      label: tr.pgPrivateKey,
      secondLabel: tr.pgPassphrase,
      action: tr.pgImport,
      lines: true,
      secret: true,
    );
    if (answer == null) return;
    await _run(
      () => engine.importPgpKey(answer.$1, answer.$2),
      tr.pgKeyImported,
    );
  }

  Future<void> _remove() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr.pgRemoveKeyTitle),
        content: Text(tr.pgRemoveKeyBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(tr.pgCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(tr.pgRemove),
          ),
        ],
      ),
    );
    if (sure ?? false) await engine.removePgpKey();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final info = engine.pgpInfo;
      return Scaffold(
        appBar: AppBar(title: Text(tr.pgOpenPgpKey)),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              _note(context, tr.pgOpenPgpKeyIntro),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: LinearProgressIndicator(),
                ),
              if (info == null) ...[
                if (engine.pgpKey != null)
                  _note(context, tr.pgStoredKeyNotOpened, warn: true),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.add_circle_outline),
                  title: Text(tr.pgCreateKey),
                  subtitle: Text(tr.pgCreateKeyAbout),
                  enabled: !_busy,
                  onTap: _create,
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.file_download_outlined),
                  title: Text(tr.pgImportPrivateKey),
                  subtitle: Text(tr.pgImportKeyAbout),
                  enabled: !_busy,
                  onTap: _import,
                ),
              ] else ...[
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.key_outlined),
                  title: Text(info.user.isEmpty ? tr.pgYourKey : info.user),
                  subtitle: _fingerprint(context, info.fingerprint),
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.copy_outlined),
                  title: Text(tr.pgCopyPublicKey),
                  subtitle: Text(tr.pgToGiveContacts),
                  onTap: () => _copy(context, info.publicArmored),
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.delete_outline),
                  title: Text(tr.pgRemoveKeyFromPhone),
                  enabled: !_busy,
                  onTap: _remove,
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}
