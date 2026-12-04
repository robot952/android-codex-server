import 'dart:convert';

import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

class _LegacyImporter implements LegacyProfileImporter {
  _LegacyImporter(this.value, {this.readError, this.clearError});

  final String? value;
  final Object? readError;
  final Object? clearError;
  int calls = 0;
  int clearCalls = 0;

  @override
  Future<String?> readLegacyJson() async {
    calls++;
    if (readError != null) throw readError!;
    return value;
  }

  @override
  Future<void> clearLegacyJson() async {
    clearCalls++;
    if (clearError != null) throw clearError!;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('normalizes invalid profiles and keeps selection valid', () {
    final normalized = normalizeStoredProfiles(
      const StoredProfiles(
        profiles: [
          ServerProfile(id: '', name: '', username: '', port: 0),
          ServerProfile(id: 'same'),
          ServerProfile(id: 'same', name: 'duplicate'),
        ],
        selectedProfileId: 'missing',
      ),
    );

    expect(normalized.profiles, hasLength(2));
    expect(normalized.profiles.first.id, isNotEmpty);
    expect(normalized.profiles.first.name, '我的服务器');
    expect(normalized.profiles.first.username, 'root');
    expect(normalized.profiles.first.port, 1);
    expect(normalized.selectedProfileId, normalized.profiles.first.id);
  });

  test(
    'older profiles receive independent defaults for new Agent versions',
    () {
      final profile = ServerProfile.fromJson({
        'id': 'legacy-server',
        'name': '旧服务器',
        'codexVersion': '0.162.0',
      });

      expect(profile.codexVersion, '0.162.0');
      expect(profile.openCodeVersion, defaultOpenCodeVersion);
      expect(profile.claudeCodeVersion, defaultClaudeCodeVersion);
    },
  );

  test('secure profile storage retains all selected Agent versions', () async {
    const storage = FlutterSecureStorage();
    final store = SecureProfileStore(
      storage: storage,
      legacyImporter: _LegacyImporter(null),
    );
    const profile = ServerProfile(
      id: 'server',
      codexVersion: '0.162.0',
      openCodeVersion: '1.18.10',
      claudeCodeVersion: '2.1.292',
    );
    await store.save(
      const StoredProfiles(profiles: [profile], selectedProfileId: 'server'),
    );
    final reloaded = await SecureProfileStore(
      storage: storage,
      legacyImporter: _LegacyImporter(null),
    ).load();

    expect(reloaded.profiles.single.codexVersion, profile.codexVersion);
    expect(reloaded.profiles.single.openCodeVersion, profile.openCodeVersion);
    expect(
      reloaded.profiles.single.claudeCodeVersion,
      profile.claudeCodeVersion,
    );
  });

  test(
    'Codex config notice markers survive restart without storing the message',
    () async {
      const storage = FlutterSecureStorage();
      final store = SecureProfileStore(
        storage: storage,
        legacyImporter: _LegacyImporter(null),
      );
      const sha =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      await storage.write(
        key: SecureProfileStore.storageKey,
        value: jsonEncode({
          'profiles': [
            {'id': 'live'},
            {'id': 'bad'},
            {'id': 'wrong-type'},
          ],
        }),
      );
      final legacy = await store.load();
      expect(legacy.codexConfigNoticeDigests, isEmpty);
      final raw = legacy.toJson()
        ..['codexConfigNoticeDigests'] = {
          'live': sha,
          'deleted': sha,
          'bad': sha.toUpperCase(),
          'wrong-type': 42,
        };
      await storage.write(
        key: SecureProfileStore.storageKey,
        value: jsonEncode(raw),
      );
      final restored = await store.load();
      expect(restored.profiles, hasLength(3));
      expect(restored.codexConfigNoticeDigests, {'live': sha});
      await store.save(
        restored.copyWith(profiles: [const ServerProfile(id: 'replacement')]),
      );
      expect((await store.load()).codexConfigNoticeDigests, isEmpty);
    },
  );

  test(
    'Codex config notice marker capacity retains newest profile entries',
    () {
      const max = SecureProfileStore.maxCodexConfigNoticeDigests;
      final sha = 'a' * 64;
      final ids = [for (var i = 0; i <= max; i++) '$i'];
      final normalized = normalizeStoredProfiles(
        StoredProfiles(
          profiles: [for (final id in ids) ServerProfile(id: id)],
          codexConfigNoticeDigests: {for (final id in ids) id: sha},
        ),
      );
      expect(normalized.codexConfigNoticeDigests.keys, ids.skip(1));
    },
  );

  test('new Codex default fills missing versions without replacing pins', () {
    expect(ServerProfile.create().codexVersion, '0.171.0');
    expect(ServerProfile.fromJson({'id': 'legacy'}).codexVersion, '0.171.0');
    for (final version in ['0.153.3', '0.162.1', '0.169.0']) {
      final profile = ServerProfile.fromJson({
        'id': 'pinned',
        'codexVersion': version,
      });
      expect(
        normalizeStoredProfiles(
          StoredProfiles(profiles: [profile]),
        ).profiles.single.codexVersion,
        version,
      );
    }
  });

  test('normalizes and deduplicates persisted OpenCode model identities', () {
    final normalized = normalizeStoredProfiles(
      const StoredProfiles(
        profiles: [
          ServerProfile(
            id: 'server',
            activeAgent: AgentKind.openCode,
            agentModelSettings: {
              AgentKind.openCode: AgentModelSettings(
                preferredModel: 'gpt-5.2',
                testModel: 'codex-remote/gpt-5.1',
                customModels: [
                  CustomModelDefinition(modelId: 'gpt-5.2'),
                  CustomModelDefinition(modelId: 'custom-api/gpt-5.2'),
                  CustomModelDefinition(modelId: 'openai/gpt-5'),
                ],
                hiddenModelIds: [
                  'gpt-5.2',
                  'custom-api/gpt-5.2',
                  'openai/gpt-5',
                ],
                managedModelIds: [
                  'codex-remote/removed-model',
                  'custom-api/removed-model',
                ],
              ),
            },
          ),
        ],
      ),
    );

    final settings = normalized.profiles.single.modelSettings(
      AgentKind.openCode,
    );
    expect(settings.preferredModel, 'custom-api/gpt-5.2');
    expect(settings.testModel, 'custom-api/gpt-5.1');
    expect(settings.customModels.map((model) => model.modelId), [
      'custom-api/gpt-5.2',
      'openai/gpt-5',
    ]);
    expect(settings.hiddenModelIds, ['custom-api/gpt-5.2', 'openai/gpt-5']);
    expect(settings.managedModelIds, [
      'custom-api/gpt-5.2',
      'openai/gpt-5',
      'custom-api/removed-model',
    ]);
  });

  test('matches native limits and keeps the beginning of oversized drafts', () {
    final oversizedDraft =
        'draft-start${'x' * SecureProfileStore.maxDraftLength}draft-end';
    final drafts = <String, String>{
      for (
        var index = 0;
        index < SecureProfileStore.maxComposerDrafts + 5;
        index++
      )
        'draft-$index': index == SecureProfileStore.maxComposerDrafts + 4
            ? oversizedDraft
            : 'draft $index',
    };
    final preferences = <String, ThreadModelPreference>{
      for (
        var index = 0;
        index < SecureProfileStore.maxThreadModelPreferences + 5;
        index++
      )
        'preference-$index': ThreadModelPreference(model: 'model-$index'),
    };
    final timings = <String, TurnTiming>{
      for (
        var index = 0;
        index < SecureProfileStore.maxCompletedTurnTimings + 5;
        index++
      )
        'timing-$index': TurnTiming(
          threadId: 'thread-$index',
          startedAtMillis: index,
          completedAtMillis: index + 1,
        ),
    };

    final normalized = normalizeStoredProfiles(
      StoredProfiles(
        composerDrafts: drafts,
        threadModelPreferences: preferences,
        completedTurnTimings: timings,
      ),
    );

    expect(
      normalized.composerDrafts,
      hasLength(SecureProfileStore.maxComposerDrafts),
    );
    expect(normalized.composerDrafts.containsKey('draft-0'), isFalse);
    final boundedDraft = normalized.composerDrafts.values.last;
    expect(boundedDraft, hasLength(SecureProfileStore.maxDraftLength));
    expect(boundedDraft, oversizedDraft.substring(0, boundedDraft.length));
    expect(boundedDraft, startsWith('draft-start'));
    expect(boundedDraft, isNot(endsWith('draft-end')));
    expect(
      normalized.threadModelPreferences,
      hasLength(SecureProfileStore.maxThreadModelPreferences),
    );
    expect(
      normalized.threadModelPreferences.containsKey('preference-0'),
      false,
    );
    expect(
      normalized.completedTurnTimings,
      hasLength(SecureProfileStore.maxCompletedTurnTimings),
    );
    expect(normalized.completedTurnTimings.containsKey('timing-0'), false);
  });

  test('migrates early Flutter agent key segments to stable native names', () {
    const codexKey = 'server\u0000Codex\u0000thread';
    const earlyCodexKey = 'server\u0000codex\u0000thread';
    const openCodeKey = 'server\u0000OpenCode\u0000thread';
    const earlyOpenCodeKey = 'server\u0000openCode\u0000thread';
    const legacyCodexKey = 'server\u0000thread';

    final normalized = normalizeStoredProfiles(
      const StoredProfiles(
        composerDrafts: {
          earlyCodexKey: 'early value',
          codexKey: 'canonical value',
          earlyOpenCodeKey: 'open value',
          legacyCodexKey: 'legacy value',
        },
        threadModelPreferences: {
          earlyOpenCodeKey: ThreadModelPreference(model: 'open-model'),
        },
        completedTurnTimings: {
          earlyCodexKey: TurnTiming(
            threadId: 'thread',
            startedAtMillis: 1,
            completedAtMillis: 2,
          ),
        },
      ),
    );

    expect(normalized.composerDrafts[codexKey], 'canonical value');
    expect(normalized.composerDrafts[openCodeKey], 'open value');
    expect(normalized.composerDrafts[legacyCodexKey], 'legacy value');
    expect(normalized.composerDrafts.containsKey(earlyCodexKey), isFalse);
    expect(normalized.composerDrafts.containsKey(earlyOpenCodeKey), isFalse);
    expect(normalized.threadModelPreferences[openCodeKey]?.model, 'open-model');
    expect(normalized.completedTurnTimings[codexKey]?.threadId, 'thread');
  });

  test('imports legacy encrypted payload once and persists v2', () async {
    final legacy = _LegacyImporter(
      jsonEncode({
        'profiles': [
          {'id': 'legacy', 'name': '旧服务器', 'authMode': 'Password'},
        ],
        'selectedProfileId': 'legacy',
      }),
    );
    final storage = const FlutterSecureStorage();
    final store = SecureProfileStore(storage: storage, legacyImporter: legacy);

    final loaded = await store.load();
    expect(loaded.profiles.single.name, '旧服务器');
    expect(loaded.profiles.single.authMode, AuthMode.password);
    expect(legacy.calls, 1);
    expect(legacy.clearCalls, 1);

    final persisted = await storage.read(key: SecureProfileStore.storageKey);
    expect(persisted, isNotNull);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      SecureProfileStore.migrationMarkerValue,
    );

    final secondImporter = _LegacyImporter(null);
    final second = SecureProfileStore(
      storage: storage,
      legacyImporter: secondImporter,
    );
    expect((await second.load()).profiles.single.id, 'legacy');
    expect(secondImporter.calls, 0);
    expect(secondImporter.clearCalls, 0);
  });

