// Screens for the optional second layer of encryption: the choice of a layer
// for one contact, and the user's own OpenPGP key.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';
import 'extra_layer.dart';
import 'logo.dart';

const _pad = EdgeInsets.symmetric(horizontal: 20);

void _say(BuildContext context, String text) {
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

Future<void> _copy(BuildContext context, String text, String what) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) _say(context, '$what copied');
}

/// Ask for one or two pieces of text. Returns null when cancelled.
Future<(String, String)?> _ask(
  BuildContext context, {
  required String title,
  required String hint,
  required String label,
  String? secondLabel,
  String action = 'Save',
  bool lines = false,
}) {
  final first = TextEditingController();
  final second = TextEditingController();
  return showDialog<(String, String)>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(hint, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 16),
            TextField(
              controller: first,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              minLines: 1,
              maxLines: lines ? 5 : 1,
              style: lines
                  ? const TextStyle(fontFamily: 'monospace', fontSize: 12)
                  : null,
              decoration: InputDecoration(
                labelText: label,
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: 'Paste from clipboard',
                  icon: const Icon(Icons.content_paste_go),
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    first.text = data?.text?.trim() ?? '';
                  },
                ),
              ),
            ),
            if (secondLabel != null) ...[
              const SizedBox(height: 12),
              TextField(
                controller: second,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: secondLabel,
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
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop((first.text, second.text)),
          child: Text(action),
        ),
      ],
    ),
  );
}

