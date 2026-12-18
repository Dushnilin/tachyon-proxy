import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/strategy_inspector_models.dart';
import 'cancellation_token.dart';

/// Результат HTTP-запроса к локальному Clash API `tachyon-core`.
class ClashApiResult {
  const ClashApiResult({
    required this.statusCode,
    this.json,
    this.error = '',
  });

  final int statusCode;
  final Map<String, dynamic>? json;
  final String error;

  bool get isOk => statusCode >= 200 && statusCode < 300;
  bool get isNotFound => statusCode == 404 || statusCode == 405;
}

typedef ClashRequestFn = Future<ClashApiResult> Function(
  String method,
  String path, {
  Map<String, dynamic>? body,
  Duration timeout,
  CancellationToken? token,
});

typedef InspectorProgressCallback = void Function(
  StrategyInspectorProgress progress,
);

typedef InspectorPartialReportCallback = void Function(
  StrategyInspectorReport report,
);

/// Делегат совместимого подбора стратегий через временное переключение конфига
/// (используется на старых сборках ядра без `/tachyon/desync/*`).
typedef CompatStrategyProbeFn = Future<List<StrategyCandidateResult>> Function({
  required List<TargetAuditResult> targets,
  required List<({String preset, String fooling, String label, bool tlsrecFirst})>
      candidates,
  required InspectorProgressCallback onProgress,
  required CancellationToken token,
});

/// Объединённый сервис диагностики сетевого пути (TLS/SNI/DNS/QUIC/STUN/16K)
/// и подбора рабочих стратегий десинхронизации.
class StrategyInspectorService {
  StrategyInspectorService({
    required this.clashRequest,
    this.isIos = false,
    this.coreVersion = '',
    this.networkType = '',
    this.rawSocketsLikelyAvailable = false,
    this.networkProbesOverride,
    this.directTargetProbeOverride,
  });

  final ClashRequestFn clashRequest;
  final bool isIos;
  final String coreVersion;
  final String networkType;
  final bool rawSocketsLikelyAvailable;
  final Future<NetworkProbeSignals> Function({
    required ProbePathSource pathSource,
    required bool useCoreDnsCheck,
    CancellationToken? token,
  })? networkProbesOverride;
  final Future<TargetAuditResult> Function(
    StrategyTargetEndpoint endpoint, {
    required bool useCoreDnsCheck,
    CancellationToken? token,
  })? directTargetProbeOverride;

  static final Random _rng = Random.secure();

  // -------------------------------------------------------------------------
  // Встроенные UDP/TCP/TLS/DNS/STUN/QUIC пробы (чистый Dart)
  // -------------------------------------------------------------------------

  /// Собирает UDP DNS A-запрос (RFC 1035).
  static Uint8List buildDnsAQuery(String domain, int txId) {
    final builder = BytesBuilder(copy: false);
    void add16(int v) {
      builder.addByte((v >> 8) & 0xff);
      builder.addByte(v & 0xff);
    }

    add16(txId & 0xffff);
    add16(0x0100); // RD=1
    add16(1); // QDCOUNT=1
    add16(0); // ANCOUNT=0
    add16(0); // NSCOUNT=0
    add16(0); // ARCOUNT=0

    for (final rawLabel in domain.trim().split('.')) {
      if (rawLabel.isEmpty) continue;
      final labelBytes = utf8.encode(rawLabel);
      final clampedLen = labelBytes.length > 63 ? 63 : labelBytes.length;
      builder.addByte(clampedLen);
      builder.add(labelBytes.sublist(0, clampedLen));
    }
    builder.addByte(0);
    add16(1); // QTYPE=A
    add16(1); // QCLASS=IN
    return builder.toBytes();
  }

  /// Разбирает UDP DNS ответ и извлекает IPv4 A-записи (поддерживает `0xC0` pointer).
  static List<String> parseDnsAResponse(Uint8List packet, int expectedTxId) {
    if (packet.length < 12) return const [];
    final txId = (packet[0] << 8) | packet[1];
    if (txId != (expectedTxId & 0xffff)) return const [];

    final qdCount = (packet[4] << 8) | packet[5];
    final anCount = (packet[6] << 8) | packet[7];
    var offset = 12;

    int? skipName(int pos) {
      var cur = pos;
      var jumped = false;
      var jumps = 0;
      while (cur < packet.length) {
        final len = packet[cur];
        if (len == 0) {
          return jumped ? null : cur + 1;
        }
        if ((len & 0xc0) == 0xc0) {
          if (cur + 1 >= packet.length) return null;
          if (!jumped) {
            // При первом указателе следующее поле лежит сразу после 2 байт pointer.
            return cur + 2;
          }
          final ptr = ((len & 0x3f) << 8) | packet[cur + 1];
          if (ptr >= packet.length || ++jumps > 16) return null;
          cur = ptr;
          jumped = true;
          continue;
        }
        if ((len & 0xc0) != 0) return null;
        cur += 1 + len;
        if (cur > packet.length) return null;
      }
      return null;
    }

    for (var i = 0; i < qdCount; i++) {
      final next = skipName(offset);
      if (next == null || next + 4 > packet.length) return const [];
      offset = next + 4; // QTYPE(2) + QCLASS(2)
    }

    final ips = <String>[];
    for (var i = 0; i < anCount; i++) {
      final afterName = skipName(offset);
      if (afterName == null || afterName + 10 > packet.length) break;
      final rType = (packet[afterName] << 8) | packet[afterName + 1];
      final rClass = (packet[afterName + 2] << 8) | packet[afterName + 3];
      final rdLen = (packet[afterName + 8] << 8) | packet[afterName + 9];
      final rdataStart = afterName + 10;
      final rdataEnd = rdataStart + rdLen;
      if (rdataEnd > packet.length) break;
      if (rType == 1 && rClass == 1 && rdLen == 4) {
        ips.add(
          '${packet[rdataStart]}.${packet[rdataStart + 1]}.${packet[rdataStart + 2]}.${packet[rdataStart + 3]}',
        );
      }
      offset = rdataEnd;
    }
    return ips;
  }

