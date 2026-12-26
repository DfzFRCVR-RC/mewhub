import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/data/assistant.dart';
import 'package:mewhub/data/models_misc.dart';
import 'package:mewhub/data/proxy_config.dart';
import 'package:mewhub/data/settings.dart';
import 'package:mewhub/work/work_crypto.dart';
import 'package:mewhub/work/work_models.dart';
import 'package:mewhub/work/work_sync_service.dart';
import 'package:mewhub/work/work_transport.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  group('WorkSyncService security hardening & E2EE push', () {
    test('separates Config Plane and Secret Plane, strips sensitive headers, and filters local-only proxies', () {
      final localProxy = ProxyConfig(id: 'px-local', name: 'Clash', url: 'socks5://127.0.0.1:7890');
      final lanProxy = ProxyConfig(id: 'px-lan', name: 'NAS', url: 'http://192.168.1.20:8080');
      final publicProxy = ProxyConfig(id: 'px-pub', name: 'Corp', url: 'http://proxy.corp.example:8080');

      final allowedProvider = ProviderConfig(
        id: 'p-allowed',
        kind: ProviderKind.openai,
        name: 'Allowed Gateway',
        apiKey: 'sk-key-1, sk-key-2',
        baseUrl: 'https://api.gateway.example/v1',
        proxyId: localProxy.id,
        headers: const [
          KeyValue('X-Client', 'MewHub'),
          KeyValue('Authorization', 'Bearer gateway-secret-hdr'),
          KeyValue('X-API-Key', 'xapi-secret-hdr'),
          KeyValue('Cookie', 'sid=cookie-secret'),
        ],
        models: [
          ModelConfig(
            id: 'm1',
            modelId: 'gpt-5.3-codex',
            headers: const [
              KeyValue('X-Model-Safe', 'yes'),
              KeyValue('X-Custom-Token', 'model-token-secret'),
              KeyValue('X-Gateway-Secret', 'model-secret-val'),
            ],
          ),
        ],
      );

      final blockedProvider = ProviderConfig(
        id: 'p-blocked',
        kind: ProviderKind.anthropic,
        name: 'Unselected',
        apiKey: 'sk-ant-never-sync',
        baseUrl: 'https://api.anthropic.com/v1',
        proxyId: publicProxy.id,
      );

      final allowedMcp = McpServerConfig(
        id: 'mcp-1',
        name: 'Linear',
        url: 'https://mcp.linear.example',
        headers: const {'Authorization': 'Bearer mcp-secret-123'},
        disabledTools: const {'delete_issue'},
      );

      final settings = AppSettings.initial().copyWith(
        providers: [allowedProvider, blockedProvider],
        mcpServers: [allowedMcp],
        proxies: [localProxy, lanProxy, publicProxy],
        searchServices: [SearchServiceConfig(id: 'srch-1', type: SearchServiceType.tavily, apiKey: 'tvly-secret-key')],
        webDav: const WebDavConfig(url: 'https://dav.example', password: 'webdav-never-sync-password'),
        assistants: [
          Assistant(
            id: 'a1',
            name: 'Dev',
            systemPrompt: 'Always write clean Dart.',
            headers: const [KeyValue('X-Assistant-Safe', 'ok'), KeyValue('api-key', 'assistant-secret-header')],
          ),
        ],
        currentAssistantId: 'a1',
        work: const WorkPreferences(
          syncedProvidersByNode: {
            'node-1': ['p-allowed'],
          },
          syncedMcpByNode: {
            'node-1': ['mcp-1'],
          },
          syncSearchByNode: {'node-1': true},
          syncPromptsByNode: {'node-1': true},
        ),
      );

      final node = WorkNode(id: 'node-1', name: 'VPS', address: '10.0.0.1');
      final service = WorkSyncService();
      final extraction = service.extractForNode(node: node, settings: settings, deviceId: 'dev-1');

      final configJson = jsonEncode(extraction.configPlane);
      final secretJson = jsonEncode(extraction.secretPlane);
      final entitiesJson = jsonEncode(extraction.entities.map((e) => e.toJson()).toList());

      // Zero secrets in Config Plane!
      for (final secret in [
        'sk-key-1',
        'sk-key-2',
        'gateway-secret-hdr',
        'xapi-secret-hdr',
        'cookie-secret',
        'model-token-secret',
        'model-secret-val',
        'assistant-secret-header',
        'mcp-secret-123',
        'tvly-secret-key',
        'webdav-never-sync-password',
        'sk-ant-never-sync',
      ]) {
        expect(configJson.contains(secret), isFalse, reason: '$secret leaked into Config Plane');
      }

      // Safe headers remain in Config Plane.
      expect(configJson.contains('X-Client'), isTrue);
      expect(configJson.contains('X-Model-Safe'), isTrue);
      expect(configJson.contains('X-Assistant-Safe'), isTrue);

      // Sensitive headers & keys are classified into Secret Plane.
      expect(secretJson.contains('gateway-secret-hdr'), isTrue);
      expect(secretJson.contains('xapi-secret-hdr'), isTrue);
      expect(secretJson.contains('model-token-secret'), isTrue);
      expect(secretJson.contains('assistant-secret-header'), isTrue);
      expect(secretJson.contains('mcp-secret-123'), isTrue);
      expect(secretJson.contains('tvly-secret-key'), isTrue);

      // Unselected provider & WebDAV password NEVER appear anywhere in synced entities.
      expect(entitiesJson.contains('sk-ant-never-sync'), isFalse);
      expect(entitiesJson.contains('webdav-never-sync-password'), isFalse);

      // Local-only proxies are detected and omitted from uploaded upstream_proxy.
      expect(extraction.localOnlyProxies['px-local'], 'local_only');
      expect(extraction.localOnlyProxies['px-lan'], 'local_only');
      expect(extraction.localOnlyProxies.containsKey('px-pub'), isFalse);
      expect(entitiesJson.contains('127.0.0.1:7890'), isFalse);
      expect(isLocalOnlyProxy('http://localhost:8080'), isTrue);
      expect(isLocalOnlyProxy('http://10.1.2.3:8080'), isTrue);
      expect(isLocalOnlyProxy('http://172.16.0.1:8080'), isTrue);
      expect(isLocalOnlyProxy('http://192.168.0.1:8080'), isTrue);
      expect(isLocalOnlyProxy('socks5://[::1]:1080'), isTrue);
      expect(isLocalOnlyProxy('http://proxy.corp.example:8080'), isFalse);
    });

    test('syncNode pushes E2EE snapshot, incremental delta with tombstones, and revokeProviderGlobally', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final devKeys = await generateDeviceKeys(deviceId: 'dev-sync');
        final nodeKeys = await generateDeviceKeys(deviceId: 'node-sync');

        final receivedCalls = <({String path, Map<String, dynamic> body})>[];
        var revision = 0;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final bodyStr = await utf8.decodeStream(req);
          final bodyMap = bodyStr.isEmpty ? <String, dynamic>{} : jsonDecode(bodyStr) as Map<String, dynamic>;
          receivedCalls.add((path: req.uri.path, body: bodyMap));

          if (req.uri.path == '/api/v1/sync/snapshot' || req.uri.path == '/api/v1/sync/delta') {
            revision++;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'ok': true, 'revision': revision, 'conflicts': <Object>[]}));
          } else if (req.uri.path == '/api/v1/sync/revoke') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'ok': true}));
          } else {
            req.response.statusCode = 404;
          }
          await req.response.close();
        });

        final node = WorkNode(id: 'node-1', name: 'Test', address: '127.0.0.1', port: server.port, useTls: false);
        final secrets = WorkNodeSecrets(
          deviceId: devKeys.deviceId,
          deviceEd25519PrivB64: devKeys.ed25519PrivB64,
          deviceEd25519PubB64: devKeys.ed25519PubB64,
          deviceX25519PrivB64: devKeys.x25519PrivB64,
          nodeX25519PubB64: nodeKeys.x25519PubB64,
          accessToken: 'mhb_test',
        );
        final transport = WorkTransportClient(node: node, secrets: secrets, direct: true);
        addTearDown(transport.close);

        final provider = ProviderConfig(
          id: 'p-1',
          kind: ProviderKind.openai,
          name: 'OpenAI',
          apiKey: 'sk-v1',
          baseUrl: 'https://api.openai.com/v1',
        );
        var settings = AppSettings.initial().copyWith(
          providers: [provider],
          work: const WorkPreferences(
            syncedProvidersByNode: {
              'node-1': ['p-1'],
            },
          ),
        );

        final service = WorkSyncService();
        // 1. First sync sends snapshot.
        final r1 = await service.syncNode(node: node, secrets: secrets, settings: settings, transport: transport);
        expect(r1.isDelta, isFalse);
        expect(r1.revision, 1);
        expect(receivedCalls.last.path, '/api/v1/sync/snapshot');

        // Decrypt envelope on "node" side to prove E2EE correctness.
        final env1 = WorkEnvelopeV1.fromJson(receivedCalls.last.body);
        final plain1 = jsonDecode(
          utf8.decode(await openEnvelope(env1, nodeKeys.x25519PrivB64, devKeys.ed25519PubB64)),
        ) as Map<String, dynamic>;
        expect((plain1['entities'] as List).length, 1);

        // 2. Unchanged settings -> no network call.
        final rNoop = await service.syncNode(node: node, secrets: secrets, settings: settings, transport: transport);
        expect(rNoop.pushedEntityCount, 0);
        expect(receivedCalls.length, 1);

        // 3. Updating API key sends incremental delta with base_hash.
        settings = settings.copyWith(providers: [provider.copyWith(apiKey: 'sk-v2')]);
        final r2 = await service.syncNode(node: node, secrets: secrets, settings: settings, transport: transport);
        expect(r2.isDelta, isTrue);
        expect(r2.revision, 2);
        expect(receivedCalls.last.path, '/api/v1/sync/delta');

        // 4. Global revocation calls /api/v1/sync/revoke.
        final revokeMap = await service.revokeProviderGlobally(
          providerId: 'p-1',
          nodes: [node],
          settings: settings,
          secretsLookup: (_) async => secrets,
          transportForNode: (_, _) => transport,
        );
        expect(revokeMap['node-1'], isNull);
        expect(receivedCalls.last.path, '/api/v1/sync/revoke');
        expect(receivedCalls.last.body['entity_ids'], ['provider:p-1']);
      }, _DirectHttpOverrides());
    });
  });
}
