part of 'provider_connections_test.dart';

const _geminiAppsSource = ProviderConnectionId.googleGeminiAppsPlan;
final _appsFingerprint = 'a' * 64;
final _replacementFingerprint = 'b' * 64;

String _appsReceipt({
  required String code,
  required String fingerprint,
  required DateTime capturedAt,
  String usedPercent = '0',
}) =>
    'WPG1:${jsonEncode([
      code,
      fingerprint,
      capturedAt.millisecondsSinceEpoch,
      [usedPercent, capturedAt.add(const Duration(hours: 1)).millisecondsSinceEpoch],
      [null, null],
    ])}';

final class _GeminiAppsTestBrowser implements GeminiAppsBrowser {
  int opens = 0;
  int pastes = 0;
  String? clipboard;
  VoidCallback? retire;

  @override
  Future<String?> begin(VoidCallback onRetired) async {
    retire = onRetired;
    return 'fixture-activity';
  }

  @override
  Future<bool> isCurrent(String session) async => session == 'fixture-activity';

  @override
  Future<bool> openFirefox(String session) async {
    opens++;
    return isCurrent(session);
  }

  @override
  Future<String?> paste(String session) async {
    pastes++;
    return clipboard;
  }
}

final class _GeminiAppsCases {
  _GeminiAppsCases({
    required this.tester,
    required this.store,
    required this.action,
    required this.browser,
    required this.cache,
    required this.authority,
    required this.platform,
    required this.clock,
    required this.setOffset,
    required this.cases,
  }) : ui = _ProviderUi(
         tester,
         store,
         source: _geminiAppsSource,
         title: 'Gemini Apps Plan',
       );

  final WidgetTester tester;
  final SecureProviderCredentialStore store;
  final GeminiAppsImport action;
  final _GeminiAppsTestBrowser browser;
  final ConnectionSnapshotCache cache;
  final DataModeAuthority authority;
  final _WalletSaveBarrier platform;
  final DateTime Function() clock;
  final void Function(Duration) setOffset;
  final List<String> cases;
  final _ProviderUi ui;

  Finder get _dialog =>
      find.widgetWithText(AlertDialog, 'Import Gemini Apps Plan');

  Finder _dialogText(String label) =>
      find.descendant(of: _dialog, matching: find.text(label));

  Future<Finder> _ready(String label) async {
    await ui._openProviders();
    final control = ui.inRow(find.widgetWithText(TextButton, label));
    await ui._showInList(
      ui._providers,
      control,
      anchor: ui.rowTitle,
      ready: () => tester.widget<TextButton>(control).onPressed != null,
    );
    return control;
  }

  Future<String> _start(String label) async {
    final control = await _ready(label);
    final opens = browser.opens;
    final pastes = browser.pastes;
    await ui._tap(control);
    final code = find.byKey(const ValueKey('gemini-apps-action-code'));
    await ui._until(
      () => code.evaluate().length == 1,
      'Import code is displayed.',
      timeoutFacts:
          label == 'Retry'
              ? () {
                final button =
                    control.hitTestable().evaluate().singleOrNull?.widget;
                final eligible = button is TextButton && button.onPressed != null;
                final recoveryStatus = ui.inRow(
                  find.text('Could not save the connection'),
                );
                final dialogPresent = _dialog.evaluate().isNotEmpty;
                final recoveryPresent = recoveryStatus.evaluate().isNotEmpty;
                return 'Import dialog present: $dialogPresent. '
                    'Retry eligible: $eligible. '
                    'Recovery status present: $recoveryPresent.';
              }
              : null,
    );
    final value = tester.widget<Text>(code).data!;
    expect(RegExp(r'^[0-9A-HJKMNP-TV-Z]{12}$').hasMatch(value), isTrue);
    expect(browser.opens, opens);
    expect(browser.pastes, pastes);
    expect(_dialogText('Paste'), findsNothing);
    return value;
  }

  Future<String> _open(String label) async {
    final value = await _start(label);
    final opens = browser.opens;
    final pastes = browser.pastes;
    final code = find.byKey(const ValueKey('gemini-apps-action-code'));
    await ui._tap(_dialogText('Open Firefox'));
    await ui._until(
      () => _dialogText('Paste').evaluate().length == 1,
      'The same import offers Paste.',
    );
    expect(tester.widget<Text>(code).data == value, isTrue);
    expect(browser.opens, opens + 1);
    expect(browser.pastes, pastes);
    return value;
  }

  Future<void> _fenceReconnect() async {
    platform.failGeminiAppsActivation = true;
    try {
      await _paste(
        await _open('Reconnect'),
        fingerprint: _replacementFingerprint,
      );
      await ui._tap(_dialogText('Approve'));
      await _feedback('Could not save Gemini Apps Plan');
    } finally {
      platform.failGeminiAppsActivation = false;
    }
  }

