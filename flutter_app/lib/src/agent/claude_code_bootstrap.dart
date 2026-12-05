import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/models.dart';
import 'remote_bootstrap.dart';

const managedClaudeCodeBridgeCommand =
    '~/.local/bin/codex-remote-claude-bridge';
const pinnedClaudeCodeVersion = defaultClaudeCodeVersion;
const _probePrefix = '__CODEX_REMOTE_CLAUDE_';

class ClaudeCodeRuntimeProbe {
  const ClaudeCodeRuntimeProbe({
    this.version,
    this.executablePath,
    this.nodePath,
    this.bridgePath,
    this.bridgeSha256,
    this.launcherSha256,
    this.hasBash = false,
  });

  final String? version;
  final String? executablePath;
  final String? nodePath;
  final String? bridgePath;
  final String? bridgeSha256;
  final String? launcherSha256;
  final bool hasBash;

  bool get hasSupportedVersion => RegExp(
    r'^2\.(?:[1-9]\d*)\.(?:0|[1-9]\d*)(?:\s|$)',
  ).hasMatch(version ?? '');

  bool matchesVersion(String expectedVersion) => RegExp(
    '^${RegExp.escape(expectedVersion)}(?:\\s|\$)',
  ).hasMatch(version ?? '');

  bool isCompatible(String expectedBridgeSha256, {String? expectedVersion}) =>
      (expectedVersion == null
          ? hasSupportedVersion
          : matchesVersion(expectedVersion)) &&
      (executablePath?.isNotEmpty ?? false) &&
      (nodePath?.isNotEmpty ?? false) &&
      (bridgePath?.isNotEmpty ?? false) &&
      bridgeSha256?.toLowerCase() == expectedBridgeSha256.toLowerCase() &&
      launcherSha256?.toLowerCase() ==
          ClaudeCodeBootstrap.bridgeSha256(ClaudeCodeBootstrap.launcherSource);
}

/// Installs the selected Claude CLI release and the mobile connection
/// component. The SSH user's `~/.claude` login, settings and history remain
/// untouched. Existing npm installations keep their global install prefix;
/// first installs and native installations use Claude's own installer.
class ClaudeCodeBootstrap {
  const ClaudeCodeBootstrap._();

  static const _discoverRuntime = r'''
discover_claude() {
  CLAUDE_BIN=""
  # Follow the active PATH entry first. A stale copy in ~/.local/bin must not
  # be upgraded when the shell would actually run a system installation.
  # SSH runs a non-login shell, so include common per-user npm, nvm, and
  # native-installer locations after the active PATH entry.
  for CANDIDATE in \
    "$(command -v claude 2>/dev/null || true)" \
    "$HOME/.local/bin/claude" \
    "$HOME/.npm-global/bin/claude" \
    "$HOME/.npm/bin/claude" \
    "$HOME"/.nvm/versions/node/*/bin/claude \
    "$HOME"/.local/share/claude/versions/*/claude; do
    if [ -n "$CANDIDATE" ] && [ -x "$CANDIDATE" ]; then CLAUDE_BIN="$CANDIDATE"; break; fi
  done
}
discover_claude
NODE_BIN=""
for CANDIDATE in \
  "$(command -v node 2>/dev/null || true)" \
  "$HOME"/.local/bin/node \
  "$HOME"/.nvm/versions/node/*/bin/node \
  "$HOME"/.local/share/codex-remote/runtime/*/bin/node; do
  if [ -n "$CANDIDATE" ] && [ -x "$CANDIDATE" ] && "$CANDIDATE" -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 18 ? 0 : 1)' >/dev/null 2>&1; then
    NODE_BIN="$CANDIDATE"
    break
  fi
done
if [ -n "$NODE_BIN" ]; then PATH="$(dirname "$NODE_BIN"):$PATH"; export PATH; fi
''';

