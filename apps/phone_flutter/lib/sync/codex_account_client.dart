import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../providers/codex_account_store.dart';
import '../providers/connection_lifecycle.dart';
import 'data_mode.dart';

enum CodexAccountFailure {
  authentication,
  permissionDenied,
  rateLimited,
  unavailable,
  invalidResponse,
  cancelled,
}

typedef CodexSessionChanged = Future<void> Function(CodexAccountSession value);

final class CodexAccountException implements Exception {
  const CodexAccountException(
    this.failure, [
    this.details,
    this.rejectionEventId,
    this.credentialVersion,
  ]);

  final CodexAccountFailure failure;
  final String? details;
  final String? rejectionEventId;

  /// Non-secret ownership of a failed saved-session fetch, when known.
  final CredentialVersion? credentialVersion;
}

final class CodexDeviceCode {
  const CodexDeviceCode({
    required this.verificationUri,
    required this.userCode,
    required this.deviceAuthId,
    required this.pollInterval,
  });

  final Uri verificationUri;
  final String userCode;
  final String deviceAuthId;
  final Duration pollInterval;
}

final class CodexReportResult {
  const CodexReportResult({required this.session, required this.reportJson});

  final CodexAccountSession session;
  final String reportJson;
}

abstract interface class CodexHttpTransport {
  Future<CodexHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  });
}

final class CodexHttpResponse {
  const CodexHttpResponse({required this.statusCode, required this.body});

  final int statusCode;
  final String body;
}

final class IoCodexHttpTransport implements CodexHttpTransport {
  IoCodexHttpTransport({HttpClient? client})
    : _client = client ?? (HttpClient()..connectionTimeout = _timeout);

  static const _timeout = Duration(seconds: 30);
  static const _maximumResponseBytes = 1024 * 1024;

  final HttpClient _client;

  @override
  Future<CodexHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    try {
      DataModeOperation.admitTransport();
      final request = await _client.openUrl(method, uri).timeout(_timeout);
      headers.forEach(request.headers.set);
      // Ownership is rechecked after setup; a retired operation never sends.
      final response = await DataModeOperation.sendRequest(
        request,
        write: () {
          if (body != null) request.write(body);
        },
        timeout: _timeout,
      );
      final bytes = <int>[];
      await for (final chunk in response.timeout(_timeout)) {
        if (bytes.length + chunk.length > _maximumResponseBytes) {
          throw const CodexAccountException(
            CodexAccountFailure.invalidResponse,
            'Response exceeds 1 MiB.',
          );
        }
        bytes.addAll(chunk);
      }

      return CodexHttpResponse(
        statusCode: response.statusCode,
        body: utf8.decode(bytes),
      );
    } on CodexAccountException {
      rethrow;
    } on ArgumentError catch (error) {
      throw CodexAccountException(
        CodexAccountFailure.invalidResponse,
        '${_endpointLabel(uri)} · Invalid request (${error.message})',
      );
    }
  }
}

final class CodexAccountClient {
  CodexAccountClient({
    CodexHttpTransport? transport,
    Uri? issuer,
    Uri? backend,
    DateTime Function()? clock,
    Future<void> Function(Duration)? delay,
  }) : _transport = transport ?? IoCodexHttpTransport(),
       _issuer = issuer ?? Uri.parse('https://auth.openai.com'),
       // Trailing slash is required: Uri.resolve replaces the final path segment
       // when the base has no trailing slash (e.g. .../backend-api + wham/usage
       // becomes .../wham/usage and drops backend-api).
       _backend = backend ?? Uri.parse('https://chatgpt.com/backend-api/'),
       _clock = clock ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed;

  static const _clientId = 'app_EMoamEEZ73f0CkXaXp7hrann';
  static const _loginTimeout = Duration(minutes: 15);
  static const _refreshInterval = Duration(days: 8);
  static const _refreshWindow = Duration(minutes: 5);
  static const Map<String, ({String id, String name})> _additionalRateLimits = {
    'codex_bengalfox': (id: 'spark', name: 'Spark'),
  };

  final CodexHttpTransport _transport;
  final Uri _issuer;
  final Uri _backend;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _delay;

