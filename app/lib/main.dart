import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'chat_engine.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final engine = ChatEngine();
  unawaited(engine.start());
  runApp(KastApp(engine: engine));
}

class KastApp extends StatefulWidget {
  const KastApp({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<KastApp> createState() => _KastAppState();
}

class _KastAppState extends State<KastApp> with WidgetsBindingObserver {
  ChatEngine get engine => widget.engine;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Ignore `inactive`: it also covers dialogs and the notification shade
    if (state == AppLifecycleState.resumed) {
      engine.setForeground(true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        // The screen was destroyed but the engine lives on in the process
        state == AppLifecycleState.detached) {
      engine.setForeground(false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'kast',
    theme: ThemeData(colorSchemeSeed: Colors.teal, brightness: Brightness.light),
    darkTheme: ThemeData(colorSchemeSeed: Colors.teal, brightness: Brightness.dark),
    home: ContactsPage(engine: engine),
  );
}

/// Status line shown under an app bar title.
PreferredSize _statusBar(BuildContext context, String text) => PreferredSize(
  preferredSize: const Size.fromHeight(24),
  child: Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
    child: Align(
      alignment: Alignment.centerLeft,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ),
  ),
);

class ContactsPage extends StatelessWidget {
  const ContactsPage({required this.engine, super.key});

  final ChatEngine engine;

  Future<void> _invite(BuildContext context) async {
    final name = await _askText(context, title: 'Invite someone', label: 'Their name');
    if (name == null || !context.mounted) return;
    try {
      final code = await engine.createInvite(name);
      if (context.mounted) {
        await showInviteCode(context, name.trim(), code);
      }
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  Future<void> _toggleBackground(BuildContext context) async {
    if (engine.backgroundReceive) {
      await engine.setBackgroundReceive(false);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Stay connected in background?'),
        content: const Text(
          'Messages will arrive while the app is closed, but staying connected '
          'uses a lot of data (hundreds of megabytes per hour) and more '
          'battery. Best kept for Wi-Fi.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Stay connected'),
          ),
        ],
      ),
    );
    if (ok ?? false) {
      await engine.setBackgroundReceive(true);
    }
  }

  /// The cloud icon: connect or disconnect by hand. On a metered network the
  /// app holds back by itself, and connecting needs a confirmation.
  Future<void> _switchConnection(BuildContext context) async {
    if (!engine.offline && !engine.meteredHold) {
      if (engine.metered) {
        // Back to holding off, so it reconnects by itself on unmetered Wi-Fi
        await engine.setAllowMetered(false);
      } else {
        await engine.setOffline(true);
      }
      return;
    }
    if (engine.metered) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Connect on a metered network?'),
          content: const Text(
            'This network is metered: mobile data, or Wi-Fi shared from a '
            'phone. While connected, kast uses about 7 MB per minute.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Connect'),
            ),
          ],
        ),
      );
      if (!(ok ?? false)) return;
      // Set before going online, so the node attaches once
      engine.allowMetered = true;
    }
    if (engine.offline) {
      await engine.setOffline(false);
    } else {
      await engine.setAllowMetered(true);
    }
  }

  Future<void> _contactMenu(BuildContext context, Conversation c) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('Rename'),
              onTap: () => Navigator.of(context).pop('rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete),
              title: const Text('Delete'),
              onTap: () => Navigator.of(context).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    try {
      if (choice == 'rename') {
        final name = await _askText(
          context,
          title: 'Rename ${c.name}',
          label: 'Name',
          action: 'Rename',
          initial: c.name,
        );
        if (name != null) {
          await engine.renameContact(c, name);
        }
      } else if (choice == 'delete') {
        final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Delete ${c.name}?'),
            content: Text(
              'The conversation and its messages are removed from this phone '
              'and cannot be recovered. ${c.name} is not told.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Delete'),
              ),
            ],
          ),
        );
        if (ok ?? false) {
          await engine.deleteContact(c);
        }
      }
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  Future<void> _accept(BuildContext context) async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (context) => const _AcceptDialog(),
    );
    if (result == null) return;
    try {
      await engine.acceptInvite(result.$1, result.$2);
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final ready = engine.phase == EnginePhase.ready;
      final contacts = engine.conversations;
      return Scaffold(
        appBar: AppBar(
          title: const Text('kast'),
          actions: [
            IconButton(
              tooltip: engine.offline
                  ? 'Offline; tap to connect'
                  : engine.meteredHold
                  ? 'Metered network; tap to connect anyway'
                  : 'Connected; tap to go offline',
              icon: Icon(
                engine.offline
                    ? Icons.cloud_off
                    : engine.meteredHold
                    ? Icons.data_saver_on
                    : Icons.cloud_done,
              ),
              onPressed: engine.canSwitchConnection
                  ? () => _switchConnection(context)
                  : null,
            ),
            IconButton(
              tooltip: engine.backgroundReceive
                  ? 'Staying connected in background'
                  : 'Disconnecting in background',
              icon: Icon(
                engine.backgroundReceive ? Icons.sync : Icons.sync_disabled,
              ),
              onPressed: () => _toggleBackground(context),
            ),
            IconButton(
              tooltip: 'Activity log',
              icon: const Icon(Icons.receipt_long),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => LogPage(engine: engine)),
              ),
            ),
          ],
          bottom: _statusBar(context, engine.status),
        ),
        body: SafeArea(
          child: contacts.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text(
                      'No contacts yet. Invite someone, or accept an invite '
                      'they sent you.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: contacts.length,
                  itemBuilder: (context, i) {
                    final c = contacts[i];
                    final last = c.messages.isEmpty ? null : c.messages.last;
                    return ListTile(
                      leading: CircleAvatar(
                        child: Text(c.name.characters.first.toUpperCase()),
                      ),
                      title: Text(c.name),
                      subtitle: Text(
                        last?.text ??
                            (c.peerJoined
                                ? 'No messages yet'
                                : 'Waiting for them to accept'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: c.unread == 0
                          ? null
                          : Badge(label: Text('${c.unread}')),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => ChatPage(engine: engine, conversation: c),
                        ),
                      ),
                      onLongPress: () => _contactMenu(context, c),
                    );
                  },
                ),
        ),
        bottomNavigationBar: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    icon: const Icon(Icons.person_add),
                    label: const Text('Invite'),
                    onPressed: ready ? () => _invite(context) : null,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.input),
                    label: const Text('Accept invite'),
                    onPressed: ready ? () => _accept(context) : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

