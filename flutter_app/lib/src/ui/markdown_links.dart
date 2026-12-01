import 'dart:convert';

import 'package:markdown/markdown.dart' as md;

import '../domain/conversation_deep_link.dart';

final RegExp _markdownRemoteFileLink = RegExp(r'\[([^\]\r\n]+)]\((/[^\s)]+)\)');
final RegExp _markdownHttpLink = RegExp(
  r'\[([^\]\r\n]+)]\((https?://[^\s)]+)\)',
);
final RegExp _remoteFileToken = RegExp(r'^[A-Za-z0-9_-]+$');

const String _remoteFileLinkPrefix = 'https://codex-remote.local/remote-file/';
const int _maxRemoteFilePathLength = 4096;
const int _maxRemoteFileTokenLength = 6000;

final List<md.InlineSyntax> workMarkdownInlineSyntaxes = <md.InlineSyntax>[
  AdjacentHttpAutolinkSyntax(),
  _ConversationAutolinkSyntax(),
];

/// Recognize a copied conversation URI in prose without linkifying code or
/// interpreting partial/malformed URIs as navigation targets.
class _ConversationAutolinkSyntax extends md.InlineSyntax {
  _ConversationAutolinkSyntax()
    : super(
        r'''(?<![A-Za-z0-9_/%\[])asdb-agent://[^\s<>"'`，。；！？、（）【】《》「」『』]+''',
        startCharacter: 0x61,
      );

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final value = match[0]!;
    final target = value.replaceFirst(RegExp(r'[.,!;:)]+$'), '');
    if (ConversationDeepLink.tryParse(target) == null) {
      parser.addNode(md.Text(value));
    } else {
      parser.addNode(md.Element.text('a', target)..attributes['href'] = target);
      if (target.length != value.length) {
        parser.addNode(md.Text(value.substring(target.length)));
      }
    }
    return true;
  }
}

/// Extends GFM autolinks to URLs immediately following localized punctuation.
/// The upstream syntax intentionally accepts only a small ASCII prefix set,
/// which leaves text such as `内网：https://example.com` unlinked.
class AdjacentHttpAutolinkSyntax extends md.AutolinkExtensionSyntax {
  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    startMatchPos ??= parser.pos;
    final match = pattern.matchAsPrefix(parser.source, startMatchPos);
    if (match == null || match[1] == null) return false;
    if (parser.pos > 0) {
      final precededBy = String.fromCharCode(parser.charAt(parser.pos - 1));
      const validPrecedingChars = <String>{
        '\n',
        ' ',
        '*',
        '_',
        '~',
        '(',
        '>',
        '：',
        '，',
        '。',
        '；',
        '！',
        '？',
        '、',
        '（',
        '【',
        '《',
        '「',
        '『',
      };
      if (!validPrecedingChars.contains(precededBy)) return false;
    }
    parser.writeText();
    return onMatch(parser, match);
  }
}

/// Rewrites absolute server paths to internal links that are decoded locally
/// and are never sent to a browser. Labeled HTTP links keep the label as plain
/// text and expose only their destination as a link on the next line.
String markdownWithVisibleLinkDestinations(String markdown) {
  final rendered = markdown.replaceAllMapped(_markdownRemoteFileLink, (match) {
    final link = remoteFileLinkForPath(match.group(2) ?? '');
    if (link == null) return match.group(0) ?? '';
    return '[${match.group(1)}]($link)';
  });
  return rendered.replaceAllMapped(_markdownHttpLink, (match) {
    final label = (match.group(1) ?? '').trim();
    final url = match.group(2) ?? '';
    if (remoteFilePathFromLink(url) != null || label == url) {
      return match.group(0) ?? '';
    }
    return '$label\n[$url]($url)';
  });
}

String? remoteFileLinkForPath(String path) {
  if (!_isDownloadableRemoteFilePath(path)) return null;
  final token = base64Url.encode(utf8.encode(path)).replaceAll('=', '');
  return '$_remoteFileLinkPrefix$token';
}

String? remoteFilePathFromLink(String link) {
  if (!link.startsWith(_remoteFileLinkPrefix)) return null;
  final token = link.substring(_remoteFileLinkPrefix.length);
  if (token.isEmpty ||
      token.length > _maxRemoteFileTokenLength ||
      !_remoteFileToken.hasMatch(token)) {
    return null;
  }
  try {
    final bytes = base64Url.decode(base64Url.normalize(token));
    final path = utf8.decode(bytes);
    final encoded = utf8.encode(path);
    if (bytes.length != encoded.length) return null;
    for (var index = 0; index < bytes.length; index++) {
      if (bytes[index] != encoded[index]) return null;
    }
    return _isDownloadableRemoteFilePath(path) ? path : null;
  } catch (_) {
    return null;
  }
}

String remoteDownloadFileName(String path) {
  final candidate = path.split('/').last.trim();
  if (candidate.isEmpty) return 'download';
  final safe = candidate.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
  if (safe.isEmpty) return 'download';
  return safe.length <= 160 ? safe : safe.substring(safe.length - 160);
}

bool _isDownloadableRemoteFilePath(String path) =>
    path.length >= 2 &&
    path.length <= _maxRemoteFilePathLength &&
    path.startsWith('/') &&
    path.runes.every((value) => value >= 0x20 && value != 0x7f);
