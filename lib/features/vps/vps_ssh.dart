import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

enum VpsAction {
  status('status'),
  install('install'),
  subscriptions('subscriptions'),
  restart('restart'),
  rotate('rotate-subscription');

  const VpsAction(this.argument);
  final String argument;
}

enum VpsStatus { ready, healthy, unhealthy, subscriptions }

enum VpsSubscriptionRole { primary, backup }

bool _validPublicPort(int port) =>
    port <= 65535 &&
    (port == 443 || port >= 1024) &&
    !const {8448, 8459, 27710, 19443}.contains(port);

int _publicPortFromReply(String? text) {
  if (text == null) return 443;
  final port = int.tryParse(text);
  if (port == null || '$port' != text || !_validPublicPort(port)) {
    throw const VpsFailure('remote');
  }
  return port;
}

bool _validSubscriptionUrl(String url, String address, int port) {
  final authority = port == 443 ? address : '$address:$port';
  final pattern = RegExp(
    '^https://${RegExp.escape(authority)}/sub/[0-9a-f]{48}\$',
  );
  return pattern.stringMatch(url) == url;
}

class VpsResult {
  const VpsResult(
    this.status, {
    required this.sshIdentity,
    required this.publicPort,
    this.primary,
    this.backup,
    this.previous,
  });

  factory VpsResult.fromReply(
    Map<String, String> reply,
    String address,
    String fingerprint,
  ) {
    final status = VpsStatus.values
        .where((status) => status.name == reply['STATUS'])
        .firstOrNull;
    if (status == null) throw const VpsFailure('remote');
    final port = _publicPortFromReply(reply['PORT']);
    for (final key in ['PRIMARY', 'BACKUP', 'PREVIOUS']) {
      final link = reply[key];
      if (link != null && !_validSubscriptionUrl(link, address, port)) {
        throw const VpsFailure('remote');
      }
    }
    if (status == VpsStatus.subscriptions &&
        (reply['PRIMARY'] == null || reply['BACKUP'] == null)) {
      throw const VpsFailure('remote');
    }
    return VpsResult(
      status,
      sshIdentity: '$address@$fingerprint',
      publicPort: port,
      primary: reply['PRIMARY'],
      backup: reply['BACKUP'],
      previous: reply['PREVIOUS'],
    );
  }

  final int publicPort;
  final VpsStatus status;
  final String sshIdentity;
  final String? primary;
  final String? backup;
  final String? previous;

  String binding(VpsSubscriptionRole role) => '$sshIdentity/${role.name}';
}

class VpsFailure implements Exception {
  const VpsFailure(this.code);

  static const _preflightReasons = {
    'privileges',
    'unsupported_platform',
    'unsupported_os',
    'missing_tools',
    'ip_not_assigned',
    'busy',
    'mismatched_ip',
    'existing_tachyon',
    'unmanaged',
    'existing_config',
    'tcp_ports_busy',
    'udp_ports_busy',
    'http_port_busy',
    'public_port_busy',
    'no_alternative_port',
  };

  factory VpsFailure.fromReply(String? phase, String? reason) => VpsFailure(
    phase == 'preflight' && _preflightReasons.contains(reason)
        ? reason!
        : phase ?? 'remote',
  );

  final String code;
}

class VpsHost {
  VpsHost(String address, String login, String port)
    : address = address.trim(),
      login = login.trim(),
      port = int.tryParse(port.trim()) ?? 0 {
    final ip = InternetAddress.tryParse(this.address);
    if (ip == null ||
        ip.type != InternetAddressType.IPv4 ||
        ip.address != this.address) {
      throw const VpsFailure('address');
    }
    if (!RegExp(r'^[a-zA-Z_][a-zA-Z0-9_.-]{0,63}$').hasMatch(this.login)) {
      throw const VpsFailure('login');
    }
    if (this.port < 1 || this.port > 65535) throw const VpsFailure('port');
  }

  final String address;
  final String login;
  final int port;
  String get endpoint => '$address:$port';

  bool get isPublicAddress {
    final [a, b, c, _] = address.split('.').map(int.parse).toList();
    return a > 0 &&
        a < 224 &&
        a != 10 &&
        a != 127 &&
        !(a == 100 && b >= 64 && b <= 127) &&
        !(a == 169 && b == 254) &&
        !(a == 172 && b >= 16 && b <= 31) &&
        !(a == 192 && b == 168) &&
        !(a == 192 && b == 0 && (c == 0 || c == 2)) &&
        !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
        !(a == 203 && b == 0 && c == 113);
  }
}

class VpsHostKeys {
  VpsHostKeys(String directory)
    : _file = File('$directory/vps-host-keys.json') {
    if (directory.isEmpty) throw const VpsFailure('storage');
  }

  final File _file;

  Future<Map<String, String>> read() async {
    if (!await _file.exists()) return {};
    try {
      return Map<String, String>.from(
        jsonDecode(await _file.readAsString()) as Map,
      );
    } on Object {
      throw const VpsFailure('storage');
    }
  }

