/// Сервис маскирования приватных данных для Privacy Mode и Support Bundle.
class PrivacyMask {
  PrivacyMask._();

  static const Set<String> _publicTestHosts = {
    'gstatic.com',
    'www.gstatic.com',
    'connectivitycheck.gstatic.com',
    'clients3.google.com',
    'cp.cloudflare.com',
    'cloudflare.com',
    'www.youtube.com',
    'youtube.com',
    'redirector.googlevideo.com',
    'discord.com',
    'core.telegram.org',
    'chatgpt.com',
    'ya.ru',
    '1.1.1.1',
    '1.0.0.1',
    '8.8.8.8',
    '8.8.4.4',
    '77.88.8.8',
    '77.88.8.1',
    '9.9.9.9',
    '94.140.14.14',
    'speed.cloudflare.com',
    'proof.ovh.net',
    'speedtest.selectel.ru',
    'cachefly.cachefly.net',
  };

  static const List<String> _publicTestUrls = [
    'gstatic.com/generate_204',
    'cp.cloudflare.com/generate_204',
    'youtube.com/generate_204',
    'clients3.google.com/generate_204',
  ];

  static bool isPublicTestTarget(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return false;
    final noScheme = trimmed.replaceFirst(RegExp(r'^https?://'), '');
    final noQuery = noScheme.split('?').first;
    for (final u in _publicTestUrls) {
      if (noQuery == u || noQuery.endsWith(u)) return true;
    }
    final hostPort = noQuery.split('/').first;
    final host = _stripPort(hostPort);
    return _publicTestHosts.contains(host);
  }

  static String _stripPort(String hostPort) {
    if (hostPort.startsWith('[')) {
      final end = hostPort.indexOf(']');
      if (end > 1) return hostPort.substring(1, end);
    }
    if (':'.allMatches(hostPort).length == 1) {
      return hostPort.split(':').first;
    }
    return hostPort;
  }

  static String maskToken(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    if (s.length <= 4) return '****';
    return '${s.substring(0, 2)}***${s.substring(s.length - 2)}';
  }

  static String maskIp(String ip) {
    final s = ip.trim();
    if (s.isEmpty || isPublicTestTarget(s)) return s;
    final v4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(:\d+)?$').firstMatch(s);
    if (v4 != null) {
      final port = v4.group(5) ?? '';
      return '${v4.group(1)}.***.***.${v4.group(4)}$port';
    }
    if (s.contains(':')) {
      final first = s.split(':').first;
      return '$first:****:****';
    }
    return maskServer(s);
  }

  static String maskServer(String hostOrIp) {
    final s = hostOrIp.trim();
    if (s.isEmpty || isPublicTestTarget(s)) return s;
    final bare = _stripPort(s);
    if (RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(bare) || bare.contains(':')) {
      return maskIp(s);
    }
    final parts = bare.split('.');
    if (parts.length >= 2) {
      final first = parts.first;
      final prefix = first.length <= 2 ? first : first.substring(0, 2);
      return '$prefix***.${parts.last}';
    }
    return maskToken(s);
  }

  static String maskUrl(String url) {
    final s = url.trim();
    if (s.isEmpty || isPublicTestTarget(s)) return s;
    final idx = s.indexOf('://');
    if (idx > 0) {
      final scheme = s.substring(0, idx);
      final rest = s.substring(idx + 3);
      final authority = rest.split(RegExp(r'[/?#]')).first;
      final atIdx = authority.lastIndexOf('@');
      final hostPart = atIdx >= 0 ? authority.substring(atIdx + 1) : authority;
      final maskedHost = maskServer(hostPart);
      return atIdx >= 0 ? '$scheme://***@$maskedHost/***' : '$scheme://$maskedHost/***';
    }
    return maskServer(s);
  }

  static String maskSsid(String ssid) {
    final s = ssid.trim();
    if (s.isEmpty) return '';
    return maskToken(s);
  }

  static String redactLogLine(String line) {
    var out = line;
    out = out.replaceAllMapped(
      RegExp(r'(vless|vmess|trojan|ss|hy2|hysteria2|tuic|tdns)://\S+', caseSensitive: false),
      (m) => maskUrl(m.group(0)!),
    );
    out = out.replaceAllMapped(
      RegExp(r'\b(uuid|password|secret|token|psk|private_key|public_key|key)=([^\s&]+)',
          caseSensitive: false),
      (m) => '${m.group(1)}=${maskToken(m.group(2)!)}',
    );
    out = out.replaceAllMapped(
      RegExp(r'\b(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})(:\d+)?\b'),
      (m) {
        final full = m.group(0)!;
        final ipOnly = m.group(1)!;
        if (isPublicTestTarget(ipOnly)) return full;
        return maskIp(full);
      },
    );
    return out;
  }

  static const Set<String> _sensitiveKeys = {
    'uuid',
    'password',
    'secret',
    'privatekey',
    'private_key',
    'publickey',
    'public_key',
    'shortid',
    'short_id',
    'psk',
    'token',
    'hwid',
    'customhwid',
    'url',
    'rawuri',
    'server',
    'trustedwifissids',
  };

  static Object? redactJsonValue(Object? val) {
    if (val is Map) {
      return val.map((k, v) {
        final key = k.toString();
        if (_sensitiveKeys.contains(key.toLowerCase())) {
          if (v is String && v.isNotEmpty && !isPublicTestTarget(v)) {
            return MapEntry(
              key,
              v.contains('://') ? maskUrl(v) : maskToken(v),
            );
          }
          if (v is List) {
            return MapEntry(
              key,
              v.map((e) => e is String ? maskToken(e) : e).toList(),
            );
          }
        }
        return MapEntry(key, redactJsonValue(v));
      });
    }
    if (val is List) {
      return val.map(redactJsonValue).toList();
    }
    if (val is String) {
      return redactLogLine(val);
    }
    return val;
  }
}