  static const launcherSource =
      '#!/bin/sh\nset -eu\n$_discoverRuntime'
      r'''
if [ -z "$CLAUDE_BIN" ]; then printf '%s\n' '当前 SSH 用户未找到 Claude Code CLI，请先安装 Claude Code 2.1+；登录状态将在连接时验证' >&2; exit 65; fi
if [ -z "$NODE_BIN" ]; then printf '%s\n' 'Claude Code 连接组件需要 Node.js 18 或更新版本' >&2; exit 65; fi
export DISABLE_AUTOUPDATER=1 DISABLE_UPDATES=1
export CLAUDE_BIN
exec "$NODE_BIN" "$HOME/.local/share/codex-remote/claude/bridge.cjs" "$@"
''';

  static const probeScript =
      'set -u\n$_discoverRuntime'
      r'''
value() { printf '__CODEX_REMOTE_CLAUDE_%s=%s\n' "$1" "$2"; }
command -v bash >/dev/null 2>&1 && value HAS_BASH 1 || value HAS_BASH 0
WRAPPER="$HOME/.local/bin/codex-remote-claude-bridge"
BRIDGE="$HOME/.local/share/codex-remote/claude/bridge.cjs"
if [ -x "$WRAPPER" ] && [ -f "$BRIDGE" ]; then
  value BRIDGE "$WRAPPER"
  value BRIDGE_SHA256 "$(sha256sum "$BRIDGE" 2>/dev/null | cut -d ' ' -f 1)"
  value LAUNCHER_SHA256 "$(sha256sum "$WRAPPER" 2>/dev/null | cut -d ' ' -f 1)"
fi
if [ -n "$NODE_BIN" ]; then value NODE "$NODE_BIN"; fi
if [ -n "$CLAUDE_BIN" ]; then
  value PATH "$CLAUDE_BIN"
  value VERSION "$("$CLAUDE_BIN" --version 2>/dev/null || true)"
fi
''';

  // Do not execute Codex probes or load its proxy/auth environment for this lane.
  static const combinedProbeScript =
      r'''
set -u
value() { printf '__CODEX_REMOTE_%s=%s\n' "$1" "$2"; }
value OS "$(uname -s 2>/dev/null || printf unknown)"
value ARCH "$(uname -m 2>/dev/null || printf unknown)"
value HOME "$HOME"
if ldd --version 2>&1 | grep -qi musl; then
  value LIBC musl
elif ldd --version 2>&1 | grep -Eqi 'glibc|gnu libc'; then
  value LIBC glibc
else
  value LIBC unknown
fi
command -v sh >/dev/null 2>&1 && value HAS_SHELL 1 || value HAS_SHELL 0
command -v tar >/dev/null 2>&1 && value HAS_TAR 1 || value HAS_TAR 0
command -v sha256sum >/dev/null 2>&1 && value HAS_SHA256 1 || value HAS_SHA256 0
command -v flock >/dev/null 2>&1 && value HAS_FLOCK 1 || value HAS_FLOCK 0
command -v setsid >/dev/null 2>&1 && setsid --wait true >/dev/null 2>&1 && value HAS_SETSID_WAIT 1 || value HAS_SETSID_WAIT 0
if command -v curl >/dev/null 2>&1; then value DOWNLOADER curl
elif command -v wget >/dev/null 2>&1; then value DOWNLOADER wget
else value DOWNLOADER none
fi
'''
      '\n$probeScript';

  static ClaudeCodeRuntimeProbe parseProbe(String output) {
    final values = <String, String>{};
    for (final line in output.split(RegExp(r'\r?\n'))) {
      if (!line.startsWith(_probePrefix)) continue;
      final value = line.substring(_probePrefix.length);
      final separator = value.indexOf('=');
      if (separator >= 0) {
        values[value.substring(0, separator)] = value.substring(separator + 1);
      }
    }
    String? optional(String key) {
      final value = values[key]?.trim();
      return value == null || value.isEmpty ? null : value;
    }

    return ClaudeCodeRuntimeProbe(
      version: optional('VERSION'),
      executablePath: optional('PATH'),
      nodePath: optional('NODE'),
      bridgePath: optional('BRIDGE'),
      bridgeSha256: optional('BRIDGE_SHA256'),
      launcherSha256: optional('LAUNCHER_SHA256'),
      hasBash: optional('HAS_BASH') == '1',
    );
  }