  Future<void> save(
    String endpoint,
    String fingerprint, {
    String? replacing,
  }) async {
    final pins = await read();
    final existing = pins[endpoint];
    if (existing != replacing && existing != fingerprint) {
      throw const VpsFailure('keyChanged');
    }
    await _file.parent.create(recursive: true);
    final temporary = await _file.parent.createTemp('.vps-');
    try {
      final staged = File('${temporary.path}/host-keys.json');
      await staged.writeAsString(
        jsonEncode({...pins, endpoint: fingerprint}),
        flush: true,
      );
      await staged.rename(_file.path);
    } finally {
      await temporary.delete(recursive: true);
    }
  }
}

class VpsSsh {
  const VpsSsh(this.hostKeys);

  final VpsHostKeys hostKeys;

  Future<VpsResult> run({
    required VpsHost host,
    required String password,
    required VpsAction action,
    required Uint8List installer,
    required Future<bool> Function(String) confirmHostKey,
    required void Function(String) onStep,
    bool replaceChangedKey = false,
    int? publicPort,
  }) => _execute(
    host: host,
    password: password,
    action: action,
    installer: installer,
    confirmHostKey: confirmHostKey,
    onStep: onStep,
    replaceChangedKey: replaceChangedKey,
    publicPort: publicPort,
    parse: (reply, _, fingerprint) =>
        VpsResult.fromReply(reply, host.address, fingerprint),
  );

  Future<VpsAdminInfo> administer({
    required VpsHost host,
    required String password,
    required VpsAdminAction action,
    required String argument,
    required String installer,
    required String adminScript,
    required Future<bool> Function(String) confirmHostKey,
    required void Function(String) onStep,
  }) => _execute(
    host: host,
    password: password,
    action: VpsAction.subscriptions,
    installer: Uint8List.fromList(
      utf8.encode(action.script(installer, adminScript, argument)),
    ),
    confirmHostKey: confirmHostKey,
    onStep: onStep,
    parse: (reply, lines, _) => VpsAdminInfo.parse(
      action,
      host.address,
      lines,
      publicPort: _publicPortFromReply(reply['PORT']),
    ),
  );

  Future<T> _execute<T>({
    required VpsHost host,
    required String password,
    required VpsAction action,
    required Uint8List installer,
    required Future<bool> Function(String) confirmHostKey,
    required void Function(String) onStep,
    required T Function(Map<String, String>, List<String>, String) parse,
    bool replaceChangedKey = false,
    int? publicPort,
  }) async {
    if (publicPort != null && !_validPublicPort(publicPort)) {
      throw const VpsFailure('remote');
    }
    if (password.isEmpty) throw const VpsFailure('password');
    final expected = (await hostKeys.read())[host.endpoint];
    final socket = await SSHSocket.connect(
      host.address,
      host.port,
      timeout: const Duration(seconds: 10),
    );
    String? rejection;
    late String presentedFingerprint;
    final client = SSHClient(
      socket,
      username: host.login,
      onPasswordRequest: () => password,
      onVerifyHostKey: (_, bytes) async {
        final fingerprint = utf8.decode(bytes);
        presentedFingerprint = fingerprint;
        if (expected == fingerprint) return true;
        if (expected != null && !replaceChangedKey) {
          rejection = 'keyChanged';
          return false;
        }
        if (!await confirmHostKey(fingerprint)) {
          rejection = 'keyRejected';
          return false;
        }
        try {
          await hostKeys.save(host.endpoint, fingerprint, replacing: expected);
          return true;
        } on VpsFailure catch (failure) {
          rejection = failure.code;
          return false;
        } on FileSystemException {
          rejection = 'storage';
          return false;
        }
      },
    );
    unawaited(client.done.then<void>((_) {}, onError: (Object _) {}));
    try {
      await client.authenticated.timeout(const Duration(minutes: 2));
      final prefix = host.login == 'root' ? '' : 'sudo -n -- ';
      final privileges = await client
          .runWithResult('${prefix}id -u')
          .timeout(const Duration(seconds: 10));
      if (privileges.exitCode != 0 ||
          utf8.decode(privileges.stdout).trim() != '0') {
        throw const VpsFailure('privileges');
      }

      // Stdin belongs to the upload; package installers receive /dev/null.
      // The action, optional port and IPv4 are validated before interpolation.
      final portOption = publicPort == null ? '' : ' --public-port $publicPort';
      final command =
          '''
$prefix/bin/bash -c '
    set -eu
    umask 077
    script=\$(mktemp)
    cleanup() { rm -f -- "\$script"; }
    trap cleanup EXIT
    cat > "\$script"
    /usr/bin/timeout --kill-after=30s 600 /bin/bash "\$script" "\$@" </dev/null
  ' tachyon-vps --app-${action.argument}$portOption ${host.address}''';
      final session = await client
          .execute(command)
          .timeout(const Duration(seconds: 15));
      final reply = <String, String>{};
      final adminLines = <String>[];
      final output = session.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach((line) {
            if (line.startsWith('VPS_') &&
                line.length <= 1100 &&
                adminLines.length < 64) {
              adminLines.add(line);
            }
            if (!line.startsWith('TACHYON_VPS_') || line.length > 200) return;
            final separator = line.indexOf(' ');
            if (separator < 0) return;
            final key = line.substring(12, separator);
            final value = line.substring(separator + 1);
            if (key == 'STEP') {
              onStep(value);
            } else {
              reply[key] = value;
            }
          });
      final errors = session.stderr.drain<void>();
      session.stdin.add(installer);
      final upload = session.stdin.close();
      await Future.wait<void>([upload, output, errors, session.done]).timeout(
        action == VpsAction.install
            ? const Duration(minutes: 12)
            : const Duration(minutes: 3),
      );
      if (session.exitCode != 0) {
        throw VpsFailure.fromReply(reply['ERROR'], reply['REASON']);
      }
      return parse(reply, adminLines, presentedFingerprint);
    } on Object {
      if (rejection != null) throw VpsFailure(rejection!);
      rethrow;
    } finally {
      client.close();
    }
  }
}

