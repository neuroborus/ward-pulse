part of 'provider_connections_test.dart';

const _gemini = ProviderConnectionId.googleGeminiApiPlatform;
const _geminiAccount = 'gemini-fixture@example.invalid';
const _geminiSubject = 'synthetic-google-subject';
const _geminiBearer = 'synthetic-gemini-grant';
const _geminiProject = 'project-example';
const _replacementProject = 'project-replacement';
const _geminiUpdated = 'Gemini API report updated';
const _geminiUnavailable = 'Gemini API monitoring unavailable';
const _providerTestFrame = ValueKey('provider-test-frame');

enum _GeminiActionStatus { notStarted, pending, completed, cancelled, failed }

final class _GeminiCases {
  _GeminiCases(
    WidgetTester tester,
    this.store,
    this.cache,
    this.transport,
    this.now,
    this.cases,
    this.capture,
    this.siblingTraffic,
    this.workspaceTransport,
    this.reportData,
  ) : ui = _ProviderUi(tester, store, source: _gemini, title: 'Gemini API');

  static const _control = MethodChannel(
    'app.wardpulse/provider_connection_test/gemini',
  );

  final _ProviderUi ui;
  final SecureProviderCredentialStore store;
  final ConnectionSnapshotCache cache;
  final _GeminiTransport transport;
  final DateTime now;
  final List<String> cases;
  final Future<void> Function(String) capture;
  final ({int opens, int sends}) Function() siblingTraffic;
  final _TestTransport workspaceTransport;
  final Map<String, dynamic> reportData;
  late final _siblingBaseline = siblingTraffic();

  WidgetTester get tester => ui.tester;

  Future<Map<String, int>> run(String phase) async {
    final siblingBaseline = _siblingBaseline;
    final isSave = phase == 'save';
    if (!isSave) await _expectStartupCache();
    final startupTraffic = transport.requests.length;
    expect(startupTraffic, 0);
    if (!isSave) cases.add('gemini-startup-cache');
    await _seedSibling();
    final int syntheticTraffic;
    try {
      syntheticTraffic = isSave ? await _connect() : await _relaunch();
      _expectSiblingQuiet();
    } finally {
      await store.deleteSecret(_workspace);
    }
    expect(transport.bearers, everyElement('Bearer $_geminiBearer'));
    await _expectNoStoredBearer();
    return {
      'geminiRequests': transport.requests.length,
      'geminiStartupRequests': startupTraffic,
      'geminiSyntheticRequests': syntheticTraffic,
      'geminiSiblingRequests': siblingTraffic().sends - siblingBaseline.sends,
    };
  }

  Future<void> _seedSibling() async {
    // An ordinary Live load would fetch Workspace for this eligible key.
    // Install it after the legacy cases have recorded their own traffic.
    const key = 'synthetic-sibling-key';
    expect(await store.readSecret(_workspace), isNull);
    workspaceTransport.expectKey(key);
    workspaceTransport.respond = () async => _response(403);
    await store.writeSecret(
      _workspace,
      const ScopedReportingCredential(
        scope: _workspaceScope,
        secret: key,
      ).encode(),
    );
  }

  void _expectSiblingQuiet() => expect(siblingTraffic(), _siblingBaseline);

  Future<int> _connect() async {
    expect(await store.readSecret(_gemini), isNull);
    await _choose('Connect', _geminiProject, confirm: false);
    await _ready('Connect');
    _expectSiblingQuiet();
    expect((await _state())['authorizations'], 0);
    expect(await store.readSecret(_gemini), isNull);
    _expectRequests(0, []);

    await _configure(replayChooser: true, denyConsent: true);
    await _choose(
      'Connect',
      _geminiProject,
      confirm: true,
      verifyReplayedResult: true,
    );
    await _ready('Connect');
    _expectSiblingQuiet();
    final denied = await _state();
    expect(denied['consents'], 1);
    expect(await store.readSecret(_gemini), isNull);
    expect((await cache.capture()).record, isNull);
    _expectQuiet();
    _expectRequests(0, []);
    cases.add('gemini-cancel-deny-and-duplicate-result');

    transport.userEmail = 'other-fixture@example.invalid';
    await _choose('Connect', _geminiProject, confirm: true);
    await _feedback(_geminiUnavailable);
    await _ready('Connect');
    _expectSiblingQuiet();
    expect(await store.readSecret(_gemini), isNull);
    expect((await cache.capture()).record, isNull);
    _expectRequests(0, [_GeminiTransport.userInfo]);
    cases.add('gemini-account-mismatch');

    transport.userEmail = _geminiAccount;
    await _choose('Connect', _geminiProject, confirm: true);
    await _feedback(_geminiUpdated);
    _expectRequests(1, _reportRequests(_geminiProject));
    expect((await _state())['lastAccount'], _geminiAccount);
    await _expectSelection(_geminiProject);
    await _expectChart(11);
    _expectSiblingQuiet();
    cases.add('gemini-connect-request-history');
    return 0;
  }

