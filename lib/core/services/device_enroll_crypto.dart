import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int deviceAuthProtocolVersion = 2;

const String deliveryModeHttps = 'https';
const String deliveryModeHttpsTgFallback = 'https_tg_fallback';
const String deliveryModeTgOnly = 'tg_only';

const String popEnrollDomain = 'tachyon-enroll-pop-v1\n';
const String popPollDomain = 'tachyon-poll-pop-v1\n';
const String devTokenDomain = 'tachyon-dev-token-v1\n';
const String bundleSigDomain = 'tachyon-bundle-sig-v1\n';
const String bundleHkdfInfo = 'tachyon-device-bundle-v1';
const String offlineAckDomain = 'tachyon-offline-ack-v1\n';

String normalizeDeliveryMode(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'https':
    case 'https_only':
      return deliveryModeHttps;
    case 'tg_only':
    case 'telegram_only':
    case 'telegram':
      return deliveryModeTgOnly;
    default:
      return deliveryModeHttpsTgFallback;
  }
}

String normalizeUserCode(String raw) {
  final sb = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final cu = raw.codeUnitAt(i);
    if (cu >= 0x30 && cu <= 0x39) {
      sb.writeCharCode(cu);
    }
  }
  return sb.toString();
}

String formatUserCode(String raw) {
  final digits = normalizeUserCode(raw);
  if (digits.length == 6) {
    return '${digits.substring(0, 3)} ${digits.substring(3)}';
  }
  return digits;
}

String base64UrlNoPadEncode(List<int> bytes) {
  return base64UrlEncode(bytes).replaceAll('=', '');
}

Uint8List base64UrlNoPadDecode(String input) {
  var s = input.trim();
  if (s.isEmpty) {
    return Uint8List(0);
  }
  s = s.replaceAll('-', '+').replaceAll('_', '/');
  final mod = s.length % 4;
  if (mod == 1) {
    throw const FormatException('Invalid base64url length');
  }
  if (mod > 0) {
    s = s.padRight(s.length + (4 - mod), '=');
  }
  return Uint8List.fromList(base64.decode(s));
}

Uint8List base64FlexibleDecode(String input) {
  try {
    return base64UrlNoPadDecode(input);
  } catch (_) {
    var s = input.trim();
    final mod = s.length % 4;
    if (mod == 1) {
      throw const FormatException('Invalid base64 length');
    }
    if (mod > 0) {
      s = s.padRight(s.length + (4 - mod), '=');
    }
    return Uint8List.fromList(base64.decode(s));
  }
}

bool constantTimeEqualsBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

bool constantTimeEqualsStrings(String a, String b) {
  return constantTimeEqualsBytes(utf8.encode(a), utf8.encode(b));
}

String bytesToHexLower(List<int> bytes) {
  const hex = '0123456789abcdef';
  final out = StringBuffer();
  for (final b in bytes) {
    out.write(hex[(b >> 4) & 0x0f]);
    out.write(hex[b & 0x0f]);
  }
  return out.toString();
}

Uint8List randomBytes(int length, [Random? rng]) {
  final r = rng ?? Random.secure();
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = r.nextInt(256);
  }
  return out;
}

String randomAlnum(int length, [Random? rng]) {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  final r = rng ?? Random.secure();
  final sb = StringBuffer();
  for (var i = 0; i < length; i++) {
    sb.write(chars[r.nextInt(chars.length)]);
  }
  return sb.toString();
}

// ============================================================================
// HKDF-SHA256 (RFC 5869)
// ============================================================================

Uint8List hkdfExtract(List<int>? salt, List<int> ikm) {
  final effectiveSalt = (salt == null || salt.isEmpty) ? Uint8List(32) : salt;
  final mac = Hmac(sha256, effectiveSalt).convert(ikm);
  return Uint8List.fromList(mac.bytes);
}

Uint8List hkdfExpand(List<int> prk, List<int> info, int length) {
  if (length < 0 || length > 255 * 32) {
    throw ArgumentError.value(length, 'length', 'Invalid HKDF output length');
  }
  if (length == 0) return Uint8List(0);
  final n = (length + 31) ~/ 32;
  final okm = BytesBuilder(copy: false);
  var prev = const <int>[];
  for (var i = 1; i <= n; i++) {
    final input = BytesBuilder(copy: false)
      ..add(prev)
      ..add(info)
      ..addByte(i);
    prev = Hmac(sha256, prk).convert(input.takeBytes()).bytes;
    okm.add(prev);
  }
  return Uint8List.fromList(okm.takeBytes().sublist(0, length));
}

Uint8List hkdfSha256({
  List<int>? salt,
  required List<int> ikm,
  required List<int> info,
  required int length,
}) {
  final prk = hkdfExtract(salt, ikm);
  return hkdfExpand(prk, info, length);
}

// ============================================================================
// ChaCha20-Poly1305 AEAD (RFC 8439)
// ============================================================================

int _rotl32(int v, int shift) {
  final u = v & 0xffffffff;
  return ((u << shift) | (u >> (32 - shift))) & 0xffffffff;
}

int _readU32Le(List<int> data, int offset) {
  return (data[offset] & 0xff) |
      ((data[offset + 1] & 0xff) << 8) |
      ((data[offset + 2] & 0xff) << 16) |
      ((data[offset + 3] & 0xff) << 24);
}

void _writeU32Le(Uint8List out, int offset, int v) {
  out[offset] = v & 0xff;
  out[offset + 1] = (v >> 8) & 0xff;
  out[offset + 2] = (v >> 16) & 0xff;
  out[offset + 3] = (v >> 24) & 0xff;
}

void _quarterRound(Uint32List s, int a, int b, int c, int d) {
  s[a] = (s[a] + s[b]) & 0xffffffff;
  s[d] = _rotl32(s[d] ^ s[a], 16);

  s[c] = (s[c] + s[d]) & 0xffffffff;
  s[b] = _rotl32(s[b] ^ s[c], 12);

  s[a] = (s[a] + s[b]) & 0xffffffff;
  s[d] = _rotl32(s[d] ^ s[a], 8);

  s[c] = (s[c] + s[d]) & 0xffffffff;
  s[b] = _rotl32(s[b] ^ s[c], 7);
}

