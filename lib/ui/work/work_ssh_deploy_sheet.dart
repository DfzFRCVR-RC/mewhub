import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'work_install_guide_card.dart';

/// Opens the SSH Auto-Deploy modal sheet.
///
/// When [autoStart] is true and [initialConfig] is already populated, the sheet
/// opens directly on the live deployment progress & terminal log view and
/// starts deploying immediately. Returns the newly paired [WorkNode] on success.
Future<WorkNode?> showWorkSshDeploySheet(
  BuildContext context, {
  WorkSshDeployConfig? initialConfig,
  bool autoStart = false,
  WorkSshDeployer Function()? deployerFactory,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<WorkNode?>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    enableDrag: false,
    showDragHandle: true,
    builder: (_) => _WorkSshDeploySheet(
      initialConfig: initialConfig,
      autoStart: autoStart && initialConfig != null,
      deployerFactory: deployerFactory,
    ),
  );
}

/// Opens a quick SSH maintenance sheet for an existing [WorkNode] with 1-tap
/// status, doctor, journal log, and service restart commands.
Future<void> showWorkSshMaintenanceSheet(
  BuildContext context,
  WorkNode node, {
  WorkSshDeployer Function()? deployerFactory,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => _WorkSshMaintenanceSheet(node: node, deployerFactory: deployerFactory),
  );
}

/// Shared key-file importer returning the UTF-8 PEM contents or null if cancelled.
Future<String?> pickSshPrivateKeyPem(BuildContext context) async {
  try {
    final picked = await FilePicker.pickFiles(type: FileType.any);
    if (picked.isEmpty) return null;
    final file = picked.first;
    final path = file.path;
    if (path != null && path.isNotEmpty) {
      final f = File(path);
      if (await f.exists()) {
        return (await f.readAsString()).trim();
      }
    }
    if (context.mounted) {
      toast(context, t('无法读取所选密钥文件内容', 'Could not read selected key file'), error: true);
    }
  } catch (e) {
    if (context.mounted) {
      toast(context, t('导入密钥失败：$e', 'Failed to import key: $e'), error: true);
    }
  }
  return null;
}

class _WorkSshDeploySheet extends StatefulWidget {
  const _WorkSshDeploySheet({this.initialConfig, this.autoStart = false, this.deployerFactory});

  final WorkSshDeployConfig? initialConfig;
  final bool autoStart;
  final WorkSshDeployer Function()? deployerFactory;

  @override
  State<_WorkSshDeploySheet> createState() => _WorkSshDeploySheetState();
}

class _WorkSshDeploySheetState extends State<_WorkSshDeploySheet> {
  final TextEditingController _hostCtrl = TextEditingController();
  final TextEditingController _sshPortCtrl = TextEditingController(text: '22');
  final TextEditingController _userCtrl = TextEditingController(text: 'root');
  final TextEditingController _nodeNameCtrl = TextEditingController();
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _passphraseCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _listenPortCtrl = TextEditingController(text: '8443');
  final TextEditingController _domainCtrl = TextEditingController();
  final ScrollController _logScrollCtrl = ScrollController();

  WorkSshAuthMode _authMode = WorkSshAuthMode.privateKey;
  bool _obscurePassword = true;
  bool _obscurePassphrase = true;
  bool _withDocker = false;
  bool _withDevTools = false;
  String _mirrorPrefix = '';
  bool _mirrorHydrated = false;
  String? _formError;

  WorkSshDeployer? _deployer;
  StreamSubscription<WorkSshDeployProgress>? _deploySub;
  WorkSshDeployProgress? _progress;
  WorkNode? _pairedNode;
  bool _deploying = false;
  bool _autoStarted = false;

