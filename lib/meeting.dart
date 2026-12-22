import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Where meeting notes and recordings are kept.
Directory notesFolder() {
  final home =
      Platform.environment['USERPROFILE'] ??
      Platform.environment['HOME'] ??
      Directory.systemTemp.path;
  final s = Platform.pathSeparator;
  return Directory('$home${s}Documents${s}Aero Notes');
}

String _two(int n) => n.toString().padLeft(2, '0');

/// One meeting: a recording (.wav), its text (.txt) and the notes (.md).
class Meeting {
  Meeting(this.base, this.title, this.started);

  factory Meeting.create(String title, DateTime at, {Directory? folder}) {
    final safe = title
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final short = safe.length > 60 ? safe.substring(0, 60).trim() : safe;
    final stamp =
        '${at.year}-${_two(at.month)}-${_two(at.day)} '
        '${_two(at.hour)}${_two(at.minute)}${_two(at.second)}';
    final dir = folder ?? notesFolder();
    return Meeting(
      '${dir.path}${Platform.pathSeparator}$stamp $short'.replaceAll(
        RegExp(r'[. ]+$'),
        '',
      ),
      title,
      at,
    );
  }

  final String base;
  final String title;
  final DateTime started;

  /// Notes typed or spoken to Aero during the meeting.
  final List<String> typed = [];

  File get audio => File('$base.wav');
  File get text => File('$base.txt');
  File get notes => File('$base.md');

  void addNote(String note, DateTime at) =>
      typed.add('${_two(at.hour)}:${_two(at.minute)} $note');

  /// The newest recording, for "transcribe last meeting".
  static Meeting? latest({Directory? folder}) {
    final dir = folder ?? notesFolder();
    if (!dir.existsSync()) return null;
    final all =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.wav'))
            .toList()
          ..sort((a, b) => b.path.compareTo(a.path));
    if (all.isEmpty) return null;
    final base = all.first.path.substring(0, all.first.path.length - 4);
    final name = base.split(Platform.pathSeparator).last;
    final m = Meeting(
      base,
      name.length > 18 ? name.substring(18) : name,
      all.first.statSync().modified,
    );
    // Keep notes typed during the meeting.
    if (m.notes.existsSync()) {
      final lines = m.notes.readAsLinesSync();
      final at = lines.indexOf('## My notes');
      if (at >= 0) {
        for (final l in lines.skip(at + 1)) {
          if (l.startsWith('## ')) break;
          if (l.startsWith('- ')) m.typed.add(l.substring(2));
        }
      }
    }
    return m;
  }

  /// Writes the notes file with whatever is known so far.
  void write({MeetingSummary? summary, String? transcript, String? missing}) {
    final b = StringBuffer('# $title\n\n')
      ..writeln(
        '${started.year}-${_two(started.month)}-${_two(started.day)}, '
        '${_two(started.hour)}:${_two(started.minute)}\n',
      );
    void list(String head, List<String> items) {
      if (items.isEmpty) return;
      b.writeln('## $head');
      for (final i in items) {
        b.writeln('- $i');
      }
      b.writeln();
    }

    if (missing != null) b.writeln('> $missing\n');
    if (summary != null) {
      b.writeln('## Summary\n${summary.summary}\n');
      list('Decisions', summary.decisions);
      list('Action items', [
        for (final a in summary.actions)
          '${a.who.isEmpty ? '' : '${a.who}: '}${a.task}'
              '${a.due.isEmpty ? '' : ' (by ${a.due})'}',
      ]);
    }
    list('My notes', typed);
    if (transcript != null && transcript.isNotEmpty) {
      b.writeln('## Full transcript\n$transcript');
    }
    notes.parent.createSync(recursive: true);
    notes.writeAsStringSync(b.toString());
  }
}

class MeetingSummary {
  const MeetingSummary(this.summary, this.decisions, this.actions);
  final String summary;
  final List<String> decisions;
  final List<({String who, String task, String due, bool mine})> actions;

  static MeetingSummary fromJson(Map<String, dynamic> m) => MeetingSummary(
    '${m['summary']}',
    [for (final d in m['decisions'] as List) '$d'],
    [
      for (final a in (m['actions'] as List).cast<Map<String, dynamic>>())
        (
          who: '${a['who'] ?? ''}',
          task: '${a['task']}',
          due: '${a['due'] ?? ''}',
          mine: a['mine'] == true,
        ),
    ],
  );
}