Uint8List chacha20Block(List<int> key32, int counter, List<int> nonce12) {
  if (key32.length != 32) {
    throw ArgumentError('ChaCha20 key must be 32 bytes');
  }
  if (nonce12.length != 12) {
    throw ArgumentError('ChaCha20 nonce must be 12 bytes');
  }
  final initial = Uint32List(16);
  initial[0] = 0x61707865;
  initial[1] = 0x3320646e;
  initial[2] = 0x79622d32;
  initial[3] = 0x6b206574;
  for (var i = 0; i < 8; i++) {
    initial[4 + i] = _readU32Le(key32, i * 4);
  }
  initial[12] = counter & 0xffffffff;
  for (var i = 0; i < 3; i++) {
    initial[13 + i] = _readU32Le(nonce12, i * 4);
  }

  final working = Uint32List.fromList(initial);
  for (var round = 0; round < 10; round++) {
    _quarterRound(working, 0, 4, 8, 12);
    _quarterRound(working, 1, 5, 9, 13);
    _quarterRound(working, 2, 6, 10, 14);
    _quarterRound(working, 3, 7, 11, 15);
    _quarterRound(working, 0, 5, 10, 15);
    _quarterRound(working, 1, 6, 11, 12);
    _quarterRound(working, 2, 7, 8, 13);
    _quarterRound(working, 3, 4, 9, 14);
  }

  final out = Uint8List(64);
  for (var i = 0; i < 16; i++) {
    _writeU32Le(out, i * 4, (working[i] + initial[i]) & 0xffffffff);
  }
  return out;
}

Uint8List chacha20Xor(
  List<int> key32,
  int initialCounter,
  List<int> nonce12,
  List<int> input,
) {
  final out = Uint8List(input.length);
  var counter = initialCounter;
  for (var offset = 0; offset < input.length; offset += 64) {
    final block = chacha20Block(key32, counter, nonce12);
    counter = (counter + 1) & 0xffffffff;
    final end = min(offset + 64, input.length);
    for (var i = offset; i < end; i++) {
      out[i] = input[i] ^ block[i - offset];
    }
  }
  return out;
}

BigInt _leBytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (var i = bytes.length - 1; i >= 0; i--) {
    result = (result << 8) | BigInt.from(bytes[i] & 0xff);
  }
  return result;
}

Uint8List _bigIntToLeBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  final mask = BigInt.from(0xff);
  for (var i = 0; i < length; i++) {
    out[i] = (v & mask).toInt();
    v >>= 8;
  }
  return out;
}

final BigInt _poly1305P = (BigInt.one << 130) - BigInt.from(5);
final BigInt _poly1305Mask128 = (BigInt.one << 128) - BigInt.one;

Uint8List poly1305Mac(List<int> key32, List<int> message) {
  if (key32.length != 32) {
    throw ArgumentError('Poly1305 key must be 32 bytes');
  }
  final rBytes = Uint8List.fromList(key32.sublist(0, 16));
  rBytes[3] &= 15;
  rBytes[7] &= 15;
  rBytes[11] &= 15;
  rBytes[15] &= 15;
  rBytes[4] &= 252;
  rBytes[8] &= 252;
  rBytes[12] &= 252;

  final r = _leBytesToBigInt(rBytes);
  final s = _leBytesToBigInt(key32.sublist(16, 32));
  var acc = BigInt.zero;

  for (var offset = 0; offset < message.length; offset += 16) {
    final end = min(offset + 16, message.length);
    final chunk = message.sublist(offset, end);
    final n = _leBytesToBigInt(chunk) + (BigInt.one << (8 * chunk.length));
    acc = ((acc + n) * r) % _poly1305P;
  }

  acc = (acc + s) & _poly1305Mask128;
  return _bigIntToLeBytes(acc, 16);
}

Uint8List _buildPoly1305AeadInput(List<int> aad, List<int> ciphertext) {
  final out = BytesBuilder(copy: false);
  out.add(aad);
  final aadPad = (16 - (aad.length % 16)) % 16;
  if (aadPad > 0) out.add(Uint8List(aadPad));
  out.add(ciphertext);
  final ctPad = (16 - (ciphertext.length % 16)) % 16;
  if (ctPad > 0) out.add(Uint8List(ctPad));
  out.add(_bigIntToLeBytes(BigInt.from(aad.length), 8));
  out.add(_bigIntToLeBytes(BigInt.from(ciphertext.length), 8));
  return out.takeBytes();
}

Uint8List chacha20Poly1305Encrypt({
  required List<int> key32,
  required List<int> nonce12,
  required List<int> plaintext,
  List<int> aad = const [],
}) {
  final otk = chacha20Block(key32, 0, nonce12).sublist(0, 32);
  final ciphertext = chacha20Xor(key32, 1, nonce12, plaintext);
  final macData = _buildPoly1305AeadInput(aad, ciphertext);
  final tag = poly1305Mac(otk, macData);
  final out = Uint8List(ciphertext.length + 16);
  out.setRange(0, ciphertext.length, ciphertext);
  out.setRange(ciphertext.length, out.length, tag);
  return out;
}

Uint8List chacha20Poly1305Decrypt({
  required List<int> key32,
  required List<int> nonce12,
  required List<int> ciphertextWithTag,
  List<int> aad = const [],
}) {
  if (ciphertextWithTag.length < 16) {
    throw const FormatException('Ciphertext too short');
  }
  final ctLen = ciphertextWithTag.length - 16;
  final ciphertext = ciphertextWithTag.sublist(0, ctLen);
  final tag = ciphertextWithTag.sublist(ctLen);
  final otk = chacha20Block(key32, 0, nonce12).sublist(0, 32);
  final macData = _buildPoly1305AeadInput(aad, ciphertext);
  final expectedTag = poly1305Mac(otk, macData);
  if (!constantTimeEqualsBytes(tag, expectedTag)) {
    throw const FormatException('AEAD tag verification failed');
  }
  return chacha20Xor(key32, 1, nonce12, ciphertext);
}

