import 'dart:convert';
import 'dart:io';

import 'routing_studio_models.dart';

export 'routing_studio_models.dart';

/// Проверяет, является ли сервер заглушкой/нерабочим плейсхолдером
/// (`.invalid`, `invalid`, `0.0.0.0`, `::`, пустой хост, нулевой/фиктивный порт).
bool isDummyOrStubServer(
  String server,
  int port, {
  bool hasServerPorts = false,
  bool allowPortZero = false,
}) {
  var host = server.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']') && host.length >= 2) {
    host = host.substring(1, host.length - 1).trim();
  }
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  if (host.isEmpty) return true;
  if (host == '0.0.0.0' ||
      host == '0.0.0.1' ||
      host == '::' ||
      host == '0:0:0:0:0:0:0:0' ||
      host == 'invalid' ||
      host == 'example.invalid' ||
      host.endsWith('.invalid')) {
    return true;
  }
  if (!allowPortZero && !hasServerPorts && (port == 0 || port == 1)) {
    return true;
  }
  return false;
}

bool _hasPortRangesInMap(Map<String, dynamic> map) {
  for (final key in const ['server_ports', 'listen_ports']) {
    final v = map[key];
    if (v is List && v.isNotEmpty) return true;
    if (v is String && v.trim().isNotEmpty) return true;
  }
  return false;
}

/// Профиль подключения: сервер и параметры исходящего соединения.
///
/// Минимальный набор MVP — `vless` и `shadowsocks`: оба умещаются в одну
/// строку JSON, которое собирает ядро.
class Profile {
  const Profile({
    required this.id,
    required this.name,
    required this.type,
    required this.server,
    required this.port,
    this.uuid = '',
    this.password = '',
    this.method = '',
    this.transport = 'tcp',
    this.sni = '',
    this.alpn = const [],
    this.allowInsecure = false,
    this.flow = '',
    this.publicKey = '',
    this.shortId = '',
    this.subscriptionId = '',
    this.extra = const {},
  });

  final String id;
  final String name;

  /// `vless`, `vmess`, `trojan`, `shadowsocks`, `hysteria2`, `tuic`, etc.
  final String type;
  final String server;
  final int port;

  final String uuid;
  final String password;
  final String method;

  /// Транспорт: `tcp`, `ws`, `grpc`, `http`, `xhttp`, `h2`.
  final String transport;

  /// TLS: имя сервера в сертификате.
  final String sni;
  final List<String> alpn;
  final bool allowInsecure;
  final String flow;

  /// Reality: публичный ключ сервера и short id.
  final String publicKey;
  final String shortId;

  /// Принадлежность к подписке (если импортирован по ссылке).
  final String subscriptionId;

  /// Прочие поля аутбаунда sing-box как есть.
  final Map<String, dynamic> extra;

  /// Сетевая область действия профиля: `'all'`, `'wifi'` или `'cellular'`.
  String get networkScope {
    final raw = (extra['network_scope'] as String?)?.trim().toLowerCase() ?? '';
    return (raw == 'wifi' || raw == 'cellular') ? raw : 'all';
  }

