const _missingCode = 'previous_response_not_found';
final _missingPrevious = RegExp(
  r'\bprevious_response_not_found\b|'
  r'\bprevious\s+response\s+with\s+id\b\s*[:=]?\s*\S{1,512}\s+(?:(?:was|is)\s+)?not\s+found\b',
  caseSensitive: false,
);

/// A gateway status alone does not identify a missing previous response.
bool isMissingPreviousResponse(String text) =>
    _missingPrevious.hasMatch(text.replaceAll(_url, ''));

/// Only return known descriptions and HTTP codes. Provider details can contain
/// private response bodies, URLs and credentials, even on the first retry.
String codexRetryReason(Map<String, Object?> params) {
  final raw = params['error'];
  final error = raw is Map ? raw : const {};
  final info =
      error['codexErrorInfo'] ??
      error['codex_error_info'] ??
      params['codexErrorInfo'] ??
      params['codex_error_info'];
  final variant = info is Map && info.length == 1 ? info.keys.first : info;
  final kind = variant is String
      ? variant.replaceAll('_', '').toLowerCase()
      : '';
  final details =
      [
            error['additionalDetails'],
            error['additional_details'],
            params['additionalDetails'],
            params['additional_details'],
            error['message'],
            params['message'],
            raw,
          ]
          .whereType<String>()
          .map((s) => s.length > 2048 ? s.substring(0, 2048) : s)
          .join('\n')
          .toLowerCase()
          .replaceAll(_url, '');
  final code =
      _httpCode(info is Map && variant is String ? info[variant] : null) ??
      _httpCode(info) ??
      _httpCode(error) ??
      _httpCode(params) ??
      _httpStatus.firstMatch(details)?.group(1);
  final missing = _missingResponseReason(params, code);
  if (missing != null) return missing;
  if (code != null) {
    final reason = switch (code) {
      '400' => '请求无效',
      '401' => '身份验证失败',
      '403' => '访问被拒绝',
      '404' => '未找到请求的资源',
      '408' => '请求超时',
      '413' => '请求内容过大',
      '429'
          when kind == 'usagelimitexceeded' ||
              details.contains('insufficient_quota') =>
        '用量已达上限',
      '429' => '请求过于频繁',
      '500' => '服务器内部错误',
      '502' => '网关错误',
      '503' => '服务暂时不可用',
      '504' => '网关超时',
      _ => null,
    };
    return reason == null ? 'HTTP $code' : 'HTTP $code · $reason';
  }

  if (details.contains('connection timed out') ||
      details.contains('connection timeout') ||
      details.contains('connect timeout') ||
      details.contains('连接超时')) {
    return '连接超时';
  }
  if (details.contains('timed out') ||
      details.contains('timeout') ||
      details.contains('超时')) {
    return '请求超时';
  }
  if (details.contains('connection refused')) return '连接被拒绝';
  if (details.contains('connection reset')) return '连接被重置';
  if (details.contains('dns error') ||
      details.contains('failed to lookup address')) {
    return '域名解析失败';
  }
  if (details.contains('stream disconnected before completion') ||
      details.contains('stream closed before response.completed')) {
    return '响应尚未完成，数据流已断开';
  }
  if (details.contains('connection failed')) return '连接失败';
  return switch (kind) {
    'responsestreamdisconnected' => '响应尚未完成，数据流已断开',
    'responsestreamconnectionfailed' => '响应流连接失败',
    'httpconnectionfailed' => 'HTTP 连接失败',
    'responsetoomanyfailedattempts' => '重试次数已达上限',
    'contextwindowexceeded' => '超出上下文长度限制',
    'sessionbudgetexceeded' => '会话预算已用尽',
    'usagelimitexceeded' => '用量已达上限',
    'ratelimitexceeded' => '请求过于频繁',
    'serveroverloaded' => '服务器负载过高',
    'modelnotfound' => '未找到模型',
    'internalservererror' => '服务器内部错误',
    'unauthorized' => '身份验证失败',
    'badrequest' => '请求无效',
    _ => '',
  };
}

// Restrict traversal to error fields. A historical turn can also contain
// unrelated user text and tool output that mention the same error code.
String? _missingResponseReason(Map<String, Object?> params, String? status) {
  var remaining = 32;
  String? find(Object? value, String? outerCode) {
    if (--remaining < 0) return null;
    if (value is String) {
      final text = value.length > 2048 ? value.substring(0, 2048) : value;
      if (!isMissingPreviousResponse(text)) return null;
      final safe = text.toLowerCase().replaceAll(_url, '');
      final code =
          outerCode ??
          _httpStatus.firstMatch(safe)?.group(1) ??
          _bareStatus.firstMatch(safe)?.group(1);
      const reason = '上游找不到之前的响应（$_missingCode）';
      return code == null ? reason : 'HTTP $code · $reason';
    }
    if (value is! Map) return null;
    final code = outerCode ?? _httpCode(value, includeStatus: true);
    for (final key in const [
      'code',
      'message',
      'error',
      'additionalDetails',
      'additional_details',
      'details',
      'data',
      'body',
      'codexErrorInfo',
      'codex_error_info',
      'httpConnectionFailed',
      'responseStreamDisconnected',
      'responseStreamConnectionFailed',
    ]) {
      if (value[key] == null) continue;
      final result = find(value[key], code);
      if (result != null) return result;
    }
    return null;
  }

  return find(params, status);
}

final _url = RegExp(r'''(?:https?|wss?)://[^\s"'\\]+''', caseSensitive: false);
final _bareStatus = RegExp(
  r'\b([45]\d\d)[\s:·-]+(?:previous_response_not_found|previous response with id)\b',
);
final _httpStatus = RegExp(
  r'\b(?:http(?:/[\d.]+)?|(?:unexpected )?status(?: code)?)[: =]+([45]\d\d)\b',
);

String? _httpCode(Object? source, {bool includeStatus = false}) {
  if (source is! Map) return null;
  final value =
      source['httpStatusCode'] ??
      source['http_status_code'] ??
      (includeStatus
          ? source['statusCode'] ?? source['status_code'] ?? source['status']
          : null);
  final code = value is String ? int.tryParse(value, radix: 10) : value;
  return code is int && code >= 400 && code < 600 ? '$code' : null;
}
