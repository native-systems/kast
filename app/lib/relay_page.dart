// The screens for relays: the personal relay that carries this phone's
// connection, and what goes through a relay with one contact.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';
import 'l10n.dart';
import 'links.dart' show showHidden;
import 'relay.dart';
import 'share_app_page.dart' show hexGroups;

/// Settings → Personal relay: set one up, see how it is doing, or leave it.
class HomeRelayPage extends StatefulWidget {
  const HomeRelayPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<HomeRelayPage> createState() => _HomeRelayPageState();
}

class _HomeRelayPageState extends State<HomeRelayPage> {
  final _address = TextEditingController();
  final _setupKey = TextEditingController();
  bool _busy = false;
  bool _showKey = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    _setupKey.dispose();
    super.dispose();
  }

  // Offering a relay that only this network can reach deserves a question
  Future<void> _offerToAll(bool on) async {
    final engine = widget.engine;
    if (on && engine.homeRelayIsLocal) {
      final sure = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr.pgLocalRelayTitle),
          content: Text(tr.pgLocalRelayBody(engine.homeRelayHost)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr.pgCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr.pgOfferAnyway),
            ),
          ],
        ),
      );
      if (sure != true) return;
    }
    await engine.setOfferRelayToAll(on);
  }

  Future<void> _use() async {
    // Setting up sends the setup key and the secret of the new account.
    // Over plain HTTP anyone on the way reads both, so that is a question
    // to ask before anything is sent, not a warning to show afterwards.
    final url = relayAddress(_address.text);
    if (url != null && relaySetupExposed(url)) {
      final sure = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr.pgUnencryptedSetupTitle),
          content: SingleChildScrollView(
            child: Text(tr.pgUnencryptedSetupBody(showHidden(url))),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr.pgCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr.pgSendUnprotected),
            ),
          ],
        ),
      );
      if (sure != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.engine.setHomeRelay(
      url ?? _address.text,
      _setupKey.text,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
    if (error == null) {
      _address.clear();
      _setupKey.clear();
    }
  }

  Future<void> _remove() async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr.pgStopRelayTitle),
        content: Text(tr.pgStopRelayBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr.pgCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr.pgStop),
          ),
        ],
      ),
    );
    if (!(sure ?? false) || !mounted) return;
    setState(() => _busy = true);
    await widget.engine.removeHomeRelay();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.engine,
    builder: (context, _) {
      final engine = widget.engine;
      final scheme = Theme.of(context).colorScheme;
      final text = Theme.of(context).textTheme;
      final faint = text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant);
      final online = engine.viaRelay && engine.link == Link.online;
      return Scaffold(
        appBar: AppBar(title: Text(tr.pgPersonalRelay)),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Text(tr.pgPersonalRelayIntro, style: faint),
            const SizedBox(height: 16),
            Text(tr.pgWhatRelaySees, style: text.titleSmall),
            const SizedBox(height: 6),
            Text(tr.pgRelaySeesBody, style: faint),
            const SizedBox(height: 20),
            if (engine.hasHomeRelay) ...[
              // A hidden service needs no certificate: Tor itself makes sure
              // of who answers, and encrypts the way there
              if (relayUnprotected(engine.homeRelayUrl)) ...[
                Text(
                  tr.pgHomeRelayNotHttps,
                  style: text.bodyMedium?.copyWith(color: scheme.error),
                ),
                const SizedBox(height: 12),
              ],
              _Card(
                icon: online
                    ? Icons.check_circle_outline
                    : engine.relayPaused
                    ? Icons.pause_circle_outline
                    : Icons.sync_problem,
                title: online
                    ? tr.pgRelayInUse(engine.homeRelayHost)
                    : engine.relayPaused
                    ? tr.pgRelayPaused(engine.homeRelayHost)
                    : engine.relayDown
                    ? tr.pgRelayNotAnswering(engine.homeRelayHost)
                    : tr.pgRelayConnecting(engine.homeRelayHost),
                body: online
                    ? engine.homeRelayOverTor
                          ? tr.pgReachesThroughTor('${engine.homeRelayUrl}')
                          : tr.pgReachesThrough('${engine.homeRelayUrl}')
                    : engine.relayPaused
                    ? tr.pgRelayPausedBody
                    : !engine.relayDown
                    ? engine.homeRelayOverTor
                          ? tr.pgOneMomentTor
                          : tr.pgOneMoment
                    : '${tr.pgKeepsTrying}'
                          '${engine.homeRelayProblem == null ? '' : '\n\n${engine.homeRelayProblem}'}',
                actions: [
                  OutlinedButton(
                    onPressed: _busy ? null : _remove,
                    child: Text(tr.pgStopUsingIt),
                  ),
                  FilledButton.tonal(
                    onPressed: _busy
                        ? null
                        : () => engine.setRelayPaused(!engine.relayPaused),
                    child: Text(engine.relayPaused ? tr.pgResume : tr.pgPause),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(tr.pgOfferToAll),
                subtitle: Text(tr.pgOfferToAllAbout),
                value: engine.offerRelayToAll,
                onChanged: _offerToAll,
              ),
              if (engine.homeRelayIsLocal) ...[
                const SizedBox(height: 4),
                Text(
                  tr.pgYourRelayIsLocal(engine.homeRelayHost),
                  style: text.bodySmall?.copyWith(color: scheme.error),
                ),
              ],
            ] else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: _address,
                    enabled: !_busy,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: tr.pgRelayAddress,
                      hintText: 'relay.example.org',
                      errorText: _error,
                      errorMaxLines: 3,
                    ),
                  ),
                  const SizedBox(height: 12),
                  // The key opens accounts on the relay: not for whoever
                  // looks at the screen, nor for the keyboard to learn
                  TextField(
                    controller: _setupKey,
                    enabled: !_busy,
                    obscureText: !_showKey,
                    keyboardType: TextInputType.visiblePassword,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: tr.pgSetupKey,
                      suffixIcon: IconButton(
                        tooltip: _showKey ? tr.pgHideKey : tr.pgShowKey,
                        icon: Icon(
                          _showKey
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                        ),
                        onPressed: () => setState(() => _showKey = !_showKey),
                      ),
                    ),
                    onSubmitted: (_) => _use(),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _busy ? null : _use,
                    child: Text(
                      _busy ? tr.pgContactingRelay : tr.pgUseThisRelay,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    tr.pgSetupKeyAbout,
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            RelayPrograms(engine: engine),
          ],
        ),
      );
    },
  );
}

