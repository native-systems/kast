import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'chat_engine.dart';

const _brand = Color(0xFF00695C);
const _green = Color(0xFF2E9E5B);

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

  ThemeData _theme(Brightness brightness) {
    final scheme = ColorScheme.fromSeed(seedColor: _brand, brightness: brightness);
    return ThemeData(
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0.5,
        shadowColor: scheme.shadow,
      ),
      snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Kast',
    debugShowCheckedModeBanner: false,
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: ContactsPage(engine: engine),
  );
}

// ------------------------------------------------------------------ helpers

const _avatarColors = [
  Color(0xFF00897B),
  Color(0xFF5E35B1),
  Color(0xFFD81B60),
  Color(0xFF3949AB),
  Color(0xFFEF6C00),
  Color(0xFF00838F),
  Color(0xFF7CB342),
  Color(0xFF6D4C41),
];

class _Avatar extends StatelessWidget {
  const _Avatar(this.conversation, {this.radius = 24});

  final Conversation conversation;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final color = _avatarColors[conversation.notificationId % _avatarColors.length];
    final name = conversation.name.trim();
    return CircleAvatar(
      radius: radius,
      backgroundColor: color,
      child: Text(
        name.isEmpty ? '?' : name.characters.first.toUpperCase(),
        style: TextStyle(
          color: Colors.white,
          fontSize: radius * 0.85,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

DateTime _day(DateTime t) => DateTime(t.year, t.month, t.day);

String _time(BuildContext context, int ts) =>
    TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(ts)).format(context);

/// "Today", "Yesterday" or a date, for separators in a chat.
String _dayLabel(BuildContext context, DateTime day) {
  final days = _day(DateTime.now()).difference(day).inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  return MaterialLocalizations.of(context).formatMediumDate(day);
}

/// A time for today's messages and a short date for older ones.
String _shortWhen(BuildContext context, int ts) {
  final t = DateTime.fromMillisecondsSinceEpoch(ts);
  if (_day(t) == _day(DateTime.now())) return _time(context, ts);
  return MaterialLocalizations.of(context).formatShortMonthDay(t);
}

void _showError(BuildContext context, Object e) {
  final text = e is FormatException ? e.message : 'Something went wrong: $e';
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

/// Run [work] behind a blocking progress dialog.
Future<T> _withProgress<T>(
  BuildContext context,
  String label,
  Future<T> Function() work,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  unawaited(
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
    ),
  );
  try {
    return await work();
  } finally {
    navigator.pop();
  }
}

Future<String?> _askText(
  BuildContext context, {
  required String title,
  required String label,
  required String action,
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
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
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

/// Go online. On a metered network this asks first.
Future<void> _connect(BuildContext context, ChatEngine engine) async {
  if (engine.metered && !engine.allowMetered) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Connect on a metered network?'),
        content: const Text(
          'This network is metered: mobile data, or Wi-Fi shared from a '
          'phone. While connected, Kast uses about 7 MB per minute.',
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

Future<void> _rename(BuildContext context, ChatEngine engine, Conversation c) async {
  final name = await _askText(
    context,
    title: 'Rename contact',
    label: 'Name',
    action: 'Save',
    initial: c.name,
  );
  if (name == null || !context.mounted) return;
  try {
    await engine.renameContact(c, name);
  } on Object catch (e) {
    if (context.mounted) _showError(context, e);
  }
}

/// Ask, then delete. Returns whether the contact was deleted.
Future<bool> _delete(BuildContext context, ChatEngine engine, Conversation c) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Delete ${c.name}?'),
      content: Text(
        'The conversation and its messages are removed from this phone and '
        'cannot be recovered. ${c.name} is not told.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (!(ok ?? false)) return false;
  await engine.deleteContact(c);
  return true;
}

void _openChat(
  BuildContext context,
  ChatEngine engine,
  Conversation c, {
  bool replace = false,
}) {
  final route = MaterialPageRoute<void>(
    builder: (_) => ChatPage(engine: engine, conversation: c),
  );
  if (replace) {
    unawaited(Navigator.of(context).pushReplacement(route));
  } else {
    unawaited(Navigator.of(context).push(route));
  }
}

// ----------------------------------------------------------- contact list

class ContactsPage extends StatelessWidget {
  const ContactsPage({required this.engine, super.key});

  final ChatEngine engine;

  Future<void> _invite(BuildContext context) async {
    final name = await _askText(
      context,
      title: 'Invite someone',
      label: 'Their name',
      action: 'Continue',
    );
    if (name == null || !context.mounted) return;
    try {
      final code = await _withProgress(
        context,
        'Creating a private conversation…',
        () => engine.createInvite(name),
      );
      final c = engine.conversations.firstWhere((c) => c.invite == code);
      if (context.mounted) {
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => InvitePage(engine: engine, conversation: c),
            ),
          ),
        );
      }
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  Future<void> _join(BuildContext context, String name, String code) async {
    try {
      await _withProgress(
        context,
        'Joining the conversation…',
        () => engine.acceptInvite(name, code),
      );
      final c = engine.conversations.last;
      if (context.mounted) _openChat(context, engine, c);
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  Future<void> _scan(BuildContext context) async {
    final code = await Navigator.of(
      context,
    ).push(MaterialPageRoute<String>(builder: (_) => const ScanPage()));
    if (code == null || !context.mounted) return;
    final name = await _askText(
      context,
      title: 'Invite scanned',
      label: 'Their name',
      action: 'Join',
    );
    if (name == null || !context.mounted) return;
    await _join(context, name, code);
  }

  Future<void> _paste(BuildContext context) async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (context) => const _PasteDialog(),
    );
    if (result == null || !context.mounted) return;
    await _join(context, result.$1, result.$2);
  }

  Future<void> _newContact(BuildContext context) async {
    if (engine.link != Link.online) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Connect first to add a contact')));
      return;
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: const Text('Invite someone'),
              subtitle: const Text('Show a code for them to scan'),
              onTap: () => Navigator.of(context).pop('invite'),
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('Scan an invite'),
              subtitle: const Text('Use the camera on their code'),
              onTap: () => Navigator.of(context).pop('scan'),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste),
              title: const Text('Paste an invite code'),
              subtitle: const Text('If they sent it to you as text'),
              onTap: () => Navigator.of(context).pop('paste'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    switch (choice) {
      case 'invite':
        await _invite(context);
      case 'scan':
        await _scan(context);
      case 'paste':
        await _paste(context);
    }
  }

  Future<void> _contactMenu(BuildContext context, Conversation c) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Rename'),
              onTap: () => Navigator.of(context).pop('rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete'),
              onTap: () => Navigator.of(context).pop('delete'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    if (choice == 'rename') {
      await _rename(context, engine, c);
    } else if (choice == 'delete') {
      await _delete(context, engine, c);
    }
  }

  Widget _tile(BuildContext context, Conversation c) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final last = c.messages.isEmpty ? null : c.messages.last;
    final preview = last == null
        ? (c.peerJoined ? 'Say hello' : 'Invite not accepted yet')
        : '${last.mine ? 'You: ' : ''}${last.text}';
    final unread = c.unread > 0;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: _Avatar(c),
      title: Text(
        c.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.titleMedium?.copyWith(
          fontWeight: unread ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      subtitle: Text(
        preview,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.bodyMedium?.copyWith(
          color: unread ? scheme.onSurface : scheme.onSurfaceVariant,
          fontStyle: last == null ? FontStyle.italic : null,
        ),
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (last != null)
            Text(
              _shortWhen(context, last.ts),
              style: text.labelSmall?.copyWith(
                color: unread ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          if (unread) ...[
            const SizedBox(height: 6),
            Badge(
              label: Text('${c.unread}'),
              backgroundColor: scheme.primary,
              textColor: scheme.onPrimary,
            ),
          ],
        ],
      ),
      onTap: () => _openChat(context, engine, c),
      onLongPress: () => _contactMenu(context, c),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final text = Theme.of(context).textTheme;
      final contacts = List.of(engine.conversations)
        ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
      return Scaffold(
        appBar: AppBar(
          titleSpacing: 20,
          toolbarHeight: 72,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Kast',
                style: text.headlineSmall?.copyWith(fontWeight: FontWeight.w600),
              ),
              _LinkLine(engine: engine),
            ],
          ),
          actions: [
            IconButton(
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => SettingsPage(engine: engine)),
              ),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              _LinkBanner(engine: engine),
              Expanded(
                child: contacts.isEmpty
                    ? const _EmptyState()
                    : ListView.builder(
                        padding: const EdgeInsets.only(top: 4, bottom: 96),
                        itemCount: contacts.length,
                        itemBuilder: (context, i) => _tile(context, contacts[i]),
                      ),
              ),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          icon: const Icon(Icons.person_add_alt_1),
          label: const Text('New contact'),
          onPressed: () => _newContact(context),
        ),
      );
    },
  );
}

/// Small coloured dot and a word for the connection, under the app title.
class _LinkLine extends StatelessWidget {
  const _LinkLine({required this.engine});

  final ChatEngine engine;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (color, label) = switch (engine.link) {
      Link.online => (_green, 'Connected'),
      Link.connecting => (const Color(0xFFE0A100), 'Connecting…'),
      Link.offline => (scheme.outline, 'Offline'),
      Link.metered => (scheme.outline, 'Paused'),
      Link.failed => (scheme.error, 'Could not start'),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// Explains why the app is not connected, with the way out.
class _LinkBanner extends StatelessWidget {
  const _LinkBanner({required this.engine});

  final ChatEngine engine;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final IconData icon;
    final String message;
    String? action;
    VoidCallback? onAction;
    switch (engine.link) {
      case Link.offline:
        icon = Icons.cloud_off_outlined;
        message = 'You are offline. Messages will arrive when you reconnect.';
        action = 'Go online';
        onAction = () => _connect(context, engine);
      case Link.metered:
        icon = Icons.data_saver_on_outlined;
        message = 'Paused to save data on a metered network.';
        action = 'Connect';
        onAction = () => _connect(context, engine);
      case Link.failed:
        icon = Icons.error_outline;
        message = engine.status;
      case Link.online when engine.metered:
        icon = Icons.data_usage;
        message = 'Connected on a metered network.';
        action = 'Pause';
        onAction = () => engine.setAllowMetered(false);
      default:
        return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(icon, color: scheme.onSecondaryContainer),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(message, style: TextStyle(color: scheme.onSecondaryContainer)),
            ),
          ),
          if (action != null)
            TextButton(
              onPressed: engine.canSwitchConnection ? onAction : null,
              child: Text(action),
            ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(40, 0, 40, 80),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                color: scheme.primaryContainer,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.forum_outlined,
                size: 44,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 24),
            Text('No conversations yet', style: text.titleLarge),
            const SizedBox(height: 8),
            Text(
              'Kast sends messages straight between phones, with no server '
              'in between. Add a contact to start.',
              textAlign: TextAlign.center,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

// ----------------------------------------------------------------- invites

/// Shows an invite as a QR code and turns into the chat once it is accepted.
class InvitePage extends StatefulWidget {
  const InvitePage({required this.engine, required this.conversation, super.key});

  final ChatEngine engine;
  final Conversation conversation;

  @override
  State<InvitePage> createState() => _InvitePageState();
}

class _InvitePageState extends State<InvitePage> {
  bool _left = false;

  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conversation;

  @override
  void initState() {
    super.initState();
    engine.addListener(_onChange);
  }

  @override
  void dispose() {
    engine.removeListener(_onChange);
    super.dispose();
  }

  void _onChange() {
    if (conv.peerJoined && !_left && mounted) {
      _left = true;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('${conv.name} joined')));
      _openChat(context, engine, conv, replace: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final code = conv.invite ?? '';
    return Scaffold(
      appBar: AppBar(title: Text('Invite ${conv.name}')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(32, 8, 32, 32),
          children: [
            Text(
              'Ask ${conv.name} to open Kast, tap New contact and scan this code.',
              textAlign: TextAlign.center,
              style: text.bodyLarge,
            ),
            const SizedBox(height: 24),
            Center(
              // White behind the code in both themes, so cameras can read it
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: scheme.outlineVariant),
                ),
                child: QrImageView(
                  data: code,
                  size: 264,
                  backgroundColor: Colors.white,
                  semanticsLabel: 'Invite QR code',
                ),
              ),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 12),
                Text(
                  'Waiting for ${conv.name} to join…',
                  style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Center(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.copy, size: 18),
                label: const Text('Copy invite code'),
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: code)));
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('Invite code copied')));
                },
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Only share this with ${conv.name}: whoever uses it first joins '
              'the conversation.',
              textAlign: TextAlign.center,
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _PasteDialog extends StatefulWidget {
  const _PasteDialog();

  @override
  State<_PasteDialog> createState() => _PasteDialogState();
}

class _PasteDialogState extends State<_PasteDialog> {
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
    title: const Text('Paste an invite'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: 'Their name',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _code,
            minLines: 2,
            maxLines: 4,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'Invite code',
              border: OutlineInputBorder(),
            ),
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
    backgroundColor: Colors.black,
    appBar: AppBar(
      title: const Text('Scan an invite'),
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
    ),
    body: Stack(
      fit: StackFit.expand,
      children: [
        MobileScanner(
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
          errorBuilder: (context, error) => const Center(
            child: Padding(
              padding: EdgeInsets.all(32),
              child: Text(
                'The camera is not available. Allow camera access for Kast in '
                'the phone\'s settings, or paste the code instead.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white),
              ),
            ),
          ),
        ),
        // Frame showing where to hold the code
        IgnorePointer(
          child: Center(
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white, width: 3),
                borderRadius: BorderRadius.circular(28),
              ),
            ),
          ),
        ),
        const Align(
          alignment: Alignment(0, 0.75),
          child: Text(
            'Point the camera at the invite code',
            style: TextStyle(color: Colors.white, fontSize: 16),
          ),
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------- settings

class SettingsPage extends StatelessWidget {
  const SettingsPage({required this.engine, super.key});

  final ChatEngine engine;

  Future<void> _setBackground(BuildContext context, bool value) async {
    if (!value) {
      await engine.setBackgroundReceive(false);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Receive in the background?'),
        content: const Text(
          'Messages will arrive and notify you while the app is closed. '
          'Staying connected uses a lot of data, hundreds of megabytes per '
          'hour, and more battery, so it is best kept for Wi-Fi.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Turn on'),
          ),
        ],
      ),
    );
    if (ok ?? false) {
      await engine.setBackgroundReceive(true);
    }
  }

  Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
    child: Text(
      title,
      style: Theme.of(
        context,
      ).textTheme.labelLarge?.copyWith(color: Theme.of(context).colorScheme.primary),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      const pad = EdgeInsets.symmetric(horizontal: 20);
      return Scaffold(
        appBar: AppBar(title: const Text('Settings')),
        body: SafeArea(
          child: ListView(
            children: [
              _section(context, 'Connection'),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.cloud_outlined),
                title: const Text('Online'),
                subtitle: Text(switch (engine.link) {
                  Link.online => 'Connected to the network',
                  Link.connecting => 'Connecting…',
                  Link.offline => 'Off: nothing is sent or received',
                  Link.metered => 'Paused on a metered network',
                  Link.failed => 'Could not start',
                }),
                value: !engine.offline,
                onChanged: engine.canSwitchConnection
                    ? (on) => on ? _connect(context, engine) : engine.setOffline(true)
                    : null,
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.notifications_active_outlined),
                title: const Text('Receive in the background'),
                subtitle: const Text(
                  'Stay connected and notify when the app is closed. Uses much '
                  'more data.',
                ),
                value: engine.backgroundReceive,
                onChanged: (v) => _setBackground(context, v),
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.data_saver_on_outlined),
                title: const Text('Metered networks'),
                subtitle: Text(
                  engine.metered
                      ? 'This network is metered. Kast waits for your go-ahead '
                            'before connecting.'
                      : 'On mobile data or a phone hotspot, Kast waits for '
                            'your go-ahead before connecting.',
                ),
              ),
              _section(context, 'Advanced'),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.route_outlined),
                title: const Text('Show delivery details'),
                subtitle: const Text(
                  'Under each message, show how it travelled and how long it took.',
                ),
                value: engine.showDetails,
                onChanged: engine.setShowDetails,
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.receipt_long_outlined),
                title: const Text('Activity log'),
                subtitle: const Text('What the app is doing on the network'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => LogPage(engine: engine)),
                ),
              ),
              _section(context, 'About'),
              const ListTile(
                contentPadding: pad,
                leading: Icon(Icons.lock_outline),
                title: Text('Private by design'),
                subtitle: Text(
                  'Messages are end-to-end encrypted and travel peer to peer '
                  'over the Veilid network. There are no accounts and no '
                  'servers.',
                ),
              ),
              const ListTile(
                contentPadding: pad,
                leading: Icon(Icons.info_outline),
                title: Text('Kast'),
                subtitle: Text('Proof of concept · version 1.0.0'),
              ),
            ],
          ),
        ),
      );
    },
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
          // Newest at the bottom, and the view stays there
          reverse: true,
          padding: const EdgeInsets.all(16),
          itemCount: engine.log.length,
          itemBuilder: (context, i) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              engine.log[engine.log.length - 1 - i],
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
      ),
    ),
  );
}

