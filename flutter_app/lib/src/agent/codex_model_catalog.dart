import '../domain/models.dart';

/// Standard SSH sessions report the exact slugs from this CLI's bundled
/// catalogue. An absent or malformed handshake must not opt into arbitrary
/// provider IDs (e.g. a bridge, local process, or older CLI without --bundled).
Set<String> codexBundledModelIds(Object? value) {
  if (value is! List || value.isEmpty || value.length > 512) return const {};
  final ids = <String>{};
  for (final id in value) {
    if (id is! String || id.isEmpty || id.length > 200 || id.trim() != id) {
      return const {};
    }
    ids.add(id);
  }
  return Set.unmodifiable(ids);
}

bool isNativeCodexModel(String wire, Set<String> bundledIds) =>
    bundledIds.isEmpty
    ? _knownModels.containsKey(wire)
    : bundledIds.contains(wire);

List<AgentModel> nativeCodexModels(
  Iterable<AgentModel> models,
  Set<String> bundledIds,
) {
  final result = <String, AgentModel>{};
  for (final model in models) {
    final wire = model.model.trim().isEmpty
        ? model.id.trim()
        : model.model.trim();
    if (!isNativeCodexModel(wire, bundledIds)) continue;
    if (bundledIds.isNotEmpty) {
      result[wire] = model.isCustom ? model.copyWith(isCustom: false) : model;
      continue;
    }

    final reference = _knownModels[wire]!;
    // These paths cannot force the native CLI to use its bundled catalogue.
    // Preserve capabilities it actually reported, and repair missing metadata
    // only for an exact known wire name. Never classify by description/prefix.
    final missing = model.efforts.isEmpty;
    final efforts = missing ? reference.$3 : model.efforts;
    result[wire] = AgentModel(
      id: wire,
      model: wire,
      displayName: reference.$1,
      isDefault: model.isDefault,
      efforts: efforts,
      defaultEffort: !missing && efforts.contains(model.defaultEffort)
          ? model.defaultEffort
          : efforts.contains(reference.$2)
          ? reference.$2
          : efforts.first,
      contextWindowTokens: model.contextWindowTokens,
      maxOutputTokens: model.maxOutputTokens,
    );
  }
  return result.values.toList(growable: false);
}

// Exact public picker metadata from `codex debug models --bundled` in
// 0.171.0 and 0.179.0. Fallback only intersects these with model/list.
// Do not fabricate availability for a model absent from the connected CLI.
const _xhigh = ['low', 'medium', 'high', 'xhigh'];
const _max = [..._xhigh, 'max'];
const _ultra = [..._max, 'ultra'];
const _knownModels = <String, (String, String, List<String>)>{
  'gpt-6.3-astra': ('GPT-6.3-Astra', 'low', [..._ultra, 'persistent']),
  'gpt-6.2-sol': ('GPT-6.2-Sol', 'low', _ultra),
  'gpt-6.2-astra': ('GPT-6.2-Astra', 'low', _ultra),
  'gpt-6.1-terra': ('GPT-6.1 Terra', 'low', _ultra),
  'gpt-6.1-sol': ('GPT-6.1-Sol', 'low', _ultra),
  'gpt-6-astra': ('GPT-6-Astra', 'low', _ultra),
  'gpt-6-sol': ('GPT-6-Sol', 'medium', _ultra),
  'gpt-6-luna': ('GPT-6-Luna', 'medium', _max),
  'gpt-5.6-sol': ('GPT-5.6-Sol', 'low', _ultra),
  'gpt-5.6-terra': ('GPT-5.6-Terra', 'medium', _ultra),
  'gpt-5.6-luna': ('GPT-5.6-Luna', 'medium', _max),
  'gpt-daybreak-blue-latest': ('Daybreak Blue', 'low', _ultra),
  'gpt-daybreak-red-latest': ('Daybreak Red', 'medium', _ultra),
  'gpt-5.5': ('GPT-5.5', 'medium', _xhigh),
  'codex-auto-review': ('Codex Auto Review', 'medium', _max),
};
