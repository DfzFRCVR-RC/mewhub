import '../core/net.dart';
import '../core/util.dart';
import '../data/settings.dart';

/// Top-level workspace mode in MewHub 2.0.
enum AppWorkspaceMode { chat, work }

/// Unified four-level command / action risk classification.
enum WorkRiskLevel {
  l0('L0'),
  l1('L1'),
  l2('L2'),
  l3('L3');

  const WorkRiskLevel(this.wire);
  final String wire;

  static WorkRiskLevel fromWire(Object? value, [WorkRiskLevel fallback = WorkRiskLevel.l1]) {
    final s = asStr(value).trim().toUpperCase();
    return switch (s) {
      'L0' || 'SAFE' || 'READONLY' => WorkRiskLevel.l0,
      'L1' || 'STANDARD' => WorkRiskLevel.l1,
      'L2' || 'NETWORK' || 'ELEVATED' => WorkRiskLevel.l2,
      'L3' || 'HIGH' || 'CRITICAL' || 'DESTRUCTIVE' => WorkRiskLevel.l3,
      _ => fallback,
    };
  }
}

/// Approval policy controlling when remote actions prompt the user.
enum WorkApprovalPolicy {
  plan('plan'),
  ask('ask'),
  sandboxAuto('sandbox_auto'),
  fullBypass('full_bypass');

  const WorkApprovalPolicy(this.wire);
  final String wire;

  static WorkApprovalPolicy fromWire(Object? value, [WorkApprovalPolicy fallback = WorkApprovalPolicy.ask]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'plan' => WorkApprovalPolicy.plan,
      'ask' || 'on-request' || 'granular' => WorkApprovalPolicy.ask,
      'sandbox_auto' || 'sandboxauto' || 'auto' => WorkApprovalPolicy.sandboxAuto,
      'full_bypass' ||
      'fullbypass' ||
      'never' ||
      'full_access' ||
      'yolo' ||
      'danger_full_access' => WorkApprovalPolicy.fullBypass,
      _ => fallback,
    };
  }
}

/// Model reasoning effort level forwarded to the remote daemon and bridge.
enum WorkReasoningEffort {
  none('none'),
  minimal('minimal'),
  low('low'),
  medium('medium'),
  high('high'),
  xhigh('xhigh');

  const WorkReasoningEffort(this.wire);
  final String wire;

  String get labelZh => switch (this) {
    none => '关闭',
    minimal => '极低',
    low => '低',
    medium => '中',
    high => '高',
    xhigh => '超高',
  };

  String get labelEn => switch (this) {
    none => 'None',
    minimal => 'Minimal',
    low => 'Low',
    medium => 'Medium',
    high => 'High',
    xhigh => 'Extra High',
  };

  static WorkReasoningEffort fromWire(Object? value, [WorkReasoningEffort fallback = WorkReasoningEffort.medium]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'none' || 'off' || 'disabled' => WorkReasoningEffort.none,
      'minimal' || 'min' => WorkReasoningEffort.minimal,
      'low' => WorkReasoningEffort.low,
      'medium' || 'med' => WorkReasoningEffort.medium,
      'high' => WorkReasoningEffort.high,
      'xhigh' || 'x_high' || 'max' => WorkReasoningEffort.xhigh,
      _ => fallback,
    };
  }
}

/// Session execution tier selecting single-agent standard mode vs multi-agent ultra mode.
enum WorkExecutionTier {
  standard('standard'),
  ultra('ultra');

  const WorkExecutionTier(this.wire);
  final String wire;

  String get labelZh => switch (this) {
    standard => '标准',
    ultra => 'Ultra 多智能体',
  };

  String get labelEn => switch (this) {
    standard => 'Standard',
    ultra => 'Ultra Multi-Agent',
  };

  static WorkExecutionTier fromWire(Object? value, [WorkExecutionTier fallback = WorkExecutionTier.standard]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'ultra' || 'multi_agent' || 'multiagent' => WorkExecutionTier.ultra,
      'standard' || 'default' => WorkExecutionTier.standard,
      _ => fallback,
    };
  }
}

/// User decision responding to a remote approval request.
enum WorkApprovalDecision {
  allowOnce('allow_once'),
  allowSession('allow_session'),
  allowRule('allow_rule'),
  deny('deny'),
  denyAndSteer('deny_and_steer');

  const WorkApprovalDecision(this.wire);
  final String wire;

  static WorkApprovalDecision fromWire(Object? value, [WorkApprovalDecision fallback = WorkApprovalDecision.deny]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'allow_once' || 'accept' => WorkApprovalDecision.allowOnce,
      'allow_session' || 'acceptforsession' => WorkApprovalDecision.allowSession,
      'allow_rule' => WorkApprovalDecision.allowRule,
      'deny_and_steer' => WorkApprovalDecision.denyAndSteer,
      'deny' || 'decline' => WorkApprovalDecision.deny,
      _ => fallback,
    };
  }
}

/// Remote node isolation tier reported by the daemon's fail-closed sandbox probe.
enum WorkSecurityTier {
  tierS('Tier-S'),
  tierB('Tier-B'),
  tierC('Tier-C');

  const WorkSecurityTier(this.wire);
  final String wire;

  static WorkSecurityTier fromWire(Object? value, [WorkSecurityTier fallback = WorkSecurityTier.tierB]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'tier-s' || 'tier_s' || 'tiers' || 's' => WorkSecurityTier.tierS,
      'tier-b' || 'tier_b' || 'tierb' || 'b' => WorkSecurityTier.tierB,
      'tier-c' || 'tier_c' || 'tierc' || 'c' => WorkSecurityTier.tierC,
      _ => fallback,
    };
  }
}

/// Authoritative remote session lifecycle state.
enum WorkSessionState {
  idle('idle'),
  running('running'),
  waitingApproval('waiting_approval'),
  waitingInput('waiting_input'),
  draining('draining'),
  error('error'),
  archived('archived');

  const WorkSessionState(this.wire);
  final String wire;

  bool get isActive => this == running || this == waitingApproval || this == waitingInput || this == draining;

  static WorkSessionState fromWire(Object? value, [WorkSessionState fallback = WorkSessionState.idle]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'idle' || 'completed' => WorkSessionState.idle,
      'running' || 'planning' => WorkSessionState.running,
      'waiting_approval' || 'awaiting_approval' || 'waitingapproval' => WorkSessionState.waitingApproval,
      'waiting_input' || 'waitinginput' => WorkSessionState.waitingInput,
      'draining' => WorkSessionState.draining,
      'error' || 'failed' => WorkSessionState.error,
      'archived' => WorkSessionState.archived,
      _ => fallback,
    };
  }
}

/// Execution step status in the Antigravity-style Mission Plan pill.
enum WorkPlanStepStatus {
  pending('pending'),
  inProgress('in_progress'),
  completed('completed'),
  failed('failed'),
  skipped('skipped');

  const WorkPlanStepStatus(this.wire);
  final String wire;

  static WorkPlanStepStatus fromWire(Object? value) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'in_progress' || 'running' || 'inprogress' => WorkPlanStepStatus.inProgress,
      'completed' || 'done' => WorkPlanStepStatus.completed,
      'failed' || 'error' => WorkPlanStepStatus.failed,
      'skipped' => WorkPlanStepStatus.skipped,
      _ => WorkPlanStepStatus.pending,
    };
  }
}

/// Three-level emergency stop severity.
enum WorkKillSwitchLevel {
  soft('soft'),
  hard('hard'),
  panic('panic');

  const WorkKillSwitchLevel(this.wire);
  final String wire;
}

/// Client-side node transport connection state.
enum WorkConnectionState { disconnected, connecting, handshaking, syncing, connected, degradedSse, reconnecting, error }

/// Per-node or global webhook notification configuration.
class WorkWebhookConfig {
  const WorkWebhookConfig({
    this.enabled = false,
    this.provider = 'bark',
    this.url = '',
    this.token = '',
    this.chatId = '',
  });

  final bool enabled;
  final String provider;
  final String url;
  final String token;
  final String chatId;

  bool get configured =>
      enabled &&
      (url.trim().isNotEmpty || (provider == 'telegram' && token.trim().isNotEmpty && chatId.trim().isNotEmpty));

  factory WorkWebhookConfig.fromSettings(WorkWebhookSettings settings) => WorkWebhookConfig(
    enabled: settings.enabled,
    provider: settings.provider,
    url: settings.url,
    token: settings.token,
    chatId: settings.chatId,
  );

  WorkWebhookSettings toSettings() =>
      WorkWebhookSettings(enabled: enabled, provider: provider, url: url, token: token, chatId: chatId);

  WorkWebhookConfig copyWith({bool? enabled, String? provider, String? url, String? token, String? chatId}) =>
      WorkWebhookConfig(
        enabled: enabled ?? this.enabled,
        provider: provider ?? this.provider,
        url: url ?? this.url,
        token: token ?? this.token,
        chatId: chatId ?? this.chatId,
      );

  factory WorkWebhookConfig.fromJson(Map<String, dynamic> j) => WorkWebhookConfig(
    enabled: asBool(j['enabled']),
    provider: asStr(j['provider'], 'bark'),
    url: asStr(j['url']),
    token: asStr(j['token']),
    chatId: asStr(j['chat_id'] ?? j['chatId']),
  );

  Map<String, dynamic> toJson({bool withSecrets = true}) => {
    'enabled': enabled,
    'provider': provider,
    'url': url,
    'token': withSecrets ? token : '',
    'chat_id': chatId,
  };
}

/// Per-node provider endpoint / upstream proxy override for asymmetric network topologies.
class WorkProviderOverride {
  const WorkProviderOverride({this.baseUrl = '', this.upstreamProxy = '', this.enabled = true});

  final String baseUrl;
  final String upstreamProxy;
  final bool enabled;

  WorkProviderOverride copyWith({String? baseUrl, String? upstreamProxy, bool? enabled}) => WorkProviderOverride(
    baseUrl: baseUrl ?? this.baseUrl,
    upstreamProxy: upstreamProxy ?? this.upstreamProxy,
    enabled: enabled ?? this.enabled,
  );