/// Contact details → Relay: what goes through a relay with this contact.
class RelayPage extends StatefulWidget {
  const RelayPage({required this.engine, required this.conv, super.key});

  final ChatEngine engine;
  final Conversation conv;

  @override
  State<RelayPage> createState() => _RelayPageState();
}

class _RelayPageState extends State<RelayPage> {
  bool _busy = false;
  String? _error;

  Future<void> _offer() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.engine.offerHomeRelay(widget.conv);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
    });
  }

  Future<void> _stop() async {
    final conv = widget.conv;
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          conv.relayOn ? tr.pgStopThisRelayTitle : tr.pgWithdrawTitle,
        ),
        content: Text(
          conv.relayOn
              ? tr.pgStopThisRelayBody(conv.name)
              : tr.pgNoLongerAsked(conv.name),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr.pgCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(conv.relayOn ? tr.pgStop : tr.pgWithdraw),
          ),
        ],
      ),
    );
    if (sure ?? false) await widget.engine.stopRelay(conv);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.engine,
    builder: (context, _) {
      final conv = widget.conv;
      final engine = widget.engine;
      final scheme = Theme.of(context).colorScheme;
      final text = Theme.of(context).textTheme;
      final faint = text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant);
      final mine = engine.hasHomeRelay && conv.relayUrl == engine.homeRelayUrl;
      // Whether this phone talks to the relay itself: always to its own,
      // and to a contact's when it has none of its own to go through or
      // when Tor hides it anyway
      final direct =
          !engine.hasHomeRelay || mine || engine.overTor(conv.relayUrl);
      return Scaffold(
        appBar: AppBar(title: Text(tr.pgRelay)),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Text(tr.pgContactRelayIntro(conv.name), style: faint),
            const SizedBox(height: 20),
            if (relayUnprotected(conv.relayUrl)) ...[
              Text(
                tr.pgContactRelayNotHttps,
                style: text.bodyMedium?.copyWith(color: scheme.error),
              ),
              const SizedBox(height: 12),
            ],
            switch (conv.relayState) {
              'on' => _Card(
                icon: Icons.check_circle_outline,
                title: mine
                    ? tr.pgInUseYourRelay
                    : tr.pgRelayInUse(conv.relayHost),
                body: mine
                    ? tr.pgViaYourRelay(conv.name, conv.relayHost)
                    : direct
                    ? engine.overTor(conv.relayUrl)
                          ? tr.pgViaRelayOverTor(
                              conv.name,
                              shortOnion(conv.relayUrl!),
                            )
                          : tr.pgViaRelayDirect(
                              conv.name,
                              shortOnion(conv.relayUrl!),
                            )
                    : tr.pgViaBothRelays(conv.name, conv.relayHost),
                actions: [
                  OutlinedButton(
                    onPressed: _stop,
                    child: Text(tr.pgStopUsingIt),
                  ),
                ],
              ),
              'offered' => _Card(
                icon: Icons.hourglass_empty,
                title: tr.pgWaitingFor(conv.name),
                body: mine
                    ? tr.pgOfferedYours(conv.name)
                    : tr.pgOfferedRelay(shortOnion(conv.relayUrl!), conv.name),
                actions: [
                  OutlinedButton(onPressed: _stop, child: Text(tr.pgWithdraw)),
                ],
              ),
              'asked' => _Card(
                icon: Icons.help_outline,
                title: tr.pgOffersRelay(conv.name),
                // The address whole, as it is read: what is accepted is
                // this server and no other
                body: engine.overTor(conv.relayUrl)
                    ? tr.pgAcceptOverTor(showHidden(conv.relayUrl!))
                    : engine.hasHomeRelay
                    // With a relay of our own, it is that relay which
                    // goes to theirs, and its address which they see
                    ? tr.pgAcceptViaYourRelay(
                        showHidden(conv.relayUrl!),
                        conv.name,
                      )
                    : tr.pgAcceptDirect(showHidden(conv.relayUrl!), conv.name),
                actions: [
                  OutlinedButton(
                    onPressed: () => engine.answerRelay(conv, accept: false),
                    child: Text(tr.pgDecline),
                  ),
                  FilledButton(
                    onPressed: () => engine.answerRelay(conv, accept: true),
                    child: Text(tr.pgAccept),
                  ),
                ],
              ),
              _ when engine.hasHomeRelay => _Card(
                icon: Icons.dns_outlined,
                title: tr.pgNoRelayWith(conv.name),
                body:
                    '${tr.pgCanOffer(conv.name, engine.homeRelayHost)}'
                    '${engine.homeRelayIsLocal ? '\n\n${tr.pgCanOfferLocal(conv.name)}' : ''}'
                    '${_error == null ? '' : '\n\n$_error'}',
                actions: [
                  FilledButton(
                    onPressed: _busy ? null : _offer,
                    child: Text(_busy ? tr.pgOffering : tr.pgOfferYourRelay),
                  ),
                ],
              ),
              _ => _Card(
                icon: Icons.dns_outlined,
                title: tr.pgNoRelayWith(conv.name),
                body: tr.pgNeitherOffered(conv.name),
                actions: const [],
              ),
            },
          ],
        ),
      );
    },
  );
}

