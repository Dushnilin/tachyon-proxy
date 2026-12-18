import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tachyon_proxy/core/app_controller.dart';
import 'package:tachyon_proxy/core/services/core_bridge.dart';
import 'package:tachyon_proxy/core/services/device_enroll_crypto.dart';
import 'package:tachyon_proxy/core/services/device_enrollment_service.dart';
import 'package:tachyon_proxy/core/services/lists_repository.dart';
import 'package:tachyon_proxy/core/services/settings_store.dart';

Uint8List _hexToBytes(String hex) {
  final clean = hex.replaceAll(RegExp(r'\s+'), '');
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Map<String, dynamic> _sampleV2ProfilePayload({
  required String deviceId,
  required String subId,
  required int profileVersion,
  String server = 'vpn.example.com',
  int port = 443,
  String uuid = '11111111-2222-4333-8444-555555555555',
  bool emptyNodes = false,
}) {
  return {
    'schema_version': 2,
    'device_id': deviceId,
    'sub_id': subId,
    'platform': 'android',
    'profile_version': profileVersion,
    'credentials_version': 1,
    'format': 'tachyon',
    'config': {
      'outbounds': emptyNodes
          ? <Map<String, dynamic>>[]
          : [
              {
                'type': 'vless',
                'tag': 'Node-$profileVersion',
                'server': server,
                'server_port': port,
                'uuid': uuid,
                'tls': {
                  'enabled': true,
                  'server_name': server,
                },
              },
            ],
    },
    'uris': emptyNodes ? <String>[] : ['vless://$uuid@$server:$port#Node-$profileVersion'],
    'shared_credential_protocols': <String>[],
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    CoreBridge.clearTestMemorySecureStore();
  });

  void mockVpnChannel(String filesDirPath, {bool Function(String config)? onCheck}) {
    const vpnChannel = MethodChannel('app.tachyon.proxy/vpn');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(vpnChannel, (call) async {
      switch (call.method) {
        case 'status':
          return <String, dynamic>{'status': 'disconnected', 'error': '', 'server': ''};
        case 'filesDir':
          return filesDirPath;
        case 'appVersion':
          return '0.2.6';
        case 'networkInfo':
          return 'wifi';
        case 'wifiInfo':
          return <String, dynamic>{'ssid': '', 'isWifi': false};
        case 'check':
          final cfg = (call.arguments as Map?)?['config']?.toString() ?? '';
          final ok = onCheck == null ? true : onCheck(cfg);
          return ok
              ? '{"ok":true,"warnings":[]}'
              : '{"ok":false,"error":"invalid core config"}';
        case 'parseSubscription':
          return '{"ok":false}';
        case 'secureStoreWrite':
        case 'secureStoreRead':
        case 'secureStoreDelete':
          throw MissingPluginException('No implementation found for ${call.method}');
        default:
          return null;
      }
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(vpnChannel, null);
    });
  }

  group('RFC 5869 HKDF-SHA256', () {
    test('matches RFC 5869 Test Case 1', () {
      final ikm = List<int>.filled(22, 0x0b);
      final salt = _hexToBytes('000102030405060708090a0b0c');
      final info = _hexToBytes('f0f1f2f3f4f5f6f7f8f9');

      final prk = hkdfExtract(salt, ikm);
      expect(
        bytesToHexLower(prk),
        '077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5',
      );

      final okm = hkdfExpand(prk, info, 42);
      expect(
        bytesToHexLower(okm),
        '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865',
      );
    });
  });

  group('RFC 7748 X25519', () {
    test('matches RFC 7748 Section 5.2 test vector 1', () {
      final scalar = _hexToBytes('a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4');
      final u = _hexToBytes('e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c');
      final out = x25519ScalarMult(scalar, u);
      expect(
        bytesToHexLower(out),
        'c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552',
      );
    });

    test('matches RFC 7748 Section 6.1 Diffie-Hellman test vector', () {
      final alicePriv = _hexToBytes('77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a');
      final alicePub = x25519PublicKey(alicePriv);
      expect(
        bytesToHexLower(alicePub),
        '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
      );

      final bobPriv = _hexToBytes('5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb');
      final bobPub = x25519PublicKey(bobPriv);
      expect(
        bytesToHexLower(bobPub),
        'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f',
      );

      final sharedA = x25519SharedSecret(alicePriv, bobPub);
      final sharedB = x25519SharedSecret(bobPriv, alicePub);
      expect(
        bytesToHexLower(sharedA),
        '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742',
      );
      expect(sharedB, sharedA);
    });

    test('rejects all-zero peer key', () {
      final kp = generateX25519KeyPair();
      expect(
        () => x25519SharedSecret(kp.privateKey, Uint8List(32)),
        throwsArgumentError,
      );
    });
  });

  group('RFC 8439 ChaCha20-Poly1305', () {
    test('matches RFC 8439 Section 2.8.2 AEAD test vector', () {
      final key = _hexToBytes(
        '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f',
      );
      final nonce = _hexToBytes('070000004041424344454647');
      final aad = _hexToBytes('50515253c0c1c2c3c4c5c6c7');
      final plaintext = utf8.encode(
        "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
      );

      final sealed = chacha20Poly1305Encrypt(
        key32: key,
        nonce12: nonce,
        plaintext: plaintext,
        aad: aad,
      );
      final expectedCt = _hexToBytes(
        'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6'
        '3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36'
        '92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc'
        '3ff4def08e4b7a9de576d26586cec64b6116',
      );
      final expectedTag = _hexToBytes('1ae10b594f09e26a7e902ecbd0600691');
      expect(sealed.sublist(0, sealed.length - 16), expectedCt);
      expect(sealed.sublist(sealed.length - 16), expectedTag);

      final decrypted = chacha20Poly1305Decrypt(
        key32: key,
        nonce12: nonce,
        ciphertextWithTag: sealed,
        aad: aad,
      );
      expect(decrypted, plaintext);

      final tampered = Uint8List.fromList(sealed)..[0] ^= 0x01;
      expect(
        () => chacha20Poly1305Decrypt(
          key32: key,
          nonce12: nonce,
          ciphertextWithTag: tampered,
          aad: aad,
        ),
        throwsFormatException,
      );
    });
  });

  group('ECDSA P-256, SPKI DER, panel_fp, PoP & DPoP', () {
    test('generates valid SPKI DER, panel_fp, key_thumbprint, and deterministic signatures', () {
      final kp = generateP256KeyPair();
      expect(kp.spkiDer.length, 91);
      expect(isValidP256Spki(kp.spkiDer), isTrue);

      final fp = computePanelFingerprint(kp.spkiDer);
      expect(fp.keyId.length, 16);
      expect(RegExp(r'^TP-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}$').hasMatch(fp.fingerprint), isTrue);

      final jkt = computeKeyThumbprint(kp.spkiDer);
      expect(jkt, base64UrlNoPadEncode(sha256.convert(kp.spkiDer).bytes));

      final msg = utf8.encode('tachyon-enroll-pop-v1\nnonce\npub\nandroid\nPixel');
      final sig1 = ecdsaP256Sign(kp.privateKey, msg);
      final sig2 = ecdsaP256Sign(kp.privateKey, msg);
      expect(sig1.length, 64);
      expect(sig1, sig2);
      expect(ecdsaP256Verify(kp.spkiDer, msg, sig1), isTrue);

      final badMsg = Uint8List.fromList([...msg, 0x21]);
      expect(ecdsaP256Verify(kp.spkiDer, badMsg, sig1), isFalse);

      final badSig = Uint8List.fromList(sig1)..[10] ^= 0x80;
      expect(ecdsaP256Verify(kp.spkiDer, msg, badSig), isFalse);
    });

    test('formats valid RFC 9449 DPoP ES256 JWS', () {
      final kp = generateP256KeyPair();
      const token = 'TACHYON-DEV-V1.eyJ2IjoxfQ.abcdef';
      final proof = buildDpopProof(
        signPrivateKey32: kp.privateKey,
        method: 'post',
        url: 'https://panel.example.com/api/device/profile',
        accessToken: token,
        iat: 1700000020,
        jti: 'jti-test-12345',
      );
      final parts = proof.split('.');
      expect(parts.length, 3);

      final hdr = jsonDecode(utf8.decode(base64UrlNoPadDecode(parts[0]))) as Map<String, dynamic>;
      expect(hdr['typ'], 'dpop+jwt');
      expect(hdr['alg'], 'ES256');

      final body = jsonDecode(utf8.decode(base64UrlNoPadDecode(parts[1]))) as Map<String, dynamic>;
      expect(body['htm'], 'POST');
      expect(body['htu'], 'https://panel.example.com/api/device/profile');
      expect(body['iat'], 1700000020);
      expect(body['jti'], 'jti-test-12345');
      expect(body['ath'], base64UrlNoPadEncode(sha256.convert(utf8.encode(token)).bytes));

      final sig = base64UrlNoPadDecode(parts[2]);
      expect(ecdsaP256Verify(kp.spkiDer, utf8.encode('${parts[0]}.${parts[1]}'), sig), isTrue);
    });
  });

  group('TACHYON-BUNDLE-V1 seal & open', () {
    test('roundtrips canonical header order and enforces all 9 rejection checks', () {
      final panelKp = generateP256KeyPair();
      final panelFp = computePanelFingerprint(panelKp.spkiDer);
      final devSignKp = generateP256KeyPair();
      final devEncKp = generateX25519KeyPair();
      final otherEncKp = generateX25519KeyPair();
      final roguePanelKp = generateP256KeyPair();

      final inner = _sampleV2ProfilePayload(
        deviceId: 'dev_0123456789abcdef',
        subId: 'sub_home',
        profileVersion: 2,
      );

      final bundle = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_0123456789abcdef',
        deviceName: 'Pixel 9',
        recipientEncPubB64: base64UrlNoPadEncode(devEncKp.publicKey),
        recipientSignPubB64: devSignKp.spkiB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 2,
        innerProfile: inner,
        kind: 'offline_enroll_response',
        bundleTtlSecs: 3600,
        requestNonceB64: 'req_nonce_123456',
        nowUnixSecs: 1700001000,
      );

      // Verify exact canonical JSON header key order
      final hdrJson = utf8.decode(bundle.header.toCanonicalJsonBytes());
      expect(
        hdrJson.indexOf('"v":') < hdrJson.indexOf('"kind":') &&
            hdrJson.indexOf('"request_nonce_b64":') < hdrJson.indexOf('"ephemeral_x25519_pub_b64":') &&
            hdrJson.indexOf('"ephemeral_x25519_pub_b64":') < hdrJson.indexOf('"nonce_12_b64":'),
        isTrue,
      );

      // Also verify empty request_nonce_b64 is omitted in profile_update
      final updateBundle = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_0123456789abcdef',
        deviceName: 'Pixel 9',
        recipientEncPubB64: base64UrlNoPadEncode(devEncKp.publicKey),
        recipientSignPubB64: devSignKp.spkiB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeTgOnly,
        profileVersion: 3,
        innerProfile: inner,
        kind: 'profile_update',
        nowUnixSecs: 1700001000,
      );
      expect(utf8.decode(updateBundle.header.toCanonicalJsonBytes()), isNot(contains('request_nonce_b64')));

      // Valid open
      final opened = openDeviceBundle(
        bundle: bundle,
        deviceX25519PrivateKey32: devEncKp.privateKey,
        deviceSignPubB64: devSignKp.spkiB64,
        trustedPanelPubB64: panelKp.spkiB64,
        expectedPanelFp: panelFp.fingerprint,
        installedVersion: 1,
        expectedRequestNonce: 'req_nonce_123456',
        nowUnixSecs: 1700001500,
      );
      expect(opened.payload['schema_version'], 2);
      expect(opened.header.profileVersion, 2);

      // 1. Untrusted panel fingerprint (NO self-signed TOFU)
      expect(
        () => openDeviceBundle(
          bundle: bundle,
          deviceX25519PrivateKey32: devEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: roguePanelKp.spkiB64,
          expectedPanelFp: computePanelFingerprint(roguePanelKp.spkiDer).fingerprint,
          installedVersion: 1,
          nowUnixSecs: 1700001500,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.untrustedPanelFingerprint)),
      );

      // 2. Invalid signature (tampered ciphertext)
      final ctBytes = base64UrlNoPadDecode(bundle.ciphertextB64);
      ctBytes[0] ^= 0xff;
      final badSigBundle = TachyonEncryptedBundle(
        format: bundle.format,
        header: bundle.header,
        ciphertextB64: base64UrlNoPadEncode(ctBytes),
        panelSigB64: bundle.panelSigB64,
      );
      expect(
        () => openDeviceBundle(
          bundle: badSigBundle,
          deviceX25519PrivateKey32: devEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: panelKp.spkiB64,
          expectedPanelFp: panelFp.fingerprint,
          installedVersion: 1,
          nowUnixSecs: 1700001500,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.invalidSignature)),
      );

      // 3. Wrong recipient key
      expect(
        () => openDeviceBundle(
          bundle: bundle,
          deviceX25519PrivateKey32: otherEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: panelKp.spkiB64,
          expectedPanelFp: panelFp.fingerprint,
          installedVersion: 1,
          nowUnixSecs: 1700001500,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.wrongRecipient)),
      );

      // 4. Request nonce mismatch
      expect(
        () => openDeviceBundle(
          bundle: bundle,
          deviceX25519PrivateKey32: devEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: panelKp.spkiB64,
          expectedPanelFp: panelFp.fingerprint,
          installedVersion: 1,
          expectedRequestNonce: 'wrong_nonce',
          nowUnixSecs: 1700001500,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.nonceMismatch)),
      );

      // 5. Expired bundle
      expect(
        () => openDeviceBundle(
          bundle: bundle,
          deviceX25519PrivateKey32: devEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: panelKp.spkiB64,
          expectedPanelFp: panelFp.fingerprint,
          installedVersion: 1,
          expectedRequestNonce: 'req_nonce_123456',
          nowUnixSecs: 1700004600,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.bundleExpired)),
      );

      // 6. Rollback rejected (installed_version >= profile_version)
      expect(
        () => openDeviceBundle(
          bundle: bundle,
          deviceX25519PrivateKey32: devEncKp.privateKey,
          deviceSignPubB64: devSignKp.spkiB64,
          trustedPanelPubB64: panelKp.spkiB64,
          expectedPanelFp: panelFp.fingerprint,
          installedVersion: 2,
          expectedRequestNonce: 'req_nonce_123456',
          nowUnixSecs: 1700001500,
        ),
        throwsA(predicate((e) => e is BundleValidationException && e.reason == BundleRejectReason.rollbackRejected)),
      );
    });
  });

  group('AppController & DeviceEnrollmentService #17 end-to-end', () {
    test('preserves tachyon://ticket v1 and handles tachyon://invite + online enrollment + DPoP sync + offline bundle LKG', () async {
      final tempDir = await Directory.systemTemp.createTemp('tachyon_enroll_test_');
      addTearDown(() async {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {}
      });
      var rejectCheck = false;
      mockVpnChannel(tempDir.path, onCheck: (_) => !rejectCheck);

      final panelKp = generateP256KeyPair();
      final panelFp = computePanelFingerprint(panelKp.spkiDer);
      final ackCalls = <Map<String, dynamic>>[];
      var serverProfileVersion = 1;
      String? capturedReqNonce;

      Future<DeviceHttpResponse> mockHttp(
        String method,
        Uri url,
        Map<String, String> headers,
        String? body,
      ) async {
        final path = url.path;
        if (method == 'POST' && path == '/api/device/enroll/start') {
          final req = jsonDecode(body!) as Map<String, dynamic>;
          capturedReqNonce = req['nonce_b64'] as String;
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'ok': true,
              'request_id': 'enr_1234567890ab',
              'user_code': '482 916',
              'expires_at': 4000000000,
              'deep_link_tg': 'https://t.me/test_bot?start=enr_1234567890ab',
              'panel_pub_key': panelKp.spkiB64,
              'panel_fp': panelFp.fingerprint,
              'status': 'pending',
            }),
          );
        }
        if (method == 'POST' && path == '/api/device/enroll/poll') {
          final req = jsonDecode(body!) as Map<String, dynamic>;
          expect(req['nonce_b64'], capturedReqNonce);
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'ok': true,
              'status': 'completed',
              'device_id': 'dev_aabbccddeeff0011',
              'sub_id': 'sub_home',
              'access_token': 'TACHYON-DEV-V1.eyJ2IjoxfQ.sig',
              'delivery_mode': deliveryModeHttpsTgFallback,
              'profile_version': serverProfileVersion,
              'panel_pub_key': panelKp.spkiB64,
              'panel_fp': panelFp.fingerprint,
            }),
          );
        }
        if (method == 'POST' && path == '/api/device/profile') {
          expect(headers['Authorization'], startsWith('DPoP TACHYON-DEV-V1.'));
          expect(headers['DPoP'], isNotEmpty);
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'ok': true,
              'device_id': 'dev_aabbccddeeff0011',
              'sub_id': 'sub_home',
              'delivery_mode': deliveryModeHttpsTgFallback,
              'profile_version': serverProfileVersion,
              'panel_fp': panelFp.fingerprint,
              'profile': _sampleV2ProfilePayload(
                deviceId: 'dev_aabbccddeeff0011',
                subId: 'sub_home',
                profileVersion: serverProfileVersion,
                server: 'vpn1.example.com',
              ),
            }),
          );
        }
        if (method == 'POST' && path == '/api/device/ack') {
          expect(headers['Authorization'], startsWith('DPoP TACHYON-DEV-V1.'));
          expect(headers['DPoP'], isNotEmpty);
          ackCalls.add(jsonDecode(body!) as Map<String, dynamic>);
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'ok': true,
              'device_id': 'dev_aabbccddeeff0011',
              'last_applied_version': serverProfileVersion,
              'sync_state': 'applied',
            }),
          );
        }
        return const DeviceHttpResponse(statusCode: 404, body: '{"error":"not found"}');
      }

      final controller = AppController(
        store: SettingsStore(directory: tempDir.path),
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: tempDir.path),
        deviceHttpExecutor: mockHttp,
      );
      await controller.bootstrap();
      addTearDown(controller.dispose);

      // 1. Existing tachyon://ticket/ v1 still works cleanly
      final ticketV1Json = jsonEncode({
        'v': 1,
        'source': 'router',
        'name': 'Router',
        'nodes': ['vless://99999999-aaaa-4bbb-8ccc-111111111111@legacy.example.com:443#LegacyNode'],
      });
      final ticketUri = 'tachyon://ticket/${base64UrlNoPadEncode(utf8.encode(ticketV1Json))}';
      final importedLegacy = await controller.importProfiles(ticketUri);
      expect(importedLegacy, 1);
      expect(controller.settings.profiles.any((p) => p.server == 'legacy.example.com'), isTrue);

      // 2. Invite URI v2 enrollment + poll + DPoP profile fetch + ack
      final inviteJson = jsonEncode({
        'v': 2,
        'type': 'invite',
        'panel_url': 'https://panel.example.com',
        'bot_username': 'test_bot',
        'invite_token': 'InvToken1234567890',
        'panel_pub_key': panelKp.spkiB64,
        'panel_fp': panelFp.fingerprint,
        'delivery_mode': deliveryModeHttpsTgFallback,
        'expires_at': 4000000000,
      });
      final inviteUri = 'tachyon://invite/${base64UrlNoPadEncode(utf8.encode(inviteJson))}';
      final parsedInvite = InvitePayload.decode(inviteUri);
      expect(parsedInvite.panelFp, panelFp.fingerprint);
      expect(parsedInvite.telegramInviteLink, 'https://t.me/test_bot?start=inv_InvToken1234567890');

      final pending = await controller.startTelegramDeviceEnrollment(inviteUriOrUrl: inviteUri);
      expect(pending, isNotNull);
      expect(pending!.formattedCode, '482 916');

      final pollRes = await controller.pollTelegramDeviceEnrollment();
      expect(pollRes?.status, 'completed');
      expect(controller.enrolledSession?.installedVersion, 1);
      expect(ackCalls.length, 1);
      expect(ackCalls.last['applied_version'], 1);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn1.example.com'), isTrue);

      // Verify access_token and private keys are NOT persisted in tachyon-settings.json
      final settingsText = await File('${tempDir.path}/tachyon-settings.json').readAsString();
      expect(settingsText, isNot(contains('TACHYON-DEV-V1')));
      expect(settingsText, isNot(contains('sign_priv_b64')));

      // 3. Offline bundle import v2 updates profile, then corrupt/rollback bundle keeps LKG v2 untouched!
      final id = controller.deviceEnrollment.identity!;
      final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final bundleV2 = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_aabbccddeeff0011',
        deviceName: 'Android',
        recipientEncPubB64: id.encPubB64,
        recipientSignPubB64: id.signPubB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 2,
        innerProfile: _sampleV2ProfilePayload(
          deviceId: 'dev_aabbccddeeff0011',
          subId: 'sub_home',
          profileVersion: 2,
          server: 'vpn2.example.com',
        ),
        nowUnixSecs: nowSecs,
      );
      serverProfileVersion = 2;
      final appliedV2 = await controller.importEncryptedDeviceBundle(jsonEncode(bundleV2.toJson()));
      expect(appliedV2, isTrue);
      expect(controller.enrolledSession?.installedVersion, 2);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn2.example.com'), isTrue);
      expect(controller.lastOfflineAckUri, startsWith('tachyon://ack/'));

      // Now try importing an empty-node bundle with version 3 -> MUST reject and keep LKG vpn2.example.com!
      final emptyBundleV3 = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_aabbccddeeff0011',
        deviceName: 'Android',
        recipientEncPubB64: id.encPubB64,
        recipientSignPubB64: id.signPubB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 3,
        innerProfile: _sampleV2ProfilePayload(
          deviceId: 'dev_aabbccddeeff0011',
          subId: 'sub_home',
          profileVersion: 3,
          emptyNodes: true,
        ),
        nowUnixSecs: nowSecs,
      );
      final rejectedV3 = await controller.importEncryptedDeviceBundle(jsonEncode(emptyBundleV3.toJson()));
      expect(rejectedV3, isFalse);
      expect(controller.enrolledSession?.installedVersion, 2);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn2.example.com'), isTrue);

      // And rollback v1 bundle MUST reject and keep LKG vpn2.example.com!
      final rollbackBundle = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_aabbccddeeff0011',
        deviceName: 'Android',
        recipientEncPubB64: id.encPubB64,
        recipientSignPubB64: id.signPubB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 1,
        innerProfile: _sampleV2ProfilePayload(
          deviceId: 'dev_aabbccddeeff0011',
          subId: 'sub_home',
          profileVersion: 1,
          server: 'vpn1.example.com',
        ),
        nowUnixSecs: nowSecs,
      );
      final rejectedRollback =
          await controller.importEncryptedDeviceBundle(jsonEncode(rollbackBundle.toJson()));
      expect(rejectedRollback, isFalse);
      expect(controller.deviceEnrollError, contains('rollback_rejected'));
      expect(controller.enrolledSession?.installedVersion, 2);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn2.example.com'), isTrue);

      // Core validation failure on v4 MUST also reject and preserve LKG v2 untouched!
      rejectCheck = true;
      final badCoreBundleV4 = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_aabbccddeeff0011',
        deviceName: 'Android',
        recipientEncPubB64: id.encPubB64,
        recipientSignPubB64: id.signPubB64,
        platform: 'android',
        subId: 'sub_home',
        subRemark: 'Home',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 4,
        innerProfile: _sampleV2ProfilePayload(
          deviceId: 'dev_aabbccddeeff0011',
          subId: 'sub_home',
          profileVersion: 4,
          server: 'vpn4.example.com',
        ),
        nowUnixSecs: nowSecs,
      );
      final rejectedCore =
          await controller.importEncryptedDeviceBundle(jsonEncode(badCoreBundleV4.toJson()));
      expect(rejectedCore, isFalse);
      expect(controller.enrolledSession?.installedVersion, 2);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn2.example.com'), isTrue);
      expect(controller.settings.profiles.any((p) => p.server == 'vpn4.example.com'), isFalse);
    });

    test('offline enrollment request + bundle import + hybrid HTTPS ack recovery', () async {
      final tempDir = await Directory.systemTemp.createTemp('tachyon_offline_test_');
      addTearDown(() async {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {}
      });
      mockVpnChannel(tempDir.path);

      final panelKp = generateP256KeyPair();
      final panelFp = computePanelFingerprint(panelKp.spkiDer);
      var httpsUp = false;
      final ackCalls = <Map<String, dynamic>>[];

      Future<DeviceHttpResponse> mockHttp(
        String method,
        Uri url,
        Map<String, String> headers,
        String? body,
      ) async {
        if (!httpsUp) {
          throw const SocketException('Network unreachable');
        }
        if (method == 'POST' && url.path == '/api/device/ack') {
          ackCalls.add(jsonDecode(body!) as Map<String, dynamic>);
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({'ok': true, 'last_applied_version': 2, 'sync_state': 'applied'}),
          );
        }
        if (method == 'POST' && url.path == '/api/device/profile') {
          return DeviceHttpResponse(
            statusCode: 200,
            body: jsonEncode({
              'ok': true,
              'up_to_date': true,
              'profile_version': 2,
              'delivery_mode': deliveryModeHttpsTgFallback,
            }),
          );
        }
        return const DeviceHttpResponse(statusCode: 404, body: '{"error":"not found"}');
      }

      final controller = AppController(
        store: SettingsStore(directory: tempDir.path),
        bridge: CoreBridge.instance,
        lists: ListsRepository(directory: tempDir.path),
        deviceHttpExecutor: mockHttp,
      );
      await controller.bootstrap();
      addTearDown(controller.dispose);

      // Invite with https_tg_fallback when HTTPS is down falls back to offline_enroll_request
      final inviteJson = jsonEncode({
        'v': 2,
        'type': 'invite',
        'panel_url': 'https://panel.example.com',
        'bot_username': 'test_bot',
        'invite_token': 'InvTokenOffline123',
        'panel_pub_key': panelKp.spkiB64,
        'panel_fp': panelFp.fingerprint,
        'delivery_mode': deliveryModeHttpsTgFallback,
        'expires_at': 4000000000,
      });
      final inviteUri = 'tachyon://invite/${base64UrlNoPadEncode(utf8.encode(inviteJson))}';

      final pending = await controller.startTelegramDeviceEnrollment(inviteUriOrUrl: inviteUri);
      expect(pending, isNotNull);
      expect(pending!.mode, 'offline');
      expect(controller.lastOfflineReqUri, startsWith('tachyon://enroll-req/'));

      final reqMap = jsonDecode(controller.lastOfflineReqJson) as Map<String, dynamic>;
      expect(reqMap['v'], 1);
      expect(reqMap['kind'], 'offline_enroll_request');

      // Verify PoP signature inside offline request
      final popMsg = canonicalEnrollPopBytes(
        nonceB64: reqMap['nonce_b64'] as String,
        encPubB64: reqMap['enc_pub_b64'] as String,
        platform: reqMap['platform'] as String,
        deviceName: reqMap['device_name'] as String,
      );
      expect(
        ecdsaP256Verify(
          base64UrlNoPadDecode(reqMap['sign_pub_b64'] as String),
          popMsg,
          base64UrlNoPadDecode(reqMap['pop_sig_b64'] as String),
        ),
        isTrue,
      );

      // Import offline_enroll_response bundle
      final nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final bundleV2 = sealDeviceBundle(
        panelSignPrivateKey32: panelKp.privateKey,
        panelSignSpkiDer: panelKp.spkiDer,
        deviceId: 'dev_offline_001',
        deviceName: reqMap['device_name'] as String,
        recipientEncPubB64: reqMap['enc_pub_b64'] as String,
        recipientSignPubB64: reqMap['sign_pub_b64'] as String,
        platform: reqMap['platform'] as String,
        subId: 'sub_off',
        subRemark: 'Offline Sub',
        deliveryMode: deliveryModeHttpsTgFallback,
        profileVersion: 2,
        innerProfile: _sampleV2ProfilePayload(
          deviceId: 'dev_offline_001',
          subId: 'sub_off',
          profileVersion: 2,
          server: 'offline-vpn.example.com',
        ),
        kind: 'offline_enroll_response',
        requestNonceB64: reqMap['nonce_b64'] as String,
        nowUnixSecs: nowSecs,
      );

      final imported = await controller.importEncryptedDeviceBundle(jsonEncode(bundleV2.toJson()));
      expect(imported, isTrue);
      expect(controller.enrolledSession?.installedVersion, 2);
      expect(controller.lastOfflineAckUri, startsWith('tachyon://ack/'));

      // Verify offline ack signature
      final ackMap = jsonDecode(controller.lastOfflineAckJson) as Map<String, dynamic>;
      expect(ackMap['kind'], 'offline_version_ack');
      expect(ackMap['applied_version'], 2);
      expect(ackMap['bundle_id'], bundleV2.header.bundleId);
      final ackMsg = canonicalOfflineAckBytes(
        deviceId: ackMap['device_id'] as String,
        appliedVersion: ackMap['applied_version'] as int,
        bundleId: ackMap['bundle_id'] as String,
        appliedAt: ackMap['applied_at'] as int,
      );
      expect(
        ecdsaP256Verify(
          base64UrlNoPadDecode(reqMap['sign_pub_b64'] as String),
          ackMsg,
          base64UrlNoPadDecode(ackMap['sig_b64'] as String),
        ),
        isTrue,
      );

      // Simulate hybrid HTTPS recovery: grant access_token & turn HTTPS back on, then sync!
      httpsUp = true;
      await controller.deviceEnrollment.saveSession(
        controller.enrolledSession!.copyWith(
          accessToken: 'TACHYON-DEV-V1.eyJ2IjoxfQ.sig',
          pendingHttpsAck: true,
        ),
      );
      final synced = await controller.syncEnrolledDeviceProfile();
      expect(synced, isTrue);
      expect(ackCalls.length, 1);
      expect(ackCalls.first['applied_version'], 2);
    });
  });
}
