import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_install_guide_card.dart';

/// Global Remote Work preferences: top-bar `>_` quick switch, default approval
/// policy, background Webhook alert templates (with secrets stored via
/// `SettingsStore.saveWorkWebhookToken`), default download mirror, and a
/// collapsible server installer card.
class WorkPreferencesPage extends StatefulWidget {
  const WorkPreferencesPage({super.key});

  @override
  State<WorkPreferencesPage> createState() => _WorkPreferencesPageState();
}

class _WorkPreferencesPageState extends State<WorkPreferencesPage> {
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _chatIdCtrl = TextEditingController();
  final TextEditingController _customMirrorCtrl = TextEditingController();

  bool _hydrated = false;
  bool _obscureToken = true;
  bool _testingWebhook = false;
  bool _showInstallCard = false;
  bool _useCustomMirror = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hydrated) {
      _hydrated = true;
      final store = context.read<SettingsStore>();
      final work = store.value.work;
      _urlCtrl.text = work.globalWebhook.url;
      _tokenCtrl.text = work.globalWebhook.token;
      _chatIdCtrl.text = work.globalWebhook.chatId;
      final prefix = work.preferredMirrorPrefix.trim();
      final matchesPreset = workMirrorPresets.any((p) => p.prefix == prefix);
      _useCustomMirror = prefix.isNotEmpty && !matchesPreset;
      if (_useCustomMirror) {
        _customMirrorCtrl.text = prefix;
      }
      unawaited(_loadStoredWebhookToken(store));
    }
  }

  Future<void> _loadStoredWebhookToken(SettingsStore store) async {
    final stored = await store.getWorkWebhookToken();
    if (!mounted) return;
    if (stored.isNotEmpty && _tokenCtrl.text.isEmpty) {
      setState(() => _tokenCtrl.text = stored);
    }
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _chatIdCtrl.dispose();
    _customMirrorCtrl.dispose();
    super.dispose();
  }

  void _saveWebhookFields(SettingsStore store) {
    final nextUrl = _urlCtrl.text.trim();
    final nextChatId = _chatIdCtrl.text.trim();
    store.update(
      (s) => s.copyWith(
        work: s.work.copyWith(
          globalWebhook: s.work.globalWebhook.copyWith(url: nextUrl, chatId: nextChatId),
        ),
      ),
    );
  }

  Future<void> _saveWebhookToken(SettingsStore store, {bool notify = false}) async {
    final token = _tokenCtrl.text.trim();
    await store.saveWorkWebhookToken(token);
    if (notify && mounted) {
      toast(context, t('Webhook 密钥已加密保存', 'Webhook secret saved securely'));
    }
  }

  void _saveMirrorPrefix(SettingsStore store, String raw) {
    final trimmed = raw.trim();
    final normalized = trimmed.isEmpty ? '' : (trimmed.endsWith('/') ? trimmed : '$trimmed/');
    store.update((s) => s.copyWith(work: s.work.copyWith(preferredMirrorPrefix: normalized)));
  }

  Future<void> _sendTestWebhook(SettingsStore store, WorkAppState work) async {
    if (_testingWebhook || work.nodes.isEmpty) return;
    setState(() => _testingWebhook = true);
    try {
      _saveWebhookFields(store);
      await _saveWebhookToken(store);
      final targetNode = work.activeNode ?? work.nodes.first;
      final cfg = WorkWebhookConfig.fromSettings(store.value.work.globalWebhook).copyWith(enabled: true);
      await work.sendTestWebhook(targetNode.id, webhook: cfg);
      if (mounted) {
        toast(context, t('已通过「${targetNode.name}」发送测试提醒', 'Sent test alert via "${targetNode.name}"'));
      }
    } catch (e) {
      if (mounted) toast(context, t('发送测试提醒失败：$e', 'Failed to send test alert: $e'), error: true);
    } finally {
      if (mounted) setState(() => _testingWebhook = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final workPrefs = store.value.work;
    final webhook = workPrefs.globalWebhook;
    final workState = maybeWatchWorkState(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reduceMotion = MewMotion.reduceMotion(context);

    final activePolicy = WorkApprovalPolicy.fromWire(workPrefs.defaultApprovalPolicy);
    final selectedMirrorValue = _useCustomMirror
        ? '_custom'
        : (workMirrorPresets.any((p) => p.prefix == workPrefs.preferredMirrorPrefix)
              ? workPrefs.preferredMirrorPrefix
              : '_custom');

    return Scaffold(
      appBar: AppBar(title: Text(t('工作偏好与提醒', 'Work preferences & alerts'))),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 44),
        children: [
          // Section 1: Interface & Default Policy
          SettingsGroup(
            index: 0,
            title: t('入口与审批策略', 'Entry & approval policy'),
            children: [
              SwitchListTile(
                key: const ValueKey('work-pref-header-switch'),
                secondary: const IconBadge(Icons.terminal_rounded),
                title: Text(t('顶栏显示 >_ 快捷切换按钮', 'Show >_ quick switch in top bar')),
                subtitle: Text(
                  t('在聊天顶栏显示一键切换图标，随时在聊天与远端工作区之间秒切', 'Show a compact toggle in the chat header to jump into Work Mode'),
                ),
                value: workPrefs.showHeaderSwitch,
                onChanged: (v) => store.update((s) => s.copyWith(work: s.work.copyWith(showHeaderSwitch: v))),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('全局默认审批策略', 'Global default approval policy'),
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _policyDescription(activePolicy),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<WorkApprovalPolicy>(
                        key: const ValueKey('work-pref-policy-segment'),
                        showSelectedIcon: false,
                        segments: [
                          ButtonSegment(value: WorkApprovalPolicy.plan, label: Text(t('仅规划', 'Plan'))),
                          ButtonSegment(value: WorkApprovalPolicy.ask, label: Text(t('询问', 'Ask'))),
                          ButtonSegment(value: WorkApprovalPolicy.sandboxAuto, label: Text(t('沙箱自动', 'Auto'))),
                        ],
                        selected: {activePolicy},
                        onSelectionChanged: (selection) {
                          store.update(
                            (s) => s.copyWith(work: s.work.copyWith(defaultApprovalPolicy: selection.first.wire)),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          // Section 2: Global Background Webhook Alerts
          SettingsGroup(
            index: 1,
            title: t('全局后台提醒 Webhook', 'Global background alert webhook'),
            footer: t(
              '当远端任务等待审批、发生错误或长时间运行完毕时，由远端节点直推提醒至手机。Webhook 密钥独立写入安全存储，不落入明文配置文件。',
              'Remote nodes push alerts when approvals are needed or long runs finish. Webhook secrets are stored in secure storage, never plaintext JSON.',
            ),
            children: [
              SwitchListTile(
                key: const ValueKey('work-pref-webhook-enabled'),
                secondary: const IconBadge(Icons.notifications_active_outlined),
                title: Text(t('启用全局 Webhook 提醒', 'Enable global webhook alerts')),
                subtitle: Text(
                  webhook.configured
                      ? t(
                          '已就绪 · ${_webhookProviderLabel(webhook.provider)}',
                          'Ready · ${_webhookProviderLabel(webhook.provider)}',
                        )
                      : t(
                          '支持 Bark / ntfy / Gotify / Telegram / PushDeer / 自定义',
                          'Supports Bark / ntfy / Gotify / Telegram / PushDeer / Custom',
                        ),
                ),
                value: webhook.enabled,
                onChanged: (v) => store.update(
                  (s) => s.copyWith(
                    work: s.work.copyWith(globalWebhook: s.work.globalWebhook.copyWith(enabled: v)),
                  ),
                ),
              ),
              ListTile(
                leading: const IconBadge(Icons.hub_outlined),
                title: Text(t('推送模板', 'Provider template')),
                trailing: DropdownButton<String>(
                  key: const ValueKey('work-pref-webhook-provider'),
                  value: WorkWebhookSettings.supportedProviders.contains(webhook.provider) ? webhook.provider : 'bark',
                  underline: const SizedBox.shrink(),
                  borderRadius: MewRadius.rMd,
                  items: [
                    for (final provider in WorkWebhookSettings.supportedProviders)
                      DropdownMenuItem(value: provider, child: Text(_webhookProviderLabel(provider))),
                  ],
                  onChanged: (v) {
                    if (v == null) return;
                    store.update(
                      (s) => s.copyWith(
                        work: s.work.copyWith(globalWebhook: s.work.globalWebhook.copyWith(provider: v)),
                      ),
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: Focus(
                  onFocusChange: (focused) {
                    if (!focused) _saveWebhookFields(store);
                  },
                  child: TextField(
                    key: const ValueKey('work-pref-webhook-url'),
                    controller: _urlCtrl,
                    autocorrect: false,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      labelText: t('推送地址 / Webhook URL', 'Endpoint / Webhook URL'),
                      hintText: _webhookUrlHint(webhook.provider),
                    ),
                    onSubmitted: (_) => _saveWebhookFields(store),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Focus(
                  onFocusChange: (focused) {
                    if (!focused) unawaited(_saveWebhookToken(store));
                  },
                  child: TextField(
                    key: const ValueKey('work-pref-webhook-token'),
                    controller: _tokenCtrl,
                    obscureText: _obscureToken,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: webhook.provider == 'telegram'
                          ? t('Telegram Bot Token', 'Telegram Bot Token')
                          : t('访问密钥 / Bearer Token（安全存储）', 'Secret / Bearer Token (secure storage)'),
                      hintText: webhook.provider == 'telegram'
                          ? '123456:ABC-DEF...'
                          : t('可选，独立加密保存', 'Optional, stored encrypted'),
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: t('保存密钥', 'Save secret'),
                            icon: const Icon(Icons.check_rounded, size: 19),
                            onPressed: () => _saveWebhookToken(store, notify: true),
                          ),
                          IconButton(
                            tooltip: _obscureToken ? t('显示', 'Show') : t('隐藏', 'Hide'),
                            icon: Icon(
                              _obscureToken ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                              size: 19,
                            ),
                            onPressed: () => setState(() => _obscureToken = !_obscureToken),
                          ),
                        ],
                      ),
                    ),
                    onSubmitted: (_) => unawaited(_saveWebhookToken(store, notify: true)),
                  ),
                ),
              ),
              if (webhook.provider == 'telegram')
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) _saveWebhookFields(store);
                    },
                    child: TextField(
                      key: const ValueKey('work-pref-webhook-chatid'),
                      controller: _chatIdCtrl,
                      autocorrect: false,
                      decoration: InputDecoration(labelText: 'Telegram Chat ID', hintText: '-1001234567890'),
                      onSubmitted: (_) => _saveWebhookFields(store),
                    ),
                  ),
                ),
              if (workState != null && workState.nodes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('work-pref-test-webhook-btn'),
                      onPressed: _testingWebhook ? null : () => _sendTestWebhook(store, workState),
                      icon: _testingWebhook
                          ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.send_rounded, size: 17),
                      label: Text(t('发送测试提醒', 'Send test notification')),
                    ),
                  ),
                ),
            ],
          ),

          // Section 3: Default Download Mirror Prefix
          SettingsGroup(
            index: 2,
            title: t('国内默认镜像源', 'Default download mirror'),
            footer: t(
              '用于生成服务器端一键安装命令以及远端节点在线检查/热更 WorkPack 拓展包。',
              'Applied automatically to one-line server install commands and remote WorkPack updates.',
            ),
            children: [
              ListTile(
                leading: const IconBadge(Icons.rocket_launch_outlined),
                title: Text(t('镜像源预设', 'Mirror preset')),
                trailing: DropdownButton<String>(
                  key: const ValueKey('work-pref-mirror-dropdown'),
                  value: selectedMirrorValue,
                  underline: const SizedBox.shrink(),
                  borderRadius: MewRadius.rMd,
                  items: [
                    for (final preset in workMirrorPresets)
                      DropdownMenuItem(value: preset.prefix, child: Text(t(preset.labelZh, preset.labelEn))),
                    DropdownMenuItem(value: '_custom', child: Text(t('自定义镜像前缀', 'Custom mirror prefix'))),
                  ],
                  onChanged: (v) {
                    if (v == null) return;
                    if (v == '_custom') {
                      setState(() => _useCustomMirror = true);
                    } else {
                      setState(() => _useCustomMirror = false);
                      _saveMirrorPrefix(store, v);
                    }
                  },
                ),
              ),
              if (_useCustomMirror)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                  child: Focus(
                    onFocusChange: (focused) {
                      if (!focused) _saveMirrorPrefix(store, _customMirrorCtrl.text);
                    },
                    child: TextField(
                      key: const ValueKey('work-pref-custom-mirror-field'),
                      controller: _customMirrorCtrl,
                      autocorrect: false,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        labelText: t('自定义镜像前缀 URL', 'Custom mirror prefix URL'),
                        hintText: 'https://mirror.example.com/',
                      ),
                      onSubmitted: (v) => _saveMirrorPrefix(store, v),
                    ),
                  ),
                ),
            ],
          ),

          // Section 4: Collapsible One-Line Server Installer Shortcut
          SettingsGroup(
            index: 3,
            title: t('部署与文档', 'Deployment & docs'),
            children: [
              ListTile(
                key: const ValueKey('work-pref-install-toggle'),
                leading: const IconBadge(Icons.terminal_rounded),
                title: Text(t('服务器端一键安装脚本与教程', 'Server one-line installer & docs')),
                subtitle: Text(
                  _showInstallCard
                      ? t('点击收起安装脚本生成器', 'Tap to collapse installer generator')
                      : t('展开复制安装命令、管理命令或打开 GitHub 教程', 'Expand to copy install command or open GitHub docs'),
                ),
                trailing: Icon(_showInstallCard ? Icons.expand_less_rounded : Icons.expand_more_rounded),
                onTap: () => setState(() => _showInstallCard = !_showInstallCard),
              ),
              if (reduceMotion)
                _showInstallCard
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                        child: WorkInstallGuideCard(
                          compact: true,
                          initialMirrorPrefix: workPrefs.preferredMirrorPrefix,
                        ),
                      )
                    : const SizedBox.shrink()
              else
                AnimatedSize(
                  duration: MewMotion.fast,
                  curve: MewMotion.decelerate,
                  alignment: Alignment.topCenter,
                  child: _showInstallCard
                      ? Padding(
                          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                          child: WorkInstallGuideCard(
                            compact: true,
                            initialMirrorPrefix: workPrefs.preferredMirrorPrefix,
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
            ],
          ),
        ],
      ),
    );
  }

  String _policyDescription(WorkApprovalPolicy policy) => switch (policy) {
    WorkApprovalPolicy.plan => t(
      '仅分析与生成执行计划，任何改动与命令执行前均须手动放行。',
      'Plans only; requires approval before any change or command.',
    ),
    WorkApprovalPolicy.ask => t(
      '自动执行只读探索（L0），写入文件与执行命令前先请示你。',
      'Runs read-only checks automatically; asks before edits or commands.',
    ),
    WorkApprovalPolicy.sandboxAuto => t(
      '在沙箱隔离内自动执行常规研发与测试，仅高危操作（L3）需滑动确认。',
      'Runs standard coding/tests in sandbox; L3 destructive ops still require slide confirmation.',
    ),
  };

  String _webhookProviderLabel(String provider) => switch (provider) {
    'bark' => 'Bark (iOS)',
    'ntfy' => 'ntfy',
    'gotify' => 'Gotify',
    'telegram' => 'Telegram Bot',
    'pushdeer' => 'PushDeer',
    'custom' => t('自定义 Webhook', 'Custom Webhook'),
    _ => provider,
  };

  String _webhookUrlHint(String provider) => switch (provider) {
    'bark' => 'https://api.day.app/YOUR_KEY',
    'ntfy' => 'https://ntfy.sh/your-topic',
    'gotify' => 'https://gotify.example.com/message',
    'telegram' => 'https://api.telegram.org (optional custom API)',
    'pushdeer' => 'https://api2.pushdeer.com/message/push',
    _ => 'https://hooks.example.com/mewhub',
  };
}