// -------------------------------------------------------------------- chat

class ChatPage extends StatefulWidget {
  const ChatPage({required this.engine, required this.conversation, super.key});

  final ChatEngine engine;
  final Conversation conversation;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _textController = TextEditingController();
  final _messageFocus = FocusNode();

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
        SnackBar(content: Text('Message too long by about $excess characters')),
      );
      return;
    }
    _textController.clear();
    // Keep the keyboard up so several messages can be typed in a row
    _messageFocus.requestFocus();
    unawaited(engine.send(conv, text));
  }

  void _showInvite() {
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => InvitePage(engine: engine, conversation: conv),
        ),
      ),
    );
  }

  void _verify() {
    final text = Theme.of(context).textTheme;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.verified_user_outlined),
          title: const Text('Safety code'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                conv.safetyCode ?? '',
                textAlign: TextAlign.center,
                style: text.headlineSmall?.copyWith(
                  fontFamily: 'monospace',
                  letterSpacing: 1.5,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Compare this with the code ${conv.name} sees, in person or '
                'on a call. If they match, nobody is sitting between you.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _menu(String choice) async {
    switch (choice) {
      case 'verify':
        _verify();
      case 'invite':
        _showInvite();
      case 'rename':
        await _rename(context, engine, conv);
      case 'delete':
        final navigator = Navigator.of(context);
        if (await _delete(context, engine, conv)) {
          navigator.pop();
        }
    }
  }

  /// One line about the contact, and whether they can be reached right now.
  (String, bool) _presence() {
    if (conv.identityChanged) {
      return ('Identity changed · new messages are blocked', false);
    }
    if (!conv.peerJoined) return ('Invite not accepted yet', false);
    if (engine.link != Link.online) return ('Waiting for network', false);
    if (conv.peerRoute != null) return ('Online', true);
    return ('Away · messages will wait for them', false);
  }

  Widget _waitingCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.hourglass_top, size: 40, color: scheme.primary),
            const SizedBox(height: 16),
            Text(
              '${conv.name} has not joined yet',
              style: text.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'You can write as soon as they scan your invite.',
              textAlign: TextAlign.center,
              style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (conv.invite != null) ...[
              const SizedBox(height: 20),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.qr_code_2),
                label: const Text('Show invite'),
                onPressed: _showInvite,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _emptyChat(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 32, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              'Messages here are end-to-end encrypted.\nSay hello to ${conv.name}.',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final scheme = Theme.of(context).colorScheme;
      final text = Theme.of(context).textTheme;
      final (presence, online) = _presence();
      final canSend = conv.open && conv.peerJoined && engine.link == Link.online;

      // Messages oldest first, with a separator before each new day
      final items = <Widget>[];
      DateTime? lastDay;
      for (final m in conv.messages) {
        final day = _day(DateTime.fromMillisecondsSinceEpoch(m.ts));
        if (day != lastDay) {
          lastDay = day;
          items.add(_DayChip(_dayLabel(context, day)));
        }
        items.add(_Bubble(message: m, showDetails: engine.showDetails));
      }

      return Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: Row(
            children: [
              _Avatar(conv, radius: 18),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      conv.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      presence,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall?.copyWith(
                        color: online ? _green : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            PopupMenuButton<String>(
              onSelected: _menu,
              itemBuilder: (context) => [
                if (conv.safetyCode != null)
                  const PopupMenuItem(value: 'verify', child: Text('Verify safety code')),
                if (conv.invite != null && !conv.peerJoined)
                  const PopupMenuItem(value: 'invite', child: Text('Show invite')),
                const PopupMenuItem(value: 'rename', child: Text('Rename')),
                const PopupMenuItem(value: 'delete', child: Text('Delete')),
              ],
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: !conv.peerJoined
                    ? _waitingCard(context)
                    : items.isEmpty
                    ? _emptyChat(context)
                    : ListView.builder(
                        // Newest at the bottom, and the view stays there
                        reverse: true,
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                        itemCount: items.length,
                        itemBuilder: (context, i) => items[items.length - 1 - i],
                      ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 8, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _textController,
                        focusNode: _messageFocus,
                        enabled: canSend,
                        minLines: 1,
                        maxLines: 5,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          hintText: canSend
                              ? 'Message'
                              : conv.peerJoined
                              ? 'Waiting for network'
                              : 'Waiting for ${conv.name}',
                          filled: true,
                          fillColor: scheme.surfaceContainerHigh,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 12,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(24),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    IconButton.filled(
                      tooltip: 'Send',
                      icon: const Icon(Icons.send_rounded),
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

class _DayChip extends StatelessWidget {
  const _DayChip(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          label,
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.message, required this.showDetails});

  final ChatMessage message;
  final bool showDetails;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final mine = message.mine;
    final background = mine ? scheme.primary : scheme.surfaceContainerHigh;
    final foreground = mine ? scheme.onPrimary : scheme.onSurface;
    final faint = foreground.withValues(alpha: 0.7);
    const round = Radius.circular(18);
    const tail = Radius.circular(4);
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () {
          unawaited(Clipboard.setData(ClipboardData(text: message.text)));
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('Message copied')));
        },
        child: Container(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.78,
          ),
          margin: const EdgeInsets.symmetric(vertical: 2),
          padding: const EdgeInsets.fromLTRB(14, 8, 12, 6),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.only(
              topLeft: round,
              topRight: round,
              bottomLeft: mine ? round : tail,
              bottomRight: mine ? tail : round,
            ),
          ),
          child: IntrinsicWidth(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(message.text, style: text.bodyLarge?.copyWith(color: foreground)),
                const SizedBox(height: 2),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(
                      _time(context, message.ts),
                      style: text.labelSmall?.copyWith(color: faint),
                    ),
                    if (mine) ...[
                      const SizedBox(width: 4),
                      Icon(
                        message.delivered
                            ? Icons.done_all
                            : message.stored
                            ? Icons.done
                            : Icons.schedule,
                        size: 15,
                        color: faint,
                      ),
                    ],
                  ],
                ),
                if (showDetails && message.info.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      message.info,
                      style: text.labelSmall?.copyWith(color: faint),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
