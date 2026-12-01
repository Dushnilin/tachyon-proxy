import 'dart:convert';

class TransferTicketSubscription {
  const TransferTicketSubscription({
    this.name = '',
    required this.url,
    this.intervalMin = 360,
  });

  final String name;
  final String url;
  final int intervalMin;

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        'interval_min': intervalMin,
      };

  factory TransferTicketSubscription.fromJson(Map<String, dynamic> json) {
    return TransferTicketSubscription(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      intervalMin: (json['interval_min'] as num?)?.toInt() ?? 360,
    );
  }
}

class TransferTicketDns {
  const TransferTicketDns({
    this.upstream = '',
    this.fakeip = false,
  });

  final String upstream;
  final bool fakeip;

  Map<String, dynamic> toJson() => {
        'upstream': upstream,
        'fakeip': fakeip,
      };

  factory TransferTicketDns.fromJson(Map<String, dynamic> json) {
    return TransferTicketDns(
      upstream: (json['upstream'] ?? '').toString(),
      fakeip: json['fakeip'] == true,
    );
  }
}

class TransferTicketRouterLan {
  const TransferTicketRouterLan({
    this.ip = '',
    this.port = 1680,
    this.ssid = '',
  });

  final String ip;
  final int port;
  final String ssid;

  Map<String, dynamic> toJson() => {
        'ip': ip,
        'port': port,
        'ssid': ssid,
      };

  factory TransferTicketRouterLan.fromJson(Map<String, dynamic> json) {
    return TransferTicketRouterLan(
      ip: (json['ip'] ?? '').toString(),
      port: (json['port'] as num?)?.toInt() ?? 1680,
      ssid: (json['ssid'] ?? '').toString(),
    );
  }
}

class ClientTransferTicket {
  const ClientTransferTicket({
    this.v = 1,
    this.source = 'mobile',
    this.name = 'Tachyon Proxy',
    this.subscriptions = const [],
    this.nodes = const [],
    this.trsLists = const [],
    this.customDomains = const [],
    this.bypassDomains = const [],
    this.dns = const TransferTicketDns(),
    this.routerLan = const TransferTicketRouterLan(),
  });

  final int v;
  final String source;
  final String name;
  final List<TransferTicketSubscription> subscriptions;
  final List<String> nodes;
  final List<String> trsLists;
  final List<String> customDomains;
  final List<String> bypassDomains;
  final TransferTicketDns dns;
  final TransferTicketRouterLan routerLan;

  Map<String, dynamic> toJson() => {
        'v': v,
        'source': source,
        'name': name,
        'subscriptions': [for (final s in subscriptions) s.toJson()],
        'nodes': nodes,
        'trs_lists': trsLists,
        'custom_domains': customDomains,
        'bypass_domains': bypassDomains,
        'dns': dns.toJson(),
        'router_lan': routerLan.toJson(),
      };

  String encode() {
    final jsonStr = jsonEncode(toJson());
    final encoded = base64UrlEncode(utf8.encode(jsonStr)).replaceAll('=', '');
    return 'tachyon://ticket/$encoded';
  }

  static ClientTransferTicket decode(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Пустой билет переноса');
    }
    String jsonText;
    if (trimmed.startsWith('{')) {
      jsonText = trimmed;
    } else {
      String? b64;
      if (trimmed.startsWith('tachyon://ticket/')) {
        b64 = trimmed.substring('tachyon://ticket/'.length);
      } else if (trimmed.startsWith('tachyon://ticket?')) {
        b64 = trimmed.substring('tachyon://ticket?'.length);
      }
      if (b64 == null || b64.trim().isEmpty) {
        throw const FormatException('Ожидается формат tachyon://ticket/...');
      }
      var norm = b64.trim().replaceAll('-', '+').replaceAll('_', '/');
      final mod = norm.length % 4;
      if (mod > 0) {
        norm = norm.padRight(norm.length + (4 - mod), '=');
      }
      jsonText = utf8.decode(base64.decode(norm));
    }

    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) {
      throw const FormatException('Некорректный JSON билета переноса');
    }
    final map = Map<String, dynamic>.from(decoded);
    return ClientTransferTicket(
      v: (map['v'] as num?)?.toInt() ?? 1,
      source: (map['source'] ?? 'router').toString(),
      name: (map['name'] ?? 'Tachyon').toString(),
      subscriptions: [
        if (map['subscriptions'] is List)
          for (final item in map['subscriptions'] as List)
            if (item is Map)
              TransferTicketSubscription.fromJson(Map<String, dynamic>.from(item)),
      ],
      nodes: [
        if (map['nodes'] is List)
          for (final n in map['nodes'] as List)
            if (n != null && n.toString().trim().isNotEmpty) n.toString().trim(),
      ],
      trsLists: [
        if (map['trs_lists'] is List)
          for (final l in map['trs_lists'] as List)
            if (l != null && l.toString().trim().isNotEmpty) l.toString().trim(),
      ],
      customDomains: [
        if (map['custom_domains'] is List)
          for (final d in map['custom_domains'] as List)
            if (d != null && d.toString().trim().isNotEmpty) d.toString().trim(),
      ],
      bypassDomains: [
        if (map['bypass_domains'] is List)
          for (final d in map['bypass_domains'] as List)
            if (d != null && d.toString().trim().isNotEmpty) d.toString().trim(),
      ],
      dns: map['dns'] is Map
          ? TransferTicketDns.fromJson(Map<String, dynamic>.from(map['dns'] as Map))
          : const TransferTicketDns(),
      routerLan: map['router_lan'] is Map
          ? TransferTicketRouterLan.fromJson(
              Map<String, dynamic>.from(map['router_lan'] as Map),
            )
          : const TransferTicketRouterLan(),
    );
  }
}
