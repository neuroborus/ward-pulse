import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show loadBudgetDeclarationsJson;

import '../dashboard/dashboard_models.dart';
import 'provider_connection.dart';

/// Source key of the bundled mock data, which has no Providers connection.
const mockBudgetSourceKey = 'mock.plan';

/// How far a source's reported spend reaches when it is captured.
enum BudgetSpendCoverage {
  /// Spend includes the in-progress UTC day.
  currentDay,

  /// Spend ends at the last completed UTC day; the current day is never
  /// reported.
  completedDays,
}

/// One exact normalized ID or the suffix of a report-defined window ID.
final class AllowanceId {
  const AllowanceId.exact(this.value) : isSuffix = false;
  const AllowanceId.suffix(this.value) : isSuffix = true;

  final String value;
  final bool isSuffix;

  bool matches(String id) => isSuffix ? id.endsWith(value) : id == value;
}

/// What one reporting source can contribute independently of its latest data.
final class BudgetDeclaration {
  BudgetDeclaration({
    required Iterable<String> periods,
    required this.spendCoverage,
    this.automaticPollMinimum,
    Iterable<AllowanceId> planAllowanceIds = const [],
    Iterable<AllowanceId> purchasedAllowanceIds = const [],
    this.supportsPrepaidWallet = false,
    this.phoneDailyCountAllowanceId,
    this.monthlyPurchasedAllowance,
    this.supportsUsageBuckets = false,
    this.supportsBucketCost = false,
    this.supportsTokens = false,
    this.supportsRequests = false,
    this.supportsUsageModelBreakdown = false,
    this.supportsDatedModelHistory = false,
    this.supportsCostModelBreakdown = false,
  }) : periods = List.unmodifiable(periods),
       planAllowanceIds = List.unmodifiable(planAllowanceIds),
       purchasedAllowanceIds = List.unmodifiable(purchasedAllowanceIds);

  /// [BudgetState.period] names in display order.
  final List<String> periods;
  final BudgetSpendCoverage spendCoverage;

  /// Null for sources without automatic polling.
  final Duration? automaticPollMinimum;
  final List<AllowanceId> planAllowanceIds;
  final List<AllowanceId> purchasedAllowanceIds;

  bool get supportsPlanAllowances => planAllowanceIds.isNotEmpty;
  bool get supportsPurchasedAllowances => purchasedAllowanceIds.isNotEmpty;

  final bool supportsPrepaidWallet;
  final String? phoneDailyCountAllowanceId;

  bool get isPhoneOnly =>
      supportsPrepaidWallet || phoneDailyCountAllowanceId != null;

  final ({String id, String label})? monthlyPurchasedAllowance;
  final bool supportsUsageBuckets;
  final bool supportsBucketCost;
  final bool supportsTokens;
  final bool supportsRequests;
  final bool supportsUsageModelBreakdown;
  final bool supportsDatedModelHistory;
  final bool supportsCostModelBreakdown;

  bool get supportsUsageHistory => supportsUsageBuckets || supportsBucketCost;

  bool get supportsModelBreakdown =>
      supportsUsageModelBreakdown || supportsCostModelBreakdown;

  bool supportsAllowance(AllowanceSource source, String id) {
    final patterns = switch (source) {
      AllowanceSource.plan => planAllowanceIds,
      AllowanceSource.purchased => purchasedAllowanceIds,
    };
    return patterns.any((pattern) => pattern.matches(id));
  }
}

/// Each source's [BudgetDeclaration], keyed by connection storage key.
///
/// The declaration alone decides which budget periods a source offers; current
/// data never adds or removes one.
final class BudgetDeclarations {
  BudgetDeclarations(Map<String, BudgetDeclaration> bySource)
    : _bySource = Map.unmodifiable(bySource);

  /// Shared per-isolate declaration feed for foreground and headless work.
  static BudgetDeclarations get current => debugOverride ?? _current;
  static final _current = BudgetDeclarations.fromJson(
    loadBudgetDeclarationsJson(),
  );

  @visibleForTesting
  static BudgetDeclarations? debugOverride;

  /// Parses `loadBudgetDeclarationsJson()` output.
  factory BudgetDeclarations.fromJson(String json) {
    final decoded = jsonDecode(json) as Map<String, dynamic>;
    return BudgetDeclarations({
      for (final MapEntry(:key, :value) in decoded.entries)
        key: _declarationFromJson(value as Map<String, dynamic>),
    });
  }

  final Map<String, BudgetDeclaration> _bySource;

  BudgetDeclaration? forSource(String? sourceKey) => _bySource[sourceKey];

  BudgetDeclaration? forAccount(ProviderSnapshot account) =>
      forSource(sourceKeyOf(account));

  bool isPhoneOnly(ProviderSnapshot account) =>
      forAccount(account)?.isPhoneOnly == true;

  AllowanceState? phoneDailyCountAllowanceOf(ProviderSnapshot account) {
    final id = forAccount(account)?.phoneDailyCountAllowanceId;
    if (id == null) return null;
    return account.allowances
        .where(
          (allowance) =>
              allowance.source == AllowanceSource.plan && allowance.id == id,
        )
        .firstOrNull;
  }

