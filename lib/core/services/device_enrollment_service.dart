import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'core_bridge.dart';
import 'device_enroll_crypto.dart';

const String _vaultKeyIdentity = 'tachyon_device_identity_v1';
const String _vaultKeySession = 'tachyon_device_session_v1';
const String _vaultKeyPending = 'tachyon_device_pending_v1';

class DeviceHttpResponse {
  const DeviceHttpResponse({required this.statusCode, required this.body});

  final int statusCode;
  final String body;
}

typedef DeviceHttpExecutor = Future<DeviceHttpResponse> Function(
  String method,
  Uri url,
  Map<String, String> headers,
  String? body,
);

class DeviceIdentity {
  const DeviceIdentity({
    required this.signPrivB64,
    required this.signPubB64,
    required this.encPrivB64,
    required this.encPubB64,
    required this.keyThumbprint,
  });

  final String signPrivB64;
  final String signPubB64;
  final String encPrivB64;
  final String encPubB64;
  final String keyThumbprint;

  Uint8List get signPrivBytes => base64UrlNoPadDecode(signPrivB64);
  Uint8List get signPubBytes => base64UrlNoPadDecode(signPubB64);
  Uint8List get encPrivBytes => base64UrlNoPadDecode(encPrivB64);
  Uint8List get encPubBytes => base64UrlNoPadDecode(encPubB64);

  static DeviceIdentity generate([Random? rng]) {
    final signKp = generateP256KeyPair(rng);
    final encKp = generateX25519KeyPair(rng);
    return DeviceIdentity(
      signPrivB64: base64UrlNoPadEncode(signKp.privateKey),
      signPubB64: signKp.spkiB64,
      encPrivB64: base64UrlNoPadEncode(encKp.privateKey),
      encPubB64: base64UrlNoPadEncode(encKp.publicKey),
      keyThumbprint: signKp.keyThumbprint,
    );
  }

  Map<String, dynamic> toJson() => {
        'v': 1,
        'sign_priv_b64': signPrivB64,
        'sign_pub_b64': signPubB64,
        'enc_priv_b64': encPrivB64,
        'enc_pub_b64': encPubB64,
        'key_thumbprint': keyThumbprint,
      };

  static DeviceIdentity? fromJson(Map<String, dynamic> json) {
    final sp = json['sign_priv_b64']?.toString().trim() ?? '';
    final spub = json['sign_pub_b64']?.toString().trim() ?? '';
    final ep = json['enc_priv_b64']?.toString().trim() ?? '';
    final epub = json['enc_pub_b64']?.toString().trim() ?? '';
    final jkt = json['key_thumbprint']?.toString().trim() ?? '';
    if (sp.isEmpty || spub.isEmpty || ep.isEmpty || epub.isEmpty || jkt.isEmpty) {
      return null;
    }
    try {
      final signPriv = base64UrlNoPadDecode(sp);
      final signPub = base64UrlNoPadDecode(spub);
      final encPriv = base64UrlNoPadDecode(ep);
      final encPub = base64UrlNoPadDecode(epub);
      if (signPriv.length != 32 ||
          !isValidP256Spki(signPub) ||
          encPriv.length != 32 ||
          encPub.length != 32 ||
          isAllZero(encPub)) {
        return null;
      }
      return DeviceIdentity(
        signPrivB64: sp,
        signPubB64: spub,
        encPrivB64: ep,
        encPubB64: epub,
        keyThumbprint: jkt,
      );
    } catch (_) {
      return null;
    }
  }
}

class EnrolledDeviceSession {
  const EnrolledDeviceSession({
    required this.deviceId,
    required this.subId,
    this.subRemark = '',
    this.accessToken = '',
    this.panelUrl = '',
    this.botUsername = '',
    required this.panelPubKey,
    required this.panelFp,
    this.deliveryMode = deliveryModeHttpsTgFallback,
    this.installedVersion = 0,
    this.lastBundleId = '',
    this.lastSyncAt = 0,
    this.lastSyncChannel = '',
    this.subExpiresAt = 0,
    this.credentialsExpiresAt = 0,
    this.sharedCredentialProtocols = const [],
    this.pendingHttpsAck = false,
    this.status = 'active',
  });

  final String deviceId;
  final String subId;
  final String subRemark;
  final String accessToken;
  final String panelUrl;
  final String botUsername;
  final String panelPubKey;
  final String panelFp;
  final String deliveryMode;
  final int installedVersion;
  final String lastBundleId;
  final int lastSyncAt;
  final String lastSyncChannel;
  final int subExpiresAt;
  final int credentialsExpiresAt;
  final List<String> sharedCredentialProtocols;
  final bool pendingHttpsAck;
  final String status;

  bool get canUseHttps =>
      panelUrl.trim().isNotEmpty &&
      accessToken.trim().isNotEmpty &&
      normalizeDeliveryMode(deliveryMode) != deliveryModeTgOnly;

