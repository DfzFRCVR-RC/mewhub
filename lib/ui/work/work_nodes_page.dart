import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../settings/qr_pages.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import '../widgets/provider_logo.dart';
import 'work_install_guide_card.dart';
import 'work_node_detail_page.dart';
import 'work_ssh_deploy_sheet.dart';

/// Parsed host/address, port, and TLS scheme extracted from user input such as
/// `work.example.com:8443`, `1.2.3.4:8443`, `https://work.example.com`, or
/// `[2001:db8::1]:8443`.
({String address, int port, bool useTls}) parseWorkNodeEndpoint(String raw, {bool defaultTls = true}) {
  final trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
  if (trimmed.isEmpty) {
    return (address: '', port: 8443, useTls: defaultTls);
  }

  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.host.isNotEmpty) {
      final useTls = uri.scheme == 'https';
      final port = uri.hasPort ? uri.port : (useTls ? 443 : 80);
      final hasPath = uri.path.isNotEmpty && uri.path != '/';
      return (address: hasPath ? trimmed : uri.host, port: port, useTls: useTls);
    }
  }

  // Bracketed IPv6: [2001:db8::1]:8443 or [2001:db8::1]
  if (trimmed.startsWith('[')) {
    final closeIdx = trimmed.indexOf(']');
    if (closeIdx > 1) {
      final host = trimmed.substring(1, closeIdx);
      final rest = trimmed.substring(closeIdx + 1);
      if (rest.startsWith(':')) {
        final parsedPort = int.tryParse(rest.substring(1));
        if (parsedPort != null && parsedPort >= 1 && parsedPort <= 65535) {
          return (address: host, port: parsedPort, useTls: defaultTls);
        }
      }
      return (address: host, port: 8443, useTls: defaultTls);
    }
  }

  // Host:port with a single colon (IPv4 or domain name)
  final firstColon = trimmed.indexOf(':');
  final lastColon = trimmed.lastIndexOf(':');
  if (firstColon > 0 && firstColon == lastColon) {
    final host = trimmed.substring(0, firstColon).trim();
    final portText = trimmed.substring(firstColon + 1).trim();
    final parsedPort = int.tryParse(portText);
    if (host.isNotEmpty && parsedPort != null && parsedPort >= 1 && parsedPort <= 65535) {
      return (address: host, port: parsedPort, useTls: defaultTls);
    }
  }

  // Bare host or unbracketed IPv6
  return (address: trimmed, port: 8443, useTls: defaultTls);
}

/// Lists configured remote MewHub Work nodes with live status, latency,
/// security tier, WorkPack update indicators, and embedded server setup guide.
class WorkNodesPage extends StatelessWidget {
  const WorkNodesPage({super.key});

  void _openConnectPage(BuildContext context) {
    Navigator.of(context).push(MewPageRoute<void>(builder: (_) => const WorkNodeConnectPage()));
  }

  void _openSshDeploy(BuildContext context) {
    unawaited(showWorkSshDeploySheet(context));
  }

