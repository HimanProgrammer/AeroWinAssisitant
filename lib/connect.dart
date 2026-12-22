import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'calendar.dart';
import 'claude.dart';
import 'meeting.dart';
import 'phone.dart';

/// A service Aero can use with your own API key.
enum KeyService {
  claude(
    'Claude',
    'sk-ant-',
    'https://console.anthropic.com/settings/keys',
    'Create an API key in the Claude Console and paste it here. It is '
        'saved on this device only. Claude bills API use separately from a '
        'Claude subscription.',
  ),
  openAi(
    'OpenAI',
    'sk-',
    'https://platform.openai.com/api-keys',
    'Aero uses OpenAI to turn meeting recordings into text. Each recording '
        'you transcribe is uploaded to OpenAI, which bills your account. '
        'The key is saved on this device only.',
  ),
  calendar(
    'Google Calendar',
    GoogleCalendar.prefix,
    'https://calendar.google.com/calendar/u/0/r/settings',
    'On the left, click your calendar under "Settings for my calendars", '
        'then "Integrate calendar". Copy "Secret address in iCal format" '
        'and paste it here. Aero can read your events but never change '
        'them. Keep this address private: it is saved on this device only.',
    'Secret address',
    'Open Calendar settings',
  );

  const KeyService(this.label, this.prefix, this.url,
    this.about, [
    this.field = 'API key',
    this.open = 'Get a key',
  ]);
  final String field;
  final String open;
  final String label;
  final String prefix;
  final String url;
  final String about;

  Future<String?> check(String key) => switch (this) {
    claude => Claude(key).check(),
    openAi => OpenAi(key).check(),
    calendar => GoogleCalendar(key).check(),
  };
}

/// Paste an API key; it is only returned once the service accepts it.
/// Pops the key, '' to disconnect, or null when cancelled.
class ConnectClaudeDialog extends StatefulWidget {
  const ConnectClaudeDialog({
    super.key,
    required this.connected,
    this.service = KeyService.claude,
  });
  final bool connected;
  final KeyService service;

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
    final s = widget.service;
    if (!k.startsWith(s.prefix) ||
        (s == KeyService.openAi && k.startsWith('sk-ant-'))) {
      setState(
        () => _error = switch (s) {
          KeyService.claude => 'A Claude key starts with sk-ant-',
          KeyService.openAi =>
            'That is not an OpenAI key. They start with sk-',
          KeyService.calendar =>
            'The secret address starts with ${GoogleCalendar.prefix}',
        },
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final error = await s.check(k);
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
    title: Text(
      widget.connected
          ? '${widget.service.label} is connected'
          : 'Connect ${widget.service.label}',
    ),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(widget.service.about),
        TextButton.icon(
          onPressed: () async {
            final url = widget.service.url;
            if (!await Phone.openUrl(url)) {
              await Clipboard.setData(ClipboardData(text: url));
              if (mounted) setState(() => _error = 'Link copied: $url');
            }
          },
          icon: const Icon(Icons.open_in_new),
          label: Text(widget.service.open),
        ),
        TextField(
          controller: _key,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          onSubmitted: (_) => _connect(),
          decoration: InputDecoration(
            labelText: widget.service.field,
            hintText: '${widget.service.prefix}…',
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
