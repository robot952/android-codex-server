import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'theme.dart';

typedef EffortLabelBuilder = String Function(String effort);

const _thumbColor = Color(0xfff8f8fb);
const _trackRadius = BorderRadius.all(Radius.circular(24));
const _buttonSize = 42.0;
const _buttonGap = 7.0;

class ReasoningEffortSelector extends StatefulWidget {
  const ReasoningEffortSelector({
    required this.value,
    required this.options,
    required this.onChanged,
    this.enabled = true,
    this.labelBuilder = defaultReasoningEffortLabel,
    this.disabledOptions = const <String>{},
    this.headerLabel,
    this.modelLabel,
    this.resetValue,
    this.resetTooltip = '恢复默认思考强度',
    this.onReset,
    this.persistentAvailable = false,
    super.key,
  });

  final String value;
  final List<String> options;
  final ValueChanged<String> onChanged;
  final bool enabled;
  final EffortLabelBuilder labelBuilder;
  final Set<String> disabledOptions;
  final String? headerLabel;
  final String? modelLabel;
  final String? resetValue;
  final String resetTooltip;
  final VoidCallback? onReset;
  final bool persistentAvailable;

  @override
  State<ReasoningEffortSelector> createState() =>
      _ReasoningEffortSelectorState();
}

class _ReasoningEffortSelectorState extends State<ReasoningEffortSelector>
    with SingleTickerProviderStateMixin {
  late final AnimationController _position;
  late List<String> _levels;
  String? _lastStandard;
  double? _dragOrigin;
  double _dragPosition = 0;
  int? _preview;

  bool get _persistent =>
      widget.persistentAvailable && widget.value == 'persistent';

  bool _selectable(String level) =>
      widget.enabled && !widget.disabledOptions.contains(level);

  String? get _returnLevel {
    for (final value in [_lastStandard, widget.resetValue, ..._levels]) {
      if (value != null && _levels.contains(value) && _selectable(value)) {
        return value;
      }
    }
    return null;
  }

  void _syncLevels() {
    _levels = <String>{
      ...widget.options,
      if (widget.value.isNotEmpty && widget.value != 'persistent') widget.value,
    }.toList();
    if (!_persistent && _levels.contains(widget.value)) {
      _lastStandard = widget.value;
    }
  }

  int get _index =>
      _levels.indexOf(_persistent ? _returnLevel ?? '' : widget.value);

  @override
  void initState() {
    super.initState();
    _syncLevels();
    _position = AnimationController.unbounded(
      vsync: this,
      value: math.max(0, _index).toDouble(),
    );
  }

  @override
  void didUpdateWidget(ReasoningEffortSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value == widget.value &&
        oldWidget.enabled == widget.enabled &&
        oldWidget.persistentAvailable == widget.persistentAvailable &&
        oldWidget.resetValue == widget.resetValue &&
        listEquals(oldWidget.options, widget.options) &&
        setEquals(oldWidget.disabledOptions, widget.disabledOptions)) {
      return;
    }
    _dragOrigin = null;
    _preview = null;
    final previous = _levels;
    _syncLevels();
    if (!listEquals(previous, _levels) ||
        _index < 0 ||
        _persistent ||
        oldWidget.value == 'persistent') {
      _position.value = math.max(0, _index).toDouble();
    } else {
      _settle(_index);
    }
  }

  @override
  void dispose() {
    _position.dispose();
    super.dispose();
  }

  void _settle(int index) {
    if (_position.value == index) return;
    _position.animateTo(
      index.toDouble(),
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
    );
  }

  void _start(DragStartDetails details) {
    _position.stop();
    _dragOrigin = details.globalPosition.dx;
    _dragPosition = _position.value;
  }

  void _move(DragUpdateDetails details, double step) {
    final origin = _dragOrigin;
    if (origin == null || step <= 0) return;
    // Keep the original grab offset, including when reversing at either edge.
    _position.value =
        (_dragPosition + (details.globalPosition.dx - origin) / step).clamp(
          0.0,
          _levels.length - 1.0,
        );
    final nearest = _position.value.round();
    final preview = _selectable(_levels[nearest]) ? nearest : null;
    if (preview != _preview) setState(() => _preview = preview);
  }

  void _finish({required bool commit}) {
    if (_dragOrigin == null) return;
    _dragOrigin = null;
    final target = commit ? _preview ?? _index : _index;
    setState(() => _preview = null);
    _settle(target);
    if (target != _index) widget.onChanged(_levels[target]);
  }

  @override
  Widget build(BuildContext context) {
    final selected = _preview == null ? widget.value : _levels[_preview!];
    final reset = widget.enabled && widget.value != widget.resetValue;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.headerLabel != null || widget.modelLabel != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Row(
              children: [
                const SizedBox(width: 40),
                Expanded(
                  child: Column(
                    children: [
                      if (widget.headerLabel != null)
                        Text(
                          selected.isEmpty
                              ? widget.headerLabel!
                              : widget.labelBuilder(selected),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(
                                color: switch (selected) {
                                  'persistent' => const Color(0xffdcc3ff),
                                  'ultra' => const Color(0xffd8b0ec),
                                  _ => codexText,
                                },
                                fontWeight: FontWeight.bold,
                              ),
                        ),
                      if (widget.modelLabel case final label?)
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(
                            context,
                          ).textTheme.bodySmall?.copyWith(color: codexMuted),
                        ),
                    ],
                  ),
                ),
                SizedBox.square(
                  dimension: 40,
                  child: widget.onReset == null
                      ? null
                      : IconButton(
                          tooltip: widget.resetTooltip,
                          onPressed: reset ? widget.onReset : null,
                          icon: const Icon(Icons.restart_alt, size: 20),
                        ),
                ),
              ],
            ),
          ),
        RepaintBoundary(
          child: SizedBox(
            height: 48,
            width: double.infinity,
            child: LayoutBuilder(
              builder: (context, constraints) {
                if (!widget.persistentAvailable) {
                  return _slider(constraints.maxWidth);
                }
                final width = constraints.maxWidth;
                final normalWidth = width - _buttonSize - _buttonGap;
                return Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    if (_levels.isNotEmpty)
                      IgnorePointer(
                        ignoring: _persistent,
                        child: AnimatedOpacity(
                          opacity: _persistent ? 0 : 1,
                          duration: const Duration(milliseconds: 140),
                          child: _slider(normalWidth),
                        ),
                      ),
                    IgnorePointer(
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: _persistent ? 1.0 : 0.0),
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        builder: (_, progress, child) => Opacity(
                          opacity: progress,
                          child: SizedBox(
                            key: const ValueKey('persistent-effort-track'),
                            width:
                                normalWidth + (width - normalWidth) * progress,
                            height: 36,
                            child: child,
                          ),
                        ),
                        child: DecoratedBox(
                          decoration: const BoxDecoration(
                            borderRadius: _trackRadius,
                            gradient: LinearGradient(
                              colors: [
                                Color(0xff291d3e),
                                Color(0xff785d82),
                                Color(0xff38273f),
                              ],
                            ),
                          ),
                          child: _persistent
                              ? const RepaintBoundary(
                                  child: _PersistentBubbles(),
                                )
                              : null,
                        ),
                      ),
                    ),
                    Positioned(right: 0, child: _persistentButton()),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _persistentButton() {
    final target = _persistent ? _returnLevel : 'persistent';
    return Tooltip(
      message: _persistent ? '退出持续模式' : '开启持续模式',
      child: Semantics(
        button: true,
        selected: _persistent,
        label: '持续模式',
        child: InkWell(
          key: const ValueKey('persistent-mode-toggle'),
          customBorder: const CircleBorder(),
          onTap: target == null || !_selectable(target)
              ? null
              : () => widget.onChanged(target),
          child: const SizedBox.square(
            dimension: _buttonSize,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _thumbColor,
              ),
              child: Icon(
                Icons.all_inclusive,
                size: 22,
                color: Color(0xff563964),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _slider(double width) {
    if (_levels.isEmpty) return const SizedBox.shrink();
    final step = width / _levels.length;
    final thumbWidth = math.min(step, 72.0);
    final darkLabels = _labels(contrast: true);
    final labels = _labels(contrast: false);
    final canDrag = widget.enabled && _levels.length > 1;
    // Only the local slider needs fine movement detection. A short stroke on
    // an unselected label should also cancel its tap, never select that level.
    return MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(gestureSettings: const DeviceGestureSettings(touchSlop: 2)),
      child: SizedBox(
        key: const ValueKey('reasoning-effort-slider'),
        width: width,
        height: 48,
        child: AnimatedBuilder(
          animation: _position,
          builder: (context, _) {
            final position = _position.value;
            final left = (position + 0.5) * step - thumbWidth / 2;
            final ultra = _levels.indexOf('ultra');
            final blend = ultra < 0
                ? 0.0
                : (1.0 - (position - ultra).abs()).clamp(0.0, 1.0);
            final strength = position / math.max(1, _levels.length - 1);
            final blue = Color.lerp(
              const Color(0xff579fea),
              const Color(0xff266bcb),
              strength,
            );
            return Stack(
              alignment: Alignment.centerLeft,
              children: [
                const SizedBox(
                  height: 38,
                  width: double.infinity,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Color(0xff34353a),
                      borderRadius: _trackRadius,
                    ),
                  ),
                ),
                if (_index >= 0)
                  Container(
                    key: const ValueKey('reasoning-effort-track-fill'),
                    width: (position + 1) * step,
                    height: 38,
                    decoration: BoxDecoration(
                      borderRadius: _trackRadius,
                      gradient: LinearGradient(
                        colors: [
                          Color.lerp(blue, const Color(0xff6077ea), blend)!,
                          Color.lerp(
                            const Color(0xff529feb),
                            const Color(0xffbe70c2),
                            blend,
                          )!,
                        ],
                      ),
                    ),
                  ),
                labels,
                if (_index >= 0)
                  Positioned(
                    left: left,
                    width: thumbWidth,
                    height: _buttonSize,
                    child: ClipRRect(
                      clipper: const _ThumbClipper(),
                      child: Listener(
                        onPointerCancel: (_) => _finish(commit: false),
                        child: GestureDetector(
                          key: const ValueKey('reasoning-effort-thumb'),
                          behavior: HitTestBehavior.opaque,
                          dragStartBehavior: DragStartBehavior.down,
                          onHorizontalDragStart: canDrag ? _start : null,
                          onHorizontalDragUpdate: canDrag
                              ? (details) => _move(details, step)
                              : null,
                          onHorizontalDragEnd: canDrag
                              ? (_) => _finish(commit: true)
                              : null,
                          onHorizontalDragCancel: canDrag
                              ? () => _finish(commit: false)
                              : null,
                          child: ColoredBox(
                            color: _thumbColor,
                            // Clip a stationary dark copy to the thumb so a label
                            // stays readable even when only half of it is covered.
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Positioned(
                                  left: -left,
                                  width: width,
                                  top: 0,
                                  bottom: 0,
                                  child: darkLabels,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _labels({required bool contrast}) {
    final style = DefaultTextStyle.of(context).style.copyWith(
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: contrast ? const Color(0xff25212a) : codexText,
    );
    final row = Row(
      children: [
        for (final level in _levels)
          Expanded(
            child: Builder(
              builder: (context) {
                final label = widget.labelBuilder(level);
                final cell = Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: contrast
                          ? RichText(
                              text: TextSpan(text: label, style: style),
                              textScaler: MediaQuery.textScalerOf(context),
                              maxLines: 1,
                            )
                          : Text(
                              label,
                              maxLines: 1,
                              style: widget.disabledOptions.contains(level)
                                  ? style.copyWith(color: codexMuted)
                                  : style,
                            ),
                    ),
                  ),
                );
                if (contrast) return cell;
                return Semantics(
                  button: true,
                  selected: level == widget.value,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _selectable(level)
                        ? () => widget.onChanged(level)
                        : null,
                    child: cell,
                  ),
                );
              },
            ),
          ),
      ],
    );
    return contrast ? ExcludeSemantics(child: IgnorePointer(child: row)) : row;
  }
}

// Flutter only tests the rounded contour for pointer hits with a custom clipper.
class _ThumbClipper extends CustomClipper<RRect> {
  const _ThumbClipper();

  @override
  RRect getClip(Size size) => _trackRadius.toRRect(Offset.zero & size);

  @override
  bool shouldReclip(_ThumbClipper oldClipper) => false;
}

class _PersistentBubbles extends StatefulWidget {
  const _PersistentBubbles();

  @override
  State<_PersistentBubbles> createState() => _PersistentBubblesState();
}

class _PersistentBubblesState extends State<_PersistentBubbles>
    with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 12),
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
  Widget build(BuildContext context) => CustomPaint(
    key: const ValueKey('persistent-bubbles'),
    painter: _BubblePainter(_phase),
    willChange: _phase.isAnimating,
  );
}

class _BubblePainter extends CustomPainter {
  _BubblePainter(this.phase) : super(repaint: phase);

  final Animation<double> phase;

  @override
  void paint(Canvas canvas, Size size) {
    final span = size.width - _buttonSize - 16;
    if (span <= 0) return;
    final paint = Paint();
    final angle = phase.value * 2 * math.pi;
    // Whole cycles keep the paths continuous when the controller wraps.
    // Different phases and amplitudes let the bubbles turn independently.
    for (var i = 0; i < 34; i++) {
      final radius = 0.7 + i % 4 * 0.38;
      final travel = 0.12 + (i * 7 % 16) / 100;
      final center = travel + (1 - 2 * travel) * (i * 19 % 34) / 33;
      final x = center + travel * math.sin(angle * (2 + i % 2) + i * 2.4);
      final y =
          0.3 +
          (i * 13 % 41) / 100 +
          0.2 * math.sin(angle * (3 + i % 3) + i * 1.7);
      paint.color = Color.fromARGB(75 + (i * 53) % 118, 244, 228, 255);
      canvas.drawCircle(Offset(16 + x * span, y * size.height), radius, paint);
    }
  }

  @override
  bool shouldRepaint(_BubblePainter oldDelegate) => oldDelegate.phase != phase;
}

String defaultReasoningEffortLabel(String effort) => switch (effort) {
  '' => '默认',
  'none' => '无',
  'minimal' => '极低',
  'low' => '低',
  'medium' => '中',
  'high' => '高',
  'xhigh' => '极高',
  'max' => '最高',
  'ultra' => 'Ultra',
  'persistent' => '持续',
  final value => value,
};
