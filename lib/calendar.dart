import 'dart:convert';
import 'dart:io';

import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

class CalendarEvent {
  const CalendarEvent(
    this.title,
    this.start,
    this.end, {
    this.allDay = false,
    this.link,
  });
  final String title;
  final DateTime start; // in this device's time zone
  final DateTime end;
  final bool allDay;
  final String? link;

  String get id => '$title|${start.toIso8601String()}';

  String get clock {
    if (allDay) return 'all day';
    final h = start.hour % 12 == 0 ? 12 : start.hour % 12;
    return '$h:${start.minute.toString().padLeft(2, '0')} '
        '${start.hour < 12 ? 'AM' : 'PM'}';
  }
}

/// Reads a Google Calendar through its "secret address in iCal format".
/// That address is read-only: Aero cannot change or delete anything.
class GoogleCalendar {
  GoogleCalendar(this.url);
  final String url;

  static const prefix = 'https://calendar.google.com/calendar/ical/';

  Future<String> _fetch() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(Uri.parse(url));
      final res = await req.close().timeout(const Duration(seconds: 30));
      final body = await utf8.decoder.bind(res).join();
      if (res.statusCode != 200 || !body.startsWith('BEGIN:VCALENDAR')) {
        throw HttpException('status ${res.statusCode}');
      }
      return body;
    } finally {
      client.close();
    }
  }

  Future<String?> check() async {
    try {
      await _fetch();
      return null;
    } on HttpException {
      return 'Google did not accept this address. Copy the "Secret address '
          'in iCal format", not the public one.';
    } catch (_) {
      return "Couldn't read this calendar. Check the address and your internet.";
    }
  }

  Future<List<CalendarEvent>> between(DateTime from, DateTime to) async =>
      parseCalendar(await _fetch(), from, to);
}

bool _zones = false;

class _Prop {
  _Prop(this.params, this.value);
  final Map<String, String> params;
  final String value;
}

