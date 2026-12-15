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

class VpsResult {
  const VpsResult(
    this.status, {
    required this.sshIdentity,
    this.primary,
    this.backup,
    this.previous,
  });

  final VpsStatus status;
  final String sshIdentity;
  final String? primary;
  final String? backup;
  final String? previous;

  String binding(VpsSubscriptionRole role) => '$sshIdentity/${role.name}';
}

class VpsFailure implements Exception {
  const VpsFailure(this.code);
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
  }) async {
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
      // Only a fixed action and a validated IPv4 appear in the shell command.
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
  ' tachyon-vps --app-${action.argument} ${host.address}''';
      final session = await client
          .execute(command)
          .timeout(const Duration(seconds: 15));
      final reply = <String, String>{};
      final output = session.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach((line) {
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
        throw VpsFailure(reply['ERROR'] ?? 'remote');
      }
      return _parseResult(reply, host.address, presentedFingerprint);
    } on Object {
      if (rejection != null) throw VpsFailure(rejection!);
      rethrow;
    } finally {
      client.close();
    }
  }

  VpsResult _parseResult(
    Map<String, String> reply,
    String address,
    String fingerprint,
  ) {
    final status = VpsStatus.values
        .where((status) => status.name == reply['STATUS'])
        .firstOrNull;
    if (status == null) throw const VpsFailure('remote');
    final pattern = RegExp(
      '^https://${RegExp.escape(address)}/sub/[0-9a-f]{48}\$',
    );
    for (final key in ['PRIMARY', 'BACKUP', 'PREVIOUS']) {
      final link = reply[key];
      if (link != null && !pattern.hasMatch(link)) {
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
      primary: reply['PRIMARY'],
      backup: reply['BACKUP'],
      previous: reply['PREVIOUS'],
    );
  }
}