  Future<void> _expectStartupCache() async {
    await _expectSelection(_geminiProject);
    await ui._tab('Dashboard');
    final dashboard = find.byType(DashboardScreen);
    final retrievedAt = DateTime.utc(2024, 3, 1, 0, 4);
    final january31 = DateTime.utc(2024, 1, 31);
    DashboardSnapshot? snapshot;
    ProviderSnapshot? report;
    int? januaryRequests;
    // Seeding Workspace can retire a reconciliation that captured its
    // absence. Wait for Dashboard to accept the Plan deletion first.
    await ui._until(
      () {
        snapshot =
            dashboard.evaluate().length == 1
                ? tester.widget<DashboardScreen>(dashboard).snapshot
                : null;
        final accounts = snapshot?.accounts ?? const <ProviderSnapshot>[];
        report =
            accounts.where((account) => account.source == _gemini).singleOrNull;
        januaryRequests =
            report?.buckets
                .where((bucket) => bucket.startAt == january31)
                .singleOrNull
                ?.requests;
        return snapshot != null &&
            accounts.every((account) => account.source != _plan) &&
            report?.lastSuccessfulSyncAt == retrievedAt &&
            januaryRequests == 11;
      },
      'Dashboard accepts the persisted Gemini report after Plan deletion.',
      timeoutFacts: () {
        final accounts = snapshot?.accounts;
        final hasPlan = accounts?.any((account) => account.source == _plan);
        final hasWorkspace = accounts?.any(
          (account) => account.source == _workspace,
        );
        return 'Dashboard mounted: ${snapshot != null}. '
            'Plan report present: $hasPlan. '
            'Workspace report present: $hasWorkspace. '
            'Gemini report present: ${report != null}. '
            'Gemini retrieval time: ${report?.lastSuccessfulSyncAt}. '
            'Gemini January 31 requests: $januaryRequests. '
            'Gemini HTTP requests: ${transport.requests.length}.';
      },
    );
  }

