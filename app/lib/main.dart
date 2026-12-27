import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:qr_code_scanner_plus/qr_code_scanner_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:veilid/veilid.dart' show KeyPair;

import 'backup_page.dart';
import 'call.dart';
import 'chat_engine.dart';
import 'extra_pages.dart';
import 'links.dart';
import 'logo.dart';
import 'picture_clean.dart';
import 'relay.dart' show relayOrigin, relayUnprotected, shortOnion;
import 'relay_page.dart';
import 'search.dart';
import 'share_app_page.dart';
import 'tor.dart';
import 'usage.dart';
import 'usage_page.dart';
import 'welcome.dart';

/// Kept equal to the version in pubspec.yaml by a test
const kastVersion = '1.0.0-beta.2';

/// Which build this is: the commit it was made from and when, passed at build
/// time with --dart-define (see README). Both are empty in a build made
/// without them, and the About section then shows the version alone.
const _buildCommit = String.fromEnvironment('KAST_COMMIT');
const _buildTime = String.fromEnvironment('KAST_BUILD_TIME');

String _aboutVersionLine() {
  final build = [
    if (_buildCommit.isNotEmpty) _buildCommit,
    if (_buildTime.isNotEmpty) 'built $_buildTime',
  ].join(' · ');
  return build.isEmpty
      ? 'Version $kastVersion'
      : 'Version $kastVersion\n$build';
}

const _brand = Color(0xFF1976D2);
const _green = Color(0xFF2E9E5B);

/// Ending or refusing a call: the same red in light and in dark, where the
/// theme's own colour for errors turns pale
const _red = Color(0xFFBA1A1A);

void main() {
  final engine = ChatEngine();
  // Nothing that goes wrong may close the app without a trace: errors are
  // noted in the engine's log, which the user can open and copy
  runZonedGuarded(() {
    final binding = WidgetsFlutterBinding.ensureInitialized();
    // Nothing is drawn until what was saved has been read: only then is it
    // known whether to show the welcome or the conversations. The launch
    // screen stays until then; a start that fails or drags on is shown too.
    binding.deferFirstFrame();
    var shown = false;
    late final VoidCallback check;
    void show() {
      if (shown) return;
      shown = true;
      engine.removeListener(check);
      binding.allowFirstFrame();
    }

    check = () {
      if (engine.profileLoaded) show();
    };
    engine.addListener(check);
    Timer(const Duration(seconds: 3), show);
    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      engine.noteError('screen', details.exception);
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      engine.noteError('platform', error);
      return true;
    };
    unawaited(engine.start().whenComplete(show));
    runApp(KastApp(engine: engine));
  }, (error, stack) => engine.noteError('background', error));
}

class KastApp extends StatefulWidget {
  const KastApp({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<KastApp> createState() => _KastAppState();
}

class _KastAppState extends State<KastApp> with WidgetsBindingObserver {
  ChatEngine get engine => widget.engine;

  final _navigator = GlobalKey<NavigatorState>();
  bool _callShown = false;

  /// The call whose page was opened without being asked
  String? _callOpened;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    engine.addListener(_showCall);
    engine.addListener(_showShared);
  }

  /// Something was shared to Kast from another app, or a contact's
  /// shortcut was tapped: go to the conversation it names, or ask which.
  void _showShared() {
    final navigator = _navigator.currentState;
    if (engine.shared == null ||
        navigator == null ||
        !engine.profileLoaded ||
        !engine.welcomed) {
      return;
    }
    final shared = engine.takeShared()!;
    final conv = shared.key == null
        ? null
        : engine.conversations
              .where((c) => shortcutKey(c.id) == shared.key)
              .firstOrNull;
    void open(Conversation c) {
      navigator
        ..popUntil((route) => route.isFirst)
        ..push(
          MaterialPageRoute<void>(
            builder: (_) => ChatPage(
              engine: engine,
              conversation: c,
              shared: shared.isEmpty ? null : shared.only(),
            ),
          ),
        );
    }

    // After this frame: the listener may run while the pages are built
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (conv != null && (shared.isEmpty || engine.canReceiveShare(conv))) {
        open(conv);
      } else if (shared.isEmpty) {
        // A shortcut to a conversation that is gone: the list is the answer
      } else {
        final chosen = await navigator.push(
          MaterialPageRoute<Conversation>(
            fullscreenDialog: true,
            builder: (_) => ShareToPage(engine: engine, shared: shared),
          ),
        );
        if (chosen == null) {
          shared.discard();
        } else if (mounted) {
          open(chosen);
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    engine.removeListener(_showCall);
    engine.removeListener(_showShared);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// A new call takes the whole screen, whatever page was open. Its page
  /// can be left for the rest of the app; it is not opened again by itself.
  void _showCall() {
    final call = engine.call;
    if (call == null || call.id == _callOpened) return;
    _callOpened = call.id;
    _openCall();
  }

  /// Opens the page of the call in progress, from a new call or from the bar
  void _openCall() {
    final navigator = _navigator.currentState;
    if (engine.call == null || _callShown || navigator == null) {
      return;
    }
    setState(() => _callShown = true);
    navigator
        .push(
          MaterialPageRoute<void>(
            fullscreenDialog: true,
            builder: (_) => CallPage(engine: engine),
          ),
        )
        .whenComplete(() {
          if (mounted) setState(() => _callShown = false);
        });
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
    final light = brightness == Brightness.light;
    // Only the accents come from the brand colour. Backgrounds, and the text
    // and lines on them, are plain greys whatever the accent is.
    final scheme =
        ColorScheme.fromSeed(
          seedColor: _brand,
          brightness: brightness,
        ).copyWith(
          surface: Color(light ? 0xFFFAFAFA : 0xFF131313),
          surfaceDim: Color(light ? 0xFFDADADA : 0xFF131313),
          surfaceBright: Color(light ? 0xFFFAFAFA : 0xFF393939),
          surfaceContainerLowest: Color(light ? 0xFFFFFFFF : 0xFF0E0E0E),
          surfaceContainerLow: Color(light ? 0xFFF4F4F4 : 0xFF1B1B1B),
          surfaceContainer: Color(light ? 0xFFEEEEEE : 0xFF1F1F1F),
          surfaceContainerHigh: Color(light ? 0xFFE8E8E8 : 0xFF2A2A2A),
          surfaceContainerHighest: Color(light ? 0xFFE3E3E3 : 0xFF353535),
          onSurface: Color(light ? 0xFF1B1B1B : 0xFFE2E2E2),
          onSurfaceVariant: Color(light ? 0xFF474747 : 0xFFC6C6C6),
          outline: Color(light ? 0xFF777777 : 0xFF919191),
          outlineVariant: Color(light ? 0xFFC6C6C6 : 0xFF474747),
          inverseSurface: Color(light ? 0xFF303030 : 0xFFE2E2E2),
          onInverseSurface: Color(light ? 0xFFF1F1F1 : 0xFF303030),
          surfaceTint: Colors.transparent,
        );
    return ThemeData(
      colorScheme: scheme,
      fontFamily: 'IBM Plex Sans',
      // Material's type scale spreads letters apart (up to half a pixel each);
      // keep the font's own spacing instead
      typography: Typography.material2021(
        colorScheme: scheme,
        englishLike: Typography.englishLike2021.apply(letterSpacingFactor: 0),
      ),
      scaffoldBackgroundColor: scheme.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0.5,
        shadowColor: scheme.shadow,
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
      ),
      // Every popup menu gets the same rounded frame
      // Menus are plain grey: no tint of the accent
      popupMenuTheme: PopupMenuThemeData(
        color: scheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        iconColor: scheme.onSurfaceVariant,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: engine.theme,
    builder: (context, theme, _) => _app(theme),
  );

  Widget _app(String theme) => MaterialApp(
    title: 'Kast',
    navigatorKey: _navigator,
    debugShowCheckedModeBanner: false,
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    themeMode: switch (theme) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    },
    // Above every page: the way back to a call whose page was left
    builder: (context, child) => ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final call = engine.call;
        if (call == null || _callShown) return child!;
        return Column(
          children: [
            _CallBar(call: call, onTap: _openCall),
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                child: child!,
              ),
            ),
          ],
        );
      },
    ),
    home: ListenableBuilder(
      listenable: engine,
      // The welcome waits until it is known that nothing was saved before
      builder: (context, _) =>
          engine.profileLoaded &&
              (WelcomePage.everyStart ? !engine.welcomeDone : !engine.welcomed)
          // The welcome is dark whatever the phone's setting, and so are the
          // clock and the icons the system draws over it
          ? AnnotatedRegion<SystemUiOverlayStyle>(
              value: SystemUiOverlayStyle.light.copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: Colors.black,
                systemNavigationBarIconBrightness: Brightness.light,
              ),
              child: Theme(
                data: _theme(Brightness.dark),
                child: WelcomePage(engine: engine),
              ),
            )
          : ContactsPage(engine: engine),
    ),
  );
}

// ------------------------------------------------------------------ helpers

/// A blend of two colours that is always the same for the same
/// [seed]: the picture of a contact or group that has none.
Gradient avatarBlend(String seed) {
  // FNV-1a: the same on every run, unlike String.hashCode
  var h = 0x811c9dc5;
  for (final unit in seed.codeUnits) {
    h = ((h ^ unit) * 0x01000193) & 0xffffffff;
  }
  final hue = (h % 360).toDouble();
  // Neighbouring hues blend without turning grey in between
  final step = 28.0 + (h >> 9) % 40;
  final turn = (h >> 16) % 2 == 0 ? 1 : -1;
  Color at(double shift, double lightness) => HSLColor.fromAHSL(
    1,
    (hue + turn * shift) % 360,
    0.62,
    lightness,
  ).toColor();
  final angle = ((h >> 24) % 8) * math.pi / 4;
  return LinearGradient(
    begin: Alignment(-math.cos(angle), -math.sin(angle)),
    end: Alignment(math.cos(angle), math.sin(angle)),
    colors: [at(0, 0.56), at(step, 0.52)],
  );
}

/// A round picture: [image] if there is one, else a blend with [child] on it
class _Disc extends StatelessWidget {
  const _Disc({
    required this.seed,
    required this.radius,
    this.image,
    this.child,
  });

  final String seed;
  final double radius;
  final ImageProvider? image;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Container(
    width: radius * 2,
    height: radius * 2,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: avatarBlend(seed),
    ),
    foregroundDecoration: image == null
        ? null
        : BoxDecoration(
            shape: BoxShape.circle,
            image: DecorationImage(image: image!, fit: BoxFit.cover),
          ),
    alignment: Alignment.center,
    child: image == null ? child : null,
  );
}

class _Avatar extends StatelessWidget {
  const _Avatar(this.conversation, {this.radius = 28});

  final Conversation conversation;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final name = conversation.name.trim();
    final picture = conversation.picture;
    return _Disc(
      seed: conversation.id,
      radius: radius,
      image: picture != null && File(picture).existsSync()
          // Decoded small: a list shows many of these
          ? ResizeImage(FileImage(File(picture)), width: 256)
          : null,
      child: conversation.isGroup
          ? Icon(Icons.groups, color: Colors.white, size: radius)
          : Text(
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
    TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(ts))
        .format(context);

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

/// Show a form as a sheet that rises above the keyboard.
Future<T?> _showFormSheet<T>(BuildContext context, Widget form) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            child: form,
          ),
        ),
      ),
    );

InputDecoration _fieldDecoration(
  BuildContext context,
  String label, {
  Widget? suffix,
}) => InputDecoration(
  hintText: label,
  filled: true,
  fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
  suffixIcon: suffix,
  border: OutlineInputBorder(
    borderRadius: BorderRadius.circular(16),
    borderSide: BorderSide.none,
  ),
);

/// Icon, title and a line of explanation at the top of a form sheet.
class _SheetHeader extends StatelessWidget {
  const _SheetHeader({
    required this.icon,
    required this.title,
    required this.hint,
  });

  final IconData icon;
  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: scheme.primaryContainer,
              child: Icon(icon, color: scheme.onPrimaryContainer),
            ),
            const SizedBox(width: 16),
            Expanded(child: Text(title, style: text.titleLarge)),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          hint,
          style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 20),
      ],
    );
  }
}

/// Asks for a contact's name.
class _NameSheet extends StatefulWidget {
  const _NameSheet({
    required this.icon,
    required this.title,
    required this.hint,
    required this.action,
    this.initial = '',
  });

  final IconData icon;
  final String title;
  final String hint;
  final String action;
  final String initial;

  @override
  State<_NameSheet> createState() => _NameSheetState();
}

class _NameSheetState extends State<_NameSheet> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _SheetHeader(icon: widget.icon, title: widget.title, hint: widget.hint),
      TextField(
        controller: _name,
        autofocus: true,
        textCapitalization: TextCapitalization.words,
        textInputAction: TextInputAction.done,
        decoration: _fieldDecoration(context, 'Name'),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submit(),
      ),
      const SizedBox(height: 20),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        onPressed: _name.text.trim().isEmpty ? null : _submit,
        child: Text(widget.action),
      ),
    ],
  );
}

Future<String?> _askName(
  BuildContext context, {
  required IconData icon,
  required String title,
  required String hint,
  required String action,
  String initial = '',
}) => _showFormSheet<String>(
  context,
  _NameSheet(
    icon: icon,
    title: title,
    hint: hint,
    action: action,
    initial: initial,
  ),
);

/// Go online. On a metered network this asks first.
Future<void> _connect(BuildContext context, ChatEngine engine) async {
  if (engine.metered &&
      !engine.viaRelay &&
      engine.meteredPolicy == MeteredPolicy.ask &&
      !engine.allowMetered) {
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

/// Choose the picture shown for a conversation on this phone, or go back to
/// the one the contact sent.
Future<void> _changePicture(
  BuildContext context,
  ChatEngine engine,
  Conversation c,
) async {
  final messenger = ScaffoldMessenger.of(context);
  var choice = 'pick';
  if (c.chosenAvatar != null) {
    final theirs = c.avatar != null;
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: const Text('Choose another picture'),
              onTap: () => Navigator.of(context).pop('pick'),
            ),
            ListTile(
              leading: Icon(
                theirs ? Icons.account_circle_outlined : Icons.delete_outline,
              ),
              title: Text(
                theirs
                    ? 'Use the picture ${c.name} sent'
                    : 'Remove the picture',
              ),
              onTap: () => Navigator.of(context).pop('clear'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null) return;
    choice = picked;
  }
  String? error;
  if (choice == 'clear') {
    error = await engine.setChosenPicture(c, null);
  } else {
    final XFile? picked;
    try {
      // As the gallery has it: made small, and into a file that holds only
      // the picture, below
      picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    } on PlatformException {
      return;
    }
    if (picked == null) return;
    try {
      final clean = await cleanPicture(
        picked.path,
        side: avatarSide,
        quality: 85,
      );
      error = await engine.setChosenPicture(c, clean);
      discardClean(clean);
    } on FormatException catch (e) {
      error = e.message;
    } finally {
      unawaited(discardPicked(picked.path));
    }
  }
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        error ??
            (choice == 'clear'
                ? c.avatar != null
                      ? 'Showing the picture ${c.name} sent'
                      : 'Picture removed'
                : c.isGroup
                ? 'Picture changed on this phone only'
                : 'Picture changed on this phone only. ${c.name} is not told.'),
      ),
    ),
  );
}