  void _openDetailPage(BuildContext context, String nodeId) {
    Navigator.of(context).push(MewPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: nodeId)));
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final settings = context.watch<SettingsStore>().value;
    final nodes = work?.nodes ?? const <WorkNode>[];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('云电脑节点', 'Cloud Server Nodes')),
        actions: [
          IconButton(
            key: const ValueKey('work-nodes-tutorial-btn'),
            tooltip: t('查看部署教程', 'Deployment guide'),
            icon: const Icon(Icons.menu_book_outlined),
            onPressed: () =>
                openWorkExternalUrl(context, tutorialUrl, errorLabel: t('无法打开部署教程', 'Could not open deployment guide')),
          ),
          IconButton(
            key: const ValueKey('work-nodes-add-btn'),
            tooltip: t('添加节点', 'Add node'),
            icon: const Icon(Icons.add_rounded),
            onPressed: () => _openConnectPage(context),
          ),
        ],
      ),
      body: nodes.isEmpty
          ? ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
              children: [
                EntranceFx(
                  index: 0,
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          scheme.primaryContainer.withValues(alpha: dark ? 0.42 : 0.62),
                          mew.cardSurface,
                        ],
                      ),
                      borderRadius: MewRadius.rLg,
                      border: Border.all(color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            IconBadge(Icons.dns_outlined, color: scheme.primary, size: 42, iconSize: 22),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    t('连接你的第一台云电脑服务器', 'Connect your first cloud server'),
                                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    t(
                                      '通过 SSH 自动部署 mewhubd 或扫码配对，端到端加密驱动远端 Codex CLI',
                                      'Auto-deploy mewhubd via SSH or scan QR to drive remote Codex CLI',
                                    ),
                                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            key: const ValueKey('work-nodes-ssh-deploy-btn'),
                            onPressed: () => _openSshDeploy(context),
                            icon: const Icon(Icons.rocket_launch_rounded, size: 18),
                            label: Text(t('SSH 自动部署新服务器', 'Auto-Deploy via SSH')),
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            key: const ValueKey('work-nodes-empty-add-btn'),
                            onPressed: () => _openConnectPage(context),
                            icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                            label: Text(t('扫码 / 手动连接', 'QR / Manual connect')),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                EntranceFx(
                  index: 1,
                  child: WorkInstallGuideCard(initialMirrorPrefix: settings.work.preferredMirrorPrefix),
                ),
              ],
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 40),
              children: [
                EntranceFx(
                  index: 0,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          key: const ValueKey('work-nodes-ssh-deploy-btn'),
                          onPressed: () => _openSshDeploy(context),
                          icon: const Icon(Icons.rocket_launch_rounded, size: 18),
                          label: Text(t('SSH 自动部署新服务器', 'Auto-Deploy via SSH')),
                        ),
                        OutlinedButton.icon(
                          key: const ValueKey('work-nodes-manual-add-btn'),
                          onPressed: () => _openConnectPage(context),
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                          label: Text(t('扫码 / 手动连接', 'QR / Manual')),
                        ),
                      ],
                    ),
                  ),
                ),
                for (var i = 0; i < nodes.length; i++)
                  EntranceFx(
                    index: i + 1,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: _WorkNodeCard(
                        node: nodes[i],
                        work: work!,
                        syncedProviderCount: settings.work.syncedProvidersFor(nodes[i].id).length,
                        isActive: work.activeNodeId == nodes[i].id,
                        onSelect: () {
                          unawaited(HapticFeedback.selectionClick());
                          work.selectNode(nodes[i].id);
                        },
                        onTap: () => _openDetailPage(context, nodes[i].id),
                      ),
                    ),
                  ),
                const SizedBox(height: 6),
                EntranceFx(
                  index: nodes.length + 1,
                  child: WorkInstallGuideCard(compact: true, initialMirrorPrefix: settings.work.preferredMirrorPrefix),
                ),
              ],
            ),
    );
  }
}

class _WorkNodeCard extends StatelessWidget {
  const _WorkNodeCard({
    required this.node,
    required this.work,
    required this.syncedProviderCount,
    required this.isActive,
    required this.onSelect,
    required this.onTap,
  });

  final WorkNode node;
  final WorkAppState work;
  final int syncedProviderCount;
  final bool isActive;
  final VoidCallback onSelect;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    final connState = work.connectionStateFor(node.id);
    final isOnline =
        connState == WorkConnectionState.connected || connState == WorkConnectionState.degradedSse || node.online;
    final isConnecting =
        connState == WorkConnectionState.connecting ||
        connState == WorkConnectionState.handshaking ||
        connState == WorkConnectionState.syncing ||
        connState == WorkConnectionState.reconnecting;
    final latency = work.latencyFor(node.id);
    final packStatus = work.packStatusFor(node.id);
    final hasUpdate = node.hasPackUpdate || (packStatus != null && packStatus.hasUpdate);
    final packVer = (packStatus != null && packStatus.currentVersion.isNotEmpty)
        ? packStatus.currentVersion
        : node.packVersion;
    final availVer = (packStatus != null && packStatus.hasUpdate)
        ? packStatus.availableVersion
        : node.availablePackVersion;
    final conflicts = work.conflictsFor(node.id);

    final statusColor = isOnline
        ? mew.success
        : isConnecting
        ? mew.warning
        : connState == WorkConnectionState.error
        ? scheme.error
        : scheme.onSurfaceVariant.withValues(alpha: 0.5);

