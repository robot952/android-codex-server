import 'dart:convert';

import 'package:markdown/markdown.dart' as md;

import '../domain/conversation_deep_link.dart';
import 'work_content.dart' show isPreviewableImagePath;

final RegExp _remoteFileToken = RegExp(r'^[A-Za-z0-9_-]+$');
final RegExp _percentEscapes = RegExp(r'(?:%[0-9A-Fa-f]{2})+|%');

const String _remoteFileLinkPrefix = 'https://codex-remote.local/remote-file/';
const String _sandboxImagePrefix = 'sandbox:/mnt/data/';
const int _maxRemoteFilePathLength = 4096;
const int _maxRemoteFileTokenLength = 6000;

final List<md.InlineSyntax> workMarkdownInlineSyntaxes = <md.InlineSyntax>[
  AdjacentHttpAutolinkSyntax(),
  _ConversationAutolinkSyntax(),
  _WorkImageSyntax(),
  _WorkLinkSyntax(),
];

/// Keep Markdown's normal image/alt parsing. For host images, let the
/// Markdown renderer attach the same tap handler used by a text link.
class _WorkImageSyntax extends md.ImageSyntax {
  @override
  md.Element createNode(
    String destination,
    String? title, {
    required List<md.Node> Function() getChildren,
  }) {
    final image = super.createNode(
      destination,
      title,
      getChildren: getChildren,
    );
    final href = remoteFileLinkForPath(destination) ?? image.attributes['src']!;
    image.attributes['src'] = href;
    final path = remoteFilePathFromLink(href);
    if (path == null || !isPreviewableImagePath(path)) return image;
    return _ImagePreviewAnchor(image, href);
  }
}

class _ImagePreviewAnchor extends md.Element {
  _ImagePreviewAnchor(this.image, String href) : super('a', [image]) {
    attributes['href'] = href;
  }

  final md.Element image;

  @override
  String get textContent => image.attributes['alt'] ?? '';
}

/// An explicit outer link takes precedence over a thumbnail's default action.
/// Handle this before rendering, including images inside emphasis, so there
/// are never competing tap recognizers over the same caption.
class _WorkLinkSyntax extends md.LinkSyntax {
  @override
  md.Node createNode(
    String destination,
    String? title, {
    required List<md.Node> Function() getChildren,
  }) {
    var hasImage = false;
    final link =
        super.createNode(
              destination,
              title,
              getChildren: () {
                final children = getChildren();
                hasImage = _unwrapImagePreviews(children);
                return children;
              },
            )
            as md.Element;
    final href = remoteFileLinkForPath(destination) ?? link.attributes['href']!;
    link.attributes['href'] = href;
    if (hasImage ||
        remoteFilePathFromLink(href) != null ||
        link.textContent.trim() == href ||
        !(href.startsWith('http://') || href.startsWith('https://'))) {
      return link;
    }
    // Transform parsed links so Markdown examples in code remain literal and
    // image nodes keep their own rendering and tap behavior.
    return md.Element('span', [
      ...link.children!,
      md.Text('\n'),
      md.Element.text('a', href)..attributes.addAll(link.attributes),
    ]);
  }

  static bool _unwrapImagePreviews(List<md.Node> nodes) {
    var hasImage = false;
    for (var index = 0; index < nodes.length; index++) {
      final node = nodes[index];
      if (node is _ImagePreviewAnchor) {
        nodes[index] = node.image;
        hasImage = true;
      } else if (node is md.Element && node.tag == 'img') {
        hasImage = true;
      } else if (node is md.Element && node.children != null) {
        hasImage = _unwrapImagePreviews(node.children!) || hasImage;
      }
    }
    return hasImage;
  }
}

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

String? remoteFileLinkForPath(String path) {
  if (!_isDownloadableRemoteFilePath(path)) return null;
  final token = base64Url.encode(utf8.encode(path)).replaceAll('=', '');
  return '$_remoteFileLinkPrefix$token';
}

String? remoteFilePathFromLink(String link) {
  if (link.startsWith(_sandboxImagePrefix)) {
    return sandboxImagePathFromLink(link);
  }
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

/// Maps a Codex artifact URI to a candidate path on the conversation's host.
/// Only raster images under the artifact root qualify; existence is checked
/// by the existing remote reader when tapped, never by a device URL handler.
String? sandboxImagePathFromLink(String link) {
  // Check the raw input before URI normalization (which can erase "..").
  if (!link.startsWith(_sandboxImagePrefix) ||
      link.length > _maxRemoteFilePathLength * 12 ||
      link.contains('?') ||
      link.contains('#')) {
    return null;
  }
  try {
    final decoded = <String>[];
    for (final encoded
        in link.substring(_sandboxImagePrefix.length).split('/')) {
      // Decode consecutive escaped UTF-8 bytes, preserving literal Unicode
      // and '+' in filenames. A lone '%' is invalid, not a second decode pass.
      final part = encoded.replaceAllMapped(
        _percentEscapes,
        (match) => Uri.decodeComponent(match[0]!),
      );
      if (part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.contains('/') ||
          part.contains('\\') ||
          part.runes.any((rune) => rune >= 0x80 && rune <= 0x9f)) {
        return null;
      }
      decoded.add(part);
    }
    final path = '/mnt/data/${decoded.join('/')}';
    return _isDownloadableRemoteFilePath(path) && isPreviewableImagePath(path)
        ? path
        : null;
  } on ArgumentError {
    return null;
  } on FormatException {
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