  EnrolledDeviceSession copyWith({
    String? deviceId,
    String? subId,
    String? subRemark,
    String? accessToken,
    String? panelUrl,
    String? botUsername,
    String? panelPubKey,
    String? panelFp,
    String? deliveryMode,
    int? installedVersion,
    String? lastBundleId,
    int? lastSyncAt,
    String? lastSyncChannel,
    int? subExpiresAt,
    int? credentialsExpiresAt,
    List<String>? sharedCredentialProtocols,
    bool? pendingHttpsAck,
    String? status,
  }) =>
      EnrolledDeviceSession(
        deviceId: deviceId ?? this.deviceId,
        subId: subId ?? this.subId,
        subRemark: subRemark ?? this.subRemark,
        accessToken: accessToken ?? this.accessToken,
        panelUrl: panelUrl ?? this.panelUrl,
        botUsername: botUsername ?? this.botUsername,
        panelPubKey: panelPubKey ?? this.panelPubKey,
        panelFp: panelFp ?? this.panelFp,
        deliveryMode: deliveryMode ?? this.deliveryMode,
        installedVersion: installedVersion ?? this.installedVersion,
        lastBundleId: lastBundleId ?? this.lastBundleId,
        lastSyncAt: lastSyncAt ?? this.lastSyncAt,
        lastSyncChannel: lastSyncChannel ?? this.lastSyncChannel,
        subExpiresAt: subExpiresAt ?? this.subExpiresAt,
        credentialsExpiresAt: credentialsExpiresAt ?? this.credentialsExpiresAt,
        sharedCredentialProtocols: sharedCredentialProtocols ?? this.sharedCredentialProtocols,
        pendingHttpsAck: pendingHttpsAck ?? this.pendingHttpsAck,
        status: status ?? this.status,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'device_id': deviceId,
        'sub_id': subId,
        'sub_remark': subRemark,
        'access_token': accessToken,
        'panel_url': panelUrl,
        'bot_username': botUsername,
        'panel_pub_key': panelPubKey,
        'panel_fp': panelFp,
        'delivery_mode': deliveryMode,
        'installed_version': installedVersion,
        'last_bundle_id': lastBundleId,
        'last_sync_at': lastSyncAt,
        'last_sync_channel': lastSyncChannel,
        'sub_expires_at': subExpiresAt,
        'credentials_expires_at': credentialsExpiresAt,
        'shared_credential_protocols': sharedCredentialProtocols,
        'pending_https_ack': pendingHttpsAck,
        'status': status,
      };

  static EnrolledDeviceSession? fromJson(Map<String, dynamic> json) {
    final deviceId = json['device_id']?.toString().trim() ?? '';
    final panelPubKey = json['panel_pub_key']?.toString().trim() ?? '';
    final panelFp = json['panel_fp']?.toString().trim() ?? '';
    if (deviceId.isEmpty || panelPubKey.isEmpty || panelFp.isEmpty) {
      return null;
    }
    return EnrolledDeviceSession(
      deviceId: deviceId,
      subId: json['sub_id']?.toString().trim() ?? '',
      subRemark: json['sub_remark']?.toString().trim() ?? '',
      accessToken: json['access_token']?.toString().trim() ?? '',
      panelUrl: json['panel_url']?.toString().trim() ?? '',
      botUsername: json['bot_username']?.toString().trim() ?? '',
      panelPubKey: panelPubKey,
      panelFp: panelFp,
      deliveryMode: normalizeDeliveryMode(json['delivery_mode']?.toString() ?? ''),
      installedVersion: (json['installed_version'] as num?)?.toInt() ?? 0,
      lastBundleId: json['last_bundle_id']?.toString().trim() ?? '',
      lastSyncAt: (json['last_sync_at'] as num?)?.toInt() ?? 0,
      lastSyncChannel: json['last_sync_channel']?.toString().trim() ?? '',
      subExpiresAt: (json['sub_expires_at'] as num?)?.toInt() ?? 0,
      credentialsExpiresAt: (json['credentials_expires_at'] as num?)?.toInt() ?? 0,
      sharedCredentialProtocols: [
        if (json['shared_credential_protocols'] is List)
          for (final item in json['shared_credential_protocols'] as List)
            if (item != null && item.toString().trim().isNotEmpty) item.toString().trim(),
      ],
      pendingHttpsAck: json['pending_https_ack'] == true,
      status: json['status']?.toString().trim() ?? 'active',
    );
  }
}

class PendingEnrollmentState {
  const PendingEnrollmentState({
    required this.mode,
    required this.requestId,
    required this.userCode,
    required this.nonceB64,
    this.panelUrl = '',
    this.botUsername = '',
    this.panelPubKey = '',
    this.panelFp = '',
    this.deliveryMode = deliveryModeHttpsTgFallback,
    this.inviteToken = '',
    this.expiresAt = 0,
    this.tgDeepLink = '',
    this.status = 'pending',
  });

  final String mode;
  final String requestId;
  final String userCode;
  final String nonceB64;
  final String panelUrl;
  final String botUsername;
  final String panelPubKey;
  final String panelFp;
  final String deliveryMode;
  final String inviteToken;
  final int expiresAt;
  final String tgDeepLink;
  final String status;

  String get formattedCode => formatUserCode(userCode);

  PendingEnrollmentState copyWith({
    String? mode,
    String? requestId,
    String? userCode,
    String? nonceB64,
    String? panelUrl,
    String? botUsername,
    String? panelPubKey,
    String? panelFp,
    String? deliveryMode,
    String? inviteToken,
    int? expiresAt,
    String? tgDeepLink,
    String? status,
  }) =>
      PendingEnrollmentState(
        mode: mode ?? this.mode,
        requestId: requestId ?? this.requestId,
        userCode: userCode ?? this.userCode,
        nonceB64: nonceB64 ?? this.nonceB64,
        panelUrl: panelUrl ?? this.panelUrl,
        botUsername: botUsername ?? this.botUsername,
        panelPubKey: panelPubKey ?? this.panelPubKey,
        panelFp: panelFp ?? this.panelFp,
        deliveryMode: deliveryMode ?? this.deliveryMode,
        inviteToken: inviteToken ?? this.inviteToken,
        expiresAt: expiresAt ?? this.expiresAt,
        tgDeepLink: tgDeepLink ?? this.tgDeepLink,
        status: status ?? this.status,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'mode': mode,
        'request_id': requestId,
        'user_code': userCode,
        'nonce_b64': nonceB64,
        'panel_url': panelUrl,
        'bot_username': botUsername,
        'panel_pub_key': panelPubKey,
        'panel_fp': panelFp,
        'delivery_mode': deliveryMode,
        'invite_token': inviteToken,
        'expires_at': expiresAt,
        'tg_deep_link': tgDeepLink,
        'status': status,
      };