Widget _title(BuildContext context, String title) => Padding(
  padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
  child: Text(
    title,
    style: Theme.of(context).textTheme.labelLarge?.copyWith(
      color: accentText(Theme.of(context).colorScheme),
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

  Future<void> _choose(String? kind) async {
    if (kind == conv.extraKind) return;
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
      title: 'Shared secret',
      hint:
          'Agree on a secret with ${conv.name} in person or over another '
          'channel, and type the same one on both sides: at least 12 '
          'characters, and the longer the better. Never send it in this chat.',
      label: 'Secret',
    );
    if (answer != null) await _apply('psk', secret: answer.$1);
  }

  Future<void> _pasteTheirKey(String kind) async {
    final answer = await _ask(
      context,
      title: '${conv.name}’s public key',
      hint: kind == 'pgp'
          ? 'Paste the OpenPGP public key ${conv.name} gave you.'
          : 'Paste the ML-KEM-768 public key ${conv.name} gave you.',
      label: 'Public key',
      lines: true,
    );
    if (answer != null) await _apply(kind, peerKey: answer.$1);
  }

  Future<void> _ownSeed() async {
    final answer = await _ask(
      context,
      title: 'Use your own key pair',
      hint:
          'Paste the 64-byte seed of an ML-KEM-768 key pair, in base64. It '
          'replaces the pair made for this conversation; ${conv.name} then '
          'needs your new public key.',
      label: 'Seed',
      lines: true,
    );
    if (answer == null) return;
    final error = await engine.setKemSeed(conv, answer.$1);
    if (!mounted) return;
    _say(context, error ?? 'Key pair replaced');
    await _refresh();
  }

  Future<void> _send(String key, String what) async {
    if (engine.link != Link.online) {
      _say(context, 'Connect first to send it');
      return;
    }
    unawaited(engine.sendKey(conv, key));
    _say(context, '$what sent to ${conv.name}');
  }

  List<Widget> _theirKey(String kind) {
    final sent = engine.keyTheySent(conv, kind);
    final set = conv.extraPeerKey != null;
    return [
      _title(context, '${conv.name}’s public key'),
      if (set)
        ListTile(
          contentPadding: _pad,
          leading: const Icon(Icons.key_outlined),
          title: const Text('Fingerprint'),
          subtitle: _fingerprint(context, _peerFingerprint ?? '…'),
        )
      else
        _note(
          context,
          'Not set yet. Until it is, messages cannot be sent.',
          warn: true,
        ),
      if (set)
        _note(
          context,
          'Compare this fingerprint with the one ${conv.name} sees for their '
          'own key, in person or on a call. If they differ, someone replaced '
          'the key on the way.',
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
        child: Wrap(
          spacing: 8,
          children: [
            if (sent != null)
              FilledButton.tonal(
                onPressed: () => _apply(kind, peerKey: sent),
                child: const Text('Use the key they sent'),
              ),
            OutlinedButton(
              onPressed: () => _pasteTheirKey(kind),
              child: const Text('Paste a key'),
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
        appBar: AppBar(title: const Text('Extra encryption')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              _note(
                context,
                'Messages to ${conv.name} are always end-to-end encrypted. '
                'Here you can add a second layer on top, with keys that you '
                'control. Both of you must choose the same kind, and '
                'messages sent under one setting cannot be read under '
                'another.',
              ),
              RadioGroup<String>(
                groupValue: kind ?? 'off',
                onChanged: (v) => _choose(v == 'off' ? null : v),
                child: const Column(
                  children: [
                    RadioListTile<String>(
                      value: 'off',
                      title: Text('Off'),
                      subtitle: Text('The standard encryption only'),
                    ),
                    RadioListTile<String>(
                      value: 'psk',
                      title: Text('Shared secret'),
                      subtitle: Text(
                        'A passphrase you both know. Also protects against '
                        'future quantum computers.',
                      ),
                    ),
                    RadioListTile<String>(
                      value: 'mlkem',
                      title: Text('Post-quantum keys'),
                      subtitle: Text(
                        'ML-KEM-768 key pairs: nothing to agree on in '
                        'advance, only public keys to exchange.',
                      ),
                    ),
                    RadioListTile<String>(
                      value: 'pgp',
                      title: Text('OpenPGP keys'),
                      subtitle: Text(
                        'Your own OpenPGP keys, compatible with GnuPG.',
                      ),
                    ),
                  ],
                ),
              ),
              if (kind == 'psk') ...[
                _title(context, 'Shared secret'),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.password),
                  title: const Text('A secret is set'),
                  subtitle: const Text(
                    'It is kept on this phone and never sent.',
                  ),
                  trailing: TextButton(
                    onPressed: _askSecret,
                    child: const Text('Change'),
                  ),
                ),
              ],
              if (kind == 'mlkem') ...[
                _title(context, 'Your public key'),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.key_outlined),
                  title: const Text('Fingerprint'),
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
                          onPressed: () =>
                              _send('$kemPrefix$own', 'Public key'),
                          child: const Text('Send in this chat'),
                        ),
                        OutlinedButton(
                          onPressed: () =>
                              _copy(context, '$kemPrefix$own', 'Public key'),
                          child: const Text('Copy'),
                        ),
                        TextButton(
                          onPressed: _ownSeed,
                          child: const Text('Use my own key pair'),
                        ),
                      ],
                    ),
                  ),
                ..._theirKey('mlkem'),
              ],
              if (kind == 'pgp') ...[
                _title(context, 'Your OpenPGP key'),
                if (pgp == null)
                  _note(
                    context,
                    'You have no OpenPGP key on this phone yet.',
                    warn: true,
                  )
                else ...[
                  ListTile(
                    contentPadding: _pad,
                    leading: const Icon(Icons.key_outlined),
                    title: Text(pgp.user.isEmpty ? 'Fingerprint' : pgp.user),
                    subtitle: _fingerprint(context, pgp.fingerprint),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: () =>
                              _send(pgp.publicArmored, 'Public key'),
                          child: const Text('Send in this chat'),
                        ),
                        OutlinedButton(
                          onPressed: () =>
                              _copy(context, pgp.publicArmored, 'Public key'),
                          child: const Text('Copy'),
                        ),
                      ],
                    ),
                  ),
                ],
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.manage_accounts_outlined),
                  title: const Text('Manage your OpenPGP key'),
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
                _title(context, 'Good to know'),
                _note(
                  context,
                  'The layer covers the text and the pictures of messages. '
                  'It does not hide when messages are sent or how large they '
                  'are, and it does not apply to groups. A message that '
                  'arrives without it is marked as not protected.',
                ),
                if (kind == 'mlkem')
                  _note(
                    context,
                    'Each message carries a little over 2 kB of key '
                    'material, so a message holds about 900 characters.',
                  ),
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
      title: 'Create an OpenPGP key',
      hint:
          'The name is written into the key, and your contacts see it. It '
          'need not be your real name.',
      label: 'Name on the key',
      action: 'Create',
    );
    if (answer == null) return;
    await _run(() => engine.createPgpKey(answer.$1), 'Key created');
  }

  Future<void> _import() async {
    final answer = await _ask(
      context,
      title: 'Import a private key',
      hint:
          'Paste an armored OpenPGP private key, as exported by '
          '“gpg --armor --export-secret-keys”, and the passphrase that '
          'protects it. Both are then kept on this phone.',
      label: 'Private key',
      secondLabel: 'Passphrase',
      action: 'Import',
      lines: true,
    );
    if (answer == null) return;
    await _run(() => engine.importPgpKey(answer.$1, answer.$2), 'Key imported');
  }

  Future<void> _remove() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove this key?'),
        content: const Text(
          'Messages sent to you under it can no longer be read on this '
          'phone, and conversations set to OpenPGP stop sending until you '
          'add a key again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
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
        appBar: AppBar(title: const Text('OpenPGP key')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              _note(
                context,
                'Your OpenPGP key signs and decrypts messages in '
                'conversations where you turned on extra encryption with '
                'OpenPGP keys. It is stored on this phone with your '
                'conversations.',
              ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: LinearProgressIndicator(),
                ),
              if (info == null) ...[
                if (engine.pgpKey != null)
                  _note(
                    context,
                    'The stored key could not be opened.',
                    warn: true,
                  ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.add_circle_outline),
                  title: const Text('Create a key'),
                  subtitle: const Text('A new Ed25519 key made on this phone'),
                  enabled: !_busy,
                  onTap: _create,
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.file_download_outlined),
                  title: const Text('Import a private key'),
                  subtitle: const Text('One you already use, from GnuPG'),
                  enabled: !_busy,
                  onTap: _import,
                ),
              ] else ...[
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.key_outlined),
                  title: Text(info.user.isEmpty ? 'Your key' : info.user),
                  subtitle: _fingerprint(context, info.fingerprint),
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.copy_outlined),
                  title: const Text('Copy the public key'),
                  subtitle: const Text('To give to your contacts'),
                  onTap: () => _copy(context, info.publicArmored, 'Public key'),
                ),
                ListTile(
                  contentPadding: _pad,
                  leading: const Icon(Icons.delete_outline),
                  title: const Text('Remove the key from this phone'),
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
