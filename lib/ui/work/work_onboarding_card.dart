import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/motion.dart';
import 'work_install_guide_card.dart';

/// Empty-state onboarding experience shown inside [WorkPage] when no remote
/// server node has been paired yet.
///
/// Presents a crisp three-step overview, a prominent CTA to `/work/pair`, and
/// directly embeds [WorkInstallGuideCard] so users can copy the one-line
/// server installation script or open the GitHub deployment tutorial right away.
class WorkOnboardingCard extends StatelessWidget {
  const WorkOnboardingCard({super.key, this.onConnectServer});

  final VoidCallback? onConnectServer;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final mirrorPrefix = context.select<SettingsStore, String>((s) => s.value.work.preferredMirrorPrefix);

    final steps = [
      (
        Icons.terminal_rounded,
        t('1. 服务器一键部署', '1. One-line server deploy'),
        t(
          '在 Linux / macOS / WSL2 粘贴安装命令，自动部署 mewhubd 与 Codex CLI。',
          'Paste the command on Linux/macOS/WSL2 to install mewhubd + Codex CLI.',
        ),
      ),
      (
        Icons.qr_code_scanner_rounded,
        t('2. 扫码或密钥安全配对', '2. Pair with QR or secret'),
        t(
          '核对自签 TLS 短指纹建立 E2EE 端到端加密，并按白名单同步本地模型配置。',
          'Verify TLS SPKI fingerprint for E2EE and sync selected local providers.',
        ),
      ),
      (
        Icons.bolt_rounded,
        t('3. 手机指挥与安全审批', '3. Direct & approve anywhere'),
        t(
          '查看任务计划胶囊、语法高亮 Diff 批注返工、L3 高危滑动审批与单端口预览。',
          'Track Mission Plans, review highlighted diffs, slide-approve L3 actions, and preview ports.',
        ),
      ),
    ];

    return SingleChildScrollView(
      key: const ValueKey('work-onboarding-scroll'),
      padding: EdgeInsets.fromLTRB(
        16,
        MediaQuery.paddingOf(context).top + kToolbarHeight + 16,
        16,
        24 + MediaQuery.paddingOf(context).bottom,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              EntranceFx(
                child: MewCard(
                  borderRadius: MewRadius.rLg,
                  padding: const EdgeInsets.all(20),
                  color: Color.alphaBlend(scheme.primary.withValues(alpha: dark ? 0.10 : 0.05), mew.cardSurface),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          IconBadge(Icons.terminal_rounded, size: 44, iconSize: 22, color: scheme.primary),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  t('开启远端代理工作区', 'Remote Agentic Workspace'),
                                  style: theme.textTheme.titleLarge?.copyWith(
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.3,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  t(
                                    '把你自己的服务器变成随时在线的移动端 Codex 工作台',
                                    'Turn your own server into a mobile-first Codex workspace',
                                  ),
                                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      for (var i = 0; i < steps.length; i++) ...[
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 30,
                              height: 30,
                              decoration: BoxDecoration(
                                color: scheme.primary.withValues(alpha: 0.12),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(steps[i].$1, size: 16, color: scheme.primary),
                            ),
                            const SizedBox(width: 11),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    steps[i].$2,
                                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    steps[i].$3,
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                      height: 1.4,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        if (i < steps.length - 1) const SizedBox(height: 12),
                      ],
                      const SizedBox(height: 20),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          key: const ValueKey('work-onboarding-connect'),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: const StadiumBorder(),
                          ),
                          onPressed: () {
                            if (onConnectServer != null) {
                              onConnectServer!();
                            } else {
                              Navigator.of(context).pushNamed('/work/pair');
                            }
                          },
                          icon: const Icon(Icons.add_link_rounded),
                          label: Text(
                            t('连接公网服务器', 'Connect Remote Server'),
                            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              EntranceFx(
                index: 1,
                child: WorkInstallGuideCard(
                  compact: false,
                  initialMirrorPrefix: mirrorPrefix.isEmpty ? null : mirrorPrefix,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