  static AgentRuntimeInspection inspect(
    String output, {
    required String bridgeSource,
    String claudeVersion = pinnedClaudeCodeVersion,
  }) {
    final expectedVersion = validateVersion(claudeVersion);
    final host = RemoteBootstrap.parseProbe(output);
    final claude = parseProbe(output);
    final compatible =
        host.os == 'Linux' &&
        claude.isCompatible(
          bridgeSha256(bridgeSource),
          expectedVersion: expectedVersion,
        );
    return _ClaudeRuntimeInspection(
      host: host,
      claude: claude,
      expectedVersion: expectedVersion,
      command: compatible ? shellQuote(claude.bridgePath!) : null,
    );
  }

  static String installScript({
    required String bridgeSource,
    String claudeVersion = pinnedClaudeCodeVersion,
    String proxyUrl = '',
  }) {
    if (bridgeSource.trim().isEmpty) {
      throw ArgumentError.value(bridgeSource, 'bridgeSource');
    }
    final version = validateVersion(claudeVersion);
    final proxy = RemoteBootstrap.validateProxyUrl(proxyUrl);
    final replacements = <String, String>{
      '__CLAUDE_VERSION__': version,
      '__PROXY_SHELL__': shellQuote(proxy),
      '__BRIDGE_BASE64__': base64Encode(utf8.encode(bridgeSource)),
      '__LAUNCHER_BASE64__': base64Encode(utf8.encode(launcherSource)),
      '__BRIDGE_HASH__': bridgeSha256(bridgeSource),
      '__NODE_INSTALL__': RemoteBootstrap.installNodeRuntimeScript(
        proxyUrl: proxy,
      ),
      '__REDISCOVER__': _discoverRuntime,
    };
    final install = _installTemplate.replaceAllMapped(
      RegExp(replacements.keys.join('|')),
      (match) => replacements[match[0]]!,
    );
    return 'set -eu\numask 077\n$_discoverRuntime$install';
  }

  /// Returns a supported Claude Code 2.x release in canonical form.
  ///
  /// The app deliberately accepts only exact numeric versions. Channels such
  /// as `latest`, prerelease tags, and Claude Code 2.0 are not safe targets
  /// for the bridge protocol and must be rejected before a remote script is
  /// generated.
  static String validateVersion(String value) {
    final version = value.trim();
    if (!RegExp(r'^2\.(?:[1-9]\d*)\.(?:0|[1-9]\d*)$').hasMatch(version)) {
      throw ArgumentError.value(
        value,
        'claudeVersion',
        'Claude Code 版本必须是 2.1 或更新的 2.x 精确版本',
      );
    }
    return version;
  }

  static const nodeInstallStart = '::claude-prepare-node::';
  static const nodeInstallFinished = '::claude-node-ready::';

