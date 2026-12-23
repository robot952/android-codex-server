import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:codex_remote/src/agent/remote_bootstrap.dart';
import 'package:codex_remote/src/agent/remote_install_error.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

class _ConnectedTestClient extends DartSshServerClient {
  _ConnectedTestClient(this.sshClient);

  final SSHClient sshClient;

  @override
  SSHClient requireSshClient() => sshClient;
}

class _FakeSshClient implements SSHClient {
  _FakeSshClient(this.session);

  final SSHSession session;
  final List<String> commands = <String>[];

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
  }) async {
    commands.add(command);
    return session;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SftpSshClient implements SSHClient {
  _SftpSshClient(this.client);

  final SftpClient client;
  int requests = 0;

  @override
  Future<SftpClient> sftp() async {
    requests++;
    return client;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AttachmentSftpClient implements SftpClient {
  final events = <String>[];

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    events.add('stat $path $followLink');
    if (path == '/missing') {
      throw SftpStatusError(SftpStatusCode.noSuchFile, 'Missing');
    }
    return SftpFileAttrs(
      size: path == '/empty' ? 0 : 8,
      mode: SftpFileMode.value(switch (path) {
        '/dir' => 0x4000,
        '/link' => 0xa000,
        _ => 0x8000,
      }),
    );
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    events.add('open $path');
    if (mode != SftpFileOpenMode.read || path == '/denied') {
      throw SftpStatusError(SftpStatusCode.permissionDenied, 'Denied');
    }
    return _AttachmentFile(() => events.add('close $path'));
  }

  @override
  Future<void> close() async => events.add('close sftp');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _AttachmentFile implements SftpFile {
  _AttachmentFile(this.onClose);
  final void Function() onClose;

  @override
  Future<void> close() async => onClose();

  // Any attempt to read or write bytes must fail the check.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CopySftpClient implements SftpClient {
  _CopySftpClient({this.sourceDirectory = false, this.collideOnCreate = false});

  static const source = '/source/item';
  static const destination = '/destination';
  static const target = '/destination/item';
  final bool sourceDirectory;
  final bool collideOnCreate;
  final sourceFile = _CopySftpFile();
  final targetFile = _CopySftpFile(failWrite: true);
  final removedPaths = <String>[];
  bool targetExists = false;
  bool wasClosed = false;

  SftpFileAttrs _attributes(bool directory) => SftpFileAttrs(
    size: directory ? 0 : 3,
    mode: SftpFileMode.value(directory ? 0x4000 : 0x8000),
  );

  @override
  Future<String> absolute(String path) async => path;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    if (path == destination) return _attributes(true);
    if (path == source || (path == target && targetExists)) {
      return _attributes(sourceDirectory);
    }
    throw SftpStatusError(SftpStatusCode.noSuchFile, 'Missing');
  }

  void _createTarget(String path) {
    if (path != target) throw StateError('Unexpected target $path');
    targetExists = true;
    if (collideOnCreate) {
      throw SftpStatusError(SftpStatusCode.failure, 'Target already exists');
    }
  }

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async {
    if (path == source) return sourceFile;
    _createTarget(path);
    return targetFile;
  }

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async {
    _createTarget(path);
  }

  @override
  Stream<List<SftpName>> readdir(String path) => const Stream.empty();

  @override
  Future<void> remove(String path) async {
    removedPaths.add(path);
    targetExists = false;
  }

  @override
  Future<void> rmdir(String path) => remove(path);

  @override
  Future<void> close() async {
    wasClosed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CopySftpFile implements SftpFile {
  _CopySftpFile({this.failWrite = false});

  final bool failWrite;
  bool wasClosed = false;

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int bytesRead)? onProgress,
    int chunkSize = 32768,
    int maxPendingRequests = 1,
  }) => Stream.value(Uint8List.fromList(<int>[1, 2, 3]));

  @override
  Future<void> writeBytes(Uint8List data, {int offset = 0}) async {
    if (failWrite) throw StateError('Write failed');
  }

  @override
  Future<void> close() async {
    wasClosed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSshSession implements SSHSession {
  _FakeSshSession({
    this.stdoutText = '',
    this.stderrText = '',
    this.stdoutChunks = const <List<int>>[],
    this.stderrChunks = const <List<int>>[],
    this.exitCode = 0,
    this.finishOnStdinClose = true,
  }) {
    _stdinController.stream.listen(
      stdinBytes.addAll,
      onDone: () {
        stdinClosed = true;
        if (finishOnStdinClose) finish();
      },
    );
  }

  final String stdoutText;
  final String stderrText;
  final List<List<int>> stdoutChunks;
  final List<List<int>> stderrChunks;
  final bool finishOnStdinClose;
  final List<int> stdinBytes = <int>[];
  final StreamController<Uint8List> _stdinController =
      StreamController<Uint8List>();
  final StreamController<Uint8List> _stdoutController =
      StreamController<Uint8List>();
  final StreamController<Uint8List> _stderrController =
      StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  bool stdinClosed = false;
  bool wasClosed = false;
  bool _finished = false;

  @override
  final int? exitCode;

  @override
  Future<void> get done => _done.future;

  @override
  StreamSink<Uint8List> get stdin => _stdinController.sink;

  @override
  Stream<Uint8List> get stdout => _stdoutController.stream;

  @override
  Stream<Uint8List> get stderr => _stderrController.stream;

  void finish() {
    if (_finished) return;
    _finished = true;
    if (stdoutChunks.isNotEmpty) {
      for (final chunk in stdoutChunks) {
        _stdoutController.add(Uint8List.fromList(chunk));
      }
    } else if (stdoutText.isNotEmpty) {
      _stdoutController.add(Uint8List.fromList(utf8.encode(stdoutText)));
    }
    if (stderrChunks.isNotEmpty) {
      for (final chunk in stderrChunks) {
        _stderrController.add(Uint8List.fromList(chunk));
      }
    } else if (stderrText.isNotEmpty) {
      _stderrController.add(Uint8List.fromList(utf8.encode(stderrText)));
    }
    unawaited(_stdoutController.close());
    unawaited(_stderrController.close());
    if (!_done.isCompleted) _done.complete();
  }

  @override
  void close() {
    wasClosed = true;
    finish();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'attachment preflight opens each file once without downloading',
    () async {
      final sftp = _AttachmentSftpClient();
      final ssh = _SftpSshClient(sftp);
      final client = _ConnectedTestClient(ssh);
      await client.checkRemoteAttachments([]);
      await expectLater(
        client.checkRemoteAttachments(['relative']),
        throwsStateError,
      );
      expect(ssh.requests, 0);
      await client.checkRemoteAttachments(['/a', '/b', '/a']);
      expect(ssh.requests, 1);
      expect(sftp.events, [
        'stat /a false',
        'open /a',
        'close /a',
        'stat /b false',
        'open /b',
        'close /b',
        'close sftp',
      ]);
    },
  );

  test('invalid or unreadable attachments abort and close SFTP', () async {
    for (final path in ['/missing', '/dir', '/link', '/empty', '/denied']) {
      final sftp = _AttachmentSftpClient();
      final client = _ConnectedTestClient(_SftpSshClient(sftp));
      await expectLater(
        client.checkRemoteAttachments(['/valid', path, '/later']),
        throwsStateError,
      );
      expect(sftp.events, [
        'stat /valid false',
        'open /valid',
        'close /valid',
        'stat $path false',
        if (path == '/denied') 'open /denied',
        'close sftp',
      ]);
    }
  });

  for (final directory in <bool>[false, true]) {
    test(
      'copy preserves a concurrently created ${directory ? 'directory' : 'file'}',
      () async {
        final sftp = _CopySftpClient(
          sourceDirectory: directory,
          collideOnCreate: true,
        );
        final client = _ConnectedTestClient(_SftpSshClient(sftp));

        await expectLater(
          client.transferRemoteFiles(
            <String>[_CopySftpClient.source],
            _CopySftpClient.destination,
            RemoteFileTransferMode.copy,
          ),
          throwsA(isA<SftpStatusError>()),
        );

        expect(sftp.targetExists, isTrue);
        expect(sftp.removedPaths, isEmpty);
        expect(sftp.wasClosed, isTrue);
        if (!directory) expect(sftp.sourceFile.wasClosed, isTrue);
        expect(sftp.targetFile.wasClosed, isFalse);
      },
    );
  }

  test('copy removes its own partial file after a write failure', () async {
    final sftp = _CopySftpClient();
    final client = _ConnectedTestClient(_SftpSshClient(sftp));

    await expectLater(
      client.transferRemoteFiles(
        <String>[_CopySftpClient.source],
        _CopySftpClient.destination,
        RemoteFileTransferMode.copy,
      ),
      throwsA(isA<StateError>()),
    );

    expect(sftp.targetExists, isFalse);
    expect(sftp.removedPaths, <String>[_CopySftpClient.target]);
    expect(sftp.sourceFile.wasClosed, isTrue);
    expect(sftp.targetFile.wasClosed, isTrue);
    expect(sftp.wasClosed, isTrue);
  });

  test('runs shell scripts through fixed sh -s command and stdin', () async {
    const apiKey = 'secret-key-not-for-command-line';
    const script = 'printf "%s" "$apiKey"\n';
    final session = _FakeSshSession(stdoutText: 'ok\n');
    final sshClient = _FakeSshClient(session);
    final RemoteServerScriptClient client = _ConnectedTestClient(sshClient);

    final result = await client.runShellScript(script);

    expect(sshClient.commands, <String>['sh -s']);
    expect(sshClient.commands.single, isNot(contains(apiKey)));
    expect(utf8.decode(session.stdinBytes), script);
    expect(session.stdinClosed, isTrue);
    expect(result, 'ok\n');
  });

  test(
    'streams the fixed installer command without exposing its script',
    () async {
      const proxy = 'https://proxy.example:8443';
      final script = RemoteBootstrap.installScript(proxyUrl: proxy);
      final session = _FakeSshSession(stdoutText: 'installed\n');
      final sshClient = _FakeSshClient(session);
      final RemoteServerStreamingScriptClient client = _ConnectedTestClient(
        sshClient,
      );

      final result = await client.runStreamingShellScript(
        script,
        command: remoteInstallCommand,
      );

      expect(sshClient.commands, <String>[remoteInstallCommand]);
      expect(sshClient.commands.single, isNot(contains(proxy)));
      expect(sshClient.commands.single, isNot(contains('set -eu')));
      expect(sshClient.commands.single, isNot(contains(script)));
      expect(utf8.decode(session.stdinBytes), script);
      expect(session.stdinClosed, isTrue);
      expect(result, 'installed\n');
    },
  );

  test('decodes UTF-8 and CRLF progress lines across chunks', () async {
    const output =
        '::progress::52||复用现有 Node.js 运行时|独立环境已就绪\r\n'
        '::progress::100||安装完成|未换行';
    const errorOutput = '下载警告跨块\r\n错误尾行';
    final bytes = utf8.encode(output);
    final errorBytes = utf8.encode(errorOutput);
    final firstChineseByte = utf8.encode('::progress::52||').length;
    final carriageReturn = bytes.indexOf(0x0d);
    final secondLineChineseByte = utf8
        .encode(
          '::progress::52||复用现有 Node.js 运行时|独立环境已就绪\r\n'
          '::progress::100||',
        )
        .length;
    final session = _FakeSshSession(
      stdoutChunks: <List<int>>[
        bytes.sublist(0, firstChineseByte + 1),
        bytes.sublist(firstChineseByte + 1, carriageReturn + 1),
        bytes.sublist(carriageReturn + 1, secondLineChineseByte + 2),
        bytes.sublist(secondLineChineseByte + 2),
      ],
      stderrChunks: <List<int>>[
        errorBytes.sublist(0, 2),
        errorBytes.sublist(2, errorBytes.indexOf(0x0d) + 1),
        errorBytes.sublist(errorBytes.indexOf(0x0d) + 1),
      ],
    );
    final client = _ConnectedTestClient(_FakeSshClient(session));
    final lines = <String>[];
    final errorLines = <String>[];

    final result = await client.runStreamingShellScript(
      'printf progress\n',
      onStdoutLine: lines.add,
      onStderrLine: errorLines.add,
    );

    expect(result, isNotEmpty);
    expect(lines, <String>[
      '::progress::52||复用现有 Node.js 运行时|独立环境已就绪',
      '::progress::100||安装完成|未换行',
    ]);
    expect(
      lines.map(parseRemoteInstallProgressLine).map((value) => value?.percent),
      <int?>[52, 100],
    );
    expect(errorLines, <String>['下载警告跨块', '错误尾行']);
  });

  test('reports bounded output from a non-zero shell exit', () async {
    final session = _FakeSshSession(
      stderrText: 'permission denied\n',
      exitCode: 23,
    );
    final client = _ConnectedTestClient(_FakeSshClient(session));

    await expectLater(
      client.runShellScript('exit 23\n'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'permission denied',
        ),
      ),
    );
  });

  test(
    'installer failures keep stderr separate from partial progress frames',
    () async {
      const message = '另一个 Agent 安装任务正在运行';
      // stdout can still be an incomplete frame when the process exits.
      final session = _FakeSshSession(
        stdoutText: '::progress::5||准备远程安装环境|检查安装锁',
        stderrText: message,
        exitCode: 1,
      );
      final client = _ConnectedTestClient(_FakeSshClient(session));
      final lines = <String>[];
      await expectLater(
        client.runStreamingShellScript(
          'exit 1',
          onStdoutLine: lines.add,
          formatExitError: remoteInstallErrorFormatter(''),
        ),
        throwsA(isA<StateError>().having((e) => e.message, 'message', message)),
      );
      expect(lines.single, startsWith('::progress::5'));
    },
  );

  test(
    'installer errors ignore trailing progress and redact credentials before bounding',
    () {
      const proxy =
          'https://demo:mock-pass@proxy.invalid:7890/path?token=mock-token';
      final format = remoteInstallErrorFormatter(proxy);
      final frames = List.filled(20, '::progress::99||安装依赖|正在安装').join('\r\n');
      final output =
          '下载失败 $proxy\nProxy-Authorization: Basic mock-credentials\n$frames';
      final detail = format(output, '', 23);
      expect(detail, contains('下载失败'));
      for (final fragment in ['mock-', 'demo:', '::progress::']) {
        expect(detail, isNot(contains(fragment)));
      }
      expect(format(frames, '', 23), '远程安装失败（退出码 23），请重试。');
      expect(format('a' * 2048, '', 23).length, 1024);
    },
  );

  test('closes a shell session whose output exceeds the bound', () async {
    final session = _FakeSshSession(stdoutText: '12345');
    final client = _ConnectedTestClient(_FakeSshClient(session));

    await expectLater(
      client.runShellScript('printf 12345\n', maxOutputBytes: 4),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('输出超过'),
        ),
      ),
    );
    expect(session.wasClosed, isTrue);
  });

  test('closes a shell session when execution times out', () async {
    final session = _FakeSshSession(finishOnStdinClose: false);
    final client = _ConnectedTestClient(_FakeSshClient(session));

    await expectLater(
      client.runShellScript(
        'while :; do :; done\n',
        timeout: const Duration(milliseconds: 10),
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '远程命令执行超时',
        ),
      ),
    );
    expect(session.wasClosed, isTrue);
  });
}
