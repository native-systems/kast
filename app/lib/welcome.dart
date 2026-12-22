import 'package:flutter/material.dart';

import 'backup_page.dart';
import 'chat_engine.dart';

/// The first thing a new user sees: a few words, and more for whoever asks.
class WelcomePage extends StatelessWidget {
  const WelcomePage({required this.engine, super.key});

  final ChatEngine engine;

  /// While the page is being refined it is shown at every start of the app,
  /// not only the first. Set to false to show it once.
  static bool everyStart = true;

  static const _blue = Color(0xFF4F7BE8);
  static const _violet = Color(0xFF8E63D9);
  static const _rose = Color(0xFFE46A9B);

  static const _points = [
    (
      Icons.hub_outlined,
      _blue,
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
          'them. A safety code lets the two of you be sure of each other.',
    ),
    (
      Icons.lock_outline,
      _violet,
      'Encrypted end to end',
      'Messages, pictures, files and calls with a contact can be read only '
          'by the two of you. A second layer, such as post-quantum keys, can '
          'be added for any contact.',
    ),
    (
      Icons.schedule,
      Color(0xFFD9822B),
      'You choose when it connects',
      'A message for someone who is away waits in the network. Staying '
          'connected uses data, so Kast connects only while it is open unless '
          'you choose otherwise. A small server of your own, a relay, can '
          'stay connected for your phone.',
    ),
  ];

  void _more(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) {
        final theme = Theme.of(context);
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Text(
                  'How Kast works',
                  style: theme.textTheme.titleLarge,
                ),
              ),
              for (final (icon, color, title, text) in _points)
                Padding(
                  padding: const EdgeInsets.only(bottom: 18),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: color.withValues(alpha: 0.14),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(icon, size: 22, color: color),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title, style: theme.textTheme.titleMedium),
                            const SizedBox(height: 2),
                            Text(
                              text,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surface = scheme.surface;
    // Colours thinned with the background, so that they stay a tint
    Color soft(Color c) => Color.lerp(c, surface, 0.72)!;
    final big = theme.textTheme.displaySmall?.copyWith(
      fontSize: 42,
      height: 1.12,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.5,
    );
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Colour across the top…
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.topRight,
                colors: [soft(_blue), soft(_violet), soft(_rose)],
              ),
            ),
          ),
          // …fading into the background on the way down
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const [0, 0.62],
                colors: [surface.withValues(alpha: 0), surface],
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Spacer(flex: 3),
                  Text(
                    'Kast',
                    style: theme.textTheme.titleLarge?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text('Private\nmessages.', style: big),
                  Text(
                    'No accounts.\nNo servers.',
                    style: big?.copyWith(color: scheme.primary),
                  ),
                  const SizedBox(height: 20),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    onPressed: () => _more(context),
                    icon: const Icon(Icons.arrow_forward, size: 18),
                    iconAlignment: IconAlignment.end,
                    label: const Text('How it works'),
                  ),
                  const Spacer(flex: 4),
                  SizedBox(
                    width: double.infinity,
                    height: 54,
                    child: FilledButton(
                      onPressed: engine.setWelcomed,
                      child: const Text('Get started'),
                    ),
                  ),
                  Center(
                    child: TextButton(
                      // A restored profile counts as welcomed
                      onPressed: () => restoreFlow(context, engine),
                      child: const Text('Restore from a backup'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
