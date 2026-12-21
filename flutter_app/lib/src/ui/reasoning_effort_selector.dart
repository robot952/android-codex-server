import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'theme.dart';

typedef EffortLabelBuilder = String Function(String effort);

/// A compact segmented reasoning selector with discrete drag steps.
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
    this.persistentEnabled = false,
    this.onPersistentChanged,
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
  final bool persistentEnabled;
  final ValueChanged<bool>? onPersistentChanged;

  @override
  State<ReasoningEffortSelector> createState() =>
      _ReasoningEffortSelectorState();
}

class _ReasoningEffortSelectorState extends State<ReasoningEffortSelector> {
  double? _dragStartX;
  int? _dragStartIndex;
  int? _dragIndex;

  Widget _persistentToggle() => Tooltip(
    message: widget.persistentEnabled ? '关闭持续模式' : '开启持续模式',
    child: Semantics(
      button: true,
      toggled: widget.persistentEnabled,
      label: '持续模式',
      child: InkWell(
        key: const ValueKey('persistent-mode-toggle'),
        customBorder: const CircleBorder(),
        onTap: widget.enabled && widget.onPersistentChanged != null
            ? () => widget.onPersistentChanged!(!widget.persistentEnabled)
            : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 42,
          height: 42,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.persistentEnabled
                ? const Color(0xff4c3970)
                : const Color(0xff303238),
            border: Border.all(
              color: widget.persistentEnabled
                  ? const Color(0xffc49be8)
                  : const Color(0xff4a4c55),
            ),
          ),
          child: Icon(
            Icons.all_inclusive,
            size: 22,
            color: widget.persistentEnabled
                ? const Color(0xffead8ff)
                : codexMuted,
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final options = <String>[];
    for (final option in widget.options) {
      if (!options.contains(option)) options.add(option);
    }
    if (widget.value.isNotEmpty && !options.contains(widget.value)) {
      options.add(widget.value);
    }
    final selectedIndex = options.indexOf(widget.value);
    final isUltra = widget.value.toLowerCase() == 'ultra';
    final trackStart = isUltra
        ? const Color(0xff6077ea)
        : const Color(0xff3479c9);
    final trackEnd = isUltra
        ? const Color(0xffbe70c2)
        : const Color(0xff529feb);
    final canReset =
        widget.enabled &&
        widget.onReset != null &&
        widget.resetValue != null &&
        widget.value != widget.resetValue;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.headerLabel != null || widget.modelLabel != null) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 4, 8),
            child: Row(
              children: [
                const SizedBox(width: 40),
                Expanded(
                  child: Column(
                    children: [
                      if (widget.headerLabel != null)
                        Text(
                          widget.value.isEmpty
                              ? widget.headerLabel!
                              : widget.labelBuilder(widget.value),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall
                              ?.copyWith(
                                color: isUltra
                                    ? const Color(0xffd8b0ec)
                                    : codexText,
                                fontWeight: FontWeight.bold,
                              ),
                        ),
                      if (widget.modelLabel case final modelLabel?)
                        Text(
                          modelLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(
                            context,
                          ).textTheme.bodySmall?.copyWith(color: codexMuted),
                        ),
                    ],
                  ),
                ),
                if (widget.onReset != null)
                  SizedBox.square(
                    dimension: 40,
                    child: IconButton(
                      tooltip: widget.resetTooltip,
                      onPressed: canReset ? widget.onReset : null,
                      icon: const Icon(Icons.restart_alt, size: 20),
                    ),
                  )
                else
                  const SizedBox.square(dimension: 40),
              ],
            ),
          ),
        ],
        if (options.isEmpty)
          Row(
            children: [
              const Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('当前模型没有可用的思考强度档位'),
                ),
              ),
              if (widget.persistentAvailable) _persistentToggle(),
            ],
          )
        else
          Row(
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final width = constraints.maxWidth;
                    final stepWidth = options.length < 2
                        ? width
                        : width / options.length;
                    final safeIndex = selectedIndex < 0 ? 0 : selectedIndex;
                    return Listener(
                      onPointerDown: widget.enabled
                          ? (event) {
                              _dragStartX = event.position.dx;
                              _dragStartIndex = safeIndex;
                              _dragIndex = safeIndex;
                            }
                          : null,
                      child: GestureDetector(
                        key: const ValueKey('reasoning-effort-slider'),
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragStart: widget.enabled
                            ? (details) {
                                _dragStartX ??= details.globalPosition.dx;
                                _dragStartIndex ??= safeIndex;
                                _dragIndex ??= safeIndex;
                              }
                            : null,
                        onHorizontalDragUpdate: widget.enabled
                            ? (details) {
                                if (stepWidth <= 0 || options.length < 2) {
                                  return;
                                }
                                final startX = _dragStartX;
                                final startIndex = _dragStartIndex;
                                if (startX == null || startIndex == null) {
                                  return;
                                }
                                final dragDistance =
                                    details.globalPosition.dx - startX;
                                final direction = dragDistance.sign.toInt();
                                final stepCount =
                                    (dragDistance.abs() / stepWidth).floor();
                                if (stepCount == 0 || direction == 0) return;
                                var index = _dragIndex ?? safeIndex;
                                final targetIndex =
                                    (startIndex + direction * stepCount).clamp(
                                      0,
                                      options.length - 1,
                                    );
                                while (index != targetIndex) {
                                  index += direction;
                                  if (!widget.disabledOptions.contains(
                                    options[index],
                                  )) {
                                    widget.onChanged(options[index]);
                                  }
                                }
                                _dragIndex = index;
                              }
                            : null,
                        onHorizontalDragEnd: widget.enabled
                            ? (_) {
                                _dragStartX = null;
                                _dragStartIndex = null;
                                _dragIndex = null;
                              }
                            : null,
                        child: SizedBox(
                          height: 48,
                          child: Stack(
                            alignment: Alignment.centerLeft,
                            children: [
                              Container(
                                height: 42,
                                decoration: BoxDecoration(
                                  color: const Color(0xff303238),
                                  borderRadius: BorderRadius.circular(24),
                                ),
                              ),
                              if (selectedIndex >= 0)
                                AnimatedContainer(
                                  key: const ValueKey(
                                    'reasoning-effort-track-fill',
                                  ),
                                  duration: const Duration(milliseconds: 160),
                                  curve: Curves.easeOutCubic,
                                  width:
                                      width *
                                      ((selectedIndex + 1) / options.length),
                                  height: 42,
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      colors: [trackStart, trackEnd],
                                    ),
                                    borderRadius: BorderRadius.circular(24),
                                  ),
                                ),
                              if (selectedIndex >= 0)
                                AnimatedAlign(
                                  duration: const Duration(milliseconds: 160),
                                  curve: Curves.easeOutCubic,
                                  alignment: Alignment(
                                    options.length == 1
                                        ? 0
                                        : -1 +
                                              2 *
                                                  (selectedIndex + 0.5) /
                                                  options.length,
                                    0,
                                  ),
                                  child: Container(
                                    constraints: BoxConstraints(
                                      minWidth: math.min(42, width).toDouble(),
                                      maxWidth: math.min(72, width).toDouble(),
                                    ),
                                    height: 42,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xfff8f8fb),
                                      borderRadius: BorderRadius.circular(24),
                                    ),
                                  ),
                                ),
                              Row(
                                children: [
                                  for (var i = 0; i < options.length; i++)
                                    Expanded(
                                      child: Tooltip(
                                        message: widget.labelBuilder(
                                          options[i],
                                        ),
                                        child: Semantics(
                                          button: true,
                                          selected: i == selectedIndex,
                                          label: widget.labelBuilder(
                                            options[i],
                                          ),
                                          child: ExcludeSemantics(
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap:
                                                  widget.enabled &&
                                                      !widget.disabledOptions
                                                          .contains(options[i])
                                                  ? () => widget.onChanged(
                                                      options[i],
                                                    )
                                                  : null,
                                              child: Center(
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 2,
                                                      ),
                                                  child: FittedBox(
                                                    fit: BoxFit.scaleDown,
                                                    child: Text(
                                                      widget.labelBuilder(
                                                        options[i],
                                                      ),
                                                      maxLines: 1,
                                                      style: TextStyle(
                                                        fontSize: 12,
                                                        color:
                                                            widget
                                                                .disabledOptions
                                                                .contains(
                                                                  options[i],
                                                                )
                                                            ? codexMuted
                                                            : i == selectedIndex
                                                            ? const Color(
                                                                0xff25212a,
                                                              )
                                                            : codexText,
                                                        fontWeight:
                                                            i == selectedIndex
                                                            ? FontWeight.w600
                                                            : FontWeight.normal,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (widget.persistentAvailable) ...[
                const SizedBox(width: 6),
                _persistentToggle(),
              ],
            ],
          ),
      ],
    );
  }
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
  final value => value,
};