/// Events that touch [from]..[to], with repeating events worked out.
List<CalendarEvent> parseCalendar(String ics, DateTime from, DateTime to) {
  if (!_zones) {
    tzdata.initializeTimeZones();
    _zones = true;
  }
  final lines = ics.replaceAll(RegExp(r'\r?\n[ \t]'), '').split(
    RegExp(r'\r?\n'),
  );
  tz.Location? calendarZone;
  final events = <Map<String, List<_Prop>>>[];
  Map<String, List<_Prop>>? cur;
  var nested = 0; // reminders inside an event have their own fields
  for (final l in lines) {
    if (l == 'BEGIN:VEVENT') {
      cur = {};
      nested = 0;
      continue;
    }
    if (l == 'END:VEVENT') {
      if (cur != null) events.add(cur);
      cur = null;
      continue;
    }
    if (l.startsWith('X-WR-TIMEZONE:')) {
      calendarZone = _zone(l.substring(14).trim());
    }
    if (cur == null) continue;
    if (l.startsWith('BEGIN:')) nested++;
    if (l.startsWith('END:')) nested--;
    if (nested > 0) continue;
    final m = RegExp(r'^([A-Z-]+)((?:;[^:;="]+=(?:"[^"]*"|[^:;]*))*):(.*)$')
        .firstMatch(l);
    if (m == null) continue;
    cur.putIfAbsent(m.group(1)!, () => []).add(
      _Prop({
        for (final p in m.group(2)!.split(';').where((p) => p.contains('=')))
          p.substring(0, p.indexOf('=')): p
              .substring(p.indexOf('=') + 1)
              .replaceAll('"', ''),
      }, m.group(3)!),
    );
  }

  String text(Map<String, List<_Prop>> e, String k) =>
      (e[k]?.first.value ?? '').replaceAllMapped(
        RegExp(r'\\([nN,;\\])'),
        (m) => m.group(1)!.toLowerCase() == 'n' ? '\n' : m.group(1)!,
      );

  // Single changed or cancelled dates of a repeating event.
  final moved = <String, Set<int>>{};
  for (final e in events) {
    final r = e['RECURRENCE-ID']?.first;
    if (r == null) continue;
    final at = _time(r, calendarZone);
    if (at != null) {
      moved
          .putIfAbsent(text(e, 'UID'), () => {})
          .add(at.at.millisecondsSinceEpoch);
    }
  }

  final out = <CalendarEvent>[];
  for (final e in events) {
    if (text(e, 'STATUS') == 'CANCELLED') continue;
    final startProp = e['DTSTART']?.first;
    if (startProp == null) continue;
    final start = _time(startProp, calendarZone);
    if (start == null) continue;
    final endProp = e['DTEND']?.first;
    final end = endProp == null ? null : _time(endProp, calendarZone);
    final length =
        end?.at.difference(start.at) ??
        (start.allDay ? const Duration(days: 1) : Duration.zero);
    final title = text(e, 'SUMMARY').trim();
    final link = meetingLink(
      '${text(e, 'X-GOOGLE-CONFERENCE')}\n${text(e, 'LOCATION')}\n'
      '${text(e, 'DESCRIPTION')}',
    );

    void add(tz.TZDateTime at) {
      // All-day events belong to a date, not to a moment.
      final s = start.allDay
          ? DateTime(at.year, at.month, at.day)
          : DateTime.fromMillisecondsSinceEpoch(at.millisecondsSinceEpoch);
      final f = s.add(length);
      if (s.isBefore(to) && (f.isAfter(from) || s == from)) {
        out.add(
          CalendarEvent(
            title.isEmpty ? 'Busy' : title,
            s,
            f,
            allDay: start.allDay,
            link: link,
          ),
        );
      }
    }

    final rule = e['RRULE']?.first.value;
    if (rule == null || e.containsKey('RECURRENCE-ID')) {
      add(start.at);
      continue;
    }
    final skip = {...?moved[text(e, 'UID')]};
    for (final x in e['EXDATE'] ?? const <_Prop>[]) {
      for (final v in x.value.split(',')) {
        final at = _time(_Prop(x.params, v), calendarZone);
        if (at != null) skip.add(at.at.millisecondsSinceEpoch);
      }
    }
    for (final at in _repeats(start.at, rule, from.subtract(length), to)) {
      if (!skip.contains(at.millisecondsSinceEpoch)) add(at);
    }
  }
  out.sort((a, b) {
    if (a.allDay != b.allDay) return a.allDay ? 1 : -1;
    return a.start.compareTo(b.start);
  });
  return out;
}

tz.Location? _zone(String name) {
  try {
    return tz.getLocation(name);
  } catch (_) {
    return null;
  }
}

({tz.TZDateTime at, bool allDay})? _time(_Prop p, tz.Location? fallback) {
  final m = RegExp(
    r'^(\d{4})(\d\d)(\d\d)(?:T(\d\d)(\d\d)(\d\d)(Z)?)?$',
  ).firstMatch(p.value.trim());
  if (m == null) return null;
  int n(int i) => int.parse(m.group(i) ?? '0');
  final zone = m.group(7) != null
      ? tz.UTC
      : _zone(p.params['TZID'] ?? '') ?? fallback ?? tz.UTC;
  return (
    at: tz.TZDateTime(zone, n(1), n(2), n(3), n(4), n(5), n(6)),
    allDay: m.group(4) == null,
  );
}

const _days = ['MO', 'TU', 'WE', 'TH', 'FR', 'SA', 'SU'];