  /// Older unresolved accounts and historical unknown tokens can still show
  /// the data they carried, without receiving a source declaration or route.
  bool displaysLegacyReadings(ProviderSnapshot account) =>
      sourceKeyOf(account) == null &&
      (ProviderConnectionId.usesLegacyIdentity(account.provider) ||
          !ProviderConnectionId.values.any(
            (id) => id.wireProvider == account.provider,
          ));

  /// Historical Dashboard hints for an unresolved record have no routing authority.
  bool showsLegacyAllowances(ProviderSnapshot account) =>
      displaysLegacyReadings(account) &&
      (ProviderConnectionId.fromSnapshot(account.provider, null)?.kind ==
              ConnectionKind.plan ||
          account.allowances.isNotEmpty ||
          account.credits.isNotEmpty);

  Iterable<AllowanceState> allowancesOf(ProviderSnapshot account) {
    final declaration = forAccount(account);
    if (declaration == null) {
      return displaysLegacyReadings(account) ? account.allowances : const [];
    }
    return account.allowances.where(
      (allowance) =>
          declaration.supportsAllowance(allowance.source, allowance.id),
    );
  }

  /// Presentation metadata only. Unresolved data keeps its source and route.
  bool isMonthlyPurchasedAllowance(
    ProviderSnapshot account,
    AllowanceState allowance,
  ) {
    if (allowance.source != AllowanceSource.purchased) return false;
    final declaration =
        displaysLegacyReadings(account)
            ? forSource(legacyPlanSource(account.provider)?.storageKey)
            : forAccount(account);
    return allowance.id == declaration?.monthlyPurchasedAllowance?.id;
  }

  /// Historical Plan owner for display and saved legacy metric IDs.
  ProviderConnectionId? legacyPlanSource(String provider) =>
      ProviderConnectionId.values
          .where(
            (source) =>
                source.wireProvider == provider &&
                source.kind == ConnectionKind.plan,
          )
          .singleOrNull;

  /// Periods [sourceKey] declares; empty for an undeclared source.
  List<String> periodsOf(String sourceKey) =>
      _bySource[sourceKey]?.periods ?? const [];

  bool declares(String sourceKey, String period) =>
      periodsOf(sourceKey).contains(period);

  bool countsCompletedDays(String sourceKey) =>
      _bySource[sourceKey]?.spendCoverage == BudgetSpendCoverage.completedDays;

  Duration? automaticPollMinimumOf(String sourceKey) =>
      _bySource[sourceKey]?.automaticPollMinimum;

  /// The source whose declaration speaks for [account], or null.
  String? sourceKeyOf(ProviderSnapshot account) {
    if (account.provider == 'mock' &&
        (account.connection == null ||
            account.connection == mockBudgetSourceKey)) {
      return mockBudgetSourceKey;
    }
    return account.source?.storageKey;
  }
}

BudgetDeclaration _declarationFromJson(Map<String, dynamic> json) {
  final seconds = json['automaticPollMinimumSeconds'];
  bool hasBuckets(String key) {
    final buckets = json[key] as Map<String, dynamic>?;
    return buckets?['daily'] == true || buckets?['hourly'] == true;
  }

  Iterable<AllowanceId> allowanceIds(String key) sync* {
    for (final pattern in json[key] as List? ?? const []) {
      yield switch (pattern) {
        {'exact': final String id} => AllowanceId.exact(id),
        {'suffix': final String suffix} => AllowanceId.suffix(suffix),
        _ => throw FormatException('Invalid allowance ID pattern for $key'),
      };
    }
  }

  final purchased = json['purchasedAllowance'] as Map<String, dynamic>?;
  final monthlyPurchasedAllowance = switch (purchased) {
    {
      'kind': 'monthlyUsage',
      'id': final String id,
      'label': final String label,
    } =>
      (id: id, label: label),
    _ => null,
  };
  return BudgetDeclaration(
    periods: (json['periods'] as List).cast<String>(),
    spendCoverage: BudgetSpendCoverage.values.byName(
      json['spendCoverage'] as String,
    ),
    automaticPollMinimum:
        seconds is int && seconds > 0 ? Duration(seconds: seconds) : null,
    planAllowanceIds: allowanceIds('planAllowanceIds'),
    purchasedAllowanceIds: allowanceIds('purchasedAllowanceIds'),
    supportsPrepaidWallet: json['supportsPrepaidWallet'] == true,
    phoneDailyCountAllowanceId: json['phoneDailyCountAllowanceId'] as String?,
    monthlyPurchasedAllowance: monthlyPurchasedAllowance,
    supportsUsageBuckets: hasBuckets('usageBuckets'),
    supportsBucketCost: hasBuckets('costBuckets'),
    supportsTokens: json['supportsTokens'] == true,
    supportsRequests: json['supportsRequests'] == true,
    supportsUsageModelBreakdown: json['supportsUsageModelBreakdown'] == true,
    supportsDatedModelHistory: json['supportsDatedModelHistory'] == true,
    supportsCostModelBreakdown: json['supportsCostModelBreakdown'] == true,
  );
}

/// `Through YYYY-MM-DD UTC`: the last UTC day a completed-days source counted.
String budgetCoverageText(DateTime endExclusive) {
  final end = endExclusive.toUtc();
  final last = DateTime.utc(end.year, end.month, end.day - 1);
  String two(int value) => value.toString().padLeft(2, '0');
  return 'Through ${last.year}-${two(last.month)}-${two(last.day)} UTC';
}
