import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'claude.dart';
import 'phone.dart';

/// Paste a Claude API key; it is only returned once Anthropic accepts it.
/// Pops the key, '' to disconnect, or null when cancelled.
class ConnectClaudeDialog extends StatefulWidget {
  const ConnectClaudeDialog({super.key, required this.connected});
  final bool connected;

  @override
  State<ConnectClaudeDialog> createState() => _ConnectClaudeDialogState();
}

class _ConnectClaudeDialogState extends State<ConnectClaudeDialog> {
  final _key = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  Future<void> _connect() async {
    final k = _key.text.trim();
    if (!k.startsWith('sk-ant-')) {
      setState(() => _error = 'A Claude key starts with sk-ant-');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await Claude(k).check();
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context, k);
    } else {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.connected ? 'Claude is connected' : 'Connect Claude'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Create an API key in the Claude Console and paste it here. It is '
          'saved on this device only. Claude bills API use separately from a '
          'Claude subscription.',
        ),
        TextButton.icon(
          onPressed: () async {
            const url = 'https://console.anthropic.com/settings/keys';
            if (!await Phone.openUrl(url)) {
              await Clipboard.setData(const ClipboardData(text: url));
              if (mounted) setState(() => _error = 'Link copied: $url');
            }
          },
          icon: const Icon(Icons.open_in_new),
          label: const Text('Get a key'),
        ),
        TextField(
          controller: _key,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          onSubmitted: (_) => _connect(),
          decoration: InputDecoration(
            labelText: 'API key',
            hintText: 'sk-ant-…',
            errorText: _error,
            errorMaxLines: 3,
          ),
        ),
      ],
    ),
    actions: [
      if (widget.connected)
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, ''),
          child: const Text('Disconnect'),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _busy ? null : _connect,
        child: Text(_busy ? 'Checking…' : 'Connect'),
      ),
    ],
  );
}