  static const _installTemplate = r'''
ROOT="$HOME/.local/share/codex-remote/claude"
BIN_DIR="$HOME/.local/bin"
if [ -L "$ROOT" ]; then printf '%s\n' 'Claude Code 连接组件目录不能是符号链接' >&2; exit 65; fi
mkdir -p "$ROOT" "$BIN_DIR"
if [ -L "$ROOT/.install.lock" ]; then exit 65; fi
exec 9>"$ROOT/.install.lock"
flock -n 9 || { printf '%s\n' 'Claude Code 连接组件正在安装，请稍后重试' >&2; exit 75; }
WORK="$(mktemp -d "$ROOT/.install.XXXXXX")"
LAUNCHER="$(mktemp "$BIN_DIR/.codex-remote-claude.XXXXXX")"
WATCHDOG_PID=""
cleanup() {
  if [ -n "$WATCHDOG_PID" ]; then
    kill -USR1 "$WATCHDOG_PID" 2>/dev/null || true
    wait "$WATCHDOG_PID" 2>/dev/null || true
  fi
  rm -f -- "$WORK/bridge.cjs" "$WORK/install.sh" "$LAUNCHER"
  rmdir -- "$WORK" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
# Keep the lock on this shell only; installer children may spawn helpers.
{
installer_owns_group() {
  IFS= read -r stat < "/proc/$$/stat" || return 1
  # Following the process name: state, parent PID, then process group ID.
  set -- ${stat##*) }
  [ "${3:-}" = "$$" ]
}
process_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  IFS= read -r stat < "/proc/$1/stat" || return 1
  case "${stat##*) }" in Z\ *|X\ *) return 1 ;; esac
}
watch_ssh() {
  trap 'exit 0' USR1
  trap '' HUP INT TERM
  while process_alive "$CODEX_REMOTE_SSH_PID" && process_alive "$$"; do sleep 1; done
  kill -TERM 0 2>/dev/null || true
}
# SSH supplies the parent PID and runs the installer in a dedicated setsid.
# Never send process-group signals in a normal interactive shell.
case "${CODEX_REMOTE_SSH_PID:-}" in
  ''|0|*[!0-9]*) ;;
  *) if installer_owns_group; then watch_ssh & WATCHDOG_PID=$!; fi ;;
esac
TARGET_VERSION='__CLAUDE_VERSION__'
CLAUDE_PROXY=__PROXY_SHELL__
export DISABLE_AUTOUPDATER=1
if [ -n "$CLAUDE_PROXY" ]; then
  export HTTP_PROXY="$CLAUDE_PROXY" HTTPS_PROXY="$CLAUDE_PROXY"
  export http_proxy="$CLAUDE_PROXY" https_proxy="$CLAUDE_PROXY"
else
  unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
fi
if [ -z "$NODE_BIN" ]; then
  ORIGINAL_CLAUDE_BIN="$CLAUDE_BIN"
  printf '%s\n' '::claude-prepare-node::'
  sh -s <<'CODEX_REMOTE_CLAUDE_NODE_INSTALL'
__NODE_INSTALL__
CODEX_REMOTE_CLAUDE_NODE_INSTALL
__REDISCOVER__
  if [ -n "$ORIGINAL_CLAUDE_BIN" ]; then CLAUDE_BIN="$ORIGINAL_CLAUDE_BIN"; fi
  if [ -z "$NODE_BIN" ]; then printf '%s\n' '共享 Node.js 安装完成但无法执行，请检查服务器环境' >&2; exit 65; fi
  printf '%s\n' '::claude-node-ready::'
fi
install_native() {
  command -v bash >/dev/null 2>&1 || { printf '%s\n' 'Claude Code 官方安装程序需要 bash' >&2; return 1; }
  if command -v curl >/dev/null 2>&1; then
    curl --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 15 --max-time 120 \
      -o "$WORK/install.sh" https://claude.ai/install.sh || return 1
  elif command -v wget >/dev/null 2>&1; then
    wget -q --https-only --timeout=30 --tries=2 -O "$WORK/install.sh" https://claude.ai/install.sh || return 1
  else
    printf '%s\n' 'Claude Code 官方安装程序需要 curl 或 wget' >&2
    return 1
  fi
  # Do not execute a partial transfer, an empty response, or a HTML login/error page.
  if [ ! -s "$WORK/install.sh" ] || ! bash -n "$WORK/install.sh" >/dev/null 2>&1; then
    printf '%s\n' '下载的 Claude Code 安装脚本无效，请检查网络或下载代理' >&2
    return 1
  fi
  bash "$WORK/install.sh" "$TARGET_VERSION" </dev/null
}
version_matches_target() {
  printf '%s' "$1" | CLAUDE_TARGET_VERSION="$TARGET_VERSION" "$NODE_BIN" -e 'let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>{const v=s.trim(), expected=process.env.CLAUDE_TARGET_VERSION;process.exit(v===expected||v.startsWith(expected+" ")?0:1)})'
}
CURRENT_VERSION=""
if [ -n "$CLAUDE_BIN" ]; then CURRENT_VERSION="$("$CLAUDE_BIN" --version 2>/dev/null || true)"; fi
if [ -z "$CLAUDE_BIN" ]; then
  printf '::progress::12||首次安装 Claude Code CLI|当前 SSH 用户，目标版本 %s\n' "$TARGET_VERSION"
  if ! install_native; then
    printf '%s\n' 'Claude Code CLI 首次安装失败，请检查服务器网络、下载代理或用户目录权限' >&2
    exit 65
  fi
  discover_claude
  if [ -z "$CLAUDE_BIN" ] || ! version_matches_target "$("$CLAUDE_BIN" --version 2>/dev/null || true)"; then
    printf '%s\n' 'Claude Code CLI 首次安装后未检测到目标版本，已停止连接组件替换' >&2
    exit 65
  fi
  printf '::progress::30||Claude Code CLI 已安装|版本 %s\n' "$TARGET_VERSION"
elif version_matches_target "$CURRENT_VERSION"; then
  printf '::progress::30||Claude Code CLI 已是目标版本|跳过版本安装 %s\n' "$TARGET_VERSION"
else
  printf '::progress::12||切换 Claude Code CLI|目标版本 %s\n' "$TARGET_VERSION"
  INSTALL_SUCCEEDED=0
  NPM_INSTALL=0
  NPM="$(dirname "$CLAUDE_BIN")/npm"
  if [ ! -x "$NPM" ]; then NPM="$(command -v npm 2>/dev/null || true)"; fi
  CLAUDE_REALPATH="$(readlink -f "$CLAUDE_BIN" 2>/dev/null || true)"
  if [ -n "$NPM" ]; then
    NPM_ROOT="$("$NPM" root --global 2>/dev/null || true)"
    if [ -n "$NPM_ROOT" ]; then
      NPM_ROOT="$(readlink -f "$NPM_ROOT" 2>/dev/null || printf '%s' "$NPM_ROOT")"
      case "$CLAUDE_REALPATH" in
        "$NPM_ROOT/@anthropic-ai/claude-code/"*) NPM_INSTALL=1 ;;
      esac
    fi
  fi
  case "$CLAUDE_REALPATH" in
    */node_modules/@anthropic-ai/claude-code/*)
      if [ "$NPM_INSTALL" -eq 0 ]; then
        printf '%s\n' '无法定位当前 Claude Code 的 npm 安装环境，请检查该 CLI 对应的 npm 路径' >&2
        exit 65
      fi
      ;;
  esac
  if [ "$NPM_INSTALL" -eq 1 ]; then
    # Do not invoke 'claude install' for npm: that can migrate to a second
    # native executable instead of updating the CLI selected by this shell.
    npm_config_audit=false npm_config_fund=false npm_config_update_notifier=false \
      "$NPM" install --global --no-audit --no-fund \
        "@anthropic-ai/claude-code@$TARGET_VERSION" >/dev/null 2>&1 && INSTALL_SUCCEEDED=1
  elif "$CLAUDE_BIN" install "$TARGET_VERSION" >/dev/null 2>&1; then
    INSTALL_SUCCEEDED=1
  fi
  if [ "$INSTALL_SUCCEEDED" -eq 0 ] && [ "$NPM_INSTALL" -eq 0 ]; then
    NATIVE_INSTALL=0
    case "$CLAUDE_REALPATH:$CLAUDE_BIN" in
      *"$HOME/.local/share/claude/versions/"*|*"$HOME/.local/bin/claude") NATIVE_INSTALL=1 ;;
    esac
    # The official native installer is scoped to the current user and leaves
    # ~/.claude untouched. It also upgrades older native launchers which do
    # not expose `claude install <version>` yet.
    if [ "$NATIVE_INSTALL" -eq 1 ] && install_native; then
      INSTALL_SUCCEEDED=1
    fi
  fi
  if [ "$INSTALL_SUCCEEDED" -eq 0 ]; then
    printf '%s\n' 'Claude Code CLI 版本安装失败，请检查当前安装权限、服务器网络或下载代理' >&2
    exit 65
  fi
  # Verify the exact entry originally discovered, never another PATH copy.
  if [ ! -x "$CLAUDE_BIN" ]; then
    printf '%s\n' 'Claude Code CLI 安装后不可执行' >&2
    exit 65
  fi
  VERSION="$("$CLAUDE_BIN" --version 2>/dev/null || true)"
  version_matches_target "$VERSION" || {
    printf '%s\n' 'Claude Code CLI 安装后版本与目标版本不一致，已停止连接组件替换' >&2
    exit 65
  }
  printf '::progress::30||Claude Code CLI 已切换|版本 %s\n' "$TARGET_VERSION"
fi
printf '::progress::45||校验 Claude Code 连接组件|准备桥接文件\n'
printf '%s' '__BRIDGE_BASE64__' | "$NODE_BIN" -e 'let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>require("node:fs").writeFileSync(process.argv[1],Buffer.from(s,"base64"),{mode:384}))' "$WORK/bridge.cjs"
ACTUAL_HASH="$(sha256sum "$WORK/bridge.cjs" | cut -d ' ' -f 1)"
[ "$ACTUAL_HASH" = '__BRIDGE_HASH__' ] || { printf '%s\n' 'Claude Code 连接组件校验失败' >&2; exit 65; }
"$NODE_BIN" --check "$WORK/bridge.cjs" >/dev/null
printf '%s' '__LAUNCHER_BASE64__' | "$NODE_BIN" -e 'let s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>require("node:fs").writeFileSync(process.argv[1],Buffer.from(s,"base64"),{mode:448}))' "$LAUNCHER"
chmod 700 "$LAUNCHER"
sh -n "$LAUNCHER"
mv -f -- "$WORK/bridge.cjs" "$ROOT/bridge.cjs"
mv -f -- "$LAUNCHER" "$BIN_DIR/codex-remote-claude-bridge"
printf '::progress::100||Claude Code 连接组件已安装|保留服务器原有登录和配置\n'
} 9>&-
''';