  Future<int> _relaunch() async {
    await _press('Refresh');
    await _feedback(_geminiUpdated);
    expect((await _state())['lastAccount'], _geminiAccount);
    _expectRequests(0, _reportRequests(_geminiProject));
    await _expectChart(17);
    _expectSiblingQuiet();
    cases.add('gemini-refresh-request-history');

    final saved = await cache.capture();
    final row = saved.record!;
    final savedVersion = saved.version!;
    await _choose('Reconnect', _replacementProject, confirm: false);
    await _ready('Refresh');
    await _expectSelection(_geminiProject);
    expect((await cache.capture()).record?.rowId, row.rowId);
    _expectQuiet();
    _expectSiblingQuiet();
    _expectRequests(3, []);
    cases.add('gemini-canceled-replacement-keeps-report');

    transport.monitoringStatus = 403;
    await _press('Refresh');
    await _feedback(_geminiUnavailable);
    _expectRequests(3, [
      _GeminiTransport.userInfo,
      _GeminiTransport.monitoring(_geminiProject),
    ]);
    final stale = await _dashboardReport(
      status: ProviderStatus.stale,
      retrievedAt: now,
    );
    expect(stale.buckets.first.requests, 17);
    _expectSiblingQuiet();
    transport.monitoringStatus = 200;
    cases.add('gemini-same-scope-failure-keeps-report');

    await _holdRefresh();
    final beforeModes = await _state();
    _expectSiblingQuiet();
    // Returning to Live normally loads the full repository. Let it settle
    // before installing the probe again for the remaining explicit actions.
    await store.deleteSecret(_workspace);
    await ui.toggleMode('Demo mode', true);
    await _expectSyntheticProviders();
    await _control.invokeMethod<void>('releaseAuthorization');
    await ui.toggleMode('Mock data', true);
    await _expectSyntheticProviders();
    await ui.toggleMode('Mock data', false);
    await ui.expectDashboardAccount(_gemini);
    await _seedSibling();
    expect((await _state())['consentLaunches'], beforeModes['consentLaunches']);
    await _expectSelection(_geminiProject);
    expect(
      (await cache.capture())
          .record
          ?.snapshot
          .accounts
          .single
          .lastSuccessfulSyncAt,
      now,
    );
    _expectQuiet();
    final syntheticTraffic = transport.requests.length - 5;
    expect(syntheticTraffic, 0);
    cases.add('gemini-mode-retirement-no-requests');

    await _expectReplacementMismatch(savedVersion);
    cases.add('gemini-replacement-retires-report-before-project-mismatch');

    transport.responseProject = _replacementProject;
    await _press('Refresh');
    await _feedback(_geminiUpdated);
    _expectRequests(8, _reportRequests(_replacementProject));
    await _expectSelection(_replacementProject);
    expect((await cache.capture()).record, isNotNull);
    await _dashboardReport(status: ProviderStatus.ok, retrievedAt: now);
    _expectSiblingQuiet();
    await _holdRefresh();
    final beforeDisconnect = await _state();
    _expectSiblingQuiet();
    await _press('Disconnect');
    await _ready('Connect');
    await _control.invokeMethod<void>('releaseAuthorization');
    expect(
      (await _state())['consentLaunches'],
      beforeDisconnect['consentLaunches'],
    );
    expect(await store.readSecret(_gemini), isNull);
    expect((await cache.capture()).record, isNull);
    _expectQuiet();
    _expectRequests(11, []);
    await _expectNoDashboardReport();
    _expectSiblingQuiet();
    cases.add('gemini-disconnect-retires-pending-action-and-report');
    return syntheticTraffic;
  }