  static PendingEnrollmentState? fromJson(Map<String, dynamic> json) {
    final requestId = json['request_id']?.toString().trim() ?? '';
    final nonceB64 = json['nonce_b64']?.toString().trim() ?? '';
    if (requestId.isEmpty || nonceB64.isEmpty) return null;
    return PendingEnrollmentState(
      mode: json['mode']?.toString().trim() ?? 'online',
      requestId: requestId,
      userCode: json['user_code']?.toString().trim() ?? '',
      nonceB64: nonceB64,
      panelUrl: json['panel_url']?.toString().trim() ?? '',
      botUsername: json['bot_username']?.toString().trim() ?? '',
      panelPubKey: json['panel_pub_key']?.toString().trim() ?? '',
      panelFp: json['panel_fp']?.toString().trim() ?? '',
      deliveryMode: normalizeDeliveryMode(json['delivery_mode']?.toString() ?? ''),
      inviteToken: json['invite_token']?.toString().trim() ?? '',
      expiresAt: (json['expires_at'] as num?)?.toInt() ?? 0,
      tgDeepLink: json['tg_deep_link']?.toString().trim() ?? '',
      status: json['status']?.toString().trim() ?? 'pending',
    );
  }
}

class InvitePayload {
  const InvitePayload({
    required this.version,
    required this.type,
    required this.panelUrl,
    required this.botUsername,
    required this.token,
    required this.panelPubKey,
    required this.panelFp,
    required this.deliveryMode,
    this.expiresAt = 0,
  });

  final int version;
  final String type;
  final String panelUrl;
  final String botUsername;
  final String token;
  final String panelPubKey;
  final String panelFp;
  final String deliveryMode;
  final int expiresAt;

  String? get telegramInviteLink {
    final bot = botUsername.replaceFirst(RegExp(r'^@+'), '').trim();
    if (bot.isEmpty || token.trim().isEmpty) return null;
    return 'https://t.me/$bot?start=inv_${token.trim()}';
  }

  static InvitePayload decode(String raw) {
    final trimmed = raw.trim();
    final lower = trimmed.toLowerCase();
    String? rest;
    String expectedType = '';
    if (lower.startsWith('tachyon://invite/')) {
      rest = trimmed.substring('tachyon://invite/'.length);
      expectedType = 'invite';
    } else if (lower.startsWith('tachyon://invite?')) {
      rest = trimmed.substring('tachyon://invite?'.length);
      expectedType = 'invite';
    } else if (lower.startsWith('tachyon://enroll/')) {
      rest = trimmed.substring('tachyon://enroll/'.length);
      expectedType = 'enroll';
    } else if (lower.startsWith('tachyon://enroll?')) {
      rest = trimmed.substring('tachyon://enroll?'.length);
      expectedType = 'enroll';
    } else {
      throw const FormatException('Ожидается ссылка tachyon://invite/... или tachyon://enroll/...');
    }
    final cleanB64 = rest.split(RegExp(r'[#?]')).first.trim();
    if (cleanB64.isEmpty) {
      throw const FormatException('Пустая полезная нагрузка ссылки привязки');
    }
    final jsonBytes = base64FlexibleDecode(cleanB64);
    final decoded = jsonDecode(utf8.decode(jsonBytes));
    if (decoded is! Map) {
      throw const FormatException('Некорректный JSON ссылки привязки');
    }
    final map = Map<String, dynamic>.from(decoded);
    final v = (map['v'] as num?)?.toInt() ?? 0;
    final ty = (map['type'] ?? expectedType).toString().trim().toLowerCase();
    if (v != deviceAuthProtocolVersion || (ty != 'invite' && ty != 'enroll')) {
      throw const FormatException('Неподдерживаемая версия или тип ссылки привязки');
    }
    final panelUrl = (map['panel_url'] ?? '').toString().trim().replaceAll(RegExp(r'/+$'), '');
    final botUsername =
        (map['bot_username'] ?? '').toString().trim().replaceFirst(RegExp(r'^@+'), '');
    final token = (map['invite_token'] ?? map['token'] ?? '').toString().trim();
    final panelPubKey = (map['panel_pub_key'] ?? '').toString().trim();
    final panelFp = (map['panel_fp'] ?? '').toString().trim();
    final deliveryMode = normalizeDeliveryMode((map['delivery_mode'] ?? '').toString());
    final expiresAt = (map['expires_at'] as num?)?.toInt() ?? 0;

    if (panelPubKey.isNotEmpty && panelFp.isNotEmpty) {
      final spki = base64UrlNoPadDecode(panelPubKey);
      if (!isValidP256Spki(spki)) {
        throw const FormatException('Некорректный открытый ключ панели в ссылке');
      }
      final computed = computePanelFingerprint(spki).fingerprint;
      if (!constantTimeEqualsStrings(computed, panelFp)) {
        throw const FormatException('Несоответствие ключа и отпечатка панели в ссылке');
      }
    }

    return InvitePayload(
      version: v,
      type: ty,
      panelUrl: panelUrl,
      botUsername: botUsername,
      token: token,
      panelPubKey: panelPubKey,
      panelFp: panelFp,
      deliveryMode: deliveryMode,
      expiresAt: expiresAt,
    );
  }
}

class PanelInfo {
  const PanelInfo({
    required this.protocolVersion,
    required this.panelPublicUrl,
    required this.panelKeyId,
    required this.panelPubKey,
    required this.panelFp,
    required this.botUsername,
    required this.supportedDeliveryModes,
  });

  final int protocolVersion;
  final String panelPublicUrl;
  final String panelKeyId;
  final String panelPubKey;
  final String panelFp;
  final String botUsername;
  final List<String> supportedDeliveryModes;
}

class EnrollPollOutcome {
  const EnrollPollOutcome({required this.status, this.session});

  final String status;
  final EnrolledDeviceSession? session;
}

class DeviceProfileFetchResult {
  const DeviceProfileFetchResult({
    required this.upToDate,
    this.profileVersion = 0,
    this.deliveryMode = '',
    this.bundleId = '',
    this.subRemark = '',
    this.subExpiresAt = 0,
    this.credentialsExpiresAt = 0,
    this.profilePayload,
  });

