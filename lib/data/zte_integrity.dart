import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Request signing as done by the ZTE web interface when its `IntegCheck`
/// option is on: every write carries a `Check` header holding the SHA-256
/// (hex) of the exact request body, RSA-encrypted with a public key that the
/// router publishes in its own pages.
///
/// Nothing here is secret: the key is the router's public key and is read
/// from the router at login, never stored.
class ZteRsaPublicKey {
  ZteRsaPublicKey(this.modulus, this.exponent);

  final BigInt modulus;
  final BigInt exponent;

  /// Size of the modulus in bytes.
  int get size => (modulus.bitLength + 7) ~/ 8;

  /// Parses an X.509 SubjectPublicKeyInfo PEM (`BEGIN PUBLIC KEY`). Returns
  /// null when [pem] is not an RSA public key.
  static ZteRsaPublicKey? tryParsePem(String pem) {
    final base64Body = pem
        .replaceAll(RegExp(r'-----(BEGIN|END) PUBLIC KEY-----'), '')
        .replaceAll(RegExp(r'\s'), '');
    try {
      // SEQUENCE { SEQUENCE { algorithm, params }, BIT STRING { key } }
      final info = _Der(base64.decode(base64Body)).sequence();
      info.skip();
      final bits = info.bitString();
      // SEQUENCE { INTEGER modulus, INTEGER publicExponent }
      final key = _Der(bits).sequence();
      final modulus = key.integer();
      final exponent = key.integer();
      if (modulus <= BigInt.zero || exponent <= BigInt.zero) return null;
      return ZteRsaPublicKey(modulus, exponent);
    } on FormatException {
      return null;
    } on RangeError {
      return null;
    }
  }

  /// RSAES-PKCS1-v1_5 encryption, base64 encoded (what JSEncrypt produces).
  String encrypt(String message, {Random? random}) {
    final data = utf8.encode(message);
    final k = size;
    if (data.length > k - 11) {
      throw ArgumentError('Message too long for this key.');
    }
    final rng = random ?? Random.secure();
    final block = Uint8List(k);
    block[1] = 0x02;
    final paddingEnd = k - data.length - 1;
    for (var i = 2; i < paddingEnd; i++) {
      block[i] = 1 + rng.nextInt(255); // padding bytes must be non-zero
    }
    block.setRange(paddingEnd + 1, k, data);

    final cipher = _toInt(block).modPow(exponent, modulus);
    return base64.encode(_toBytes(cipher, k));
  }

  static BigInt _toInt(List<int> bytes) {
    var value = BigInt.zero;
    for (final byte in bytes) {
      value = (value << 8) | BigInt.from(byte);
    }
    return value;
  }

  static Uint8List _toBytes(BigInt value, int length) {
    final out = Uint8List(length);
    var rest = value;
    final mask = BigInt.from(0xff);
    for (var i = length - 1; i >= 0; i--) {
      out[i] = (rest & mask).toInt();
      rest >>= 8;
    }
    return out;
  }
}

/// Minimal DER reader: just enough for an RSA SubjectPublicKeyInfo.
class _Der {
  _Der(this._bytes);

  final List<int> _bytes;
  int _offset = 0;

  List<int> _read(int tag) {
    if (_bytes[_offset] != tag) {
      throw const FormatException('Unexpected DER tag');
    }
    var length = _bytes[_offset + 1];
    _offset += 2;
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      if (count == 0 || count > 4) {
        throw const FormatException('Unsupported DER length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _bytes[_offset++];
      }
    }
    final value = _bytes.sublist(_offset, _offset + length);
    _offset += length;
    return value;
  }

  _Der sequence() => _Der(_read(0x30));

  /// Skips one element, whatever it is.
  void skip() => _read(_bytes[_offset]);

  /// Content of a BIT STRING without its "unused bits" prefix byte.
  List<int> bitString() => _read(0x03).sublist(1);

  BigInt integer() => ZteRsaPublicKey._toInt(_read(0x02));
}

final _pubKeyAssignment = RegExp(
  r'''pubKey\s*=\s*["'](-----BEGIN PUBLIC KEY-----.*?-----END PUBLIC KEY-----)''',
  dotAll: true,
);
final _integCheckFlag = RegExp(r'"IntegCheck"\s*:\s*(true|false)');

/// Finds the public key that a router page embeds as a JavaScript string
/// (`var pubKey = "-----BEGIN PUBLIC KEY-----\n..."`).
ZteRsaPublicKey? zteExtractPublicKey(String html) {
  final match = _pubKeyAssignment.firstMatch(html);
  if (match == null) return null;
  return ZteRsaPublicKey.tryParsePem(match[1]!.replaceAll(r'\n', '\n'));
}

/// Reads the `IntegCheck` switch from the page's configuration JSON. Null
/// when the page does not mention it.
bool? zteExtractIntegCheck(String html) {
  final match = _integCheckFlag.firstMatch(html);
  return match == null ? null : match[1] == 'true';
}

/// Encodes a form the way the web interface does and returns the exact body
/// string, so that the hash in the `Check` header matches what is sent.
String zteEncodeForm(Map<String, String> fields) => fields.entries
    .map((e) => '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}')
    .join('&');

/// Value of the `Check` header for [body].
String zteCheckHeader(ZteRsaPublicKey key, String body, {Random? random}) =>
    key.encrypt(sha256.convert(utf8.encode(body)).toString(), random: random);
