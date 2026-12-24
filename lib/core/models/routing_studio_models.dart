import 'runtime_config.dart' show BalancerSettings;

/// Пользовательский балансировщик, объединяющий отдельные серверы и подписки
/// с собственным алгоритмом выбора, URL проверки, интервалом, фильтрами и fallback.
class CustomBalancer {
  const CustomBalancer({
    required this.id,
    required this.name,
    this.enabled = true,
    this.profileIds = const <String>[],
    this.subscriptionIds = const <String>[],
    this.includeRegex = '',
    this.excludeRegex = '',
    this.excludedCountries = const <String>[],
    this.excludedProtocols = const <String>[],
    this.mode = 'stability',
    this.probeUrl = '',
    this.interval = '3m',
    this.tolerance = 50,
    this.pool = 4,
    this.poolTolerance = 80,
    this.stickyHash = const ['domain', 'dest_ip'],
    this.quotaMib = 0,
    this.fallbackTarget = '',
  });

  final String id;
  final String name;
  final bool enabled;

  /// Явно выбранные профили (`Profile.id`) из любых подписок или ручные узлы.
  final List<String> profileIds;

  /// Целые подписки (`SubscriptionEntry.id`), плюс `'__standalone__'` для ручных узлов.
  final List<String> subscriptionIds;

  final String includeRegex;
  final String excludeRegex;
  final List<String> excludedCountries;
  final List<String> excludedProtocols;

  final String mode;
  final String probeUrl;
  final String interval;
  final int tolerance;
  final int pool;
  final int poolTolerance;
  final List<String> stickyHash;
  final int quotaMib;

  /// Резервный выход (`profile:<id>`, `sub:<id>`, `bal:<id>`, `proxy`, `desync`, `direct`, `block`).
  final String fallbackTarget;

  bool get hasSources => profileIds.isNotEmpty || subscriptionIds.isNotEmpty;

  BalancerSettings toBalancerSettings(BalancerSettings defaults) =>
      BalancerSettings(
        mode: mode.trim().isEmpty ? defaults.mode : mode.trim(),
        pool: pool.clamp(1, 32),
        poolTolerance: poolTolerance.clamp(1, 5000),
        stickyHash: stickyHash.isEmpty ? defaults.stickyHash : stickyHash,
        quotaMib: quotaMib < 0 ? 0 : quotaMib,
        url: probeUrl.trim().isEmpty ? defaults.url : probeUrl.trim(),
        interval: interval.trim().isEmpty ? defaults.interval : interval.trim(),
        tolerance: tolerance.clamp(1, 5000),
        excludedCountries: excludedCountries,
        excludedProtocols: excludedProtocols,
        includeRegex: includeRegex,
        excludeRegex: excludeRegex,
      );

  CustomBalancer copyWith({
    String? id,
    String? name,
    bool? enabled,
    List<String>? profileIds,
    List<String>? subscriptionIds,
    String? includeRegex,
    String? excludeRegex,
    List<String>? excludedCountries,
    List<String>? excludedProtocols,
    String? mode,
    String? probeUrl,
    String? interval,
    int? tolerance,
    int? pool,
    int? poolTolerance,
    List<String>? stickyHash,
    int? quotaMib,
    String? fallbackTarget,
  }) =>
      CustomBalancer(
        id: id ?? this.id,
        name: name ?? this.name,
        enabled: enabled ?? this.enabled,
        profileIds: profileIds ?? this.profileIds,
        subscriptionIds: subscriptionIds ?? this.subscriptionIds,
        includeRegex: includeRegex ?? this.includeRegex,
        excludeRegex: excludeRegex ?? this.excludeRegex,
        excludedCountries: excludedCountries ?? this.excludedCountries,
        excludedProtocols: excludedProtocols ?? this.excludedProtocols,
        mode: mode ?? this.mode,
        probeUrl: probeUrl ?? this.probeUrl,
        interval: interval ?? this.interval,
        tolerance: tolerance ?? this.tolerance,
        pool: pool ?? this.pool,
        poolTolerance: poolTolerance ?? this.poolTolerance,
        stickyHash: stickyHash ?? this.stickyHash,
        quotaMib: quotaMib ?? this.quotaMib,
        fallbackTarget: fallbackTarget ?? this.fallbackTarget,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'enabled': enabled,
        if (profileIds.isNotEmpty) 'profileIds': profileIds,
        if (subscriptionIds.isNotEmpty) 'subscriptionIds': subscriptionIds,
        if (includeRegex.trim().isNotEmpty) 'includeRegex': includeRegex.trim(),
        if (excludeRegex.trim().isNotEmpty) 'excludeRegex': excludeRegex.trim(),
        if (excludedCountries.isNotEmpty) 'excludedCountries': excludedCountries,
        if (excludedProtocols.isNotEmpty) 'excludedProtocols': excludedProtocols,
        'mode': mode,
        if (probeUrl.trim().isNotEmpty) 'probeUrl': probeUrl.trim(),
        'interval': interval,
        'tolerance': tolerance,
        'pool': pool,
        'poolTolerance': poolTolerance,
        'stickyHash': stickyHash,
        if (quotaMib > 0) 'quotaMib': quotaMib,
        if (fallbackTarget.trim().isNotEmpty)
          'fallbackTarget': fallbackTarget.trim(),
      };

