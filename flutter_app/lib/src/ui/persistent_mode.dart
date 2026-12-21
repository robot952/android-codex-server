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

class _PersistentWorking extends StatelessWidget {
  const _PersistentWorking({required this.elapsed});
  final String elapsed;

  @override
  Widget build(BuildContext context) {
    final time = elapsed
        .replaceAll('h', '时')
        .replaceAll('m', '分')
        .replaceAll('s', '秒');
    return Semantics(
      label: '持续工作中，已运行 $time',
      excludeSemantics: true,
      child: Container(
        key: const Key('persistent-working'),
        margin: const EdgeInsets.only(top: 4, bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: _workRaised,
          borderRadius: BorderRadius.circular(32),
          border: Border.all(color: _workBorder),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.all_inclusive,
                color: _persistentAccent,
                size: 18,
              ),
              const SizedBox(width: 8),
              _WorkStatusShimmer(
                child: Text(
                  'Working',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                time,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: codexMuted),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keep the actual wire values. Only move the persistent stop to the right.
class _EffortPicker extends StatelessWidget {
  const _EffortPicker({
    required this.model,
    required this.efforts,
    required this.value,
    required this.onChanged,
  });

  final AgentModel model;
  final List<String> efforts;
  final String? value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final levels = [...efforts.where((e) => e != 'persistent'), 'persistent'];
    final selected = levels.contains(value) ? value : null;
    final reset = levels.contains(model.defaultEffort)
        ? model.defaultEffort
        : null;
    final current = selected ?? reset;
    final persistent = current == 'persistent';
    final theme = Theme.of(context).textTheme;
    return Container(
      decoration: const BoxDecoration(
        color: _workRaised,
        border: Border(top: BorderSide(color: _workBorder)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const SizedBox(width: 40),
              Expanded(
                child: Column(
                  children: [
                    Text(
                      current == null
                          ? '思考强度'
                          : reasoningEffortDisplayLabel(current),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.titleSmall?.copyWith(
                        color: persistent ? _persistentAccent : codexText,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      modelSelectionLabel([model], model.id, null),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.bodySmall?.copyWith(color: codexMuted),
                    ),
                  ],
                ),
              ),
              SizedBox.square(
                dimension: 40,
                child: IconButton(
                  tooltip: '恢复模型默认强度',
                  icon: const Icon(Icons.restart_alt, size: 20),
                  onPressed: reset == null || current == reset
                      ? null
                      : () => onChanged(reset),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (context, box) {
              final width = box.maxWidth;
              int stop(double x) => (x * levels.length / width).floor().clamp(
                0,
                levels.length - 1,
              );
              return GestureDetector(
                excludeFromSemantics: true,
                onHorizontalDragEnd: (details) {
                  if (width > 0) {
                    onChanged(levels[stop(details.localPosition.dx)]);
                  }
                },
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    gradient: const LinearGradient(
                      colors: [
                        Color(0xff382d48),
                        Color(0xff60467b),
                        Color(0xff916ba6),
                      ],
                    ),
                  ),
                  child: Row(
                    children: [
                      for (final level in levels)
                        Expanded(
                          child: _EffortStop(
                            level: level,
                            selected: level == current,
                            onTap: () => onChanged(level),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _EffortStop extends StatelessWidget {
  const _EffortStop({
    required this.level,
    required this.selected,
    required this.onTap,
  });
  final String level;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final label = reasoningEffortDisplayLabel(level);
    final color = selected ? const Color(0xff4b345e) : Colors.white;
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            key: ValueKey('effort-$level'),
            duration: const Duration(milliseconds: 140),
            margin: const EdgeInsets.all(3),
            padding: const EdgeInsets.symmetric(horizontal: 3),
            height: 36,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              color: selected ? Colors.white : Colors.transparent,
            ),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: level == 'persistent'
                  ? Icon(Icons.all_inclusive, size: 21, color: color)
                  : Text(label, style: TextStyle(fontSize: 12, color: color)),
            ),
          ),
        ),
      ),
    );
  }
}