void _showError(BuildContext context, Object e) {
  final text = e is FormatException ? e.message : 'Something went wrong: $e';
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

Future<String?> _askText(
  BuildContext context, {
  required String title,
  required String label,
  String action = 'Create invite',
  String initial = '',
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: controller,
        autofocus: true,
        textCapitalization: TextCapitalization.words,
        decoration: InputDecoration(labelText: label),
        onSubmitted: (v) => Navigator.of(context).pop(v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(controller.text),
          child: Text(action),
        ),
      ],
    ),
  );
}

Future<void> showInviteCode(BuildContext context, String name, String code) =>
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Invite for $name'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Let them scan this, or send them the code privately. Anyone '
                'who has it can join this conversation.',
              ),
              const SizedBox(height: 12),
              Center(
                // White behind the code in both themes, so cameras can read it
                child: SizedBox(
                  width: 240,
                  height: 240,
                  child: QrImageView(
                    data: code,
                    backgroundColor: Colors.white,
                    semanticsLabel: 'Invite QR code',
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SelectableText(
                code,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: code)),
            child: const Text('Copy'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );

class _AcceptDialog extends StatefulWidget {
  const _AcceptDialog();

  @override
  State<_AcceptDialog> createState() => _AcceptDialogState();
}

class _AcceptDialogState extends State<_AcceptDialog> {
  final _name = TextEditingController();
  final _code = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Accept invite'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(labelText: 'Their name'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            minLines: 1,
            maxLines: 4,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(labelText: 'Invite code'),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan QR code'),
            onPressed: () async {
              final code = await Navigator.of(context).push(
                MaterialPageRoute<String>(builder: (_) => const ScanPage()),
              );
              if (code != null) {
                _code.text = code;
              }
            },
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop((_name.text, _code.text)),
        child: const Text('Join'),
      ),
    ],
  );
}

