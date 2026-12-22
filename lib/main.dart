import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:window_manager/window_manager.dart';

import 'calendar.dart';
import 'claude.dart';
import 'connect.dart';
import 'hud.dart';
import 'mascot.dart';
import 'meeting.dart';
import 'pc.dart';
import 'phone.dart';
import 'understand.dart';
import 'updater.dart';
import 'watch.dart';

/// Port the agent listens on. Any app on this PC can talk through the agent
/// by sending: POST http://127.0.0.1:47823/say  {"app": "...", "text": "..."}
const agentPort = 47823;

/// Windows/macOS/Linux get the floating desktop window and global hotkey;
/// Android/iOS run Aero as a normal full-screen app.
final bool isDesktop = !(Platform.isAndroid || Platform.isIOS);

/// Errors that escape normal handling (often from plugins) land here: they
/// are written to a log file and shown in the bubble instead of crashing.
final ValueNotifier<String?> lastError = ValueNotifier(null);

void _recordError(Object error, StackTrace? stack, {bool show = true}) {
  final line = '${DateTime.now().toIso8601String()} $error\n$stack\n';
  try {
    final dir =
        Platform.environment['APPDATA'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    File('$dir${Platform.pathSeparator}aero_errors.log')
        .writeAsStringSync(line, mode: FileMode.append);
  } catch (_) {}
  final where = stack
      ?.toString()
      .split('\n')
      .firstWhere((l) => l.contains('package:'), orElse: () => '')
      .replaceAll(RegExp(r'^#\d+\s+'), '')
      .trim();
  if (!show) return;
  lastError.value =
      '$error${where == null || where.isEmpty ? '' : ' ($where)'}';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Layout errors are only logged; showing them could cause another one.
  FlutterError.onError = (d) => _recordError(d.exception, d.stack, show: false);
  PlatformDispatcher.instance.onError = (error, stack) {
    _recordError(error, stack);
    return true; // handled: keep the assistant running
  };
  if (!isDesktop) {
    runApp(const AgentApp());
    return;
  }
  // Clicking the taskbar icon again calls the running Aero instead of
  // starting a second one.
  if (await _callRunning()) exit(0);
  await windowManager.ensureInitialized();
  await hotKeyManager.unregisterAll();
  const options = WindowOptions(
    size: Size(420, 190),
    backgroundColor: Colors.transparent,
    skipTaskbar: false, // so he can be pinned to the taskbar
    title: 'Aero',
    alwaysOnTop: true,
    titleBarStyle: TitleBarStyle.hidden,
  );
  await windowManager.waitUntilReadyToShow(options, () async {
    await windowManager.setAsFrameless();
    await windowManager.setAlignment(Alignment.bottomRight);
    // Not shown here: Aero runs up from the bottom of the screen himself.
  });
  runApp(const AgentApp());
}

/// True when another Aero is already open; it is asked to come up.
Future<bool> _callRunning() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:$agentPort/show'),
    );
    final res = await req.close().timeout(const Duration(seconds: 4));
    await res.drain<void>();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

class AgentApp extends StatelessWidget {
  const AgentApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorSchemeSeed: const Color(0xFF1D4ED8),
      scaffoldBackgroundColor: isDesktop ? Colors.transparent : null,
      canvasColor: isDesktop ? Colors.transparent : null,
    ),
    home: const FloatingAgent(),
  );
}

class AgentMessage {
  AgentMessage(this.app, this.text);
  final String app;
  final String text;
}

class FloatingAgent extends StatefulWidget {
  const FloatingAgent({super.key});

  @override
  State<FloatingAgent> createState() => _FloatingAgentState();
}