enum VpsAdminAction {
  list,
  add,
  issue,
  revoke,
  restore,
  update;

  static final _guestName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,30}$');

  static bool validName(String value) => _guestName.stringMatch(value) == value;

  static List<String> roster(String value) {
    final names = value.split(',');
    if (names.length > 32 ||
        names.toSet().length != names.length ||
        !names.every(validName)) {
      throw const VpsFailure('guestNames');
    }
    return names;
  }

  String script(String installer, String admin, String argument) {
    switch (this) {
      case list || update:
        if (argument != 'none') throw const VpsFailure('guestNames');
      case add || issue || revoke:
        if (!validName(argument)) throw const VpsFailure('guestNames');
      case restore:
        roster(argument);
    }
    const marker = r'    if [[ -n $app_action ]]; then recover_rotation; fi';
    if (!installer.contains(marker)) throw const VpsFailure('remote');
    return installer.replaceFirst(
      marker,
      '$marker\n$admin\nadmin $name $argument\nexit 0',
    );
  }
}

typedef VpsBytes = ({BigInt received, BigInt sent});

class VpsAdminInfo {
  const VpsAdminInfo({
    required this.guests,
    required this.usage,
    this.core,
    this.interfaceBytes,
    this.guestUrl,
    this.current = false,
  });

  final List<String> guests;
  final Map<String, VpsBytes> usage;
  final String? core;
  final VpsBytes? interfaceBytes;
  final String? guestUrl;
  final bool current;

  static VpsBytes? _bytes(List<String> fields) {
    if (fields.length != 2 ||
        !fields.every(RegExp(r'^[0-9]{1,20}$').hasMatch)) {
      return null;
    }
    final received = BigInt.parse(fields[0]);
    final sent = BigInt.parse(fields[1]);
    final limit = BigInt.one << 64;
    if (received >= limit || sent >= limit) return null;
    return (received: received, sent: sent);
  }

  factory VpsAdminInfo.parse(
    VpsAdminAction action,
    String address,
    List<String> lines, {
    int publicPort = 443,
  }) {
    List<String>? guests;
    final usage = <String, VpsBytes>{};
    VpsBytes? interfaceBytes;
    String? core;
    String? guestUrl;
    String? done;
    for (final line in lines) {
      final separator = line.indexOf(' ');
      if (separator < 0) continue;
      final value = line.substring(separator + 1);
      switch (line.substring(0, separator)) {
        case 'VPS_NAMES':
          if (guests != null) throw const VpsFailure('remote');
          guests = value.isEmpty ? const [] : VpsAdminAction.roster(value);
        case 'VPS_CORE':
          if (!RegExp(r'^[A-Za-z0-9.+-]{1,32}$').hasMatch(value) ||
              core != null) {
            throw const VpsFailure('remote');
          }
          core = value;
        case 'VPS_BYTES':
          interfaceBytes = _bytes(value.split(' '));
        case 'VPS_USAGE':
          final fields = value.split(' ');
          if (fields.length == 3 && VpsAdminAction.validName(fields.first)) {
            final bytes = _bytes(fields.sublist(1));
            if (bytes != null) usage[fields.first] = bytes;
          }
        case 'VPS_GUEST':
          if (guestUrl != null ||
              !_validSubscriptionUrl(value, address, publicPort)) {
            throw const VpsFailure('remote');
          }
          guestUrl = value;
        case 'VPS_DONE':
          done = value;
      }
    }
    final valid = switch (action) {
      VpsAdminAction.list => core != null && guests != null,
      VpsAdminAction.add || VpsAdminAction.issue => guestUrl != null,
      VpsAdminAction.update => done == 'ok' || done == 'current',
      _ => done == 'ok',
    };
    if (!valid) throw const VpsFailure('remote');
    usage.removeWhere((name, _) => !(guests?.contains(name) ?? false));
    return VpsAdminInfo(
      guests: guests ?? const [],
      usage: usage,
      core: core,
      interfaceBytes: interfaceBytes,
      guestUrl: guestUrl,
      current: done == 'current',
    );
  }
}
