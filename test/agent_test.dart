import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:aero/meeting.dart';
import 'package:aero/pc.dart';
import 'package:aero/understand.dart';
import 'package:aero/watch.dart';
import 'package:flutter_test/flutter_test.dart';

PcSnapshot snap(
  String title, {
  String exe = 'chrome.exe',
  List<String> mic = const [],
  bool hung = false,
  int idle = 0,
  double free = 100,
}) => PcSnapshot(
  windows: [AppWindow(title: title, exe: exe, hung: hung, front: true)],
  mic: mic,
  idleSeconds: idle,
  freeGb: free,
  totalGb: 200,
);

void main() {
  test('commands', () {
    const cases = {
      'take notes': 'take notes',
      'Aero, please take meeting notes': 'take notes',
      'start recording this meeting': 'take notes',
      'record this meeting': 'take notes',
      'stop notes': 'stop notes',
      'stop recording': 'stop notes',
      'open meeting notes': 'open meeting notes',
      'transcribe last meeting': 'transcribe',
      'connect openai': 'connect openai',
      'what apps are open': 'apps',
      'my day': 'usage',
      'what did you do today': 'decisions',
      'auto off': 'auto off',
      'auto notes on': 'auto notes on',
      'stand still': 'walk off',
      // These must never start a recording.
      'notes': 'notes',
      'my notes': 'notes',
      'show my notes': 'notes',
      'take a note buy milk': 'note buy milk',
      'note client wants blue logo': 'note client wants blue logo',
      'plan my day': 'plan my list',
      'open whatsapp': 'open whatsapp',
      'stop daily backup': 'daily off',
      'what day is it': 'date',
    };
    cases.forEach((said, want) => expect(understand(said), want, reason: said));
  });

  test('finds meetings', () {
    String? m(String t, {List<String> mic = const []}) =>
        Watcher.meetingIn(snap(t, mic: mic));
    expect(m('Meet - abc-defg-hij - Google Chrome'), 'Google Meet abc-defg-hij');
    expect(
      m('Meet – abc-defg-hij and 3 more pages - Personal - Microsoft\u200b Edge'),
      'Google Meet abc-defg-hij',
    );
    expect(
      m('Meet – Client call - Google Chrome', mic: ['chrome.exe']),
      'Google Meet Client call',
    );
    expect(m('Meet – Client call - Google Chrome'), null);
    expect(m('Google Meet - Google Chrome', mic: ['chrome.exe']), null);
    expect(m('How to Meet - a blog - Google Chrome'), null);
  });

  test('meeting starts once, survives tab switches, ends, stays ended', () {
    final w = Watcher();
    var t = DateTime(2026, 12, 23, 10);
    final got = <Notice>[];
    void run(int seconds, PcSnapshot s) {
      for (var i = 0; i < seconds; i += 5) {
        t = t.add(const Duration(seconds: 5));
        got.addAll(w.tick(s, t).map((e) => e.$1));
      }
    }

    const mic = ['chrome.exe'];
    const title = 'Meet - abc-defg-hij - Google Chrome';
    run(60, snap(title, mic: mic));
    expect(got, [Notice.meetingStarted]);
    run(600, snap('Inbox - Google Chrome', mic: mic));
    expect(got, [Notice.meetingStarted]);
    run(60, snap(title)); // "You left the meeting"
    expect(got, [Notice.meetingStarted, Notice.meetingEnded]);
    run(300, snap(title));
    expect(got.length, 2);
    run(20, snap(title, mic: mic)); // rejoined
    expect(got.last, Notice.meetingStarted);
    expect(w.usage['Chrome'], greaterThan(900));
  });

  test('warnings are not repeated', () {
    final w = Watcher();
    var t = DateTime(2026, 12, 23, 10);
    final got = <Notice>[];
    for (var i = 0; i < 120; i++) {
      t = t.add(const Duration(seconds: 5));
      got.addAll(
        w
            .tick(
              snap('x', exe: 'code.exe', hung: true, free: 3),
              t,
              driveSyncInstalled: true,
            )
            .map((e) => e.$1),
      );
    }
    for (final n in [
      Notice.appFrozen,
      Notice.lowDisk,
    ]) {
      expect(got.where((g) => g == n).length, 1, reason: '$n');
    }
    for (var i = 0; i < 1500; i++) {
      t = t.add(const Duration(seconds: 5));
      got.addAll(
        w.tick(snap('x'), t, driveSyncInstalled: true).map((e) => e.$1),
      );
    }
    expect(got.where((g) => g == Notice.driveSyncClosed).length, 1);
    expect(got.where((g) => g == Notice.takeBreak).length, 1);
  });

  test('audio is split at quiet moments and loses nothing', () {
    const rate = 1000;
    final r = Random(1);
    final pcm = Int16List(rate * 130);
    for (var i = 0; i < pcm.length; i++) {
      pcm[i] = i > 50 * rate && i < 51 * rate ? 0 : 2000 + r.nextInt(3000);
    }
    final parts = splitAudio(pcm, rate: rate, maxSeconds: 60);
    expect(parts.first.$2, inInclusiveRange(50 * rate, 51 * rate));
    expect(parts.first.$1, 0);
    expect(parts.last.$2, pcm.length);
    for (var i = 1; i < parts.length; i++) {
      expect(parts[i].$1, parts[i - 1].$2);
    }
  });

  test('recording to text to notes file', () async {
    final dir = Directory.systemTemp.createTempSync('aero_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    final bodies = <String>[];
    server.listen((q) async {
      expect(q.headers.value('authorization'), 'Bearer sk-x');
      bodies.add(latin1.decode(await q.expand((b) => b).toList()));
      q.response.headers.contentType = ContentType.json;
      q.response.write(jsonEncode({'text': 'नमस्ते hello ${bodies.length}'}));
      await q.response.close();
    });
    final m = Meeting.create(
      'Google Meet a/b: c?',
      DateTime(2026, 12, 23, 10, 5),
      folder: dir,
    );
    expect(m.audio.path, endsWith('2026-12-23 100500 Google Meet a b c.wav'));
    // Ten and a half minutes of sound, so two uploads.
    final pcm = Int16List(16000 * 630);
    for (var i = 0; i < pcm.length; i++) {
      pcm[i] = (i * 37 % 4000) - 2000;
    }
    m.audio.writeAsBytesSync(wavBytes(pcm));
    final r = await OpenAi(
      'sk-x',
      host: 'http://127.0.0.1:${server.port}',
    ).transcribe(m.audio);
    expect(r.error, null);
    expect(r.text, 'नमस्ते hello 1\n\nनमस्ते hello 2');
    expect(bodies.first, contains('gpt-transcribe'));
    expect(bodies.first, contains('RIFF'));
    expect(bodies.every((b) => b.length < 25000000), true);

    m.addNote('client wants blue', DateTime(2026, 12, 23, 10, 20));
    m.write(missing: 'later');
    final again = Meeting.latest(folder: dir)!;
    expect(again.typed, ['10:20 client wants blue']);
    again.write(
      summary: MeetingSummary.fromJson({
        'summary': 'Short.',
        'decisions': ['Launch in January'],
        'actions': [
          {'who': 'Rahul', 'task': 'Send logo', 'due': 'Friday', 'mine': false},
        ],
      }),
      transcript: r.text,
    );
    final text = again.notes.readAsStringSync();
    expect(text, contains('- Rahul: Send logo (by Friday)'));
    expect(text, contains('- 10:20 client wants blue'));
    expect(text, contains('नमस्ते'));
  });
}