Future<void> _rename(
  BuildContext context,
  ChatEngine engine,
  Conversation c,
) async {
  final name = await _askName(
    context,
    icon: Icons.edit_outlined,
    title: 'Rename contact',
    hint: 'Only you see this name.',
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
Future<bool> _delete(
  BuildContext context,
  ChatEngine engine,
  Conversation c,
) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Delete ${c.name}?'),
      content: Text(
        c.isGroup
            ? 'The group and its messages are removed from this phone and '
                  'cannot be recovered. If you are connected, the other '
                  'members are told that you left.'
                  '${_lastAdmin(c) ? ' You are its only admin: nobody will be '
                            'able to add or remove members any more.' : ''}'
            : 'The conversation and its messages are removed from this phone and '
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
  // On the way back the list shows what was left unsent
  if (replace) {
    unawaited(
      Navigator.of(context).pushReplacement(route).then((_) => engine.redraw()),
    );
  } else {
    unawaited(Navigator.of(context).push(route).then((_) => engine.redraw()));
  }
}

// ----------------------------------------------------------- contact list

/// One row of a conversation list. Swiping it right reveals archive, and
/// swiping it left reveals rename and delete.
Widget _conversationTile(
  BuildContext context,
  ChatEngine engine,
  Conversation c,
) {
  final scheme = Theme.of(context).colorScheme;
  final text = Theme.of(context).textTheme;
  final last = c.lastShown;
  final preview = last == null
      ? (c.isGroup && !c.outdated
            ? 'No messages yet'
            : c.isGroup
            ? 'Make the group again'
            : c.outdated
            ? 'Start again with a new invite'
            : c.peerJoined
            ? 'Say hello'
            : 'Invite not accepted yet')
      : '${last.mine
            ? 'You: '
            : last.from != null
            ? '${memberLabel(last.from!)}: '
            : ''}${shortOnion(last.summary)}';
  final unread = c.unread > 0;
  final draft = unread ? '' : c.draft.trim();
  final row = ListTile(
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
    subtitle: Text.rich(
      draft.isEmpty
          ? TextSpan(text: preview)
          : TextSpan(
              children: [
                TextSpan(
                  text: 'Draft: ',
                  style: TextStyle(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                TextSpan(text: draft.replaceAll('\n', ' ')),
              ],
            ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.bodyMedium?.copyWith(
        color: unread ? scheme.onSurface : scheme.onSurfaceVariant,
        fontStyle: last == null && draft.isEmpty ? FontStyle.italic : null,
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
  );
  return _Swipe(
    key: ValueKey(c.id),
    left: [
      _SwipeAction(
        c.archived ? Icons.unarchive_outlined : Icons.archive_outlined,
        c.archived ? 'Unarchive' : 'Archive',
        () => engine.setArchived(c, !c.archived),
      ),
    ],
    right: [
      _SwipeAction(
        Icons.edit_outlined,
        'Rename',
        () => _rename(context, engine, c),
      ),
      _SwipeAction(
        Icons.delete_outline,
        'Delete',
        () => _delete(context, engine, c),
        danger: true,
      ),
    ],
    child: row,
  );
}

class _SwipeAction {
  const _SwipeAction(this.icon, this.label, this.onTap, {this.danger = false});

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool danger;
}

/// A row that slides sideways to reveal actions behind it, as icons
class _Swipe extends StatefulWidget {
  const _Swipe({
    super.key,
    required this.left,
    required this.right,
    required this.child,
  });

  /// Revealed on the left by swiping right
  final List<_SwipeAction> left;

  /// Revealed on the right by swiping left
  final List<_SwipeAction> right;
  final Widget child;

  @override
  State<_Swipe> createState() => _SwipeState();
}

class _SwipeState extends State<_Swipe> {
  static const _width = 76.0;

  double _dx = 0;
  bool _dragging = false;

  double get _max => widget.left.length * _width;
  double get _min => -widget.right.length * _width;

  /// How far right the row must be dragged for the first left action to run
  /// on release, without tapping it
  double get _full => (context.size?.width ?? 400) * 0.5;
  bool get _pastFull => widget.left.isNotEmpty && _dx >= _full;

  void _drag(double delta) {
    final before = _pastFull;
    setState(() {
      final limit = widget.left.isEmpty ? 0.0 : (context.size?.width ?? 400);
      _dx = (_dx + delta).clamp(_min, limit);
    });
    if (_pastFull != before) {
      unawaited(HapticFeedback.selectionClick());
    }
  }

  void _settle(double velocity) {
    if (_pastFull) {
      setState(() {
        _dragging = false;
        _dx = 0;
      });
      widget.left.first.onTap();
      return;
    }
    setState(() {
      _dragging = false;
      if (_dx > _max) {
        _dx = _max;
      } else if (_dx > 0) {
        _dx = velocity > -300 && (_dx > _max / 2 || velocity > 300) ? _max : 0;
      } else if (_dx < 0) {
        _dx = velocity < 300 && (_dx < _min / 2 || velocity < -300) ? _min : 0;
      }
    });
  }

  Widget _button(BuildContext context, _SwipeAction a) {
    final scheme = Theme.of(context).colorScheme;
    final color = a.danger ? scheme.error : scheme.onSecondaryContainer;
    return SizedBox(
      width: _width,
      child: Material(
        color: a.danger ? scheme.errorContainer : scheme.secondaryContainer,
        child: InkWell(
          onTap: () {
            setState(() => _dx = 0);
            a.onTap();
          },
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(a.icon, color: color),
              const SizedBox(height: 4),
              Text(a.label, style: TextStyle(fontSize: 11, color: color)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    onHorizontalDragStart: (_) => _dragging = true,
    onHorizontalDragUpdate: (d) => _drag(d.delta.dx),
    onHorizontalDragEnd: (d) => _settle(d.primaryVelocity ?? 0),
    onHorizontalDragCancel: () => _settle(0),
    child: Stack(
      children: [
        // Built only while the row is open or moving, so the actions are not
        // reachable, by touch or by a screen reader, behind a closed row
        if (_dx != 0)
          Positioned.fill(
            child: Row(
              children: [
                for (final a in widget.left) _button(context, a),
                const Spacer(),
                for (final a in widget.right) _button(context, a),
              ],
            ),
          ),
        // Dragged past its buttons: the first action fills the gap, and
        // changes colour once letting go would run it
        if (_dx > _max && widget.left.isNotEmpty)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width: _dx,
            // The colours fade between the two states instead of jumping
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: _pastFull ? 1 : 0),
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut,
              builder: (context, t, _) {
                final scheme = Theme.of(context).colorScheme;
                final a = widget.left.first;
                final color = Color.lerp(
                  scheme.onSecondaryContainer,
                  scheme.onPrimary,
                  t,
                );
                return ColoredBox(
                  color: Color.lerp(
                    scheme.secondaryContainer,
                    scheme.primary,
                    t,
                  )!,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: SizedBox(
                      width: _width,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(a.icon, color: color),
                          const SizedBox(height: 4),
                          Text(
                            a.label,
                            style: TextStyle(fontSize: 11, color: color),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        AnimatedContainer(
          duration: _dragging
              ? Duration.zero
              : const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          transform: Matrix4.translationValues(_dx, 0, 0),
          // A Material, so that the row's ripple shows when it is tapped
          child: Material(
            color: Theme.of(context).colorScheme.surface,
            // While open, a tap on the row only closes it
            child: _dx == 0
                ? widget.child
                : GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _dx = 0),
                    child: IgnorePointer(child: widget.child),
                  ),
          ),
        ),
      ],
    ),
  );
}

/// The conversations set aside with Archive
class ArchivedPage extends StatelessWidget {
  const ArchivedPage({super.key, required this.engine});

  final ChatEngine engine;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final archived = engine.conversations.where((c) => c.archived).toList()
        ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
      return Scaffold(
        appBar: AppBar(title: const Text('Archived')),
        body: SafeArea(
          child: archived.isEmpty
              ? Center(
                  child: Text(
                    'No archived conversations',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.only(top: 4, bottom: 16),
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                      child: Text(
                        engine.unarchiveOnMessage
                            ? 'A conversation comes back to the main list when '
                                  'a new message arrives in it.'
                            : 'Conversations stay here when new messages '
                                  'arrive. Settings can change that.',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    for (final c in archived)
                      _conversationTile(context, engine, c),
                  ],
                ),
        ),
      );
    },
  );
}

/// What a share holds, in a line or two
String _sharedSummary(SharedIn shared) {
  final ready = shared.files.where((f) => f.path != null).toList();
  final pictures = ready.where((f) => f.picture).length;
  final files = ready.length - pictures;
  String count(int n, String one) => n == 1 ? '1 $one' : '$n ${one}s';
  return [
    if (pictures > 0) count(pictures, 'picture'),
    if (files == 1) ready.firstWhere((f) => !f.picture).name,
    if (files > 1) count(files, 'file'),
    if (shared.text case final t?) '“$t”',
  ].join(' · ');
}

/// Asks which conversation gets what another app shared to Kast. Pops with
/// the conversation, or with nothing.
class ShareToPage extends StatelessWidget {
  const ShareToPage({required this.engine, required this.shared, super.key});

  final ChatEngine engine;
  final SharedIn shared;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final scheme = Theme.of(context).colorScheme;
      final choices = engine.shareChoices;
      return Scaffold(
        appBar: AppBar(title: const Text('Send to…')),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: Text(
                _sharedSummary(shared),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: choices.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(40),
                        child: Text(
                          'There is nobody to send this to yet.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: choices.length,
                      itemBuilder: (context, i) => ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 2,
                        ),
                        leading: _Avatar(choices[i]),
                        title: Text(
                          choices[i].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: choices[i].isGroup
                            ? const Text('Group')
                            : null,
                        onTap: () => Navigator.of(context).pop(choices[i]),
                      ),
                    ),
            ),
          ],
        ),
      );
    },
  );
}

class ContactsPage extends StatefulWidget {
  const ContactsPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<ContactsPage> createState() => _ContactsPageState();
}

class _ContactsPageState extends State<ContactsPage> {
  ChatEngine get engine => widget.engine;

  final _search = TextEditingController();
  final _searchFocus = FocusNode();

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// The field that looks through names and messages
  Widget _searchField(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: SearchBar(
        controller: _search,
        focusNode: _searchFocus,
        hintText: 'Search',
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: WidgetStatePropertyAll(scheme.surfaceContainerHigh),
        surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
        constraints: const BoxConstraints(minHeight: 46, maxHeight: 46),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 14),
        ),
        leading: Icon(Icons.search, color: scheme.onSurfaceVariant),
        trailing: [
          if (_search.text.isNotEmpty)
            IconButton(
              tooltip: 'Clear the search',
              icon: const Icon(Icons.close),
              onPressed: () {
                _search.clear();
                _searchFocus.unfocus();
                setState(() {});
              },
            ),
        ],
        onChanged: (_) => setState(() {}),
        onTapOutside: (_) => _searchFocus.unfocus(),
      ),
    );
  }

  /// What the search found: conversations by name, then messages
  List<Widget> _results(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final words = searchWords(_search.text);
    final found = search(engine.conversations, _search.text);
    if (found.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.fromLTRB(32, 56, 32, 32),
          child: Text(
            'Nothing found for “${_search.text.trim()}”',
            textAlign: TextAlign.center,
            style: text.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      ];
    }
    Widget heading(String label) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Text(
        label,
        style: text.labelLarge?.copyWith(color: scheme.primary),
      ),
    );
    return [
      if (found.conversations.isNotEmpty) heading('Conversations'),
      for (final c in found.conversations)
        _conversationTile(context, engine, c),
      if (found.messages.isNotEmpty) heading('Messages'),
      for (final hit in found.messages) _hitTile(context, hit, words),
      if (found.more)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
          child: Text(
            'Only the $searchMost most recent messages are listed; '
            'add a word to narrow the search.',
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
    ];
  }

  /// One message found, with the words it was found by in bold
  Widget _hitTile(BuildContext context, MessageHit hit, List<String> words) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final m = hit.message;
    final who = m.mine
        ? 'You: '
        : m.from != null
        ? '${memberLabel(m.from!)}: '
        : '';
    final (piece, at) = searchSnippet(hit.text, words);
    final plain = text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant);
    final bold = plain?.copyWith(
      color: scheme.onSurface,
      fontWeight: FontWeight.w700,
    );
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: _Avatar(hit.conv),
      title: Text(
        hit.conv.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: text.titleMedium?.copyWith(fontWeight: FontWeight.w500),
      ),
      subtitle: Text.rich(
        TextSpan(
          style: plain,
          children: [
            TextSpan(text: who),
            if (at == null)
              TextSpan(text: piece)
            else ...[
              TextSpan(text: piece.substring(0, at.$1)),
              TextSpan(text: piece.substring(at.$1, at.$2), style: bold),
              TextSpan(text: piece.substring(at.$2)),
            ],
          ],
        ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Text(
        _shortWhen(context, m.ts),
        style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
      onTap: () => _openChat(context, engine, hit.conv),
    );
  }

  Future<void> _invite(BuildContext context) async {
    final name = await _askName(
      context,
      icon: Icons.qr_code_2,
      title: 'Invite someone',
      hint:
          'Who are you inviting? Only you see this name. Next you get a '
          'code for them to scan.',
      action: 'Create invite',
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
      // The conversation this invite made, by the id the invite carries.
      // Not whichever is last in the list: joining takes a while, and a
      // group invitation or another join may have added one meanwhile.
      final id = inviteId(code);
      final c = engine.conversations
          .where((o) => !o.isGroup && id != null && o.id == id)
          .firstOrNull;
      if (c != null && context.mounted) _openChat(context, engine, c);
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  Future<void> _scan(BuildContext context) async {
    final code = await Navigator.of(context)
        .push(MaterialPageRoute<String>(builder: (_) => const ScanPage()));
    if (code == null || !context.mounted) return;
    final name = await _askName(
      context,
      icon: Icons.check_circle_outline,
      title: 'Invite scanned',
      hint: 'Whose invite is this? Only you see this name.',
      action: 'Join conversation',
    );
    if (name == null || !context.mounted) return;
    await _join(context, name, code);
  }

  Future<void> _paste(BuildContext context) async {
    final result = await _showFormSheet<(String, String)>(
      context,
      const _PasteSheet(),
    );
    if (result == null || !context.mounted) return;
    await _join(context, result.$1, result.$2);
  }

  Future<void> _newContact(BuildContext context, String choice) async {
    if (engine.link != Link.online) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Connect first to add a contact')),
      );
      return;
    }
    switch (choice) {
      case 'invite':
        await _invite(context);
      case 'scan':
        await _scan(context);
      case 'paste':
        await _paste(context);
      case 'group':
        await _newGroup(context);
    }
  }

  Future<void> _newGroup(BuildContext context) async {
    final contacts = engine.conversations
        .where((c) => !c.isGroup && c.ready)
        .toList();
    if (contacts.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Add a contact first; groups are made of contacts'),
        ),
      );
      return;
    }
    final result = await _showFormSheet<(String, List<Conversation>)>(
      context,
      _GroupSheet(
        contacts: contacts,
        title: 'New group',
        hint:
            'Name the group and choose who to invite. They join '
            'the next time they are connected.',
        action: 'Create group',
        askName: true,
      ),
    );
    if (result == null || !context.mounted) return;
    try {
      final g = await _withProgress(
        context,
        'Creating the group…',
        () => engine.createGroup(result.$1, result.$2),
      );
      if (context.mounted) _openChat(context, engine, g);
    } on Object catch (e) {
      if (context.mounted) _showError(context, e);
    }
  }

  PopupMenuItem<String> _choice(
    String value,
    IconData icon,
    String title,
    String hint,
  ) => PopupMenuItem(
    value: value,
    child: ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(hint),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final text = Theme.of(context).textTheme;
      final contacts = engine.conversations.where((c) => !c.archived).toList()
        ..sort((a, b) => b.lastActivity.compareTo(a.lastActivity));
      final archived = engine.conversations.length - contacts.length;
      final rows = searchWords(_search.text).isNotEmpty
          ? _results(context)
          : [
              for (final c in contacts) _conversationTile(context, engine, c),
              if (archived > 0)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 4,
                  ),
                  leading: const SizedBox(
                    width: 56,
                    child: Icon(Icons.archive_outlined),
                  ),
                  title: const Text('Archived'),
                  trailing: Text('$archived'),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ArchivedPage(engine: engine),
                    ),
                  ),
                ),
            ];
      return Scaffold(
        appBar: AppBar(
          titleSpacing: 20,
          toolbarHeight: 72,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Conversations',
                style: text.headlineSmall?.copyWith(
                  fontSize: 26,
                  fontWeight: FontWeight.w600,
                ),
              ),
              _LinkLine(engine: engine),
            ],
          ),
          actions: [
            PopupMenuButton<String>(
              tooltip: 'New contact',
              icon: const Icon(Icons.person_add_alt_1_outlined),
              position: PopupMenuPosition.under,
              onSelected: (choice) => _newContact(context, choice),
              itemBuilder: (context) => [
                _choice(
                  'invite',
                  Icons.qr_code_2,
                  'Invite someone',
                  'Show a code for them to scan',
                ),
                _choice(
                  'scan',
                  Icons.qr_code_scanner,
                  'Scan an invite',
                  'Use the camera on their code',
                ),
                _choice(
                  'paste',
                  Icons.content_paste,
                  'Paste an invite code',
                  'If they sent it to you as text',
                ),
                const PopupMenuDivider(),
                _choice(
                  'group',
                  Icons.group_add_outlined,
                  'New group',
                  'A conversation with several contacts',
                ),
              ],
            ),
            IconButton(
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsPage(engine: engine),
                ),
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
                child: engine.conversations.isEmpty
                    ? const _EmptyState()
                    // The search field is the first row: it scrolls away
                    // under the header with the rest, and comes back at the
                    // top of the list
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 16),
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        itemCount: rows.length + 1,
                        itemBuilder: (context, i) =>
                            i == 0 ? _searchField(context) : rows[i - 1],
                      ),
              ),
            ],
          ),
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
      Link.online => (
        _green,
        engine.viaRelay
            ? engine.homeRelayOverTor
                  ? 'Connected via your relay · Tor'
                  : 'Connected via your relay'
            : engine.hasHomeRelay
            ? 'Connected · relay paused'
            : 'Connected',
      ),
      Link.connecting when engine.relayDown => (
        scheme.error,
        'Relay not reachable',
      ),
      Link.connecting => (
        const Color(0xFFE0A100),
        engine.viaRelay ? 'Connecting to your relay…' : 'Connecting…',
      ),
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
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        _Rate(engine: engine),
      ],
    );
  }
}

/// The app's current data rate, up and down together, as Android measures it
class _Rate extends StatefulWidget {
  const _Rate({required this.engine});

  final ChatEngine engine;

  @override
  State<_Rate> createState() => _RateState();
}

class _RateState extends State<_Rate> {
  static const _every = Duration(seconds: 2);

  Timer? _timer;
  int? _lastBytes;
  final _clock = Stopwatch();
  double? _bytesPerSecond;

  @override
  void initState() {
    super.initState();
    _sample();
    _timer = Timer.periodic(_every, (_) => _sample());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _sample() async {
    if (!widget.engine.inForeground) {
      // Start afresh on return, not with an average over the time away
      _lastBytes = null;
      return;
    }
    final bytes = await widget.engine.trafficBytes();
    if (!mounted) return;
    final last = _lastBytes;
    final elapsed = _clock.elapsedMilliseconds;
    _lastBytes = bytes;
    _clock
      ..reset()
      ..start();
    setState(() {
      _bytesPerSecond = bytes == null || last == null || elapsed < 500
          ? null
          : (bytes - last) * 1000 / elapsed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final rate = _bytesPerSecond;
    if (rate == null) return const SizedBox.shrink();
    final text = rate >= 999500
        ? '${(rate / 1e6).toStringAsFixed(1)} MB/s'
        : '${(rate / 1000).round()} kB/s';
    return Text(
      '  ·  $text',
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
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
      case Link.metered when engine.meteredPolicy == MeteredPolicy.never:
        icon = Icons.data_saver_on_outlined;
        message = 'Kast is set not to use metered networks.';
        action = 'Settings';
        onAction = () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => SettingsPage(engine: engine)),
        );
      case Link.metered:
        icon = Icons.data_saver_on_outlined;
        message = engine.meteredPolicy == MeteredPolicy.manual
            ? 'Not connected: this network is metered.'
            : 'Paused to save data on a metered network.';
        action = 'Connect';
        onAction = () => _connect(context, engine);
      case Link.failed:
        icon = Icons.error_outline;
        message = engine.status;
      case Link.connecting when engine.relayDown:
        icon = Icons.dns_outlined;
        message =
            'Your relay at ${engine.homeRelayHost} is not answering. Nothing '
            'is sent or received until it does; Kast keeps trying. Pause '
            'it to connect without it meanwhile.';
        action = 'Pause relay';
        onAction = () => engine.setRelayPaused(true);
      case Link.online when engine.metered && !engine.viaRelay:
        icon = Icons.data_usage;
        message = 'Connected on a metered network.';
        if (engine.meteredPolicy == MeteredPolicy.ask ||
            engine.meteredPolicy == MeteredPolicy.manual) {
          action = engine.meteredPolicy == MeteredPolicy.manual
              ? 'Disconnect'
              : 'Pause';
          onAction = () => engine.setAllowMetered(false);
        }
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
              child: Text(
                message,
                style: TextStyle(color: scheme.onSecondaryContainer),
              ),
            ),
          ),
          if (action != null)
            TextButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }
}

/// A thin strip under a chat's header while the app is off the network
class _ChatLinkStrip extends StatelessWidget {
  const _ChatLinkStrip({required this.engine});

  final ChatEngine engine;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final String message;
    String? action;
    switch (engine.link) {
      case Link.offline:
        message = 'Offline';
        action = 'Go online';
      case Link.metered when engine.meteredPolicy == MeteredPolicy.never:
        message = 'Not connected · metered networks are off';
      case Link.metered:
        message = 'Not connected · metered network';
        action = 'Connect';
      case Link.connecting when engine.relayDown:
        message = 'Not connected · your relay is not answering';
      default:
        return const SizedBox.shrink();
    }
    return Material(
      color: scheme.secondaryContainer,
      child: InkWell(
        onTap: action == null ? null : () => _connect(context, engine),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Row(
            children: [
              Icon(
                Icons.cloud_off_outlined,
                size: 16,
                color: scheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: TextStyle(
                    fontSize: 13,
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              ),
              if (action != null)
                Text(
                  action,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Choose contacts, and optionally a name, for a group
class _GroupSheet extends StatefulWidget {
  const _GroupSheet({
    required this.contacts,
    required this.title,
    required this.hint,
    required this.action,
    required this.askName,
  });

  final List<Conversation> contacts;
  final String title;
  final String hint;
  final String action;
  final bool askName;

  @override
  State<_GroupSheet> createState() => _GroupSheetState();
}

class _GroupSheetState extends State<_GroupSheet> {
  final _name = TextEditingController();
  final _chosen = <Conversation>{};

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  bool get _ready =>
      _chosen.isNotEmpty && (!widget.askName || _name.text.trim().isNotEmpty);

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _SheetHeader(
        icon: Icons.group_add_outlined,
        title: widget.title,
        hint: widget.hint,
      ),
      if (widget.askName) ...[
        TextField(
          controller: _name,
          textCapitalization: TextCapitalization.sentences,
          decoration: _fieldDecoration(context, 'Group name'),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 8),
      ],
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 280),
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final c in widget.contacts)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                secondary: _Avatar(c, radius: 18),
                title: Text(c.name),
                value: _chosen.contains(c),
                onChanged: (on) => setState(
                  () => on ?? false ? _chosen.add(c) : _chosen.remove(c),
                ),
              ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        onPressed: _ready
            ? () =>
                  Navigator.of(context)
                      .pop((_name.text.trim(), _chosen.toList()))
            : null,
        child: Text(widget.action),
      ),
    ],
  );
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
              'in between. Add a contact with the button at the top.',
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
/// The id of the conversation that an invite code leads to, as the code
/// itself says it; null if the code cannot be read
String? inviteId(String code) {
  try {
    final j = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(code.trim()))),
    );
    return j is Map && j['id'] is String ? j['id'] as String : null;
  } on Object {
    return null;
  }
}