  Future<void> _paste(
    String code, {
    String? fingerprint,
    bool valid = true,
  }) async {
    browser.clipboard = _appsReceipt(
      code: code,
      fingerprint: fingerprint ?? _appsFingerprint,
      capturedAt: clock(),
    );
    await ui._tap(_dialogText('Paste'));
    await ui._until(
      () =>
          _dialogText(
            valid
                ? 'Approve'
                : 'Paste a current reading for this code and account.',
          ).evaluate().length ==
          1,
      valid
          ? 'Normalized receipt is ready for approval.'
          : 'Invalid receipt is rejected.',
    );
    expect(_dialogText('Approve'), valid ? findsOneWidget : findsNothing);
  }

  Future<void> _feedback(String text) async {
    final snackbar = find.widgetWithText(SnackBar, text);
    await ui._until(
      () => snackbar.evaluate().length == 1,
      'Import feedback is visible.',
    );
    ScaffoldMessenger.of(tester.element(snackbar)).removeCurrentSnackBar();
    await tester.pump();
  }

  Future<void> _editThresholds(List<String> labels) async {
    await ui._openProviders();
    final control = ui.inRow(find.byTooltip('Alert thresholds'));
    await ui._showInList(ui._providers, control, anchor: ui.rowTitle);
    await ui._tap(control);
    final dialog = find.widgetWithText(
      AlertDialog,
      'Alerts · Gemini Apps Plan',
    );
    final editors = find.descendant(
      of: dialog,
      matching: find.byType(AlertPercentThresholdEditor),
    );
    await ui._until(
      () => editors.evaluate().length == labels.length,
      'Shared Plan controls are available.',
    );
    expect(
      tester
          .widgetList<AlertPercentThresholdEditor>(editors)
          .map((editor) => editor.title),
      labels,
    );
    for (final (index, label) in labels.indexed) {
      final editor = editors.at(index);
      expect(
        tester.widget<AlertPercentThresholdEditor>(editor).disabledReason,
        isNull,
      );
      final dropdown = find.descendant(
        of: editor,
        matching: find.byType(DropdownButton<int?>),
      );
      await tester.ensureVisible(dropdown);
      await ui._tap(dropdown);
      await ui._tap(find.text(index.isEven ? '10% left' : '20% left').last);
      await ui._until(
        () =>
            tester.widget<AlertPercentThresholdEditor>(editor).value.at ==
            (index.isEven ? 90 : 80),
        '$label accepts an explicit threshold.',
      );
    }
    await ui._tap(find.descendant(of: dialog, matching: find.text('Save')));
  }

  Future<void> _expectPair({String? rowId}) async {
    final current = await cache.capture();
    expect(
      (await store.readSecret(_geminiAppsSource)) == _appsFingerprint,
      isTrue,
    );
    final record = current.record!;
    expect(record.rowId, isNotNull);
    if (rowId != null) expect(record.rowId == rowId, isTrue);
    expect(
      record.snapshot.accounts.single.allowances.map(
        (window) => window.usedPercent,
      ),
      [0, null],
    );
    expect(
      record.snapshot.accounts.single.allowances.first.resetsAt,
      isNotNull,
    );
  }