  factory WorkProviderOverride.fromJson(Map<String, dynamic> j) => WorkProviderOverride(
    baseUrl: asStr(j['base_url'] ?? j['baseUrl']),
    upstreamProxy: asStr(j['upstream_proxy'] ?? j['upstreamProxy']),
    enabled: asBool(j['enabled'], true),
  );

  Map<String, dynamic> toJson() => {'base_url': baseUrl, 'upstream_proxy': upstreamProxy, 'enabled': enabled};
}

/// Non-secret metadata for a configured remote MewHub Work Daemon node.
class WorkNode {
  WorkNode({
    String? id,
    required this.name,
    required this.address,
    this.port = 8443,
    this.useTls = true,
    this.spkiPin = '',
    this.securityTier = WorkSecurityTier.tierB,
    this.vaultMode = 'machine_sealed',
    this.packVersion = '',
    this.codexVersion = '',
    this.protocolVersion = 1,
    this.online = false,
    this.latencyMs,
    this.availablePackVersion,
    this.defaultWorkspace = '',
    this.defaultModelRef = '',
    this.defaultApprovalPolicy = WorkApprovalPolicy.ask,
    this.defaultReasoningEffort = WorkReasoningEffort.medium,
    this.defaultExecutionTier = WorkExecutionTier.standard,
    this.budgetTurnUsd = 2.0,
    this.budgetDailyUsd = 20.0,
    this.webhookOverride,
    this.providerOverrides = const {},
    this.syncRevision = 0,
    this.lastSeenAt,
    this.clientProxyId = '',
  }) : id = id ?? newId();

  final String id;
  final String name;
  final String address;
  final int port;
  final bool useTls;
  final String spkiPin;
  final WorkSecurityTier securityTier;

  /// `'machine_sealed'` or `'ram_only'`.
  final String vaultMode;
  final String packVersion;
  final String codexVersion;
  final int protocolVersion;
  final bool online;
  final int? latencyMs;
  final String? availablePackVersion;
  final String defaultWorkspace;
  final String defaultModelRef;
  final WorkApprovalPolicy defaultApprovalPolicy;
  final WorkReasoningEffort defaultReasoningEffort;
  final WorkExecutionTier defaultExecutionTier;
  final double budgetTurnUsd;
  final double budgetDailyUsd;
  final WorkWebhookConfig? webhookOverride;
  final Map<String, WorkProviderOverride> providerOverrides;
  final int syncRevision;
  final DateTime? lastSeenAt;

  /// Optional local proxy ID from `AppSettings.proxies`, `'direct'` to force direct, or `''` for auto.
  final String clientProxyId;

  bool get hasPackUpdate =>
      availablePackVersion != null && availablePackVersion!.trim().isNotEmpty && availablePackVersion != packVersion;

  String get shortFingerprint => spkiPin.isEmpty ? '' : formatShortFingerprint(spkiPin);

  Uri get baseUri => _buildNodeUri(address, port, useTls: useTls);

  Uri get wsUri {
    final base = baseUri;
    final scheme = base.scheme == 'https' ? 'wss' : 'ws';
    final path = base.path.endsWith('/') ? '${base.path}api/v1/ws' : '${base.path}/api/v1/ws';
    return base.replace(scheme: scheme, path: path);
  }

  WorkNode copyWith({
    String? id,
    String? name,
    String? address,
    int? port,
    bool? useTls,
    String? spkiPin,
    WorkSecurityTier? securityTier,
    String? vaultMode,
    String? packVersion,
    String? codexVersion,
    int? protocolVersion,
    bool? online,
    Object? latencyMs = _keep,
    Object? availablePackVersion = _keep,
    String? defaultWorkspace,
    String? defaultModelRef,
    WorkApprovalPolicy? defaultApprovalPolicy,
    WorkReasoningEffort? defaultReasoningEffort,
    WorkExecutionTier? defaultExecutionTier,
    double? budgetTurnUsd,
    double? budgetDailyUsd,
    Object? webhookOverride = _keep,
    Map<String, WorkProviderOverride>? providerOverrides,
    int? syncRevision,
    Object? lastSeenAt = _keep,
    String? clientProxyId,
  }) => WorkNode(
    id: id ?? this.id,
    name: name ?? this.name,
    address: address ?? this.address,
    port: port ?? this.port,
    useTls: useTls ?? this.useTls,
    spkiPin: spkiPin ?? this.spkiPin,
    securityTier: securityTier ?? this.securityTier,
    vaultMode: vaultMode ?? this.vaultMode,
    packVersion: packVersion ?? this.packVersion,
    codexVersion: codexVersion ?? this.codexVersion,
    protocolVersion: protocolVersion ?? this.protocolVersion,
    online: online ?? this.online,
    latencyMs: identical(latencyMs, _keep) ? this.latencyMs : latencyMs as int?,
    availablePackVersion: identical(availablePackVersion, _keep)
        ? this.availablePackVersion
        : availablePackVersion as String?,
    defaultWorkspace: defaultWorkspace ?? this.defaultWorkspace,
    defaultModelRef: defaultModelRef ?? this.defaultModelRef,
    defaultApprovalPolicy: defaultApprovalPolicy ?? this.defaultApprovalPolicy,
    defaultReasoningEffort: defaultReasoningEffort ?? this.defaultReasoningEffort,
    defaultExecutionTier: defaultExecutionTier ?? this.defaultExecutionTier,
    budgetTurnUsd: budgetTurnUsd ?? this.budgetTurnUsd,
    budgetDailyUsd: budgetDailyUsd ?? this.budgetDailyUsd,
    webhookOverride: identical(webhookOverride, _keep) ? this.webhookOverride : webhookOverride as WorkWebhookConfig?,
    providerOverrides: providerOverrides ?? this.providerOverrides,
    syncRevision: syncRevision ?? this.syncRevision,
    lastSeenAt: identical(lastSeenAt, _keep) ? this.lastSeenAt : lastSeenAt as DateTime?,
    clientProxyId: clientProxyId ?? this.clientProxyId,
  );

  factory WorkNode.fromJson(Map<String, dynamic> j) {
    final rawOverrides = asMap(j['providerOverrides'] ?? j['provider_overrides']);
    final overrides = <String, WorkProviderOverride>{
      for (final entry in rawOverrides.entries) entry.key: WorkProviderOverride.fromJson(asMap(entry.value)),
    };
    final rawWebhook = asMapOrNull(j['webhookOverride'] ?? j['webhook_override']);
    return WorkNode(
      id: asStrOrNull(j['id']),
      name: asStr(j['name'], 'Work Node'),
      address: asStr(j['address']),
      port: asInt(j['port'], 8443),
      useTls: asBool(j['useTls'] ?? j['use_tls'], true),
      spkiPin: asStr(j['spkiPin'] ?? j['spki_pin']),
      securityTier: WorkSecurityTier.fromWire(j['securityTier'] ?? j['security_tier']),
      vaultMode: asStr(j['vaultMode'] ?? j['vault_mode'], 'machine_sealed'),
      packVersion: asStr(j['packVersion'] ?? j['pack_version']),
      codexVersion: asStr(j['codexVersion'] ?? j['codex_version']),
      protocolVersion: asInt(j['protocolVersion'] ?? j['protocol_version'], 1),
      online: asBool(j['online']),
      latencyMs: asIntOrNull(j['latencyMs'] ?? j['latency_ms']),
      availablePackVersion: asStrOrNull(j['availablePackVersion'] ?? j['available_pack_version']),
      defaultWorkspace: asStr(j['defaultWorkspace'] ?? j['default_workspace']),
      defaultModelRef: asStr(j['defaultModelRef'] ?? j['default_model_ref']),
      defaultApprovalPolicy: WorkApprovalPolicy.fromWire(j['defaultApprovalPolicy'] ?? j['default_approval_policy']),
      defaultReasoningEffort: WorkReasoningEffort.fromWire(
        j['defaultReasoningEffort'] ?? j['default_reasoning_effort'],
      ),
      defaultExecutionTier: WorkExecutionTier.fromWire(j['defaultExecutionTier'] ?? j['default_execution_tier']),
      budgetTurnUsd: asDouble(j['budgetTurnUsd'] ?? j['budget_turn_usd'], 2.0),
      budgetDailyUsd: asDouble(j['budgetDailyUsd'] ?? j['budget_daily_usd'], 20.0),
      webhookOverride: rawWebhook == null ? null : WorkWebhookConfig.fromJson(rawWebhook),
      providerOverrides: overrides,
      syncRevision: asInt(j['syncRevision'] ?? j['sync_revision']),
      lastSeenAt: dateFromMsOrNull(j['lastSeenAt'] ?? j['last_seen_at']),
      clientProxyId: asStr(j['clientProxyId'] ?? j['client_proxy_id']),
    );
  }

  Map<String, dynamic> toJson({bool withSecrets = false}) => {
    'id': id,
    'name': name,
    'address': address,
    'port': port,
    'useTls': useTls,
    'spkiPin': spkiPin,
    'securityTier': securityTier.wire,
    'vaultMode': vaultMode,
    'packVersion': packVersion,
    'codexVersion': codexVersion,
    'protocolVersion': protocolVersion,
    'online': online,
    'latencyMs': latencyMs,
    'availablePackVersion': availablePackVersion,
    'defaultWorkspace': defaultWorkspace,
    'defaultModelRef': defaultModelRef,
    'defaultApprovalPolicy': defaultApprovalPolicy.wire,
    'defaultReasoningEffort': defaultReasoningEffort.wire,
    'defaultExecutionTier': defaultExecutionTier.wire,
    'budgetTurnUsd': budgetTurnUsd,
    'budgetDailyUsd': budgetDailyUsd,
    'webhookOverride': webhookOverride?.toJson(withSecrets: withSecrets),
    'providerOverrides': {for (final entry in providerOverrides.entries) entry.key: entry.value.toJson()},
    'syncRevision': syncRevision,
    'lastSeenAt': lastSeenAt?.millisecondsSinceEpoch,
    'clientProxyId': clientProxyId,
  };
}

/// Per-node sensitive credentials persisted exclusively in `mewhub.work.secrets.v1`.
class WorkNodeSecrets {
  const WorkNodeSecrets({
    this.accessSecret = '',
    this.deviceId = '',
    this.deviceEd25519PrivB64 = '',
    this.deviceEd25519PubB64 = '',
    this.deviceX25519PrivB64 = '',
    this.deviceX25519PubB64 = '',
    this.nodeX25519PubB64 = '',
    this.accessToken = '',
    this.spkiPin = '',
  });