  Future<CodexDeviceCode> requestDeviceCode() async {
    final response = await _send(
      'POST',
      _issuer.resolve('/api/accounts/deviceauth/usercode'),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({'client_id': _clientId}),
    );
    _requireSuccess(response, 'Codex sign-in');
    final json = _jsonMap(response.body, 'Codex sign-in');
    final interval = switch (json['interval']) {
      final num value => _integerValue(value),
      final String value => int.tryParse(value),
      _ => null,
    };
    final deviceAuthId = _nonEmptyString(json['device_auth_id']);
    final userCode = _nonEmptyString(json['user_code'] ?? json['usercode']);
    if (deviceAuthId == null || userCode == null || interval == null) {
      throw const CodexAccountException(
        CodexAccountFailure.invalidResponse,
        'Codex sign-in · Invalid device-code response',
      );
    }

    return CodexDeviceCode(
      verificationUri: _issuer.resolve('/codex/device'),
      userCode: userCode,
      deviceAuthId: deviceAuthId,
      pollInterval: Duration(seconds: interval.clamp(1, 30)),
    );
  }

  Future<CodexAccountSession> completeDeviceLogin(
    CodexDeviceCode deviceCode, {
    required Future<void> cancelled,
  }) async {
    final startedAt = _clock().toUtc();
    while (_clock().toUtc().difference(startedAt) < _loginTimeout) {
      try {
        final response = await _send(
          'POST',
          _issuer.resolve('/api/accounts/deviceauth/token'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'device_auth_id': deviceCode.deviceAuthId,
            'user_code': deviceCode.userCode,
          }),
        );
        if (response.statusCode == HttpStatus.ok) {
          final json = _jsonMap(response.body, 'Codex sign-in');
          return _exchangeAuthorizationCode(
            authorizationCode: _requiredResponseString(
              json,
              'authorization_code',
              'Codex sign-in',
            ),
            codeVerifier: _requiredResponseString(
              json,
              'code_verifier',
              'Codex sign-in',
            ),
          );
        }
        if (response.statusCode != HttpStatus.forbidden &&
            response.statusCode != HttpStatus.notFound) {
          _requireSuccess(response, 'Codex sign-in');
        }
      } on CodexAccountException catch (error) {
        // Transient transport failures must not abort the wait loop: the user
        // may still complete browser sign-in while a poll request fails.
        if (error.failure != CodexAccountFailure.unavailable) {
          rethrow;
        }
      }
      final wasCancelled = await Future.any([
        _delay(deviceCode.pollInterval).then((_) => false),
        cancelled.then((_) => true),
      ]);
      if (wasCancelled) {
        throw const CodexAccountException(CodexAccountFailure.cancelled);
      }
    }