  static List<String> _readStringList(dynamic raw) {
    if (raw is! List) return const <String>[];
    return raw
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
  }

  static CustomBalancer fromJson(Map<String, dynamic> json) {
    final sticky = _readStringList(json['stickyHash']);
    return CustomBalancer(
      id: (json['id'] as String?)?.trim() ?? '',
      name: (json['name'] as String?)?.trim() ?? '',
      enabled: json['enabled'] != false,
      profileIds: _readStringList(json['profileIds']),
      subscriptionIds: _readStringList(json['subscriptionIds']),
      includeRegex: (json['includeRegex'] as String?)?.trim() ?? '',
      excludeRegex: (json['excludeRegex'] as String?)?.trim() ?? '',
      excludedCountries: _readStringList(json['excludedCountries']),
      excludedProtocols: _readStringList(json['excludedProtocols']),
      mode: (json['mode'] as String?)?.trim().isNotEmpty == true
          ? (json['mode'] as String).trim()
          : 'stability',
      probeUrl: (json['probeUrl'] as String?)?.trim() ?? '',
      interval: (json['interval'] as String?)?.trim().isNotEmpty == true
          ? (json['interval'] as String).trim()
          : '3m',
      tolerance: ((json['tolerance'] as num?)?.toInt() ?? 50).clamp(1, 5000),
      pool: ((json['pool'] as num?)?.toInt() ?? 4).clamp(1, 32),
      poolTolerance:
          ((json['poolTolerance'] as num?)?.toInt() ?? 80).clamp(1, 5000),
      stickyHash: sticky.isEmpty ? const ['domain', 'dest_ip'] : sticky,
      quotaMib: ((json['quotaMib'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30),
      fallbackTarget: (json['fallbackTarget'] as String?)?.trim() ?? '',
    );
  }
}

/// Отдельное условие внутри секции маршрутизации.
class SectionCondition {
  const SectionCondition({
    required this.id,
    required this.type,
    required this.value,
    this.invert = false,
  });

  final String id;

  /// Тип условия: `rule_set`, `domain_suffix`, `domain`, `domain_keyword`,
  /// `ip_cidr`, `port`, `network`, `package_name`, `package_name_regex`,
  /// `wifi_ssid`, `wifi_bssid`, `network_type`, `network_is_expensive`,
  /// `network_is_constrained`, `clash_mode`.
  final String type;
  final String value;
  final bool invert;

  static const List<({String id, String label, String hint})> conditionTypes = [
    (id: 'rule_set', label: 'Список (.trs)', hint: 'Выберите список правил'),
    (
      id: 'domain_suffix',
      label: 'Домены (суффикс)',
      hint: 'example.com, youtube.com',
    ),
    (id: 'domain', label: 'Точный домен', hint: 'api.example.com'),
    (id: 'domain_keyword', label: 'Ключевое слово', hint: 'video, googlevideo'),
    (id: 'ip_cidr', label: 'IP / CIDR', hint: '10.0.0.0/8, 198.51.100.1/32'),
    (id: 'port', label: 'Порты', hint: '443, 8443, 27000:27050'),
    (id: 'network', label: 'Протокол (TCP/UDP)', hint: 'udp'),
    (
      id: 'package_name',
      label: 'Приложение (пакет)',
      hint: 'com.google.android.youtube',
    ),
    (
      id: 'package_name_regex',
      label: 'Regex пакета',
      hint: r'^com\.example\..*',
    ),
    (id: 'wifi_ssid', label: 'Wi-Fi SSID', hint: 'Home-5G, Office'),
    (id: 'wifi_bssid', label: 'Wi-Fi BSSID (MAC)', hint: 'aa:bb:cc:dd:ee:ff'),
    (id: 'network_type', label: 'Тип сети', hint: 'wifi, cellular, ethernet'),
    (id: 'network_is_expensive', label: 'Лимитная сеть', hint: 'true'),
    (id: 'network_is_constrained', label: 'Экономия трафика', hint: 'true'),
    (id: 'clash_mode', label: 'Режим Clash', hint: 'rule, direct, global'),
  ];

  String get typeLabel {
    for (final spec in conditionTypes) {
      if (spec.id == type) return spec.label;
    }
    return type;
  }

  SectionCondition copyWith({
    String? id,
    String? type,
    String? value,
    bool? invert,
  }) =>
      SectionCondition(
        id: id ?? this.id,
        type: type ?? this.type,
        value: value ?? this.value,
        invert: invert ?? this.invert,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type,
        'value': value,
        if (invert) 'invert': true,
      };

  static SectionCondition fromJson(Map<String, dynamic> json) =>
      SectionCondition(
        id: (json['id'] as String?)?.trim() ?? '',
        type: (json['type'] as String?)?.trim() ?? 'domain_suffix',
        value: (json['value'] as String?)?.trim() ?? '',
        invert: json['invert'] == true,
      );
}

/// Секция маршрутизации: набор условий (`any` / `all`) и единая цель выхода.
class RoutingSection {
  const RoutingSection({
    required this.id,
    required this.name,
    this.enabled = true,
    this.matchMode = 'any',
    this.conditions = const <SectionCondition>[],
    this.target = 'proxy',
    this.desyncPreset = '',
  });

  final String id;
  final String name;
  final bool enabled;

  /// `'any'` (ИЛИ) или `'all'` (И).
  final String matchMode;
  final List<SectionCondition> conditions;

  /// Цель: `'proxy'`, `'direct'`, `'desync'`, `'block'`, `'bal:<id>'`, `'sub:<id>'`, `'profile:<id>'`.
  final String target;

  /// Опциональный рецепт Desync (используется, если `target == 'desync'`).
  final String desyncPreset;

  RoutingSection copyWith({
    String? id,
    String? name,
    bool? enabled,
    String? matchMode,
    List<SectionCondition>? conditions,
    String? target,
    String? desyncPreset,
  }) =>
      RoutingSection(
        id: id ?? this.id,
        name: name ?? this.name,
        enabled: enabled ?? this.enabled,
        matchMode: matchMode ?? this.matchMode,
        conditions: conditions ?? this.conditions,
        target: target ?? this.target,
        desyncPreset: desyncPreset ?? this.desyncPreset,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'enabled': enabled,
        'matchMode': matchMode == 'all' ? 'all' : 'any',
        'conditions': conditions.map((c) => c.toJson()).toList(growable: false),
        'target': target,
        if (desyncPreset.trim().isNotEmpty) 'desyncPreset': desyncPreset.trim(),
      };

  static RoutingSection fromJson(Map<String, dynamic> json) {
    final rawConds = json['conditions'];
    final conds = rawConds is List
        ? rawConds
            .whereType<Map>()
            .map((m) =>
                SectionCondition.fromJson(Map<String, dynamic>.from(m)))
            .where((c) => c.value.trim().isNotEmpty)
            .toList(growable: false)
        : const <SectionCondition>[];
    final rawMode = (json['matchMode'] as String?)?.trim().toLowerCase();
    return RoutingSection(
      id: (json['id'] as String?)?.trim() ?? '',
      name: (json['name'] as String?)?.trim() ?? '',
      enabled: json['enabled'] != false,
      matchMode: rawMode == 'all' ? 'all' : 'any',
      conditions: conds,
      target: (json['target'] as String?)?.trim().isNotEmpty == true
          ? (json['target'] as String).trim()
          : 'proxy',
      desyncPreset: (json['desyncPreset'] as String?)?.trim() ?? '',
    );
  }
}