/// Start times of a repeating event up to [to]. Walks day by day, which is
/// simple and quick enough for a personal calendar.
Iterable<tz.TZDateTime> _repeats(
  tz.TZDateTime first,
  String rule,
  DateTime from,
  DateTime to,
) sync* {
  final r = {
    for (final p in rule.split(';').where((p) => p.contains('=')))
      p.split('=')[0]: p.split('=')[1],
  };
  final every = int.tryParse(r['INTERVAL'] ?? '') ?? 1;
  final count = int.tryParse(r['COUNT'] ?? '');
  final until = r['UNTIL'] == null
      ? null
      : _time(_Prop(const {}, r['UNTIL']!), first.location);
  final byDay = r['BYDAY']?.split(',') ?? const <String>[];
  final monthDays = [
    for (final d in r['BYMONTHDAY']?.split(',') ?? const <String>[])
      int.tryParse(d) ?? 0,
  ];
  final months = [
    for (final d in r['BYMONTH']?.split(',') ?? const <String>[])
      int.tryParse(d) ?? 0,
  ];
  final day0 = DateTime.utc(first.year, first.month, first.day);
  final weekStart = _days.indexOf(r['WKST'] ?? 'MO').clamp(0, 6);
  DateTime week(DateTime d) =>
      d.subtract(Duration(days: (d.weekday - 1 - weekStart + 7) % 7));

  bool dayInMonth(DateTime d) {
    final last = DateTime.utc(d.year, d.month + 1, 0).day;
    if (monthDays.isNotEmpty) {
      return monthDays.any((m) => m == d.day || m == d.day - last - 1);
    }
    if (byDay.isNotEmpty) {
      return byDay.any((b) {
        final code = b.substring(b.length - 2);
        if (_days.indexOf(code) != d.weekday - 1) return false;
        final nth = int.tryParse(b.substring(0, b.length - 2));
        return nth == null ||
            nth == (d.day - 1) ~/ 7 + 1 ||
            nth == -((last - d.day) ~/ 7 + 1);
      });
    }
    return d.day == day0.day;
  }

  bool matches(DateTime d) {
    if (months.isNotEmpty && !months.contains(d.month)) return false;
    switch (r['FREQ']) {
      case 'DAILY':
        return d.difference(day0).inDays % every == 0 &&
            (byDay.isEmpty || byDay.contains(_days[d.weekday - 1]));
      case 'WEEKLY':
        return week(d).difference(week(day0)).inDays ~/ 7 % every == 0 &&
            (byDay.isEmpty
                ? d.weekday == day0.weekday
                : byDay.contains(_days[d.weekday - 1]));
      case 'MONTHLY':
        return ((d.year - day0.year) * 12 + d.month - day0.month) % every ==
                0 &&
            dayInMonth(d);
      case 'YEARLY':
        return (d.year - day0.year) % every == 0 &&
            (months.isNotEmpty || d.month == day0.month) &&
            dayInMonth(d);
      default:
        return d == day0;
    }
  }

  var seen = 0;
  var d = day0;
  // Without a count, the days before the window don't matter.
  if (count == null) {
    final near = DateTime.utc(from.year, from.month, from.day - 1);
    if (near.isAfter(d)) d = near;
  }
  for (; ; d = d.add(const Duration(days: 1))) {
    if (!matches(d)) {
      if (d.isAfter(to.toUtc().add(const Duration(days: 1)))) return;
      continue;
    }
    final at = tz.TZDateTime(
      first.location,
      d.year,
      d.month,
      d.day,
      first.hour,
      first.minute,
      first.second,
    );
    if (at.isAfter(to)) return;
    if (until != null &&
        (until.allDay
            ? d.isAfter(
                DateTime.utc(until.at.year, until.at.month, until.at.day),
              )
            : at.isAfter(until.at))) {
      return;
    }
    if (count != null && ++seen > count) return;
    yield at;
  }
}

/// The first Meet, Zoom or Teams link; no other addresses are ever opened.
String? meetingLink(String text) => RegExp(
  r'https://(?:meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}\b|'
  r'(?:[a-z0-9-]+\.)?zoom\.us/j/[A-Za-z0-9?=._&%-]+|'
  r'teams\.microsoft\.com/(?:l/meetup-join|meet)/[A-Za-z0-9?=._&%/:@-]+)',
).firstMatch(text)?.group(0);