// ============================================================================
// X25519 (RFC 7748)
// ============================================================================

final BigInt _x25519P = (BigInt.one << 255) - BigInt.from(19);
final BigInt _x25519A24 = BigInt.from(121665);

class X25519KeyPair {
  const X25519KeyPair({required this.privateKey, required this.publicKey});

  final Uint8List privateKey;
  final Uint8List publicKey;
}

Uint8List _clampX25519Scalar(List<int> k) {
  if (k.length != 32) {
    throw ArgumentError('X25519 scalar must be 32 bytes');
  }
  final out = Uint8List.fromList(k);
  out[0] &= 248;
  out[31] &= 127;
  out[31] |= 64;
  return out;
}

BigInt _modP25519(BigInt v) {
  final r = v % _x25519P;
  return r.isNegative ? r + _x25519P : r;
}

Uint8List x25519ScalarMult(List<int> scalar32, List<int> uBytes32) {
  if (scalar32.length != 32 || uBytes32.length != 32) {
    throw ArgumentError('X25519 inputs must be 32 bytes');
  }
  final clamped = _clampX25519Scalar(scalar32);
  final k = _leBytesToBigInt(clamped);

  final uMasked = Uint8List.fromList(uBytes32);
  uMasked[31] &= 0x7f;
  final x1 = _modP25519(_leBytesToBigInt(uMasked));

  var x2 = BigInt.one;
  var z2 = BigInt.zero;
  var x3 = x1;
  var z3 = BigInt.one;
  var swap = 0;

  for (var t = 254; t >= 0; t--) {
    final kt = ((k >> t) & BigInt.one).toInt();
    swap ^= kt;
    if (swap != 0) {
      final tx = x2;
      x2 = x3;
      x3 = tx;
      final tz = z2;
      z2 = z3;
      z3 = tz;
    }
    swap = kt;

    final a = _modP25519(x2 + z2);
    final aa = _modP25519(a * a);
    final b = _modP25519(x2 - z2);
    final bb = _modP25519(b * b);
    final e = _modP25519(aa - bb);
    final c = _modP25519(x3 + z3);
    final d = _modP25519(x3 - z3);
    final da = _modP25519(d * a);
    final cb = _modP25519(c * b);

    final sumDaCb = _modP25519(da + cb);
    x3 = _modP25519(sumDaCb * sumDaCb);
    final diffDaCb = _modP25519(da - cb);
    z3 = _modP25519(x1 * _modP25519(diffDaCb * diffDaCb));
    x2 = _modP25519(aa * bb);
    z2 = _modP25519(e * _modP25519(aa + _modP25519(_x25519A24 * e)));
  }

  if (swap != 0) {
    final tx = x2;
    x2 = x3;
    x3 = tx;
    final tz = z2;
    z2 = z3;
    z3 = tz;
  }

  final z2Inv = z2.modPow(_x25519P - BigInt.two, _x25519P);
  final out = _modP25519(x2 * z2Inv);
  return _bigIntToLeBytes(out, 32);
}

Uint8List x25519PublicKey(List<int> privateKey32) {
  final basepoint = Uint8List(32)..[0] = 9;
  return x25519ScalarMult(privateKey32, basepoint);
}

bool isAllZero(List<int> bytes) {
  var acc = 0;
  for (final b in bytes) {
    acc |= b & 0xff;
  }
  return acc == 0;
}

Uint8List x25519SharedSecret(List<int> privateKey32, List<int> peerPublicKey32) {
  if (peerPublicKey32.length != 32 || isAllZero(peerPublicKey32)) {
    throw ArgumentError('Invalid X25519 peer public key');
  }
  final shared = x25519ScalarMult(privateKey32, peerPublicKey32);
  if (isAllZero(shared)) {
    throw StateError('X25519 shared secret is all-zero');
  }
  return shared;
}

X25519KeyPair generateX25519KeyPair([Random? rng]) {
  final priv = _clampX25519Scalar(randomBytes(32, rng));
  final pub = x25519PublicKey(priv);
  return X25519KeyPair(privateKey: priv, publicKey: pub);
}

// ============================================================================
// ECDSA P-256 (secp256r1) + RFC 6979 + SPKI DER
// ============================================================================

final BigInt _p256P = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);
final BigInt _p256A = _p256P - BigInt.from(3);
final BigInt _p256B = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);
final BigInt _p256Gx = BigInt.parse(
  '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
  radix: 16,
);
final BigInt _p256Gy = BigInt.parse(
  '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
  radix: 16,
);
final BigInt _p256N = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);
final BigInt _p256HalfN = _p256N >> 1;

const List<int> _p256SpkiPrefix = [
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86,
  0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a,
  0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03,
  0x42, 0x00,
];

class _JacPoint {
  const _JacPoint(this.x, this.y, this.z);

  final BigInt x;
  final BigInt y;
  final BigInt z;

  static final _JacPoint infinity = _JacPoint(BigInt.one, BigInt.one, BigInt.zero);

  bool get isInfinity => z == BigInt.zero;
}

class _AffPoint {
  const _AffPoint(this.x, this.y);

  final BigInt x;
  final BigInt y;
}

BigInt _modP256(BigInt v) {
  final r = v % _p256P;
  return r.isNegative ? r + _p256P : r;
}

BigInt _modN256(BigInt v) {
  final r = v % _p256N;
  return r.isNegative ? r + _p256N : r;
}

BigInt _beBytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b & 0xff);
  }
  return result;
}

Uint8List _bigIntToBeBytes(BigInt value, int length) {
  final out = Uint8List(length);
  var v = value;
  final mask = BigInt.from(0xff);
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (v & mask).toInt();
    v >>= 8;
  }
  return out;
}

