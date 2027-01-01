import 'package:codex_remote/src/agent/codex_retry_reason.dart';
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
