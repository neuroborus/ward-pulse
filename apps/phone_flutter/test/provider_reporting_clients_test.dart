import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/scoped_reporting_credential.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/gemini_monitoring.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:ward_pulse_phone/sync/report_period.dart';

import 'cursor_billing_test_support.dart';

void main() {
  const monitoringPath = '/v3/projects/project-example/timeSeries';
  test(
    'UserInfo verifies the selected account with the exact grant bearer',
    () async {
      const path = '/v1/userinfo';
      final transport = _FakeTransport({
        path: [
          _response(
            '{"email":"selected@example.invalid","email_verified":true,"sub":"subject"}',
          ),
        ],
      });
      final client = GeminiMonitoringClient(
        http: ProviderReportingHttp(transport: transport),
      );
      var confirmedAfterSend = false;
      final subject = await client.verifyAccount(
        accountId: 'Selected@example.invalid',
        accessToken: 'synthetic-grant',
        confirmCurrent: () async {
          confirmedAfterSend |= transport.requests.isNotEmpty;
        },
      );

      expect(subject, 'subject');
      expect(confirmedAfterSend, isTrue);
      final request = transport.requests.single;
      expect(request.method, 'GET');
      expect(
        request.uri,
        Uri.parse('https://openidconnect.googleapis.com/v1/userinfo'),
      );
      expect(request.headers, {'Authorization': 'Bearer synthetic-grant'});
    },
  );

  test(
    'UserInfo rejects missing or mismatched identity and redirect responses',
    () async {
      const path = '/v1/userinfo';
      for (final reply in [
        _response(
          '{"email":"other@example.invalid","email_verified":true,"sub":"subject"}',
        ),
        _response(
          '{"email":"selected@example.invalid","email_verified":false,"sub":"subject"}',
        ),
        _response(
          '{"email":"selected@example.invalid","email_verified":"true","sub":"subject"}',
        ),
        _response(
          '{"email":"selected@example.invalid","email_verified":true,"sub":""}',
        ),
        const ProviderHttpResponse(
          statusCode: HttpStatus.found,
          headers: {'location': 'https://other.example.invalid/userinfo'},
          body: '',
        ),
      ]) {
        final transport = _FakeTransport({
          path: [reply],
        });
        final client = GeminiMonitoringClient(
          http: ProviderReportingHttp(transport: transport),
        );
        await expectLater(
          client.verifyAccount(
            accountId: 'selected@example.invalid',
            accessToken: 'synthetic-grant',
            confirmCurrent: () async {},
          ),
          throwsA(isA<ProviderReportingException>()),
        );
        expect(transport.requests, hasLength(1));
      }
    },
  );

  test('Monitoring scopes each page to the same completed UTC range', () async {
    final transport = _FakeTransport({
      monitoringPath: [
        _response('{"nextPageToken":"next&cursor"}'),
        _response('{}'),
      ],
    });
    final requestedAt = DateTime.parse('2024-03-01T04:30:00+05:00');
    final retrievedAt = requestedAt.add(const Duration(hours: 1));
    final clock = [requestedAt, retrievedAt].iterator;
    final report = await GeminiMonitoringClient(
      http: ProviderReportingHttp(transport: transport),
      clock: () {
        clock.moveNext();
        return clock.current;
      },
    ).fetchReport(
      projectId: 'project-example',
      accessToken: 'synthetic-grant',
      confirmCurrent: () async {},
    );
    final requests = transport.requests;
    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(request.method, 'GET');
      expect(request.uri.scheme, 'https');
      expect(request.uri.host, 'monitoring.googleapis.com');
      expect(request.uri.path, monitoringPath);
      expect(request.headers, {'Authorization': 'Bearer synthetic-grant'});
      expect(
        request.uri.queryParameters,
        containsPair('interval.startTime', '2024-01-30T00:00:00.000Z'),
      );
      expect(
        request.uri.queryParameters,
        containsPair('interval.endTime', '2024-02-29T00:00:00.000Z'),
      );
      expect(
        request.uri.queryParameters,
        containsPair('aggregation.alignmentPeriod', '86400s'),
      );
      expect(
        request.uri.queryParameters,
        containsPair('aggregation.perSeriesAligner', 'ALIGN_SUM'),
      );
      expect(
        request.uri.queryParameters['filter'],
        'project = "project-example" AND '
        'resource.type = "consumed_api" AND '
        'resource.labels.service = "generativelanguage.googleapis.com" AND '
        'metric.type = "serviceruntime.googleapis.com/api/request_count"',
      );
    }
    expect(requests.first.uri.queryParameters, isNot(contains('pageToken')));
    expect(requests.last.uri.queryParameters['pageToken'], 'next&cursor');
    final envelope = jsonDecode(report) as Map<String, dynamic>;
    expect(envelope['requestedAtMicros'], requestedAt.microsecondsSinceEpoch);
    expect(envelope['retrievedAtMicros'], retrievedAt.microsecondsSinceEpoch);
    expect(envelope['pages'], [
      {'responseJson': '{"nextPageToken":"next&cursor"}'},
      {'pageToken': 'next&cursor', 'responseJson': '{}'},
    ]);
  });

  test(
    'Monitoring rejects repeated cursors and bounds retries across pages',
    () async {
      const limited = ProviderHttpResponse(
        statusCode: HttpStatus.tooManyRequests,
        headers: {'retry-after': '0'},
        body: '',
      );
      for (final (pages, expectedSends) in [
        (
          [
            _response('{"nextPageToken":"repeated"}'),
            _response('{"nextPageToken":"repeated"}'),
          ],
          2,
        ),
        (
          [
            for (var index = 0; index < 19; index++)
              _response(jsonEncode({'nextPageToken': 'page-$index'})),
            limited,
            _response('{}'),
          ],
          20,
        ),
      ]) {
        final transport = _FakeTransport({monitoringPath: pages});
        final client = GeminiMonitoringClient(
          http: ProviderReportingHttp(
            transport: transport,
            delay: (_) async {},
          ),
        );
        await expectLater(
          client.fetchReport(
            projectId: 'project-example',
            accessToken: 'synthetic-grant',
            confirmCurrent: () async {},
          ),
          throwsA(isA<ProviderReportingException>()),
        );
        expect(transport.requests, hasLength(expectedSends));
      }
    },
  );

  test(
    'workspace activity retries only the scoped GET with bounded waits',
    () async {
      const limited = ProviderHttpResponse(
        statusCode: HttpStatus.tooManyRequests,
        headers: {
          'retry-after': '1',
          'x-request-id': 'synthetic-management-key',
        },
        body: '',
      );
      final transport = _FakeTransport({
        '/api/v1/activity': [
          limited,
          limited,
          limited,
          _response('{"data":[]}'),
        ],
      });
      final waits = <Duration>[];
      var confirmations = 0;
      final client = OpenRouterReportingClient(
        http: ProviderReportingHttp(
          transport: transport,
          delay: (wait) async => waits.add(wait),
        ),
      );
      const credential = ScopedReportingCredential(
        scope: 'workspace&example',
        secret: 'synthetic-management-key',
      );
      await expectLater(
        client.fetchActivity(
          credential,
          confirmCurrent: () async {
            confirmations++;
          },
        ),
        throwsA(
          isA<ProviderReportingException>()
              .having(
                (error) => error.failure,
                'failure',
                ProviderReportingFailure.rateLimited,
              )
              .having(
                (error) => error.details,
                'details',
                'OpenRouter activity · HTTP 429',
              ),
        ),
      );
      expect(waits, [const Duration(seconds: 1), const Duration(seconds: 1)]);
      expect(transport.requests, hasLength(3));
      expect(confirmations, transport.requests.length);
      for (final request in transport.requests) {
        expect(request.method, 'GET');
        expect(request.uri.scheme, 'https');
        expect(request.uri.host, 'openrouter.ai');
        expect(request.uri.path, '/api/v1/activity');
        expect(request.uri.queryParameters, {
          'workspace_id': 'workspace&example',
          'group_by': 'workspace',
        });
        expect(request.headers, {
          'Authorization': 'Bearer synthetic-management-key',
        });
      }
    },
  );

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

  group('bounded reporting GET', () {
    final uri = Uri.https('example.test', '/billing');
    const deadline = Duration(seconds: 10);
    final unavailable = isA<ProviderReportingException>().having(
      (error) => error.failure,
      'failure',
      ProviderReportingFailure.unavailable,
    );

    for (final held in ['open', 'admission', 'headers']) {
      testWidgets('deadline cancels a held $held', (tester) async {
        final clock = tester.binding.clock;
        final started = clock.now();
        final gate = Completer<void>();
        final admission = _HeldAdmission();
        final body = _ControlledBody();
        final transport = _StreamingTransport((_) async {
          if (held == 'headers') await gate.future;
          return _streamResponse(body.stream);
        }, beforeOpen: held == 'open' ? () => gate.future : null);
        final operation = DataModeOperation(
          authority: admission,
          state: const DataModeState(
            installId: 'test',
            mode: DataMode.live,
            generation: 0,
          ),
          requestId: 'test',
        );
        Future<BoundedReportingResult> read() =>
            ProviderReportingHttp(transport: transport).getBounded(
              uri,
              headers: const {'Authorization': 'synthetic'},
              label: 'Synthetic billing',
              maxBytes: 64,
              elapsed: () => clock.now().difference(started),
              deadline: deadline,
              onDispatch: (_) {},
            );
        final pending = held == 'admission' ? operation.run(read) : read();
        bool discarded;
        try {
          await tester.pump();
          expect(transport.opens, 1);
          expect(admission.entries, held == 'admission' ? 1 : 0);
          await tester.pump(deadline);
          expect(await pending, ReportingReadLimit.deadline);
        } finally {
          // Keep the response or lease late even if a setup assertion fails.
          final remaining = deadline - clock.now().difference(started);
          if (remaining > Duration.zero) await tester.pump(remaining);
          gate.complete();
          admission.grant.complete('test-lease');
          await tester.pump();
          discarded = body.cancelled;
          await body.close(tester: tester);
        }
        expect(discarded, held == 'headers');
        expect(transport.aborts, 1);
        expect(transport.sends, held == 'headers' ? 1 : 0);
        expect(admission.exits, held == 'admission' ? ['test-lease'] : []);
      });
    }

    testWidgets('deadline releases the mode lease with a held pre-send check', (
      tester,
    ) async {
      final clock = tester.binding.clock;
      final started = clock.now();
      const setupTime = Duration(seconds: 4);
      final open = Completer<void>();
      final check = Completer<void>();
      var checking = false;
      final authority = MemoryDataModeAuthority();
      final operation = await authority.begin();
      final transport = _StreamingTransport(
        (_) async => throw StateError('Unexpected send.'),
        beforeOpen: () => open.future,
      );
      final pending = operation.run(
        () => ProviderReportingHttp(transport: transport).getBounded(
          uri,
          headers: const {},
          label: 'Synthetic activity',
          maxBytes: 64,
          elapsed: () => clock.now().difference(started),
          deadline: deadline,
          beforeDispatch: () {
            checking = true;
            return check.future;
          },
        ),
      );
      final finished = expectLater(
        pending,
        completion(ReportingReadLimit.deadline),
      );
      Future<DataModeSwitch>? switching;
      try {
        await tester.pump(setupTime);
        open.complete();
        await tester.pump();
        expect(checking, isTrue);
        expect(authority.openLeases, 1);
        switching = authority.switchTo(DataMode.demo);
        await tester.pump();
        expect(authority.state.mode, DataMode.live);

        await tester.pump(deadline - setupTime);
        await finished;
        expect(authority.openLeases, 0);
        expect(authority.state.mode, DataMode.demo);
        expect((await switching).state.mode, DataMode.demo);
        expect(check.isCompleted, isFalse);
      } finally {
        final remaining = deadline - clock.now().difference(started);
        if (remaining > Duration.zero) await tester.pump(remaining);
        if (!open.isCompleted) open.complete();
        check.complete();
        await tester.pump();
        await switching;
        await finished;
      }
      expect(transport.aborts, 1);
      expect(transport.sends, 0);
    });

    for (final (seconds, status, expected) in [
      (10, HttpStatus.ok, ReportingReadLimit.deadline),
      (30, HttpStatus.ok, ReportingReadLimit.deadline),
      (31, HttpStatus.ok, throwsA(unavailable)),
      (10, HttpStatus.unauthorized, throwsA(unavailable)),
      (
        0,
        HttpStatus.forbidden,
        throwsA(
          isA<ProviderReportingException>().having(
            (error) => error.failure,
            'failure',
            ProviderReportingFailure.permissionDenied,
          ),
        ),
      ),
      (
        0,
        HttpStatus.tooManyRequests,
        throwsA(
          isA<ProviderReportingException>().having(
            (error) => error.failure,
            'failure',
            ProviderReportingFailure.rateLimited,
          ),
        ),
      ),
    ]) {
      testWidgets('classifies held HTTP $status body at ${seconds}s', (
        tester,
      ) async {
        final clock = tester.binding.clock;
        final started = clock.now();
        final body = _ControlledBody();
        final transport = _StreamingTransport(
          (_) async => _streamResponse(body.stream, status: status),
        );
        final result = ProviderReportingHttp(transport: transport).getBounded(
          uri,
          headers: const {},
          label: 'Synthetic billing',
          maxBytes: 64,
          elapsed: () => clock.now().difference(started),
          deadline: Duration(seconds: seconds == 0 ? 10 : seconds),
          onDispatch: (_) {},
        );
        final observed = expectLater(
          result,
          expected is ReportingReadLimit ? completion(expected) : expected,
        );
        try {
          await tester.pump();
          if (seconds > 0) {
            expect(body.cancelled, isFalse);
            await tester.pump(Duration(seconds: min(seconds, 30)));
          }
          expect(body.cancelled, isTrue);
          await observed;
        } finally {
          await body.close(tester: tester);
        }
      });
    }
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
          for (var page = 3; page < 100; page++)
            _billingPage(nextCursor: 'cursor-$page'),
          _billingPage(),
        ];
        var elapsed = Duration.zero;
        final starts = <Duration>[];
        final transport = _FakeTransport(
          {
            '/teams/daily-usage-data': [_response('{"data":[]}')],
            '/v2/teams/billing-items': pages.map(_response).toList(),
            ..._legacyUsageEvents(captured),
          },
          onGet: () {
            starts.add(elapsed);
            elapsed += const Duration(seconds: 1);
          },
        );
        final reports = await CursorPlatformClient(
          http: ProviderReportingHttp(transport: transport),
          monotonicElapsed: () => elapsed,
          delay: (wait) async {
            elapsed += wait;
          },
        ).fetchReports(adminApiKey: apiKey, period: captured);
        expect(reports.dailyUsage, ['{"data":[]}']);
        expect(reports.billingItemPages, pages);
        expect(reports.billingStop, isNull);
        expect(
          transport.requests.map(
            (request) => (request.method, request.uri.path),
          ),
          [
            ('POST', '/teams/daily-usage-data'),
            for (var page = 0; page < 100; page++)
              ('GET', '/v2/teams/billing-items'),
          ],
        );
        expect(starts, [
          for (var index = 0; index < 100; index++)
            Duration(milliseconds: 1100 * index),
        ]);
        expect(elapsed, const Duration(milliseconds: 109900));
        expect(elapsed, lessThan(const Duration(seconds: 150)));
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
            for (var index = 0; index < 100; index++)
              {
                'startTime': ['2026-07-01T00:00:00.000Z'],
                'endTime': ['2026-07-19T12:34:56.789Z'],
                'pageSize': ['500'],
                if (index > 0) 'cursor': ['cursor-$index'],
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
          expect(reports.dailyUsage, ['{"data":[]}']);
          expect(reports.billingItemPages, isEmpty);
          expect(reports.billingStop, isNull);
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
    ]) {
      test('rejects billing pagination with $name', () async {
        var elapsed = Duration.zero;
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': pages.map(_response).toList(),
          ..._legacyUsageEvents(period),
        });
        await expectLater(
          CursorPlatformClient(
            http: ProviderReportingHttp(transport: transport),
            monotonicElapsed: () => elapsed,
            delay: (wait) async {
              elapsed += wait;
            },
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

    test('returns daily usage on first billing 429 without retrying', () async {
      final delays = <Duration>[];
      final transport = _FakeTransport({
        '/teams/daily-usage-data': [_response('{"data":[]}')],
        '/v2/teams/billing-items': [
          const ProviderHttpResponse(
            statusCode: HttpStatus.tooManyRequests,
            headers: {'retry-after': '1'},
            body: '{}',
          ),
        ],
      });
      final reports = await CursorPlatformClient(
        http: ProviderReportingHttp(
          transport: transport,
          delay: (duration) async => delays.add(duration),
        ),
        delay: (duration) async => delays.add(duration),
      ).fetchReports(adminApiKey: 'synthetic', period: period);
      expect(reports.dailyUsage, ['{"data":[]}']);
      expect(reports.billingItemPages, isEmpty);
      expect(reports.billingStop, CursorBillingStop.rateLimited);
      expect(delays, isEmpty);
      expect(transport.requests.map((request) => request.method), [
        'POST',
        'GET',
      ]);
    });

    for (final (name, status, body, failure) in [
      (
        'denies access on HTTP 403',
        HttpStatus.forbidden,
        '{}',
        ProviderReportingFailure.permissionDenied,
      ),
      (
        'denies access on a readable missing-scope HTTP 401',
        HttpStatus.unauthorized,
        jsonEncode({'message': missingScope}),
        ProviderReportingFailure.permissionDenied,
      ),
      (
        'rejects authentication on a readable invalid-key HTTP 401',
        HttpStatus.unauthorized,
        jsonEncode({'message': invalidKey}),
        ProviderReportingFailure.authentication,
      ),
      for (final (description, body) in [
        ('malformed JSON', '{'),
        ('no message', '{}'),
        ('a non-string message', '{"message":42}'),
        ('a blank message', '{"message":" "}'),
      ])
        (
          'reports unavailable on HTTP 401 with $description',
          HttpStatus.unauthorized,
          body,
          ProviderReportingFailure.unavailable,
        ),
    ]) {
      test('billing $name', () async {
        final transport = _FakeTransport({
          '/teams/daily-usage-data': [_response('{"data":[]}')],
          '/v2/teams/billing-items': [
            ProviderHttpResponse(
              statusCode: status,
              headers: const {},
              body: body,
            ),
          ],
        });
        await expectLater(
          CursorPlatformClient(
            http: ProviderReportingHttp(transport: transport),
          ).fetchReports(adminApiKey: 'synthetic', period: period),
          throwsA(
            isA<ProviderReportingException>().having(
              (error) => error.failure,
              'failure',
              failure,
            ),
          ),
        );
        expect(transport.requests, hasLength(2));
      });
    }

    test('stops and cancels an oversized first billing body', () async {
      final body = _ControlledBody()..add(Uint8List(1024 * 1024 + 1));
      final transport = _StreamingTransport(
        (_) async => _streamResponse(body.stream),
      );
      try {
        final reports = await CursorPlatformClient(
          http: ProviderReportingHttp(transport: transport),
        ).fetchReports(adminApiKey: 'synthetic', period: period);
        expect(reports.dailyUsage, ['{"data":[]}']);
        expect(reports.billingItemPages, isEmpty);
        expect(reports.billingStop, CursorBillingStop.workLimit);
        expect(transport.sends, 1);
        expect(body.cancelled, isTrue);
      } finally {
        await body.close();
      }
    });

    test(
      'counts bytes across pages and retains the validated prefix',
      () async {
        var elapsed = Duration.zero;
        var page = 0;
        final transport = _StreamingTransport((_) async {
          final json = _billingPage(nextCursor: 'cursor-${++page}');
          final body = page <= 16 ? json.padRight(1024 * 1024 - 1) : json;
          return _streamResponse(Stream.value(utf8.encode(body)));
        });
        final reports = await CursorPlatformClient(
          http: ProviderReportingHttp(transport: transport),
          monotonicElapsed: () => elapsed,
          delay: (wait) async {
            elapsed += wait;
          },
        ).fetchReports(adminApiKey: 'synthetic', period: period);
        expect(reports.billingStop, CursorBillingStop.workLimit);
        expect(reports.dailyUsage, ['{"data":[]}']);
        expect(reports.billingItemPages, hasLength(16));
        expect(transport.sends, 17);
      },
    );

    testWidgets('billing deadline keeps daily history and the page prefix', (
      tester,
    ) async {
      const billingDeadline = Duration(seconds: 150);
      final clock = tester.binding.clock;
      final started = clock.now();
      final daily = Completer<ProviderHttpResponse>();
      final stalled = _ControlledBody();
      final prefix = [
        for (var index = 1; index <= 5; index++)
          _billingPage(nextCursor: 'cursor-$index'),
      ];
      var index = 0;
      final transport = _StreamingTransport((_) async {
        if (index == prefix.length) return _streamResponse(stalled.stream);
        final page = prefix[index++];
        await Future<void>.delayed(const Duration(seconds: 29));
        return _streamResponse(Stream.value(utf8.encode(page)));
      }, daily: daily.future);
      final result = CursorPlatformClient(
        http: ProviderReportingHttp(transport: transport),
        monotonicElapsed: () => clock.now().difference(started),
      ).fetchReports(adminApiKey: 'synthetic', period: period);
      try {
        // The daily response does not spend any of billing's 150 seconds.
        await tester.pump(const Duration(seconds: 20));
        expect(transport.opens, 0);
        daily.complete(_response('{"data":[]}'));
        await tester.pump();
        for (var page = 0; page < prefix.length; page++) {
          await tester.pump(const Duration(seconds: 29));
        }
        expect(transport.sends, 6);
        expect(stalled.listened, isTrue);
        expect(stalled.cancelled, isFalse);
        await tester.pump(const Duration(seconds: 5));
        expect(stalled.cancelled, isTrue);
        final reports = await result;
        expect(reports.dailyUsage, ['{"data":[]}']);
        expect(reports.billingItemPages, prefix);
        expect(reports.billingStop, CursorBillingStop.workLimit);
      } finally {
        if (!daily.isCompleted) daily.complete(_response('{"data":[]}'));
        if (!stalled.cancelled) {
          // Retire outstanding page work even if an earlier assertion fails.
          await tester.pump();
          await tester.pump(billingDeadline);
        }
        await stalled.close(tester: tester);
      }
    });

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

ProviderStreamResponse _streamResponse(
  Stream<List<int>> body, {
  int status = HttpStatus.ok,
}) => (statusCode: status, headers: const {}, body: body);

final class _ControlledBody {
  _ControlledBody() {
    // Create the completion future in this test's zone, before cancellation
    // can make the controller use a shared future from another zone.
    unawaited(_controller.done);
  }

  bool listened = false;
  bool cancelled = false;
  late final _controller = StreamController<List<int>>(
    onListen: () {
      listened = true;
    },
    onCancel: () {
      cancelled = true;
    },
  );

  Stream<List<int>> get stream => _controller.stream;

  void add(List<int> bytes) => _controller.add(bytes);

  Future<void> close({WidgetTester? tester}) async {
    if (!listened) stream.listen(null);
    var completed = false;
    final closing = _controller.close().then<void>((_) {
      completed = true;
    });
    // Closing this controller only needs microtasks. Drain them and fail if
    // closure is still pending, since awaiting it could stall a widget test.
    if (tester == null) {
      await Future<void>(() {});
    } else {
      await tester.pump();
    }
    expect(
      completed,
      isTrue,
      reason: 'Controlled response body did not close.',
    );
    await closing;
  }
}

final class _StreamingTransport implements ProviderStreamingHttpTransport {
  _StreamingTransport(this.reply, {this.beforeOpen, this.daily});

  final Future<ProviderStreamResponse> Function(Uri) reply;
  final Future<void> Function()? beforeOpen;
  final Future<ProviderHttpResponse>? daily;
  int opens = 0;
  int sends = 0;
  int aborts = 0;

  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async {
    opens++;
    await beforeOpen?.call();
    return (
      send: (_) {
        sends++;
        return reply(uri);
      },
      abort: () {
        aborts++;
      },
    );
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async => daily == null ? _response('{"data":[]}') : await daily!;

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async => throw StateError('Expected a streaming GET.');
}

final class _HeldAdmission extends Fake implements DataModeAuthority {
  final grant = Completer<String>();
  final exits = <String>[];
  int entries = 0;

  @override
  Future<String?> enter(int generation, {bool settlement = false}) {
    entries++;
    return grant.future;
  }

  @override
  Future<void> exit(String lease, {bool unresolved = false}) async {
    exits.add(lease);
  }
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

final class _FakeTransport with BufferedReportingTestTransport {
  _FakeTransport(
    Map<String, List<ProviderHttpResponse>> responses, {
    this.onGet,
  }) : _responses = {
         for (final entry in responses.entries)
           entry.key: List<ProviderHttpResponse>.from(entry.value),
       };

  final Map<String, List<ProviderHttpResponse>> _responses;
  final void Function()? onGet;
  final requests = <_Request>[];
  final requestBodies = <String?>[];

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    requests.add(_Request('GET', uri, Map.unmodifiable(headers)));
    requestBodies.add(null);
    onGet?.call();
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