  final String accessSecret;
  final String deviceId;
  final String deviceEd25519PrivB64;
  final String deviceEd25519PubB64;
  final String deviceX25519PrivB64;
  final String deviceX25519PubB64;
  final String nodeX25519PubB64;
  final String accessToken;
  final String spkiPin;

  bool get isEmpty =>
      accessSecret.isEmpty &&
      deviceId.isEmpty &&
      deviceEd25519PrivB64.isEmpty &&
      deviceEd25519PubB64.isEmpty &&
      deviceX25519PrivB64.isEmpty &&
      deviceX25519PubB64.isEmpty &&
      nodeX25519PubB64.isEmpty &&
      accessToken.isEmpty &&
      spkiPin.isEmpty;

  bool get isBound => deviceId.isNotEmpty && deviceEd25519PrivB64.isNotEmpty && accessToken.isNotEmpty;

  WorkNodeSecrets copyWith({
    String? accessSecret,
    String? deviceId,
    String? deviceEd25519PrivB64,
    String? deviceEd25519PubB64,
    String? deviceX25519PrivB64,
    String? deviceX25519PubB64,
    String? nodeX25519PubB64,
    String? accessToken,
    String? spkiPin,
  }) => WorkNodeSecrets(
    accessSecret: accessSecret ?? this.accessSecret,
    deviceId: deviceId ?? this.deviceId,
    deviceEd25519PrivB64: deviceEd25519PrivB64 ?? this.deviceEd25519PrivB64,
    deviceEd25519PubB64: deviceEd25519PubB64 ?? this.deviceEd25519PubB64,
    deviceX25519PrivB64: deviceX25519PrivB64 ?? this.deviceX25519PrivB64,
    deviceX25519PubB64: deviceX25519PubB64 ?? this.deviceX25519PubB64,
    nodeX25519PubB64: nodeX25519PubB64 ?? this.nodeX25519PubB64,
    accessToken: accessToken ?? this.accessToken,
    spkiPin: spkiPin ?? this.spkiPin,
  );

  factory WorkNodeSecrets.fromJson(Map<String, dynamic> j) => WorkNodeSecrets(
    accessSecret: asStr(j['accessSecret']),
    deviceId: asStr(j['deviceId']),
    deviceEd25519PrivB64: asStr(j['deviceEd25519PrivB64']),
    deviceEd25519PubB64: asStr(j['deviceEd25519PubB64']),
    deviceX25519PrivB64: asStr(j['deviceX25519PrivB64']),
    deviceX25519PubB64: asStr(j['deviceX25519PubB64']),
    nodeX25519PubB64: asStr(j['nodeX25519PubB64']),
    accessToken: asStr(j['accessToken']),
    spkiPin: asStr(j['spkiPin']),
  );

  Map<String, dynamic> toJson() => {
    'accessSecret': accessSecret,
    'deviceId': deviceId,
    'deviceEd25519PrivB64': deviceEd25519PrivB64,
    'deviceEd25519PubB64': deviceEd25519PubB64,
    'deviceX25519PrivB64': deviceX25519PrivB64,
    'deviceX25519PubB64': deviceX25519PubB64,
    'nodeX25519PubB64': nodeX25519PubB64,
    'accessToken': accessToken,
    'spkiPin': spkiPin,
  };
}

/// Persisted remote work session header.
class WorkSession {
  WorkSession({
    String? id,
    required this.nodeId,
    required this.workspacePath,
    this.workspaceName = '',
    this.gitBranch = '',
    this.title = '',
    this.state = WorkSessionState.idle,
    this.approvalPolicy = WorkApprovalPolicy.ask,
    this.reasoningEffort = WorkReasoningEffort.medium,
    this.executionTier = WorkExecutionTier.standard,
    this.modelRef = '',
    this.engineId = 'codex-appserver',
    this.lastAckedSeq = 0,
    this.unreadApprovals = 0,
    this.pinned = false,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.estimatedUsd = 0,
    this.lastPreview = '',
    this.activeAgentCount = 0,
    this.filesChanged = 0,
    this.additions = 0,
    this.deletions = 0,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.snapshotJson,
  }) : id = id ?? newId(),
       createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  final String id;
  final String nodeId;
  final String workspacePath;
  final String workspaceName;
  final String gitBranch;
  final String title;
  final WorkSessionState state;
  final WorkApprovalPolicy approvalPolicy;
  final WorkReasoningEffort reasoningEffort;
  final WorkExecutionTier executionTier;
  final String modelRef;
  final String engineId;
  final int lastAckedSeq;
  final int unreadApprovals;
  final bool pinned;
  final int totalInputTokens;
  final int totalOutputTokens;
  final double estimatedUsd;
  final String lastPreview;
  final int activeAgentCount;
  final int filesChanged;
  final int additions;
  final int deletions;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? snapshotJson;

  bool get isNoProject => workspacePath.isEmpty || workspacePath == '_none';

  WorkSession copyWith({
    String? nodeId,
    String? workspacePath,
    String? workspaceName,
    String? gitBranch,
    String? title,
    WorkSessionState? state,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    String? modelRef,
    String? engineId,
    int? lastAckedSeq,
    int? unreadApprovals,
    bool? pinned,
    int? totalInputTokens,
    int? totalOutputTokens,
    double? estimatedUsd,
    String? lastPreview,
    int? activeAgentCount,
    int? filesChanged,
    int? additions,
    int? deletions,
    DateTime? createdAt,
    DateTime? updatedAt,
    Object? snapshotJson = _keep,
  }) => WorkSession(
    id: id,
    nodeId: nodeId ?? this.nodeId,
    workspacePath: workspacePath ?? this.workspacePath,
    workspaceName: workspaceName ?? this.workspaceName,
    gitBranch: gitBranch ?? this.gitBranch,
    title: title ?? this.title,
    state: state ?? this.state,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    executionTier: executionTier ?? this.executionTier,
    modelRef: modelRef ?? this.modelRef,
    engineId: engineId ?? this.engineId,
    lastAckedSeq: lastAckedSeq ?? this.lastAckedSeq,
    unreadApprovals: unreadApprovals ?? this.unreadApprovals,
    pinned: pinned ?? this.pinned,
    totalInputTokens: totalInputTokens ?? this.totalInputTokens,
    totalOutputTokens: totalOutputTokens ?? this.totalOutputTokens,
    estimatedUsd: estimatedUsd ?? this.estimatedUsd,
    lastPreview: lastPreview ?? this.lastPreview,
    activeAgentCount: activeAgentCount ?? this.activeAgentCount,
    filesChanged: filesChanged ?? this.filesChanged,
    additions: additions ?? this.additions,
    deletions: deletions ?? this.deletions,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    snapshotJson: identical(snapshotJson, _keep) ? this.snapshotJson : snapshotJson as String?,
  );

  factory WorkSession.fromJson(Map<String, dynamic> j) => WorkSession(
    id: asStrOrNull(j['id'] ?? j['session_id']),
    nodeId: asStr(j['nodeId'] ?? j['node_id']),
    workspacePath: asStr(j['workspacePath'] ?? j['workspace_path'] ?? j['workspace_id']),
    workspaceName: asStr(j['workspaceName'] ?? j['workspace_name']),
    gitBranch: asStr(j['gitBranch'] ?? j['git_branch']),
    title: asStr(j['title']),
    state: WorkSessionState.fromWire(j['state'] ?? j['status']),
    approvalPolicy: WorkApprovalPolicy.fromWire(j['approvalPolicy'] ?? j['approval_policy']),
    reasoningEffort: WorkReasoningEffort.fromWire(j['reasoningEffort'] ?? j['reasoning_effort']),
    executionTier: WorkExecutionTier.fromWire(j['executionTier'] ?? j['execution_tier']),
    modelRef: asStr(j['modelRef'] ?? j['model_ref'] ?? j['model_id']),
    engineId: asStr(j['engineId'] ?? j['engine_id'], 'codex-appserver'),
    lastAckedSeq: asInt(j['lastAckedSeq'] ?? j['last_acked_seq'] ?? j['last_seq']),
    unreadApprovals: asInt(j['unreadApprovals'] ?? j['unread_approvals']),
    pinned: asBool(j['pinned']),
    totalInputTokens: asInt(j['totalInputTokens'] ?? j['total_input_tokens']),
    totalOutputTokens: asInt(j['totalOutputTokens'] ?? j['total_output_tokens']),
    estimatedUsd: asDouble(j['estimatedUsd'] ?? j['estimated_usd']),
    lastPreview: asStr(j['lastPreview'] ?? j['last_preview']),
    activeAgentCount: asInt(j['activeAgentCount'] ?? j['active_agent_count']),
    filesChanged: asInt(j['filesChanged'] ?? j['files_changed']),
    additions: asInt(j['additions']),
    deletions: asInt(j['deletions']),
    createdAt: dateFromMs(j['createdAt'] ?? j['created_at']),
    updatedAt: dateFromMs(j['updatedAt'] ?? j['updated_at']),
    snapshotJson: asStrOrNull(j['snapshotJson'] ?? j['snapshot_json']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'nodeId': nodeId,
    'workspacePath': workspacePath,
    'workspaceName': workspaceName,
    'gitBranch': gitBranch,
    'title': title,
    'state': state.wire,
    'approvalPolicy': approvalPolicy.wire,
    'reasoningEffort': reasoningEffort.wire,
    'executionTier': executionTier.wire,
    'modelRef': modelRef,
    'engineId': engineId,
    'lastAckedSeq': lastAckedSeq,
    'unreadApprovals': unreadApprovals,
    'pinned': pinned,
    'totalInputTokens': totalInputTokens,
    'totalOutputTokens': totalOutputTokens,
    'estimatedUsd': estimatedUsd,
    'lastPreview': lastPreview,
    'activeAgentCount': activeAgentCount,
    'filesChanged': filesChanged,
    'additions': additions,
    'deletions': deletions,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'snapshotJson': snapshotJson,
  };
}

/// Authoritative event envelope from the remote daemon event ledger.
class WorkEvent {
  const WorkEvent({
    this.proto = 1,
    required this.eventId,
    this.nodeId = '',
    required this.sessionId,
    this.turnId,
    this.itemId,
    required this.seq,
    required this.tsMs,
    required this.type,
    this.payload = const {},
  });

