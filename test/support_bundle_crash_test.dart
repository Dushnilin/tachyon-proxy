import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/services/support_bundle.dart';

void main() {
  test('SupportBundleBuilder omits crash_report when null', () {
    final raw = SupportBundleBuilder.buildJson(
      appVersion: '0.2.8',
      coreVersion: '0.7.7',
      abi: 'android',
      settingsJson: const {'theme': 'dark'},
      logs: const ['[INFO] started'],
    );
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    expect(decoded.containsKey('crash_report'), isFalse);
  });

  test('SupportBundleBuilder includes and redacts crash_report when provided', () {
    final raw = SupportBundleBuilder.buildJson(
      appVersion: '0.2.8',
      coreVersion: '0.7.7',
      abi: 'android',
      settingsJson: const {'theme': 'dark'},
      logs: const ['[INFO] started'],
      crashReport: const {
        'core_panic': '[1797606000] [FATAL] rust panic at 203.0.113.10:8443: boom',
        'java_crash': 'RuntimeException token=secret12345',
        'exit_reasons': [
          {
            'reason_name': 'SIGNALED',
            'status': 6,
            'status_name': 'SIGABRT',
          },
        ],
      },
    );
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    expect(decoded.containsKey('crash_report'), isTrue);
    final crash = decoded['crash_report'] as Map<String, dynamic>;
    expect(crash['core_panic'], isNot(contains('203.0.113.10')));
    expect(crash['java_crash'], isNot(contains('secret12345')));
    expect(crash['exit_reasons'], isA<List<dynamic>>());
  });
}
