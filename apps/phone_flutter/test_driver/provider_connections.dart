import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
  timeout: const Duration(minutes: 2, seconds: 15),
  writeResponseOnFailure: true,
  responseDataCallback: (data) async {
    await writeResponseData(data);
    final expected = switch (data?['phase']) {
      'save' => const [
        'demo-save-without-check',
        'mock-save-without-check',
        'activity-pause-save-keeps-key',
        'live-save',
        'retired-retry',
        'retired-pending-send',
        'retired-publication',
      ],
      'relaunch' => const [
        'startup-cache',
        'persisted-key-refresh',
        'activity-pause-401-discarded',
        'live-401',
        'independent-reconnect',
        'independent-delete',
        'in-flight-workspace-survives-deletion',
      ],
      _ => throw const FormatException('Unknown provider connection phase.'),
    };
    final cases = data?['cases'];
    if (data?['completed'] != true ||
        data?['source'] != 'deepseek.platform' ||
        data?['siblingRequests'] != (data?['phase'] == 'save' ? 0 : 1) ||
        data?['walletRequests'] != (data?['phase'] == 'save' ? 3 : 5) ||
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
