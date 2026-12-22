import 'pc.dart';

/// Something Aero noticed and may act on.
enum Notice {
  meetingStarted,
  meetingEnded,
  appFrozen,
  lowDisk,
  lowBattery,
  takeBreak,
  driveSyncClosed,
}

/// Turns what the PC looks like every few seconds into notices. No screen
/// contents are read: only window names, app names and PC health.
class Watcher {
  static const _browsers = [
    'chrome',
    'msedge',
    'brave',
    'firefox',
    'opera',
    'vivaldi',
    'comet',
    'arc',
  ];

  String? meeting;
  bool _micSeen = false;
  DateTime? _lastSeen;
  String? _endedTitle;

  final Map<String, DateTime> _frozenSince = {};
  final Set<String> _frozenTold = {};
  final Map<Notice, DateTime> _told = {};
  DateTime? _activeSince;
  DateTime? _noDriveSyncSince;
  DateTime? _lastTick;

  /// Seconds each app was in front today.
  final Map<String, int> usage = {};
  String usageDay = '';

  static bool _isBrowser(String exe) =>
      _browsers.any((b) => exe.toLowerCase().startsWith(b));

  /// The call in a window title, or null. "Meet - abc-defg-hij" counts on
  /// its own; a named meeting only while the browser is using the mic.
  static String? meetingIn(PcSnapshot s) {
    final browserMic = s.mic.any(_isBrowser);
    for (final w in s.windows) {
      final exe = w.exe.toLowerCase();
      if (_isBrowser(exe)) {
        final m = RegExp(
          r'^(?:\(\d+\)\s*)?(?:Google Meet\s*[-–—]\s*)?Meet\s*[-–—:]\s*(\S.*)$',
        ).firstMatch(w.title);
        if (m == null) continue;
        final name = m
            .group(1)!
            .replaceFirst(
              RegExp(
                r'(?: and \d+ more pages?)?\s[-–—]\s(?:[^-–—]*\s[-–—]\s)?'
                r'(?:Google Chrome|Brave|Mozilla Firefox|Opera|Vivaldi|'
                r'Comet|Arc|Microsoft\W*Edge).*$',
              ),
              '',
            )
            .trim();
        final code = RegExp(r'\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b').hasMatch(name);
        if (code || browserMic) return 'Google Meet $name';
      } else if (exe.startsWith('zoom') &&
          RegExp(r'^Zoom (Meeting|Webinar)').hasMatch(w.title)) {
        return 'Zoom meeting';
      } else if (exe.contains('teams') &&
          s.mic.any((m) => m.toLowerCase().contains('teams'))) {
        return 'Teams meeting';
      }
    }
    return null;
  }

  static bool _callMic(PcSnapshot s) => s.mic.any((m) {
    final x = m.toLowerCase();
    return _isBrowser(x) || x.startsWith('zoom') || x.contains('teams');
  });

  bool _once(Notice n, DateTime now, Duration gap) {
    final last = _told[n];
    if (last != null && now.difference(last) < gap) return false;
    _told[n] = now;
    return true;
  }

  List<(Notice, String)> tick(
    PcSnapshot s,
    DateTime now, {
    bool driveSyncLive = false,
    bool driveSyncInstalled = false,
  }) {
    final out = <(Notice, String)>[];
    final gap = _lastTick == null ? Duration.zero : now.difference(_lastTick!);
    _lastTick = now;
    // The PC slept: old timers mean nothing now.
    if (gap > const Duration(minutes: 5)) {
      _activeSince = null;
      _noDriveSyncSince = null;
      _frozenSince.clear();
    }

    // Meetings.
    final found = meetingIn(s);
    final mic = _callMic(s);
    if (meeting == null) {
      // After you leave, the tab still says "Meet": wait for the mic again.
      if (found != null && (found != _endedTitle || mic)) {
        meeting = found;
        _micSeen = mic;
        _lastSeen = now;
        out.add((Notice.meetingStarted, found));
      }
    } else {
      if (mic) _micSeen = true;
      // Switching tabs hides the title, so the mic is the better sign.
      if (mic || (!_micSeen && found != null)) _lastSeen = now;
      final quiet = now.difference(_lastSeen!);
      if (quiet >
          (_micSeen
              ? const Duration(seconds: 45)
              : const Duration(minutes: 10))) {
        out.add((Notice.meetingEnded, meeting!));
        _endedTitle = meeting;
        meeting = null;
      }
    }

    // Time per app, while you are actually there.
    final day = '${now.year}-${now.month}-${now.day}';
    if (day != usageDay) {
      usageDay = day;
      usage.clear();
    }
    final front = s.front;
    final secs = gap.inSeconds;
    if (front != null && s.idleSeconds < 120 && secs > 0 && secs < 60) {
      usage[front.app] = (usage[front.app] ?? 0) + secs;
    }

    // Apps that stopped responding for half a minute.
    final hung = {for (final w in s.windows) if (w.hung) w.app};
    _frozenSince.removeWhere((a, _) => !hung.contains(a));
    _frozenTold.removeWhere((a) => !hung.contains(a));
    for (final a in hung) {
      final since = _frozenSince.putIfAbsent(a, () => now);
      if (now.difference(since) >= const Duration(seconds: 30) &&
          _frozenTold.add(a)) {
        out.add((Notice.appFrozen, a));
      }
    }

    // PC health.
    if (s.totalGb > 0 &&
        (s.freeGb < 5 || s.freeGb / s.totalGb < 0.08) &&
        _once(Notice.lowDisk, now, const Duration(hours: 24))) {
      out.add((Notice.lowDisk, s.freeGb.toStringAsFixed(1)));
    }
    if (s.battery >= 0 &&
        s.battery <= 20 &&
        !s.charging &&
        _once(Notice.lowBattery, now, const Duration(minutes: 30))) {
      out.add((Notice.lowBattery, '${s.battery}'));
    }

    // Two hours of work without a pause.
    if (s.idleSeconds > 300) {
      _activeSince = null;
    } else {
      _activeSince ??= now;
      if (meeting == null &&
          now.difference(_activeSince!) >= const Duration(hours: 2)) {
        _activeSince = now;
        out.add((Notice.takeBreak, ''));
      }
    }

    // DriveSync closed for ten minutes: at most once a day.
    final open =
        driveSyncLive ||
        s.windows.any((w) => w.exe.toLowerCase() == 'drivesync.exe');
    if (!driveSyncInstalled || open) {
      _noDriveSyncSince = null;
    } else {
      _noDriveSyncSince ??= now;
      if (now.difference(_noDriveSyncSince!) >= const Duration(minutes: 10) &&
          _once(Notice.driveSyncClosed, now, const Duration(hours: 20))) {
        out.add((Notice.driveSyncClosed, ''));
      }
    }
    return out;
  }

  /// "Chrome 1 h 20 min, VS Code 45 min"
  String usageLine() {
    final top = usage.entries.where((e) => e.value >= 60).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return top
        .take(5)
        .map((e) {
          final m = e.value ~/ 60;
          return '${e.key} ${m >= 60 ? '${m ~/ 60} h ' : ''}${m % 60} min';
        })
        .join(', ');
  }
}