    return MewCard(
      key: ValueKey('work-node-card-${node.id}'),
      padding: const EdgeInsets.all(15),
      borderRadius: MewRadius.rLg,
      borderColor: isActive ? scheme.primary.withValues(alpha: 0.55) : null,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  IconBadge(Icons.dns_rounded, color: isOnline ? mew.success : scheme.primary),
                  Positioned(
                    right: -1,
                    bottom: -1,
                    child: Container(
                      key: ValueKey('work-node-status-dot-${node.id}'),
                      width: 11,
                      height: 11,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                        border: Border.all(color: mew.cardSurface, width: 2),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      node.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${node.address}:${node.port}',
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
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, color: scheme.onSurfaceVariant.withValues(alpha: 0.7)),
            ],
          ),
          const SizedBox(height: 10),
          // Single-active-node selector pill row
          Row(
            children: [
              Material(
                key: ValueKey('work-node-select-${node.id}'),
                color: isActive ? scheme.primary.withValues(alpha: 0.14) : scheme.surfaceContainerLow,
                shape: RoundedRectangleBorder(
                  borderRadius: MewRadius.rPill,
                  side: BorderSide(
                    color: isActive ? scheme.primary.withValues(alpha: 0.6) : mew.cardBorder,
                    width: isActive ? 1.1 : 0.85,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: isActive ? null : onSelect,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isActive ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                          size: 15,
                          color: isActive ? scheme.primary : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          isActive ? t('当前使用中', 'Active') : t('切换至此', 'Switch here'),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: isActive ? scheme.primary : scheme.onSurface,
                            fontWeight: isActive ? FontWeight.w700 : FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MewPillBadge(
                label: isOnline
                    ? (latency != null ? '${latency}ms' : t('在线', 'Online'))
                    : isConnecting
                    ? t('连接中…', 'Connecting…')
                    : t('离线', 'Offline'),
                color: statusColor,
                dot: true,
                compact: true,
              ),
              MewPillBadge(
                label: node.securityTier.wire,
                color: workSecurityTierColor(context, node.securityTier),
                compact: true,
              ),
              if (packVer.isNotEmpty)
                MewPillBadge(
                  label: 'WorkPack $packVer',
                  icon: Icons.inventory_2_outlined,
                  color: scheme.onSurfaceVariant,
                  compact: true,
                ),
              if (hasUpdate)
                MewPillBadge(
                  key: ValueKey('work-node-update-badge-${node.id}'),
                  label: t('可热更 ${availVer ?? ''}'.trim(), 'Update ${availVer ?? ''}'.trim()),
                  color: mew.warning,
                  dot: true,
                  compact: true,
                ),
              MewPillBadge(
                label: t('$syncedProviderCount 个已同步供应商', '$syncedProviderCount synced'),
                color: scheme.primary,
                compact: true,
              ),
              if (conflicts.isNotEmpty)
                MewPillBadge(
                  label: t('${conflicts.length} 冲突', '${conflicts.length} conflict'),
                  color: scheme.error,
                  dot: true,
                  compact: true,
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Pair / connect page for adding a new remote MewHub Work node via QR scan or
/// a minimalist 3-field form, complete with TOFU self-signed fingerprint
/// verification, first-time E2EE config sync allowlist, and embedded installer.
class WorkNodeConnectPage extends StatefulWidget {
  const WorkNodeConnectPage({super.key});

  @override
  State<WorkNodeConnectPage> createState() => _WorkNodeConnectPageState();
}

class _WorkNodeConnectPageState extends State<WorkNodeConnectPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _addressCtrl = TextEditingController();
  final TextEditingController _secretCtrl = TextEditingController();

  bool _obscureSecret = true;
  bool _useTls = true;
  bool _connecting = false;
  String? _pinnedSpkiPin;
  String? _pinnedShortFingerprint;
  String? _errorText;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _addressCtrl.dispose();
    _secretCtrl.dispose();
    super.dispose();
  }

  Future<void> _scanPairingQr() async {
    final code = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => const QrScanPage()));
    if (code == null || !mounted) return;
    _applyPairUri(code);
  }

  Future<void> _pastePairingUri() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      if (mounted) toast(context, t('剪贴板为空', 'Clipboard is empty'), error: true);
      return;
    }
    _applyPairUri(raw);
  }

  void _applyPairUri(String raw) {
    try {
      final payload = parsePairUri(raw);
      unawaited(HapticFeedback.selectionClick());
      setState(() {
        _errorText = null;
        if (payload.nodeName.isNotEmpty) {
          _nameCtrl.text = payload.nodeName;
        }
        final host = payload.resolvedAddress;
        final port = payload.resolvedPort;
        _useTls = payload.resolvedUseTls;
        if (host.isNotEmpty) {
          final isDefaultPort = (_useTls && port == 443) || (!_useTls && port == 80);
          _addressCtrl.text = isDefaultPort ? '${_useTls ? 'https' : 'http'}://$host' : '$host:$port';
        }
        if (payload.accessSecret.isNotEmpty) {
          _secretCtrl.text = payload.accessSecret;
        }
        _pinnedSpkiPin = payload.normalizedCertPin.isEmpty ? null : payload.normalizedCertPin;
        _pinnedShortFingerprint = payload.shortFingerprint.isEmpty ? null : payload.shortFingerprint;
      });
      toast(context, t('已从二维码自动填入服务器连接信息', 'Filled server pairing details'));
    } catch (e) {
      setState(() => _errorText = t('配对二维码格式无效：$e', 'Invalid pairing QR URI: $e'));
      toast(context, t('未识别为 mewhub://pair/v1 配对码', 'Not a valid mewhub://pair/v1 URI'), error: true);
    }
  }

  Future<void> _pasteSecret() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      toast(context, t('剪贴板为空', 'Clipboard is empty'), error: true);
      return;
    }
    if (raw.startsWith('mewhub://pair')) {
      _applyPairUri(raw);
      return;
    }
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      _secretCtrl.text = raw;
      _errorText = null;
    });
    toast(context, t('已粘贴验证密钥', 'Pasted access secret'));
  }

  Future<void> _testAndConnect() async {
    if (_connecting) return;
    final work = maybeReadWorkState(context);
    if (work == null) {
      toast(context, t('远端工作模块尚未初始化', 'Work Mode state is unavailable'), error: true);
      return;
    }

    final rawAddress = _addressCtrl.text.trim();
    final secret = _secretCtrl.text.trim();
    final name = _nameCtrl.text.trim();

    if (rawAddress.isEmpty) {
      setState(() => _errorText = t('请填写服务器公网地址（IP:端口 或 域名）', 'Enter server address (IP:port or domain)'));
      return;
    }
    if (secret.isEmpty) {
      setState(() => _errorText = t('请填写验证密钥（mew_live_...）', 'Enter the access secret (mew_live_...)'));
      return;
    }

    final parsed = parseWorkNodeEndpoint(rawAddress, defaultTls: _useTls);
    if (parsed.address.isEmpty) {
      setState(() => _errorText = t('服务器地址格式无效', 'Invalid server address'));
      return;
    }

    setState(() {
      _connecting = true;
      _errorText = null;
    });

    try {
      var result = await work.probeAndAddNode(
        address: parsed.address,
        accessSecret: secret,
        port: parsed.port,
        useTls: parsed.useTls,
        expectedSpkiPin: _pinnedSpkiPin,
        name: name.isEmpty ? null : name,
      );

      if (!mounted) return;

      if (result.requiresTofuConfirmation) {
        final accepted = await _showTofuDialog(
          shortFingerprint: result.shortFingerprint,
          fullSpkiPin: result.observedSpkiPin,
          latencyMs: result.latencyMs,
          endpoint: '${parsed.address}:${parsed.port}',
        );
        if (!accepted || !mounted) {
          setState(() => _connecting = false);
          return;
        }
        result = await work.probeAndAddNode(
          address: parsed.address,
          accessSecret: secret,
          port: parsed.port,
          useTls: parsed.useTls,
          expectedSpkiPin: result.observedSpkiPin,
          name: name.isEmpty ? null : name,
        );
      }

      if (!mounted) return;
      final addedNode = result.node;
      if (addedNode == null) {
        setState(() => _errorText = t('连接未返回有效节点信息，请重试', 'Server did not return node metadata'));
        return;
      }

      unawaited(HapticFeedback.mediumImpact());
      toast(
        context,
        t(
          '已成功连接「${addedNode.name}」${result.latencyMs != null ? '（${result.latencyMs}ms）' : ''}',
          'Connected to "${addedNode.name}"${result.latencyMs != null ? ' (${result.latencyMs}ms)' : ''}',
        ),
      );

      await _showInitialSyncAllowlistDialog(work, addedNode);
      if (mounted) {
        Navigator.of(context).pop(addedNode);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _errorText = '$e');
        toast(context, t('连接失败：$e', 'Connection failed: $e'), error: true);
      }
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<bool> _showTofuDialog({
    required String shortFingerprint,
    required String fullSpkiPin,
    required String endpoint,
    int? latencyMs,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final scheme = theme.colorScheme;
        final mew = MewThemeColors.of(ctx);
        return AlertDialog(
          key: const ValueKey('work-tofu-dialog'),
          icon: IconBadge(Icons.verified_user_outlined, color: mew.warning, size: 44, iconSize: 24),
          title: Text(t('核对自签证书指纹（TOFU）', 'Verify Self-Signed Certificate')),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t(
                    '目标服务器 $endpoint 使用自签名 TLS 证书。请对照服务器 SSH 终端输出的短指纹（运行 mewhubctl pair 可再次查看），确认一致后再信任并固定指纹：',
                    'Server $endpoint uses a self-signed TLS certificate. Verify the short fingerprint below matches your server terminal ("mewhubctl pair") before pinning it:',
                  ),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                  decoration: BoxDecoration(
                    color: mew.codeSurface,
                    borderRadius: MewRadius.rMd,
                    border: Border.all(color: scheme.primary.withValues(alpha: 0.35), width: 1.1),
                  ),
                  child: Column(
                    children: [
                      Text(
                        t('证书短指纹', 'Short Fingerprint'),
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 6),
                      SelectableText(
                        shortFingerprint,
                        key: const ValueKey('work-tofu-short-fingerprint'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontFamily: 'monospace',
                          fontFamilyFallback: const ['Menlo', 'Courier'],
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.1,
                          color: scheme.primary,
                        ),
                      ),
                      if (latencyMs != null) ...[
                        const SizedBox(height: 6),
                        MewPillBadge(label: t('探测延迟 ${latencyMs}ms', 'Probe ${latencyMs}ms'), compact: true),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'SPKI SHA-256: $fullSpkiPin',
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontFamily: 'monospace',
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('work-tofu-cancel-btn'),
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t('取消', 'Cancel')),
            ),
            FilledButton.icon(
              key: const ValueKey('work-tofu-confirm-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              icon: const Icon(Icons.verified_rounded, size: 18),
              label: Text(t('指纹一致，信任并绑定', 'Matches — Trust & Bind')),
            ),
          ],
        );
      },
    );
    return confirmed ?? false;
  }

  Future<void> _showInitialSyncAllowlistDialog(WorkAppState work, WorkNode node) async {
    final store = context.read<SettingsStore>();
    final settings = store.value;
    final enabledProviders = settings.providers.where((p) => p.enabled).toList();
    final enabledMcps = settings.mcpServers.where((m) => m.enabled).toList();

    final selectedProviders = <String>{
      for (final p in enabledProviders)
        if (p.keys.isNotEmpty) p.id,
    };
    final selectedMcps = <String>{for (final m in enabledMcps) m.id};
    var syncSearch = settings.currentSearch != null;
    var syncPrompts = settings.customPromptTemplates.isNotEmpty;

    final shouldSync = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final theme = Theme.of(ctx);
          final scheme = theme.colorScheme;
          return AlertDialog(
            key: const ValueKey('work-initial-sync-dialog'),
            title: Text(t('首次配置加密同步白名单', 'Initial E2EE Config Sync')),
            content: SizedBox(
              width: double.maxFinite,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t(
                          '勾选需要同步到「${node.name}」的本地模型供应商与扩展工具。仅勾选项目会通过端到端加密上传。',
                          'Choose which local providers and tools to sync to "${node.name}". Only checked items are uploaded via E2EE.',
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                      ),
                      const SizedBox(height: 10),
                      if (enabledProviders.isNotEmpty) ...[
                        Text(
                          t('已启用供应商', 'Enabled providers'),
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        for (final p in enabledProviders)
                          CheckboxListTile(
                            key: ValueKey('initial-sync-provider-${p.id}'),
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            secondary: ProviderLogo(provider: p, size: 28),
                            title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                              p.keys.isNotEmpty
                                  ? t(
                                      '${p.keys.length} 个 Key · ${p.models.length} 模型',
                                      '${p.keys.length} key(s) · ${p.models.length} models',
                                    )
                                  : t('尚未填 API Key', 'No API key yet'),
                            ),
                            value: selectedProviders.contains(p.id),
                            onChanged: (v) => setDialogState(() {
                              if (v == true) {
                                selectedProviders.add(p.id);
                              } else {
                                selectedProviders.remove(p.id);
                              }
                            }),
                          ),
                      ],
                      if (enabledMcps.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          'MCP',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        for (final m in enabledMcps)
                          CheckboxListTile(
                            key: ValueKey('initial-sync-mcp-${m.id}'),
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(m.url, maxLines: 1, overflow: TextOverflow.ellipsis),
                            value: selectedMcps.contains(m.id),
                            onChanged: (v) => setDialogState(() {
                              if (v == true) {
                                selectedMcps.add(m.id);
                              } else {
                                selectedMcps.remove(m.id);
                              }
                            }),
                          ),
                      ],
                      const Divider(height: 16),
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(t('同步联网搜索配置', 'Sync web search')),
                        value: syncSearch,
                        onChanged: (v) => setDialogState(() => syncSearch = v ?? false),
                      ),
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text(t('同步快捷指令与助手技能', 'Sync prompts & assistant skills')),
                        value: syncPrompts,
                        onChanged: (v) => setDialogState(() => syncPrompts = v ?? false),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('work-initial-sync-skip-btn'),
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(t('稍后配置', 'Skip for now')),
              ),
              FilledButton.icon(
                key: const ValueKey('work-initial-sync-confirm-btn'),
                onPressed: () => Navigator.pop(ctx, true),
                icon: const Icon(Icons.lock_outline_rounded, size: 17),
                label: Text(t('一键加密同步', 'Encrypt & Sync')),
              ),
            ],
          );
        },
      ),
    );

    if (shouldSync != true || !mounted) return;

    store.update((s) {
      final providersMap = Map<String, List<String>>.from(s.work.syncedProvidersByNode)
        ..[node.id] = selectedProviders.toList();
      final mcpMap = Map<String, List<String>>.from(s.work.syncedMcpByNode)..[node.id] = selectedMcps.toList();
      final searchMap = Map<String, bool>.from(s.work.syncSearchByNode)..[node.id] = syncSearch;
      final promptsMap = Map<String, bool>.from(s.work.syncPromptsByNode)..[node.id] = syncPrompts;
      return s.copyWith(
        work: s.work.copyWith(
          syncedProvidersByNode: providersMap,
          syncedMcpByNode: mcpMap,
          syncSearchByNode: searchMap,
          syncPromptsByNode: promptsMap,
        ),
      );
    });

    try {
      final syncRes = await work.syncNodeNow(node.id, fullSnapshot: true);
      if (mounted) {
        toast(
          context,
          t(
            '已完成首次加密同步（推送 ${syncRes.pushedEntityCount} 项）',
            'Initial encrypted sync complete (${syncRes.pushedEntityCount} items)',
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        toast(context, t('白名单已保存，但首次推送失败（稍后可重试）：$e', 'Allowlist saved; initial sync failed: $e'), error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsStore>().value;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('连接工作节点', 'Connect work node')),
        actions: [
          IconButton(
            tooltip: t('部署教程', 'Deployment guide'),
            icon: const Icon(Icons.menu_book_outlined),
            onPressed: () =>
                openWorkExternalUrl(context, tutorialUrl, errorLabel: t('无法打开部署教程', 'Could not open deployment guide')),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 44),
        children: [
          // Top QR scan & paste quick fill banner
          EntranceFx(
            index: 0,
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    scheme.primaryContainer.withValues(alpha: dark ? 0.45 : 0.65),
                    scheme.secondaryContainer.withValues(alpha: dark ? 0.28 : 0.45),
                  ],
                ),
                borderRadius: MewRadius.rLg,
                border: Border.all(color: scheme.primary.withValues(alpha: dark ? 0.30 : 0.22)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      IconBadge(Icons.qr_code_scanner_rounded, color: scheme.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t('扫终端二维码自动填表', 'Scan terminal QR to auto-fill'),
                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              t(
                                '自动识别公网地址、访问密钥与证书指纹，免手动抄写',
                                'Auto-fills endpoint, access secret, and pinned TLS fingerprint',
                              ),
                              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        key: const ValueKey('work-connect-scan-qr-btn'),
                        onPressed: _connecting ? null : _scanPairingQr,
                        icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                        label: Text(t('扫终端二维码自动填表', 'Scan QR code')),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('work-connect-paste-uri-btn'),
                        onPressed: _connecting ? null : _pastePairingUri,
                        icon: const Icon(Icons.content_paste_go_rounded, size: 17),
                        label: Text(t('粘贴配对链接', 'Paste pair URI')),
                      ),
                    ],
                  ),
                  if (_pinnedShortFingerprint != null) ...[
                    const SizedBox(height: 10),
                    MewPillBadge(
                      key: const ValueKey('work-connect-pinned-fp-badge'),
                      label: t('已锁定指纹：$_pinnedShortFingerprint', 'Pinned: $_pinnedShortFingerprint'),
                      icon: Icons.verified_user_outlined,
                      color: mew.success,
                      compact: true,
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),

          // Minimalist 3-field manual connect form
          SettingsGroup(
            index: 1,
            padding: EdgeInsets.zero,
            title: t('服务器连接信息', 'Server connection'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                child: TextField(
                  key: const ValueKey('work-connect-name-field'),
                  controller: _nameCtrl,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: t('节点名称（可选）', 'Node name (optional)'),
                    hintText: t('例如：东京 VPS / 家用工作站', 'e.g. Tokyo VPS / Home Rig'),
                    prefixIcon: const Icon(Icons.label_outline_rounded),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                child: TextField(
                  key: const ValueKey('work-connect-address-field'),
                  controller: _addressCtrl,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: t('公网地址（IP:端口 或 域名）', 'Public address (IP:port or domain)'),
                    hintText: 'work.example.com:8443',
                    prefixIcon: const Icon(Icons.public_rounded),
                  ),
                  onChanged: (_) {
                    if (_pinnedSpkiPin != null) {
                      setState(() {
                        _pinnedSpkiPin = null;
                        _pinnedShortFingerprint = null;
                      });
                    }
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
                child: TextField(
                  key: const ValueKey('work-connect-secret-field'),
                  controller: _secretCtrl,
                  obscureText: _obscureSecret,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    labelText: t('验证密钥（mew_live_...）', 'Access secret (mew_live_...)'),
                    hintText: 'mew_live_...',
                    prefixIcon: const Icon(Icons.key_rounded),
                    suffixIcon: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: t('粘贴', 'Paste'),
                          icon: const Icon(Icons.content_paste_rounded, size: 19),
                          onPressed: _pasteSecret,
                        ),
                        IconButton(
                          tooltip: _obscureSecret ? t('显示', 'Show') : t('隐藏', 'Hide'),
                          icon: Icon(
                            _obscureSecret ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                            size: 19,
                          ),
                          onPressed: () => setState(() => _obscureSecret = !_obscureSecret),
                        ),
                      ],
                    ),
                  ),
                  onSubmitted: (_) => unawaited(_testAndConnect()),
                ),
              ),
              if (_errorText != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(_errorText!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('work-connect-submit-btn'),
                    onPressed: _connecting ? null : _testAndConnect,
                    icon: _connecting
                        ? const SizedBox(width: 17, height: 17, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.bolt_rounded, size: 19),
                    label: Text(_connecting ? t('正在测试并连接…', 'Testing & connecting…') : t('测试并连接', 'Test & connect')),
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 18),
          // Embedded compact one-line installer for users who haven't deployed the server yet
          EntranceFx(
            index: 2,
            child: WorkInstallGuideCard(compact: true, initialMirrorPrefix: settings.work.preferredMirrorPrefix),
          ),
        ],
      ),
    );
  }
}
