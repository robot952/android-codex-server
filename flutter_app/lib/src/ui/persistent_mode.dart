part of 'work_screen.dart';

const _persistentAccent = Color(0xFFDCC3FF);

bool _isPersistentTurn(AppUiState state) {
  final timing = state.turnTiming;
  return state.activeAgent == AgentKind.codex &&
      state.running &&
      timing != null &&
      timing.effort == 'persistent' &&
      timing.completedAtMillis == null &&
      timing.threadId == state.activeThread?.id &&
      (state.activeTurnId == null || state.activeTurnId == timing.turnId);
}

class _PersistentTurnIndicator extends StatefulWidget {
  const _PersistentTurnIndicator();

  @override
  State<_PersistentTurnIndicator> createState() =>
      _PersistentTurnIndicatorState();
}

class _PersistentTurnIndicatorState extends State<_PersistentTurnIndicator>
    with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _phase.stop();
    } else if (!_phase.isAnimating) {
      _phase.repeat();
    }
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      key: const ValueKey('persistent-turn-indicator'),
      size: const Size.square(16),
      painter: _InfinityPainter(_phase.isAnimating ? _phase : null),
    ),
  );
}

class _InfinityPainter extends CustomPainter {
  _InfinityPainter(this.phase) : super(repaint: phase);

  final Animation<double>? phase;

  // One continuous stroke through both loops, measured once in logical pixels.
  static final _track = Path()
    ..moveTo(8, 8)
    ..cubicTo(6.1, 5.9, 5.25, 5.2, 3.8, 5.2)
    ..cubicTo(2.25, 5.2, 1, 6.45, 1, 8)
    ..cubicTo(1, 9.55, 2.25, 10.8, 3.8, 10.8)
    ..cubicTo(5.25, 10.8, 6.1, 10.1, 8, 8)
    ..cubicTo(9.9, 5.9, 10.75, 5.2, 12.2, 5.2)
    ..cubicTo(13.75, 5.2, 15, 6.45, 15, 8)
    ..cubicTo(15, 9.55, 13.75, 10.8, 12.2, 10.8)
    ..cubicTo(10.75, 10.8, 9.9, 10.1, 8, 8)
    ..close();
  static final _metric = _track.computeMetrics().single;
  static const _glint = RadialGradient(
    colors: [Color(0xFFF6ECFF), _persistentAccent, Color(0x00DCC3FF)],
    stops: [0, 0.5, 1],
  );

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = phase == null ? _persistentAccent : const Color(0xFF80758E);
    canvas.drawPath(_track, stroke);
    final animation = phase;
    if (animation == null) return;

    // Light only the trailing arc so the other strand stays dim at the crossing.
    final distance = _metric.length * animation.value;
    final point = _metric.getTangentForOffset(distance)!.position;
    final start = distance - 6.5;
    stroke
      ..strokeCap = StrokeCap.round
      ..shader = _glint.createShader(Rect.fromCircle(center: point, radius: 5));
    if (start < 0) {
      canvas.drawPath(
        _metric.extractPath(_metric.length + start, _metric.length),
        stroke,
      );
    }
    canvas.drawPath(_metric.extractPath(start, distance), stroke);
    canvas.drawCircle(point, 0.8, Paint()..color = _glint.colors.first);
  }

  @override
  bool shouldRepaint(_InfinityPainter oldDelegate) =>
      oldDelegate.phase != phase;
}

List<String> _standardEfforts(List<String> efforts) =>
    efforts.where((effort) => effort != 'persistent').toList(growable: false);

String _fallbackStandardEffort(AgentModel model) {
  final defaultEffort = model.defaultEffort.trim();
  if (defaultEffort.isNotEmpty && defaultEffort != 'persistent') {
    return defaultEffort;
  }
  return _standardEfforts(model.efforts).firstOrNull ?? '';
}