    throw const CodexAccountException(
      CodexAccountFailure.authentication,
      'Codex sign-in · Device code expired',
    );
  }

  Future<CodexReportResult> fetchReport(
    CodexAccountSession session, {
    CodexSessionChanged? onSessionChanged,
  }) async {
    var current = session;
    // A sent refresh settles and persists its rotation before a mode switch.
    Future<CodexAccountSession> rotate(CodexAccountSession prior) async {
      if (DataModeOperation.current != null && onSessionChanged == null) {
        throw const CodexAccountException(
          CodexAccountFailure.unavailable,
          'Codex token refresh · Account storage unavailable',
        );
      }
      return DataModeOperation.settle(
        () => _refresh(prior),
        (rotated) async {
          await onSessionChanged?.call(rotated);
        },
        // An explicit account action replaced the session; nothing is lost.
        superseded:
            (error) =>
                error is CodexAccountException &&
                error.failure == CodexAccountFailure.cancelled,
      );
    }

    if (_needsRefresh(current)) {
      current = await rotate(current);
    }

    try {
      return await _fetchReport(current);
    } on CodexAccountException catch (error) {
      if (error.failure != CodexAccountFailure.authentication) {
        rethrow;
      }
      current = await rotate(current);
      try {
        return await _fetchReport(current);
      } on CodexAccountException catch (retry) {
        // The refresh was accepted, so a repeated 401 denies usage access
        // rather than rejecting the saved session.
        if (retry.failure != CodexAccountFailure.authentication) rethrow;
        throw CodexAccountException(
          CodexAccountFailure.permissionDenied,
          retry.details,
        );
      }
    }
  }

  Future<void> revoke(CodexAccountSession session) async {
    await _send(
      'POST',
      _issuer.resolve('/oauth/revoke'),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'token': session.refreshToken,
        'token_type_hint': 'refresh_token',
        'client_id': _clientId,
      }),
    );
  }

  Future<CodexAccountSession> _exchangeAuthorizationCode({
    required String authorizationCode,
    required String codeVerifier,
  }) async {
    final response = await _send(
      'POST',
      _issuer.resolve('/oauth/token'),
      headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
      body:
          Uri(
            queryParameters: {
              'grant_type': 'authorization_code',
              'code': authorizationCode,
              'redirect_uri':
                  _issuer.resolve('/deviceauth/callback').toString(),
              'client_id': _clientId,
              'code_verifier': codeVerifier,
            },
          ).query,
    );
    _requireSuccess(response, 'Codex sign-in');
    final json = _jsonMap(response.body, 'Codex sign-in');
    final idToken = _requiredResponseString(json, 'id_token', 'Codex sign-in');

    return CodexAccountSession(
      accessToken: _requiredResponseString(
        json,
        'access_token',
        'Codex sign-in',
      ),
      refreshToken: _requiredResponseString(
        json,
        'refresh_token',
        'Codex sign-in',
      ),
      accountId: _accountId(idToken),
      refreshedAt: _clock().toUtc(),
    );
  }

  Future<CodexAccountSession> _refresh(CodexAccountSession session) async {
    final response = await _send(
      'POST',
      _issuer.resolve('/oauth/token'),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'client_id': _clientId,
        'grant_type': 'refresh_token',
        'refresh_token': session.refreshToken,
      }),
    );
    _requireRefreshSuccess(response);
    final json = _jsonMap(response.body, 'Codex token refresh');
    final accessToken = _nonEmptyString(json['access_token']);
    if (accessToken == null) {
      throw const CodexAccountException(
        CodexAccountFailure.invalidResponse,
        'Codex token refresh · Missing access token',
      );
    }
    final idToken = _nonEmptyString(json['id_token']);
    final accountId = idToken == null ? session.accountId : _accountId(idToken);
    if (accountId != session.accountId) {
      throw const CodexAccountException(
        CodexAccountFailure.authentication,
        'Codex token refresh · Account changed',
      );
    }

    return CodexAccountSession(
      accessToken: accessToken,
      refreshToken:
          _nonEmptyString(json['refresh_token']) ?? session.refreshToken,
      accountId: accountId,
      refreshedAt: _clock().toUtc(),
    );
  }

  Future<CodexReportResult> _fetchReport(CodexAccountSession session) async {
    final headers = {
      'Accept': 'application/json',
      'Authorization': 'Bearer ${session.accessToken.trim()}',
      'ChatGPT-Account-Id': session.accountId.trim(),
      'User-Agent': 'wardpulse',
    };
    final responses = await Future.wait([
      _send('GET', _backend.resolve('wham/usage'), headers: headers),
      _send('GET', _backend.resolve('wham/profiles/me'), headers: headers),
    ]);
    _requireSuccess(responses[0], 'Codex limits');
    _requireSuccess(responses[1], 'Codex activity');

    final limits = _jsonMap(responses[0].body, 'Codex limits');
    final profile = _jsonMap(responses[1].body, 'Codex activity');
    final report = {
      'generatedAt': _clock().toUtc().toIso8601String(),
      'rateLimits': _normalizeRateLimits(limits),
      'usage': {'dailyUsageBuckets': _normalizeDailyBuckets(profile)},
    };
    try {
      return CodexReportResult(
        session: session,
        reportJson: jsonEncode(report),
      );
    } on JsonUnsupportedObjectError catch (error) {
      throw CodexAccountException(
        CodexAccountFailure.invalidResponse,
        'Codex report · Unsupported value (${error.unsupportedObject.runtimeType})',
      );
    }
  }

  Map<String, dynamic> _normalizeRateLimits(Map<String, dynamic> response) {
    final rateLimit = _optionalMap(response['rate_limit']);
    final credits = _optionalMap(response['credits']);
    final main = <String, dynamic>{
      'limitId': 'codex',
      'limitName': null,
      ..._normalizeBucket('codex', rateLimit),
      'credits':
          credits == null
              ? null
              : {
                'hasCredits': credits['has_credits'] == true,
                'unlimited': credits['unlimited'] == true,
                'balance': _stringValue(credits['balance']),
              },
      'planType': _nonEmptyString(response['plan_type']),
      'rateLimitReachedType': response['rate_limit_reached_type'],
    };
    final additional = <String, Map<String, dynamic>>{};
    var rootCollision = false;
    var unknownFeatures =
        response['additional_rate_limits'] != null &&
        response['additional_rate_limits'] is! List;
    if (response['additional_rate_limits'] case final List<Object?> values) {
      for (final value in values) {
        final raw = _optionalMap(value);
        final feature = _nonEmptyString(raw?['metered_feature']);
        final known = _additionalRateLimits[feature];
        final nested = _optionalMap(raw?['rate_limit']);
        if (feature == 'codex') {
          rootCollision = true;
          _retainBucketCollision(main, _normalizeBucket('codex', nested));
          continue;
        }
        if (known == null) {
          unknownFeatures = true;
          continue;
        }
        final bucket = _normalizeBucket(feature!, nested);
        if (additional.containsKey(known.id)) {
          _retainBucketCollision(additional[known.id]!, bucket);
          continue;
        }
        additional[known.id] = {
          'limitId': known.id,
          'limitName': known.name,
          ...bucket,
        };
      }
    }
    if (additional.isEmpty && !rootCollision) {
      return {'rateLimits': main, 'unknownFeatures': unknownFeatures};
    }

    final mainWithoutCredits = Map<String, dynamic>.from(main)
      ..remove('credits');
    return {
      'rateLimits': main,
      'rateLimitsByLimitId': {'codex': mainWithoutCredits, ...additional},
      'unknownFeatures': unknownFeatures,
    };
  }

  void _retainBucketCollision(
    Map<String, dynamic> existing,
    Map<String, dynamic> bucket,
  ) {
    // Keep the first valid value per slot and retain every known constraint.
    final evidence = existing['evidence'] as Map<String, dynamic>;
    final incoming = bucket['evidence'] as Map<String, dynamic>;
    for (final slot in ['primary', 'secondary']) {
      if (bucket[slot] != null &&
          (existing[slot] == null ||
              (evidence[slot] == 'unavailable' && incoming[slot] == 'valid'))) {
        existing[slot] = bucket[slot];
        evidence[slot] = incoming[slot];
      }
    }
    evidence['collision'] = true;
    evidence['loss'] = true;
  }

  Map<String, dynamic> _normalizeBucket(String id, Map<String, dynamic>? raw) {
    final primary = _normalizeWindow(raw?['primary_window']);
    final secondary = _normalizeWindow(raw?['secondary_window']);
    String state(String key, Map<String, dynamic>? window) {
      if (raw == null || !raw.containsKey(key)) return 'omitted';
      if (raw[key] == null) return 'null';
      if (window == null) return 'malformed';
      return window['usedPercent'] == null ? 'unavailable' : 'valid';
    }

    final primaryState = state('primary_window', primary);
    final secondaryState = state('secondary_window', secondary);
    final allowed = raw?['allowed'];
    final reached = raw?['limit_reached'];
    return {
      'primary': primary,
      'secondary': secondary,
      'evidence': {
        'bucketId': id,
        'allowed': allowed is bool ? allowed : null,
        'limitReached': reached is bool ? reached : null,
        'primary': primaryState,
        'secondary': secondaryState,
        'collision': false,
        'loss':
            raw == null ||
            primaryState == 'malformed' ||
            secondaryState == 'malformed',
      },
    };
  }

  Map<String, dynamic>? _normalizeWindow(Object? value) {
    final window = _optionalMap(value);
    if (window == null) {
      return null;
    }
    final rawPercent = window['used_percent'];
    final usedPercent = switch (rawPercent) {
      final num value when value.isFinite && value >= 0 => value,
      final String value => double.tryParse(value),
      _ => null,
    };
    if (rawPercent != null &&
        (usedPercent == null || !usedPercent.isFinite || usedPercent < 0)) {
      return null;
    }
    final durationSeconds = switch (window['limit_window_seconds']) {
      final num value when value > 0 => _integerValue(value),
      final String value => int.tryParse(value),
      _ => null,
    };
    final resetsAt = switch (window['reset_at']) {
      final num value when value > 0 => _integerValue(value),
      final String value => int.tryParse(value),
      _ => null,
    };
    final resetAfterSeconds = switch (window['reset_after_seconds']) {
      final num value => _integerValue(value),
      final String value => int.tryParse(value),
      _ => null,
    };
    final resolvedReset =
        resetsAt ??
        (resetAfterSeconds == null
            ? null
            : _clock().toUtc().millisecondsSinceEpoch ~/ 1000 +
                resetAfterSeconds);
    if (durationSeconds == null || durationSeconds <= 0) {
      return null;
    }

    return {
      'usedPercent': usedPercent,
      'windowDurationMins': (durationSeconds + 59) ~/ 60,
      'resetsAt': resolvedReset,
    };
  }

  List<Map<String, dynamic>> _normalizeDailyBuckets(
    Map<String, dynamic> response,
  ) {
    final stats = _optionalMap(response['stats']);
    if (stats == null) {
      throw const CodexAccountException(
        CodexAccountFailure.invalidResponse,
        'Codex activity · Missing stats',
      );
    }
    final values = stats['daily_usage_buckets'];
    if (values == null) {
      return const [];
    }
    if (values is! List) {
      throw const CodexAccountException(
        CodexAccountFailure.invalidResponse,
        'Codex activity · Invalid daily usage',
      );
    }

    return values
        .skip(values.length > 31 ? values.length - 31 : 0)
        .map((value) {
          final bucket = _optionalMap(value);
          final startDate = _nonEmptyString(
            bucket?['start_date'] ?? bucket?['startDate'],
          );
          final tokenCount = _nonNegativeInt(bucket?['tokens']);
          if (startDate == null || tokenCount == null) {
            throw const CodexAccountException(
              CodexAccountFailure.invalidResponse,
              'Codex activity · Invalid daily usage',
            );
          }
          return {'startDate': startDate, 'tokens': tokenCount};
        })
        .toList(growable: false);
  }

  bool _needsRefresh(CodexAccountSession session) {
    final now = _clock().toUtc();
    final expiresAt = _jwtExpiration(session.accessToken);
    return now.difference(session.refreshedAt) >= _refreshInterval ||
        (expiresAt != null && !expiresAt.isAfter(now.add(_refreshWindow)));
  }

  Future<CodexHttpResponse> _send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    try {
      return await _transport.send(method, uri, headers: headers, body: body);
    } on CodexAccountException {
      rethrow;
    } on DataModeRetired {
      rethrow;
    } on IOException {
      throw CodexAccountException(
        CodexAccountFailure.unavailable,
        '${_endpointLabel(uri)} · Network error',
      );
    } on TimeoutException {
      throw CodexAccountException(
        CodexAccountFailure.unavailable,
        '${_endpointLabel(uri)} · Request timed out',
      );
    } on Object catch (error) {
      throw CodexAccountException(
        CodexAccountFailure.unavailable,
        '${_endpointLabel(uri)} · Unexpected ${error.runtimeType}',
      );
    }
  }

  void _requireSuccess(CodexHttpResponse response, String endpoint) {
    if (response.statusCode == HttpStatus.ok) {
      return;
    }
    final details =
        '$endpoint · HTTP ${response.statusCode}${_safeError(response.body)}';
    if (response.statusCode == HttpStatus.unauthorized) {
      throw CodexAccountException(CodexAccountFailure.authentication, details);
    }
    if (response.statusCode == HttpStatus.forbidden) {
      throw CodexAccountException(
        CodexAccountFailure.permissionDenied,
        details,
      );
    }
    if (response.statusCode == HttpStatus.tooManyRequests) {
      throw CodexAccountException(CodexAccountFailure.rateLimited, details);
    }
    throw CodexAccountException(CodexAccountFailure.unavailable, details);
  }

  void _requireRefreshSuccess(CodexHttpResponse response) {
    if (response.statusCode == HttpStatus.ok) {
      return;
    }
    final code = _safeErrorCode(response.body);
    final details =
        'Codex token refresh · HTTP ${response.statusCode}${code == null ? '' : ' · $code'}';
    if (response.statusCode == HttpStatus.unauthorized ||
        _permanentRefreshErrors.contains(code)) {
      throw CodexAccountException(CodexAccountFailure.authentication, details);
    }
    if (response.statusCode == HttpStatus.forbidden) {
      throw CodexAccountException(
        CodexAccountFailure.permissionDenied,
        details,
      );
    }
    if (response.statusCode == HttpStatus.tooManyRequests) {
      throw CodexAccountException(CodexAccountFailure.rateLimited, details);
    }
    throw CodexAccountException(CodexAccountFailure.unavailable, details);
  }
}

