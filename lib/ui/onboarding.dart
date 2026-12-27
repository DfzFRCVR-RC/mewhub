import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/i18n.dart';
import '../state/settings_store.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/motion.dart';

/// First-run flow: welcome → connect a provider (optional) → chat.
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key});

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  final _pages = PageController();
  int _page = 0;
  final _url = TextEditingController();

  @override
  void dispose() {
    _pages.dispose();
    _url.dispose();
    super.dispose();
  }

  void _finish() => context.read<SettingsStore>().update((s) => s.copyWith(onboarded: true));

  void _next() {
    final duration = MewMotion.duration(context, MewMotion.slow);
    if (duration == Duration.zero) {
      _pages.jumpToPage(1);
    } else {
      _pages.nextPage(duration: duration, curve: MewMotion.decelerate);
    }
  }

  void _back() {
    final duration = MewMotion.duration(context, MewMotion.emphasized);
    if (duration == Duration.zero) {
      _pages.jumpToPage(0);
    } else {
      _pages.previousPage(duration: duration, curve: MewMotion.decelerate);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduce = MewMotion.reduceMotion(context);
    return Scaffold(
      body: AmbientBackground(
        intensity: 1.45,
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
                child: Row(
                  children: [
                    AnimatedOpacity(
                      opacity: _page > 0 ? 1 : 0,
                      duration: MewMotion.duration(context, MewMotion.fast),
                      child: IgnorePointer(
                        ignoring: _page == 0,
                        child: MewIconButton(
                          icon: Icons.arrow_back_rounded,
                          onTap: _back,
                          tooltip: t('返回', 'Back'),
                          size: 40,
                          iconSize: 20,
                        ),
                      ),
                    ),
                    const Spacer(),
                    TextButton(onPressed: _finish, child: Text(t('跳过', 'Skip'))),
                  ],
                ),
              ),
              Expanded(
                child: PageView(
                  controller: _pages,
                  physics: const NeverScrollableScrollPhysics(),
                  onPageChanged: (i) => setState(() => _page = i),
                  children: [_welcome(context), _connectPage(context)],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 18),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < 2; i++)
                      AnimatedContainer(
                        duration: reduce ? Duration.zero : MewMotion.standard,
                        curve: MewMotion.decelerate,
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: _page == i ? 24 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: _page == i ? scheme.primary : scheme.outline.withValues(alpha: 0.45),
                          borderRadius: MewRadius.rPill,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _welcome(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.resolve(theme);
    final dark = theme.brightness == Brightness.dark;
    final reduce = MewMotion.reduceMotion(context);
    final features = [
      (
        Icons.hub_outlined,
        scheme.primary,
        t('OpenAI / Claude / Gemini 及任意兼容接口', 'OpenAI, Claude, Gemini & any compatible API'),
      ),
      (Icons.psychology_alt_outlined, mew.accentPartner, t('深度思考、联网搜索、MCP 工具', 'Reasoning, web search & MCP tools')),
      (Icons.lock_outline_rounded, mew.success, t('数据只留在你的设备上', 'Your data stays on your device')),
    ];

    final heroIcon = Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        borderRadius: MewRadius.rSheet,
        color: mew.cardSurface.withValues(alpha: dark ? 0.76 : 0.90),
        border: Border.all(color: mew.cardBorder.withValues(alpha: 0.9), width: 1),
        boxShadow: [
          BoxShadow(
            color: scheme.primary.withValues(alpha: dark ? 0.24 : 0.28),
            blurRadius: 32,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: Image.asset('assets/images/icon.png', width: 92, height: 92),
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: math.max(0.0, constraints.maxHeight - 16)),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (reduce)
                heroIcon
              else
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: const Duration(milliseconds: 680),
                  curve: MewMotion.spring,
                  builder: (context, v, child) => Opacity(
                    opacity: v.clamp(0.0, 1.0),
                    child: Transform.scale(scale: 0.82 + 0.18 * v, child: child),
                  ),
                  child: heroIcon,
                ),
              const SizedBox(height: 18),
              EntranceFx(
                index: 1,
                child: Text(
                  'MewHub',
                  style: theme.textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -1.1),
                ),
              ),
              const SizedBox(height: 6),
              EntranceFx(
                index: 2,
                child: Text(
                  t('温柔又聪明的 AI 聊天客户端', 'A gentle, clever AI chat client'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(height: 22),
              EntranceFx(
                index: 3,
                child: MewCard(
                  borderRadius: MewRadius.rXl,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Column(
                    children: [
                      for (var i = 0; i < features.length; i++) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                          child: Row(
                            children: [
                              IconBadge(features[i].$1, color: features[i].$2, size: 38, iconSize: 19),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Text(
                                  features[i].$3,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: scheme.onSurface,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (i < features.length - 1) const Divider(indent: 68, endIndent: 16, height: 1),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              EntranceFx(
                index: 5,
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _next,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(t('开始', 'Get started')),
                        const SizedBox(width: 6),
                        const Icon(Icons.arrow_forward_rounded, size: 18),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _connectPage(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 4, 22, 20),
      children: [
        EntranceFx(
          child: Text(
            t('已内置官方供应商', 'Official provider included'),
            style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
          ),
        ),
        const SizedBox(height: 6),
        EntranceFx(
          index: 1,
          child: Text(
            t(
              '已内置官方供应商 Miaowu（miaoapi.ciyo.kdns.fr），填写 API 密钥即可开始对话；也可以进入 设置 → 供应商 自行添加其他 API 地址。',
              'The official Miaowu provider (miaoapi.ciyo.kdns.fr) is built in. Enter an API key to start, or add your own endpoints in Settings → Providers.',
            ),
            style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 22),
        EntranceFx(
          index: 2,
          child: MewCard(
            borderRadius: MewRadius.rLg,
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.hub_outlined, color: scheme.primary),
                    const SizedBox(width: 10),
                    Text(
                      t('开始配置', 'Get started'),
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  t(
                    '支持 OpenAI 兼容、Anthropic、Google Gemini 协议，也支持扫码或剪贴板导入配置。',
                    'Supports OpenAI-compatible, Anthropic and Google Gemini protocols, plus QR / clipboard import.',
                  ),
                  style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