/// Splits 16-bit mono audio into pieces short enough to upload, cutting at
/// the quietest moment so words are not chopped in half.
List<(int, int)> splitAudio(
  Int16List pcm, {
  int rate = 16000,
  int maxSeconds = 600,
}) {
  final out = <(int, int)>[];
  var from = 0;
  while (pcm.length - from > maxSeconds * rate) {
    final limit = from + maxSeconds * rate;
    final win = rate ~/ 5;
    var best = limit;
    var bestSum = double.infinity;
    for (var s = limit - 20 * rate; s + win <= limit; s += win) {
      var sum = 0.0;
      for (var i = s; i < s + win; i += 4) {
        sum += pcm[i].abs();
      }
      if (sum < bestSum) {
        bestSum = sum;
        best = s + win ~/ 2;
      }
    }
    out.add((from, best));
    from = best;
  }
  if (pcm.length > from) out.add((from, pcm.length));
  return out;
}

Uint8List wavBytes(Int16List pcm, {int rate = 16000}) {
  final h = ByteData(44);
  void tag(int at, String s) {
    for (var i = 0; i < 4; i++) {
      h.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  tag(0, 'RIFF');
  h.setUint32(4, 36 + pcm.length * 2, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  h
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  tag(36, 'data');
  h.setUint32(40, pcm.length * 2, Endian.little);
  return (BytesBuilder(copy: false)
        ..add(h.buffer.asUint8List())
        ..add(pcm.buffer.asUint8List(pcm.offsetInBytes, pcm.lengthInBytes)))
      .takeBytes();
}

/// Turns recordings into text with the user's own OpenAI key. The audio is
/// uploaded to OpenAI; nothing is sent until a key is connected.
class OpenAi {
  OpenAi(this.apiKey, {this.host = 'https://api.openai.com'});
  final String apiKey;
  final String host;

  static const model = 'gpt-transcribe';

  /// Null when the key works, else what is wrong.
  Future<String?> check() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse('$host/v1/models/$model'));
      req.headers.set('Authorization', 'Bearer $apiKey');
      final res = await req.close().timeout(const Duration(seconds: 20));
      await res.drain<void>();
      return switch (res.statusCode) {
        200 => null,
        401 => 'OpenAI did not accept this key. Copy it again.',
        403 || 404 => 'This key is not allowed to use $model.',
        final c => 'OpenAI answered with error $c. Try again in a minute.',
      };
    } catch (_) {
      return "Couldn't reach OpenAI. Check your internet connection.";
    } finally {
      client.close();
    }
  }

  Future<({String? text, String? error})> transcribe(
    File wav, {
    void Function(int part, int of)? onPart,
  }) async {
    final bytes = await wav.readAsBytes();
    final samples = (bytes.length - 44) ~/ 2;
    if (samples <= 0) return (text: '', error: null);
    final pcm = Int16List.view(
      Uint8List.fromList(
        Uint8List.sublistView(bytes, 44, 44 + samples * 2),
      ).buffer,
    );
    final parts = splitAudio(pcm);
    final texts = <String>[];
    for (var i = 0; i < parts.length; i++) {
      onPart?.call(i + 1, parts.length);
      final piece = Int16List.sublistView(pcm, parts[i].$1, parts[i].$2);
      // Silence would only cost money and come back as made-up words.
      var peak = 0;
      for (var j = 0; j < piece.length; j += 7) {
        peak = math.max(peak, piece[j].abs());
      }
      if (peak < 150) continue;
      final r = await _upload(wavBytes(piece));
      if (r.error != null) return r;
      if (r.text!.isNotEmpty) texts.add(r.text!);
    }
    return (text: texts.join('\n\n'), error: null);
  }

  Future<({String? text, String? error})> _upload(Uint8List wav) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final edge = 'aero${DateTime.now().microsecondsSinceEpoch}';
      final req = await client.postUrl(
        Uri.parse('$host/v1/audio/transcriptions'),
      );
      req.headers
        ..set('Authorization', 'Bearer $apiKey')
        ..set('Content-Type', 'multipart/form-data; boundary=$edge');
      req
        ..write(
          '--$edge\r\nContent-Disposition: form-data; name="model"\r\n\r\n'
          '$model\r\n--$edge\r\nContent-Disposition: form-data; '
          'name="file"; filename="meeting.wav"\r\n'
          'Content-Type: audio/wav\r\n\r\n',
        )
        ..add(wav)
        ..write('\r\n--$edge--\r\n');
      final res = await req.close().timeout(const Duration(minutes: 10));
      final raw = await utf8.decoder.bind(res).join();
      final m = jsonDecode(raw) as Map<String, dynamic>;
      if (res.statusCode != 200) {
        return (
          text: null,
          error:
              'OpenAI error: '
              '${(m['error'] as Map?)?['message'] ?? res.statusCode}',
        );
      }
      return (text: '${m['text'] ?? ''}'.trim(), error: null);
    } catch (e) {
      return (text: null, error: "Couldn't reach OpenAI: $e");
    } finally {
      client.close();
    }
  }
}
