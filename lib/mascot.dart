import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

enum MascotMood { idle, listening, thinking, speaking }

/// Aero himself, moving. The artwork is one picture; it is drawn on a mesh
/// whose points are pushed around every frame, so he breathes, looks about,
/// blinks, waves, talks and his cape flutters.
class LiveMascot extends StatefulWidget {
  const LiveMascot({
    super.key,
    required this.height,
    this.mood = MascotMood.idle,
    this.active = true,
    this.faceLeft = false,
  });

  final double height;
  final MascotMood mood;

  /// False while he is hidden, so he uses no power.
  final bool active;
  final bool faceLeft;

  static const asset = 'assets/agent_mascot.webp';

  /// Width of the drawn character for a height.
  static double widthFor(double height) =>
      height * MascotPainter.crop.width / MascotPainter.crop.height;

  @override
  State<LiveMascot> createState() => _LiveMascotState();
}

class _LiveMascotState extends State<LiveMascot>
    with SingleTickerProviderStateMixin {
  final ValueNotifier<double> _t = ValueNotifier(0);
  late final Ticker _ticker;
  ImageStream? _stream;
  late final ImageStreamListener _listener = ImageStreamListener((info, _) {
    if (mounted) setState(() => _image = info.image);
  });
  ui.Image? _image;
  double _base = 0;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      final t = _base + elapsed.inMilliseconds / 1000;
      // 30 frames a second is smooth enough and halves the work.
      if (t - _t.value >= 0.032) _t.value = t;
    });
    if (widget.active) _ticker.start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _stream?.removeListener(_listener);
    _stream = const AssetImage(LiveMascot.asset).resolve(
      createLocalImageConfiguration(context),
    )..addListener(_listener);
  }

  @override
  void didUpdateWidget(LiveMascot old) {
    super.didUpdateWidget(old);
    if (widget.active && !_ticker.isActive) {
      _base = _t.value;
      _ticker.start();
    } else if (!widget.active && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    _ticker.dispose();
    _t.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = Size(LiveMascot.widthFor(widget.height), widget.height);
    final image = _image;
    return Transform.flip(
      flipX: widget.faceLeft,
      child: RepaintBoundary(
        child: CustomPaint(
          size: size,
          painter: image == null
              ? null
              : MascotPainter(image, _t, widget.mood),
        ),
      ),
    );
  }
}

class MascotPainter extends CustomPainter {
  MascotPainter(this.image, this.time, this.mood) : super(repaint: time);

  final ui.Image image;
  final ValueNotifier<double> time;
  final MascotMood mood;

  /// The part of the 1536 x 1024 artwork that holds the character.
  static const crop = Rect.fromLTRB(500, 0, 1140, 1024);

  static List<double> _steps(List<(double, double, double)> parts) => [
    for (final (from, to, step) in parts)
      for (var v = from; v < to - 0.01; v += step) v,
    parts.last.$2,
  ];

  // Fine cells over the face, coarse ones elsewhere.
  static final List<double> _xs = _steps([
    (500, 750, 25),
    (750, 950, 5),
    (950, 1140, 19),
  ]);
  static final List<double> _ys = _steps([
    (0, 150, 25),
    (150, 310, 5),
    (310, 1024, 21),
  ]);

  static final Float32List _tex = () {
    final out = Float32List(_xs.length * _ys.length * 2);
    var i = 0;
    for (final y in _ys) {
      for (final x in _xs) {
        out[i++] = x;
        out[i++] = y;
      }
    }
    return out;
  }();

  static final Uint16List _indices = () {
    final w = _xs.length;
    final out = <int>[];
    for (var r = 0; r + 1 < _ys.length; r++) {
      for (var c = 0; c + 1 < w; c++) {
        final a = r * w + c;
        out.addAll([a, a + 1, a + w, a + 1, a + w + 1, a + w]);
      }
    }
    return Uint16List.fromList(out);
  }();

  static double _smooth(double a, double b, double v) {
    final t = ((v - a) / (b - a)).clamp(0.0, 1.0);
    return t * t * (3 - 2 * t);
  }

  /// 0 = eyes open, 1 = closed. Uneven gaps, now and then a double blink.
  static double blinkAt(double t) {
    double one(double start) {
      final d = t - start;
      if (d < 0 || d > 0.2) return 0;
      return math.sin(d / 0.2 * math.pi);
    }

    final n = (t / 3.7).floor();
    final start = n * 3.7 + 1 + 1.6 * (math.sin(n * 12.9898) * 0.5 + 0.5);
    return math.max(one(start), n % 4 == 1 ? one(start + 0.32) : 0);
  }

