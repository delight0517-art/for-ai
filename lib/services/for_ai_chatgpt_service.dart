import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:jose/jose.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

const _sessionKey = 'for_ai_chatgpt_session_v1';
const _hostIdKey = 'for_ai_chatgpt_host_id_v1';
const _usageCountKey = 'for_ai_chatgpt_usage_count_v1';
const _usageLastAtKey = 'for_ai_chatgpt_usage_last_at_v1';
const _requiredScope = 'chatgpt.tokens.use.direct';
const _resource = 'https://api.openai.com/v1';
const _authorizeEndpoint = 'https://auth.openai.com/api/accounts/authorize';
const _tokenEndpoint = 'https://auth.openai.com/api/accounts/oauth/token';

/// Uses the user's ChatGPT plan directly. Notes and OAuth credentials stay local.
class ForAiChatGptService {
  const ForAiChatGptService();

  static const _storage = FlutterSecureStorage();
  static final _http = http.Client();

  Future<bool> isConnected() async {
    try {
      final session = await _readSession();
      return session != null && session.scopes.contains(_requiredScope);
    } catch (_) {
      return false;
    }
  }

  Future<String?> accountEmail() async => (await _readSession())?.email;

  Future<Map<String, Object?>> localUsage() async {
    final prefs = await SharedPreferences.getInstance();
    return <String, Object?>{
      'count': prefs.getInt(_usageCountKey) ?? 0,
      'lastAt': prefs.getString(_usageLastAtKey),
    };
  }

  Future<void> signIn() async {
    if (kIsWeb) {
      throw UnsupportedError('ChatGPT 플랜 연결은 이 기기에 설치된 앱에서 진행해 주세요.');
    }
    final oldSession = await _readSession();
    final discovery = await _discovery();
    final state = _randomUrlSafe(32);
    final nonce = _randomUrlSafe(32);
    final verifier = _randomUrlSafe(64);
    final challenge = _base64Url(sha256.convert(utf8.encode(verifier)).bytes);
    final hostId = await _getHostId();
    final clientId = oldSession?.clientId ?? 'dynamic_agent_client';
    final callbackServer = await _LoopbackCallbackServer.start();
    final authUri = Uri.parse(_authorizeEndpoint).replace(
      queryParameters: <String, String>{
        'client_id': clientId,
        if (oldSession == null) 'agent_name_hint': 'For AI',
        'ext_agent_host_id': hostId,
        'response_type': 'code',
        'redirect_uri': callbackServer.redirectUri.toString(),
        'scope':
            'openid profile email offline_access resource.invoke chatgpt.tokens.use.direct',
        'resource': _resource,
        if (oldSession != null) 'id_token_hint': oldSession.idToken,
        if (oldSession != null) 'login_hint': oldSession.email,
        if (oldSession != null && !oldSession.scopes.contains(_requiredScope))
          'prompt': 'consent',
        'state': state,
        'nonce': nonce,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
      },
    );

    try {
      if (!await launchUrl(authUri, mode: LaunchMode.externalApplication)) {
        throw StateError('기본 브라우저를 열지 못했어요.');
      }
      final callback = await callbackServer.callback.timeout(
        const Duration(minutes: 5),
        onTimeout: () => throw TimeoutException('로그인 시간이 초과됐어요. 다시 시도해 주세요.'),
      );
      if (callback.queryParameters['state'] != state) {
        throw StateError('로그인 응답을 확인할 수 없어요. 다시 시도해 주세요.');
      }
      final oauthError = callback.queryParameters['error'];
      if (oauthError != null) {
        throw StateError(
          oauthError == 'access_denied'
              ? 'ChatGPT 플랜 사용 동의가 완료되지 않았어요.'
              : 'ChatGPT 로그인 오류: $oauthError',
        );
      }
      final code = callback.queryParameters['code'];
      final returnedClientId = callback.queryParameters['client_id'];
      if (oldSession != null &&
          returnedClientId != null &&
          returnedClientId != oldSession.clientId) {
        throw StateError('연결된 ChatGPT 앱 정보가 달라 로그인을 중단했어요.');
      }
      final issuedClientId = returnedClientId ?? oldSession?.clientId;
      if (code == null ||
          issuedClientId == null ||
          (oldSession == null && issuedClientId == 'dynamic_agent_client')) {
        throw StateError('OpenAI에서 연결 정보를 받지 못했어요. 다시 시도해 주세요.');
      }
      final tokens = await _tokenRequest(<String, String>{
        'grant_type': 'authorization_code',
        'client_id': issuedClientId,
        'code': code,
        'code_verifier': verifier,
        'redirect_uri': callbackServer.redirectUri.toString(),
        'resource': _resource,
      });
      final idToken = tokens['id_token']?.toString();
      if (idToken == null || idToken.isEmpty) {
        throw StateError('OpenAI 계정 확인 정보를 받지 못했어요.');
      }
      final identity = await _verifyIdentity(
        idToken,
        clientId: issuedClientId,
        nonce: nonce,
        discovery: discovery,
      );
      if (oldSession != null && oldSession.subject != identity.subject) {
        throw StateError('기존에 연결한 ChatGPT 계정과 달라 연결을 중단했어요.');
      }
      final scopes = (tokens['scope']?.toString() ?? '')
          .split(RegExp(r'\s+'))
          .where((scope) => scope.isNotEmpty)
          .toList();
      final session = _ChatGptSession(
        clientId: issuedClientId,
        subject: identity.subject,
        email: identity.email,
        name: identity.name,
        idToken: idToken,
        accessToken: tokens['access_token']?.toString() ?? '',
        refreshToken: tokens['refresh_token']?.toString() ?? '',
        expiresAt: DateTime.now().add(
          Duration(seconds: (tokens['expires_in'] as num?)?.toInt() ?? 3600),
        ),
        scopes: scopes,
      );
      await _writeSession(session);
      if (!session.scopes.contains(_requiredScope) ||
          session.accessToken.isEmpty ||
          session.refreshToken.isEmpty) {
        throw StateError(
          '계정 로그인은 됐지만 ChatGPT 플랜 사용 권한이 허용되지 않았어요. 권한을 선택하고 다시 연결해 주세요.',
        );
      }
    } finally {
      await callbackServer.close();
    }
  }

