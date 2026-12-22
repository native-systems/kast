// The screen where a private relay is proposed to a contact, answered, or
// stopped.

import 'package:flutter/material.dart';

import 'chat_engine.dart';

class RelayPage extends StatefulWidget {
  const RelayPage({required this.engine, required this.conv, super.key});

  final ChatEngine engine;
  final Conversation conv;

  @override
  State<RelayPage> createState() => _RelayPageState();
}

class _RelayPageState extends State<RelayPage> {
  final _address = TextEditingController();
  final _setupKey = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    _setupKey.dispose();
    super.dispose();
  }

  Future<void> _propose() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await widget.engine.proposeRelay(
      widget.conv,
      _address.text,
      setupKey: _setupKey.text,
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

  Future<void> _stop() async {
    final conv = widget.conv;
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          conv.relayOn ? 'Stop using this relay?' : 'Withdraw the proposal?',
        ),
        content: Text(
          conv.relayOn
              ? 'Pictures and files still held by the relay and not fetched '
                    'yet will be lost. New ones will go over Veilid, more '
                    'slowly.'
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
      return Scaffold(
        appBar: AppBar(title: const Text('Private relay')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          children: [
            Text(
              'Pictures and files are large for the Veilid network. A private '
              'relay is a small server that you or ${conv.name} run, or that '
              'one of you trusts. It holds what you send each other until it '
              'is fetched, which is much faster. It also carries voice calls '
              'between the two of you.\n\n'
              'Everything is encrypted on the phone first and the key travels '
              'in the conversation, so the relay cannot see what it holds or '
              'hear a call. It does see the network addresses of both phones, '
              'the sizes and the times, and when you are in a call. Only the '
              'two of you can use your channel on it.\n\n'
              'Messages themselves never go through the relay.',
              style: faint,
            ),
            const SizedBox(height: 20),
            if ((conv.relayUrl ?? '').startsWith('http://')) ...[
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
                title: 'In use: ${conv.relayHost}',
                body:
                    'Pictures, files and calls in this conversation go '
                    'through ${conv.relayUrl}. If it cannot be reached, '
                    'pictures and files go over Veilid instead, and calls '
                    'are not possible.',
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
                    'You proposed ${conv.relayUrl}. It will be used once '
                    '${conv.name} accepts.',
                actions: [
                  OutlinedButton(
                    onPressed: _stop,
                    child: const Text('Withdraw'),
                  ),
                ],
              ),
              'asked' => _Card(
                icon: Icons.help_outline,
                title: '${conv.name} proposes a relay',
                body:
                    '${conv.relayUrl}\n\nIf you accept, this phone will '
                    'contact that server for pictures, files and calls '
                    'in this conversation, which shows it your network '
                    'address. Accept only if you trust ${conv.name} with '
                    'that.',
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
              _ => Column(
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
                    onSubmitted: (_) => _propose(),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _setupKey,
                    enabled: !_busy,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: 'Setup key (if the relay asks for one)',
                    ),
                    onSubmitted: (_) => _propose(),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _busy ? null : _propose,
                    child: Text(
                      _busy
                          ? 'Contacting the relay…'
                          : 'Propose to ${conv.name}',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '${conv.name} will be asked to accept. The setup key stays '
                    'on this phone: it is not sent to them.',
                    style: text.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            },
          ],
        ),
      );
    },
  );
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
