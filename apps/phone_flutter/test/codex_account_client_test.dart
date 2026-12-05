import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/providers/codex_account_store.dart';
import 'package:ward_pulse_phone/sync/codex_account_client.dart';

void main() {
  test(
    'retains raw qualification, slot validity and repeated bucket evidence',
    () async {
      final raw =
          jsonDecode(
                File(
                  '../../fixtures/providers/codex/recovery_usage_raw.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final qualified = await _normalizeUsage(raw);
      final expected = jsonDecode(
        File(
          '../../fixtures/providers/codex/recovery_report.json',
        ).readAsStringSync(),
      );
      expect(qualified, expected);
      final singletonRaw = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
      (singletonRaw['rate_limit'] as Map)['secondary_window'] = null;
      singletonRaw.remove('additional_rate_limits');
      final singleton = await _normalizeUsage(singletonRaw);
      expect(
        singleton,
        jsonDecode(
          File(
            '../../fixtures/providers/codex/recovery_singleton_report.json',
          ).readAsStringSync(),
        ),
      );

      final root = raw['rate_limit'] as Map<String, dynamic>;
      for (final state in ['null', 'omitted', 'malformed']) {
        if (state == 'omitted') {
          root.remove('secondary_window');
        } else {
          root['secondary_window'] =
              state == 'null' ? null : {'used_percent': 'bad'};
        }
        final result = await _normalizeUsage(raw);
        final main = (result['rateLimits'] as Map)['rateLimits'] as Map;
        expect(main['secondary'], isNull);
        expect((main['evidence'] as Map)['secondary'], state);
        expect((main['evidence'] as Map)['allowed'], isTrue);
      }
      root['secondary_window'] = {'limit_window_seconds': 604800};
      final missing = await _normalizeUsage(raw);
      final missingMain = (missing['rateLimits'] as Map)['rateLimits'] as Map;
      expect((missingMain['evidence'] as Map)['secondary'], 'unavailable');
      expect((missingMain['secondary'] as Map)['usedPercent'], isNull);
      expect((missingMain['secondary'] as Map)['windowDurationMins'], 10080);
      root.remove('secondary_window');
      root['allowed'] = 'true';
      final additional = raw['additional_rate_limits'] as List;
      additional.add(additional.first);
      final collided = await _normalizeUsage(raw);
      final limits = collided['rateLimits'] as Map;
      final collidedMain = limits['rateLimits'] as Map;
      final spark = (limits['rateLimitsByLimitId'] as Map)['spark'] as Map;
      expect((collidedMain['evidence'] as Map)['allowed'], isNull);
      expect((spark['evidence'] as Map)['collision'], isTrue);
      expect((spark['evidence'] as Map)['loss'], isTrue);
      expect(limits['unknownFeatures'], isTrue);
      expect((spark['primary'] as Map)['usedPercent'], 10);

      final first =
          jsonDecode(jsonEncode(additional.first)) as Map<String, dynamic>;
      final later =
          jsonDecode(jsonEncode(additional.first)) as Map<String, dynamic>;
      (first['rate_limit'] as Map).remove('secondary_window');
      ((later['rate_limit'] as Map)['primary_window'] as Map)['used_percent'] =
          90;
      raw['additional_rate_limits'] = [first, later];
      final partialDuplicate = await _normalizeUsage(raw);
      final retainedLimits =
          (partialDuplicate['rateLimits'] as Map)['rateLimitsByLimitId'] as Map;
      final retained = retainedLimits['spark'] as Map;
      expect((retained['primary'] as Map)['usedPercent'], 10);
      expect((retained['secondary'] as Map)['usedPercent'], 100);
      expect((retained['evidence'] as Map)['secondary'], 'valid');
      expect((retained['evidence'] as Map)['collision'], isTrue);
      expect((retained['evidence'] as Map)['loss'], isTrue);

      first['rate_limit'] = null;
      final missingDuplicate = await _normalizeUsage(raw);
      final restoredLimits =
          (missingDuplicate['rateLimits'] as Map)['rateLimitsByLimitId'] as Map;
      final restored = restoredLimits['spark'] as Map;
      expect((restored['primary'] as Map)['usedPercent'], 90);
      expect((restored['secondary'] as Map)['usedPercent'], 100);
      expect((restored['evidence'] as Map)['collision'], isTrue);
      expect((restored['evidence'] as Map)['loss'], isTrue);
    },
  );

  test(
    'retains reserved root collisions in both report representations',
    () async {
      const primary = {
        'used_percent': 10,
        'limit_window_seconds': 18000,
        'reset_at': 1784480400,
      };
      const secondary = {
        'used_percent': 100,
        'limit_window_seconds': 604800,
        'reset_at': 1784980800,
      };
      for (final firstSlot in ['primary', 'secondary']) {
        final laterSlot = firstSlot == 'primary' ? 'secondary' : 'primary';
        final raw = {
          'rate_limit': {
            'allowed': true,
            'limit_reached': false,
            '${firstSlot}_window': primary,
            '${laterSlot}_window': null,
          },
          'additional_rate_limits': [
            {
              'metered_feature': 'codex',
              'rate_limit': {'${laterSlot}_window': secondary},
            },
            {
              'metered_feature': 'codex',
              'limit_name': 'Ignored root alias',
              'rate_limit': {
                'primary_window': {...primary, 'used_percent': 90},
                'secondary_window': {...secondary, 'used_percent': 5},
              },
            },
          ],
          'credits': {'has_credits': true, 'balance': '12.5'},
        };
        final report = await _normalizeUsage(raw);
        final limits = report['rateLimits'] as Map;
        final main = limits['rateLimits'] as Map;
        final byId = (limits['rateLimitsByLimitId'] as Map)['codex'] as Map;
        expect(main[firstSlot], {
          'usedPercent': 10,
          'windowDurationMins': 300,
          'resetsAt': 1784480400,
        });
        expect(main[laterSlot], {
          'usedPercent': 100,
          'windowDurationMins': 10080,
          'resetsAt': 1784980800,
        });
        expect(main['limitId'], 'codex');
        expect(main['limitName'], isNull);
        expect(main['evidence'], {
          'bucketId': 'codex',
          'allowed': true,
          'limitReached': false,
          'primary': 'valid',
          'secondary': 'valid',
          'collision': true,
          'loss': true,
        });
        expect(byId, Map<String, dynamic>.from(main)..remove('credits'));
        expect((main['credits'] as Map)['balance'], '12.5');
        expect(limits['unknownFeatures'], isFalse);
      }
    },
  );

  test('completes the Codex device-code flow', () async {
    final transport = _QueueTransport([
      _jsonResponse({
        'device_auth_id': 'device-id',
        'user_code': 'ABCD-1234',
        'interval': '5',
      }),
      const CodexHttpResponse(statusCode: 403, body: '{}'),
      _jsonResponse({
        'authorization_code': 'authorization-code',
        'code_challenge': 'challenge',
        'code_verifier': 'verifier',
      }),
      _jsonResponse({
        'id_token': _jwt(accountId: 'account-1'),
        'access_token': _jwt(expiresAt: DateTime.utc(2026, 8)),
        'refresh_token': 'refresh-token',
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 7, 19),
      delay: (_) async {},
    );

    final code = await client.requestDeviceCode();
    final session = await client.completeDeviceLogin(
      code,
      cancelled: Completer<void>().future,
    );

    expect(code.userCode, 'ABCD-1234');
    expect(session.accountId, 'account-1');
    expect(session.refreshToken, 'refresh-token');
    expect(transport.requests[0].uri.path, '/api/accounts/deviceauth/usercode');
    expect(transport.requests.last.body, contains('code_verifier=verifier'));
  });

  test(
    'keeps polling after a transient network error during sign-in',
    () async {
      final transport = _QueueTransport([
        _jsonResponse({
          'device_auth_id': 'device-id',
          'user_code': 'ABCD-1234',
          'interval': '5',
        }),
        const SocketException('temporary failure'),
        _jsonResponse({
          'authorization_code': 'authorization-code',
          'code_challenge': 'challenge',
          'code_verifier': 'verifier',
        }),
        _jsonResponse({
          'id_token': _jwt(accountId: 'account-1'),
          'access_token': _jwt(expiresAt: DateTime.utc(2026, 8)),
          'refresh_token': 'refresh-token',
        }),
      ]);
      final client = CodexAccountClient(
        transport: transport,
        clock: () => DateTime.utc(2026, 7, 19),
        delay: (_) async {},
      );

      final code = await client.requestDeviceCode();
      final session = await client.completeDeviceLogin(
        code,
        cancelled: Completer<void>().future,
      );

      expect(session.accountId, 'account-1');
      expect(
        transport.requests
            .where(
              (request) => request.uri.path == '/api/accounts/deviceauth/token',
            )
            .length,
        2,
      );
    },
  );

  test('normalizes direct Codex limits and recent token activity', () async {
    final buckets = List.generate(35, (index) {
      return {
        'start_date': DateTime.utc(
          2026,
          6,
          1,
        ).add(Duration(days: index)).toIso8601String().substring(0, 10),
        'tokens': index,
      };
    });
    final transport = _QueueTransport([
      _jsonResponse({
        'plan_type': 'plus',
        'rate_limit': {
          'primary_window': {
            'used_percent': 8,
            'limit_window_seconds': 604800,
            'reset_at': 1785092130,
          },
          'secondary_window': null,
        },
        'credits': {'has_credits': true, 'unlimited': false, 'balance': '12.5'},
      }),
      _jsonResponse({
        'stats': {'daily_usage_buckets': buckets},
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 7, 19),
    );
    final session = CodexAccountSession(
      accessToken: _jwt(expiresAt: DateTime.utc(2026, 8)),
      refreshToken: 'refresh-token',
      accountId: 'account-1',
      refreshedAt: DateTime.utc(2026, 7, 19),
    );

    final result = await client.fetchReport(session);
    final report = jsonDecode(result.reportJson) as Map<String, dynamic>;
    final rateLimits = report['rateLimits'] as Map<String, dynamic>;
    final limits = rateLimits['rateLimits'] as Map<String, dynamic>;
    final activity =
        (report['usage'] as Map<String, dynamic>)['dailyUsageBuckets'] as List;

    expect(rateLimits.containsKey('rateLimitsByLimitId'), isFalse);
    expect(limits['limitId'], 'codex');
    expect(limits['limitName'], isNull);
    expect(
      (limits['primary'] as Map<String, dynamic>)['windowDurationMins'],
      10080,
    );
    expect((limits['credits'] as Map<String, dynamic>)['balance'], '12.5');
    expect(activity, hasLength(31));
    expect(transport.requests.first.headers['ChatGPT-Account-Id'], 'account-1');
    expect(
      transport.requests.first.headers['Authorization'],
      startsWith('Bearer '),
    );
    expect(transport.requests.map((request) => request.uri.path).toList(), [
      '/backend-api/wham/usage',
      '/backend-api/wham/profiles/me',
    ]);
  });

  test('normalizes every known Codex limit without copying credits', () async {
    // Synthetic values model the live multi-limit shape without captured
    // account data.
    final transport = _QueueTransport([
      _jsonResponse({
        'plan_type': 'pro',
        'rate_limit': {
          'primary_window': {
            'used_percent': 30,
            'limit_window_seconds': 604800,
            'reset_at': 1788272022,
          },
          'secondary_window': null,
        },
        'additional_rate_limits': [
          {
            'limit_name': 'GPT-5.3-Codex-Spark',
            'metered_feature': 'codex_bengalfox',
            'rate_limit': {
              'primary_window': {
                'used_percent': 12,
                'limit_window_seconds': 18000,
                'reset_at': 1787832779,
              },
              'secondary_window': {
                'used_percent': 4,
                'limit_window_seconds': 604800,
                'reset_at': 1788419579,
              },
            },
          },
          {
            'limit_name': 'Unknown experimental limit',
            'metered_feature': 'codex_unknown',
            'rate_limit': {
              'primary_window': {
                'used_percent': 1,
                'limit_window_seconds': 3600,
              },
            },
          },
        ],
        'credits': {'has_credits': true, 'unlimited': false, 'balance': '12.5'},
      }),
      _jsonResponse({
        'stats': {'daily_usage_buckets': <Object>[]},
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 8, 27),
    );
    final session = CodexAccountSession(
      accessToken: _jwt(expiresAt: DateTime.utc(2026, 9)),
      refreshToken: 'refresh-token',
      accountId: 'account-1',
      refreshedAt: DateTime.utc(2026, 8, 27),
    );

    final result = await client.fetchReport(session);
    final report = jsonDecode(result.reportJson) as Map<String, dynamic>;
    final envelope = report['rateLimits'] as Map<String, dynamic>;
    final root = envelope['rateLimits'] as Map<String, dynamic>;
    final byId = envelope['rateLimitsByLimitId'] as Map<String, dynamic>;
    final codex = byId['codex'] as Map<String, dynamic>;
    final spark = byId['spark'] as Map<String, dynamic>;

    expect(byId.keys, ['codex', 'spark']);
    expect(root['limitId'], 'codex');
    expect(root['limitName'], isNull);
    expect(root['secondary'], isNull);
    expect((root['credits'] as Map<String, dynamic>)['balance'], '12.5');
    expect(codex['limitId'], 'codex');
    expect(
      (codex['primary'] as Map<String, dynamic>)['windowDurationMins'],
      10080,
    );
    expect(codex.containsKey('credits'), isFalse);
    expect(spark['limitId'], 'spark');
    expect(spark['limitName'], 'Spark');
    expect(
      (spark['primary'] as Map<String, dynamic>)['windowDurationMins'],
      300,
    );
    expect(
      (spark['secondary'] as Map<String, dynamic>)['windowDurationMins'],
      10080,
    );
    expect(spark.containsKey('credits'), isFalse);
    expect(byId.containsKey('codex_unknown'), isFalse);
  });

  test('refreshes an expired access token before loading usage', () async {
    final refreshedAccessToken = _jwt(expiresAt: DateTime.utc(2026, 8));
    final transport = _QueueTransport([
      _jsonResponse({
        'access_token': refreshedAccessToken,
        'refresh_token': 'rotated-refresh-token',
      }),
      _jsonResponse({
        'rate_limit': null,
        'credits': {'has_credits': false, 'unlimited': false, 'balance': '0'},
      }),
      _jsonResponse({
        'stats': {'daily_usage_buckets': <Object>[]},
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 7, 19),
    );
    final session = CodexAccountSession(
      accessToken: _jwt(expiresAt: DateTime.utc(2026, 7, 18)),
      refreshToken: 'refresh-token',
      accountId: 'account-1',
      refreshedAt: DateTime.utc(2026, 7, 19),
    );

    final result = await client.fetchReport(session);

    expect(result.session.accessToken, refreshedAccessToken);
    expect(result.session.refreshToken, 'rotated-refresh-token');
    expect(transport.requests.first.uri.path, '/oauth/token');
    expect(
      jsonDecode(transport.requests.first.body!)['grant_type'],
      'refresh_token',
    );
  });

  test('accepts an account without token activity', () async {
    final transport = _QueueTransport([
      _jsonResponse({'rate_limit': null, 'credits': null}),
      _jsonResponse({
        'stats': {'daily_usage_buckets': null},
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 7, 19),
    );
    final session = CodexAccountSession(
      accessToken: _jwt(expiresAt: DateTime.utc(2026, 8)),
      refreshToken: 'refresh-token',
      accountId: 'account-1',
      refreshedAt: DateTime.utc(2026, 7, 19),
    );

    final result = await client.fetchReport(session);
    final report = jsonDecode(result.reportJson) as Map<String, dynamic>;
    final activity =
        (report['usage'] as Map<String, dynamic>)['dailyUsageBuckets'] as List;

    expect(activity, isEmpty);
  });

  test('does not expose arbitrary backend error text', () async {
    final transport = _QueueTransport([
      const CodexHttpResponse(
        statusCode: 500,
        body: '{"error":"user@example.com private detail"}',
      ),
      _jsonResponse({
        'stats': {'daily_usage_buckets': <Object>[]},
      }),
    ]);
    final client = CodexAccountClient(
      transport: transport,
      clock: () => DateTime.utc(2026, 7, 19),
    );

    await expectLater(
      client.fetchReport(
        CodexAccountSession(
          accessToken: _jwt(expiresAt: DateTime.utc(2026, 8)),
          refreshToken: 'refresh-token',
          accountId: 'account-1',
          refreshedAt: DateTime.utc(2026, 7, 19),
        ),
      ),
      throwsA(
        isA<CodexAccountException>().having(
          (error) => error.details,
          'details',
          allOf(contains('HTTP 500'), isNot(contains('private detail'))),
        ),
      ),
    );
  });

  test(
    'classifies a revoked refresh token as authentication failure',
    () async {
      final client = CodexAccountClient(
        transport: _QueueTransport([
          const CodexHttpResponse(
            statusCode: 400,
            body: '{"error":{"code":"refresh_token_revoked"}}',
          ),
        ]),
        clock: () => DateTime.utc(2026, 7, 19),
      );

      await expectLater(
        client.fetchReport(
          CodexAccountSession(
            accessToken: _jwt(expiresAt: DateTime.utc(2026, 7, 18)),
            refreshToken: 'refresh-token',
            accountId: 'account-1',
            refreshedAt: DateTime.utc(2026, 7, 19),
          ),
        ),
        throwsA(
          isA<CodexAccountException>().having(
            (error) => error.failure,
            'failure',
            CodexAccountFailure.authentication,
          ),
        ),
      );
    },
  );
}

Future<Map<String, dynamic>> _normalizeUsage(Map<String, dynamic> raw) async {
  final at = DateTime.utc(2026, 7, 19, 12);
  final client = CodexAccountClient(
    transport: _QueueTransport([
      _jsonResponse(raw),
      _jsonResponse({
        'stats': {'daily_usage_buckets': []},
      }),
    ]),
    clock: () => at,
  );
  final result = await client.fetchReport(
    CodexAccountSession(
      accessToken: _jwt(expiresAt: DateTime.utc(2026, 8)),
      refreshToken: 'refresh-token',
      accountId: 'account-1',
      refreshedAt: at,
    ),
  );
  return jsonDecode(result.reportJson) as Map<String, dynamic>;
}

final class _QueueTransport implements CodexHttpTransport {
  _QueueTransport(this._responses);

  final List<Object> _responses;
  final List<_Request> requests = [];

  @override
  Future<CodexHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    requests.add(_Request(uri: uri, headers: headers, body: body));
    final next = _responses.removeAt(0);
    if (next is CodexHttpResponse) {
      return next;
    }
    if (next is Exception) {
      throw next;
    }
    throw StateError('Unexpected transport fixture: ${next.runtimeType}');
  }
}

final class _Request {
  const _Request({required this.uri, required this.headers, this.body});

  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

CodexHttpResponse _jsonResponse(Map<String, dynamic> value) {
  return CodexHttpResponse(statusCode: 200, body: jsonEncode(value));
}

String _jwt({String? accountId, DateTime? expiresAt}) {
  final payload = {
    if (accountId != null)
      'https://api.openai.com/auth': {'chatgpt_account_id': accountId},
    if (expiresAt != null) 'exp': expiresAt.millisecondsSinceEpoch ~/ 1000,
  };
  final encode =
      (Object value) =>
          base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  return '${encode({'alg': 'none'})}.${encode(payload)}.signature';
}
