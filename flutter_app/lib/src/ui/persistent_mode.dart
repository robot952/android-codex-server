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

bool _persistentAvailable(AgentModel? model) =>
    model?.efforts.contains('persistent') == true;

List<String> _standardEfforts(List<String> efforts) =>
    efforts.where((effort) => effort != 'persistent').toList(growable: false);

String _fallbackStandardEffort(AgentModel model) {
  final defaultEffort = model.defaultEffort.trim();
  if (defaultEffort.isNotEmpty && defaultEffort != 'persistent') {
    return defaultEffort;
  }
  return _standardEfforts(model.efforts).firstOrNull ?? '';
}
