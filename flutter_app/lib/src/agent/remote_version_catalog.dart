import 'dart:async';
import 'dart:convert';

import '../domain/models.dart';
import '../ssh/ssh_server_client.dart';
import 'npm_version_catalog.dart';
import 'remote_bootstrap.dart';

enum VersionNetwork { server, serverProxy, device }

/// Only pass the public npm package name for the selected CLI to the SSH host.
/// No package installation, profile writes, or provider credentials are needed.
class RemoteVersionCatalog {
  const RemoteVersionCatalog(this.host);

  final RemoteServerScriptClient host;

  Future<List<String>> fetch(AgentKind agent, {String? proxyUrl}) async {
    final catalog = switch (agent) {
      AgentKind.codex => const NpmVersionCatalog(
        packageName: '@openai/codex',
        pinnedVersion: defaultCodexVersion,
        label: 'Codex',
      ),
      AgentKind.openCode => const OpenCodeVersionCatalog(),
      AgentKind.claudeCode => const ClaudeCodeVersionCatalog(),
    };
    final proxy = RemoteBootstrap.validateProxyUrl(proxyUrl ?? '');
    if (proxyUrl != null && proxy.isEmpty) {
      throw ArgumentError('请填写服务器可访问的代理地址');
    }
    if (proxy.isNotEmpty) {
      final uri = Uri.parse(proxy);
      if (uri.port < 1 ||
          uri.port > 65535 ||
          uri.hasQuery ||
          uri.hasFragment ||
          (uri.path.isNotEmpty && uri.path != '/')) {
        throw ArgumentError('请检查代理地址和端口，不要包含路径或参数');
      }
    }
    final script = _script
        .replaceAll('@@REGISTRY@@', shellQuote(catalog.registryUri.toString()))
        .replaceAll('@@PROXY@@', shellQuote(proxy));
    final String output;
    try {
      output = await host.runShellScript(
        script,
        timeout: const Duration(seconds: 35),
        maxOutputBytes: 64 * 1024,
      );
    } on TimeoutException {
      rethrow;
    } catch (error) {
      // Remote stderr may contain command details. Never echo it to the UI.
      if (error is StateError && error.message == '远程命令执行超时') {
        throw TimeoutException('服务器查询超时');
      }
      throw StateError('无法通过 SSH 查询版本，请检查服务器连接');
    }
    final result = const LineSplitter()
        .convert(output)
        .lastWhere((line) => line.startsWith(_marker), orElse: () => '');
    if (result.isEmpty) throw const FormatException('服务器未返回版本列表');
    final payload = result.substring(_marker.length);
    if (!payload.startsWith('[')) throw StateError(_failure(payload));
    final candidates = jsonDecode(payload);
    if (candidates is! List) throw const FormatException('版本列表格式无效');
    return catalog.stableVersions(candidates.whereType<String>());
  }

  static const _marker = 'AGENT_VERSIONS=';

  static String _failure(String status) {
    if (status != 'HTTP 429' && RegExp(r'^HTTP [1-5]\d{2}$').hasMatch(status)) {
      return '版本源请求失败（$status）';
    }
    return switch (status) {
      'CURL' => '服务器缺少 curl，可改用本机查询',
      'PARSER' => '服务器缺少 Node.js 或 Python 3，可改用本机查询',
      'TIMEOUT' => '服务器查询版本超时，请检查网络或切换查询方式',
      'PROXY' => '无法连接服务器代理，请检查地址、端口和认证',
      'DNS' => '服务器无法解析版本源域名',
      'TLS' => '服务器无法验证版本源或代理的 TLS 连接',
      'LIMIT' => '版本列表过大，请稍后重试',
      'FORMAT' => '版本源未返回有效的版本列表',
      'HTTP 429' => '版本源请求过于频繁，请稍后重试',
      _ => '服务器无法获取版本，请检查网络或切换查询方式',
    };
  }

  // Keep multi-megabyte package metadata off the mobile connection. Run only
  // the downloader with a proxy, without including the URL in command args.
  static const _script = r'''
set -u
fail() { printf 'AGENT_VERSIONS=%s\n' "$1"; exit 0; }
command -v curl >/dev/null 2>&1 || fail CURL
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
proxy=@@PROXY@@
umask 077
body="$(mktemp)" || fail TEMP
trap 'rm -f "$body"' EXIT
trap 'exit 1' HUP INT TERM
fetch() (
  ulimit -f 65536 || exit 63
  if [ -n "$proxy" ]; then export https_proxy="$proxy"; fi
  curl --disable --silent --compressed --proto '=https' \
    --connect-timeout 10 --max-time 28 --max-filesize 33554432 \
    --header 'Accept: application/vnd.npm.install-v1+json' \
    --output "$body" --write-out '%{http_code} %{http_connect}' @@REGISTRY@@
)
status="$(fetch 2>/dev/null)"
code=$?
case "$status" in *' 407') fail PROXY ;; esac
case "$code" in
  0) ;;
  5|97) fail PROXY ;;
  6) fail DNS ;;
  7) [ -z "$proxy" ] || fail PROXY; fail NETWORK ;;
  28) fail TIMEOUT ;;
  35|51|60|77) fail TLS ;;
  63|153) fail LIMIT ;;
  *) fail NETWORK ;;
esac
http="${status%% *}"
[ "$http" = 200 ] || fail "HTTP $http"

for node in "$HOME"/.local/share/codex-remote/runtime/*/bin/node \
    "$(command -v node 2>/dev/null)" "$HOME"/.local/bin/node \
    "$HOME"/.nvm/versions/node/*/bin/node; do
  [ -x "$node" ] || continue
  "$node" -e '
    const p = JSON.parse(require("fs").readFileSync(0, "utf8"));
    if (!p.versions || typeof p.versions !== "object" || Array.isArray(p.versions)) process.exit(1);
    const values = Object.keys(p.versions).concat((p["dist-tags"] || {}).latest);
    const versions = values.filter(v => typeof v === "string" && /^\d{1,9}\.\d{1,9}\.\d{1,9}$/.test(v));
    console.log("AGENT_VERSIONS=" + JSON.stringify(versions));
  ' <"$body" 2>/dev/null || fail FORMAT
  exit 0
done
command -v python3 >/dev/null 2>&1 || fail PARSER
python3 -I -c '
import json, re, sys
p = json.load(sys.stdin)
versions = list(p["versions"].keys()) + [p.get("dist-tags", {}).get("latest")]
stable = [v for v in versions if isinstance(v, str) and re.fullmatch(r"[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}", v)]
print("AGENT_VERSIONS=" + json.dumps(stable, separators=(",", ":")))
' <"$body" 2>/dev/null || fail FORMAT
''';
}
