import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';

/// A long hex number in groups of four, which the eye can follow when two
/// phones are held side by side
String hexGroups(String hex) {
  final out = StringBuffer();
  for (var i = 0; i < hex.length; i += 4) {
    if (i > 0) out.write(' ');
    out.write(hex.substring(i, i + 4 > hex.length ? hex.length : i + 4));
  }
  return out.toString();
}

/// Settings → Share Kast: hand the app's own installation file to another
/// phone without the internet, with how to install it there and how far it
/// can be checked
class ShareAppPage extends StatefulWidget {
  const ShareAppPage({required this.engine, required this.version, super.key});

  final ChatEngine engine;
  final String version;

  @override
  State<ShareAppPage> createState() => _ShareAppPageState();
}

class _ShareAppPageState extends State<ShareAppPage> {
  late final Future<AppPackage?> _app = widget.engine.appPackage();
  bool _busy = false;

  String get _name => 'kast-${widget.version}.apk';

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _save(AppPackage app) async {
    setState(() => _busy = true);
    final ok = await widget.engine.saveApp(app, _name);
    if (!mounted) return;
    setState(() => _busy = false);
    _say(
      ok ? 'Saved to Downloads/Kast as $_name' : 'The app could not be saved',
    );
  }

  Future<void> _share(AppPackage app) async {
    setState(() => _busy = true);
    final ok = await widget.engine.shareApp(app, _name);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) _say('The app could not be shared');
  }

  Widget _title(String text) => Padding(
    padding: const EdgeInsets.only(top: 28, bottom: 8),
    child: Text(text, style: Theme.of(context).textTheme.titleMedium),
  );

  Widget _para(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );

  Widget _step(int n, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 28,
          child: Text('$n.', style: Theme.of(context).textTheme.bodyMedium),
        ),
        Expanded(
          child: Text(text, style: Theme.of(context).textTheme.bodyMedium),
        ),
      ],
    ),
  );

  /// A number to compare, in full, with a button that copies it
  Widget _number(String label, String hex) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: theme.textTheme.labelLarge),
                const SizedBox(height: 4),
                SelectableText(
                  hexGroups(hex),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Copy',
            icon: const Icon(Icons.copy_outlined),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: hex));
              _say('Copied');
            },
          ),
        ],
      ),
    );
  }

  List<Widget> _file(AppPackage app) {
    final theme = Theme.of(context);
    final mb = (app.size / 1000000).toStringAsFixed(1);
    return [
      Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.android_outlined),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(_name, style: theme.textTheme.titleSmall),
                        Text(
                          'Version ${widget.version} · $mb MB',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              _number('SHA-256 of the file', app.sha256),
              if (app.signer != null)
                _number('SHA-256 of the signing certificate', app.signer!),
            ],
          ),
        ),
      ),
      const SizedBox(height: 16),
      if (_busy)
        const Center(
          child: Padding(
            padding: EdgeInsets.all(8),
            child: CircularProgressIndicator(),
          ),
        )
      else ...[
        FilledButton.icon(
          onPressed: () => _share(app),
          icon: const Icon(Icons.share_outlined),
          label: const Text('Share the app'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _save(app),
          icon: const Icon(Icons.download_outlined),
          label: const Text('Save to Downloads'),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Share Kast')),
    body: SafeArea(
      child: FutureBuilder<AppPackage?>(
        future: _app,
        builder: (context, found) {
          if (found.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final app = found.data;
          return ListView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
            children: [
              _para(
                'Kast can hand its own installation file to another phone, '
                'with no internet: by Quick Share, Bluetooth, a cable or a '
                'memory card. It is the app exactly as it was installed '
                'here. Nothing of yours is in it: no conversations, no '
                'contacts, no keys.',
              ),
              if (app == null)
                _para(
                  'This phone would not give the app’s installation file, '
                  'so it cannot be shared from here.',
                )
              else if (!app.single)
                _para(
                  'This Kast was installed in several parts, as app stores '
                  'do, and one file cannot stand for them. It cannot be '
                  'shared from this phone.',
                )
              else ...[
                const SizedBox(height: 6),
                ..._file(app),
                _title('Installing it on the other phone'),
                _step(
                  1,
                  'Open the file there: from the notification that it '
                  'arrived, or in the Files app under Downloads.',
                ),
                _step(
                  2,
                  'Android asks whether the app that opened the file may '
                  'install unknown apps. Allow it, install, and turn the '
                  'permission off again afterwards if you wish: Kast does '
                  'not need it.',
                ),
                _step(
                  3,
                  'Play Protect may say it does not know this app, since '
                  'Kast does not come from the Play Store. Check the file '
                  'as described below before choosing to install anyway.',
                ),
                _step(
                  4,
                  'If Android answers “App not installed”: the phone is '
                  'not a 64-bit ARM phone, its Android is too old, or it '
                  'already has a Kast signed by someone else.',
                ),
                _title('Checking it'),
                _para(
                  'A file passed from hand to hand is worth what the phone '
                  'it came from is worth, and the way it travelled. Whoever '
                  'receives it trusts you, and you can help them check.',
                ),
                _step(
                  1,
                  'Before installing, with a computer: this is the check '
                  'that counts. Compute the SHA-256 of the file and compare '
                  'it with the one above, and with the one published with '
                  'this release. On Linux: sha256sum $_name. On macOS: '
                  'shasum -a 256 $_name. On Windows: certutil -hashfile '
                  '$_name SHA256. Android has no tool of its own for this.',
                ),
                _step(
                  2,
                  'After installing, without a computer: open Settings → '
                  'Share Kast on the other phone and compare its two '
                  'numbers with the two above. If they are the same, the '
                  'file arrived whole and is the same version. This does '
                  'not catch a file replaced on purpose: a forged app '
                  'could show any numbers it likes.',
                ),
                _step(
                  3,
                  'Over a Kast that is already there: Android itself '
                  'refuses a file that is not signed with the same '
                  'certificate, and conversations are kept.',
                ),
              ],
            ],
          );
        },
      ),
    ),
  );
}
