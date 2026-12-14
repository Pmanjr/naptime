import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:naptime/data/zte_integrity.dart';

import 'fake_zte.dart';

void main() {
  final key = ZteRsaPublicKey.tryParsePem(fakeZtePublicKeyPem)!;

  group('ZteRsaPublicKey', () {
    test('parses a SubjectPublicKeyInfo PEM', () {
      expect(key.size, 256);
      expect(key.modulus.bitLength, 2048);
      expect(key.exponent, BigInt.from(65537));
    });

    test('rejects anything that is not an RSA public key', () {
      expect(ZteRsaPublicKey.tryParsePem(''), isNull);
      expect(ZteRsaPublicKey.tryParsePem('not a key'), isNull);
      expect(
        ZteRsaPublicKey.tryParsePem(
          '-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----',
        ),
        isNull,
      );
      expect(
        ZteRsaPublicKey.tryParsePem(
          fakeZtePublicKeyPem.substring(0, fakeZtePublicKeyPem.length ~/ 2),
        ),
        isNull,
      );
    });

    test('encrypt is PKCS#1 v1.5 and decrypts with the private key', () {
      const message = 'a message for the router';
      final cipher = key.encrypt(message);

      expect(base64.decode(cipher), hasLength(256));
      expect(fakeZteDecrypt(cipher), message);
    });

    test('padding is random: same input, different output', () {
      final a = key.encrypt('same');
      final b = key.encrypt('same');
      expect(a, isNot(b));
      expect(fakeZteDecrypt(a), 'same');
      expect(fakeZteDecrypt(b), 'same');
    });

    test('works for every padding the generator can produce', () {
      final random = Random(7);
      for (var i = 0; i < 25; i++) {
        final message = 'm' * (1 + random.nextInt(200));
        expect(fakeZteDecrypt(key.encrypt(message, random: random)), message);
      }
    });

    test('refuses a message that does not fit', () {
      expect(() => key.encrypt('x' * 246), throwsArgumentError);
      expect(fakeZteDecrypt(key.encrypt('x' * 245)), 'x' * 245);
    });
  });

  group('page parsing', () {
    final pemInJs = fakeZtePublicKeyPem.replaceAll('\n', r'\n');
    final page =
        '<script>function asyEncode(srcStr)\n{\n'
        'var pubKey = "$pemInJs";\n'
        'var encrypt = new JSEncrypt();}\n'
        "commConf = JSON.parse('{\"devInfo\":{},\"IntegCheck\":true}');"
        '</script>';

    test('zteExtractPublicKey reads the key from the script', () {
      final found = zteExtractPublicKey(page)!;
      expect(found.modulus, key.modulus);
      expect(found.exponent, key.exponent);
      expect(zteExtractPublicKey('<html>nothing here</html>'), isNull);
      expect(zteExtractPublicKey('var pubKey = "garbage";'), isNull);
    });

    test('zteExtractIntegCheck reads the switch', () {
      expect(zteExtractIntegCheck(page), isTrue);
      expect(zteExtractIntegCheck('{"IntegCheck": false}'), isFalse);
      expect(zteExtractIntegCheck('<html></html>'), isNull);
    });
  });

  group('request signing', () {
    test('zteEncodeForm keeps order and percent-encodes like the page', () {
      expect(
        zteEncodeForm({
          'IF_ACTION': 'Apply',
          'SrcMacAddr': 'aa:bb:cc:dd:ee:01',
          'Name': 'naptime:a b&c=d',
          'Btn_apply_MACFilter': '',
          '_InstID': '-1',
        }),
        'IF_ACTION=Apply&SrcMacAddr=aa%3Abb%3Acc%3Add%3Aee%3A01'
        '&Name=naptime%3Aa%20b%26c%3Dd&Btn_apply_MACFilter=&_InstID=-1',
      );
      expect(zteEncodeForm(const {}), '');
    });

    test('zteCheckHeader encrypts the SHA-256 hex of the body', () {
      const body = 'IF_ACTION=Apply&_sessionTOKEN=fake';
      final header = zteCheckHeader(key, body);

      expect(
        fakeZteDecrypt(header),
        sha256.convert(utf8.encode(body)).toString(),
      );
      expect(
        fakeZteDecrypt(zteCheckHeader(key, '$body&x=1')),
        isNot(fakeZteDecrypt(header)),
      );
    });
  });
}