_JacPoint _p256Double(_JacPoint p) {
  if (p.isInfinity || p.y == BigInt.zero) return _JacPoint.infinity;
  final delta = _modP256(p.z * p.z);
  final gamma = _modP256(p.y * p.y);
  final beta = _modP256(p.x * gamma);
  final alpha = _modP256(BigInt.from(3) * _modP256(p.x - delta) * _modP256(p.x + delta));
  final fourBeta = _modP256(BigInt.from(4) * beta);
  final x3 = _modP256(alpha * alpha - _modP256(BigInt.two * fourBeta));
  final yPlusZ = _modP256(p.y + p.z);
  final z3 = _modP256(yPlusZ * yPlusZ - gamma - delta);
  final gammaSq = _modP256(gamma * gamma);
  final y3 = _modP256(alpha * _modP256(fourBeta - x3) - _modP256(BigInt.from(8) * gammaSq));
  return _JacPoint(x3, y3, z3);
}

_JacPoint _p256Add(_JacPoint p1, _JacPoint p2) {
  if (p1.isInfinity) return p2;
  if (p2.isInfinity) return p1;

  final z1z1 = _modP256(p1.z * p1.z);
  final z2z2 = _modP256(p2.z * p2.z);
  final u1 = _modP256(p1.x * z2z2);
  final u2 = _modP256(p2.x * z1z1);
  final s1 = _modP256(p1.y * p2.z * z2z2);
  final s2 = _modP256(p2.y * p1.z * z1z1);

  if (u1 == u2) {
    if (s1 != s2) return _JacPoint.infinity;
    return _p256Double(p1);
  }

  final h = _modP256(u2 - u1);
  final twoH = _modP256(BigInt.two * h);
  final i = _modP256(twoH * twoH);
  final j = _modP256(h * i);
  final r = _modP256(BigInt.two * _modP256(s2 - s1));
  final v = _modP256(u1 * i);

  final x3 = _modP256(r * r - j - _modP256(BigInt.two * v));
  final y3 = _modP256(r * _modP256(v - x3) - _modP256(BigInt.two * _modP256(s1 * j)));
  final z1PlusZ2 = _modP256(p1.z + p2.z);
  final z3 = _modP256(_modP256(z1PlusZ2 * z1PlusZ2 - z1z1 - z2z2) * h);
  return _JacPoint(x3, y3, z3);
}

_JacPoint _p256ScalarMult(_AffPoint base, BigInt k) {
  if (k == BigInt.zero) return _JacPoint.infinity;
  var acc = _JacPoint.infinity;
  final baseJac = _JacPoint(base.x, base.y, BigInt.one);
  final bits = k.bitLength;
  for (var i = bits - 1; i >= 0; i--) {
    acc = _p256Double(acc);
    if (((k >> i) & BigInt.one) == BigInt.one) {
      acc = _p256Add(acc, baseJac);
    }
  }
  return acc;
}

_AffPoint? _p256ToAffine(_JacPoint p) {
  if (p.isInfinity) return null;
  final zInv = p.z.modInverse(_p256P);
  final zInv2 = _modP256(zInv * zInv);
  final zInv3 = _modP256(zInv2 * zInv);
  return _AffPoint(_modP256(p.x * zInv2), _modP256(p.y * zInv3));
}

bool _isP256OnCurve(BigInt x, BigInt y) {
  if (x < BigInt.zero || x >= _p256P || y < BigInt.zero || y >= _p256P) {
    return false;
  }
  final lhs = _modP256(y * y);
  final x2 = _modP256(x * x);
  final rhs = _modP256(_modP256(x2 * x) + _modP256(_p256A * x) + _p256B);
  return lhs == rhs;
}

class P256KeyPair {
  const P256KeyPair({required this.privateKey, required this.spkiDer});

  final Uint8List privateKey;
  final Uint8List spkiDer;

  String get spkiB64 => base64UrlNoPadEncode(spkiDer);

  String get keyThumbprint => computeKeyThumbprint(spkiDer);
}

Uint8List _encodeP256Spki(_AffPoint pub) {
  final out = Uint8List(91);
  out.setRange(0, 26, _p256SpkiPrefix);
  out[26] = 0x04;
  out.setRange(27, 59, _bigIntToBeBytes(pub.x, 32));
  out.setRange(59, 91, _bigIntToBeBytes(pub.y, 32));
  return out;
}

_AffPoint _decodeP256Spki(List<int> spkiDer) {
  if (spkiDer.length != 91) {
    throw FormatException('Invalid P-256 SPKI length: ${spkiDer.length}');
  }
  for (var i = 0; i < 26; i++) {
    if (spkiDer[i] != _p256SpkiPrefix[i]) {
      throw const FormatException('Invalid P-256 SPKI ASN.1 prefix');
    }
  }
  if (spkiDer[26] != 0x04) {
    throw const FormatException('Expected uncompressed P-256 point');
  }
  final x = _beBytesToBigInt(spkiDer.sublist(27, 59));
  final y = _beBytesToBigInt(spkiDer.sublist(59, 91));
  if (!_isP256OnCurve(x, y)) {
    throw const FormatException('P-256 public point is not on curve');
  }
  return _AffPoint(x, y);
}

bool isValidP256Spki(List<int> spkiDer) {
  try {
    _decodeP256Spki(spkiDer);
    return true;
  } catch (_) {
    return false;
  }
}

Uint8List p256SpkiFromPrivate(List<int> privateKey32) {
  if (privateKey32.length != 32) {
    throw ArgumentError('P-256 private key must be 32 bytes');
  }
  final d = _beBytesToBigInt(privateKey32);
  if (d <= BigInt.zero || d >= _p256N) {
    throw ArgumentError('P-256 private scalar out of range');
  }
  final pt = _p256ToAffine(_p256ScalarMult(_AffPoint(_p256Gx, _p256Gy), d));
  if (pt == null) {
    throw StateError('Invalid P-256 public point');
  }
  return _encodeP256Spki(pt);
}

