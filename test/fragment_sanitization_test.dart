import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/models/runtime_config.dart';

Profile _makeVless(
  String id, {
  Map<String, dynamic> extra = const {},
}) {
  return Profile(
    id: id,
    name: 'Node $id',
    type: 'vless',
    server: 'example.com',
    port: 443,
    uuid: '6259d517-551f-4902-ae1c-86073deb2a25',
    sni: 'example.com',
    extra: extra,
  );
}

void main() {
  test('sanitizeDialerFragment swaps inverted ranges and drops invalid fields', () {
    final cleaned = sanitizeDialerFragment({
      'enabled': true,
      'packets': '3-1',
      'lengths': '256-16',
      'delays': '20-5',
      'max_split': '8-2',
      'unknown_key': 'drop-me',
    });
    expect(cleaned, {
      'enabled': true,
      'packets': '1-3',
      'lengths': '16-256',
      'delays': '5-20',
      'max_split': '2-8',
    });

    final fromArrAndObj = sanitizeDialerFragment({
      'packets': 'TLSHello',
      'length': [256, 16],
      'delay': '100ms-10ms',
      'maxSplit': {'from': 6, 'to': 2},
    });
    expect(fromArrAndObj, {
      'packets': 'tlshello',
      'lengths': '16-256',
      'delays': '10ms-100ms',
      'max_split': '2-6',
    });

    final fromObjLen = sanitizeDialerFragment({
      'lengths': {'from': 256, 'to': 16},
      'delays': '-5',
    });
    expect(fromObjLen, {
      'lengths': '16-256',
    });

    expect(
      sanitizeDialerFragment({
        'lengths': '0',
        'delays': '',
        'packets': '-5',
      }),
      isNull,
    );
    expect(sanitizeDialerFragment(true), isTrue);

    expect(
      sanitizeDialerFragment({
        'packets': 'tls_hello',
        'lengths': '10-20',
        'delays': '1m-500ms',
        'max_split': 0,
      }),
      {
        'packets': 'tlshello',
        'lengths': '10-20',
        'delays': '500ms-60000',
      },
    );
    expect(sanitizeDialerFragment({'max_split': '0'}), isNull);
    expect(sanitizeDialerFragment({'max_split': '0-0'}), isNull);
    expect(sanitizeDialerFragment({'maxSplit': 0}), isNull);
    expect(sanitizeDialerFragment({'max_split': '0-4'}), {'max_split': '1-4'});
    expect(sanitizeDialerFragment({'max_split': 4}), {'max_split': 4});
  });

  test('Profile.fromJson fixes persisted inverted fragment ranges', () {
    final profile = Profile.fromJson({
      'id': 'p1',
      'name': 'Saved',
      'type': 'vless',
      'server': 'example.com',
      'port': 443,
      'uuid': '6259d517-551f-4902-ae1c-86073deb2a25',
      'extra': {
        'security': 'tls',
        'fragment': {
          'packets': 'tlshello',
          'lengths': '256-16',
          'delays': '20-5',
        },
        'tcp_fragment': {
          'lengths': [128, 32],
          'interval': '50ms-10ms',
        },
      },
    });

    expect(profile.extra['fragment'], {
      'packets': 'tlshello',
      'lengths': '16-256',
      'delays': '5-20',
    });
    expect(profile.extra['tcp_fragment'], {
      'lengths': '32-128',
      'delays': '10ms-50ms',
    });
  });

  test('normalizeOutboundNode sanitizes chain hops and finalmask entries', () {
    final node = normalizeOutboundNode({
      'type': 'vless',
      'tag': 'hop-1',
      'server': 'hop.example.com',
      'server_port': 443,
      'fragment': {'lengths': '256-16', 'delays': '15-5'},
      'finalmask': {
        'tcp': [
          {
            'type': 'fragment',
            'settings': {'lengths': '300-50', 'delays': '20ms-5ms'},
          },
        ],
        'udp': [
          {
            'type': 'udphop',
            'settings': {'ports': '20000-30000', 'interval': '30-15'},
          },
        ],
      },
    });

    expect(node['fragment'], {'lengths': '16-256', 'delays': '5-15'});
    expect(node['finalmask'], {
      'tcp': [
        {
          'type': 'fragment',
          'settings': {'lengths': '50-300', 'delays': '5ms-20ms'},
        },
      ],
      'udp': [
        {
          'type': 'udphop',
          'settings': {'ports': '20000-30000', 'interval': '15-30'},
        },
      ],
    });
  });

  test('openvpn-client preserves numeric fragment field', () {
    final profile = Profile.fromJson({
      'id': 'ovpn1',
      'name': 'OVPN',
      'type': 'openvpn-client',
      'server': 'ovpn.example.com',
      'port': 1194,
      'extra': {'fragment': 1300},
    });

    expect(profile.extra['fragment'], 1300);
    final node = normalizeOutboundNode({
      'type': 'openvpn-client',
      'tag': 'ovpn',
      'fragment': 1300,
    });
    expect(node['fragment'], 1300);
  });

  test('RuntimeConfig.encode sanitizes inverted fragment across 16+ outbounds', () {
    final profiles = List<Profile>.generate(
      17,
      (i) => _makeVless(
        'n$i',
        extra: {
          'security': 'tls',
          if (i == 15)
            'fragment': {
              'packets': 'tlshello',
              'lengths': '256-16',
              'delays': '20-5',
            },
        },
      ),
    );
    final autoProfile = const Profile(
      id: 'auto',
      name: 'Auto',
      type: 'urltest',
      server: '',
      port: 0,
    );
    final config = RuntimeConfig(
      profile: autoProfile,
      extraProfiles: profiles,
      routingMode: RoutingMode.global,
      dns: const DnsSettings(),
      ruleSets: const [],
    );

    final decoded = jsonDecode(config.encode()) as Map<String, dynamic>;
    final outbounds = (decoded['outbounds'] as List).cast<Map<String, dynamic>>();
    expect(outbounds.length, greaterThan(16));
    final fragNodes = outbounds.where((o) => o.containsKey('fragment')).toList();
    expect(fragNodes, hasLength(1));
    expect(fragNodes.single['fragment'], {
      'packets': 'tlshello',
      'lengths': '16-256',
      'delays': '5-20',
    });
  });
}