  Future<void> run(String phase) async {
    if (phase == 'relaunch') {
      await _expectPair();
      await ui.expectDashboardAccount(_geminiAppsSource);
      expect(browser.opens, 0);
      expect(browser.pastes, 0);
      cases.add('gemini-apps-cold-relaunch-from-cache');
      return;
    }

    await _editThresholds(['Plan']);
    final code = await _open('Connect');
    final wrongCode = '${code.startsWith('0') ? '1' : '0'}${code.substring(1)}';
    await _paste(wrongCode, valid: false);
    await _paste(code);
    expect(_dialogText('Five-hour: 0% used'), findsOneWidget);
    expect(_dialogText('Weekly: Usage unavailable'), findsOneWidget);
    expect(_dialogText(_appsFingerprint), findsOneWidget);
    expect(await store.readVersion(_geminiAppsSource), isNull);
    await ui._tap(_dialogText('Approve'));
    await _feedback('Gemini Apps Plan updated');
    await _expectPair();
    await ui.expectDashboardAccount(_geminiAppsSource);
    await _editThresholds(['Plan', 'Five-hour', 'Weekly']);
    cases.add('gemini-apps-connect-preview-and-shared-plan-controls');

    var retained = (await cache.capture()).record!.rowId!;
    await _paste(
      await _open('Refresh'),
      fingerprint: _replacementFingerprint,
      valid: false,
    );
    await ui._tap(_dialogText('Cancel'));
    platform.failGeminiAppsRefresh = true;
    try {
      await _paste(await _open('Refresh'));
      await ui._tap(_dialogText('Approve'));
      await _feedback('Could not save Gemini Apps Plan');
      await _expectPair(rowId: retained);
    } finally {
      platform.failGeminiAppsRefresh = false;
    }

    await _fenceReconnect();
    await _start('Retry');
    await _expectPair(rowId: retained);
    await ui._tap(_dialogText('Cancel'));

    await _fenceReconnect();
    final opens = browser.opens;
    await ui._tap(await _ready('Disconnect'));
    await _ready('Connect');
    expect(browser.opens, opens);
    expect(await store.readVersion(_geminiAppsSource), isNull);
    expect((await cache.capture()).record, isNull);

    await _paste(await _open('Connect'));
    await ui._tap(_dialogText('Approve'));
    await _feedback('Gemini Apps Plan updated');
    retained = (await cache.capture()).record!.rowId!;
    cases.add('gemini-apps-refresh-scope-and-storage-failure');

    final entered = Completer<String>();
    final release = Completer<void>();
    platform.beforeGeminiAppsActivation = (ticket) {
      entered.complete(ticket);
      return release.future;
    };
    try {
      await _paste(
        await _open('Reconnect'),
        fingerprint: _replacementFingerprint,
      );
      await ui._tap(_dialogText('Approve'));
      final ticket = await entered.future.timeout(const Duration(seconds: 10));
      await ui._tap(_dialogText('Cancel'));
      await ui._until(
        () async =>
            !await const MethodChannelForegroundActivity().isCurrent(ticket),
        'Cancellation retires the admitted Activity ticket.',
      );
    } finally {
      platform.beforeGeminiAppsActivation = null;
      release.complete();
    }
    await _expectPair(rowId: retained);
    cases.add('gemini-apps-admitted-cancel-retains-the-pair');

    final committed = _ReplyGate<void>();
    platform.afterGeminiAppsActivation = committed.hold;
    late DateTime observation;
    try {
      await _paste(await _open('Reconnect'));
      await ui._tap(_dialogText('Approve'));
      await committed.entered.future.timeout(const Duration(seconds: 10));
      final current = (await cache.capture()).record!;
      expect(current.rowId != retained, isTrue);
      retained = current.rowId!;
      observation = current.snapshot.generatedAt;
      await ui._tap(_dialogText('Cancel'));
      await ui._tab('Dashboard');
    } finally {
      platform.afterGeminiAppsActivation = null;
      if (committed.entered.isCompleted) committed.reply.complete();
    }
    await ui._until(() {
      final dashboard = find.byType(DashboardScreen);
      if (dashboard.evaluate().length != 1) return false;
      return tester
          .widget<DashboardScreen>(dashboard)
          .snapshot
          .accounts
          .any(
            (account) =>
                account.source == _geminiAppsSource &&
                account.lastSuccessfulSyncAt == observation,
          );
    }, 'The Dashboard reconciles the durable report after cancellation.');
    expect(find.text('Gemini Apps Plan updated'), findsNothing);
    cases.add('gemini-apps-commit-reconciles-after-dialog-cancel');

    Future<GeminiAppsImportAction> preview(
      GeminiAppsImport owner,
      _GeminiAppsTestBrowser browser,
      GeminiAppsImportIntent intent,
    ) async {
      final pending = await owner.begin(intent);
      await owner.openFirefox(pending);
      browser.clipboard = _appsReceipt(
        code: pending.code,
        fingerprint: _appsFingerprint,
        capturedAt: clock(),
      );
      await owner.paste(pending);
      return pending;
    }

    final expired = await preview(
      action,
      browser,
      GeminiAppsImportIntent.refresh,
    );
    setOffset(const Duration(minutes: 2));
    try {
      await expectLater(action.approve(expired), throwsA(isA<StateError>()));
    } finally {
      setOffset(Duration.zero);
    }
    final retired = await preview(
      action,
      browser,
      GeminiAppsImportIntent.refresh,
    );
    await authority.switchTo(DataMode.demo);
    await authority.switchTo(DataMode.live);
    await expectLater(action.approve(retired), throwsA(isA<StateError>()));
    final detached = await preview(
      action,
      browser,
      GeminiAppsImportIntent.refresh,
    );
    browser.retire!();
    await expectLater(action.approve(detached), throwsA(isA<StateError>()));
    await _expectPair(rowId: retained);
    cases.add('gemini-apps-expiry-mode-and-activity-retirement');

    final stale = await preview(
      action,
      browser,
      GeminiAppsImportIntent.refresh,
    );
    final secondBrowser = _GeminiAppsTestBrowser();
    final replacement = GeminiAppsImport(
      connection: GooglePlanConnection.geminiApps(
        credentialStore: store,
        platform: platform,
      ),
      access: store.credentialAccess(_geminiAppsSource)!,
      modeAuthority: authority,
      browser: secondBrowser,
      clock: clock,
    );
    try {
      final successor = await preview(
        replacement,
        secondBrowser,
        GeminiAppsImportIntent.reconnect,
      );
      await replacement.approve(successor);
      final newRow = (await cache.capture()).record!.rowId!;
      expect(newRow != retained, isTrue);
      await expectLater(action.approve(stale), throwsA(isA<StateError>()));
      await expectLater(
        replacement.approve(successor),
        throwsA(isA<StateError>()),
      );
      await _expectPair(rowId: newRow);
    } finally {
      await replacement.cancelPending();
      await action.cancelPending();
    }
    cases.add('gemini-apps-same-scope-reconnect-and-replay-fence');
  }
}
