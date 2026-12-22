import 'package:aero/calendar.dart';
import 'package:aero/understand.dart';
import 'package:flutter_test/flutter_test.dart';

String ev(String body) => 'BEGIN:VEVENT\r\n$body\r\nEND:VEVENT\r\n';

void main() {
  // The test machine's own zone must not matter: compare moments in UTC.
  List<String> on(String events, int y, int m, int d) =>
      parseCalendar(
            'BEGIN:VCALENDAR\r\nX-WR-TIMEZONE:Asia/Kolkata\r\n$events'
            'END:VCALENDAR',
            DateTime.utc(y, m, d),
            DateTime.utc(y, m, d + 1),
          )
          .map((e) => '${e.title} ${e.start.toUtc().toIso8601String()}')
          .toList();

  test('one-off, folded lines, link and reminder block', () {
    final e = parseCalendar(
      'BEGIN:VCALENDAR\r\n${ev('DTSTART:20261223T043000Z\r\nDTEND:20261223T050000Z\r\n'
          'SUMMARY:Client call\\, Pune\r\nDESCRIPTION:Join: https://meet.goo\r\n'
          ' gle.com/abc-defg-hij\\nThanks\r\nBEGIN:VALARM\r\nDESCRIPTION:x\r\n'
          'END:VALARM')}END:VCALENDAR',
      DateTime.utc(2026, 12, 23),
      DateTime.utc(2026, 12, 24),
    ).single;
    expect(e.title, 'Client call, Pune');
    expect(e.link, 'https://meet.google.com/abc-defg-hij');
    expect(e.start.toUtc(), DateTime.utc(2026, 12, 23, 4, 30));
  });

  test('weekly with a skipped, a moved and a cancelled date', () {
    const start = 'DTSTART;TZID=Asia/Kolkata:20261207T100000\r\n'
        'DTEND;TZID=Asia/Kolkata:20261207T103000\r\nUID:a\r\nSUMMARY:Standup';
    final cal =
        ev(
          '$start\r\nRRULE:FREQ=WEEKLY;BYDAY=MO,WE\r\n'
          'EXDATE;TZID=Asia/Kolkata:20261216T100000',
        ) +
        ev(
          'DTSTART;TZID=Asia/Kolkata:20261223T150000\r\n'
          'DTEND;TZID=Asia/Kolkata:20261223T153000\r\nUID:a\r\n'
          'RECURRENCE-ID;TZID=Asia/Kolkata:20261223T100000\r\nSUMMARY:Standup late',
        ) +
        ev(
          'DTSTART;TZID=Asia/Kolkata:20261228T100000\r\nUID:a\r\n'
          'RECURRENCE-ID;TZID=Asia/Kolkata:20261228T100000\r\n'
          'STATUS:CANCELLED\r\nSUMMARY:Standup',
        );
    expect(on(cal, 2026, 12, 14), ['Standup 2026-12-14T04:30:00.000Z']);
    expect(on(cal, 2026, 12, 15), isEmpty);
    expect(on(cal, 2026, 12, 16), isEmpty);
    expect(on(cal, 2026, 12, 23), ['Standup late 2026-12-23T09:30:00.000Z']);
    expect(on(cal, 2026, 12, 28), isEmpty);
    expect(on(cal, 2026, 12, 30), ['Standup 2026-12-30T04:30:00.000Z']);
  });

  test('intervals, counts, until, months and years', () {
    String r(String start, String rule) => ev(
      'DTSTART;TZID=Asia/Kolkata:$start\r\nSUMMARY:x\r\nRRULE:$rule',
    );
    bool has(String c, int y, int m, int d) => on(c, y, m, d).isNotEmpty;
    final fortnight = r('20261209T100000', 'FREQ=WEEKLY;INTERVAL=2');
    expect(has(fortnight, 2026, 12, 23), true);
    expect(has(fortnight, 2026, 12, 16), false);
    final count = r('20261220T100000', 'FREQ=DAILY;COUNT=3');
    expect(has(count, 2026, 12, 22), true);
    expect(has(count, 2026, 12, 23), false);
    final until = r('20261220T100000', 'FREQ=DAILY;UNTIL=20261222T043000Z');
    expect(has(until, 2026, 12, 22), true);
    expect(has(until, 2026, 12, 23), false);
    final fourthWed = r('20260128T100000', 'FREQ=MONTHLY;BYDAY=4WE');
    expect(has(fourthWed, 2026, 12, 23), true);
    expect(has(fourthWed, 2026, 12, 30), false);
    final lastWed = r('20260128T100000', 'FREQ=MONTHLY;BYDAY=-1WE');
    expect(has(lastWed, 2026, 12, 30), true);
    final yearly = r('20201223T100000', 'FREQ=YEARLY');
    expect(has(yearly, 2026, 12, 23), true);
    expect(has(yearly, 2026, 11, 23), false);
  });

  test('daylight saving keeps the local time', () {
    final c = ev(
      'DTSTART;TZID=America/New_York:20260601T090000\r\nSUMMARY:NY\r\n'
      'RRULE:FREQ=DAILY',
    );
    expect(on(c, 2026, 7, 1).single, 'NY 2026-07-01T13:00:00.000Z');
    expect(on(c, 2026, 12, 23).single, 'NY 2026-12-23T14:00:00.000Z');
  });

  test('only meeting links are opened', () {
    expect(meetingLink('https://evil.example/meet.google.com/abc-defg-hij'), null);
    expect(meetingLink('https://meet.google.com.evil.example/x'), null);
    expect(
      meetingLink('go https://us02web.zoom.us/j/123?pwd=aB.1 now'),
      'https://us02web.zoom.us/j/123?pwd=aB.1',
    );
  });

  test('phrases', () {
    for (final s in [
      'my meetings',
      'what meetings do I have today',
      'calendar',
      'my next meeting',
      'aaj ki meeting',
    ]) {
      expect(understand(s), 'calendar', reason: s);
    }
    expect(understand('connect google calendar'), 'connect calendar');
    expect(understand('join meeting'), 'join meeting');
    expect(understand('meeting notes'), 'open meeting notes');
    expect(understand('take meeting notes'), 'take notes');
    expect(understand('add meeting with Rahul'), 'add meeting with rahul');
  });
}