  Future<void> disconnect() async {
    final session = await _readSession();
    if (session != null && session.refreshToken.isNotEmpty) {
      try {
        final discovery = await _discovery();
        final endpoint = discovery['revocation_endpoint']?.toString();
        if (endpoint != null) {
          await _http
              .post(
                Uri.parse(endpoint),
                body: <String, String>{
                  'token': session.refreshToken,
                  'token_type_hint': 'refresh_token',
                  'client_id': session.clientId,
                },
              )
              .timeout(const Duration(seconds: 8));
        }
      } catch (_) {
        // Local logout must still complete when revocation is unavailable.
      }
    }
    await _storage.delete(key: _sessionKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_usageCountKey);
    await prefs.remove(_usageLastAtKey);
  }

  Future<String> rewriteTranscript(String original) async {
    final text = original.trim();
    if (text.isEmpty) throw StateError('다듬을 음성 기록이 없어요.');
    final session = await _readSession();
    if (session == null || !session.scopes.contains(_requiredScope)) {
      throw StateError('설정에서 ChatGPT 계정을 먼저 연결해 주세요.');
    }
    var active = await _refreshIfNeeded(session);
    final model = await _availableModel(active);
    var response = await _sendRewrite(active, text, model: model);
    if (response.statusCode == 401) {
      active = await _refreshSession(active);
      final refreshedModel = await _availableModel(active);
      response = await _sendRewrite(active, text, model: refreshedModel);
    }
    final body = response.body;
    if (response.statusCode != 200) {
      throw StateError(
        'ChatGPT 요청 오류 ${response.statusCode}: ${_errorText(body)}',
      );
    }
    final data = _decodeJson(body);
    final result = data['output_text']?.toString().trim() ?? '';
    if (result.isEmpty) throw StateError('ChatGPT가 다듬은 문장을 반환하지 않았어요.');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_usageCountKey, (prefs.getInt(_usageCountKey) ?? 0) + 1);
    await prefs.setString(_usageLastAtKey, DateTime.now().toIso8601String());
    return result;
  }

  Future<String> organizeTaskNote(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) return raw;
    final session = await _readSession();
    if (session == null || !session.scopes.contains(_requiredScope)) {
      throw StateError('ChatGPT 연결이 필요합니다.');
    }
    var active = await _refreshIfNeeded(session);
    final model = await _availableModel(active);
    final response = await _http
        .post(
          Uri.parse('$_resource/responses'),
          headers: <String, String>{
            'content-type': 'application/json',
            'authorization': 'Bearer ${active.accessToken}',
          },
          body: jsonEncode(<String, Object>{
            'model': model,
            'instructions':
                '앱 개발용 스마트 작업 노트 정리 AI입니다. 사용자가 적은 메모를 다음 규격으로 명확하게 재구성하세요:\n'
                '1. 첫 줄: "📌 앱: <앱 이름 또는 주제>"\n'
                '2. "--- ⏳ 진행해야 할 작업 (To-Do) ---" 섹션에 미완료 작업들을 "- [ ] <작업>" 형식으로 나열\n'
                '3. "--- ✅ 완료된 사항 (Completed) ---" 섹션에 이미 완료된 사항들을 "- [x] <항목>" 형식으로 나열\n'
                '4. "--- 💡 핵심 메모 및 아이디어 ---" 섹션에 기타 참고 아이디어를 "• <내용>" 형식으로 정리\n'
                '다른 부가 설명 없이 정돈된 마크다운 텍스트만 출력하세요.',
            'input': text,
            'store': false,
          }),
        )
        .timeout(const Duration(seconds: 60));
    final body = response.body;
    if (response.statusCode != 200) {
      throw StateError('ChatGPT 오류: ${_errorText(body)}');
    }
    final data = _decodeJson(body);
    return data['output_text']?.toString().trim() ?? raw;
  }

  Future<String> _availableModel(_ChatGptSession session) async {
    final response = await _http
        .get(
          Uri.parse('$_resource/models'),
          headers: <String, String>{
            'authorization': 'Bearer ${session.accessToken}',
          },
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw StateError('이 ChatGPT 계정의 모델을 불러오지 못했어요.');
    }
    final models = _decodeJson(response.body)['models'] as List? ?? const [];
    for (final item in models.whereType<Map>()) {
      if (item['visibility'] == 'list' && item['slug'] is String) {
        return item['slug'] as String;
      }
    }
    throw StateError('이 ChatGPT 계정에서 사용할 수 있는 모델이 없어요.');
  }

  Future<http.Response> _sendRewrite(
    _ChatGptSession session,
    String original, {
    required String model,
  }) => _http
      .post(
        Uri.parse('$_resource/responses'),
        headers: <String, String>{
          'content-type': 'application/json',
          'authorization': 'Bearer ${session.accessToken}',
        },
        body: jsonEncode(<String, Object>{
          'model': model,
          'instructions':
              '한국어 음성 메모 교정자입니다. 원문의 뜻과 말투를 유지하면서 명백한 음성 인식 오타, 띄어쓰기, 문장부호만 다듬으세요. 의미를 추측해 새 내용을 보태거나 요약하지 마세요. 교정된 본문만 반환하세요.',
          'input': original,
          'store': false,
        }),
      )
      .timeout(const Duration(seconds: 60));

  Future<Map<String, dynamic>> _tokenRequest(Map<String, String> fields) async {
    final response = await _http
        .post(
          Uri.parse(_tokenEndpoint),
          headers: const <String, String>{
            'content-type': 'application/x-www-form-urlencoded',
          },
          body: fields,
        )
        .timeout(const Duration(seconds: 30));
    final body = _decodeJson(response.body);
    if (response.statusCode != 200) {
      throw StateError(
        'ChatGPT 로그인 오류 ${response.statusCode}: ${_errorText(response.body)}',
      );
    }
    return body;
  }

  Future<_ChatGptSession> _refreshIfNeeded(_ChatGptSession session) =>
      session.expiresAt.isBefore(DateTime.now().add(const Duration(minutes: 2)))
      ? _refreshSession(session)
      : Future<_ChatGptSession>.value(session);

  Future<_ChatGptSession> _refreshSession(_ChatGptSession session) async {
    final tokens = await _tokenRequest(<String, String>{
      'grant_type': 'refresh_token',
      'client_id': session.clientId,
      'refresh_token': session.refreshToken,
      'resource': _resource,
    });
    final refreshed = session.copyWith(
      accessToken: tokens['access_token']?.toString() ?? session.accessToken,
      refreshToken: tokens['refresh_token']?.toString() ?? session.refreshToken,
      expiresAt: DateTime.now().add(
        Duration(seconds: (tokens['expires_in'] as num?)?.toInt() ?? 3600),
      ),
      scopes: (tokens['scope']?.toString() ?? session.scopes.join(' '))
          .split(RegExp(r'\s+'))
          .where((scope) => scope.isNotEmpty)
          .toList(),
    );
    await _writeSession(refreshed);
    return refreshed;
  }

  Future<_Identity> _verifyIdentity(
    String idToken, {
    required String clientId,
    required String nonce,
    required Map<String, dynamic> discovery,
  }) async {
    final parts = idToken.split('.');
    if (parts.length != 3) throw StateError('계정 확인 토큰 형식이 올바르지 않아요.');
    final header = _decodeJson(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
    );
    if (header['alg'] != 'RS256' || header['kid'] is! String) {
      throw StateError('지원하지 않는 ChatGPT 계정 토큰이에요.');
    }
    final keysResponse = await _http
        .get(Uri.parse(discovery['jwks_uri'] as String))
        .timeout(const Duration(seconds: 20));
    if (keysResponse.statusCode != 200) throw StateError('계정 서명 키를 확인하지 못했어요.');
    final keyRows = _decodeJson(keysResponse.body)['keys'] as List? ?? const [];
    final match = keyRows.whereType<Map>().firstWhere(
      (key) => key['kid'] == header['kid'] && key['kty'] == 'RSA',
      orElse: () => const <String, Object?>{},
    );
    if (match.isEmpty) throw StateError('계정 서명 키를 찾지 못했어요.');
    final keyStore = JsonWebKeyStore()
      ..addKey(JsonWebKey.fromJson(Map<String, dynamic>.from(match)));
    final token = await JsonWebToken.decodeAndVerify(
      idToken,
      keyStore,
      allowedArguments: const <String>['RS256'],
    );
    final claims = token.claims;
    final audience = claims['aud'];
    final audiences = audience is String
        ? <String>[audience]
        : audience as List?;
    if (claims.issuer?.toString() != 'https://auth.openai.com' ||
        !(audiences?.contains(clientId) ?? false) ||
        claims.expiry == null ||
        claims.expiry!.isBefore(DateTime.now()) ||
        (claims.notBefore != null &&
            claims.notBefore!.isAfter(DateTime.now())) ||
        claims['nonce'] != nonce ||
        claims.subject == null ||
        claims.subject!.isEmpty) {
      throw StateError('ChatGPT 계정 확인 정보가 일치하지 않아요.');
    }
    return _Identity(
      subject: claims.subject!,
      email: claims['email']?.toString() ?? 'ChatGPT 계정',
      name: (claims['name'] ?? claims['preferred_username'])?.toString(),
    );
  }

  Future<Map<String, dynamic>> _discovery() async {
    final response = await _http
        .get(
          Uri.parse('https://auth.openai.com/.well-known/openid-configuration'),
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw StateError('OpenAI 로그인 설정을 불러오지 못했어요.');
    }
    return _decodeJson(response.body);
  }

  Future<String> _getHostId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_hostIdKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final id = 'urn:uuid:${const Uuid().v4()}';
    await prefs.setString(_hostIdKey, id);
    return id;
  }

  Future<_ChatGptSession?> _readSession() async {
    final raw = await _storage.read(key: _sessionKey);
    if (raw == null) return null;
    try {
      return _ChatGptSession.fromJson(_decodeJson(raw));
    } on Object {
      return null;
    }
  }

  Future<void> _writeSession(_ChatGptSession session) =>
      _storage.write(key: _sessionKey, value: jsonEncode(session.toJson()));

  static Map<String, dynamic> _decodeJson(String value) =>
      jsonDecode(value) as Map<String, dynamic>;

  static String _errorText(String raw) {
    try {
      final json = _decodeJson(raw);
      final error = json['error'];
      return error is Map
          ? (error['message'] ?? error['detail'] ?? error['code']).toString()
          : (json['detail'] ?? error ?? '요청 실패').toString();
    } on Object {
      return raw.length > 240 ? raw.substring(0, 240) : raw;
    }
  }

  static String _randomUrlSafe(int length) {
    final bytes = List<int>.generate(
      length,
      (_) => Random.secure().nextInt(256),
    );
    return _base64Url(bytes);
  }

  static String _base64Url(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');
}

