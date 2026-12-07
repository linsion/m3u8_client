import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:m3u8_client/services/modern_proxy_protocols.dart';
import 'package:m3u8_client/services/proxy_routing_service.dart';

Uint8List _hexToBytes(String hex) {
  final clean = hex.replaceAll(RegExp(r'\s+'), '');
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _bytesToHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _encodeVarInt(int value) {
  if (value <= 63) return Uint8List.fromList([value]);
  if (value <= 16383) {
    return Uint8List.fromList([0x40 | ((value >> 8) & 0x3f), value & 0xff]);
  }
  return Uint8List.fromList([
    0x80 | ((value >> 24) & 0x3f),
    (value >> 16) & 0xff,
    (value >> 8) & 0xff,
    value & 0xff,
  ]);
}

({int value, int bytesRead}) _decodeVarInt(Uint8List data, int offset) {
  final first = data[offset];
  final prefix = first >> 6;
  final len = 1 << prefix;
  var v = first & 0x3f;
  for (var i = 1; i < len; i++) {
    v = (v << 8) | data[offset + i];
  }
  return (value: v, bytesRead: len);
}

void main() {
  tearDown(() {
    ModernProxyProtocols.clearPooledSessions();
    LocalProxyTunnelBridge.clearTransientNetworkCaches();
  });

  group('ModernProxyCrypto RFC Test Vectors', () {
    test('RFC 7748 §6.1 X25519 scalar multiplication & public key derivation', () {
      final alicePriv = _hexToBytes(
        '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a',
      );
      final expectedAlicePub = _hexToBytes(
        '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
      );
      final bobPriv = _hexToBytes(
        '5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb',
      );
      final expectedBobPub = _hexToBytes(
        'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f',
      );
      final expectedShared = _hexToBytes(
        '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742',
      );

      final alicePub = ModernProxyCrypto.x25519PublicFromPrivate(alicePriv);
      final bobPub = ModernProxyCrypto.x25519PublicFromPrivate(bobPriv);
      expect(_bytesToHex(alicePub), _bytesToHex(expectedAlicePub));
      expect(_bytesToHex(bobPub), _bytesToHex(expectedBobPub));

      final shared1 = ModernProxyCrypto.x25519ScalarMult(alicePriv, bobPub);
      final shared2 = ModernProxyCrypto.x25519ScalarMult(bobPriv, alicePub);
      expect(_bytesToHex(shared1), _bytesToHex(expectedShared));
      expect(_bytesToHex(shared2), _bytesToHex(expectedShared));
    });

    test('RFC 8439 §2.8.2 ChaCha20-Poly1305 AEAD with AAD & tamper check', () {
      final key = _hexToBytes(
        '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f',
      );
      final nonce = _hexToBytes('070000004041424344454647');
      final aad = _hexToBytes('50515253c0c1c2c3c4c5c6c7');
      final plaintext = Uint8List.fromList(
        utf8.encode(
          "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
        ),
      );
      final expectedTag = _hexToBytes('1ae10b594f09e26a7e902ecbd0600691');

      final sealed = ModernProxyCrypto.chacha20Poly1305Encrypt(
        key: key,
        nonce: nonce,
        plaintext: plaintext,
        aad: aad,
      );
      expect(
        _bytesToHex(sealed.sublist(sealed.length - 16)),
        _bytesToHex(expectedTag),
      );

      final opened = ModernProxyCrypto.chacha20Poly1305Decrypt(
        key: key,
        nonce: nonce,
        ciphertextWithTag: sealed,
        aad: aad,
      );
      expect(opened, isNotNull);
      expect(utf8.decode(opened!), utf8.decode(plaintext));

      // Tampering with AAD or ciphertext must return null
      final badAad = Uint8List.fromList(aad)..[0] ^= 0xff;
      expect(
        ModernProxyCrypto.chacha20Poly1305Decrypt(
          key: key,
          nonce: nonce,
          ciphertextWithTag: sealed,
          aad: badAad,
        ),
        isNull,
      );
    });

    test('RFC 9001 Appendix A.1 QUIC v1 Initial secret & key derivation', () {
      final initialSalt = _hexToBytes('38762cf7f55934b34d179ae6a4c80cadccbb7f0a');
      final clientDstCid = _hexToBytes('8394c8f03e515708');
      final initialSecret =
          ModernProxyCrypto.hkdfExtract(initialSalt, clientDstCid);
      expect(
        _bytesToHex(initialSecret),
        '7db5df06e7a69e432496adedb00851923595221596ae2ae9fb8115c1e9ed0a44',
      );

      final clientInitialSecret = ModernProxyCrypto.tls13HkdfExpandLabel(
        initialSecret,
        'client in',
        const [],
        32,
      );
      expect(
        _bytesToHex(clientInitialSecret),
        'c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea',
      );

      final quicKey = ModernProxyCrypto.tls13HkdfExpandLabel(
        clientInitialSecret,
        'quic key',
        const [],
        16,
      );
      final quicIv = ModernProxyCrypto.tls13HkdfExpandLabel(
        clientInitialSecret,
        'quic iv',
        const [],
        12,
      );
      final quicHp = ModernProxyCrypto.tls13HkdfExpandLabel(
        clientInitialSecret,
        'quic hp',
        const [],
        16,
      );
      expect(_bytesToHex(quicKey), '1f369613dd76d5467730efcbe3b1a22d');
      expect(_bytesToHex(quicIv), 'fa044b2f42a3fd3b46fb255c');
      expect(_bytesToHex(quicHp), '9f50449e04a0e810283a1e9933adedd2');
    });

    test('BLAKE3 Official Test Vector (derive_key)', () {
      // Official BLAKE3 test_vectors.json input len 3 (00 01 02) under context
      // "BLAKE3 2019-12-27 16:29:52 test vectors context"
      final input = Uint8List.fromList([0x00, 0x01, 0x02]);
      final derived = ModernProxyCrypto.blake3DeriveKey(
        'BLAKE3 2019-12-27 16:29:52 test vectors context',
        input,
        outLen: 32,
      );
      expect(
        _bytesToHex(derived),
        '440aba35cb006b61fc17c0529255de438efc06a8c9ebf3f2ddac3b5a86705797',
      );
    });
  });

  group('Modern Subscription & Share URI Parsing', () {
    test('Parses hy2:// with Salamander obfs, port hopping, insecure=1, and unescaped emoji name', () {
      const raw =
          'hy2://mySecretPass@hk-hy2.example.com:443/?insecure=1&sni=cdn.example.com&obfs=salamander&obfs-password=salaKey123&mport=20000-50000#🇭🇰 香港 HY2 | 专线 01';
      final node = ProxySubscriptionParser.parseSingleProxyUri(raw);
      expect(node, isNotNull);
      expect(node!.protocol, 'hysteria2');
      expect(node.isSupportedByClientTunnel, isTrue);
      expect(node.isQuicProtocol, isTrue);
      expect(node.protocolBadge, 'HY2');
      expect(node.server, 'hk-hy2.example.com');
      expect(node.port, 443);
      expect(node.portHopping, '20000-50000');
      expect(node.password, 'mySecretPass');
      expect(node.sni, 'cdn.example.com');
      expect(node.skipCertVerify, isTrue);
      expect(node.obfs, 'salamander');
      expect(node.obfsPassword, 'salaKey123');
      expect(node.name, '🇭🇰 香港 HY2 | 专线 01');

      // Round-trip share URI
      final reParsed =
          ProxySubscriptionParser.parseSingleProxyUri(node.toShareUri());
      expect(reParsed, isNotNull);
      expect(reParsed!.protocol, 'hysteria2');
      expect(reParsed.obfs, 'salamander');
      expect(reParsed.obfsPassword, 'salaKey123');
      expect(reParsed.portHopping, '20000-50000');
    });

    test('Parses tuic://, vless:// Reality + Vision, ss:// 2022-blake3, vmess://, and anytls://', () {
      const tuicUri =
          'tuic://b831381d-6324-4d53-ad4f-8cda48b30811:tuicPass@jp.example.com:8443?sni=jp.example.com&alpn=h3#🇯🇵 日本 TUIC';
      final tuic = ProxySubscriptionParser.parseSingleProxyUri(tuicUri);
      expect(tuic, isNotNull);
      expect(tuic!.protocol, 'tuic');
      expect(tuic.isSupportedByClientTunnel, isTrue);
      expect(tuic.username, 'b831381d-6324-4d53-ad4f-8cda48b30811');
      expect(tuic.password, 'tuicPass');

      const vlessRealityUri =
          'vless://b831381d-6324-4d53-ad4f-8cda48b30811@us-reality.example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=8520f0098930a754748b7ddcb43ef75a&sid=6ba85179e30d4fc2&type=tcp#🇺🇸 美国 Reality';
      final vless =
          ProxySubscriptionParser.parseSingleProxyUri(vlessRealityUri);
      expect(vless, isNotNull);
      expect(vless!.protocol, 'vless');
      expect(vless.isSupportedByClientTunnel, isTrue);
      expect(vless.protocolBadge, 'VLESS+R');
      expect(vless.publicKey, '8520f0098930a754748b7ddcb43ef75a');
      expect(vless.shortId, '6ba85179e30d4fc2');
      expect(vless.flow, 'xtls-rprx-vision');
      expect(vless.sni, 'www.microsoft.com');

      final ss2022Cred = base64Url.encode(
        utf8.encode(
          '2022-blake3-aes-128-gcm:${base64Encode(List<int>.filled(16, 0x42))}',
        ),
      );
      final ss2022Uri =
          'ss://$ss2022Cred@sg.example.com:9001/?plugin=${Uri.encodeQueryComponent("obfs-local;obfs=http;obfs-host=www.bing.com")}#🇸🇬 新加坡 SS2022';
      final ss = ProxySubscriptionParser.parseSingleProxyUri(ss2022Uri);
      expect(ss, isNotNull);
      expect(ss!.protocol, 'ss');
      expect(ss.cipher, '2022-blake3-aes-128-gcm');
      expect(ss.obfs, 'http');
      expect(ss.wsHost, 'www.bing.com');
      expect(ss.isSupportedByClientTunnel, isTrue);

      final vmessJson = jsonEncode({
        'v': '2',
        'ps': '🇹🇼 台湾 VMess WS',
        'add': 'tw.example.com',
        'port': '443',
        'id': 'b831381d-6324-4d53-ad4f-8cda48b30811',
        'aid': '0',
        'scy': 'auto',
        'net': 'ws',
        'host': 'cdn.tw.example.com',
        'path': '/vmess-ws',
        'tls': 'tls',
        'sni': 'cdn.tw.example.com',
      });
      final vmess = ProxySubscriptionParser.parseSingleProxyUri(
        'vmess://${base64Encode(utf8.encode(vmessJson))}',
      );
      expect(vmess, isNotNull);
      expect(vmess!.protocol, 'vmess');
      expect(vmess.isSupportedByClientTunnel, isTrue);
      expect(vmess.network, 'ws');
      expect(vmess.wsPath, '/vmess-ws');
      expect(vmess.tls, isTrue);

      final anytls = ProxySubscriptionParser.parseSingleProxyUri(
        'anytls://anyPass999@kr.example.com:443?sni=kr.example.com&insecure=1#🇰🇷 韩国 AnyTLS',
      );
      expect(anytls, isNotNull);
      expect(anytls!.protocol, 'anytls');
      expect(anytls.isSupportedByClientTunnel, isTrue);
      expect(anytls.password, 'anyPass999');
    });

    test('Parses Clash.Meta YAML (nested reality-opts, hysteria2, tuic, ss-2022) & Sing-Box JSON', () {
      const clashYaml = '''
proxies:
  - name: "🇭🇰 香港 HY2"
    type: hysteria2
    server: hk.meta.example.com
    port: 443
    ports: 30000-40000
    password: hy2_yaml_password
    sni: hk.meta.example.com
    skip-cert-verify: true
    obfs: salamander
    obfs-password: sala_yaml_key

  - name: "🇺🇸 美国 VLESS Reality"
    type: vless
    server: us.meta.example.com
    port: 443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: www.apple.com
    reality-opts:
      public-key: j65N2h4K9L0pQrStUvWxYz1234567890AbCdEfGhIjK
      short-id: 0123456789abcdef

  - name: "🇯🇵 日本 TUIC v5"
    type: tuic
    server: jp.meta.example.com
    port: 8443
    uuid: b831381d-6324-4d53-ad4f-8cda48b30811
    password: tuic_yaml_pass
    alpn:
      - h3
    sni: jp.meta.example.com
''';

      final clashNodes = ProxySubscriptionParser.parseSubscriptionContent(
        clashYaml,
        subscriptionId: 'sub_test',
      );
      expect(clashNodes.length, 3);
      expect(clashNodes[0].protocol, 'hysteria2');
      expect(clashNodes[0].portHopping, '30000-40000');
      expect(clashNodes[0].obfs, 'salamander');
      expect(clashNodes[0].obfsPassword, 'sala_yaml_key');

      expect(clashNodes[1].protocol, 'vless');
      expect(clashNodes[1].flow, 'xtls-rprx-vision');
      expect(
        clashNodes[1].publicKey,
        'j65N2h4K9L0pQrStUvWxYz1234567890AbCdEfGhIjK',
      );
      expect(clashNodes[1].shortId, '0123456789abcdef');
      expect(clashNodes[1].sni, 'www.apple.com');

      expect(clashNodes[2].protocol, 'tuic');
      expect(clashNodes[2].username, 'b831381d-6324-4d53-ad4f-8cda48b30811');
      expect(clashNodes[2].password, 'tuic_yaml_pass');

      final singBoxJson = jsonEncode({
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {
            'type': 'hysteria2',
            'tag': '🇸🇬 SingBox HY2',
            'server': 'sg.sb.example.com',
            'server_port': 443,
            'password': 'sb_hy2_pass',
            'obfs': {'type': 'salamander', 'password': 'sb_sala'},
            'tls': {
              'enabled': true,
              'server_name': 'sg.sb.example.com',
              'insecure': true,
            },
          },
          {
            'type': 'vless',
            'tag': '🇩🇪 SingBox Reality',
            'server': 'de.sb.example.com',
            'server_port': 443,
            'uuid': 'b831381d-6324-4d53-ad4f-8cda48b30811',
            'flow': 'xtls-rprx-vision',
            'tls': {
              'enabled': true,
              'server_name': 'www.cloudflare.com',
              'reality': {
                'enabled': true,
                'public_key': 'AbCdEfGhIjKlMnOpQrStUvWxYz0123456789AbCdEfG',
                'short_id': 'a1b2c3d4',
              },
            },
          },
        ],
      });
      final sbNodes = ProxySubscriptionParser.parseSubscriptionContent(
        singBoxJson,
        subscriptionId: 'sub_test',
      );
      expect(sbNodes.length, 2);
      expect(sbNodes[0].protocol, 'hysteria2');
      expect(sbNodes[0].obfsPassword, 'sb_sala');
      expect(sbNodes[1].protocol, 'vless');
      expect(
        sbNodes[1].publicKey,
        'AbCdEfGhIjKlMnOpQrStUvWxYz0123456789AbCdEfG',
      );
      expect(sbNodes[1].shortId, 'a1b2c3d4');
    });
  });

  group('End-to-End Wire Protocol Tunnels & Node Speed Probe', () {
    test('VMess AEAD (aes-128-gcm & chacha20-poly1305) end-to-end tunnel & probeNodeRealSpeed', () async {
      const uuid = 'b831381d-6324-4d53-ad4f-8cda48b30811';
      final uuidBytes = ModernProxyProtocols.parseUuidBytes(uuid)!;
      final cmdKey = ModernProxyCrypto.md5([
        ...uuidBytes,
        ...utf8.encode('c48619fe-8f02-49e0-b9e9-edf763e17e21'),
      ]);

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());

      String lastTargetHost = '';
      int lastTargetPort = 0;

      server.listen((Socket client) {
        final rx = <int>[];
        Uint8List? reqBodyKey;
        Uint8List? reqBodyIv;
        int respHeaderV = 0;
        int secType = 3;
        bool headerParsed = false;
        pc.SHAKEDigest? reqMask;
        int reqCount = 0;
        int? pendingLen;

        Uint8List nextMask2(pc.SHAKEDigest d) {
          final o = Uint8List(2);
          d. doOutput(o, 0, 2);
          return o;
        }

        client.listen((chunk) {
          rx.addAll(chunk);
          if (!headerParsed) {
            // Minimum EAuID (16) + encLen (18) + nonce (8) = 42 bytes
            if (rx.length < 42) return;
            final authId = Uint8List.fromList(rx.sublist(0, 16));
            final encLen = Uint8List.fromList(rx.sublist(16, 34));
            final connNonce = Uint8List.fromList(rx.sublist(34, 42));

            final lenKey = ModernProxyCrypto.vmessKdf(cmdKey, [
              utf8.encode('VMess Header AEAD Key_Length'),
              authId,
              connNonce,
            ]).sublist(0, 16);
            final lenNonce = ModernProxyCrypto.vmessKdf(cmdKey, [
              utf8.encode('VMess Header AEAD Nonce_Length'),
              authId,
              connNonce,
            ]).sublist(0, 12);
            final decLenBytes = ModernProxyCrypto.aesGcmDecrypt(
              key: lenKey,
              nonce: lenNonce,
              ciphertextWithTag: encLen,
              aad: authId,
            );
            if (decLenBytes == null) {
              client.destroy();
              return;
            }
            final hdrPlainLen = (decLenBytes[0] << 8) | decLenBytes[1];
            final totalHdrEnd = 42 + hdrPlainLen + 16;
            if (rx.length < totalHdrEnd) return;

            final encHdr = Uint8List.fromList(rx.sublist(42, totalHdrEnd));
            rx.removeRange(0, totalHdrEnd);

            final payloadKey = ModernProxyCrypto.vmessKdf(cmdKey, [
              utf8.encode('VMess Header AEAD Key'),
              authId,
              connNonce,
            ]).sublist(0, 16);
            final payloadNonce = ModernProxyCrypto.vmessKdf(cmdKey, [
              utf8.encode('VMess Header AEAD Nonce'),
              authId,
              connNonce,
            ]).sublist(0, 12);
            final hdr = ModernProxyCrypto.aesGcmDecrypt(
              key: payloadKey,
              nonce: payloadNonce,
              ciphertextWithTag: encHdr,
              aad: authId,
            )!;

            reqBodyIv = hdr.sublist(1, 17);
            reqBodyKey = hdr.sublist(17, 33);
            respHeaderV = hdr[33];
            secType = hdr[35] & 0x0f;
            lastTargetPort = (hdr[38] << 8) | hdr[39];
            final atyp = hdr[40];
            if (atyp == 2) {
              final dlen = hdr[41];
              lastTargetHost = utf8.decode(hdr.sublist(42, 42 + dlen));
            }
            reqMask = pc.SHAKEDigest(128)
              ..update(reqBodyIv!, 0, reqBodyIv!.length);
            headerParsed = true;
          }

          while (true) {
            if (pendingLen == null) {
              if (rx.length < 2) break;
              final m = nextMask2(reqMask!);
              final maskVal = (m[0] << 8) | m[1];
              final rawSize = (rx[0] << 8) | rx[1];
              rx.removeRange(0, 2);
              pendingLen = rawSize ^ maskVal;
            }
            if (rx.length < pendingLen!) break;
            final frame = Uint8List.fromList(rx.sublist(0, pendingLen!));
            rx.removeRange(0, pendingLen!);
            pendingLen = null;

            final nonce = Uint8List(12);
            ByteData.sublistView(nonce).setUint16(0, reqCount++, Endian.big);
            nonce.setRange(2, 12, reqBodyIv!.sublist(2, 12));

            Uint8List? plain;
            if (secType == 4) {
              final cKey = Uint8List(32);
              final m1 = ModernProxyCrypto.md5(reqBodyKey!);
              final m2 = ModernProxyCrypto.md5(m1);
              cKey.setRange(0, 16, m1);
              cKey.setRange(16, 32, m2);
              plain = ModernProxyCrypto.chacha20Poly1305Decrypt(
                key: cKey,
                nonce: nonce,
                ciphertextWithTag: frame,
              );
            } else {
              plain = ModernProxyCrypto.aesGcmDecrypt(
                key: reqBodyKey!,
                nonce: nonce,
                ciphertextWithTag: frame,
              );
            }

            if (plain != null && plain.isNotEmpty) {
              final reqStr = latin1.decode(plain, allowInvalid: true);
              if (reqStr.contains('GET ')) {
                // Send VMess AEAD response header + HTTP 204 response!
                final respKey =
                    ModernProxyCrypto.sha256(reqBodyKey!).sublist(0, 16);
                final respIv =
                    ModernProxyCrypto.sha256(reqBodyIv!).sublist(0, 16);

                final rLenKey = ModernProxyCrypto.vmessKdf(respKey, [
                  utf8.encode('AEAD Resp Header Len Key'),
                ]).sublist(0, 16);
                final rLenIv = ModernProxyCrypto.vmessKdf(respIv, [
                  utf8.encode('AEAD Resp Header Len IV'),
                ]).sublist(0, 12);
                final rHdrKey = ModernProxyCrypto.vmessKdf(respKey, [
                  utf8.encode('AEAD Resp Header Key'),
                ]).sublist(0, 16);
                final rHdrIv = ModernProxyCrypto.vmessKdf(respIv, [
                  utf8.encode('AEAD Resp Header IV'),
                ]).sublist(0, 12);

                final respHdrPlain =
                    Uint8List.fromList([respHeaderV, 0x00, 0x00, 0x00]);
                final encRLen = ModernProxyCrypto.aesGcmEncrypt(
                  key: rLenKey,
                  nonce: rLenIv,
                  plaintext: Uint8List.fromList([0x00, 0x04]),
                );
                final encRHdr = ModernProxyCrypto.aesGcmEncrypt(
                  key: rHdrKey,
                  nonce: rHdrIv,
                  plaintext: respHdrPlain,
                );

                final respHttp = Uint8List.fromList(
                  latin1.encode(
                    'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n',
                  ),
                );
                final respMask = pc.SHAKEDigest(128)
                  ..update(respIv, 0, respIv.length);
                final rm = nextMask2(respMask);
                final rNonce = Uint8List(12);
                ByteData.sublistView(rNonce).setUint16(0, 0, Endian.big);
                rNonce.setRange(2, 12, respIv.sublist(2, 12));

                final Uint8List encBody;
                if (secType == 4) {
                  final cKey = Uint8List(32);
                  final m1 = ModernProxyCrypto.md5(respKey);
                  final m2 = ModernProxyCrypto.md5(m1);
                  cKey.setRange(0, 16, m1);
                  cKey.setRange(16, 32, m2);
                  encBody = ModernProxyCrypto.chacha20Poly1305Encrypt(
                    key: cKey,
                    nonce: rNonce,
                    plaintext: respHttp,
                  );
                } else {
                  encBody = ModernProxyCrypto.aesGcmEncrypt(
                    key: respKey,
                    nonce: rNonce,
                    plaintext: respHttp,
                  );
                }
                final maskedLen = encBody.length ^ ((rm[0] << 8) | rm[1]);
                client.add([
                  ...encRLen,
                  ...encRHdr,
                  (maskedLen >> 8) & 0xff,
                  maskedLen & 0xff,
                  ...encBody,
                ]);
                client.close();
                return;
              }
            }
          }
        });
      });

      for (final cipher in const ['aes-128-gcm', 'chacha20-poly1305']) {
        final node = ProxyNode(
          id: 'test_vmess_$cipher',
          subscriptionId: 'test',
          name: 'Local VMess $cipher',
          protocol: 'vmess',
          server: '127.0.0.1',
          port: server.port,
          password: uuid,
          cipher: cipher,
        );
        final res = await LocalProxyTunnelBridge.probeNodeRealSpeed(node);
        expect(res.latencyMs, greaterThan(0), reason: 'VMess $cipher failed');
        expect(res.speedKbps, greaterThan(0));
        expect(lastTargetHost, 'connectivitycheck.gstatic.com');
        expect(lastTargetPort, 80);
      }
    });

    test('Shadowsocks-2022 (2022-blake3-aes-128-gcm) end-to-end tunnel & probeNodeRealSpeed', () async {
      final psk = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final pskBase64 = base64Encode(psk);

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());

      server.listen((Socket client) {
        final rx = <int>[];
        client.listen((chunk) {
          rx.addAll(chunk);
          // Salt (16) + fixed hdr (11 + 16 = 27) = 43 bytes minimum
          if (rx.length < 43) return;
          final cSalt = Uint8List.fromList(rx.sublist(0, 16));
          final cSubkey = ModernProxyCrypto.blake3DeriveKey(
            'shadowsocks 2022 session subkey',
            Uint8List.fromList([...psk, ...cSalt]),
            outLen: 16,
          );
          Uint8List leNonce(int idx) {
            final n = Uint8List(12);
            ByteData.sublistView(n).setUint32(0, idx, Endian.little);
            return n;
          }

          final fixedPlain = ModernProxyCrypto.aesGcmDecrypt(
            key: cSubkey,
            nonce: leNonce(0),
            ciphertextWithTag: Uint8List.fromList(rx.sublist(16, 43)),
          );
          if (fixedPlain == null || fixedPlain[0] != 0x00) {
            client.destroy();
            return;
          }
          final varHdrLen = (fixedPlain[9] << 8) | fixedPlain[10];
          if (rx.length < 43 + varHdrLen + 16) return;
          final varPlain = ModernProxyCrypto.aesGcmDecrypt(
            key: cSubkey,
            nonce: leNonce(1),
            ciphertextWithTag:
                Uint8List.fromList(rx.sublist(43, 43 + varHdrLen + 16)),
          );
          expect(varPlain, isNotNull);

          // Reply with SIP022 server stream response:
          // serverSalt (16) + E(nonce=0, [0x01, ts(8), cSalt(16), bodyLen(2)]) + E(nonce=1, HTTP 204)
          final sSalt = ModernProxyCrypto.randomBytes(16);
          final sSubkey = ModernProxyCrypto.blake3DeriveKey(
            'shadowsocks 2022 session subkey',
            Uint8List.fromList([...psk, ...sSalt]),
            outLen: 16,
          );
          final httpResp = Uint8List.fromList(
            latin1.encode(
              'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n',
            ),
          );
          final sFixed = Uint8List(1 + 8 + 16 + 2);
          sFixed[0] = 0x01; // Server stream type
          ByteData.sublistView(sFixed).setUint64(
            1,
            DateTime.now().millisecondsSinceEpoch ~/ 1000,
            Endian.big,
          );
          sFixed.setRange(9, 25, cSalt);
          ByteData.sublistView(sFixed).setUint16(25, httpResp.length, Endian.big);

          final encSFixed = ModernProxyCrypto.aesGcmEncrypt(
            key: sSubkey,
            nonce: leNonce(0),
            plaintext: sFixed,
          );
          final encSBody = ModernProxyCrypto.aesGcmEncrypt(
            key: sSubkey,
            nonce: leNonce(1),
            plaintext: httpResp,
          );
          client.add([...sSalt, ...encSFixed, ...encSBody]);
          client.close();
        });
      });

      final node = ProxyNode(
        id: 'test_ss2022',
        subscriptionId: 'test',
        name: 'Local SS-2022',
        protocol: 'ss',
        server: '127.0.0.1',
        port: server.port,
        password: pskBase64,
        cipher: '2022-blake3-aes-128-gcm',
      );
      final res = await LocalProxyTunnelBridge.probeNodeRealSpeed(node);
      expect(res.latencyMs, greaterThan(0));
      expect(res.speedKbps, greaterThan(0));
    });

    test('Hysteria 2 (hy2) over real UDP QUIC v1 + TLS 1.3 + Salamander + HTTP/3 233 + 0x401 TCP tunnel', () async {
      const obfsPass = 'hy2_salamander_secret';
      const authPass = 'hy2_user_token_777';

      final serverUdp =
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => serverUdp.close());

      final initialSalt = _hexToBytes('38762cf7f55934b34d179ae6a4c80cadccbb7f0a');
      final srvScid = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);

      Uint8List salamanderUnwrap(Uint8List raw) {
        final salt = raw.sublist(0, 8);
        final mask = ModernProxyCrypto.blake2b256(
          Uint8List.fromList([...utf8.encode(obfsPass), ...salt]),
        );
        final out = Uint8List(raw.length - 8);
        for (var i = 0; i < out.length; i++) {
          out[i] = raw[8 + i] ^ mask[i & 31];
        }
        return out;
      }

      Uint8List salamanderWrap(Uint8List plain) {
        final salt = ModernProxyCrypto.randomBytes(8);
        final mask = ModernProxyCrypto.blake2b256(
          Uint8List.fromList([...utf8.encode(obfsPass), ...salt]),
        );
        final out = Uint8List(8 + plain.length);
        out.setRange(0, 8, salt);
        for (var i = 0; i < plain.length; i++) {
          out[8 + i] = plain[i] ^ mask[i & 31];
        }
        return out;
      }

      ({Uint8List key, Uint8List iv, Uint8List hp}) deriveQuicKeys(
        Uint8List secret,
      ) {
        return (
          key: ModernProxyCrypto.tls13HkdfExpandLabel(
            secret,
            'quic key',
            const [],
            16,
          ),
          iv: ModernProxyCrypto.tls13HkdfExpandLabel(
            secret,
            'quic iv',
            const [],
            12,
          ),
          hp: ModernProxyCrypto.tls13HkdfExpandLabel(
            secret,
            'quic hp',
            const [],
            16,
          ),
        );
      }

      Uint8List packetNonce(Uint8List iv, int pn) {
        final n = Uint8List.fromList(iv);
        for (var i = 0; i < 8; i++) {
          n[11 - i] ^= (pn >> (i * 8)) & 0xff;
        }
        return n;
      }

      Uint8List protectLongHeader({
        required int longType,
        required Uint8List dcid,
        required Uint8List scid,
        required int pn,
        required ({Uint8List key, Uint8List iv, Uint8List hp}) keys,
        required Uint8List payload,
      }) {
        final firstByte = 0xc0 | ((longType & 0x03) << 4) | 0x01; // 2B PN
        final hdr = BytesBuilder(copy: false)
          ..addByte(firstByte)
          ..add([0x00, 0x00, 0x00, 0x01])
          ..addByte(dcid.length)
          ..add(dcid)
          ..addByte(scid.length)
          ..add(scid);
        if (longType == 0) hdr.addByte(0x00); // token len 0
        final minPlain = max(payload.length, 2);
        final paddedPlain = Uint8List(minPlain)..setRange(0, payload.length, payload);
        hdr.add(_encodeVarInt(2 + paddedPlain.length + 16));
        final pnOff = hdr.length;
        hdr.add([(pn >> 8) & 0xff, pn & 0xff]);
        final unprotHdr = hdr.takeBytes();
        final ct = ModernProxyCrypto.aesGcmEncrypt(
          key: keys.key,
          nonce: packetNonce(keys.iv, pn),
          plaintext: paddedPlain,
          aad: unprotHdr,
        );
        final pkt = Uint8List.fromList([...unprotHdr, ...ct]);
        final mask = ModernProxyCrypto.aesEcbEncryptBlock(
          keys.hp,
          pkt.sublist(pnOff + 4, pnOff + 20),
        );
        pkt[0] ^= mask[0] & 0x0f;
        pkt[pnOff] ^= mask[1];
        pkt[pnOff + 1] ^= mask[2];
        return pkt;
      }

      Uint8List protectShortHeader({
        required Uint8List dcid,
        required int pn,
        required ({Uint8List key, Uint8List iv, Uint8List hp}) keys,
        required Uint8List payload,
      }) {
        final firstByte = 0x40 | 0x01; // 2B PN
        final pnOff = 1 + dcid.length;
        final unprotHdr = Uint8List.fromList([
          firstByte,
          ...dcid,
          (pn >> 8) & 0xff,
          pn & 0xff,
        ]);
        final minPlain = max(payload.length, 2);
        final paddedPlain = Uint8List(minPlain)..setRange(0, payload.length, payload);
        final ct = ModernProxyCrypto.aesGcmEncrypt(
          key: keys.key,
          nonce: packetNonce(keys.iv, pn),
          plaintext: paddedPlain,
          aad: unprotHdr,
        );
        final pkt = Uint8List.fromList([...unprotHdr, ...ct]);
        final mask = ModernProxyCrypto.aesEcbEncryptBlock(
          keys.hp,
          pkt.sublist(pnOff + 4, pnOff + 20),
        );
        pkt[0] ^= mask[0] & 0x1f;
        pkt[pnOff] ^= mask[1];
        pkt[pnOff + 1] ^= mask[2];
        return pkt;
      }

      Uint8List? cliScid;
      ({Uint8List key, Uint8List iv, Uint8List hp})? cliAppKeys;
      ({Uint8List key, Uint8List iv, Uint8List hp})? srvAppKeys;
      int srvAppPn = 0;
      String? proxiedTargetAddr;

      serverUdp.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? dg;
        while ((dg = serverUdp.receive()) != null) {
          final quic = salamanderUnwrap(dg!.data);
          var off = 0;
          while (off < quic.length) {
            final fb = quic[off];
            if ((fb & 0x80) != 0) {
              final longType = (fb >> 4) & 0x03;
              var p = off + 5;
              final dcidLen = quic[p];
              final dcid = quic.sublist(p + 1, p + 1 + dcidLen);
              p += 1 + dcidLen;
              final scidLen = quic[p];
              final scid = quic.sublist(p + 1, p + 1 + scidLen);
              p += 1 + scidLen;
              if (longType == 0) {
                final tok = _decodeVarInt(quic, p);
                p += tok.bytesRead + tok.value;
              }
              final lenDec = _decodeVarInt(quic, p);
              final pnOff = p + lenDec.bytesRead;
              final pktEnd = pnOff + lenDec.value;
              final pkt = quic.sublist(off, pktEnd);
              off = pktEnd;

              if (longType == 0 && cliAppKeys == null) {
                cliScid = scid;
                final initSec = ModernProxyCrypto.hkdfExtract(initialSalt, dcid);
                final cInit = deriveQuicKeys(
                  ModernProxyCrypto.tls13HkdfExpandLabel(
                    initSec,
                    'client in',
                    const [],
                    32,
                  ),
                );
                final sInit = deriveQuicKeys(
                  ModernProxyCrypto.tls13HkdfExpandLabel(
                    initSec,
                    'server in',
                    const [],
                    32,
                  ),
                );
                final mask = ModernProxyCrypto.aesEcbEncryptBlock(
                  cInit.hp,
                  pkt.sublist(pnOff + 4, pnOff + 20),
                );
                final ufb = pkt[0] ^ (mask[0] & 0x0f);
                final pnLen = (ufb & 0x03) + 1;
                final uHdr = pkt.sublist(0, pnOff + pnLen);
                uHdr[0] = ufb;
                var pn = 0;
                for (var i = 0; i < pnLen; i++) {
                  uHdr[pnOff + i] ^= mask[1 + i];
                  pn = (pn << 8) | uHdr[pnOff + i];
                }
                final plain = ModernProxyCrypto.aesGcmDecrypt(
                  key: cInit.key,
                  nonce: packetNonce(cInit.iv, pn),
                  ciphertextWithTag: pkt.sublist(pnOff + pnLen),
                  aad: uHdr,
                )!;
                // Extract CRYPTO frame (0x06, off=0, len, ClientHello)
                var fp = 0;
                while (fp < plain.length && plain[fp] == 0x00) {
                  fp++;
                }
                expect(plain[fp], 0x06);
                fp++;
                final cOff = _decodeVarInt(plain, fp);
                fp += cOff.bytesRead;
                final cLen = _decodeVarInt(plain, fp);
                fp += cLen.bytesRead;
                final clientHello = plain.sublist(fp, fp + cLen.value);

                // Parse client X25519 key_share (group 0x001d) from ClientHello
                Uint8List? cliX25519Pub;
                var cp = 4 + 2 + 32;
                cp += 1 + clientHello[cp]; // session_id
                final csLen = (clientHello[cp] << 8) | clientHello[cp + 1];
                cp += 2 + csLen;
                cp += 1 + clientHello[cp]; // comp methods
                final exLen = (clientHello[cp] << 8) | clientHello[cp + 1];
                cp += 2;
                final exEnd = cp + exLen;
                while (cp + 4 <= exEnd) {
                  final et = (clientHello[cp] << 8) | clientHello[cp + 1];
                  final el = (clientHello[cp + 2] << 8) | clientHello[cp + 3];
                  cp += 4;
                  if (et == 0x0033) {
                    var kp = cp + 2;
                    while (kp + 4 <= cp + el) {
                      final grp = (clientHello[kp] << 8) | clientHello[kp + 1];
                      final kl =
                          (clientHello[kp + 2] << 8) | clientHello[kp + 3];
                      if (grp == 0x001d) {
                        cliX25519Pub = clientHello.sublist(kp + 4, kp + 4 + kl);
                        break;
                      }
                      kp += 4 + kl;
                    }
                  }
                  cp += el;
                }
                expect(cliX25519Pub, isNotNull);

                // Build TLS 1.3 ServerHello + EncryptedExtensions + ServerFinished!
                final srvPriv = ModernProxyCrypto.randomBytes(32);
                final srvPub = ModernProxyCrypto.x25519PublicFromPrivate(srvPriv);
                final shared =
                    ModernProxyCrypto.x25519ScalarMult(srvPriv, cliX25519Pub!);

                final shExts = <int>[
                  0x00, 0x2b, 0x00, 0x02, 0x03, 0x04, // supported_versions TLS 1.3
                  0x00, 0x33, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20, ...srvPub,
                ];
                final shBody = <int>[
                  0x03, 0x03,
                  ...ModernProxyCrypto.randomBytes(32),
                  0x00, // session_id len 0
                  0x13, 0x01, // TLS_AES_128_GCM_SHA256
                  0x00,
                  (shExts.length >> 8) & 0xff,
                  shExts.length & 0xff,
                  ...shExts,
                ];
                final serverHello = Uint8List.fromList([
                  0x02,
                  (shBody.length >> 16) & 0xff,
                  (shBody.length >> 8) & 0xff,
                  shBody.length & 0xff,
                  ...shBody,
                ]);

                final transcript = BytesBuilder(copy: false)
                  ..add(clientHello)
                  ..add(serverHello);

                final earlySec =
                    ModernProxyCrypto.hkdfExtract(Uint8List(32), Uint8List(32));
                final derivedEarly = ModernProxyCrypto.tls13DeriveSecret(
                  earlySec,
                  'derived',
                  const [],
                );
                final hsSecret =
                    ModernProxyCrypto.hkdfExtract(derivedEarly, shared);
                final sHsSec = ModernProxyCrypto.tls13DeriveSecret(
                  hsSecret,
                  's hs traffic',
                  transcript.toBytes(),
                );
                final sHsKeys = deriveQuicKeys(sHsSec);

                // EncryptedExtensions (with ALPN h3) + ServerFinished
                final eeMsg = Uint8List.fromList([
                  0x08, 0x00, 0x00, 0x0b, // EncryptedExtensions len 11
                  0x00, 0x09, // extensions len 9
                  0x00, 0x10, 0x00, 0x05, 0x00, 0x03, 0x02, 0x68, 0x33, // ALPN "h3"
                ]);
                transcript.add(eeMsg);

                final sFinKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sHsSec,
                  'finished',
                  const [],
                  32,
                );
                final sVerify = ModernProxyCrypto.hmacSha256(
                  sFinKey,
                  ModernProxyCrypto.sha256(transcript.toBytes()),
                );
                final srvFinMsg = Uint8List.fromList([
                  0x14, 0x00, 0x00, 0x20,
                  ...sVerify,
                ]);
                transcript.add(srvFinMsg);

                final derivedHs = ModernProxyCrypto.tls13DeriveSecret(
                  hsSecret,
                  'derived',
                  const [],
                );
                final masterSec =
                    ModernProxyCrypto.hkdfExtract(derivedHs, Uint8List(32));
                cliAppKeys = deriveQuicKeys(
                  ModernProxyCrypto.tls13DeriveSecret(
                    masterSec,
                    'c ap traffic',
                    transcript.toBytes(),
                  ),
                );
                srvAppKeys = deriveQuicKeys(
                  ModernProxyCrypto.tls13DeriveSecret(
                    masterSec,
                    's ap traffic',
                    transcript.toBytes(),
                  ),
                );

                // Coalesce Server Initial + Server Handshake in one Salamander UDP datagram!
                final initCryptoFrame = Uint8List.fromList([
                  0x02, 0x00, 0x00, 0x00, 0x00, // ACK 0
                  0x06, 0x00, ..._encodeVarInt(serverHello.length),
                  ...serverHello,
                ]);
                final hsPlain = Uint8List.fromList([...eeMsg, ...srvFinMsg]);
                final hsCryptoFrame = Uint8List.fromList([
                  0x06, 0x00, ..._encodeVarInt(hsPlain.length),
                  ...hsPlain,
                ]);

                final pkt1 = protectLongHeader(
                  longType: 0,
                  dcid: cliScid!,
                  scid: srvScid,
                  pn: 0,
                  keys: sInit,
                  payload: initCryptoFrame,
                );
                final pkt2 = protectLongHeader(
                  longType: 2,
                  dcid: cliScid!,
                  scid: srvScid,
                  pn: 0,
                  keys: sHsKeys,
                  payload: hsCryptoFrame,
                );
                serverUdp.send(
                  salamanderWrap(Uint8List.fromList([...pkt1, ...pkt2])),
                  dg.address,
                  dg.port,
                );
              }
            } else {
              // 1-RTT Short Header packet!
              final pkt = quic.sublist(off);
              off = quic.length;
              if (cliAppKeys == null || srvAppKeys == null || cliScid == null) {
                break;
              }
              final pnOff = 1 + srvScid.length;
              final mask = ModernProxyCrypto.aesEcbEncryptBlock(
                cliAppKeys!.hp,
                pkt.sublist(pnOff + 4, pnOff + 20),
              );
              final ufb = pkt[0] ^ (mask[0] & 0x1f);
              final pnLen = (ufb & 0x03) + 1;
              final uHdr = pkt.sublist(0, pnOff + pnLen);
              uHdr[0] = ufb;
              var pn = 0;
              for (var i = 0; i < pnLen; i++) {
                uHdr[pnOff + i] ^= mask[1 + i];
                pn = (pn << 8) | uHdr[pnOff + i];
              }
              final plain = ModernProxyCrypto.aesGcmDecrypt(
                key: cliAppKeys!.key,
                nonce: packetNonce(cliAppKeys!.iv, pn),
                ciphertextWithTag: pkt.sublist(pnOff + pnLen),
                aad: uHdr,
              );
              if (plain == null) break;

              // Parse STREAM frames
              var fp = 0;
              while (fp < plain.length) {
                final ft = plain[fp++];
                if (ft == 0x00 || ft == 0x01) continue;
                if (ft == 0x02 || ft == 0x03) {
                  for (var k = 0; k < 4; k++) {
                    fp += _decodeVarInt(plain, fp).bytesRead;
                  }
                  continue;
                }
                if (ft >= 0x08 && ft <= 0x0f) {
                  final hasOff = (ft & 0x04) != 0;
                  final hasLen = (ft & 0x02) != 0;
                  final sidDec = _decodeVarInt(plain, fp);
                  fp += sidDec.bytesRead;
                  if (hasOff) {
                    fp += _decodeVarInt(plain, fp).bytesRead;
                  }
                  final int dLen;
                  if (hasLen) {
                    final ld = _decodeVarInt(plain, fp);
                    fp += ld.bytesRead;
                    dLen = ld.value;
                  } else {
                    dLen = plain.length - fp;
                  }
                  final sData = plain.sublist(fp, fp + dLen);
                  fp += dLen;

                  if (sidDec.value == 0) {
                    // Stream 0: HTTP/3 `POST /auth` -> verify password & return `:status: 233`!
                    final rawAuthStr = latin1.decode(sData, allowInvalid: true);
                    expect(rawAuthStr.contains(authPass), isTrue);
                    // QPACK literal `:status` = `233`:
                    // RIC=0 (0x00), DB=0 (0x00), Literal w/ Name Ref static #24 (:status) = 0x5f, 0x09, len=3 (0x03), "233"
                    final qpack233 = Uint8List.fromList([
                      0x00, 0x00,
                      0x5f, 0x09,
                      0x03, 0x32, 0x33, 0x33,
                    ]);
                    final h3Resp = Uint8List.fromList([
                      0x01, qpack233.length, ...qpack233,
                    ]);
                    final streamFrame = Uint8List.fromList([
                      0x0b, // STREAM w/ LEN + FIN
                      0x00, // stream 0
                      ..._encodeVarInt(h3Resp.length),
                      ...h3Resp,
                    ]);
                    serverUdp.send(
                      salamanderWrap(
                        protectShortHeader(
                          dcid: cliScid!,
                          pn: srvAppPn++,
                          keys: srvAppKeys!,
                          payload: streamFrame,
                        ),
                      ),
                      dg.address,
                      dg.port,
                    );
                  } else if (sidDec.value == 4) {
                    // Stream 4: Hysteria2 0x401 TCPRequest!
                    final reqType = _decodeVarInt(sData, 0);
                    expect(reqType.value, 0x401);
                    final addrLen = _decodeVarInt(sData, reqType.bytesRead);
                    final addrOff = reqType.bytesRead + addrLen.bytesRead;
                    proxiedTargetAddr = utf8.decode(
                      sData.sublist(addrOff, addrOff + addrLen.value),
                    );
                    // Reply with HY2 TCPResponse [status=0x00, msgLen=0, padLen=0] + HTTP 204!
                    final hy2OkAndHttp = Uint8List.fromList([
                      0x00, // status OK
                      0x00, // msg len 0
                      0x00, // pad len 0
                      ...latin1.encode(
                        'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n',
                      ),
                    ]);
                    final streamFrame = Uint8List.fromList([
                      0x0b, // STREAM w/ LEN + FIN
                      ..._encodeVarInt(4),
                      ..._encodeVarInt(hy2OkAndHttp.length),
                      ...hy2OkAndHttp,
                    ]);
                    serverUdp.send(
                      salamanderWrap(
                        protectShortHeader(
                          dcid: cliScid!,
                          pn: srvAppPn++,
                          keys: srvAppKeys!,
                          payload: streamFrame,
                        ),
                      ),
                      dg.address,
                      dg.port,
                    );
                  }
                  continue;
                }
                break;
              }
            }
          }
        }
      });

      // Notice: NO TCP server is listening on serverUdp.port — proving pre-flight
      // TCP Socket.connect is gone and UDP/QUIC HY2 passes probeNodeRealSpeed!
      final hy2Node = ProxyNode(
        id: 'test_hy2_quic',
        subscriptionId: 'test',
        name: 'Local Hysteria2 Salamander',
        protocol: 'hysteria2',
        server: '127.0.0.1',
        port: serverUdp.port,
        password: authPass,
        sni: 'hy2.example.com',
        obfs: 'salamander',
        obfsPassword: obfsPass,
      );

      final res = await LocalProxyTunnelBridge.probeNodeRealSpeed(hy2Node);
      expect(res.latencyMs, greaterThan(0));
      expect(res.tcpPingMs, greaterThan(0));
      expect(res.speedKbps, greaterThan(0));
      expect(proxiedTargetAddr, 'connectivitycheck.gstatic.com:80');
    });

    test('Stage 2 HTTPS :443 TLS 1.3 fallback succeeds when exit port 80 is blocked', () async {
      // Simulate a SOCKS5 node whose exit firewall drops port 80 (`0x05 0x02` connection not allowed)
      // while allowing port 443 to a TLS 1.3 endpoint returning `HTTP/1.1 204 No Content`!
      final socksServer =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => socksServer.close());

      var port80Rejected = false;
      var port443Succeeded = false;

      socksServer.listen((Socket sock) {
        var stage = 0; // 0 = greeting, 1 = connect req, 2 = TLS 1.3 server relay
        final buf = <int>[];

        Uint8List? cliAppKey, cliAppIv, srvAppKey, srvAppIv;
        var cliAppSeq = 0;
        var srvAppSeq = 0;

        Uint8List recNonce(Uint8List iv, int seq) {
          final n = Uint8List.fromList(iv);
          for (var i = 0; i < 8; i++) {
            n[11 - i] ^= (seq >> (i * 8)) & 0xff;
          }
          return n;
        }

        Uint8List wrapTlsRecord(
          Uint8List key,
          Uint8List iv,
          int seq,
          int innerType,
          List<int> content,
        ) {
          final inner = Uint8List.fromList([...content, innerType]);
          final hdr = Uint8List.fromList([
            0x17,
            0x03,
            0x03,
            ((inner.length + 16) >> 8) & 0xff,
            (inner.length + 16) & 0xff,
          ]);
          final ct = ModernProxyCrypto.aesGcmEncrypt(
            key: key,
            nonce: recNonce(iv, seq),
            plaintext: inner,
            aad: hdr,
          );
          return Uint8List.fromList([...hdr, ...ct]);
        }

        sock.listen((chunk) {
          buf.addAll(chunk);
          if (stage == 0) {
            if (buf.length < 3) return;
            buf.removeRange(0, 3);
            sock.add(const [0x05, 0x00]);
            stage = 1;
          }
          if (stage == 1) {
            if (buf.length < 5) return;
            final dLen = buf[4];
            if (buf.length < 5 + dLen + 2) return;
            final tPort = (buf[5 + dLen] << 8) | buf[5 + dLen + 1];
            buf.removeRange(0, 5 + dLen + 2);
            if (tPort == 80) {
              port80Rejected = true;
              sock.add(const [0x05, 0x02, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
              sock.destroy();
              return;
            }
            // Port 443 allowed!
            sock.add(const [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
            stage = 2;
          }
          if (stage == 2) {
            while (buf.length >= 5) {
              final rType = buf[0];
              final rLen = (buf[3] << 8) | buf[4];
              if (buf.length < 5 + rLen) return;
              final recHdr = Uint8List.fromList(buf.sublist(0, 5));
              final recBody = Uint8List.fromList(buf.sublist(5, 5 + rLen));
              buf.removeRange(0, 5 + rLen);

              if (rType == 0x16 && srvAppKey == null) {
                // ClientHello -> respond with ServerHello + EE + ServerFinished
                final ch = recBody;
                final sidLen = ch[4 + 2 + 32];
                final echoSid = ch.sublist(39, 39 + sidLen);
                var cp = 39 + sidLen;
                cp += 2 + ((ch[cp] << 8) | ch[cp + 1]);
                cp += 1 + ch[cp];
                final exLen = (ch[cp] << 8) | ch[cp + 1];
                cp += 2;
                final exEnd = cp + exLen;
                Uint8List? cliXPub;
                while (cp + 4 <= exEnd) {
                  final et = (ch[cp] << 8) | ch[cp + 1];
                  final el = (ch[cp + 2] << 8) | ch[cp + 3];
                  cp += 4;
                  if (et == 0x0033) {
                    var kp = cp + 2;
                    while (kp + 4 <= cp + el) {
                      final grp = (ch[kp] << 8) | ch[kp + 1];
                      final kl = (ch[kp + 2] << 8) | ch[kp + 3];
                      if (grp == 0x001d) {
                        cliXPub = ch.sublist(kp + 4, kp + 4 + kl);
                        break;
                      }
                      kp += 4 + kl;
                    }
                  }
                  cp += el;
                }

                final srvPriv = ModernProxyCrypto.randomBytes(32);
                final srvPub = ModernProxyCrypto.x25519PublicFromPrivate(srvPriv);
                final shared =
                    ModernProxyCrypto.x25519ScalarMult(srvPriv, cliXPub!);

                final shExts = <int>[
                  0x00, 0x2b, 0x00, 0x02, 0x03, 0x04,
                  0x00, 0x33, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20, ...srvPub,
                ];
                final shBody = <int>[
                  0x03, 0x03,
                  ...ModernProxyCrypto.randomBytes(32),
                  echoSid.length,
                  ...echoSid,
                  0x13, 0x01,
                  0x00,
                  (shExts.length >> 8) & 0xff,
                  shExts.length & 0xff,
                  ...shExts,
                ];
                final shMsg = Uint8List.fromList([
                  0x02,
                  (shBody.length >> 16) & 0xff,
                  (shBody.length >> 8) & 0xff,
                  shBody.length & 0xff,
                  ...shBody,
                ]);
                final transcript = BytesBuilder(copy: false)
                  ..add(ch)
                  ..add(shMsg);

                final earlySec =
                    ModernProxyCrypto.hkdfExtract(Uint8List(32), Uint8List(32));
                final hsSec = ModernProxyCrypto.hkdfExtract(
                  ModernProxyCrypto.tls13DeriveSecret(
                    earlySec,
                    'derived',
                    const [],
                  ),
                  shared,
                );
                final sHsSec = ModernProxyCrypto.tls13DeriveSecret(
                  hsSec,
                  's hs traffic',
                  transcript.toBytes(),
                );
                final sHsKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sHsSec,
                  'key',
                  const [],
                  16,
                );
                final sHsIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sHsSec,
                  'iv',
                  const [],
                  12,
                );

                final eeMsg =
                    Uint8List.fromList([0x08, 0x00, 0x00, 0x02, 0x00, 0x00]);
                transcript.add(eeMsg);
                final sFinKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sHsSec,
                  'finished',
                  const [],
                  32,
                );
                final sVerify = ModernProxyCrypto.hmacSha256(
                  sFinKey,
                  ModernProxyCrypto.sha256(transcript.toBytes()),
                );
                final sFinMsg =
                    Uint8List.fromList([0x14, 0x00, 0x00, 0x20, ...sVerify]);
                transcript.add(sFinMsg);

                final masterSec = ModernProxyCrypto.hkdfExtract(
                  ModernProxyCrypto.tls13DeriveSecret(
                    hsSec,
                    'derived',
                    const [],
                  ),
                  Uint8List(32),
                );
                final cApSec = ModernProxyCrypto.tls13DeriveSecret(
                  masterSec,
                  'c ap traffic',
                  transcript.toBytes(),
                );
                final sApSec = ModernProxyCrypto.tls13DeriveSecret(
                  masterSec,
                  's ap traffic',
                  transcript.toBytes(),
                );
                cliAppKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                  cApSec,
                  'key',
                  const [],
                  16,
                );
                cliAppIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                  cApSec,
                  'iv',
                  const [],
                  12,
                );
                srvAppKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sApSec,
                  'key',
                  const [],
                  16,
                );
                srvAppIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                  sApSec,
                  'iv',
                  const [],
                  12,
                );

                final shRec = Uint8List.fromList([
                  0x16,
                  0x03,
                  0x03,
                  (shMsg.length >> 8) & 0xff,
                  shMsg.length & 0xff,
                  ...shMsg,
                ]);
                final encHsRec = wrapTlsRecord(
                  sHsKey,
                  sHsIv,
                  0,
                  0x16,
                  [...eeMsg, ...sFinMsg],
                );
                sock.add([...shRec, ...encHsRec]);
              } else if (rType == 0x17 && cliAppKey != null) {
                // First 0x17 from client is ClientFinished (encrypted w/ cHsKey),
                // second 0x17 is HTTP GET /generate_204 (encrypted w/ cliAppKey)!
                final dec = ModernProxyCrypto.aesGcmDecrypt(
                  key: cliAppKey!,
                  nonce: recNonce(cliAppIv!, cliAppSeq),
                  ciphertextWithTag: recBody,
                  aad: recHdr,
                );
                if (dec != null) {
                  cliAppSeq++;
                  final reqText =
                      latin1.decode(dec.sublist(0, dec.length - 1), allowInvalid: true);
                  if (reqText.contains('GET /generate_204 HTTP/1.1')) {
                    port443Succeeded = true;
                    final respRec = wrapTlsRecord(
                      srvAppKey!,
                      srvAppIv!,
                      srvAppSeq++,
                      0x17,
                      latin1.encode(
                        'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n',
                      ),
                    );
                    sock.add(respRec);
                    sock.close();
                    return;
                  }
                }
              }
            }
          }
        });
      });

      final port80BlockedNode = ProxyNode(
        id: 'test_p80_blocked',
        subscriptionId: 'test',
        name: 'Port-80 Blocked Exit Node',
        protocol: 'socks5',
        server: '127.0.0.1',
        port: socksServer.port,
      );

      final res =
          await LocalProxyTunnelBridge.probeNodeRealSpeed(port80BlockedNode);
      expect(port80Rejected, isTrue);
      expect(port443Succeeded, isTrue);
      expect(res.latencyMs, greaterThan(0));
      expect(res.speedKbps, greaterThan(0));
    });

    test('VLESS REALITY + XTLS-Vision (security=reality & flow=xtls-rprx-vision) end-to-end tunnel', () async {
      const uuid = 'b831381d-6324-4d53-ad4f-8cda48b30811';
      final uuidBytes = ModernProxyProtocols.parseUuidBytes(uuid)!;
      final realitySrvPriv = ModernProxyCrypto.randomBytes(32);
      final realitySrvPub =
          ModernProxyCrypto.x25519PublicFromPrivate(realitySrvPriv);
      final pbkStr = base64Url.encode(realitySrvPub).replaceAll('=', '');
      const shortIdHex = '6ba85179e30d4fc2';

      final realityServer =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => realityServer.close());

      var realitySidVerified = false;
      var visionAddonVerified = false;

      realityServer.listen((Socket sock) {
        final buf = <int>[];
        Uint8List? cliAppKey, cliAppIv, srvAppKey, srvAppIv;
        var cliAppSeq = 0;

        Uint8List recNonce(Uint8List iv, int seq) {
          final n = Uint8List.fromList(iv);
          for (var i = 0; i < 8; i++) {
            n[11 - i] ^= (seq >> (i * 8)) & 0xff;
          }
          return n;
        }

        Uint8List wrapTlsRecord(
          Uint8List key,
          Uint8List iv,
          int seq,
          int innerType,
          List<int> content,
        ) {
          final inner = Uint8List.fromList([...content, innerType]);
          final hdr = Uint8List.fromList([
            0x17,
            0x03,
            0x03,
            ((inner.length + 16) >> 8) & 0xff,
            (inner.length + 16) & 0xff,
          ]);
          final ct = ModernProxyCrypto.aesGcmEncrypt(
            key: key,
            nonce: recNonce(iv, seq),
            plaintext: inner,
            aad: hdr,
          );
          return Uint8List.fromList([...hdr, ...ct]);
        }

        sock.listen((chunk) {
          buf.addAll(chunk);
          while (buf.length >= 5) {
            final rType = buf[0];
            final rLen = (buf[3] << 8) | buf[4];
            if (buf.length < 5 + rLen) return;
            final recHdr = Uint8List.fromList(buf.sublist(0, 5));
            final recBody = Uint8List.fromList(buf.sublist(5, 5 + rLen));
            buf.removeRange(0, 5 + rLen);

            if (rType == 0x16 && srvAppKey == null) {
              final ch = recBody;
              final cliRandom = ch.sublist(6, 38);
              final sidLen = ch[38];
              expect(sidLen, 32);
              final sealedSid = ch.sublist(39, 71);

              // Extract client's X25519 public key from key_share
              var cp = 39 + sidLen;
              cp += 2 + ((ch[cp] << 8) | ch[cp + 1]);
              cp += 1 + ch[cp];
              final exLen = (ch[cp] << 8) | ch[cp + 1];
              cp += 2;
              final exEnd = cp + exLen;
              Uint8List? cliXPub;
              while (cp + 4 <= exEnd) {
                final et = (ch[cp] << 8) | ch[cp + 1];
                final el = (ch[cp] << 8) | ch[cp + 3];
                final extLen = (ch[cp + 2] << 8) | ch[cp + 3];
                cp += 4;
                if (et == 0x0033) {
                  var kp = cp + 2;
                  while (kp + 4 <= cp + extLen) {
                    final grp = (ch[kp] << 8) | ch[kp + 1];
                    final kl = (ch[kp + 2] << 8) | ch[kp + 3];
                    if (grp == 0x001d) {
                      cliXPub = ch.sublist(kp + 4, kp + 4 + kl);
                      break;
                    }
                    kp += 4 + kl;
                  }
                }
                if (el < 0) break;
                cp += extLen;
              }
              expect(cliXPub, isNotNull);

              // Verify REALITY SessionId AEAD authentication!
              final realityShared = ModernProxyCrypto.x25519ScalarMult(
                realitySrvPriv,
                cliXPub!,
              );
              final prk = ModernProxyCrypto.hkdfExtract(
                cliRandom.sublist(0, 20),
                realityShared,
              );
              final authKey = ModernProxyCrypto.hkdfExpand(
                prk,
                utf8.encode('REALITY'),
                16,
              );
              final chZeroSid = Uint8List.fromList(ch);
              chZeroSid.fillRange(39, 71, 0);
              final decSid = ModernProxyCrypto.aesGcmDecrypt(
                key: authKey,
                nonce: cliRandom.sublist(20, 32),
                ciphertextWithTag: sealedSid,
                aad: chZeroSid,
              );
              expect(decSid, isNotNull);
              expect(_bytesToHex(decSid!.sublist(8, 16)), shortIdHex);
              realitySidVerified = true;

              // Complete TLS 1.3 handshake using ephemeral server key
              final ephPriv = ModernProxyCrypto.randomBytes(32);
              final ephPub = ModernProxyCrypto.x25519PublicFromPrivate(ephPriv);
              final tlsShared =
                  ModernProxyCrypto.x25519ScalarMult(ephPriv, cliXPub);

              final shExts = <int>[
                0x00, 0x2b, 0x00, 0x02, 0x03, 0x04,
                0x00, 0x33, 0x00, 0x24, 0x00, 0x1d, 0x00, 0x20, ...ephPub,
              ];
              final shBody = <int>[
                0x03, 0x03,
                ...ModernProxyCrypto.randomBytes(32),
                32,
                ...sealedSid,
                0x13, 0x01,
                0x00,
                (shExts.length >> 8) & 0xff,
                shExts.length & 0xff,
                ...shExts,
              ];
              final shMsg = Uint8List.fromList([
                0x02,
                (shBody.length >> 16) & 0xff,
                (shBody.length >> 8) & 0xff,
                shBody.length & 0xff,
                ...shBody,
              ]);
              final transcript = BytesBuilder(copy: false)
                ..add(ch)
                ..add(shMsg);

              final earlySec =
                  ModernProxyCrypto.hkdfExtract(Uint8List(32), Uint8List(32));
              final hsSec = ModernProxyCrypto.hkdfExtract(
                ModernProxyCrypto.tls13DeriveSecret(
                  earlySec,
                  'derived',
                  const [],
                ),
                tlsShared,
              );
              final sHsSec = ModernProxyCrypto.tls13DeriveSecret(
                hsSec,
                's hs traffic',
                transcript.toBytes(),
              );
              final sHsKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                sHsSec,
                'key',
                const [],
                16,
              );
              final sHsIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                sHsSec,
                'iv',
                const [],
                12,
              );
              final eeMsg =
                  Uint8List.fromList([0x08, 0x00, 0x00, 0x02, 0x00, 0x00]);
              transcript.add(eeMsg);
              final sFinKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                sHsSec,
                'finished',
                const [],
                32,
              );
              final sVerify = ModernProxyCrypto.hmacSha256(
                sFinKey,
                ModernProxyCrypto.sha256(transcript.toBytes()),
              );
              final sFinMsg =
                  Uint8List.fromList([0x14, 0x00, 0x00, 0x20, ...sVerify]);
              transcript.add(sFinMsg);

              final masterSec = ModernProxyCrypto.hkdfExtract(
                ModernProxyCrypto.tls13DeriveSecret(
                  hsSec,
                  'derived',
                  const [],
                ),
                Uint8List(32),
              );
              final cApSec = ModernProxyCrypto.tls13DeriveSecret(
                masterSec,
                'c ap traffic',
                transcript.toBytes(),
              );
              final sApSec = ModernProxyCrypto.tls13DeriveSecret(
                masterSec,
                's ap traffic',
                transcript.toBytes(),
              );
              cliAppKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                cApSec,
                'key',
                const [],
                16,
              );
              cliAppIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                cApSec,
                'iv',
                const [],
                12,
              );
              srvAppKey = ModernProxyCrypto.tls13HkdfExpandLabel(
                sApSec,
                'key',
                const [],
                16,
              );
              srvAppIv = ModernProxyCrypto.tls13HkdfExpandLabel(
                sApSec,
                'iv',
                const [],
                12,
              );

              final shRec = Uint8List.fromList([
                0x16,
                0x03,
                0x03,
                (shMsg.length >> 8) & 0xff,
                shMsg.length & 0xff,
                ...shMsg,
              ]);
              final encHsRec = wrapTlsRecord(
                sHsKey,
                sHsIv,
                0,
                0x16,
                [...eeMsg, ...sFinMsg],
              );
              sock.add([...shRec, ...encHsRec]);
            } else if (rType == 0x17 && cliAppKey != null) {
              final dec = ModernProxyCrypto.aesGcmDecrypt(
                key: cliAppKey!,
                nonce: recNonce(cliAppIv!, cliAppSeq),
                ciphertextWithTag: recBody,
                aad: recHdr,
              );
              if (dec != null) {
                cliAppSeq++;
                final vlessPayload = dec.sublist(0, dec.length - 1);
                // Verify VLESS header + protobuf `xtls-rprx-vision` addon!
                final addonLen = vlessPayload[17];
                final addonStr = latin1.decode(
                  vlessPayload.sublist(18, 18 + addonLen),
                  allowInvalid: true,
                );
                if (addonStr.contains('xtls-rprx-vision')) {
                  visionAddonVerified = true;
                }
                // Respond with VLESS resp [0x00, 0x00] + Vision first block [UUID(16), cmd=0x01, contentLen(2), padLen=4, HTTP 204, 4B pad]
                final httpResp = latin1.encode(
                  'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n',
                );
                final visionResp = <int>[
                  0x00, 0x00, // VLESS response header
                  ...uuidBytes,
                  0x01, // CommandPaddingEnd
                  (httpResp.length >> 8) & 0xff,
                  httpResp.length & 0xff,
                  0x00, 0x04, // 4 bytes padding
                  ...httpResp,
                  0xaa, 0xbb, 0xcc, 0xdd,
                ];
                sock.add(
                  wrapTlsRecord(srvAppKey!, srvAppIv!, 0, 0x17, visionResp),
                );
                sock.close();
                return;
              }
            }
          }
        });
      });

      final realityNode = ProxyNode(
        id: 'test_vless_reality',
        subscriptionId: 'test',
        name: 'Local VLESS Reality Vision',
        protocol: 'vless',
        server: '127.0.0.1',
        port: realityServer.port,
        password: uuid,
        sni: 'www.microsoft.com',
        tls: true,
        publicKey: pbkStr,
        shortId: shortIdHex,
        flow: 'xtls-rprx-vision',
      );

      final res = await LocalProxyTunnelBridge.probeNodeRealSpeed(realityNode);
      expect(realitySidVerified, isTrue);
      expect(visionAddonVerified, isTrue);
      expect(res.latencyMs, greaterThan(0));
      expect(res.speedKbps, greaterThan(0));
    });
  });
}
