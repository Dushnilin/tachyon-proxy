import 'dart:convert';
import 'dart:io';

import '../models/runtime_config.dart';

/// Чистый генератор пользовательского WARP-профиля (AmneziaWG или MASQUE)
/// через локальный Clash API ядра `/tachyon/warp/register` (без скрытых подписок).
class WarpProvisioner {
  WarpProvisioner._();

  static Future<Profile> registerViaCoreApi({
    required bool useMasque,
    String clashBaseUrl = 'http://127.0.0.1:19090',
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final req = await client
          .postUrl(Uri.parse('$clashBaseUrl/tachyon/warp/register'))
          .timeout(const Duration(seconds: 12));
      req.headers.set('Content-Type', 'application/json');
      req.write(jsonEncode({
        'mode': useMasque ? 'masque' : 'amneziawg',
      }));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('WARP register HTTP ${resp.statusCode}: $body');
      }
      final doc = jsonDecode(body);
      if (doc is! Map<String, dynamic>) {
        throw const FormatException('Invalid WARP response');
      }
      return profileFromWarpResponse(doc, useMasque: useMasque);
    } finally {
      client.close(force: true);
    }
  }

  static Profile profileFromWarpResponse(
    Map<String, dynamic> doc, {
    required bool useMasque,
  }) {
    final id = 'warp_${DateTime.now().millisecondsSinceEpoch}';
    if (useMasque) {
      final m = doc['masque_outbound'];
      if (m is Map<String, dynamic>) {
        final srv = (m['server'] ?? 'engage.cloudflareclient.com').toString();
        final port = (m['server_port'] as num?)?.toInt() ?? 443;
        return Profile(
          id: id,
          name: 'Cloudflare WARP (MASQUE)',
          type: 'masque',
          server: srv,
          port: port,
          extra: Map<String, dynamic>.from(m),
        );
      }
    }

    final acc = doc['account'] is Map<String, dynamic>
        ? doc['account'] as Map<String, dynamic>
        : doc;
    final priv = (acc['private_key'] ?? '').toString();
    final pub = (acc['peer_public_key'] ??
            acc['public_key'] ??
            'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=')
        .toString();
    final ep = (acc['endpoint'] ?? '162.159.193.1:2408').toString();
    final epParts = ep.split(':');
    final host = epParts.isNotEmpty ? epParts.first : '162.159.193.1';
    final port = epParts.length > 1 ? (int.tryParse(epParts.last) ?? 2408) : 2408;
    final inet4 = (acc['inet4'] ?? acc['address'] ?? '172.16.0.2/32').toString();
    final reserved = acc['reserved'];

    return Profile(
      id: id,
      name: 'Cloudflare WARP (AmneziaWG)',
      type: 'wireguard',
      server: host,
      port: port,
      extra: <String, dynamic>{
        'private_key': priv,
        'public_key': pub,
        'local_address': [inet4],
        if (reserved != null) 'reserved': reserved,
        'mtu': 1280,
        'amnezia': <String, dynamic>{
          'jc': 4,
          'jmin': 40,
          'jmax': 70,
          's1': 0,
          's2': 0,
          'h1': 1,
          'h2': 2,
          'h3': 3,
          'h4': 4,
        },
      },
    );
  }
}