  Float32List _positions(double t) {
    final talking = mood == MascotMood.speaking;
    final listening = mood == MascotMood.listening;
    final thinking = mood == MascotMood.thinking;

    final breath = math.sin(t * 2.0);
    final sway = math.sin(t * 0.9) * (talking ? 9 : 6);
    var head = 0.035 * math.sin(t * 0.8) + 0.02 * math.sin(t * 1.9 + 1);
    if (talking) head += 0.03 * math.sin(t * 5.2);
    if (listening) head = 0.10 + 0.012 * math.sin(t * 2.2);
    if (thinking) head = -0.09 + 0.03 * math.sin(t * 1.3);

    // A wave every so often; livelier hands while he talks.
    final cycle = t % 11;
    final waving = cycle > 7 && cycle < 9
        ? math.sin((cycle - 7) / 2 * math.pi)
        : 0.0;
    final leftArm =
        0.05 * math.sin(t * 1.3) +
        waving * 0.24 * math.sin(t * 11) +
        (talking ? 0.10 * math.sin(t * 4.1) : 0);
    final rightArm =
        0.05 * math.sin(t * 1.1 + 2) +
        (talking ? 0.13 * math.sin(t * 3.3 + 1) : 0);
    final blink = blinkAt(t);
    final mouth = talking
        ? -0.42 + 0.46 * (math.sin(t * 17) * math.sin(t * 6.3)).abs() * 1.6
        : 0.0;

    final cosH = math.cos(head), sinH = math.sin(head);
    final cosL = math.cos(leftArm), sinL = math.sin(leftArm);
    final cosR = math.cos(rightArm), sinR = math.sin(rightArm);

    final out = Float32List(_tex.length);
    for (var i = 0; i < out.length; i += 2) {
      final x0 = _tex[i].toDouble(), y0 = _tex[i + 1].toDouble();
      var x = x0, y = y0;

      if (x0 > 745 && x0 < 955 && y0 > 150 && y0 < 312) {
        // Blink: the lid above each eye slides down over it.
        if (blink > 0) {
          for (final (ex, ey, lid) in const [
            (798.0, 210.0, 33.0),
            (891.0, 231.0, 40.0),
          ]) {
            final wx = 1 - _smooth(24, 42, (x0 - ex).abs());
            if (wx == 0) continue;
            final low = ey + 20;
            if (y0 < low && y0 > ey - lid) {
              final wy = _smooth(ey - lid, ey - 22, y0);
              y += (low - y0) * 0.86 * blink * wx * wy;
            }
          }
        }
        if (mouth != 0) {
          final wx = 1 - _smooth(30, 52, (x0 - 828).abs());
          final wy = 1 - _smooth(24, 38, (y0 - 285).abs());
          y += (y0 - 272) * mouth * wx * wy;
        }
      }

      // Head turns on the neck.
      final wh = 1 - _smooth(285, 385, y0);
      final headZone = wh * _smooth(690, 725, x0);
      if (headZone > 0) {
        final dx = x - 832, dy = y - 345;
        x += (dx * cosH - dy * sinH - dx) * headZone;
        y += (dx * sinH + dy * cosH - dy) * headZone;
      }

      // Pointing hand, from the elbow.
      final wl =
          (1 - _smooth(600, 705, x0)) *
          _smooth(200, 240, y0) *
          (1 - _smooth(425, 500, y0));
      if (wl > 0) {
        final dx = x0 - 660, dy = y0 - 410;
        x += (dx * cosL - dy * sinL - dx) * wl;
        y += (dx * sinL + dy * cosL - dy) * wl;
      }
      // Open hand, from the elbow.
      final wr =
          _smooth(940, 1010, x0) *
          _smooth(375, 415, y0) *
          (1 - _smooth(565, 600, y0));
      if (wr > 0) {
        final dx = x0 - 955, dy = y0 - 470;
        x += (dx * cosR - dy * sinR - dx) * wr;
        y += (dx * sinR + dy * cosR - dy) * wr;
      }

      // Cape in the breeze, looser towards the tips.
      final wc =
          math.max(1 - _smooth(570, 650, x0), _smooth(950, 1030, x0)) *
          _smooth(575, 760, y0) *
          (1 - _smooth(800, 840, y0));
      if (wc > 0) {
        x += wc * 15 * math.sin(t * 2.4 - y0 * 0.018);
        y += wc * 7 * math.sin(t * 2.9 - x0 * 0.01);
      }

      // Breathing and a gentle sway; his feet stay put.
      final up = ((1000 - y0) / 1000).clamp(0.0, 1.0);
      y -= up * up * 7 * breath;
      x += up * math.sqrt(up) * sway;

      out[i] = x;
      out[i + 1] = y;
    }
    return out;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final k = size.height / crop.height;
    canvas
      ..save()
      ..scale(k)
      ..translate(-crop.left, -crop.top);
    final vertices = ui.Vertices.raw(
      VertexMode.triangles,
      _positions(time.value),
      textureCoordinates: _tex,
      indices: _indices,
    );
    canvas
      ..drawVertices(
        vertices,
        BlendMode.srcOver,
        Paint()
          ..shader = ui.ImageShader(
            image,
            TileMode.decal,
            TileMode.decal,
            Matrix4.identity().storage,
            filterQuality: FilterQuality.medium,
          ),
      )
      ..restore();
    vertices.dispose();
  }

  @override
  bool shouldRepaint(MascotPainter old) =>
      old.image != image || old.mood != mood;
}