class _Identity {
  const _Identity({required this.subject, required this.email, this.name});
  final String subject;
  final String email;
  final String? name;
}

class _ChatGptSession {
  const _ChatGptSession({
    required this.clientId,
    required this.subject,
    required this.email,
    this.name,
    required this.idToken,
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.scopes,
  });

  final String clientId, subject, email, idToken, accessToken, refreshToken;
  final String? name;
  final DateTime expiresAt;
  final List<String> scopes;

  _ChatGptSession copyWith({
    String? accessToken,
    String? refreshToken,
    DateTime? expiresAt,
    List<String>? scopes,
  }) => _ChatGptSession(
    clientId: clientId,
    subject: subject,
    email: email,
    name: name,
    idToken: idToken,
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    expiresAt: expiresAt ?? this.expiresAt,
    scopes: scopes ?? this.scopes,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'clientId': clientId,
    'subject': subject,
    'email': email,
    'name': name,
    'idToken': idToken,
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.toIso8601String(),
    'scopes': scopes,
  };

  factory _ChatGptSession.fromJson(Map<String, dynamic> json) =>
      _ChatGptSession(
        clientId: json['clientId'] as String,
        subject: json['subject'] as String,
        email: json['email'] as String,
        name: json['name']?.toString(),
        idToken: json['idToken'] as String,
        accessToken: json['accessToken'] as String,
        refreshToken: json['refreshToken'] as String,
        expiresAt: DateTime.parse(json['expiresAt'] as String),
        scopes: (json['scopes'] as List).cast<String>(),
      );
}

class _LoopbackCallbackServer {
  _LoopbackCallbackServer(this._server)
    : redirectUri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: _server.port,
        path: '/auth/callback',
      );

  final HttpServer _server;
  final Completer<Uri> _result = Completer<Uri>();
  final Uri redirectUri;
  Future<Uri> get callback => _result.future;

  static Future<_LoopbackCallbackServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final instance = _LoopbackCallbackServer(server);
    unawaited(instance._listen());
    return instance;
  }

  Future<void> _listen() async {
    await for (final request in _server) {
      final uri = request.uri;
      final valid =
          request.method == 'GET' &&
          uri.path == '/auth/callback' &&
          !_result.isCompleted;
      request.response
        ..statusCode = valid ? HttpStatus.ok : HttpStatus.notFound
        ..headers.contentType = ContentType.html
        ..write(
          valid
              ? '<!doctype html><meta name="viewport" content="width=device-width"><title>MemoSky</title><p>로그인 응답을 받았어요. MemoSky 앱으로 돌아가세요.</p>'
              : '<!doctype html><title>MemoSky</title><p>잘못된 로그인 주소예요.</p>',
        );
      await request.response.close();
      if (valid) _result.complete(uri);
    }
  }

  Future<void> close() => _server.close(force: true);
}