/// The relay programs this build carries, each with a button that saves it
/// to Downloads, for someone who cannot fetch it from the internet, and
/// with its SHA-256: the file passes through a cable, a card or someone
/// else's hands on its way to the computer, and the number shows there
/// that it arrived as the app carries it.
class RelayPrograms extends StatefulWidget {
  const RelayPrograms({
    required this.engine,
    this.here,
    this.read,
    this.hash,
    super.key,
  });

  final ChatEngine engine;

  /// The programs and their sizes, where not the engine's: for tests
  final Future<Map<String, int?>>? here;

  /// How a program's bytes are read, where not from the app's assets, and
  /// how their SHA-256 is worked out, where not on another isolate: for
  /// tests
  final Future<Uint8List> Function(String name)? read;
  final Future<String> Function(Uint8List bytes)? hash;

  @override
  State<RelayPrograms> createState() => _RelayProgramsState();
}

class _RelayProgramsState extends State<RelayPrograms> {
  late final Future<Map<String, int?>> _here =
      widget.here ?? widget.engine.relayProgramsHere();

  /// The SHA-256 of each program, in hex, once worked out; empty where it
  /// could not be. Kept while the app runs: a build's programs do not
  /// change.
  static final Map<String, String> _known = {};
  late final Map<String, String> _sums = widget.read == null ? _known : {};
  String? _saving;

