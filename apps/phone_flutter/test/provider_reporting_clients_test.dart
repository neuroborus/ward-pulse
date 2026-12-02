import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:ward_pulse_phone/sync/report_period.dart';

void main() {
  group('AnthropicReportingClient', () {
    test(
      'Admin marker rejection is local and sends no HTTP requests',
      () async {
        final transport = _FakeTransport({});
        final client = AnthropicReportingClient(
          http: ProviderReportingHttp(transport: transport),
        );
        for (final candidate in [
          'sk-ant-admin-synthetic',
          '  sk-ant-admin01-synthetic  ',
        ]) {
          await expectLater(
            client.fetchDailyReports(
              apiKey: candidate,
              start: DateTime.utc(2026, 11, 1),
              end: DateTime.utc(2026, 11, 3),
            ),
            throwsA(
              isA<ProviderReportingException>()
                  .having(
                    (error) => error.failure,
                    'failure',
                    ProviderReportingFailure.authentication,
                  )
                  .having(
                    (error) => error.outcome?.connection,
                    'connection',
                    ProviderConnections.anthropicPlatform,
                  )
                  .having(
                    (error) => error.outcome?.category,
                    'category',
                    ReportingOutcomeCategory.authenticationRejected,
                  )
                  .having(
                    (error) => error.outcome?.source,
                    'source',
                    ReportingOutcomeSource.local,
                  )
                  .having(
                    (error) => error.details,
                    'nonsecret details',
                    isNull,
                  ),
            ),
          );
        }
        expect(transport.requests, isEmpty);
      },
    );

    test('splits UTC usage ranges and paginates both bucket widths', () async {
      final transport = _FakeTransport({
        '/v1/organizations/usage_report/messages': [
          _response(_page(hasMore: true, nextPage: 'daily-2')),
          _response(_page()),
          _response(_page(hasMore: true, nextPage: 'minute-2')),
          _response(_page()),
        ],
        '/v1/organizations/cost_report': [
          _response(_page(hasMore: true, nextPage: 'cost-2')),
          _response(_page()),
        ],
      });
      final client = AnthropicReportingClient(
        http: ProviderReportingHttp(transport: transport),
      );

      final reports = await client.fetchDailyReports(
        apiKey: 'sk-ant-api03-synthetic',
        start: DateTime.parse('2026-07-01T03:00:00+03:00'),
        end: DateTime.parse('2026-07-20T01:00:00+13:00'),
      );

      expect(reports.usage, hasLength(4));
      expect(reports.costs, hasLength(2));
      final usageRequests =
          transport.requests
              .where((request) => request.uri.path.endsWith('/messages'))
              .toList();
      for (final request in usageRequests) {
        expect(request.headers['x-api-key'], 'sk-ant-api03-synthetic');
        expect(request.headers['anthropic-version'], '2023-06-01');
        expect(request.headers.containsKey('Authorization'), isFalse);
        expect(request.uri.queryParametersAll['group_by[]'], ['model']);
      }
      expect(
        usageRequests.map((request) {
          final parameters = request.uri.queryParameters;
          return [
            parameters['starting_at'],
            parameters['ending_at'],
            parameters['bucket_width'],
            parameters['limit'],
            parameters['page'],
          ];
        }),
        [
          [
            '2026-07-01T00:00:00.000Z',
            '2026-07-19T00:00:00.000Z',
            '1d',
            '31',
            null,
          ],
          [
            '2026-07-01T00:00:00.000Z',
            '2026-07-19T00:00:00.000Z',
            '1d',
            '31',
            'daily-2',
          ],
          [
            '2026-07-19T00:00:00.000Z',
            '2026-07-19T12:00:00.000Z',
            '1m',
            '1440',
            null,
          ],
          [
            '2026-07-19T00:00:00.000Z',
            '2026-07-19T12:00:00.000Z',
            '1m',
            '1440',
            'minute-2',
          ],
        ],
      );
      final costRequests =
          transport.requests
              .where((request) => request.uri.path.endsWith('/cost_report'))
              .toList();
      for (final request in costRequests) {
        expect(request.uri.queryParametersAll['group_by[]'], null);
        expect(request.uri.queryParameters['bucket_width'], '1d');
        expect(request.uri.queryParameters['limit'], '31');
        expect(
          request.uri.queryParameters['starting_at'],
          '2026-07-01T00:00:00.000Z',
        );
        expect(
          request.uri.queryParameters['ending_at'],
          '2026-07-20T00:00:01.000Z',
        );
      }
      expect(costRequests[1].uri.queryParameters['page'], 'cost-2');
      expect(reports.usage.join(), isNot(contains('sk-ant-api03-synthetic')));
    });

    for (final scenario in [
      (name: 'missing', body: '{"has_more":true,"data":[]}'),
      (name: 'null', body: _page(hasMore: true)),
      (name: 'non-string', body: '{"has_more":true,"next_page":42,"data":[]}'),
      (name: 'empty', body: _page(hasMore: true, nextPage: '')),
    ]) {
      test('rejects a ${scenario.name} continuation cursor', () async {
        final transport = _FakeTransport({
          '/v1/organizations/usage_report/messages': [_response(scenario.body)],
          '/v1/organizations/cost_report': [_response(_page())],
        });
        final client = AnthropicReportingClient(
          http: ProviderReportingHttp(transport: transport),
        );

        await expectLater(
          client.fetchDailyReports(
            apiKey: 'synthetic-key',
            start: DateTime.utc(2026, 7, 18),
            end: DateTime.utc(2026, 7, 19),
          ),
          throwsA(
            isA<ProviderReportingException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ProviderReportingFailure.invalidResponse,
                )
                .having(
                  (error) => error.details,
                  'safe details',
                  'Invalid pagination cursor',
                ),
          ),
        );
        expect(transport.requests, hasLength(1));
      });
    }

    for (final scenario in [
      (
        name: 'midnight end has no current-day range',
        start: DateTime.utc(2026, 7, 18),
        end: DateTime.utc(2026, 7, 19),
        width: '1d',
        limit: '31',
        costEnd: '2026-07-19T00:00:01.000Z',
      ),
      (
        name: 'current-day-only range retains its supplied start and end',
        start: DateTime.utc(2026, 7, 19, 0, 15),
        end: DateTime.utc(2026, 7, 19, 12, 34, 56),
        width: '1m',
        limit: '1440',
        costEnd: '2026-07-20T00:00:01.000Z',
      ),
    ]) {
      test(scenario.name, () async {
        final transport = _FakeTransport({
          '/v1/organizations/usage_report/messages': [_response(_page())],
          '/v1/organizations/cost_report': [_response(_page())],
        });
        final client = AnthropicReportingClient(
          http: ProviderReportingHttp(transport: transport),
        );

        final reports = await client.fetchDailyReports(
          apiKey: 'synthetic-key',
          start: scenario.start,
          end: scenario.end,
        );

        expect(reports.usage, hasLength(1));
        expect(reports.costs, hasLength(1));
        final usageRequest = transport.requests.first;
        expect(usageRequest.uri.path, endsWith('/messages'));
        expect(
          usageRequest.uri.queryParameters['bucket_width'],
          scenario.width,
        );
        expect(usageRequest.uri.queryParameters['limit'], scenario.limit);
        expect(
          usageRequest.uri.queryParameters['starting_at'],
          scenario.start.toIso8601String(),
        );
        expect(
          usageRequest.uri.queryParameters['ending_at'],
          scenario.end.toIso8601String(),
        );
        expect(transport.requests.last.uri.path, endsWith('/cost_report'));
        expect(
          transport.requests.last.uri.queryParameters['starting_at'],
          scenario.start.toIso8601String(),
        );
        expect(
          transport.requests.last.uri.queryParameters['ending_at'],
          scenario.costEnd,
        );
      });
    }

    for (final (end, lastDay, fence) in [
      ('2026-07-20T00:00:00Z', '2026-07-19', '2026-07-20T00:00:01Z'),
      ('2026-07-20T00:00:00.000001Z', '2026-07-20', '2026-07-21T00:00:01Z'),
      ('2026-08-01T00:00:00Z', '2026-07-31', '2026-08-01T00:00:01Z'),
      (
        '2026-08-01T03:00:00.000001+03:00',
        '2026-08-01',
        '2026-08-02T00:00:01Z',
      ),
    ]) {
      test('cost fence admits the last required day at $end', () async {
        final transport = _FakeTransport({
          '/v1/organizations/usage_report/messages': [
            _response(_page()),
            _response(_page()),
          ],
          '/v1/organizations/cost_report': [_response(_page())],
        });
        await AnthropicReportingClient(
          http: ProviderReportingHttp(transport: transport),
        ).fetchDailyReports(
          apiKey: 'synthetic-key',
          start: DateTime.utc(2026, 7),
          end: DateTime.parse(end),
        );
        final request = transport.requests.last;
        final actual = DateTime.parse(
          request.uri.queryParameters['ending_at']!,
        );
        expect(actual, DateTime.parse(fence));
        // Model the documented strict bucket-end selector, not publication timing.
        final bucketStart = DateTime.parse('${lastDay}T00:00:00Z');
        final bucketEnd = bucketStart.add(const Duration(days: 1));
        expect(bucketEnd.isBefore(actual), isTrue);
        expect(request.headers['anthropic-version'], '2023-06-01');
      });
    }

    for (final start in [
      DateTime.utc(2026, 7, 19, 12),
      DateTime.utc(2026, 7, 20),
    ]) {
      test('skips an empty interval starting at $start', () async {
        final transport = _FakeTransport({});
        final client = AnthropicReportingClient(
          http: ProviderReportingHttp(transport: transport),
        );

        final reports = await client.fetchDailyReports(
          apiKey: 'synthetic-key',
          start: start,
          end: DateTime.utc(2026, 7, 19, 12),
        );

        expect(reports.usage, isEmpty);
        expect(reports.costs, isEmpty);
        expect(transport.requests, isEmpty);
      });
    }

    test('maps an unauthorized usage response to authentication', () async {
      final transport = _FakeTransport({
        '/v1/organizations/usage_report/messages': [
          const ProviderHttpResponse(
            statusCode: HttpStatus.unauthorized,
            headers: {},
            body: '{"error":"sensitive provider detail"}',
          ),
        ],
        '/v1/organizations/cost_report': [_response(_page())],
      });
      final client = AnthropicReportingClient(
        http: ProviderReportingHttp(transport: transport),
      );

      await expectLater(
        client.fetchDailyReports(
          apiKey: 'sk-ant-api03-synthetic',
          start: DateTime.utc(2026, 7, 1),
          end: DateTime.utc(2026, 7, 19, 12),
        ),
        throwsA(
          isA<ProviderReportingException>()
              .having(
                (error) => error.failure,
                'failure',
                ProviderReportingFailure.authentication,
              )
              .having(
                (error) => error.details,
                'safe details',
                allOf(
                  contains('Usage'),
                  contains('HTTP 401'),
                  isNot(contains('sensitive provider detail')),
                ),
              ),
        ),
      );
    });

    test('keeps the API key at the configured origin on a redirect', () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      final destination = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => destination.close(force: true));
      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));
      final originKeys = <String?>[];
      var destinationRequests = 0;
      origin.listen((request) async {
        originKeys.add(request.headers.value('x-api-key'));
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(
            HttpHeaders.locationHeader,
            Uri(
              scheme: 'http',
              host: destination.address.address,
              port: destination.port,
              path: '/v1/organizations/usage_report/messages',
            ).toString(),
          )
          ..write('{"error":{"code":"synthetic_redirect"}}');
        await request.response.close();
      });
      destination.listen((request) async {
        destinationRequests += 1;
        request.response.write(_page());
        await request.response.close();
      });
      final client = AnthropicReportingClient(
        http: ProviderReportingHttp(
          transport: IoProviderHttpTransport(client: httpClient),
        ),
        baseUri: Uri(
          scheme: 'http',
          host: origin.address.address,
          port: origin.port,
        ),
      );

      Object? failure;
      try {
        await client.fetchDailyReports(
          apiKey: 'sk-ant-api03-synthetic',
          start: DateTime.utc(2026, 7, 19),
          end: DateTime.utc(2026, 7, 19, 12),
        );
      } catch (error) {
        failure = error;
      }

      expect(destinationRequests, 0);
      expect(originKeys, ['sk-ant-api03-synthetic']);
      expect(
        failure,
        isA<ProviderReportingException>()
            .having(
              (error) => error.failure,
              'failure',
              ProviderReportingFailure.unavailable,
            )
            .having((error) => error.details, 'details', 'Usage · HTTP 302'),
      );
    });
  });

  group('CursorPlanClient', () {
    test('sends the session token as a cookie', () async {
      final transport = _FakeTransport({
        '/api/usage-summary': [_response('{"plan":{}}')],
      });
      final client = CursorPlanClient(
        http: ProviderReportingHttp(transport: transport),
      );

      final body = await client.fetchUsageSummary(
        sessionToken: 'secret-session-token',
      );

      expect(body, '{"plan":{}}');
      final request = transport.requests.single;
      expect(
        request.headers['Cookie'],
        'WorkosCursorSessionToken=secret-session-token',
      );
    });

    test('retries after a rate limited response without Retry-After', () async {
      final transport = _FakeTransport({
        '/api/usage-summary': [
          const ProviderHttpResponse(
            statusCode: HttpStatus.tooManyRequests,
            headers: {},
            body: '{}',
          ),
          _response('{"plan":{}}'),
        ],
      });
      final delays = <Duration>[];
      final client = CursorPlanClient(
        http: ProviderReportingHttp(
          transport: transport,
          delay: (duration) async => delays.add(duration),
          random: () => 0,
        ),
      );

      final body = await client.fetchUsageSummary(
        sessionToken: 'secret-session-token',
      );

      expect(body, '{"plan":{}}');
      expect(delays, [const Duration(milliseconds: 500)]);
    });
  });

  group('CursorPlatformClient', () {
    final period = ReportPeriodBounds.utc(DateTime.utc(2026, 7, 19, 12));
    const missingScope = 'Team API key missing required scope: read:*';
    const invalidKey = 'Invalid API key';
    const unrelatedPermission = 'Insufficient permissions or scope';
    for (final scenario in [
      (
        name: 'invalid key',
        body: jsonEncode({'message': invalidKey}),
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'malformed JSON',
        body: '{"message":"$missingScope"',
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'non-object JSON',
        body: jsonEncode([missingScope]),
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'non-string message',
        body: jsonEncode({
          'message': [missingScope],
        }),
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'nested message',
        body: jsonEncode({
          'error': {'message': missingScope},
        }),
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'unrelated permission text',
        body: jsonEncode({'message': unrelatedPermission}),
        failure: ProviderReportingFailure.authentication,
      ),
      (
        name: 'message containing the template',
        body: jsonEncode({'message': 'Unrelated: $missingScope'}),
        failure: ProviderReportingFailure.authentication,
      ),
    ]) {
      test(
        'classifies 401 ${scenario.name} without exposing details',
        () async {
          const apiKey = 'synthetic-team-key';
          final transport = _FakeTransport({
            '/teams/daily-usage-data': [
              ProviderHttpResponse(
                statusCode: HttpStatus.unauthorized,
                headers: const {},
                body: scenario.body,
              ),
            ],
          });
          final client = CursorPlatformClient(
            http: ProviderReportingHttp(transport: transport),
          );
          final safeDiagnostics = allOf(
            isNot(contains(scenario.body)),
            isNot(contains(missingScope)),
            isNot(contains(invalidKey)),
            isNot(contains(unrelatedPermission)),
            isNot(contains(apiKey)),
            isNot(contains(encodeBasicAuth(apiKey))),
          );

          await expectLater(
            client.fetchReports(adminApiKey: apiKey, period: period),
            throwsA(
              isA<ProviderReportingException>()
                  .having((error) => error.failure, 'failure', scenario.failure)
                  .having(
                    (error) => error.details,
                    'safe details',
                    allOf('Cursor daily usage · HTTP 401', safeDiagnostics),
                  )
                  .having(
                    (error) => error.toString(),
                    'safe message',
                    safeDiagnostics,
                  ),
            ),
          );
          expect(transport.requests, hasLength(1));
        },
      );
    }

    test(
      'classifies missing scope first, then pages billing with the same key',
      () async {
        const apiKey = 'synthetic-team-key';
        final denied = _FakeTransport({
          '/teams/daily-usage-data': [
            ProviderHttpResponse(
              statusCode: HttpStatus.unauthorized,
              headers: const {},
              body: jsonEncode({'message': missingScope}),
            ),
          ],
        });
        final safeDiagnostics = allOf(
          isNot(contains(missingScope)),
          isNot(contains(apiKey)),
          isNot(contains(encodeBasicAuth(apiKey))),
        );
        await expectLater(
          CursorPlatformClient(
            http: ProviderReportingHttp(transport: denied),
          ).fetchReports(adminApiKey: apiKey, period: period),
          throwsA(
            isA<ProviderReportingException>()
                .having(
                  (error) => error.failure,
                  'failure',
                  ProviderReportingFailure.permissionDenied,
                )
                .having(
                  (error) => error.details,
                  'safe details',
                  allOf('Cursor daily usage · HTTP 401', safeDiagnostics),
                )
                .having(
                  (error) => error.toString(),
                  'safe message',
                  safeDiagnostics,
                ),
          ),
        );
        expect(
          denied.requests.map((request) => (request.method, request.uri.path)),
          [('POST', '/teams/daily-usage-data')],
        );

        final captured = ReportPeriodBounds.utc(
          DateTime.parse('2026-07-19T12:34:56.789500Z'),
        );
        // Surrounding whitespace would not survive decoding and re-encoding.
        final pages = [
          _billingPage(nextCursor: 'cursor-1'),
          ' ${_billingPage(nextCursor: 'cursor-2')}\n',
          _billingPage(),
        ];
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': pages.map(_response).toList(),
          ..._legacyUsageEvents(captured),
        });
        final reports = await CursorPlatformClient(
          http: ProviderReportingHttp(transport: transport),
        ).fetchReports(adminApiKey: apiKey, period: captured);
        expect(
          reports,
          isA<({List<String> dailyUsage, List<String> billingItemPages})>()
              .having((value) => value.dailyUsage, 'daily', ['{"data":[]}'])
              .having((value) => value.billingItemPages, 'pages', pages),
        );
        expect(
          transport.requests.map(
            (request) => (request.method, request.uri.path),
          ),
          [
            ('POST', '/teams/daily-usage-data'),
            ('GET', '/v2/teams/billing-items'),
            ('GET', '/v2/teams/billing-items'),
            ('GET', '/v2/teams/billing-items'),
          ],
        );
        expect(jsonDecode(transport.requestBodies.first!), {
          'startDate':
              captured.endExclusiveMs - const Duration(days: 14).inMilliseconds,
          'endDate': captured.endExclusiveMs,
        });
        for (final request in transport.requests) {
          expect(request.headers['Authorization'], encodeBasicAuth(apiKey));
        }
        expect(
          transport.requests
              .skip(1)
              .map((request) => request.uri.queryParametersAll),
          [
            for (final cursor in [null, 'cursor-1', 'cursor-2'])
              {
                'startTime': ['2026-07-01T00:00:00.000Z'],
                'endTime': ['2026-07-19T12:34:56.789Z'],
                'pageSize': ['500'],
                if (cursor != null) 'cursor': [cursor],
              },
          ],
        );
      },
    );

    test(
      'skips billing at zero length and requests a positive wider window at midnight',
      () async {
        for (final micros in [0, 500]) {
          final empty = ReportPeriodBounds.utc(
            DateTime.utc(2026, 6, 1).add(Duration(microseconds: micros)),
          );
          final transport = _FakeTransport({
            '/teams/daily-usage-data': [_response('{"data":[]}')],
          });
          final reports = await CursorPlatformClient(
            http: ProviderReportingHttp(transport: transport),
          ).fetchReports(adminApiKey: 'synthetic', period: empty);
          expect(
            reports,
            isA<({List<String> dailyUsage, List<String> billingItemPages})>()
                .having((value) => value.dailyUsage, 'daily', ['{"data":[]}'])
                .having((value) => value.billingItemPages, 'pages', isEmpty),
          );
          expect(transport.requests, hasLength(1));
        }

        final wider = ReportPeriodBounds.utc(DateTime.utc(2026, 8));
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': [_response(_billingPage())],
          ..._legacyUsageEvents(wider),
        });
        await CursorPlatformClient(
          http: ProviderReportingHttp(transport: transport),
        ).fetchReports(adminApiKey: 'synthetic', period: wider);
        expect(transport.requests.last.method, 'GET');
        expect(transport.requests.last.uri.queryParameters, {
          'startTime': '2026-07-27T00:00:00.000Z',
          'endTime': '2026-08-01T00:00:00.000Z',
          'pageSize': '500',
        });
      },
    );

    for (final (name, pages) in <(String, List<String>)>[
      ('a non-object page', ['[]']),
      (
        'a missing item list',
        [
          jsonEncode({
            'pagination': {'hasMore': false},
          }),
        ],
      ),
      (
        'a non-list item list',
        [
          jsonEncode({
            'data': <String, Object?>{},
            'pagination': {'hasMore': false},
          }),
        ],
      ),
      (
        'a non-object item',
        [
          _billingPage(items: [1]),
        ],
      ),
      (
        'an oversized page',
        [_billingPage(items: List.filled(501, <String, Object?>{}))],
      ),
      (
        'missing pagination',
        [
          jsonEncode({'data': <Object?>[]}),
        ],
      ),
      (
        'non-object pagination',
        [
          jsonEncode({'data': <Object?>[], 'pagination': <Object?>[]}),
        ],
      ),
      ('a missing continuation flag', [_billingPage(pagination: {})]),
      (
        'a non-boolean continuation flag',
        [
          _billingPage(pagination: {'hasMore': 'false'}),
        ],
      ),
      (
        'a missing continuation cursor',
        [
          _billingPage(pagination: {'hasMore': true}),
        ],
      ),
      (
        'a null continuation cursor',
        [
          _billingPage(pagination: {'hasMore': true, 'nextCursor': null}),
        ],
      ),
      ('an empty continuation cursor', [_billingPage(nextCursor: '')]),
      (
        'a non-string continuation cursor',
        [
          _billingPage(pagination: {'hasMore': true, 'nextCursor': 1}),
        ],
      ),
      (
        'a terminal cursor',
        [
          _billingPage(
            pagination: {'hasMore': false, 'nextCursor': 'cursor-1'},
          ),
        ],
      ),
      (
        'a null terminal cursor',
        [
          _billingPage(pagination: {'hasMore': false, 'nextCursor': null}),
        ],
      ),
      (
        'a repeated cursor',
        [
          _billingPage(nextCursor: 'cursor-1'),
          _billingPage(nextCursor: 'cursor-1'),
        ],
      ),
      (
        'a continuation at the page cap',
        [
          for (var page = 1; page <= 100; page++)
            _billingPage(nextCursor: 'cursor-$page'),
        ],
      ),
    ]) {
      test('rejects billing pagination with $name', () async {
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': pages.map(_response).toList(),
          ..._legacyUsageEvents(period),
        });
        await expectLater(
          CursorPlatformClient(
            http: ProviderReportingHttp(transport: transport),
          ).fetchReports(adminApiKey: 'synthetic', period: period),
          throwsA(
            isA<ProviderReportingException>().having(
              (error) => error.failure,
              'failure',
              ProviderReportingFailure.invalidResponse,
            ),
          ),
        );
        expect(transport.requests, hasLength(1 + pages.length));
      });
    }

    for (final scenario in [
      (
        name: '403 to permission denied',
        responses: [
          const ProviderHttpResponse(
            statusCode: HttpStatus.forbidden,
            headers: {},
            body: '{}',
          ),
        ],
        failure: ProviderReportingFailure.permissionDenied,
        details: 'Cursor billing items · HTTP 403',
        delays: const <Duration>[],
      ),
      (
        name: '429 after a short retry to rate limited',
        responses: [
          const ProviderHttpResponse(
            statusCode: HttpStatus.tooManyRequests,
            headers: {'retry-after': '1'},
            body: '{}',
          ),
          const ProviderHttpResponse(
            statusCode: HttpStatus.tooManyRequests,
            headers: {'retry-after': '60'},
            body: '{}',
          ),
        ],
        failure: ProviderReportingFailure.rateLimited,
        details: 'Cursor billing items · HTTP 429',
        delays: const [Duration(seconds: 1)],
      ),
    ]) {
      test('maps billing ${scenario.name}', () async {
        final delays = <Duration>[];
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': scenario.responses,
          ..._legacyUsageEvents(period),
        });
        await expectLater(
          CursorPlatformClient(
            http: ProviderReportingHttp(
              transport: transport,
              delay: (duration) async => delays.add(duration),
            ),
          ).fetchReports(adminApiKey: 'synthetic', period: period),
          throwsA(
            isA<ProviderReportingException>()
                .having((error) => error.failure, 'failure', scenario.failure)
                .having((error) => error.details, 'details', scenario.details),
          ),
        );
        expect(delays, scenario.delays);
        expect(transport.requests, hasLength(1 + scenario.responses.length));
      });
    }
    test('maps a server error to unavailable', () async {
      final transport = _FakeTransport({
        '/teams/daily-usage-data': [
          const ProviderHttpResponse(
            statusCode: HttpStatus.internalServerError,
            headers: {},
            body: '{}',
          ),
        ],
      });
      final client = CursorPlatformClient(
        http: ProviderReportingHttp(transport: transport),
      );

      await expectLater(
        client.fetchReports(adminApiKey: 'secret-team-key', period: period),
        throwsA(
          isA<ProviderReportingException>().having(
            (error) => error.failure,
            'failure',
            ProviderReportingFailure.unavailable,
          ),
        ),
      );
    });
  });
}