  static const uninstallScript = r'''
set -eu
ROOT="$HOME/.local/share/codex-remote/claude"
if [ -L "$ROOT" ]; then exit 65; fi
if [ -d "$ROOT" ]; then
  if [ -L "$ROOT/.install.lock" ]; then exit 65; fi
  exec 9>"$ROOT/.install.lock"
  flock -n 9 || { printf '%s\n' 'Claude Code 连接组件正在安装，请稍后重试' >&2; exit 75; }
  rm -f -- "$ROOT/bridge.cjs"
fi
rm -f -- "$HOME/.local/bin/codex-remote-claude-bridge" "$HOME/.local/bin/codex-remote-claude-bridge.sha256"
''';

  static String bridgeSha256(String source) =>
      sha256.convert(utf8.encode(source)).toString();
}

class _ClaudeRuntimeInspection extends AgentRuntimeInspection {
  _ClaudeRuntimeInspection({
    required AgentRuntimeInspection host,
    required ClaudeCodeRuntimeProbe claude,
    required super.expectedVersion,
    required String? command,
  }) : _claude = claude,
       super(
         os: host.os,
         architecture: host.architecture,
         home: host.home,
         libc: host.libc,
         managedVersion: claude.version,
         managedPath: claude.bridgePath,
         systemVersion: claude.version,
         systemPath: claude.executablePath,
         hasShell: host.hasShell,
         hasTar: host.hasTar,
         hasSha256: host.hasSha256,
         hasFlock: host.hasFlock,
         hasSetsidWait: host.hasSetsidWait,
         downloader: host.downloader,
         fallbackCommand: command,
       );

