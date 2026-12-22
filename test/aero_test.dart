import 'package:aero/connect.dart';
import 'package:aero/hud.dart';
import 'package:aero/understand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('phrases', () {
    for (final s in [
      "what's left",
      'kya bacha hai',
      'Kya kya karna hai aaj',
      'क्या बचा है',
      'what should I do now',
    ]) {
      expect(understand(s), 'briefing', reason: s);
    }
    expect(understand('nudge every 30 min'), 'nudge 30');
    expect(understand('check on me every 2 hours'), 'nudge 120');
    expect(understand('nudge off'), 'nudge off');
    expect(understand('call me himanshu'), 'call me himanshu');
    expect(understand('Connect with Claude'), 'connect claude');
    expect(understand('open whatsapp'), 'open whatsapp');
    expect(understand('add call mom'), isNot('briefing'));
  });

  void phone(WidgetTester t, Size s) {
    t.view.physicalSize = s * 3;
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  for (final mode in CoreMode.values) {
    testWidgets('hud fits a small phone ($mode)', (t) async {
      phone(t, const Size(320, 640));
      var connect = 0, setDefault = 0;
      await t.pumpWidget(
        MaterialApp(
          home: AssistantHud(
            mode: mode,
            heard: 'kya bacha hai',
            reply:
                'Good morning! 3 tasks are left, about 45 minutes: '
                '1. Client call, 2. Reel edit, 3. Invoice.',
            openTasks: 3,
            claudeConnected: false,
            isDefaultAssistant: false,
            onMic: () {},
            onSend: (_) {},
            onOpenPanel: () {},
            onConnectClaude: () => connect++,
            onSetDefault: () => setDefault++,
          ),
        ),
      );
      await t.pump(const Duration(milliseconds: 500));
      expect(t.takeException(), isNull);
      await t.tap(find.text('Connect Claude'));
      await t.tap(find.text("Make Aero this phone's assistant"));
      expect((connect, setDefault), (1, 1));
    });
  }

  testWidgets('connect dialog rejects something that is not a key', (t) async {
    phone(t, const Size(320, 640));
    await t.pumpWidget(
      const MaterialApp(home: ConnectClaudeDialog(connected: false)),
    );
    await t.enterText(find.byType(TextField), 'hello');
    await t.tap(find.text('Connect'));
    await t.pump();
    expect(find.text('A Claude key starts with sk-ant-'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