  Future<void> _expectReplacementMismatch(
    CredentialVersion savedVersion,
  ) async {
    // Both fixture pages still name the previous project. Observe the verified
    // replacement and retired report at dispatch, before returning either page.
    const previouslySent = 5;
    final expected = _reportRequests(_replacementProject);
    final previouslyCompleted = transport.completedReplies.length;
    final row = find.byType(GeminiMonitoringRow, skipOffstage: false);
    State<GeminiMonitoringRow>? initiatingRow;
    GeminiMonitoringAction? action;
    var actionStatus = _GeminiActionStatus.notStarted;
    var probeEntered = false;
    var probeExited = false;
    var verifiedReplacement = false;
    var cacheVersionRetired = false;
    var retiredCacheEmpty = false;
    var feedbackShown = false;

    void observeAction(Future<DashboardSnapshot> result) {
      actionStatus = _GeminiActionStatus.pending;
      unawaited(
        result.then<void>(
          (_) => actionStatus = _GeminiActionStatus.completed,
          onError: (Object error, StackTrace _) {
            actionStatus =
                error is GeminiMonitoringCancelled
                    ? _GeminiActionStatus.cancelled
                    : _GeminiActionStatus.failed;
          },
        ),
      );
    }

    Map<String, Object> facts() {
      final initiating = initiatingRow;
      final current = row.evaluate();
      final sends = transport.requests.skip(previouslySent);
      final replies = transport.completedReplies.skip(previouslyCompleted);
      final scopedMonitoring = expected.skip(1);
      return {
        'initiatingRowCaptured': initiating != null,
        'initiatingRowMounted': initiating?.mounted ?? false,
        'currentRowsMounted':
            current.where((element) => element.mounted).length,
        'initiatingRowIsCurrent':
            initiating != null &&
            initiating.mounted &&
            current.contains(initiating.context),
        'actionStatus': actionStatus.name,
        'totalSends': sends.length,
        'userInfoSends': sends.where((uri) => uri == expected.first).length,
        'userInfoRepliesCompleted':
            replies.where((uri) => uri == expected.first).length,
        'scopedMonitoringSends': sends.where(scopedMonitoring.contains).length,
        'scopedMonitoringRepliesCompleted':
            replies.where(scopedMonitoring.contains).length,
        'firstPageProbeEntered': probeEntered,
        'firstPageProbeExited': probeExited,
        'verifiedReplacementAtDispatch': verifiedReplacement,
        'cacheVersionRetiredAtDispatch': cacheVersionRetired,
        'retiredCacheEmptyAtDispatch': retiredCacheEmpty,
        'monitoringFixtureStatus': transport.monitoringStatus,
        'feedbackShown': feedbackShown,
      };
    }

    transport.beforeFirstPage = () async {
      probeEntered = true;
      try {
        final atDispatch = await cache.capture(forSelection: true);
        final version = atDispatch.version;
        cacheVersionRetired =
            version != null && !version.sameCache(savedVersion);
        retiredCacheEmpty =
            atDispatch.order != null && atDispatch.record == null;
        final encoded = await store.readSecret(_gemini);
        final selection = encoded == null ? null : jsonDecode(encoded);
        verifiedReplacement =
            selection is Map<String, dynamic> &&
            mapEquals(selection, _selection(_replacementProject));
      } finally {
        probeExited = true;
      }
    };
    try {
      await _choose(
        'Reconnect',
        _replacementProject,
        confirm: true,
        onReady: (button) {
          initiatingRow = tester.state<State<GeminiMonitoringRow>>(
            find.ancestor(of: button, matching: row),
          );
          action =
              tester
                  .widget<ProvidersScreen>(ui._providers)
                  .geminiMonitoringAction!;
          action!.onInvocation = observeAction;
        },
      );
      await _feedback(
        _geminiUnavailable,
        timeoutFacts: () {
          final atTimeout = facts();
          reportData['geminiReplacement'] = atTimeout;
          return jsonEncode(atTimeout);
        },
      );
      feedbackShown = true;
    } finally {
      transport.beforeFirstPage = null;
      action?.onInvocation = null;
      reportData.putIfAbsent('geminiReplacement', facts);
    }
    _expectRequests(previouslySent, expected);
    expect(transport.completedReplies.skip(previouslyCompleted), expected);
    expect(verifiedReplacement, isTrue);
    expect(cacheVersionRetired, isTrue);
    expect(retiredCacheEmpty, isTrue);
    expect((await cache.capture()).record, isNull);
    await _expectNoDashboardReport();
    _expectSiblingQuiet();
  }

  Future<void> _configure({
    bool replayChooser = false,
    bool denyConsent = false,
    bool holdAuthorization = false,
  }) => _control.invokeMethod<void>('configure', {
    'replayChooser': replayChooser,
    'denyConsent': denyConsent,
    'holdAuthorization': holdAuthorization,
  });

  Future<Map<String, Object?>> _state() async =>
      (await _control.invokeMapMethod<String, Object?>('state'))!;

  Future<void> _holdRefresh() async {
    await _configure(holdAuthorization: true);
    await _press('Refresh');
    await ui._until(
      () async => (await _state())['held'] == true,
      'SDK completion held.',
    );
  }

  Future<Finder> _ready(String label) async {
    await ui._openProviders();
    final button = ui.inRow(find.widgetWithText(TextButton, label));
    await ui._showInList(
      ui._providers,
      button,
      anchor: ui.rowTitle,
      ready: () => tester.widget<TextButton>(button).onPressed != null,
    );
    return button;
  }

  Future<void> _press(String label) async => ui._tap(await _ready(label));