  /// Участники `urltest`-балансировщика, импортированного со стороны подписки.
  List<Profile> get subscriptionBalancerMembers {
    final raw = extra['urltest_members'];
    if (raw is! List || raw.isEmpty) return const [];
    final out = <Profile>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final p = Profile.fromJson(Map<String, dynamic>.from(item));
      if (p.type == 'urltest') continue;
      final skipStub = p.type != 'tailscale' &&
          p.extra['token'] == null &&
          isDummyOrStubServer(
            p.server,
            p.port,
            hasServerPorts: _hasPortRangesInMap(p.extra),
          );
      if (skipStub) continue;
      out.add(p);
    }
    return out;
  }

  /// Является ли профиль готовым `urltest`-балансировщиком из подписки.
  bool get isSubscriptionBalancer =>
      type == 'urltest' &&
      !id.startsWith('auto:') &&
      subscriptionBalancerMembers.isNotEmpty;

  static String _pluralServers(int count) {
    final mod10 = count % 10;
    final mod100 = count % 100;
    if (mod10 == 1 && mod100 != 11) return '$count сервер';
    if (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14)) {
      return '$count сервера';
    }
    return '$count серверов';
  }

  /// Короткая строка с протоколом и адресом для списков серверов.
  String get displayMetaLine => displayMetaLineFor();

  String displayMetaLineFor({SubscriptionEntry? subscription}) {
    if (isSubscriptionBalancer) {
      return 'URLTEST · БАЛАНСИРОВЩИК · ${_pluralServers(subscriptionBalancerMembers.length)}';
    }
    return '${transportLabelFor(subscription: subscription)} · $server:$port';
  }

  bool get isReality =>
      publicKey.isNotEmpty && type != 'wireguard' && type != 'masque';

  static const Set<String> _awgKeys = {
    'jc',
    'jmin',
    'jmax',
    's1',
    's2',
    's3',
    's4',
    'h1',
    'h2',
    'h3',
    'h4',
    'i1',
    'i2',
    'i3',
    'i4',
    'i5',
    'id',
    'ip',
    'ib',
    'itime',
    'header_protection_key',
    'content_padding_addition',
    'rekey_after_time',
    'rekey_timeout',
    'reject_after_time',
    'keepalive_timeout',
    'max_handshake_attempts',
    'random_trailers',
    'disable_cookies',
  };

  bool get isAmneziaWg {
    if (type != 'wireguard') return false;
    for (final k in _awgKeys) {
      final v = extra[k];
      if (v == null) continue;
      if (v is bool && v) return true;
      if (v is num) {
        if (k == 'h1' && v == 1) continue;
        if (k == 'h2' && v == 2) continue;
        if (k == 'h3' && v == 3) continue;
        if (k == 'h4' && v == 4) continue;
        if (v > 0) return true;
      }
      if (v is String) {
        final s = v.trim();
        if (s.isEmpty || s == '0') continue;
        if (k == 'h1' && s == '1') continue;
        if (k == 'h2' && s == '2') continue;
        if (k == 'h3' && s == '3') continue;
        if (k == 'h4' && s == '4') continue;
        return true;
      }
    }
    return false;
  }

  /// Определяет версию протокола AmneziaWG (1.5 / 2.0 / 3.0 / 3.1) по задействованным параметрам.
  String get awgVersionLabel {
    if (!isAmneziaWg) return 'WIREGUARD';
    if (extra['random_trailers'] == true || extra['disable_cookies'] == true) {
      return 'AMNEZIAWG 3.1';
    }
    for (final k in const [
      'header_protection_key',
      'content_padding_addition',
      'id',
      'ip',
      'ib',
      'rekey_after_time',
      'rekey_timeout',
      'reject_after_time',
      'keepalive_timeout',
      'max_handshake_attempts',
    ]) {
      final v = extra[k];
      if (v != null && v.toString().trim().isNotEmpty && v.toString().trim() != '0') {
        return 'AMNEZIAWG 3.0';
      }
    }
    for (final k in const ['s3', 's4', 'i1', 'i2', 'i3', 'i4', 'i5', 'itime']) {
      final v = extra[k];
      if (v is num && v > 0) return 'AMNEZIAWG 2.0';
      if (v is String && v.trim().isNotEmpty && v.trim() != '0') return 'AMNEZIAWG 2.0';
    }
    for (final k in const ['h1', 'h2', 'h3', 'h4']) {
      final v = extra[k];
      if (v is String && v.contains('-')) return 'AMNEZIAWG 2.0';
    }
    return 'AMNEZIAWG';
  }

  static bool isEndpointType(String t) {
    final l = t.trim().toLowerCase();
    return l == 'wireguard' || l == 'openvpn-client' || l == 'tailscale';
  }

  bool get isEndpoint => isEndpointType(type);

  bool get hasTls {
    if (const {
      'wireguard',
      'openvpn-client',
      'tailscale',
      'fptn',
      'shadowsocks',
      'socks',
      'ssh',
      'snell',
      'mtproto',
      'mieru',
      'wdtt',
    }.contains(type)) {
      return false;
    }
    if (const {'hysteria2', 'hysteria', 'tuic', 'anytls', 'naive', 'shadowtls', 'masque', 'trusttunnel', 'openconnect', 'tewfai'}.contains(type)) {
      return true;
    }
    final sec = extra['security']?.toString().toLowerCase() ?? '';
    if (sec == 'none') return false;
    return isReality || sni.isNotEmpty || alpn.isNotEmpty || sec == 'tls' || sec == 'reality';
  }

  /// Режимы обфускации протокола FPTN (синхронизировано с `core-runtime` и `core-config`).
  static const List<(String id, String label)> fptnObfuscationOptions = [
    ('tls', 'TLS Obfuscator 2 (стандарт)'),
    ('none', 'Без обфускации (Plain SNI)'),
    ('reality', 'Reality — Chrome 149 (по умолч.)'),
    ('reality_chrome148', 'Reality — Chrome 148'),
    ('reality_chrome147', 'Reality — Chrome 147'),
    ('reality_chrome146', 'Reality — Chrome 146'),
    ('reality_chrome145', 'Reality — Chrome 145'),
    ('reality_firefox151', 'Reality — Firefox 151'),
    ('reality_firefox150', 'Reality — Firefox 150'),
    ('reality_firefox149', 'Reality — Firefox 149'),
    ('reality_yandex26_4', 'Reality — Yandex 26.4'),
    ('reality_yandex26_3', 'Reality — Yandex 26.3'),
    ('reality_yandex25', 'Reality — Yandex 25'),
    ('reality_yandex24', 'Reality — Yandex 24'),
    ('reality_safari26_5', 'Reality — Safari 26.5'),
    ('reality_safari26_4', 'Reality — Safari 26.4'),
  ];

  static const List<String> fptnRealitySniPresets = [
    'www.cloudflare.com',
    'yandex.ru',
    'vk.com',
    'gosuslugi.ru',
    'google.com',
  ];

  static bool isFptnRealityMode(String raw) {
    final v = raw.trim().toLowerCase();
    return v == 'reality' ||
        v.startsWith('reality_') ||
        v.startsWith('ksnirealitymode');
  }

  static String fptnObfuscationShortLabel(String raw) {
    final v = raw.trim().toLowerCase();
    if (v.isEmpty || v == 'tls' || v == 'tls_obfuscator' || v == 'ktlsobfuscator' || v == '1' || v == 'obfuscation' || v == 'split') {
      return 'TLS OBFS';
    }
    if (v == 'none' || v == 'sni' || v == 'ksni' || v == '0' || v == 'plain' || v == 'auto-sni') {
      return 'PLAIN';
    }
    if (v == 'reality') return 'REALITY';
    if (v.startsWith('reality_')) {
      final suffix = v.substring('reality_'.length).replaceAll('_', ' ');
      return 'REALITY · ${suffix.toUpperCase()}';
    }
    return raw.trim().toUpperCase();
  }

  (String code, String flag, String label)? get detectedCountry =>
      BalancerSettings.detectCountry(name, server: server);

  /// Имя профиля с автоматически подставленным флагом страны (если флаг ещё не указан).
  String get displayName =>
      BalancerSettings.decorateNameWithFlag(name, server: server);

  String effectiveFptnObfuscation({SubscriptionEntry? subscription}) {
    final own = (extra['obfuscation'] ?? extra['bypass_method'] ?? '')
        .toString()
        .trim();
    if (own.isNotEmpty) return own;
    final subVal = subscription?.fptnObfuscation.trim() ?? '';
    return subVal;
  }

  String effectiveFptnSni({SubscriptionEntry? subscription}) {
    final ownExtra = (extra['sni'] ?? '').toString().trim();
    if (ownExtra.isNotEmpty) return ownExtra;
    final ownSni = sni.trim();
    if (ownSni.isNotEmpty) return ownSni;
    return subscription?.fptnSni.trim() ?? '';
  }

  int effectiveFptnMtu({SubscriptionEntry? subscription}) {
    final raw = extra['mtu'];
    final own = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}') ?? 0;
    if (own > 0) return own;
    return subscription?.fptnMtu ?? 0;
  }

  String effectiveFptnNetwork({SubscriptionEntry? subscription}) {
    final raw = extra['network_list'];
    if (raw is String) {
      final v = raw.trim().toLowerCase();
      if (v == 'tcp' || v == 'udp') return v;
    } else if (raw is List) {
      final items = raw
          .map((e) => e.toString().trim().toLowerCase())
          .where((e) => e == 'tcp' || e == 'udp')
          .toSet();
      if (items.length == 1) return items.first;
      if (items.length >= 2) return '';
    }
    final subNet = subscription?.fptnNetwork.trim().toLowerCase() ?? '';
    if (subNet == 'tcp' || subNet == 'udp') return subNet;
    return '';
  }

  /// Полное описание для бейджа: протокол, безопасность, flow, транспорт.
  String get fullTransportLabel => transportLabelFor();

  /// Описание транспорта с учётом настроек родительской подписки (например, режима FPTN).
  String transportLabelFor({SubscriptionEntry? subscription}) {
    if (type == 'urltest') {
      return 'URLTEST · АВТОВЫБОР';
    }
    if (type == 'fptn') {
      final obf = effectiveFptnObfuscation(subscription: subscription);
      final net = effectiveFptnNetwork(subscription: subscription);
      final obfLabel = fptnObfuscationShortLabel(obf);
      return net.isEmpty ? 'FPTN · $obfLabel' : 'FPTN · $obfLabel · ${net.toUpperCase()}';
    }
    final parts = <String>[];
    if (isAmneziaWg) {
      parts.add(awgVersionLabel);
    } else if (type == 'hysteria2') {
      parts.add('HYSTERIA 2');
    } else {
      parts.add(type.toUpperCase());
    }

    if (type == 'wireguard' || type == 'masque') {
      parts.add('UDP');
      return parts.join(' · ');
    }
    if (type == 'wdtt') {
      final mode = (extra['mode'] ?? 'wg').toString().trim().toUpperCase();
      parts.add(mode.isNotEmpty ? mode.replaceAll('_', ' ') : 'WG');
      return parts.join(' · ');
    }
    if (type == 'openvpn-client') {
      final net = (extra['network'] ?? 'udp').toString().trim().toUpperCase();
      return 'OPENVPN · ${net.isEmpty ? "UDP" : net} · STATIC KEY';
    }
    if (type == 'tailscale') {
      final exitNode = (extra['exit_node'] ?? '').toString().trim();
      return exitNode.isNotEmpty ? 'TAILSCALE · EXIT NODE' : 'TAILSCALE · MESH';
    }
    if (type == 'openconnect') {
      final rawFlavor = (extra['flavor'] ?? 'anyconnect').toString().trim().toLowerCase();
      final displayFlavor = rawFlavor == 'gp' ? 'GLOBALPROTECT' : rawFlavor.toUpperCase();
      return 'OPENCONNECT · ${displayFlavor.isEmpty ? "ANYCONNECT" : displayFlavor}';
    }
    if (type == 'hysteria2' || type == 'hysteria' || type == 'tuic') {
      parts.add('QUIC');
      return parts.join(' · ');
    }
    if (type == 'tewfai') {
      parts.add(isReality ? 'Reality' : 'TLS');
      final trList = extra['tewfai_transport'];
      if (trList is List && trList.isNotEmpty) {
        parts.add(trList.map((e) => e.toString().toUpperCase()).join('+'));
      } else {
        parts.add(transport.toUpperCase());
      }
      return parts.join(' · ');
    }
    if (type == 'mieru') {
      final mtr = (extra['mieru_transport'] ?? 'TCP').toString().toUpperCase();
      parts.add(mtr);
      return parts.join(' · ');
    }
    if (type == 'shadowsocks') {
      if (method.startsWith('2022-')) {
        parts.add('SS-2022');
      } else if (method.isNotEmpty) {
        parts.add(method.toUpperCase());
      }
      return parts.join(' · ');
    }

    final sec = extra['security']?.toString().toLowerCase() ?? '';
    if (isReality || sec == 'reality') {
      parts.add('Reality');
    } else if (hasTls) {
      parts.add('TLS');
    }
    if (flow.isNotEmpty) {
      parts.add(flow.replaceAll('xtls-rprx-', ''));
    }
    final trFromExtra = (extra['transport'] is Map)
        ? ((extra['transport'] as Map)['type']?.toString() ?? '')
        : '';
    final effectiveTransport = (transport.isNotEmpty && transport != 'tcp')
        ? transport
        : (trFromExtra.isNotEmpty ? trFromExtra : (transport.isNotEmpty ? transport : 'tcp'));
    parts.add(effectiveTransport.toUpperCase());
    return parts.join(' · ');
  }

  static const Set<String> _allowedWgEndpointFields = {
    'system',
    'name',
    'mtu',
    'listen_port',
    'udp_timeout',
    'udp_mapping',
    'udp_filtering',
    'udp_nat_max',
    'workers',
    'network_strategy',
    'detour',
    'bind_interface',
    'inet4_bind_address',
    'inet6_bind_address',
    'routing_mark',
    'reuse_addr',
    'connect_timeout',
    'tcp_fast_open',
    'tcp_multi_path',
    'udp_fragment',
    'domain_strategy',
    'fallback_delay',
    ..._awgKeys,
  };

  /// Собирает канонический WireGuard/AmneziaWG эндпоинт для массива `endpoints` ядра.
  Map<String, dynamic> toWireGuardEndpoint({String tag = 'proxy'}) {
    final cleanExtra = Map<String, dynamic>.from(extra);
    final privKey = (cleanExtra.remove('private_key') ?? password).toString();
    final pubKey = (cleanExtra.remove('peer_public_key') ??
            cleanExtra.remove('public_key') ??
            publicKey)
        .toString();
    final psk = cleanExtra.remove('pre_shared_key')?.toString() ?? '';
    final reserved = normalizeWgReserved(cleanExtra.remove('reserved'));
    final serverPorts = cleanExtra.remove('server_ports');
    final hopInterval = cleanExtra.remove('hop_interval');
    final hopIntervalMax = cleanExtra.remove('hop_interval_max');
    final rawKeepalive = cleanExtra.remove('persistent_keepalive_interval') ??
        cleanExtra.remove('keepalive');
    Object? keepaliveVal;
    if (rawKeepalive is num && rawKeepalive.toInt() > 0) {
      keepaliveVal = rawKeepalive.toInt();
    } else if (rawKeepalive is String && rawKeepalive.trim().isNotEmpty) {
      final s = rawKeepalive.trim();
      final asInt = int.tryParse(s);
      if (asInt != null && asInt > 0) {
        keepaliveVal = asInt;
      } else if (s.contains('-')) {
        keepaliveVal = s;
      }
    }

    final rawAllowed = cleanExtra.remove('allowed_ips');
    final allowedIps = rawAllowed is List && rawAllowed.isNotEmpty
        ? rawAllowed.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : <String>['0.0.0.0/0', '::/0'];

    final localAddr = cleanExtra.remove('local_address') ?? cleanExtra.remove('address');
    final addrs = localAddr is List && localAddr.isNotEmpty
        ? localAddr.map((e) => e.toString()).toList()
        : (localAddr is String && localAddr.trim().isNotEmpty
            ? localAddr.split(',').map((e) => e.trim()).where((s) => s.isNotEmpty).toList()
            : <String>['10.0.0.2/32']);

    // Нормализуем CPS-цепочки i1..i5 (включая <c>, <b 0x...> и удаление заглушек "0").
    for (final cpsKey in const ['i1', 'i2', 'i3', 'i4', 'i5']) {
      final rawCps = cleanExtra[cpsKey];
      if (rawCps == null) continue;
      final norm = normalizeAwgCpsChain(rawCps.toString());
      if (norm.isEmpty) {
        cleanExtra.remove(cpsKey);
      } else {
        cleanExtra[cpsKey] = norm;
      }
    }

    // AmneziaWG 3.0+: если задан header_protection_key, s1..s4 должны быть >= 12 (по умолчанию 20)
    final hpk = cleanExtra['header_protection_key']?.toString().trim() ?? '';
    if (hpk.isNotEmpty) {
      for (final sk in const ['s1', 's2', 's3', 's4']) {
        final cur = (cleanExtra[sk] is num)
            ? (cleanExtra[sk] as num).toInt()
            : (int.tryParse(cleanExtra[sk]?.toString() ?? '') ?? 0);
        if (cur < 12) {
          cleanExtra[sk] = 20;
        }
      }
    }
    // Если задан явный i1 (или i2 при ip == sip), либо нет обязательного ip при id/ib — очищаем конфликт masquerade.
    final i1 = cleanExtra['i1']?.toString().trim() ?? '';
    final i2 = cleanExtra['i2']?.toString().trim() ?? '';
    final ipProto = cleanExtra['ip']?.toString().trim().toLowerCase() ?? '';
    if (i1.isNotEmpty || (ipProto == 'sip' && i2.isNotEmpty) || ipProto.isEmpty) {
      cleanExtra
        ..remove('id')
        ..remove('ip')
        ..remove('ib');
    }

    cleanExtra.removeWhere((k, v) =>
        !_allowedWgEndpointFields.contains(k) ||
        v == null ||
        (v is String && v.trim().isEmpty));

    final rawMtu = cleanExtra.remove('mtu');
    final parsedMtu = rawMtu is num
        ? rawMtu.toInt()
        : int.tryParse(rawMtu?.toString().trim() ?? '');
    final effectiveWgMtu = (parsedMtu != null && parsedMtu >= 1200 && parsedMtu <= 1500)
        ? parsedMtu
        : 1280;

    return {
      'type': 'wireguard',
      'tag': tag,
      'address': addrs,
      'private_key': privKey,
      'mtu': effectiveWgMtu,
      'peers': [
        {
          'address': server,
          'port': port,
          'public_key': pubKey,
          if (psk.isNotEmpty) 'pre_shared_key': psk,
          'allowed_ips': allowedIps.isEmpty ? ['0.0.0.0/0', '::/0'] : allowedIps,
          'persistent_keepalive_interval': ?keepaliveVal,
          'reserved': ?reserved,
          if (serverPorts is List && serverPorts.isNotEmpty) 'server_ports': serverPorts,
          if (hopInterval != null && hopInterval.toString().trim().isNotEmpty)
            'hop_interval': hopInterval,
          if (hopIntervalMax != null && hopIntervalMax.toString().trim().isNotEmpty)
            'hop_interval_max': hopIntervalMax,
        },
      ],
      ...cleanExtra,
    };
  }

  /// Собирает канонический OpenVPN client эндпоинт для массива `endpoints` ядра.
  Map<String, dynamic> toOpenVpnEndpoint({String tag = 'proxy'}) {
    final cleanExtra = Map<String, dynamic>.from(extra);
    final staticKey = (cleanExtra.remove('static_key') ?? password).toString();
    final rawAddrs = cleanExtra.remove('local_address') ?? cleanExtra.remove('address');
    final addrs = rawAddrs is List && rawAddrs.isNotEmpty
        ? rawAddrs.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : (rawAddrs is String && rawAddrs.trim().isNotEmpty
            ? rawAddrs.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList()
            : <String>['10.8.0.2/24']);
    final net = (cleanExtra.remove('network') ?? 'udp').toString().trim().toLowerCase();
    final cipher = (cleanExtra.remove('cipher') ?? 'AES-256-CBC').toString().trim();
    final auth = (cleanExtra.remove('auth') ?? 'SHA256').toString().trim();
    final kd = (cleanExtra.remove('key_direction') ?? '').toString().trim().toLowerCase();
    final rawMtu = cleanExtra.remove('mtu');
    final parsedMtu = rawMtu is num
        ? rawMtu.toInt()
        : int.tryParse(rawMtu?.toString().trim() ?? '');
    var peerAddr = (cleanExtra.remove('peer_address') ?? '').toString().trim();
    if (peerAddr.isEmpty) {
      for (final cidr in addrs) {
        final ipPart = cidr.split('/').first.trim();
        final octets = ipPart.split('.');
        if (octets.length == 4) {
          final last = int.tryParse(octets[3]);
          if (last != null) {
            peerAddr = '${octets[0]}.${octets[1]}.${octets[2]}.${last == 1 ? 2 : 1}';
            break;
          }
        }
      }
      if (peerAddr.isEmpty) peerAddr = '10.8.0.1';
    }

    return {
      'type': 'openvpn-client',
      'tag': tag,
      'mode': 'static_key',
      'server': server,
      'server_port': port > 0 ? port : 1194,
      'network': net.isEmpty ? 'udp' : net,
      'address': addrs,
      'peer_address': peerAddr,
      if (staticKey.isNotEmpty) 'static_key': staticKey,
      if (kd == 'server' || kd == 'client') 'key_direction': kd,
      'cipher': cipher.isEmpty ? 'AES-256-CBC' : cipher,
      'auth': auth.isEmpty ? 'SHA256' : auth,
      if (parsedMtu != null && parsedMtu >= 576 && parsedMtu <= 65535) 'mtu': parsedMtu,
    };
  }

  /// Собирает канонический Tailscale эндпоинт для массива `endpoints` ядра.
  Map<String, dynamic> toTailscaleEndpoint({
    String tag = 'proxy',
    String filesDir = '',
  }) {
    final authKey = (extra['auth_key'] ?? password).toString().trim();
    final controlUrl = (extra['control_url'] ?? '').toString().trim();
    final resolvedControl = controlUrl.isNotEmpty
        ? controlUrl
        : (server.isNotEmpty && server != 'controlplane.tailscale.com'
            ? (server.startsWith('http://') || server.startsWith('https://')
                ? server
                : 'https://$server')
            : 'https://controlplane.tailscale.com');
    final hostname = (extra['hostname'] ?? '').toString().trim();
    final exitNode = (extra['exit_node'] ?? '').toString().trim();
    final ephemeral = extra['ephemeral'] == true;
    final rawStateDir = (extra['state_directory'] ?? '').toString().trim();
    final resolvedStateDir = rawStateDir.isNotEmpty
        ? rawStateDir
        : (filesDir.isNotEmpty && !ephemeral ? '$filesDir/tailscale-$tag' : '');
    final rawListenPort = extra['listen_port'];
    final listenPort = rawListenPort is num
        ? rawListenPort.toInt()
        : int.tryParse(rawListenPort?.toString().trim() ?? '');
    final rawAdvRoutes = extra['advertise_routes'];
    final advRoutes = rawAdvRoutes is List
        ? rawAdvRoutes.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : (rawAdvRoutes is String && rawAdvRoutes.trim().isNotEmpty
            ? rawAdvRoutes
                .split(',')
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty)
                .toList()
            : <String>[]);

    return {
      'type': 'tailscale',
      'tag': tag,
      'control_url': resolvedControl,
      if (authKey.isNotEmpty) 'auth_key': authKey,
      if (hostname.isNotEmpty) 'hostname': hostname,
      if (ephemeral) 'ephemeral': true,
      if (resolvedStateDir.isNotEmpty) 'state_directory': resolvedStateDir,
      if (extra['accept_routes'] == true) 'accept_routes': true,
      if (exitNode.isNotEmpty) 'exit_node': exitNode,
      if (extra['exit_node_allow_lan_access'] == true) 'exit_node_allow_lan_access': true,
      if (extra['advertise_exit_node'] == true) 'advertise_exit_node': true,
      if (advRoutes.isNotEmpty) 'advertise_routes': advRoutes,
      if (listenPort != null && listenPort > 0 && listenPort <= 65535) 'listen_port': listenPort,
    };
  }

  /// Собирает канонический outbound `tachyon-core` для этого профиля.
  ///
  /// `tag` переопределяется, когда `proxy` занят группой подписки.
  Map<String, dynamic> toOutbound({
    String tag = 'proxy',
    String filesDir = '',
    SubscriptionEntry? subscription,
  }) {
    if (type == 'wireguard') {
      return toWireGuardEndpoint(tag: tag);
    }
    if (type == 'openvpn-client') {
      return toOpenVpnEndpoint(tag: tag);
    }
    if (type == 'tailscale') {
      return toTailscaleEndpoint(tag: tag, filesDir: filesDir);
    }
    final cleanExtra = Map<String, dynamic>.from(extra);
    final security = cleanExtra.remove('security')?.toString().toLowerCase() ?? '';
    final vmessSecurity = cleanExtra.remove('vmess_security')?.toString() ?? '';
    final rawFp = cleanExtra.remove('fp')?.toString() ?? '';
    final fp = normalizeUtlsFingerprint(rawFp);
    final pq = cleanExtra.remove('pq') == true;
    cleanExtra
      ..remove('pcs')
      ..remove('chain_outbounds')
      ..remove('network_scope')
      ..remove('urltest_members')
      ..remove('urltest_url')
      ..remove('urltest_interval');
    if (type == 'urltest') {
      return {
        'type': 'urltest',
        'tag': tag,
        'outbounds': const <String>[],
      };
    }
    final certSha256Pins = sanitizeCertificateSha256Pins(
      cleanExtra.remove('certificate_sha256'),
    );
    if (cleanExtra['transport'] is Map) {
      final tr = cleanExtra['transport'] as Map;
      final trType = tr['type']?.toString().toLowerCase();
      if (trType == 'xhttp' || trType == 'splithttp') {
        cleanExtra['transport'] = normalizeXhttpTransport(Map<String, dynamic>.from(tr));
      }
    }
    sanitizeDialerFragmentOptions(cleanExtra, outboundType: type);

    String? normalizeGoDuration(Object? raw) {
      if (raw == null) return null;
      if (raw is num) {
        final v = raw.toInt();
        return v > 0 ? '${v}s' : null;
      }
      final s = raw.toString().trim();
      if (s.isEmpty) return null;
      if (RegExp(r'^\d+$').hasMatch(s)) return '${s}s';
      return s;
    }

    Map<String, dynamic> buildTlsObject({
      bool forceEnabled = false,
      bool allowInsecureFlag = true,
    }) {
      final existingTls = cleanExtra.remove('tls');
      final tls = existingTls is Map
          ? Map<String, dynamic>.from(existingTls)
          : <String, dynamic>{};
      tls['enabled'] = true;
      if (sni.isNotEmpty) {
        tls['server_name'] = sni;
      } else if (!tls.containsKey('server_name') &&
          server.isNotEmpty &&
          (forceEnabled || cleanExtra['transport'] != null)) {
        tls['server_name'] = server;
      }
      if (alpn.isNotEmpty) tls['alpn'] = alpn;
      if (allowInsecureFlag) {
        if (allowInsecure) tls['insecure'] = true;
      } else {
        // tachyon-core запрещает insecure и disable_sni на naive outbound.
        tls.remove('insecure');
        tls.remove('disable_sni');
      }
      if (certSha256Pins.isNotEmpty) {
        tls['certificate_sha256'] = certSha256Pins;
      } else if (tls.containsKey('certificate_sha256')) {
        final existingPins = sanitizeCertificateSha256Pins(
          tls['certificate_sha256'],
        );
        if (existingPins.isNotEmpty) {
          tls['certificate_sha256'] = existingPins;
        } else {
          tls.remove('certificate_sha256');
        }
      }
      if (pq) tls['pq'] = true;
      if (fp.isNotEmpty) {
        tls['utls'] = {'enabled': true, 'fingerprint': fp};
      } else if (tls['utls'] is Map) {
        final u = Map<String, dynamic>.from(tls['utls'] as Map);
        final existingFp = u['fingerprint']?.toString() ?? '';
        u['enabled'] = u['enabled'] ?? true;
        u['fingerprint'] = existingFp.isNotEmpty
            ? normalizeUtlsFingerprint(existingFp)
            : 'chrome';
        tls['utls'] = u;
      } else if (isReality) {
        tls['utls'] = {'enabled': true, 'fingerprint': 'chrome'};
      }
      if (isReality) {
        final cleanSid = normalizeRealityShortId(shortId);
        tls['reality'] = {
          'enabled': true,
          'public_key': publicKey.trim(),
          if (cleanSid.isNotEmpty) 'short_id': cleanSid,
          if (pq) 'support_x25519mlkem768': true,
        };
      }
      return tls;
    }

    final shouldUseTls = security != 'none' &&
        (isReality ||
            security == 'tls' ||
            security == 'reality' ||
            security == 'xtls' ||
            sni.isNotEmpty ||
            alpn.isNotEmpty ||
            allowInsecure ||
            certSha256Pins.isNotEmpty ||
            cleanExtra['tls'] is Map);

    switch (type) {
      case 'vless':
        final outbound = <String, dynamic>{
          'type': 'vless',
          'tag': tag,
          'server': server,
          'server_port': port,
          'uuid': uuid,
        };
        if (shouldUseTls || (security != 'none' && cleanExtra['transport'] == null)) {
          outbound['tls'] = buildTlsObject();
        }
        final cleanFlow = normalizeVlessFlow(flow);
        if (cleanFlow.isNotEmpty) outbound['flow'] = cleanFlow;
        final rawPe = cleanExtra['packet_encoding']?.toString().trim().toLowerCase() ?? '';
        cleanExtra['packet_encoding'] = rawPe == 'packetaddr' ? 'packetaddr' : 'xudp';
        return outbound..addAll(cleanExtra);

      case 'vmess':
        final outbound = <String, dynamic>{
          'type': 'vmess',
          'tag': tag,
          'server': server,
          'server_port': port,
          'uuid': uuid,
          'security': vmessSecurity.isNotEmpty ? vmessSecurity : 'auto',
        };
        if (shouldUseTls) {
          outbound['tls'] = buildTlsObject();
        }
        return outbound..addAll(cleanExtra);

      case 'trojan':
        final outbound = <String, dynamic>{
          'type': 'trojan',
          'tag': tag,
          'server': server,
          'server_port': port,
          'password': password,
        };
        if (security != 'none') {
          outbound['tls'] = buildTlsObject(forceEnabled: true);
        }
        return outbound..addAll(cleanExtra);

      case 'shadowsocks':
        return {
          'type': 'shadowsocks',
          'tag': tag,
          'server': server,
          'server_port': port,
          'method': method.isEmpty ? 'aes-256-gcm' : method,
          'password': password,
        }..addAll(cleanExtra);

      case 'hysteria2':
        final hopInterval = normalizeGoDuration(cleanExtra.remove('hop_interval'));
        if (hopInterval != null) cleanExtra['hop_interval'] = hopInterval;
        final rawObfs = cleanExtra.remove('obfs');
        final obfsPw = cleanExtra.remove('obfs-password')?.toString() ?? '';
        Map<String, dynamic>? obfsObj;
        if (rawObfs is Map) {
          obfsObj = Map<String, dynamic>.from(rawObfs);
        } else if (rawObfs is String && rawObfs.isNotEmpty && rawObfs != 'none') {
          obfsObj = {'type': rawObfs, 'password': obfsPw};
        }
        return {
          'type': 'hysteria2',
          'tag': tag,
          'server': server,
          'server_port': port,
          'password': password,
          'obfs': ?obfsObj,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'hysteria':
        return {
          'type': 'hysteria',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (password.isNotEmpty && !cleanExtra.containsKey('auth_str'))
            'auth_str': password,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'tuic':
        final hb = normalizeGoDuration(
          cleanExtra.remove('heartbeat') ?? cleanExtra.remove('heartbeat_interval'),
        );
        if (hb != null) cleanExtra['heartbeat'] = hb;
        return {
          'type': 'tuic',
          'tag': tag,
          'server': server,
          'server_port': port,
          'uuid': uuid,
          'password': password,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'anytls':
        return {
          'type': 'anytls',
          'tag': tag,
          'server': server,
          'server_port': port,
          'password': password,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'naive':
        return {
          'type': 'naive',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (password.isNotEmpty) 'password': password,
          if (transport == 'quic' || cleanExtra['quic'] == true) 'quic': true,
          'tls': buildTlsObject(forceEnabled: true, allowInsecureFlag: false),
        }..addAll(cleanExtra);

      case 'snell':
        final psk = (cleanExtra.remove('psk') ?? password).toString();
        final rawVer = cleanExtra.remove('version');
        final parsedVer = rawVer is num
            ? rawVer.toInt()
            : int.tryParse(rawVer?.toString().trim() ?? '');
        final ver = (parsedVer == 4 || parsedVer == 5 || parsedVer == 6) ? parsedVer : 5;
        cleanExtra.remove('tls');
        final rawObfs = cleanExtra['obfs'];
        if (rawObfs is String) {
          cleanExtra.remove('obfs');
          final m = rawObfs.trim();
          if (m.isNotEmpty && m != 'none' && !cleanExtra.containsKey('obfs_mode')) {
            cleanExtra['obfs_mode'] = m;
          }
        }
        if (ver == 6) {
          cleanExtra.remove('obfs');
          cleanExtra.remove('obfs_mode');
          cleanExtra.remove('obfs_host');
          cleanExtra.remove('udp_over_tcp');
        } else {
          cleanExtra.remove('mode');
        }
        return {
          'type': 'snell',
          'tag': tag,
          'server': server,
          'server_port': port,
          'psk': psk,
          'version': ver,
        }..addAll(cleanExtra);

      case 'shadowtls':
        return {
          'type': 'shadowtls',
          'tag': tag,
          'server': server,
          'server_port': port,
          'version': (cleanExtra.remove('version') as num?)?.toInt() ?? 3,
          'password': password,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'fptn':
        cleanExtra.remove('tls');
        final fptnDialer = <String, dynamic>{};
        for (final key in const [
          'detour',
          'domain_resolver',
          'connect_timeout',
          'bind_interface',
          'routing_mark',
        ]) {
          final v = cleanExtra.remove(key);
          if (v != null && v.toString().trim().isNotEmpty) {
            fptnDialer[key] = v;
          }
        }
        final obf = effectiveFptnObfuscation(subscription: subscription);
        var effSni = effectiveFptnSni(subscription: subscription);
        if (isFptnRealityMode(obf) && (effSni.length < 4 || effSni.length > 64)) {
          final hostIsIp = InternetAddress.tryParse(server.trim()) != null;
          if (!hostIsIp && server.trim().length >= 4 && server.trim().length <= 64) {
            effSni = server.trim();
          } else {
            effSni = 'www.cloudflare.com';
          }
        }
        final effMtu = effectiveFptnMtu(subscription: subscription);
        final effNet = effectiveFptnNetwork(subscription: subscription);
        final fptnKnobs = <String, dynamic>{
          if (obf.isNotEmpty) 'obfuscation': obf,
          if (effSni.isNotEmpty) 'sni': effSni,
          if (effMtu >= 576 && effMtu <= 1500) 'mtu': effMtu,
          if (effNet == 'tcp' || effNet == 'udp') 'network_list': [effNet],
          ...fptnDialer,
        };
        final token = cleanExtra.remove('token')?.toString().trim() ?? '';
        if (token.isNotEmpty) {
          return {
            'type': 'fptn',
            'tag': tag,
            'token': token,
            ...fptnKnobs,
          };
        }
        final username = (cleanExtra.remove('username') ?? cleanExtra.remove('user') ?? '')
            .toString()
            .trim();
        final md5 = (cleanExtra.remove('md5_fingerprint') ?? '').toString().trim();
        return {
          'type': 'fptn',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (username.isNotEmpty) 'username': username,
          if (password.isNotEmpty) 'password': password,
          if (md5.isNotEmpty) 'md5_fingerprint': md5,
          ...fptnKnobs,
        };

      case 'socks':
        cleanExtra.remove('tls');
        return {
          'type': 'socks',
          'tag': tag,
          'server': server,
          'server_port': port,
          'version': (cleanExtra.remove('version') ?? '5').toString(),
          if (password.isNotEmpty) 'password': password,
        }..addAll(cleanExtra);

      case 'http':
        final outbound = <String, dynamic>{
          'type': 'http',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (password.isNotEmpty) 'password': password,
        };
        if (shouldUseTls) outbound['tls'] = buildTlsObject(forceEnabled: true);
        return outbound..addAll(cleanExtra);

      case 'ssh':
        cleanExtra.remove('tls');
        return {
          'type': 'ssh',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (password.isNotEmpty) 'password': password,
        }..addAll(cleanExtra);

      case 'mtproto':
        cleanExtra.remove('tls');
        final mtTr = cleanExtra.remove('mtproto_transport')?.toString() ?? '';
        return {
          'type': 'mtproto',
          'tag': tag,
          'server': server,
          'server_port': port,
          'secret': (cleanExtra.remove('secret') ?? password).toString(),
          if (mtTr.isNotEmpty) 'transport': mtTr,
          if (sni.isNotEmpty) 'tls': {'enabled': true, 'server_name': sni},
        }..addAll(cleanExtra);

      case 'mieru':
        cleanExtra.remove('tls');
        final mieruTr = (cleanExtra.remove('mieru_transport') ?? 'TCP').toString().toUpperCase();
        final hasPortRanges = cleanExtra['server_ports'] is List &&
            (cleanExtra['server_ports'] as List).isNotEmpty;
        return {
          'type': 'mieru',
          'tag': tag,
          'server': server,
          if (!hasPortRanges) 'server_port': port,
          'transport': mieruTr == 'UDP' ? 'UDP' : 'TCP',
          if (password.isNotEmpty) 'password': password,
        }..addAll(cleanExtra);

      case 'tewfai':
        final tewfaiTr = cleanExtra.remove('tewfai_transport');
        return {
          'type': 'tewfai',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (uuid.isNotEmpty) 'uuid': uuid,
          if (password.isNotEmpty) 'password': password,
          'transport': ?tewfaiTr,
          if (security != 'none') 'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'masque':
        final privKey = (cleanExtra.remove('private_key') ?? password).toString();
        final pubKey = (cleanExtra.remove('public_key') ??
                cleanExtra.remove('peer_public_key') ??
                publicKey)
            .toString();
        final outbound = <String, dynamic>{
          'type': 'masque',
          'tag': tag,
          'server': server,
          'server_port': port,
          if (privKey.isNotEmpty) 'private_key': privKey,
          if (pubKey.isNotEmpty) 'public_key': pubKey,
        };
        if (shouldUseTls || cleanExtra['profile'] == 'standard') {
          outbound['tls'] = buildTlsObject(forceEnabled: true);
        }
        return outbound..addAll(cleanExtra);

      case 'trusttunnel':
      case 'openconnect':
        final rawOcMtu = cleanExtra.remove('mtu')?.toString().trim() ?? '';
        if (cleanExtra['username'] == null && cleanExtra['user'] != null) {
          cleanExtra['username'] = cleanExtra.remove('user');
        } else {
          cleanExtra.remove('user');
        }
        return {
          'type': type,
          'tag': tag,
          'server': server,
          'server_port': port,
          if (password.isNotEmpty) 'password': password,
          if (rawOcMtu.isNotEmpty) 'mtu': rawOcMtu,
          'tls': buildTlsObject(forceEnabled: true),
        }..addAll(cleanExtra);

      case 'wdtt':
        cleanExtra.remove('tls');
        int? parsePositiveInt(Object? raw) =>
            raw is num ? raw.toInt() : int.tryParse(raw?.toString().trim() ?? '');
        final wdttRawPort = parsePositiveInt(cleanExtra.remove('raw_port'));
        final wdttWgPort = parsePositiveInt(cleanExtra.remove('wg_port'));
        final wdttLocalPort = parsePositiveInt(cleanExtra.remove('local_port'));
        final wdttWorkers = parsePositiveInt(cleanExtra.remove('workers'));
        final wdttMtu = parsePositiveInt(cleanExtra.remove('mtu'));
        return {
          'type': 'wdtt',
          'tag': tag,
          'server': server,
          'server_port': port,
          'password': password,
          if (wdttRawPort != null && wdttRawPort > 0) 'raw_port': wdttRawPort,
          if (wdttWgPort != null && wdttWgPort > 0) 'wg_port': wdttWgPort,
          if (wdttLocalPort != null && wdttLocalPort > 0) 'local_port': wdttLocalPort,
          if (wdttWorkers != null && wdttWorkers >= 1 && wdttWorkers <= 126)
            'workers': wdttWorkers,
          if (wdttMtu != null && wdttMtu >= 576 && wdttMtu <= 1500) 'mtu': wdttMtu,
        }..addAll(cleanExtra);

      default:
        final outbound = <String, dynamic>{
          'type': type,
          'tag': tag,
          'server': server,
          'server_port': port,
          if (uuid.isNotEmpty) 'uuid': uuid,
          if (password.isNotEmpty) 'password': password,
        };
        if (shouldUseTls) {
          outbound['tls'] = buildTlsObject();
        }
        return outbound..addAll(cleanExtra);
    }
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'type': type,
        'server': server,
        'port': port,
        'uuid': uuid,
        'password': password,
        'method': method,
        'transport': transport,
        'sni': sni,
        'alpn': alpn,
        'allowInsecure': allowInsecure,
        'flow': flow,
        'publicKey': publicKey,
        'shortId': shortId,
        'subscriptionId': subscriptionId,
        if (extra.isNotEmpty) 'extra': extra,
      };

  static Profile fromJson(Map<String, dynamic> json) {
    final rawExtra = ((json['extra'] as Map?) ?? const {})
        .map((key, value) => MapEntry(key.toString(), value));
    if (rawExtra['transport'] is Map) {
      final tr = Map<String, dynamic>.from(rawExtra['transport'] as Map);
      final trType = tr['type']?.toString().toLowerCase() ?? '';
      if (trType == 'xhttp' || trType == 'splithttp') {
        rawExtra['transport'] = normalizeXhttpTransport(tr);
      }
    }
    sanitizeDialerFragmentOptions(
      rawExtra,
      outboundType: ((json['type'] as String?) ?? 'vless').toLowerCase(),
    );
    if (rawExtra['chain_outbounds'] is List) {
      rawExtra['chain_outbounds'] = (rawExtra['chain_outbounds'] as List)
          .whereType<Map>()
          .map((h) => normalizeOutboundNode(Map<String, dynamic>.from(h)))
          .toList(growable: false);
    }
    final profType = ((json['type'] as String?) ?? 'vless').toLowerCase();
    final savedTransport = (json['transport'] as String?) ?? '';
    final trFromExtra = (rawExtra['transport'] is Map)
        ? ((rawExtra['transport'] as Map)['type']?.toString() ?? '')
        : '';
    var effectiveTransport = (savedTransport.isNotEmpty && savedTransport != 'tcp')
        ? savedTransport
        : (trFromExtra.isNotEmpty ? trFromExtra : 'tcp');
    if (effectiveTransport == 'tcp') {
      if (profType == 'naive' &&
          (rawExtra['quic'] == true ||
              rawExtra['network']?.toString().toLowerCase() == 'udp')) {
        effectiveTransport = 'quic';
      } else if (profType == 'hysteria2' ||
          profType == 'hysteria' ||
          profType == 'tuic' ||
          profType == 'masque') {
        effectiveTransport = 'quic';
      } else if (profType == 'wireguard') {
        effectiveTransport = 'udp';
      }
    }

    return Profile(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      type: profType,
      server: (json['server'] as String?) ?? '',
      port: (json['port'] as num?)?.toInt() ?? 443,
      uuid: (json['uuid'] as String?) ?? '',
      password: (json['password'] as String?) ?? '',
      method: (json['method'] as String?) ?? '',
      transport: effectiveTransport,
      sni: (json['sni'] as String?) ?? '',
      alpn: ((json['alpn'] as List?) ?? const [])
          .map((item) => item.toString())
          .toList(growable: false),
      allowInsecure: json['allowInsecure'] == true,
      flow: (json['flow'] as String?) ?? '',
      publicKey: (json['publicKey'] as String?) ?? '',
      shortId: (json['shortId'] as String?) ?? '',
      subscriptionId: (json['subscriptionId'] as String?) ??
          (json['subscription_id'] as String?) ??
          '',
      extra: rawExtra,
    );
  }

  /// Собирает стандартную ссылку (`vless://`, `vmess://`, `trojan://`, `ss://`, `hy2://`,
  /// `tuic://`, `wg://`, `anytls://`, `naive+https://`, `snell://`, `socks5://`)
  /// или JSON-строку для экспорта и генерации QR-кода.
  String toShareUri() {
    final encodedName = Uri.encodeComponent(name.isNotEmpty ? name : '$server:$port');
    final hostFmt = server.contains(':') && !server.startsWith('[') ? '[$server]' : server;
    final trMap = extra['transport'] is Map
        ? Map<String, dynamic>.from(extra['transport'] as Map)
        : null;
    final net = (trMap?['type']?.toString() ?? transport).toLowerCase();

    void appendTransportParams(Map<String, String> params) {
      params['type'] = net.isEmpty ? 'tcp' : net;
      if (trMap == null) return;
      if (trMap['path'] != null && trMap['path'].toString().isNotEmpty) {
        params['path'] = trMap['path'].toString();
      }
      if (trMap['host'] != null) {
        final h = trMap['host'];
        params['host'] = h is List ? h.join(',') : h.toString();
      } else if (trMap['headers'] is Map && (trMap['headers'] as Map)['Host'] != null) {
        params['host'] = (trMap['headers'] as Map)['Host'].toString();
      }
      if (trMap['mode'] != null && trMap['mode'].toString().isNotEmpty) {
        params['mode'] = trMap['mode'].toString();
      }
      if (trMap['service_name'] != null && trMap['service_name'].toString().isNotEmpty) {
        params['serviceName'] = trMap['service_name'].toString();
      }
    }

    switch (type) {
      case 'vless':
        final params = <String, String>{};
        if (extra['encryption'] != null && extra['encryption'].toString().isNotEmpty) {
          params['encryption'] = extra['encryption'].toString();
        } else {
          params['encryption'] = 'none';
        }
        appendTransportParams(params);
        final sec = extra['security']?.toString().toLowerCase() ?? '';
        if (isReality || sec == 'reality') {
          params['security'] = 'reality';
          if (publicKey.isNotEmpty) params['pbk'] = publicKey;
          if (shortId.isNotEmpty) params['sid'] = shortId;
        } else if (hasTls) {
          params['security'] = 'tls';
        } else {
          params['security'] = 'none';
        }
        if (sni.isNotEmpty) params['sni'] = sni;
        if (flow.isNotEmpty) params['flow'] = flow;
        final fp = extra['fp']?.toString() ?? '';
        if (fp.isNotEmpty) {
          params['fp'] = fp;
        } else if (isReality) {
          params['fp'] = 'chrome';
        }
        if (alpn.isNotEmpty) params['alpn'] = alpn.join(',');
        if (allowInsecure) params['allowInsecure'] = '1';
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'vless://$uuid@$hostFmt:$port?$q#$encodedName';

      case 'vmess':
        final v2 = <String, dynamic>{
          'v': '2',
          'ps': name.isNotEmpty ? name : '$server:$port',
          'add': server,
          'port': port.toString(),
          'id': uuid,
          'aid': (extra['alter_id'] ?? 0).toString(),
          'scy': (extra['vmess_security'] ?? 'auto').toString(),
          'net': net.isEmpty ? 'tcp' : net,
          'type': 'none',
          'host': (trMap?['host'] ?? '').toString(),
          'path': (trMap?['path'] ?? trMap?['service_name'] ?? '').toString(),
          'tls': hasTls ? 'tls' : '',
          if (sni.isNotEmpty) 'sni': sni,
          if (alpn.isNotEmpty) 'alpn': alpn.join(','),
          if (extra['fp'] != null) 'fp': extra['fp'].toString(),
        };
        final encoded = base64.encode(utf8.encode(jsonEncode(v2)));
        return 'vmess://$encoded';

      case 'trojan':
        final params = <String, String>{};
        appendTransportParams(params);
        if (isReality) {
          params['security'] = 'reality';
          if (publicKey.isNotEmpty) params['pbk'] = publicKey;
          if (shortId.isNotEmpty) params['sid'] = shortId;
        }
        if (sni.isNotEmpty) params['sni'] = sni;
        if (alpn.isNotEmpty) params['alpn'] = alpn.join(',');
        if (allowInsecure) params['allowInsecure'] = '1';
        if (extra['fp'] != null && extra['fp'].toString().isNotEmpty) {
          params['fp'] = extra['fp'].toString();
        }
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'trojan://${Uri.encodeComponent(password)}@$hostFmt:$port?$q#$encodedName';

      case 'shadowsocks':
        final creds = base64Url
            .encode(utf8.encode('${method.isEmpty ? "aes-256-gcm" : method}:$password'))
            .replaceAll('=', '');
        final params = <String, String>{
          if (extra['udp_over_tcp'] == true) 'uot': '1',
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'ss://$creds@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'hysteria2':
        final obfsMap = extra['obfs'] is Map ? extra['obfs'] as Map : null;
        final obfsType = obfsMap != null ? obfsMap['type']?.toString() : extra['obfs']?.toString();
        final obfsPw = obfsMap != null
            ? obfsMap['password']?.toString()
            : extra['obfs-password']?.toString();
        final params = <String, String>{
          if (sni.isNotEmpty) 'sni': sni,
          if (alpn.isNotEmpty) 'alpn': alpn.join(','),
          if (allowInsecure) 'insecure': '1',
          if (obfsType != null && obfsType.isNotEmpty) 'obfs': obfsType,
          if (obfsPw != null && obfsPw.isNotEmpty) 'obfs-password': obfsPw,
          if (extra['server_ports'] is List && (extra['server_ports'] as List).isNotEmpty)
            'mport': (extra['server_ports'] as List).join(','),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'hy2://${Uri.encodeComponent(password)}@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'tuic':
        final params = <String, String>{
          if (sni.isNotEmpty) 'sni': sni,
          if (alpn.isNotEmpty) 'alpn': alpn.join(','),
          if (allowInsecure) 'allowInsecure': '1',
          if (extra['congestion_control'] != null)
            'congestion_control': extra['congestion_control'].toString(),
          if (extra['udp_relay_mode'] != null)
            'udp_relay_mode': extra['udp_relay_mode'].toString(),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'tuic://$uuid:${Uri.encodeComponent(password)}@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'wireguard':
        final privKey = (extra['private_key'] ?? password).toString();
        final pubKey = (extra['peer_public_key'] ?? publicKey).toString();
        final addrs = extra['local_address'] is List
            ? (extra['local_address'] as List).join(',')
            : '10.0.0.2/32';
        final params = <String, String>{
          'publickey': pubKey,
          'address': addrs,
          if (extra['pre_shared_key'] != null && extra['pre_shared_key'].toString().isNotEmpty)
            'psk': extra['pre_shared_key'].toString(),
          if (extra['mtu'] != null) 'mtu': extra['mtu'].toString(),
          if (extra['persistent_keepalive_interval'] != null)
            'keepalive': extra['persistent_keepalive_interval'].toString(),
        };
        final reservedBytes = normalizeWgReserved(extra['reserved']);
        if (reservedBytes != null) {
          params['reserved'] = reservedBytes.join(',');
        }
        if (extra['server_ports'] is List && (extra['server_ports'] as List).isNotEmpty) {
          params['server_ports'] = (extra['server_ports'] as List).join(',');
        }
        for (final k in const [
          'jc',
          'jmin',
          'jmax',
          's1',
          's2',
          's3',
          's4',
          'h1',
          'h2',
          'h3',
          'h4',
          'i1',
          'i2',
          'i3',
          'i4',
          'i5',
          'id',
          'ib',
          'itime',
          'header_protection_key',
          'content_padding_addition',
          'rekey_after_time',
          'rekey_timeout',
          'reject_after_time',
          'keepalive_timeout',
          'max_handshake_attempts',
          'hop_interval',
          'hop_interval_max',
        ]) {
          final rawVal = extra[k];
          if (rawVal == null) continue;
          final s = (k == 'i1' || k == 'i2' || k == 'i3' || k == 'i4' || k == 'i5')
              ? normalizeAwgCpsChain(rawVal.toString())
              : rawVal.toString().trim();
          if (s.isNotEmpty) {
            params[k] = s;
          }
        }
        if (extra['ip'] != null && extra['ip'].toString().isNotEmpty) {
          params['awg_ip'] = extra['ip'].toString();
        }
        for (final bk in const ['random_trailers', 'disable_cookies']) {
          if (extra[bk] == true) {
            params[bk] = '1';
          }
        }
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        final scheme = isAmneziaWg ? 'amneziawg' : 'wg';
        return '$scheme://${Uri.encodeComponent(privKey)}@$hostFmt:$port?$q#$encodedName';

      case 'anytls':
        final params = <String, String>{
          if (sni.isNotEmpty) 'sni': sni,
          if (allowInsecure) 'insecure': '1',
          if (isReality) 'security': 'reality',
          if (publicKey.isNotEmpty) 'pbk': publicKey,
          if (shortId.isNotEmpty) 'sid': shortId,
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'anytls://${Uri.encodeComponent(password)}@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'naive':
        final scheme = (extra['quic'] == true || transport == 'quic')
            ? 'naive+quic'
            : 'naive+https';
        final user = (extra['username'] ?? '').toString();
        return '$scheme://${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@$hostFmt:$port#$encodedName';

      case 'snell':
        final psk = (extra['psk'] ?? password).toString();
        final ver = (extra['version'] ?? 5).toString();
        return 'snell://${Uri.encodeComponent(psk)}@$hostFmt:$port?version=$ver#$encodedName';

      case 'socks':
        final user = (extra['username'] ?? '').toString();
        final auth = user.isNotEmpty
            ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@'
            : '';
        return 'socks5://$auth$hostFmt:$port#$encodedName';

      case 'http':
        final user = (extra['username'] ?? '').toString();
        final auth = user.isNotEmpty
            ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@'
            : '';
        final scheme = hasTls ? 'https' : 'http';
        return '$scheme://$auth$hostFmt:$port#$encodedName';

      case 'ssh':
        final user = (extra['user'] ?? 'root').toString();
        final auth = password.isNotEmpty
            ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@'
            : '${Uri.encodeComponent(user)}@';
        return 'ssh://$auth$hostFmt:$port#$encodedName';

      case 'tewfai':
        final trList = extra['tewfai_transport'];
        final trStr = trList is List ? trList.join(',') : transport;
        final ho = extra['handover'];
        final hoMap = ho is Map ? ho : null;
        final hoEnabled = ho == true || (hoMap != null && hoMap['enabled'] != false);
        final sh = extra['shaper'] is Map ? extra['shaper'] as Map : null;
        final shMode = (sh?['mode'] ?? '').toString();
        final params = <String, String>{
          if (sni.isNotEmpty) 'sni': sni,
          if (allowInsecure) 'insecure': '1',
          if (extra['pcs'] != null) 'pcs': extra['pcs'].toString(),
          if (trStr.isNotEmpty) 'transport': trStr,
          if (extra['inner_cipher'] != null) 'inner_cipher': extra['inner_cipher'].toString(),
          if (extra['morph_profile'] != null) 'morph_profile': extra['morph_profile'].toString(),
          if (extra['pqc'] == true) 'pqc': '1',
          if (hoEnabled) 'handover': '1',
          if (hoEnabled && hoMap?['rotate_secs'] != null)
            'rotate_secs': hoMap!['rotate_secs'].toString(),
          if (hoEnabled && hoMap?['rotate_mb'] != null)
            'rotate_mb': hoMap!['rotate_mb'].toString(),
          if (extra['fec'] == true) 'fec': '1',
          if (extra['desync'] == true) 'desync': '1',
          if (sh != null && shMode != 'off') ...{
            'shaper': '1',
            'shaper_profile': shMode.isEmpty ? 'adaptive' : shMode,
          },
          if (extra['mtu'] != null) 'mtu': extra['mtu'].toString(),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'tewfai://$uuid:${Uri.encodeComponent(password)}@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'mieru':
        final user = (extra['username'] ?? '').toString();
        final mtr = (extra['mieru_transport'] ?? 'TCP').toString().toUpperCase();
        final portRanges = extra['server_ports'] is List &&
                (extra['server_ports'] as List).isNotEmpty
            ? (extra['server_ports'] as List).join(',')
            : '$port';
        final params = <String, String>{
          'port': portRanges,
          'protocol': mtr,
          'profile': name.isNotEmpty ? name : '$server:$port',
          if (extra['multiplexing'] != null && extra['multiplexing'].toString().isNotEmpty)
            'multiplexing': extra['multiplexing'].toString(),
          if (extra['mtu'] != null) 'mtu': extra['mtu'].toString(),
          if (extra['traffic_pattern'] != null &&
              extra['traffic_pattern'].toString().isNotEmpty)
            'traffic-pattern': extra['traffic_pattern'].toString(),
          if (extra['handshake_mode'] != null &&
              extra['handshake_mode'].toString().isNotEmpty)
            'handshake-mode': extra['handshake_mode'].toString(),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'mierus://${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@$hostFmt?$q';

      case 'mtproto':
        return 'https://t.me/proxy?server=${Uri.encodeQueryComponent(server)}&port=$port&secret=${Uri.encodeQueryComponent(password)}#$encodedName';

      case 'hysteria':
        final authStr = (extra['auth_str'] ?? password).toString();
        final params = <String, String>{
          if (authStr.isNotEmpty) 'auth': authStr,
          if (sni.isNotEmpty) 'peer': sni,
          if (alpn.isNotEmpty) 'alpn': alpn.join(','),
          if (allowInsecure) 'insecure': '1',
          if (extra['obfs'] != null && extra['obfs'].toString().isNotEmpty)
            'obfsParam': extra['obfs'].toString(),
          if (extra['up_mbps'] != null) 'upmbps': extra['up_mbps'].toString(),
          if (extra['down_mbps'] != null) 'downmbps': extra['down_mbps'].toString(),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'hysteria://$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'masque':
        final privKey = (extra['private_key'] ?? password).toString();
        final pubKey = (extra['public_key'] ?? extra['peer_public_key'] ?? publicKey).toString();
        final params = <String, String>{
          if (privKey.isNotEmpty) 'private_key': privKey,
          if (pubKey.isNotEmpty) 'public_key': pubKey,
          if (sni.isNotEmpty) 'sni': sni,
          if (extra['profile'] != null && extra['profile'].toString().isNotEmpty)
            'profile': extra['profile'].toString(),
          if (extra['uri'] != null && extra['uri'].toString().isNotEmpty)
            'uri': extra['uri'].toString(),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'masque://$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'trusttunnel':
        final user = (extra['username'] ?? extra['user'] ?? '').toString();
        final auth = (user.isNotEmpty || password.isNotEmpty)
            ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@'
            : '';
        final params = <String, String>{
          if (sni.isNotEmpty) 'sni': sni,
          if (alpn.isNotEmpty) 'alpn': alpn.join(','),
          if (allowInsecure) 'insecure': '1',
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'trusttunnel://$auth$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'openconnect':
        final user = (extra['username'] ?? extra['user'] ?? '').toString();
        final auth = user.isNotEmpty && password.isNotEmpty
            ? '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}@'
            : (user.isNotEmpty ? '${Uri.encodeComponent(user)}@' : '');
        final params = <String, String>{
          if (extra['flavor'] != null &&
              extra['flavor'].toString().isNotEmpty &&
              extra['flavor'].toString() != 'anyconnect')
            'flavor': extra['flavor'].toString(),
          if (extra['cookie'] != null && extra['cookie'].toString().isNotEmpty)
            'cookie': extra['cookie'].toString(),
          if (extra['urlpath'] != null && extra['urlpath'].toString().isNotEmpty)
            'urlpath': extra['urlpath'].toString(),
          if (extra['ip'] == true) 'ip': '1',
          if (extra['esp'] == true) 'esp': '1',
          if (extra['dtls'] == true) 'dtls': '1',
          if (sni.isNotEmpty) 'sni': sni,
          if (allowInsecure) 'insecure': '1',
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'openconnect://$auth$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      case 'shadowtls':
        final ver = (extra['version'] ?? 3).toString();
        return 'shadowtls://${Uri.encodeComponent(password)}@$hostFmt:$port?sni=${Uri.encodeQueryComponent(sni.isNotEmpty ? sni : server)}&version=$ver#$encodedName';

      case 'wdtt':
        final mode = (extra['mode'] ?? '').toString().trim();
        final params = <String, String>{
          if (mode.isNotEmpty && mode != 'wg') 'mode': mode,
          if (extra['raw_port'] != null) 'raw_port': extra['raw_port'].toString(),
          if (extra['obfs'] != null) 'obfs': extra['obfs'].toString(),
          if (extra['srtp_mode'] != null && extra['srtp_mode'].toString().isNotEmpty)
            'srtp_mode': extra['srtp_mode'].toString(),
          if (extra['hashes'] is List && (extra['hashes'] as List).isNotEmpty)
            'hashes': (extra['hashes'] as List).join(','),
          if (extra['workers'] != null) 'workers': extra['workers'].toString(),
          if (extra['mtu'] != null) 'mtu': extra['mtu'].toString(),
          if (extra['device_id'] != null && extra['device_id'].toString().isNotEmpty)
            'did': extra['device_id'].toString(),
          if (extra['turn_transport'] != null &&
              extra['turn_transport'].toString().isNotEmpty)
            'turn_transport': extra['turn_transport'].toString(),
          if (extra['vk_token'] != null && extra['vk_token'].toString().isNotEmpty)
            'vk_token': extra['vk_token'].toString(),
          if (extra['vk_auth_mode'] != null &&
              extra['vk_auth_mode'].toString().isNotEmpty)
            'vk_auth_mode': extra['vk_auth_mode'].toString(),
          if (extra['vk_cookie'] != null && extra['vk_cookie'].toString().isNotEmpty)
            'vk_cookie': extra['vk_cookie'].toString(),
          if (extra['vk_client_ids'] is List &&
              (extra['vk_client_ids'] as List).isNotEmpty)
            'vk_client_ids': (extra['vk_client_ids'] as List).join(','),
        };
        final q = params.entries
            .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
            .join('&');
        return 'wdtt://${Uri.encodeComponent(password)}@$hostFmt:$port${q.isEmpty ? "" : "?$q"}#$encodedName';

      default:
        return jsonEncode(toOutbound(tag: name.isNotEmpty ? name : type));
    }
  }
}

/// Пользовательское правило маршрутизации (домены, IP, пакеты/процессы по regex, сеть и clash_mode).
class CustomRule {
  const CustomRule({
    required this.id,
    required this.type,
    required this.value,
    required this.action,
    this.enabled = true,
  });

  final String id;

  /// `domain_suffix`, `domain`, `domain_keyword`, `ip_cidr`, `package_name_regex`,
  /// `process_path_regex`, `wifi_ssid`, `wifi_bssid`, `network_type`,
  /// `network_is_expensive`, `network_is_constrained`, `clash_mode`.
  final String type;

  /// Значение (например `example.com`, `^com\.google\..*` или `true`).
  final String value;

  /// `proxy`, `direct`, `desync`, `block`.
  final String action;
  final bool enabled;

  CustomRule copyWith({
    String? type,
    String? value,
    String? action,
    bool? enabled,
  }) =>
      CustomRule(
        id: id,
        type: type ?? this.type,
        value: value ?? this.value,
        action: action ?? this.action,
        enabled: enabled ?? this.enabled,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type,
        'value': value,
        'action': action,
        'enabled': enabled,
      };

  static CustomRule fromJson(Map<String, dynamic> json) => CustomRule(
        id: (json['id'] as String?) ?? '',
        type: (json['type'] as String?) ?? 'domain_suffix',
        value: (json['value'] as String?) ?? '',
        action: (json['action'] as String?) ?? 'proxy',
        enabled: json['enabled'] != false,
      );
}

/// Режим маршрутизации: что уходит в туннель, что через десинхронизацию (Desync), что напрямую.
enum RoutingMode {
  /// Гибкая маршрутизация: сервисы, списки и приложения по своим правилам.
  rules,

  /// Только десинхронизация пакетов (Desync) без прокси-сервера или точечно для сервисов.
  desync,

  /// Весь трафик — в туннель.
  global,

  /// Ничего не уходит в туннель, кроме явных исключений.
  bypass;

  String get label => switch (this) {
        RoutingMode.rules => 'По правилам',
        RoutingMode.desync => 'Desync',
        RoutingMode.global => 'Весь трафик',
        RoutingMode.bypass => 'Только исключения',
      };

  static RoutingMode fromName(String? name) => switch (name) {
        'global' => RoutingMode.global,
        'desync' => RoutingMode.desync,
        'bypass' => RoutingMode.bypass,
        _ => RoutingMode.rules,
      };
}

/// Встроенный пресет популярного сервиса для быстрой точечной настройки
/// (напрямую связан со списками `.trs` из `tachyon-lists`).
class BuiltInService {
  const BuiltInService({
    required this.id,
    required this.trsId,
    required this.title,
    required this.subtitle,
    required this.domains,
    this.packages = const [],
    this.ipCidrs = const [],
  });

  final String id;

  /// Идентификатор соответствующего списка `.trs` в репозитории `tachyon-lists`.
  final String trsId;
  final String title;
  final String subtitle;
  final List<String> domains;
  final List<String> packages;
  final List<String> ipCidrs;

  static const List<BuiltInService> catalog = [
    BuiltInService(
      id: 'youtube',
      trsId: 'youtube',
      title: 'YouTube',
      subtitle: 'tachyon-lists/youtube.trs (Видео, Shorts, YouTube Music)',
      domains: [
        'youtube.com',
        'youtu.be',
        'googlevideo.com',
        'ytimg.com',
        'ggpht.com',
        'youtubei.googleapis.com',
        'jnn-pa.googleapis.com',
        'quake-pa.googleapis.com',
        'youtube-nocookie.com',
        'withyoutube.com',
      ],
      packages: [
        'com.google.android.youtube',
        'com.google.android.apps.youtube.music',
        'app.revanced.android.youtube',
        'app.rvx.android.youtube',
      ],
    ),
    BuiltInService(
      id: 'discord',
      trsId: 'discord',
      title: 'Discord',
      subtitle: 'tachyon-lists/discord.trs (Домены + голосовые подсети)',
      domains: [
        'discord.com',
        'discordapp.com',
        'discordapp.net',
        'discord.gg',
        'discord.media',
        'discordcdn.com',
      ],
      packages: ['com.discord'],
    ),
    BuiltInService(
      id: 'telegram',
      trsId: 'telegram',
      title: 'Telegram',
      subtitle: 'tachyon-lists/telegram.trs (Домены + подсети MTProto)',
      domains: [
        'telegram.org',
        'telegram.me',
        't.me',
        'telegra.ph',
        'telesco.pe',
        'tdesktop.com',
      ],
      packages: [
        'org.telegram.messenger',
        'org.telegram.messenger.web',
        'nu.gpu.nagram',
      ],
    ),
    BuiltInService(
      id: 'instagram',
      trsId: 'meta',
      title: 'Instagram / Meta',
      subtitle: 'tachyon-lists/meta.trs (Instagram, Facebook, Threads + подсети)',
      domains: [
        'instagram.com',
        'cdninstagram.com',
        'facebook.com',
        'fbcdn.net',
        'threads.net',
      ],
      packages: ['com.instagram.android', 'com.instagram.barcelona'],
    ),
    BuiltInService(
      id: 'openai',
      trsId: 'ai_all',
      title: 'ChatGPT / AI',
      subtitle: 'tachyon-lists/ai_all.trs (OpenAI, Claude, Gemini, Perplexity)',
      domains: [
        'openai.com',
        'chatgpt.com',
        'oaistatic.com',
        'oaiusercontent.com',
        'anthropic.com',
        'claude.ai',
        'gemini.google.com',
      ],
      packages: ['com.openai.chatgpt'],
    ),
    BuiltInService(
      id: 'ru',
      trsId: 'ru_domains',
      title: 'Сайты РФ (.ru / Банки / Госуслуги)',
      subtitle: 'tachyon-lists/ru_domains.trs (Домены, подсети и приложения РФ напрямую)',
      domains: [
        'ru',
        'su',
        'xn--p1ai',
        'xn--p1acf',
        'xn--80asehdb',
        'xn--80aswg',
        'xn--c1avg',
        'xn--d1acj3b',
        'yandex.net',
        'yandex.com',
        'yandex.by',
        'yandex.kz',
        'yastatic.net',
        'yandexcloud.net',
        'ya.ru',
        'dzen.ru',
        'kinopoisk.ru',
        'vk.com',
        'vk.me',
        'userapi.com',
        'vkuser.net',
        'vkuseraudio.net',
        'vkuservideo.net',
        'mycdn.me',
        'imgsmail.ru',
        'mail.ru',
        'ok.ru',
        'rutube.ru',
        'gosuslugi.ru',
        'mos.ru',
        'nalog.gov.ru',
        'sberbank.ru',
        'sberbank.com',
        'sber.ru',
        'tbank.ru',
        'tinkoff.com',
        'tinkoff.ru',
        'vtb.ru',
        'alfabank.ru',
        'alfabank.st',
        'gazprombank.ru',
        'raiffeisen.ru',
        'sovcombank.ru',
        'psbank.ru',
        'rshb.ru',
        'nspk.ru',
        'wildberries.ru',
        'wb.ru',
        'wbstatic.net',
        'wbbasket.ru',
        'ozon.ru',
        'ozon.st',
        'ozonusercontent.com',
        'avito.ru',
        'avito.st',
        '2gis.ru',
        '2gis.com',
        'pochta.ru',
        'rzd.ru',
        'aeroflot.ru',
        'habr.com',
        'habrastorage.org',
        'mts.ru',
        'megafon.ru',
        'beeline.ru',
        't2.ru',
        'tele2.ru',
        'rt.ru',
      ],
      packages: [
        'ru.sberbankmobile',
        'com.idamob.tinkoff.android',
        'ru.tinkoff.mb.kids',
        'ru.vtb24.mobilebanking.android',
        'ru.alfabank.mobile.android',
        'ru.gazprombank.android.mobilebank.app',
        'ru.raiffeisennews',
        'ru.sovcomcard.halva.v1',
        'ru.rostel',
        'ru.gosuslugi.pos',
        'ru.nspk.mirpay',
        'ru.nspk.sbpay',
        'com.vkontakte.android',
        'com.vk.im',
        'ru.oneme.app',
        'ru.ok.android',
        'ru.mail.mailapp',
        'ru.yandex.taxi',
        'ru.yandex.searchplugin',
        'com.yandex.browser',
        'ru.yandex.music',
        'ru.yandex.yandexmaps',
        'ru.yandex.yandexnavi',
        'ru.beru.android',
        'ru.kinopoisk',
        'ru.rutube.app',
        'ru.ozon.app.android',
        'com.wildberries.ru',
        'com.avito.android',
        'ru.dublgis.dgismobile',
        'ru.pochta.onenew',
        'ru.rzd.pass',
      ],
    ),
    BuiltInService(
      id: 'lan',
      trsId: '',
      title: 'Локальная сеть (LAN / Роутер / NAS)',
      subtitle: '192.168.0.0/16, 10.0.0.0/8, 172.16.0.0/12, 100.64.0.0/10 и домены (.local, .lan, .home.arpa)',
      domains: [
        'local',
        'lan',
        'home',
        'internal',
        'intranet',
        'home.arpa',
        'localdomain',
        'router',
      ],
      ipCidrs: [
        '10.0.0.0/8',
        '172.16.0.0/12',
        '192.168.0.0/16',
        '100.64.0.0/10',
        '169.254.0.0/16',
        '127.0.0.0/8',
        'fc00::/7',
        'fe80::/10',
      ],
    ),
    BuiltInService(
      id: 'twitch',
      trsId: 'twitch',
      title: 'Twitch',
      subtitle: 'tachyon-lists/twitch.trs (Стримы, видеопотоки, CDN)',
      domains: ['twitch.tv', 'ttvnw.net', 'jtvnw.net', 'twitchcdn.net'],
      packages: ['tv.twitch.android.app'],
    ),
    BuiltInService(
      id: 'tiktok',
      trsId: 'tiktok',
      title: 'TikTok',
      subtitle: 'tachyon-lists/tiktok.trs (Лента, CDN видео)',
      domains: ['tiktok.com', 'tiktokv.com', 'tiktokcdn.com', 'musical.ly', 'byteoversea.com'],
      packages: ['com.zhiliaoapp.musically', 'com.ss.android.ugc.trill'],
    ),
    BuiltInService(
      id: 'twitter',
      trsId: 'twitter',
      title: 'X (Twitter)',
      subtitle: 'tachyon-lists/twitter.trs (Лента, медиа CDN)',
      domains: ['x.com', 'twitter.com', 'twimg.com', 't.co'],
      packages: ['com.twitter.android'],
    ),
    BuiltInService(
      id: 'reddit',
      trsId: 'reddit',
      title: 'Reddit',
      subtitle: 'tachyon-lists/reddit.trs (Домены, медиа CDN)',
      domains: ['reddit.com', 'redd.it', 'redditmedia.com', 'redditstatic.com'],
      packages: ['com.reddit.frontpage'],
    ),
    BuiltInService(
      id: 'streaming_west',
      trsId: 'streaming_west',
      title: 'Стриминг (Netflix / Spotify)',
      subtitle: 'tachyon-lists/streaming_west.trs (Netflix, Spotify, зарубежный стриминг)',
      domains: ['netflix.com', 'nflxvideo.net', 'nflximg.net', 'spotify.com', 'scdn.co', 'spotifycdn.com'],
      packages: ['com.netflix.mediaclient', 'com.spotify.music'],
    ),
    BuiltInService(
      id: 'games_all',
      trsId: 'games_all',
      title: 'Игровые сервисы',
      subtitle: 'tachyon-lists/games_all.trs (Steam, Epic Games, Roblox, Supercell)',
      domains: ['steampowered.com', 'steamcommunity.com', 'epicgames.com', 'roblox.com', 'rbxcdn.com', 'supercell.com'],
      packages: ['com.valvesoftware.android.steam.community', 'com.roblox.client'],
    ),
    BuiltInService(
      id: 'github',
      trsId: 'github',
      title: 'GitHub',
      subtitle: 'tachyon-lists/github.trs (Репозитории, Actions, Copilot, Releases)',
      domains: ['github.com', 'githubusercontent.com', 'githubassets.com', 'ghcr.io', 'github.io'],
      packages: ['com.github.android'],
    ),
    BuiltInService(
      id: 'claude',
      trsId: 'claude',
      title: 'Claude AI',
      subtitle: 'tachyon-lists/claude.trs (Anthropic Claude API и веб-клиент)',
      domains: ['claude.ai', 'anthropic.com'],
      packages: ['com.anthropic.claude'],
    ),
    BuiltInService(
      id: 'whatsapp',
      trsId: 'whatsapp',
      title: 'WhatsApp',
      subtitle: 'tachyon-lists/whatsapp.trs (Сообщения, медиа, звонки)',
      domains: ['whatsapp.com', 'whatsapp.net', 'wa.me'],
      packages: ['com.whatsapp', 'com.whatsapp.w4b'],
    ),
  ];
}

/// Параметры DNS.
class DnsSettings {
  const DnsSettings({
    this.autoSelect = true,
    this.servers = const [],
    this.bootstrap = const ['77.88.8.8', '1.1.1.1'],
    this.checkedAt = 0,
    this.ttlHours = 6,
    this.fakeIp = false,
    this.ipv6 = false,
    this.strategy = 'prefer_ipv4',
    this.routeMode = 'split_ru',
    this.optimistic = false,
    this.serveStale = false,
    this.storeRdrc = true,
    this.matchResponseFallback = false,
    this.corpDomains = const [],
  });

  /// Автоподбор по задержке.
  final bool autoSelect;

  /// Ручной список: `udp` или `https` с полным адресом.
  final List<String> servers;

  /// Серверы для разрешения имён DoH-резолверов и прямых запросов.
  final List<String> bootstrap;

  /// Момент последней проверки в Unix-миллисекундах.
  final int checkedAt;

  /// Сколько часов результат проверки считается свежим.
  final int ttlHours;

  /// Выдавать мгновенные виртуальные IP (198.18.0.0/15 и fc00::/18).
  final bool fakeIp;

  /// Сквозной IPv6 на TUN и FakeIPv6 (`fc00::/18`).
  final bool ipv6;

  /// Стратегия DNS: `prefer_ipv4`, `prefer_ipv6`, `ipv4_only`, `ipv6_only`, `as_is`.
  final String strategy;

  /// Режим маршрутизации DNS: `split_ru`, `proxy`, `direct`.
  final String routeMode;

  /// Мгновенно отдавать кэшированный DNS-ответ с фоновым обновлением (`dns.optimistic`).
  final bool optimistic;

  /// Отдавать устаревший DNS-ответ при сбое или таймауте резолвера (`dns.serve_stale`).
  final bool serveStale;

  /// Сохранять таблицу повторных DNS-проверок RDRC в `cache.db` (`experimental.cache_file.store_rdrc`).
  final bool storeRdrc;

  /// Проверять DNS-ответ прямого резолвера (`evaluate` + `match_response`) и переотправлять на защищённый сервер при подмене/ошибке.
  final bool matchResponseFallback;

  /// Корпоративные/внутренние домены для split-DNS через активный `openvpn` / `openconnect`.
  final List<String> corpDomains;

  DnsSettings copyWith({
    bool? autoSelect,
    List<String>? servers,
    List<String>? bootstrap,
    int? checkedAt,
    int? ttlHours,
    bool? fakeIp,
    bool? ipv6,
    String? strategy,
    String? routeMode,
    bool? optimistic,
    bool? serveStale,
    bool? storeRdrc,
    bool? matchResponseFallback,
    List<String>? corpDomains,
  }) {
    return DnsSettings(
      autoSelect: autoSelect ?? this.autoSelect,
      servers: servers ?? this.servers,
      bootstrap: bootstrap ?? this.bootstrap,
      checkedAt: checkedAt ?? this.checkedAt,
      ttlHours: ttlHours ?? this.ttlHours,
      fakeIp: fakeIp ?? this.fakeIp,
      ipv6: ipv6 ?? this.ipv6,
      strategy: strategy ?? this.strategy,
      routeMode: routeMode ?? this.routeMode,
      optimistic: optimistic ?? this.optimistic,
      serveStale: serveStale ?? this.serveStale,
      storeRdrc: storeRdrc ?? this.storeRdrc,
      matchResponseFallback: matchResponseFallback ?? this.matchResponseFallback,
      corpDomains: corpDomains ?? this.corpDomains,
    );
  }

  /// �� �� �� �� �� �� ������ �� �� ��.
  bool isStale(DateTime now) {
    if (!autoSelect) return false;
    if (checkedAt == 0) return true;
    final age = now.difference(DateTime.fromMillisecondsSinceEpoch(checkedAt));
    return age.inHours >= ttlHours;
  }

  Map<String, dynamic> toJson() => {
        'autoSelect': autoSelect,
        'servers': servers,
        'bootstrap': bootstrap,
        'checkedAt': checkedAt,
        'ttlHours': ttlHours,
        'fakeIp': fakeIp,
        'ipv6': ipv6,
        'strategy': strategy,
        'routeMode': routeMode,
        'optimistic': optimistic,
        'serveStale': serveStale,
        'storeRdrc': storeRdrc,
        'matchResponseFallback': matchResponseFallback,
        if (corpDomains.isNotEmpty) 'corpDomains': corpDomains,
      };

  static DnsSettings fromJson(Map<String, dynamic> json) {
    final rawStrategy = (json['strategy'] as String?)?.trim() ?? 'prefer_ipv4';
    const validStrategies = {
      'prefer_ipv4',
      'prefer_ipv6',
      'ipv4_only',
      'ipv6_only',
      'as_is',
    };
    return DnsSettings(
      autoSelect: json['autoSelect'] != false,
      servers: ((json['servers'] as List?) ?? const [])
          .map((item) => item.toString())
          .toList(growable: false),
      bootstrap: ((json['bootstrap'] as List?) ?? const ['77.88.8.8', '1.1.1.1'])
          .map((item) => item.toString())
          .toList(growable: false),
      checkedAt: (json['checkedAt'] as num?)?.toInt() ?? 0,
      ttlHours: (json['ttlHours'] as num?)?.toInt() ?? 6,
      fakeIp: json['fakeIp'] == true,
      ipv6: json['ipv6'] == true,
      strategy: validStrategies.contains(rawStrategy) ? rawStrategy : 'prefer_ipv4',
      routeMode: (json['routeMode'] as String?) ?? 'split_ru',
      optimistic: json['optimistic'] == true,
      serveStale: json['serveStale'] == true,
      storeRdrc: json['storeRdrc'] != false,
      matchResponseFallback: json['matchResponseFallback'] == true,
      corpDomains: ((json['corpDomains'] as List?) ?? const [])
          .map((item) => item.toString().trim().toLowerCase())
          .where((item) => item.isNotEmpty)
          .toList(growable: false),
    );
  }
}

/// Локальный список правил `tachyon-lists` в формате `.trs`.
class RuleSetEntry {
  const RuleSetEntry({
    required this.id,
    required this.title,
    required this.path,
    this.action = 'proxy',
    this.enabled = false,
    this.sizeBytes = 0,
    this.updatedAt = 0,
    this.ttlHours = 24,
  });

  /// Идентификатор списка в каталоге `tachyon-lists`.
  final String id;
  final String title;

  /// Путь к скачанному файлу `.trs` в приватном каталоге приложения.
  final String path;

  /// `proxy` или `direct` — куда уходит трафик, попавший под список.
  final String action;
  final bool enabled;
  final int sizeBytes;

  /// ������ ���������� �� Unix-������ ��.
  final int updatedAt;

  /// ��ࠡ�� �� ������ �� ��, ��� �� �� ������ �� �� ��.
  final int ttlHours;

  RuleSetEntry copyWith({
    String? action,
    bool? enabled,
    String? path,
    int? sizeBytes,
    int? updatedAt,
    int? ttlHours,
  }) {
    return RuleSetEntry(
      id: id,
      title: title,
      path: path ?? this.path,
      action: action ?? this.action,
      enabled: enabled ?? this.enabled,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      updatedAt: updatedAt ?? this.updatedAt,
      ttlHours: ttlHours ?? this.ttlHours,
    );
  }

  /// �� �� �� �� �� ������ �� �� ��.
  bool isStale(DateTime now) {
    if (!enabled) return false;
    if (updatedAt == 0) return true;
    final age = now.difference(DateTime.fromMillisecondsSinceEpoch(updatedAt));
    return age.inHours >= ttlHours;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'path': path,
        'action': action,
        'enabled': enabled,
        'sizeBytes': sizeBytes,
        'updatedAt': updatedAt,
        'ttlHours': ttlHours,
      };

  static RuleSetEntry fromJson(Map<String, dynamic> json) => RuleSetEntry(
        id: (json['id'] as String?) ?? '',
        title: (json['title'] as String?) ?? '',
        path: (json['path'] as String?) ?? '',
        action: (json['action'] as String?) ?? 'proxy',
        enabled: json['enabled'] == true,
        sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
        updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
        ttlHours: (json['ttlHours'] as num?)?.toInt() ?? 24,
      );
}

/// Пакетная десинхронизация: нативный desync-аутбаунд движка.
class DesyncSettings {
  const DesyncSettings({
    this.enabled = false,
    this.preset = 'auto',
    this.fooling = 'autottl',
    this.autoTune = true,
    this.wifiPreset = 'fake_disorder',
    this.cellularPreset = 'fake_split',
    this.customSni = 'www.google.com',
    this.quicDesync = true,
    this.tlsrecFirst = false,
    this.fakeTtl = 0,
    this.quicMode = 'auto',
  });

  /// Включена ли десинхронизация пакетов.
  final bool enabled;

  /// Рецепт: `auto`, `fake_split`, `fake_disorder`, `multi_split`, `split`,
  /// `disorder`, `tlsrec`, `fake`, `oob`, `disoob`, `faked_split`,
  /// `faked_disorder`, `firstbyte`.
  final String preset;

  /// Способ маркировки тестовых пакетов: `md5`, `timestamp`, `badseq`, `badsum`,
  /// `autottl` и др.
  final String fooling;

  /// Адаптивная подстройка рецепта под провайдера (кэш состояния).
  final bool autoTune;

  /// Запомненный рецепт для Wi-Fi сети.
  final String wifiPreset;

  /// Запомненный рецепт для мобильной сети (LTE/5G).
  final String cellularPreset;

  /// Фейковый SNI для пакетов приманки.
  final String customSni;

  /// Десинхронизация пакетов QUIC (UDP 443).
  final bool quicDesync;

  /// Предварительная фрагментация записи TLS до отправки сегментов.
  final bool tlsrecFirst;

  /// Ограниченный TTL для вспомогательных пакетов (`0` — автоматически).
  final int fakeTtl;

  /// Режим QUIC на маршруте `desync`: `auto`, `reject`, `fail_fast`, `relay_fallback`.
  final String quicMode;

  static const Set<String> validQuicModes = {
    'auto',
    'reject',
    'fail_fast',
    'relay_fallback',
  };

  DesyncSettings copyWith({
    bool? enabled,
    String? preset,
    String? fooling,
    bool? autoTune,
    String? wifiPreset,
    String? cellularPreset,
    String? customSni,
    bool? quicDesync,
    bool? tlsrecFirst,
    int? fakeTtl,
    String? quicMode,
  }) {
    final nextFakeTtl = (fakeTtl ?? this.fakeTtl).clamp(0, 64);
    final rawQuicMode = quicMode ?? this.quicMode;
    final nextQuicMode = validQuicModes.contains(rawQuicMode) ? rawQuicMode : 'auto';
    return DesyncSettings(
      enabled: enabled ?? this.enabled,
      preset: preset ?? this.preset,
      fooling: fooling ?? this.fooling,
      autoTune: autoTune ?? this.autoTune,
      wifiPreset: wifiPreset ?? this.wifiPreset,
      cellularPreset: cellularPreset ?? this.cellularPreset,
      customSni: customSni ?? this.customSni,
      quicDesync: quicDesync ?? this.quicDesync,
      tlsrecFirst: tlsrecFirst ?? this.tlsrecFirst,
      fakeTtl: nextFakeTtl,
      quicMode: nextQuicMode,
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'preset': preset,
        'fooling': fooling,
        'autoTune': autoTune,
        'wifiPreset': wifiPreset,
        'cellularPreset': cellularPreset,
        'customSni': customSni,
        'quicDesync': quicDesync,
        if (tlsrecFirst) 'tlsrecFirst': tlsrecFirst,
        if (fakeTtl > 0) 'fakeTtl': fakeTtl,
        if (quicMode != 'auto') 'quicMode': quicMode,
      };

  static DesyncSettings fromJson(Map<String, dynamic> json) {
    final rawQuicMode = (json['quicMode'] as String?) ?? 'auto';
    final normalizedQuicMode =
        validQuicModes.contains(rawQuicMode) ? rawQuicMode : 'auto';
    final rawFakeTtl = (json['fakeTtl'] as num?)?.toInt() ?? 0;
    return DesyncSettings(
      enabled: json['enabled'] == true,
      preset: (json['preset'] as String?) ?? 'auto',
      fooling: (json['fooling'] as String?) ?? 'autottl',
      autoTune: json['autoTune'] != false,
      wifiPreset: (json['wifiPreset'] as String?) ?? 'fake_disorder',
      cellularPreset: (json['cellularPreset'] as String?) ?? 'fake_split',
      customSni: (json['customSni'] as String?) ?? 'www.google.com',
      quicDesync: json['quicDesync'] != false,
      tlsrecFirst: json['tlsrecFirst'] == true,
      fakeTtl: rawFakeTtl.clamp(0, 64),
      quicMode: normalizedQuicMode,
    );
  }
}

/// Описание режима нативного балансировщика `tachyon-core` 0.3.9.
class BalancerModeOption {
  const BalancerModeOption({
    required this.id,
    required this.title,
    required this.shortLabel,
    required this.subtitle,
  });

  final String id;
  final String title;
  final String shortLabel;
  final String subtitle;

  String get shortBadge => shortLabel.toUpperCase();
}

class MultiUrlServiceSpec {
  const MultiUrlServiceSpec({
    required this.id,
    required this.title,
    required this.shortLabel,
    required this.probeUrl,
  });

  final String id;
  final String title;
  final String shortLabel;
  final String probeUrl;
}

/// Настройки нативного lock-free балансировщика `urltest` в `tachyon-core` 0.3.9+.
class BalancerSettings {
  const BalancerSettings({
    this.mode = 'stability',
    this.pool = 4,
    this.poolTolerance = 80,
    this.stickyHash = const ['domain', 'dest_ip'],
    this.quotaMib = 0,
    this.url = 'https://www.gstatic.com/generate_204',
    this.interval = '3m',
    this.tolerance = 50,
    this.excludedCountries = const [],
    this.excludedProtocols = const [],
    this.includeRegex = '',
    this.excludeRegex = '',
    this.multiServiceEnabled = false,
    this.multiServices = const [
      'youtube',
      'telegram',
      'discord',
      'instagram',
      'openai',
      'https',
    ],
  });

  /// Каталог сервисов для мульти-URL балансировщика.
  static const List<MultiUrlServiceSpec> multiServiceCatalog = [
    MultiUrlServiceSpec(
      id: 'youtube',
      title: 'YouTube',
      shortLabel: 'YouTube',
      probeUrl: 'https://www.youtube.com/generate_204',
    ),
    MultiUrlServiceSpec(
      id: 'telegram',
      title: 'Telegram',
      shortLabel: 'Telegram',
      probeUrl: 'https://core.telegram.org/favicon.ico',
    ),
    MultiUrlServiceSpec(
      id: 'discord',
      title: 'Discord',
      shortLabel: 'Discord',
      probeUrl: 'https://discord.com/api/v9/experiments',
    ),
    MultiUrlServiceSpec(
      id: 'instagram',
      title: 'Instagram',
      shortLabel: 'Instagram',
      probeUrl: 'https://www.instagram.com/robots.txt',
    ),
    MultiUrlServiceSpec(
      id: 'openai',
      title: 'ChatGPT / AI',
      shortLabel: 'ChatGPT',
      probeUrl: 'https://chatgpt.com/cdn-cgi/trace',
    ),
    MultiUrlServiceSpec(
      id: 'https',
      title: 'HTTPS (общий)',
      shortLabel: 'HTTPS',
      probeUrl: '',
    ),
  ];

  static MultiUrlServiceSpec? multiServiceById(String id) {
    final norm = id.trim().toLowerCase();
    for (final s in multiServiceCatalog) {
      if (s.id == norm) return s;
    }
    return null;
  }

  static String probeUrlForService(String id, String fallbackUrl) {
    final spec = multiServiceById(id);
    if (spec != null && spec.probeUrl.isNotEmpty) {
      return spec.probeUrl;
    }
    final cleanFallback = fallbackUrl.trim();
    return cleanFallback.isEmpty
        ? 'https://www.gstatic.com/generate_204'
        : cleanFallback;
  }

  /// Алгоритм выбора узла:
  /// `stability`, `least_test`, `sticky`, `least_load`, `weighted`,
  /// `passive`, `priority`, `hedged`, `throughput`, `quota`, `round_robin`, `failover`.
  final String mode;

  /// Размер пула лучших живых кандидатов (Top-N).
  final int pool;

  /// Допустимое отклонение задержки (мс) от лучшего узла для включения в Top-N пул.
  final int poolTolerance;

  /// Поля метаданных для консистентного хэширования в режиме `sticky`:
  /// `domain`, `dest_ip`, `dest_port`, `source_ip`, `process`, `none`.
  final List<String> stickyHash;

  /// Лимит переданных данных на узел в МБ для режима `quota` (0 — без лимита).
  final int quotaMib;

  /// URL проверочного запроса для активного измерения задержки.
  final String url;

  /// Интервал фоновых проб (`1m`, `3m`, `5m` и т.д.).
  final String interval;

  /// Гистерезис переключения в мс для режима `least_test`.
  final int tolerance;

  /// Глобальный список исключённых стран/ключевых слов (например, `['RU', 'KZ', '🇳🇱']`).
  final List<String> excludedCountries;

  /// Глобальный список исключённых протоколов (например, `['vmess', 'shadowsocks']`).
  final List<String> excludedProtocols;

  /// Регулярное выражение (или ключевое слово) для включения серверов по имени/хосту.
  final String includeRegex;

  /// Регулярное выражение (или ключевое слово) для исключения серверов по имени/хосту.
  final String excludeRegex;

  /// Включён ли мульти-сервисный URL-тест (отдельный/общий лучший сервер под каждый сервис).
  final bool multiServiceEnabled;

  /// Выбранные сервисы для мульти-URL балансировщика (`youtube`, `telegram`, `discord`, `instagram`, `openai`, `https`).
  final List<String> multiServices;

  /// Популярные страны для быстрого выбора в фильтре исключений.
  static const List<(String code, String flag, String label, List<String> aliases)>
      commonCountryFilters = [
    ('RU', '🇷🇺', 'Россия', ['ru', '🇷🇺', 'rus', 'russia', 'россия', 'мск', 'спб', 'moscow', 'spb']),
    ('NL', '🇳🇱', 'Нидерланды', ['nl', '🇳🇱', 'nld', 'netherlands', 'нидерланды', 'голландия', 'amsterdam', 'амстердам']),
    ('DE', '🇩🇪', 'Германия', ['de', '🇩🇪', 'deu', 'germany', 'германия', 'frankfurt', 'франкфурт', 'falkenstein', 'berlin', 'берлин', 'munich', 'мюнхен']),
    ('FI', '🇫🇮', 'Финляндия', ['fi', '🇫🇮', 'fin', 'finland', 'финляндия', 'helsinki', 'хельсинки']),
    ('US', '🇺🇸', 'США', ['us', '🇺🇸', 'usa', 'united states', 'сша', 'америка', 'america', 'new york', 'dallas', 'miami', 'ashburn', 'los angeles', 'chicago', 'seattle', 'silicon valley']),
    ('GB', '🇬🇧', 'Великобритания', ['gb', 'uk', '🇬🇧', 'united kingdom', 'britain', 'england', 'британия', 'англия', 'london', 'лондон']),
    ('FR', '🇫🇷', 'Франция', ['fr', '🇫🇷', 'fra', 'france', 'франция', 'paris', 'париж']),
    ('TR', '🇹🇷', 'Турция', ['tr', '🇹🇷', 'tur', 'turkey', 'türkiye', 'турция', 'istanbul', 'стамбул']),
    ('KZ', '🇰🇿', 'Казахстан', ['kz', '🇰🇿', 'kaz', 'kazakhstan', 'казахстан', 'алматы', 'астана']),
    ('BY', '🇧🇾', 'Беларусь', ['by', '🇧🇾', 'blr', 'belarus', 'беларусь', 'минск', 'minsk']),
    ('SE', '🇸🇪', 'Швеция', ['se', '🇸🇪', 'swe', 'sweden', 'швеция', 'stockholm', 'стокгольм']),
    ('PL', '🇵🇱', 'Польша', ['pl', '🇵🇱', 'pol', 'poland', 'польша', 'warsaw', 'варшава']),
    ('LV', '🇱🇻', 'Латвия', ['lv', '🇱🇻', 'lva', 'latvia', 'латвия', 'riga', 'рига']),
    ('EE', '🇪🇪', 'Эстония', ['ee', '🇪🇪', 'est', 'estonia', 'эстония', 'tallinn', 'таллин']),
    ('SG', '🇸🇬', 'Сингапур', ['sg', '🇸🇬', 'sgp', 'singapore', 'сингапур']),
    ('JP', '🇯🇵', 'Япония', ['jp', '🇯🇵', 'jpn', 'japan', 'япония', 'tokyo', 'токио', 'osaka', 'осака']),
  ];

  /// Полная таблица стран для автоопределения флагов и расширенной фильтрации.
  static const List<(String code, String flag, String label, List<String> aliases)>
      allCountryPresets = [
    ...commonCountryFilters,
    ('LT', '🇱🇹', 'Литва', ['lt', '🇱🇹', 'ltu', 'lithuania', 'литва', 'vilnius', 'вильнюс']),
    ('AT', '🇦🇹', 'Австрия', ['at', '🇦🇹', 'aut', 'austria', 'австрия', 'vienna', 'вена']),
    ('CH', '🇨🇭', 'Швейцария', ['ch', '🇨🇭', 'che', 'switzerland', 'швейцария', 'zurich', 'цюрих']),
    ('CZ', '🇨🇿', 'Чехия', ['cz', '🇨🇿', 'cze', 'czech', 'czechia', 'чехия', 'prague', 'прага']),
    ('ES', '🇪🇸', 'Испания', ['es', '🇪🇸', 'esp', 'spain', 'испания', 'madrid', 'мадрид', 'barcelona']),
    ('IT', '🇮🇹', 'Италия', ['it', '🇮🇹', 'ita', 'italy', 'италия', 'milan', 'rome', 'милан', 'рим']),
    ('CA', '🇨🇦', 'Канада', ['ca', '🇨🇦', 'can', 'canada', 'канада', 'toronto', 'montreal', 'vancouver']),
    ('NO', '🇳🇴', 'Норвегия', ['no', '🇳🇴', 'nor', 'norway', 'норвегия', 'oslo', 'осло']),
    ('DK', '🇩🇰', 'Дания', ['dk', '🇩🇰', 'dnk', 'denmark', 'дания', 'copenhagen']),
    ('IE', '🇮🇪', 'Ирландия', ['ie', '🇮🇪', 'irl', 'ireland', 'ирландия', 'dublin', 'дублин']),
    ('BE', '🇧🇪', 'Бельгия', ['be', '🇧🇪', 'bel', 'belgium', 'бельгия', 'brussels', 'брюссель']),
    ('RO', '🇷🇴', 'Румыния', ['ro', '🇷🇴', 'rou', 'romania', 'румыния', 'bucharest', 'бухарест']),
    ('BG', '🇧🇬', 'Болгария', ['bg', '🇧🇬', 'bgr', 'bulgaria', 'болгария', 'sofia', 'софия']),
    ('MD', '🇲🇩', 'Молдова', ['md', '🇲🇩', 'mda', 'moldova', 'молдова', 'молдавия', 'chisinau']),
    ('UA', '🇺🇦', 'Украина', ['ua', '🇺🇦', 'ukr', 'ukraine', 'украина', 'kyiv', 'kiev', 'киев']),
    ('AM', '🇦🇲', 'Армения', ['am', '🇦🇲', 'arm', 'armenia', 'армения', 'yerevan', 'ереван']),
    ('GE', '🇬🇪', 'Грузия', ['ge', '🇬🇪', 'geo', 'georgia', 'грузия', 'tbilisi', 'тбилиси']),
    ('AE', '🇦🇪', 'ОАЭ', ['ae', '🇦🇪', 'are', 'uae', 'emirates', 'оаэ', 'dubai', 'дубай']),
    ('IL', '🇮🇱', 'Израиль', ['il', '🇮🇱', 'isr', 'israel', 'израиль', 'tel aviv']),
    ('IN', '🇮🇳', 'Индия', ['in', '🇮🇳', 'ind', 'india', 'индия', 'mumbai', 'bangalore', 'delhi']),
    ('HK', '🇭🇰', 'Гонконг', ['hk', '🇭🇰', 'hkg', 'hong kong', 'hongkong', 'гонконг']),
    ('KR', '🇰🇷', 'Южная Корея', ['kr', '🇰🇷', 'kor', 'korea', 'корея', 'seoul', 'сеул']),
    ('AU', '🇦🇺', 'Австралия', ['au', '🇦🇺', 'aus', 'australia', 'австралия', 'sydney', 'melbourne']),
    ('BR', '🇧🇷', 'Бразилия', ['br', '🇧🇷', 'bra', 'brazil', 'бразилия', 'sao paulo']),
    ('RS', '🇷🇸', 'Сербия', ['rs', '🇷🇸', 'srb', 'serbia', 'сербия', 'belgrade', 'белград']),
    ('HU', '🇭🇺', 'Венгрия', ['hu', '🇭🇺', 'hun', 'hungary', 'венгрия', 'budapest', 'будапешт']),
    ('PT', '🇵🇹', 'Португалия', ['pt', '🇵🇹', 'prt', 'portugal', 'португалия', 'lisbon', 'лиссабон']),
    ('GR', '🇬🇷', 'Греция', ['gr', '🇬🇷', 'grc', 'greece', 'греция', 'athens', 'афины']),
    ('CY', '🇨🇾', 'Кипр', ['cy', '🇨🇾', 'cyp', 'cyprus', 'кипр', 'limassol', 'nicosia']),
    ('SK', '🇸🇰', 'Словакия', ['sk', '🇸🇰', 'svk', 'slovakia', 'словакия', 'bratislava']),
    ('HR', '🇭🇷', 'Хорватия', ['hr', '🇭🇷', 'hrv', 'croatia', 'хорватия', 'zagreb']),
    ('LU', '🇱🇺', 'Люксембург', ['lu', '🇱🇺', 'lux', 'luxembourg', 'люксембург']),
    ('IS', '🇮🇸', 'Исландия', ['is', '🇮🇸', 'isl', 'iceland', 'исландия', 'reykjavik']),
    ('MX', '🇲🇽', 'Мексика', ['mx', '🇲🇽', 'mex', 'mexico', 'мексика']),
    ('TW', '🇹🇼', 'Тайвань', ['tw', '🇹🇼', 'twn', 'taiwan', 'тайвань', 'taipei']),
  ];

  /// Проверяет, есть ли в строке эмодзи-флаг страны (два символа Regional Indicator подряд).
  static bool hasCountryFlag(String text) {
    final runes = text.runes.toList(growable: false);
    for (var i = 0; i + 1 < runes.length; i++) {
      final a = runes[i];
      final b = runes[i + 1];
      if (a >= 0x1F1E6 && a <= 0x1F1FF && b >= 0x1F1E6 && b <= 0x1F1FF) {
        return true;
      }
    }
    return false;
  }

  /// Определяет страну узла по флагам, названию (на англ./рус.) или хосту.
  static (String code, String flag, String label)? detectCountry(
    String name, {
    String server = '',
  }) {
    final nameLower = name.toLowerCase();
    final serverLower = server.toLowerCase();
    for (final preset in allCountryPresets) {
      if (name.contains(preset.$2)) {
        return (preset.$1, preset.$2, preset.$3);
      }
    }
    for (final preset in allCountryPresets) {
      for (final alias in preset.$4) {
        if (alias == preset.$2 || alias.length < 2) continue;
        if (alias.length <= 3 && RegExp(r'^[a-zа-яё]+$').hasMatch(alias)) {
          final boundary = RegExp(
            '(^|[^a-zа-яё0-9])${RegExp.escape(alias)}([^a-zа-яё0-9]|\$)',
            caseSensitive: false,
          );
          if (boundary.hasMatch(nameLower)) {
            return (preset.$1, preset.$2, preset.$3);
          }
        } else if (nameLower.contains(alias)) {
          return (preset.$1, preset.$2, preset.$3);
        }
      }
      final code = preset.$1.toLowerCase();
      if (serverLower.endsWith('.$code') ||
          serverLower.startsWith('$code.') ||
          serverLower.startsWith('$code-')) {
        return (preset.$1, preset.$2, preset.$3);
      }
    }
    return null;
  }

  /// Добавляет флаг страны перед именем профиля, если в имени ещё нет флага и страна определилась.
  static String decorateNameWithFlag(String name, {String server = ''}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || hasCountryFlag(trimmed)) return name;
    final detected = detectCountry(trimmed, server: server);
    if (detected == null) return name;
    return '${detected.$2} $trimmed';
  }

  /// Протоколы для фильтра исключений.
  static const List<(String id, String label)> commonProtocolFilters = [
    ('vless', 'VLESS'),
    ('tewfai', 'Tewfai'),
    ('wdtt', 'WDTT / CSQTT'),
    ('vmess', 'VMess'),
    ('trojan', 'Trojan'),
    ('shadowsocks', 'Shadowsocks'),
    ('hysteria2', 'Hysteria 2'),
    ('tuic', 'TUIC'),
    ('wireguard', 'WireGuard / AWG'),
    ('anytls', 'AnyTLS'),
    ('naive', 'NaiveProxy'),
    ('snell', 'Snell'),
    ('shadowtls', 'ShadowTLS'),
    ('fptn', 'FPTN'),
    ('masque', 'MASQUE'),
    ('mieru', 'Mieru'),
    ('trusttunnel', 'TrustTunnel'),
    ('openconnect', 'OpenConnect'),
    ('openvpn-client', 'OpenVPN'),
    ('tailscale', 'Tailscale'),
    ('mtproto', 'MTProto'),
    ('ssh', 'SSH'),
    ('socks', 'SOCKS / HTTP'),
  ];

  static final RegExp _variationSelectorsRe = RegExp('[\uFE0E\uFE0F]');

  /// Проверяет, соответствует ли строка профиля регулярному выражению (с безопасным откатом к поиску подстроки).
  static bool _matchesRegexOrSubstring(String haystack, String rawPattern) {
    final pattern = rawPattern.replaceAll(_variationSelectorsRe, '').trim();
    if (pattern.isEmpty) return true;
    final cleanHaystack = haystack.replaceAll(_variationSelectorsRe, '');
    try {
      return RegExp(pattern, caseSensitive: false).hasMatch(cleanHaystack);
    } catch (_) {
      return cleanHaystack.toLowerCase().contains(pattern.toLowerCase());
    }
  }

  /// Проверяет, проходит ли профиль через фильтры исключения стран, протоколов и регулярных выражений.
  static bool matchesFilter(
    Profile p, {
    List<String> excludedProtocols = const [],
    List<String> excludedCountries = const [],
    List<String> includeRegexes = const [],
    List<String> excludeRegexes = const [],
  }) {
    final targetText = '${p.name} ${p.server} ${p.sni} ${p.type}';
    for (final inc in includeRegexes) {
      final clean = inc.trim();
      if (clean.isEmpty) continue;
      if (!_matchesRegexOrSubstring(targetText, clean)) {
        return false;
      }
    }
    for (final exc in excludeRegexes) {
      final clean = exc.trim();
      if (clean.isEmpty) continue;
      if (_matchesRegexOrSubstring(targetText, clean)) {
        return false;
      }
    }

    if (excludedProtocols.isNotEmpty) {
      final pType = p.type.trim().toLowerCase();
      for (final rawProto in excludedProtocols) {
        final proto = rawProto.trim().toLowerCase();
        if (proto.isEmpty) continue;
        if (pType == proto) return false;
        if ((proto == 'wireguard' || proto == 'awg' || proto == 'amneziawg') &&
            (pType == 'wireguard' || pType == 'amneziawg')) {
          return false;
        }
        if ((proto == 'socks' || proto == 'http') &&
            (pType == 'socks' || pType == 'http')) {
          return false;
        }
        if ((proto == 'ss' || proto == 'shadowsocks') && pType == 'shadowsocks') {
          return false;
        }
        if ((proto == 'hy2' || proto == 'hysteria2' || proto == 'hysteria') &&
            (pType == 'hysteria2' || pType == 'hysteria')) {
          return false;
        }
        if ((proto == 'wdtt' || proto == 'csqtt' || proto == 'qwdtt') &&
            pType == 'wdtt') {
          return false;
        }
        if ((proto == 'openvpn' || proto == 'openvpn-client') &&
            pType == 'openvpn-client') {
          return false;
        }
        if (proto == 'mierus' && pType == 'mieru') {
          return false;
        }
        if ((proto == 'openconnect' || proto == 'anyconnect') &&
            pType == 'openconnect') {
          return false;
        }
      }
    }

    if (excludedCountries.isNotEmpty) {
      final nameLower = p.name.toLowerCase();
      final serverLower = p.server.toLowerCase();
      final combined = '$nameLower $serverLower';
      for (final rawToken in excludedCountries) {
        final token = rawToken.trim().toLowerCase();
        if (token.isEmpty) continue;

        final preset = allCountryPresets
            .where((c) => c.$1.toLowerCase() == token || c.$2 == token || c.$3.toLowerCase() == token)
            .firstOrNull;

        if (preset != null) {
          final code = preset.$1.toLowerCase();
          final flag = preset.$2;
          if (p.name.contains(flag)) return false;
          if (serverLower.endsWith('.$code') || serverLower.startsWith('$code.') || serverLower.startsWith('$code-')) {
            return false;
          }
          final wordBoundaryCode = RegExp(
            '(^|[^a-zа-яё0-9])${RegExp.escape(code)}([^a-zа-яё0-9]|\$)',
            caseSensitive: false,
          );
          if (wordBoundaryCode.hasMatch(nameLower)) return false;
          for (final alias in preset.$4) {
            if (alias.length <= 2) continue;
            if (combined.contains(alias)) return false;
          }
        } else {
          if (token.length == 2 && RegExp(r'^[a-z]{2}$').hasMatch(token)) {
            final wordBoundary = RegExp(
              '(^|[^a-zа-яё0-9])${RegExp.escape(token)}([^a-zа-яё0-9]|\$)',
              caseSensitive: false,
            );
            if (wordBoundary.hasMatch(nameLower) ||
                serverLower.endsWith('.$token') ||
                serverLower.startsWith('$token.') ||
                serverLower.startsWith('$token-')) {
              return false;
            }
          } else if (combined.contains(token)) {
            return false;
          }
        }
      }
    }

    return true;
  }

  static const List<BalancerModeOption> modes = [
    BalancerModeOption(
      id: 'stability',
      title: 'Стабильность (EWMA + Jitter)',
      shortLabel: 'Stability',
      subtitle: 'Сглаженный пинг с учётом джиттера и автокарантином нестабильных узлов',
    ),
    BalancerModeOption(
      id: 'least_test',
      title: 'Минимальный пинг (Least Test)',
      shortLabel: 'Least RTT',
      subtitle: 'Переключение на сервер с наименьшей задержкой отклика',
    ),
    BalancerModeOption(
      id: 'sticky',
      title: 'Липкие сессии (Sticky Hash)',
      shortLabel: 'Sticky',
      subtitle: 'Привязка доменов и IP к одному узлу из пула без смены выходного адреса',
    ),
    BalancerModeOption(
      id: 'least_load',
      title: 'Наименьшая нагрузка (Least Load)',
      shortLabel: 'Least Load',
      subtitle: 'Выбор менее загруженного узла с учётом активных соединений (Power of 2)',
    ),
    BalancerModeOption(
      id: 'weighted',
      title: 'Взвешенный (Smooth WRR)',
      shortLabel: 'Weighted',
      subtitle: 'Распределение потоков пропорционально скорости отклика серверов',
    ),
    BalancerModeOption(
      id: 'hedged',
      title: 'Параллельный старт (Hedged)',
      shortLabel: 'Hedged',
      subtitle: 'Резервная попытка через второй узел при задержке рукопожатия',
    ),
    BalancerModeOption(
      id: 'throughput',
      title: 'Пиковая скорость (Throughput)',
      shortLabel: 'Throughput',
      subtitle: 'Приоритет узлу с максимальной измеренной пропускной способностью',
    ),
    BalancerModeOption(
      id: 'passive',
      title: 'Пассивный (Zero Probes)',
      shortLabel: 'Passive',
      subtitle: 'Без фоновых HTTP-проб, переключение только при ошибке соединения',
    ),
    BalancerModeOption(
      id: 'priority',
      title: 'Приоритетный (Priority Tier)',
      shortLabel: 'Priority',
      subtitle: 'Строгий порядок по списку с автовозвратом на основной сервер',
    ),
    BalancerModeOption(
      id: 'quota',
      title: 'Квота трафика (Quota)',
      shortLabel: 'Quota',
      subtitle: 'Автоматическая ротация серверов по лимиту переданных мегабайт',
    ),
    BalancerModeOption(
      id: 'round_robin',
      title: 'По кругу (Round Robin)',
      shortLabel: 'Round Robin',
      subtitle: 'Равномерное чередование быстрых серверов из Top-N пула',
    ),
    BalancerModeOption(
      id: 'failover',
      title: 'Отказоустойчивый (Failover)',
      shortLabel: 'Failover',
      subtitle: 'Удержание текущего рабочего узла до полного отказа',
    ),
  ];

  static const Set<String> _modesWithBalancerBlock = {
    'round_robin',
    'sticky',
    'stability',
    'least_load',
    'weighted',
    'passive',
    'priority',
    'hedged',
    'throughput',
    'quota',
  };

  static const Set<String> _validStickyFields = {
    'none',
    'source_ip',
    'domain',
    'dest_ip',
    'dest_port',
    'process',
  };

  static bool supportsBalancerBlock(String mode) =>
      _modesWithBalancerBlock.contains(mode.trim().toLowerCase());

  static BalancerModeOption optionFor(String mode) {
    final normalized = mode.trim().toLowerCase();
    for (final opt in modes) {
      if (opt.id == normalized) return opt;
    }
    return modes.first;
  }

  BalancerModeOption get modeOption => optionFor(mode);

  Map<String, dynamic> toUrltestOutbound({
    required String tag,
    required List<String> outbounds,
    String? urlOverride,
  }) {
    final cleanMode = mode.trim().toLowerCase().isEmpty
        ? 'least_test'
        : mode.trim().toLowerCase();
    final safePool = pool.clamp(1, 32);
    final safePoolTol = poolTolerance.clamp(1, 5000);
    final safeTol = tolerance.clamp(1, 5000);
    final cleanSticky = stickyHash
        .map((e) => e.trim().toLowerCase())
        .where(_validStickyFields.contains)
        .toList(growable: false);
    final resolvedUrl = (urlOverride != null && urlOverride.trim().isNotEmpty)
        ? urlOverride.trim()
        : (url.trim().isEmpty ? 'https://www.gstatic.com/generate_204' : url.trim());

    return {
      'type': 'urltest',
      'tag': tag,
      'outbounds': outbounds,
      'url': resolvedUrl,
      'interval': interval.trim().isEmpty ? '3m' : interval.trim(),
      'tolerance': safeTol,
      'mode': cleanMode,
      if (supportsBalancerBlock(cleanMode))
        'balancer': {
          'pool': safePool,
          'pool_tolerance': safePoolTol,
          if (cleanSticky.isNotEmpty) 'sticky_hash': cleanSticky,
          if (quotaMib > 0) 'quota_mib': quotaMib,
        },
    };
  }

  BalancerSettings copyWith({
    String? mode,
    int? pool,
    int? poolTolerance,
    List<String>? stickyHash,
    int? quotaMib,
    String? url,
    String? interval,
    int? tolerance,
    List<String>? excludedCountries,
    List<String>? excludedProtocols,
    String? includeRegex,
    String? excludeRegex,
    bool? multiServiceEnabled,
    List<String>? multiServices,
  }) {
    return BalancerSettings(
      mode: mode ?? this.mode,
      pool: pool ?? this.pool,
      poolTolerance: poolTolerance ?? this.poolTolerance,
      stickyHash: stickyHash ?? this.stickyHash,
      quotaMib: quotaMib ?? this.quotaMib,
      url: url ?? this.url,
      interval: interval ?? this.interval,
      tolerance: tolerance ?? this.tolerance,
      excludedCountries: excludedCountries ?? this.excludedCountries,
      excludedProtocols: excludedProtocols ?? this.excludedProtocols,
      includeRegex: includeRegex ?? this.includeRegex,
      excludeRegex: excludeRegex ?? this.excludeRegex,
      multiServiceEnabled: multiServiceEnabled ?? this.multiServiceEnabled,
      multiServices: multiServices ?? this.multiServices,
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode,
        'pool': pool,
        'poolTolerance': poolTolerance,
        'stickyHash': stickyHash,
        'quotaMib': quotaMib,
        'url': url,
        'interval': interval,
        'tolerance': tolerance,
        if (excludedCountries.isNotEmpty) 'excludedCountries': excludedCountries,
        if (excludedProtocols.isNotEmpty) 'excludedProtocols': excludedProtocols,
        if (includeRegex.trim().isNotEmpty) 'includeRegex': includeRegex.trim(),
        if (excludeRegex.trim().isNotEmpty) 'excludeRegex': excludeRegex.trim(),
        if (multiServiceEnabled) 'multiServiceEnabled': true,
        'multiServices': multiServices,
      };

  static BalancerSettings fromJson(Map<String, dynamic> json) {
    final rawSticky = (json['stickyHash'] as List?)
        ?.map((e) => e.toString().trim().toLowerCase())
        .where(_validStickyFields.contains)
        .toList(growable: false);
    final rawMode = (json['mode'] as String?)?.trim().toLowerCase() ?? 'stability';
    final knownMode = modes.any((m) => m.id == rawMode) ? rawMode : 'stability';
    final rawExCountries = (json['excludedCountries'] as List?)
            ?.map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final rawExProtocols = (json['excludedProtocols'] as List?)
            ?.map((e) => e.toString().trim().toLowerCase())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final validMultiIds = {for (final s in multiServiceCatalog) s.id};
    final rawMultiServices = (json['multiServices'] as List?)
        ?.map((e) => e.toString().trim().toLowerCase())
        .where(validMultiIds.contains)
        .toList(growable: false);
    return BalancerSettings(
      mode: knownMode,
      pool: ((json['pool'] as num?)?.toInt() ?? 4).clamp(1, 32),
      poolTolerance: ((json['poolTolerance'] as num?)?.toInt() ?? 80).clamp(1, 5000),
      stickyHash: (rawSticky != null && rawSticky.isNotEmpty)
          ? rawSticky
          : const ['domain', 'dest_ip'],
      quotaMib: ((json['quotaMib'] as num?)?.toInt() ?? 0).clamp(0, 1024 * 1024),
      url: (json['url'] as String?)?.trim().isNotEmpty == true
          ? (json['url'] as String).trim()
          : 'https://www.gstatic.com/generate_204',
      interval: (json['interval'] as String?)?.trim().isNotEmpty == true
          ? (json['interval'] as String).trim()
          : '3m',
      tolerance: ((json['tolerance'] as num?)?.toInt() ?? 50).clamp(1, 5000),
      excludedCountries: rawExCountries,
      excludedProtocols: rawExProtocols,
      includeRegex: (json['includeRegex'] as String?)?.trim() ?? '',
      excludeRegex: (json['excludeRegex'] as String?)?.trim() ?? '',
      multiServiceEnabled: json['multiServiceEnabled'] == true,
      multiServices: (rawMultiServices != null && rawMultiServices.isNotEmpty)
          ? rawMultiServices
          : const ['youtube', 'telegram', 'discord', 'instagram', 'openai', 'https'],
    );
  }
}

/// Подписка: URL, который ядро качает и обновляет само.
///
/// Заголовки железа (`X-HWID` и компания) ядро добавляет само - панели,
/// привязывающие подписку к устройству, отдают содержимое без ручных
/// подделок клиента.
class SubscriptionEntry {
  const SubscriptionEntry({
    required this.id,
    required this.url,
    this.name = '',
    this.group = '',
    this.enabled = true,
    this.uploadBytes = 0,
    this.downloadBytes = 0,
    this.totalBytes = 0,
    this.expireUnix = 0,
    this.updatedAt = 0,
    this.supportUrl = '',
    this.customHwid = '',
    this.networkScope = 'all',
    this.selectedServerKeys = const [],
    this.excludedCountries = const [],
    this.excludedProtocols = const [],
    this.autoUpdateHours = 0,
    this.mergedSubscriptionIds = const [],
    this.includeRegex = '',
    this.excludeRegex = '',
    this.selectedProfileIds = const [],
    this.independentFilters = false,
    this.fptnObfuscation = '',
    this.fptnSni = '',
    this.fptnMtu = 0,
    this.fptnNetwork = '',
  });

  /// Идентификатор: стабилен, участвует в тегах аутбаундов и файлах кэша.
  final String id;
  final String url;
  final String name;
  final String group;
  final bool enabled;

  /// Трафик и срок действия из заголовка `Subscription-Userinfo`.
  final int uploadBytes;
  final int downloadBytes;
  final int totalBytes;
  final int expireUnix;
  final int updatedAt;
  final String supportUrl;

  /// Переопределённый аппаратный идентификатор (`X-HWID`) для конкретной подписки.
  /// Если пусто — используется глобальный HWID устройства.
  final String customHwid;

  /// Сетевая область действия подписки: `'all'`, `'wifi'` или `'cellular'`.
  final String networkScope;

  /// Список выбранных пользователем ключей серверов (`host:port` или `name`),
  /// если пользователь выбрал только часть серверов из токена FPTN.
  final List<String> selectedServerKeys;

  /// Индивидуальный список исключённых стран / ключевых слов для подписки.
  final List<String> excludedCountries;

  /// Индивидуальный список исключённых протоколов для подписки.
  final List<String> excludedProtocols;

  /// Индивидуальный интервал автообновления в часах (`0` — использовать глобальный).
  final int autoUpdateHours;

  /// Идентификаторы подписок (или `'__standalone__'` для отдельных серверов),
  /// объединённых в единую виртуальную группу.
  final List<String> mergedSubscriptionIds;

  /// Регулярное выражение (или ключевое слово) для включения серверов в подписке/группе.
  final String includeRegex;

  /// Регулярное выражение (или ключевое слово) для исключения серверов в подписке/группе.
  final String excludeRegex;

  /// Идентификаторы конкретных профилей (`Profile.id`), выбранных пользователем вручную для группы.
  final List<String> selectedProfileIds;

  /// Если `true`, группа применяет только собственные фильтры и не наследует глобальные/родительские.
  final bool independentFilters;

  /// Настройки протокола FPTN на уровне подписки (`obfuscation`, `sni`, `mtu`, `network_list`).
  final String fptnObfuscation;
  final String fptnSni;
  final int fptnMtu;
  final String fptnNetwork;

  bool get isCombinedGroup =>
      mergedSubscriptionIds.isNotEmpty ||
      selectedProfileIds.isNotEmpty ||
      url.trim().toLowerCase().startsWith('group://');

  bool containsProfile(Profile p) {
    if (isCombinedGroup) {
      if (selectedProfileIds.isNotEmpty) {
        return selectedProfileIds.contains(p.id);
      }
      if (p.subscriptionId.isEmpty) {
        return mergedSubscriptionIds.contains('__standalone__');
      }
      return mergedSubscriptionIds.contains(p.subscriptionId);
    }
    return p.subscriptionId == id;
  }

  int get activeFilterCount =>
      excludedCountries.length +
      excludedProtocols.length +
      (includeRegex.trim().isNotEmpty ? 1 : 0) +
      (excludeRegex.trim().isNotEmpty ? 1 : 0) +
      (selectedProfileIds.isNotEmpty ? 1 : 0);

  bool get isFptnToken {
    final u = url.trim().toLowerCase();
    return u.startsWith('fptn:') ||
        u.startsWith('fptn://') ||
        u.startsWith('fptnb:') ||
        u.startsWith('fptnb//') ||
        u.startsWith('fptnb://') ||
        (u.startsWith('{') && u.contains('"servers"') && u.contains('"username"'));
  }

  bool get hasTrafficInfo => totalBytes > 0 || uploadBytes > 0 || downloadBytes > 0;
  int get usedBytes => uploadBytes + downloadBytes;
  double get usageRatio => totalBytes > 0 ? (usedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  SubscriptionEntry copyWith({
    String? url,
    bool? enabled,
    String? name,
    String? group,
    int? uploadBytes,
    int? downloadBytes,
    int? totalBytes,
    int? expireUnix,
    int? updatedAt,
    String? supportUrl,
    String? customHwid,
    String? networkScope,
    List<String>? selectedServerKeys,
    List<String>? excludedCountries,
    List<String>? excludedProtocols,
    int? autoUpdateHours,
    List<String>? mergedSubscriptionIds,
    String? includeRegex,
    String? excludeRegex,
    List<String>? selectedProfileIds,
    bool? independentFilters,
    String? fptnObfuscation,
    String? fptnSni,
    int? fptnMtu,
    String? fptnNetwork,
  }) =>
      SubscriptionEntry(
        id: id,
        url: url ?? this.url,
        name: name ?? this.name,
        group: group ?? this.group,
        enabled: enabled ?? this.enabled,
        uploadBytes: uploadBytes ?? this.uploadBytes,
        downloadBytes: downloadBytes ?? this.downloadBytes,
        totalBytes: totalBytes ?? this.totalBytes,
        expireUnix: expireUnix ?? this.expireUnix,
        updatedAt: updatedAt ?? this.updatedAt,
        supportUrl: supportUrl ?? this.supportUrl,
        customHwid: customHwid ?? this.customHwid,
        networkScope: networkScope ?? this.networkScope,
        selectedServerKeys: selectedServerKeys ?? this.selectedServerKeys,
        excludedCountries: excludedCountries ?? this.excludedCountries,
        excludedProtocols: excludedProtocols ?? this.excludedProtocols,
        autoUpdateHours: autoUpdateHours ?? this.autoUpdateHours,
        mergedSubscriptionIds: mergedSubscriptionIds ?? this.mergedSubscriptionIds,
        includeRegex: includeRegex ?? this.includeRegex,
        excludeRegex: excludeRegex ?? this.excludeRegex,
        selectedProfileIds: selectedProfileIds ?? this.selectedProfileIds,
        independentFilters: independentFilters ?? this.independentFilters,
        fptnObfuscation: fptnObfuscation ?? this.fptnObfuscation,
        fptnSni: fptnSni ?? this.fptnSni,
        fptnMtu: fptnMtu ?? this.fptnMtu,
        fptnNetwork: fptnNetwork ?? this.fptnNetwork,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'name': name,
        'group': group,
        'enabled': enabled,
        if (uploadBytes > 0) 'uploadBytes': uploadBytes,
        if (downloadBytes > 0) 'downloadBytes': downloadBytes,
        if (totalBytes > 0) 'totalBytes': totalBytes,
        if (expireUnix > 0) 'expireUnix': expireUnix,
        if (updatedAt > 0) 'updatedAt': updatedAt,
        if (supportUrl.isNotEmpty) 'supportUrl': supportUrl,
        if (customHwid.isNotEmpty) 'customHwid': customHwid,
        if (networkScope != 'all' && networkScope.isNotEmpty)
          'networkScope': networkScope,
        if (selectedServerKeys.isNotEmpty)
          'selectedServerKeys': selectedServerKeys,
        if (excludedCountries.isNotEmpty)
          'excludedCountries': excludedCountries,
        if (excludedProtocols.isNotEmpty)
          'excludedProtocols': excludedProtocols,
        if (autoUpdateHours > 0) 'autoUpdateHours': autoUpdateHours,
        if (mergedSubscriptionIds.isNotEmpty)
          'mergedSubscriptionIds': mergedSubscriptionIds,
        if (includeRegex.trim().isNotEmpty) 'includeRegex': includeRegex.trim(),
        if (excludeRegex.trim().isNotEmpty) 'excludeRegex': excludeRegex.trim(),
        if (selectedProfileIds.isNotEmpty)
          'selectedProfileIds': selectedProfileIds,
        if (independentFilters) 'independentFilters': true,
        if (fptnObfuscation.trim().isNotEmpty)
          'fptnObfuscation': fptnObfuscation.trim(),
        if (fptnSni.trim().isNotEmpty) 'fptnSni': fptnSni.trim(),
        if (fptnMtu > 0) 'fptnMtu': fptnMtu,
        if (fptnNetwork.trim().isNotEmpty) 'fptnNetwork': fptnNetwork.trim(),
      };

  static SubscriptionEntry fromJson(Map<String, dynamic> json) {
    final rawScope = (json['networkScope'] as String?)?.trim().toLowerCase() ?? 'all';
    final rawSelected = (json['selectedServerKeys'] as List?)
            ?.map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final rawExCountries = (json['excludedCountries'] as List?)
            ?.map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final rawExProtocols = (json['excludedProtocols'] as List?)
            ?.map((e) => e.toString().trim().toLowerCase())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final rawMerged = (json['mergedSubscriptionIds'] as List?)
            ?.map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final rawSelectedIds = (json['selectedProfileIds'] as List?)
            ?.map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    return SubscriptionEntry(
      id: (json['id'] as String?) ?? '',
      url: (json['url'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      group: (json['group'] as String?) ?? '',
      enabled: json['enabled'] != false,
      uploadBytes: (json['uploadBytes'] as num?)?.toInt() ?? 0,
      downloadBytes: (json['downloadBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      expireUnix: (json['expireUnix'] as num?)?.toInt() ?? 0,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      supportUrl: (json['supportUrl'] as String?) ?? '',
      customHwid: (json['customHwid'] as String?)?.trim() ?? '',
      networkScope: (rawScope == 'wifi' || rawScope == 'cellular') ? rawScope : 'all',
      selectedServerKeys: rawSelected,
      excludedCountries: rawExCountries,
      excludedProtocols: rawExProtocols,
      autoUpdateHours: ((json['autoUpdateHours'] as num?)?.toInt() ?? 0).clamp(0, 720),
      mergedSubscriptionIds: rawMerged,
      includeRegex: (json['includeRegex'] as String?)?.trim() ?? '',
      excludeRegex: (json['excludeRegex'] as String?)?.trim() ?? '',
      selectedProfileIds: rawSelectedIds,
      independentFilters: json['independentFilters'] == true,
      fptnObfuscation: (json['fptnObfuscation'] as String?)?.trim() ?? '',
      fptnSni: (json['fptnSni'] as String?)?.trim() ?? '',
      fptnMtu: ((json['fptnMtu'] as num?)?.toInt() ?? 0).clamp(0, 1500),
      fptnNetwork: (json['fptnNetwork'] as String?)?.trim().toLowerCase() ?? '',
    );
  }
}

/// Всё, что нужно ядру для запуска туннеля.
class RuntimeConfig {
  const RuntimeConfig({
    required this.profile,
    required this.routingMode,
    required this.dns,
    required this.ruleSets,
    this.logLevel = 'warn',
    this.mtu = 1400,
    this.desync = const DesyncSettings(),
    this.subscriptions = const [],
    this.allSubscriptions = const [],
    this.filesDir = '',
    this.appRoutes = const {},
    this.serviceRoutes = const {},
    this.customRules = const [],
    this.allowLan = false,
    this.proxyOnly = false,
    this.detourProfile,
    this.extraProfiles = const [],
    this.proxyTlsFragment = false,
    this.balancer = const BalancerSettings(),
    this.activeNetworkType = '',
    this.trustedWifiSsids = const [],
    this.trustedWifiBssids = const [],
    this.trustedWifiDirectRule = false,
    this.directOnExpensive = false,
    this.directOnConstrained = false,
    this.enableLocalDns = false,
    this.localDnsPort = 1053,
    this.customBalancers = const [],
    this.routingSections = const [],
  });

  final List<CustomBalancer> customBalancers;
  final List<RoutingSection> routingSections;

  final Profile profile;
  final RoutingMode routingMode;
  final DnsSettings dns;
  final List<RuleSetEntry> ruleSets;
  final String logLevel;
  final int mtu;

  /// Эффективный MTU для TUN-интерфейса: при использовании WireGuard/AmneziaWG
  /// (напрямую, через detour или внутри активной urltest-группы) ограничивается
  /// сверху (1280..1420), чтобы избежать PMTU blackhole на QUIC/TLS пакетах.
  int get effectiveTunMtu {
    final baseMtu = (mtu >= 1280 && mtu <= 9000) ? mtu : 1400;
    int capWgMtu(Profile p, int current) {
      final rawProfMtu = p.extra['mtu'];
      final profMtu = rawProfMtu is num
          ? rawProfMtu.toInt()
          : int.tryParse(rawProfMtu?.toString().trim() ?? '');
      final wgMtu = (profMtu != null && profMtu >= 1280 && profMtu <= 1420)
          ? profMtu
          : 1280;
      return current < wgMtu ? current : wgMtu;
    }

    var effective = baseMtu;
    bool needsConservativeMtu(String type) => type == 'wireguard' || type == 'wdtt';
    if (needsConservativeMtu(profile.type)) {
      effective = capWgMtu(profile, effective);
    }
    if (detourProfile != null && needsConservativeMtu(detourProfile!.type)) {
      effective = capWgMtu(detourProfile!, effective);
    }
    if (profile.type == 'urltest' || profile.id.startsWith('auto:')) {
      final candidates = resolveAutoCandidates(
        profile,
        extraProfiles,
        activeNetworkType: activeNetworkType,
        subscriptions: allSubscriptions.isNotEmpty ? allSubscriptions : subscriptions,
        balancer: balancer,
      );
      for (final candidate in candidates) {
        if (needsConservativeMtu(candidate.type)) {
          effective = capWgMtu(candidate, effective);
        }
      }
    }
    return effective;
  }

  /// Пакетная десинхронизация: настройки нативного desync-аутбаунда.
  final DesyncSettings desync;

  /// Настройки нативного балансировщика `urltest` в `tachyon-core` 0.3.9+.
  final BalancerSettings balancer;

  /// Подписки: ядро качает их само и строит urltest-группы.
  final List<SubscriptionEntry> subscriptions;

  /// Полный список подписок для определения сетевой области действия (`networkScope`).
  final List<SubscriptionEntry> allSubscriptions;

  /// Приватный каталог приложения: кэш подписок и логи ядра.
  final String filesDir;

  /// Точечная маршрутизация приложений: packageName → outbound tag.
  final Map<String, String> appRoutes;

  /// Точечная маршрутизация сервисов: serviceId → outbound tag (`desync`, `proxy`, `direct`, `block`, `profile:<id>`).
  final Map<String, String> serviceRoutes;

  /// Пользовательские правила (домен, суффикс, ключевое слово, IP/CIDR).
  final List<CustomRule> customRules;

  /// Раздавать локальный HTTP/SOCKS5 прокси на 0.0.0.0:2080 в локальную сеть.
  final bool allowLan;

  /// Режим «Только прокси» (:2080) без поднятия системного VPN TUN.
  final bool proxyOnly;

  /// Локальный inbound `dns-in` (127.0.0.1 / ::1) для перехвата системного DNS в root-режиме.
  final bool enableLocalDns;

  /// Порт локального inbound `dns-in`.
  final int localDnsPort;

  /// Каскадный сервер (Proxy Chain / Detour), через который идёт основной прокси.
  final Profile? detourProfile;

  /// Все доступные профили для привязки конкретных сервисов (`profile:<id>`).
  final List<Profile> extraProfiles;

  /// Включать ли `tls.record_fragment: true` на исходящих прокси-соединениях (для мобильных сетей с фильтрацией пакетов).
  final bool proxyTlsFragment;

  /// Активный тип сети (`'wifi'`, `'cellular'` или `''`) для фильтрации кандидатов балансировщика.
  final String activeNetworkType;

  /// Доверенные SSID Wi-Fi сетей.
  final List<String> trustedWifiSsids;

  /// Доверенные BSSID (MAC-адреса точек доступа) Wi-Fi сетей.
  final List<String> trustedWifiBssids;

  /// Направлять трафик доверенных Wi-Fi сетей в `direct` правилом ядра без остановки туннеля.
  final bool trustedWifiDirectRule;

  /// Направлять трафик в `direct` на лимитных / тарифицируемых сетях (`network_is_expensive`).
  final bool directOnExpensive;

  /// Направлять трафик в `direct` в режиме экономии трафика ОС (`network_is_constrained`).
  final bool directOnConstrained;

  /// Есть ли хоть один источник серверов или активный режим DPI.
  bool get hasSources =>
      routingMode == RoutingMode.desync ||
      desync.enabled ||
      serviceRoutes.values.contains('desync') ||
      appRoutes.values.contains('desync') ||
      subscriptions.any((sub) => sub.enabled) ||
      profile.server.isNotEmpty;

  /// Тег резолвера, который разрешает имена DoH-серверов.
  ///
  /// Ядро требует его явно, когда DNS-серверов больше одного: иначе нечем
  /// разрешить имя `dns.google`, а сам он ходит через прокси.
  static const bootstrapTag = 'dns-bootstrap';

  /// Тег прямого резолвера — для доменов, которые идут без туннеля.
  static const directTag = 'dns-direct';

  /// Тег локального системного резолвера (DNS сети / оператора через ОС).
  static const localDnsTag = 'dns-local';

  /// Возвращает упорядоченный список профилей-кандидатов для пользовательского балансировщика.
  static List<Profile> resolveBalancerCandidates(
    CustomBalancer bal,
    List<Profile> extraProfiles, {
    String activeNetworkType = '',
    List<SubscriptionEntry> subscriptions = const [],
  }) {
    final seen = <String>{};
    final basePool = <Profile>[];
    final byId = <String, Profile>{
      for (final p in extraProfiles)
        if (p.id.isNotEmpty) p.id: p,
    };

    for (final pid in bal.profileIds) {
      final p = byId[pid];
      if (p != null &&
          (p.server.isNotEmpty || p.isSubscriptionBalancer) &&
          p.type != 'urltest' &&
          p.type != 'direct' &&
          seen.add(p.id)) {
        basePool.add(p);
      }
    }

    if (bal.subscriptionIds.isNotEmpty) {
      final includeStandalone = bal.subscriptionIds.contains('__standalone__');
      final subSet = bal.subscriptionIds.toSet();
      final subById = <String, SubscriptionEntry>{
        for (final s in subscriptions)
          if (s.id.isNotEmpty) s.id: s,
      };
      for (final p in extraProfiles) {
        if (p.server.isEmpty || p.type == 'urltest' || p.type == 'direct') {
          continue;
        }
        final matchesStandalone = includeStandalone && p.subscriptionId.isEmpty;
        final matchesSub = subSet.contains(p.subscriptionId);
        var matchesGroup = false;
        if (!matchesSub && !matchesStandalone) {
          for (final sid in subSet) {
            final grp = subById[sid];
            if (grp != null && grp.isCombinedGroup && grp.containsProfile(p)) {
              matchesGroup = true;
              break;
            }
          }
        }
        if ((matchesStandalone || matchesSub || matchesGroup) && seen.add(p.id)) {
          basePool.add(p);
        }
      }
    }

    if (basePool.isEmpty) return const <Profile>[];

    final inc = bal.includeRegex.trim();
    final exc = bal.excludeRegex.trim();
    final hasFilters = bal.excludedCountries.isNotEmpty ||
        bal.excludedProtocols.isNotEmpty ||
        inc.isNotEmpty ||
        exc.isNotEmpty;
    final filteredPool = hasFilters
        ? basePool
            .where(
              (p) => BalancerSettings.matchesFilter(
                p,
                excludedProtocols: bal.excludedProtocols,
                excludedCountries: bal.excludedCountries,
                includeRegexes: inc.isNotEmpty ? [inc] : const [],
                excludeRegexes: exc.isNotEmpty ? [exc] : const [],
              ),
            )
            .toList(growable: false)
        : basePool;
    final effectiveBase = filteredPool.isNotEmpty ? filteredPool : basePool;

    final net = activeNetworkType.trim().toLowerCase();
    if (net != 'wifi' && net != 'cellular') {
      return effectiveBase.take(256).toList(growable: false);
    }
    final netFiltered = effectiveBase
        .where((p) => p.networkScope == 'all' || p.networkScope == net)
        .take(256)
        .toList(growable: false);
    return netFiltered.isNotEmpty
        ? netFiltered
        : effectiveBase.take(256).toList(growable: false);
  }

  /// Возвращает упорядоченный список профилей-кандидатов для активного балансировщика (`auto-srv-0`, `auto-srv-1`, ...).
  static List<Profile> resolveAutoCandidates(
    Profile profile,
    List<Profile> extraProfiles, {
    String activeNetworkType = '',
    List<SubscriptionEntry> subscriptions = const [],
    BalancerSettings balancer = const BalancerSettings(),
  }) {
    if (profile.type != 'urltest' && !profile.id.startsWith('auto:')) {
      return const <Profile>[];
    }
    final embeddedMembers = profile.subscriptionBalancerMembers;
    if (embeddedMembers.isNotEmpty) {
      return embeddedMembers.take(256).toList(growable: false);
    }
    final subById = <String, SubscriptionEntry>{
      for (final s in subscriptions)
        if (s.id.isNotEmpty) s.id: s,
    };
    final targetSub =
        profile.subscriptionId.isNotEmpty ? subById[profile.subscriptionId] : null;

    bool matchesSubScope(Profile p) {
      if (profile.subscriptionId.isEmpty) return true;
      if (targetSub != null && targetSub.isCombinedGroup) {
        return targetSub.containsProfile(p);
      }
      return p.subscriptionId == profile.subscriptionId;
    }

    var basePool = extraProfiles
        .where((p) {
          if (p.server.isEmpty || p.type == 'urltest' || p.type == 'direct') {
            return false;
          }
          return matchesSubScope(p);
        })
        .toList(growable: false);
    if (basePool.isEmpty) {
      final fallback = <Profile>[];
      final seen = <String>{};
      for (final p in extraProfiles) {
        if (!p.isSubscriptionBalancer || !matchesSubScope(p)) continue;
        for (final m in p.subscriptionBalancerMembers) {
          final key = '${m.type}|${m.server}|${m.port}|${m.uuid}|${m.password}';
          if (seen.add(key)) {
            fallback.add(
              m.subscriptionId.isEmpty && p.subscriptionId.isNotEmpty
                  ? Profile(
                      id: m.id,
                      name: m.name,
                      type: m.type,
                      server: m.server,
                      port: m.port,
                      uuid: m.uuid,
                      password: m.password,
                      method: m.method,
                      transport: m.transport,
                      sni: m.sni,
                      alpn: m.alpn,
                      allowInsecure: m.allowInsecure,
                      flow: m.flow,
                      publicKey: m.publicKey,
                      shortId: m.shortId,
                      subscriptionId: p.subscriptionId,
                      extra: m.extra,
                    )
                  : m,
            );
          }
        }
      }
      basePool = fallback;
    }
    if (basePool.isEmpty) return const <Profile>[];

    // 1. Применяем фильтры исключения стран, протоколов и регулярных выражений (подписки + объединённой группы + глобального балансировщика)
    final useOnlyGroupFilters = targetSub != null &&
        targetSub.isCombinedGroup &&
        targetSub.independentFilters;
    final filterPool = basePool.where((p) {
      final sub = subById[p.subscriptionId];
      final exCountries = useOnlyGroupFilters
          ? targetSub.excludedCountries
          : <String>[
              ...balancer.excludedCountries,
              if (sub != null) ...sub.excludedCountries,
              if (targetSub != null && targetSub.id != sub?.id)
                ...targetSub.excludedCountries,
            ];
      final exProtocols = useOnlyGroupFilters
          ? targetSub.excludedProtocols
          : <String>[
              ...balancer.excludedProtocols,
              if (sub != null) ...sub.excludedProtocols,
              if (targetSub != null && targetSub.id != sub?.id)
                ...targetSub.excludedProtocols,
            ];
      final incRegexes = useOnlyGroupFilters
          ? <String>[
              if (targetSub.includeRegex.trim().isNotEmpty)
                targetSub.includeRegex.trim(),
            ]
          : <String>[
              if (balancer.includeRegex.trim().isNotEmpty)
                balancer.includeRegex.trim(),
              if (sub != null && sub.includeRegex.trim().isNotEmpty)
                sub.includeRegex.trim(),
              if (targetSub != null &&
                  targetSub.id != sub?.id &&
                  targetSub.includeRegex.trim().isNotEmpty)
                targetSub.includeRegex.trim(),
            ];
      final excRegexes = useOnlyGroupFilters
          ? <String>[
              if (targetSub.excludeRegex.trim().isNotEmpty)
                targetSub.excludeRegex.trim(),
            ]
          : <String>[
              if (balancer.excludeRegex.trim().isNotEmpty)
                balancer.excludeRegex.trim(),
              if (sub != null && sub.excludeRegex.trim().isNotEmpty)
                sub.excludeRegex.trim(),
              if (targetSub != null &&
                  targetSub.id != sub?.id &&
                  targetSub.excludeRegex.trim().isNotEmpty)
                targetSub.excludeRegex.trim(),
            ];
      if (exCountries.isEmpty &&
          exProtocols.isEmpty &&
          incRegexes.isEmpty &&
          excRegexes.isEmpty) {
        return true;
      }
      return BalancerSettings.matchesFilter(
        p,
        excludedProtocols: exProtocols,
        excludedCountries: exCountries,
        includeRegexes: incRegexes,
        excludeRegexes: excRegexes,
      );
    }).toList(growable: false);

    final effectiveBase = filterPool.isNotEmpty ? filterPool : basePool;

    final net = activeNetworkType.trim().toLowerCase();
    if (net != 'wifi' && net != 'cellular') {
      return effectiveBase.take(256).toList(growable: false);
    }

    // Если выбрана конкретная объединённая группа, учитываем только личный networkScope серверов,
    // чтобы объединение Wi-Fi и мобильных подписок работало вместе по выбору пользователя.
    final isExplicitCombinedGroup = targetSub != null && targetSub.isCombinedGroup;
    final filtered = effectiveBase.where((p) {
      final profScope = p.networkScope;
      final effectiveScope = profScope != 'all'
          ? profScope
          : (isExplicitCombinedGroup
              ? 'all'
              : (subById[p.subscriptionId]?.networkScope ?? 'all'));
      return effectiveScope == 'all' || effectiveScope == net;
    }).take(256).toList(growable: false);

    return filtered.isNotEmpty
        ? filtered
        : effectiveBase.take(256).toList(growable: false);
  }

  /// Собирает конфигурацию sing-box, которую принимает ядро.
  ///
  /// Платформенные поля (`fd`, `protect_path`, путь лога) добавляет нативная
  /// обвязка после проверки — здесь их быть не должно.
  Map<String, dynamic> toJson({
    bool suppressFakeIp = false,
    bool adBlockEnabled = false,
  }) {
    final effectiveFakeIp = dns.fakeIp && !suppressFakeIp;
    final enabledSets = ruleSets.where((set) => set.enabled).toList(growable: false);
    final effectiveAllSubs = allSubscriptions.isNotEmpty ? allSubscriptions : subscriptions;
    final subById = <String, SubscriptionEntry>{
      for (final s in effectiveAllSubs)
        if (s.id.isNotEmpty) s.id: s,
    };
    final activeCustomBalancer = profile.id.startsWith('bal:')
        ? customBalancers
            .where((b) => b.id == profile.id.substring(4))
            .firstOrNull
        : null;
    final isAutoGroup = routingMode != RoutingMode.desync &&
        (profile.type == 'urltest' ||
            profile.id.startsWith('auto:') ||
            activeCustomBalancer != null);
    final autoCandidates = isAutoGroup
        ? (activeCustomBalancer != null
            ? resolveBalancerCandidates(
                activeCustomBalancer,
                extraProfiles,
                activeNetworkType: activeNetworkType,
                subscriptions: effectiveAllSubs,
              )
            : resolveAutoCandidates(
                profile,
                extraProfiles,
                activeNetworkType: activeNetworkType,
                subscriptions: effectiveAllSubs,
                balancer: balancer,
              ))
        : const <Profile>[];
    final effectivePrimaryBalancer = activeCustomBalancer != null
        ? activeCustomBalancer.toBalancerSettings(balancer)
        : balancer;

    final hasStatic = routingMode != RoutingMode.desync &&
        !isAutoGroup &&
        profile.server.isNotEmpty &&
        profile.type != 'direct';
    final enabledSubs = (routingMode == RoutingMode.desync || hasStatic || autoCandidates.isNotEmpty)
        ? const <SubscriptionEntry>[]
        : subscriptions.where((sub) => sub.enabled).toList(growable: false);
    final hasProxy = hasStatic || autoCandidates.isNotEmpty || enabledSubs.isNotEmpty;

    final dedicatedOutbounds = <String, Map<String, dynamic>>{};
    final dedicatedEndpoints = <String, Map<String, dynamic>>{};

    Map<String, dynamic> buildHopEndpoint(Map<String, dynamic> hop, {String? tag}) {
      final ty = (hop['type'] ?? '').toString().toLowerCase();
      if (ty == 'wireguard') return _wireguardHopToEndpoint(hop, tag: tag);
      if (tag != null && tag.isNotEmpty) {
        return {...hop, 'tag': tag};
      }
      return Map<String, dynamic>.from(hop);
    }

    void registerDedicatedProfile(Profile p, String tag) {
      if (p.isSubscriptionBalancer) {
        if (dedicatedOutbounds.containsKey(tag)) return;
        final members = p.subscriptionBalancerMembers;
        final memberTags = <String>[];
        for (var i = 0; i < members.length; i++) {
          final mTag = '$tag-m-$i';
          registerDedicatedProfile(members[i], mTag);
          memberTags.add(mTag);
        }
        final urlOverride = p.extra['urltest_url']?.toString().trim();
        dedicatedOutbounds[tag] = balancer.toUrltestOutbound(
          tag: tag,
          outbounds: memberTags,
          urlOverride: (urlOverride != null && urlOverride.isNotEmpty) ? urlOverride : null,
        );
        return;
      }
      final isEp = p.isEndpoint;
      if (!isEp && dedicatedOutbounds.containsKey(tag)) return;
      if (isEp && dedicatedEndpoints.containsKey(tag)) return;
      final node = p.toOutbound(
        tag: tag,
        filesDir: filesDir,
        subscription: subById[p.subscriptionId],
      );
      if (p.extra['chain_outbounds'] is List &&
          (p.extra['chain_outbounds'] as List).isNotEmpty) {
        final rawHops = p.extra['chain_outbounds'] as List;
        final tagMap = <String, String>{};
        for (var h = 0; h < rawHops.length; h++) {
          final hopMap = rawHops[h];
          if (hopMap is Map && hopMap['tag'] != null) {
            tagMap[hopMap['tag'].toString()] = '$tag-hop-$h';
          }
        }
        if (node['detour'] != null &&
            tagMap.containsKey(node['detour'].toString())) {
          node['detour'] = tagMap[node['detour'].toString()];
        } else if (node['detour'] == null && rawHops.isNotEmpty) {
          final firstHop = rawHops.first;
          final firstOld = firstHop is Map ? (firstHop['tag']?.toString() ?? '') : '';
          node['detour'] = tagMap[firstOld] ?? '$tag-hop-0';
        }
        if (isEp) {
          dedicatedEndpoints[tag] = node;
        } else {
          dedicatedOutbounds[tag] = node;
        }
        for (var h = 0; h < rawHops.length; h++) {
          final rawHop = rawHops[h];
          if (rawHop is! Map) continue;
          final hop = normalizeOutboundNode(Map<String, dynamic>.from(rawHop));
          final oldTag = hop['tag']?.toString() ?? '';
          final hopTag = tagMap[oldTag] ?? '$tag-hop-$h';
          if (hop['detour'] != null &&
              tagMap.containsKey(hop['detour'].toString())) {
            hop['detour'] = tagMap[hop['detour'].toString()];
          }
          if (Profile.isEndpointType((hop['type'] ?? '').toString())) {
            dedicatedEndpoints.putIfAbsent(hopTag, () => buildHopEndpoint(hop, tag: hopTag));
          } else {
            hop['tag'] = hopTag;
            dedicatedOutbounds.putIfAbsent(hopTag, () => hop);
          }
        }
      } else {
        if (isEp) {
          dedicatedEndpoints.putIfAbsent(tag, () => node);
        } else {
          dedicatedOutbounds[tag] = node;
        }
      }
    }

    String resolveOutbound(
      String raw, {
      Set<String> visitingBalancers = const {},
    }) {
      final target = raw.isEmpty ? 'proxy' : raw;
      if (target.startsWith('bal:')) {
        final balId = target.substring('bal:'.length).trim();
        if (balId.isEmpty || visitingBalancers.contains(balId)) {
          return hasProxy ? 'proxy' : 'direct';
        }
        final bal = customBalancers
            .where((b) => b.id == balId && b.enabled)
            .firstOrNull;
        if (bal == null) {
          return hasProxy ? 'proxy' : 'direct';
        }
        final balTag = 'bal-$balId';
        if (dedicatedOutbounds.containsKey(balTag)) {
          return balTag;
        }
        final nextVisiting = <String>{...visitingBalancers, balId};
        final cands = resolveBalancerCandidates(
          bal,
          extraProfiles,
          activeNetworkType: activeNetworkType,
          subscriptions: effectiveAllSubs,
        );
        final memberTags = <String>[];
        for (final cand in cands) {
          final mTag = 'srv-${cand.id}';
          registerDedicatedProfile(cand, mTag);
          if (!memberTags.contains(mTag)) memberTags.add(mTag);
        }
        String? fbTag;
        if (bal.fallbackTarget.trim().isNotEmpty) {
          fbTag = resolveOutbound(
            bal.fallbackTarget.trim(),
            visitingBalancers: nextVisiting,
          );
        }
        if (memberTags.isEmpty) {
          return fbTag ?? (hasProxy ? 'proxy' : 'direct');
        }
        final normMode = bal.mode.trim().toLowerCase();
        if (fbTag != null &&
            fbTag != balTag &&
            !memberTags.contains(fbTag) &&
            (normMode == 'priority' || normMode == 'failover')) {
          memberTags.add(fbTag);
        }
        dedicatedOutbounds[balTag] = bal
            .toBalancerSettings(balancer)
            .toUrltestOutbound(tag: balTag, outbounds: memberTags);
        return balTag;
      }
      if (target.startsWith('profile:')) {
        final profId = target.substring('profile:'.length);
        for (final p in extraProfiles) {
          if (p.id == profId && (p.server.isNotEmpty || p.isSubscriptionBalancer)) {
            final tag = 'srv-${p.id}';
            registerDedicatedProfile(p, tag);
            return tag;
          }
        }
        return hasProxy ? 'proxy' : 'direct';
      }
      if (target.startsWith('sub:')) {
        final subId = target.substring('sub:'.length).trim();
        if (subId.isNotEmpty) {
          final allSubs = allSubscriptions.isNotEmpty ? allSubscriptions : subscriptions;
          final sub = allSubs.where((s) => s.id == subId).firstOrNull;
          final subCandidates = resolveAutoCandidates(
            Profile(
              id: 'auto:$subId',
              name: sub?.name ?? subId,
              type: 'urltest',
              server: 'auto',
              port: 0,
              subscriptionId: subId,
            ),
            extraProfiles,
            activeNetworkType: activeNetworkType,
            subscriptions: allSubs,
            balancer: balancer,
          );
          if (subCandidates.isNotEmpty) {
            final grpTag = 'sub-grp-$subId';
            if (!dedicatedOutbounds.containsKey(grpTag)) {
              final memberTags = [
                for (final cand in subCandidates) 'srv-${cand.id}',
              ];
              dedicatedOutbounds[grpTag] = balancer.toUrltestOutbound(
                tag: grpTag,
                outbounds: memberTags,
              );
              for (final cand in subCandidates) {
                registerDedicatedProfile(cand, 'srv-${cand.id}');
              }
            }
            return grpTag;
          }
        }
        return hasProxy ? 'proxy' : 'direct';
      }
      if (target == 'proxy' && !hasProxy) {
        return (routingMode == RoutingMode.desync || desync.enabled) ? 'desync' : 'direct';
      }
      return target;
    }

    final dnsServers = <Map<String, dynamic>>[];
    final bootstrapServers = dns.bootstrap.isEmpty
        ? const ['77.88.8.8']
        : dns.bootstrap;

    final usedDnsTags = <String>{bootstrapTag, directTag, localDnsTag};
    // Системный резолвер (Android netd / DNS сети оператора): приложение исключено из TUN,
    // поэтому при ограничениях на внешний UDP 53 он остаётся рабочим резервом для bootstrap.
    dnsServers.add({
      'type': 'local',
      'tag': localDnsTag,
    });
    final bootstrapMemberTags = <String>[];
    for (var i = 0; i < bootstrapServers.length; i++) {
      final tag = '$bootstrapTag-${i + 1}';
      usedDnsTags.add(tag);
      bootstrapMemberTags.add(tag);
      dnsServers.add(_dnsServer(bootstrapServers[i], tag: tag));
    }
    dnsServers.add({
      'type': 'group',
      'tag': bootstrapTag,
      'mode': 'fastest',
      'timeout': '4s',
      'error_ttl': '60s',
      'win_ttl': '3m',
      'servers': [...bootstrapMemberTags, localDnsTag],
    });

    final primary = dns.servers.isEmpty ? const <String>[] : dns.servers;
    for (final address in primary) {
      final srv = _dnsServer(address);
      var tag = srv['tag'] as String;
      var suffix = 2;
      while (usedDnsTags.contains(tag)) {
        tag = '${srv['tag']}-$suffix';
        suffix++;
      }
      srv['tag'] = tag;
      usedDnsTags.add(tag);
      dnsServers.add(srv);
    }

    // Прямой резолвер нужен спискам с действием `direct`: их домены должны
    // разрешаться мимо туннеля с резервом на системный DNS, иначе они не попадут в правило.
    dnsServers.add({
      'type': 'group',
      'tag': directTag,
      'mode': 'fastest',
      'timeout': '4s',
      'error_ttl': '60s',
      'win_ttl': '3m',
      'servers': [...bootstrapMemberTags, localDnsTag],
    });

    if (effectiveFakeIp) {
      dnsServers.add({
        'type': 'fakeip',
        'tag': 'dns-fakeip',
        'inet4_range': '198.18.0.0/15',
        if (dns.ipv6) 'inet6_range': 'fc00::/18',
      });
    }

    final dnsRules = <Map<String, dynamic>>[];
    final routeRules = <Map<String, dynamic>>[];

    // Сниффинг TLS SNI / HTTP Host / DNS обязателен для работы доменных правил,
    // перехвата DNS и передачи имени хоста в desync-движок.
    routeRules.add({'action': 'sniff'});

    // Перехват DNS: запросы приложений к резолверам из VpnService уходят в
    // DNS-подсистему ядра, а не в сеть напрямую.
    routeRules.add({'protocol': 'dns', 'action': 'hijack-dns'});
    if (enableLocalDns) {
      routeRules.add({
        'inbound': dns.ipv6 ? const ['dns-in', 'dns-in6'] : const ['dns-in'],
        'action': 'reject',
      });
    }

    if (dns.routeMode == 'split_ru') {
      dnsRules.add({
        'domain_suffix': const ['ru', 'su', 'xn--p1ai', 'xn--p1acf', 'xn--80asehdb', 'xn--80aswg', 'xn--c1avg', 'xn--d1acj3b'],
        'action': 'route',
        'server': directTag,
      });
    }

    // Per-app маршруты — высокий приоритет, идут до общих правил.
    // Группируем пакеты по outbound-тегу для компактности конфига.
    final appRouteGroups = <String, List<String>>{};
    appRoutes.forEach((pkg, outbound) {
      if (outbound.isEmpty) return;
      final resolved = resolveOutbound(outbound);
      appRouteGroups.putIfAbsent(resolved, () => []).add(pkg);
    });
    appRouteGroups.forEach((outbound, packages) {
      routeRules.add({
        'package_name': packages,
        'action': 'route',
        'outbound': outbound,
      });
    });

    if (trustedWifiDirectRule) {
      final cleanSsids = trustedWifiSsids
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      final cleanBssids = trustedWifiBssids
          .map((b) => b.trim().toLowerCase())
          .where((b) => b.isNotEmpty)
          .toList(growable: false);
      if (cleanSsids.isNotEmpty) {
        routeRules.add({
          'wifi_ssid': cleanSsids,
          'action': 'route',
          'outbound': 'direct',
        });
      }
      if (cleanBssids.isNotEmpty) {
        routeRules.add({
          'wifi_bssid': cleanBssids,
          'action': 'route',
          'outbound': 'direct',
        });
      }
    }
    if (directOnExpensive) {
      routeRules.add({
        'network_is_expensive': true,
        'action': 'route',
        'outbound': 'direct',
      });
    }
    if (directOnConstrained) {
      routeRules.add({
        'network_is_constrained': true,
        'action': 'route',
        'outbound': 'direct',
      });
    }

    final ruleSetDefs = <String, Map<String, dynamic>>{};

    // Секции маршрутизации с составными условиями (выполняются до общих пользовательских правил).
    for (final section in routingSections) {
      if (!section.enabled || section.conditions.isEmpty) continue;
      final isCustomDesync = section.target == 'desync' &&
          section.desyncPreset.trim().isNotEmpty;
      final String outboundTag;
      if (isCustomDesync) {
        final dTag = 'desync-sec-${section.id}';
        final fakeSni = desync.customSni.trim();
        dedicatedOutbounds.putIfAbsent(dTag, () => {
              'type': 'desync',
              'tag': dTag,
              'preset': section.desyncPreset.trim(),
              'fooling': desync.fooling,
              'auto_tune': desync.autoTune,
              'quic_desync': desync.quicDesync,
              if (desync.tlsrecFirst) 'tlsrec_first': true,
              if (desync.fakeTtl > 0) 'fake_ttl': desync.fakeTtl,
              if (desync.quicMode != 'auto') 'quic_mode': desync.quicMode,
              if (fakeSni.isNotEmpty) 'fake_sni': fakeSni,
            });
        outboundTag = dTag;
      } else {
        outboundTag = resolveOutbound(section.target);
      }

      final useDirectDns = (outboundTag == 'direct' ||
              outboundTag.startsWith('desync')) &&
          !effectiveFakeIp;

      final compiledParts = <({Map<String, dynamic> match, bool invert, bool hasDnsField})>[];
      for (final cond in section.conditions) {
        final val = cond.value.trim();
        if (val.isEmpty) continue;
        final parts = val
            .split(',')
            .map((v) => v.trim())
            .where((v) => v.isNotEmpty)
            .toList(growable: false);
        if (parts.isEmpty) continue;

        Map<String, dynamic>? match;
        var hasDnsField = false;
        switch (cond.type) {
          case 'rule_set':
            final tags = <String>[];
            for (final id in parts) {
              RuleSetEntry? entry;
              for (final rs in ruleSets) {
                if (rs.id == id) {
                  entry = rs;
                  break;
                }
              }
              if (entry != null && entry.path.isNotEmpty) {
                ruleSetDefs.putIfAbsent(id, () => {
                      'type': 'local',
                      'tag': id,
                      'format': 'trs',
                      'path': entry!.path,
                    });
                tags.add(id);
              }
            }
            if (tags.isNotEmpty) {
              match = {'rule_set': tags};
              hasDnsField = true;
            }
          case 'domain_suffix':
          case 'domain':
          case 'domain_keyword':
            match = {cond.type: parts};
            hasDnsField = true;
          case 'ip_cidr':
            match = {'ip_cidr': parts};
          case 'port':
            final ports = <int>[];
            final ranges = <String>[];
            for (final rawPort in parts) {
              if (rawPort.contains(':') || rawPort.contains('-')) {
                ranges.add(rawPort.replaceAll('-', ':'));
              } else {
                final parsed = int.tryParse(rawPort);
                if (parsed != null && parsed >= 1 && parsed <= 65535) {
                  ports.add(parsed);
                }
              }
            }
            final portMatch = <String, dynamic>{
              if (ports.isNotEmpty) 'port': ports,
              if (ranges.isNotEmpty) 'port_range': ranges,
            };
            if (portMatch.isNotEmpty) match = portMatch;
          case 'network':
            final nets = parts
                .map((e) => e.toLowerCase())
                .where((e) => e == 'tcp' || e == 'udp')
                .toList(growable: false);
            if (nets.isNotEmpty) match = {'network': nets};
          case 'package_name':
          case 'package_name_regex':
          case 'wifi_ssid':
            match = {cond.type: parts};
          case 'wifi_bssid':
          case 'network_type':
            match = {
              cond.type: parts.map((e) => e.toLowerCase()).toList(growable: false),
            };
          case 'network_is_expensive':
          case 'network_is_constrained':
            final norm = val.toLowerCase();
            final flag = norm != 'false' && norm != '0' && norm != 'no';
            match = {cond.type: flag};
          case 'clash_mode':
            final slug = val.toLowerCase().replaceAll(RegExp(r'[^a-z0-9_-]'), '');
            if (slug.isNotEmpty && slug.length <= 32) {
              match = {'clash_mode': slug};
            }
        }
        if (match != null && match.isNotEmpty) {
          compiledParts.add((
            match: match,
            invert: cond.invert,
            hasDnsField: hasDnsField,
          ));
        }
      }

      if (compiledParts.isEmpty) continue;

      if (section.matchMode == 'all') {
        final hasMixedInvert = compiledParts.any((p) => p.invert) &&
            compiledParts.any((p) => !p.invert);
        if (hasMixedInvert) {
          final logicalSubs = <Map<String, dynamic>>[
            for (final p in compiledParts)
              {
                ...p.match,
                if (p.invert) 'invert': true,
              },
          ];
          routeRules.add({
            'type': 'logical',
            'mode': 'and',
            'rules': logicalSubs,
            'action': 'route',
            'outbound': outboundTag,
          });
        } else {
          final merged = <String, dynamic>{};
          for (final p in compiledParts) {
            p.match.forEach((k, v) {
              if (v is List && merged[k] is List) {
                final existing = merged[k] as List;
                for (final item in v) {
                  if (!existing.contains(item)) existing.add(item);
                }
              } else if (v is List) {
                merged[k] = List<dynamic>.from(v);
              } else {
                merged[k] = v;
              }
            });
          }
          if (compiledParts.every((p) => p.invert)) {
            merged['invert'] = true;
          }
          merged['action'] = 'route';
          merged['outbound'] = outboundTag;
          routeRules.add(merged);
        }
        if (useDirectDns) {
          for (final p in compiledParts) {
            if (p.hasDnsField && !p.invert) {
              dnsRules.add({
                ...p.match,
                'action': 'route',
                'server': directTag,
              });
            }
          }
        }
      } else {
        for (final p in compiledParts) {
          if (useDirectDns && p.hasDnsField && !p.invert) {
            dnsRules.add({
              ...p.match,
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            ...p.match,
            if (p.invert) 'invert': true,
            'action': 'route',
            'outbound': outboundTag,
          });
        }
      }
    }

    // Пользовательские правила (Custom Rules) имеют высокий приоритет.
    for (final rule in customRules) {
      if (!rule.enabled || rule.value.trim().isEmpty) continue;
      final val = rule.value.trim();
      final action = resolveOutbound(rule.action);
      switch (rule.type) {
        case 'network_is_expensive':
        case 'network_is_constrained':
          final normalized = val.toLowerCase();
          final flag = normalized != 'false' && normalized != '0' && normalized != 'no';
          if (action == 'direct' && !effectiveFakeIp) {
            dnsRules.add({
              rule.type: flag,
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            rule.type: flag,
            'action': 'route',
            'outbound': action,
          });
          break;
        case 'wifi_ssid':
        case 'wifi_bssid':
        case 'network_type':
          final values = val
              .split(',')
              .map((v) => v.trim())
              .where((v) => v.isNotEmpty)
              .map((v) => rule.type == 'wifi_ssid' ? v : v.toLowerCase())
              .toList(growable: false);
          if (values.isEmpty) continue;
          if (action == 'direct' && !effectiveFakeIp) {
            dnsRules.add({
              rule.type: values,
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            rule.type: values,
            'action': 'route',
            'outbound': action,
          });
          break;
        case 'package_name_regex':
        case 'process_path_regex':
          if (action == 'direct' && !effectiveFakeIp) {
            dnsRules.add({
              rule.type: [val],
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            rule.type: [val],
            'action': 'route',
            'outbound': action,
          });
          break;
        case 'clash_mode':
          final modeSlug = val
              .toLowerCase()
              .replaceAll(RegExp(r'[^a-z0-9_-]'), '');
          if (modeSlug.isEmpty || modeSlug.length > 32) continue;
          if (action == 'direct' && !effectiveFakeIp) {
            dnsRules.add({
              'clash_mode': modeSlug,
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            'clash_mode': modeSlug,
            'action': 'route',
            'outbound': action,
          });
          break;
        default:
          final key = switch (rule.type) {
            'domain' => 'domain',
            'domain_keyword' => 'domain_keyword',
            'ip_cidr' => 'ip_cidr',
            _ => 'domain_suffix',
          };
          if (key != 'ip_cidr' &&
              (action == 'direct' || (!effectiveFakeIp && action == 'desync'))) {
            dnsRules.add({
              key: [val],
              'action': 'route',
              'server': directTag,
            });
          }
          routeRules.add({
            key: [key == 'ip_cidr' && !val.contains('/') ? '$val/32' : val],
            'action': 'route',
            'outbound': action,
          });
      }
    }

    // Резолверы, работающие по обычному UDP, должны ходить напрямую, иначе
    // они попадут в туннель и окажутся в петле.
    for (final address in bootstrapServers) {
      final ip = address.split(':').first;
      if (int.tryParse(ip.split('.').length == 4 ? ip : '') != null ||
          ip.contains('.')) {
        routeRules.add({
          'ip_cidr': ['$ip/32'],
          'action': 'route',
          'outbound': 'direct',
        });
      }
    }

    if (adBlockEnabled) {
      final adSetTags = <String>[];
      final adIds = <String>[
        'ads_hagezi_pro',
        if (Platform.isAndroid) 'android_ads_block',
      ];
      for (final adId in adIds) {
        final trsPath = filesDir.isNotEmpty ? '$filesDir/lists/$adId.trs' : '';
        if (trsPath.isNotEmpty && File(trsPath).existsSync()) {
          ruleSetDefs[adId] = {
            'type': 'local',
            'tag': adId,
            'format': 'trs',
            'path': trsPath,
          };
          adSetTags.add(adId);
        }
      }
      if (adSetTags.isNotEmpty) {
        routeRules.add({
          'rule_set': adSetTags,
          'action': 'reject',
        });
      }
      routeRules.add({
        'domain_suffix': const [
          'doubleclick.net',
          'googlesyndication.com',
          'googleadservices.com',
          'ads.vk.com',
          'an.yandex.ru',
          'app-measurement.com',
        ],
        'action': 'reject',
      });
    }

    final activeMultiServiceIds = (isAutoGroup &&
            autoCandidates.isNotEmpty &&
            balancer.multiServiceEnabled)
        ? balancer.multiServices
            .map((e) => e.trim().toLowerCase())
            .where((id) => id.isNotEmpty && id != 'https')
            .toSet()
        : const <String>{};

    // Точечные правила сервисов (YouTube, Discord, Telegram, Сайты РФ и др.):
    // напрямую подключают `.trs` из `tachyon-lists` при наличии файла на диске,
    // плюс базовые домены и пакеты приложений для мгновенного старта до завершения фоновой докачки.
    for (final service in BuiltInService.catalog) {
      final explicitAction = serviceRoutes[service.id];
      final rawAction = (explicitAction == null &&
              !hasProxy &&
              !desync.enabled &&
              routingMode == RoutingMode.desync &&
              (service.id == 'youtube' || service.id == 'discord'))
          ? 'desync'
          : explicitAction;
      final isMultiManaged = activeMultiServiceIds.contains(service.id);
      if ((rawAction == null || rawAction.isEmpty || rawAction == 'off') &&
          !isMultiManaged) {
        continue;
      }
      if (routingMode == RoutingMode.desync &&
          rawAction != 'desync' &&
          rawAction != 'block' &&
          rawAction != 'direct' &&
          (rawAction == null ||
              (!rawAction.startsWith('profile:') &&
                  !rawAction.startsWith('sub:')))) {
        continue;
      }
      final bool hasExplicitOverride = rawAction != null &&
          rawAction.isNotEmpty &&
          rawAction != 'off' &&
          rawAction != 'proxy';
      final action = (isMultiManaged && !hasExplicitOverride)
          ? 'urltest-svc-${service.id}'
          : resolveOutbound(rawAction ?? 'proxy');
      final useDirectDns = action == 'direct' || (!effectiveFakeIp && action == 'desync');

      final servicePkgs = service.packages
          .where((pkg) => pkg.isNotEmpty && (appRoutes[pkg] ?? '').isEmpty)
          .toList(growable: false);
      if (servicePkgs.isNotEmpty) {
        routeRules.add({
          'package_name': servicePkgs,
          'action': 'route',
          'outbound': action,
        });
      }

      final trsIds = <String>[
        if (service.trsId.isNotEmpty) service.trsId,
        if (service.id == 'ru') ...['ru_only_inside', 'ru_whitelist'],
      ];
      final activeTrsIds = <String>[];
      for (final tid in trsIds) {
        final trsPath = filesDir.isNotEmpty ? '$filesDir/lists/$tid.trs' : '';
        if (trsPath.isNotEmpty && File(trsPath).existsSync()) {
          ruleSetDefs[tid] = {
            'type': 'local',
            'tag': tid,
            'format': 'trs',
            'path': trsPath,
          };
          activeTrsIds.add(tid);
        }
      }
      if (activeTrsIds.isNotEmpty) {
        if (useDirectDns) {
          dnsRules.add({
            'rule_set': activeTrsIds,
            'action': 'route',
            'server': directTag,
          });
        }
        routeRules.add({
          'rule_set': activeTrsIds,
          'action': 'route',
          'outbound': action,
        });
      }

      if (useDirectDns && service.domains.isNotEmpty) {
        dnsRules.add({
          'domain_suffix': service.domains,
          'action': 'route',
          'server': directTag,
        });
      }
      if (service.domains.isNotEmpty) {
        routeRules.add({
          'domain_suffix': service.domains,
          'action': 'route',
          'outbound': action,
        });
      }
      if (service.ipCidrs.isNotEmpty) {
        routeRules.add({
          'ip_cidr': service.ipCidrs,
          'action': 'route',
          'outbound': action,
        });
      }
    }

    for (final set in enabledSets) {
      ruleSetDefs[set.id] = {
        'type': 'local',
        'tag': set.id,
        'format': 'trs',
        'path': set.path,
      };
      final action = resolveOutbound(set.action.isEmpty ? 'proxy' : set.action);
      final useDirectDns = action == 'direct' || (!effectiveFakeIp && action == 'desync');
      if (useDirectDns) {
        // Домены прямого списка (и Desync без FakeIP) разрешаются прямым резолвером
        dnsRules.add({
          'rule_set': [set.id],
          'action': 'route',
          'server': directTag,
        });
      }
      routeRules.add({
        'rule_set': [set.id],
        'action': 'route',
        'outbound': action,
      });
    }

    if (effectiveFakeIp) {
      dnsRules.add({
        'query_type': ['A', 'AAAA'],
        'action': 'route',
        'server': 'dns-fakeip',
      });
    }

    const corpDnsTagOpenVpn = 'dns-openvpn';
    const corpDnsTagOpenConnect = 'dns-openconnect';
    final corpExcludedDnsTags = <String>{
      directTag,
      localDnsTag,
      'dns-fakeip',
      corpDnsTagOpenVpn,
      corpDnsTagOpenConnect,
    };

    final safeRemoteDnsTag = dnsServers
        .map((server) => server['tag'] as String)
        .firstWhere(
          (tag) =>
              !tag.startsWith(bootstrapTag) && !corpExcludedDnsTags.contains(tag),
          orElse: () => bootstrapTag,
        );

    final finalTag = (!hasProxy || dns.routeMode == 'direct')
        ? directTag
        : safeRemoteDnsTag;

    if (dns.matchResponseFallback && safeRemoteDnsTag != directTag) {
      const spoofedAnswerPatterns = [
        r'(^|\s)127\.0\.0\.1(\s|$)',
        r'(^|\s)0\.0\.0\.0(\s|$)',
        r'(^|\s)::1(\s|$)',
      ];
      if (dns.routeMode == 'split_ru') {
        const ruSuffixes = [
          'ru',
          'su',
          'xn--p1ai',
          'xn--p1acf',
          'xn--80asehdb',
          'xn--80aswg',
          'xn--c1avg',
          'xn--d1acj3b',
        ];
        final splitIdx = dnsRules.indexWhere(
          (r) => r['server'] == directTag && r['domain_suffix'] is List,
        );
        if (splitIdx >= 0) {
          dnsRules.removeAt(splitIdx);
          dnsRules.insertAll(splitIdx, [
            {
              'domain_suffix': ruSuffixes,
              'action': 'evaluate',
              'server': directTag,
            },
            {
              'domain_suffix': ruSuffixes,
              'match_response': true,
              'response_rcode': const ['NXDOMAIN', 'SERVFAIL', 'REFUSED'],
              'action': 'route',
              'server': safeRemoteDnsTag,
            },
            {
              'domain_suffix': ruSuffixes,
              'match_response': true,
              'response_answer': spoofedAnswerPatterns,
              'action': 'route',
              'server': safeRemoteDnsTag,
            },
            {
              'domain_suffix': ruSuffixes,
              'action': 'route',
              'server': directTag,
            },
          ]);
        }
      } else if (dns.routeMode == 'direct' && !effectiveFakeIp) {
        dnsRules.insertAll(0, [
          {
            'action': 'evaluate',
            'server': directTag,
          },
          {
            'match_response': true,
            'response_rcode': const ['NXDOMAIN', 'SERVFAIL', 'REFUSED'],
            'action': 'route',
            'server': safeRemoteDnsTag,
          },
          {
            'match_response': true,
            'response_answer': spoofedAnswerPatterns,
            'action': 'route',
            'server': safeRemoteDnsTag,
          },
        ]);
      }
    }

    final subEntries = <Map<String, dynamic>>[];
    final subTags = <String>[];
    for (final sub in enabledSubs) {
      final subTag = 'sub-${sub.id}';
      subTags.add(subTag);
      subEntries.add({
        'tag': subTag,
        'url': sub.url,
        'path': filesDir.isEmpty ? null : '$filesDir/subs/${sub.id}.txt',
        'interval': '12h',
        'group': {'type': 'urltest', 'tag': subTag},
      });
    }

    final hasDetour = detourProfile != null &&
        detourProfile!.server.isNotEmpty &&
        detourProfile!.id != profile.id;

    final isMainEp = hasStatic && profile.isEndpoint;
    final isDetourEp = hasDetour && detourProfile!.isEndpoint;

    Map<String, dynamic> buildMainProfileOutbound({String tag = 'proxy'}) {
      final out = profile.toOutbound(
        tag: tag,
        filesDir: filesDir,
        subscription: subById[profile.subscriptionId],
      );
      if (hasDetour) {
        out['detour'] = 'detour-proxy';
      }
      return out;
    }

    Map<String, dynamic> buildMainProfileEndpoint({String tag = 'proxy'}) {
      final ep = profile.toOutbound(
        tag: tag,
        filesDir: filesDir,
        subscription: subById[profile.subscriptionId],
      );
      if (hasDetour && profile.type == 'wireguard') {
        ep['detour'] = 'detour-proxy';
      }
      return ep;
    }

    final chainOutbounds = <Map<String, dynamic>>[];
    final chainEndpoints = <Map<String, dynamic>>[];
    if (hasStatic && !hasDetour && profile.extra['chain_outbounds'] is List) {
      for (final rawHop in profile.extra['chain_outbounds'] as List) {
        if (rawHop is! Map) continue;
        final hop = normalizeOutboundNode(Map<String, dynamic>.from(rawHop));
        if (Profile.isEndpointType((hop['type'] ?? '').toString())) {
          chainEndpoints.add(buildHopEndpoint(hop));
        } else {
          chainOutbounds.add(hop);
        }
      }
    }

    final autoMemberTags = <String>[];
    final autoMemberOutbounds = <Map<String, dynamic>>[];
    final autoMemberEndpoints = <Map<String, dynamic>>[];
    if (autoCandidates.isNotEmpty) {
      for (var i = 0; i < autoCandidates.length; i++) {
        final cand = autoCandidates[i];
        final memberTag = 'auto-srv-$i';
        final isEpCand = cand.isEndpoint;
        final node = cand.toOutbound(
          tag: memberTag,
          filesDir: filesDir,
          subscription: subById[cand.subscriptionId],
        );
        final nodeInsertIdx = autoMemberOutbounds.length;
        if (cand.extra['chain_outbounds'] is List &&
            (cand.extra['chain_outbounds'] as List).isNotEmpty) {
          final rawHops = cand.extra['chain_outbounds'] as List;
          final tagMap = <String, String>{};
          for (var h = 0; h < rawHops.length; h++) {
            final hopMap = rawHops[h];
            if (hopMap is Map && hopMap['tag'] != null) {
              tagMap[hopMap['tag'].toString()] = 'auto-hop-$i-$h';
            }
          }
          if (node['detour'] != null && tagMap.containsKey(node['detour'].toString())) {
            node['detour'] = tagMap[node['detour'].toString()];
          } else if (node['detour'] == null && rawHops.isNotEmpty) {
            final firstHop = rawHops.first;
            final firstOld = firstHop is Map ? (firstHop['tag']?.toString() ?? '') : '';
            node['detour'] = tagMap[firstOld] ?? 'auto-hop-$i-0';
          }
          for (var h = 0; h < rawHops.length; h++) {
            final rawHop = rawHops[h];
            if (rawHop is! Map) continue;
            final hop = normalizeOutboundNode(Map<String, dynamic>.from(rawHop));
            final oldTag = hop['tag']?.toString() ?? '';
            final hopTag = tagMap[oldTag] ?? 'auto-hop-$i-$h';
            if (hop['detour'] != null && tagMap.containsKey(hop['detour'].toString())) {
              hop['detour'] = tagMap[hop['detour'].toString()];
            }
            if (Profile.isEndpointType((hop['type'] ?? '').toString())) {
              autoMemberEndpoints.add(buildHopEndpoint(hop, tag: hopTag));
            } else {
              hop['tag'] = hopTag;
              autoMemberOutbounds.add(hop);
            }
          }
        }
        autoMemberTags.add(memberTag);
        if (isEpCand) {
          autoMemberEndpoints.add(node);
        } else {
          autoMemberOutbounds.insert(nodeInsertIdx, node);
        }
      }
    }

    final endpoints = <Map<String, dynamic>>[
      if (autoMemberTags.isEmpty && subTags.isEmpty && isMainEp) buildMainProfileEndpoint(),
      if (autoMemberTags.isEmpty && subTags.isNotEmpty && isMainEp) buildMainProfileEndpoint(tag: 'profile'),
      if (isDetourEp)
        detourProfile!.toOutbound(
          tag: 'detour-proxy',
          filesDir: filesDir,
          subscription: subById[detourProfile!.subscriptionId],
        ),
      ...autoMemberEndpoints,
      ...chainEndpoints,
      ...dedicatedEndpoints.values,
    ];

    final outbounds = <Map<String, dynamic>>[
      if (autoMemberTags.isNotEmpty) ...[
        effectivePrimaryBalancer.toUrltestOutbound(
          tag: 'proxy',
          outbounds: autoMemberTags,
          urlOverride: profile.isSubscriptionBalancer &&
                  (profile.extra['urltest_url']?.toString().trim().isNotEmpty ?? false)
              ? profile.extra['urltest_url'].toString().trim()
              : null,
        ),
        for (final svcId in activeMultiServiceIds)
          effectivePrimaryBalancer.toUrltestOutbound(
            tag: 'urltest-svc-$svcId',
            outbounds: autoMemberTags,
            urlOverride: BalancerSettings.probeUrlForService(
              svcId,
              effectivePrimaryBalancer.url,
            ),
          ),
        ...autoMemberOutbounds,
      ],
      if (autoMemberTags.isEmpty && subTags.isEmpty && hasStatic && !isMainEp)
        buildMainProfileOutbound(),
      if (autoMemberTags.isEmpty && subTags.isNotEmpty)
        {
          'type': 'selector',
          'tag': 'proxy',
          'outbounds': [
            if (hasStatic) 'profile',
            ...subTags,
          ],
          'default': hasStatic ? 'profile' : subTags.first,
        },
      if (autoMemberTags.isEmpty && subTags.isNotEmpty && hasStatic && !isMainEp)
        buildMainProfileOutbound(tag: 'profile'),
      if (hasDetour && !isDetourEp)
        detourProfile!.toOutbound(
          tag: 'detour-proxy',
          filesDir: filesDir,
          subscription: subById[detourProfile!.subscriptionId],
        ),
      ...chainOutbounds,
      ...dedicatedOutbounds.values,
      {'type': 'direct', 'tag': 'direct'},
      {'type': 'block', 'tag': 'block'},
    ];

    if (proxyTlsFragment) {
      for (final out in outbounds) {
        final outType = (out['type'] ?? '').toString().toLowerCase();
        if (outType == 'naive') continue;
        if (out['tls'] is Map) {
          final tls = Map<String, dynamic>.from(out['tls'] as Map);
          if (tls['enabled'] == true) {
            tls['record_fragment'] = true;
            out['tls'] = tls;
          }
        }
      }
    }

    final hasDesyncRules = routeRules.any((r) => r['outbound'] == 'desync');
    final needDesync = routingMode == RoutingMode.desync ||
        desync.enabled ||
        hasDesyncRules ||
        routingSections.any(
          (s) => s.enabled && s.target == 'desync' && s.desyncPreset.isEmpty,
        );
    if (needDesync) {
      final insertIdx =
          outbounds.isNotEmpty && outbounds.first['tag'] == 'proxy' ? 1 : 0;
      final fakeSni = desync.customSni.trim();
      outbounds.insert(insertIdx, {
        'type': 'desync',
        'tag': 'desync',
        'preset': desync.preset,
        'fooling': desync.fooling,
        'auto_tune': desync.autoTune,
        'quic_desync': desync.quicDesync,
        if (desync.tlsrecFirst) 'tlsrec_first': true,
        if (desync.fakeTtl > 0) 'fake_ttl': desync.fakeTtl,
        if (desync.quicMode != 'auto') 'quic_mode': desync.quicMode,
        if (fakeSni.isNotEmpty) 'fake_sni': fakeSni,
      });
    }

    String finalOutbound;
    if (routingMode == RoutingMode.bypass) {
      finalOutbound = 'direct';
    } else if (routingMode == RoutingMode.desync) {
      finalOutbound = (desync.enabled || !hasDesyncRules) ? 'desync' : 'direct';
    } else if (hasProxy) {
      finalOutbound = 'proxy';
    } else if (desync.enabled) {
      finalOutbound = 'desync';
    } else if (needDesync) {
      finalOutbound = hasDesyncRules ? 'direct' : 'desync';
    } else {
      finalOutbound = 'direct';
    }

    if (hasDesyncRules ||
        routingMode == RoutingMode.rules ||
        routingMode == RoutingMode.global ||
        routingMode == RoutingMode.bypass) {
      final insertPos = routeRules.indexWhere(
        (r) =>
            r['action'] != 'sniff' &&
            r['protocol'] != 'dns' &&
            r['outbound'] != 'direct',
      );
      final modeRules = <Map<String, dynamic>>[
        {'clash_mode': 'direct', 'action': 'route', 'outbound': 'direct'},
        if (hasProxy) {'clash_mode': 'global', 'action': 'route', 'outbound': 'proxy'},
      ];
      if (insertPos >= 0) {
        routeRules.insertAll(insertPos, modeRules);
      } else {
        routeRules.addAll(modeRules);
      }
    }

    final cleanCorpDomains = dns.corpDomains
        .map((d) => d.trim().toLowerCase())
        .where((d) => d.isNotEmpty)
        .toList(growable: false);
    if (cleanCorpDomains.isNotEmpty) {
      String? openVpnEpTag;
      for (final ep in endpoints) {
        if ((ep['type'] ?? '').toString() == 'openvpn-client') {
          openVpnEpTag = (ep['tag'] ?? '').toString();
          if (openVpnEpTag.isNotEmpty) break;
        }
      }
      String? openConnectTag;
      for (final out in outbounds) {
        if ((out['type'] ?? '').toString() == 'openconnect') {
          openConnectTag = (out['tag'] ?? '').toString();
          if (openConnectTag.isNotEmpty) break;
        }
      }
      String? corpServerTag;
      if (openVpnEpTag != null && openVpnEpTag.isNotEmpty) {
        corpServerTag = corpDnsTagOpenVpn;
        dnsServers.add({
          'type': 'openvpn',
          'tag': corpDnsTagOpenVpn,
          'endpoint': openVpnEpTag,
          'accept_default_resolvers': true,
        });
      } else if (openConnectTag != null && openConnectTag.isNotEmpty) {
        corpServerTag = corpDnsTagOpenConnect;
        dnsServers.add({
          'type': 'openconnect',
          'tag': corpDnsTagOpenConnect,
          'endpoint': openConnectTag,
          'accept_default_resolvers': true,
        });
      }
      if (corpServerTag != null) {
        dnsRules.insert(0, {
          'domain_suffix': cleanCorpDomains,
          'action': 'route',
          'server': corpServerTag,
        });
      }
    }

    if (!effectiveFakeIp) {
      dnsRules.insert(0, {
        'clash_mode': 'direct',
        'action': 'route',
        'server': directTag,
      });
      if (hasProxy && finalTag != directTag) {
        dnsRules.insert(1, {
          'clash_mode': 'global',
          'action': 'route',
          'server': finalTag,
        });
      }
    }

    final defaultClashMode = switch (routingMode) {
      RoutingMode.global => 'global',
      RoutingMode.bypass => 'direct',
      RoutingMode.rules || RoutingMode.desync => 'rule',
    };

    final cacheFilePath = filesDir.isNotEmpty ? '$filesDir/cache.db' : 'cache.db';

    return {
      'log': {'level': logLevel, 'timestamp': true},
      'experimental': {
        'cache_file': {
          'enabled': true,
          'path': cacheFilePath,
          'store_dns': true,
          if (effectiveFakeIp) 'store_fakeip': true,
          if (dns.storeRdrc) 'store_rdrc': true,
          if (dns.storeRdrc) 'rdrc_timeout': '7d',
        },
        'clash_api': {
          'external_controller': '127.0.0.1:19090',
          'default_mode': defaultClashMode,
        },
      },
      'dns': {
        'servers': dnsServers,
        'rules': dnsRules,
        'final': finalTag,
        'strategy': dns.strategy,
        'reverse_mapping': true,
        if (dns.optimistic) 'optimistic': true,
        if (dns.serveStale) 'serve_stale': true,
      },
      'inbounds': [
        if (!proxyOnly)
          {
            'type': 'tun',
            'tag': 'tun-in',
            'address': [
              '172.19.0.1/30',
              if (dns.ipv6) 'fdfe:dcba:9876::1/126',
            ],
            if (dns.ipv6) 'route_address': const ['0.0.0.0/0', '::/0'],
            'mtu': effectiveTunMtu,
            'auto_route': false,
            'strict_route': false,
            'stack': 'system',
          },
        {
          'type': 'mixed',
          'tag': 'lan-in',
          'listen': allowLan ? '0.0.0.0' : '127.0.0.1',
          'listen_port': 2080,
        },
        if (enableLocalDns)
          {
            'type': 'direct',
            'tag': 'dns-in',
            'listen': '127.0.0.1',
            'listen_port': localDnsPort,
          },
        if (enableLocalDns && dns.ipv6)
          {
            'type': 'direct',
            'tag': 'dns-in6',
            'listen': '::1',
            'listen_port': localDnsPort,
          },
      ],
      'outbounds': outbounds,
      if (endpoints.isNotEmpty) 'endpoints': endpoints,
      if (subEntries.isNotEmpty)
        'subscriptions': [
          for (final entry in subEntries)
            entry..removeWhere((key, value) => value == null),
        ],
      'route': {
        'rules': routeRules,
        'rule_set': ruleSetDefs.values.toList(),
        'final': finalOutbound,
        'auto_detect_interface': false,
        'default_domain_resolver': bootstrapTag,
      },
    };
  }

  /// Приводит адрес резолвера к типизированному объекту.
  ///
  /// Ядро требует форму `{type, tag, server}`; DoH-адрес приходит строкой
  /// `https://host/dns-query` и превращается в `https`-сервер с путём.
  static Map<String, dynamic> _dnsServer(String raw, {String? tag}) {
    final value = raw.trim();
    if (value.toLowerCase().startsWith('tdns://')) {
      final clean = value.split('#').first.trim();
      final uri = Uri.tryParse(clean);
      if (uri != null && uri.host.isNotEmpty && uri.userInfo.contains(':')) {
        final parts = uri.userInfo.split(':');
        final keyId = parts.first.trim();
        final psk = parts.sublist(1).join(':').trim();
        final validKid = RegExp(r'^[0-9a-fA-F]{16}$').hasMatch(keyId);
        final validPsk = RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(psk);
        if (validKid && validPsk) {
          final qp = uri.queryParameters;
          final mode = (qp['mode'] ?? 'h2').trim().toLowerCase();
          if (mode == 'h2') {
            final codecRaw = (qp['codec'] ?? 'json').trim().toLowerCase();
            final codec =
                (codecRaw == 'bin' || codecRaw == 'binary' || codecRaw == 'raw')
                    ? 'bin'
                    : 'json';
            final sni = (qp['sni'] ?? '').trim().isNotEmpty
                ? qp['sni']!.trim()
                : uri.host;
            final fpRaw = (qp['fp'] ?? qp['fingerprint'] ?? 'chrome').trim();
            final fp = fpRaw.isEmpty ? 'chrome' : fpRaw;
            final padRaw =
                int.tryParse((qp['pad'] ?? qp['padding'] ?? '512').trim()) ?? 512;
            final padding = padRaw < 0 ? 0 : (padRaw > 4096 ? 4096 : padRaw);
            final batchRaw =
                int.tryParse((qp['batch'] ?? qp['batch_ms'] ?? '6').trim()) ?? 6;
            final batchMs = batchRaw < 0 ? 0 : (batchRaw > 50 ? 50 : batchRaw);
            final path =
                uri.path.isEmpty || uri.path == '/'
                    ? '/api/v2/telemetry/collect'
                    : uri.path;
            final resolvedTag =
                tag ?? 'dns-${uri.host.replaceAll('.', '-').replaceAll(':', '-')}';
            final isIp = InternetAddress.tryParse(uri.host) != null;
            return {
              'type': 'tdns',
              'tag': resolvedTag,
              'server': uri.host,
              'server_port': uri.hasPort && uri.port > 0 ? uri.port : 443,
              'path': path,
              'mode': 'h2',
              'codec': codec,
              'key_id': keyId,
              'psk': psk,
              'padding': padding,
              'batch_ms': batchMs,
              'tls': {
                'enabled': true,
                'server_name': sni,
                'utls': {'enabled': true, 'fingerprint': fp},
              },
              if (!resolvedTag.startsWith(bootstrapTag) && !isIp)
                'domain_resolver': bootstrapTag,
            };
          }
        }
      }
    }
    if (value.startsWith('https://')) {
      final uri = Uri.parse(value);
      final resolvedTag = tag ?? 'dns-${uri.host.replaceAll('.', '-')}';
      return {
        'type': 'https',
        'tag': resolvedTag,
        'server': uri.host,
        'path': uri.path.isEmpty ? '/dns-query' : uri.path,
        if (!resolvedTag.startsWith(bootstrapTag))
          'domain_resolver': bootstrapTag,
      };
    }
    if (value.startsWith('tls://')) {
      final uri = Uri.parse(value);
      final resolvedTag = tag ?? 'dns-${uri.host.replaceAll('.', '-')}';
      return {
        'type': 'tls',
        'tag': resolvedTag,
        'server': uri.host,
        if (!resolvedTag.startsWith(bootstrapTag))
          'domain_resolver': bootstrapTag,
      };
    }
    return {
      'type': 'udp',
      'tag': tag ?? 'dns-${value.replaceAll('.', '-')}',
      'server': value,
    };
  }

  /// Готовая строка конфигурации для передачи в ядро.
  String encode({
    bool suppressFakeIp = false,
    bool adBlockEnabled = false,
  }) =>
      jsonEncode(toJson(
        suppressFakeIp: suppressFakeIp,
        adBlockEnabled: adBlockEnabled,
      ));
}

/// Приводит uTLS-отпечатки Xray / Go (`hellochrome_120`, `chrome_120`, `hellofirefox_auto`,
/// `hellosafari_16_0`, `helloios_14`, `helloandroid_11_okhttp`, `randomizedalpn` и др.)
/// к строгому списку `UTLS_FINGERPRINTS` валидатора `tachyon-core`.
String normalizeUtlsFingerprint(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty) return '';
  const valid = {
    'chrome',
    'chrome_psk',
    'chrome_psk_shuffle',
    'chrome_padding_psk_shuffle',
    'chrome_pq',
    'chrome_pq_psk',
    'firefox',
    'safari',
    'edge',
    '360',
    'qq',
    'ios',
    'android',
    'randomized',
    'random',
  };
  if (valid.contains(s)) return s;
  final stripped = s.startsWith('hello')
      ? s.substring(5).replaceFirst(RegExp(r'^_+'), '')
      : s;
  if (valid.contains(stripped)) return stripped;
  if (stripped.startsWith('chrome')) {
    if (stripped.contains('padding') &&
        stripped.contains('psk') &&
        stripped.contains('shuffle')) {
      return 'chrome_padding_psk_shuffle';
    }
    if (stripped.contains('pq') && stripped.contains('psk')) {
      return 'chrome_pq_psk';
    }
    if (stripped.contains('pq')) return 'chrome_pq';
    if (stripped.contains('psk') && stripped.contains('shuffle')) {
      return 'chrome_psk_shuffle';
    }
    if (stripped.contains('psk')) return 'chrome_psk';
    return 'chrome';
  }
  if (stripped.startsWith('firefox') || stripped.startsWith('ff')) {
    return 'firefox';
  }
  if (stripped.startsWith('safari')) return 'safari';
  if (stripped.startsWith('edge')) return 'edge';
  if (stripped.startsWith('ios')) return 'ios';
  if (stripped.startsWith('android') || stripped.contains('okhttp')) {
    return 'android';
  }
  if (stripped.startsWith('360')) return '360';
  if (stripped.startsWith('qq')) return 'qq';
  if (stripped.startsWith('randomized')) return 'randomized';
  if (stripped.startsWith('random')) return 'random';
  return 'chrome';
}

/// Очищает `short_id` Reality до допустимых 1..16 hex-символов.
String normalizeRealityShortId(String raw) {
  final hex = raw.trim().replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (hex.isEmpty) return '';
  return hex.length > 16 ? hex.substring(0, 16) : hex;
}

/// Нормализует `flow` для VLESS (`xtls-rprx-vision-udp443` → `xtls-rprx-vision`).
String normalizeVlessFlow(String raw) {
  final f = raw.trim();
  if (f.isEmpty || f.toLowerCase() == 'none') return '';
  if (f.toLowerCase().startsWith('xtls-rprx-vision')) {
    return 'xtls-rprx-vision';
  }
  return f;
}

/// Валидирует и нормализует SHA-256 пины сертификатов в канонический Base64 (32 байта).
List<String> sanitizeCertificateSha256Pins(Object? raw) {
  final Iterable<Object?> items;
  if (raw is String) {
    items = [raw];
  } else if (raw is List) {
    items = raw;
  } else {
    return const [];
  }

  final out = <String>[];
  final seen = <String>{};
  final prefixRe = RegExp(
    r'^(?:pin-sha256[:=]|sha256[:/])',
    caseSensitive: false,
  );
  final hexRe = RegExp(r'^[0-9a-fA-F]{64}$');
  final b64Re = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');

  String stripQuotesAndSpace(String s) {
    var v = s.trim();
    while (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
      v = v.substring(1, v.length - 1).trim();
    }
    if (v.startsWith('"')) v = v.substring(1).trim();
    if (v.endsWith('"')) v = v.substring(0, v.length - 1).trim();
    return v;
  }

  for (final entry in items) {
    if (entry == null) continue;
    for (final part in entry.toString().split(RegExp(r'[,;]'))) {
      var token = stripQuotesAndSpace(part);
      if (token.isEmpty) continue;
      token = token.replaceFirst(prefixRe, '');
      token = stripQuotesAndSpace(token);
      if (token.isEmpty) continue;

      final hexCandidate = token.replaceAll(':', '').replaceAll('-', '');
      if (hexCandidate.length == 64 && hexRe.hasMatch(hexCandidate)) {
        final bytes = List<int>.generate(
          32,
          (i) => int.parse(hexCandidate.substring(i * 2, i * 2 + 2), radix: 16),
          growable: false,
        );
        final canonical = base64.encode(bytes);
        if (seen.add(canonical)) out.add(canonical);
        continue;
      }

      var b64 = token
          .replaceAll(RegExp(r'\s+'), '')
          .replaceAll('-', '+')
          .replaceAll('_', '/');
      if (b64.isEmpty || !b64Re.hasMatch(b64)) continue;
      final mod = b64.length % 4;
      if (mod == 1) continue;
      if (mod != 0) {
        if (b64.endsWith('=')) continue;
        b64 = b64.padRight(b64.length + (4 - mod), '=');
      }
      try {
        final decoded = base64.decode(b64);
        if (decoded.length == 32) {
          final canonical = base64.encode(decoded);
          if (seen.add(canonical)) out.add(canonical);
        }
      } on FormatException {
        // Некорректный Base64-пин отбрасывается.
      }
    }
  }
  return out;
}

/// Нормализует произвольный узел outbound (включая транзитные `chain_outbounds`).
Map<String, dynamic> normalizeOutboundNode(Map<String, dynamic> rawNode) {
  final node = Map<String, dynamic>.from(rawNode);
  if (node['flow'] != null) {
    final cleanFlow = normalizeVlessFlow(node['flow'].toString());
    if (cleanFlow.isEmpty) {
      node.remove('flow');
    } else {
      node['flow'] = cleanFlow;
    }
  }
  if (node['packet_encoding'] != null) {
    final pe = node['packet_encoding'].toString();
    if (pe != 'packetaddr' && pe != 'xudp') {
      node.remove('packet_encoding');
    }
  }
  if (node['tls'] is Map) {
    final tls = Map<String, dynamic>.from(node['tls'] as Map);
    if (tls['utls'] is Map) {
      final utls = Map<String, dynamic>.from(tls['utls'] as Map);
      final rawFp = utls['fingerprint']?.toString() ?? '';
      utls['enabled'] = utls['enabled'] ?? true;
      utls['fingerprint'] = rawFp.isNotEmpty
          ? normalizeUtlsFingerprint(rawFp)
          : 'chrome';
      tls['utls'] = utls;
    }
    if (tls['reality'] is Map) {
      final reality = Map<String, dynamic>.from(tls['reality'] as Map);
      if (reality['short_id'] != null) {
        final sid = normalizeRealityShortId(reality['short_id'].toString());
        if (sid.isEmpty) {
          reality.remove('short_id');
        } else {
          reality['short_id'] = sid;
        }
      }
      tls['reality'] = reality;
      if (reality['enabled'] == true && tls['utls'] == null) {
        tls['utls'] = {'enabled': true, 'fingerprint': 'chrome'};
      }
    }
    if (tls.containsKey('certificate_sha256')) {
      final pins = sanitizeCertificateSha256Pins(tls['certificate_sha256']);
      if (pins.isEmpty) {
        tls.remove('certificate_sha256');
      } else {
        tls['certificate_sha256'] = pins;
      }
    }
    node['tls'] = tls;
  }
  if (node['transport'] is Map) {
    final tr = Map<String, dynamic>.from(node['transport'] as Map);
    final trType = tr['type']?.toString().toLowerCase() ?? '';
    if (trType == 'xhttp' || trType == 'splithttp') {
      node['transport'] = normalizeXhttpTransport(tr);
    }
  }
  sanitizeDialerFragmentOptions(node);
  return node;
}

String? _sanitizeFragmentIntRange(Object? val, {required int minVal}) {
  if (val == null) return null;
  int? clampLo;
  int? hi;
  if (val is num) {
    if (!val.isFinite) return null;
    final n = val.round();
    if (n < minVal) return null;
    return n.toString();
  } else if (val is String) {
    final s = val.trim();
    if (s.isEmpty) return null;
    final dashIdx = s.indexOf('-', 1);
    if (dashIdx > 0 && !s.substring(0, dashIdx).toLowerCase().endsWith('e')) {
      final a = _parseXhttpIntPart(s.substring(0, dashIdx));
      final b = _parseXhttpIntPart(s.substring(dashIdx + 1));
      if (a == null || b == null) return null;
      clampLo = a < b ? a : b;
      hi = a < b ? b : a;
    } else {
      final single = _parseXhttpIntPart(s);
      if (single == null || single < minVal) return null;
      return single.toString();
    }
  } else if (val is List && val.length == 2) {
    final a = _parseXhttpIntPart(val[0]);
    final b = _parseXhttpIntPart(val[1]);
    if (a == null || b == null) return null;
    clampLo = a < b ? a : b;
    hi = a < b ? b : a;
  } else if (val is Map &&
      (val.containsKey('from') ||
          val.containsKey('to') ||
          val.containsKey('From') ||
          val.containsKey('To'))) {
    final rawFrom = val.containsKey('from') ? val['from'] : val['From'];
    final rawTo = val.containsKey('to') ? val['to'] : val['To'];
    final a = _parseXhttpIntPart(rawFrom) ?? 0;
    final b = _parseXhttpIntPart(rawTo) ?? a;
    clampLo = a < b ? a : b;
    hi = a < b ? b : a;
  } else {
    return null;
  }
  if (hi < minVal) return null;
  final lo = clampLo < minVal ? minVal : clampLo;
  return lo == hi ? '$lo' : '$lo-$hi';
}

({double ms, String clean})? _parseDelayTokenMs(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  final match = RegExp(r'^(\d+(?:\.\d+)?)\s*(ns|us|µs|μs|ms|s|m|h)?$',
          caseSensitive: false)
      .firstMatch(s);
  if (match == null) return null;
  final numStr = match.group(1)!;
  final unit = (match.group(2) ?? '').toLowerCase();
  if (unit.isEmpty && numStr.contains('.')) return null;
  final value = double.tryParse(numStr);
  if (value == null || !value.isFinite || value < 0) return null;
  final factor = switch (unit) {
    'ns' => 1e-6,
    'us' || 'µs' || 'μs' => 1e-3,
    's' => 1000.0,
    'm' => 60000.0,
    'h' => 3600000.0,
    _ => 1.0,
  };
  final ms = value * factor;
  final clean = (unit.isEmpty || unit == 'ms' || unit == 's')
      ? '$numStr$unit'
      : '${ms.round()}';
  return (ms: ms, clean: clean);
}

String? _sanitizeFragmentDelayRange(Object? val) {
  if (val == null) return null;
  if (val is num) {
    if (!val.isFinite || val < 0) return null;
    return val.round().toString();
  }
  if (val is List && val.length == 2) {
    final a = _parseXhttpIntPart(val[0]);
    final b = _parseXhttpIntPart(val[1]);
    if (a == null || b == null || (a < 0 && b < 0)) return null;
    var lo = a < b ? a : b;
    final hi = a < b ? b : a;
    if (lo < 0) lo = 0;
    return lo == hi ? '$lo' : '$lo-$hi';
  }
  if (val is Map &&
      (val.containsKey('from') ||
          val.containsKey('to') ||
          val.containsKey('From') ||
          val.containsKey('To'))) {
    final rawFrom = val.containsKey('from') ? val['from'] : val['From'];
    final rawTo = val.containsKey('to') ? val['to'] : val['To'];
    final a = _parseXhttpIntPart(rawFrom) ?? 0;
    final b = _parseXhttpIntPart(rawTo) ?? a;
    if (a < 0 && b < 0) return null;
    var lo = a < b ? a : b;
    final hi = a < b ? b : a;
    if (lo < 0) lo = 0;
    return lo == hi ? '$lo' : '$lo-$hi';
  }
  if (val is String) {
    final s = val.trim();
    if (s.isEmpty) return null;
    final dashIdx = s.indexOf('-', 1);
    if (dashIdx > 0) {
      final a = _parseDelayTokenMs(s.substring(0, dashIdx));
      final b = _parseDelayTokenMs(s.substring(dashIdx + 1));
      if (a != null && b != null) {
        final lo = a.ms <= b.ms ? a : b;
        final hi = a.ms <= b.ms ? b : a;
        return lo.ms == hi.ms ? lo.clean : '${lo.clean}-${hi.clean}';
      }
      return null;
    }
    final single = _parseDelayTokenMs(s);
    return single?.clean;
  }
  return null;
}

/// Нормализует объект `fragment` / `tcp_fragment` в соответствии с `check_dialer_fragment` ядра.
Object? sanitizeDialerFragment(Object? raw) {
  if (raw == null) return null;
  if (raw is bool) return raw;
  if (raw is! Map) return null;

  final out = <String, dynamic>{};
  final enabled = raw['enabled'];
  if (enabled is bool) out['enabled'] = enabled;

  final packets = raw['packets'];
  if (packets is num && packets.isFinite && packets.round() >= 1) {
    out['packets'] = packets.round();
  } else if (packets is String) {
    final t = packets.trim();
    final lower = t.toLowerCase();
    if (lower == 'tlshello' || lower == 'tls_hello') {
      out['packets'] = 'tlshello';
    } else {
      final r = _sanitizeFragmentIntRange(t, minVal: 1);
      if (r != null) out['packets'] = r;
    }
  } else if (packets != null) {
    final r = _sanitizeFragmentIntRange(packets, minVal: 1);
    if (r != null) out['packets'] = r;
  }

  final rawLengths = raw.containsKey('lengths') ? raw['lengths'] : raw['length'];
  final normLengths = _sanitizeFragmentIntRange(rawLengths, minVal: 1);
  if (normLengths != null) out['lengths'] = normLengths;

  final rawDelays = raw.containsKey('delays')
      ? raw['delays']
      : (raw.containsKey('delay') ? raw['delay'] : raw['interval']);
  final normDelays = _sanitizeFragmentDelayRange(rawDelays);
  if (normDelays != null) out['delays'] = normDelays;

  final rawMaxSplit =
      raw.containsKey('max_split') ? raw['max_split'] : raw['maxSplit'];
  if (rawMaxSplit is int) {
    if (rawMaxSplit >= 1) out['max_split'] = rawMaxSplit;
  } else if (rawMaxSplit is num) {
    if (rawMaxSplit.isFinite && rawMaxSplit.round() >= 1) {
      out['max_split'] = rawMaxSplit.round();
    }
  } else {
    final normMaxSplit = _sanitizeFragmentIntRange(rawMaxSplit, minVal: 1);
    if (normMaxSplit != null) out['max_split'] = normMaxSplit;
  }

  return out.isEmpty ? null : out;
}

Map<String, dynamic> _sanitizeFinalmaskDelayFields(
  Map<String, dynamic> target,
  List<String> fields,
) {
  final out = Map<String, dynamic>.from(target);
  for (final f in fields) {
    if (!out.containsKey(f)) continue;
    final norm = _sanitizeFragmentDelayRange(out[f]);
    if (norm == null) {
      out.remove(f);
    } else {
      out[f] = norm;
    }
  }
  return out;
}

Map<String, dynamic>? _sanitizeFinalmaskTcpItem(Map rawItem) {
  final item = Map<String, dynamic>.from(rawItem);
  final ty = (item['type'] ?? '').toString().trim().toLowerCase();
  if (ty.isEmpty) return null;
  if (ty == 'fragment' || ty == 'tcp_fragment') {
    if (item['settings'] is Map) {
      final norm = sanitizeDialerFragment(item['settings']);
      if (norm == null) {
        item.remove('settings');
      } else {
        item['settings'] = norm;
      }
      return item;
    }
    final typeVal = item.remove('type');
    if (item.isEmpty) return {'type': typeVal};
    final norm = sanitizeDialerFragment(item);
    return {
      'type': typeVal,
      if (norm is Map) ...norm.cast<String, dynamic>(),
    };
  }
  return item;
}

Map<String, dynamic>? _sanitizeFinalmaskUdpItem(Map rawItem) {
  final item = Map<String, dynamic>.from(rawItem);
  final ty = (item['type'] ?? '').toString().trim().toLowerCase();
  if (ty.isEmpty) return null;
  final delayFields = (ty == 'udphop' || ty == 'udp_hop')
      ? const ['interval']
      : (ty == 'turn' ? const ['timeout', 'lifetime', 'idle'] : const <String>[]);
  if (delayFields.isEmpty) return item;
  if (item['settings'] is Map) {
    item['settings'] = _sanitizeFinalmaskDelayFields(
      Map<String, dynamic>.from(item['settings'] as Map),
      delayFields,
    );
    return item;
  }
  return _sanitizeFinalmaskDelayFields(item, delayFields);
}

/// Нормализует `finalmask` (tcp fragment и задержки udp udphop/turn).
Map<String, dynamic>? sanitizeDialerFinalmask(Object? raw) {
  if (raw is! Map) return null;
  final out = <String, dynamic>{};

  for (final key in const ['tcp', 'udp']) {
    final section = raw[key];
    if (section == null) continue;
    final sanitizer =
        key == 'tcp' ? _sanitizeFinalmaskTcpItem : _sanitizeFinalmaskUdpItem;
    if (section is Map) {
      final clean = sanitizer(section);
      if (clean != null) out[key] = clean;
    } else if (section is List) {
      final items = <Map<String, dynamic>>[];
      for (final entry in section) {
        if (entry is! Map) continue;
        final clean = sanitizer(entry);
        if (clean != null) items.add(clean);
      }
      if (items.isNotEmpty) out[key] = items;
    }
  }

  for (final key in const ['quicParams', 'quic_params']) {
    if (raw[key] is Map) {
      out[key] = Map<String, dynamic>.from(raw[key] as Map);
    }
  }

  return out.isEmpty ? null : out;
}

/// Санитизирует `fragment`, `tcp_fragment` и `finalmask` на outbound-словаре.
void sanitizeDialerFragmentOptions(
  Map<String, dynamic> node, {
  String? outboundType,
}) {
  final ty = (outboundType ?? node['type'] ?? '').toString().trim().toLowerCase();
  if (node.containsKey('fragment')) {
    final rawFrag = node['fragment'];
    if (!(ty == 'openvpn-client' && rawFrag is num)) {
      final norm = sanitizeDialerFragment(rawFrag);
      if (norm == null) {
        node.remove('fragment');
      } else {
        node['fragment'] = norm;
      }
    }
  }
  if (node.containsKey('tcp_fragment')) {
    final norm = sanitizeDialerFragment(node['tcp_fragment']);
    if (norm == null) {
      node.remove('tcp_fragment');
    } else {
      node['tcp_fragment'] = norm;
    }
  }
  if (node.containsKey('finalmask')) {
    final norm = sanitizeDialerFinalmask(node['finalmask']);
    if (norm == null) {
      node.remove('finalmask');
    } else {
      node['finalmask'] = norm;
    }
  }
}

int? _parseXhttpIntPart(Object? val) {
  if (val == null) return null;
  if (val is int) return val;
  if (val is num) return val.isFinite ? val.round() : null;
  if (val is String) {
    final s = val.trim();
    if (s.isEmpty) return null;
    final asInt = int.tryParse(s);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(s);
    if (asDouble != null && asDouble.isFinite) return asDouble.round();
  }
  return null;
}

String? _formatXhttpRange(Object? val) {
  if (val == null) return null;
  if (val is num) {
    if (!val.isFinite) return null;
    final n = val.round();
    return n > 0 ? n.toString() : null;
  }
  if (val is String) {
    final s = val.trim();
    if (s.isEmpty) return null;
    final dashIdx = s.indexOf('-', 1);
    if (dashIdx > 0 && !s.substring(0, dashIdx).toLowerCase().endsWith('e')) {
      final a = _parseXhttpIntPart(s.substring(0, dashIdx));
      final b = _parseXhttpIntPart(s.substring(dashIdx + 1));
      if (a != null && b != null) {
        var lo = a < b ? a : b;
        final hi = a < b ? b : a;
        if (lo <= 0 && hi <= 0) return null;
        if (lo < 0) lo = 0;
        return lo == hi ? '$lo' : '$lo-$hi';
      }
      return null;
    }
    final single = _parseXhttpIntPart(s);
    if (single == null || single <= 0) return null;
    return single.toString();
  }
  if (val is List && val.length == 2) {
    final a = _parseXhttpIntPart(val[0]);
    final b = _parseXhttpIntPart(val[1]);
    if (a != null && b != null) {
      var lo = a < b ? a : b;
      final hi = a < b ? b : a;
      if (lo <= 0 && hi <= 0) return null;
      if (lo < 0) lo = 0;
      return lo == hi ? '$lo' : '$lo-$hi';
    }
  }
  if (val is Map && (val.containsKey('from') || val.containsKey('to'))) {
    final from = _parseXhttpIntPart(val['from']) ?? 0;
    final to = _parseXhttpIntPart(val['to']) ?? from;
    var lo = from < to ? from : to;
    final hi = from < to ? to : from;
    if (lo <= 0 && hi <= 0) return null;
    if (lo < 0) lo = 0;
    return lo == hi ? '$lo' : '$lo-$hi';
  }
  return null;
}

/// Приводит параметры XHTTP-транспорта к строгому каноническому формату ядpa
/// (snake_case, правильные типы, отсечение неизвестных camelCase полей Xray).
Map<String, dynamic> normalizeXhttpTransport(Map<String, dynamic> rawInput) {
  final raw = Map<String, dynamic>.from(rawInput);
  while (raw['extra'] != null) {
    final extraVal = raw.remove('extra');
    if (extraVal is Map) {
      for (final entry in extraVal.entries) {
        raw.putIfAbsent(entry.key.toString(), () => entry.value);
      }
    } else if (extraVal is String && extraVal.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(extraVal);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            raw.putIfAbsent(entry.key.toString(), () => entry.value);
          }
        }
      } catch (_) {}
    } else {
      break;
    }
  }

  final out = <String, dynamic>{'type': 'xhttp'};

  void setStr(String targetKey, List<String> sourceKeys, {Set<String>? allowed}) {
    for (final k in sourceKeys) {
      if (raw.containsKey(k) && raw[k] != null) {
        final v = raw[k];
        if (v is Map || v is List) continue;
        final val = v.toString().trim();
        if (val.isNotEmpty) {
          if (allowed != null && !allowed.contains(val)) continue;
          out[targetKey] = val;
          return;
        }
      }
    }
  }

  void setRange(String targetKey, List<String> sourceKeys) {
    for (final k in sourceKeys) {
      if (raw.containsKey(k) && raw[k] != null) {
        final formatted = _formatXhttpRange(raw[k]);
        if (formatted != null && formatted.isNotEmpty) {
          out[targetKey] = formatted;
          return;
        }
      }
    }
  }

  void setBool(String targetKey, List<String> sourceKeys) {
    for (final k in sourceKeys) {
      if (raw.containsKey(k) && raw[k] != null) {
        final val = raw[k];
        if (val is bool) {
          out[targetKey] = val;
          return;
        }
        if (val is String) {
          out[targetKey] = val == 'true' || val == '1';
          return;
        }
        if (val is num) {
          out[targetKey] = val == 1;
          return;
        }
      }
    }
  }

  void setInt(String targetKey, List<String> sourceKeys) {
    for (final k in sourceKeys) {
      if (raw.containsKey(k) && raw[k] != null) {
        final parsed = _parseXhttpIntPart(raw[k]);
        if (parsed != null && parsed > 0) {
          out[targetKey] = parsed;
          return;
        }
      }
    }
  }

  setStr('host', ['host']);
  setStr('path', ['path']);
  setStr(
    'mode',
    ['mode'],
    allowed: const {'auto', 'packet-up', 'stream-up', 'stream-one'},
  );
  setStr(
    'session_placement',
    ['session_placement', 'sessionPlacement', 'sessionIDPlacement', 'sessionIdPlacement', 'session_id_placement'],
    allowed: const {'path', 'query', 'header', 'cookie'},
  );
  setStr('session_key', ['session_key', 'sessionKey', 'sessionIDKey', 'sessionIdKey', 'session_id_key']);
  setStr(
    'seq_placement',
    ['seq_placement', 'seqPlacement'],
    allowed: const {'path', 'query', 'header', 'cookie'},
  );
  setStr('seq_key', ['seq_key', 'seqKey']);
  setStr('session_table', ['session_table', 'sessionTable', 'sessionIDTable', 'sessionIdTable', 'session_id_table']);
  setRange('session_length', ['session_length', 'sessionLength', 'sessionIDLength', 'sessionIdLength', 'session_id_length']);
  setStr(
    'uplink_data_placement',
    ['uplink_data_placement', 'uplinkDataPlacement'],
    allowed: const {'body', 'auto', 'header', 'cookie'},
  );
  setStr('uplink_data_key', ['uplink_data_key', 'uplinkDataKey']);
  setRange('uplink_chunk_size', ['uplink_chunk_size', 'uplinkChunkSize']);
  setStr('uplink_http_method', ['uplink_http_method', 'uplinkHttpMethod', 'uplinkHTTPMethod']);
  setRange('x_padding_bytes', ['x_padding_bytes', 'xPaddingBytes', 'xpaddingbytes']);
  setStr('x_padding_key', ['x_padding_key', 'xPaddingKey']);
  setStr('x_padding_header', ['x_padding_header', 'xPaddingHeader']);
  setStr(
    'x_padding_placement',
    ['x_padding_placement', 'xPaddingPlacement'],
    allowed: const {'cookie', 'header', 'query', 'queryInHeader'},
  );
  setStr(
    'x_padding_method',
    ['x_padding_method', 'xPaddingMethod'],
    allowed: const {'repeat-x', 'tokenish'},
  );
  setRange('sc_max_each_post_bytes', ['sc_max_each_post_bytes', 'scMaxEachPostBytes']);
  setRange('sc_min_posts_interval_ms', ['sc_min_posts_interval_ms', 'scMinPostsIntervalMs']);
  setRange('sc_stream_up_server_secs', ['sc_stream_up_server_secs', 'scStreamUpServerSecs']);

  setBool('no_grpc_header', ['no_grpc_header', 'noGRPCHeader']);
  setBool('x_padding_obfs_mode', ['x_padding_obfs_mode', 'xPaddingObfsMode']);
  setBool('no_sse_header', ['no_sse_header', 'noSSEHeader']);

  setInt('sc_max_concurrent_posts', ['sc_max_concurrent_posts', 'scMaxConcurrentPosts']);
  setInt('server_max_header_bytes', ['server_max_header_bytes', 'serverMaxHeaderBytes']);
  setInt('sc_max_buffered_posts', ['sc_max_buffered_posts', 'scMaxBufferedPosts']);

  final uplinkPlacement = out['uplink_data_placement']?.toString() ?? '';
  if (uplinkPlacement == 'header' || uplinkPlacement == 'cookie') {
    final currentMode = out['mode']?.toString() ?? '';
    if (currentMode.isEmpty || currentMode == 'auto') {
      out['mode'] = 'packet-up';
    } else if (currentMode != 'packet-up') {
      out.remove('uplink_data_placement');
      out.remove('uplink_data_key');
    }
  }

  if (raw['headers'] is Map) {
    out['headers'] = Map<String, dynamic>.from(raw['headers'] as Map);
  }

  if (raw['xmux'] is Map) {
    final rawMux = raw['xmux'] as Map;
    final muxOut = <String, dynamic>{};
    for (final entry in rawMux.entries) {
      final k = entry.key.toString();
      final v = entry.value;
      switch (k) {
        case 'max_concurrency':
        case 'maxConcurrency':
          final r = _formatXhttpRange(v);
          if (r != null) {
            muxOut['max_concurrency'] = r;
          }
          break;
        case 'max_connections':
        case 'maxConnections':
          final r = _formatXhttpRange(v);
          if (r != null) {
            muxOut['max_connections'] = int.tryParse(r) ?? r;
          }
          break;
        case 'c_max_reuse_times':
        case 'cMaxReuseTimes':
          final r = _formatXhttpRange(v);
          if (r != null) muxOut['c_max_reuse_times'] = r;
          break;
        case 'h_max_request_times':
        case 'hMaxRequestTimes':
          final r = _formatXhttpRange(v);
          if (r != null) muxOut['h_max_request_times'] = r;
          break;
        case 'h_max_reusable_secs':
        case 'hMaxReusableSecs':
        case 'maxReusableSecs':
          final r = _formatXhttpRange(v);
          if (r != null) muxOut['h_max_reusable_secs'] = r;
          break;
        case 'h_keep_alive_period':
        case 'hKeepAlivePeriod':
          final n = _parseXhttpIntPart(v);
          if (n != null && n > 0) muxOut['h_keep_alive_period'] = n;
          break;
      }
    }
    if (muxOut.containsKey('max_concurrency') && muxOut.containsKey('max_connections')) {
      muxOut.remove('max_connections');
    }
    if (muxOut.isNotEmpty) {
      out['xmux'] = muxOut;
    }
  }

  if (out.containsKey('session_table')) {
    final tbl = out['session_table'].toString().trim();
    if (tbl.isEmpty || tbl == '0') {
      out.remove('session_table');
    }
  }

  if (out.containsKey('session_table') && !out.containsKey('session_length')) {
    out['session_length'] = '8-14';
  } else if (out.containsKey('session_length') && !out.containsKey('session_table')) {
    out['session_table'] = 'hex';
  }

  if (out.containsKey('session_length')) {
    final tbl = (out['session_table'] ?? 'hex').toString();
    final int radix = switch (tbl) {
      'ALPHABET' || 'alphabet' => 26,
      'Alphabet' => 52,
      'BASE36' || 'base36' => 36,
      'Base62' => 62,
      'HEX' || 'hex' => 16,
      'number' => 10,
      _ => tbl.runes.length,
    };
    final effectiveRadix = radix < 2 ? 16 : radix;
    if (radix < 2) {
      out['session_table'] = 'hex';
    }
    final rawLen = out['session_length'].toString();
    final parts = rawLen.split('-');
    var lo = int.tryParse(parts.first.trim()) ?? 8;
    var hi = parts.length > 1 ? (int.tryParse(parts[1].trim()) ?? lo) : lo;
    if (lo <= 0) lo = 1;
    if (hi < lo) hi = lo;
    int calcSpace(int l, int h) {
      var space = 0;
      for (var n = l; n <= h && n <= l + 64; n++) {
        var p = 1;
        for (var i = 0; i < n && p < (1 << 24); i++) {
          p *= effectiveRadix;
        }
        space += p;
        if (space >= (1 << 24)) break;
      }
      return space;
    }
    while (calcSpace(lo, hi) < (1 << 24) && hi < 32) {
      hi++;
    }
    out['session_length'] = lo == hi ? '$lo' : '$lo-$hi';
  }

  return out;
}

/// Нормализует CPS-цепочку AmneziaWG (`i1`..`i5` / `j1`..`j3`):
/// декодирует URL-кодирование `%3C`..`%3E` / `%20` / `%2B` и `+` внутри тегов,
/// приводит теги (`b`, `c`, `t`, `r`, `rc`, `rd`, `d`, `ds`, `dz`) и префикс `0X`
/// к нижнему регистру, оборачивает голый hex `0x...` в `<b 0x...>` и отбрасывает `"0"`.
String normalizeAwgCpsChain(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '0') return '';
  var s = trimmed;
  if (!s.contains('<') &&
      (s.contains('%3c') || s.contains('%3C'))) {
    try {
      s = Uri.decodeComponent(s.replaceAll('+', ' ')).trim();
    } catch (_) {}
  }
  if (!s.contains('<')) {
    if ((s.startsWith('0x') || s.startsWith('0X')) &&
        s.length > 2 &&
        s.length.isEven &&
        RegExp(r'^0[xX][0-9a-fA-F]+$').hasMatch(s)) {
      return '<b 0x${s.substring(2)}>';
    }
    return s;
  }

  const lowerTags = {'b', 'c', 't', 'r', 'rc', 'rd', 'd', 'ds', 'dz'};
  final out = StringBuffer();
  var rest = s;
  while (true) {
    final start = rest.indexOf('<');
    if (start < 0) {
      out.write(rest);
      break;
    }
    out.write(rest.substring(0, start));
    final endRel = rest.indexOf('>', start);
    if (endRel < 0) {
      out.write(rest.substring(start));
      break;
    }
    var body = rest.substring(start + 1, endRel);
    if (body.contains('%')) {
      body = body
          .replaceAll('%20', ' ')
          .replaceAll('%2b', '+')
          .replaceAll('%2B', '+');
    }
    final tokens = body
        .split(RegExp(r'[\s+]+'))
        .where((t) => t.isNotEmpty)
        .toList(growable: false);
    if (tokens.isEmpty) {
      out.write('<>');
    } else {
      final rawKey = tokens.first;
      final keyLower = rawKey.toLowerCase();
      final keyOut = lowerTags.contains(keyLower) ? keyLower : rawKey;
      out.write('<');
      out.write(keyOut);
      if (tokens.length > 1) {
        out.write(' ');
        final arg = tokens[1];
        if (keyOut == 'b' && arg.startsWith('0X')) {
          out.write('0x${arg.substring(2)}');
        } else {
          out.write(arg);
        }
        for (var i = 2; i < tokens.length; i++) {
          out.write(' ');
          out.write(tokens[i]);
        }
      }
      out.write('>');
    }
    rest = rest.substring(endRel + 1);
  }
  return out.toString();
}

/// Приводит `reserved` Cloudflare WARP / WireGuard к строгому списку `[b0, b1, b2]`
/// (который требует `peers[].reserved` в валидаторе `tachyon-core`), поддерживая Base64 и CSV.
List<int>? normalizeWgReserved(Object? raw) {
  if (raw == null) return null;
  if (raw is List) {
    final ints = <int>[];
    for (final item in raw) {
      final v = item is num ? item.toInt() : int.tryParse(item.toString().trim());
      if (v == null || v < 0 || v > 255) return null;
      ints.add(v);
    }
    return ints.length == 3 ? ints : null;
  }
  final s = raw.toString().trim();
  if (s.isEmpty) return null;
  final clean = s.replaceAll('[', '').replaceAll(']', '');
  if (clean.contains(',')) {
    final parts = clean.split(',').map((e) => int.tryParse(e.trim())).toList();
    if (parts.length == 3 && parts.every((n) => n != null && n >= 0 && n <= 255)) {
      return parts.cast<int>();
    }
    return null;
  }
  var b64 = s.replaceAll('-', '+').replaceAll('_', '/');
  final mod = b64.length % 4;
  if (mod == 1) return null;
  if (mod > 1) b64 = b64.padRight(b64.length + (4 - mod), '=');
  try {
    final decoded = base64.decode(b64);
    if (decoded.length == 3) {
      return List<int>.from(decoded);
    }
  } catch (_) {}
  return null;
}

/// Приводит транзитный WireGuard/AmneziaWG узел из `chain_outbounds` к каноническому endpoint.
Map<String, dynamic> _wireguardHopToEndpoint(
  Map<String, dynamic> rawHop, {
  String? tag,
}) {
  final hop = Map<String, dynamic>.from(rawHop);
  final resolvedTag = tag ?? (hop['tag']?.toString() ?? 'hop-wg');
  final server = (hop['server'] ?? '').toString().trim();
  final port = hop['server_port'] is num
      ? (hop['server_port'] as num).toInt()
      : (int.tryParse(hop['server_port']?.toString() ?? '') ?? 51820);
  if (hop['peers'] is List && (hop['peers'] as List).isNotEmpty) {
    hop['tag'] = resolvedTag;
    if (hop['address'] == null && hop['local_address'] != null) {
      hop['address'] = hop.remove('local_address');
    } else {
      hop.remove('local_address');
    }
    final peers = (hop['peers'] as List)
        .whereType<Map>()
        .map((p) {
          final pm = Map<String, dynamic>.from(p);
          final res = normalizeWgReserved(pm['reserved']);
          if (res != null) {
            pm['reserved'] = res;
          } else {
            pm.remove('reserved');
          }
          return pm;
        })
        .toList();
    if (peers.isNotEmpty) hop['peers'] = peers;
    hop
      ..remove('server')
      ..remove('server_port')
      ..remove('peer_public_key')
      ..remove('pre_shared_key')
      ..remove('security')
      ..remove('transport');
    return hop;
  }

  final extra = Map<String, dynamic>.from(hop)
    ..remove('type')
    ..remove('tag')
    ..remove('server')
    ..remove('server_port');
  final prof = Profile(
    id: 'hop-$resolvedTag',
    name: resolvedTag,
    type: 'wireguard',
    server: server,
    port: port,
    password: (hop['private_key'] ?? hop['password'] ?? '').toString(),
    publicKey: (hop['peer_public_key'] ?? hop['public_key'] ?? '').toString(),
    extra: extra,
  );
  final ep = prof.toWireGuardEndpoint(tag: resolvedTag);
  if (hop['detour'] != null && hop['detour'].toString().isNotEmpty) {
    ep['detour'] = hop['detour'];
  }
  return ep;
}
