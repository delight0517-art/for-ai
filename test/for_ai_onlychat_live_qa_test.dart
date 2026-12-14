import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'fetchStatus falls back to /api/forai-feedback/status when /api/forai-feedback returns 404',
    () async {
      final client = MockClient((request) async {
        if (request.url.path == '/api/forai-feedback') {
          return http.Response('Not Found', 404);
        }
        if (request.url.path == '/api/forai-feedback/status') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'runningCount': 2,
              'pendingCount': 7,
              'directRunner': {
                'enabled': true,
                'maxConcurrency': 3,
                'runningCount': 2,
              },
            }),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: client,
        overrideEndpoint: 'http://127.0.0.1:8899',
      );

      final status = await bridge.fetchStatus();
      expect(status.reachable, isTrue);
      expect(status.enabled, isTrue);
      expect(status.pendingCount, 7);
      expect(status.maxSlots, 3);
      expect(status.availableSlots, 1);
      expect(status.error, isNull);
    },
  );

  test(
    'live Mac OnlyChat daemon (port 8899) QA/E2E discovery, status, account-chain, and ingest verification',
    () async {
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      try {
        final bridge = ForAiOnlyChatBridge();
        final endpoint = await bridge.discoverEndpoint(isMacOverride: true);
        if (endpoint == null) {
          markTestSkipped('Local OnlyChat daemon (8899) is not running');
          return;
        }

        expect(endpoint.port, 8899);
        expect(endpoint.url, 'http://127.0.0.1:8899');

        // 1. Live fetchStatus via /api/forai-feedback/status fallback
        final status = await bridge.fetchStatus();
        expect(status.reachable, isTrue);
        expect(status.error, isNull);
        expect(status.pendingCount, greaterThanOrEqualTo(0));
        expect(status.maxSlots, isNotNull);
        expect(status.maxSlots!, greaterThan(0));

        // 2. Live account-chain resolution via /api/status fallback
        final chainPayload = await bridge.fetchAccountChainPayload(
          onlyChatEndpoint: endpoint,
        );
        expect(chainPayload, isNotNull);
        expect(chainPayload!['accounts'], isA<List>());
        expect((chainPayload['accounts'] as List), isNotEmpty);

        final resolution = await bridge.resolveAccountChainRoute(
          onlyChatEndpoint: endpoint,
        );
        expect(resolution.hasChainData, isTrue);

        // 3. Zero-side-effect live ingest schema check (empty items array)
        final rawClient = HttpClient();
        try {
          final ingestReq = await rawClient.postUrl(
            Uri.parse('http://127.0.0.1:8899/api/forai-feedback/ingest'),
          );
          ingestReq.headers.contentType = ContentType.json;
          ingestReq.write(jsonEncode({'items': []}));
          final ingestRes = await ingestReq.close();
          final ingestBody = await utf8.decodeStream(ingestRes);
          expect(ingestRes.statusCode, 200);
          final ingestJson = jsonDecode(ingestBody) as Map<String, dynamic>;
          expect(ingestJson['ok'], isTrue);
          expect(ingestJson['added'], 0);

          // 4. Paired feedback endpoint enforces Bearer auth
          final authReq = await rawClient.getUrl(
            Uri.parse('http://127.0.0.1:8899/api/integrations/for-ai/feedback'),
          );
          final authRes = await authReq.close();
          await authRes.drain<void>();
          expect(authRes.statusCode, 401);
        } finally {
          rawClient.close(force: true);
        }
      } finally {
        HttpOverrides.global = previousOverrides;
      }
    },
  );
}