  final int proto;
  final String eventId;
  final String nodeId;
  final String sessionId;
  final String? turnId;
  final String? itemId;
  final int seq;
  final int tsMs;
  final String type;
  final Map<String, dynamic> payload;

  DateTime get timestamp => DateTime.fromMillisecondsSinceEpoch(tsMs);

  factory WorkEvent.fromJson(Map<String, dynamic> j) => WorkEvent(
    proto: asInt(j['proto'], 1),
    eventId: asStr(j['event_id'] ?? j['eventId'], newId()),
    nodeId: asStr(j['node_id'] ?? j['nodeId']),
    sessionId: asStr(j['session_id'] ?? j['sessionId']),
    turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
    itemId: asStrOrNull(j['item_id'] ?? j['itemId']),
    seq: asInt(j['seq']),
    tsMs: asInt(j['ts_ms'] ?? j['ts'] ?? j['tsMs'], DateTime.now().millisecondsSinceEpoch),
    type: asStr(j['type']),
    payload: asMap(j['payload']),
  );

  Map<String, dynamic> toJson() => {
    'proto': proto,
    'event_id': eventId,
    'node_id': nodeId,
    'session_id': sessionId,
    if (turnId != null) 'turn_id': turnId,
    if (itemId != null) 'item_id': itemId,
    'seq': seq,
    'ts_ms': tsMs,
    'type': type,
    'payload': payload,
  };
}

/// A single step inside the Mission Plan checklist.
class WorkPlanStep {
  const WorkPlanStep({
    required this.id,
    required this.title,
    this.status = WorkPlanStepStatus.pending,
    this.detail,
    this.targetEventSeq,
  });

  final String id;
  final String title;
  final WorkPlanStepStatus status;
  final String? detail;
  final int? targetEventSeq;

  WorkPlanStep copyWith({String? title, WorkPlanStepStatus? status, String? detail, int? targetEventSeq}) =>
      WorkPlanStep(
        id: id,
        title: title ?? this.title,
        status: status ?? this.status,
        detail: detail ?? this.detail,
        targetEventSeq: targetEventSeq ?? this.targetEventSeq,
      );

  factory WorkPlanStep.fromJson(Map<String, dynamic> j) => WorkPlanStep(
    id: asStr(j['id'], newId()),
    title: asStr(j['title'] ?? j['step']),
    status: WorkPlanStepStatus.fromWire(j['status']),
    detail: asStrOrNull(j['detail']),
    targetEventSeq: asIntOrNull(j['target_event_seq'] ?? j['targetEventSeq']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'status': status.wire,
    if (detail != null) 'detail': detail,
    if (targetEventSeq != null) 'target_event_seq': targetEventSeq,
  };
}

/// Structured tool execution state reduced from `tool.*` events.
class WorkToolCall {
  const WorkToolCall({
    required this.callId,
    this.itemId,
    this.turnId,
    required this.kind,
    required this.title,
    this.argsPreview = '',
    this.args = const {},
    this.riskLevel = WorkRiskLevel.l1,
    this.output = '',
    this.stderr = '',
    this.status = 'running',
    this.exitCode,
    this.durationMs,
    this.summary,
    this.truncated = false,
    required this.startedAtMs,
    this.completedAtMs,
    this.parentCallId,
    required this.seq,
  });

  final String callId;
  final String? itemId;
  final String? turnId;

  /// One of `shell`, `file_read`, `file_edit`, `search`, `mcp`, `web_search`, `subagent`, `dynamic_tool`.
  final String kind;
  final String title;
  final String argsPreview;
  final Map<String, dynamic> args;
  final WorkRiskLevel riskLevel;
  final String output;
  final String stderr;
  final String status;
  final int? exitCode;
  final int? durationMs;
  final String? summary;
  final bool truncated;
  final int startedAtMs;
  final int? completedAtMs;
  final String? parentCallId;
  final int seq;

  bool get isRunning => status == 'running';
  bool get isError => status == 'failed' || status == 'denied' || (exitCode != null && exitCode != 0);

  /// True for consecutive read-only L0 exploration tools that collapse into [WorkExplorationGroup].
  bool get isReadOnlyExploration {
    if (riskLevel == WorkRiskLevel.l0) return true;
    final lower = kind.toLowerCase();
    return lower == 'file_read' || lower == 'read' || lower == 'search' || lower == 'list_files' || lower == 'grep';
  }

  WorkToolCall copyWith({
    String? kind,
    String? title,
    String? argsPreview,
    Map<String, dynamic>? args,
    WorkRiskLevel? riskLevel,
    String? output,
    String? stderr,
    String? status,
    int? exitCode,
    int? durationMs,
    String? summary,
    bool? truncated,
    int? completedAtMs,
  }) => WorkToolCall(
    callId: callId,
    itemId: itemId,
    turnId: turnId,
    kind: kind ?? this.kind,
    title: title ?? this.title,
    argsPreview: argsPreview ?? this.argsPreview,
    args: args ?? this.args,
    riskLevel: riskLevel ?? this.riskLevel,
    output: output ?? this.output,
    stderr: stderr ?? this.stderr,
    status: status ?? this.status,
    exitCode: exitCode ?? this.exitCode,
    durationMs: durationMs ?? this.durationMs,
    summary: summary ?? this.summary,
    truncated: truncated ?? this.truncated,
    startedAtMs: startedAtMs,
    completedAtMs: completedAtMs ?? this.completedAtMs,
    parentCallId: parentCallId,
    seq: seq,
  );
}

/// Merged group of consecutive L0 read-only exploration tool calls.
class WorkExplorationGroup {
  const WorkExplorationGroup({
    required this.id,
    this.turnId,
    required this.calls,
    required this.startedAtMs,
    this.completedAtMs,
  });

  final String id;
  final String? turnId;
  final List<WorkToolCall> calls;
  final int startedAtMs;
  final int? completedAtMs;

  bool get isRunning => calls.any((c) => c.isRunning);

  int get fileReadCount => calls.where((c) => c.kind == 'file_read' || c.kind == 'read').length;

  int get searchCount => calls.where((c) => c.kind == 'search' || c.kind == 'grep' || c.kind == 'list_files').length;

  int get totalDurationMs {
    final end = completedAtMs;
    if (end != null && end >= startedAtMs) return end - startedAtMs;
    return calls.fold<int>(0, (sum, c) => sum + (c.durationMs ?? 0));
  }
}

/// Zero-token static impact summary attached to approvals and diff updates.
class WorkBlastRadius {
  const WorkBlastRadius({
    this.touchesSensitivePaths = false,
    this.sensitivePaths = const [],
    this.addsDependencies = false,
    this.addedDependencies = const [],
    this.publicSymbolsChanged = 0,
    this.testStatus = 'unknown',
  });

  final bool touchesSensitivePaths;
  final List<String> sensitivePaths;
  final bool addsDependencies;
  final List<String> addedDependencies;
  final int publicSymbolsChanged;

  /// One of `'unknown'`, `'passing'`, `'failing'`, `'not_run'`.
  final String testStatus;

  factory WorkBlastRadius.fromJson(Map<String, dynamic> j) => WorkBlastRadius(
    touchesSensitivePaths: asBool(j['touches_sensitive_paths'] ?? j['touchesSensitivePaths']),
    sensitivePaths: asList(j['sensitive_paths'] ?? j['sensitivePaths']).map((e) => e.toString()).toList(),
    addsDependencies: asBool(j['adds_dependencies'] ?? j['addsDependencies']),
    addedDependencies: asList(j['added_dependencies'] ?? j['addedDependencies']).map((e) => e.toString()).toList(),
    publicSymbolsChanged: asInt(j['public_symbols_changed'] ?? j['publicSymbolsChanged']),
    testStatus: asStr(j['test_status'] ?? j['testStatus'], 'unknown'),
  );

  Map<String, dynamic> toJson() => {
    'touches_sensitive_paths': touchesSensitivePaths,
    'sensitive_paths': sensitivePaths,
    'adds_dependencies': addsDependencies,
    'added_dependencies': addedDependencies,
    'public_symbols_changed': publicSymbolsChanged,
    'test_status': testStatus,
  };
}

/// Interactive human-in-the-loop approval request from the remote agent.
class WorkApprovalRequest {
  const WorkApprovalRequest({
    required this.approvalId,
    required this.sessionId,
    this.turnId,
    this.callId,
    required this.kind,
    required this.riskLevel,
    this.riskReasons = const [],
    this.title = '',
    this.command = '',
    this.diffPreview = '',
    this.mcpArgs,
    this.rationale = '',
    this.scopeTags = const [],
    this.suggestedRulePrefix,
    this.allowedDecisions = const [
      WorkApprovalDecision.allowOnce,
      WorkApprovalDecision.allowSession,
      WorkApprovalDecision.deny,
      WorkApprovalDecision.denyAndSteer,
    ],
    this.blastRadius,
    this.expiresAtMs,
    this.resolved = false,
    this.decision,
    this.resolvedByDevice,
    this.resolvedNote,
    required this.seq,
  });

  final String approvalId;
  final String sessionId;
  final String? turnId;
  final String? callId;
  final String kind;
  final WorkRiskLevel riskLevel;
  final List<String> riskReasons;
  final String title;
  final String command;
  final String diffPreview;
  final Map<String, dynamic>? mcpArgs;
  final String rationale;
  final List<String> scopeTags;
  final String? suggestedRulePrefix;
  final List<WorkApprovalDecision> allowedDecisions;
  final WorkBlastRadius? blastRadius;
  final int? expiresAtMs;
  final bool resolved;
  final WorkApprovalDecision? decision;
  final String? resolvedByDevice;
  final String? resolvedNote;
  final int seq;

  bool get isPending => !resolved;
  bool get requiresSlideToApprove => riskLevel == WorkRiskLevel.l3;

