import 'dart:convert';
import 'dart:io';

import 'privacy_mask.dart';

/// Сборка безопасного диагностического отчёта (Support Bundle) без секретов.
class SupportBundleBuilder {
  SupportBundleBuilder._();

  static String buildJson({
    required String appVersion,
    required String coreVersion,
    required String abi,
    required Map<String, dynamic> settingsJson,
    required List<String> logs,
    Map<String, dynamic>? health,
    Map<String, dynamic>? leakAudit,
    Map<String, dynamic>? memoryStats,
    List<dynamic>? flightEntries,
    Map<String, dynamic>? crashReport,
  }) {
    final redactedSettings = PrivacyMask.redactJsonValue(settingsJson);
    final tail = logs.length > 300 ? logs.sublist(logs.length - 300) : logs;
    final redactedLogs = tail.map(PrivacyMask.redactLogLine).toList(growable: false);

    final bundle = <String, dynamic>{
      'generated_utc': DateTime.now().toUtc().toIso8601String(),
      'os': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'abi': abi,
      'app_version': appVersion,
      'core_version': coreVersion,
      'redacted': true,
      'settings': redactedSettings,
      if (health != null) 'health': PrivacyMask.redactJsonValue(health),
      if (leakAudit != null) 'leak_audit': PrivacyMask.redactJsonValue(leakAudit),
      if (memoryStats != null) 'memory': memoryStats,
      if (flightEntries != null) 'flight': PrivacyMask.redactJsonValue(flightEntries),
      if (crashReport != null) 'crash_report': PrivacyMask.redactJsonValue(crashReport),
      'logs_tail': redactedLogs,
    };

    return const JsonEncoder.withIndent('  ').convert(bundle);
  }
}