  Future<void> _choose(
    String label,
    String project, {
    required bool confirm,
    bool verifyReplayedResult = false,
    ValueChanged<Finder>? onReady,
  }) async {
    final button = await _ready(label);
    onReady?.call(button);
    await ui._tap(button);
    final editor = find.widgetWithText(
      AlertDialog,
      'Set up Gemini API monitoring',
    );
    final field = find.descendant(
      of: editor,
      matching: find.byType(TextFormField),
    );
    await ui._until(
      () => field.evaluate().length == 1,
      'Project editor opened.',
    );
    await tester.enterText(field, project);
    await ui._tap(find.widgetWithText(FilledButton, 'Choose Google account'));
    final dialog = find.widgetWithText(
      AlertDialog,
      'Confirm Gemini API connection',
    );
    final pair = find.descendant(
      of: dialog,
      matching: find.text(
        'Google account: $_geminiAccount\nProject ID: $project',
      ),
    );
    await ui._until(
      () => pair.evaluate().length == 1,
      'Confirmation shows the chosen account and project.',
    );
    if (verifyReplayedResult) {
      expect((await _state())['replayResults'], ['previous', 'current']);
    }
    await ui._tap(
      find.descendant(
        of: dialog,
        matching:
            confirm
                ? find.widgetWithText(FilledButton, 'Confirm')
                : find.widgetWithText(TextButton, 'Cancel'),
      ),
    );
    await ui._until(() => dialog.evaluate().isEmpty, 'Confirmation closed.');
  }

  Future<void> _feedback(
    String message, {
    String Function()? timeoutFacts,
  }) async {
    final snackbar = find.widgetWithText(SnackBar, message);
    await ui._until(
      () => snackbar.evaluate().length == 1,
      'Feedback shows "$message".',
      timeoutFacts: timeoutFacts,
    );
    final messenger = ScaffoldMessenger.of(tester.element(snackbar));
    messenger.removeCurrentSnackBar();
    await tester.pump();
  }

  void _expectQuiet() {
    expect(find.text(_geminiUpdated), findsNothing);
    expect(find.text(_geminiUnavailable), findsNothing);
  }

  Future<void> _expectSelection(String project) async {
    final encoded = await store.readSecret(_gemini);
    expect(encoded, isNotNull);
    expect(jsonDecode(encoded!), _selection(project));
    await _expectNoStoredBearer();
  }

  Future<void> _expectNoStoredBearer() async {
    final secrets = await const FlutterSecureStorage().readAll();
    expect(
      secrets.values.any((value) => value.contains(_geminiBearer)),
      isFalse,
    );
  }

  Map<String, String> _selection(String project) => {
    'accountId': _geminiAccount,
    'projectId': project,
    'subject': _geminiSubject,
  };

  Future<void> _expectSyntheticProviders() async {
    await ui._openProviders();
    final providers = tester.widget<ProvidersScreen>(ui._providers);
    expect(providers.geminiMonitoringAction, isNull);
    expect(providers.geminiAppsImport, isNull);
    await _expectNoDashboardReport();
    final dashboard = tester.widget<DashboardScreen>(
      find.byType(DashboardScreen),
    );
    expect(
      dashboard.snapshot.accounts.any(
        (account) => account.source == _geminiAppsSource,
      ),
      isFalse,
    );
  }

  Future<void> _expectNoDashboardReport() async {
    await ui._tab('Dashboard');
    await ui._until(() {
      final dashboard = find.byType(DashboardScreen);
      return dashboard.evaluate().length == 1 &&
          tester
              .widget<DashboardScreen>(dashboard)
              .snapshot
              .accounts
              .every((account) => account.source != _gemini);
    }, 'Dashboard clears the Gemini report.');
  }

  Future<ProviderSnapshot> _dashboardReport({
    required ProviderStatus status,
    required DateTime retrievedAt,
  }) async {
    await ui._tab('Dashboard');
    ProviderSnapshot? report;
    await ui._until(() {
      final dashboard = find.byType(DashboardScreen);
      if (dashboard.evaluate().length != 1) return false;
      report =
          tester
              .widget<DashboardScreen>(dashboard)
              .snapshot
              .accounts
              .where((account) => account.source == _gemini)
              .singleOrNull;
      return report?.status == status &&
          report?.lastSuccessfulSyncAt == retrievedAt;
    }, 'Dashboard shows the ${status.label} Gemini report.');
    return report!;
  }

