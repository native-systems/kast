import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_engine.dart';
import 'usage.dart';

/// Settings → Data usage: what Kast has sent and received, by day
class UsagePage extends StatefulWidget {
  const UsagePage({required this.engine, super.key});

  final ChatEngine engine;

  @override
  State<UsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends State<UsagePage> {
  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    await widget.engine.sampleUsage();
    if (mounted) setState(() {});
  }

  Future<void> _reset() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset the count?'),
        content: const Text(
          'The totals on this page start again from zero. Nothing else '
          'changes.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (ok ?? false) {
      await widget.engine.resetUsage();
      if (mounted) setState(() {});
    }
  }

  /// "Received 1.2 MB · sent 300 kB", then what part was metered or relayed
  String _split(UsageDay d) {
    final lines = [
      'Received ${usageBytes(d.received)} · sent ${usageBytes(d.sent)}',
      if (d.metered > 0) '${usageBytes(d.metered)} on metered networks',
      if (d.relay > 0) '${usageBytes(d.relay)} while using your relay',
    ];
    return lines.join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final usage = widget.engine.usage;
    final now = DateTime.now();
    final today = usage.last(1, now);
    final week = usage.daily(7, now);
    final most = week.fold<int>(1, (m, d) => d.$2.total > m ? d.$2.total : m);
    final since = usage.since;

    Widget period(String title, UsageDay d) => ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 24),
      title: Text(title),
      subtitle: Text(_split(d)),
      trailing: Text(
        usageBytes(d.total),
        style: theme.textTheme.titleMedium?.copyWith(
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );

    return Scaffold(
      appBar: AppBar(title: const Text('Data usage')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 24),
          children: [
            Container(
              margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Today',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    usageBytes(today.total),
                    style: theme.textTheme.displaySmall?.copyWith(
                      color: scheme.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _split(today),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSecondaryContainer,
                    ),
                  ),
                ],
              ),
            ),
            period('Last 7 days', usage.last(7, now)),
            period('Last 30 days', usage.last(30, now)),
            period('Last ${Usage.keepDays} days', usage.all),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
              child: Text('Day by day', style: theme.textTheme.titleSmall),
            ),
            for (final (day, d) in week.reversed)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 6,
                ),
                child: Semantics(
                  label:
                      '${_weekdays[day.weekday - 1]} ${day.day}: '
                      '${usageBytes(d.total)}',
                  excludeSemantics: true,
                  child: Row(
                    children: [
                      SizedBox(
                        width: 64,
                        child: Text(
                          '${_weekdays[day.weekday - 1]} ${day.day}',
                          style: theme.textTheme.bodyMedium,
                        ),
                      ),
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: d.total / most,
                            minHeight: 8,
                            backgroundColor: scheme.surfaceContainerHighest,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 84,
                        child: Text(
                          usageBytes(d.total),
                          textAlign: TextAlign.end,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
              child: Text(
                'This is what Android counts for Kast: everything the app '
                'sends and receives, pictures and calls included, on Wi-Fi '
                'and on mobile data.'
                '${since == null ? '' : ' Counted since $since.'} '
                'The count stays on this phone.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextButton.icon(
                  onPressed: _reset,
                  icon: const Icon(Icons.restart_alt),
                  label: const Text('Reset the count'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