P256KeyPair generateP256KeyPair([Random? rng]) {
  while (true) {
    final priv = randomBytes(32, rng);
    final d = _beBytesToBigInt(priv);
    if (d > BigInt.zero && d < _p256N) {
      final spki = p256SpkiFromPrivate(priv);
      return P256KeyPair(privateKey: priv, spkiDer: spki);
    }
  }
}

class PanelFingerprint {
  const PanelFingerprint({required this.keyId, required this.fingerprint});

  final String keyId;
  final String fingerprint;
}

PanelFingerprint computePanelFingerprint(List<int> spkiDer) {
  final digest = sha256.convert(spkiDer).bytes;
  final hexAll = bytesToHexLower(digest);
  final keyId = hexAll.substring(0, 16);
  final up = hexAll.toUpperCase();
  final fp =
      'TP-${up.substring(0, 4)}-${up.substring(4, 8)}-${up.substring(8, 12)}-${up.substring(12, 16)}';
  return PanelFingerprint(keyId: keyId, fingerprint: fp);
}

String computeKeyThumbprint(List<int> spkiDer) {
  final digest = sha256.convert(spkiDer).bytes;
  return base64UrlNoPadEncode(digest);
}

Uint8List ecdsaP256Sign(List<int> privateKey32, List<int> message) {
  if (privateKey32.length != 32) {
    throw ArgumentError('P-256 private key must be 32 bytes');
  }
  final d = _beBytesToBigInt(privateKey32);
  if (d <= BigInt.zero || d >= _p256N) {
    throw ArgumentError('P-256 private scalar out of range');
  }

  final h1 = sha256.convert(message).bytes;
  final z = _modN256(_beBytesToBigInt(h1));
  final xOctets = _bigIntToBeBytes(d, 32);
  final hOctets = _bigIntToBeBytes(z, 32);

  var v = Uint8List(32)..fillRange(0, 32, 0x01);
  var k = Uint8List(32);

  List<int> hmacSha256(List<int> key, List<int> data) =>
      Hmac(sha256, key).convert(data).bytes;

  k = Uint8List.fromList(hmacSha256(k, [...v, 0x00, ...xOctets, ...hOctets]));
  v = Uint8List.fromList(hmacSha256(k, v));
  k = Uint8List.fromList(hmacSha256(k, [...v, 0x01, ...xOctets, ...hOctets]));
  v = Uint8List.fromList(hmacSha256(k, v));

  final g = _AffPoint(_p256Gx, _p256Gy);
  while (true) {
    v = Uint8List.fromList(hmacSha256(k, v));
    final cand = _beBytesToBigInt(v);
    if (cand > BigInt.zero && cand < _p256N) {
      final pt = _p256ToAffine(_p256ScalarMult(g, cand));
      if (pt != null) {
        final r = _modN256(pt.x);
        if (r != BigInt.zero) {
          final kInv = cand.modInverse(_p256N);
          var s = _modN256(kInv * _modN256(z + _modN256(r * d)));
          if (s != BigInt.zero) {
            if (s > _p256HalfN) {
              s = _p256N - s;
            }
            final sig = Uint8List(64);
            sig.setRange(0, 32, _bigIntToBeBytes(r, 32));
            sig.setRange(32, 64, _bigIntToBeBytes(s, 32));
            return sig;
          }
        }
      }
    }
    k = Uint8List.fromList(hmacSha256(k, [...v, 0x00]));
    v = Uint8List.fromList(hmacSha256(k, v));
  }
}

bool ecdsaP256Verify(List<int> spkiDer, List<int> message, List<int> sig64) {
  if (sig64.length != 64) return false;
  final _AffPoint q;
  try {
    q = _decodeP256Spki(spkiDer);
  } catch (_) {
    return false;
  }

  final r = _beBytesToBigInt(sig64.sublist(0, 32));
  final s = _beBytesToBigInt(sig64.sublist(32, 64));
  if (r <= BigInt.zero || r >= _p256N || s <= BigInt.zero || s >= _p256N) {
    return false;
  }

  final h1 = sha256.convert(message).bytes;
  final e = _modN256(_beBytesToBigInt(h1));
  final w = s.modInverse(_p256N);
  final u1 = _modN256(e * w);
  final u2 = _modN256(r * w);

  final p1 = _p256ScalarMult(_AffPoint(_p256Gx, _p256Gy), u1);
  final p2 = _p256ScalarMult(q, u2);
  final sum = _p256ToAffine(_p256Add(p1, p2));
  if (sum == null) return false;

  return _modN256(sum.x) == r;
}

// ============================================================================
// PoP Transcripts, DPoP (RFC 9449), Offline Receipts & TACHYON-BUNDLE-V1
// ============================================================================

Uint8List canonicalEnrollPopBytes({
  required String nonceB64,
  required String encPubB64,
  required String platform,
  required String deviceName,
}) {
  final str =
      '$popEnrollDomain${nonceB64.trim()}\n${encPubB64.trim()}\n${platform.trim()}\n${deviceName.trim()}';
  return Uint8List.fromList(utf8.encode(str));
}

Uint8List canonicalPollPopBytes({
  required String requestId,
  required String nonceB64,
}) {
  final str = '$popPollDomain${requestId.trim()}\n${nonceB64.trim()}';
  return Uint8List.fromList(utf8.encode(str));
}

Uint8List canonicalOfflineAckBytes({
  required String deviceId,
  required int appliedVersion,
  required String bundleId,
  required int appliedAt,
}) {
  final str =
      '$offlineAckDomain${deviceId.trim()}\n$appliedVersion\n${bundleId.trim()}\n$appliedAt';
  return Uint8List.fromList(utf8.encode(str));
}