  @override
  void initState() {
    super.initState();
    unawaited(_here.then((sizes) => _sum(sizes.keys), onError: (Object _) {}));
  }

  Future<Uint8List> _read(String name) async {
    final data = await rootBundle.load('assets/relay/$name');
    rootBundle.evict('assets/relay/$name');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  /// One program at a time: each is held whole while it is read
  Future<void> _sum(Iterable<String> names) async {
    for (final name in names) {
      if (_sums.containsKey(name)) continue;
      try {
        final bytes = await (widget.read ?? _read)(name);
        _sums[name] = await (widget.hash ?? _apart)(bytes);
      } on Object {
        _sums[name] = '';
      }
      if (mounted) setState(() {});
    }
  }

  static Future<String> _apart(Uint8List bytes) => compute(sha256Hex, bytes);

  Future<void> _save(String name) async {
    setState(() => _saving = name);
    final ok = await widget.engine.saveRelayProgram(name);
    if (!mounted) return;
    setState(() => _saving = null);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? tr.pgSavedToDownloads(name) : tr.pgProgramNotSaved),
      ),
    );
  }

  Future<void> _copy(String sum) async {
    await Clipboard.setData(ClipboardData(text: sum));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(tr.pgShaCopied)));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final faint = text.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    return FutureBuilder<Map<String, int?>>(
      future: _here,
      builder: (context, found) {
        final sizes = found.data ?? const <String, int?>{};
        final names = sizes.keys;
        if (names.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 28),
            Text(tr.pgGetRelayProgram, style: text.titleSmall),
            const SizedBox(height: 6),
            Text(
              tr.pgRelayProgramAbout,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            for (final name in names) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.dns_outlined),
                title: Text(ChatEngine.relayPrograms[name] ?? name),
                subtitle: Text(
                  sizes[name] == null
                      ? name
                      : '$name\n'
                            '${tr.pgMegabytes((sizes[name]! / 1000000).toStringAsFixed(1))}',
                ),
                isThreeLine: sizes[name] != null,
                trailing: _saving == name
                    ? const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      )
                    : const Icon(Icons.download_outlined),
                onTap: _saving == null ? () => _save(name) : null,
              ),
              // Under the program, in line with its name
              Padding(
                padding: const EdgeInsets.only(left: 40, bottom: 8),
                child: switch (_sums[name]) {
                  null => Text(tr.pgShaWorking, style: faint),
                  '' => Text(tr.pgShaFailed, style: faint),
                  final sum => Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('SHA-256', style: faint),
                            const SizedBox(height: 2),
                            Text(
                              hexGroups(sum),
                              key: ValueKey('sha256-$name'),
                              style: text.bodySmall?.copyWith(
                                fontFamily: 'monospace',
                                height: 1.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: tr.pgCopySha,
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.copy_outlined, size: 18),
                        onPressed: () => _copy(sum),
                      ),
                    ],
                  ),
                },
              ),
            ],
            const SizedBox(height: 4),
            Text(tr.pgSameNumber, style: faint),
          ],
        );
      },
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    required this.icon,
    required this.title,
    required this.body,
    required this.actions,
  });

  final IconData icon;
  final String title;
  final String body;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: scheme.primary),
                const SizedBox(width: 12),
                Expanded(child: Text(title, style: text.titleMedium)),
              ],
            ),
            const SizedBox(height: 12),
            Text(body, style: text.bodyMedium),
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 12,
              runSpacing: 8,
              children: actions,
            ),
          ],
        ),
      ),
    );
  }
}