  WorkApprovalRequest copyWith({
    bool? resolved,
    WorkApprovalDecision? decision,
    String? resolvedByDevice,
    String? resolvedNote,
  }) => WorkApprovalRequest(
    approvalId: approvalId,
    sessionId: sessionId,
    turnId: turnId,
    callId: callId,
    kind: kind,
    riskLevel: riskLevel,
    riskReasons: riskReasons,
    title: title,
    command: command,
    diffPreview: diffPreview,
    mcpArgs: mcpArgs,
    rationale: rationale,
    scopeTags: scopeTags,
    suggestedRulePrefix: suggestedRulePrefix,
    allowedDecisions: allowedDecisions,
    blastRadius: blastRadius,
    expiresAtMs: expiresAtMs,
    resolved: resolved ?? this.resolved,
    decision: decision ?? this.decision,
    resolvedByDevice: resolvedByDevice ?? this.resolvedByDevice,
    resolvedNote: resolvedNote ?? this.resolvedNote,
    seq: seq,
  );

  factory WorkApprovalRequest.fromJson(Map<String, dynamic> j, {required String sessionId, int seq = 0}) {
    final risk = WorkRiskLevel.fromWire(j['risk_level'] ?? j['riskLevel'], WorkRiskLevel.l1);
    final rawAllowed = asList(j['allowed_decisions'] ?? j['allowedDecisions']);
    final parsedAllowed = rawAllowed.isEmpty
        ? (risk == WorkRiskLevel.l3
              ? const [WorkApprovalDecision.allowOnce, WorkApprovalDecision.deny, WorkApprovalDecision.denyAndSteer]
              : const [
                  WorkApprovalDecision.allowOnce,
                  WorkApprovalDecision.allowSession,
                  WorkApprovalDecision.deny,
                  WorkApprovalDecision.denyAndSteer,
                ])
        : rawAllowed.map(WorkApprovalDecision.fromWire).toList();
    // Red-team invariant: L3 high-risk operations never permit rule-level auto allow.
    final safeAllowed = risk == WorkRiskLevel.l3
        ? parsedAllowed.where((d) => d != WorkApprovalDecision.allowRule).toList()
        : parsedAllowed;
    final rawBlast = asMapOrNull(j['blast_radius'] ?? j['blastRadius']);
    return WorkApprovalRequest(
      approvalId: asStr(j['approval_id'] ?? j['approvalId'], newId()),
      sessionId: asStr(j['session_id'] ?? j['sessionId'], sessionId),
      turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
      callId: asStrOrNull(j['call_id'] ?? j['callId']),
      kind: asStr(j['kind'] ?? j['action_type'], 'command'),
      riskLevel: risk,
      riskReasons: asList(j['risk_reasons'] ?? j['riskReasons']).map((e) => e.toString()).toList(),
      title: asStr(j['title']),
      command: asStr(j['command'] ?? j['command_or_diff']),
      diffPreview: asStr(j['diff_preview'] ?? j['diffPreview']),
      mcpArgs: asMapOrNull(j['mcp_args'] ?? j['mcpArgs']),
      rationale: asStr(j['rationale']),
      scopeTags: asList(j['scope_tags'] ?? j['scopeTags']).map((e) => e.toString()).toList(),
      suggestedRulePrefix: asStrOrNull(j['suggested_rule_prefix'] ?? j['suggestedRulePrefix']),
      allowedDecisions: safeAllowed,
      blastRadius: rawBlast == null ? null : WorkBlastRadius.fromJson(rawBlast),
      expiresAtMs: asIntOrNull(j['expires_at_ms'] ?? j['expires_at'] ?? j['expiresAtMs']),
      resolved: asBool(j['resolved']),
      decision: j['decision'] == null ? null : WorkApprovalDecision.fromWire(j['decision']),
      resolvedByDevice: asStrOrNull(j['resolved_by_device'] ?? j['resolvedByDevice']),
      resolvedNote: asStrOrNull(j['resolved_note'] ?? j['resolvedNote']),
      seq: seq,
    );
  }
}

/// A single unified diff hunk inside a changed file.
class WorkDiffHunk {
  const WorkDiffHunk({
    required this.id,
    required this.header,
    this.oldStart = 0,
    this.oldLines = 0,
    this.newStart = 0,
    this.newLines = 0,
    this.lines = const [],
    this.raw = '',
  });

  final String id;
  final String header;
  final int oldStart;
  final int oldLines;
  final int newStart;
  final int newLines;
  final List<String> lines;
  final String raw;

  factory WorkDiffHunk.fromJson(Map<String, dynamic> j) => WorkDiffHunk(
    id: asStr(j['id'] ?? j['index'], newId()),
    header: asStr(j['header']),
    oldStart: asInt(j['old_start'] ?? j['oldStart']),
    oldLines: asInt(j['old_lines'] ?? j['oldLines']),
    newStart: asInt(j['new_start'] ?? j['newStart']),
    newLines: asInt(j['new_lines'] ?? j['newLines']),
    lines: asList(j['lines']).map((e) => e.toString()).toList(),
    raw: asStr(j['raw']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'header': header,
    'old_start': oldStart,
    'old_lines': oldLines,
    'new_start': newStart,
    'new_lines': newLines,
    'lines': lines,
    'raw': raw,
  };
}

/// Structured file diff reported by the remote workspace or git API.
class WorkDiffFile {
  const WorkDiffFile({
    required this.path,
    this.status = 'M',
    this.oldPath,
    this.additions = 0,
    this.deletions = 0,
    this.binary = false,
    this.hunks = const [],
    this.rawDiff = '',
  });

  final String path;

  /// One of `'A'`, `'M'`, `'D'`, `'R'`.
  final String status;
  final String? oldPath;
  final int additions;
  final int deletions;
  final bool binary;
  final List<WorkDiffHunk> hunks;
  final String rawDiff;

  factory WorkDiffFile.fromJson(Map<String, dynamic> j) => WorkDiffFile(
    path: asStr(j['path']),
    status: asStr(j['status'], 'M'),
    oldPath: asStrOrNull(j['old_path'] ?? j['oldPath']),
    additions: asInt(j['additions']),
    deletions: asInt(j['deletions']),
    binary: asBool(j['binary'] ?? j['is_binary']),
    hunks: mapList(j['hunks'], WorkDiffHunk.fromJson),
    rawDiff: asStr(j['raw_diff'] ?? j['rawDiff'] ?? j['raw_patch'] ?? j['diff']),
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'status': status,
    if (oldPath != null) 'old_path': oldPath,
    'additions': additions,
    'deletions': deletions,
    'binary': binary,
    'hunks': hunks.map((h) => h.toJson()).toList(),
    'raw_diff': rawDiff,
  };
}

/// Deliverable artifact generated during a remote work session.
class WorkArtifact {
  const WorkArtifact({
    required this.artifactId,
    required this.kind,
    required this.title,
    this.mime = 'text/plain',
    this.size = 0,
    this.sha256 = '',
    this.url = '',
    this.inlinePreview = '',
  });

  final String artifactId;
  final String kind;
  final String title;
  final String mime;
  final int size;
  final String sha256;
  final String url;
  final String inlinePreview;

  factory WorkArtifact.fromJson(Map<String, dynamic> j) => WorkArtifact(
    artifactId: asStr(j['artifact_id'] ?? j['artifactId'], newId()),
    kind: asStr(j['kind'], 'markdown'),
    title: asStr(j['title'], 'Artifact'),
    mime: asStr(j['mime'], 'text/plain'),
    size: asInt(j['size']),
    sha256: asStr(j['sha256']),
    url: asStr(j['url']),
    inlinePreview: asStr(j['inline_preview'] ?? j['inlinePreview'] ?? j['content']),
  );

  Map<String, dynamic> toJson() => {
    'artifact_id': artifactId,
    'kind': kind,
    'title': title,
    'mime': mime,
    'size': size,
    'sha256': sha256,
    'url': url,
    'inline_preview': inlinePreview,
  };
}

/// Exposed local preview port reverse-proxied by the remote daemon.
class WorkPreviewPort {
  const WorkPreviewPort({
    required this.previewId,
    required this.port,
    this.label = '',
    this.frameworkHint = '',
    required this.previewUrl,
    this.open = true,
    this.openedAtMs = 0,
  });

  final String previewId;
  final int port;
  final String label;
  final String frameworkHint;
  final String previewUrl;
  final bool open;
  final int openedAtMs;

  WorkPreviewPort copyWith({bool? open, String? previewUrl, String? label}) => WorkPreviewPort(
    previewId: previewId,
    port: port,
    label: label ?? this.label,
    frameworkHint: frameworkHint,
    previewUrl: previewUrl ?? this.previewUrl,
    open: open ?? this.open,
    openedAtMs: openedAtMs,
  );

  factory WorkPreviewPort.fromJson(Map<String, dynamic> j, {int openedAtMs = 0}) => WorkPreviewPort(
    previewId: asStr(j['preview_id'] ?? j['previewId'], 'port-${asInt(j['port'])}'),
    port: asInt(j['port']),
    label: asStr(j['label']),
    frameworkHint: asStr(j['framework_hint'] ?? j['frameworkHint']),
    previewUrl: asStr(j['preview_url'] ?? j['previewUrl']),
    open: asBool(j['open'], true),
    openedAtMs: asInt(j['opened_at_ms'] ?? j['openedAtMs'], openedAtMs),
  );
}

/// Sealed timeline entry rendered in the Work Mode agent stream.
sealed class WorkTimelineEntry {
  const WorkTimelineEntry({required this.id, this.turnId, required this.seq, required this.tsMs});

  final String id;
  final String? turnId;
  final int seq;
  final int tsMs;
}

final class UserPromptEntry extends WorkTimelineEntry {
  const UserPromptEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.text,
    this.attachments = const [],
    this.queuedOffline = false,
    this.clientMsgId,
  });

  final String text;
  final List<String> attachments;
  final bool queuedOffline;
  final String? clientMsgId;
}

final class ReasoningEntry extends WorkTimelineEntry {
  const ReasoningEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    this.itemId,
    required this.text,
    this.completed = false,
    this.durationMs,
    this.reasoningEffort = '',
  });

  final String? itemId;
  final String text;
  final bool completed;
  final int? durationMs;
  final String reasoningEffort;
}

final class AssistantMessageEntry extends WorkTimelineEntry {
  const AssistantMessageEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    this.itemId,
    required this.text,
    this.completed = false,
    this.modelId,
    this.reasoningEffort = '',
  });

  final String? itemId;
  final String text;
  final bool completed;
  final String? modelId;
  final String reasoningEffort;
}