String signEnrollPop({
  required List<int> signPrivateKey32,
  required String nonceB64,
  required String encPubB64,
  required String platform,
  required String deviceName,
}) {
  final msg = canonicalEnrollPopBytes(
    nonceB64: nonceB64,
    encPubB64: encPubB64,
    platform: platform,
    deviceName: deviceName,
  );
  return base64UrlNoPadEncode(ecdsaP256Sign(signPrivateKey32, msg));
}

String signPollPop({
  required List<int> signPrivateKey32,
  required String requestId,
  required String nonceB64,
}) {
  final msg = canonicalPollPopBytes(requestId: requestId, nonceB64: nonceB64);
  return base64UrlNoPadEncode(ecdsaP256Sign(signPrivateKey32, msg));
}

String signOfflineAck({
  required List<int> signPrivateKey32,
  required String deviceId,
  required int appliedVersion,
  required String bundleId,
  required int appliedAt,
}) {
  final msg = canonicalOfflineAckBytes(
    deviceId: deviceId,
    appliedVersion: appliedVersion,
    bundleId: bundleId,
    appliedAt: appliedAt,
  );
  return base64UrlNoPadEncode(ecdsaP256Sign(signPrivateKey32, msg));
}

String buildDpopProof({
  required List<int> signPrivateKey32,
  required String method,
  required String url,
  required String accessToken,
  int? iat,
  String? jti,
  Random? rng,
}) {
  final hdr = <String, dynamic>{
    'typ': 'dpop+jwt',
    'alg': 'ES256',
  };
  final nowSecs = iat ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
  final tokenHash = sha256.convert(utf8.encode(accessToken)).bytes;
  final claims = <String, dynamic>{
    'htm': method.trim().toUpperCase(),
    'htu': url.trim(),
    'iat': nowSecs,
    'jti': (jti != null && jti.trim().length >= 8)
        ? jti.trim()
        : base64UrlNoPadEncode(randomBytes(16, rng)),
    'ath': base64UrlNoPadEncode(tokenHash),
  };
  final hdrB64 = base64UrlNoPadEncode(utf8.encode(jsonEncode(hdr)));
  final bodyB64 = base64UrlNoPadEncode(utf8.encode(jsonEncode(claims)));
  final signingInput = '$hdrB64.$bodyB64';
  final sig = ecdsaP256Sign(signPrivateKey32, utf8.encode(signingInput));
  return '$signingInput.${base64UrlNoPadEncode(sig)}';
}

enum BundleRejectReason {
  invalidFormat('invalid_format', 'Некорректный формат файла пакета'),
  untrustedPanelFingerprint(
    'untrusted_panel_fingerprint',
    'Отпечаток панели не совпадает с доверенным якорем',
  ),
  invalidSignature('invalid_signature', 'Цифровая подпись панели недействительна'),
  wrongRecipient('wrong_recipient', 'Файл зашифрован для другого устройства'),
  nonceMismatch('nonce_mismatch', 'Одноразовый nonce запроса привязки не совпадает'),
  bundleExpired('bundle_expired', 'Срок действия файла .tachyon-bundle истёк'),
  rollbackRejected(
    'rollback_rejected',
    'Версия профиля в пакете не новее уже установленной (откат отклонён)',
  ),
  decryptionFailed('decryption_failed', 'Ошибка расшифровки пакета'),
  corruptPayload('corrupt_payload', 'Повреждённое содержимое профиля в пакете');

  const BundleRejectReason(this.code, this.messageRu);

  final String code;
  final String messageRu;
}

class BundleValidationException implements Exception {
  const BundleValidationException(this.reason, [this.detail = '']);

  final BundleRejectReason reason;
  final String detail;

  @override
  String toString() => detail.isEmpty
      ? '${reason.messageRu} (${reason.code})'
      : '${reason.messageRu} (${reason.code}): $detail';
}

class EncryptedBundleHeader {
  const EncryptedBundleHeader({
    required this.v,
    required this.kind,
    required this.bundleId,
    required this.panelKeyId,
    required this.panelFp,
    required this.deviceId,
    required this.deviceName,
    required this.recipientEncPubB64,
    required this.recipientSignPubB64,
    required this.platform,
    required this.subId,
    required this.subRemark,
    required this.deliveryMode,
    required this.profileVersion,
    required this.issuedAt,
    required this.bundleExpiresAt,
    required this.subExpiresAt,
    required this.credentialsExpiresAt,
    this.requestNonceB64 = '',
    required this.ephemeralX25519PubB64,
    required this.nonce12B64,
  });

  final int v;
  final String kind;
  final String bundleId;
  final String panelKeyId;
  final String panelFp;
  final String deviceId;
  final String deviceName;
  final String recipientEncPubB64;
  final String recipientSignPubB64;
  final String platform;
  final String subId;
  final String subRemark;
  final String deliveryMode;
  final int profileVersion;
  final int issuedAt;
  final int bundleExpiresAt;
  final int subExpiresAt;
  final int credentialsExpiresAt;
  final String requestNonceB64;
  final String ephemeralX25519PubB64;
  final String nonce12B64;

  /// Exact Rust `serde_json::to_vec(&EncryptedBundleHeader)` field order and omission rules.
  Map<String, dynamic> toOrderedJson() {
    final map = <String, dynamic>{
      'v': v,
      'kind': kind,
      'bundle_id': bundleId,
      'panel_key_id': panelKeyId,
      'panel_fp': panelFp,
      'device_id': deviceId,
      'device_name': deviceName,
      'recipient_enc_pub_b64': recipientEncPubB64,
      'recipient_sign_pub_b64': recipientSignPubB64,
      'platform': platform,
      'sub_id': subId,
      'sub_remark': subRemark,
      'delivery_mode': deliveryMode,
      'profile_version': profileVersion,
      'issued_at': issuedAt,
      'bundle_expires_at': bundleExpiresAt,
      'sub_expires_at': subExpiresAt,
      'credentials_expires_at': credentialsExpiresAt,
    };
    if (requestNonceB64.isNotEmpty) {
      map['request_nonce_b64'] = requestNonceB64;
    }
    map['ephemeral_x25519_pub_b64'] = ephemeralX25519PubB64;
    map['nonce_12_b64'] = nonce12B64;
    return map;
  }

