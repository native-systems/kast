import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';
import 'l10n.dart';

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
    _say(ok ? tr.pgSavedToDownloads(_name) : tr.pgAppNotSaved);
  }

  Future<void> _share(AppPackage app) async {
    setState(() => _busy = true);
    final ok = await widget.engine.shareApp(app, _name);
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) _say(tr.pgAppNotShared);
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
            tooltip: tr.pgCopy,
            icon: const Icon(Icons.copy_outlined),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: hex));
              _say(tr.pgCopied);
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
                          tr.pgVersionSize(widget.version, mb),
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              _number(tr.pgShaOfFile, app.sha256),
              if (app.signer != null) _number(tr.pgShaOfCert, app.signer!),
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
          label: Text(tr.pgShareTheApp),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: () => _save(app),
          icon: const Icon(Icons.download_outlined),
          label: Text(tr.pgSaveToDownloads),
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr.pgShareKast)),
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
              _para(tr.pgShareIntro),
              if (app == null)
                _para(tr.pgNoAppFile)
              else if (!app.single)
                _para(tr.pgSplitApp)
              else ...[
                const SizedBox(height: 6),
                ..._file(app),
                _title(tr.pgInstallingTitle),
                _step(1, tr.pgInstallOpen),
                _step(2, tr.pgInstallAllow),
                _step(3, tr.pgInstallPlayProtect),
                _step(4, tr.pgInstallNotInstalled),
                _title(tr.pgCheckingTitle),
                _para(tr.pgCheckTrust),
                _step(1, tr.pgCheckComputer(_name)),
                _step(2, tr.pgCheckPhone),
                _step(3, tr.pgCheckOver),
              ],
            ],
          );
        },
      ),
    ),
  );
}
