import 'package:codex_remote/src/agent/thread_session_cache.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  var now = 1_000;

  AgentThread thread(String id, {String title = ''}) =>
      AgentThread(id: id, title: title);

  TimelineEntry entry(String id, String text) =>
      TimelineEntry(id: id, kind: TimelineKind.agentMessage, text: text);

  test('only an uninterrupted cache keeps a confirmed history start', () {
    final cache = ThreadSessionCache(maxEntries: 1);
    final one = thread('one');
    final rows = [entry('row', 'message')];
    cache.put(one, rows, reachedHistoryStart: true);
    cache.put(one, [...rows, entry('new', 'live')]);
    expect(cache.get('one')!.reachedHistoryStart, isTrue);
    cache.put(thread('other'), const []);
    cache.put(one, rows);
    expect(cache.get('one')!.hasHistoryBoundary, isFalse);
    cache.put(one, rows, reachedHistoryStart: true, nextTurnsCursor: 'next');
    expect(cache.get('one')!.reachedHistoryStart, isFalse);
    expect(cache.get('one')!.hasHistoryBoundary, isTrue);
    cache.put(one, rows);
    expect(cache.get('one')!.hasHistoryBoundary, isFalse);
  });

  test('returns fresh entries and keeps expired entries as stale fallback', () {
    final cache = ThreadSessionCache(
      ttl: const Duration(milliseconds: 100),
      nowEpochMillis: () => now,
    );
    cache.put(thread('one'), [entry('message', 'hello')]);

    expect(cache.get('one')?.timeline.single.text, 'hello');
    now += 101;
    expect(cache.get('one'), isNull);
    expect(cache.getStale('one')?.timeline.single.text, 'hello');
  });

  test('evicts the least recently used transcript', () {
    final cache = ThreadSessionCache(maxEntries: 2, nowEpochMillis: () => now);
    cache.put(thread('one'), const []);
    cache.put(thread('two'), const []);
    expect(cache.get('one'), isNotNull);

    cache.put(thread('three'), const []);

    expect(cache.getStale('one'), isNotNull);
    expect(cache.getStale('two'), isNull);
    expect(cache.getStale('three'), isNotNull);
  });

  test('bounds transcript weight and preserves valid context usage', () {
    final cache = ThreadSessionCache(
      maxWeightChars: 80,
      nowEpochMillis: () => now,
    );
    const usage = TokenUsage(modelContextWindow: 200000);

    cache.put(thread('large'), [
      entry('message', List.filled(100, 'x').join()),
    ], tokenUsage: usage);

    expect(cache.getStale('large'), isNull);
    expect(cache.contextUsage('large'), usage);
  });

  test('keeps caches isolated per server lane', () {
    final first = ThreadSessionCache(nowEpochMillis: () => now);
    final second = ThreadSessionCache(nowEpochMillis: () => now);
    first.put(thread('shared', title: 'first'), const []);
    second.put(thread('shared', title: 'second'), const []);

    expect(first.get('shared')?.thread.title, 'first');
    expect(second.get('shared')?.thread.title, 'second');
    first.clear();
    expect(second.get('shared')?.thread.title, 'second');
  });

  test('a hit with unchanged context usage reuses the immutable snapshot', () {
    final cache = ThreadSessionCache();
    final rows = [entry('m', 'first')];
    cache.put(
      thread('one'),
      rows,
      tokenUsage: const TokenUsage(modelContextWindow: 1000),
    );
    rows.clear();
    final fresh = cache.get('one')!;
    expect(fresh.timeline.single.text, 'first');
    expect(identical(fresh, cache.getStale('one')), isTrue);
  });

  test(
    'nested questions, search strings and lazy IDs count towards cache budget',
    () {
      final cache = ThreadSessionCache(maxWeightChars: 80);
      final big = 'z' * 100;
      final base = entry('one', '');
      for (final row in [
        base.copyWith(
          questions: [
            InputQuestion(
              id: 'q',
              header: '',
              question: '',
              options: [InputOption(label: 'a', description: big)],
            ),
          ],
        ),
        base.copyWith(
          commandAction: CommandAction(
            kind: CommandActionKind.search,
            query: big,
          ),
        ),
        base.copyWith(detailsItemId: big),
      ]) {
        cache.put(thread('one'), [row]);
        expect(cache.getStale('one'), isNull);
      }
    },
  );

  test('oversized update removes stale history and invalidates live reuse', () {
    final cache = ThreadSessionCache(maxWeightChars: 80, maxEntries: 1);
    cache.put(thread('one'), [entry('message', 'before')]);
    final revision = cache.invalidationRevision;
    cache.put(thread('one'), [entry('message', 'after')]);
    expect(cache.invalidationRevision, revision);
    cache.put(thread('one'), [entry('message', 'x' * 100)]);
    expect(cache.getStale('one'), isNull);
    expect(cache.invalidationRevision, greaterThan(revision));
    cache.put(thread('one'), [entry('message', 'partial delta')]);
    final rebuilt = cache.invalidationRevision;
    cache.put(thread('two'), [entry('message', 'other thread')]);
    expect(cache.invalidationRevision, greaterThan(rebuilt));
  });

  test('remove clears both transcript and context usage', () {
    final cache = ThreadSessionCache(nowEpochMillis: () => now);
    cache.put(
      thread('one'),
      const [],
      tokenUsage: const TokenUsage(modelContextWindow: 1000),
    );

    cache.remove('one');

    expect(cache.getStale('one'), isNull);
    expect(cache.contextUsage('one'), isNull);
  });

  test('marks a completed child across cached parent transcripts', () {
    final cache = ThreadSessionCache(nowEpochMillis: () => now);
    cache.put(thread('parent'), const <TimelineEntry>[
      TimelineEntry(
        id: 'child-item',
        kind: TimelineKind.subAgent,
        status: 'running',
        turnId: 'parent-turn',
        subAgentThreadId: 'child-thread',
      ),
    ], reachedHistoryStart: true);
    cache.put(thread('unrelated'), [entry('message', 'unchanged')]);

    expect(cache.updateSubAgentStatus('child-thread', 'completed'), isTrue);
    expect(cache.getStale('parent')?.timeline.single.status, 'completed');
    expect(cache.getStale('parent')?.reachedHistoryStart, isTrue);
    expect(cache.getStale('unrelated')?.timeline.single.text, 'unchanged');
    expect(cache.updateSubAgentStatus('child-thread', 'completed'), isFalse);
  });

  test('upgrades a cached interrupted child when completion arrives later', () {
    final cache = ThreadSessionCache();
    const thread = AgentThread(id: 'parent');
    cache.put(thread, const <TimelineEntry>[
      TimelineEntry(
        id: 'child-activity',
        kind: TimelineKind.subAgent,
        status: 'interrupted',
        subAgentThreadId: 'child-thread',
      ),
    ]);

    expect(cache.updateSubAgentStatus('child-thread', 'completed'), isTrue);
    expect(cache.get('parent')?.timeline.single.status, 'completed');
  });
}
