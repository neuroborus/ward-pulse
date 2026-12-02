import 'dart:convert';

import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';

/// Adapts small in-memory test replies to the opt-in GET transport.
mixin BufferedReportingTestTransport implements ProviderStreamingHttpTransport {
  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async => (
    send: (headers) async {
      final response = await get(uri, headers: headers);
      return (
        statusCode: response.statusCode,
        headers: response.headers,
        body: Stream.value(utf8.encode(response.body)),
      );
    },
    abort: () {},
  );
}

/// Daily requests and a billed item before a continuing or terminal ledger.
final class SyntheticCursorBillingTransport
    with BufferedReportingTestTransport {
  SyntheticCursorBillingTransport(
    this.capturedAt, {
    this.complete = false,
    this.includedRequests = 8,
  });

  final DateTime capturedAt;
  final bool complete;
  final int includedRequests;
  int dailyRequests = 0;
  int billingRequests = 0;
  Duration elapsed = Duration.zero;

  CursorPlatformClient client() => CursorPlatformClient(
    http: ProviderReportingHttp(transport: this),
    monotonicElapsed: () => elapsed,
    delay: (wait) async {
      elapsed += wait;
    },
  );

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path != '/teams/daily-usage-data' || dailyRequests++ != 0) {
      throw StateError('Unexpected synthetic daily request');
    }
    return _json({
      'data': [
        {
          'day': capturedAt.toIso8601String().substring(0, 10),
          'subscriptionIncludedReqs': includedRequests,
          'usageBasedReqs': 2,
          'apiKeyReqs': 1,
        },
      ],
    });
  }

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    if (uri.path != '/v2/teams/billing-items' ||
        billingRequests >= (complete ? 1 : 100)) {
      throw StateError('Unexpected synthetic billing request');
    }
    final page = ++billingRequests;
    final billedAt = capturedAt.subtract(const Duration(minutes: 1));
    return _json({
      'data': [
        if (page == 1)
          {
            'eventTime': billedAt.toIso8601String(),
            'chargeCategory': 'usage',
            'pricing': {'currency': 'USD', 'contracted': '99.00'},
          },
      ],
      'pagination': {
        'hasMore': !complete,
        if (!complete) 'nextCursor': 'synthetic-$page',
      },
    });
  }

  static ProviderHttpResponse _json(Object body) => ProviderHttpResponse(
    statusCode: 200,
    headers: const {},
    body: jsonEncode(body),
  );
}
