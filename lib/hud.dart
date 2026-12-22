import 'dart:math' as math;

import 'package:flutter/material.dart';

/// What the core is doing, so it can look alive.
enum CoreMode { idle, listening, thinking, speaking }

/// Full-screen, voice-first assistant screen for phones: a glowing animated
/// core you tap to talk, the live transcript, the reply, and quick actions.
class AssistantHud extends StatefulWidget {
  const AssistantHud({
    super.key,
    required this.mode,
    required this.heard,
    required this.reply,
    required this.openTasks,
    required this.claudeConnected,
    required this.isDefaultAssistant,
    required this.onMic,
    required this.onSend,
    required this.onOpenPanel,
    required this.onConnectClaude,
    required this.onSetDefault,
  });

  final CoreMode mode;
  final String heard;
  final String? reply;
  final int openTasks;
  final bool claudeConnected;
  final bool isDefaultAssistant;
  final VoidCallback onMic;
  final ValueChanged<String> onSend;
  final VoidCallback onOpenPanel;
  final VoidCallback onConnectClaude;
  final VoidCallback onSetDefault;

  @override
  State<AssistantHud> createState() => _AssistantHudState();
}

class _AssistantHudState extends State<AssistantHud>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
  )..repeat();
  final TextEditingController _text = TextEditingController();
  bool _typing = false;

  static const _cyan = Color(0xFF38E1FF);
  static const _bg = Color(0xFF020814);

  @override
  void dispose() {
    _spin.dispose();
    _text.dispose();
    super.dispose();
  }

  String get _statusLine => switch (widget.mode) {
    CoreMode.listening => 'LISTENING',
    CoreMode.thinking => 'THINKING',
    CoreMode.speaking => 'SPEAKING',
    CoreMode.idle => 'READY',
  };

  void _submit() {
    final t = _text.text.trim();
    if (t.isEmpty) return;
    _text.clear();
    setState(() => _typing = false);
    widget.onSend(t);
  }

  Widget _chip(String label, String command) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: ActionChip(
      label: Text(label),
      labelStyle: const TextStyle(color: _cyan, fontSize: 13),
      backgroundColor: _cyan.withValues(alpha: 0.08),
      side: BorderSide(color: _cyan.withValues(alpha: 0.4)),
      onPressed: () => widget.onSend(command),
    ),
  );

  /// One setup step; it disappears once it is done.
  Widget _setup(IconData icon, String label, VoidCallback onTap) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
    child: Material(
      color: _cyan.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(14),
      child: ListTile(
        dense: true,
        leading: Icon(icon, color: _cyan),
        title: Text(
          label,
          style: const TextStyle(color: Colors.white, fontSize: 14),
        ),
        trailing: const Icon(Icons.chevron_right, color: _cyan),
        onTap: onTap,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final caption = widget.mode == CoreMode.listening
        ? (widget.heard.isEmpty ? 'Go ahead, I am listening…' : widget.heard)
        : widget.reply ??
              'Tap the core and speak. Try "what is left" or "kya bacha hai".';
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 8, 0),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Aero',
                          style: TextStyle(
                            color: _cyan,
                            fontSize: 22,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        Text(
                          _statusLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _cyan.withValues(alpha: 0.7),
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (widget.openTasks > 0)
                    Text(
                      '${widget.openTasks} pending',
                      style: const TextStyle(
                        color: Color(0xFFFFB547),
                        fontSize: 13,
                      ),
                    ),
                  IconButton(
                    tooltip: 'Claude connection',
                    onPressed: widget.onConnectClaude,
                    icon: Icon(
                      widget.claudeConnected ? Icons.link : Icons.link_off,
                      color: widget.claudeConnected
                          ? _cyan
                          : const Color(0xFFFFB547),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Tasks and chat',
                    onPressed: widget.onOpenPanel,
                    icon: const Icon(Icons.checklist, color: _cyan),
                  ),
                ],
              ),
            ),
            if (!widget.claudeConnected)
              _setup(Icons.link, 'Connect Claude', widget.onConnectClaude),
            if (!widget.isDefaultAssistant)
              _setup(
                Icons.assistant,
                "Make Aero this phone's assistant",
                widget.onSetDefault,
              ),
            Expanded(
              child: Center(
                child: GestureDetector(
                  onTap: widget.onMic,
                  child: FittedBox(
                    child: AnimatedBuilder(
                      animation: _spin,
                      builder: (context, _) => CustomPaint(
                        size: const Size.square(280),
                        painter: _CorePainter(
                          t: _spin.value,
                          mode: widget.mode,
                          color: widget.mode == CoreMode.listening
                              ? const Color(0xFF4D8BFF)
                              : _cyan,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                caption,
                textAlign: TextAlign.center,
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.9),
                  fontSize: 16,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: 16),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  _chip("What's left", 'briefing'),
                  _chip('My tasks', 'list'),
                  _chip('Open WhatsApp', 'open whatsapp'),
                  _chip('Notes', 'notes'),
                  _chip('Help', 'help'),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: _typing
                  ? Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _text,
                            autofocus: true,
                            style: const TextStyle(color: Colors.white),
                            onSubmitted: (_) => _submit(),
                            decoration: InputDecoration(
                              hintText: 'Type a command…',
                              hintStyle: TextStyle(
                                color: Colors.white.withValues(alpha: 0.5),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: BorderSide(
                                  color: _cyan.withValues(alpha: 0.4),
                                ),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                                borderSide: const BorderSide(color: _cyan),
                              ),
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Send',
                          onPressed: _submit,
                          icon: const Icon(Icons.send, color: _cyan),
                        ),
                      ],
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: 'Type instead',
                          onPressed: () => setState(() => _typing = true),
                          icon: const Icon(Icons.keyboard, color: _cyan),
                        ),
                        const SizedBox(width: 16),
                        FloatingActionButton.large(
                          tooltip: 'Talk',
                          backgroundColor: _cyan.withValues(alpha: 0.15),
                          foregroundColor: _cyan,
                          elevation: 0,
                          shape: const CircleBorder(
                            side: BorderSide(color: _cyan),
                          ),
                          onPressed: widget.onMic,
                          child: Icon(
                            widget.mode == CoreMode.listening
                                ? Icons.stop
                                : Icons.mic,
                          ),
                        ),
                        const SizedBox(width: 64),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Rotating arc rings around a pulsing core; faster when busy.
class _CorePainter extends CustomPainter {
  _CorePainter({required this.t, required this.mode, required this.color});
  final double t;
  final CoreMode mode;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;
    // Whole numbers of turns per loop, so the loop point never jumps.
    final (turns, beats) = switch (mode) {
      CoreMode.thinking => (6, 4),
      CoreMode.listening => (3, 18),
      CoreMode.speaking => (2, 40),
      CoreMode.idle => (1, 4),
    };
    final a = t * 2 * math.pi * turns;
    final pulse = 0.5 + 0.5 * math.sin(t * 2 * math.pi * beats);

    canvas.drawCircle(
      c,
      r * (0.42 + 0.06 * pulse),
      Paint()
        ..shader = RadialGradient(
          colors: [
            color.withValues(alpha: 0.55),
            color.withValues(alpha: 0.12),
            Colors.transparent,
          ],
        ).createShader(Rect.fromCircle(center: c, radius: r * 0.5)),
    );
    canvas.drawCircle(
      c,
      r * (0.16 + 0.03 * pulse),
      Paint()..color = Colors.white.withValues(alpha: 0.9),
    );

    Paint ring(double w, double alpha) => Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = w
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: alpha);

    canvas.drawCircle(c, r * (0.2 + 0.03 * pulse), ring(3, 1));

    void arcs(double radius, int n, double sweep, double rot, Paint p) {
      final rect = Rect.fromCircle(center: c, radius: radius);
      for (var i = 0; i < n; i++) {
        canvas.drawArc(rect, rot + i * 2 * math.pi / n, sweep, false, p);
      }
    }

    arcs(r * 0.34, 3, 1.4, a, ring(4, 0.9));
    arcs(r * 0.5, 6, 0.6, -a, ring(2, 0.6));
    arcs(r * 0.66, 2, 2.2, a, ring(1.5, 0.45));
    final tick = ring(1.5, 0.35);
    for (var i = 0; i < 60; i++) {
      final ang = i * 2 * math.pi / 60;
      final dir = Offset(math.cos(ang), math.sin(ang));
      canvas.drawLine(
        c + dir * r * (i % 5 == 0 ? 0.86 : 0.9),
        c + dir * r * 0.95,
        tick,
      );
    }
    if (mode == CoreMode.listening) {
      canvas.drawCircle(
        c,
        r * (0.72 + 0.2 * pulse),
        ring(2, 0.5 * (1 - pulse)),
      );
    }
  }

  @override
  bool shouldRepaint(_CorePainter old) =>
      old.t != t || old.mode != mode || old.color != color;
}