  Future<void> _expectChart(int januaryRequests) async {
    final report = await _dashboardReport(
      status: ProviderStatus.ok,
      retrievedAt: now,
    );
    expect(
      (await cache.capture()).snapshot!.toJsonString(),
      isNot(contains(_geminiBearer)),
    );
    const title = 'Google · Gemini API · Usage history';
    final chartFinder = find.widgetWithText(UsageHistoryChart, title);
    final bars = find.descendant(
      of: chartFinder,
      matching: find.byKey(const ValueKey('usage-history-bars')),
    );
    final plotTop = bars.hitTestable(at: const Alignment(-0.99, -0.99));
    final plotBottom = bars.hitTestable(at: const Alignment(0.99, 0.99));
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(_providerTestFrame),
    );
    var aligned = false;
    Rect? previousPlot;
    late final ({UsageHistoryChart chart, Rect plot}) frame;
    await ui._showInList(
      find.byType(DashboardScreen),
      chartFinder,
      onNotVisible: () {
        previousPlot = null;
      },
      ready: () async {
        if (chartFinder.evaluate().length != 1 ||
            tester.view.viewInsets.bottom != 0 ||
            boundary.debugNeedsPaint) {
          previousPlot = null;
          return false;
        }
        if (!aligned ||
            bars.evaluate().length != 1 ||
            plotTop.evaluate().length != 1 ||
            plotBottom.evaluate().length != 1) {
          aligned = true;
          previousPlot = null;
          await Scrollable.ensureVisible(
            tester.element(chartFinder),
            alignment: 0.2,
          );
          return false;
        }
        // The native viewport can still move after scrolling to the chart.
        final plot = tester.getRect(bars);
        final settled = !plot.isEmpty && plot == previousPlot;
        previousPlot = plot;
        if (settled) {
          frame = (
            chart: tester.widget<UsageHistoryChart>(chartFinder),
            plot: plot,
          );
        }
        return settled;
      },
      description: 'Dashboard shows the settled Gemini usage history plot.',
    );
    final chart = frame.chart;
    expect(chart.buckets, hasLength(30));
    expect(chart.buckets[0].startAt, DateTime.utc(2024, 1, 31));
    expect(chart.buckets[0].requests, januaryRequests);
    expect(chart.buckets[1].startAt, DateTime.utc(2024, 2, 1));
    expect(chart.buckets[1].requests, isNull);
    expect(chart.buckets[29].startAt, DateTime.utc(2024, 2, 29));
    expect(chart.buckets[29].requests, 0);
    expect(chart.showRequests, isTrue);
    expect(chart.showTokens, isFalse);
    expect(chart.showCost, isFalse);
    expect(
      find.byKey(ValueKey('source-expenses.${report.accountId}')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: chartFinder,
        matching: find.text(
          'Requests by UTC day · Gaps indicate unavailable data.',
        ),
      ),
      findsOneWidget,
    );
    await _expectRenderedSlots(boundary, frame.plot, chart.accent!);
    await capture('request-history');
  }

  Future<void> _expectRenderedSlots(
    RenderRepaintBoundary boundary,
    Rect plot,
    Color ink,
  ) async {
    final origin = boundary.globalToLocal(plot.topLeft);
    final ratio = tester.view.devicePixelRatio;
    final image = await boundary.toImage(pixelRatio: ratio);
    try {
      final pixels = (await image.toByteData(format: ImageByteFormat.rawRgba))!;
      final gap = (plot.width / 30 / 4).clamp(2.0, 8.0);
      final width = (plot.width - 29 * gap) / 30;
      final argb = ink.toARGB32() & 0x00ffffff;
      int pixel(int slot, double aboveBaseline) {
        final x =
            ((origin.dx + slot * (width + gap) + width / 2) * ratio).floor();
        final y = ((origin.dy + plot.height - aboveBaseline) * ratio).floor();
        final offset = (y * image.width + x) * 4;
        return pixels.getUint8(offset) << 16 |
            pixels.getUint8(offset + 1) << 8 |
            pixels.getUint8(offset + 2);
      }

      expect(pixel(0, 10), argb, reason: 'January 31 draws a bar.');
      expect(pixel(1, 1), isNot(argb), reason: 'February 1 leaves a gap.');
      expect(pixel(29, 1), argb, reason: 'February 29 draws a zero marker.');
      expect(
        pixel(29, 5),
        isNot(argb),
        reason: 'The zero marker has no bar above it.',
      );
    } finally {
      image.dispose();
    }
  }

  List<Uri> _reportRequests(String project) => [
    _GeminiTransport.userInfo,
    _GeminiTransport.monitoring(project),
    _GeminiTransport.monitoring(project, secondPage: true),
  ];

  void _expectRequests(int previouslySent, List<Uri> requests) =>
      expect(transport.requests.skip(previouslySent), orderedEquals(requests));
}