  final ClaudeCodeRuntimeProbe _claude;

  @override
  String? get installationProblem {
    if (fallbackCommand != null) return null;
    if (os != 'Linux') return 'Claude Code 目前支持通过 SSH 连接 Linux 服务器';
    if (!hasShell) return '服务器缺少 /bin/sh';
    if (!hasSha256) return '服务器缺少 sha256sum';
    if (!hasFlock) return '服务器缺少 flock';
    if (!hasSetsidWait) return '服务器缺少支持 --wait 的 setsid';
    if (_claude.executablePath == null) {
      if (!const {
        'x86_64',
        'amd64',
        'aarch64',
        'arm64',
      }.contains(architecture)) {
        return 'Claude Code 暂不支持在 ${architecture.isEmpty ? "未知" : architecture} 架构上首次安装';
      }
      if (!_claude.hasBash) return '首次安装 Claude Code 需要 bash';
      if (downloader == null) return '首次安装 Claude Code 需要 curl 或 wget';
    }
    if (_claude.nodePath == null) {
      // Reuse the shared, hash-checked Node installer and its platform limits
      // only when the user's own Node.js 18+ is unavailable.
      final problem = super.installationProblem;
      if (problem != null) return '准备 Claude Code 连接组件的 Node.js 失败：$problem';
    }
    return null;
  }
}
