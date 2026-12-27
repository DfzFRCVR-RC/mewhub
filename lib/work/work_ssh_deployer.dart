import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../core/util.dart';
import 'work_install_script.dart';

/// Authentication mechanism used when connecting to a remote server over SSH2.
enum WorkSshAuthMode { password, privateKey }

/// Lifecycle stages reported during automated SSH Work Daemon deployment.
enum WorkSshDeployStage {
  connecting,
  probing,
  installingDeps,
  downloadingPack,
  configuringService,
  extractingPairing,
  autoPairing,
  completed,
  failed,
  cancelled,
}

/// Connection and installation options for [WorkSshDeployer].
class WorkSshDeployConfig {
  const WorkSshDeployConfig({
    required this.host,
    this.sshPort = 22,
    this.username = 'root',
    this.authMode = WorkSshAuthMode.password,
    this.password = '',
    this.privateKeyPem = '',
    this.passphrase = '',
    this.listenPort = 8443,
    this.domain = '',
    this.mirrorPrefix = '',
    this.withDocker = false,
    this.withDevTools = false,
    this.channel = 'stable',
    this.nodeName = '',
  });

  final String host;
  final int sshPort;
  final String username;
  final WorkSshAuthMode authMode;
  final String password;
  final String privateKeyPem;
  final String passphrase;
  final int listenPort;
  final String domain;
  final String mirrorPrefix;
  final bool withDocker;
  final bool withDevTools;
  final String channel;
  final String nodeName;
}

/// Streaming progress snapshot emitted by [WorkSshDeployer.deploy].
class WorkSshDeployProgress {
  const WorkSshDeployProgress({
    required this.stage,
    required this.progress,
    required this.statusText,
    this.logLines = const [],
    this.extractedPairUri,
    this.error,
  });

  final WorkSshDeployStage stage;
  final double progress;
  final String statusText;
  final List<String> logLines;
  final String? extractedPairUri;
  final String? error;

  bool get isTerminal =>
      stage == WorkSshDeployStage.completed ||
      stage == WorkSshDeployStage.failed ||
      stage == WorkSshDeployStage.cancelled;
}

/// Abstraction over an active SSH remote command execution channel.
abstract class SshSessionAdapter {
  Stream<String> get stdout;
  Stream<String> get stderr;
  Future<int> get exitCode;
  Future<void> close();
}

/// Abstraction over an SSH2 transport connection, injectable for unit tests.
abstract class SshTransportAdapter {
  Future<SshSessionAdapter> connectAndExecute(WorkSshDeployConfig config, String command);
  Future<void> close();
}

/// Default `dartssh2`-backed implementation of [SshTransportAdapter].
class DartSshTransportAdapter implements SshTransportAdapter {
  DartSshTransportAdapter({this.connectTimeout = const Duration(seconds: 20)});

  final Duration connectTimeout;
  SSHClient? _client;
  SSHSocket? _socket;

  Future<SSHClient> _ensureClient(WorkSshDeployConfig config) async {
    final existing = _client;
    if (existing != null) return existing;

    final host = config.host.trim();
    if (host.isEmpty) {
      throw ArgumentError('SSH host must not be empty');
    }
    final socket = await SSHSocket.connect(host, config.sshPort, timeout: connectTimeout);
    _socket = socket;

    List<SSHKeyPair>? identities;
    SSHPasswordRequestHandler? onPasswordRequest;
    SSHUserInfoRequestHandler? onUserInfoRequest;

    if (config.authMode == WorkSshAuthMode.privateKey) {
      final pem = config.privateKeyPem.trim();
      if (pem.isEmpty) {
        await socket.close();
        throw ArgumentError('SSH private key PEM must not be empty');
      }
      identities = SSHKeyPair.fromPem(pem, config.passphrase.isEmpty ? null : config.passphrase);
    } else {
      onPasswordRequest = () => config.password;
      onUserInfoRequest = (request) {
        if (request.prompts.isEmpty) return const <String>[];
        return List<String>.filled(request.prompts.length, config.password);
      };
    }

    final client = SSHClient(
      socket,
      username: config.username.trim().isEmpty ? 'root' : config.username.trim(),
      identities: identities,
      onPasswordRequest: onPasswordRequest,
      onUserInfoRequest: onUserInfoRequest,
      keepAliveInterval: const Duration(seconds: 15),
    );
    _client = client;
    return client;
  }

  @override
  Future<SshSessionAdapter> connectAndExecute(WorkSshDeployConfig config, String command) async {
    final client = await _ensureClient(config);
    final session = await client.execute(command);
    return _DartSshSessionAdapter(session);
  }