String _billingPage({
  List<Object?> items = const [],
  String? nextCursor,
  Map<String, Object?>? pagination,
}) => jsonEncode({
  'data': items,
  'pagination':
      pagination ??
      {
        'hasMore': nextCursor != null,
        if (nextCursor != null) 'nextCursor': nextCursor,
      },
});

/// Terminal empty reply for the superseded usage-events request, so a client
/// that still sends it completes and fails on the billing assertions.
Map<String, List<ProviderHttpResponse>> _legacyUsageEvents(
  ReportPeriodBounds period,
) => {
  '/teams/filtered-usage-events': [
    _response(
      jsonEncode({
        'usageEvents': <Object?>[],
        'totalUsageEventsCount': 0,
        'pagination': {
          'numPages': 1,
          'currentPage': 1,
          'pageSize': 1000,
          'hasNextPage': false,
          'hasPreviousPage': false,
        },
        'period': {
          'startDate': period.requestStartMs,
          'endDate': period.endExclusiveMs - 1,
        },
      }),
    ),
  ],
};

ProviderHttpResponse _response(String body) {
  return ProviderHttpResponse(
    statusCode: HttpStatus.ok,
    headers: const {},
    body: body,
  );
}

String _page({bool hasMore = false, String? nextPage}) {
  return jsonEncode({
    'has_more': hasMore,
    'next_page': nextPage,
    'data': <Object>[],
  });
}

final class _FakeTransport implements ProviderHttpTransport {
  _FakeTransport(Map<String, List<ProviderHttpResponse>> responses)
    : _responses = {
        for (final entry in responses.entries)
          entry.key: List<ProviderHttpResponse>.from(entry.value),
      };

  final Map<String, List<ProviderHttpResponse>> _responses;
  final requests = <_Request>[];
  final requestBodies = <String?>[];

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    requests.add(_Request('GET', uri, Map.unmodifiable(headers)));
    requestBodies.add(null);
    return _take(uri);
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    requests.add(_Request('POST', uri, Map.unmodifiable(headers)));
    requestBodies.add(body);
    return _take(uri);
  }

  ProviderHttpResponse _take(Uri uri) {
    final responses = _responses[uri.path];
    if (responses == null || responses.isEmpty) {
      throw StateError('No response configured for ${uri.path}');
    }
    return responses.removeAt(0);
  }
}

final class _Request {
  const _Request(this.method, this.uri, this.headers);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
}