final class ExplorationGroupEntry extends WorkTimelineEntry {
  const ExplorationGroupEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.group,
  });

  final WorkExplorationGroup group;
}

final class ToolCallEntry extends WorkTimelineEntry {
  const ToolCallEntry({required super.id, super.turnId, required super.seq, required super.tsMs, required this.call});

  final WorkToolCall call;
}

final class ApprovalEntry extends WorkTimelineEntry {
  const ApprovalEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.request,
  });

  final WorkApprovalRequest request;
}

final class DiffSummaryEntry extends WorkTimelineEntry {
  const DiffSummaryEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.files,
    this.checkpointId,
    this.blastRadius,
  });

  final List<WorkDiffFile> files;
  final String? checkpointId;
  final WorkBlastRadius? blastRadius;

  int get totalAdditions => files.fold<int>(0, (sum, f) => sum + f.additions);
  int get totalDeletions => files.fold<int>(0, (sum, f) => sum + f.deletions);
}

final class ArtifactEntry extends WorkTimelineEntry {
  const ArtifactEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.artifact,
  });

  final WorkArtifact artifact;
}

final class PreviewPortEntry extends WorkTimelineEntry {
  const PreviewPortEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.preview,
  });

  final WorkPreviewPort preview;
}

final class SystemNoticeEntry extends WorkTimelineEntry {
  const SystemNoticeEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.severity,
    required this.message,
    this.code,
  });

  /// One of `'info'`, `'warning'`, `'error'`, `'fatal'`.
  final String severity;
  final String message;
  final String? code;
}

final class AgentActivityEntry extends WorkTimelineEntry {
  const AgentActivityEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.agent,
    required this.eventType,
    this.message = '',
  });

  final WorkAgentInfo agent;

  /// One of `'agent.spawned'`, `'agent.updated'`, `'agent.output'`, `'agent.completed'`, `'agent.failed'`.
  final String eventType;
  final String message;
}

/// Entry in the remote workspace file tree.
class WorkFileEntry {
  const WorkFileEntry({
    required this.path,
    required this.name,
    required this.isDir,
    this.size = 0,
    this.modifiedAtMs,
    this.gitStatus,
    this.children = const [],
  });

  final String path;
  final String name;
  final bool isDir;
  final int size;
  final int? modifiedAtMs;
  final String? gitStatus;
  final List<WorkFileEntry> children;

  factory WorkFileEntry.fromJson(Map<String, dynamic> j) => WorkFileEntry(
    path: asStr(j['path']),
    name: asStr(j['name'], asStr(j['path']).split('/').last),
    isDir: asBool(j['is_dir'] ?? j['isDir']),
    size: asInt(j['size']),
    modifiedAtMs: asIntOrNull(j['modified_at_ms'] ?? j['modifiedAtMs'] ?? j['mod_time']),
    gitStatus: asStrOrNull(j['git_status'] ?? j['gitStatus']),
    children: mapList(j['children'], WorkFileEntry.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'name': name,
    'is_dir': isDir,
    'size': size,
    if (modifiedAtMs != null) 'modified_at_ms': modifiedAtMs,
    if (gitStatus != null) 'git_status': gitStatus,
    if (children.isNotEmpty) 'children': children.map((c) => c.toJson()).toList(),
  };
}

/// Offline command queued in SQLite `work_outbox` for idempotent replay on reconnect.
class WorkOutboxItem {
  const WorkOutboxItem({
    required this.id,
    required this.sessionId,
    required this.nodeId,
    required this.clientMsgId,
    required this.kind,
    required this.payload,
    this.status = 'pending',
    this.retryCount = 0,
    this.lastError,
    required this.createdAtMs,
  });

  final String id;
  final String sessionId;
  final String nodeId;
  final String clientMsgId;
  final String kind;
  final Map<String, dynamic> payload;
  final String status;
  final int retryCount;
  final String? lastError;
  final int createdAtMs;

  WorkOutboxItem copyWith({String? status, int? retryCount, Object? lastError = _keep}) => WorkOutboxItem(
    id: id,
    sessionId: sessionId,
    nodeId: nodeId,
    clientMsgId: clientMsgId,
    kind: kind,
    payload: payload,
    status: status ?? this.status,
    retryCount: retryCount ?? this.retryCount,
    lastError: identical(lastError, _keep) ? this.lastError : lastError as String?,
    createdAtMs: createdAtMs,
  );
}

/// Remote WorkPack installation and update status.
class WorkPackStatus {
  const WorkPackStatus({
    this.currentVersion = '',
    this.previousVersion = '',
    this.codexVersion = '',
    this.channel = 'stable',
    this.packSerial = 0,
    this.protocolVersion = 1,
    this.state = 'idle',
    this.tentative = false,
    this.availableVersion = '',
    this.activeSessionsCount = 0,
    this.compatStatus = 'ok',
    this.lastError = '',
  });

  final String currentVersion;
  final String previousVersion;
  final String codexVersion;
  final String channel;
  final int packSerial;
  final int protocolVersion;
  final String state;
  final bool tentative;
  final String availableVersion;
  final int activeSessionsCount;
  final String compatStatus;
  final String lastError;

  bool get hasUpdate => availableVersion.trim().isNotEmpty && availableVersion.trim() != currentVersion.trim();

  factory WorkPackStatus.fromJson(Map<String, dynamic> j) => WorkPackStatus(
    currentVersion: asStr(j['current_version'] ?? j['currentVersion']),
    previousVersion: asStr(j['previous_version'] ?? j['previousVersion']),
    codexVersion: asStr(j['codex_version'] ?? j['codexVersion']),
    channel: asStr(j['channel'], 'stable'),
    packSerial: asInt(j['pack_serial'] ?? j['packSerial']),
    protocolVersion: asInt(j['protocol_version'] ?? j['protocolVersion'], 1),
    state: asStr(j['state'], 'idle'),
    tentative: asBool(j['tentative']),
    availableVersion: asStr(j['available_version'] ?? j['availableVersion']),
    activeSessionsCount: asInt(j['active_sessions_count'] ?? j['activeSessionsCount']),
    compatStatus: asStr(j['compat_status'] ?? j['compatStatus'], 'ok'),
    lastError: asStr(j['last_error'] ?? j['lastError']),
  );

  Map<String, dynamic> toJson() => {
    'current_version': currentVersion,
    'previous_version': previousVersion,
    'codex_version': codexVersion,
    'channel': channel,
    'pack_serial': packSerial,
    'protocol_version': protocolVersion,
    'state': state,
    'tentative': tentative,
    'available_version': availableVersion,
    'active_sessions_count': activeSessionsCount,
    'compat_status': compatStatus,
    'last_error': lastError,
  };
}

/// Real-time progress update during a remote or phone-relayed WorkPack upgrade.
class WorkUpdateProgress {
  const WorkUpdateProgress({
    this.stage = 'idle',
    this.progress = 0,
    this.message = '',
    this.version = '',
    this.error = '',
  });

  final String stage;
  final double progress;
  final String message;
  final String version;
  final String error;

  bool get isTerminal => stage == 'updated' || stage == 'rolled_back' || stage == 'failed' || stage == 'idle';

  factory WorkUpdateProgress.fromJson(Map<String, dynamic> j) => WorkUpdateProgress(
    stage: asStr(j['stage'], 'idle'),
    progress: asDouble(j['progress']).clamp(0.0, 1.0),
    message: asStr(j['message']),
    version: asStr(j['version']),
    error: asStr(j['error']),
  );
}

/// Multi-device secret sync conflict surfaced for explicit user resolution.
class WorkSyncConflict {
  const WorkSyncConflict({
    required this.entityId,
    required this.kind,
    required this.existingMask,
    required this.incomingMask,
    required this.existingDevice,
    required this.incomingDevice,
    required this.detectedAtMs,
  });

  final String entityId;
  final String kind;
  final String existingMask;
  final String incomingMask;
  final String existingDevice;
  final String incomingDevice;
  final int detectedAtMs;

  factory WorkSyncConflict.fromJson(Map<String, dynamic> j) => WorkSyncConflict(
    entityId: asStr(j['entity_id'] ?? j['entityId']),
    kind: asStr(j['kind']),
    existingMask: asStr(j['existing_mask'] ?? j['existingMask']),
    incomingMask: asStr(j['incoming_mask'] ?? j['incomingMask']),
    existingDevice: asStr(j['existing_device'] ?? j['existingDevice']),
    incomingDevice: asStr(j['incoming_device'] ?? j['incomingDevice']),
    detectedAtMs: asInt(j['detected_at'] ?? j['detectedAt'] ?? j['detectedAtMs']),
  );
}

/// Remote workspace summary returned by the daemon.
class WorkWorkspaceInfo {
  const WorkWorkspaceInfo({
    required this.id,
    required this.name,
    required this.path,
    this.gitBranch = '',
    this.isGitRepo = false,
    this.dirtyCount = 0,
  });

  final String id;
  final String name;
  final String path;
  final String gitBranch;
  final bool isGitRepo;
  final int dirtyCount;

  factory WorkWorkspaceInfo.fromJson(Map<String, dynamic> j) => WorkWorkspaceInfo(
    id: asStr(j['id'], asStr(j['path'])),
    name: asStr(j['name'], asStr(j['path']).split('/').last),
    path: asStr(j['path']),
    gitBranch: asStr(j['git_branch'] ?? j['gitBranch']),
    isGitRepo: asBool(j['is_git_repo'] ?? j['isGitRepo']),
    dirtyCount: asInt(j['dirty_count'] ?? j['dirtyCount']),
  );
}

/// Shadow Git checkpoint created automatically before/after agent turns.
class WorkCheckpoint {
  const WorkCheckpoint({
    required this.checkpointId,
    this.turnId,
    this.gitRef = '',
    this.summary = '',
    this.createdAtMs = 0,
  });

  final String checkpointId;
  final String? turnId;
  final String gitRef;
  final String summary;
  final int createdAtMs;

