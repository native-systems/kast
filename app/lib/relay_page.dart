// The screens for relays: the personal relay that carries this phone's
// connection, and what goes through a relay with one contact.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat_engine.dart';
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
          title: const Text('Offer a relay on your own network?'),
          content: Text(
            '${engine.homeRelayHost} is an address inside your network. '
            'Contacts elsewhere cannot reach it, so pictures, files and '
            'calls with them will not go through it, and every contact is '
            'told that address.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Offer anyway'),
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
          title: const Text('Set up without encryption?'),
          content: SingleChildScrollView(
            child: Text(
              '${showHidden(url)}\n\n'
              'This address is not HTTPS. The setup key and the secret of '
              'your new account on the relay would cross the network '
              'unprotected: anyone on the way could read them, open '
              'accounts on the relay with the key, and take over yours.\n\n'
              'Use an https:// address or a Tor hidden service (.onion), '
              'or set the relay up from inside its own network, by its '
              'numeric address there.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Send them unprotected'),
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
        title: const Text('Stop using your relay?'),
        content: const Text(
          'This phone will join the Veilid network itself again, which uses '
          'more data and battery. Your settings for going online, receiving '
          'while closed and metered networks apply again. Contacts who use your relay for pictures, '
          'files and calls are told it has stopped.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Stop'),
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
        appBar: AppBar(title: const Text('Personal relay')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Text(
              'A personal relay is a server of yours that stays on the '
              'Veilid network in this phone’s place. The phone keeps one '
              'light connection to it at all times, also while the app is '
              'closed and on metered networks, so messages arrive at once '
              'for far less data and battery. Android shows a notification '
              'while that connection is kept. It also carries your '
              'pictures, files and calls.',
              style: faint,
            ),
            const SizedBox(height: 16),
            Text('What it can and cannot see', style: text.titleSmall),
            const SizedBox(height: 6),
            Text(
              'It cannot read messages, pictures, files or calls, with one '
              'contact or in a group: those are sealed on this phone with '
              'keys the relay never gets.\n\n'
              'It sees who you talk to, when and how much, and it '
              'could hold back or delay what passes through it. Use a relay '
              'you run yourself, or one run by someone you would trust with '
              'that.',
              style: faint,
            ),
            const SizedBox(height: 20),
            if (engine.hasHomeRelay) ...[
              // A hidden service needs no certificate: Tor itself makes sure
              // of who answers, and encrypts the way there
              if (relayUnprotected(engine.homeRelayUrl)) ...[
                Text(
                  'This relay’s address is not HTTPS. Someone on the network '
                  'path could take over your account on it.',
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
                    ? 'In use: ${engine.homeRelayHost}'
                    : engine.relayPaused
                    ? 'Paused: ${engine.homeRelayHost}'
                    : engine.relayDown
                    ? 'Not answering: ${engine.homeRelayHost}'
                    : 'Connecting: ${engine.homeRelayHost}',
                body: online
                    ? 'This phone reaches the network through '
                          '${engine.homeRelayUrl}'
                          '${engine.homeRelayOverTor ? ', over Tor: the relay does not see this phone’s network address' : ''}.'
                    : engine.relayPaused
                    ? 'This phone joins the Veilid network itself for now, '
                          'as if no relay were set: more data and battery, '
                          'and your settings for going online, receiving '
                          'while closed and metered networks apply. Your '
                          'account on the relay is kept.'
                    : !engine.relayDown
                    ? engine.homeRelayOverTor
                          ? 'One moment: a connection through Tor takes a '
                                'while to make.'
                          : 'One moment.'
                    : 'The app keeps trying. Until the relay answers, '
                          'nothing can be sent or received.'
                          '${engine.homeRelayProblem == null ? '' : '\n\n${engine.homeRelayProblem}'}',
                actions: [
                  OutlinedButton(
                    onPressed: _busy ? null : _remove,
                    child: const Text('Stop using it'),
                  ),
                  FilledButton.tonal(
                    onPressed: _busy
                        ? null
                        : () => engine.setRelayPaused(!engine.relayPaused),
                    child: Text(engine.relayPaused ? 'Resume' : 'Pause'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Offer it to every contact'),
                subtitle: const Text(
                  'For pictures, files and calls. Each contact is told your '
                  'relay’s address and asked whether they accept. Off, you '
                  'offer it one contact at a time, from their details.',
                ),
                value: engine.offerRelayToAll,
                onChanged: _offerToAll,
              ),
              if (engine.homeRelayIsLocal) ...[
                const SizedBox(height: 4),
                Text(
                  'Your relay’s address, ${engine.homeRelayHost}, is inside '
                  'your own network. Only contacts on that same network can '
                  'reach it, and an offer tells them that address.',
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
                      labelText: 'Relay address',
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
                      labelText: 'Setup key',
                      suffixIcon: IconButton(
                        tooltip: _showKey ? 'Hide the key' : 'Show the key',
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
                      _busy ? 'Contacting the relay…' : 'Use this relay',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'The relay must be started with a setup key. '
                    'The key is used once, to open your account; it is not '
                    'kept on this phone.\n\n'
                    'An address ending in .onion is a Tor hidden service: '
                    'the app reaches it through Tor, and the relay never '
                    'learns this phone’s network address. To reach any '
                    'other relay that way, turn on “Reach relays through '
                    'Tor” in the settings first.',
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
          conv.relayOn ? 'Stop using this relay?' : 'Withdraw the offer?',
        ),
        content: Text(
          conv.relayOn
              ? 'Pictures and files still held by the relay and not fetched '
                    'yet will be lost. New ones will go over Veilid, more '
                    'slowly, and calls with ${conv.name} will not be '
                    'possible.'
              : '${conv.name} will no longer be asked.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(conv.relayOn ? 'Stop' : 'Withdraw'),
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
        appBar: AppBar(title: const Text('Relay')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Text(
              'Pictures and files are large for the Veilid network, and it '
              'cannot carry a call. With a relay between you and '
              '${conv.name} they travel much faster, and you can call each '
              'other.\n\n'
              'Everything is encrypted on the phone first and the key '
              'travels in the conversation, so the relay cannot see what it '
              'holds or hear a call. It does see the sizes and the times, '
              'and when you are in a call. Only the two of you can use your '
              'channel on it.',
              style: faint,
            ),
            const SizedBox(height: 20),
            if (relayUnprotected(conv.relayUrl)) ...[
              Text(
                'This relay’s address is not HTTPS. Someone on the network '
                'path could use your channel on it, though not read what it '
                'holds.',
                style: text.bodyMedium?.copyWith(color: scheme.error),
              ),
              const SizedBox(height: 12),
            ],
            switch (conv.relayState) {
              'on' => _Card(
                icon: Icons.check_circle_outline,
                title: mine
                    ? 'In use: your relay'
                    : 'In use: ${conv.relayHost}',
                body:
                    '${mine
                        ? 'Pictures, files and calls with ${conv.name} go through your relay at ${conv.relayHost}.'
                        : direct
                        ? engine.overTor(conv.relayUrl)
                              ? 'Pictures, files and calls with ${conv.name} go through ${shortOnion(conv.relayUrl!)}, which this phone reaches over Tor: that relay does not see this phone’s network address. Calls lag.'
                              : 'Pictures, files and calls with ${conv.name} go through ${shortOnion(conv.relayUrl!)}. That relay sees this phone’s network address.'
                        : 'Pictures, files and calls with ${conv.name} go from your relay to ${conv.relayHost}. That relay sees your relay’s address, not this phone’s.'} '
                    'If it cannot be reached, pictures and files go over '
                    'Veilid instead, and calls are not possible.',
                actions: [
                  OutlinedButton(
                    onPressed: _stop,
                    child: const Text('Stop using it'),
                  ),
                ],
              ),
              'offered' => _Card(
                icon: Icons.hourglass_empty,
                title: 'Waiting for ${conv.name}',
                body:
                    'You offered ${mine ? 'your relay' : shortOnion(conv.relayUrl!)}. It '
                    'will be used once ${conv.name} accepts.',
                actions: [
                  OutlinedButton(
                    onPressed: _stop,
                    child: const Text('Withdraw'),
                  ),
                ],
              ),
              'asked' => _Card(
                icon: Icons.help_outline,
                title: '${conv.name} offers a relay',
                // The address whole, as it is read: what is accepted is
                // this server and no other
                body: engine.overTor(conv.relayUrl)
                    ? '${showHidden(conv.relayUrl!)}\n\nIf you accept, this '
                          'phone will contact that server for pictures, '
                          'files and calls in this conversation. It does so '
                          'through Tor, so the server does not learn your '
                          'network address. Calls through Tor lag.'
                    : engine.hasHomeRelay
                    // With a relay of our own, it is that relay which
                    // goes to theirs, and its address which they see
                    ? '${showHidden(conv.relayUrl!)}\n\nIf you accept, your '
                          'relay will contact that server for pictures, '
                          'files and calls in this conversation, which '
                          'shows it your relay’s network address, not this '
                          'phone’s. Accept only if you trust ${conv.name} '
                          'with that.'
                    : '${showHidden(conv.relayUrl!)}\n\nIf you accept, this '
                          'phone will contact that server for pictures, '
                          'files and calls in this conversation, which '
                          'shows it your network address. Accept only if '
                          'you trust ${conv.name} with that.',
                actions: [
                  OutlinedButton(
                    onPressed: () => engine.answerRelay(conv, accept: false),
                    child: const Text('Decline'),
                  ),
                  FilledButton(
                    onPressed: () => engine.answerRelay(conv, accept: true),
                    child: const Text('Accept'),
                  ),
                ],
              ),
              _ when engine.hasHomeRelay => _Card(
                icon: Icons.dns_outlined,
                title: 'No relay with ${conv.name}',
                body:
                    'You can offer ${conv.name} your relay at '
                    '${engine.homeRelayHost}. They are told its address and '
                    'asked whether they accept.'
                    '${engine.homeRelayIsLocal ? '\n\nThat address is inside your own network: it only works if ${conv.name} is on the same network.' : ''}'
                    '${_error == null ? '' : '\n\n$_error'}',
                actions: [
                  FilledButton(
                    onPressed: _busy ? null : _offer,
                    child: Text(_busy ? 'Offering…' : 'Offer your relay'),
                  ),
                ],
              ),
              _ => _Card(
                icon: Icons.dns_outlined,
                title: 'No relay with ${conv.name}',
                body:
                    'Neither of you has offered a relay. With a personal '
                    'relay, set up under Settings → Personal relay, you can '
                    'offer yours here; if ${conv.name} offers theirs, you '
                    'are asked here.',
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
        content: Text(
          ok
              ? 'Saved to Downloads/Kast as $name'
              : 'The program could not be saved',
        ),
      ),
    );
  }

  Future<void> _copy(String sum) async {
    await Clipboard.setData(ClipboardData(text: sum));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('SHA-256 copied')));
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
            Text('Get the relay program', style: text.titleSmall),
            const SizedBox(height: 6),
            Text(
              'This app carries the relay program, for a computer that stays '
              'on. Save it here, copy it to that computer, unpack it and '
              'follow the instructions inside.',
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
                            '${(sizes[name]! / 1000000).toStringAsFixed(1)} MB',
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
                  null => Text('SHA-256: working it out…', style: faint),
                  '' => Text('SHA-256: could not be worked out', style: faint),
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
                        tooltip: 'Copy the SHA-256',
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
            Text(
              'On the computer, the same number must come out of '
              '“sha256sum” followed by the file’s name (Linux), or of '
              '“certutil -hashfile”, the file’s name and “SHA256” '
              '(Windows). If it differs, the file changed on the way: do '
              'not run it. The number says that the file is the one this '
              'app carries, not who made the app.',
              style: faint,
            ),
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
