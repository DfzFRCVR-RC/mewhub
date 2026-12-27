import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/core/site_icon.dart';
import 'package:mewhub/data/defaults.dart';
import 'package:mewhub/data/provider_branding.dart';
import 'package:mewhub/data/settings.dart';

void main() {
  test('fresh install ships exactly one official Miaowu provider', () {
    final list = AppSettings.initial().providers;
    expect(list, hasLength(1));
    expect(list.single.name, 'Miaowu');
    expect(list.single.official, isTrue);
    expect(list.single.baseUrl, 'https://miaoapi.ciyo.kdns.fr/v1');
    expect(defaultProviders().single.id, miaowuProviderId);
  });

  test('bare provider URLs get /v1 appended automatically', () {
    expect(
      ProviderConfig(kind: ProviderKind.openai, name: 'x', baseUrl: 'https://miaoapi.ciyo.kdns.fr/').baseUrl,
      'https://miaoapi.ciyo.kdns.fr/v1',
    );
    expect(
      ProviderConfig.fromJson({'name': 'x', 'baseUrl': 'https://api.example.com'}).baseUrl,
      'https://api.example.com/v1',
    );
    expect(
      ProviderConfig.fromJson({'name': 'x', 'baseUrl': 'https://api.example.com/v1'}).baseUrl,
      'https://api.example.com/v1',
    );
    expect(
      ProviderConfig.fromJson({'name': 'x', 'baseUrl': 'https://generativelanguage.googleapis.com/v1beta'}).baseUrl,
      'https://generativelanguage.googleapis.com/v1beta',
    );
  });

  test('existing settings preserve user-added providers without injecting presets', () {
    final custom = ProviderConfig(
      id: 'custom',
      kind: ProviderKind.openai,
      name: 'My gateway',
      baseUrl: 'https://example.com/v1',
      apiKey: 'fixture-key',
      models: [ModelConfig(id: 'model', modelId: 'custom-model')],
    );
    final old = {
      'providers': [
        custom.toJson(),
        {'id': 'p-ollama', 'builtIn': true, 'name': 'Ollama (local)', 'baseUrl': 'http://localhost:11434/v1'},
      ],
      'chatModelId': 'model',
    };
    final s = AppSettings.fromJson(old);
    expect(s.providers.map((p) => p.id), ['p-miaowu', 'custom', 'p-ollama']);
    expect(s.providers.firstWhere((p) => p.id == 'custom').toJson(), custom.toJson());
    expect(s.chatModelId, 'model');
    expect(AppSettings.fromJson(s.toJson()).providers.map((p) => p.id), ['p-miaowu', 'custom', 'p-ollama']);
  });

  test('normalization preserves order and enabled state without adding providers', () {
    final a = ProviderConfig(
      id: 'a',
      name: 'A',
      kind: ProviderKind.openai,
      baseUrl: 'https://a.example/v1',
      enabled: false,
    );
    final b = ProviderConfig(
      id: 'b',
      name: 'B',
      kind: ProviderKind.openai,
      baseUrl: 'https://b.example/v1',
      enabled: true,
    );
    expect(normalizeProviders([a, b]).map((p) => p.id), ['a', 'b']);
    expect(normalizeProviders([]), isEmpty);
  });

  test('every built-in provider brand icon asset exists and custom providers get deterministic monograms', () {
    for (final entry in providerIconAssets.entries) {
      expect(File(entry.value).existsSync(), isTrue, reason: entry.key);
      if (entry.value.endsWith('.png')) {
        expect(File(entry.value).readAsBytesSync().take(4), [137, 80, 78, 71]);
      } else {
        expect(File(entry.value).readAsStringSync(), startsWith('<svg'));
      }
      expect(builtInProviderBrandStyles.containsKey(entry.key), isTrue, reason: entry.key);
    }
    expect(providerMonogram('My Gateway'), 'MG');
    expect(providerMonogram('OpenRouter'), 'OR');
    expect(providerMonogram('Ollama'), 'O');
    expect(providerMonogram('自定义供应商'), '自');
    expect(providerMonogram('   '), 'P');
    expect(customProviderBrandStyle('my-gateway'), equals(customProviderBrandStyle('my-gateway')));
  });

  test('live icon resolves declared relative URLs and never sends provider credentials', () async {
    final host = 'https://api.example.com';
    final png = File('assets/providers/deepseek.png').readAsBytesSync();
    final seen = <http.Request>[];
    final client = MockClient((req) async {
      seen.add(req);
      if (req.url.path.isEmpty) {
        return http.Response("<link href='/brand.png?x=1&amp;y=2' rel='shortcut icon'>", 200);
      }
      return http.Response.bytes(png, 200);
    });
    final icon = await loadSiteIcon(Uri.parse(host), client: client);
    expect(icon, png);
    expect(seen.last.url.toString(), '$host/brand.png?x=1&y=2');
    for (final req in seen) {
      expect(req.headers.containsKey('authorization'), isFalse);
      expect(req.headers.containsKey('x-api-key'), isFalse);
    }
    client.close();
  });

  test('invalid favicon or offline request yields the bundled fallback', () async {
    final invalid = MockClient((_) async => http.Response('<html>not an icon</html>', 200));
    expect(await loadSiteIcon(Uri.parse('https://api.example.com'), client: invalid), isNull);
    invalid.close();
    final offline = MockClient((_) async => throw const SocketException('offline'));
    expect(await loadSiteIcon(Uri.parse('https://api.example.com'), client: offline), isNull);
    offline.close();
  });
}