/// Copy something that is a secret for now: an invite, until it is used.
/// Android is told that it is one, and from version 13 does not show it in
/// the preview that follows a copy; a minute later the app takes it off the
/// clipboard again. True if that was arranged. Where it cannot be, the text
/// is copied like any other and false comes back.
Future<bool> copySecret(String text) async {
  try {
    final timed = await const MethodChannel('kast/native')
        .invokeMethod<bool>('copySecret', {'text': text});
    if (timed ?? false) return true;
  } on PlatformException {
    // Copied the plain way below
  } on MissingPluginException {
    // Not on Android
  }
  await Clipboard.setData(ClipboardData(text: text));
  return false;
}

class InvitePage extends StatefulWidget {
  const InvitePage({
    required this.engine,
    required this.conversation,
    super.key,
  });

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
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('${conv.name} joined')));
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
              'Ask ${conv.name} to open Kast, tap the add-contact button and scan this code.',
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
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            Center(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.copy, size: 18),
                label: const Text('Copy invite code'),
                onPressed: () async {
                  final timed = await copySecret(code);
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        timed
                            ? 'Invite code copied. The clipboard is cleared '
                                  'in a minute.'
                            : 'Invite code copied',
                      ),
                    ),
                  );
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

/// Asks for a contact's name and the invite code they sent.
class _PasteSheet extends StatefulWidget {
  const _PasteSheet();

  @override
  State<_PasteSheet> createState() => _PasteSheetState();
}

class _PasteSheetState extends State<_PasteSheet> {
  final _name = TextEditingController();
  final _code = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (!mounted) return;
    if (text.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('The clipboard is empty')));
      return;
    }
    setState(() => _code.text = text);
  }

  @override
  Widget build(BuildContext context) {
    final ready = _name.text.trim().isNotEmpty && _code.text.trim().isNotEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SheetHeader(
          icon: Icons.content_paste,
          title: 'Paste an invite',
          hint:
              'Use the code your contact sent you. Only you see the name '
              'you give them.',
        ),
        TextField(
          controller: _name,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          textInputAction: TextInputAction.next,
          decoration: _fieldDecoration(context, 'Their name'),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _code,
          minLines: 1,
          maxLines: 3,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          decoration: _fieldDecoration(
            context,
            'Invite code',
            suffix: IconButton(
              tooltip: 'Paste from clipboard',
              icon: const Icon(Icons.content_paste_go),
              onPressed: _pasteFromClipboard,
            ),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 20),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: ready
              ? () => Navigator.of(context).pop((_name.text, _code.text))
              : null,
          child: const Text('Join conversation'),
        ),
      ],
    );
  }
}

/// Full-screen camera view that returns the first QR code it reads.
class ScanPage extends StatefulWidget {
  const ScanPage({super.key});

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  final _qrKey = GlobalKey(debugLabel: 'scan');
  QRViewController? _controller;
  bool _done = false;
  bool _denied = false;