  @override
  void initState() {
    super.initState();
    final init = widget.initialConfig;
    if (init != null) {
      _hostCtrl.text = init.host;
      _sshPortCtrl.text = '${init.sshPort}';
      _userCtrl.text = init.username;
      _nodeNameCtrl.text = init.nodeName;
      _authMode = init.authMode;
      _keyCtrl.text = init.privateKeyPem;
      _passphraseCtrl.text = init.passphrase;
      _passwordCtrl.text = init.password;
      _listenPortCtrl.text = '${init.listenPort}';
      _domainCtrl.text = init.domain;
      _mirrorPrefix = _normalizeMirror(init.mirrorPrefix);
      _mirrorHydrated = true;
      _withDocker = init.withDocker;
      _withDevTools = init.withDevTools;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_mirrorHydrated) {
      _mirrorHydrated = true;
      final store = maybeReadSettingsStore(context);
      final preferred = _normalizeMirror(store?.value.work.preferredMirrorPrefix ?? '');
      if (preferred.isNotEmpty) {
        _mirrorPrefix = preferred;
      }
    }
    if (widget.autoStart && !_autoStarted && widget.initialConfig != null) {
      _autoStarted = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _startDeploy(widget.initialConfig!);
        }
      });
    }
  }

  @override
  void dispose() {
    unawaited(_deploySub?.cancel());
    _deployer?.cancel();
    _hostCtrl.dispose();
    _sshPortCtrl.dispose();
    _userCtrl.dispose();
    _nodeNameCtrl.dispose();
    _keyCtrl.dispose();
    _passphraseCtrl.dispose();
    _passwordCtrl.dispose();
    _listenPortCtrl.dispose();
    _domainCtrl.dispose();
    _logScrollCtrl.dispose();
    super.dispose();
  }

  static String _normalizeMirror(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    return trimmed.endsWith('/') ? trimmed : '$trimmed/';
  }

  List<MewDropdownOption<String>> _mirrorOptions() {
    final options = <MewDropdownOption<String>>[
      for (final preset in workMirrorPresets)
        MewDropdownOption<String>(
          value: preset.prefix,
          label: t(preset.labelZh, preset.labelEn),
          icon: preset.prefix.isEmpty ? Icons.public_rounded : Icons.bolt_rounded,
        ),
    ];
    if (_mirrorPrefix.isNotEmpty && !workMirrorPresets.any((p) => p.prefix == _mirrorPrefix)) {
      options.add(
        MewDropdownOption<String>(
          value: _mirrorPrefix,
          label: t('自定义：$_mirrorPrefix', 'Custom: $_mirrorPrefix'),
          icon: Icons.link_rounded,
        ),
      );
    }
    return options;
  }

  Future<void> _importKey() async {
    final pem = await pickSshPrivateKeyPem(context);
    if (pem == null || !mounted) return;
    setState(() {
      _keyCtrl.text = pem;
      _formError = null;
    });
    toast(context, t('已导入 SSH 私钥文件', 'Imported SSH private key'));
  }

  WorkSshDeployConfig? _buildValidatedConfig() {
    final host = _hostCtrl.text.trim();
    if (host.isEmpty) {
      setState(() => _formError = t('请填写服务器 IP 或域名', 'Enter server IP or hostname'));
      return null;
    }
    final sshPort = int.tryParse(_sshPortCtrl.text.trim());
    if (sshPort == null || sshPort < 1 || sshPort > 65535) {
      setState(() => _formError = t('SSH 端口须在 1–65535 之间', 'SSH port must be 1–65535'));
      return null;
    }
    final listenPort = int.tryParse(_listenPortCtrl.text.trim()) ?? 8443;
    final safeListenPort = (listenPort >= 1 && listenPort <= 65535) ? listenPort : 8443;
    final username = _userCtrl.text.trim().isEmpty ? 'root' : _userCtrl.text.trim();

    if (_authMode == WorkSshAuthMode.privateKey) {
      if (_keyCtrl.text.trim().isEmpty) {
        setState(() => _formError = t('请粘贴或导入 SSH 私钥（PEM）', 'Paste or import an SSH private key (PEM)'));
        return null;
      }
    } else if (_passwordCtrl.text.isEmpty) {
      setState(() => _formError = t('请填写 SSH 登录密码', 'Enter the SSH password'));
      return null;
    }

    setState(() => _formError = null);
    return WorkSshDeployConfig(
      host: host,
      sshPort: sshPort,
      username: username,
      authMode: _authMode,
      password: _authMode == WorkSshAuthMode.password ? _passwordCtrl.text : '',
      privateKeyPem: _authMode == WorkSshAuthMode.privateKey ? _keyCtrl.text.trim() : '',
      passphrase: _authMode == WorkSshAuthMode.privateKey ? _passphraseCtrl.text : '',
      listenPort: safeListenPort,
      domain: _domainCtrl.text.trim(),
      mirrorPrefix: _mirrorPrefix,
      withDocker: _withDocker,
      withDevTools: _withDevTools,
      nodeName: _nodeNameCtrl.text.trim(),
    );
  }

  void _startDeploy(WorkSshDeployConfig config) {
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_deploySub?.cancel());
    final deployer = widget.deployerFactory?.call() ?? WorkSshDeployer();
    final work = maybeReadWorkState(context);
    setState(() {
      _deployer = deployer;
      _deploying = true;
      _pairedNode = null;
      _progress = WorkSshDeployProgress(
        stage: WorkSshDeployStage.connecting,
        progress: 0.05,
        statusText: t('正在连接 ${config.host}:${config.sshPort}…', 'Connecting to ${config.host}:${config.sshPort}…'),
      );
    });

    final stream = deployer.deploy(
      config,
      onPairUriReady: (uri, nameOverride) async {
        if (work == null) return;
        final result = await work.connectFromPairUri(uri, nameOverride: nameOverride);
        if (result.node != null) {
          _pairedNode = result.node;
        }
      },
    );

    _deploySub = stream.listen(
      (snap) {
        if (!mounted) return;
        setState(() {
          _progress = snap;
          if (snap.isTerminal) {
            _deploying = false;
          }
        });
        _scrollLogsToBottom();
        if (snap.stage == WorkSshDeployStage.completed) {
          unawaited(HapticFeedback.mediumImpact());
          toast(
            context,
            _pairedNode != null
                ? t('部署完成并已自动连接「${_pairedNode!.name}」', 'Deployed & paired "${_pairedNode!.name}"')
                : t('部署完成！请查看输出日志确认配对信息', 'Deployment complete'),
          );
        } else if (snap.stage == WorkSshDeployStage.failed) {
          toast(
            context,
            t('部署失败：${snap.error ?? snap.statusText}', 'Deployment failed: ${snap.error ?? snap.statusText}'),
            error: true,
          );
        }
      },
      onError: (Object err) {
        if (!mounted) return;
        setState(() {
          _deploying = false;
          _progress = WorkSshDeployProgress(
            stage: WorkSshDeployStage.failed,
            progress: _progress?.progress ?? 0,
            statusText: t('部署异常中断', 'Deployment error'),
            logLines: _progress?.logLines ?? const [],
            error: '$err',
          );
        });
      },
      onDone: () {
        if (mounted && _deploying) {
          setState(() => _deploying = false);
        }
      },
    );
  }

  void _cancelDeploy() {
    _deployer?.cancel();
    setState(() => _deploying = false);
  }

  void _scrollLogsToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_logScrollCtrl.hasClients) return;
      final max = _logScrollCtrl.position.maxScrollExtent;
      if (MewMotion.reduceMotion(context)) {
        _logScrollCtrl.jumpTo(max);
      } else {
        unawaited(_logScrollCtrl.animateTo(max, duration: MewMotion.fast, curve: MewMotion.decelerate));
      }
    });
  }

  Future<void> _copyLogs() async {
    final lines = _progress?.logLines ?? const <String>[];
    if (lines.isEmpty) return;
    await copyText(context, lines.join('\n'));
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final maxHeight = media.size.height * 0.90;
    final showProgress = _progress != null;

    return PopScope(
      canPop: !_deploying,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
          child: showProgress ? _buildProgressView(context) : _buildConfigForm(context),
        ),
      ),
    );
  }

  Widget _buildConfigForm(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
          child: Row(
            children: [
              IconBadge(Icons.rocket_launch_rounded, color: scheme.primary, size: 38),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('SSH 一键自动部署', 'Auto-Deploy via SSH'),
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      t('自动安装 mewhubd + Codex CLI 并免扫码配对', 'Installs mewhubd & Codex CLI, then auto-pairs'),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: t('关闭', 'Close'),
                icon: const Icon(Icons.close_rounded),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            children: [
              Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: TextField(
                      key: const ValueKey('ssh-sheet-host-field'),
                      controller: _hostCtrl,
                      autocorrect: false,
                      keyboardType: TextInputType.url,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('服务器 IP / 域名', 'Server IP / Host'),
                        hintText: '203.0.113.10',
                        prefixIcon: const Icon(Icons.dns_outlined, size: 19),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      key: const ValueKey('ssh-sheet-port-field'),
                      controller: _sshPortCtrl,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(isDense: true, labelText: t('SSH 端口', 'SSH port'), hintText: '22'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('ssh-sheet-user-field'),
                      controller: _userCtrl,
                      autocorrect: false,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('用户名', 'Username'),
                        hintText: 'root',
                        prefixIcon: const Icon(Icons.person_outline_rounded, size: 19),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('ssh-sheet-nodename-field'),
                      controller: _nodeNameCtrl,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('节点名称（可选）', 'Node name (opt)'),
                        hintText: t('东京 VPS', 'Tokyo VPS'),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<WorkSshAuthMode>(
                  key: const ValueKey('ssh-sheet-auth-mode'),
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                      value: WorkSshAuthMode.privateKey,
                      icon: const Icon(Icons.key_rounded, size: 16),
                      label: Text(t('SSH 密钥', 'SSH Key')),
                    ),
                    ButtonSegment(
                      value: WorkSshAuthMode.password,
                      icon: const Icon(Icons.password_rounded, size: 16),
                      label: Text(t('密码', 'Password')),
                    ),
                  ],
                  selected: {_authMode},
                  onSelectionChanged: (sel) => setState(() {
                    _authMode = sel.first;
                    _formError = null;
                  }),
                ),
              ),
              const SizedBox(height: 12),
              if (_authMode == WorkSshAuthMode.privateKey) ...[
                TextField(
                  key: const ValueKey('ssh-sheet-key-field'),
                  controller: _keyCtrl,
                  maxLines: 4,
                  minLines: 3,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('SSH 私钥（PEM）', 'SSH Private Key (PEM)'),
                    hintText: '-----BEGIN OPENSSH PRIVATE KEY-----',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('ssh-sheet-import-key-btn'),
                      onPressed: _importKey,
                      icon: const Icon(Icons.upload_file_rounded, size: 17),
                      label: Text(t('从文件导入密钥', 'Import key file')),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('ssh-sheet-passphrase-field'),
                  controller: _passphraseCtrl,
                  obscureText: _obscurePassphrase,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('私钥口令（可选）', 'Key passphrase (optional)'),
                    suffixIcon: IconButton(
                      icon: Icon(_obscurePassphrase ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                      onPressed: () => setState(() => _obscurePassphrase = !_obscurePassphrase),
                    ),
                  ),
                ),
              ] else
                TextField(
                  key: const ValueKey('ssh-sheet-password-field'),
                  controller: _passwordCtrl,
                  obscureText: _obscurePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('SSH 登录密码', 'SSH Password'),
                    prefixIcon: const Icon(Icons.lock_outline_rounded, size: 19),
                    suffixIcon: IconButton(
                      icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                      onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                ),
              const SizedBox(height: 14),
              Row(
                children: [
                  SizedBox(
                    width: 108,
                    child: TextField(
                      key: const ValueKey('ssh-sheet-listen-port-field'),
                      controller: _listenPortCtrl,
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: InputDecoration(isDense: true, labelText: t('服务端口', 'Port'), hintText: '8443'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('ssh-sheet-domain-field'),
                      controller: _domainCtrl,
                      autocorrect: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('可选域名', 'Domain (optional)'),
                        hintText: 'work.example.com',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              MewDropdownField<String>(
                key: const ValueKey('ssh-sheet-mirror-field'),
                labelText: t('国内镜像源 / 下载加速', 'Download mirror'),
                leadingIcon: Icons.cloud_download_outlined,
                value: _mirrorPrefix,
                options: _mirrorOptions(),
                onChanged: (value) => setState(() => _mirrorPrefix = value),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilterChip(
                    selected: _withDocker,
                    showCheckmark: true,
                    avatar: _withDocker ? null : const Icon(Icons.shield_outlined, size: 16),
                    label: Text(t('Docker 强隔离', 'Docker isolation')),
                    onSelected: (v) => setState(() => _withDocker = v),
                  ),
                  FilterChip(
                    selected: _withDevTools,
                    showCheckmark: true,
                    avatar: _withDevTools ? null : const Icon(Icons.build_circle_outlined, size: 16),
                    label: Text(t('安装常用开发工具链', 'Install dev toolchain')),
                    onSelected: (v) => setState(() => _withDevTools = v),
                  ),
                ],
              ),
              if (_formError != null) ...[
                const SizedBox(height: 10),
                Text(_formError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
              ],
              const SizedBox(height: 10),
              Text(
                t(
                  'SSH 凭据仅在当前部署内存中使用，不会落盘或上传至任何第三方服务器。',
                  'SSH credentials stay strictly in memory for this deploy and are never persisted.',
                ),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('ssh-sheet-deploy-btn'),
                  onPressed: () {
                    final cfg = _buildValidatedConfig();
                    if (cfg != null) _startDeploy(cfg);
                  },
                  icon: const Icon(Icons.rocket_launch_rounded, size: 18),
                  label: Text(t('连接服务器并一键自动部署', 'Connect & Auto-Deploy')),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProgressView(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final snap = _progress!;
    final isDone = snap.stage == WorkSshDeployStage.completed;
    final isFailed = snap.stage == WorkSshDeployStage.failed;
    final isCancelled = snap.stage == WorkSshDeployStage.cancelled;
    final pct = (snap.progress * 100).round().clamp(0, 100);

    final statusColor = isDone ? mew.success : (isFailed ? scheme.error : (isCancelled ? mew.warning : scheme.primary));

    final stages = <(WorkSshDeployStage, String, String)>[
      (WorkSshDeployStage.connecting, '连接服务器与认证', 'Connect & authenticate'),
      (WorkSshDeployStage.probing, '环境探测与架构识别', 'Probe OS & architecture'),
      (WorkSshDeployStage.installingDeps, '安装系统依赖与沙箱', 'Install dependencies & sandbox'),
      (WorkSshDeployStage.downloadingPack, '下载并校验 WorkPack', 'Download & verify WorkPack'),
      (WorkSshDeployStage.configuringService, '配置并启动守护进程', 'Configure & start daemon'),
      (WorkSshDeployStage.autoPairing, '提取配对并自动连接', 'Extract pairing & connect'),
    ];

    final currentRank = _stageRank(snap.stage);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
          child: Row(
            children: [
              IconBadge(
                isDone ? Icons.check_circle_rounded : (isFailed ? Icons.error_outline_rounded : Icons.terminal_rounded),
                color: statusColor,
                size: 38,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isDone
                          ? t('自动部署已完成', 'Deployment Complete')
                          : isFailed
                          ? t('自动部署失败', 'Deployment Failed')
                          : isCancelled
                          ? t('部署已取消', 'Deployment Cancelled')
                          : t('正在自动部署云电脑…', 'Deploying Cloud Server…'),
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      '${_hostCtrl.text.trim()}:${_sshPortCtrl.text.trim()}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Text(
                '$pct%',
                style: theme.textTheme.titleSmall?.copyWith(
                  color: statusColor,
                  fontWeight: FontWeight.w800,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: ClipRRect(
            borderRadius: MewRadius.rPill,
            child: LinearProgressIndicator(
              value: _deploying && snap.progress <= 0.05 ? null : snap.progress,
              minHeight: 7,
              color: statusColor,
              backgroundColor: scheme.surfaceContainerHighest,
            ),
          ),
        ),
        const SizedBox(height: 10),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 6-stage animated checklist
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: MewRadius.rMd,
                    border: Border.all(color: mew.cardBorder, width: 0.85),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < stages.length; i++) ...[
                        if (i > 0) const SizedBox(height: 7),
                        _DeployStageRow(
                          label: t(stages[i].$2, stages[i].$3),
                          completed: isDone || currentRank > i,
                          active: !isDone && !isFailed && !isCancelled && currentRank == i,
                          failed: isFailed && currentRank == i,
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                if (isDone && _pairedNode != null) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: mew.success.withValues(alpha: 0.12),
                      borderRadius: MewRadius.rMd,
                      border: Border.all(color: mew.success.withValues(alpha: 0.35)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.verified_rounded, color: mew.success, size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            t(
                              '已自动完成配对并设为当前云电脑：「${_pairedNode!.name}」',
                              'Auto-paired & activated "${_pairedNode!.name}"',
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(color: mew.success, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                if (isFailed && snap.error != null && snap.error!.isNotEmpty) ...[
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer.withValues(alpha: 0.55),
                      borderRadius: MewRadius.rSm,
                    ),
                    child: Text(snap.error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                  ),
                  const SizedBox(height: 10),
                ],
                // Live dark monospace terminal log
                _DarkTerminalBox(
                  title: t('实时安装日志', 'Live install output'),
                  lines: snap.logLines,
                  scrollController: _logScrollCtrl,
                  onCopy: _copyLogs,
                  height: 220,
                  emptyText: snap.statusText,
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 14),
          child: Row(
            children: [
              if (_deploying)
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('ssh-deploy-cancel-btn'),
                    onPressed: _cancelDeploy,
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                    label: Text(t('取消部署', 'Cancel deploy')),
                  ),
                )
              else if (isDone)
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey('ssh-deploy-done-btn'),
                    onPressed: () => Navigator.of(context).pop(_pairedNode),
                    icon: const Icon(Icons.check_rounded, size: 18),
                    label: Text(t('完成', 'Done')),
                  ),
                )
              else ...[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => setState(() => _progress = null),
                    icon: const Icon(Icons.edit_outlined, size: 17),
                    label: Text(t('修改参数', 'Edit config')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () {
                      final cfg = _buildValidatedConfig();
                      if (cfg != null) _startDeploy(cfg);
                    },
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: Text(t('重试部署', 'Retry')),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  static int _stageRank(WorkSshDeployStage stage) => switch (stage) {
    WorkSshDeployStage.connecting => 0,
    WorkSshDeployStage.probing => 1,
    WorkSshDeployStage.installingDeps => 2,
    WorkSshDeployStage.downloadingPack => 3,
    WorkSshDeployStage.configuringService => 4,
    WorkSshDeployStage.extractingPairing || WorkSshDeployStage.autoPairing => 5,
    WorkSshDeployStage.completed => 6,
    WorkSshDeployStage.failed || WorkSshDeployStage.cancelled => 0,
  };
}

class _DeployStageRow extends StatelessWidget {
  const _DeployStageRow({required this.label, required this.completed, required this.active, required this.failed});

  final String label;
  final bool completed;
  final bool active;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final color = completed
        ? mew.success
        : (failed ? scheme.error : (active ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: 0.55)));

    return Row(
      children: [
        SizedBox(
          width: 20,
          height: 20,
          child: completed
              ? Icon(Icons.check_circle_rounded, size: 18, color: color)
              : failed
              ? Icon(Icons.error_rounded, size: 18, color: color)
              : active
              ? Padding(
                  padding: const EdgeInsets.all(2),
                  child: CircularProgressIndicator(strokeWidth: 2, color: color),
                )
              : Icon(Icons.radio_button_unchecked_rounded, size: 17, color: color),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: completed || active ? scheme.onSurface : scheme.onSurfaceVariant,
              fontWeight: active || completed ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ],
    );
  }
}

class _DarkTerminalBox extends StatelessWidget {
  const _DarkTerminalBox({
    required this.title,
    required this.lines,
    required this.onCopy,
    this.scrollController,
    this.height = 200,
    this.emptyText = '',
  });

  final String title;
  final List<String> lines;
  final VoidCallback onCopy;
  final ScrollController? scrollController;
  final double height;
  final String emptyText;

  @override
  Widget build(BuildContext context) {
    const bg = Color(0xFF141210);
    const headerBg = Color(0xFF1E1A17);
    const fg = Color(0xFFECE6DF);
    const mute = Color(0xFF9C9084);
    const accent = Color(0xFFE5B88E);

    return Container(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: MewRadius.rMd,
        border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
            color: headerBg,
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: const BoxDecoration(color: accent, shape: BoxShape.circle),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: mute),
                  ),
                ),
                IconButton(
                  tooltip: t('复制日志', 'Copy logs'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.copy_rounded, size: 15, color: fg),
                  onPressed: lines.isEmpty ? null : onCopy,
                ),
              ],
            ),
          ),
          SizedBox(
            height: height,
            child: lines.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      emptyText,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontFamilyFallback: ['Menlo', 'Courier'],
                        fontSize: 11.8,
                        color: mute,
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: scrollController,
                    padding: const EdgeInsets.all(12),
                    itemCount: lines.length,
                    itemBuilder: (_, idx) {
                      final line = lines[idx];
                      final lower = line.toLowerCase();
                      final color = lower.contains('error') || lower.contains('fail') || lower.contains('[stderr]')
                          ? const Color(0xFFFFA39E)
                          : lower.contains('mewhub-install') || lower.contains('mewhub://pair')
                          ? accent
                          : fg;
                      return SelectableText(
                        line,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontFamilyFallback: const ['Menlo', 'Courier'],
                          fontSize: 11.6,
                          height: 1.45,
                          color: color,
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _WorkSshMaintenanceSheet extends StatefulWidget {
  const _WorkSshMaintenanceSheet({required this.node, this.deployerFactory});

  final WorkNode node;
  final WorkSshDeployer Function()? deployerFactory;

  @override
  State<_WorkSshMaintenanceSheet> createState() => _WorkSshMaintenanceSheetState();
}

class _WorkSshMaintenanceSheetState extends State<_WorkSshMaintenanceSheet> {
  late final TextEditingController _hostCtrl = TextEditingController(text: widget.node.address);
  final TextEditingController _portCtrl = TextEditingController(text: '22');
  final TextEditingController _userCtrl = TextEditingController(text: 'root');
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _passphraseCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();

  WorkSshAuthMode _authMode = WorkSshAuthMode.privateKey;
  bool _obscurePassword = true;
  bool _running = false;
  String? _activeLabel;
  List<String> _outputLines = const [];
  String? _error;

  @override
  void dispose() {
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _keyCtrl.dispose();
    _passphraseCtrl.dispose();
    _passwordCtrl.dispose();
    super.dispose();
  }

  Future<void> _importKey() async {
    final pem = await pickSshPrivateKeyPem(context);
    if (pem == null || !mounted) return;
    setState(() {
      _keyCtrl.text = pem;
      _error = null;
    });
    toast(context, t('已导入 SSH 私钥文件', 'Imported SSH private key'));
  }

  Future<void> _runCommand(String label, String command) async {
    if (_running) return;
    final host = _hostCtrl.text.trim();
    if (host.isEmpty) {
      setState(() => _error = t('请先填写服务器地址', 'Enter server host first'));
      return;
    }
    if (_authMode == WorkSshAuthMode.privateKey && _keyCtrl.text.trim().isEmpty) {
      setState(() => _error = t('请填写或导入 SSH 私钥', 'Paste or import SSH private key'));
      return;
    }
    if (_authMode == WorkSshAuthMode.password && _passwordCtrl.text.isEmpty) {
      setState(() => _error = t('请填写 SSH 登录密码', 'Enter SSH password'));
      return;
    }

    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _running = true;
      _activeLabel = label;
      _error = null;
      _outputLines = ['\$ $command', t('正在执行…', 'Executing…')];
    });

    final cfg = WorkSshDeployConfig(
      host: host,
      sshPort: int.tryParse(_portCtrl.text.trim()) ?? 22,
      username: _userCtrl.text.trim().isEmpty ? 'root' : _userCtrl.text.trim(),
      authMode: _authMode,
      password: _authMode == WorkSshAuthMode.password ? _passwordCtrl.text : '',
      privateKeyPem: _authMode == WorkSshAuthMode.privateKey ? _keyCtrl.text.trim() : '',
      passphrase: _authMode == WorkSshAuthMode.privateKey ? _passphraseCtrl.text : '',
    );

    try {
      final deployer = widget.deployerFactory?.call() ?? WorkSshDeployer();
      final out = await deployer.runQuickCommand(cfg, command);
      if (!mounted) return;
      final cleaned = out.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '');
      final lines = const LineSplitter().convert(cleaned).where((l) => l.trim().isNotEmpty).toList();
      setState(() {
        _outputLines = ['\$ $command', if (lines.isEmpty) t('(无输出)', '(no output)') else ...lines];
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _outputLines = ['\$ $command', '[error] $e'];
      });
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final media = MediaQuery.of(context);

    final commands = <(String, IconData, String, String)>[
      ('status', Icons.info_outline_rounded, t('服务状态', 'Status'), 'mewhubctl status'),
      ('doctor', Icons.health_and_safety_outlined, t('环境诊断', 'Doctor'), 'mewhubctl doctor'),
      ('logs', Icons.article_outlined, t('最近日志', 'Logs (60)'), 'journalctl -u mewhubd -n 60 --no-pager'),
      ('restart', Icons.restart_alt_rounded, t('重启服务', 'Restart'), 'mewhubctl restart || systemctl restart mewhubd'),
    ];

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: media.size.height * 0.88),
      child: Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
              child: Row(
                children: [
                  IconBadge(Icons.terminal_rounded, color: scheme.primary, size: 38),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('SSH 远程维护 · ${widget.node.name}', 'SSH Maintenance · ${widget.node.name}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        Text(
                          t('凭据仅驻留内存，不写入磁盘', 'Credentials stay in memory only'),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => Navigator.of(context).pop()),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                children: [
                  Row(
                    children: [
                      Expanded(
                        flex: 5,
                        child: TextField(
                          controller: _hostCtrl,
                          autocorrect: false,
                          decoration: InputDecoration(isDense: true, labelText: t('主机', 'Host')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: _portCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          decoration: InputDecoration(isDense: true, labelText: t('端口', 'Port')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child: TextField(
                          controller: _userCtrl,
                          autocorrect: false,
                          decoration: InputDecoration(isDense: true, labelText: t('用户', 'User')),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<WorkSshAuthMode>(
                      showSelectedIcon: false,
                      segments: [
                        ButtonSegment(value: WorkSshAuthMode.privateKey, label: Text(t('SSH 密钥', 'SSH Key'))),
                        ButtonSegment(value: WorkSshAuthMode.password, label: Text(t('密码', 'Password'))),
                      ],
                      selected: {_authMode},
                      onSelectionChanged: (sel) => setState(() => _authMode = sel.first),
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (_authMode == WorkSshAuthMode.privateKey) ...[
                    TextField(
                      controller: _keyCtrl,
                      maxLines: 3,
                      minLines: 2,
                      autocorrect: false,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('私钥（PEM）', 'Private Key (PEM)'),
                        hintText: '-----BEGIN OPENSSH PRIVATE KEY-----',
                        suffixIcon: IconButton(
                          tooltip: t('从文件导入密钥', 'Import key file'),
                          icon: const Icon(Icons.upload_file_rounded, size: 19),
                          onPressed: _importKey,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _passphraseCtrl,
                      obscureText: true,
                      autocorrect: false,
                      decoration: InputDecoration(isDense: true, labelText: t('口令（可选）', 'Passphrase (optional)')),
                    ),
                  ] else
                    TextField(
                      controller: _passwordCtrl,
                      obscureText: _obscurePassword,
                      autocorrect: false,
                      decoration: InputDecoration(
                        isDense: true,
                        labelText: t('SSH 密码', 'SSH Password'),
                        suffixIcon: IconButton(
                          icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                          onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                        ),
                      ),
                    ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final item in commands)
                        FilledButton.tonalIcon(
                          key: ValueKey('ssh-maint-${item.$1}-btn'),
                          onPressed: _running ? null : () => _runCommand(item.$3, item.$4),
                          icon: _running && _activeLabel == item.$3
                              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                              : Icon(item.$2, size: 16),
                          label: Text(item.$3),
                        ),
                    ],
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 8),
                    Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                  ],
                  const SizedBox(height: 12),
                  _DarkTerminalBox(
                    title: _activeLabel ?? t('维护输出终端', 'Maintenance output'),
                    lines: _outputLines,
                    height: 220,
                    emptyText: t('点击上方任意维护按钮即可执行远端命令。', 'Tap a maintenance action above to run remotely.'),
                    onCopy: () => unawaited(copyText(context, _outputLines.join('\n'))),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