  /// Резолвит домен через прямой UDP/53 запрос к указанному DNS-серверу.
  Future<List<String>> resolveUdpDnsA(
    String domain,
    String serverIp, {
    int port = 53,
    Duration timeout = const Duration(milliseconds: 1800),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final addr = InternetAddress.tryParse(serverIp);
    if (addr == null) return const [];

    RawDatagramSocket? sock;
    StreamSubscription<RawSocketEvent>? sub;
    void cancelCb() {
      try {
        sock?.close();
      } catch (_) {}
    }

    token?.onCancel(cancelCb);
    try {
      sock = await RawDatagramSocket.bind(
        addr.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0,
      ).timeout(timeout);
      token?.throwIfCancelled();

      final txId = _rng.nextInt(0xffff);
      final query = buildDnsAQuery(domain, txId);
      final completer = Completer<List<String>>();

      sub = sock.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = sock?.receive();
          if (dg == null) return;
          final ips = parseDnsAResponse(dg.data, txId);
          if (ips.isNotEmpty && !completer.isCompleted) {
            completer.complete(ips);
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(const []);
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete(const []);
        },
        cancelOnError: true,
      );

      if (sock.send(query, addr, port) <= 0) return const [];
      final res = await completer.future.timeout(
        timeout,
        onTimeout: () => const [],
      );
      token?.throwIfCancelled();
      return res;
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return const [];
    } finally {
      token?.removeListener(cancelCb);
      try {
        await sub?.cancel();
      } catch (_) {}
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  /// Резолвит контрольные A-записи через DoH (`1.1.1.1` и fallback `dns.google`).
  Future<List<String>> resolveDohA(
    String domain, {
    Duration timeout = const Duration(milliseconds: 2200),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final urls = [
      'https://1.1.1.1/dns-query?name=${Uri.encodeQueryComponent(domain)}&type=A',
      'https://dns.google/resolve?name=${Uri.encodeQueryComponent(domain)}&type=A',
    ];
    for (final url in urls) {
      token?.throwIfCancelled();
      final client = HttpClient()
        ..connectionTimeout = timeout
        ..badCertificateCallback = (_, _, _) => true;
      void cancelCb() => client.close(force: true);
      token?.onCancel(cancelCb);
      try {
        final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
        req.headers.set('Accept', 'application/dns-json');
        final resp = await req.close().timeout(timeout);
        if (resp.statusCode != 200) {
          await resp.drain<void>();
          continue;
        }
        final raw = await resp.transform(utf8.decoder).join().timeout(timeout);
        final map = jsonDecode(raw);
        if (map is! Map) continue;
        final answers = map['Answer'];
        if (answers is! List) continue;
        final ips = <String>[];
        for (final ans in answers) {
          if (ans is Map && (ans['type'] as num?)?.toInt() == 1) {
            final data = (ans['data'] as String?)?.trim() ?? '';
            if (InternetAddress.tryParse(data) != null) {
              ips.add(data);
            }
          }
        }
        if (ips.isNotEmpty) return ips;
      } on OperationCancelledException {
        rethrow;
      } catch (_) {
        // Пробуем следующий DoH.
      } finally {
        token?.removeListener(cancelCb);
        client.close(force: true);
      }
    }
    return const [];
  }

  /// Проверяет прохождение общего UDP через STUN Binding (RFC 5389) на порту 3478.
  Future<bool> probeStunBinding({
    Duration timeout = const Duration(milliseconds: 1600),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    var stunIps = await resolveUdpDnsA(
      'stun.cloudflare.com',
      '1.1.1.1',
      timeout: timeout,
      token: token,
    );
    if (stunIps.isEmpty) {
      stunIps = await resolveUdpDnsA(
        'stun.l.google.com',
        '1.1.1.1',
        timeout: timeout,
        token: token,
      );
    }
    if (stunIps.isEmpty) {
      stunIps = await resolveDohA(
        'stun.cloudflare.com',
        timeout: timeout,
        token: token,
      );
    }
    if (stunIps.isEmpty) return false;
    final stunAddr = InternetAddress.tryParse(stunIps.first);
    if (stunAddr == null) return false;

    final req = Uint8List(20);
    req[0] = 0x00;
    req[1] = 0x01; // Binding Request
    req[2] = 0x00;
    req[3] = 0x00;
    req[4] = 0x21;
    req[5] = 0x12;
    req[6] = 0xa4;
    req[7] = 0x42; // Magic Cookie 0x2112A442
    for (var i = 8; i < 20; i++) {
      req[i] = _rng.nextInt(256);
    }

    RawDatagramSocket? sock;
    StreamSubscription<RawSocketEvent>? sub;
    void cancelCb() {
      try {
        sock?.close();
      } catch (_) {}
    }

    token?.onCancel(cancelCb);
    try {
      sock = await RawDatagramSocket.bind(
        stunAddr.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0,
      ).timeout(timeout);
      final completer = Completer<bool>();
      sub = sock.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = sock?.receive();
          if (dg == null || dg.data.length < 20) return;
          if (dg.data[0] != 0x01 || dg.data[1] != 0x01) return;
          var txMatch = true;
          for (var i = 8; i < 20; i++) {
            if (dg.data[i] != req[i]) {
              txMatch = false;
              break;
            }
          }
          if (txMatch && !completer.isCompleted) {
            completer.complete(true);
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(false);
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete(false);
        },
        cancelOnError: true,
      );

      if (sock.send(req, stunAddr, 3478) <= 0) return false;
      final ok = await completer.future.timeout(timeout, onTimeout: () => false);
      token?.throwIfCancelled();
      return ok;
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return false;
    } finally {
      token?.removeListener(cancelCb);
      try {
        await sub?.cancel();
      } catch (_) {}
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  /// Проверяет доступность UDP/443 QUIC через 1200-байтный Initial GREASE trigger.
  /// Возвращает `'ok'`, `'timeout'` или `'unreachable'`.
  Future<String> probeQuicUdp443(
    String ip, {
    int port = 443,
    Duration timeout = const Duration(milliseconds: 1500),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final dstAddr = InternetAddress.tryParse(ip);
    if (dstAddr == null) return 'unreachable';

    // RFC 9000 Version Negotiation trigger: Long Header (0xc0), GREASE 0x0a0a0a0a.
    final pkt = Uint8List(1200);
    pkt[0] = 0xc0 | (_rng.nextInt(16));
    pkt[1] = 0x0a;
    pkt[2] = 0x0a;
    pkt[3] = 0x0a;
    pkt[4] = 0x0a;
    pkt[5] = 8; // DCID len
    for (var i = 6; i < 14; i++) {
      pkt[i] = _rng.nextInt(256);
    }
    pkt[14] = 8; // SCID len
    for (var i = 15; i < 23; i++) {
      pkt[i] = _rng.nextInt(256);
    }

    RawDatagramSocket? sock;
    StreamSubscription<RawSocketEvent>? sub;
    void cancelCb() {
      try {
        sock?.close();
      } catch (_) {}
    }

    token?.onCancel(cancelCb);
    try {
      sock = await RawDatagramSocket.bind(
        dstAddr.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0,
      ).timeout(timeout);
      final completer = Completer<String>();
      sub = sock.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = sock?.receive();
          if (dg == null || dg.data.isEmpty) return;
          if (dg.data.length >= 5 && (dg.data[0] & 0x80) != 0) {
            if (!completer.isCompleted) completer.complete('ok');
          } else if (!completer.isCompleted) {
            completer.complete('ok');
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete('unreachable');
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete('timeout');
        },
        cancelOnError: true,
      );

      if (sock.send(pkt, dstAddr, port) <= 0) return 'unreachable';
      final outcome = await completer.future.timeout(
        timeout,
        onTimeout: () => 'timeout',
      );
      token?.throwIfCancelled();
      return outcome;
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return 'unreachable';
    } finally {
      token?.removeListener(cancelCb);
      try {
        await sub?.cancel();
      } catch (_) {}
      try {
        sock?.close();
      } catch (_) {}
    }
  }

  /// Выполняет TCP+TLS пробу с явным SNI и загрузкой до [targetBytes] (~33 КиБ),
  /// чтобы выявлять как сброс ClientHello, так и ограничение потока на ~16 КиБ.
  Future<
      ({
        bool tcpOk,
        bool handshakeOk,
        int rxBytes,
        int elapsedMs,
        bool timedOut,
        bool resetOrEof,
        bool tlsAlert,
        int goodputKbps,
      })> probeDirectTlsHttp32k(
    String ip,
    String sni, {
    int port = 443,
    String path = '/',
    int targetBytes = 33 * 1024,
    Duration timeout = const Duration(milliseconds: 2400),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final dstAddr = InternetAddress.tryParse(ip);
    if (dstAddr == null) {
      return (
        tcpOk: false,
        handshakeOk: false,
        rxBytes: 0,
        elapsedMs: 0,
        timedOut: false,
        resetOrEof: false,
        tlsAlert: false,
        goodputKbps: 0,
      );
    }

    Socket? rawSock;
    SecureSocket? tlsSock;
    StreamSubscription<Uint8List>? sub;
    var tcpOk = false;
    var handshakeOk = false;
    var rxBytes = 0;
    var timedOut = false;
    var resetOrEof = false;
    var tlsAlert = false;
    final sw = Stopwatch()..start();

    void cancelCb() {
      try {
        tlsSock?.destroy();
      } catch (_) {}
      try {
        rawSock?.destroy();
      } catch (_) {}
    }

    token?.onCancel(cancelCb);
    try {
      rawSock = await Socket.connect(dstAddr, port, timeout: timeout);
      tcpOk = true;
      token?.throwIfCancelled();

      tlsSock = await SecureSocket.secure(
        rawSock,
        host: sni,
        onBadCertificate: (_) => true,
      ).timeout(timeout);
      handshakeOk = true;
      token?.throwIfCancelled();

      final cleanPath = path.startsWith('/') ? path : '/$path';
      final reqStr = 'GET $cleanPath HTTP/1.1\r\n'
          'Host: $sni\r\n'
          'User-Agent: Mozilla/5.0 (Linux; Android 14) Chrome/124.0.0.0\r\n'
          'Accept: */*\r\n'
          'Accept-Encoding: identity\r\n'
          'Connection: keep-alive\r\n\r\n';
      final pipeline = '$reqStr$reqStr$reqStr$reqStr';

      final done = Completer<void>();
      sub = tlsSock.listen(
        (chunk) {
          rxBytes += chunk.length;
          if (rxBytes >= targetBytes && !done.isCompleted) {
            done.complete();
          }
        },
        onError: (Object err) {
          resetOrEof = true;
          final msg = err.toString().toLowerCase();
          if (msg.contains('handshake') || msg.contains('alert')) {
            tlsAlert = true;
          }
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          if (rxBytes < targetBytes) {
            resetOrEof = true;
          }
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );

      tlsSock.add(utf8.encode(pipeline));
      await tlsSock.flush().timeout(timeout);

      await done.future.timeout(
        timeout,
        onTimeout: () {
          timedOut = true;
        },
      );
      token?.throwIfCancelled();
    } on OperationCancelledException {
      rethrow;
    } on HandshakeException catch (e) {
      if (tcpOk && !handshakeOk) {
        final msg = e.message.toLowerCase();
        tlsAlert = msg.contains('alert') || msg.contains('handshake');
        resetOrEof = true;
      }
    } on TimeoutException {
      timedOut = true;
    } on SocketException catch (e) {
      if (!tcpOk) {
        timedOut = e.osError?.errorCode == 110 ||
            e.message.toLowerCase().contains('timed out');
      } else {
        resetOrEof = true;
      }
    } catch (e) {
      final msg = e.toString().toLowerCase();
      if (msg.contains('timed out') || msg.contains('timeout')) {
        timedOut = true;
      } else if (msg.contains('handshake') || msg.contains('tls')) {
        tlsAlert = true;
      } else if (tcpOk) {
        resetOrEof = true;
      }
    } finally {
      sw.stop();
      token?.removeListener(cancelCb);
      try {
        await sub?.cancel();
      } catch (_) {}
      try {
        tlsSock?.destroy();
      } catch (_) {}
      try {
        rawSock?.destroy();
      } catch (_) {}
    }

    final elapsedMs = sw.elapsedMilliseconds.clamp(1, 60000);
    final goodputKbps = rxBytes > 0 ? ((rxBytes * 8) ~/ elapsedMs) : 0;
    return (
      tcpOk: tcpOk,
      handshakeOk: handshakeOk,
      rxBytes: rxBytes,
      elapsedMs: elapsedMs,
      timedOut: timedOut,
      resetOrEof: resetOrEof,
      tlsAlert: tlsAlert,
      goodputKbps: goodputKbps,
    );
  }

  Future<bool> _probeTcpPort(
    String ip,
    int port, {
    Duration timeout = const Duration(milliseconds: 1600),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final addr = InternetAddress.tryParse(ip);
    if (addr == null) return false;
    Socket? sock;
    void cancelCb() => sock?.destroy();
    token?.onCancel(cancelCb);
    try {
      sock = await Socket.connect(addr, port, timeout: timeout);
      token?.throwIfCancelled();
      return true;
    } on OperationCancelledException {
      rethrow;
    } catch (_) {
      return false;
    } finally {
      token?.removeListener(cancelCb);
      sock?.destroy();
    }
  }

  /// Собирает матрицу транспортных сигналов сети (`TCP/443`, alt port, QUIC, STUN, DNS).
  Future<NetworkProbeSignals> runNetworkProbes({
    required ProbePathSource pathSource,
    required bool useCoreDnsCheck,
    Duration timeout = const Duration(milliseconds: 2400),
    CancellationToken? token,
  }) async {
    if (networkProbesOverride != null) {
      return networkProbesOverride!(
        pathSource: pathSource,
        useCoreDnsCheck: useCoreDnsCheck,
        token: token,
      );
    }

    token?.throwIfCancelled();
    final sw = Stopwatch()..start();

    final primaryFut = probeDirectTlsHttp32k(
      '1.1.1.1',
      'one.one.one.one',
      path: '/cdn-cgi/trace',
      timeout: timeout,
      token: token,
    );
    final secondaryFut = probeDirectTlsHttp32k(
      '9.9.9.9',
      'dns.quad9.net',
      path: '/',
      timeout: timeout,
      token: token,
    );
    final altPortFut = Future.wait([
      _probeTcpPort('1.1.1.1', 8443, timeout: timeout, token: token),
      _probeTcpPort('1.1.1.1', 2053, timeout: timeout, token: token),
    ]);
    final quicFut = probeQuicUdp443('1.1.1.1', timeout: timeout, token: token);
    final stunFut = probeStunBinding(timeout: timeout, token: token);
    final dnsFut = _checkNeutralDnsIntegrity(
      useCoreDnsCheck: useCoreDnsCheck,
      timeout: timeout,
      token: token,
    );

    final primary = await primaryFut;
    final secondary = await secondaryFut;
    final altPorts = await altPortFut;
    final quicOutcome = await quicFut;
    final stunOk = await stunFut;
    final dnsClean = await dnsFut;
    sw.stop();

    return NetworkProbeSignals(
      tcp443PrimaryOk: primary.handshakeOk &&
          (primary.rxBytes >= 64 || !primary.timedOut) &&
          !primary.tlsAlert,
      tcp443PrimaryCap16k: primary.handshakeOk &&
          primary.rxBytes >= 1024 &&
          primary.rxBytes < 28672 &&
          (primary.timedOut || primary.resetOrEof),
      tcp443PrimaryKbps: primary.goodputKbps,
      tcp443SecondaryOk: secondary.handshakeOk &&
          (secondary.rxBytes >= 64 || !secondary.timedOut) &&
          !secondary.tlsAlert,
      tcp443SecondaryCap16k: secondary.handshakeOk &&
          secondary.rxBytes >= 1024 &&
          secondary.rxBytes < 28672 &&
          (secondary.timedOut || secondary.resetOrEof),
      tcpAltPortOk: altPorts[0] || altPorts[1],
      udp443QuicOk: quicOutcome == 'ok',
      udpGenericOk: stunOk,
      dnsClean: dnsClean,
      elapsedMs: sw.elapsedMilliseconds,
      pathSource: pathSource,
    );
  }

  Future<bool> _checkNeutralDnsIntegrity({
    required bool useCoreDnsCheck,
    required Duration timeout,
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    if (useCoreDnsCheck) {
      final res = await clashRequest(
        'POST',
        '/tachyon/dns-check',
        body: const {'domain': 'example.com', 'udp_server': '1.1.1.1:53'},
        timeout: timeout,
        token: token,
      );
      if (res.isOk && res.json != null) {
        final status = (res.json!['status'] as String?) ?? '';
        if (status == 'udp53_intercepted') return false;
        if (status == 'ok' || status == 'udp53_blocked_engine_ok') return true;
      }
    }
    final udpIps = await resolveUdpDnsA(
      'example.com',
      '1.1.1.1',
      timeout: timeout,
      token: token,
    );
    if (udpIps.any(isSyntheticOrLocalIp)) {
      return false;
    }
    if (udpIps.isNotEmpty) return true;
    final dohIps = await resolveDohA(
      'example.com',
      timeout: timeout,
      token: token,
    );
    return dohIps.isNotEmpty && !dohIps.any(isSyntheticOrLocalIp);
  }

  // -------------------------------------------------------------------------
  // Диагностика одного домена (Direct / Core Native)
  // -------------------------------------------------------------------------

  /// Диагностирует конкретный домен прямым сокетом из Dart (исключён из TUN на Android).
  Future<TargetAuditResult> auditTargetDirect(
    StrategyTargetEndpoint ep, {
    required bool useCoreDnsCheck,
    Duration timeout = const Duration(milliseconds: 2400),
    CancellationToken? token,
  }) async {
    if (directTargetProbeOverride != null) {
      return directTargetProbeOverride!(
        ep,
        useCoreDnsCheck: useCoreDnsCheck,
        token: token,
      );
    }

    token?.throwIfCancelled();
    final host = ep.host;
    final isRawIp = InternetAddress.tryParse(host) != null;

    var dnsStatus = 'ok';
    String? resolvedIp = isRawIp ? host : null;
    List<String> sysIps = const [];
    List<String> dohIps = const [];

    if (!isRawIp) {
      try {
        final addrs = await InternetAddress.lookup(host).timeout(timeout);
        sysIps = addrs.map((a) => a.address).toList(growable: false);
      } catch (_) {}

      final realSys =
          sysIps.where((ip) => !isSyntheticOrLocalIp(ip)).toList(growable: false);
      if (realSys.isNotEmpty) {
        resolvedIp = realSys.first;
      }

      if (useCoreDnsCheck) {
        final dnsRes = await clashRequest(
          'POST',
          '/tachyon/dns-check',
          body: {'domain': host, 'udp_server': '1.1.1.1:53'},
          timeout: timeout,
          token: token,
        );
        if (dnsRes.isOk && dnsRes.json != null) {
          final udp = dnsRes.json!['udp53'];
          if (udp is Map && udp['spoofed_or_bogon'] == true) {
            dnsStatus = 'bogon';
          }
          if (resolvedIp == null && udp is Map && udp['addresses'] is List) {
            final candidates = (udp['addresses'] as List)
                .map((e) => e.toString())
                .where((ip) => !isSyntheticOrLocalIp(ip))
                .toList();
            if (candidates.isNotEmpty) {
              resolvedIp = candidates.first;
            }
          }
        }
      }

      if (resolvedIp == null) {
        final udpIps = await resolveUdpDnsA(
          host,
          '1.1.1.1',
          timeout: timeout,
          token: token,
        );
        final publicUdp =
            udpIps.where((ip) => !isSyntheticOrLocalIp(ip)).toList();
        if (udpIps.isNotEmpty && publicUdp.isEmpty) {
          dnsStatus = 'bogon';
        } else if (publicUdp.isNotEmpty) {
          resolvedIp = publicUdp.first;
        }
      }

      if (resolvedIp == null) {
        dohIps = await resolveDohA(host, timeout: timeout, token: token);
        final publicDoh =
            dohIps.where((ip) => !isSyntheticOrLocalIp(ip)).toList();
        if (publicDoh.isNotEmpty) {
          resolvedIp = publicDoh.first;
        }
      }

      if (resolvedIp == null) {
        return TargetAuditResult(
          host: host,
          port: ep.port,
          status: TargetAuditStatus.skippedDns,
          stage: 'dns',
          blockType: dnsStatus == 'bogon' ? 'dns_bogon' : 'dns_unresolved',
          cause: dnsStatus == 'bogon'
              ? 'DNS вернул локальный/подменённый адрес'
              : 'Домен не разрешился через DNS',
          dnsStatus: dnsStatus == 'bogon' ? 'bogon' : 'timeout',
          quicStatus: 'skipped',
          isStreaming: ep.isStreaming,
        );
      }

      // Сравниваем системный публичный ответ с DoH при подозрении на подмену.
      if (realSys.isNotEmpty && !useCoreDnsCheck && dohIps.isEmpty) {
        dohIps = await resolveDohA(host, timeout: timeout, token: token);
        final publicDoh =
            dohIps.where((ip) => !isSyntheticOrLocalIp(ip)).toList();
        if (publicDoh.isNotEmpty &&
            !realSys.any((ip) => publicDoh.contains(ip))) {
          // Если системный IP отличается, проверим сначала его, не считая сразу подменой
          // (CDN вроде Cloudflare/YouTube часто возвращают разные краевые адреса).
          dnsStatus = 'ok';
        }
      }
    }

    final targetIp = resolvedIp!;
    final tlsFut = probeDirectTlsHttp32k(
      targetIp,
      host,
      port: ep.port,
      path: ep.path,
      timeout: timeout,
      token: token,
    );
    final quicFut = ep.checkQuic
        ? probeQuicUdp443(targetIp, port: ep.port, timeout: timeout, token: token)
        : Future.value('skipped');

    final tls = await tlsFut;
    final quicStatus = await quicFut;

    if (tls.handshakeOk && tls.rxBytes >= 28672) {
      return TargetAuditResult(
        host: host,
        port: ep.port,
        ip: targetIp,
        status: TargetAuditStatus.okPlain,
        stage: 'http_data',
        blockType: 'accessible',
        archetype: 'None',
        cause: 'Доступно напрямую без десинхронизации',
        rttMs: tls.elapsedMs,
        baselineKbps: tls.goodputKbps,
        verified32k: true,
        tcpConnectOk: true,
        controlSniOk: true,
        quicStatus: quicStatus,
        directTls13Status: 'Verified32k',
        dnsStatus: dnsStatus,
        isStreaming: ep.isStreaming,
      );
    }

    bool? controlSniOk;
    bool? controlCap16k;
    if (tls.tcpOk) {
      final ctrlSni =
          host == 'one.one.one.one' ? 'www.google.com' : 'one.one.one.one';
      final ctrl = await probeDirectTlsHttp32k(
        targetIp,
        ctrlSni,
        port: ep.port,
        path: '/',
        timeout: Duration(milliseconds: min(timeout.inMilliseconds, 1800)),
        token: token,
      );
      controlSniOk = ctrl.handshakeOk &&
          (ctrl.rxBytes >= 64 || !ctrl.timedOut) &&
          !ctrl.tlsAlert;
      controlCap16k = ctrl.handshakeOk &&
          ctrl.rxBytes >= 1024 &&
          ctrl.rxBytes < 28672 &&
          (ctrl.timedOut || ctrl.resetOrEof);
    }

    final classified = classifyDirectTlsProbe(
      tcpOk: tls.tcpOk,
      handshakeOk: tls.handshakeOk,
      rxBytes: tls.rxBytes,
      timedOut: tls.timedOut,
      resetOrEof: tls.resetOrEof,
      tlsAlert: tls.tlsAlert,
      controlSniOk: controlSniOk,
      controlCap16k: controlCap16k,
    );

    // Если системный IP заблокирован или сброшен, а DoH даёт другой IP —
    // проверяем контрольный адрес из DoH как возможную DNS-подмену.
    if (!isRawIp && sysIps.any((ip) => !isSyntheticOrLocalIp(ip))) {
      final ctrlDoh = dohIps.isNotEmpty
          ? dohIps
          : await resolveDohA(host, timeout: timeout, token: token);
      final publicCtrl =
          ctrlDoh.where((ip) => !isSyntheticOrLocalIp(ip) && ip != targetIp).toList();
      if (publicCtrl.isNotEmpty) {
        final ctrlProbe = await probeDirectTlsHttp32k(
          publicCtrl.first,
          host,
          port: ep.port,
          path: ep.path,
          timeout: Duration(milliseconds: min(timeout.inMilliseconds, 1800)),
          token: token,
        );
        if (ctrlProbe.handshakeOk && ctrlProbe.rxBytes >= 28672) {
          return TargetAuditResult(
            host: host,
            port: ep.port,
            ip: publicCtrl.first,
            status: TargetAuditStatus.needsTunnel,
            stage: 'dns_compare',
            blockType: 'dns_mismatch',
            archetype: 'DnsSpoof',
            cause: 'Системный DNS отдал нерабочий адрес; через DoH узел доступен',
            rttMs: ctrlProbe.elapsedMs,
            baselineKbps: ctrlProbe.goodputKbps,
            tcpConnectOk: true,
            controlSniOk: true,
            quicStatus: quicStatus,
            dnsStatus: 'mismatch',
            needsFallback: true,
            detail: 'system=$targetIp doh=${publicCtrl.first}',
            isStreaming: ep.isStreaming,
          );
        }
      }
    }

    return TargetAuditResult(
      host: host,
      port: ep.port,
      ip: targetIp,
      status: TargetAuditStatus.needsTunnel,
      stage: tls.handshakeOk ? 'post_hs' : (tls.tcpOk ? 'tls_hs' : 'tcp_syn'),
      blockType: classified.blockType,
      archetype: classified.archetype,
      cause: classified.cause,
      rttMs: tls.elapsedMs,
      baselineKbps: tls.goodputKbps,
      verified32k: false,
      tcpConnectOk: tls.tcpOk,
      controlSniOk: controlSniOk ?? false,
      quicStatus: quicStatus,
      directTls13Status: tls.handshakeOk
          ? (classified.blockType == 'sni_cap_16k' ||
                  classified.blockType == 'ip_throttle_16k'
              ? 'Cap16k'
              : 'ClosedShort')
          : (tls.timedOut
              ? 'Timeout'
              : (tls.tcpOk ? 'RstOrEof' : 'ConnectError')),
      needsFallback: classified.needsFallback,
      dnsStatus: dnsStatus,
      recommendedRecipeIds: classified.recommendedRecipeIds,
      detail: tls.rxBytes > 0 ? 'rx=${tls.rxBytes} B' : null,
      isStreaming: ep.isStreaming,
    );
  }

  /// Диагностирует домен через нативный `POST /tachyon/desync/diagnose` в ядре.
  Future<TargetAuditResult> auditTargetViaCore(
    StrategyTargetEndpoint ep, {
    Duration timeout = const Duration(milliseconds: 2500),
    CancellationToken? token,
  }) async {
    token?.throwIfCancelled();
    final isRawIp = InternetAddress.tryParse(ep.host) != null;

    var dnsStatus = 'ok';
    String? dnsIssueDetail;
    if (!isRawIp) {
      final dnsRes = await clashRequest(
        'POST',
        '/tachyon/dns-check',
        body: {'domain': ep.host, 'udp_server': '1.1.1.1:53'},
        timeout: timeout,
        token: token,
      );
      if (dnsRes.isOk && dnsRes.json != null) {
        final udp = dnsRes.json!['udp53'];
        if (udp is Map && udp['spoofed_or_bogon'] == true) {
          dnsStatus = 'bogon';
          dnsIssueDetail = 'UDP/53 вернул служебный адрес';
        }
      }
    }

    final res = await clashRequest(
      'POST',
      '/tachyon/desync/diagnose',
      body: {
        'host': ep.host,
        'port': ep.port,
        'timeout_ms': timeout.inMilliseconds,
      },
      timeout: Duration(milliseconds: (timeout.inMilliseconds * 7).clamp(6000, 46000)),
      token: token,
    );

    if (!res.isOk || res.json == null || res.json!['report'] is! Map) {
      final errMsg = (res.json?['message'] as String?) ?? res.error;
      final isDnsErr = errMsg.toLowerCase().contains('resolve') ||
          errMsg.toLowerCase().contains('dns');
      if (isDnsErr) {
        return TargetAuditResult(
          host: ep.host,
          port: ep.port,
          status: TargetAuditStatus.skippedDns,
          stage: 'dns',
          blockType: dnsStatus == 'bogon' ? 'dns_bogon' : 'dns_unresolved',
          cause: errMsg.isNotEmpty ? errMsg : 'Ошибка DNS-разрешения',
          dnsStatus: dnsStatus == 'bogon' ? 'bogon' : 'timeout',
          detail: dnsIssueDetail,
          isStreaming: ep.isStreaming,
        );
      }
      // Если нативный запрос вернул 404/таймаут, откатываемся на прямую пробу.
      return auditTargetDirect(
        ep,
        useCoreDnsCheck: true,
        timeout: timeout,
        token: token,
      );
    }

    final rep = Map<String, dynamic>.from(res.json!['report'] as Map);
    final blockType = (rep['block_type'] as String?) ?? 'unknown';
    final archetype = (rep['archetype'] as String?) ?? 'Unknown';
    final tcpOk = rep['tcp_connect_ok'] == true;
    final ctrlOk = rep['control_sni_ok'] == true;
    final quicOk = rep['quic_ok'] == true;
    final needsFallback = rep['needs_fallback'] == true;
    final dpiHops = (rep['dpi_hops'] as num?)?.toInt();
    final forgedRst = rep['forged_rst'] == true;
    final rttMs = (rep['rtt_ms'] as num?)?.toInt() ?? 0;
    final tls13 = (rep['direct_tls13_status'] as String?) ?? '';
    final tls12 = (rep['direct_tls12_status'] as String?) ?? '';
    final recIds = parseRecommendedRecipeIds(rep['recommended_recipes'] as List?);
    final isAccessible = blockType == 'accessible';

    return TargetAuditResult(
      host: ep.host,
      port: ep.port,
      ip: rep['resolved_ip'] as String?,
      status: isAccessible
          ? TargetAuditStatus.okPlain
          : TargetAuditStatus.needsTunnel,
      stage: isAccessible
          ? 'http_data'
          : (tcpOk ? 'tls_hs' : 'tcp_syn'),
      blockType: blockType,
      archetype: archetype,
      cause: _describeCoreBlockType(blockType, summary: rep['summary'] as String?),
      rttMs: rttMs,
      verified32k: isAccessible,
      tcpConnectOk: tcpOk,
      controlSniOk: ctrlOk,
      noSniOk: rep['no_sni_ok'] as bool?,
      quicStatus: quicOk ? 'ok' : 'timeout',
      directTls13Status: tls13,
      directTls12Status: tls12,
      dpiHops: dpiHops,
      forgedRst: forgedRst,
      needsFallback: needsFallback,
      dnsStatus: dnsStatus,
      recommendedRecipeIds: recIds,
      detail: rep['summary'] as String?,
      isStreaming: ep.isStreaming,
    );
  }

  static String _describeCoreBlockType(String blockType, {String? summary}) {
    switch (blockType) {
      case 'accessible':
        return 'Доступно напрямую без модификации пакетов';
      case 'ip_block':
        return 'Фильтрация по IP-адресу (TCP-соединение не установлено)';
      case 'ip_throttle_16k':
        return 'Пороговое ограничение ~16 КиБ на IP (требуется туннель)';
      case 'sni_cap_16k':
        return 'Сброс/ограничение после ~16 КиБ по SNI';
      case 'sni_wildcard':
        return 'Сброс рукопожатия на IP даже при контрольном SNI';
      case 'tls12_cert_reset':
        return 'Сброс TLS 1.2 на этапе передачи сертификата';
      case 'tls_hijack_or_redirect':
        return 'Подмена ответа или редирект на транзитном узле';
      case 'sni_silent_drop':
        return 'Таймаут ответа после ClientHello с целевым SNI';
      case 'sni_rst':
        return 'Сброс TCP RST/EOF при проверке SNI';
      default:
        return (summary != null && summary.trim().isNotEmpty)
            ? summary.trim()
            : 'Ограничение на маршруте ($blockType)';
    }
  }

  // -------------------------------------------------------------------------
  // Полный 3-фазный сценарий (Инспектор + Подборщик + Протоколы)
  // -------------------------------------------------------------------------

  /// Выполняет полный аудит пути, подбор стратегий и расчёт пригодности протоколов.
  Future<StrategyInspectorReport> runFull({
    required List<String> suiteIds,
    String customTargets = '',
    required InspectorRunMode runMode,
    required bool probeProtocols,
    required bool stream192k,
    required bool tunnelActive,
    CompatStrategyProbeFn? compatProbe,
    InspectorProgressCallback? onProgress,
    InspectorPartialReportCallback? onPartialReport,
    CancellationToken? token,
  }) async {
    final cancelToken = token ?? CancellationToken();
    final sw = Stopwatch()..start();
    final reportId =
        'insp_${DateTime.now().millisecondsSinceEpoch}_${_rng.nextInt(9999)}';
    final endpoints = StrategySuites.resolveTargets(suiteIds, customTargets);
    final notes = <String>[];

    void emitProgress(
      InspectorPhase phase,
      int step,
      int total,
      String message,
      double fraction,
    ) {
      onProgress?.call(StrategyInspectorProgress(
        phase: phase,
        step: step,
        total: total,
        message: message,
        fraction: fraction.clamp(0.0, 1.0),
      ));
    }

    var coreSupportsDesyncApi = false;
    Map<int, CoreRecipeInfo> recipesById = Map<int, CoreRecipeInfo>.from(
      defaultCoreRecipesCatalog,
    );

    if (tunnelActive) {
      final capRes = await clashRequest(
        'GET',
        '/tachyon/desync/domains?include_recipes=1',
        timeout: const Duration(milliseconds: 2500),
        token: cancelToken,
      );
      if (capRes.isOk && capRes.json != null) {
        coreSupportsDesyncApi = true;
        final rawRecipes = capRes.json!['recipes'];
        if (rawRecipes is List) {
          for (final item in rawRecipes) {
            if (item is Map) {
              final info =
                  CoreRecipeInfo.fromJson(Map<String, dynamic>.from(item));
              recipesById[info.id] = info;
            }
          }
        }
      }
    }

    final ProbePathSource pathSource;
    if (coreSupportsDesyncApi) {
      pathSource = ProbePathSource.coreNative;
    } else if (tunnelActive && isIos) {
      pathSource = ProbePathSource.viaTunnel;
      notes.add(
        'На iOS при активном туннеле и старой версии ядра пробы идут через текущий маршрут туннеля.',
      );
    } else {
      pathSource = ProbePathSource.directWan;
    }

    final InspectorEngineMode engineMode;
    if (coreSupportsDesyncApi) {
      engineMode = InspectorEngineMode.nativeApi;
    } else if (tunnelActive &&
        runMode != InspectorRunMode.inspectOnly &&
        compatProbe != null) {
      engineMode = InspectorEngineMode.compatRestart;
      notes.add(
        'Локальное ядро не поддерживает /tachyon/desync/sweep: используется совместимый перебор с временным переключением стратегии.',
      );
    } else {
      engineMode = InspectorEngineMode.dartOnly;
    }

    // Фаза 1a: транспортные сигналы протоколов.
    NetworkProbeSignals? signals;
    if (probeProtocols) {
      cancelToken.throwIfCancelled();
      emitProgress(
        InspectorPhase.networkProbes,
        0,
        1,
        'Проверка транспортов TCP/443, UDP/QUIC, STUN и DNS...',
        0.06,
      );
      signals = await runNetworkProbes(
        pathSource: pathSource,
        useCoreDnsCheck: tunnelActive,
        token: cancelToken,
      );
    }

    // Фаза 1b: диагностика каждого домена (ограниченная конкурентность 2).
    final results = List<TargetAuditResult?>.filled(endpoints.length, null);
    var nextIdx = 0;
    var finishedTargets = 0;

    Future<void> worker() async {
      while (true) {
        cancelToken.throwIfCancelled();
        final idx = nextIdx++;
        if (idx >= endpoints.length) return;
        final ep = endpoints[idx];
        final res = coreSupportsDesyncApi
            ? await auditTargetViaCore(ep, token: cancelToken)
            : await auditTargetDirect(
                ep,
                useCoreDnsCheck: tunnelActive,
                token: cancelToken,
              );
        results[idx] = res;
        finishedTargets++;
        final phaseProgress = 0.1 + 0.35 * (finishedTargets / endpoints.length);
        emitProgress(
          InspectorPhase.targetAudit,
          finishedTargets,
          endpoints.length,
          'Инспекция целей [$finishedTargets/${endpoints.length}]: ${ep.host}',
          runMode == InspectorRunMode.inspectOnly
              ? (0.1 + 0.85 * (finishedTargets / endpoints.length))
              : phaseProgress,
        );
        onPartialReport?.call(
          _assembleReport(
            id: reportId,
            runMode: runMode,
            engineMode: engineMode,
            pathSource: pathSource,
            coreSupportsDesyncApi: coreSupportsDesyncApi,
            awaitingTunnelForSweep: false,
            suiteIds: suiteIds,
            customTargets: customTargets,
            stream192k: stream192k,
            targets: results.whereType<TargetAuditResult>().toList(growable: false),
            strategies: const [],
            signals: signals,
            notes: notes,
            elapsedMs: sw.elapsedMilliseconds,
          ),
        );
      }
    }

    final workerCount = min(2, max(1, endpoints.length));
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    final targetReports =
        results.whereType<TargetAuditResult>().toList(growable: false);

    // Запускаем Фазу 2 поверх собранного отчёта.
    final baseReport = _assembleReport(
      id: reportId,
      runMode: runMode,
      engineMode: engineMode,
      pathSource: pathSource,
      coreSupportsDesyncApi: coreSupportsDesyncApi,
      awaitingTunnelForSweep: false,
      suiteIds: suiteIds,
      customTargets: customTargets,
      stream192k: stream192k,
      targets: targetReports,
      strategies: const [],
      signals: signals,
      notes: notes,
      elapsedMs: sw.elapsedMilliseconds,
    );

    return _runPhase2AndFinalize(
      baseReport: baseReport,
      endpoints: endpoints,
      recipesById: recipesById,
      runMode: runMode,
      stream192k: stream192k,
      tunnelActive: tunnelActive,
      compatProbe: compatProbe,
      onProgress: emitProgress,
      onPartialReport: onPartialReport,
      token: cancelToken,
      stopwatch: sw,
    );
  }

  /// Выполняет подбор стратегий поверх уже готового отчёта инспектора (Фаза 2),
  /// например после запуска туннеля пользователем.
  Future<StrategyInspectorReport> runSweepOnExistingReport(
    StrategyInspectorReport existing, {
    required InspectorRunMode runMode,
    required bool stream192k,
    required bool tunnelActive,
    CompatStrategyProbeFn? compatProbe,
    InspectorProgressCallback? onProgress,
    InspectorPartialReportCallback? onPartialReport,
    CancellationToken? token,
  }) async {
    final cancelToken = token ?? CancellationToken();
    final sw = Stopwatch()..start();
    final endpoints = StrategySuites.resolveTargets(
      existing.suites,
      existing.customTargets,
    );

    void emitProgress(
      InspectorPhase phase,
      int step,
      int total,
      String message,
      double fraction,
    ) {
      onProgress?.call(StrategyInspectorProgress(
        phase: phase,
        step: step,
        total: total,
        message: message,
        fraction: fraction.clamp(0.0, 1.0),
      ));
    }

    var coreSupportsDesyncApi = false;
    final recipesById = Map<int, CoreRecipeInfo>.from(defaultCoreRecipesCatalog);
    if (tunnelActive) {
      final capRes = await clashRequest(
        'GET',
        '/tachyon/desync/domains?include_recipes=1',
        timeout: const Duration(milliseconds: 2500),
        token: cancelToken,
      );
      if (capRes.isOk && capRes.json != null) {
        coreSupportsDesyncApi = true;
        final rawRecipes = capRes.json!['recipes'];
        if (rawRecipes is List) {
          for (final item in rawRecipes) {
            if (item is Map) {
              final info =
                  CoreRecipeInfo.fromJson(Map<String, dynamic>.from(item));
              recipesById[info.id] = info;
            }
          }
        }
      }
    }

    final engineMode = coreSupportsDesyncApi
        ? InspectorEngineMode.nativeApi
        : ((tunnelActive && compatProbe != null)
            ? InspectorEngineMode.compatRestart
            : InspectorEngineMode.dartOnly);

    final updatedBase = StrategyInspectorReport(
      id: existing.id,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      networkType: networkType.isNotEmpty ? networkType : existing.networkType,
      coreVersion: coreVersion.isNotEmpty ? coreVersion : existing.coreVersion,
      runMode: runMode,
      engineMode: engineMode,
      pathSource: coreSupportsDesyncApi
          ? ProbePathSource.coreNative
          : existing.pathSource,
      rawSocketsLikelyAvailable: rawSocketsLikelyAvailable,
      coreSupportsDesyncApi: coreSupportsDesyncApi,
      awaitingTunnelForSweep: false,
      suites: existing.suites,
      customTargets: existing.customTargets,
      stream192k: stream192k,
      verdict: existing.verdict,
      totalTargets: existing.totalTargets,
      okPlain: existing.okPlain,
      solvedByDesync: 0,
      needsTunnel: existing.needsTunnel,
      skippedDns: existing.skippedDns,
      quicAction: existing.quicAction,
      requiresTunnel: existing.requiresTunnel,
      dnsIssueHosts: existing.dnsIssueHosts,
      targets: existing.targets
          .map((t) => t.status == TargetAuditStatus.solvedByDesync
              ? t.copyWith(status: TargetAuditStatus.needsTunnel)
              : t)
          .toList(growable: false),
      networkSignals: existing.networkSignals,
      notes: existing.notes,
    );

    return _runPhase2AndFinalize(
      baseReport: updatedBase,
      endpoints: endpoints,
      recipesById: recipesById,
      runMode: runMode,
      stream192k: stream192k,
      tunnelActive: tunnelActive,
      compatProbe: compatProbe,
      onProgress: emitProgress,
      onPartialReport: onPartialReport,
      token: cancelToken,
      stopwatch: sw,
    );
  }

  Future<StrategyInspectorReport> _runPhase2AndFinalize({
    required StrategyInspectorReport baseReport,
    required List<StrategyTargetEndpoint> endpoints,
    required Map<int, CoreRecipeInfo> recipesById,
    required InspectorRunMode runMode,
    required bool stream192k,
    required bool tunnelActive,
    required CompatStrategyProbeFn? compatProbe,
    required void Function(InspectorPhase, int, int, String, double) onProgress,
    required InspectorPartialReportCallback? onPartialReport,
    required CancellationToken token,
    required Stopwatch stopwatch,
  }) async {
    final notes = List<String>.from(baseReport.notes);
    var targets = List<TargetAuditResult>.from(baseReport.targets);
    final eligible = targets.where(isTargetEligibleForDesync).toList();
    var strategies = <StrategyCandidateResult>[];
    TtlCalibrationResult? ttlCalibration;
    var awaitingTunnelForSweep = false;
    var engineMode = baseReport.engineMode;
    var coreSupportsDesyncApi = baseReport.coreSupportsDesyncApi;

    if (runMode != InspectorRunMode.inspectOnly && eligible.isNotEmpty) {
      if (!tunnelActive) {
        awaitingTunnelForSweep = true;
        notes.add(
          'Туннель остановлен: диагностика пути выполнена. Запустите туннель для активного подбора стратегий Desync.',
        );
      } else if (coreSupportsDesyncApi) {
        final anchor = _pickAnchorTarget(eligible);
        final anchorEp = _endpointFor(endpoints, anchor.host);
        final queue = buildPrioritizedRecipeQueue(
          eligible,
          runMode,
          includeRawFirst: rawSocketsLikelyAvailable,
        );
        final accumulators = <String, _CandidateAccumulator>{};
        var fellBack404 = false;

        // Батчи <= 4 рецептов, чтобы укладываться в серверный лимит 35s и быстро реагировать на отмену.
        const batchSize = 4;
        final totalBatches = (queue.length + batchSize - 1) ~/ batchSize;
        for (var b = 0; b < totalBatches; b++) {
          token.throwIfCancelled();
          final start = b * batchSize;
          final batchIds =
              queue.sublist(start, min(start + batchSize, queue.length));
          onProgress(
            InspectorPhase.strategySweep,
            b + 1,
            totalBatches,
            'Подбор рецептов на ${anchor.host} [пакет ${b + 1}/$totalBatches]...',
            0.46 + 0.30 * ((b + 1) / max(1, totalBatches)),
          );

          final sweepRes = await clashRequest(
            'POST',
            '/tachyon/desync/sweep',
            body: {
              'host': anchor.host,
              'port': anchor.port,
              'path': anchorEp.path,
              'timeout_ms': 2200,
              'stream_192k': false,
              'recipe_ids': batchIds,
            },
            timeout: const Duration(seconds: 25),
            token: token,
          );

          if (sweepRes.isNotFound) {
            fellBack404 = true;
            coreSupportsDesyncApi = false;
            break;
          }
          if (!sweepRes.isOk || sweepRes.json == null) continue;

          final rawResults = sweepRes.json!['results'];
          if (rawResults is List) {
            for (final item in rawResults) {
              if (item is! Map) continue;
              _recordSweepResult(
                accumulators,
                recipesById,
                anchor.host,
                Map<String, dynamic>.from(item),
                is192k: false,
              );
            }
          }

          strategies = rankStrategyCandidates(
            accumulators.values.map((a) => a.build()).toList(),
          );
          onPartialReport?.call(
            _assembleReport(
              id: baseReport.id,
              runMode: runMode,
              engineMode: engineMode,
              pathSource: baseReport.pathSource,
              coreSupportsDesyncApi: coreSupportsDesyncApi,
              awaitingTunnelForSweep: false,
              suiteIds: baseReport.suites,
              customTargets: baseReport.customTargets,
              stream192k: stream192k,
              targets: targets,
              strategies: strategies,
              signals: baseReport.networkSignals,
              notes: notes,
              elapsedMs: stopwatch.elapsedMilliseconds,
            ),
          );
        }

        if (!fellBack404) {
          // Фаза кросс-валидации топ-3 стратегий на остальных проблемных доменах
          // + потоковая 192K-проверка якорного домена при необходимости.
          final topCandidates = strategies.where((s) => s.recipeId != null).toList();
          final verifyIds = <int>[
            for (final c in topCandidates.where((s) => s.ok).take(3)) c.recipeId!,
          ];
          if (verifyIds.isEmpty) {
            verifyIds.addAll(
              topCandidates.take(2).map((c) => c.recipeId!),
            );
          }

          final otherTargets = eligible
              .where((t) => t.host != anchor.host)
              .take(runMode == InspectorRunMode.deep ? 8 : 4)
              .toList();

          final crossChecks = <({TargetAuditResult target, int recipeId, bool use192k})>[
            if (stream192k || anchor.isStreaming)
              for (final id in verifyIds.where((rid) =>
                  accumulators['r:$rid']?.passedHosts.contains(anchor.host) ==
                  true))
                (target: anchor, recipeId: id, use192k: true),
            for (final t in otherTargets)
              for (final id in verifyIds)
                (
                  target: t,
                  recipeId: id,
                  use192k: stream192k || t.isStreaming,
                ),
          ];

          for (var i = 0; i < crossChecks.length; i++) {
            token.throwIfCancelled();
            final item = crossChecks[i];
            final ep = _endpointFor(endpoints, item.target.host);
            onProgress(
              InspectorPhase.crossVerify,
              i + 1,
              crossChecks.length,
              'Кросс-проверка #${item.recipeId} на ${item.target.host}...',
              0.78 + 0.14 * ((i + 1) / max(1, crossChecks.length)),
            );

            final probeRes = await clashRequest(
              'POST',
              '/tachyon/desync/probe',
              body: {
                'host': item.target.host,
                'port': item.target.port,
                'path': ep.path,
                'recipe_id': item.recipeId,
                'stream_192k': item.use192k,
                'timeout_ms': 2600,
              },
              timeout: const Duration(seconds: 12),
              token: token,
            );
            if (!probeRes.isOk || probeRes.json == null) continue;
            final outcome = probeRes.json!['outcome'];
            if (outcome is! Map) continue;
            final outcomeMap = Map<String, dynamic>.from(outcome);
            _recordSweepResult(
              accumulators,
              recipesById,
              item.target.host,
              {
                'recipe_id': item.recipeId,
                ...outcomeMap,
              },
              is192k: item.use192k,
            );
          }

          strategies = rankStrategyCandidates(
            accumulators.values.map((a) => a.build()).toList(),
          );
          targets = _applyStrategiesToTargets(targets, strategies);

          final best = strategies.where((s) => s.ok).firstOrNull;
          final needTtlCal = (runMode == InspectorRunMode.deep &&
                  eligible.isNotEmpty) ||
              (best != null &&
                  best.fooling == 'autottl' &&
                  anchor.dpiHops == null);
          if (needTtlCal) {
            token.throwIfCancelled();
            onProgress(
              InspectorPhase.ttlCalibration,
              1,
              1,
              'Калибровка рабочей границы TTL для ${anchor.host}...',
              0.94,
            );
            final ttlRes = await clashRequest(
              'POST',
              '/tachyon/desync/calibrate-ttl',
              body: {
                'host': anchor.host,
                'port': anchor.port,
                'timeout_ms': 2200,
              },
              timeout: const Duration(seconds: 22),
              token: token,
            );
            if (ttlRes.isOk &&
                ttlRes.json != null &&
                ttlRes.json!['report'] is Map) {
              final rawTtl = Map<String, dynamic>.from(
                ttlRes.json!['report'] as Map,
              );
              ttlCalibration = TtlCalibrationResult(
                domain: (rawTtl['domain'] as String?) ?? anchor.host,
                resolvedIp: (rawTtl['resolved_ip'] as String?) ?? '',
                optimalTtl: (rawTtl['optimal_ttl'] as num?)?.toInt() ?? 0,
                minWorkingTtl: (rawTtl['min_working_ttl'] as num?)?.toInt(),
                maxWorkingTtl: (rawTtl['max_working_ttl'] as num?)?.toInt(),
                summary: (rawTtl['summary'] as String?) ?? '',
              );
            }
          }
        } else if (compatProbe != null) {
          engineMode = InspectorEngineMode.compatRestart;
          strategies = await _runCompatSweep(
            eligible: eligible,
            runMode: runMode,
            compatProbe: compatProbe,
            onProgress: onProgress,
            token: token,
          );
          targets = _applyStrategiesToTargets(targets, strategies);
        }
      } else if (compatProbe != null) {
        engineMode = InspectorEngineMode.compatRestart;
        strategies = await _runCompatSweep(
          eligible: eligible,
          runMode: runMode,
          compatProbe: compatProbe,
          onProgress: onProgress,
          token: token,
        );
        targets = _applyStrategiesToTargets(targets, strategies);
      }
    }

    stopwatch.stop();
    onProgress(
      InspectorPhase.done,
      1,
      1,
      'Готово',
      1.0,
    );

    return _assembleReport(
      id: baseReport.id,
      runMode: runMode,
      engineMode: engineMode,
      pathSource: baseReport.pathSource,
      coreSupportsDesyncApi: coreSupportsDesyncApi,
      awaitingTunnelForSweep: awaitingTunnelForSweep,
      suiteIds: baseReport.suites,
      customTargets: baseReport.customTargets,
      stream192k: stream192k,
      targets: targets,
      strategies: strategies,
      signals: baseReport.networkSignals,
      ttlCalibration: ttlCalibration,
      notes: notes,
      elapsedMs: stopwatch.elapsedMilliseconds,
    );
  }

  Future<List<StrategyCandidateResult>> _runCompatSweep({
    required List<TargetAuditResult> eligible,
    required InspectorRunMode runMode,
    required CompatStrategyProbeFn compatProbe,
    required void Function(InspectorPhase, int, int, String, double) onProgress,
    required CancellationToken token,
  }) async {
    const compatCandidates = <({
      String preset,
      String fooling,
      String label,
      bool tlsrecFirst,
    })>[
      (
        preset: 'tlsrec',
        fooling: 'md5',
        label: 'TLS Record Split (SNI)',
        tlsrecFirst: true,
      ),
      (
        preset: 'multi_split',
        fooling: 'autottl',
        label: 'Multi-Split (AutoTTL)',
        tlsrecFirst: false,
      ),
      (
        preset: 'split',
        fooling: 'autottl',
        label: 'Split (AutoTTL)',
        tlsrecFirst: false,
      ),
      (
        preset: 'oob',
        fooling: 'autottl',
        label: 'OOB URG Split',
        tlsrecFirst: false,
      ),
      (
        preset: 'fake_split',
        fooling: 'autottl',
        label: 'Fake + Split (AutoTTL)',
        tlsrecFirst: false,
      ),
      (
        preset: 'fake_disorder',
        fooling: 'autottl',
        label: 'Fake + Disorder (AutoTTL)',
        tlsrecFirst: false,
      ),
      (
        preset: 'fake_disorder',
        fooling: 'md5_badack',
        label: 'Fake + Disorder (MD5+BadACK)',
        tlsrecFirst: false,
      ),
      (
        preset: 'multi_disorder',
        fooling: 'autottl',
        label: 'Multi-Disorder (AutoTTL)',
        tlsrecFirst: false,
      ),
    ];

    final maxCandidates = runMode == InspectorRunMode.deep ? 8 : 6;
    final list = await compatProbe(
      targets: eligible.take(3).toList(growable: false),
      candidates: compatCandidates.take(maxCandidates).toList(growable: false),
      onProgress: (p) => onProgress(
        p.phase,
        p.step,
        p.total,
        p.message,
        p.fraction,
      ),
      token: token,
    );
    return rankStrategyCandidates(list);
  }

  static TargetAuditResult _pickAnchorTarget(List<TargetAuditResult> eligible) {
    for (final t in eligible) {
      if (t.blockType == 'sni_cap_16k') return t;
    }
    for (final t in eligible) {
      if (t.isStreaming) return t;
    }
    for (final t in eligible) {
      if (t.blockType == 'sni_rst') return t;
    }
    return eligible.first;
  }

  static StrategyTargetEndpoint _endpointFor(
    List<StrategyTargetEndpoint> endpoints,
    String host,
  ) {
    for (final ep in endpoints) {
      if (ep.host == host) return ep;
    }
    return StrategyTargetEndpoint(host: host);
  }

  static void _recordSweepResult(
    Map<String, _CandidateAccumulator> map,
    Map<int, CoreRecipeInfo> recipesById,
    String host,
    Map<String, dynamic> item, {
    required bool is192k,
  }) {
    final recipeId = (item['recipe_id'] as num?)?.toInt();
    if (recipeId == null) return;
    final info = recipesById[recipeId];
    final rawMode = (item['mode'] as String?) ?? info?.mode ?? '';
    final rawFooling = (item['fooling'] as String?) ?? info?.fooling ?? '';
    final key = 'r:$recipeId';

    final acc = map.putIfAbsent(
      key,
      () => _CandidateAccumulator(
        key: key,
        recipeId: recipeId,
        preset: normalizeCoreDesyncPreset(rawMode),
        fooling: normalizeCoreDesyncFooling(rawFooling),
        tlsrecFirst: info?.tlsrecFirst ?? false,
        splitPos: info?.splitPos ?? '',
        label: (info != null && info.label.isNotEmpty)
            ? info.label
            : '#$recipeId $rawMode / $rawFooling',
        rawMode: rawMode,
        rawFooling: rawFooling,
      ),
    );

    final ok = item['ok'] == true;
    final verified32k = item['verified_32k'] == true;
    final rttMs = (item['rtt_ms'] as num?)?.toInt() ?? 0;
    final bps = (item['goodput_bps'] as num?)?.toInt() ?? 0;
    final detail = (item['detail'] as String?) ?? '';

    acc.recordHost(
      host: host,
      ok: ok,
      verified32k: verified32k,
      verified192k: ok && is192k,
      rttMs: rttMs,
      goodputBps: bps,
      detail: detail,
    );
  }

  static List<TargetAuditResult> _applyStrategiesToTargets(
    List<TargetAuditResult> targets,
    List<StrategyCandidateResult> rankedStrategies,
  ) {
    return targets.map((t) {
      if (!isTargetEligibleForDesync(t)) return t;
      StrategyCandidateResult? solver;
      for (final s in rankedStrategies) {
        if (s.passedHosts.contains(t.host)) {
          solver = s;
          break;
        }
      }
      if (solver != null) {
        return t.copyWith(
          status: TargetAuditStatus.solvedByDesync,
          solvedByRecipeId: solver.recipeId,
          solvedByLabel: solver.label,
          solvedKbps: (solver.avgGoodputBps * 8) ~/ 1000,
          verified32k: solver.verified32kCount > 0,
        );
      }
      return t.copyWith(status: TargetAuditStatus.needsTunnel);
    }).toList(growable: false);
  }

  StrategyInspectorReport _assembleReport({
    required String id,
    required InspectorRunMode runMode,
    required InspectorEngineMode engineMode,
    required ProbePathSource pathSource,
    required bool coreSupportsDesyncApi,
    required bool awaitingTunnelForSweep,
    required List<String> suiteIds,
    required String customTargets,
    required bool stream192k,
    required List<TargetAuditResult> targets,
    required List<StrategyCandidateResult> strategies,
    required NetworkProbeSignals? signals,
    TtlCalibrationResult? ttlCalibration,
    required List<String> notes,
    required int elapsedMs,
  }) {
    final ranked = rankStrategyCandidates(strategies);
    final (best, secondary) = pickBestAndSecondary(ranked);

    final okPlain =
        targets.where((t) => t.status == TargetAuditStatus.okPlain).length;
    final solvedByDesync =
        targets.where((t) => t.status == TargetAuditStatus.solvedByDesync).length;
    final needsTunnel =
        targets.where((t) => t.status == TargetAuditStatus.needsTunnel).length;
    final skippedDns =
        targets.where((t) => t.status == TargetAuditStatus.skippedDns).length;

    final requiresTunnelSet = <String>{};
    final requiresTunnel = <String>[];
    final dnsIssueHosts = <String>[];
    var anyQuicBlockedOnProblemHost = false;

    for (final t in targets) {
      if (t.status == TargetAuditStatus.needsTunnel) {
        final rootDomain = extractEtldPlusOne(t.host);
        if (rootDomain.isNotEmpty && requiresTunnelSet.add(rootDomain)) {
          requiresTunnel.add(rootDomain);
        }
      }
      if (t.dnsStatus == 'mismatch' || t.dnsStatus == 'bogon') {
        dnsIssueHosts.add(t.host);
      }
      if (t.status != TargetAuditStatus.okPlain &&
          (t.quicStatus == 'timeout' || t.quicStatus == 'unreachable')) {
        anyQuicBlockedOnProblemHost = true;
      }
    }

    final quicAction =
        anyQuicBlockedOnProblemHost ? 'reject_quic_udp_443' : 'keep_default';
    final verdict = computeDesyncVerdict(
      targets: targets,
      rawAvailable: rawSocketsLikelyAvailable,
    );

    NetworkProbeSignals? enrichedSignals = signals;
    var protocolTop = const <ProtocolRecommendation>[];
    if (signals != null) {
      final had16k = targets.any(
        (t) => t.blockType.contains('16k'),
      );
      final hadSni = targets.any(
        (t) => t.blockType.contains('sni') || t.blockType.contains('rst'),
      );
      final hadQuic = targets.any(
        (t) => t.quicStatus == 'timeout' || t.quicStatus == 'unreachable',
      );
      final hadIp = targets.any(
        (t) => t.blockType == 'ip_block' || t.blockType == 'ip_throttle_16k',
      );
      enrichedSignals = signals.copyWith(
        auditHad16kCap: signals.auditHad16kCap || had16k,
        auditHadSniFilter: signals.auditHadSniFilter || hadSni,
        auditHadQuicBlock: signals.auditHadQuicBlock || hadQuic,
        auditHadIpBlock: signals.auditHadIpBlock || hadIp,
      );
      protocolTop = scoreProtocols(enrichedSignals);
    }

    return StrategyInspectorReport(
      id: id,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      networkType: networkType,
      coreVersion: coreVersion,
      runMode: runMode,
      engineMode: engineMode,
      pathSource: pathSource,
      rawSocketsLikelyAvailable: rawSocketsLikelyAvailable,
      coreSupportsDesyncApi: coreSupportsDesyncApi,
      awaitingTunnelForSweep: awaitingTunnelForSweep,
      suites: suiteIds,
      customTargets: customTargets,
      stream192k: stream192k,
      verdict: verdict,
      totalTargets: targets.length,
      okPlain: okPlain,
      solvedByDesync: solvedByDesync,
      needsTunnel: needsTunnel,
      skippedDns: skippedDns,
      bestStrategy: best,
      secondaryStrategy: secondary,
      quicAction: quicAction,
      requiresTunnel: requiresTunnel,
      dnsIssueHosts: dnsIssueHosts,
      ttlCalibration: ttlCalibration,
      targets: targets,
      strategies: ranked,
      networkSignals: enrichedSignals,
      protocolTop: protocolTop,
      notes: notes,
      elapsedMs: elapsedMs,
    );
  }
}

class _CandidateAccumulator {
  _CandidateAccumulator({
    required this.key,
    required this.recipeId,
    required this.preset,
    required this.fooling,
    required this.tlsrecFirst,
    required this.splitPos,
    required this.label,
    required this.rawMode,
    required this.rawFooling,
  });

  final String key;
  final int? recipeId;
  final String preset;
  final String fooling;
  final bool tlsrecFirst;
  final String splitPos;
  final String label;
  final String rawMode;
  final String rawFooling;

  final Map<String, _HostProbeRecord> _hosts = {};

  List<String> get passedHosts => [
        for (final entry in _hosts.entries)
          if (entry.value.ok) entry.key,
      ];

  void recordHost({
    required String host,
    required bool ok,
    required bool verified32k,
    required bool verified192k,
    required int rttMs,
    required int goodputBps,
    required String detail,
  }) {
    final prev = _hosts[host];
    // Кросс-проверка 192K для якорного домена уточняет результат первичного 32K.
    _hosts[host] = _HostProbeRecord(
      ok: ok,
      verified32k: verified32k || ((prev?.verified32k ?? false) && ok),
      verified192k: verified192k || ((prev?.verified192k ?? false) && ok),
      rttMs: rttMs > 0 ? rttMs : (prev?.rttMs ?? 0),
      goodputBps: goodputBps > 0 ? goodputBps : (prev?.goodputBps ?? 0),
      detail: detail.isNotEmpty ? detail : (prev?.detail ?? ''),
    );
  }

  StrategyCandidateResult build() {
    final passed = <String>[];
    final failed = <String>[];
    var v32 = 0;
    var v192 = 0;
    var rttSum = 0;
    var rttCount = 0;
    var bpsSum = 0;
    var bpsCount = 0;
    var sampleDetail = '';

    for (final entry in _hosts.entries) {
      final r = entry.value;
      if (r.ok) {
        passed.add(entry.key);
        if (r.verified32k) v32++;
        if (r.verified192k) v192++;
        if (r.rttMs > 0) {
          rttSum += r.rttMs;
          rttCount++;
        }
        if (r.goodputBps > 0) {
          bpsSum += r.goodputBps;
          bpsCount++;
        }
      } else {
        failed.add(entry.key);
      }
      if (sampleDetail.isEmpty && r.detail.isNotEmpty) {
        sampleDetail = r.detail;
      }
    }

    return StrategyCandidateResult(
      key: key,
      recipeId: recipeId,
      preset: preset,
      fooling: fooling,
      tlsrecFirst: tlsrecFirst,
      splitPos: splitPos,
      label: label,
      rawMode: rawMode,
      rawFooling: rawFooling,
      passedHosts: passed,
      failedHosts: failed,
      verified32kCount: v32,
      verified192kCount: v192,
      avgRttMs: rttCount > 0 ? (rttSum ~/ rttCount) : 0,
      avgGoodputBps: bpsCount > 0 ? (bpsSum ~/ bpsCount) : 0,
      sampleDetail: sampleDetail,
    );
  }
}

class _HostProbeRecord {
  const _HostProbeRecord({
    required this.ok,
    required this.verified32k,
    required this.verified192k,
    required this.rttMs,
    required this.goodputBps,
    required this.detail,
  });

  final bool ok;
  final bool verified32k;
  final bool verified192k;
  final int rttMs;
  final int goodputBps;
  final String detail;
}