  test('marks a genuinely absent legacy store as migrated', () async {
    final legacy = _LegacyImporter(null);
    const storage = FlutterSecureStorage();
    final store = SecureProfileStore(storage: storage, legacyImporter: legacy);

    expect(await store.load(), const StoredProfiles());
    expect(legacy.calls, 1);
    expect(legacy.clearCalls, 0);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      SecureProfileStore.migrationMarkerValue,
    );
    expect(await storage.read(key: SecureProfileStore.storageKey), isNull);
  });

  test(
    'propagates legacy platform errors without committing migration',
    () async {
      final legacy = _LegacyImporter(
        null,
        readError: PlatformException(code: 'legacy_read_failed'),
      );
      const storage = FlutterSecureStorage();
      final store = SecureProfileStore(
        storage: storage,
        legacyImporter: legacy,
      );

      await expectLater(store.load(), throwsA(isA<PlatformException>()));
      expect(legacy.calls, 1);
      expect(legacy.clearCalls, 0);
      expect(await storage.read(key: SecureProfileStore.storageKey), isNull);
      expect(
        await storage.read(key: SecureProfileStore.migrationMarkerKey),
        isNull,
      );
    },
  );

  test('existing v2 content completes cleanup without reading v1', () async {
    FlutterSecureStorage.setMockInitialValues({
      SecureProfileStore.storageKey: jsonEncode({
        'profiles': [
          {'id': 'current'},
        ],
      }),
    });
    final legacy = _LegacyImporter(
      null,
      readError: StateError('v1 should not be read'),
    );
    const storage = FlutterSecureStorage();
    final store = SecureProfileStore(storage: storage, legacyImporter: legacy);

    expect((await store.load()).profiles.single.id, 'current');
    expect(legacy.calls, 0);
    expect(legacy.clearCalls, 1);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      SecureProfileStore.migrationMarkerValue,
    );
  });

  test(
    'migration marker prevents stale v1 content from being restored',
    () async {
      FlutterSecureStorage.setMockInitialValues({
        SecureProfileStore.migrationMarkerKey:
            SecureProfileStore.migrationMarkerValue,
      });
      final legacy = _LegacyImporter(
        jsonEncode({
          'profiles': [
            {'id': 'stale'},
          ],
        }),
      );
      const storage = FlutterSecureStorage();
      final store = SecureProfileStore(
        storage: storage,
        legacyImporter: legacy,
      );

      expect(await store.load(), const StoredProfiles());
      expect(legacy.calls, 0);
      expect(legacy.clearCalls, 0);
      expect(await storage.read(key: SecureProfileStore.storageKey), isNull);
    },
  );

  test('retries cleanup before writing the migration marker', () async {
    final payload = jsonEncode({
      'profiles': [
        {'id': 'legacy'},
      ],
    });
    final failingImporter = _LegacyImporter(
      payload,
      clearError: StateError('clear failed'),
    );
    const storage = FlutterSecureStorage();
    final firstStore = SecureProfileStore(
      storage: storage,
      legacyImporter: failingImporter,
    );

    await expectLater(firstStore.load(), throwsStateError);
    expect(failingImporter.calls, 1);
    expect(failingImporter.clearCalls, 1);
    expect(await storage.read(key: SecureProfileStore.storageKey), isNotNull);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      isNull,
    );

    final retryImporter = _LegacyImporter(null);
    final retryStore = SecureProfileStore(
      storage: storage,
      legacyImporter: retryImporter,
    );
    expect((await retryStore.load()).profiles.single.id, 'legacy');
    expect(retryImporter.calls, 0);
    expect(retryImporter.clearCalls, 1);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      SecureProfileStore.migrationMarkerValue,
    );
  });

  test('corrupt persisted content degrades to an empty store', () async {
    FlutterSecureStorage.setMockInitialValues({
      SecureProfileStore.storageKey: '{not-json',
    });
    final store = SecureProfileStore(legacyImporter: _LegacyImporter(null));

    expect(await store.load(), const StoredProfiles());
  });

  test('corrupt legacy content remains available for a future retry', () async {
    final legacy = _LegacyImporter('{not-json');
    const storage = FlutterSecureStorage();
    final store = SecureProfileStore(storage: storage, legacyImporter: legacy);

    expect(await store.load(), const StoredProfiles());
    expect(legacy.calls, 1);
    expect(legacy.clearCalls, 0);
    expect(await storage.read(key: SecureProfileStore.storageKey), isNull);
    expect(
      await storage.read(key: SecureProfileStore.migrationMarkerKey),
      isNull,
    );
  });
}