  Uint8List toCanonicalJsonBytes() {
    return Uint8List.fromList(utf8.encode(jsonEncode(toOrderedJson())));
  }

  static EncryptedBundleHeader fromJson(Map<String, dynamic> json) {
    int reqInt(String key) {
      final raw = json[key];
      if (raw is int) return raw;
      if (raw is num) return raw.toInt();
      throw FormatException('Missing integer header field: $key');
    }

    String reqStr(String key) {
      final raw = json[key];
      if (raw is String) return raw;
      throw FormatException('Missing string header field: $key');
    }

    return EncryptedBundleHeader(
      v: reqInt('v'),
      kind: reqStr('kind'),
      bundleId: reqStr('bundle_id'),
      panelKeyId: reqStr('panel_key_id'),
      panelFp: reqStr('panel_fp'),
      deviceId: reqStr('device_id'),
      deviceName: reqStr('device_name'),
      recipientEncPubB64: reqStr('recipient_enc_pub_b64'),
      recipientSignPubB64: reqStr('recipient_sign_pub_b64'),
      platform: reqStr('platform'),
      subId: reqStr('sub_id'),
      subRemark: reqStr('sub_remark'),
      deliveryMode: reqStr('delivery_mode'),
      profileVersion: reqInt('profile_version'),
      issuedAt: reqInt('issued_at'),
      bundleExpiresAt: reqInt('bundle_expires_at'),
      subExpiresAt: reqInt('sub_expires_at'),
      credentialsExpiresAt: reqInt('credentials_expires_at'),
      requestNonceB64: (json['request_nonce_b64'] as String?) ?? '',
      ephemeralX25519PubB64: reqStr('ephemeral_x25519_pub_b64'),
      nonce12B64: reqStr('nonce_12_b64'),
    );
  }
}

class TachyonEncryptedBundle {
  const TachyonEncryptedBundle({
    required this.format,
    required this.header,
    required this.ciphertextB64,
    required this.panelSigB64,
  });

  final String format;
  final EncryptedBundleHeader header;
  final String ciphertextB64;
  final String panelSigB64;

  Map<String, dynamic> toJson() => {
        'format': format,
        'header': header.toOrderedJson(),
        'ciphertext_b64': ciphertextB64,
        'panel_sig_b64': panelSigB64,
      };

  static TachyonEncryptedBundle fromJson(Map<String, dynamic> json) {
    final format = json['format'];
    final headerRaw = json['header'];
    final ciphertextB64 = json['ciphertext_b64'];
    final panelSigB64 = json['panel_sig_b64'];
    if (format is! String ||
        headerRaw is! Map ||
        ciphertextB64 is! String ||
        panelSigB64 is! String) {
      throw const BundleValidationException(BundleRejectReason.invalidFormat);
    }
    try {
      return TachyonEncryptedBundle(
        format: format,
        header: EncryptedBundleHeader.fromJson(Map<String, dynamic>.from(headerRaw)),
        ciphertextB64: ciphertextB64,
        panelSigB64: panelSigB64,
      );
    } catch (_) {
      throw const BundleValidationException(BundleRejectReason.invalidFormat);
    }
  }
}

class OpenedDeviceBundle {
  const OpenedDeviceBundle({required this.header, required this.payload});

  final EncryptedBundleHeader header;
  final Map<String, dynamic> payload;
}

Uint8List _bundleSigInput(List<int> headerBytes, List<int> ciphertext) {
  final out = BytesBuilder(copy: false)
    ..add(utf8.encode(bundleSigDomain))
    ..add(headerBytes)
    ..addByte(0x0a)
    ..add(ciphertext);
  return out.takeBytes();
}

Uint8List deriveBundleAeadKey(List<int> sharedSecret32, List<int> headerBytes) {
  final salt = sha256.convert(headerBytes).bytes;
  return hkdfSha256(
    salt: salt,
    ikm: sharedSecret32,
    info: utf8.encode(bundleHkdfInfo),
    length: 32,
  );
}

TachyonEncryptedBundle sealDeviceBundle({
  required List<int> panelSignPrivateKey32,
  required List<int> panelSignSpkiDer,
  required String deviceId,
  required String deviceName,
  required String recipientEncPubB64,
  required String recipientSignPubB64,
  required String platform,
  required String subId,
  required String subRemark,
  required String deliveryMode,
  required int profileVersion,
  required Map<String, dynamic> innerProfile,
  String kind = 'profile_update',
  int bundleTtlSecs = 86400,
  int subExpiresAt = 0,
  int credentialsExpiresAt = 0,
  String requestNonceB64 = '',
  int? nowUnixSecs,
  String? bundleId,
  Random? rng,
}) {
  final now = nowUnixSecs ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
  final ttl = bundleTtlSecs <= 0 ? 86400 : bundleTtlSecs;
  final panelFp = computePanelFingerprint(panelSignSpkiDer);
  final recipientPub = base64UrlNoPadDecode(recipientEncPubB64.trim());
  final eph = generateX25519KeyPair(rng);
  final shared = x25519SharedSecret(eph.privateKey, recipientPub);
  final nonce12 = randomBytes(12, rng);

  final header = EncryptedBundleHeader(
    v: 1,
    kind: kind,
    bundleId: bundleId ?? 'bnd_${bytesToHexLower(randomBytes(8, rng))}',
    panelKeyId: panelFp.keyId,
    panelFp: panelFp.fingerprint,
    deviceId: deviceId,
    deviceName: deviceName,
    recipientEncPubB64: recipientEncPubB64,
    recipientSignPubB64: recipientSignPubB64,
    platform: platform,
    subId: subId,
    subRemark: subRemark,
    deliveryMode: normalizeDeliveryMode(deliveryMode),
    profileVersion: profileVersion < 1 ? 1 : profileVersion,
    issuedAt: now,
    bundleExpiresAt: now + ttl,
    subExpiresAt: subExpiresAt,
    credentialsExpiresAt: credentialsExpiresAt,
    requestNonceB64: requestNonceB64,
    ephemeralX25519PubB64: base64UrlNoPadEncode(eph.publicKey),
    nonce12B64: base64UrlNoPadEncode(nonce12),
  );

  final headerBytes = header.toCanonicalJsonBytes();
  final plainBytes = utf8.encode(jsonEncode(innerProfile));
  final compressed = gzip.encode(plainBytes);
  final aeadKey = deriveBundleAeadKey(shared, headerBytes);
  final ciphertext = chacha20Poly1305Encrypt(
    key32: aeadKey,
    nonce12: nonce12,
    plaintext: compressed,
    aad: headerBytes,
  );
  final sigInput = _bundleSigInput(headerBytes, ciphertext);
  final sig = ecdsaP256Sign(panelSignPrivateKey32, sigInput);

  return TachyonEncryptedBundle(
    format: 'tachyon-bundle-v1',
    header: header,
    ciphertextB64: base64UrlNoPadEncode(ciphertext),
    panelSigB64: base64UrlNoPadEncode(sig),
  );
}