final class _GeminiTransport extends Fake
    implements ProviderStreamingHttpTransport {
  _GeminiTransport({required bool refresh})
    : _pageOne = _page(
        const String.fromEnvironment('GEMINI_MONITORING_PAGE_1'),
        refresh: refresh,
      ),
      _pageTwo = _page(
        const String.fromEnvironment('GEMINI_MONITORING_PAGE_2'),
      );

  static const _pageToken = 'synthetic-page-2';
  static final userInfo = Uri.https(
    'openidconnect.googleapis.com',
    '/v1/userinfo',
  );

  static Uri monitoring(String project, {bool secondPage = false}) => Uri.https(
    'monitoring.googleapis.com',
    '/v3/projects/$project/timeSeries',
    {
      'filter':
          'project = "$project" AND resource.type = "consumed_api" AND '
          'resource.labels.service = "generativelanguage.googleapis.com" AND '
          'metric.type = "serviceruntime.googleapis.com/api/request_count"',
      'interval.startTime': '2024-01-31T00:00:00.000Z',
      'interval.endTime': '2024-03-01T00:00:00.000Z',
      'aggregation.alignmentPeriod': '86400s',
      'aggregation.perSeriesAligner': 'ALIGN_SUM',
      'view': 'FULL',
      if (secondPage) 'pageToken': _pageToken,
    },
  );

  final Map<String, dynamic> _pageOne;
  final Map<String, dynamic> _pageTwo;
  final requests = <Uri>[];
  final bearers = <String?>[];
  final completedReplies = <Uri>[];
  String userEmail = _geminiAccount;
  String responseProject = _geminiProject;
  int monitoringStatus = 200;
  Future<void> Function()? beforeFirstPage;

  static Map<String, dynamic> _page(String encoded, {bool refresh = false}) {
    if (encoded.isEmpty)
      throw StateError('Supply both Gemini fixture dart-defines.');
    final page =
        jsonDecode(utf8.decode(base64Decode(encoded))) as Map<String, dynamic>;
    if (refresh) {
      final series = (page['timeSeries'] as List).single as Map;
      final point = (series['points'] as List).cast<Map>().singleWhere(
        (point) =>
            (point['interval'] as Map)['startTime'] == '2024-01-31T00:00:00Z',
      );
      final value = point['value'] as Map;
      if (value['int64Value'] != '7')
        throw StateError('Unexpected January 31 fixture count.');
      value['int64Value'] = '13';
    }
    return page;
  }

  ProviderStreamResponse _observeReply(Uri uri, ProviderStreamResponse reply) =>
      (
        statusCode: reply.statusCode,
        headers: reply.headers,
        body: reply.body.transform(
          StreamTransformer.fromHandlers(
            handleDone: (sink) {
              completedReplies.add(uri);
              sink.close();
            },
          ),
        ),
      );

  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async => (
    send: (headers) async {
      requests.add(uri);
      bearers.add(headers['Authorization']);
      if (uri == userInfo) {
        return _observeReply(
          uri,
          _response(
            200,
            jsonEncode({
              'email': userEmail,
              'email_verified': true,
              'sub': _geminiSubject,
            }),
          ),
        );
      }
      final second = uri.queryParameters['pageToken'] == _pageToken;
      if (!second) await beforeFirstPage?.call();
      if (monitoringStatus != 200) return _response(monitoringStatus);
      final page = second ? _pageTwo : _pageOne;
      return _observeReply(
        uri,
        _response(
          200,
          jsonEncode(page).replaceAll(
            '"project_id":"$_geminiProject"',
            '"project_id":"$responseProject"',
          ),
        ),
      );
    },
    abort: () {},
  );
}
