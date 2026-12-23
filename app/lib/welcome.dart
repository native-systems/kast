import 'package:flutter/material.dart';

import 'backup_page.dart';
import 'chat_engine.dart';
import 'logo.dart';

/// The first thing a new user sees: a few words, then one idea per page for
/// whoever swipes on.
class WelcomePage extends StatefulWidget {
  const WelcomePage({required this.engine, super.key});

  final ChatEngine engine;

  /// While the page is being refined it is shown at every start of the app,
  /// not only the first. Set to false to show it once.
  static bool everyStart = true;

  @override
  State<WelcomePage> createState() => _WelcomePageState();
}

class _WelcomePageState extends State<WelcomePage>
    with SingleTickerProviderStateMixin {
  static const _blue = Color(0xFF4F7BE8);
  static const _coral = Color(0xFFF0825A);
  static const _gold = Color(0xFFF2B44C);

  /// How large the logo is on the first page
  static const _logoSize = 112.0;
  static const _rose = Color(0xFFE46A9B);
  static const _green = Color(0xFF2E9E5B);
  static const _amber = Color(0xFFD9822B);

  /// Each page: its tint, an icon, the words in the text colour, the words in
  /// the accent colour, and a sentence. The first has no icon or sentence.
  static const List<(Color, IconData?, String, String, String?)> _pages = [
    (_coral, null, 'Private\nmessages.', 'No accounts.\nNo servers.', null),
    (
      _blue,
      Icons.hub_outlined,
      'Straight',
      'between\nphones.',
      'Messages travel over Veilid, a network run by the people who use it. '
          'No company keeps them, and you need no phone number.',
    ),
    (
      _green,
      Icons.qr_code_2,
      'Add people',
      'with a code.',
      'Show someone a code to scan, or send it to them. A safety code lets '
          'the two of you be sure of each other.',
    ),
    (
      _rose,
      Icons.lock_outline,
      'Only the two',
      'of you can\nread.',
      'Messages, pictures, files and calls are encrypted end to end. A '
          'post-quantum layer can be added for any contact.',
    ),
    (
      _amber,
      Icons.schedule,
      'You decide',
      'when it\nconnects.',
      'Messages wait in the network while you are away. Kast connects only '
          'while it is open unless you choose otherwise, and a relay of your '
          'own can stay connected for your phone.',
    ),
  ];

  final _controller = PageController();
  late final AnimationController _nudge = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  /// Where the pages are, as a fraction: 1.5 is halfway from the second to
  /// the third
  double _at = 0;

  @override
  void initState() {
    super.initState();
    _controller.addListener(() {
      final page = _controller.page ?? 0;
      if (page != _at) setState(() => _at = page);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _nudge.dispose();
    super.dispose();
  }

  void _go(int page) => _controller.animateToPage(
    page,
    duration: const Duration(milliseconds: 350),
    curve: Curves.easeOutCubic,
  );

  /// The tint of the page in view, blended with the next while swiping
  Color get _tint {
    final i = _at.floor().clamp(0, _pages.length - 1);
    final j = (i + 1).clamp(0, _pages.length - 1);
    return Color.lerp(_pages[i].$1, _pages[j].$1, _at - i)!;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surface = scheme.surface;
    final tint = _tint;
    // Colours thinned with the background, so that they stay a tint
    Color soft(Color c, [double by = 0.72]) => Color.lerp(c, surface, by)!;
    final current = _at.round();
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
                colors: [
                  // Warm on every page, with a little of the page's own tint
                  soft(Color.lerp(_gold, tint, 0.25)!, 0.6),
                  soft(Color.lerp(_coral, tint, 0.35)!, 0.6),
                  soft(Color.lerp(_rose, tint, 0.25)!, 0.6),
                ],
              ),
            ),
          ),
          // …a faint picture of a network over it. It is wider than the
          // screen and slides from its left edge to its right over all the
          // pages, so it moves more slowly than the words in front of it…
          Opacity(
            opacity: 0.15,
            child: Image.asset(
              'assets/welcome/network.jpg',
              fit: BoxFit.cover,
              alignment: Alignment(
                (2 * _at / (_pages.length - 1) - 1).clamp(-1.0, 1.0),
                -1,
              ),
              excludeFromSemantics: true,
            ),
          ),
          // …both fading into the background all the way down
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [surface.withValues(alpha: 0), surface],
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Expanded(
                  child: PageView.builder(
                    controller: _controller,
                    itemCount: _pages.length,
                    itemBuilder: (context, i) => _page(context, i),
                  ),
                ),
                // The dots: where we are, and a way to jump
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < _pages.length; i++)
                      Semantics(
                        button: true,
                        selected: i == current,
                        label: 'Page ${i + 1} of ${_pages.length}',
                        child: InkResponse(
                          radius: 20,
                          onTap: () => _go(i),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 14,
                            ),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              width: i == current ? 22 : 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: i == current
                                    ? scheme.primary
                                    : scheme.outlineVariant,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(32, 6, 32, 0),
                  child: SizedBox(
                    width: double.infinity,
                    height: 54,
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

  Widget _page(BuildContext context, int i) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final (color, icon, dark, accent, text) = _pages[i];
    final big = theme.textTheme.displaySmall?.copyWith(
      fontSize: 42,
      height: 1.12,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.5,
    );
    // The words start at the same height on every page: the top is a share
    // of the space, with the logo or the icon above them
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        // The logo is taller than the icons: it starts higher, so that the
        // words stay where they are on the other pages
        padding: EdgeInsets.fromLTRB(
          32,
          icon == null
              ? (box.maxHeight * 0.2 - (_logoSize - 56)).clamp(0.0, 1e9)
              : box.maxHeight * 0.2,
          32,
          16,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (icon == null)
              // The first page: the logo alone, in the middle
              SizedBox(
                height: _logoSize,
                child: Center(
                  child: KastLogo(color: scheme.onSurface, size: _logoSize),
                ),
              )
            else
              SizedBox(
                height: 56,
                child: Align(
                  alignment: Alignment.bottomLeft,
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Icon(icon, size: 28, color: color),
                  ),
                ),
              ),
            const SizedBox(height: 20),
            Text(dark, style: big),
            Text(accent, style: big?.copyWith(color: scheme.primary)),
            const SizedBox(height: 20),
            if (text != null)
              Text(
                text,
                style: theme.textTheme.bodyLarge?.copyWith(
                  color: scheme.onSurfaceVariant,
                  height: 1.4,
                ),
              )
            else
              // On the first page: there is more to the right
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _go(1),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Swipe to see how',
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: scheme.primary,
                        ),
                      ),
                      const SizedBox(width: 6),
                      AnimatedBuilder(
                        animation: _nudge,
                        builder: (context, child) => Transform.translate(
                          offset: Offset(
                            10 * Curves.easeInOut.transform(_nudge.value),
                            0,
                          ),
                          child: child,
                        ),
                        child: Icon(
                          Icons.arrow_forward,
                          size: 18,
                          color: scheme.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
