import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/codex_retry_reason.dart';
import 'package:codex_remote/src/agent/codex_turn_notice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const progress = 'Reconnecting... 1/5';
  String reason({Object? info, String? details}) => codexRetryReason({
    'willRetry': true,
    'error': {
      'message': progress,
      'codexErrorInfo': info,
      'additionalDetails': details,
    },
  });

  test('first retry prefers the structured HTTP status and omits raw data', () {
    for (final (code, expected) in [
      (401, 'HTTP 401 · 身份验证失败'),
      (429, 'HTTP 429 · 请求过于频繁'),
      (503, 'HTTP 503 · 服务暂时不可用'),
      (599, 'HTTP 599'),
    ]) {
      expect(
        reason(
          info: {
            'responseStreamDisconnected': {'httpStatusCode': code},
          },
          details:
              'unexpected status $code: internal upstream response\n'
              'url: https://fixture.invalid/private, Authorization: Bearer example',
        ),
        expected,
      );
    }
  });

  const missing = '上游找不到之前的响应（previous_response_not_found）';
  const lost = "Previous response with id 'resp_fixture' not found.";
  test('a gateway can wrap a missing response on the first retry', () {
    const params = {
      'willRetry': true,
      'error': {
        'message': progress,
        'codexErrorInfo': {
          'responseStreamDisconnected': {'httpStatusCode': 502},
        },
        'additionalDetails': {
          'status': 409,
          'error': {'code': 'previous_response_not_found', 'message': lost},
        },
      },
    };
    final text = codexTurnErrorText(params, retry: true);
    expect(text, '正在重连 1/5\nHTTP 502 · $missing');
    expect(isMissingPreviousResponse(text), isTrue);
    expect(
      reason(
        details:
            'unexpected status 502: {"url":"https://fixture.invalid/",'
            '"error":{"code":"previous_response_not_found","message":"private"}}',
      ),
      'HTTP 502 · $missing',
    );
  });

  test('explicit upstream codes and messages survive without exposing IDs', () {
    for (final params in <Map<String, Object?>>[
      {'code': 'previous_response_not_found'},
      {'error': 'previous_response_not_found'},
      {
        'error': {'message': lost},
      },
      {'message': "previous response with ID 'resp_fixture' was not found"},
    ]) {
      expect(codexTurnErrorText(params, retry: false), missing);
    }
    expect(
      reason(details: '409 previous_response_not_found'),
      'HTTP 409 · $missing',
    );
    const failure = {
      'message': 'private server body',
      'additionalDetails': {
        'statusCode': 409,
        'error': {'message': lost},
      },
    };
    expect(
      codexTurnErrorText({'willRetry': false, 'error': failure}, retry: false),
      'HTTP 409 · $missing',
    );
    final history = CodexPayloadParser.parseTurnsPage({
      'data': [
        {'id': 'failed', 'status': 'failed', 'error': failure, 'items': []},
      ],
    });
    expect(history.timeline.single.text, 'HTTP 409 · $missing');
  });

  test(
    'ordinary HTTP statuses, URLs and unrelated turn items do not imply missing history',
    () {
      for (final example in [
        'HTTP 502 · 网关错误',
        'HTTP 409',
        'Previous response is invalid',
        'unrelated_previous_response_not_found',
        'https://fixture.invalid/?q=previous_response_not_found',
      ]) {
        expect(isMissingPreviousResponse(example), isFalse);
      }
      expect(
        codexRetryReason({
          'error': {'message': 'HTTP 409'},
          'items': [
            {'message': lost},
          ],
        }),
        'HTTP 409',
      );
      expect(
        reason(
          details:
              'HTTP 502: https://fixture.invalid/previous_response_not_found',
        ),
        'HTTP 502 · 网关错误',
      );
    },
  );

  test('stream errors retain more specific causes when available', () {
    const stream = {
      'responseStreamDisconnected': {'httpStatusCode': null},
    };
    expect(reason(info: stream), '响应尚未完成，数据流已断开');
    expect(
      reason(
        info: stream,
        details: 'stream disconnected before completion: connection timed out',
      ),
      '连接超时',
    );
    expect(
      reason(info: stream, details: 'idle timeout waiting for SSE'),
      '请求超时',
    );
    expect(
      reason(
        details:
            'stream disconnected before completion: stream closed before response.completed',
      ),
      '响应尚未完成，数据流已断开',
    );
    expect(reason(info: 'rateLimitExceeded'), '请求过于频繁');
    expect(reason(info: 'modelNotFound'), '未找到模型');
    expect(reason(info: {'httpConnectionFailed': {}}), 'HTTP 连接失败');
  });

  test('recognizes detail-only status, snake case and top-level errors', () {
    expect(
      reason(details: 'unexpected status 502 Bad Gateway'),
      'HTTP 502 · 网关错误',
    );
    expect(
      codexRetryReason({'additional_details': 'HTTP/1.1 504 Gateway Timeout'}),
      'HTTP 504 · 网关超时',
    );
    expect(
      codexRetryReason({
        'codex_error_info': {
          'http_connection_failed': {'http_status_code': '503'},
        },
      }),
      'HTTP 503 · 服务暂时不可用',
    );
    expect(codexRetryReason({'error': 'connection reset by peer'}), '连接被重置');
    expect(
      codexRetryReason({
        'error': {'additional_details': 'DNS error'},
      }),
      '域名解析失败',
    );
  });

  test('unknown data, bare retry counts and invalid codes imply no cause', () {
    expect(reason(), isEmpty);
    for (final code in [
      0,
      200,
      600,
      '5030',
      null,
      ['503'],
    ]) {
      expect(
        reason(
          info: {
            'other': {'httpStatusCode': code},
          },
          details:
              'https://fixture.invalid/?timeout=5&status=503\nPrivate data',
        ),
        isEmpty,
      );
    }
    expect(
      codexRetryReason({
        'message': progress,
        'error': {
          'additionalDetails': {'message': 'private data'},
        },
      }),
      isEmpty,
    );
  });
}
