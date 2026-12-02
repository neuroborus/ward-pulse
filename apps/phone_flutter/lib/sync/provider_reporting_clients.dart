import 'dart:convert';

import '../dashboard/dashboard_models.dart';
import '../providers/cursor_session_token.dart';
import '../providers/provider_connection.dart';
import 'provider_reporting.dart';
import 'report_period.dart';

final class AnthropicReportingClient {
  AnthropicReportingClient({ProviderReportingHttp? http, Uri? baseUri})
    : _http = http ?? ProviderReportingHttp(),
      _baseUri = baseUri ?? Uri.parse('https://api.anthropic.com');

  final ProviderReportingHttp _http;
  final Uri _baseUri;

  Future<({List<String> usage, List<String> costs})> fetchDailyReports({
    required String apiKey,
    required DateTime start,
    required DateTime end,
  }) async {
    if (validateAnthropicReportingKey(apiKey) != null) {
      throw const ProviderReportingException(
        ProviderReportingFailure.authentication,
        outcome: ConnectionReportingOutcome(
          connection: ProviderConnections.anthropicPlatform,
          category: ReportingOutcomeCategory.authenticationRejected,
          source: ReportingOutcomeSource.local,
        ),
      );
    }
    if (!start.isBefore(end))
      return (usage: const <String>[], costs: const <String>[]);

    final utcEnd = end.toUtc();
    final midnight = DateTime.utc(utcEnd.year, utcEnd.month, utcEnd.day);
    // Cost selection compares daily bucket ends, including today's next midnight.
    final costMidnight =
        utcEnd == midnight ? midnight : midnight.add(const Duration(days: 1));
    final costEnd = costMidnight.add(const Duration(seconds: 1));
    final usage = <String>[];
    if (start.isBefore(midnight)) {
      usage.addAll(
        await _fetchPages(
          path: '/v1/organizations/usage_report/messages',
          apiKey: apiKey,
          start: start,
          end: midnight,
          bucketWidth: '1d',
          limit: 31,
          groupByModel: true,
          label: 'Usage',
        ),
      );
    }
    usage.addAll(
      await _fetchPages(
        path: '/v1/organizations/usage_report/messages',
        apiKey: apiKey,
        start: start.isAfter(midnight) ? start : midnight,
        end: utcEnd,
        bucketWidth: '1m',
        limit: 1440,
        groupByModel: true,
        label: 'Usage',
      ),
    );
    final costs = await _fetchPages(
      path: '/v1/organizations/cost_report',
      apiKey: apiKey,
      start: start,
      end: costEnd,
      bucketWidth: '1d',
      limit: 31,
      groupByModel: false,
      label: 'Costs',
    );
    return (usage: List<String>.unmodifiable(usage), costs: costs);
  }

  Future<List<String>> _fetchPages({
    required String path,
    required String apiKey,
    required DateTime start,
    required DateTime end,
    required String bucketWidth,
    required int limit,
    required bool groupByModel,
    required String label,
  }) async {
    if (!start.isBefore(end)) return const [];

    final pages = <String>[];
    final seen = <String>{};
    String? cursor;

    do {
      final parameters = <String, dynamic>{
        'starting_at': start.toUtc().toIso8601String(),
        'ending_at': end.toUtc().toIso8601String(),
        'bucket_width': bucketWidth,
        'limit': '$limit',
        if (groupByModel) 'group_by[]': 'model',
        if (cursor != null) 'page': cursor,
      };
      final response = await _http.get(
        _baseUri.replace(path: path, queryParameters: parameters),
        headers: {'x-api-key': apiKey, 'anthropic-version': '2023-06-01'},
        label: label,
      );
      pages.add(response.body);
      final page = decodeReportObject(response.body);
      final hasMore = page['has_more'] == true;
      final next = page['next_page'];
      if (hasMore) {
        if (next is! String || next.isEmpty) {
          throw const ProviderReportingException(
            ProviderReportingFailure.invalidResponse,
            details: 'Invalid pagination cursor',
          );
        }
        cursor = next;
      } else {
        cursor = null;
      }
      if (cursor != null && !seen.add(cursor)) {
        throw const ProviderReportingException(
          ProviderReportingFailure.invalidResponse,
          details: 'Repeated pagination cursor',
        );
      }
    } while (cursor != null);

    return List.unmodifiable(pages);
  }
}