Map<String, dynamic> _jsonMap(String source, String endpoint) {
  final Object? value;
  try {
    value = jsonDecode(source);
  } on FormatException {
    throw CodexAccountException(
      CodexAccountFailure.invalidResponse,
      '$endpoint · Invalid JSON',
    );
  }
  if (value is! Map<String, dynamic>) {
    throw CodexAccountException(
      CodexAccountFailure.invalidResponse,
      '$endpoint · Expected an object',
    );
  }
  return value;
}

Map<String, dynamic>? _optionalMap(Object? value) {
  return value is Map<String, dynamic> ? value : null;
}

String _requiredResponseString(
  Map<String, dynamic> json,
  String key,
  String endpoint,
) {
  final value = _nonEmptyString(json[key]);
  if (value == null) {
    throw CodexAccountException(
      CodexAccountFailure.invalidResponse,
      '$endpoint · Missing $key',
    );
  }
  return value;
}

String? _nonEmptyString(Object? value) {
  return value is String && value.trim().isNotEmpty ? value : null;
}

String? _stringValue(Object? value) {
  return switch (value) {
    final String value when value.isNotEmpty => value,
    final num value => value.toString(),
    _ => null,
  };
}

String _accountId(String idToken) {
  final payload = _jwtPayload(idToken);
  final claims = _optionalMap(payload['https://api.openai.com/auth']);
  final accountId = _nonEmptyString(claims?['chatgpt_account_id']);
  if (accountId == null) {
    throw const CodexAccountException(
      CodexAccountFailure.invalidResponse,
      'Codex sign-in · Missing account identity',
    );
  }
  return accountId;
}