  factory WorkCheckpoint.fromJson(Map<String, dynamic> j) => WorkCheckpoint(
    checkpointId: asStr(j['checkpoint_id'] ?? j['checkpointId']),
    turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
    gitRef: asStr(j['git_ref'] ?? j['gitRef']),
    summary: asStr(j['summary']),
    createdAtMs: asInt(j['created_at_ms'] ?? j['createdAtMs']),
  );
}

/// Git repository summary for a remote workspace.
class WorkGitStatus {
  const WorkGitStatus({
    this.branch = '',
    this.ahead = 0,
    this.behind = 0,
    this.staged = const [],
    this.unstaged = const [],
    this.untracked = const [],
    this.checkpoints = const [],
  });

  final String branch;
  final int ahead;
  final int behind;
  final List<String> staged;
  final List<String> unstaged;
  final List<String> untracked;
  final List<WorkCheckpoint> checkpoints;

  int get totalChanges => staged.length + unstaged.length + untracked.length;

  factory WorkGitStatus.fromJson(Map<String, dynamic> j) {
    final staged = asList(j['staged']).map((e) => e.toString()).toList();
    final unstaged = asList(j['unstaged']).map((e) => e.toString()).toList();
    final untracked = asList(j['untracked']).map((e) => e.toString()).toList();
    if (staged.isEmpty && unstaged.isEmpty && untracked.isEmpty && j['files'] is List) {
      for (final raw in asList(j['files'])) {
        if (raw is! Map) continue;
        final map = asMap(raw);
        final path = asStr(map['path']);
        if (path.isEmpty) continue;
        final status = asStr(map['status']).toLowerCase();
        final indexCode = asStr(map['index_code']).trim();
        final workCode = asStr(map['work_code']).trim();
        if (status == 'untracked' || indexCode == '?' || workCode == '?') {
          untracked.add(path);
        } else {
          if (indexCode.isNotEmpty && indexCode != ' ') staged.add(path);
          if (workCode.isNotEmpty && workCode != ' ' || (indexCode.isEmpty && workCode.isEmpty)) unstaged.add(path);
        }
      }
    }
    return WorkGitStatus(
      branch: asStr(j['branch']),
      ahead: asInt(j['ahead']),
      behind: asInt(j['behind']),
      staged: staged,
      unstaged: unstaged,
      untracked: untracked,
      checkpoints: mapList(j['checkpoints'], WorkCheckpoint.fromJson),
    );
  }
}

/// Negotiated node capabilities returned by `GET /api/v1/node/capabilities`.
class WorkNodeCapabilities {
  const WorkNodeCapabilities({
    this.nodeId = '',
    this.nodeName = '',
    this.packVersion = '',
    this.codexVersion = '',
    this.protocolVersion = 1,
    this.securityTier = WorkSecurityTier.tierB,
    this.vaultMode = 'machine_sealed',
    this.engines = const ['codex-appserver'],
    this.bridgeProtocols = const ['openai', 'anthropic', 'google'],
    this.supportsMidTurnSteer = true,
    this.supportsWorktree = false,
    this.supportsPreview = true,
    this.supportsOfflineUpload = true,
    this.lowMemoryMode = false,
    this.availablePackVersion,
    this.workspaces = const [],
  });

  final String nodeId;
  final String nodeName;
  final String packVersion;
  final String codexVersion;
  final int protocolVersion;
  final WorkSecurityTier securityTier;
  final String vaultMode;
  final List<String> engines;
  final List<String> bridgeProtocols;
  final bool supportsMidTurnSteer;
  final bool supportsWorktree;
  final bool supportsPreview;
  final bool supportsOfflineUpload;
  final bool lowMemoryMode;
  final String? availablePackVersion;
  final List<WorkWorkspaceInfo> workspaces;

  factory WorkNodeCapabilities.fromJson(Map<String, dynamic> j) => WorkNodeCapabilities(
    nodeId: asStr(j['node_id'] ?? j['nodeId']),
    nodeName: asStr(j['node_name'] ?? j['nodeName']),
    packVersion: asStr(j['pack_version'] ?? j['packVersion']),
    codexVersion: asStr(j['codex_version'] ?? j['codexVersion']),
    protocolVersion: asInt(j['protocol_version'] ?? j['protocolVersion'], 1),
    securityTier: WorkSecurityTier.fromWire(j['security_tier'] ?? j['securityTier']),
    vaultMode: asStr(j['vault_mode'] ?? j['vaultMode'], 'machine_sealed'),
    engines: asList(j['engines'])
        .map((e) => e is Map ? asStr(e['id'] ?? e['name']) : e.toString())
        .where((e) => e.isNotEmpty)
        .toList(),
    bridgeProtocols: asList(j['bridge_protocols'] ?? j['bridgeProtocols']).map((e) => e.toString()).toList(),
    supportsMidTurnSteer: asBool(j['supports_mid_turn_steer'] ?? j['supportsMidTurnSteer'], true),
    supportsWorktree: asBool(j['supports_worktree'] ?? j['supportsWorktree']),
    supportsPreview: asBool(j['supports_preview'] ?? j['supportsPreview'], true),
    supportsOfflineUpload: asBool(j['supports_offline_upload'] ?? j['supportsOfflineUpload'], true),
    lowMemoryMode: asBool(j['low_memory_mode'] ?? j['lowMemoryMode']),
    availablePackVersion: asStrOrNull(j['available_pack_version'] ?? j['availablePackVersion']),
    workspaces: mapList(j['workspaces'], WorkWorkspaceInfo.fromJson),
  );
}

/// Sub-agent or primary agent execution record tracked per session.
class WorkAgentInfo {
  const WorkAgentInfo({
    required this.agentId,
    this.sessionId = '',
    this.turnId = '',
    this.parentAgentId = '',
    this.name = '',
    this.role = 'coder',
    this.status = 'idle',
    this.modelRef = '',
    this.reasoningEffort = '',
    this.taskSummary = '',
    this.currentAction = '',
    this.outputPreview = '',
    this.tokensUsed = 0,
    this.startedAtMs = 0,
    this.updatedAtMs = 0,
    this.completedAtMs,
  });

  final String agentId;
  final String sessionId;
  final String turnId;
  final String parentAgentId;
  final String name;
  final String role;
  final String status;
  final String modelRef;
  final String reasoningEffort;
  final String taskSummary;
  final String currentAction;
  final String outputPreview;
  final int tokensUsed;
  final int startedAtMs;
  final int updatedAtMs;
  final int? completedAtMs;

  bool get isActive {
    final s = status.trim().toLowerCase();
    return s == 'running' || s == 'queued' || s == 'starting' || s == 'waiting' || s == 'pending';
  }

  WorkAgentInfo copyWith({
    String? sessionId,
    String? turnId,
    String? parentAgentId,
    String? name,
    String? role,
    String? status,
    String? modelRef,
    String? reasoningEffort,
    String? taskSummary,
    String? currentAction,
    String? outputPreview,
    int? tokensUsed,
    int? startedAtMs,
    int? updatedAtMs,
    Object? completedAtMs = _keep,
  }) => WorkAgentInfo(
    agentId: agentId,
    sessionId: sessionId ?? this.sessionId,
    turnId: turnId ?? this.turnId,
    parentAgentId: parentAgentId ?? this.parentAgentId,
    name: name ?? this.name,
    role: role ?? this.role,
    status: status ?? this.status,
    modelRef: modelRef ?? this.modelRef,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    taskSummary: taskSummary ?? this.taskSummary,
    currentAction: currentAction ?? this.currentAction,
    outputPreview: outputPreview ?? this.outputPreview,
    tokensUsed: tokensUsed ?? this.tokensUsed,
    startedAtMs: startedAtMs ?? this.startedAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    completedAtMs: identical(completedAtMs, _keep) ? this.completedAtMs : completedAtMs as int?,
  );

  factory WorkAgentInfo.fromJson(Map<String, dynamic> j, {String sessionId = ''}) => WorkAgentInfo(
    agentId: asStr(j['agent_id'] ?? j['agentId'] ?? j['id']),
    sessionId: asStr(j['session_id'] ?? j['sessionId'], sessionId),
    turnId: asStr(j['turn_id'] ?? j['turnId']),
    parentAgentId: asStr(j['parent_agent_id'] ?? j['parentAgentId']),
    name: asStr(j['name'], asStr(j['role'], 'Agent')),
    role: asStr(j['role'], 'coder'),
    status: asStr(j['status'], 'running'),
    modelRef: asStr(j['model_ref'] ?? j['modelRef']),
    reasoningEffort: asStr(j['reasoning_effort'] ?? j['reasoningEffort']),
    taskSummary: asStr(j['task_summary'] ?? j['taskSummary']),
    currentAction: asStr(j['current_action'] ?? j['currentAction']),
    outputPreview: asStr(j['output_preview'] ?? j['outputPreview']),
    tokensUsed: asInt(j['tokens_used'] ?? j['tokensUsed']),
    startedAtMs: asInt(j['started_at_ms'] ?? j['startedAtMs'] ?? j['started_at']),
    updatedAtMs: asInt(j['updated_at_ms'] ?? j['updatedAtMs'] ?? j['updated_at']),
    completedAtMs: asIntOrNull(j['completed_at_ms'] ?? j['completedAtMs'] ?? j['completed_at']),
  );

  Map<String, dynamic> toJson() => {
    'agent_id': agentId,
    'session_id': sessionId,
    if (turnId.isNotEmpty) 'turn_id': turnId,
    if (parentAgentId.isNotEmpty) 'parent_agent_id': parentAgentId,
    'name': name,
    'role': role,
    'status': status,
    if (modelRef.isNotEmpty) 'model_ref': modelRef,
    if (reasoningEffort.isNotEmpty) 'reasoning_effort': reasoningEffort,
    if (taskSummary.isNotEmpty) 'task_summary': taskSummary,
    if (currentAction.isNotEmpty) 'current_action': currentAction,
    if (outputPreview.isNotEmpty) 'output_preview': outputPreview,
    'tokens_used': tokensUsed,
    'started_at': startedAtMs,
    'updated_at': updatedAtMs,
    if (completedAtMs != null) 'completed_at': completedAtMs,
  };
}

/// Discovered or custom reusable skill exposed by a remote Work node.
class WorkSkillInfo {
  const WorkSkillInfo({
    required this.slug,
    required this.name,
    this.description = '',
    this.content = '',
    this.source = 'custom',
    this.enabled = true,
    this.path = '',
    this.editable = true,
  });

  final String slug;
  final String name;
  final String description;
  final String content;
  final String source;
  final bool enabled;
  final String path;
  final bool editable;

