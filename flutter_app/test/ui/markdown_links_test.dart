import 'package:codex_remote/src/ui/markdown_links.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markdown/markdown.dart' as md;

void main() {
  test('shows only HTTP destinations as links on the next line', () {
    expect(
      markdownWithVisibleLinkDestinations('[文档](https://example.com/docs)'),
      '文档\n'
      '[https://example.com/docs](https://example.com/docs)',
    );
    expect(
      markdownWithVisibleLinkDestinations(
        '[https://example.com](https://example.com)',
      ),
      '[https://example.com](https://example.com)',
    );
  });

  test('keeps localized text after the visible link destination', () {
    const url = 'http://192.168.8.107/agent.apk';
    final markdown = markdownWithVisibleLinkDestinations(
      '[内网下载]($url)：仅同一局域网可用',
    );
    expect(markdown, '内网下载\n[$url]($url)：仅同一局域网可用');
    final nodes = md.Document(
      inlineSyntaxes: workMarkdownInlineSyntaxes,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parseInline(markdown);

    expect(nodes, hasLength(3));
    expect(nodes.first.textContent.trim(), '内网下载');
    expect(nodes.first, isNot(isA<md.Element>()));
    final visibleUrl = nodes.whereType<md.Element>().single;
    expect(visibleUrl.textContent, url);
    expect(visibleUrl.attributes['href'], url);
    expect(nodes.last.textContent, '：仅同一局域网可用');
  });

  test('autolinks HTTP destinations adjacent to localized punctuation', () {
    const url = 'http://192.168.8.107/codex.apk';
    final nodes = md.Document(
      inlineSyntaxes: workMarkdownInlineSyntaxes,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parseInline('内网：$url');
    final link = nodes.whereType<md.Element>().singleWhere(
      (element) => element.tag == 'a',
    );

    expect(link.textContent, url);
    expect(link.attributes['href'], url);
  });

  test('keeps URL-labelled Markdown links as one clean link', () {
    const url = 'http://frp.asdb.top:18080/agent.apk';
    final markdown = markdownWithVisibleLinkDestinations('[$url]($url)');
    final nodes = md.Document(
      inlineSyntaxes: workMarkdownInlineSyntaxes,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parseInline(markdown);

    expect(nodes, hasLength(1));
    final link = nodes.single as md.Element;
    expect(link.tag, 'a');
    expect(link.textContent, url);
    expect(link.attributes['href'], url);
  });

  test('round trips safe absolute remote file links', () {
    const path = '/home/root/build/app-release.apk';
    final link = remoteFileLinkForPath(path);

    expect(link, startsWith('https://codex-remote.local/remote-file/'));
    expect(remoteFilePathFromLink(link!), path);
    expect(markdownWithVisibleLinkDestinations('[安装包]($path)'), '[安装包]($link)');
  });

  test(
    'Codex artifact links and Markdown images resolve the same host image',
    () {
      const path = '/mnt/data/member-chat-preview/admin.png';
      const uri = 'sandbox:$path';
      final nodes =
          md.Document(
            inlineSyntaxes: workMarkdownInlineSyntaxes,
            extensionSet: md.ExtensionSet.gitHubFlavored,
          ).parseInline(
            markdownWithVisibleLinkDestinations('[查看原图]($uri) ![管理员端]($uri)'),
          );
      final elements = nodes.whereType<md.Element>().toList();
      expect(elements.map((element) => element.tag), ['a', 'a']);
      expect(remoteFilePathFromLink(elements[0].attributes['href']!), path);
      expect(remoteFilePathFromLink(elements[1].attributes['href']!), path);
      final image = elements[1].children!.single as md.Element;
      expect(image.tag, 'img');
      expect(image.attributes['alt'], '管理员端');
      expect(
        remoteFilePathFromLink('sandbox:/mnt/data/%E5%9B%BE%201%25.JPG'),
        '/mnt/data/图 1%.JPG',
      );
      expect(
        remoteFilePathFromLink('sandbox:/mnt/data/图%20🚀+%2520.png'),
        '/mnt/data/图 🚀+%20.png',
      );
    },
  );

  test(
    'preview captions respect explicit links and reject unsafe image sources',
    () {
      final doc = md.Document(inlineSyntaxes: workMarkdownInlineSyntaxes);
      const preview = 'sandbox:/mnt/data/thumbnail.png';
      const target = 'https://example.org/details';
      final outer =
          doc
                  .parseInline(
                    markdownWithVisibleLinkDestinations(
                      '[**![缩略图]($preview)**]($target)',
                    ),
                  )
                  .single
              as md.Element;
      expect(outer.attributes['href'], target);
      final strong = outer.children!.single as md.Element;
      final image = strong.children!.single as md.Element;
      expect(image.tag, 'img');
      expect(image.attributes['src'], preview);
      for (final src in [
        'sandbox:/mnt/data/folder/../image.png',
        'sandbox:/mnt/data/image.png#anchor',
        'file:///mnt/data/image.png',
      ]) {
        final node = doc.parseInline('![图]($src)').single as md.Element;
        expect(node.tag, 'img', reason: src);
      }
    },
  );

  test(
    'sandbox resolver does not launch URLs or navigate outside image artifacts',
    () {
      for (final link in [
        'https://example.org/mnt/data/test.png',
        'file:/mnt/data/test.png',
        'sandbox://server/mnt/data/test.png',
        'sandbox:///mnt/data/test.png',
        'sandbox:/mnt/database/test.png',
        'sandbox:/mnt/data',
        'sandbox:/mnt/data/',
        'sandbox:/mnt/data//test.png',
        'sandbox:/mnt/data/../private/test.png',
        'sandbox:/mnt/data/%2E%2e/private/test.png',
        'sandbox:/mnt/data/one%2Ftwo.png',
        'sandbox:/mnt/data/one%5Ctwo.png',
        'sandbox:/mnt/data/one%0Atwo.png',
        'sandbox:/mnt/data/one%00two.png',
        'sandbox:/mnt/data/one%C2%85two.png',
        'sandbox:/mnt/data/test%FF.png',
        'sandbox:/mnt/data/test%z.png',
        'sandbox:/mnt/data/test.png?x=1',
        'sandbox:/mnt/data/test.png#id',
        'sandbox:/mnt/data/file.txt',
        'sandbox:/mnt/data/${'a' * 4096}.png',
      ]) {
        expect(remoteFilePathFromLink(link), isNull, reason: link);
      }
    },
  );

  test('bare conversation links open only as whole valid URIs in prose', () {
    const link = 'asdb-agent://conversation/server-1/codex/thread-1';
    final document = md.Document(
      inlineSyntaxes: workMarkdownInlineSyntaxes,
      extensionSet: md.ExtensionSet.gitHubFlavored,
    );
    Iterable<String?> targets(String text) => document
        .parseInline(text)
        .whereType<md.Element>()
        .where((node) => node.tag == 'a')
        .map((node) => node.attributes['href']);

    expect(targets('返回：$link。'), [link]);
    expect(targets('Conversation ($link).'), [link]);
    expect(targets('[原对话]($link)'), [link]);
    expect(targets('`$link`'), isEmpty);
    expect(targets('$link?password=x'), isEmpty);
  });

  test('rejects malformed tokens and unsafe remote paths', () {
    expect(remoteFileLinkForPath('relative/file.txt'), isNull);
    expect(remoteFileLinkForPath('/tmp/bad\nname.txt'), isNull);
    expect(remoteFilePathFromLink('https://example.com/file'), isNull);
    expect(
      remoteFilePathFromLink(
        'https://codex-remote.local/remote-file/not+base64',
      ),
      isNull,
    );
  });

  test('sanitizes the suggested local download name', () {
    expect(remoteDownloadFileName('/tmp/release:a?.apk'), 'release_a_.apk');
    expect(remoteDownloadFileName('/'), 'download');
  });
}