final class CursorPlanClient {
  CursorPlanClient({ProviderReportingHttp? http, Uri? baseUri})
    : _http = http ?? ProviderReportingHttp(),
      _baseUri = baseUri ?? Uri.parse('https://cursor.com');

  final ProviderReportingHttp _http;
  final Uri _baseUri;

  Future<String> fetchUsageSummary({required String sessionToken}) async {
    final response = await _http.get(
      _baseUri.replace(path: '/api/usage-summary'),
      headers: {'Cookie': '$cursorSessionCookieName=$sessionToken'},
      label: 'Cursor usage',
    );
    return response.body;
  }
}

final class CursorPlatformClient {
  CursorPlatformClient({ProviderReportingHttp? http, Uri? baseUri})
    : _http = http ?? ProviderReportingHttp(),
      _baseUri = baseUri ?? Uri.parse('https://api.cursor.com');

  /// Daily usage window kept in step with the dashboard usage history.
  static const _usageWindow = Duration(days: 14);

  static const _billingPageSize = 500;

  /// Stops runaway paging when a team reports an implausible page count.
  static const _maxBillingPages = 100;

  final ProviderReportingHttp _http;
  final Uri _baseUri;

  Future<({List<String> dailyUsage, List<String> billingItemPages})>
  fetchReports({
    required String adminApiKey,
    required ReportPeriodBounds period,
  }) async {
    final end = period.endExclusiveMs;
    final start = end - _usageWindow.inMilliseconds;
    final auth = encodeBasicAuth(adminApiKey);

    // Daily usage goes first: its known missing-scope reply classifies the key
    // before any billing request is made with it.
    final daily = await _http.post(
      _baseUri.replace(path: '/teams/daily-usage-data'),
      headers: {'Authorization': auth, 'Content-Type': 'application/json'},
      body: jsonEncode({'startDate': start, 'endDate': end}),
      label: 'Cursor daily usage',
    );
    final billing =
        period.requestStartMs < end
            ? await _fetchBillingItemPages(auth: auth, period: period)
            : const <String>[];
    return (dailyUsage: [daily.body], billingItemPages: billing);
  }

  /// The range starts at the earlier of Monday UTC and the month start, so it
  /// never exceeds Cursor's 31-day billing-items limit.
  Future<List<String>> _fetchBillingItemPages({
    required String auth,
    required ReportPeriodBounds period,
  }) async {
    String utc(int milliseconds) =>
        DateTime.fromMillisecondsSinceEpoch(
          milliseconds,
          isUtc: true,
        ).toIso8601String();
    final parameters = {
      'startTime': utc(period.requestStartMs),
      'endTime': utc(period.endExclusiveMs),
      'pageSize': '$_billingPageSize',
    };
    final pages = <String>[];
    final cursors = <String>{};
    String? cursor;

    for (var page = 1; page <= _maxBillingPages; page++) {
      final response = await _http.get(
        _baseUri.replace(
          path: '/v2/teams/billing-items',
          queryParameters: {
            ...parameters,
            if (cursor != null) 'cursor': cursor,
          },
        ),
        headers: {'Authorization': auth},
        label: 'Cursor billing items',
      );
      final body = decodeReportObject(response.body);
      final items = body['data'];
      final pagination = body['pagination'];
      if (items is! List ||
          items.length > _billingPageSize ||
          items.any((item) => item is! Map) ||
          pagination is! Map) {
        throw _invalidBillingPagination;
      }
      // Original page text travels to Rust, which owns item validation.
      pages.add(response.body);
      final hasMore = pagination['hasMore'];
      final next = pagination['nextCursor'];
      if (hasMore == false && !pagination.containsKey('nextCursor')) {
        return List.unmodifiable(pages);
      }
      if (hasMore != true ||
          next is! String ||
          next.isEmpty ||
          !cursors.add(next)) {
        throw _invalidBillingPagination;
      }
      cursor = next;
    }
    throw _invalidBillingPagination;
  }

  static const _invalidBillingPagination = ProviderReportingException(
    ProviderReportingFailure.invalidResponse,
    details: 'Invalid Cursor billing-item pagination',
  );
}