class _FloatingAgentState extends State<FloatingAgent>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  final FlutterTts _tts = FlutterTts();
  late final AnimationController _bob = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 350),
  );
  /// Fast hop while he runs in from the bottom of the screen.
  late final AnimationController _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 130),
  );
  bool _running = false;
  Rect? _home; // where he stands when visible (kept when you drag him)
  Timer? _nudgeTimer;
  final List<({DateTime at, String what})> _reminders = [];
  bool _speaking = false;
  bool _isDefault = true; // hides the setup card until Android answers
  HttpServer? _server;
  AgentMessage? _current;
  AgentMessage? _last;
  Timer? _hide;
  bool _muted = false;
  final SpeechToText _stt = SpeechToText();
  bool _sttReady = false;
  bool _listening = false;
  String _heard = '';
  SharedPreferences? _prefs;
  final List<Map<String, dynamic>> _todos = [];
  String _serverStatus = 'starting';
  bool _panelOpen = false;
  final List<String> _commandQueue = [];
  final List<(bool, String)> _chat = [];
  final TextEditingController _input = TextEditingController();
  Map<String, dynamic>? _status;
  DateTime? _statusAt;
  Timer? _staleCheck;

  // Watching the PC, meetings and his own decisions.
  final Watcher _watcher = Watcher();
  PcSnapshot? _pc;
  Timer? _watchTimer;
  Timer? _walkTimer;
  bool _watching = false;
  bool _driveSyncInstalled = false;
  Meeting? _meeting; // being recorded now
  bool _startingNotes = false;
  int _recordedSeconds = 0;
  bool _hidden = false;
  bool _faceLeft = false;
  Future<void> Function()? _onYes;
  Timer? _askTimer;

  /// He acts on his own (safe things only) unless you turn it off.
  bool get _auto => _prefs?.getBool('autoMode') ?? true;
  bool get _autoNotes => _prefs?.getBool('autoNotes') ?? false;
  bool get _walks => _prefs?.getBool('walks') ?? true;

  /// Never talk over a call, or into its recording.
  bool get _quiet => _watcher.meeting != null || _meeting != null;

  static const _small = Size(420, 190);
  static const _big = Size(420, 560);

  bool get _driveSyncLive =>
      _statusAt != null &&
      DateTime.now().difference(_statusAt!) < const Duration(seconds: 15);

  /// Grows/shrinks the window upward so the agent stays where you put him.
  Future<void> _togglePanel() async {
    final open = !_panelOpen;
    if (!isDesktop) {
      setState(() => _panelOpen = open);
      return;
    }
    final b = await windowManager.getBounds();
    final size = open ? _big : _small;
    await windowManager.setBounds(
      Rect.fromLTWH(
        b.right - size.width,
        b.bottom - size.height,
        size.width,
        size.height,
      ),
    );
    setState(() => _panelOpen = open);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _voice(() => _tts.setPitch(1.25));
    _voice(() => _tts.setSpeechRate(0.5));
    _registerHotkey();
    _loadSaved();
    // Check for a newer version now and every 6 hours; install it by itself.
    Future.delayed(const Duration(seconds: 20), _autoUpdate);
    Timer.periodic(const Duration(hours: 6), (_) => _autoUpdate());
    lastError.addListener(() {
      final e = lastError.value;
      if (e != null) {
        _show(
          AgentMessage(
            'Error',
            isDesktop
                ? '$e. Details saved to aero_errors.log in your AppData folder.'
                : '$e',
          ),
        );
        if (mounted) setState(() => _listening = false);
      }
    });
    void talking(bool on) {
      if (!mounted) return;
      on ? _bob.repeat(reverse: true) : _bob.animateTo(0);
      setState(() => _speaking = on);
    }

    _tts.setStartHandler(() => talking(true));
    _tts.setCompletionHandler(() => talking(false));
    _tts.setCancelHandler(() => talking(false));
    _tts.setErrorHandler((_) => talking(false));
    _startServer();
    _staleCheck = Timer.periodic(
      const Duration(seconds: 5),
      (_) => mounted ? setState(() {}) : null,
    );
    _startUp();
  }

  /// Coming back from Android's settings: refresh the "default" state.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshDefault();
  }

  Future<void> _refreshDefault() async {
    final v = await Phone.isDefaultAssistant();
    if (mounted && v != _isDefault) setState(() => _isDefault = v);
  }

  Future<void> _startUp() async {
    await _loadDone;
    if (!mounted) return;
    _scheduleNudge();
    if (Platform.isWindows) _startWatching();
    _calendarTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _calendarTick(),
    );
    await _loadCalendar();
    if (!mounted) return;
    if (!isDesktop) {
      Phone.listen(_onAssist);
      await _refreshDefault();
      if (await Phone.launchedByAssist()) {
        await _onAssist();
        return;
      }
    }
    await _runIn();
    final h = DateTime.now().hour;
    final hello = h < 12
        ? 'Good morning'
        : h < 17
        ? 'Good afternoon'
        : 'Good evening';
    final name = _userName;
    await _show(
      AgentMessage(
        'Aero',
        '$hello${name == null ? '' : ', $name'}! ${_briefing()}',
      ),
    );
  }

  /// The phone's assistant gesture: start listening straight away.
  Future<void> _onAssist() async {
    if (_panelOpen) setState(() => _panelOpen = false);
    if (!_listening) await _toggleMic();
  }

  String? get _userName => _prefs?.getString('userName');

  /// Everything still pending, in one spoken line.
  String _briefing() {
    final parts = <String>[];
    final open = _openTodos;
    if (open.isEmpty) {
      parts.add('Your to-do list is clear.');
    } else {
      final mins = open.fold<int>(
        0,
        (a, t) => a + ((t['minutes'] as num?)?.toInt() ?? 0),
      );
      final top = [
        for (var i = 0; i < open.length && i < 3; i++)
          '${i + 1}. ${open[i]['title']}',
      ];
      parts.add(
        '${open.length} ${open.length == 1 ? 'task is' : 'tasks are'} left'
        '${mins > 0 ? ', about $mins minutes' : ''}: ${top.join(', ')}'
        '${open.length > 3 ? ', and ${open.length - 3} more' : ''}.',
      );
    }
    if (_hasCalendar) parts.add(_calendarLine());
    final now = DateTime.now();
    final due = _reminders.where((r) => r.at.isAfter(now)).toList()
      ..sort((a, b) => a.at.compareTo(b.at));
    if (due.isNotEmpty) {
      final m = due.first.at.difference(now).inMinutes;
      parts.add(
        '${due.length} reminder${due.length == 1 ? '' : 's'} set; next in '
        '${m < 1 ? 'under a minute' : '$m min'}: ${due.first.what}.',
      );
    }
    final s = _status;
    if (_driveSyncLive && s != null) {
      final pending = (s['pending'] as num?)?.toInt() ?? 0;
      final failed = (s['failed'] as num?)?.toInt() ?? 0;
      if (pending > 0) parts.add('$pending files waiting to back up.');
      if (failed > 0) parts.add('$failed backups failed.');
      if (pending == 0 && failed == 0) parts.add('Backups are up to date.');
    }
    if (_notes.isNotEmpty) {
      parts.add(
        'You have ${_notes.length} note${_notes.length == 1 ? '' : 's'}.',
      );
    }
    return parts.join(' ');
  }

  /// Comes back every N minutes (default 60) when something is pending.
  void _scheduleNudge() {
    _nudgeTimer?.cancel();
    final mins = _prefs?.getInt('nudgeMinutes') ?? 60;
    if (mins <= 0) return;
    _nudgeTimer = Timer.periodic(Duration(minutes: mins), (_) async {
      if (_quiet || (_openTodos.isEmpty && _reminders.isEmpty)) return;
      await _runIn();
      await _show(AgentMessage('Aero', 'Quick check-in! ${_briefing()}'));
    });
  }

  /// Runs up from below the bottom of the screen to his spot, hopping.
  Future<void> _runIn() async {
    if (!isDesktop || _running) return;
    _running = true;
    try {
      final b = await windowManager.getBounds();
      if (await windowManager.isVisible()) _home = b;
      final home = _home ?? b;
      final startY = home.top + home.height + 60;
      await windowManager.setPosition(Offset(home.left, startY));
      await windowManager.show();
      _hidden = false;
      await windowManager.setAlwaysOnTop(true);
      if (mounted) setState(() {});
      _hop.repeat(reverse: true);
      const steps = 28;
      for (var i = 1; i <= steps; i++) {
        final t = Curves.easeOutBack.transform(i / steps);
        await windowManager.setPosition(
          Offset(home.left, startY + (home.top - startY) * t),
        );
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
      await windowManager.setPosition(home.topLeft);
      await _hop.animateTo(0);
    } catch (e, st) {
      _recordError(e, st, show: false);
      await windowManager.show();
    } finally {
      _running = false;
      if (mounted) setState(() {});
    }
  }

  /// Paste a Claude API key, check it really works, then save it.
  Future<void> _connectClaude() => _connect(KeyService.claude);

  Future<void> _connect(KeyService service) async {
    final claude = service == KeyService.claude;
    final pref = switch (service) {
      KeyService.claude => 'claudeKey',
      KeyService.openAi => 'openAiKey',
      KeyService.calendar => 'calendarUrl',
    };
    // The dialog needs more room than the small floating window has.
    if (isDesktop && !_panelOpen) await _togglePanel();
    if (!mounted) return;
    final key = await showDialog<String>(
      context: context,
      builder: (_) => ConnectClaudeDialog(
        connected: _prefs?.getString(pref) != null,
        service: service,
      ),
    );
    if (key == null || !mounted) return;
    if (key.isEmpty) {
      await _prefs?.remove(pref);
      if (service == KeyService.calendar) _events = const [];
      await _say('${service.label} is disconnected.');
    } else {
      await _prefs?.setString(pref, key);
      if (service == KeyService.calendar) {
        await _loadCalendar();
        await _say('Your calendar is connected. ${_calendarLine()}');
        return;
      }
      await _say(
        claude
            ? 'Claude is connected. Ask me anything.'
            : 'OpenAI is connected. I can turn meetings into text now.',
      );
    }
  }

  // ------------------------------------------------------------- calendar

  List<CalendarEvent> _events = const [];
  DateTime? _calendarAt;
  bool _calendarOk = true;
  Timer? _calendarTimer;
  final Set<String> _announced = {};

  bool get _hasCalendar => _prefs?.getString('calendarUrl') != null;

  Future<void> _loadCalendar() async {
    final url = _prefs?.getString('calendarUrl');
    if (url == null) return;
    final now = DateTime.now();
    _calendarAt = now;
    try {
      final got = await GoogleCalendar(url).between(
        DateTime(now.year, now.month, now.day),
        DateTime(now.year, now.month, now.day + 2),
      );
      _calendarOk = true;
      if (mounted) setState(() => _events = got);
    } catch (_) {
      _calendarOk = false; // offline: keep the last events, try again soon
    }
  }

  /// Every half minute: refresh now and then, and warn before each event.
  Future<void> _calendarTick() async {
    if (!_hasCalendar) return;
    final now = DateTime.now();
    if (_calendarAt == null ||
        now.difference(_calendarAt!) > const Duration(minutes: 10)) {
      await _loadCalendar();
    }
    for (final e in _events) {
      if (e.allDay) continue;
      final left = e.start.difference(now);
      if (left > const Duration(minutes: 5) ||
          left < const Duration(minutes: -2) ||
          !_announced.add(e.id)) {
        continue;
      }
      final mins = (left.inSeconds / 60).ceil();
      final when = mins < 1 ? 'starting now' : 'in $mins min';
      _log('Reminded you about ${e.title}');
      await _runIn();
      if (e.link != null && _watcher.meeting == null) {
        await _ask(
          '${e.title} is $when. Shall I open the meeting? (yes / no)',
          () => _join(e),
        );
      } else {
        await _say('${e.title} is $when.');
      }
      return; // one at a time; the next tick handles the rest
    }
  }

  List<CalendarEvent> _eventsToday() {
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    return [
      for (final e in _events)
        if (e.start.isBefore(tomorrow) && e.end.isAfter(now)) e,
    ];
  }

  String _calendarLine() {
    if (!_calendarOk && _events.isEmpty) {
      return "I couldn't read your calendar just now.";
    }
    final today = _eventsToday();
    if (today.isEmpty) return 'Nothing else on your calendar today.';
    final show = [
      for (final e in today.take(4)) '${e.title}, ${e.clock}',
    ];
    return '${today.length} on your calendar: ${show.join('; ')}'
        '${today.length > 4 ? '; and ${today.length - 4} more' : ''}.';
  }

  Future<void> _join(CalendarEvent e) async {
    // Started directly, not through a command line: the link comes from an
    // invitation somebody else may have written.
    final ok = Platform.isAndroid
        ? await Phone.openUrl(e.link!)
        : await Process.start(
            Platform.isWindows ? 'rundll32' : 'xdg-open',
            [if (Platform.isWindows) 'url.dll,FileProtocolHandler', e.link!],
            mode: ProcessStartMode.detached,
          ).then((_) => true, onError: (_) => false);
    await _say(ok ? 'Opening ${e.title}.' : "I couldn't open the meeting.");
  }

  /// The calendar's name for the call that just started.
  String _meetingName(String found) {
    final now = DateTime.now();
    final code = RegExp(r'[a-z]{3}-[a-z]{4}-[a-z]{3}').firstMatch(found);
    CalendarEvent? hit;
    for (final e in _events) {
      if (e.allDay || e.link == null) continue;
      if (code != null && e.link!.contains(code.group(0)!)) return e.title;
      if (now.isAfter(e.start.subtract(const Duration(minutes: 10))) &&
          now.isBefore(e.end)) {
        hit = e;
      }
    }
    // A different code means a different call.
    return code == null ? hit?.title ?? found : found;
  }

  // ------------------------------------------------ watching and deciding

  Future<void> _startWatching() async {
    _driveSyncInstalled = _prefs?.getString('drivesyncPath') != null ||
        File(
          '${Platform.environment['LOCALAPPDATA']}'
          r'\Programs\DriveSync\drivesync.exe',
        ).existsSync();
    _watchTimer = Timer.periodic(const Duration(seconds: 5), (_) => _watch());
    _walkTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      // About every four minutes, when nothing else is going on.
      if (Random().nextInt(4) == 0) _stroll();
    });
  }

  Future<void> _watch() async {
    if (_watching) return;
    _watching = true;
    try {
      final s = await Pc.snapshot();
      if (s == null || !mounted) return;
      _pc = s;
      if (_meeting != null) {
        final r = await Pc.recordStatus();
        _recordedSeconds = (r['seconds'] as num?)?.toInt() ?? 0;
        if (r['recording'] != true && _meeting != null) {
          await _stopNotes(why: 'The recording stopped by itself');
        }
        if (!mounted) return;
      }
      final notices = _watcher.tick(
        s,
        DateTime.now(),
        driveSyncLive: _driveSyncLive,
        driveSyncInstalled: _driveSyncInstalled,
      );
      setState(() {});
      for (final (n, about) in notices) {
        await _decide(n, about);
      }
    } catch (e, st) {
      _recordError(e, st, show: false);
    } finally {
      _watching = false;
    }
  }

  /// What Aero does about a notice. By himself he only does things that are
  /// easy to undo; anything else he asks about first.
  Future<void> _decide(Notice n, String about) async {
    switch (n) {
      case Notice.meetingStarted:
        await _voice(_tts.stop);
        _log('Went quiet: $about started');
        if (_meeting != null) return;
        if (_auto && _autoNotes) {
          await _startNotes(_meetingName(about));
        } else {
          await _ask(
            'You are in a meeting. Shall I record it and take notes? (yes / no)',
            () => _startNotes(_meetingName(about)),
          );
        }
      case Notice.meetingEnded:
        _log('Meeting ended: $about');
        if (_meeting != null) await _stopNotes();
      case Notice.appFrozen:
        await _alert(
          '$about has stopped responding. Give it a minute; if it stays '
          'stuck, close it from Task Manager.',
        );
        _log('Warned you that $about was not responding');
      case Notice.lowDisk:
        _log('Warned you about low disk space ($about GB free)');
        if (_driveSyncLive) {
          await _runIn();
          await _ask(
            'Only $about GB is free on this PC. Shall I ask DriveSync to '
            'move big unused files to Google Drive? (yes / no)',
            () => _send('maintain'),
          );
        } else {
          await _alert(
            'Only $about GB is free on this PC. Open DriveSync and say '
            '"maintain" to make room.',
          );
        }
      case Notice.lowBattery:
        _log('Warned you about the battery ($about%)');
        await _alert('Battery is at $about%. Please plug in the charger.');
      case Notice.takeBreak:
        _log('Suggested a break after two hours');
        await _alert('Two hours without a break! Stretch for five minutes.');
      case Notice.driveSyncClosed:
        if (_quiet) return;
        if (_auto) {
          _log('Opened DriveSync, because it had been closed');
          await _openThing('drivesync');
        } else {
          await _ask(
            'DriveSync is closed, so nothing is backing up. Open it? (yes / no)',
            () => _openThing('drivesync'),
          );
        }
    }
  }

  Future<void> _alert(String text) async {
    await _runIn();
    await _say(text);
  }

  /// Asks a yes/no question; the answer comes by chat or mic.
  Future<void> _ask(String question, Future<void> Function() onYes) async {
    _askTimer?.cancel();
    _onYes = onYes;
    if (isDesktop && !await windowManager.isVisible()) await _runIn();
    const wait = Duration(minutes: 2);
    _askTimer = Timer(wait, () {
      _onYes = null;
      if (mounted) setState(() {});
    });
    await _show(AgentMessage('Aero', question), stay: wait);
  }

  void _log(String what) {
    final now = DateTime.now();
    final list = [
      ...?_prefs?.getStringList('decisions'),
      '${now.toIso8601String()}|$what',
    ];
    _prefs?.setStringList(
      'decisions',
      list.length > 100 ? list.sublist(list.length - 100) : list,
    );
  }

  String _decisionsToday() {
    final day = DateTime.now().toIso8601String().substring(0, 10);
    final today = [
      for (final d in _prefs?.getStringList('decisions') ?? const <String>[])
        if (d.startsWith(day)) '${d.substring(11, 16)} ${d.split('|').last}',
    ];
    if (today.isEmpty) return 'I have not decided anything on my own today.';
    final last = today.length > 6 ? today.sublist(today.length - 6) : today;
    return 'Today I did this: ${last.join('. ')}.';
  }

  /// A few steps along the screen and back.
  Future<void> _stroll() async {
    if (!_walks || _hidden || _running || _panelOpen || _quiet) return;
    if (_listening || _speaking || _onYes != null) return;
    if (await windowManager.isMinimized()) return;
    final start = await windowManager.getBounds();
    // Towards the middle of the screen, so he never leaves it.
    final steps = start.left > 200 ? -1 : 1;
    _running = true;
    try {
      Future<bool> walk(double from, double to) async {
        setState(() => _faceLeft = to < from);
        _hop.repeat(reverse: true);
        final n = ((to - from).abs() / 3).round();
        for (var i = 1; i <= n; i++) {
          final x = from + (to - from) * i / n;
          await windowManager.setPosition(Offset(x, start.top));
          await Future<void>.delayed(const Duration(milliseconds: 24));
          if (i % 15 == 0) {
            // You dragged him or opened him: leave him where he is.
            final b = await windowManager.getBounds();
            if (_panelOpen ||
                (b.left - x).abs() > 12 ||
                (b.top - start.top).abs() > 12) {
              return false;
            }
          }
        }
        await _hop.animateTo(0);
        return true;
      }

      final there = start.left + 170 * steps;
      if (!await walk(start.left, there)) return;
      await Future<void>.delayed(const Duration(milliseconds: 1800));
      final b = await windowManager.getBounds();
      if (_panelOpen || (b.left - there).abs() > 12) return;
      if (await walk(there, start.left)) {
        await windowManager.setPosition(start.topLeft);
      }
    } catch (e, st) {
      _recordError(e, st, show: false);
    } finally {
      _hop.animateTo(0);
      _running = false;
      if (mounted) setState(() => _faceLeft = false);
    }
  }

  // -------------------------------------------------------- meeting notes

  bool _writingUp = false;

  Future<void> _startNotes(String title) async {
    if (_meeting != null || _startingNotes) {
      await _say('I am already taking notes.');
      return;
    }
    if (_writingUp) {
      await _say('I am still writing up the last meeting. One minute.');
      return;
    }
    _startingNotes = true;
    try {
      await _voice(_tts.stop);
      if (_listening) await _toggleMic();
      final m = Meeting.create(title, DateTime.now());
      m.audio.parent.createSync(recursive: true);
      if (!await Pc.record(m.audio.path)) {
        await _say(
          Platform.isWindows
              ? "I couldn't start recording. Check that the disk isn't full."
              : 'Meeting notes work in Aero for Windows.',
        );
        return;
      }
      setState(() {
        _meeting = m;
        _recordedSeconds = 0;
      });
      _log('Started recording: $title');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final r = await Pc.recordStatus();
      final missing = r['mic'] != true
          ? ' I cannot hear your microphone, so only the others are recorded.'
          : r['sound'] != true
          ? ' I cannot hear the PC sound, so only you are recorded.'
          : '';
      await _show(
        AgentMessage(
          'Recording',
          'Taking notes.$missing Please tell everyone the meeting is being '
              'recorded. Type "note ..." to add your own.',
        ),
        stay: const Duration(seconds: 20),
      );
    } finally {
      _startingNotes = false;
    }
  }

  Future<void> _stopNotes({String? why}) async {
    final m = _meeting;
    if (m == null) {
      await _say('I am not recording anything.');
      return;
    }
    _meeting = null; // first, so it cannot be stopped twice
    final r = await Pc.stopRecording();
    if (mounted) setState(() {});
    final secs = (r['seconds'] as num?)?.toInt() ?? 0;
    final length = secs < 60 ? '$secs seconds' : '${secs ~/ 60} minutes';
    _log('Stopped recording after $length');
    await _say(
      '${why ?? 'Recording saved'} ($length). '
      '${_openAi == null ? '' : 'Writing the notes now.'}',
    );
    await _writeUp(m);
  }

  OpenAi? get _openAi {
    final k = _prefs?.getString('openAiKey');
    return k == null ? null : OpenAi(k);
  }

  /// Recording -> text -> notes and to-dos. Safe to run again later.
  Future<void> _writeUp(Meeting m) async {
    if (_writingUp) return;
    _writingUp = true;
    try {
      var transcript = m.text.existsSync() ? m.text.readAsStringSync() : null;
      if (transcript == null) {
        final ai = _openAi;
        if (ai == null) {
          m.write(
            missing:
                'Recording saved, not turned into text yet. Say "connect '
                'openai", then "transcribe last meeting".',
          );
          await _say(
            'To turn it into text, say "connect openai", then "transcribe '
            'last meeting".',
          );
          return;
        }
        final t = await ai.transcribe(m.audio);
        if (t.error != null) {
          m.write(
            missing: 'Could not make the text: ${t.error} Say "transcribe '
                'last meeting" to try again.',
          );
          await _say(
            '${t.error} The recording is safe. Say "transcribe last '
            'meeting" to try again.',
          );
          return;
        }
        transcript = t.text!;
        m.text.writeAsStringSync(transcript);
      }
      if (transcript.isEmpty) {
        m.write(missing: 'Nobody spoke in this recording.');
        await _say('I did not hear anyone speak in that recording.');
        return;
      }
      final c = _claude;
      if (c == null) {
        m.write(
          transcript: transcript,
          missing: 'No summary: Claude is not connected.',
        );
        await _say(
          'The meeting text is ready. Connect Claude to also get a summary '
          'and action items. Say "open meeting notes" to read it.',
        );
        return;
      }
      final r = await c.meeting(transcript, m.typed, userName: _userName);
      final sum = r.summary;
      m.write(
        summary: sum,
        transcript: transcript,
        missing: sum == null ? 'No summary: ${r.error}' : null,
      );
      if (sum == null) {
        await _say('The meeting text is ready, but no summary: ${r.error}');
        return;
      }
      final open = {for (final t in _openTodos) '${t['title']}'.toLowerCase()};
      final mine = [
        for (final a in sum.actions)
          if (a.mine && !open.contains(a.task.toLowerCase()))
            '${a.task}${a.due.isEmpty ? '' : ' (by ${a.due})'}',
      ];
      void add() {
        for (final t in mine) {
          _todos.add({'title': t, 'minutes': null, 'done': false});
        }
        _saveTodos();
      }

      if (mine.isNotEmpty && _auto) {
        add();
        _log('Added ${mine.length} to-dos from the meeting');
      }
      await _say(
        'Meeting notes are ready. ${sum.summary} '
        '${mine.isEmpty
            ? ''
            : _auto
            ? 'I added ${mine.length} of your tasks to the list. '
            : ''}'
        'Say "open meeting notes" to read them.',
      );
      if (mine.isNotEmpty && !_auto) {
        await _ask(
          'Add ${mine.length} tasks from the meeting to your list? (yes / no)',
          () async {
            add();
            await _say('Added.');
          },
        );
      }
    } catch (e, st) {
      _recordError(e, st, show: false);
      await _say('I could not write the notes: $e');
    } finally {
      _writingUp = false;
    }
  }

  /// Commands about meetings, open apps and his own decisions.
  Future<bool> _agentCommand(String lower) async {
    Future<void> set(String key, bool v, String said) async {
      await _prefs?.setBool(key, v);
      await _say(said);
    }

    switch (lower) {
      case 'connect openai':
        await _connect(KeyService.openAi);
      case 'connect calendar':
        await _connect(KeyService.calendar);
      case 'calendar':
        if (!_hasCalendar) {
          await _say('Your calendar is not connected. Say: connect calendar.');
        } else {
          await _loadCalendar();
          await _say(_calendarLine());
        }
      case 'join meeting':
        final next = _eventsToday().where((e) => e.link != null).firstOrNull;
        next == null
            ? await _say('I see no meeting link on your calendar today.')
            : await _join(next);
      case 'take notes':
        await _startNotes(_meetingName(_watcher.meeting ?? 'Meeting'));
      case 'stop notes':
        await _stopNotes();
      case 'transcribe':
        final m = _meeting == null ? Meeting.latest() : null;
        if (m == null) {
          await _say(
            _meeting != null
                ? 'The meeting is still going. Say "stop notes" first.'
                : 'There is no recorded meeting yet.',
          );
        } else {
          if (_openAi != null) await _say('Working on ${m.title}…');
          await _writeUp(m);
        }
      case 'open meeting notes':
        final m = _meeting ?? Meeting.latest();
        if (m == null || !m.notes.existsSync()) {
          await _say('There are no meeting notes yet.');
        } else {
          // Notepad can always open it; .md may have no program set.
          await Process.start(
            'notepad.exe',
            [m.notes.path],
            mode: ProcessStartMode.detached,
          );
          await _say('Opening the notes.');
        }
      case 'apps':
        final apps = _pc?.apps ?? const [];
        await _say(
          !Platform.isWindows
              ? 'I can only see open apps on Windows.'
              : apps.isEmpty
              ? 'No apps are open.'
              : '${apps.length} app${apps.length == 1 ? ' is' : 's are'} '
                    'open: ${apps.join(', ')}.',
        );
      case 'usage':
        final u = _watcher.usageLine();
        await _say(u.isEmpty ? 'I have not seen enough yet.' : 'Today: $u.');
      case 'decisions':
        await _say(_decisionsToday());
      case 'auto on':
        await set(
          'autoMode',
          true,
          'Okay, I will act on my own: go quiet in calls, open DriveSync and '
              'add your meeting tasks. I still ask before recording or '
              'moving files.',
        );
      case 'auto off':
        await set('autoMode', false, 'Okay, I will ask you first.');
      case 'auto notes on':
        await _prefs?.setBool('autoMode', true);
        await set(
          'autoNotes',
          true,
          'I will record every meeting from now on. Always tell the others. '
              'Say "auto notes off" to stop.',
        );
      case 'auto notes off':
        await set('autoNotes', false, 'I will ask before recording.');
      case 'walk on':
        await set('walks', true, 'I will stretch my legs now and then!');
        unawaited(
          Future.delayed(const Duration(seconds: 6), _stroll),
        );
      case 'walk off':
        await set('walks', false, 'Okay, I will stand still.');
      default:
        return false;
    }
    return true;
  }

  Future<void> _setDefault() async {
    if (await Phone.openAssistantSettings()) return;
    await _say(
      'Open Settings, search for "digital assistant app", and choose Aero.',
    );
  }

  Future<void> _startServer() async {
    try {
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        agentPort,
      );
      _server = server;
      setState(() => _serverStatus = 'listening on $agentPort');
      server.listen(_handle);
    } catch (e) {
      // Usually means another copy of the agent is already running.
      setState(() => _serverStatus = 'port $agentPort busy');
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      // Web pages must not be able to give Aero orders; apps on this PC
      // don't send an Origin.
      if (req.headers.value('origin') != null) {
        res.statusCode = HttpStatus.forbidden;
      } else if (req.method == 'GET' && req.uri.path == '/ping') {
        res.write('ok');
      } else if (req.method == 'POST' && req.uri.path == '/commands/take') {
        // DriveSync collects typed commands here every few seconds.
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(_commandQueue));
        _commandQueue.clear();
      } else if (req.method == 'POST' && req.uri.path == '/chat') {
        // Same as typing in the chat box: {"text": "remind me in 5 min to ..."}
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        await _send('${body['text'] ?? ''}');
        res.write('ok');
      } else if (req.method == 'POST' && req.uri.path == '/show') {
        await _summon();
        res.write('ok');
      } else if (req.method == 'POST' && req.uri.path == '/hide') {
        await _dismiss();
        res.write('ok');
      } else if (req.method == 'POST' && req.uri.path == '/status') {
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        if (body is Map<String, dynamic>) {
          final wasLive = _driveSyncLive;
          setState(() {
            _status = body;
            _statusAt = DateTime.now();
          });
          if (!wasLive) {
            _show(
              AgentMessage(
                'DriveSync',
                'Connected to DriveSync. I am watching everything now.',
              ),
            );
          }
        }
        res.write('ok');
      } else if (req.method == 'GET' && req.uri.path == '/status') {
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode({'live': _driveSyncLive, 'status': _status}));
      } else if (req.method == 'POST' && req.uri.path == '/say') {
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        final text = (body['text'] as String? ?? '').trim();
        if (text.isEmpty) {
          res.statusCode = HttpStatus.badRequest;
        } else {
          final app = (body['app'] as String? ?? 'App').trim();
          _show(
            AgentMessage(
              app,
              text.length > 400 ? text.substring(0, 400) : text,
            ),
          );
          res.write('ok');
        }
      } else {
        res.statusCode = HttpStatus.notFound;
      }
    } catch (_) {
      res.statusCode = HttpStatus.badRequest;
    }
    await res.close();
  }

  /// Speech is best-effort: a PC without a voice installed must not break
  /// the agent.
  Future<void> _voice(Future<dynamic> Function() call) async {
    try {
      await call();
    } catch (_) {}
  }

  /// The summon hotkey: Ctrl + Alt + Space. Press it anywhere to call the
  /// agent; press again to send him away.
  static final _summonKey = HotKey(
    key: PhysicalKeyboardKey.space,
    modifiers: [HotKeyModifier.control, HotKeyModifier.alt],
    scope: HotKeyScope.system,
  );

  Future<void> _registerHotkey() async {
    if (!isDesktop) return;
    try {
      await hotKeyManager.register(
        _summonKey,
        keyDownHandler: (_) async {
          if (await windowManager.isVisible()) {
            await _dismiss();
          } else {
            await _summon();
            await _toggleMic();
          }
        },
      );
    } catch (_) {
      // Another app owns the shortcut; /show and the tray still work.
    }
  }

  static const _greetings = [
    "Yes? I'm here!",
    'You called? What do you need?',
    'Hey! Ready when you are.',
  ];
  int _greet = 0;

  /// Brings the agent back on screen and greets with a quick status line.
  Future<void> _summon({String? reason}) async {
    if (isDesktop) {
      if (await windowManager.isVisible()) {
        if (await windowManager.isMinimized()) await windowManager.restore();
        await windowManager.setAlwaysOnTop(true);
      } else {
        await _runIn();
      }
    }
    final line = '${_greetings[_greet++ % _greetings.length]} ${_briefing()}';
    await _show(AgentMessage(reason ?? 'Aero', line));
  }

  static const _help =
      'Tap the mic or type. Say "what is left" or "kya bacha hai" for everything pending. I can: connect claude, ask claude <question>, plan my list, time, date, remind me in 10 min to <x>, '
      'add <task> [30 min], list, done <n>, pending, note <text>, notes, '
      'open <site or app>, security, virus scan, status, mute, hide. '
      'connect calendar, my meetings, join meeting. '
      'I also watch your PC: take notes, stop notes, meeting notes, apps, '
      'my day, decisions, auto on/off, walk on/off. '
      'With DriveSync open: backup, maintain, scan, storage, daily 9pm.';

  final List<String> _notes = [];
  final Completer<void> _loaded = Completer<void>();
  Future<void> get _loadDone =>
      _loaded.future.timeout(const Duration(seconds: 3), onTimeout: () {});

  Future<void> _loadSaved() async {
    try {
      final prefs = _prefs = await SharedPreferences.getInstance();
      _notes.addAll(prefs.getStringList('notes') ?? const []);
      final raw = prefs.getString('todos');
      if (raw != null) {
        _todos.addAll((jsonDecode(raw) as List).cast<Map<String, dynamic>>());
      }
      if (mounted) setState(() {});
    } catch (_) {
    } finally {
      if (!_loaded.isCompleted) _loaded.complete();
    }
  }

  void _saveNotes() => _prefs?.setStringList('notes', _notes);

  void _saveTodos() {
    _prefs?.setString('todos', jsonEncode(_todos));
    if (mounted) setState(() {});
  }

  List<Map<String, dynamic>> get _openTodos =>
      _todos.where((t) => t['done'] != true).toList();

  void _toggleTodo(Map<String, dynamic> t) {
    t['done'] = t['done'] != true;
    _saveTodos();
  }

  /// Mic: listen for one command, show what was heard, then run it.
  Future<void> _toggleMic() async {
    if (_listening) {
      await _voice(_stt.stop);
      setState(() => _listening = false);
      return;
    }
    await _voice(_tts.stop);
    try {
      _sttReady =
          _sttReady ||
          await _stt.initialize(
            onStatus: (status) {
              if ((status == 'done' || status == 'notListening') && mounted) {
                setState(() => _listening = false);
              }
            },
            onError: (_) {
              if (mounted) setState(() => _listening = false);
            },
          );
    } catch (_) {
      _sttReady = false;
    }
    if (!_sttReady) {
      await _say(
        isDesktop
            ? "I can't use the microphone. Check a mic is connected and "
                  'allowed in Windows Settings > Privacy > Microphone.'
            : "I can't use the microphone. Allow it in Settings > Apps > "
                  'Aero > Permissions.',
      );
      return;
    }
    setState(() {
      _listening = true;
      _heard = '';
    });
    try {
      await _stt.listen(
        onResult: (r) {
          setState(() => _heard = r.recognizedWords);
          if (r.finalResult) {
            setState(() => _listening = false);
            if (r.recognizedWords.trim().isNotEmpty) _send(r.recognizedWords);
          }
        },
        listenOptions: SpeechListenOptions(
          listenFor: const Duration(seconds: 15),
          pauseFor: const Duration(seconds: 3),
        ),
      );
    } catch (_) {
      setState(() => _listening = false);
    }
  }

  /// Opens a website, DriveSync, or any app/file, and says what went wrong
  /// if it can't.
  Future<void> _openThing(String target) async {
    final lower = target.toLowerCase().replaceAll(' ', '');
    if (Platform.isAndroid) {
      final site = target.contains('.') && !target.contains(' ');
      final ok =
          await Phone.openApp(target) ||
          site &&
              await Phone.openUrl(
                target.startsWith('http') ? target : 'https://$target',
              );
      await _say(
        ok ? 'Opening $target.' : "I can't find $target on this phone.",
      );
      return;
    }
    if (lower == 'drivesync' || lower == 'drivesyncapp') {
      final exe = await _findDriveSync();
      if (exe == null) {
        await _say(
          "I can't find DriveSync on this PC. Download it from the "
          'Releases page (DriveSync for Windows), unzip it, then say: '
          'set drivesync path C:\\path\\to\\drivesync.exe',
        );
        return;
      }
      try {
        await Process.start(
          exe,
          const [],
          mode: ProcessStartMode.detached,
          workingDirectory: File(exe).parent.path,
        );
        await _say('Opening DriveSync.');
      } catch (e) {
        await _say("DriveSync didn't start: $e");
      }
      return;
    }
    final looksLikeSite =
        target.contains('.') &&
        !target.contains(' ') &&
        !target.contains('\\') &&
        !RegExp(
          r'\.(exe|lnk|bat|txt|pdf|docx?)$',
          caseSensitive: false,
        ).hasMatch(target);
    final what = looksLikeSite && !target.startsWith('http')
        ? 'https://$target'
        : target;
    try {
      final r = Platform.isWindows
          ? await Process.run('cmd', ['/c', 'start', '', what])
          : await Process.run('xdg-open', [what]);
      final err = '${r.stderr}'.trim();
      if (r.exitCode != 0 || err.isNotEmpty) {
        await _say(
          "Couldn't open $target. Windows said: "
          '${err.isEmpty ? 'error code ${r.exitCode}' : err}',
        );
      } else {
        await _say('Opening $target.');
      }
    } catch (e) {
      await _say("Couldn't open $target: $e");
    }
  }

  /// Looks for DriveSync: a saved path, next to this app, the usual install
  /// folders, then the Start menu.
  Future<String?> _findDriveSync() async {
    final saved = _prefs?.getString('drivesyncPath');
    if (saved != null && File(saved).existsSync()) return saved;
    if (!Platform.isWindows) return null;
    final env = Platform.environment;
    final here = File(Platform.resolvedExecutable).parent;
    final candidates = [
      '${here.parent.path}\\DriveSync-windows\\drivesync.exe',
      '${here.path}\\drivesync.exe',
      '${env['USERPROFILE']}\\Downloads\\DriveSync-windows\\drivesync.exe',
      '${env['USERPROFILE']}\\Desktop\\DriveSync-windows\\drivesync.exe',
      '${env['LOCALAPPDATA']}\\Programs\\DriveSync\\drivesync.exe',
      '${env['ProgramFiles']}\\DriveSync\\drivesync.exe',
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) {
        await _prefs?.setString('drivesyncPath', c);
        return c;
      }
    }
    // Other drives (D:, E:, F:, ...): look up to two folders deep, e.g.
    // F:\drivesync\drivesync.exe or F:\New folder\drivesync\drivesync.exe.
    for (final letter in 'CDEFGHIJKLMNOPQRSTUVWXYZ'.split('')) {
      final root = Directory('$letter:\\');
      if (!root.existsSync()) continue;
      final hit = _findExe(root, depth: 2);
      if (hit != null) {
        await _prefs?.setString('drivesyncPath', hit);
        return hit;
      }
    }
    try {
      final r = await Process.run('where', [
        '/r',
        '${env['USERPROFILE']}',
        'drivesync.exe',
      ]);
      final first = '${r.stdout}'.split(RegExp(r'\r?\n')).first.trim();
      if (r.exitCode == 0 && first.isNotEmpty && File(first).existsSync()) {
        await _prefs?.setString('drivesyncPath', first);
        return first;
      }
    } catch (_) {}
    return null;
  }

  String? _findExe(Directory dir, {required int depth}) {
    try {
      final direct = File('${dir.path}${Platform.pathSeparator}drivesync.exe');
      if (direct.existsSync()) return direct.path;
      if (depth == 0) return null;
      for (final e in dir.listSync(followLinks: false)) {
        if (e is! Directory) continue;
        final name = e.path.split(Platform.pathSeparator).last.toLowerCase();
        if (name.startsWith(r'$') ||
            name == 'windows' ||
            name.startsWith('program') ||
            name == 'system volume information') {
          continue;
        }
        final hit = _findExe(e, depth: depth - 1);
        if (hit != null) return hit;
      }
    } catch (_) {}
    return null;
  }

  /// Reads Windows Defender's status. The assistant doesn't replace an
  /// antivirus; it keeps an eye on the one Windows already has.
  Future<void> _securityCheck() async {
    if (!Platform.isWindows) {
      await _say('The security check works on Windows.');
      return;
    }
    try {
      final r = await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        'Get-MpComputerStatus | Select-Object AntivirusEnabled,'
            'RealTimeProtectionEnabled,AntivirusSignatureAge,QuickScanAge '
            '| ConvertTo-Json',
      ]);
      final m = jsonDecode('${r.stdout}') as Map<String, dynamic>;
      final problems = <String>[
        if (m['AntivirusEnabled'] != true) 'antivirus is OFF',
        if (m['RealTimeProtectionEnabled'] != true)
          'real-time protection is OFF',
        if (((m['AntivirusSignatureAge'] as num?) ?? 0) > 3)
          'virus definitions are ${m['AntivirusSignatureAge']} days old',
        if (((m['QuickScanAge'] as num?) ?? 0) > 7)
          'last quick scan was ${m['QuickScanAge']} days ago',
      ];
      await _say(
        problems.isEmpty
            ? 'You are protected: Windows Defender is on, with real-time '
                  'protection and fresh virus definitions.'
            : 'Warning: ${problems.join(', ')}. Say "virus scan" to open '
                  'Windows Security.',
      );
    } catch (_) {
      await _say(
        "I couldn't read Windows Defender's status. Say "
        '"virus scan" to open Windows Security.',
      );
    }
  }

  /// Personal-assistant commands that work on their own, without DriveSync.
  /// Returns true when handled.
  Future<bool> _personal(String text) async {
    final lower = text.toLowerCase();
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');

    if (RegExp(r'^(time|what.*time.*)$').hasMatch(lower)) {
      final h = now.hour % 12 == 0 ? 12 : now.hour % 12;
      await _say('It is $h:${two(now.minute)} ${now.hour < 12 ? 'AM' : 'PM'}.');
      return true;
    }
    if (RegExp(r'^(date|today|what.*(date|day).*)$').hasMatch(lower)) {
      const days = [
        'Monday',
        'Tuesday',
        'Wednesday',
        'Thursday',
        'Friday',
        'Saturday',
        'Sunday',
      ];
      const months = [
        'January',
        'February',
        'March',
        'April',
        'May',
        'June',
        'July',
        'August',
        'September',
        'October',
        'November',
        'December',
      ];
      await _say(
        'Today is ${days[now.weekday - 1]}, ${now.day} '
        '${months[now.month - 1]} ${now.year}.',
      );
      return true;
    }
    final remind = RegExp(
      r'^remind me in (\d+)\s*(s|sec|secs|seconds|m|min|mins|minutes|h|hr|hrs|hours?)\s+(?:to\s+)?(.+)$',
    ).firstMatch(lower);
    if (remind != null) {
      final n = int.parse(remind.group(1)!);
      final unit = remind.group(2)!;
      final d = unit.startsWith('h')
          ? Duration(hours: n)
          : unit.startsWith('s')
          ? Duration(seconds: n)
          : Duration(minutes: n);
      final what = text.substring(text.length - remind.group(3)!.length);
      final entry = (at: now.add(d), what: what);
      _reminders.add(entry);
      Timer(d, () async {
        _reminders.remove(entry);
        await _runIn();
        await _show(AgentMessage('Reminder', 'Hey! Time to $what.'));
      });
      await _say(
        'Okay, I will remind you in $n ${unit.startsWith('h')
            ? 'hours'
            : unit.startsWith('s')
            ? 'seconds'
            : 'minutes'}.',
      );
      return true;
    }
    final open = RegExp(
      r'^(?:open|start|launch|run)\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(text);
    if (open != null) {
      await _openThing(open.group(1)!.trim());
      return true;
    }
    // Accept a DriveSync location however it's pasted: "set drivesync path
    // F:\\x\\drivesync.exe", just the path, a folder, quotes or backticks,
    // even wrapped across lines.
    final pathText = text
        .replaceAll(RegExp(r'[`"]'), ' ')
        .replaceAll(RegExp(r'\s*\\\s*'), '\\');
    final pathMatch = RegExp(
      r'([A-Za-z]:\\[^<>|?*\r\n]*?drivesync)(\.exe)?(?![A-Za-z0-9_-])',
      caseSensitive: false,
    ).firstMatch(pathText);
    if (pathMatch != null) {
      var path = pathMatch.group(0)!.trim();
      if (Directory(path).existsSync()) path = '$path\\drivesync.exe';
      if (File(path).existsSync()) {
        await _prefs?.setString('drivesyncPath', path);
        await _say('Saved! DriveSync is at $path. Opening it now.');
        await _openThing('drivesync');
      } else {
        await _say(
          "I can't find DriveSync at $path. Check the folder and "
          'that drivesync.exe is inside it.',
        );
      }
      return true;
    }
    if (await _agentCommand(lower)) return true;
    if (lower == 'connect claude') {
      await _connectClaude();
      return true;
    }
    final callMe = RegExp(
      r'^(?:call me|my name is)\s+(\S.{0,30})$',
      caseSensitive: false,
    ).firstMatch(text.trim());
    if (callMe != null) {
      final n = callMe
          .group(1)!
          .trim()
          .split(RegExp(r'\s+'))
          .map((w) => w[0].toUpperCase() + w.substring(1))
          .join(' ');
      await _prefs?.setString('userName', n);
      await _say('Good to meet you, $n. I will remember that.');
      return true;
    }
    if (lower == 'briefing') {
      await _say(_briefing());
      return true;
    }
    final nudge = RegExp(r'^nudge (\d+|off)$').firstMatch(lower);
    if (nudge != null) {
      final v = nudge.group(1)!;
      final mins = v == 'off' ? 0 : int.parse(v).clamp(5, 24 * 60);
      await _prefs?.setInt('nudgeMinutes', mins);
      _scheduleNudge();
      await _say(
        mins == 0
            ? 'Okay, no more check-ins. Say "what is left" any time.'
            : 'Done. I will check in every $mins minutes.',
      );
      return true;
    }
    final key = RegExp(
      r'^(?:set )?claude (?:api )?key\s+(\S+)$',
      caseSensitive: false,
    ).firstMatch(text);
    if (key != null) {
      final k = key.group(1)!.trim();
      // Never keep the key in the chat: it would be shown and sent along.
      _chat.removeWhere((m) => m.$2.contains(k));
      if (!k.startsWith('sk-ant-')) {
        await _say(
          'That does not look like a Claude API key (they start with sk-ant-).',
        );
      } else {
        await _prefs?.setString('claudeKey', k);
        await _say(
          'Saved your Claude key on this device. Now try: ask claude what should I do first today?',
        );
      }
      return true;
    }
    final ask = RegExp(
      r'^(?:ask claude|claude)[,:]?\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(text);
    if (ask != null) {
      await _askClaude(ask.group(1)!);
      return true;
    }
    if (lower == 'plan my list') {
      await _planWithClaude();
      return true;
    }
    final add = RegExp(
      r'^(?:add|todo)\s+(.+?)(?:\s+(\d+)\s*(?:m|min|mins|minutes))?$',
      caseSensitive: false,
    ).firstMatch(text);
    if (add != null) {
      final minutes = int.tryParse(add.group(2) ?? '');
      _todos.add({'title': add.group(1), 'minutes': minutes, 'done': false});
      _saveTodos();
      await _say(
        'Added "${add.group(1)}" to your to-do list'
        '${minutes != null ? ', about $minutes minutes' : ''}.',
      );
      return true;
    }
    if (RegExp(r'^(list|todos?|to ?do list|(read )?my list|read list)$')
        .hasMatch(lower)) {
      final open = _openTodos;
      if (open.isEmpty) {
        await _say('Your to-do list is empty. Nice work!');
      } else {
        final total = open.fold<int>(
          0,
          (a, t) => a + ((t['minutes'] as num?)?.toInt() ?? 0),
        );
        final items = [
          for (var i = 0; i < open.length; i++)
            '${i + 1}. ${open[i]['title']}'
                '${open[i]['minutes'] != null ? ', ${open[i]['minutes']} minutes' : ''}',
        ];
        await _say(
          'You have ${open.length} tasks. ${items.join('. ')}.'
          '${total > 0 ? ' About $total minutes in total.' : ''}',
        );
      }
      return true;
    }
    final done = RegExp(r'^done\s+(\d+)$').firstMatch(lower);
    if (done != null) {
      final open = _openTodos;
      final n = int.parse(done.group(1)!);
      if (n < 1 || n > open.length) {
        await _say('There is no task number $n.');
      } else {
        _toggleTodo(open[n - 1]);
        await _say('Great, "${open[n - 1]['title']}" is done!');
      }
      return true;
    }
    if (lower == 'clear done') {
      _todos.removeWhere((t) => t['done'] == true);
      _saveTodos();
      await _say('Cleared finished tasks.');
      return true;
    }
    if (RegExp(
      r'^(pending|do (all )?(the )?pending( work)?|do everything|what.*pending.*)$',
    ).hasMatch(lower)) {
      final open = _openTodos.length;
      if (_driveSyncLive) _commandQueue.add('pending');
      await _say(
        '${open == 0 ? 'No tasks on your list. ' : 'You have $open tasks on your list; say "list" to hear them. '}'
        '${_driveSyncLive ? 'I asked DriveSync to finish its pending backups.' : 'Open DriveSync and I will finish its pending backups too.'}',
      );
      return true;
    }
    if (RegExp(
      r'^(security|security check|am i (safe|protected).*|protection)$',
    ).hasMatch(lower)) {
      await _securityCheck();
      return true;
    }
    if (RegExp(r'^(virus scan|scan (for )?(virus|viruses|malware))$')
        .hasMatch(lower)) {
      if (Platform.isWindows) {
        await Process.run('cmd', [
          '/c',
          'start',
          '',
          'windowsdefender://threat',
        ]);
      }
      await _say(
        'Opening Windows Security. Click Quick scan to check for viruses.',
      );
      return true;
    }
    if (RegExp(
      r'^(maintain|maintain (my )?(disk|drive|hard ?disk)|free (up )?space|clean ?up|upload unused( files)?)$',
    ).hasMatch(lower)) {
      if (!_driveSyncLive) {
        await _say(
          'Open DriveSync and I will move your unused big files '
          'to Google Drive.',
        );
      } else {
        _commandQueue.add('maintain');
        await _say(
          'On it! Finding big unused files and moving them to '
          'Google Drive.',
        );
      }
      return true;
    }
    final note = RegExp(r'^note\s+(.+)$').firstMatch(text);

    if (note != null && _meeting != null) {
      _meeting!
        ..addNote(note.group(1)!, now)
        ..write(missing: 'This meeting is still being recorded.');
      await _say('Added to the meeting notes.');
      return true;
    }
    if (note != null) {
      _notes.add(note.group(1)!);
      _saveNotes();
      await _say('Noted. You have ${_notes.length} notes.');
      return true;
    }
    if (lower == 'notes') {
      await _say(
        _notes.isEmpty
            ? 'You have no notes yet. Say: note buy milk'
            : 'Your notes: ${[for (var i = 0; i < _notes.length; i++) '${i + 1}. ${_notes[i]}'].join('. ')}.',
      );
      return true;
    }
    if (RegExp(r'^(hi|hello|hey)\b').hasMatch(lower)) {
      await _say('Hi! What can I do for you? Type help to see my skills.');
      return true;
    }
    if (RegExp(r'^(thanks|thank you)').hasMatch(lower)) {
      await _say("You're welcome!");
      return true;
    }
    return false;
  }

  Future<void> _say(String text) => _show(AgentMessage('Aero', text));

  /// Handles what you type in the chat box. Agent-only commands run here;
  /// the rest go to DriveSync, which picks them up within a few seconds.
  /// A task the assistant offered to add, waiting for "yes" or "no".
  String? _offeredTask;

  Future<void> _send(String raw) async {
    final said = raw.trim();
    if (said.isEmpty) return;
    _input.clear();
    setState(() => _chat.add((true, said)));

    // Answer to something Aero asked ("Shall I take notes?").
    final onYes = _onYes;
    _onYes = null;
    _askTimer?.cancel();
    if (onYes != null) {
      final reply = said.toLowerCase().replaceAll(RegExp(r'[^a-zऀ-ॿ ]'), '');
      if (RegExp(
        r'^\s*((yes|yeah|yep|sure|ok|okay|please|do it|haan?|ha|ji|y)\b|हाँ|हां)',
      ).hasMatch(reply)) {
        return onYes();
      }
      if (RegExp(r'^\s*((no|nope|nah|dont|nahi|n)\b|नहीं)').hasMatch(reply)) {
        await _say('Okay, I will leave it.');
        return;
      }
    }

    // Answer to "Shall I add it to your to-do list?"
    final offered = _offeredTask;
    _offeredTask = null;
    if (offered != null) {
      final reply = said
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z ]'), '')
          .trim();
      if (RegExp(r'^(yes|yeah|yep|sure|ok|okay|please|do it|add it|y)\b')
          .hasMatch(reply)) {
        return _send('add $offered');
      }
      if (RegExp(r'^(no|nope|nah|dont|n)\b').hasMatch(reply)) {
        await _say('Okay, I will leave it.');
        return;
      }
    }

    // Every message is analysed first: a command (however it's worded) is
    // turned into the assistant's own command words; anything else is a
    // conversation.
    final command = understand(said);
    if (command == null) {
      await _converse(said);
      return;
    }
    if (_chat.isNotEmpty) _chat.removeLast();
    setState(() => _chat.add((true, said)));
    final text = command;
    final lower = text.toLowerCase();
    if (lower == 'help' || lower == '?') {
      await _show(AgentMessage('Aero', _help));
    } else if (lower == 'hide') {
      await _dismiss();
    } else if (lower == 'mute') {
      setState(() => _muted = true);
      await _show(AgentMessage('Aero', 'Muted. I will only show bubbles.'));
    } else if (lower == 'unmute') {
      setState(() => _muted = false);
      await _show(AgentMessage('Aero', "I'm back with my voice!"));
    } else if (lower == 'update' || lower == 'check for updates') {
      await _say('Checking for updates...');
      await _autoUpdate(manual: true);
    } else if (lower == 'status') {
      await _summon(reason: 'Aero');
    } else if (await _personal(text)) {
      // Handled by the assistant itself.
    } else if (!_driveSyncLive) {
      await _say(
        "I don't know that one yet. Type help to see what I can do. "
        '(Backup and to-do commands need DriveSync open.)',
      );
    } else {
      _commandQueue.add(text);
      await _say('Okay, asking DriveSync...');
    }
  }

  Claude? get _claude {
    final k = _prefs?.getString('claudeKey');
    return k == null ? null : Claude(k);
  }

  static const _needKey = 'Claude is not connected yet. Say: connect claude.';

  static const _wait = 'Thinking…';
  bool _thinking = false;

  Future<void> _askClaude(String question) async {
    final c = _claude;
    if (c == null) {
      await _say(_needKey);
      return;
    }
    if (_thinking) return;
    setState(() => _thinking = true);
    await _show(AgentMessage('Aero', _wait), speak: false);
    try {
      c.context = [
        if (_userName != null) 'The user is called $_userName.',
        'Now: ${DateTime.now()}.',
        'Pending right now: ${_briefing()}',
        if (_pc != null) 'Apps open now: ${_pc!.apps.join(', ')}.',
        if (_watcher.usageLine().isNotEmpty)
          'Time per app today: ${_watcher.usageLine()}.',
      ].join(' ');
      // Recent conversation gives Claude context; the question is last.
      final history = [
        ..._chat.reversed
            .where((m) => m.$2 != _wait)
            .take(10)
            .toList()
            .reversed,
      ];
      if (history.isEmpty || history.last.$2 != question) {
        history.add((true, question));
      }
      final reply = await c.chat(history);
      await _show(AgentMessage('Aero', reply));
    } finally {
      if (mounted) setState(() => _thinking = false);
    }
  }

  Future<void> _planWithClaude() async {
    final c = _claude;
    if (c == null) {
      await _say(_needKey);
      return;
    }
    final open = _openTodos;
    if (open.isEmpty) {
      await _say('Your to-do list is empty, nothing to plan.');
      return;
    }
    await _say('Asking Claude to plan your ${open.length} tasks…');
    final plan = await c.plan([for (final t in open) '${t['title']}']);
    if (plan == null) {
      await _say("Claude couldn't make a plan right now. Try again in a bit.");
      return;
    }
    plan.minutes.forEach((n, mins) {
      if (n >= 1 && n <= open.length) open[n - 1]['minutes'] = mins;
    });
    final ordered = [
      for (final n in plan.order)
        if (n >= 1 && n <= open.length) open[n - 1],
    ];
    if (ordered.length == open.length) {
      _todos
        ..removeWhere((t) => t['done'] != true)
        ..insertAll(0, ordered);
    }
    _saveTodos();
    final total = open.fold<int>(
      0,
      (a, t) => a + ((t['minutes'] as num?)?.toInt() ?? 0),
    );
    await _show(
      AgentMessage('Claude', '${plan.summary} (about $total minutes in total)'),
    );
  }

  /// Replies to messages that aren't commands.
  Future<void> _converse(String said) async {
    // With Claude connected, anything Aero doesn't understand goes to Claude.
    if (_claude != null) {
      await _askClaude(said);
      return;
    }
    final t = said.toLowerCase().replaceAll(RegExp(r"[^a-z0-9' ]"), '').trim();
    const smallTalk = {
      r'^how are (you|u)':
          "I'm doing great, thanks for asking! How can I help?",
      r'^(who|what) are (you|u)':
          "I'm your personal assistant. I keep your to-do list, remind you, "
          'watch DriveSync and keep an eye on your PC.',
      r'^(what is|whats) your name': "I'm Aero!",
      r'^(good night|gn)': 'Good night! Sleep well.',
      r'^(i love you|love you)': "That's sweet! I'm always here for you.",
      r'^(ok|okay|cool|nice|great|good|fine|alright)$': '👍',
      r'^(sorry)': 'No problem at all!',
    };
    for (final e in smallTalk.entries) {
      if (RegExp(e.key).hasMatch(t)) {
        await _say(e.value);
        return;
      }
    }
    // Short statements are often things to do: offer to save them.
    final words = t.split(' ').where((w) => w.isNotEmpty).length;
    if (words >= 2 && words <= 10 && !said.contains('?')) {
      _offeredTask = said.replaceAll(RegExp(r'[.!]+$'), '');
      await _say(
        'Got it. Shall I add "$_offeredTask" to your to-do list? '
        '(yes / no)',
      );
      return;
    }
    await _say(
      "I'm not sure what you mean. I understand things like "
      '"remind me in 10 minutes to stretch", "back up my files", '
      '"what time is it" or "add buy milk". Type help for more.',
    );
  }

  bool _updating = false;

  Future<void> _autoUpdate({bool manual = false}) async {
    if (_updating || _quiet || _writingUp) return;
    _updating = true;
    try {
      final next = await Updater.check();
      if (next == null) {
        if (manual) await _say("You're on the newest version.");
        return;
      }
      await _say(
        'A new version is ready. Updating myself, back in a few seconds!',
      );
      await Future<void>.delayed(const Duration(seconds: 4));
      final error = await Updater.install();
      if (error != null) {
        await _say('Update failed: $error');
        return;
      }
      await _server?.close(force: true);
      await hotKeyManager.unregisterAll();
      exit(0); // the updater replaces the files and restarts me
    } finally {
      _updating = false;
    }
  }

  Future<void> _dismiss() async {
    await _voice(_tts.stop);
    if (isDesktop) {
      _home = await windowManager.getBounds();
      await windowManager.hide();
      if (mounted) setState(() => _hidden = true);
    }
  }

  Future<void> _show(
    AgentMessage m, {
    bool speak = true,
    Duration stay = const Duration(seconds: 12),
  }) async {
    _chat.add((false, m.text));
    if (_chat.length > 50) _chat.removeAt(0);
    setState(() {
      _current = m;
      _last = m;
    });
    _hide?.cancel();
    _hide = Timer(stay, () {
      if (mounted) setState(() => _current = null);
    });
    if (!_muted && speak && !_quiet) {
      await _voice(_tts.stop);
      await _voice(() => _tts.speak(m.text));
    }
  }

  Future<void> _menu(Offset at) async {
    final choice = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        PopupMenuItem(value: 'mute', child: Text(_muted ? 'Unmute' : 'Mute')),
        PopupMenuItem(enabled: false, child: Text('Server: $_serverStatus')),
        PopupMenuItem(
          enabled: false,
          child: Text(
            _driveSyncLive ? 'DriveSync: connected' : 'DriveSync: not running',
          ),
        ),
        const PopupMenuItem(
          value: 'hide',
          child: Text('Hide (Ctrl+Alt+Space to call me)'),
        ),
        const PopupMenuItem(value: 'quit', child: Text('Quit agent')),
      ],
    );
    if (choice == 'mute') {
      setState(() => _muted = !_muted);
      if (_muted) await _voice(_tts.stop);
    } else if (choice == 'hide') {
      await _dismiss();
    } else if (choice == 'quit') {
      if (_meeting != null) {
        final m = _meeting!;
        _meeting = null;
        await Pc.stopRecording();
        m.write(
          missing: 'Aero was closed. Say "transcribe last meeting" to finish.',
        );
      }
      await _server?.close(force: true);
      if (isDesktop) {
        await hotKeyManager.unregisterAll();
        await windowManager.close();
      } else {
        exit(0);
      }
    }
  }

  @override
  void dispose() {
    _hide?.cancel();
    _staleCheck?.cancel();
    _input.dispose();
    _server?.close(force: true);
    _voice(_tts.stop);
    _bob.dispose();
    _hop.dispose();
    _nudgeTimer?.cancel();
    _watchTimer?.cancel();
    _walkTimer?.cancel();
    _askTimer?.cancel();
    _calendarTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final m = _listening
        ? AgentMessage(
            '🎤 Listening…',
            _heard.isEmpty ? 'Say a command, e.g. "what time is it"' : _heard,
          )
        : _current;
    if (!isDesktop) {
      if (!_panelOpen) {
        return AssistantHud(
          mode: _listening
              ? CoreMode.listening
              : _thinking
              ? CoreMode.thinking
              : _speaking
              ? CoreMode.speaking
              : CoreMode.idle,
          heard: _heard,
          reply: _last?.text,
          openTasks: _openTodos.length,
          claudeConnected: _claude != null,
          isDefaultAssistant: _isDefault,
          onMic: _toggleMic,
          onSend: _send,
          onOpenPanel: _togglePanel,
          onConnectClaude: _connectClaude,
          onSetDefault: _setDefault,
        );
      }
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _togglePanel();
        },
        child: Scaffold(
          body: SafeArea(
            child: _MonitorPanel(
              live: _driveSyncLive,
              status: _status,
              at: _statusAt,
              onClose: _togglePanel,
              chat: _chat,
              input: _input,
              onSend: _send,
              listening: _listening,
              onMic: _toggleMic,
              todos: _todos,
              onToggleTodo: _toggleTodo,
            ),
          ),
        ),
      );
    }
    return Scaffold(
      body: Column(
        children: [
          if (_panelOpen)
            Expanded(
              child: _MonitorPanel(
                live: _driveSyncLive,
                status: _status,
                at: _statusAt,
                onClose: _togglePanel,
                chat: _chat,
                input: _input,
                onSend: _send,
                listening: _listening,
                onMic: _toggleMic,
                todos: _todos,
                onToggleTodo: _toggleTodo,
                pc: _pc,
                usage: _watcher.usageLine(),
              ),
            ),
          SizedBox(
            height: _small.height,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: AnimatedOpacity(
                    opacity: m == null ? 0 : 1,
                    duration: const Duration(milliseconds: 250),
                    child: m == null
                        ? const SizedBox.shrink()
                        : Container(
                            margin: const EdgeInsets.only(bottom: 40, right: 4),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(16),
                              boxShadow: const [
                                BoxShadow(blurRadius: 8, color: Colors.black26),
                              ],
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  m.app,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: scheme.onPrimaryContainer,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  m.text,
                                  maxLines: 4,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: scheme.onPrimaryContainer,
                                  ),
                                ),
                                if (_onYes != null)
                                  Row(
                                    children: [
                                      TextButton(
                                        onPressed: () => _send('yes'),
                                        child: const Text('Yes'),
                                      ),
                                      TextButton(
                                        onPressed: () => _send('no'),
                                        child: const Text('No'),
                                      ),
                                    ],
                                  ),
                              ],
                            ),
                          ),
                  ),
                ),
                if (_meeting != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: ActionChip(
                      tooltip: 'Recording. Click to stop.',
                      backgroundColor: Colors.red,
                      labelStyle: const TextStyle(color: Colors.white),
                      label: Text(
                        '● ${_recordedSeconds ~/ 60}:'
                        '${(_recordedSeconds % 60).toString().padLeft(2, '0')}',
                      ),
                      onPressed: _stopNotes,
                    ),
                  ),
                // Drag him anywhere; tap to repeat; right-click for the menu.
                GestureDetector(
                  onPanStart: isDesktop ? (_) => windowManager.startDragging() : null,
                  onTap: _togglePanel,
                  onDoubleTap: () {
                    final last = _last;
                    if (last != null) _show(last);
                  },
                  onSecondaryTapDown: (d) => _menu(d.globalPosition),
                  onLongPressStart: (d) => _menu(d.globalPosition),
                  child: AnimatedBuilder(
                    animation: Listenable.merge([_bob, _hop]),
                    builder: (context, child) => Transform.translate(
                      offset: Offset(0, -8 * _bob.value - 14 * _hop.value),
                      child: Transform.rotate(
                        angle: _running ? (_hop.value - 0.5) * 0.18 : 0,
                        child: child,
                      ),
                    ),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 300),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: _listening
                            ? const [
                                BoxShadow(
                                  color: Color(0xAA2196F3),
                                  blurRadius: 30,
                                  spreadRadius: 6,
                                ),
                              ]
                            : const [],
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: LiveMascot(
                          height: 170,
                          active: !_hidden,
                          faceLeft: _faceLeft,
                          mood: _listening
                              ? MascotMood.listening
                              : _thinking || _writingUp
                              ? MascotMood.thinking
                              : _speaking
                              ? MascotMood.speaking
                              : MascotMood.idle,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Everything DriveSync reports, at a glance.
class _MonitorPanel extends StatelessWidget {
  const _MonitorPanel({
    required this.live,
    required this.status,
    required this.at,
    required this.onClose,
    required this.chat,
    required this.input,
    required this.onSend,
    required this.listening,
    required this.onMic,
    required this.todos,
    required this.onToggleTodo,
    this.pc,
    this.usage = '',
  });

  final PcSnapshot? pc;
  final String usage;

  final bool listening;
  final VoidCallback onMic;
  final List<Map<String, dynamic>> todos;
  final ValueChanged<Map<String, dynamic>> onToggleTodo;

  final List<(bool, String)> chat;
  final TextEditingController input;
  final ValueChanged<String> onSend;
  final bool live;
  final Map<String, dynamic>? status;
  final DateTime? at;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = status;
    Widget row(IconData icon, String label, String value, {Color? color}) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Icon(icon, size: 18, color: color ?? theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(child: Text(label)),
              Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
            ],
          ),
        );

    final children = <Widget>[
      Row(
        children: [
          Icon(Icons.circle, size: 12, color: live ? Colors.green : Colors.red),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              live ? 'DriveSync connected' : 'DriveSync not running',
              style: theme.textTheme.titleMedium,
            ),
          ),
          IconButton(
            onPressed: onClose,
            icon: const Icon(Icons.close),
            tooltip: 'Close',
          ),
        ],
      ),
    ];

    if (s == null) {
      children.add(
        const Padding(
          padding: EdgeInsets.all(12),
          child: Text(
            'Open DriveSync on this PC and I will start monitoring it.',
          ),
        ),
      );
    } else {
      final failed = (s['failed'] as num?)?.toInt() ?? 0;
      final drivePct = s['driveUsedPercent'] as num?;
      children.addAll([
        const Divider(),
        row(Icons.computer, 'Device', '${s['device'] ?? '-'}'),
        row(Icons.wifi, 'Internet', '${s['link'] ?? '-'}'),
        row(
          Icons.cloud,
          'Google Drive',
          s['driveConnected'] == true
              ? '${s['driveAccount'] ?? 'connected'}'
              : 'not connected',
        ),
        if (drivePct != null)
          row(
            Icons.pie_chart,
            'Drive used',
            '$drivePct%',
            color: drivePct >= 90 ? Colors.red : null,
          ),
        const Divider(),
        row(
          Icons.cloud_upload,
          'Backup',
          s['backupRunning'] == true ? 'running' : 'idle',
        ),
        row(Icons.check_circle, 'Uploaded', '${s['done'] ?? 0}'),
        row(Icons.schedule, 'Waiting', '${s['pending'] ?? 0}'),
        row(
          Icons.error,
          'Failed',
          '$failed',
          color: failed > 0 ? Colors.red : null,
        ),
        row(Icons.alarm, 'Daily backup', '${s['dailyBackup'] ?? 'off'}'),
        if (s['lastRun'] != null)
          row(
            Icons.history,
            'Last backup',
            _ago(DateTime.tryParse('${s['lastRun']}')),
          ),
        const Divider(),
        for (final v in (s['volumes'] as List? ?? const []))
          row(
            Icons.storage,
            '${v['label']}',
            '${v['usedPercent']}% full',
            color: ((v['usedPercent'] as num?) ?? 0) >= 90 ? Colors.red : null,
          ),
        const Divider(),
        if (at != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Updated ${_ago(at)}',
              style: theme.textTheme.bodySmall,
            ),
          ),
      ]);
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [BoxShadow(blurRadius: 10, color: Colors.black26)],
      ),
      child: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(14),
              children: [
                children.first,
                Text(
                  'My To-Do (${todos.where((t) => t['done'] != true).length})',
                  style: theme.textTheme.titleSmall,
                ),
                if (todos.isEmpty)
                  const Text('Say or type: add Call mom 10 min'),
                for (final t in todos)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: t['done'] == true,
                    onChanged: (_) => onToggleTodo(t),
                    title: Text(
                      '${t['title']}',
                      style: t['done'] == true
                          ? const TextStyle(
                              decoration: TextDecoration.lineThrough,
                            )
                          : null,
                    ),
                    subtitle: t['minutes'] == null
                        ? null
                        : Text('About ${t['minutes']} min'),
                  ),
                const Divider(),
                if (chat.isNotEmpty) ...[
                  for (final (mine, text)
                      in chat.reversed.take(6).toList().reversed)
                    Align(
                      alignment: mine
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(top: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        constraints: const BoxConstraints(maxWidth: 300),
                        decoration: BoxDecoration(
                          color: mine
                              ? theme.colorScheme.primary
                              : theme.colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          text,
                          style: TextStyle(
                            color: mine
                                ? theme.colorScheme.onPrimary
                                : theme.colorScheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ),
                ],
                if (pc case final p?) ...[
                  const Divider(),
                  Text('This PC', style: theme.textTheme.titleSmall),
                  row(Icons.apps, 'Open apps', '${p.apps.length}'),
                  Text(p.apps.join(', '), style: theme.textTheme.bodySmall),
                  if (usage.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'Today: $usage',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  row(
                    Icons.memory,
                    'Memory used',
                    '${p.memory}%',
                    color: p.memory >= 90 ? Colors.red : null,
                  ),
                  row(
                    Icons.storage,
                    'Free space',
                    '${p.freeGb.toStringAsFixed(0)} GB',
                  ),
                ],
                ...children.skip(1),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 6, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: input,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'Type a command (try "help")',
                      isDense: true,
                    ),
                    onSubmitted: onSend,
                  ),
                ),
                IconButton(
                  tooltip: listening ? 'Stop listening' : 'Speak a command',
                  color: listening ? Colors.red : null,
                  icon: Icon(listening ? Icons.mic : Icons.mic_none),
                  onPressed: onMic,
                ),
                IconButton(
                  tooltip: 'Send',
                  icon: const Icon(Icons.send),
                  onPressed: () => onSend(input.text),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _ago(DateTime? t) {
    if (t == null) return '-';
    final d = DateTime.now().difference(t);
    if (d.inSeconds < 60) return 'just now';
    if (d.inMinutes < 60) return '${d.inMinutes} min ago';
    if (d.inHours < 24) return '${d.inHours} h ago';
    return '${d.inDays} days ago';
  }
}