  @override
  Future<void> close() async {
    final client = _client;
    _client = null;
    if (client != null) {
      try {
        await client.close();
      } catch (_) {}
    }
    final socket = _socket;
    _socket = null;
    if (socket != null) {
      try {
        await socket.close();
      } catch (_) {}
    }
  }
}

class _DartSshSessionAdapter implements SshSessionAdapter {
  _DartSshSessionAdapter(this._session)
    : stdout = _session.stdout.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true)),
      stderr = _session.stderr.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true));

  final SSHSession _session;

  @override
  final Stream<String> stdout;

  @override
  final Stream<String> stderr;

  @override
  Future<int> get exitCode async {
    await _session.done;
    return _session.exitCode ?? 0;
  }

  @override
  Future<void> close() async {
    try {
      _session.close();
    } catch (_) {}
  }
}

/// Pure Dart SSH2 deployer that installs `mewhubd` remotely, streams live logs,
/// extracts the pairing URI, and optionally invokes auto-pairing.
class WorkSshDeployer {
  WorkSshDeployer({
    SshTransportAdapter Function()? adapterFactory,
    this.connectTimeout = const Duration(seconds: 20),
    this.maxLogLines = 300,
  }) : _adapterFactory = adapterFactory ?? (() => DartSshTransportAdapter(connectTimeout: connectTimeout));

  static final RegExp pairUriPattern = RegExp(r'mewhub://pair/v1\?d=[A-Za-z0-9_\-+=%.]+');
  static const _fallbackMirrorPrefix = 'https://ghfast.top/';

  final SshTransportAdapter Function() _adapterFactory;
  final Duration connectTimeout;
  final int maxLogLines;

  bool _cancelled = false;
  SshSessionAdapter? _activeSession;
  SshTransportAdapter? _activeAdapter;

  /// Requests cancellation of the currently running deployment.
  void cancel() {
    _cancelled = true;
    final session = _activeSession;
    _activeSession = null;
    if (session != null) {
      unawaited(session.close());
    }
    final adapter = _activeAdapter;
    _activeAdapter = null;
    if (adapter != null) {
      unawaited(adapter.close());
    }
  }

  /// Deploys the MewHub Work Daemon onto the target SSH host and emits live
  /// [WorkSshDeployProgress] snapshots until completion, failure, or cancellation.
  Stream<WorkSshDeployProgress> deploy(
    WorkSshDeployConfig config, {
    Future<void> Function(String pairUri, String? nodeName)? onPairUriReady,
  }) async* {
    _cancelled = false;
    final logLines = <String>[];
    String? extractedPairUri;
    var stage = WorkSshDeployStage.connecting;
    var progress = 0.05;
    var statusText = 'Connecting to ${config.host.trim()}:${config.sshPort}...';

    void appendLine(String raw) {
      final cleaned = raw.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '').trimRight();
      if (cleaned.isEmpty) return;
      logLines.add(cleaned);
      if (logLines.length > maxLogLines) {
        logLines.removeRange(0, logLines.length - maxLogLines);
      }
      final match = pairUriPattern.firstMatch(cleaned);
      if (match != null) {
        extractedPairUri = match.group(0);
      }
    }

    WorkSshDeployProgress snapshot({String? error}) => WorkSshDeployProgress(
      stage: stage,
      progress: progress.clamp(0.0, 1.0),
      statusText: statusText,
      logLines: List<String>.unmodifiable(logLines),
      extractedPairUri: extractedPairUri,
      error: error,
    );

    yield snapshot();