/// Full-screen camera view that returns the first QR code it reads.
class ScanPage extends StatefulWidget {
  const ScanPage({super.key});

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  bool _done = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Scan invite')),
    body: MobileScanner(
      onDetect: (capture) {
        final value = capture.barcodes
            .map((b) => b.rawValue)
            .whereType<String>()
            .firstOrNull;
        if (value != null && !_done) {
          _done = true;
          Navigator.of(context).pop(value);
        }
      },
      errorBuilder: (context, error) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            'The camera is not available. Allow camera access for kast in '
            'the phone\'s settings, or paste the code instead.',
            textAlign: TextAlign.center,
          ),
        ),
      ),
    ),
  );
}

class LogPage extends StatelessWidget {
  const LogPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Activity log')),
    body: SafeArea(
      child: ListenableBuilder(
        listenable: engine,
        builder: (context, _) => ListView.builder(
          padding: const EdgeInsets.all(12),
          itemCount: engine.log.length,
          itemBuilder: (context, i) => Text(
            engine.log[i],
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
        ),
      ),
    ),
  );
}

class ChatPage extends StatefulWidget {
  const ChatPage({required this.engine, required this.conversation, super.key});

  final ChatEngine engine;
  final Conversation conversation;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _textController = TextEditingController();
  final _scroll = ScrollController();
  final _messageFocus = FocusNode();
  int _shownMessages = 0;

  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conversation;

  @override
  void initState() {
    super.initState();
    engine.viewing = conv;
    WidgetsBinding.instance.addPostFrameCallback((_) => engine.markRead(conv));
  }

  @override
  void dispose() {
    if (identical(engine.viewing, conv)) {
      engine.viewing = null;
    }
    _textController.dispose();
    _scroll.dispose();
    _messageFocus.dispose();
    super.dispose();
  }

  void _send() {
    final text = _textController.text;
    if (text.trim().isEmpty) return;
    final excess = engine.excessBytes(conv, text);
    if (excess > 0) {
      // Leave the text in the field so it can be shortened or split
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Message too long by about $excess bytes')),
      );
      return;
    }
    _textController.clear();
    // Keep the keyboard up so several messages can be typed in a row
    _messageFocus.requestFocus();
    unawaited(engine.send(conv, text));
  }

  void _scrollToEndIfNew() {
    if (conv.messages.length == _shownMessages) return;
    _shownMessages = conv.messages.length;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      _scrollToEndIfNew();
      final scheme = Theme.of(context).colorScheme;
      final invite = conv.invite;
      final String state;
      final held = engine.offline || engine.meteredHold;
      final canSend = conv.open && conv.peerJoined && !held;
      if (engine.offline) {
        state = 'You are offline; connect from the contact list';
      } else if (engine.meteredHold) {
        state = 'Metered network; connect from the contact list';
      } else if (conv.identityChanged) {
        state = 'Warning: their identity changed; new messages are ignored';
      } else if (!conv.peerJoined) {
        state = 'Waiting for them to accept the invite';
      } else if (conv.peerRoute != null) {
        state = 'Direct delivery available';
      } else {
        state = 'They appear offline; messages will wait for them';
      }
      return Scaffold(
        appBar: AppBar(
          title: Text(conv.name),
          actions: [
            if (invite != null && !conv.peerJoined)
              IconButton(
                tooltip: 'Show invite code',
                icon: const Icon(Icons.key),
                onPressed: () => showInviteCode(context, conv.name, invite),
              ),
            if (conv.safetyCode != null)
              IconButton(
                tooltip: 'Verify contact',
                icon: const Icon(Icons.verified_user_outlined),
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: const Text('Safety code'),
                    content: Text(
                      '${conv.safetyCode}\n\nCompare this with the code '
                      '${conv.name} sees, in person or on a call. If they '
                      'match, nobody is sitting between you.',
                    ),
                    actions: [
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Done'),
                      ),
                    ],
                  ),
                ),
              ),
          ],
          bottom: _statusBar(context, state),
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(12),
                  itemCount: conv.messages.length,
                  itemBuilder: (context, i) {
                    final m = conv.messages[i];
                    return Align(
                      alignment: m.mine
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.sizeOf(context).width * 0.8,
                        ),
                        margin: const EdgeInsets.symmetric(vertical: 4),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: m.mine
                              ? scheme.primaryContainer
                              : scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(m.text),
                            if (m.info.isNotEmpty)
                              Text(
                                m.info,
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _textController,
                        focusNode: _messageFocus,
                        enabled: canSend,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                          hintText: 'Message',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Send',
                      icon: const Icon(Icons.send),
                      onPressed: canSend ? _send : null,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