  final bool upToDate;
  final int profileVersion;
  final String deliveryMode;
  final String bundleId;
  final String subRemark;
  final int subExpiresAt;
  final int credentialsExpiresAt;
  final Map<String, dynamic>? profilePayload;
}

class OfflineEnrollResult {
  const OfflineEnrollResult({
    required this.requestJson,
    required this.uri,
    required this.requestId,
    required this.userCode,
    required this.nonceB64,
    required this.createdAt,
    required this.pending,
  });

  final String requestJson;
  final String uri;
  final String requestId;
  final String userCode;
  final String nonceB64;
  final int createdAt;
  final PendingEnrollmentState pending;
}

class OfflineAckResult {
  const OfflineAckResult({
    required this.ackJson,
    required this.uri,
    required this.deviceId,
    required this.appliedVersion,
    required this.bundleId,
    required this.appliedAt,
  });

  final String ackJson;
  final String uri;
  final String deviceId;
  final int appliedVersion;
  final String bundleId;
  final int appliedAt;
}

class BundleImportOutcome {
  const BundleImportOutcome({
    required this.bundle,
    required this.opened,
    required this.candidateSession,
  });

  final TachyonEncryptedBundle bundle;
  final OpenedDeviceBundle opened;
  final EnrolledDeviceSession candidateSession;
}

class DeviceEnrollmentException implements Exception {
  const DeviceEnrollmentException(this.message, {this.statusCode = 0});

  final String message;
  final int statusCode;

  @override
  String toString() => message;
}