  WorkSkillInfo copyWith({
    String? name,
    String? description,
    String? content,
    String? source,
    bool? enabled,
    String? path,
    bool? editable,
  }) => WorkSkillInfo(
    slug: slug,
    name: name ?? this.name,
    description: description ?? this.description,
    content: content ?? this.content,
    source: source ?? this.source,
    enabled: enabled ?? this.enabled,
    path: path ?? this.path,
    editable: editable ?? this.editable,
  );

  factory WorkSkillInfo.fromJson(Map<String, dynamic> j) => WorkSkillInfo(
    slug: asStr(j['slug'] ?? j['id']),
    name: asStr(j['name'], asStr(j['slug'] ?? j['id'])),
    description: asStr(j['description']),
    content: asStr(j['content']),
    source: asStr(j['source'], 'custom'),
    enabled: asBool(j['enabled'], true),
    path: asStr(j['path']),
    editable: asBool(j['editable'], asStr(j['source'], 'custom') == 'custom'),
  );

  Map<String, dynamic> toJson() => {
    'slug': slug,
    'name': name,
    'description': description,
    'content': content,
    'source': source,
    'enabled': enabled,
    'path': path,
    'editable': editable,
  };
}

/// Git branch entry returned by `GET /api/v1/workspaces/{wid}/git/branches`.
class WorkGitBranch {
  const WorkGitBranch({required this.name, this.current = false, this.remote = false, this.upstream = ''});

  final String name;
  final bool current;
  final bool remote;
  final String upstream;

  factory WorkGitBranch.fromJson(Map<String, dynamic> j) => WorkGitBranch(
    name: asStr(j['name']),
    current: asBool(j['current']),
    remote: asBool(j['remote']),
    upstream: asStr(j['upstream']),
  );

  Map<String, dynamic> toJson() => {'name': name, 'current': current, 'remote': remote, 'upstream': upstream};
}

/// Result of a git commit or 1-click git sync operation.
class WorkGitCommitResult {
  const WorkGitCommitResult({this.sha = '', this.message = '', this.branch = '', this.pushed = false});

  final String sha;
  final String message;
  final String branch;
  final bool pushed;

  factory WorkGitCommitResult.fromJson(Map<String, dynamic> j) => WorkGitCommitResult(
    sha: asStr(j['sha'] ?? j['commit']),
    message: asStr(j['message']),
    branch: asStr(j['branch']),
    pushed: asBool(j['pushed']),
  );

  Map<String, dynamic> toJson() => {'sha': sha, 'message': message, 'branch': branch, 'pushed': pushed};
}

/// Created or fetched GitHub Pull Request summary.
class WorkGitHubPrResult {
  const WorkGitHubPrResult({
    required this.number,
    this.title = '',
    this.url = '',
    this.state = 'open',
    this.head = '',
    this.base = '',
  });

  final int number;
  final String title;
  final String url;
  final String state;
  final String head;
  final String base;

  factory WorkGitHubPrResult.fromJson(Map<String, dynamic> j) {
    final headVal = j['head'];
    final baseVal = j['base'];
    return WorkGitHubPrResult(
      number: asInt(j['number']),
      title: asStr(j['title']),
      url: asStr(j['url'] ?? j['html_url']),
      state: asStr(j['state'], 'open'),
      head: headVal is Map ? asStr(headVal['ref']) : asStr(headVal),
      base: baseVal is Map ? asStr(baseVal['ref']) : asStr(baseVal),
    );
  }

  Map<String, dynamic> toJson() => {
    'number': number,
    'title': title,
    'url': url,
    'state': state,
    'head': head,
    'base': base,
  };
}

/// Aggregate diff line and file counts for a session or workspace.
class WorkDiffSummary {
  const WorkDiffSummary({this.filesChanged = 0, this.additions = 0, this.deletions = 0});

  final int filesChanged;
  final int additions;
  final int deletions;

  bool get isEmpty => filesChanged == 0 && additions == 0 && deletions == 0;

  factory WorkDiffSummary.fromJson(Map<String, dynamic> j) => WorkDiffSummary(
    filesChanged: asInt(j['files_changed'] ?? j['filesChanged']),
    additions: asInt(j['total_additions'] ?? j['additions']),
    deletions: asInt(j['total_deletions'] ?? j['deletions']),
  );

  Map<String, dynamic> toJson() => {'files_changed': filesChanged, 'additions': additions, 'deletions': deletions};
}

/// Authenticated GitHub user profile returned by `GET /user`.
class GitHubUser {
  const GitHubUser({required this.login, this.name = '', this.avatarUrl = '', this.scopes = const []});

  final String login;
  final String name;
  final String avatarUrl;
  final List<String> scopes;

  factory GitHubUser.fromJson(Map<String, dynamic> j, {List<String> scopes = const []}) => GitHubUser(
    login: asStr(j['login']),
    name: asStr(j['name'], asStr(j['login'])),
    avatarUrl: asStr(j['avatar_url'] ?? j['avatarUrl']),
    scopes: scopes.isNotEmpty ? scopes : asList(j['scopes']).map((e) => e.toString()).toList(),
  );

  Map<String, dynamic> toJson() => {'login': login, 'name': name, 'avatar_url': avatarUrl, 'scopes': scopes};
}

/// GitHub repository summary used by the Clone / PR sheets.
class GitHubRepo {
  const GitHubRepo({
    required this.fullName,
    required this.owner,
    required this.name,
    this.description = '',
    this.defaultBranch = 'main',
    this.cloneUrl = '',
    this.htmlUrl = '',
    this.language = '',
    this.isPrivate = false,
    this.updatedAt,
  });

  final String fullName;
  final String owner;
  final String name;
  final String description;
  final String defaultBranch;
  final String cloneUrl;
  final String htmlUrl;
  final String language;
  final bool isPrivate;
  final DateTime? updatedAt;

  factory GitHubRepo.fromJson(Map<String, dynamic> j) {
    final full = asStr(j['full_name'] ?? j['fullName']);
    final ownerMap = asMapOrNull(j['owner']);
    final parsedOwner = ownerMap != null
        ? asStr(ownerMap['login'])
        : (full.contains('/') ? full.split('/').first : asStr(j['owner']));
    final parsedName = asStr(j['name'], full.contains('/') ? full.split('/').last : '');
    final rawUpdated = j['updated_at'] ?? j['updatedAt'];
    DateTime? updated;
    if (rawUpdated is String && rawUpdated.isNotEmpty) {
      updated = DateTime.tryParse(rawUpdated);
    } else if (rawUpdated != null) {
      updated = dateFromMsOrNull(rawUpdated);
    }
    return GitHubRepo(
      fullName: full.isNotEmpty ? full : '$parsedOwner/$parsedName',
      owner: parsedOwner,
      name: parsedName,
      description: asStr(j['description']),
      defaultBranch: asStr(j['default_branch'] ?? j['defaultBranch'], 'main'),
      cloneUrl: asStr(j['clone_url'] ?? j['cloneUrl']),
      htmlUrl: asStr(j['html_url'] ?? j['htmlUrl']),
      language: asStr(j['language']),
      isPrivate: asBool(j['private'] ?? j['isPrivate']),
      updatedAt: updated,
    );
  }

  Map<String, dynamic> toJson() => {
    'full_name': fullName,
    'owner': owner,
    'name': name,
    'description': description,
    'default_branch': defaultBranch,
    'clone_url': cloneUrl,
    'html_url': htmlUrl,
    'language': language,
    'private': isPrivate,
    'updated_at': updatedAt?.toIso8601String(),
  };
}

const _keep = Object();

Uri _buildNodeUri(String rawAddress, int port, {required bool useTls}) {
  final trimmed = rawAddress.trim().replaceAll(RegExp(r'/+$'), '');
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    final parsed = Uri.parse(trimmed);
    if (!parsed.hasPort && port > 0 && port != (parsed.scheme == 'https' ? 443 : 80)) {
      return parsed.replace(port: port);
    }
    return parsed;
  }
  final scheme = useTls ? 'https' : 'http';
  final host = trimmed.contains(':') && !trimmed.startsWith('[') ? '[$trimmed]' : trimmed;
  final parsed = Uri.parse('$scheme://$host');
  if (parsed.hasPort) return parsed;
  return parsed.replace(port: port);
}

final _uuidLikePattern = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

/// Returns true when [value] matches a standard hyphenated UUID string.
bool isUuidLike(String value) => _uuidLikePattern.hasMatch(value.trim());

/// Normalizes a local `ModelConfig.id` UUID or legacy `providerId/<localUuid>`
/// reference into the canonical `${provider.id}/${model.modelId}` wire format.
String canonicalWorkModelRef(AppSettings settings, String rawRef) {
  final trimmed = rawRef.trim();
  if (trimmed.isEmpty) return '';

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed) return '${provider.id}/${model.modelId}';
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return '${provider.id}/${model.modelId}';
        }
      }
    }
    if (isUuidLike(suffix)) {
      for (final provider in settings.providers) {
        for (final model in provider.models) {
          if (model.id == suffix) return '${provider.id}/${model.modelId}';
        }
      }
    }
  }

  return trimmed;
}

/// Resolves a canonical `providerId/modelId`, local UUID, or bare `modelId`
/// to the local `ModelConfig.id` for pre-selection in the model picker.
String? resolveLocalModelId(AppSettings settings, String ref) {
  final trimmed = ref.trim();
  if (trimmed.isEmpty) return null;

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed || '${provider.id}/${model.modelId}' == trimmed) {
        return model.id;
      }
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return model.id;
        }
      }
    }
  }

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.modelId == trimmed) return model.id;
    }
  }
  return null;
}

/// Formats a human-readable model label for [ref], matching local settings or
/// falling back to the non-UUID model segment after `'/'` for cross-device sessions.
String formatWorkModelLabel(AppSettings settings, String ref) {
  final trimmed = ref.trim();
  if (trimmed.isEmpty) return '';

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed || '${provider.id}/${model.modelId}' == trimmed) {
        return model.displayName;
      }
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return model.displayName;
        }
      }
    }
    if (!isUuidLike(suffix)) return suffix;
  }

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.modelId == trimmed) return model.displayName;
    }
  }
  return trimmed;
}