  // The camera must be restarted after a hot reload
  @override
  void reassemble() {
    super.reassemble();
    if (Platform.isAndroid) {
      _controller?.pauseCamera();
    }
    _controller?.resumeCamera();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  void _onCreated(QRViewController controller) {
    _controller = controller;
    controller.scannedDataStream.listen((barcode) {
      final value = barcode.code;
      if (value != null && value.isNotEmpty && !_done && mounted) {
        _done = true;
        Navigator.of(context).pop(value);
      }
    });
  }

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
        if (_denied)
          const Center(
            child: Padding(
              padding: EdgeInsets.all(32),
              child: Text(
                'The camera is not available. Allow camera access for Kast in '
                'the phone\'s settings, or paste the code instead.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white),
              ),
            ),
          )
        else
          QRView(
            key: _qrKey,
            onQRViewCreated: _onCreated,
            formatsAllowed: const [BarcodeFormat.qrcode],
            onPermissionSet: (_, granted) {
              if (!granted && mounted) {
                setState(() => _denied = true);
              }
            },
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

  static String _policyLabel(MeteredPolicy p) => switch (p) {
    MeteredPolicy.use => 'Use like any network',
    MeteredPolicy.ask => 'Ask first',
    MeteredPolicy.manual => 'Connect manually',
    MeteredPolicy.never => 'Never use',
  };

  String _meteredLabel() => _policyLabel(engine.meteredPolicy);

  static String _themeLabel(String theme) => switch (theme) {
    'light' => 'Light',
    'dark' => 'Dark',
    _ => 'Same as the phone',
  };

  Future<void> _chooseTheme(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    Widget option(BuildContext context, String value, IconData icon) {
      final selected = engine.theme.value == value;
      return ListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? scheme.primary : null,
        ),
        title: Text(_themeLabel(value)),
        trailing: Icon(icon),
        onTap: () => Navigator.of(context).pop(value),
      );
    }

    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'Theme',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            option(context, 'system', Icons.brightness_auto_outlined),
            option(context, 'light', Icons.light_mode_outlined),
            option(context, 'dark', Icons.dark_mode_outlined),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice != null) await engine.setTheme(choice);
  }

  Future<void> _chooseMetered(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    Widget option(BuildContext context, MeteredPolicy value, String hint) {
      final selected = engine.meteredPolicy == value;
      final label = _policyLabel(value);
      return ListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? scheme.primary : null,
        ),
        title: Text(label),
        subtitle: Text(hint),
        onTap: () => Navigator.of(context).pop(value),
      );
    }

    final choice = await showModalBottomSheet<MeteredPolicy>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 4),
              child: Text(
                'On metered networks',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'Mobile data, or Wi-Fi shared from a phone.',
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
            ),
            option(
              context,
              MeteredPolicy.use,
              'Connect and receive while closed exactly as on Wi-Fi.',
            ),
            option(
              context,
              MeteredPolicy.ask,
              'Pause, then ask in the app or with a notification before '
              'using the network.',
            ),
            option(
              context,
              MeteredPolicy.manual,
              'Stay disconnected until you tap Connect in the app. Nothing '
              'is received while Kast is closed.',
            ),
            option(
              context,
              MeteredPolicy.never,
              'Stay disconnected until you are back on an unmetered network.',
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice == MeteredPolicy.use &&
        engine.backgroundReceive &&
        !engine.viaRelay &&
        engine.meteredPolicy != MeteredPolicy.use) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.warning_amber_rounded),
          title: const Text('Stay connected on metered networks?'),
          content: const Text(
            'Kast is set to stay connected while closed. With this choice it '
            'will do so on mobile data and phone hotspots too, which uses '
            'hundreds of megabytes per hour.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Use anyway'),
            ),
          ],
        ),
      );
      if (!(ok ?? false)) return;
    }
    await engine.setMeteredPolicy(choice);
  }

  String _backgroundLabel() => engine.backgroundReceive
      ? 'Stay connected'
      : engine.checkMinutes == 0
      ? 'Only when Kast is open'
      : engine.checkMinutes == 60
      ? 'Check every hour'
      : 'Check every ${engine.checkMinutes} minutes';

  Future<void> _chooseBackground(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    Widget option(
      BuildContext context,
      String value,
      String title,
      String hint,
    ) {
      final current = engine.backgroundReceive
          ? 'always'
          : '${engine.checkMinutes}';
      final selected = current == value;
      return ListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected ? scheme.primary : null,
        ),
        title: Text(title),
        subtitle: Text(hint),
        onTap: () => Navigator.of(context).pop(value),
      );
    }

    final choice = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'Receive while Kast is closed',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            option(
              context,
              '0',
              'Only when Kast is open',
              'Messages wait until you open the app. Uses the least data.',
            ),
            option(
              context,
              '20',
              'Check every 20 minutes',
              'Connects briefly, fetches messages and notifies you.',
            ),
            option(
              context,
              '60',
              'Check every hour',
              'The same, less often. Android may delay checks while the '
                  'phone is idle.',
            ),
            option(
              context,
              'always',
              'Stay connected',
              'Messages arrive at once. Uses hundreds of megabytes per hour.',
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice != 'always') {
      await engine.setBackgroundMode(always: false, minutes: int.parse(choice));
      return;
    }
    if (engine.backgroundReceive) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Stay connected?'),
        icon: engine.meteredPolicy == MeteredPolicy.use
            ? const Icon(Icons.warning_amber_rounded)
            : null,
        content: Text(
          'Messages will arrive and notify you at once while the app is '
          'closed. Staying connected uses a lot of data, hundreds of '
          'megabytes per hour, and more battery, so it is best kept '
          'for Wi-Fi.'
          '${engine.meteredPolicy == MeteredPolicy.use ? '\n\nMetered networks are set to "Use like any network", so this '
                    'will also apply on mobile data and phone hotspots.' : ''}',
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
      await engine.setBackgroundMode(always: true);
    }
  }

  Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
    child: Text(
      title,
      style: Theme.of(context).textTheme.labelLarge
          ?.copyWith(color: Theme.of(context).colorScheme.primary),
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
              ListTile(
                contentPadding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
                leading: _OwnAvatar(engine, radius: 26),
                title: Text(
                  engine.myName.isEmpty ? 'Your profile' : engine.myName,
                ),
                subtitle: Text(
                  engine.myName.isEmpty && engine.myAvatarFile == null
                      ? 'Add a name and a picture for your contacts to see'
                      : 'Your name and picture, as your contacts see them',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ProfilePage(engine: engine),
                  ),
                ),
              ),
              _section(context, 'Connection'),
              if (engine.hasHomeRelay)
                SwitchListTile(
                  contentPadding: pad,
                  secondary: Icon(
                    engine.relayPaused
                        ? Icons.pause_circle_outline
                        : engine.relayDown
                        ? Icons.cloud_off_outlined
                        : Icons.cloud_done_outlined,
                  ),
                  title: Text(
                    engine.relayPaused
                        ? 'Your relay is paused'
                        : engine.link == Link.online
                        ? 'Connected to your relay'
                        : engine.relayDown
                        ? 'Your relay is not answering'
                        : 'Connecting to your relay…',
                  ),
                  subtitle: Text(
                    engine.relayPaused
                        ? 'This phone joins the network itself for now, as '
                              'if no relay were set, with the settings '
                              'below. Switch on to use your relay again.'
                        : 'Kast stays connected to your relay, also while '
                              'closed and on metered networks: it takes '
                              'little data. Switch off to set the relay '
                              'aside and connect without it, for instance '
                              'when it is down.',
                  ),
                  value: !engine.relayPaused,
                  onChanged: engine.canSwitchConnection || engine.relayDown
                      ? (on) => engine.setRelayPaused(!on)
                      : null,
                ),
              if (!engine.viaRelay) ...[
                SwitchListTile(
                  contentPadding: pad,
                  secondary: const Icon(Icons.cloud_outlined),
                  title: const Text('Online'),
                  subtitle: Text(switch (engine.link) {
                    Link.online => 'Connected to the network',
                    Link.connecting => 'Connecting…',
                    Link.offline => 'Off: nothing is sent or received',
                    Link.metered => switch (engine.meteredPolicy) {
                      MeteredPolicy.never =>
                        'Off: set not to use metered networks',
                      MeteredPolicy.manual =>
                        'Off on this metered network: switch on to connect',
                      _ => 'Paused on a metered network: switch on to connect',
                    },
                    Link.failed => 'Could not start',
                  }),
                  // Shows whether the app is on the network now, so that a
                  // metered pause reads as off and can be switched on by hand
                  value: !engine.offline && !engine.meteredHold,
                  onChanged:
                      engine.canSwitchConnection &&
                          !(engine.link == Link.metered &&
                              engine.meteredPolicy == MeteredPolicy.never)
                      ? (on) => on
                            ? _connect(context, engine)
                            // On a metered network, off only ends the connection
                            // made there; elsewhere it is the offline switch
                            : engine.metered &&
                                  engine.allowMetered &&
                                  engine.meteredPolicy != MeteredPolicy.use
                            ? engine.setAllowMetered(false)
                            : engine.setOffline(true)
                      : null,
                ),
                ListTile(
                  contentPadding: pad,
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: const Text('Receive while closed'),
                  subtitle: Text(_backgroundLabel()),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _chooseBackground(context),
                ),
                ListTile(
                  contentPadding: pad,
                  leading: const Icon(Icons.data_saver_on_outlined),
                  title: const Text('Metered networks'),
                  subtitle: Text(
                    '${_meteredLabel()}'
                    '${engine.metered ? ' · this network is metered' : ''}',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _chooseMetered(context),
                ),
              ],
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.dns_outlined),
                title: const Text('Personal relay'),
                subtitle: Text(
                  !engine.hasHomeRelay
                      ? 'None: this phone joins the network itself'
                      : engine.link == Link.online
                      ? 'In use: ${engine.homeRelayHost}'
                      : engine.relayPaused
                      ? 'Paused: ${engine.homeRelayHost}'
                      : engine.relayDown
                      ? 'Not answering: ${engine.homeRelayHost}'
                      : 'Connecting: ${engine.homeRelayHost}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => HomeRelayPage(engine: engine),
                  ),
                ),
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const OnionIcon(),
                title: const Text('Reach relays through Tor'),
                subtitle: ValueListenableBuilder(
                  valueListenable: Tor.progress,
                  builder: (context, progress, _) => Text(
                    'Your relay and your contacts’ relays then do not see '
                    'this phone’s network address. Slower, and calls lag. '
                    'A relay with an address ending in .onion is always '
                    'reached this way.'
                    '${engine.hasHomeRelay ? '' : ' Without a personal relay, the Veilid network still sees this phone’s address.'}'
                    '${progress == null
                        ? ''
                        : progress < 100
                        ? '\n\nTor is starting: $progress%'
                        : '\n\nTor is connected.'}',
                  ),
                ),
                value: engine.relaysOverTor,
                onChanged: engine.setRelaysOverTor,
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.visibility_off_outlined),
                title: const Text('Hide when I’m online'),
                subtitle: const Text(
                  'Contacts always see you as away. Messages then do not '
                  'arrive instantly: they reach you a few seconds later, and '
                  'the sender sees one tick, not two.',
                ),
                value: engine.hidePresence,
                onChanged: engine.setHidePresence,
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.data_usage),
                title: const Text('Data usage'),
                subtitle: Text(
                  'Today: ${usageBytes(engine.usage.last(1, DateTime.now()).total)}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => UsagePage(engine: engine),
                  ),
                ),
              ),
              _section(context, 'Privacy and security'),
              // Said plainly when the profile is not kept as promised
              if (engine.profileWarning case final warning?)
                ListTile(
                  contentPadding: pad,
                  leading: Icon(
                    Icons.warning_amber_rounded,
                    color: Theme.of(context).colorScheme.error,
                  ),
                  title: Text(
                    engine.profileKept == ProfileKept.plain
                        ? 'Stored without encryption'
                        : 'Changes are not being saved',
                  ),
                  subtitle: Text(warning),
                ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.notifications_off_outlined),
                title: const Text('Hide message text in notifications'),
                subtitle: const Text(
                  'Notifications say who wrote, not what. Useful when the '
                  'lock screen shows notifications.',
                ),
                value: engine.hideNotificationText,
                onChanged: engine.setHideNotificationText,
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.share_outlined),
                title: const Text('Suggest contacts when sharing'),
                subtitle: const Text(
                  'When you share something from another app, Android '
                  'offers the contacts you wrote with last. Their names and '
                  'pictures are given to the phone’s system for that, and '
                  'also appear when the Kast icon is pressed long.',
                ),
                value: engine.shareContacts,
                onChanged: engine.setShareContacts,
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.screenshot_monitor_outlined),
                title: const Text('Block screenshots'),
                subtitle: const Text(
                  'Kast cannot be captured or recorded, and its preview in '
                  'the list of recent apps is blank.',
                ),
                value: engine.blockScreenshots,
                onChanged: engine.setBlockScreenshots,
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.key_outlined),
                title: const Text('OpenPGP key'),
                subtitle: Text(
                  engine.pgpInfo == null
                      ? 'None. Needed only for extra encryption with OpenPGP.'
                      : engine.pgpInfo!.user,
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PgpKeyPage(engine: engine),
                  ),
                ),
              ),
              const ListTile(
                contentPadding: pad,
                leading: Icon(Icons.enhanced_encryption_outlined),
                title: Text('Extra encryption'),
                subtitle: Text(
                  'A second layer with a shared secret, post-quantum keys or '
                  'OpenPGP keys is set per contact, from the menu of a '
                  'conversation.',
                ),
              ),
              _section(context, 'Appearance'),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.palette_outlined),
                title: const Text('Theme'),
                subtitle: Text(_themeLabel(engine.theme.value)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _chooseTheme(context),
              ),
              _section(context, 'Conversations'),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.link),
                title: const Text('Open links with a tap'),
                subtitle: const Text(
                  'A web address in a message is underlined and opens when '
                  'tapped, after a question. When off, addresses are plain '
                  'text, and a long press on the message offers to open '
                  'them.',
                ),
                value: engine.tapLinks,
                onChanged: engine.setTapLinks,
              ),
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.unarchive_outlined),
                title: const Text('Unarchive on new message'),
                subtitle: const Text(
                  'An archived conversation returns to the main list when a '
                  'message arrives in it. When off, it stays archived and '
                  'you are still notified.',
                ),
                value: engine.unarchiveOnMessage,
                onChanged: engine.setUnarchiveOnMessage,
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.settings_backup_restore),
                title: const Text('Backup'),
                subtitle: const Text(
                  'Save or restore conversations, contacts and settings',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => BackupPage(engine: engine),
                  ),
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
              SwitchListTile(
                contentPadding: pad,
                secondary: const Icon(Icons.bug_report_outlined),
                title: const Text('Write a debug log'),
                subtitle: const Text(
                  'Copies the activity log to the phone’s system log, with '
                  'the names of your contacts in it. For troubleshooting '
                  'with a computer; leave off otherwise.',
                ),
                value: engine.debugLog,
                onChanged: engine.setDebugLog,
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.receipt_long_outlined),
                title: const Text('Activity log'),
                subtitle: const Text('What the app is doing on the network'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => LogPage(engine: engine),
                  ),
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
                  'servers. Your conversations are stored encrypted on this '
                  'phone and are left out of backups.',
                ),
              ),
              const ListTile(
                contentPadding: pad,
                leading: Icon(Icons.image_outlined),
                title: Text('How pictures and files travel'),
                subtitle: Text(
                  'Pictures and files go over Veilid, up to 8 MB each. With '
                  'a contact who uses a relay of yours or theirs, they go '
                  'through it instead, much faster. See Personal relay '
                  'above, and the contact’s details.',
                ),
              ),
              const ListTile(
                contentPadding: pad,
                leading: Icon(Icons.verified_user_outlined),
                title: Text('Not yet independently reviewed'),
                subtitle: Text(
                  'Kast is new. Its encryption has not been audited by anyone '
                  'outside the project, so do not rely on it yet where your '
                  'safety depends on it. The project’s SECURITY document lists '
                  'what it protects and where the protection stops.',
                ),
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.offline_share_outlined),
                title: const Text('Share Kast'),
                subtitle: const Text(
                  'Give this app to someone beside you, without the '
                  'internet, and see how to check it',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        ShareAppPage(engine: engine, version: kastVersion),
                  ),
                ),
              ),
              ListTile(
                contentPadding: pad,
                leading: const Icon(Icons.info_outline),
                title: const Text('Kast'),
                subtitle: Text(_aboutVersionLine()),
                isThreeLine: _buildCommit.isNotEmpty || _buildTime.isNotEmpty,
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
    appBar: AppBar(
      title: const Text('Activity log'),
      actions: [
        Builder(
          builder: (context) => IconButton(
            tooltip: 'Copy the log',
            icon: const Icon(Icons.copy_outlined),
            onPressed: () async {
              await Clipboard.setData(
                ClipboardData(text: engine.log.join('\n')),
              );
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Log copied. Read it before you send it to anyone.',
                    ),
                  ),
                );
              }
            },
          ),
        ),
      ],
    ),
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
  const ChatPage({
    required this.engine,
    required this.conversation,
    this.shared,
    super.key,
  });

  final ChatEngine engine;
  final Conversation conversation;

  /// What another app shared to Kast for this conversation: its text is
  /// put in the message field, and its files are sent once confirmed
  final SharedIn? shared;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _textController = TextEditingController();
  final _messageFocus = FocusNode();
  bool _sendingPicture = false;
  String _pictureNote = '';

  // Whether something is typed: the send button then replaces the microphone
  bool _hasText = false;

  // The message being answered by what is typed, recorded or attached next
  ChatMessage? _replyTo;

  void _reply(ChatMessage m) {
    setState(() => _replyTo = m);
    _messageFocus.requestFocus();
  }

  // The list of messages: where it is scrolled, and each message's place
  final _scroll = ScrollController();
  final _places = Expando<GlobalKey>();
  GlobalKey _placeOf(ChatMessage m) => _places[m] ??= GlobalKey();

  // Scrolled away from the newest message: a button leads back, and counts
  // what arrived since
  bool _away = false;
  int _awayFrom = 0;

  // The message a quote led to, lit for a moment
  ChatMessage? _lit;
  Timer? _litTimer;

  void _scrolled() {
    final away = _scroll.hasClients && _scroll.position.pixels > 240;
    if (away == _away) return;
    setState(() {
      _away = away;
      _awayFrom = conv.messages.length;
    });
  }

  /// What others wrote since the view left the newest message
  int get _arrived => !_away || _awayFrom >= conv.messages.length
      ? 0
      : conv.messages
            .skip(_awayFrom)
            .where((m) => !m.mine && _noticeOf(conv, m) == null)
            .length;

  void _toLatest() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels > 4000) {
      _scroll.jumpTo(0);
    } else {
      unawaited(
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  /// Bring a message into view and light it: where a tapped quote leads.
  /// The list only builds what is near the screen, so it is searched for a
  /// screen at a time, towards the older messages.
  Future<void> _showMessage(MessageRef ref) async {
    final m = conv.find(ref);
    if (m == null || !_scroll.hasClients) return;
    final place = _placeOf(m);
    for (var i = 0; i < 400 && place.currentContext == null; i++) {
      final p = _scroll.position;
      if (p.pixels >= p.maxScrollExtent) break;
      _scroll.jumpTo(
        math.min(p.maxScrollExtent, p.pixels + p.viewportDimension * 0.8),
      );
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !_scroll.hasClients) return;
    }
    final found = place.currentContext;
    if (found == null || !found.mounted) return;
    setState(() => _lit = m);
    _litTimer?.cancel();
    _litTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _lit = null);
    });
    await Scrollable.ensureVisible(
      found,
      alignment: 0.5,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  /// The message being answered, to send with the next one: once
  ChatMessage? _takeReply() {
    final m = _replyTo;
    if (m == null) return null;
    setState(() => _replyTo = null);
    return conv.messages.contains(m) ? m : null;
  }

  // A voice message being recorded: how long it is and how loud right now
  bool _recording = false;
  int _recordedMs = 0;
  double _recordLevel = 0;
  Timer? _recordTimer;

  Future<void> _recordStart() async {
    if (_recording) return;
    final problem = await engine.voiceStart();
    if (!mounted) {
      if (problem == null) engine.voiceCancel();
      return;
    }
    if (problem != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
      return;
    }
    setState(() {
      _recording = true;
      _recordedMs = 0;
      _recordLevel = 0;
    });
    _recordTimer = Timer.periodic(const Duration(milliseconds: 120), (_) async {
      final now = await engine.voiceLevel();
      if (!mounted || !_recording) return;
      if (now == null) {
        // Ended elsewhere: the app left the screen, or a call began
        _recordTimer?.cancel();
        setState(() => _recording = false);
        return;
      }
      final (ms, level, full) = now;
      if (full) {
        unawaited(_recordSend());
        return;
      }
      setState(() {
        _recordedMs = ms;
        _recordLevel = level;
      });
    });
  }

  void _recordCancel() {
    _recordTimer?.cancel();
    engine.voiceCancel();
    setState(() => _recording = false);
  }

  Future<void> _recordSend() async {
    if (!_recording) return;
    _recordTimer?.cancel();
    setState(() => _recording = false);
    final done = await engine.voiceStop();
    if (!mounted) return;
    if (done == null || done.$2 < 700) {
      if (done != null) {
        unawaited(File(done.$1).delete().then((_) {}, onError: (Object _) {}));
      }
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Nothing was recorded')));
      return;
    }
    final (path, ms) = done;
    await _sendAttachment(
      path,
      fileName: 'voice-message.${path.split('.').last}',
      voiceMs: ms,
    );
    unawaited(File(path).delete().then((_) {}, onError: (Object _) {}));
  }

  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conversation;

  Future<void> _call() async {
    final problem = await engine.startCall(conv);
    if (problem != null && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  Timer? _presenceTimer;

  @override
  void initState() {
    super.initState();
    engine.viewing = conv;
    _scroll.addListener(_scrolled);
    // What was left unsent here last time
    if (conv.draft.trim().isNotEmpty) {
      _textController.text = conv.draft;
      _hasText = true;
    }
    if (widget.shared case final shared?) {
      if (shared.text case final t?) {
        _textController.text = t;
        _hasText = true;
      }
      if (shared.files.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _sendShared(shared),
        );
      }
    }
    _textController.addListener(() {
      conv.draft = _textController.text;
      final has = _textController.text.trim().isNotEmpty;
      if (has != _hasText) setState(() => _hasText = has);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => engine.markRead(conv));
    // Whether the contact's phone is there, or only their relay
    engine.probePresence(conv);
    _presenceTimer = Timer.periodic(
      const Duration(seconds: 45),
      (_) => engine.probePresence(conv),
    );
  }

  @override
  void dispose() {
    if (identical(engine.viewing, conv)) {
      engine.viewing = null;
    }
    _presenceTimer?.cancel();
    _recordTimer?.cancel();
    _litTimer?.cancel();
    if (_recording) engine.voiceCancel();
    _scroll.dispose();
    _textController.dispose();
    _messageFocus.dispose();
    super.dispose();
  }

  void _send() {
    final text = _textController.text;
    if (text.trim().isEmpty) return;
    final excess = engine.excessBytes(conv, text, reply: _replyTo != null);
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
    unawaited(engine.send(conv, text, reply: _takeReply()));
  }

  Future<void> _pickPicture({bool camera = false}) async {
    final XFile? picked;
    try {
      // As the camera or the gallery has it. A photo's file is several
      // megabytes and says where, when and with what it was taken: what is
      // sent is a smaller file made from its pixels alone
      picked = await ImagePicker().pickImage(
        source: camera ? ImageSource.camera : ImageSource.gallery,
      );
    } on PlatformException {
      if (camera && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('The camera could not be opened')),
        );
      }
      return;
    }
    if (picked == null) return;
    final String path;
    try {
      path = await cleanPicture(picked.path, side: pictureSide);
    } on FormatException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    } finally {
      unawaited(discardPicked(picked.path));
    }
    try {
      if (!mounted) return;
      // What is shown is the very file that would be sent
      final send = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Send to ${conv.name}?'),
          content: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.file(File(path), height: 260, fit: BoxFit.contain),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Send'),
            ),
          ],
        ),
      );
      if (send != true || !mounted) return;
      await _sendAttachment(path);
    } finally {
      discardClean(path);
    }
  }

  /// Whether the connection is on its way: not when it is switched off or
  /// held back, which waiting does not change
  bool get _connecting =>
      engine.link == Link.connecting ||
      (engine.link == Link.online && !conv.open);

  /// Files another app shared for this conversation: say what they are,
  /// and send them if that is confirmed.
  Future<void> _sendShared(SharedIn shared) async {
    if (!mounted) return;
    final ready = shared.files.where((f) => f.path != null).toList();
    final failed = shared.files.where((f) => f.path == null).toList();
    final text = Theme.of(context).textTheme;
    final send = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          ready.isEmpty ? 'Nothing to send' : 'Send to ${conv.name}?',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (ready.length == 1 && ready.single.picture)
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.file(
                    File(ready.single.path!),
                    height: 260,
                    fit: BoxFit.contain,
                  ),
                )
              else
                for (final f in ready)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Icon(
                          f.picture
                              ? Icons.image_outlined
                              : Icons.insert_drive_file_outlined,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            f.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
              for (final f in failed)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '${f.name}: ${f.error ?? 'could not be read'}',
                    style: text.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (shared.more > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '${shared.more} more left out: ten at a time at most',
                    style: text.bodySmall,
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(ready.isEmpty ? 'Close' : 'Cancel'),
          ),
          if (ready.isNotEmpty)
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Send'),
            ),
        ],
      ),
    );
    if (send ?? false) {
      // A share often starts the app: give the connection time to come up
      for (var i = 0; i < 120 && mounted && _connecting; i++) {
        if (!_sendingPicture) {
          setState(() {
            _sendingPicture = true;
            _pictureNote = 'Connecting…';
          });
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      for (final f in ready) {
        if (!mounted) break;
        await _sendAttachment(f.path!, fileName: f.picture ? null : f.name);
      }
    }
    shared.discard();
  }

  /// Offer the kinds of attachment
  Future<void> _attach() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Camera'),
              subtitle: const Text('Take a photo and send it'),
              onTap: () => Navigator.of(context).pop('camera'),
            ),
            ListTile(
              leading: const Icon(Icons.image_outlined),
              title: const Text('Picture'),
              subtitle: const Text('Scaled down, shown in the conversation'),
              onTap: () => Navigator.of(context).pop('picture'),
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('File'),
              subtitle: const Text('Any file up to 8 MB, sent as it is'),
              onTap: () => Navigator.of(context).pop('file'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'camera') await _pickPicture(camera: true);
    if (choice == 'picture') await _pickPicture();
    if (choice == 'file') await _pickFile();
  }

  Future<void> _pickFile() async {
    final (String, String)? picked;
    try {
      picked = await engine.pickFile();
    } on FormatException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    } on PlatformException {
      return;
    }
    if (picked == null || !mounted) return;
    final (path, name) = picked;
    final size = File(path).lengthSync();
    final send = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.insert_drive_file_outlined),
        title: Text('Send to ${conv.name}?'),
        content: Text('$name\n${_size(size)}', textAlign: TextAlign.center),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Send'),
          ),
        ],
      ),
    );
    if (send != true || !mounted) return;
    await _sendAttachment(path, fileName: name);
  }

  Future<void> _sendAttachment(
    String path, {
    String? fileName,
    int? voiceMs,
  }) async {
    setState(() {
      _sendingPicture = true;
      _pictureNote = voiceMs != null
          ? 'Sending voice message…'
          : fileName == null
          ? 'Sending picture…'
          : 'Sending file…';
    });
    // Whatever goes as a picture, from wherever it came (chosen here,
    // shared by another app, forwarded), goes as its pixels and nothing
    // else. A file is sent as the file it is.
    var sending = path;
    String? error;
    if (fileName == null && voiceMs == null) {
      try {
        sending = await barePicture(path);
      } on FormatException catch (e) {
        error = e.message;
      }
    }
    error ??= await engine.sendPicture(
      conv,
      sending,
      fileName: fileName,
      voiceMs: voiceMs,
      reply: _takeReply(),
      progress: (note) {
        if (mounted) setState(() => _pictureNote = note);
      },
    );
    if (sending != path) discardClean(sending);
    if (!mounted) return;
    setState(() => _sendingPicture = false);
    if (error != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(error)));
    }
  }

  /// The page about the contact or the group; it can delete the conversation
  Future<void> _details() async {
    final deleted = await Navigator.of(context).push(
      MaterialPageRoute<bool>(
        builder: (_) => DetailsPage(engine: engine, conv: conv),
      ),
    );
    if ((deleted ?? false) && mounted) Navigator.of(context).pop();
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

  (String, bool) _presence() => _presenceOf(engine, conv);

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
              conv.isGroup
                  ? 'Only the members of ${conv.name} can read what is '
                        'written here.\nSay hello.'
                  : 'Messages here are end-to-end encrypted.\n'
                        'Say hello to ${conv.name}.',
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
      final extraReady = engine.extraReady(conv);
      final closed = conv.group?.closed ?? false;
      final canSend =
          !closed &&
          conv.open &&
          conv.ready &&
          engine.link == Link.online &&
          extraReady;

      // Messages oldest first, with a separator before each new day
      final items = <Widget>[];
      DateTime? lastDay;
      // Messages from one sender within the same minute form a run: they
      // sit closer together, and only the last one shows the time
      bool together(ChatMessage a, ChatMessage b) =>
          _noticeOf(conv, a) == null &&
          _noticeOf(conv, b) == null &&
          a.mine == b.mine &&
          a.from == b.from &&
          a.ts ~/ 60000 == b.ts ~/ 60000;
      final all = conv.messages;
      for (var i = 0; i < all.length; i++) {
        final m = all[i];
        final day = _day(DateTime.fromMillisecondsSinceEpoch(m.ts));
        if (day != lastDay) {
          lastDay = day;
          items.add(_DayChip(_dayLabel(context, day)));
        }
        // Keys and invitations are events, not things someone said
        final notice = _noticeOf(conv, m);
        if (notice != null) {
          items.add(
            _Notice(
              label: '$notice · ${_time(context, m.ts)}',
              onTap: (context) => _messageMenu(context, engine, conv, m),
            ),
          );
          // An invitation to a group that waits for an answer
          if (engine.invitationOpen(conv, m)) {
            items.add(
              _InviteAnswer(
                key: ValueKey('invite-${m.invite}-${m.seq}'),
                engine: engine,
                conv: conv,
                gid: m.invite!,
              ),
            );
          }
          continue;
        }
        final onReply = closed || !conv.peerJoined ? null : _reply;
        final lit = identical(_lit, m);
        items.add(
          AnimatedContainer(
            // The message's place in the list, for a quote to lead to
            key: _placeOf(m),
            duration: Duration(milliseconds: lit ? 150 : 600),
            curve: Curves.easeOut,
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: lit ? 0.16 : 0),
              borderRadius: BorderRadius.circular(14),
            ),
            child: _Appear(
              // Keyed by the message, so that it plays once, when it arrives
              key: ObjectKey(m),
              fresh: DateTime.now().millisecondsSinceEpoch - m.ts < 3000,
              fromRight: m.mine,
              child: _SwipeReply(
                onReply:
                    onReply != null &&
                        m.answerable &&
                        !(m.mine && m.extra == 'failed')
                    ? () => onReply(m)
                    : null,
                child: _Bubble(
                  engine: engine,
                  conv: conv,
                  message: m,
                  showDetails: engine.showDetails,
                  onReply: onReply,
                  onShow: _showMessage,
                  first: i == 0 || !together(all[i - 1], m),
                  last: i == all.length - 1 || !together(m, all[i + 1]),
                ),
              ),
            ),
          ),
        );
      }

      return Scaffold(
        appBar: AppBar(
          titleSpacing: 0,
          title: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: _details,
            child: Row(
              children: [
                Hero(
                  tag: 'avatar-${conv.id}',
                  // While it flies between the pages it has no page under it: the
                  // Material keeps the letter's text style (without one it is drawn
                  // underlined in yellow), and the FittedBox makes the letter grow
                  // with the circle
                  child: FittedBox(
                    child: Material(
                      type: MaterialType.transparency,
                      child: _Avatar(conv, radius: 20),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        conv.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      AnimatedSwitcher(
                        duration: const Duration(milliseconds: 250),
                        layoutBuilder: (current, previous) => Stack(
                          alignment: Alignment.centerLeft,
                          children: [...previous, ?current],
                        ),
                        child: Text(
                          presence,
                          key: ValueKey(presence),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall?.copyWith(
                            color: online ? _green : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (conv.extraKind != null)
              IconButton(
                tooltip: 'Extra encryption is on',
                icon: Icon(
                  Icons.enhanced_encryption,
                  color: engine.extraReady(conv) ? _green : scheme.error,
                ),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ExtraPage(engine: engine, conv: conv),
                  ),
                ),
              ),
            if (conv.relayOn && !conv.isGroup)
              IconButton(
                tooltip: 'Call',
                icon: const Icon(Icons.call_outlined),
                onPressed: _call,
              ),
            IconButton(
              tooltip: conv.isGroup ? 'Group details' : 'Contact details',
              icon: const Icon(Icons.info_outline),
              onPressed: _details,
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              _ChatLinkStrip(engine: widget.engine),
              Expanded(
                child: !conv.peerJoined && !conv.outdated
                    ? _waitingCard(context)
                    : items.isEmpty
                    ? _emptyChat(context)
                    : Stack(
                        children: [
                          ListView.builder(
                            controller: _scroll,
                            // Newest at the bottom, and the view stays there
                            reverse: true,
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                            itemCount: items.length,
                            itemBuilder: (context, i) =>
                                items[items.length - 1 - i],
                          ),
                          Positioned(
                            right: 12,
                            bottom: 8,
                            child: _LatestButton(
                              shown: _away,
                              count: _arrived,
                              onTap: _toLatest,
                            ),
                          ),
                        ],
                      ),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                alignment: Alignment.topCenter,
                child: !_sendingPicture
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
                        child: Row(
                          children: [
                            const Expanded(child: LinearProgressIndicator()),
                            const SizedBox(width: 12),
                            Text(_pictureNote, style: text.labelMedium),
                          ],
                        ),
                      ),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                alignment: Alignment.bottomCenter,
                child: switch (_replyTo) {
                  final replyTo? when conv.messages.contains(replyTo) =>
                    _ReplyStrip(
                      conv: conv,
                      message: replyTo,
                      onCancel: () => setState(() => _replyTo = null),
                    ),
                  _ => const SizedBox(width: double.infinity),
                },
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 4, 8, 8),
                child: _recording
                    ? _RecordingBar(
                        ms: _recordedMs,
                        level: _recordLevel,
                        onCancel: _recordCancel,
                        onSend: _recordSend,
                      )
                    : Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          IconButton(
                            tooltip: 'Attach a picture or a file',
                            icon: const Icon(Icons.attach_file),
                            // Stays enabled while reconnecting after the picker
                            onPressed:
                                !closed &&
                                    conv.open &&
                                    conv.ready &&
                                    extraReady &&
                                    !_sendingPicture
                                ? _attach
                                : null,
                          ),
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
                                    : closed
                                    ? 'You are no longer in this group'
                                    : !extraReady
                                    ? 'Finish setting up extra encryption'
                                    : conv.outdated
                                    ? (conv.isGroup
                                          ? 'Make the group again'
                                          : 'Start again with a new invite')
                                    : conv.isGroup && !conv.ready
                                    ? 'Waiting for the group’s keys'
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
                          AnimatedSwitcher(
                            duration: const Duration(milliseconds: 160),
                            transitionBuilder: (child, animation) =>
                                ScaleTransition(
                                  scale: animation,
                                  child: FadeTransition(
                                    opacity: animation,
                                    child: child,
                                  ),
                                ),
                            child: _hasText
                                ? IconButton.filled(
                                    key: const ValueKey('send'),
                                    tooltip: 'Send',
                                    icon: const Icon(Icons.send_rounded),
                                    onPressed: canSend ? _send : null,
                                  )
                                : IconButton.filled(
                                    key: const ValueKey('mic'),
                                    tooltip: 'Record a voice message',
                                    icon: const Icon(Icons.mic_rounded),
                                    onPressed:
                                        !closed &&
                                            conv.open &&
                                            conv.ready &&
                                            extraReady &&
                                            !_sendingPicture
                                        ? _recordStart
                                        : null,
                                  ),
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
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// What to say about a message that is an event and not something said: a
/// public key for the extra encryption, or an invitation to a group
String? _noticeOf(Conversation conv, ChatMessage m) {
  // Notices from before addresses were shortened hold them in full
  if (m.event) return shortOnion(m.text);
  if (m.broken) return null;
  final key = m.keyLabel;
  if (key != null) {
    final kind = key.startsWith('OpenPGP')
        ? 'OpenPGP public key'
        : 'post-quantum public key';
    return m.mine
        ? 'You sent your $kind'
        : '${m.from ?? conv.name} sent you '
              '${kind.startsWith('O') ? 'an' : 'a'} $kind';
  }
  // An invitation is told by the mark the engine puts on one, never by
  // what a message says: its text is then the group's name, one clean line
  final gid = m.invite;
  if (gid != null) {
    return m.mine
        ? 'You invited ${conv.name} to the group “${m.text}”'
        // One from a version that joined at once has nothing left to answer
        : gid.isEmpty
        ? '${conv.name} added you to the group “${m.text}”'
        : '${conv.name} invited you to the group “${m.text}”';
  }
  return null;
}

/// The answer to an invitation to a group, under its notice: nothing of
/// the group exists on this phone until Join is tapped
class _InviteAnswer extends StatefulWidget {
  const _InviteAnswer({
    super.key,
    required this.engine,
    required this.conv,
    required this.gid,
  });

  final ChatEngine engine;
  final Conversation conv;
  final String gid;

  @override
  State<_InviteAnswer> createState() => _InviteAnswerState();
}

class _InviteAnswerState extends State<_InviteAnswer> {
  bool _joining = false;

  Future<void> _join() async {
    setState(() => _joining = true);
    final problem = await widget.engine.joinGroup(widget.conv, widget.gid);
    if (!mounted) return;
    setState(() => _joining = false);
    if (problem != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        TextButton(
          onPressed: _joining
              ? null
              : () => widget.engine.declineGroup(widget.conv, widget.gid),
          child: const Text('Decline'),
        ),
        const SizedBox(width: 8),
        FilledButton.tonal(
          onPressed: _joining ? null : _join,
          child: Text(_joining ? 'Joining…' : 'Join'),
        ),
      ],
    ),
  );
}

/// An event in the conversation, centred between the messages
class _Notice extends StatelessWidget {
  const _Notice({required this.label, this.onTap});

  final String label;

  /// Called with the notice's own place on the screen
  final void Function(BuildContext)? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 24),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap == null ? null : () => onTap!(context),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.engine,
    required this.conv,
    required this.message,
    required this.showDetails,
    required this.first,
    required this.last,
    this.onReply,
    this.onShow,
  });

  final ChatEngine engine;
  final Conversation conv;
  final ChatMessage message;
  final bool showDetails;

  /// Leads to the message a quote stands for, when the quote is tapped
  final void Function(MessageRef)? onShow;

  /// Starts an answer to a message; null where none can be written
  final void Function(ChatMessage)? onReply;

  /// The menu, beside the piece of the message that was pressed
  void _menu(BuildContext context) =>
      _messageMenu(context, engine, conv, message, onReply: onReply);

  /// Whether the message starts, and ends, a run of messages sent together
  final bool first;
  final bool last;

  /// The words in the bubble: the text, or what stands in for it
  String get _shown => switch (message.extra) {
    'failed' when message.mine =>
      'Not sent: the extra encryption could not be applied',
    'failed' => 'This message could not be opened with the extra encryption',
    'notset' =>
      '${conv.name} sent this with extra encryption that is not set up on '
          'this phone. Finish it under their details → Extra encryption, '
          'then ask them to send it again.',
    'unreadable' => 'This message could not be read',
    _ => message.keyLabel ?? message.text,
  };

  /// The bubble's words, under the message they answer if there is one
  Widget _withQuote(MessageRef? reply, Widget words) => reply == null
      ? words
      : IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Quote(
                conv: conv,
                reply: reply,
                onPrimary: message.mine,
                onTap: onShow,
              ),
              const SizedBox(height: 6),
              words,
            ],
          ),
        );

  /// Corners are large on the outside of a run and small where two of its
  /// pieces meet, on the sender's side.
  BorderRadius _shape({required bool top, required bool bottom}) {
    const big = Radius.circular(18);
    const small = Radius.circular(5);
    final mine = message.mine;
    return BorderRadius.only(
      topLeft: mine || top ? big : small,
      bottomLeft: mine || bottom ? big : small,
      topRight: !mine || top ? big : small,
      bottomRight: !mine || bottom ? big : small,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final mine = message.mine;
    final faint = scheme.onSurfaceVariant;
    final picture = message.media != null && !message.broken;
    final words = message.text.isNotEmpty;
    final from = message.from;
    final column = _column(context, scheme, text, mine, faint, picture, words);
    return Padding(
      padding: EdgeInsets.only(top: first ? 8 : 2),
      // In a group, each member's run starts with their picture, and the
      // rest of the run lines up with it
      child: from == null
          ? column
          : Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 32,
                  child: first ? _MemberAvatar(engine, conv, from) : null,
                ),
                const SizedBox(width: 8),
                Flexible(child: column),
              ],
            ),
    );
  }

  Widget _column(
    BuildContext context,
    ColorScheme scheme,
    TextTheme text,
    bool mine,
    Color faint,
    bool picture,
    bool words,
  ) {
    return Column(
      crossAxisAlignment: mine
          ? CrossAxisAlignment.end
          : CrossAxisAlignment.start,
      children: [
        if (first && message.from != null)
          Padding(
            padding: const EdgeInsets.only(left: 8, bottom: 3),
            child: Text(
              memberLabel(message.from!),
              style: text.labelMedium?.copyWith(
                color: scheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        if (message.reply case final reply? when picture)
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: _Quote(
                conv: conv,
                reply: reply,
                onPrimary: false,
                onTap: onShow,
              ),
            ),
          ),
        if (picture)
          Builder(
            builder: (context) => GestureDetector(
              onLongPress: () => _menu(context),
              child: message.isVoice
                  ? _VoiceTile(
                      engine: engine,
                      message: message,
                      shape: _shape(top: first, bottom: last && !words),
                    )
                  : message.isFile
                  ? _FileTile(
                      engine: engine,
                      message: message,
                      shape: _shape(top: first, bottom: last && !words),
                    )
                  : _Picture(
                      engine: engine,
                      message: message,
                      shape: _shape(top: first, bottom: last && !words),
                    ),
            ),
          ),
        if (picture && words) const SizedBox(height: 2),
        if (words || !picture)
          Builder(
            builder: (context) => GestureDetector(
              onTap: () => _menu(context),
              onLongPress: () => _menu(context),
              child: Container(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                ),
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
                decoration: BoxDecoration(
                  color: mine ? scheme.primary : scheme.surfaceContainerHigh,
                  borderRadius: _shape(top: first && !picture, bottom: last),
                ),
                child: _withQuote(
                  picture ? null : message.reply,
                  _LinkedText(
                    _shown,
                    // Only in what someone wrote, not in what stands in for it
                    links:
                        engine.tapLinks &&
                        !message.broken &&
                        message.keyLabel == null,
                    linkColor: mine ? scheme.onPrimary : scheme.primary,
                    onOpen: (url) => _openLink(context, engine, url),
                    style: text.bodyLarge?.copyWith(
                      color: mine ? scheme.onPrimary : scheme.onSurface,
                      fontStyle: message.broken || message.keyLabel != null
                          ? FontStyle.italic
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (message.myReaction != null || message.reactions.isNotEmpty)
          _Reactions(engine: engine, conv: conv, message: message),
        if (message.extra == 'missing')
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 6, 0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 15,
                  color: scheme.error,
                ),
                const SizedBox(width: 4),
                Text(
                  'Not protected by the extra encryption',
                  style: text.labelSmall?.copyWith(color: scheme.error),
                ),
              ],
            ),
          ),
        // Under the run, not inside it; with delivery details on, under
        // every message
        if (last || showDetails)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 3, 6, 0),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (message.extraOk) ...[
                  Icon(Icons.enhanced_encryption, size: 13, color: faint),
                  const SizedBox(width: 3),
                ],
                Text(
                  _time(context, message.ts),
                  style: text.labelSmall?.copyWith(color: faint),
                ),
                if (mine && message.extra != 'failed') ...[
                  const SizedBox(width: 4),
                  Icon(
                    conv.reached(message)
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
          ),
        if (showDetails && message.info.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 1, 6, 0),
            child: Text(
              message.info,
              style: text.labelSmall?.copyWith(color: faint),
            ),
          ),
      ],
    );
  }
}

/// Ask before a link leaves Kast, showing where it leads
Future<void> _openLink(
  BuildContext context,
  ChatEngine engine,
  String url,
) async {
  final target = linkTarget(url);
  if (target == null) {
    // Not underlined in a message either: where it leads cannot be said
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Kast does not open this address')),
    );
    return;
  }
  final choice = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Open this link?'),
      content: _LinkQuestion(url: url, target: target),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop('copy'),
          child: const Text('Copy'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop('open'),
          child: const Text('Open'),
        ),
      ],
    ),
  );
  if (choice == 'copy') {
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Link copied')));
    }
  } else if (choice == 'open') {
    if (!await engine.openLink(url) && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No app could open this link')),
      );
    }
  }
}