class DeviceEnrollmentService {
  DeviceEnrollmentService({
    required this.bridge,
    DeviceHttpExecutor? httpExecutor,
    Random? rng,
    int Function()? nowUnixSecsProvider,
  })  : _httpExecutor = httpExecutor ?? _defaultHttpExecutor,
        _rng = rng ?? Random.secure(),
        _nowSecs = nowUnixSecsProvider ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000);

  final CoreBridge bridge;
  final DeviceHttpExecutor _httpExecutor;
  final Random _rng;
  final int Function() _nowSecs;

  DeviceIdentity? _identity;
  EnrolledDeviceSession? _session;
  PendingEnrollmentState? _pending;

  DeviceIdentity? get identity => _identity;
  EnrolledDeviceSession? get session => _session;
  PendingEnrollmentState? get pending => _pending;
  bool get isEnrolled => _session != null;

  static bool isDeviceEnrollmentUri(String raw) {
    final lower = raw.trim().toLowerCase();
    return lower.startsWith('tachyon://invite/') ||
        lower.startsWith('tachyon://invite?') ||
        lower.startsWith('tachyon://enroll/') ||
        lower.startsWith('tachyon://enroll?');
  }

  static bool isEncryptedBundlePayload(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('{')) return false;
    try {
      final decoded = jsonDecode(trimmed);
      return decoded is Map && decoded['format'] == 'tachyon-bundle-v1';
    } catch (_) {
      return false;
    }
  }

  Future<void> load() async {
    final rawId = await bridge.secureStoreRead(_vaultKeyIdentity);
    if (rawId != null && rawId.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawId);
        if (decoded is Map) {
          _identity = DeviceIdentity.fromJson(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {}
    }

    final rawSession = await bridge.secureStoreRead(_vaultKeySession);
    if (rawSession != null && rawSession.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawSession);
        if (decoded is Map) {
          _session = EnrolledDeviceSession.fromJson(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {}
    }

    final rawPending = await bridge.secureStoreRead(_vaultKeyPending);
    if (rawPending != null && rawPending.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawPending);
        if (decoded is Map) {
          _pending = PendingEnrollmentState.fromJson(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {}
    }
  }

  Future<DeviceIdentity> ensureIdentity() async {
    if (_identity != null) return _identity!;
    await load();
    if (_identity != null) return _identity!;
    final created = DeviceIdentity.generate(_rng);
    await bridge.secureStoreWrite(_vaultKeyIdentity, jsonEncode(created.toJson()));
    _identity = created;
    return created;
  }

  Future<void> saveSession(EnrolledDeviceSession next) async {
    _session = next;
    await bridge.secureStoreWrite(_vaultKeySession, jsonEncode(next.toJson()));
  }

  Future<void> savePending(PendingEnrollmentState next) async {
    _pending = next;
    await bridge.secureStoreWrite(_vaultKeyPending, jsonEncode(next.toJson()));
  }

  Future<void> clearPending() async {
    _pending = null;
    await bridge.secureStoreDelete(_vaultKeyPending);
  }

  Future<void> clearEnrollment({bool rotateKeys = false}) async {
    _session = null;
    _pending = null;
    await bridge.secureStoreDelete(_vaultKeySession);
    await bridge.secureStoreDelete(_vaultKeyPending);
    if (rotateKeys) {
      _identity = null;
      await bridge.secureStoreDelete(_vaultKeyIdentity);
    }
  }

  static String normalizePanelBaseUrl(String rawUrl) {
    var clean = rawUrl.trim();
    if (clean.isEmpty) {
      throw const DeviceEnrollmentException('Укажите адрес панели управления');
    }
    if (!clean.startsWith('http://') && !clean.startsWith('https://')) {
      clean = 'https://$clean';
    }
    final uri = Uri.tryParse(clean);
    if (uri == null || uri.host.trim().isEmpty) {
      throw const DeviceEnrollmentException('Некорректный адрес панели управления');
    }
    return clean.replaceAll(RegExp(r'/+$'), '');
  }

  Future<PanelInfo> fetchPanelInfo(String panelUrl) async {
    final baseUrl = normalizePanelBaseUrl(panelUrl);
    final url = Uri.parse('$baseUrl/api/device/info');
    final resp = await _httpExecutor('GET', url, const {'Accept': 'application/json'}, null);
    final map = _decodeResponseJson(resp);
    final protoVer = (map['protocol_version'] as num?)?.toInt() ?? 0;
    if (protoVer != deviceAuthProtocolVersion) {
      throw DeviceEnrollmentException(
        'Неподдерживаемая версия протокола панели: $protoVer',
        statusCode: resp.statusCode,
      );
    }
    final pubKey = (map['panel_pub_key'] ?? '').toString().trim();
    final fp = (map['panel_fp'] ?? '').toString().trim();
    _verifyPanelKeyAndFingerprint(pubKey, fp);

    final modes = <String>[
      if (map['supported_delivery_modes'] is List)
        for (final m in map['supported_delivery_modes'] as List)
          if (m != null && m.toString().trim().isNotEmpty) m.toString().trim(),
    ];
    return PanelInfo(
      protocolVersion: protoVer,
      panelPublicUrl: (map['panel_public_url'] ?? map['panel_url'] ?? baseUrl)
          .toString()
          .trim()
          .replaceAll(RegExp(r'/+$'), ''),
      panelKeyId: (map['panel_key_id'] ?? '').toString().trim(),
      panelPubKey: pubKey,
      panelFp: fp,
      botUsername: (map['bot_username'] ?? '').toString().trim().replaceFirst(RegExp(r'^@+'), ''),
      supportedDeliveryModes: modes,
    );
  }

  Future<PendingEnrollmentState> startOnlineEnrollment({
    required String panelUrl,
    String inviteToken = '',
    String pinnedPanelPubKey = '',
    String pinnedPanelFp = '',
    String botUsername = '',
    String deliveryMode = deliveryModeHttpsTgFallback,
    required String deviceName,
    required String platform,
    required String appName,
    required String appVersion,
  }) async {
    final baseUrl = normalizePanelBaseUrl(panelUrl);
    final id = await ensureIdentity();
    final nonceBytes = randomBytes(24, _rng);
    final nonceB64 = base64UrlNoPadEncode(nonceBytes);
    final cleanPlatform = platform.trim().toLowerCase();
    final cleanName = deviceName.trim().isEmpty ? 'Tachyon Mobile' : deviceName.trim();
    final popSig = signEnrollPop(
      signPrivateKey32: id.signPrivBytes,
      nonceB64: nonceB64,
      encPubB64: id.encPubB64,
      platform: cleanPlatform,
      deviceName: cleanName,
    );

    final payload = <String, dynamic>{
      'device_name': cleanName,
      'platform': cleanPlatform,
      'app_name': appName.trim(),
      'app_version': appVersion.trim(),
      'sign_pub_b64': id.signPubB64,
      'enc_pub_b64': id.encPubB64,
      'nonce_b64': nonceB64,
      'pop_sig_b64': popSig,
      if (inviteToken.trim().isNotEmpty) 'invite_token': inviteToken.trim(),
    };

    final url = Uri.parse('$baseUrl/api/device/enroll/start');
    final resp = await _httpExecutor(
      'POST',
      url,
      const {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
      },
      jsonEncode(payload),
    );
    final map = _decodeResponseJson(resp);

    final respPanelPub = (map['panel_pub_key'] ?? pinnedPanelPubKey).toString().trim();
    final respPanelFp = (map['panel_fp'] ?? pinnedPanelFp).toString().trim();
    if (respPanelPub.isNotEmpty && respPanelFp.isNotEmpty) {
      _verifyPanelKeyAndFingerprint(respPanelPub, respPanelFp);
    }
    if (pinnedPanelFp.trim().isNotEmpty &&
        !constantTimeEqualsStrings(respPanelFp, pinnedPanelFp.trim())) {
      throw const DeviceEnrollmentException(
        'Отпечаток панели в ответе не совпадает с приглашением',
      );
    }

    final requestId = (map['request_id'] ?? '').toString().trim();
    final userCode = normalizeUserCode((map['user_code'] ?? '').toString());
    if (requestId.isEmpty || userCode.length != 6) {
      throw const DeviceEnrollmentException('Панель вернула некорректный запрос привязки');
    }

    var tgDeepLink = (map['deep_link_tg'] ?? map['tg_deep_link'] ?? '').toString().trim();
    final cleanBot = botUsername.trim().replaceFirst(RegExp(r'^@+'), '');
    if (tgDeepLink.isEmpty && cleanBot.isNotEmpty) {
      tgDeepLink = 'https://t.me/$cleanBot?start=$requestId';
    }

    final pending = PendingEnrollmentState(
      mode: 'online',
      requestId: requestId,
      userCode: userCode,
      nonceB64: nonceB64,
      panelUrl: baseUrl,
      botUsername: cleanBot,
      panelPubKey: respPanelPub,
      panelFp: respPanelFp,
      deliveryMode: normalizeDeliveryMode(deliveryMode),
      inviteToken: inviteToken.trim(),
      expiresAt: (map['expires_at'] as num?)?.toInt() ?? (_nowSecs() + 300),
      tgDeepLink: tgDeepLink,
      status: (map['status'] ?? 'pending').toString().trim(),
    );
    await savePending(pending);
    return pending;
  }

  Future<EnrollPollOutcome> pollOnlineEnrollment([PendingEnrollmentState? overridePending]) async {
    final activePending = overridePending ?? _pending;
    if (activePending == null) {
      throw const DeviceEnrollmentException('Нет активного запроса привязки');
    }
    final baseUrl = normalizePanelBaseUrl(activePending.panelUrl);
    final id = await ensureIdentity();
    final popSig = signPollPop(
      signPrivateKey32: id.signPrivBytes,
      requestId: activePending.requestId,
      nonceB64: activePending.nonceB64,
    );

    final url = Uri.parse('$baseUrl/api/device/enroll/poll');
    final resp = await _httpExecutor(
      'POST',
      url,
      const {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
      },
      jsonEncode({
        'request_id': activePending.requestId,
        'nonce_b64': activePending.nonceB64,
        'pop_sig_b64': popSig,
      }),
    );

    if (resp.statusCode == 410 || resp.statusCode == 403 || resp.statusCode == 404) {
      await clearPending();
    }
    final map = _decodeResponseJson(resp);
    final status = (map['status'] ?? '').toString().trim().toLowerCase();
    if (status == 'pending' || status == 'awaiting_admin') {
      final updated = activePending.copyWith(status: status);
      await savePending(updated);
      return EnrollPollOutcome(status: status);
    }
    if (status != 'completed') {
      throw DeviceEnrollmentException(
        'Неожиданный статус привязки: $status',
        statusCode: resp.statusCode,
      );
    }

    final deviceId = (map['device_id'] ?? '').toString().trim();
    final subId = (map['sub_id'] ?? '').toString().trim();
    final accessToken = (map['access_token'] ?? '').toString().trim();
    final panelPubKey = (map['panel_pub_key'] ?? activePending.panelPubKey).toString().trim();
    final panelFp = (map['panel_fp'] ?? activePending.panelFp).toString().trim();
    if (deviceId.isEmpty || accessToken.isEmpty || panelPubKey.isEmpty || panelFp.isEmpty) {
      throw const DeviceEnrollmentException('Панель вернула неполные данные устройства');
    }
    _verifyPanelKeyAndFingerprint(panelPubKey, panelFp);
    if (activePending.panelFp.isNotEmpty &&
        !constantTimeEqualsStrings(panelFp, activePending.panelFp)) {
      throw const DeviceEnrollmentException(
        'Отпечаток панели при завершении привязки не совпадает с доверенным',
      );
    }

    final session = EnrolledDeviceSession(
      deviceId: deviceId,
      subId: subId,
      accessToken: accessToken,
      panelUrl: baseUrl,
      botUsername: activePending.botUsername,
      panelPubKey: panelPubKey,
      panelFp: panelFp,
      deliveryMode: normalizeDeliveryMode(
        (map['delivery_mode'] ?? activePending.deliveryMode).toString(),
      ),
      installedVersion: 0,
      lastSyncAt: _nowSecs(),
      lastSyncChannel: 'https',
    );
    await saveSession(session);
    await clearPending();
    return EnrollPollOutcome(status: 'completed', session: session);
  }

  Future<DeviceProfileFetchResult> fetchDeviceProfile([EnrolledDeviceSession? overrideSession]) async {
    final active = overrideSession ?? _session;
    if (active == null) {
      throw const DeviceEnrollmentException('Устройство не привязано');
    }
    if (!active.canUseHttps) {
      throw const DeviceEnrollmentException(
        'HTTPS-обновление отключено политикой доставки или нет токена доступа',
      );
    }
    final id = await ensureIdentity();
    final baseUrl = normalizePanelBaseUrl(active.panelUrl);
    final url = Uri.parse('$baseUrl/api/device/profile');
    final dpop = buildDpopProof(
      signPrivateKey32: id.signPrivBytes,
      method: 'POST',
      url: url.toString(),
      accessToken: active.accessToken,
      iat: _nowSecs(),
      rng: _rng,
    );

    final resp = await _httpExecutor(
      'POST',
      url,
      {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'DPoP ${active.accessToken}',
        'DPoP': dpop,
      },
      jsonEncode({
        'installed_version': active.installedVersion,
        'prefer_bundle': true,
      }),
    );

    if (resp.statusCode == 304) {
      return DeviceProfileFetchResult(
        upToDate: true,
        profileVersion: active.installedVersion,
        deliveryMode: active.deliveryMode,
      );
    }

    final map = _decodeResponseJson(resp);
    if (map['up_to_date'] == true) {
      return DeviceProfileFetchResult(
        upToDate: true,
        profileVersion: (map['profile_version'] as num?)?.toInt() ?? active.installedVersion,
        deliveryMode: normalizeDeliveryMode(
          (map['delivery_mode'] ?? active.deliveryMode).toString(),
        ),
      );
    }

    final respFp = (map['panel_fp'] ?? '').toString().trim();
    if (respFp.isNotEmpty && !constantTimeEqualsStrings(respFp, active.panelFp)) {
      throw const DeviceEnrollmentException('Отпечаток панели не совпадает с доверенным');
    }

    if (map['bundle'] is Map) {
      final bundle = TachyonEncryptedBundle.fromJson(
        Map<String, dynamic>.from(map['bundle'] as Map),
      );
      final opened = openDeviceBundle(
        bundle: bundle,
        deviceX25519PrivateKey32: id.encPrivBytes,
        deviceSignPubB64: id.signPubB64,
        trustedPanelPubB64: active.panelPubKey,
        expectedPanelFp: active.panelFp,
        installedVersion: active.installedVersion,
        nowUnixSecs: _nowSecs(),
      );
      return DeviceProfileFetchResult(
        upToDate: false,
        profileVersion: opened.header.profileVersion,
        deliveryMode: opened.header.deliveryMode,
        bundleId: opened.header.bundleId,
        subRemark: opened.header.subRemark,
        subExpiresAt: opened.header.subExpiresAt,
        credentialsExpiresAt: opened.header.credentialsExpiresAt,
        profilePayload: opened.payload,
      );
    }

    final profileRaw = map['profile'];
    if (profileRaw is! Map) {
      throw const DeviceEnrollmentException('Панель не вернула профиль устройства');
    }
    final profileMap = Map<String, dynamic>.from(profileRaw);
    final profileVersion = (map['profile_version'] as num?)?.toInt() ??
        (profileMap['profile_version'] as num?)?.toInt() ??
        1;
    if (active.installedVersion > 0 && profileVersion < active.installedVersion) {
      throw const BundleValidationException(BundleRejectReason.rollbackRejected);
    }
    if (active.installedVersion > 0 && profileVersion == active.installedVersion) {
      return DeviceProfileFetchResult(
        upToDate: true,
        profileVersion: profileVersion,
        deliveryMode: normalizeDeliveryMode(
          (map['delivery_mode'] ?? active.deliveryMode).toString(),
        ),
      );
    }

    return DeviceProfileFetchResult(
      upToDate: false,
      profileVersion: profileVersion,
      deliveryMode: normalizeDeliveryMode(
        (map['delivery_mode'] ?? active.deliveryMode).toString(),
      ),
      subExpiresAt: (map['sub_expires_at'] as num?)?.toInt() ?? active.subExpiresAt,
      credentialsExpiresAt:
          (map['credentials_expires_at'] as num?)?.toInt() ?? active.credentialsExpiresAt,
      profilePayload: profileMap,
    );
  }

  Future<void> sendDeviceAck({
    EnrolledDeviceSession? overrideSession,
    required int appliedVersion,
    String status = 'applied',
    String channel = 'https',
    bool vpnConnected = false,
  }) async {
    final active = overrideSession ?? _session;
    if (active == null || !active.canUseHttps) return;

    final id = await ensureIdentity();
    final baseUrl = normalizePanelBaseUrl(active.panelUrl);
    final url = Uri.parse('$baseUrl/api/device/ack');
    final dpop = buildDpopProof(
      signPrivateKey32: id.signPrivBytes,
      method: 'POST',
      url: url.toString(),
      accessToken: active.accessToken,
      iat: _nowSecs(),
      rng: _rng,
    );

    final resp = await _httpExecutor(
      'POST',
      url,
      {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'Authorization': 'DPoP ${active.accessToken}',
        'DPoP': dpop,
      },
      jsonEncode({
        'applied_version': appliedVersion,
        'status': status,
        'channel': channel,
        'vpn_connected': vpnConnected,
      }),
    );
    _decodeResponseJson(resp);
  }

  Future<OfflineEnrollResult> createOfflineEnrollRequest({
    required String deviceName,
    required String platform,
    required String appName,
    required String appVersion,
    String panelUrl = '',
    String botUsername = '',
    String pinnedPanelPubKey = '',
    String pinnedPanelFp = '',
    String deliveryMode = deliveryModeTgOnly,
  }) async {
    final id = await ensureIdentity();
    final now = _nowSecs();
    final requestId = 'off_req_${randomAlnum(12, _rng)}';
    final codeNum = 100000 + _rng.nextInt(900000);
    final userCode = codeNum.toString().padLeft(6, '0');
    final nonceB64 = base64UrlNoPadEncode(randomBytes(24, _rng));
    final cleanPlatform = platform.trim().toLowerCase();
    final cleanName = deviceName.trim().isEmpty ? 'Tachyon Mobile' : deviceName.trim();
    final popSig = signEnrollPop(
      signPrivateKey32: id.signPrivBytes,
      nonceB64: nonceB64,
      encPubB64: id.encPubB64,
      platform: cleanPlatform,
      deviceName: cleanName,
    );

    final reqMap = <String, dynamic>{
      'v': 1,
      'kind': 'offline_enroll_request',
      'request_id': requestId,
      'user_code': userCode,
      'device_name': cleanName,
      'platform': cleanPlatform,
      'app_name': appName.trim(),
      'app_version': appVersion.trim(),
      'sign_pub_b64': id.signPubB64,
      'enc_pub_b64': id.encPubB64,
      'nonce_b64': nonceB64,
      'pop_sig_b64': popSig,
      'created_at': now,
    };

    final reqJson = jsonEncode(reqMap);
    final uri = 'tachyon://enroll-req/${base64UrlNoPadEncode(utf8.encode(reqJson))}';
    final pending = PendingEnrollmentState(
      mode: 'offline',
      requestId: requestId,
      userCode: userCode,
      nonceB64: nonceB64,
      panelUrl: panelUrl.trim().replaceAll(RegExp(r'/+$'), ''),
      botUsername: botUsername.trim().replaceFirst(RegExp(r'^@+'), ''),
      panelPubKey: pinnedPanelPubKey.trim(),
      panelFp: pinnedPanelFp.trim(),
      deliveryMode: normalizeDeliveryMode(deliveryMode),
      expiresAt: now + 1800,
      status: 'pending',
    );
    await savePending(pending);

    return OfflineEnrollResult(
      requestJson: reqJson,
      uri: uri,
      requestId: requestId,
      userCode: userCode,
      nonceB64: nonceB64,
      createdAt: now,
      pending: pending,
    );
  }

  Future<BundleImportOutcome> importEncryptedBundle(
    String rawJson, {
    String? trustedPanelPubKey,
    String? expectedPanelFp,
    int? nowUnixSecs,
  }) async {
    final decoded = jsonDecode(rawJson.trim());
    if (decoded is! Map) {
      throw const BundleValidationException(BundleRejectReason.invalidFormat);
    }
    final bundle = TachyonEncryptedBundle.fromJson(Map<String, dynamic>.from(decoded));
    final id = await ensureIdentity();

    final pinnedPub = (trustedPanelPubKey?.trim().isNotEmpty == true)
        ? trustedPanelPubKey!.trim()
        : (_session?.panelPubKey.isNotEmpty == true
            ? _session!.panelPubKey
            : (_pending?.panelPubKey ?? ''));
    final pinnedFp = (expectedPanelFp?.trim().isNotEmpty == true)
        ? expectedPanelFp!.trim()
        : (_session?.panelFp.isNotEmpty == true
            ? _session!.panelFp
            : (_pending?.panelFp ?? ''));

    if (pinnedPub.isEmpty || pinnedFp.isEmpty) {
      throw const BundleValidationException(
        BundleRejectReason.untrustedPanelFingerprint,
        'Сначала отсканируйте или импортируйте ссылку приглашения панели',
      );
    }

    final installedVersion = _session?.installedVersion ?? 0;
    final expectedNonce = (bundle.header.kind == 'offline_enroll_response' &&
            _pending != null &&
            _pending!.nonceB64.isNotEmpty)
        ? _pending!.nonceB64
        : null;

    final opened = openDeviceBundle(
      bundle: bundle,
      deviceX25519PrivateKey32: id.encPrivBytes,
      deviceSignPubB64: id.signPubB64,
      trustedPanelPubB64: pinnedPub,
      expectedPanelFp: pinnedFp,
      installedVersion: installedVersion,
      expectedRequestNonce: expectedNonce,
      nowUnixSecs: nowUnixSecs ?? _nowSecs(),
    );

    final sharedProtos = <String>[
      if (opened.payload['shared_credential_protocols'] is List)
        for (final p in opened.payload['shared_credential_protocols'] as List)
          if (p != null && p.toString().trim().isNotEmpty) p.toString().trim(),
    ];

    final hasHttpsSession = (_session?.canUseHttps ?? false);
    final candidate = (_session ??
            EnrolledDeviceSession(
              deviceId: opened.header.deviceId,
              subId: opened.header.subId,
              panelUrl: _pending?.panelUrl ?? '',
              botUsername: _pending?.botUsername ?? '',
              panelPubKey: pinnedPub,
              panelFp: pinnedFp,
            ))
        .copyWith(
      deviceId: opened.header.deviceId,
      subId: opened.header.subId,
      subRemark: opened.header.subRemark,
      deliveryMode: normalizeDeliveryMode(opened.header.deliveryMode),
      installedVersion: opened.header.profileVersion,
      lastBundleId: opened.header.bundleId,
      lastSyncAt: nowUnixSecs ?? _nowSecs(),
      lastSyncChannel: 'offline_file',
      subExpiresAt: opened.header.subExpiresAt,
      credentialsExpiresAt: opened.header.credentialsExpiresAt,
      sharedCredentialProtocols: sharedProtos,
      pendingHttpsAck: hasHttpsSession,
    );

    return BundleImportOutcome(
      bundle: bundle,
      opened: opened,
      candidateSession: candidate,
    );
  }

  Future<void> commitImportedBundleSession(EnrolledDeviceSession next) async {
    await saveSession(next);
    if (_pending != null) {
      await clearPending();
    }
  }

  Future<OfflineAckResult> createOfflineVersionAck({
    EnrolledDeviceSession? overrideSession,
    int? appliedVersion,
    String? bundleId,
  }) async {
    final active = overrideSession ?? _session;
    if (active == null) {
      throw const DeviceEnrollmentException('Устройство не привязано');
    }
    final ver = appliedVersion ?? active.installedVersion;
    final bndId = (bundleId ?? active.lastBundleId).trim();
    if (ver < 1 || bndId.isEmpty) {
      throw const DeviceEnrollmentException(
        'Нет применённого офлайн-пакета для формирования квитанции',
      );
    }
    final id = await ensureIdentity();
    final now = _nowSecs();
    final sig = signOfflineAck(
      signPrivateKey32: id.signPrivBytes,
      deviceId: active.deviceId,
      appliedVersion: ver,
      bundleId: bndId,
      appliedAt: now,
    );
    final ackMap = <String, dynamic>{
      'v': 1,
      'kind': 'offline_version_ack',
      'device_id': active.deviceId,
      'applied_version': ver,
      'bundle_id': bndId,
      'applied_at': now,
      'sig_b64': sig,
    };
    final ackJson = jsonEncode(ackMap);
    final uri = 'tachyon://ack/${base64UrlNoPadEncode(utf8.encode(ackJson))}';
    return OfflineAckResult(
      ackJson: ackJson,
      uri: uri,
      deviceId: active.deviceId,
      appliedVersion: ver,
      bundleId: bndId,
      appliedAt: now,
    );
  }

  static void _verifyPanelKeyAndFingerprint(String pubKeyB64, String fp) {
    final spki = base64UrlNoPadDecode(pubKeyB64.trim());
    if (!isValidP256Spki(spki)) {
      throw const DeviceEnrollmentException('Некорректный открытый ключ панели');
    }
    final computed = computePanelFingerprint(spki).fingerprint;
    if (!constantTimeEqualsStrings(computed, fp.trim())) {
      throw const DeviceEnrollmentException('Некорректный отпечаток ключа панели');
    }
  }

  static Map<String, dynamic> _decodeResponseJson(DeviceHttpResponse resp) {
    Map<String, dynamic>? parsed;
    if (resp.body.trim().isNotEmpty) {
      try {
        final raw = jsonDecode(resp.body);
        if (raw is Map) {
          parsed = Map<String, dynamic>.from(raw);
        }
      } catch (_) {}
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final serverErr = parsed?['error']?.toString().trim() ?? '';
      final msg = serverErr.isNotEmpty
          ? serverErr
          : switch (resp.statusCode) {
              401 => 'Ошибка авторизации устройства (DPoP)',
              403 => 'Доступ устройства приостановлен или отозван',
              404 => 'Запрос привязки не найден',
              409 => 'Запрос уже завершён или достигнут лимит устройств',
              410 => 'Срок действия запроса привязки истёк',
              429 => 'Слишком много попыток, повторите позже',
              503 => 'Панель временно недоступна (резервный узел)',
              _ => 'Ошибка сервера (${resp.statusCode})',
            };
      throw DeviceEnrollmentException(msg, statusCode: resp.statusCode);
    }
    if (parsed == null) {
      throw DeviceEnrollmentException(
        'Сервер вернул некорректный JSON',
        statusCode: resp.statusCode,
      );
    }
    return parsed;
  }

  static Future<DeviceHttpResponse> _defaultHttpExecutor(
    String method,
    Uri url,
    Map<String, String> headers,
    String? body,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.openUrl(method, url).timeout(const Duration(seconds: 15));
      headers.forEach((k, v) => req.headers.set(k, v));
      if (body != null && body.isNotEmpty) {
        req.add(utf8.encode(body));
      }
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
      return DeviceHttpResponse(statusCode: resp.statusCode, body: text);
    } finally {
      client.close(force: true);
    }
  }
}
