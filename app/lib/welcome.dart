import 'package:flutter/material.dart';

import 'backup_page.dart';
import 'chat_engine.dart';

/// Shown once, the first time the app is opened: a few words, and more about
/// each for whoever taps it.
class WelcomePage extends StatefulWidget {
  const WelcomePage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<WelcomePage> createState() => _WelcomePageState();
}

class _WelcomePageState extends State<WelcomePage> {
  static const _points = [
    (
      Icons.hub_outlined,
      Color(0xFF3F6FD8),
      'No accounts, no servers',
      'Messages travel over Veilid, a network run by the people who use it. '
          'No company keeps them or knows who you talk to, and you need no '
          'phone number.',
    ),
    (
      Icons.qr_code_2,
      Color(0xFF2E9E5B),
      'Contacts by invitation',
      'You add someone by showing them a code to scan, or by sending it to '
          'them. Each conversation has a safety code the two of you can '
          'compare to be sure of each other.',
    ),
    (
      Icons.lock_outline,
      Color(0xFF8A56C9),
      'Encrypted end to end',
      'Messages, pictures, files and calls with a contact can be read only '
          'by the two of you. A second layer, such as post-quantum keys, can '
          'be added for any contact.',
    ),
    (
      Icons.schedule,
      Color(0xFFD9822B),
      'You choose when it connects',
      'A message for someone who is away waits in the network until they '
          'are back. Staying on the network uses data, so Kast connects only '
          'while it is open unless you choose otherwise in Settings. A small '
          'server of your own, a relay, can stay connected for your phone.',
    ),
  ];

  /// The point whose explanation is shown, if any
  int? _open;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final top = MediaQuery.paddingOf(context).top;
    return Scaffold(
      body: Column(
        children: [
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                // Colour at the top, up under the status bar
                Container(
                  padding: EdgeInsets.fromLTRB(28, top + 44, 28, 36),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF3B4FB8),
                        Color(0xFF7A4FC4),
                        Color(0xFFC0568F),
                      ],
                    ),
                    borderRadius: BorderRadius.vertical(
                      bottom: Radius.circular(36),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 68,
                        height: 68,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(22),
                        ),
                        child: const Icon(
                          Icons.forum_rounded,
                          size: 34,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 28),
                      Text(
                        'Welcome to Kast',
                        style: theme.textTheme.headlineMedium?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Private messages, straight between phones.',
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: Colors.white.withValues(alpha: 0.86),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                for (final (i, (icon, color, title, text)) in _points.indexed)
                  _Point(
                    icon: icon,
                    color: color,
                    title: title,
                    text: text,
                    open: _open == i,
                    onTap: () => setState(() => _open = _open == i ? null : i),
                  ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 8, 28, 4),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: widget.engine.setWelcomed,
                      child: const Text('Get started'),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: TextButton(
                    // A restored profile counts as welcomed
                    onPressed: () => restoreFlow(context, widget.engine),
                    child: const Text('Restore from a backup'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Point extends StatelessWidget {
  const _Point({
    required this.icon,
    required this.color,
    required this.title,
    required this.text,
    required this.open,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String text;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(icon, size: 22, color: Colors.white),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(title, style: theme.textTheme.titleMedium),
                    ),
                    AnimatedRotation(
                      turns: open ? 0.5 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Icon(
                        Icons.expand_more,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  alignment: Alignment.topCenter,
                  child: open
                      ? Padding(
                          padding: const EdgeInsets.fromLTRB(54, 6, 8, 4),
                          child: Text(
                            text,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