/// What is said of a link before it is opened: the site it leads to, on a
/// line of its own and taken from the address as a browser reads it, then
/// the address whole. However long it is, its end is never cut off: it
/// scrolls. What an address shows first need not be where it leads.
class _LinkQuestion extends StatefulWidget {
  const _LinkQuestion({required this.url, required this.target});

  final String url;
  final LinkTarget target;

  @override
  State<_LinkQuestion> createState() => _LinkQuestionState();
}

class _LinkQuestionState extends State<_LinkQuestion> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final faint = text.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final warning = text.bodySmall?.copyWith(color: scheme.error);
    final target = widget.target;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('It leads to', style: faint),
          const SizedBox(height: 2),
          Text(
            target.hostAndPort,
            key: const ValueKey('link-site'),
            style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          if (target.host.length > 40) ...[
            const SizedBox(height: 4),
            Text(
              'A long name is read from its end: the last parts say whose '
              'site it is.',
              style: faint,
            ),
          ],
          if (!target.secure) ...[
            const SizedBox(height: 4),
            Text(
              'Not encrypted (http): others on the network can read and '
              'change what goes to and from this site.',
              style: warning,
            ),
          ],
          if (target.foreign) ...[
            const SizedBox(height: 4),
            Text(
              'This name has letters from outside the plain Latin alphabet, '
              'or stands for some (xn--). Such letters can look like '
              'others: make sure it is the site you mean.',
              style: warning,
            ),
          ],
          const SizedBox(height: 14),
          Text('The whole address', style: faint),
          const SizedBox(height: 2),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 132),
            child: Scrollbar(
              controller: _scroll,
              thumbVisibility: true,
              child: SingleChildScrollView(
                controller: _scroll,
                padding: const EdgeInsets.only(right: 10),
                child: Text(
                  showHidden(widget.url),
                  key: const ValueKey('link-address'),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            'It opens outside Kast: in your browser, or in another app that '
            'takes such addresses. The site sees this phone’s network '
            'address.',
            style: faint,
          ),
        ],
      ),
    );
  }
}

/// A message's words, with the web addresses in them underlined and open to
/// a tap. A tap elsewhere, and a long press anywhere, are left to whatever
/// is around.
class _LinkedText extends StatefulWidget {
  const _LinkedText(
    this.text, {
    required this.links,
    required this.linkColor,
    required this.onOpen,
    this.style,
  });

  final String text;
  final bool links;
  final Color linkColor;
  final void Function(String url) onOpen;
  final TextStyle? style;

  @override
  State<_LinkedText> createState() => _LinkedTextState();
}

class _LinkedTextState extends State<_LinkedText> {
  List<TextPiece> _pieces = const [];
  final _taps = <TapGestureRecognizer>[];

  @override
  void initState() {
    super.initState();
    _cut();
  }

  @override
  void didUpdateWidget(_LinkedText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.links != widget.links) _cut();
  }

  void _cut() {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
    _pieces = widget.links ? textPieces(widget.text) : const [];
    for (final p in _pieces) {
      if (p.url case final url?) {
        _taps.add(TapGestureRecognizer()..onTap = () => widget.onOpen(url));
      }
    }
  }

  @override
  void dispose() {
    for (final t in _taps) {
      t.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_taps.isEmpty) return Text(widget.text, style: widget.style);
    var link = 0;
    return Text.rich(
      TextSpan(
        style: widget.style,
        children: [
          for (final p in _pieces)
            p.url == null
                ? TextSpan(text: p.text)
                : TextSpan(
                    text: p.text,
                    recognizer: _taps[link++],
                    style: TextStyle(
                      color: widget.linkColor,
                      decoration: TextDecoration.underline,
                      decorationColor: widget.linkColor,
                    ),
                  ),
        ],
      ),
    );
  }
}

/// The emoji put on a message, under it: one pill for each, with how many
/// people chose it. A tap adds ours to it, or takes ours off.
class _Reactions extends StatefulWidget {
  const _Reactions({
    required this.engine,
    required this.conv,
    required this.message,
  });

  final ChatEngine engine;
  final Conversation conv;
  final ChatMessage message;

  @override
  State<_Reactions> createState() => _ReactionsState();
}

class _ReactionsState extends State<_Reactions> {
  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conv;
  ChatMessage get message => widget.message;

  // What was there when the message came into view: only an emoji put on
  // after that pops in
  late final Set<String> _already = {
    ?message.myReaction,
    ...message.reactions.values,
  };