    final adapter = _adapterFactory();
    _activeAdapter = adapter;
    try {
      final installCmd = buildDeployCommand(config);
      final session = await adapter.connectAndExecute(config, installCmd);
      _activeSession = session;

      if (_cancelled) {
        stage = WorkSshDeployStage.cancelled;
        statusText = 'Deployment cancelled';
        yield snapshot();
        return;
      }

      stage = WorkSshDeployStage.probing;
      progress = 0.12;
      statusText = 'Connected. Running remote installer...';
      yield snapshot();

      final lineController = StreamController<String>();
      var doneCount = 0;

      void markStreamDone() {
        doneCount++;
        if (doneCount >= 2 && !lineController.isClosed) {
          unawaited(lineController.close());
        }
      }

      final stdoutSub = session.stdout
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (!lineController.isClosed) lineController.add(line);
            },
            onError: (Object err) {
              if (!lineController.isClosed) lineController.add('[stderr] $err');
            },
            onDone: markStreamDone,
          );
      final stderrSub = session.stderr
          .transform(const LineSplitter())
          .listen(
            (line) {
              if (!lineController.isClosed) lineController.add(line);
            },
            onError: (Object err) {
              if (!lineController.isClosed) lineController.add('[stderr] $err');
            },
            onDone: markStreamDone,
          );

      try {
        await for (final line in lineController.stream) {
          if (_cancelled) {
            stage = WorkSshDeployStage.cancelled;
            statusText = 'Deployment cancelled';
            yield snapshot();
            return;
          }
          appendLine(line);
          final next = _classifyStage(line, currentStage: stage, currentProgress: progress);
          stage = next.stage;
          progress = next.progress;
          statusText = next.statusText;
          yield snapshot();
        }
      } finally {
        await stdoutSub.cancel();
        await stderrSub.cancel();
        if (!lineController.isClosed) {
          unawaited(lineController.close());
        }
      }

      final exitCode = await session.exitCode;
      await session.close();
      _activeSession = null;

      if (_cancelled) {
        stage = WorkSshDeployStage.cancelled;
        statusText = 'Deployment cancelled';
        yield snapshot();
        return;
      }

      if (exitCode != 0) {
        final msg = 'Installer exited with code $exitCode';
        stage = WorkSshDeployStage.failed;
        statusText = msg;
        yield snapshot(error: msg);
        return;
      }

      if (extractedPairUri == null) {
        stage = WorkSshDeployStage.extractingPairing;
        progress = 0.88;
        statusText = 'Fetching pairing URI via mewhubctl pair...';
        yield snapshot();

        final pairCmd =
            'command -v mewhubctl >/dev/null 2>&1 && mewhubctl pair || '
            '([ -x /opt/mewhub/current/bin/mewhubctl ] && /opt/mewhub/current/bin/mewhubctl pair) || '
            '([ -x "\$HOME/.local/bin/mewhubctl" ] && "\$HOME/.local/bin/mewhubctl" pair)';
        final pairOutput = await _executeAndCollect(adapter, config, pairCmd);
        for (final line in const LineSplitter().convert(pairOutput)) {
          appendLine(line);
        }
      }

      if (_cancelled) {
        stage = WorkSshDeployStage.cancelled;
        statusText = 'Deployment cancelled';
        yield snapshot();
        return;
      }

      final pairUri = extractedPairUri;
      if (pairUri != null && onPairUriReady != null) {
        stage = WorkSshDeployStage.autoPairing;
        progress = 0.94;
        statusText = 'Auto-pairing node with MewHub...';
        yield snapshot();
        final resolvedName = config.nodeName.trim().isEmpty ? null : config.nodeName.trim();
        await onPairUriReady(pairUri, resolvedName);
      }

      stage = WorkSshDeployStage.completed;
      progress = 1.0;
      statusText = pairUri != null ? 'Deployment and pairing completed' : 'Deployment completed';
      yield snapshot();
    } catch (e) {
      if (_cancelled) {
        stage = WorkSshDeployStage.cancelled;
        statusText = 'Deployment cancelled';
        yield snapshot();
        return;
      }
      final errText = e.toString();
      stage = WorkSshDeployStage.failed;
      statusText = 'Deployment failed';
      yield snapshot(error: errText);
    } finally {
      _activeSession = null;
      _activeAdapter = null;
      await adapter.close();
    }
  }

  /// Executes a short diagnostic or management command (status, doctor, logs, restart).
  Future<String> runQuickCommand(WorkSshDeployConfig config, String command) async {
    final adapter = _adapterFactory();
    try {
      return await _executeAndCollect(adapter, config, command);
    } finally {
      await adapter.close();
    }
  }

  /// Builds the remote shell installer command, adding a mirror download fallback
  /// when no explicit [WorkSshDeployConfig.mirrorPrefix] was configured.
  static String buildDeployCommand(WorkSshDeployConfig config) {
    final rawMirror = config.mirrorPrefix.trim();
    final normalizedMirror = rawMirror.isEmpty ? '' : (rawMirror.endsWith('/') ? rawMirror : '$rawMirror/');
    final args = <String>[
      '--port ${config.listenPort > 0 ? config.listenPort : 8443}',
      if (config.domain.trim().isNotEmpty) '--domain ${_shellQuote(config.domain.trim())}',
      if (normalizedMirror.isNotEmpty) '--mirror ${_shellQuote(normalizedMirror)}',
      if (config.channel.trim().isNotEmpty && config.channel.trim().toLowerCase() != 'stable')
        '--channel ${_shellQuote(config.channel.trim().toLowerCase())}',
      if (config.withDocker) '--with-docker',
      if (config.withDevTools) '--with-dev-tools',
      '--non-interactive',
    ];

    final primaryUrl = normalizedMirror.isEmpty ? installScriptUrl : '$normalizedMirror$installScriptUrl';
    final fallbackUrl = '$_fallbackMirrorPrefix$installScriptUrl';
    if (normalizedMirror.isNotEmpty) {
      return 'bash -c \'set -euo pipefail; tmp=\$(mktemp); trap "rm -f \$tmp" EXIT; '
          'curl -fsSL ${_shellQuote(primaryUrl)} -o "\$tmp"; '
          'bash "\$tmp" ${args.join(' ')}\'';
    }
    return 'bash -c \'set -euo pipefail; tmp=\$(mktemp); trap "rm -f \$tmp" EXIT; '
        'if curl -fsSL ${_shellQuote(primaryUrl)} -o "\$tmp"; then '
        'bash "\$tmp" ${args.join(' ')}; '
        'else '
        'echo "[mewhub-install] Direct download failed; retrying via mirror $_fallbackMirrorPrefix..."; '
        'curl -fsSL ${_shellQuote(fallbackUrl)} -o "\$tmp"; '
        'bash "\$tmp" ${args.join(' ')} --mirror ${_shellQuote(_fallbackMirrorPrefix)}; '
        'fi\'';
  }

  Future<String> _executeAndCollect(SshTransportAdapter adapter, WorkSshDeployConfig config, String command) async {
    final session = await adapter.connectAndExecute(config, command);
    final buf = StringBuffer();
    final done = Completer<void>();
    var remaining = 2;

    void onStreamDone() {
      remaining--;
      if (remaining <= 0 && !done.isCompleted) done.complete();
    }

    final outSub = session.stdout.listen(buf.write, onError: (_) {}, onDone: onStreamDone);
    final errSub = session.stderr.listen(buf.write, onError: (_) {}, onDone: onStreamDone);
    try {
      await done.future;
      await session.exitCode;
    } finally {
      await outSub.cancel();
      await errSub.cancel();
      await session.close();
    }
    return buf.toString();
  }

  ({WorkSshDeployStage stage, double progress, String statusText}) _classifyStage(
    String line, {
    required WorkSshDeployStage currentStage,
    required double currentProgress,
  }) {
    final lower = line.toLowerCase();
    if (pairUriPattern.hasMatch(line)) {
      return (
        stage: WorkSshDeployStage.extractingPairing,
        progress: currentProgress < 0.88 ? 0.88 : currentProgress,
        statusText: 'Extracted pairing URI',
      );
    }
    if (lower.contains('mewhub-install') || lower.contains('mewhubctl')) {
      if (lower.contains('detected platform') || lower.contains('target mewhub_home')) {
        return (
          stage: WorkSshDeployStage.probing,
          progress: currentProgress < 0.18 ? 0.18 : currentProgress,
          statusText: truncate(line, 96),
        );
      }
      if (lower.contains('installing missing packages') ||
          lower.contains('apparmor') ||
          lower.contains('installing docker') ||
          lower.contains('installing developer toolchains')) {
        return (
          stage: WorkSshDeployStage.installingDeps,
          progress: currentProgress < 0.34 ? 0.34 : currentProgress,
          statusText: truncate(line, 96),
        );
      }
      if (lower.contains('fetching workpack') ||
          lower.contains('downloading workpack') ||
          lower.contains('verified sha-256') ||
          lower.contains('installing offline bundle')) {
        return (
          stage: WorkSshDeployStage.downloadingPack,
          progress: currentProgress < 0.58 ? 0.58 : currentProgress,
          statusText: truncate(line, 96),
        );
      }
      if (lower.contains('handing off service installation') ||
          lower.contains('systemd') ||
          lower.contains('starting') ||
          lower.contains('service')) {
        return (
          stage: WorkSshDeployStage.configuringService,
          progress: currentProgress < 0.78 ? 0.78 : currentProgress,
          statusText: truncate(line, 96),
        );
      }
    }
    return (stage: currentStage, progress: currentProgress, statusText: truncate(line, 96));
  }

  static String _shellQuote(String value) {
    if (RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$').hasMatch(value)) {
      return value;
    }
    return "'${value.replaceAll("'", "'\"'\"'")}'";
  }
}
