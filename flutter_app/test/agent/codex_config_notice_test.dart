import 'package:codex_remote/src/agent/codex_config_notice.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

const _summary =
    'Codex is ignoring 2 unrecognized configuration settings. Check for typos or deprecated settings.';
const _alpha = 'user (/fixture/config.toml): `alpha` is ignored.';
const _beta = 'user (/fixture/config.toml): `beta` is ignored.';

CodexRpcNotification _event(String method, Map<String, Object?> params) =>
    CodexRpcNotification(
      generation: 1,
      raw: const {},
      method: method,
      params: params,
      isKnown: true,
    );

void main() {
  test(
    'startup and thread variants have one fingerprint for the same keys',
    () {
      final startup = codexConfigNoticeMessage(
        _event('configWarning', {
          'summary': _summary,
          'details': '$_alpha\n$_beta',
        }),
      );
      final replay = codexConfigNoticeMessage(
        _event('warning', {
          'message': '$_summary\r\n  $_beta\r\n    $_alpha\r\n',
        }),
      );
      expect(startup, isNotNull);
      expect(replay, isNotNull);
      expect(
        codexConfigNoticeDigest(startup!),
        codexConfigNoticeDigest(replay!),
      );
      expect(
        codexConfigNoticeDigest('$_summary\n$_alpha\n$_beta'),
        isNot(codexConfigNoticeDigest('$_summary\n$_alpha\nother')),
      );
    },
  );

  test('only recognized config advisories may use the one-time channel', () {
    expect(
      codexConfigNoticeMessage(_event('error', {'message': _summary})),
      isNull,
    );
    expect(
      codexConfigNoticeMessage(
        _event('warning', {'message': 'Something else'}),
      ),
      isNull,
    );
    expect(
      codexConfigNoticeMessage(
        _event('warning', {'message': 'note: $_summary'}),
      ),
      isNull,
    );
    expect(
      codexConfigNoticeMessage(_event('configWarning', {'summary': null})),
      isNull,
    );
  });

  test('remove only old client-generated timeline warnings', () {
    const legacy = TimelineEntry(
      id: 'notice-91',
      kind: TimelineKind.notice,
      text: _summary,
    );
    final retained = [
      legacy.copyWith(kind: TimelineKind.userMessage),
      legacy.copyWith(kind: TimelineKind.agentMessage),
      legacy.copyWith(turnId: 'turn'),
      legacy.copyWith(id: 'server-item'),
      legacy.copyWith(title: 'rawItem'),
      legacy.copyWith(text: 'An independent warning'),
    ];
    expect(
      identical(stripLegacyCodexConfigNotices(retained), retained),
      isTrue,
    );
    final result = stripLegacyCodexConfigNotices([
      legacy,
      ...retained,
      legacy.copyWith(id: 'notice-92'),
    ]);
    expect(result, retained);
  });
}
