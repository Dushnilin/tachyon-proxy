import 'dart:convert';
import 'dart:io';

import 'vps_ssh.dart';

class VpsInventory {
  VpsInventory(String directory) : _file = File('$directory/vps-servers.json') {
    if (directory.isEmpty) throw const VpsFailure('storage');
  }

  final File _file;

  Future<List<VpsHost>> read() async {
    if (!await _file.exists()) return [];
    try {
      final entries = jsonDecode(await _file.readAsString()) as List<dynamic>;
      return [
        for (final entry in entries.cast<Map<String, dynamic>>())
          VpsHost(
            entry['address'] as String,
            entry['login'] as String,
            '${entry['port']}',
          ),
      ];
    } on Object {
      throw const VpsFailure('storage');
    }
  }

  Future<List<VpsHost>> remember(VpsHost host) async {
    final existing = await read();
    final hosts = [
      host,
      ...existing.where(
        (item) => item.endpoint != host.endpoint || item.login != host.login,
      ),
    ];
    await _file.parent.create(recursive: true);
    final staging = await _file.parent.createTemp('.vps-inventory-');
    try {
      final file = File('${staging.path}/servers.json');
      await file.writeAsString(
        jsonEncode([
          for (final item in hosts)
            {'address': item.address, 'login': item.login, 'port': item.port},
        ]),
        flush: true,
      );
      await file.rename(_file.path);
    } finally {
      await staging.delete(recursive: true);
    }
    return hosts;
  }
}