  Widget _pop(String emoji, Widget chip) => _already.contains(emoji)
      ? chip
      : TweenAnimationBuilder<double>(
          key: ValueKey(emoji),
          tween: Tween(begin: 0.3, end: 1),
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutBack,
          builder: (context, scale, child) =>
              Transform.scale(scale: scale, child: child),
          child: chip,
        );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final counts = <String, int>{};
    for (final e in [?message.myReaction, ...message.reactions.values]) {
      counts[e] = (counts[e] ?? 0) + 1;
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 3, 4, 0),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        children: [
          for (final MapEntry(key: emoji, value: count) in counts.entries)
            _pop(
              emoji,
              Material(
                color: emoji == message.myReaction
                    ? scheme.primaryContainer
                    : scheme.surfaceContainerHigh,
                shape: StadiumBorder(
                  side: BorderSide(
                    color: emoji == message.myReaction
                        ? scheme.primary
                        : scheme.outlineVariant,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _react(context, engine, conv, message, emoji),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      count > 1 ? '$emoji $count' : emoji,
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: emoji == message.myReaction
                            ? scheme.onPrimaryContainer
                            : scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Dragging a message to the right starts an answer to it
class _SwipeReply extends StatefulWidget {
  const _SwipeReply({required this.onReply, required this.child});

  /// Null where the message cannot be answered: it then does not move
  final VoidCallback? onReply;
  final Widget child;

  @override
  State<_SwipeReply> createState() => _SwipeReplyState();
}

class _SwipeReplyState extends State<_SwipeReply>
    with SingleTickerProviderStateMixin {
  // How far the finger went, and how far before letting go answers
  static const _enough = 64.0;
  double _dragged = 0;
  double _from = 0;
  late final AnimationController _back =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 180),
      )..addListener(() {
        setState(
          () => _dragged =
              _from * (1 - Curves.easeOutCubic.transform(_back.value)),
        );
      });

  @override
  void dispose() {
    _back.dispose();
    super.dispose();
  }

  void _update(DragUpdateDetails d) {
    final before = _dragged;
    setState(() => _dragged = (_dragged + d.delta.dx).clamp(0.0, 110.0));
    if (before < _enough && _dragged >= _enough) {
      unawaited(HapticFeedback.selectionClick());
    }
  }

  void _end([DragEndDetails? _]) {
    if (_dragged >= _enough) widget.onReply?.call();
    _from = _dragged;
    unawaited(_back.forward(from: 0));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onReply == null) return widget.child;
    final scheme = Theme.of(context).colorScheme;
    // The message follows the finger, more slowly
    final moved = _dragged * 0.6;
    final ready = _dragged >= _enough;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: _update,
      onHorizontalDragEnd: _end,
      onHorizontalDragCancel: _end,
      child: Stack(
        // The message keeps the full width it had without this, so that
        // our own stay on the right
        fit: StackFit.passthrough,
        alignment: Alignment.centerLeft,
        children: [
          if (_dragged > 0)
            Positioned(
              left: 4,
              child: Opacity(
                opacity: (_dragged / _enough).clamp(0.0, 1.0),
                child: Transform.scale(
                  scale: ready ? 1.0 : 0.8,
                  child: CircleAvatar(
                    radius: 15,
                    backgroundColor: ready
                        ? scheme.primary
                        : scheme.surfaceContainerHigh,
                    child: Icon(
                      Icons.reply,
                      size: 18,
                      color: ready ? scheme.onPrimary : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          Transform.translate(offset: Offset(moved, 0), child: widget.child),
        ],
      ),
    );
  }
}

/// Over the messages once the view has left the newest one: leads back to
/// it, and counts what arrived meanwhile
class _LatestButton extends StatelessWidget {
  const _LatestButton({
    required this.shown,
    required this.count,
    required this.onTap,
  });

  final bool shown;
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedScale(
        scale: shown ? 1 : 0.6,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: const Duration(milliseconds: 160),
          child: Badge(
            isLabelVisible: count > 0,
            label: Text('$count'),
            backgroundColor: scheme.primary,
            textColor: scheme.onPrimary,
            child: Material(
              color: scheme.surfaceContainerHighest,
              shape: const CircleBorder(),
              elevation: 2,
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                tooltip: 'Latest messages',
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
                onPressed: onTap,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Whether a group would be left without anyone to manage it
bool _lastAdmin(Conversation c) {
  final group = c.group;
  final roster = group?.roster;
  return group != null &&
      roster != null &&
      !group.closed &&
      group.isAdmin &&
      !group.members.values.any((m) => !m.left && roster.isAdmin(m.tag));
}

/// What protects a message of [conv], as message details say it.
String messageProtection(Conversation conv) {
  final group = conv.group;
  if (group == null) {
    return 'End-to-end, with a key of its own: X25519 and ML-KEM-768 key '
        'agreement, XChaCha20-Poly1305, signed with Ed25519';
  }
  if (conv.outdated) {
    return 'With the one key the group had in an earlier version, or by the '
        'keys of its records alone. Not signed per message.';
  }
  return 'With a key of its own (XChaCha20-Poly1305), which its writer handed '
      'to each member: X25519 and ML-KEM-768. Not signed per message: '
      'that it comes from this member rests on their record, which only they '
      'can write.';
}

/// Whose message it is, in words
String _author(Conversation conv, bool mine, String? from) => mine
    ? 'You'
    : from != null
    ? memberLabel(from)
    : conv.name;

/// The message that another one answers, in short: who said it and how it
/// began
class _Quote extends StatelessWidget {
  const _Quote({
    required this.conv,
    required this.reply,
    required this.onPrimary,
    this.onTap,
  });

  final Conversation conv;
  final MessageRef reply;

  /// Leads to the message itself, if it is still on this phone
  final void Function(MessageRef)? onTap;

  /// Whether it sits inside one of our own bubbles, which has the accent's
  /// colour
  final bool onPrimary;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final fg = onPrimary ? scheme.onPrimary : scheme.onSurface;
    final accent = onPrimary ? scheme.onPrimary : scheme.primary;
    final target = conv.find(reply);
    return GestureDetector(
      onTap: target == null || onTap == null ? null : () => onTap!(reply),
      child: _quoteBox(text, fg, accent, target),
    );
  }

  Widget _quoteBox(
    TextTheme text,
    Color fg,
    Color accent,
    ChatMessage? target,
  ) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 5, 10, 6),
        decoration: BoxDecoration(
          color: fg.withValues(alpha: onPrimary ? 0.16 : 0.07),
          border: Border(left: BorderSide(color: accent, width: 3)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _author(conv, reply.mine, reply.from),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelMedium?.copyWith(
                color: accent,
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(
              target?.summary ?? 'Message no longer on this phone',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(
                color: fg.withValues(alpha: 0.85),
                fontStyle: target == null ? FontStyle.italic : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Above the message field while an answer is being written: what it answers
class _ReplyStrip extends StatelessWidget {
  const _ReplyStrip({
    required this.conv,
    required this.message,
    required this.onCancel,
  });

  final Conversation conv;
  final ChatMessage message;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
      child: Row(
        children: [
          Icon(Icons.reply, size: 20, color: scheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  message.mine
                      ? 'Replying to yourself'
                      : 'Replying to ${_author(conv, false, message.from)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.labelMedium?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  message.summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Cancel reply',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close),
            onPressed: onCancel,
          ),
        ],
      ),
    );
  }
}

/// The contact that the member called [name] in [group] is known to be on
/// this phone, or null. A name says nothing: whoever invites a member
/// gives them their name, and could give a stranger the name of someone the
/// user knows. What counts is what this phone recorded itself: the
/// conversation a member joined through, if we invited them, and the one
/// our own invitation came through. A
/// message carries its sender's name alone, so where two members have the
/// same name and are not the same contact, neither is taken for one.
Conversation? memberContact(
  ChatEngine engine,
  Conversation group,
  String name,
) {
  final state = group.group;
  if (state == null) return null;
  final ways = {
    for (final m in state.members.values)
      if (m.name == name) m.via,
  };
  if (ways.length != 1 || ways.single == null) return null;
  return engine.conversations
      .where((c) => !c.isGroup && c.id == ways.single)
      .firstOrNull;
}

/// A group member's picture, beside their messages and in the list of
/// members: the picture and colours of the contact they are known to be
/// (see [memberContact]), and for anyone else their initial on colours of
/// their own. With [member], it is that member and no other of the name.
class _MemberAvatar extends StatelessWidget {
  const _MemberAvatar(this.engine, this.group, this.name, {this.member});

  final ChatEngine engine;
  final Conversation group;
  final String name;
  final GroupMember? member;

  @override
  Widget build(BuildContext context) {
    final via = member?.via;
    final contact = member == null
        ? memberContact(engine, group, name)
        : via == null
        ? null
        : engine.conversations
              .where((c) => !c.isGroup && c.id == via)
              .firstOrNull;
    final trimmed = name.trim();
    final picture = contact?.picture;
    return _Disc(
      // The same blend as in the list for a member known to be a contact,
      // and one of their own in this group for the others
      seed: contact?.id ?? 'member ${group.id} $name',
      radius: 16,
      image: picture != null && File(picture).existsSync()
          ? ResizeImage(FileImage(File(picture)), width: 96)
          : null,
      child: Text(
        trimmed.isEmpty ? '?' : trimmed.characters.first.toUpperCase(),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }
}

/// The picture of a message: the image once it is on the phone, and until
/// then what is happening to it or a prompt to fetch it.
class _Picture extends StatelessWidget {
  const _Picture({
    required this.engine,
    required this.message,
    required this.shape,
  });

  final ChatEngine engine;
  final ChatMessage message;
  final BorderRadius shape;

  /// The frame of a picture: its own proportions, within limits. One that
  /// is very wide or very tall is cropped to the nearest allowed shape.
  static const _maxWidth = 260.0;
  static const _maxHeight = 340.0;

  Size get _frame {
    final aspect = (message.aspect ?? 1).clamp(0.5, 2.2);
    return aspect >= _maxWidth / _maxHeight
        ? Size(_maxWidth, _maxWidth / aspect)
        : Size(_maxHeight * aspect, _maxHeight);
  }

  Widget _note(BuildContext context, Widget mark, String label) => SizedBox(
    width: _frame.width.clamp(200.0, _maxWidth),
    height: _frame.height.clamp(120.0, _maxHeight),
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        mark,
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final path = message.file;
    final frame = _frame;
    final Widget child;
    if (path != null) {
      if (message.aspect == null) {
        unawaited(engine.measure(message));
      }
      child = GestureDetector(
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => _PictureView(engine: engine, path: path),
          ),
        ),
        child: Image.file(
          File(path),
          width: frame.width,
          height: frame.height,
          fit: BoxFit.cover,
          // Decoded at the size shown, not at the picture's own
          cacheWidth: 720,
          errorBuilder: (context, _, _) => _note(
            context,
            const Icon(Icons.broken_image_outlined),
            'This picture cannot be shown',
          ),
        ),
      );
    } else if (message.fetching) {
      child = _note(
        context,
        const SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
        'Fetching picture…',
      );
    } else {
      child = InkWell(
        onTap: () => engine.fetchMedia(message),
        child: _note(
          context,
          Icon(message.fetchFailed ? Icons.refresh : Icons.download_outlined),
          message.fetchFailed
              ? 'Could not fetch the picture. Tap to try again.'
              : message.overVeilid
              ? 'Picture on the Veilid network. Tap to fetch it.'
              : message.overRelay
              ? 'Picture held by a private relay. Tap to fetch it.'
              : 'Picture held by the server ${message.mediaHost}, which its '
                    'sender chose. It cannot be fetched.',
        ),
      );
    }
    return ClipRRect(
      borderRadius: shape,
      child: Material(color: scheme.surfaceContainerHigh, child: child),
    );
  }
}

/// One picture on the whole screen, which can be pinched to zoom and saved
class _PictureView extends StatefulWidget {
  const _PictureView({required this.engine, required this.path});

  final ChatEngine engine;
  final String path;

  @override
  State<_PictureView> createState() => _PictureViewState();
}

class _PictureViewState extends State<_PictureView> {
  bool _saving = false;

  Future<void> _save() async {
    setState(() => _saving = true);
    final saved = await widget.engine.savePicture(widget.path);
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          saved ? 'Saved to Pictures/Kast' : 'The picture could not be saved',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    // The picture has the whole screen, bar included, so it sits in the
    // middle and zooming uses all of it
    extendBodyBehindAppBar: true,
    appBar: AppBar(
      backgroundColor: Colors.black45,
      foregroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      actions: [
        IconButton(
          tooltip: 'Save to phone',
          icon: const Icon(Icons.download_outlined),
          onPressed: _saving ? null : _save,
        ),
      ],
    ),
    body: InteractiveViewer(
      maxScale: 6,
      child: SizedBox.expand(
        child: Image.file(File(widget.path), fit: BoxFit.contain),
      ),
    ),
  );
}

(String, bool) _presenceOf(ChatEngine engine, Conversation conv) {
  final group = conv.group;
  if (group != null) {
    if (group.closed) return ('You were removed from this group', false);
    if (conv.outdated) {
      return ('From an earlier version · make the group again', false);
    }
    if (!conv.ready) {
      return ('Waiting to be let in by whoever invited you', false);
    }
    final waiting = group.invited.length;
    final count = group.members.values.where((m) => !m.left).length + 1;
    return (
      '$count ${count == 1 ? 'member' : 'members'}'
          '${waiting > 0 ? ' · $waiting invited' : ''}',
      false,
    );
  }
  if (conv.identityChanged) {
    return ('Identity changed · new messages are blocked', false);
  }
  if (conv.inviteTaken) {
    // The inviter talks to whoever used the code first: nothing sent from
    // here would reach them
    return ('Invite used by someone else · ask for a new one', false);
  }
  if (conv.outdated) {
    return ('From an earlier version · start again with a new invite', false);
  }
  if (!conv.peerJoined) return ('Invite not accepted yet', false);
  if (engine.link != Link.online) return ('Waiting for network', false);
  if (!conv.ready) return ('Agreeing on new keys…', false);
  if (conv.peerRoute != null) {
    // A relay answers for a phone that is away, and says so
    return conv.peerHeld
        ? ('Away · their relay keeps messages for them', false)
        : ('Online', true);
  }
  return ('Away · messages will wait for them', false);
}

String _size(int bytes) => bytes < 1000
    ? '$bytes bytes'
    : bytes < 1000000
    ? '${(bytes / 1000).toStringAsFixed(bytes < 10000 ? 1 : 0)} kB'
    : '${(bytes / 1000000).toStringAsFixed(1)} MB';

/// A date and time to the second
String _exactWhen(BuildContext context, int ts) {
  final t = DateTime.fromMillisecondsSinceEpoch(ts);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${MaterialLocalizations.of(context).formatFullDate(t)}, '
      '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String _extraName(String? kind) => switch (kind) {
  'psk' => 'Shared secret',
  'mlkem' => 'Post-quantum keys (ML-KEM-768)',
  'pgp' => 'OpenPGP keys',
  _ => 'Off',
};

/// A file sent or received: its name and size, fetched and saved on tap
/// Minutes and seconds, as 0:07
String _mmss(int ms) {
  final s = (ms / 1000).round();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}

/// What replaces the message field while a voice message is recorded
class _RecordingBar extends StatelessWidget {
  const _RecordingBar({
    required this.ms,
    required this.level,
    required this.onCancel,
    required this.onSend,
  });

  final int ms;
  final double level;
  final VoidCallback onCancel;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        IconButton(
          tooltip: 'Discard the recording',
          icon: const Icon(Icons.delete_outline),
          onPressed: onCancel,
        ),
        Expanded(
          child: Container(
            height: 46,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Row(
              children: [
                Icon(Icons.fiber_manual_record, size: 14, color: scheme.error),
                const SizedBox(width: 8),
                Text(_mmss(ms), style: text.bodyLarge),
                const SizedBox(width: 14),
                // How loud the microphone hears, so that silence shows
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: level.clamp(0.0, 1.0),
                      minHeight: 6,
                      backgroundColor: scheme.surfaceContainerHighest,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 6),
        IconButton.filled(
          tooltip: 'Send the voice message',
          icon: const Icon(Icons.send_rounded),
          onPressed: onSend,
        ),
      ],
    );
  }
}

/// A voice message: play and pause, how far it is, how long it is
class _VoiceTile extends StatelessWidget {
  const _VoiceTile({
    required this.engine,
    required this.message,
    required this.shape,
  });

  final ChatEngine engine;
  final ChatMessage message;
  final BorderRadius shape;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final mine = message.mine;
    final fg = mine ? scheme.onPrimary : scheme.onSurface;
    return ClipRRect(
      borderRadius: shape,
      child: Container(
        width: 250,
        color: mine ? scheme.primary : scheme.surfaceContainerHigh,
        padding: const EdgeInsets.fromLTRB(4, 4, 14, 4),
        child: ValueListenableBuilder<VoiceNow?>(
          valueListenable: engine.voice,
          builder: (context, now, _) {
            final here = now != null && now.path == message.file;
            final total = here && now.durMs > 0 ? now.durMs : message.voiceMs;
            final fraction = here && total > 0
                ? (now.posMs / total).clamp(0.0, 1.0)
                : 0.0;
            final note = message.file != null
                ? _mmss(here ? now.posMs : total)
                : message.fetching
                ? 'Fetching…'
                : message.fetchFailed
                ? 'Could not fetch. Tap to try again.'
                : '${_mmss(total)} · Tap to fetch';
            return Row(
              children: [
                message.fetching
                    ? Padding(
                        padding: const EdgeInsets.all(12),
                        child: SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.5,
                            color: fg,
                          ),
                        ),
                      )
                    : IconButton(
                        tooltip: message.file == null
                            ? 'Fetch the voice message'
                            : here && now.playing
                            ? 'Pause'
                            : 'Play',
                        icon: Icon(
                          message.file == null
                              ? Icons.download_outlined
                              : here && now.playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 30,
                          color: fg,
                        ),
                        onPressed: () => message.file == null
                            ? engine.fetchMedia(message)
                            : engine.voiceToggle(message),
                      ),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          overlayShape: SliderComponentShape.noOverlay,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6,
                          ),
                          activeTrackColor: fg,
                          thumbColor: fg,
                          inactiveTrackColor: fg.withValues(alpha: 0.3),
                          disabledActiveTrackColor: fg.withValues(alpha: 0.3),
                          disabledInactiveTrackColor: fg.withValues(alpha: 0.3),
                          disabledThumbColor: fg.withValues(alpha: 0.6),
                        ),
                        child: SizedBox(
                          height: 24,
                          child: Slider(
                            value: fraction,
                            onChanged: here
                                ? (v) => engine.voiceSeek(message, v)
                                : null,
                          ),
                        ),
                      ),
                      Text(
                        note,
                        style: text.labelSmall?.copyWith(
                          color: fg.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    required this.engine,
    required this.message,
    required this.shape,
  });

  final ChatEngine engine;
  final ChatMessage message;
  final BorderRadius shape;

  Future<void> _tap(BuildContext context) async {
    if (message.file == null) {
      await engine.fetchMedia(message);
      return;
    }
    final saved = await engine.saveFile(message);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            saved ? 'Saved to Downloads/Kast' : 'The file could not be saved',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final mine = message.mine;
    final fg = mine ? scheme.onPrimary : scheme.onSurface;
    final state = message.file != null
        ? (mine ? 'Sent' : 'Tap to save')
        : message.fetching
        ? 'Fetching…'
        : message.fetchFailed
        ? 'Could not fetch. Tap to try again.'
        : message.overVeilid || message.overRelay
        ? 'Tap to fetch'
        : 'Held by the server ${message.mediaHost}. Cannot be fetched.';
    return ClipRRect(
      borderRadius: shape,
      child: Material(
        color: mine ? scheme.primary : scheme.surfaceContainerHigh,
        child: InkWell(
          onTap: message.fetching ? null : () => _tap(context),
          child: Container(
            width: 260,
            padding: const EdgeInsets.fromLTRB(12, 10, 14, 10),
            child: Row(
              children: [
                message.fetching
                    ? SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: fg,
                        ),
                      )
                    : Icon(
                        message.file != null
                            ? Icons.insert_drive_file_outlined
                            : Icons.download_outlined,
                        size: 28,
                        color: fg,
                      ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        message.fileName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodyLarge?.copyWith(color: fg),
                      ),
                      Text(
                        '${_size(message.mediaSize)} · $state',
                        style: text.labelSmall?.copyWith(
                          color: fg.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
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

/// Put an emoji on a message, or take ours off, and say so if it cannot be
Future<void> _react(
  BuildContext context,
  ChatEngine engine,
  Conversation conv,
  ChatMessage message,
  String emoji,
) async {
  final problem = await engine.react(conv, message, emoji);
  if (problem != null && context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(problem)));
  }
}

/// What can be done with one message: react, reply, copy, details, delete.
/// The choices appear beside the message itself, which [context] is.
/// Send a message on to another conversation: choose which, and it opens
/// with the text in the message field and the picture or file to confirm
Future<void> _forward(
  BuildContext context,
  ChatEngine engine,
  ChatMessage message,
) async {
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final shared = await engine.forwardCopy(message);
  if (shared == null) {
    messenger.showSnackBar(
      const SnackBar(content: Text('This could not be forwarded')),
    );
    return;
  }
  final chosen = await navigator.push(
    MaterialPageRoute<Conversation>(
      fullscreenDialog: true,
      builder: (_) => ShareToPage(engine: engine, shared: shared),
    ),
  );
  if (chosen == null) {
    shared.discard();
    return;
  }
  navigator
    ..popUntil((route) => route.isFirst)
    ..push(
      MaterialPageRoute<void>(
        builder: (_) =>
            ChatPage(engine: engine, conversation: chosen, shared: shared),
      ),
    );
}

Future<void> _messageMenu(
  BuildContext context,
  ChatEngine engine,
  Conversation conv,
  ChatMessage message, {
  void Function(ChatMessage)? onReply,
}) async {
  // Something said, as opposed to a notice such as a key or an invitation
  final said =
      message.answerable &&
      _noticeOf(conv, message) == null &&
      !(message.mine && message.extra == 'failed');
  // With links that do not open at a tap, the menu is where they open
  final links = said && !engine.tapLinks
      ? linksIn(message.text)
      : const <String>[];
  unawaited(HapticFeedback.mediumImpact());
  final choice = await _bubbleMenu(
    context,
    engine: engine,
    mine: message.mine && _noticeOf(conv, message) == null,
    reaction: message.myReaction,
    reactions: said && onReply != null,
    actions: [
      if (said && onReply != null) ('reply', Icons.reply, 'Reply'),
      if (message.text.isNotEmpty && !message.broken)
        ('copy', Icons.copy_outlined, 'Copy'),
      for (final (i, url) in links.indexed)
        (
          '$_linkChoice$i',
          Icons.open_in_new,
          links.length == 1 ? 'Open link' : 'Open link ${linkLabel(url)}',
        ),
      if (engine.hasAttachment(message))
        (
          'save',
          Icons.download_outlined,
          message.isFile ? 'Save to Downloads' : 'Save to gallery',
        ),
      if (said &&
          !message.isVoice &&
          (engine.hasAttachment(message) ||
              message.media == null && message.text.isNotEmpty))
        ('forward', Icons.shortcut_rounded, 'Forward'),
      if (said && (engine.hasAttachment(message) || message.text.isNotEmpty))
        ('share', Icons.share_outlined, 'Share'),
      ('details', Icons.info_outline, 'Details'),
      ('local', Icons.delete_outline, 'Delete for me'),
      if (message.mine && message.extra != 'failed')
        ('both', Icons.delete_sweep_outlined, 'Delete for everyone'),
    ],
  );
  if (choice == null || !context.mounted) return;
  if (choice.startsWith(_reactChoice)) {
    await _react(
      context,
      engine,
      conv,
      message,
      choice.substring(_reactChoice.length),
    );
    return;
  }
  if (choice.startsWith(_linkChoice)) {
    final i = int.parse(choice.substring(_linkChoice.length));
    await _openLink(context, engine, links[i]);
    return;
  }
  switch (choice) {
    case 'reply':
      onReply?.call(message);
    case 'copy':
      await Clipboard.setData(ClipboardData(text: message.text));
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Message copied')));
      }
    case 'save':
      final where = await engine.saveAttachment(message);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              where != null
                  ? 'Saved to $where'
                  : message.isFile
                  ? 'The file could not be saved'
                  : 'The picture could not be saved',
            ),
          ),
        );
      }
    case 'forward':
      await _forward(context, engine, message);
    case 'share':
      if (!await engine.share(message) && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('This could not be shared')),
        );
      }
    case 'details':
      await _messageDetails(context, engine, conv, message);
    case 'local':
      await engine.deleteMessage(conv, message);
    case 'both':
      final sure = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Delete for everyone?'),
          content: Text(
            'The message is removed here, and a request to remove it is '
            'sent. ${conv.isGroup ? 'The members' : conv.name} may already '
            'have read or copied it, and an app that is not Kast, or an '
            'older Kast, may ignore the request.',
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
      if (sure ?? false) {
        if (engine.link != Link.online) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Connect first to delete it for everyone'),
              ),
            );
          }
          return;
        }
        unawaited(engine.deleteMessage(conv, message, forBoth: true));
      }
  }
}

/// How [_bubbleMenu] says that an emoji was chosen: this, then the emoji
const _reactChoice = 'react:';

/// And that a link was: this, then its place among the message's links
const _linkChoice = 'link:';

/// The reactions one tap away, and the ones behind the "more" button
const _quickReactions = ['👍', '❤️', '😂', '😮', '😢', '🙏'];
const _moreReactions = [
  '👍',
  '👎',
  '❤️',
  '🔥',
  '🎉',
  '👏',
  '🙏',
  '💪',
  '😂',
  '🤣',
  '😊',
  '😍',
  '😘',
  '😉',
  '😎',
  '🤗',
  '😮',
  '🤔',
  '🙄',
  '😅',
  '😬',
  '😴',
  '🤯',
  '🥳',
  '😢',
  '😭',
  '😡',
  '😱',
  '🤦',
  '🤷',
  '👀',
  '💯',
  '✅',
  '❌',
  '❓',
  '❗',
  '☕',
  '🍻',
  '🌹',
  '💔',
];

/// Show a menu beside the widget [anchor] is: a row of reactions on one side
/// of it and a short list of actions on the other, with the rest of the
/// screen dimmed. Returns the action chosen, or [_reactChoice] and an emoji.
///
/// It is drawn over the page, not as a page of its own, so the keyboard
/// stays as it is and the message stays where it was pressed.
Future<String?> _bubbleMenu(
  BuildContext anchor, {
  required ChatEngine engine,
  required bool mine,
  required bool reactions,
  required String? reaction,
  required List<(String, IconData, String)> actions,
}) {
  final overlay = Overlay.of(anchor);
  final route = ModalRoute.of(anchor);
  final done = Completer<String?>();
  late final OverlayEntry entry;
  late final LocalHistoryEntry history;
  void close(String? choice) {
    if (done.isCompleted) return;
    done.complete(choice);
    entry.remove();
    history.remove();
  }

  // The back button closes the menu, not the conversation
  history = LocalHistoryEntry(onRemove: () => close(null));
  entry = OverlayEntry(
    builder: (_) => _BubbleMenu(
      anchor: anchor,
      route: route,
      engine: engine,
      mine: mine,
      reactions: reactions,
      reaction: reaction,
      actions: actions,
      onDone: close,
    ),
  );
  route?.addLocalHistoryEntry(history);
  overlay.insert(entry);
  return done.future.whenComplete(entry.dispose);
}

class _BubbleMenu extends StatefulWidget {
  const _BubbleMenu({
    required this.anchor,
    required this.route,
    required this.engine,
    required this.mine,
    required this.reactions,
    required this.reaction,
    required this.actions,
    required this.onDone,
  });

  final BuildContext anchor;
  final ModalRoute<dynamic>? route;
  final ChatEngine engine;
  final bool mine;
  final bool reactions;
  final String? reaction;
  final List<(String, IconData, String)> actions;
  final void Function(String?) onDone;

  @override
  State<_BubbleMenu> createState() => _BubbleMenuState();
}

class _BubbleMenuState extends State<_BubbleMenu> {
  /// Where the message is, within the menu's own full-screen box
  Rect? _rect;

  /// Whether the full set of reactions is shown
  bool _more = false;

  @override
  void initState() {
    super.initState();
    // New messages move the one the menu belongs to
    widget.engine.addListener(_changed);
  }

  @override
  void dispose() {
    widget.engine.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// Find the message again; it moves when the keyboard does, and it may
  /// be gone
  void _measure() {
    if (!mounted) return;
    final anchor = widget.anchor;
    final box = anchor.mounted ? anchor.findRenderObject() : null;
    final own = context.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        own is! RenderBox ||
        !(widget.route?.isCurrent ?? true)) {
      widget.onDone(null);
      return;
    }
    final rect = box.localToGlobal(Offset.zero, ancestor: own) & box.size;
    if (rect != _rect) setState(() => _rect = rect);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final scheme = Theme.of(context).colorScheme;
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    final rect = _rect;
    // Not placed before the first measure, which the first frame brings
    if (rect == null) return const SizedBox.expand();
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOut,
      builder: (context, t, child) => Opacity(opacity: t, child: child),
      child: Stack(
        fit: StackFit.expand,
        children: [
          Semantics(
            label: 'Close the menu',
            button: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.onDone(null),
              child: CustomPaint(
                painter: _Spotlight(
                  rect.inflate(3),
                  scheme.scrim.withValues(alpha: 0.45),
                ),
              ),
            ),
          ),
          CustomMultiChildLayout(
            delegate: _MenuPlace(
              anchor: rect,
              safe: media.padding + media.viewInsets,
              right: widget.mine,
            ),
            children: [
              if (widget.reactions)
                LayoutId(id: _MenuPart.reactions, child: _reactions(scheme)),
              LayoutId(id: _MenuPart.actions, child: _actions(scheme)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _emoji(ColorScheme scheme, String emoji) {
    final chosen = emoji == widget.reaction;
    return Semantics(
      label: chosen ? 'Remove $emoji' : 'React $emoji',
      button: true,
      child: InkResponse(
        radius: 22,
        onTap: () => widget.onDone('$_reactChoice$emoji'),
        child: Container(
          width: 42,
          height: 42,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: chosen ? scheme.primaryContainer : null,
          ),
          child: ExcludeSemantics(
            child: Text(emoji, style: const TextStyle(fontSize: 24)),
          ),
        ),
      ),
    );
  }

  Widget _reactions(ColorScheme scheme) => Material(
    elevation: 6,
    color: scheme.surfaceContainer,
    surfaceTintColor: Colors.transparent,
    borderRadius: BorderRadius.circular(_more ? 20 : 28),
    child: Padding(
      padding: const EdgeInsets.all(4),
      child: _more
          ? ConstrainedBox(
              // Eight to a row
              constraints: const BoxConstraints(maxWidth: 8 * 42),
              child: SingleChildScrollView(
                child: Wrap(
                  children: [for (final e in _moreReactions) _emoji(scheme, e)],
                ),
              ),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final e in _quickReactions) _emoji(scheme, e),
                // Ours, when it is not one of the usual ones
                if (widget.reaction case final r?
                    when !_quickReactions.contains(r))
                  _emoji(scheme, r),
                IconButton(
                  tooltip: 'More reactions',
                  icon: const Icon(Icons.add_reaction_outlined),
                  onPressed: () => setState(() => _more = true),
                ),
              ],
            ),
    ),
  );

  Widget _actions(ColorScheme scheme) => Material(
    elevation: 6,
    color: scheme.surfaceContainer,
    surfaceTintColor: Colors.transparent,
    borderRadius: BorderRadius.circular(16),
    clipBehavior: Clip.antiAlias,
    child: IntrinsicWidth(
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 200),
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (id, icon, label) in widget.actions)
                InkWell(
                  onTap: () => widget.onDone(id),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Icon(icon, size: 22, color: scheme.onSurfaceVariant),
                        const SizedBox(width: 14),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodyLarge,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

enum _MenuPart { reactions, actions }

/// Dims everything but the message the menu is about
class _Spotlight extends CustomPainter {
  const _Spotlight(this.hole, this.color);

  final Rect hole;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
    Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(RRect.fromRectAndRadius(hole, const Radius.circular(20))),
    Paint()..color = color,
  );

  @override
  bool shouldRepaint(_Spotlight old) => old.hole != hole || old.color != color;
}

/// Puts the two parts of the menu around the message: reactions above it and
/// actions below when both fit, otherwise both on the side that has room,
/// reactions nearest. Over the message only when it leaves no room at all.
class _MenuPlace extends MultiChildLayoutDelegate {
  _MenuPlace({required this.anchor, required this.safe, required this.right});

  final Rect anchor;

  /// What the system bars and the keyboard take
  final EdgeInsets safe;

  /// Whether the menu lines up with the message's right edge: our own
  final bool right;

  @override
  void performLayout(Size size) {
    const gap = 8.0;
    const edge = 8.0;
    final top = safe.top + edge;
    final bottom = math.max(top, size.height - safe.bottom - edge);
    final width = math.max(0.0, size.width - 2 * edge);
    var bar = Size.zero;
    if (hasChild(_MenuPart.reactions)) {
      bar = layoutChild(
        _MenuPart.reactions,
        BoxConstraints.loose(Size(width, (bottom - top) / 2)),
      );
    }
    final between = bar.height > 0 ? gap : 0.0;
    final menu = layoutChild(
      _MenuPart.actions,
      BoxConstraints.loose(
        Size(width, math.max(0.0, bottom - top - bar.height - between)),
      ),
    );
    final both = bar.height + between + menu.height;
    final above = anchor.top - top;
    final below = bottom - anchor.bottom;
    final double barY;
    final double menuY;
    if (bar.height + gap <= above && menu.height + gap <= below) {
      barY = anchor.top - gap - bar.height;
      menuY = anchor.bottom + gap;
    } else if (both + gap <= below) {
      barY = anchor.bottom + gap;
      menuY = barY + bar.height + between;
    } else if (both + gap <= above) {
      barY = anchor.top - gap - bar.height;
      menuY = barY - between - menu.height;
    } else {
      barY = below >= above ? bottom - both : top;
      menuY = barY + bar.height + between;
    }
    double x(Size s) => (right ? anchor.right - s.width : anchor.left).clamp(
      edge,
      math.max(edge, size.width - edge - s.width),
    );
    if (hasChild(_MenuPart.reactions)) {
      positionChild(_MenuPart.reactions, Offset(x(bar), barY));
    }
    positionChild(_MenuPart.actions, Offset(x(menu), menuY));
  }

  @override
  bool shouldRelayout(_MenuPlace old) =>
      old.anchor != anchor || old.safe != safe || old.right != right;
}

Future<void> _messageDetails(
  BuildContext context,
  ChatEngine engine,
  Conversation conv,
  ChatMessage m,
) {
  final rows = <(String, String)>[
    (
      m.mine ? 'Sent' : 'Sent by ${_author(conv, false, m.from)}',
      _exactWhen(context, m.ts),
    ),
    ('Number in the conversation', '#${m.seq}'),
    if (m.mine)
      (
        'Status',
        m.extra == 'failed'
            ? 'Not sent'
            : conv.reached(m)
            ? 'Read by their app'
            : m.stored
            ? 'Stored on the network, waiting for them'
            : 'Being sent',
      ),
    if (m.info.isNotEmpty) ('How it travelled', m.info),
    if (m.myReaction != null || m.reactions.isNotEmpty)
      (
        'Reactions',
        [
          if (m.myReaction case final mine?) '$mine You',
          for (final MapEntry(key: who, value: emoji) in m.reactions.entries)
            '$emoji ${who.isEmpty ? conv.name : memberLabel(who)}',
        ].join('\n'),
      ),
    ('Encryption', messageProtection(conv)),
    if (!conv.isGroup)
      (
        'Extra encryption',
        switch (m.extra) {
          'psk' || 'mlkem' || 'pgp' => _extraName(m.extra),
          'missing' => 'None, although it was expected',
          'failed' => 'Failed',
          'notset' => 'Used by the sender, not set up on this phone',
          _ => 'None',
        },
      ),
    if (m.media != null) ...[
      (
        m.isVoice
            ? 'Voice message'
            : m.isFile
            ? 'File'
            : 'Picture',
        '${m.isFile ? '${m.fileName}, ' : ''}${_size(m.mediaSize)}',
      ),
      (
        'Held',
        m.overVeilid
            ? 'On the Veilid network, encrypted with its own key'
            : m.overRelay
            ? 'By your private relay, encrypted with its own key'
            : 'By ${m.mediaHost}, encrypted with its own key',
      ),
    ],
  ];
  final text = Theme.of(context).textTheme;
  final faint = Theme.of(context).colorScheme.onSurfaceVariant;
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Message details'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (label, value) in rows) ...[
              Text(label, style: text.labelMedium?.copyWith(color: faint)),
              Text(value, style: text.bodyMedium),
              const SizedBox(height: 12),
            ],
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    ),
  );
}

/// Everything about one contact or one group: who they are, how the
/// conversation is protected, and what can be done with it. Pops with true
/// when the conversation was deleted.
class DetailsPage extends StatefulWidget {
  const DetailsPage({required this.engine, required this.conv, super.key});

  final ChatEngine engine;
  final Conversation conv;

  @override
  State<DetailsPage> createState() => _DetailsPageState();
}

class _DetailsPageState extends State<DetailsPage> {
  ChatEngine get engine => widget.engine;
  Conversation get conv => widget.conv;

  static const _pad = EdgeInsets.symmetric(horizontal: 20);

  void _copy(String value, String what) {
    unawaited(Clipboard.setData(ClipboardData(text: value)));
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$what copied')));
  }

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 24, 20, 8),
    child: Text(
      title,
      style: Theme.of(context).textTheme.labelLarge?.copyWith(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    ),
  );

  Widget _row(IconData icon, String label, String value, {bool mono = false}) =>
      ListTile(
        contentPadding: _pad,
        leading: Icon(icon),
        title: Text(label),
        subtitle: Text(
          value,
          style: mono
              ? const TextStyle(fontFamily: 'monospace', fontSize: 12.5)
              : null,
        ),
      );

  /// A key or an identifier: shown whole, copied on tap
  Widget _key(String label, String value) => ListTile(
    contentPadding: _pad,
    leading: const Icon(Icons.fingerprint),
    title: Text(label),
    subtitle: Text(
      value,
      style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
    ),
    trailing: const Icon(Icons.copy_outlined, size: 18),
    onTap: () => _copy(value, label),
  );

  /// The public part of a record key: without the key that decrypts it
  String _public(String record) => record.split(':').take(2).join(':');

  Future<void> _inviteAgain(String id, String name) async {
    final contact = engine.conversations.where((c) => c.id == id).firstOrNull;
    try {
      if (contact == null) {
        throw const FormatException('That contact was deleted');
      }
      await engine.inviteToGroup(conv, contact);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Invitation sent again to $name')),
        );
      }
    } on Object catch (e) {
      if (mounted) _showError(context, e);
    }
  }

  Future<void> _addMembers() async {
    final group = conv.group!;
    final names = group.members.values.map((m) => m.name).toSet();
    final contacts = engine.conversations
        .where(
          (c) =>
              !c.isGroup &&
              c.ready &&
              !group.invited.containsKey(c.id) &&
              !names.contains(c.name),
        )
        .toList();
    if (contacts.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('All your contacts are already in this group'),
        ),
      );
      return;
    }
    final result = await _showFormSheet<(String, List<Conversation>)>(
      context,
      _GroupSheet(
        contacts: contacts,
        title: 'Add members',
        hint: 'They join the next time they are connected.',
        action: 'Invite',
        askName: false,
      ),
    );
    if (result == null || !mounted) return;
    try {
      for (final c in result.$2) {
        await engine.inviteToGroup(conv, c);
      }
    } on Object catch (e) {
      if (mounted) _showError(context, e);
    }
  }

  List<Widget> _contact() {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final code = conv.safetyCode;
    final sent = conv.messages.where((m) => m.mine).length;
    final own = KeyPair.fromString(conv.identity).key.toString();
    void openRelay() => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RelayPage(engine: engine, conv: conv),
      ),
    );
    return [
      _section('Safety code'),
      Padding(
        padding: _pad,
        child: Card.filled(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Text(
                  // Eight groups, four to a line
                  code?.replaceFirstMapped(
                        RegExp(r'^((?:\S+ ){3}\S+) '),
                        (m) => '${m[1]}\n',
                      ) ??
                      'Available once ${conv.name} has accepted',
                  textAlign: TextAlign.center,
                  style: code == null
                      ? text.bodyMedium
                      : text.titleMedium?.copyWith(
                          fontFamily: 'monospace',
                          letterSpacing: 1,
                        ),
                ),
                if (code != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Compare this with the code ${conv.name} sees, in person '
                    'or on a call. If they match, nobody is sitting between '
                    'you.',
                    textAlign: TextAlign.center,
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      _section('Conversation'),
      if (conv.peerName != null && conv.peerName != conv.name)
        ListTile(
          contentPadding: _pad,
          leading: const Icon(Icons.badge_outlined),
          title: const Text('The name they use'),
          subtitle: Text(conv.peerName!),
          trailing: TextButton(
            onPressed: () async {
              try {
                await engine.renameContact(conv, conv.peerName!);
              } on Object catch (e) {
                if (mounted) _showError(context, e);
              }
            },
            child: const Text('Use it'),
          ),
        ),
      _row(
        Icons.event_outlined,
        'Added',
        conv.created == null
            ? 'Before this was recorded'
            : _exactWhen(context, conv.created!),
      ),
      _row(
        Icons.forum_outlined,
        'Messages on this phone',
        '$sent sent, ${conv.messages.length - sent} received',
      ),
      if (conv.invite != null && !conv.peerJoined)
        ListTile(
          contentPadding: _pad,
          leading: const Icon(Icons.qr_code_2),
          title: const Text('Show invite'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => InvitePage(engine: engine, conversation: conv),
            ),
          ),
        ),
      _section('Encryption'),
      _row(
        Icons.lock_outline,
        'End-to-end encryption',
        'A new key for every message (X25519, ML-KEM-768), '
            'XChaCha20-Poly1305, Ed25519 signatures',
      ),
      ListTile(
        contentPadding: _pad,
        leading: Icon(
          conv.extraKind == null
              ? Icons.enhanced_encryption_outlined
              : Icons.enhanced_encryption,
          color: conv.extraKind == null
              ? null
              : engine.extraReady(conv)
              ? _green
              : scheme.error,
        ),
        title: const Text('Extra encryption'),
        subtitle: Text(
          conv.extraKind == null
              ? 'Off'
              : '${_extraName(conv.extraKind)}'
                    '${engine.extraReady(conv) ? '' : ' · not fully set up'}',
        ),
        trailing: const Icon(Icons.chevron_right),
        enabled: conv.ready,
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ExtraPage(engine: engine, conv: conv),
          ),
        ),
      ),
      ListTile(
        contentPadding: _pad,
        leading: Icon(
          Icons.dns_outlined,
          color: conv.relayState == 'asked' ? scheme.primary : null,
        ),
        title: const Text('Relay'),
        subtitle: Text(switch (conv.relayState) {
          'on' =>
            engine.hasHomeRelay && conv.relayUrl == engine.homeRelayUrl
                ? 'In use: your relay'
                : 'In use: ${conv.relayHost}',
          'offered' => 'Offered, waiting for ${conv.name}',
          // An offer is answered on the relay's own page, where the
          // address stands whole. Here: how it is reached, its name and
          // port, and who would be seen by it.
          'asked' =>
            '${conv.name} offers '
                '${shortOnion(relayOrigin(conv.relayUrl) ?? showHidden(conv.relayUrl ?? ''))}'
                '${relayUnprotected(conv.relayUrl) ? ', which is not HTTPS' : ''}. '
                '${engine.overTor(conv.relayUrl)
                    ? 'This phone would reach it through Tor.'
                    : engine.hasHomeRelay
                    ? 'That server would see your relay’s network address.'
                    : 'That server would see this phone’s network address.'}',
          _ => 'None: pictures and files go over Veilid, and no calls',
        }),
        trailing: conv.relayState == 'asked'
            ? FilledButton.tonal(
                onPressed: openRelay,
                child: const Text('Answer'),
              )
            : const Icon(Icons.chevron_right),
        enabled: conv.ready,
        onTap: openRelay,
      ),
      _key('Your public key in this conversation', own),
      if (conv.peerIdentity != null)
        _key('${conv.name}’s public key', conv.peerIdentity!),
      _key('Conversation record', _public(conv.record)),
    ];
  }

  /// What we may do about a member; null if nothing
  Widget? _memberMenu(GroupMember m) {
    final group = conv.group!;
    final appoint =
        group.isCreator && !group.closed && !m.left && m.public != null;
    final remove = engine.canRemove(conv, m);
    if (!appoint && !remove) return null;
    final admin = group.roster!.isAdmin(m.tag);
    return PopupMenuButton<VoidCallback>(
      tooltip: 'Options for ${m.name}',
      onSelected: (run) => run(),
      itemBuilder: (_) => [
        if (appoint)
          PopupMenuItem(
            value: () => _setAdmin(m, admin: !admin),
            child: Text(admin ? 'No longer an admin' : 'Make an admin'),
          ),
        if (remove)
          PopupMenuItem(
            value: () => _removeMember(m),
            child: const Text('Remove from the group'),
          ),
      ],
    );
  }

  Future<void> _setAdmin(GroupMember m, {required bool admin}) async {
    if (admin) {
      final sure = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Make ${m.name} an admin?'),
          content: Text(
            '${m.name} can then invite people and remove members, also while '
            'you are not connected. Whoever they invite reads everything '
            'written from then on.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Make an admin'),
            ),
          ],
        ),
      );
      if (!(sure ?? false)) return;
    }
    unawaited(engine.setAdmin(conv, m, admin: admin));
  }

  Future<void> _removeMember(GroupMember m) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${m.name}?'),
        content: Text(
          '${m.name} keeps what they already received. The group then moves '
          'to new keys that ${m.name} is not given, so they can read nothing '
          'that follows. Each member follows the next time they are '
          'connected; until then, their messages can still be read by '
          '${m.name}.',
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
    if (!(sure ?? false)) return;
    if (engine.link != Link.online) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Connect first to remove a member')),
        );
      }
      return;
    }
    unawaited(engine.removeMember(conv, m.head));
  }

  List<Widget> _group() {
    final group = conv.group!;
    final isAdmin = group.isAdmin && !group.closed;
    final roster = group.roster;
    String? role(GroupMember m) => m.left
        ? 'Left the group'
        : group.createdBy(m)
        ? 'Created the group'
        : roster != null && roster.isAdmin(m.tag)
        ? 'Admin'
        : null;
    final sent = conv.messages.where((m) => m.mine).length;
    return [
      _section('Members'),
      ListTile(
        contentPadding: _pad,
        leading: const CircleAvatar(
          radius: 18,
          child: Icon(Icons.person, size: 20),
        ),
        title: const Text('You'),
        subtitle: group.isCreator
            ? const Text('Created the group')
            : isAdmin
            ? const Text('Admin')
            : null,
      ),
      for (final m in group.members.values)
        ListTile(
          contentPadding: _pad,
          leading: _MemberAvatar(engine, conv, m.name, member: m),
          title: Text(memberLabel(m.name)),
          subtitle: switch (role(m)) {
            final text? => Text(text),
            null => null,
          },
          trailing: _memberMenu(m),
        ),
      for (final e in group.invited.entries)
        ListTile(
          contentPadding: _pad,
          leading: const CircleAvatar(
            radius: 18,
            child: Icon(Icons.schedule, size: 20),
          ),
          title: Text(e.value),
          subtitle: const Text('Invited, not joined yet'),
          trailing: TextButton(
            onPressed: () => _inviteAgain(e.key, e.value),
            child: const Text('Send again'),
          ),
        ),
      if (isAdmin)
        ListTile(
          contentPadding: _pad,
          leading: const Icon(Icons.person_add_alt_1_outlined),
          title: const Text('Add members'),
          onTap: _addMembers,
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
        child: Text(
          isAdmin
              ? 'The members see those you invited under the names you '
                    'have for them as contacts. Admins can invite and '
                    'remove members; only the creator can appoint admins.'
              : 'The names of the members are given by whoever invited '
                    'them, and nothing checks them. Only a member shown '
                    'with a contact’s picture or colours is known to be '
                    'that contact; a name alone does not make someone the '
                    'person you know by it.',
          key: const ValueKey('member-names'),
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ),
      _section('Group'),
      _row(
        Icons.event_outlined,
        isAdmin ? 'Created' : 'Joined',
        conv.created == null
            ? 'Before this was recorded'
            : _exactWhen(context, conv.created!),
      ),
      _row(
        Icons.forum_outlined,
        'Messages on this phone',
        '$sent sent, ${conv.messages.length - sent} received',
      ),
      _section('Encryption'),
      if (!conv.outdated)
        _row(
          Icons.lock_outline,
          'A new key for every message',
          'Only the members can read messages, pictures, files and each '
              'other’s names; a relay cannot. Whoever joins later cannot '
              'read what was said before. When someone leaves or is '
              'removed, each member goes on in a new record with new '
              'keys, the next time they are connected. '
              'Messages are not signed one by one, and extra encryption '
              'does not apply.',
        )
      else
        _row(
          Icons.lock_open_outlined,
          'From an earlier version',
          'What was said is kept. Nothing more is sent or received here: '
              'somebody has to make the group again.',
        ),
      _key('Your record in this group', _public(conv.record)),
      for (final m in group.members.values)
        _key('${memberLabel(m.name)}’s record', _public(m.head)),
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final text = Theme.of(context).textTheme;
      final scheme = Theme.of(context).colorScheme;
      final (presence, online) = _presenceOf(engine, conv);
      return Scaffold(
        appBar: AppBar(
          title: Text(conv.isGroup ? 'Group details' : 'Contact details'),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 32),
            children: [
              const SizedBox(height: 16),
              Center(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Hero(
                      tag: 'avatar-${conv.id}',
                      // While it flies between the pages it has no page under it: the
                      // Material keeps the letter's text style (without one it is drawn
                      // underlined in yellow), and the FittedBox makes the letter grow
                      // with the circle
                      child: FittedBox(
                        child: Material(
                          type: MaterialType.transparency,
                          child: _Avatar(conv, radius: 52),
                        ),
                      ),
                    ),
                    Positioned(
                      right: -6,
                      bottom: -6,
                      child: IconButton.filledTonal(
                        tooltip: 'Change picture',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.photo_camera_outlined, size: 18),
                        onPressed: () => _changePicture(context, engine, conv),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  // Balances the button, so that the name stays centred
                  const SizedBox(width: 36),
                  Flexible(
                    child: Text(
                      conv.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: text.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: IconButton(
                      tooltip: 'Rename',
                      padding: EdgeInsets.zero,
                      iconSize: 18,
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () => _rename(context, engine, conv),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                presence,
                textAlign: TextAlign.center,
                style: text.bodyMedium?.copyWith(
                  color: online ? _green : scheme.onSurfaceVariant,
                ),
              ),
              ...(conv.isGroup ? _group() : _contact()),
              const SizedBox(height: 16),
              const Divider(),
              ListTile(
                contentPadding: _pad,
                leading: Icon(
                  conv.archived
                      ? Icons.unarchive_outlined
                      : Icons.archive_outlined,
                ),
                title: Text(conv.archived ? 'Unarchive' : 'Archive'),
                onTap: () => engine.setArchived(conv, !conv.archived),
              ),
              ListTile(
                contentPadding: _pad,
                leading: Icon(Icons.delete_outline, color: scheme.error),
                title: Text(
                  conv.isGroup ? 'Delete group' : 'Delete contact',
                  style: TextStyle(color: scheme.error),
                ),
                onTap: () async {
                  final navigator = Navigator.of(context);
                  if (await _delete(context, engine, conv)) {
                    navigator.pop(true);
                  }
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// A widget that slides and fades in once, when it is new
class _Appear extends StatefulWidget {
  const _Appear({
    required this.fresh,
    required this.fromRight,
    required this.child,
    super.key,
  });

  /// Whether to animate at all: only what has just arrived
  final bool fresh;
  final bool fromRight;
  final Widget child;

  @override
  State<_Appear> createState() => _AppearState();
}

class _AppearState extends State<_Appear> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
    value: widget.fresh ? 0 : 1,
  );
  late final Animation<double> _curve = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );

  @override
  void initState() {
    super.initState();
    if (widget.fresh) unawaited(_controller.forward());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _curve,
    child: SlideTransition(
      position: Tween<Offset>(
        begin: Offset(widget.fromRight ? 0.08 : -0.08, 0.25),
        end: Offset.zero,
      ).animate(_curve),
      child: widget.child,
    ),
  );
}

/// Our own picture, or a plain mark when we have none
class _OwnAvatar extends StatelessWidget {
  const _OwnAvatar(this.engine, {required this.radius});

  final ChatEngine engine;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final picture = engine.myAvatarFile;
    final name = engine.myName.trim();
    return CircleAvatar(
      radius: radius,
      backgroundColor: scheme.primary,
      foregroundImage: picture != null && File(picture).existsSync()
          ? ResizeImage(FileImage(File(picture)), width: 256)
          : null,
      child: name.isEmpty
          ? Icon(Icons.person, color: scheme.onPrimary, size: radius)
          : Text(
              name.characters.first.toUpperCase(),
              style: TextStyle(
                color: scheme.onPrimary,
                fontSize: radius * 0.85,
                fontWeight: FontWeight.w500,
              ),
            ),
    );
  }
}

/// Our own name and picture, which our contacts are sent
class ProfilePage extends StatefulWidget {
  const ProfilePage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  ChatEngine get engine => widget.engine;
  late final _name = TextEditingController(text: engine.myName);
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _say(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Future<void> _pick() async {
    final XFile? picked;
    try {
      // As the gallery has it; what contacts receive is made from it below
      picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    } on PlatformException {
      return;
    }
    if (picked == null) return;
    if (mounted) setState(() => _busy = true);
    String? error;
    try {
      // Small: it is shown small, and every contact fetches it. And only
      // its pixels: not where or with what the photo was taken
      final clean = await cleanPicture(picked.path, side: avatarSide);
      // Choosing took the app off the screen, which may have disconnected it
      for (var i = 0; i < 100 && engine.link != Link.online; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      error = await engine.setMyPicture(clean);
      discardClean(clean);
    } on FormatException catch (e) {
      error = e.message;
    } finally {
      unawaited(discardPicked(picked.path));
    }
    if (!mounted) return;
    setState(() => _busy = false);
    _say(error ?? 'Picture changed. Your contacts receive it shortly.');
  }

  Future<void> _remove() async {
    await engine.setMyPicture(null);
    _say('Picture removed');
  }

  Future<void> _saveName() async {
    FocusScope.of(context).unfocus();
    await engine.setMyName(_name.text);
    _say('Name saved');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: engine,
    builder: (context, _) {
      final text = Theme.of(context).textTheme;
      final scheme = Theme.of(context).colorScheme;
      final changed = _name.text.trim() != engine.myName;
      return Scaffold(
        appBar: AppBar(title: const Text('Your profile')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
            children: [
              Center(
                child: Stack(
                  children: [
                    _OwnAvatar(engine, radius: 56),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: IconButton.filled(
                        tooltip: 'Change picture',
                        icon: const Icon(Icons.photo_camera_outlined, size: 20),
                        onPressed: _busy ? null : _pick,
                      ),
                    ),
                  ],
                ),
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 200),
                child: _busy
                    ? const Padding(
                        padding: EdgeInsets.only(top: 16),
                        child: LinearProgressIndicator(),
                      )
                    : const SizedBox(width: double.infinity),
              ),
              if (engine.myAvatarFile != null && !_busy)
                Center(
                  child: TextButton(
                    onPressed: _remove,
                    child: const Text('Remove picture'),
                  ),
                ),
              const SizedBox(height: 20),
              TextField(
                controller: _name,
                maxLength: 60,
                textCapitalization: TextCapitalization.words,
                decoration: _fieldDecoration(context, 'Your name'),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _saveName(),
              ),
              const SizedBox(height: 8),
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                onPressed: changed ? _saveName : null,
                child: const Text('Save name'),
              ),
              const SizedBox(height: 24),
              Text(
                'Your name and picture are sent to each of your contacts '
                'inside your encrypted conversations, and to nobody else. '
                'Contacts keep the name they gave you unless they choose '
                'yours. Group members see you under the name whoever invited '
                'you uses for you, and in a group you create, under your own '
                'name.',
                style: text.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

// --------------------------------------------------------------------- calls

/// The screen of a call: ringing either way, connecting, or in progress.
/// It closes by itself when the call is over.
class CallPage extends StatefulWidget {
  const CallPage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<CallPage> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  ChatEngine get engine => widget.engine;
  late final Conversation _conv = engine.call!.conv;
  String? _problem;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    engine.addListener(_changed);
  }

  @override
  void dispose() {
    engine.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (engine.call == null) {
      // Once: the engine reports again after the call, and a second pop
      // would close the page underneath
      if (!_closed) {
        _closed = true;
        Navigator.of(context).pop();
      }
    } else {
      setState(() {});
    }
  }

  /// Leaves the page and keeps the call; a bar at the top leads back
  void _leave() {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop();
  }

  Future<void> _answer() async {
    final problem = await engine.answerCall();
    if (problem != null && mounted) {
      setState(() => _problem = problem);
    }
  }

  String _status(Call call) => switch (call.phase) {
    CallPhase.outgoing => 'Ringing…',
    CallPhase.incoming => 'Incoming call',
    CallPhase.connecting => 'Connecting…',
    CallPhase.active =>
      call.weak
          ? 'Reconnecting…'
          : callClock(DateTime.now().difference(call.answered!)),
  };

  @override
  Widget build(BuildContext context) {
    final call = engine.call;
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final incoming = call?.phase == CallPhase.incoming;
    final active = call?.phase == CallPhase.active;
    final muted = call?.muted ?? false;
    return PopScope(
      // Going back leaves the page, not the call: that ends with its buttons
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _closed = true;
      },
      child: Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 40),
            child: Column(
              children: [
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Transform.translate(
                    offset: const Offset(-12, 0),
                    child: IconButton(
                      tooltip: 'Back to conversations',
                      icon: const Icon(Icons.keyboard_arrow_down, size: 30),
                      onPressed: call == null ? null : _leave,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                _Avatar(_conv, radius: 64),
                const SizedBox(height: 24),
                Text(
                  _conv.name,
                  style: text.headlineMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  call == null ? 'Call ended' : _status(call),
                  style: text.titleMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.lock_outline, size: 16, color: scheme.outline),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        'Encrypted end to end · through ${_conv.relayHost}',
                        style: text.bodySmall?.copyWith(color: scheme.outline),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ),
                if (_problem != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    _problem!,
                    style: text.bodyMedium?.copyWith(color: scheme.error),
                    textAlign: TextAlign.center,
                  ),
                ],
                const Spacer(),
                if (incoming)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _CallButton(
                        label: 'Decline',
                        icon: Icons.call_end,
                        background: _red,
                        foreground: Colors.white,
                        onPressed: engine.declineCall,
                      ),
                      _CallButton(
                        label: 'Answer',
                        icon: Icons.call,
                        background: _green,
                        foreground: Colors.white,
                        onPressed: _answer,
                      ),
                    ],
                  )
                else
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _CallButton(
                        label: muted ? 'Unmute' : 'Mute',
                        icon: muted ? Icons.mic_off : Icons.mic,
                        selected: muted,
                        onPressed: active
                            ? () => engine.setCallMuted(!muted)
                            : null,
                      ),
                      _CallButton(
                        label: 'Hang up',
                        icon: Icons.call_end,
                        background: _red,
                        foreground: Colors.white,
                        onPressed: engine.hangUp,
                      ),
                      _CallButton(
                        label: 'Speaker',
                        icon: Icons.volume_up,
                        selected: call?.speaker ?? false,
                        onPressed: active
                            ? () => engine.setCallSpeaker(!call!.speaker)
                            : null,
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A strip above every page while a call goes on and its page is not open
class _CallBar extends StatefulWidget {
  const _CallBar({required this.call, required this.onTap});

  final Call call;
  final VoidCallback onTap;

  @override
  State<_CallBar> createState() => _CallBarState();
}

class _CallBarState extends State<_CallBar> {
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final name = call.conv.name;
    final label = switch (call.phase) {
      CallPhase.outgoing => 'Calling $name…',
      CallPhase.incoming => 'Incoming call from $name',
      CallPhase.connecting => 'Connecting to $name…',
      CallPhase.active =>
        '$name · ${call.weak ? 'reconnecting…' : callClock(DateTime.now().difference(call.answered!))}',
    };
    final style = Theme.of(context).textTheme.labelLarge?.copyWith(
      color: Colors.white,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Semantics(
      container: true,
      button: true,
      label: 'Return to call',
      child: Material(
        color: _green,
        child: InkWell(
          onTap: widget.onTap,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              MediaQuery.paddingOf(context).top + 6,
              16,
              8,
            ),
            child: Row(
              children: [
                const Icon(Icons.call, size: 18, color: Colors.white),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
                ExcludeSemantics(child: Text('Return to call', style: style)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CallButton extends StatelessWidget {
  const _CallButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.background,
    this.foreground,
    this.selected = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final Color? background;
  final Color? foreground;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final back =
        background ??
        (selected ? scheme.primary : scheme.surfaceContainerHighest);
    final front =
        foreground ?? (selected ? scheme.onPrimary : scheme.onSurface);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton.filled(
          tooltip: label,
          onPressed: onPressed,
          icon: Icon(icon, size: 30),
          style: IconButton.styleFrom(
            backgroundColor: back,
            foregroundColor: front,
            fixedSize: const Size(68, 68),
          ),
        ),
        const SizedBox(height: 8),
        ExcludeSemantics(
          child: Text(label, style: Theme.of(context).textTheme.labelMedium),
        ),
      ],
    );
  }
}
