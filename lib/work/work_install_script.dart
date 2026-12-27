/// Constants and command builders for deploying the MewHub Work Daemon
/// (`mewhubd`) on a remote Linux/macOS/WSL2 server directly from the in-app
/// setup screen.
const repoUrl = 'https://github.com/DfzFRCVR-RC/mewhub';
const tutorialUrl = 'https://github.com/DfzFRCVR-RC/mewhub/blob/main/docs/work-mode.md';
const releasesUrl = 'https://github.com/DfzFRCVR-RC/mewhub/releases';
const installScriptUrl = 'https://github.com/DfzFRCVR-RC/mewhub/releases/latest/download/install-work.sh';
const workPackManifestUrl = 'https://github.com/DfzFRCVR-RC/mewhub/releases/latest/download/workpack-manifest.json';

/// Preset download mirror entry shown in the setup sheet.
class WorkMirrorPreset {
  const WorkMirrorPreset({required this.id, required this.labelZh, required this.labelEn, required this.prefix});

  final String id;
  final String labelZh;
  final String labelEn;
  final String prefix;
}

/// Curated mirror presets for users deploying on servers with restricted GitHub access.
const workMirrorPresets = <WorkMirrorPreset>[
  WorkMirrorPreset(id: 'direct', labelZh: 'GitHub 直连（默认）', labelEn: 'GitHub Direct (Default)', prefix: ''),
  WorkMirrorPreset(id: 'ghfast', labelZh: 'GHFast 镜像加速', labelEn: 'GHFast Mirror', prefix: 'https://ghfast.top/'),
  WorkMirrorPreset(id: 'ghproxy', labelZh: 'GHProxy 镜像加速', labelEn: 'GHProxy Mirror', prefix: 'https://gh-proxy.com/'),
];

/// Builds a ready-to-paste `curl -fsSL ... | bash -s -- ...` one-line server
/// installation command.
///
/// When [mirrorPrefix] is provided (e.g. `'https://ghfast.top/'`), both the
/// bootstrap script download URL and `--mirror` flag passed to `install-work.sh`
/// automatically apply the mirror prefix.
String buildInstallCommand({
  int port = 8443,
  String? domain,
  String? mirrorPrefix,
  bool withDocker = false,
  bool withDevTools = false,
  String? channel,
  bool nonInteractive = false,
}) {
  final normalizedMirror = _normalizeMirrorPrefix(mirrorPrefix);
  final scriptUrl = normalizedMirror.isEmpty ? installScriptUrl : '$normalizedMirror$installScriptUrl';

  final args = <String>[];
  if (port > 0 && port != 8443) {
    args.add('--port $port');
  } else {
    args.add('--port ${port > 0 ? port : 8443}');
  }

  final cleanDomain = domain?.trim() ?? '';
  if (cleanDomain.isNotEmpty) {
    args.add('--domain ${_shellQuote(cleanDomain)}');
  }
  if (normalizedMirror.isNotEmpty) {
    args.add('--mirror ${_shellQuote(normalizedMirror)}');
  }
  final cleanChannel = channel?.trim().toLowerCase() ?? '';
  if (cleanChannel.isNotEmpty && cleanChannel != 'stable') {
    args.add('--channel ${_shellQuote(cleanChannel)}');
  }
  if (withDocker) {
    args.add('--with-docker');
  }
  if (withDevTools) {
    args.add('--with-dev-tools');
  }
  if (nonInteractive) {
    args.add('--non-interactive');
  }

  return 'curl -fsSL ${_shellQuote(scriptUrl)} | bash -s -- ${args.join(' ')}';
}

/// Builds an offline / air-gapped installation command using a pre-downloaded
/// `MewHub-WorkPack-*.tar.gz` bundle uploaded to the server.
String buildOfflineInstallCommand({
  String bundlePath = './MewHub-WorkPack.tar.gz',
  int port = 8443,
  String? domain,
  bool withDocker = false,
  bool withDevTools = false,
}) {
  final args = <String>[
    '--bundle ${_shellQuote(bundlePath.trim().isEmpty ? './MewHub-WorkPack.tar.gz' : bundlePath.trim())}',
    '--port ${port > 0 ? port : 8443}',
  ];
  final cleanDomain = domain?.trim() ?? '';
  if (cleanDomain.isNotEmpty) {
    args.add('--domain ${_shellQuote(cleanDomain)}');
  }
  if (withDocker) args.add('--with-docker');
  if (withDevTools) args.add('--with-dev-tools');
  return 'bash ./install-work.sh ${args.join(' ')}';
}

/// Concise embedded deployment summary displayed inside the App setup sheet.
String buildSetupGuideSummary({bool zh = true}) {
  if (zh) {
    return '''1. 在你的 Linux / macOS / WSL2 服务器 SSH 终端中粘贴并运行上方一键安装命令。
2. 安装脚本会自动补齐依赖并从 GitHub Release 下载统一拓展包（内置 mewhubd 与 Codex CLI）。
3. 安装完成后，终端会输出「服务器地址」「访问密钥（mew_live_...）」「证书短指纹」以及配对二维码。
4. 在本页面点击「扫码配对」或手动填写地址与密钥，核对证书指纹后即可安全连接并选择性同步本地模型配置。
5. 如需防火墙放行、Nginx/Caddy 反代、Docker 隔离、国内镜像或离线升级说明，请点击打开 GitHub 完整教程。''';
  }
  return '''1. Paste and run the one-line install command above in your Linux / macOS / WSL2 server SSH terminal.
2. The script automatically installs missing tools and fetches the unified GitHub Release WorkPack (mewhubd + Codex CLI).
3. Once finished, the terminal prints the server address, high-entropy access secret (mew_live_...), short TLS fingerprint, and pairing QR code.
4. Scan the QR code here or enter the address and secret manually, verify the certificate fingerprint, and choose which local providers to sync.
5. Open the GitHub tutorial for firewall rules, reverse proxies, Docker isolation, mirror acceleration, and offline updates.''';
}

/// Common `mewhubctl` server management commands for quick copy inside the app.
String buildManagementCommandsCheatSheet() => '''# View daemon status & connection info
mewhubctl status

# Print pairing QR code & access info again
mewhubctl pair

# Run environment diagnostics (git, bwrap, AppArmor, RAM/disk)
mewhubctl doctor

# Upgrade or roll back the remote WorkPack
mewhubctl upgrade
mewhubctl rollback

# Rotate access secret or list/revoke paired devices
mewhubctl key rotate
mewhubctl devices list''';

String _normalizeMirrorPrefix(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return '';
  return trimmed.endsWith('/') ? trimmed : '$trimmed/';
}

String _shellQuote(String value) {
  if (RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$').hasMatch(value)) {
    return value;
  }
  return "'${value.replaceAll("'", "'\"'\"'")}'";
}