OpenedDeviceBundle openDeviceBundle({
  required TachyonEncryptedBundle bundle,
  required List<int> deviceX25519PrivateKey32,
  required String deviceSignPubB64,
  required String trustedPanelPubB64,
  required String expectedPanelFp,
  required int installedVersion,
  String? expectedRequestNonce,
  int? nowUnixSecs,
}) {
  if (bundle.format != 'tachyon-bundle-v1' || bundle.header.v != 1) {
    throw const BundleValidationException(BundleRejectReason.invalidFormat);
  }

  final Uint8List panelSpkiDer;
  try {
    panelSpkiDer = base64UrlNoPadDecode(trustedPanelPubB64.trim());
    _decodeP256Spki(panelSpkiDer);
  } catch (_) {
    throw const BundleValidationException(BundleRejectReason.untrustedPanelFingerprint);
  }
  final computedFp = computePanelFingerprint(panelSpkiDer).fingerprint;
  final expectedFpTrimmed = expectedPanelFp.trim();
  if (expectedFpTrimmed.isEmpty ||
      !constantTimeEqualsStrings(computedFp, expectedFpTrimmed) ||
      !constantTimeEqualsStrings(bundle.header.panelFp, expectedFpTrimmed)) {
    throw const BundleValidationException(BundleRejectReason.untrustedPanelFingerprint);
  }

  final Uint8List headerBytes;
  final Uint8List ciphertext;
  try {
    headerBytes = bundle.header.toCanonicalJsonBytes();
    ciphertext = base64UrlNoPadDecode(bundle.ciphertextB64.trim());
  } catch (_) {
    throw const BundleValidationException(BundleRejectReason.invalidFormat);
  }

  final Uint8List sigRaw;
  try {
    sigRaw = base64UrlNoPadDecode(bundle.panelSigB64.trim());
  } catch (_) {
    throw const BundleValidationException(BundleRejectReason.invalidSignature);
  }
  final sigInput = _bundleSigInput(headerBytes, ciphertext);
  if (!ecdsaP256Verify(panelSpkiDer, sigInput, sigRaw)) {
    throw const BundleValidationException(BundleRejectReason.invalidSignature);
  }

  final localEncPubB64 = base64UrlNoPadEncode(x25519PublicKey(deviceX25519PrivateKey32));
  if (!constantTimeEqualsStrings(bundle.header.recipientEncPubB64, localEncPubB64) ||
      !constantTimeEqualsStrings(bundle.header.recipientSignPubB64, deviceSignPubB64.trim())) {
    throw const BundleValidationException(BundleRejectReason.wrongRecipient);
  }

  if (expectedRequestNonce != null &&
      !constantTimeEqualsStrings(bundle.header.requestNonceB64, expectedRequestNonce.trim())) {
    throw const BundleValidationException(BundleRejectReason.nonceMismatch);
  }

  final now = nowUnixSecs ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000);
  if (bundle.header.bundleExpiresAt > 0 && now >= bundle.header.bundleExpiresAt) {
    throw const BundleValidationException(BundleRejectReason.bundleExpired);
  }

  if (bundle.header.profileVersion <= installedVersion) {
    throw const BundleValidationException(BundleRejectReason.rollbackRejected);
  }

  final Uint8List ephPubBytes;
  final Uint8List nonceBytes;
  final Uint8List shared;
  final Uint8List compressed;
  try {
    ephPubBytes = base64UrlNoPadDecode(bundle.header.ephemeralX25519PubB64.trim());
    nonceBytes = base64UrlNoPadDecode(bundle.header.nonce12B64.trim());
    if (ephPubBytes.length != 32 || isAllZero(ephPubBytes) || nonceBytes.length != 12) {
      throw const FormatException('Invalid ephemeral key or nonce');
    }
    shared = x25519SharedSecret(deviceX25519PrivateKey32, ephPubBytes);
    final aeadKey = deriveBundleAeadKey(shared, headerBytes);
    compressed = chacha20Poly1305Decrypt(
      key32: aeadKey,
      nonce12: nonceBytes,
      ciphertextWithTag: ciphertext,
      aad: headerBytes,
    );
  } catch (_) {
    throw const BundleValidationException(BundleRejectReason.decryptionFailed);
  }

  try {
    final plainBytes = gzip.decode(compressed);
    final decoded = jsonDecode(utf8.decode(plainBytes));
    if (decoded is! Map) {
      throw const FormatException('Inner payload is not JSON object');
    }
    return OpenedDeviceBundle(
      header: bundle.header,
      payload: Map<String, dynamic>.from(decoded),
    );
  } catch (_) {
    throw const BundleValidationException(BundleRejectReason.corruptPayload);
  }
}
