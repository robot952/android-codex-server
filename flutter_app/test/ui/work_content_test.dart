import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ui/work_content.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('hides the backend context-compaction guidance only', () {
    expect(
      isContextCompactionSummary(
        'Head off long conversations before they cause the model to be less accurate. '
        'Start a new thread when possible to keep threads small and targeted.',
      ),
      isTrue,
    );
    expect(isContextCompactionSummary('上下文已压缩'), isFalse);
    expect(isContextCompactionSummary('正常的英文回复'), isFalse);
  });

  test('quoting compaction guidance does not delete user or tool messages', () {
    const text =
        'Why would this cause the model to be less accurate? '
        'Why should I start a new thread?';
    final rows = normalizeTimelineEntriesForDisplay([
      const TimelineEntry(id: 'q', kind: TimelineKind.userMessage, text: text),
      const TimelineEntry(id: 'log', kind: TimelineKind.notice, text: text),
    ]);
    expect(rows.map((row) => row.id), ['q', 'log']);
    expect(rows.map((row) => row.text), [text, text]);
  });

  test('a streaming tail reuses every unchanged normalized message', () {
    final history = List.generate(
      1000,
      (i) => TimelineEntry(
        id: '$i',
        kind: TimelineKind.agentMessage,
        text: '<think>draft</think>答复 $i',
      ),
    );
    final cache = TimelineDisplayCache();
    final before = cache.normalize(history);
    final after = cache.normalize([
      ...history.take(history.length - 1),
      history.last.copyWith(text: '<think>draft</think>流式新增'),
    ]);
    expect(before.every((row) => !row.text.contains('draft')), isTrue);
    expect(
      [
        for (var i = 0; i < after.length; i++)
          if (!identical(before[i], after[i])) i,
      ],
      [999],
    );
    expect(after.last.text, '流式新增');
    final hidden = history.first.copyWith(text: '<think>partial');
    expect(
      cache.normalize([hidden, history[1], hidden]).single,
      same(before[1]),
    );
    expect(cache.normalize([history[1], history[0]]), [
      same(before[1]),
      same(before[0]),
    ]);
  });

  test('normalizes provider thinking tags across timeline entry kinds', () {
    final entries = normalizeTimelineEntriesForDisplay(const <TimelineEntry>[
      TimelineEntry(
        id: 'agent-complete',
        kind: TimelineKind.agentMessage,
        text: '<thinking>内部草稿</thinking>\n最终回复',
      ),
      TimelineEntry(
        id: 'agent-streaming',
        kind: TimelineKind.agentMessage,
        text: '<think>尚未闭合的内部草稿',
      ),
      TimelineEntry(
        id: 'reasoning',
        kind: TimelineKind.reasoning,
        title: '思考过程',
        text: '<thinking>检查布局</thinking>',
        reasoningSummary: <String>['<thinking>检查布局</thinking>'],
      ),
      TimelineEntry(
        id: 'empty-reasoning',
        kind: TimelineKind.reasoning,
        title: '思考过程',
        text: '<thinking></thinking>',
      ),
    ]);

    expect(entries.map((entry) => entry.id), <String>[
      'agent-complete',
      'reasoning',
    ]);
    expect(entries.first.text, '最终回复');
    expect(entries.last.text, '检查布局');
    expect(entries.last.reasoningSummary, <String>['检查布局']);
    expect(entries.every((entry) => !entry.text.contains('<think')), isTrue);
  });

  test('drops whitespace-only agent messages that would create blank gaps', () {
    final entries = normalizeTimelineEntriesForDisplay(const <TimelineEntry>[
      TimelineEntry(
        id: 'blank-agent',
        kind: TimelineKind.agentMessage,
        text: '\n\n  \n',
      ),
      TimelineEntry(
        id: 'visible-agent',
        kind: TimelineKind.agentMessage,
        text: '实际回复',
      ),
    ]);

    expect(entries.map((entry) => entry.id), <String>['visible-agent']);
  });

  test('removes several thinking drafts while preserving visible prose', () {
    final entries = normalizeTimelineEntriesForDisplay(const <TimelineEntry>[
      TimelineEntry(
        id: 'agent',
        kind: TimelineKind.agentMessage,
        text:
            '开头\n<think>草稿一</think>\n中间\n'
            '<THINKING>草稿二</THINKING>\n结尾',
      ),
    ]);

    expect(entries.single.text, '开头\n\n中间\n\n结尾');
  });

  test('recognizes image-view tool paths from text and output', () {
    expect(
      imagePreviewPath(
        const TimelineEntry(
          id: 'image-1',
          kind: TimelineKind.tool,
          title: 'imageView',
          text: '/tmp/codex-preview.png',
        ),
      ),
      '/tmp/codex-preview.png',
    );
    expect(
      imagePreviewPath(
        const TimelineEntry(
          id: 'image-2',
          kind: TimelineKind.tool,
          title: 'view_image',
          output: 'file:///tmp/screenshot.webp',
        ),
      ),
      '/tmp/screenshot.webp',
    );
    expect(
      imagePreviewPath(
        const TimelineEntry(
          id: 'image-3',
          kind: TimelineKind.tool,
          title: '查看了图片',
          text: '"/tmp/screenshot.jpg"',
        ),
      ),
      '/tmp/screenshot.jpg',
    );
  });

  test('rejects non-image tool output and maps image mime types', () {
    expect(
      imagePreviewPath(
        const TimelineEntry(
          id: 'command',
          kind: TimelineKind.tool,
          title: 'exec_command',
          text: '/tmp/result.txt',
        ),
      ),
      isNull,
    );
    expect(imageMimeType('/tmp/screenshot.JPG'), 'image/jpeg');
    expect(imageMimeType('/tmp/screenshot.webp'), 'image/webp');
    expect(imageMimeType('/tmp/screenshot.png'), 'image/png');
    expect(isPreviewableImagePath('/tmp/SCREENSHOT.PNG'), isTrue);
    expect(isPreviewableImagePath('/tmp/archive.zip'), isFalse);
    expect(isPreviewableImagePath('relative.png'), isFalse);
  });

  test('sanitizes remote names before opening the platform save dialog', () {
    expect(imageFileName('/tmp/a:b?.png'), 'a_b_.png');
  });

  test('classifies picked images and inline text attachments', () {
    expect(attachmentMimeType('SCREENSHOT.JPG'), 'image/jpeg');
    expect(attachmentMimeType('notes.md'), 'text/plain');
    expect(attachmentMimeType('archive.zip'), 'application/octet-stream');
    expect(attachmentMimeType('camera-output', forceImage: true), 'image/*');
    expect(
      isTextAttachment('build.gradle', 'application/octet-stream'),
      isTrue,
    );
    expect(isTextAttachment('archive.zip', 'application/zip'), isFalse);
  });
}