DateTime? _jwtExpiration(String token) {
  try {
    final value = _jwtPayload(token)['exp'];
    final seconds = value is num ? _integerValue(value) : null;
    if (seconds == null) {
      return null;
    }
    final milliseconds = seconds * 1000;
    // DateTime only accepts about ±8.64e15 ms; reject absurd JWT exp values.
    if (milliseconds.abs() > 8640000000000000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
  } on CodexAccountException {
    return null;
  } on ArgumentError {
    return null;
  }
}

Map<String, dynamic> _jwtPayload(String token) {
  final parts = token.split('.');
  if (parts.length != 3) {
    throw const CodexAccountException(
      CodexAccountFailure.invalidResponse,
      'Codex sign-in · Invalid token',
    );
  }
  try {
    final json = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (json is Map<String, dynamic>) {
      return json;
    }
  } on FormatException {
    // Converted to a stable response error below.
  }
  throw const CodexAccountException(
    CodexAccountFailure.invalidResponse,
    'Codex sign-in · Invalid token',
  );
}

String _endpointLabel(Uri uri) {
  if (uri.path.endsWith('/usage')) {
    return 'Codex limits';
  }
  if (uri.path.endsWith('/profiles/me')) {
    return 'Codex activity';
  }
  return 'Codex sign-in';
}

String _safeError(String source) {
  final code = _safeErrorCode(source);
  return code == null ? '' : ' · $code';
}

String? _safeErrorCode(String source) {
  try {
    final json = jsonDecode(source);
    final error = json is Map<String, dynamic> ? json['error'] : null;
    final code = switch (error) {
      final Map<String, dynamic> value =>
        _safeToken(value['code']) ?? _safeToken(value['type']),
      final String value => _nonEmptyString(value),
      _ => null,
    };
    return _safeToken(code);
  } on FormatException {
    return null;
  }
}

String? _safeToken(Object? value) {
  return value is String &&
          value.isNotEmpty &&
          value.length <= 80 &&
          _safeTokenPattern.hasMatch(value)
      ? value
      : null;
}

int? _integerValue(num value) {
  return value.isFinite && value == value.truncateToDouble()
      ? value.toInt()
      : null;
}

int? _nonNegativeInt(Object? value) {
  final parsed = switch (value) {
    final num number => _integerValue(number),
    final String text => int.tryParse(text.trim()),
    _ => null,
  };
  return parsed != null && parsed >= 0 ? parsed : null;
}

final _safeTokenPattern = RegExp(r'^[A-Za-z0-9_.-]+$');
const _permanentRefreshErrors = {
  'invalid_grant',
  'refresh_token_expired',
  'refresh_token_reused',
  'refresh_token_revoked',
};
