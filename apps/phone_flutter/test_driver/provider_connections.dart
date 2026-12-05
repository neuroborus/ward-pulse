import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
  timeout: const Duration(minutes: 2, seconds: 15),
  writeResponseOnFailure: true,
  responseDataCallback: (data) async {
    await writeResponseData(data);
    final phase = data?['phase'];
    final expected = switch (phase) {
      'save' => const [
        'demo-save-without-check',
        'mock-save-without-check',
        'activity-pause-save-keeps-key',
        'live-save',
        'retired-retry',
        'retired-pending-send',
        'retired-publication',
        'plan-live-save',
        'gemini-cancel-deny-and-duplicate-result',
        'gemini-account-mismatch',
        'gemini-connect-request-history',
        'gemini-apps-connect-preview-and-shared-plan-controls',
        'gemini-apps-refresh-scope-and-storage-failure',
        'gemini-apps-admitted-cancel-retains-the-pair',
        'gemini-apps-commit-reconciles-after-dialog-cancel',
        'gemini-apps-expiry-mode-and-activity-retirement',
        'gemini-apps-same-scope-reconnect-and-replay-fence',
        'gemini-apps-import-keeps-sibling-network-quiet',
      ],
      'relaunch' => const [
        'startup-cache',
        'plan-startup-cache',
        'persisted-key-refresh',
        'activity-pause-401-discarded',
        'live-401',
        'independent-reconnect',
        'independent-delete',
        'in-flight-workspace-survives-deletion',
        'plan-newer-and-stale-reports-stay-local',
        'plan-live-401',
        'plan-independent-reconnect',
        'plan-retry-retired-by-replacement-and-deletion',
        'workspace-independent-reconnect',
        'workspace-refresh-survives-plan-delete',
        'plan-refresh-survives-workspace-delete',
        'gemini-startup-cache',
        'gemini-refresh-request-history',
        'gemini-canceled-replacement-keeps-report',
        'gemini-same-scope-failure-keeps-report',
        'gemini-mode-retirement-no-requests',
        'gemini-replacement-retires-report-before-project-mismatch',
        'gemini-disconnect-retires-pending-action-and-report',
        'gemini-apps-cold-relaunch-from-cache',
        'gemini-apps-import-keeps-sibling-network-quiet',
      ],
      _ => throw const FormatException('Unknown provider connection phase.'),
    };
    final cases = data?['cases'];
    final screenshots = data?['screenshots'];
    final hasGeminiFrame =
        screenshots is List &&
        screenshots.whereType<Map>().any(
          (shot) =>
              shot['screenshotName'] == 'gemini-$phase-request-history' &&
              shot['bytes'] is List &&
              (shot['bytes'] as List).isNotEmpty,
        );
    if (data?['completed'] != true ||
        data?['source'] != 'deepseek.platform' ||
        data?['siblingRequests'] != (phase == 'save' ? 0 : 1) ||
        data?['walletRequests'] != (phase == 'save' ? 3 : 5) ||
        data?['planRequests'] != (phase == 'save' ? 1 : 8) ||
        data?['workspaceRequests'] != (phase == 'save' ? 0 : 3) ||
        data?['geminiRequests'] != (phase == 'save' ? 4 : 11) ||
        data?['geminiStartupRequests'] != 0 ||
        data?['geminiSyntheticRequests'] != 0 ||
        data?['geminiSiblingRequests'] != 0 ||
        !hasGeminiFrame ||
        cases is! List ||
        cases.length != expected.length) {
      throw const FormatException(
        'Incomplete provider connection phase report.',
      );
    }
    for (var index = 0; index < expected.length; index++) {
      if (cases[index] != expected[index]) {
        throw const FormatException(
          'Unexpected provider connection case order.',
        );
      }
    }
  },
);
