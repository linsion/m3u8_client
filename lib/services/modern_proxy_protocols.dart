import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart' as pc;

/// Bi-directional byte stream abstraction returned by modern upstream proxy protocols.
class ModernUpstreamTunnel {
  final void Function(List<int> data) send;
  final Stream<Uint8List> stream;
  final void Function() close;
  final int? handshakeRttMs;

  const ModernUpstreamTunnel({
    required this.send,
    required this.stream,
    required this.close,
    this.handshakeRttMs,
  });
}

/// Configuration snapshot passed to [ModernProxyProtocols] for opening upstream tunnels.
class ModernProxyNodeConfig {
  final String id;
  final String protocol;
  final String server;
  final String connectHost;
  final int port;
  final String portHopping;
  final String username;
  final String password;
  final String cipher;
  final String sni;
  final bool skipCertVerify;
  final String network;
  final String wsPath;
  final String wsHost;
  final bool tls;
  final String obfs;
  final String obfsPassword;
  final String alpn;
  final String publicKey;
  final String shortId;
  final String flow;
  final String grpcServiceName;
  final int alterId;

  const ModernProxyNodeConfig({
    required this.id,
    required this.protocol,
    required this.server,
    required this.connectHost,
    required this.port,
    this.portHopping = '',
    this.username = '',
    this.password = '',
    this.cipher = 'auto',
    this.sni = '',
    this.skipCertVerify = true,
    this.network = 'tcp',
    this.wsPath = '',
    this.wsHost = '',
    this.tls = false,
    this.obfs = '',
    this.obfsPassword = '',
    this.alpn = '',
    this.publicKey = '',
    this.shortId = '',
    this.flow = '',
    this.grpcServiceName = '',
    this.alterId = 0,
  });

  String get effectiveSni {
    if (sni.trim().isNotEmpty) return sni.trim();
    if (wsHost.trim().isNotEmpty) return wsHost.trim();
    return server.trim();
  }

  /// Resolves target UDP port, supporting Hysteria2 port hopping (`20000-50000` or `443,8443`).
  int resolveDialPort(Random rng) {
    final spec = portHopping.trim();
    if (spec.isEmpty) return port;
    final candidates = <({int start, int end})>[];
    for (final part in spec.split(RegExp(r'[,;]+'))) {
      final seg = part.trim();
      if (seg.isEmpty) continue;
      final dash = seg.indexOf('-');
      if (dash > 0) {
        final a = int.tryParse(seg.substring(0, dash).trim()) ?? 0;
        final b = int.tryParse(seg.substring(dash + 1).trim()) ?? 0;
        if (a > 0 && b >= a && b <= 65535) {
          candidates.add((start: a, end: b));
        }
      } else {
        final p = int.tryParse(seg) ?? 0;
        if (p > 0 && p <= 65535) {
          candidates.add((start: p, end: p));
        }
      }
    }
    if (candidates.isEmpty) return port;
    final chosen = candidates[rng.nextInt(candidates.length)];
    if (chosen.start == chosen.end) return chosen.start;
    return chosen.start + rng.nextInt(chosen.end - chosen.start + 1);
  }
}

// =============================================================================
// Cryptographic Primitives (RFC 7748 X25519, P-256, AES-GCM/ECB/CFB/CTR,
// ChaCha20-Poly1305 w/ AAD, HKDF-SHA256/384, BLAKE2b, BLAKE3, SHAKE128, CRC32)
// =============================================================================

class ModernProxyCrypto {
  static final Random _rng = Random.secure();

  static Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _rng.nextInt(256);
    }
    return out;
  }

  static Uint8List sha256(List<int> data) =>
      Uint8List.fromList(crypto.sha256.convert(data).bytes);

  static Uint8List sha384(List<int> data) =>
      Uint8List.fromList(crypto.sha384.convert(data).bytes);

  static Uint8List md5(List<int> data) =>
      Uint8List.fromList(crypto.md5.convert(data).bytes);

  static Uint8List hmacSha256(List<int> key, List<int> data) =>
      Uint8List.fromList(crypto.Hmac(crypto.sha256, key).convert(data).bytes);

  static Uint8List hmacSha384(List<int> key, List<int> data) =>
      Uint8List.fromList(crypto.Hmac(crypto.sha384, key).convert(data).bytes);

  static Uint8List blake2b256(Uint8List data) {
    final digest = pc.Blake2bDigest(digestSize: 32);
    return digest.process(data);
  }

  // ---------------------------------------------------------------------------
  // RFC 5869 HKDF & RFC 8446 / RFC 9001 TLS 1.3 Key Schedule
  // ---------------------------------------------------------------------------

  static Uint8List hkdfExtract(
    List<int> salt,
    List<int> ikm, {
    bool useSha384 = false,
  }) {
    final effectiveSalt =
        salt.isEmpty ? Uint8List(useSha384 ? 48 : 32) : salt;
    return useSha384
        ? hmacSha384(effectiveSalt, ikm)
        : hmacSha256(effectiveSalt, ikm);
  }

  static Uint8List hkdfExpand(
    List<int> prk,
    List<int> info,
    int length, {
    bool useSha384 = false,
  }) {
    final hashLen = useSha384 ? 48 : 32;
    final n = (length + hashLen - 1) ~/ hashLen;
    final okm = BytesBuilder(copy: false);
    var prev = const <int>[];
    for (var i = 1; i <= n; i++) {
      final input = <int>[...prev, ...info, i & 0xff];
      prev = useSha384 ? hmacSha384(prk, input) : hmacSha256(prk, input);
      okm.add(prev);
    }
    return Uint8List.fromList(okm.takeBytes().sublist(0, length));
  }

  static Uint8List tls13HkdfExpandLabel(
    List<int> secret,
    String label,
    List<int> context,
    int length, {
    bool useSha384 = false,
  }) {
    final fullLabel = utf8.encode('tls13 $label');
    final hkdfLabel = <int>[
      (length >> 8) & 0xff,
      length & 0xff,
      fullLabel.length & 0xff,
      ...fullLabel,
      context.length & 0xff,
      ...context,
    ];
    return hkdfExpand(secret, hkdfLabel, length, useSha384: useSha384);
  }

  static Uint8List tls13DeriveSecret(
    List<int> secret,
    String label,
    List<int> transcriptMessages, {
    bool useSha384 = false,
  }) {
    final hash = useSha384
        ? sha384(transcriptMessages)
        : sha256(transcriptMessages);
    return tls13HkdfExpandLabel(
      secret,
      label,
      hash,
      useSha384 ? 48 : 32,
      useSha384: useSha384,
    );
  }

  // ---------------------------------------------------------------------------
  // RFC 7748 X25519 Curve25519 ECDH
  // ---------------------------------------------------------------------------

  static final BigInt _p25519 = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _a24 = BigInt.from(121665);

  static BigInt _decodeLittleEndian25519(Uint8List b) {
    final copy = Uint8List.fromList(b);
    copy[31] &= 0x7f;
    var acc = BigInt.zero;
    for (var i = 31; i >= 0; i--) {
      acc = (acc << 8) | BigInt.from(copy[i]);
    }
    return acc;
  }

  static Uint8List _encodeLittleEndian25519(BigInt n) {
    var v = n % _p25519;
    if (v.isNegative) v += _p25519;
    final out = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v = v >> 8;
    }
    return out;
  }

  static Uint8List x25519ScalarMult(Uint8List scalar32, Uint8List uCoord32) {
    final kBytes = Uint8List.fromList(scalar32);
    kBytes[0] &= 248;
    kBytes[31] &= 127;
    kBytes[31] |= 64;

    var k = BigInt.zero;
    for (var i = 31; i >= 0; i--) {
      k = (k << 8) | BigInt.from(kBytes[i]);
    }

    final u = _decodeLittleEndian25519(uCoord32) % _p25519;
    var x1 = u;
    var x2 = BigInt.one;
    var z2 = BigInt.zero;
    var x3 = u;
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

      final a = (x2 + z2) % _p25519;
      final aa = (a * a) % _p25519;
      final b = (x2 - z2 + _p25519) % _p25519;
      final bb = (b * b) % _p25519;
      final e = (aa - bb + _p25519) % _p25519;
      final c = (x3 + z3) % _p25519;
      final d = (x3 - z3 + _p25519) % _p25519;
      final da = (d * a) % _p25519;
      final cb = (c * b) % _p25519;

      final sum = (da + cb) % _p25519;
      x3 = (sum * sum) % _p25519;
      final diff = (da - cb + _p25519) % _p25519;
      z3 = (x1 * ((diff * diff) % _p25519)) % _p25519;
      x2 = (aa * bb) % _p25519;
      z2 = (e * ((aa + (_a24 * e) % _p25519) % _p25519)) % _p25519;
    }

    if (swap != 0) {
      final tx = x2;
      x2 = x3;
      x3 = tx;
      final tz = z2;
      z2 = z3;
      z3 = tz;
    }

    final z2Inv = z2.modPow(_p25519 - BigInt.two, _p25519);
    final res = (x2 * z2Inv) % _p25519;
    return _encodeLittleEndian25519(res);
  }

  static Uint8List x25519PublicFromPrivate(Uint8List priv32) {
    final basePoint = Uint8List(32)..[0] = 9;
    return x25519ScalarMult(priv32, basePoint);
  }

  // ---------------------------------------------------------------------------
  // P-256 (secp256r1) ECDH
  // ---------------------------------------------------------------------------

  static ({pc.ECPrivateKey priv, Uint8List pubUncompressed65})
      generateP256KeyPair() {
    final domain = pc.ECDomainParameters('prime256v1');
    final secureRandom = pc.FortunaRandom();
    secureRandom.seed(pc.KeyParameter(randomBytes(32)));
    final keyGen = pc.ECKeyGenerator()
      ..init(
        pc.ParametersWithRandom(
          pc.ECKeyGeneratorParameters(domain),
          secureRandom,
        ),
      );
    final pair = keyGen.generateKeyPair();
    final priv = pair.privateKey;
    final pub = pair.publicKey;
    return (
      priv: priv,
      pubUncompressed65: pub.Q!.getEncoded(false),
    );
  }

  static Uint8List computeP256SharedSecret(
    pc.ECPrivateKey priv,
    Uint8List peerPubBytes,
  ) {
    final domain = pc.ECDomainParameters('prime256v1');
    final q = domain.curve.decodePoint(peerPubBytes);
    if (q == null) {
      throw const FormatException('Invalid P-256 public key share');
    }
    final sharedPoint = (q * priv.d)!;
    final xBig = sharedPoint.x!.toBigInteger()!;
    final hex = xBig.toRadixString(16).padLeft(64, '0');
    final out = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // AES-GCM (with AAD) & AES-ECB
  // ---------------------------------------------------------------------------

  static Uint8List aesGcmEncrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List plaintext,
    Uint8List? aad,
  }) {
    final cipher = pc.GCMBlockCipher(pc.AESEngine())
      ..init(
        true,
        pc.AEADParameters(
          pc.KeyParameter(key),
          128,
          nonce,
          aad ?? Uint8List(0),
        ),
      );
    return cipher.process(plaintext);
  }

  static Uint8List? aesGcmDecrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List ciphertextWithTag,
    Uint8List? aad,
  }) {
    if (ciphertextWithTag.length < 16) return null;
    try {
      final cipher = pc.GCMBlockCipher(pc.AESEngine())
        ..init(
          false,
          pc.AEADParameters(
            pc.KeyParameter(key),
            128,
            nonce,
            aad ?? Uint8List(0),
          ),
        );
      return cipher.process(ciphertextWithTag);
    } catch (_) {
      return null;
    }
  }

  static Uint8List aesEcbEncryptBlock(Uint8List key, Uint8List block16) {
    final engine = pc.AESEngine()..init(true, pc.KeyParameter(key));
    final out = Uint8List(16);
    engine.processBlock(block16, 0, out, 0);
    return out;
  }

  static Uint8List aesEcbDecryptBlock(Uint8List key, Uint8List block16) {
    final engine = pc.AESEngine()..init(false, pc.KeyParameter(key));
    final out = Uint8List(16);
    engine.processBlock(block16, 0, out, 0);
    return out;
  }

  // ---------------------------------------------------------------------------
  // RFC 8439 ChaCha20-Poly1305 IETF AEAD (with full AAD support) & QUIC HP
  // ---------------------------------------------------------------------------

  static int _rotl32(int x, int n) =>
      ((x << n) & 0xffffffff) | ((x & 0xffffffff) >>> (32 - n));

  static void _chachaQR(List<int> s, int a, int b, int c, int d) {
    s[a] = (s[a] + s[b]) & 0xffffffff;
    s[d] = _rotl32(s[d] ^ s[a], 16);
    s[c] = (s[c] + s[d]) & 0xffffffff;
    s[b] = _rotl32(s[b] ^ s[c], 12);
    s[a] = (s[a] + s[b]) & 0xffffffff;
    s[d] = _rotl32(s[d] ^ s[a], 8);
    s[c] = (s[c] + s[d]) & 0xffffffff;
    s[b] = _rotl32(s[b] ^ s[c], 7);
  }

  static Uint8List chacha20Block(Uint8List key32, int counter, Uint8List nonce12) {
    final state = List<int>.filled(16, 0);
    state[0] = 0x61707865;
    state[1] = 0x3320646e;
    state[2] = 0x79622d32;
    state[3] = 0x6b206574;
    final keyBd = ByteData.sublistView(key32);
    for (var i = 0; i < 8; i++) {
      state[4 + i] = keyBd.getUint32(i * 4, Endian.little);
    }
    state[12] = counter & 0xffffffff;
    final nonceBd = ByteData.sublistView(nonce12);
    state[13] = nonceBd.getUint32(0, Endian.little);
    state[14] = nonceBd.getUint32(4, Endian.little);
    state[15] = nonceBd.getUint32(8, Endian.little);

    final working = List<int>.from(state);
    for (var i = 0; i < 10; i++) {
      _chachaQR(working, 0, 4, 8, 12);
      _chachaQR(working, 1, 5, 9, 13);
      _chachaQR(working, 2, 6, 10, 14);
      _chachaQR(working, 3, 7, 11, 15);
      _chachaQR(working, 0, 5, 10, 15);
      _chachaQR(working, 1, 6, 11, 12);
      _chachaQR(working, 2, 7, 8, 13);
      _chachaQR(working, 3, 4, 9, 14);
    }

    final out = Uint8List(64);
    final outBd = ByteData.sublistView(out);
    for (var i = 0; i < 16; i++) {
      outBd.setUint32(
        i * 4,
        (working[i] + state[i]) & 0xffffffff,
        Endian.little,
      );
    }
    return out;
  }

  static Uint8List chacha20Xor(
    Uint8List key32,
    int initialCounter,
    Uint8List nonce12,
    Uint8List input,
  ) {
    final out = Uint8List(input.length);
    var counter = initialCounter;
    for (var offset = 0; offset < input.length; offset += 64) {
      final block = chacha20Block(key32, counter++, nonce12);
      final end = min(offset + 64, input.length);
      for (var i = offset; i < end; i++) {
        out[i] = input[i] ^ block[i - offset];
      }
    }
    return out;
  }

  static Uint8List _poly1305Mac(Uint8List msg, Uint8List otk32) {
    final rBytes = Uint8List.fromList(otk32.sublist(0, 16));
    rBytes[3] &= 15;
    rBytes[7] &= 15;
    rBytes[11] &= 15;
    rBytes[15] &= 15;
    rBytes[4] &= 252;
    rBytes[8] &= 252;
    rBytes[12] &= 252;

    BigInt leToBig(List<int> bytes) {
      var res = BigInt.zero;
      for (var i = bytes.length - 1; i >= 0; i--) {
        res = (res << 8) | BigInt.from(bytes[i]);
      }
      return res;
    }

    final r = leToBig(rBytes);
    final s = leToBig(otk32.sublist(16, 32));
    final p = (BigInt.one << 130) - BigInt.from(5);
    var acc = BigInt.zero;

    for (var offset = 0; offset < msg.length; offset += 16) {
      final end = min(offset + 16, msg.length);
      final chunk = <int>[...msg.sublist(offset, end), 0x01];
      acc = ((acc + leToBig(chunk)) * r) % p;
    }
    acc += s;
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      out[i] = (acc & BigInt.from(0xff)).toInt();
      acc = acc >> 8;
    }
    return out;
  }

  static Uint8List _buildPoly1305AuthInput(Uint8List aad, Uint8List ct) {
    final aadPad = (16 - (aad.length % 16)) % 16;
    final ctPad = (16 - (ct.length % 16)) % 16;
    final total = aad.length + aadPad + ct.length + ctPad + 16;
    final buf = Uint8List(total);
    buf.setRange(0, aad.length, aad);
    buf.setRange(aad.length + aadPad, aad.length + aadPad + ct.length, ct);
    final bd = ByteData.sublistView(buf);
    final lenOffset = total - 16;
    bd.setUint32(lenOffset, aad.length & 0xffffffff, Endian.little);
    bd.setUint32(lenOffset + 4, (aad.length ~/ 0x100000000) & 0xffffffff, Endian.little);
    bd.setUint32(lenOffset + 8, ct.length & 0xffffffff, Endian.little);
    bd.setUint32(lenOffset + 12, (ct.length ~/ 0x100000000) & 0xffffffff, Endian.little);
    return buf;
  }

  static Uint8List chacha20Poly1305Encrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List plaintext,
    Uint8List? aad,
  }) {
    final otk = chacha20Block(key, 0, nonce).sublist(0, 32);
    final ct = chacha20Xor(key, 1, nonce, plaintext);
    final macInput = _buildPoly1305AuthInput(aad ?? Uint8List(0), ct);
    final tag = _poly1305Mac(macInput, otk);
    final out = Uint8List(ct.length + 16);
    out.setRange(0, ct.length, ct);
    out.setRange(ct.length, out.length, tag);
    return out;
  }

  static Uint8List? chacha20Poly1305Decrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List ciphertextWithTag,
    Uint8List? aad,
  }) {
    if (ciphertextWithTag.length < 16) return null;
    final ctLen = ciphertextWithTag.length - 16;
    final ct = ciphertextWithTag.sublist(0, ctLen);
    final tag = ciphertextWithTag.sublist(ctLen);
    final otk = chacha20Block(key, 0, nonce).sublist(0, 32);
    final macInput = _buildPoly1305AuthInput(aad ?? Uint8List(0), ct);
    final expected = _poly1305Mac(macInput, otk);
    var diff = 0;
    for (var i = 0; i < 16; i++) {
      diff |= tag[i] ^ expected[i];
    }
    if (diff != 0) return null;
    return chacha20Xor(key, 1, nonce, ct);
  }

  static Uint8List chacha20QuicHpMask(Uint8List hpKey32, Uint8List sample16) {
    final bd = ByteData.sublistView(sample16);
    final counter = bd.getUint32(0, Endian.little);
    final nonce = sample16.sublist(4, 16);
    return chacha20Block(hpKey32, counter, nonce).sublist(0, 5);
  }

  // ---------------------------------------------------------------------------
  // Pure-Dart BLAKE3 (derive_key mode for Shadowsocks-2022 SIP022)
  // ---------------------------------------------------------------------------

  static const List<int> _blake3Iv = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];

  static const List<int> _blake3MsgPerm = [
    2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8,
  ];

  static int _rotr32(int x, int n) =>
      ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);

  static void _blake3G(
    List<int> state,
    int a,
    int b,
    int c,
    int d,
    int mx,
    int my,
  ) {
    state[a] = (state[a] + state[b] + mx) & 0xffffffff;
    state[d] = _rotr32(state[d] ^ state[a], 16);
    state[c] = (state[c] + state[d]) & 0xffffffff;
    state[b] = _rotr32(state[b] ^ state[c], 12);
    state[a] = (state[a] + state[b] + my) & 0xffffffff;
    state[d] = _rotr32(state[d] ^ state[a], 8);
    state[c] = (state[c] + state[d]) & 0xffffffff;
    state[b] = _rotr32(state[b] ^ state[c], 7);
  }

  static List<int> _blake3Compress(
    List<int> cv,
    List<int> blockWords,
    int counter,
    int blockLen,
    int flags,
  ) {
    final state = <int>[
      cv[0], cv[1], cv[2], cv[3],
      cv[4], cv[5], cv[6], cv[7],
      _blake3Iv[0], _blake3Iv[1], _blake3Iv[2], _blake3Iv[3],
      counter & 0xffffffff,
      (counter ~/ 0x100000000) & 0xffffffff,
      blockLen & 0xffffffff,
      flags & 0xffffffff,
    ];
    var m = List<int>.from(blockWords);
    for (var round = 0; round < 7; round++) {
      _blake3G(state, 0, 4, 8, 12, m[0], m[1]);
      _blake3G(state, 1, 5, 9, 13, m[2], m[3]);
      _blake3G(state, 2, 6, 10, 14, m[4], m[5]);
      _blake3G(state, 3, 7, 11, 15, m[6], m[7]);
      _blake3G(state, 0, 5, 10, 15, m[8], m[9]);
      _blake3G(state, 1, 6, 11, 12, m[10], m[11]);
      _blake3G(state, 2, 7, 8, 13, m[12], m[13]);
      _blake3G(state, 3, 4, 9, 14, m[14], m[15]);
      if (round < 6) {
        final next = List<int>.filled(16, 0);
        for (var i = 0; i < 16; i++) {
          next[i] = m[_blake3MsgPerm[i]];
        }
        m = next;
      }
    }
    for (var i = 0; i < 8; i++) {
      state[i] ^= state[i + 8];
      state[i + 8] ^= cv[i];
    }
    return state;
  }

  static List<int> _blake3ChunkRootWords(
    List<int> keyWords,
    Uint8List data,
    int baseFlags,
  ) {
    const chunkStart = 1;
    const chunkEnd = 2;
    const rootFlag = 8;
    var cv = List<int>.from(keyWords);
    final totalBlocks = data.isEmpty ? 1 : ((data.length + 63) ~/ 64);
    for (var b = 0; b < totalBlocks; b++) {
      final start = b * 64;
      final end = min(start + 64, data.length);
      final blockBytes = Uint8List(64);
      if (end > start) {
        blockBytes.setRange(0, end - start, data.sublist(start, end));
      }
      final bd = ByteData.sublistView(blockBytes);
      final words = List<int>.generate(
        16,
        (i) => bd.getUint32(i * 4, Endian.little),
      );
      var flags = baseFlags;
      if (b == 0) flags |= chunkStart;
      if (b == totalBlocks - 1) flags |= chunkEnd | rootFlag;
      final out = _blake3Compress(cv, words, 0, end - start, flags);
      if (b == totalBlocks - 1) return out;
      cv = out.sublist(0, 8);
    }
    return cv;
  }

  /// Computes `BLAKE3.derive_key(context, keyMaterial)` (up to 32 bytes) for SS-2022 (`<= 1024B` inputs).
  static Uint8List blake3DeriveKey(
    String context,
    Uint8List keyMaterial, {
    int outLen = 32,
  }) {
    const deriveKeyContext = 32;
    const deriveKeyMaterial = 64;
    final ctxBytes = Uint8List.fromList(utf8.encode(context));
    final ctxWords = _blake3ChunkRootWords(
      _blake3Iv,
      ctxBytes,
      deriveKeyContext,
    ).sublist(0, 8);
    final outWords = _blake3ChunkRootWords(
      ctxWords,
      keyMaterial,
      deriveKeyMaterial,
    );
    final full = Uint8List(64);
    final bd = ByteData.sublistView(full);
    for (var i = 0; i < 16; i++) {
      bd.setUint32(i * 4, outWords[i], Endian.little);
    }
    return full.sublist(0, outLen);
  }

  // ---------------------------------------------------------------------------
  // IEEE CRC32, FNV-1a 32-bit, VMess Nested KDF, and SHAKE128 Mask Generator
  // ---------------------------------------------------------------------------

  static final List<int> _crc32Table = List<int>.generate(256, (n) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = ((c & 1) != 0) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    return c;
  });

  static int crc32(List<int> bytes) {
    var crc = 0xffffffff;
    for (final b in bytes) {
      crc = _crc32Table[(crc ^ b) & 0xff] ^ (crc >>> 8);
    }
    return (crc ^ 0xffffffff) & 0xffffffff;
  }

  static int fnv1a32(List<int> bytes) {
    var hash = 0x811c9dc5;
    for (final b in bytes) {
      hash ^= (b & 0xff);
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash;
  }

  /// V2Ray VMess AEAD recursively-nested HMAC-SHA256 KDF (`HMAC(HMAC("VMess AEAD KDF", p1), p2)...(key)`).
  static Uint8List vmessKdf(Uint8List key, List<List<int>> path) {
    Uint8List Function(Uint8List) buildHasher(int depth) {
      if (depth == 0) {
        final baseKey = utf8.encode('VMess AEAD KDF');
        return (Uint8List msg) => hmacSha256(baseKey, msg);
      }
      final innerHash = buildHasher(depth - 1);
      final k = Uint8List.fromList(path[depth - 1]);
      const blockSize = 64;
      final normKey = k.length > blockSize ? innerHash(k) : k;
      final ipad = Uint8List(blockSize);
      final opad = Uint8List(blockSize);
      for (var i = 0; i < blockSize; i++) {
        final kb = i < normKey.length ? normKey[i] : 0;
        ipad[i] = kb ^ 0x36;
        opad[i] = kb ^ 0x5c;
      }
      return (Uint8List msg) {
        final innerInput = Uint8List(blockSize + msg.length)
          ..setRange(0, blockSize, ipad)
          ..setRange(blockSize, blockSize + msg.length, msg);
        final innerDigest = innerHash(innerInput);
        final outerInput = Uint8List(blockSize + innerDigest.length)
          ..setRange(0, blockSize, opad)
          ..setRange(blockSize, blockSize + innerDigest.length, innerDigest);
        return innerHash(outerInput);
      };
    }

    return buildHasher(path.length)(key);
  }
}

class _VmessShake128Mask {
  final pc.SHAKEDigest _shake = pc.SHAKEDigest(128);
  final Uint8List _buf = Uint8List(2);

  _VmessShake128Mask(Uint8List nonce16) {
    _shake.update(nonce16, 0, nonce16.length);
  }

  int nextUint16Mask() {
    _shake.doOutput(_buf, 0, 2);
    return ((_buf[0] << 8) | _buf[1]) & 0xffff;
  }
}

// =============================================================================
// QUIC Variable-Length Integer & Packet Codec Helpers (RFC 9000)
// =============================================================================

class _QuicVarInt {
  static Uint8List encode(int value) {
    if (value < 0x40) {
      return Uint8List(1)..[0] = value;
    } else if (value < 0x4000) {
      return Uint8List(2)
        ..[0] = 0x40 | ((value >> 8) & 0x3f)
        ..[1] = value & 0xff;
    } else if (value < 0x40000000) {
      final out = Uint8List(4);
      ByteData.sublistView(out).setUint32(0, 0x80000000 | value, Endian.big);
      return out;
    } else {
      final out = Uint8List(8);
      final bd = ByteData.sublistView(out);
      bd.setUint32(0, 0xc0000000 | ((value ~/ 0x100000000) & 0x3fffffff), Endian.big);
      bd.setUint32(4, value & 0xffffffff, Endian.big);
      return out;
    }
  }

  static ({int value, int bytesRead})? decode(Uint8List data, int offset) {
    if (offset >= data.length) return null;
    final first = data[offset];
    final prefix = first >> 6;
    final len = 1 << prefix;
    if (offset + len > data.length) return null;
    var val = first & 0x3f;
    for (var i = 1; i < len; i++) {
      val = (val * 256) + data[offset + i];
    }
    return (value: val, bytesRead: len);
  }
}

class _QuicTrafficKeys {
  final Uint8List key;
  final Uint8List iv;
  final Uint8List hp;
  final bool isChaCha20;

  const _QuicTrafficKeys({
    required this.key,
    required this.iv,
    required this.hp,
    this.isChaCha20 = false,
  });

  factory _QuicTrafficKeys.fromSecret(
    Uint8List secret, {
    required int cipherSuite,
  }) {
    final useSha384 = cipherSuite == 0x1302;
    final isChaCha = cipherSuite == 0x1303;
    final keyLen = (cipherSuite == 0x1302 || isChaCha) ? 32 : 16;
    return _QuicTrafficKeys(
      key: ModernProxyCrypto.tls13HkdfExpandLabel(
        secret,
        'quic key',
        const [],
        keyLen,
        useSha384: useSha384,
      ),
      iv: ModernProxyCrypto.tls13HkdfExpandLabel(
        secret,
        'quic iv',
        const [],
        12,
        useSha384: useSha384,
      ),
      hp: ModernProxyCrypto.tls13HkdfExpandLabel(
        secret,
        'quic hp',
        const [],
        keyLen,
        useSha384: useSha384,
      ),
      isChaCha20: isChaCha,
    );
  }

  Uint8List _nonceForPn(int pn) {
    final nonce = Uint8List.fromList(iv);
    var rem = pn;
    for (var i = 11; i >= 4 && rem > 0; i--) {
      nonce[i] ^= (rem & 0xff);
      rem = rem ~/ 256;
    }
    return nonce;
  }

  Uint8List computeHpMask(Uint8List sample16) {
    if (isChaCha20) {
      return ModernProxyCrypto.chacha20QuicHpMask(hp, sample16);
    }
    return ModernProxyCrypto.aesEcbEncryptBlock(hp, sample16).sublist(0, 5);
  }

  Uint8List seal(int pn, Uint8List headerPlain, Uint8List payloadPlain) {
    final nonce = _nonceForPn(pn);
    return isChaCha20
        ? ModernProxyCrypto.chacha20Poly1305Encrypt(
            key: key,
            nonce: nonce,
            plaintext: payloadPlain,
            aad: headerPlain,
          )
        : ModernProxyCrypto.aesGcmEncrypt(
            key: key,
            nonce: nonce,
            plaintext: payloadPlain,
            aad: headerPlain,
          );
  }

  Uint8List? open(int pn, Uint8List headerPlain, Uint8List ciphertextWithTag) {
    final nonce = _nonceForPn(pn);
    return isChaCha20
        ? ModernProxyCrypto.chacha20Poly1305Decrypt(
            key: key,
            nonce: nonce,
            ciphertextWithTag: ciphertextWithTag,
            aad: headerPlain,
          )
        : ModernProxyCrypto.aesGcmDecrypt(
            key: key,
            nonce: nonce,
            ciphertextWithTag: ciphertextWithTag,
            aad: headerPlain,
          );
  }
}

// =============================================================================
// TLS 1.3 Client Handshake Engine (Shared by QUIC v1 & TCP REALITY)
// =============================================================================

class _Tls13ClientMachine {
  final String sni;
  final List<String> alpnProtocols;
  final bool isQuic;
  final Uint8List? quicLocalScid;
  final Uint8List? realityPublicKey;
  final Uint8List? realityShortId;

  late final Uint8List clientRandom;
  late final Uint8List _x25519Priv;
  late final Uint8List _x25519Pub;
  late final ({pc.ECPrivateKey priv, Uint8List pubUncompressed65}) _p256Pair;

  final BytesBuilder _transcript = BytesBuilder(copy: false);
  final List<int> _handshakeRxBuf = <int>[];

  int negotiatedCipherSuite = 0x1301;
  Uint8List? _handshakeSecret;
  Uint8List? clientHandshakeSecret;
  Uint8List? serverHandshakeSecret;
  Uint8List? clientAppSecret;
  Uint8List? serverAppSecret;
  Uint8List? exporterMasterSecret;
  Uint8List? clientFinishedMessage;
  bool serverHelloDone = false;
  bool handshakeComplete = false;

  _Tls13ClientMachine({
    required this.sni,
    required this.alpnProtocols,
    this.isQuic = false,
    this.quicLocalScid,
    this.realityPublicKey,
    this.realityShortId,
  }) {
    clientRandom = ModernProxyCrypto.randomBytes(32);
    _x25519Priv = ModernProxyCrypto.randomBytes(32);
    _x25519Pub = ModernProxyCrypto.x25519PublicFromPrivate(_x25519Priv);
    _p256Pair = ModernProxyCrypto.generateP256KeyPair();
  }

  bool get useSha384 => negotiatedCipherSuite == 0x1302;

  Uint8List buildClientHelloHandshake() {
    final exts = BytesBuilder(copy: false);

    void writeExt(int type, List<int> body) {
      exts.add([
        (type >> 8) & 0xff,
        type & 0xff,
        (body.length >> 8) & 0xff,
        body.length & 0xff,
        ...body,
      ]);
    }

    // 1. SNI (0x0000) - omit when SNI is an IP literal per RFC 6066
    final cleanSni = sni.trim();
    if (cleanSni.isNotEmpty && InternetAddress.tryParse(cleanSni) == null) {
      final hostBytes = utf8.encode(cleanSni);
      final nameListLen = hostBytes.length + 3;
      writeExt(0x0000, [
        (nameListLen >> 8) & 0xff,
        nameListLen & 0xff,
        0x00,
        (hostBytes.length >> 8) & 0xff,
        hostBytes.length & 0xff,
        ...hostBytes,
      ]);
    }

    // 2. Supported Groups (0x000a): x25519 (0x001d), secp256r1 (0x0017)
    writeExt(0x000a, const [0x00, 0x04, 0x00, 0x1d, 0x00, 0x17]);

    // 3. Signature Algorithms (0x000d)
    writeExt(0x000d, const [
      0x00, 0x0e,
      0x04, 0x03, // ecdsa_secp256r1_sha256
      0x08, 0x04, // rsa_pss_rsae_sha256
      0x04, 0x01, // rsa_pkcs1_sha256
      0x05, 0x03, // ecdsa_secp384r1_sha384
      0x08, 0x05, // rsa_pss_rsae_sha384
      0x08, 0x07, // ed25519
      0x08, 0x06, // rsa_pss_rsae_sha512
    ]);

    // 4. ALPN (0x0010)
    if (alpnProtocols.isNotEmpty) {
      final alpnList = BytesBuilder(copy: false);
      for (final p in alpnProtocols) {
        final pb = utf8.encode(p);
        alpnList.add([pb.length & 0xff, ...pb]);
      }
      final alpnBytes = alpnList.takeBytes();
      writeExt(0x0010, [
        (alpnBytes.length >> 8) & 0xff,
        alpnBytes.length & 0xff,
        ...alpnBytes,
      ]);
    }

    // 5. Supported Versions (0x002b): TLS 1.3 (0x0304)
    writeExt(0x002b, const [0x02, 0x03, 0x04]);

    // 6. PSK Key Exchange Modes (0x002d): psk_dhe_ke (0x01)
    writeExt(0x002d, const [0x01, 0x01]);

    // 7. Key Share (0x0033): x25519 (32B) + secp256r1 (65B)
    final ksEntries = <int>[
      0x00, 0x1d, 0x00, 0x20, ..._x25519Pub,
      if (realityPublicKey == null) ...[
        0x00, 0x17, 0x00, 0x41, ..._p256Pair.pubUncompressed65,
      ],
    ];
    writeExt(0x0033, [
      (ksEntries.length >> 8) & 0xff,
      ksEntries.length & 0xff,
      ...ksEntries,
    ]);

    // 8. QUIC Transport Parameters (0x0039)
    if (isQuic && quicLocalScid != null) {
      final tp = BytesBuilder(copy: false);
      void addVarParam(int id, int val) {
        final encVal = _QuicVarInt.encode(val);
        tp.add(_QuicVarInt.encode(id));
        tp.add(_QuicVarInt.encode(encVal.length));
        tp.add(encVal);
      }

      addVarParam(0x01, 30000); // max_idle_timeout
      addVarParam(0x03, 1452); // max_udp_payload_size
      addVarParam(0x04, 16 * 1024 * 1024); // initial_max_data
      addVarParam(0x05, 6 * 1024 * 1024); // initial_max_stream_data_bidi_local
      addVarParam(0x06, 6 * 1024 * 1024); // initial_max_stream_data_bidi_remote
      addVarParam(0x07, 2 * 1024 * 1024); // initial_max_stream_data_uni
      addVarParam(0x08, 128); // initial_max_streams_bidi
      addVarParam(0x09, 32); // initial_max_streams_uni
      addVarParam(0x0e, 4); // active_connection_id_limit

      // initial_source_connection_id (0x0f)
      tp.add(_QuicVarInt.encode(0x0f));
      tp.add(_QuicVarInt.encode(quicLocalScid!.length));
      tp.add(quicLocalScid!);

      writeExt(0x0039, tp.takeBytes());
    }

    final extBytes = exts.takeBytes();

    // Session ID: MUST be 0-length in QUIC v1 (RFC 9001 §8.4), 32 bytes in TCP TLS 1.3 / REALITY
    Uint8List sessionId = isQuic
        ? Uint8List(0)
        : (realityPublicKey != null
            ? Uint8List(32) // Zeroed first for REALITY AAD computation
            : ModernProxyCrypto.randomBytes(32));

    Uint8List assembleHandshake(Uint8List sid) {
      final body = <int>[
        0x03, 0x03, // legacy_version TLS 1.2
        ...clientRandom,
        sid.length & 0xff,
        ...sid,
        0x00, 0x06, // cipher_suites length
        0x13, 0x01, // TLS_AES_128_GCM_SHA256
        0x13, 0x03, // TLS_CHACHA20_POLY1305_SHA256
        0x13, 0x02, // TLS_AES_256_GCM_SHA384
        0x01, 0x00, // legacy_compression_methods: null
        (extBytes.length >> 8) & 0xff,
        extBytes.length & 0xff,
        ...extBytes,
      ];
      return Uint8List.fromList([
        0x01, // ClientHello
        (body.length >> 16) & 0xff,
        (body.length >> 8) & 0xff,
        body.length & 0xff,
        ...body,
      ]);
    }

    var handshakeMsg = assembleHandshake(sessionId);

    // Xray VLESS REALITY SessionId AEAD Authentication
    if (!isQuic && realityPublicKey != null && realityPublicKey!.length == 32) {
      final ecdhShared =
          ModernProxyCrypto.x25519ScalarMult(_x25519Priv, realityPublicKey!);
      final prk = ModernProxyCrypto.hkdfExtract(
        clientRandom.sublist(0, 20),
        ecdhShared,
      );
      final authKey = ModernProxyCrypto.hkdfExpand(
        prk,
        utf8.encode('REALITY'),
        16,
      );
      final plainSid = Uint8List(16);
      plainSid[0] = 1; // Xray version 1.8.4
      plainSid[1] = 8;
      plainSid[2] = 4;
      plainSid[3] = 0;
      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      ByteData.sublistView(plainSid).setUint32(4, nowSec, Endian.big);
      if (realityShortId != null && realityShortId!.isNotEmpty) {
        final copyLen = min(8, realityShortId!.length);
        plainSid.setRange(8, 8 + copyLen, realityShortId!.sublist(0, copyLen));
      }
      final sealedSid = ModernProxyCrypto.aesGcmEncrypt(
        key: authKey,
        nonce: clientRandom.sublist(20, 32),
        plaintext: plainSid,
        aad: handshakeMsg,
      );
      handshakeMsg = assembleHandshake(sealedSid);
    }

    _transcript.add(handshakeMsg);
    return handshakeMsg;
  }

  /// Feeds decrypted TLS 1.3 Handshake message bytes (`ServerHello` or `EncryptedExtensions..Finished`).
  void feedHandshakeBytes(Uint8List chunk) {
    _handshakeRxBuf.addAll(chunk);
    while (_handshakeRxBuf.length >= 4) {
      final msgType = _handshakeRxBuf[0];
      final msgLen = (_handshakeRxBuf[1] << 16) |
          (_handshakeRxBuf[2] << 8) |
          _handshakeRxBuf[3];
      if (_handshakeRxBuf.length < 4 + msgLen) return;
      final fullMsg = Uint8List.fromList(_handshakeRxBuf.sublist(0, 4 + msgLen));
      _handshakeRxBuf.removeRange(0, 4 + msgLen);

      if (msgType == 0x02) {
        _processServerHello(fullMsg);
        // Caller must switch decryption keys to serverHandshakeSecret before feeding encrypted handshake msgs!
        return;
      } else if (msgType == 0x14) {
        // Server Finished: verify against transcript BEFORE adding ServerFinished
        _verifyServerFinishedAndDeriveAppKeys(fullMsg);
      } else {
        // EncryptedExtensions (0x08), CertificateRequest (0x0d), Certificate (0x0b), CertificateVerify (0x0f), NewSessionTicket (0x04)
        if (!handshakeComplete) {
          _transcript.add(fullMsg);
        }
      }
    }
  }

  bool get hasBufferedPostServerHelloBytes => _handshakeRxBuf.isNotEmpty;

  Uint8List takeBufferedPostServerHelloBytes() {
    final b = Uint8List.fromList(_handshakeRxBuf);
    _handshakeRxBuf.clear();
    return b;
  }

  void _processServerHello(Uint8List fullMsg) {
    _transcript.add(fullMsg);
    var pos = 4;
    pos += 2; // legacy_version
    final serverRandom = fullMsg.sublist(pos, pos + 32);
    // Check for TLS 1.3 HelloRetryRequest magic random
    const hrrMagic = [
      0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11,
      0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
      0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e,
      0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
    ];
    var isHrr = true;
    for (var i = 0; i < 32; i++) {
      if (serverRandom[i] != hrrMagic[i]) {
        isHrr = false;
        break;
      }
    }
    if (isHrr) {
      throw StateError('Unexpected HelloRetryRequest');
    }
    pos += 32;
    final sidLen = fullMsg[pos];
    pos += 1 + sidLen;
    negotiatedCipherSuite = (fullMsg[pos] << 8) | fullMsg[pos + 1];
    pos += 2;
    pos += 1; // legacy_compression_method

    if (pos + 2 > fullMsg.length) {
      throw const FormatException('Truncated ServerHello extensions');
    }
    final extsLen = (fullMsg[pos] << 8) | fullMsg[pos + 1];
    pos += 2;
    final extsEnd = pos + extsLen;

    int? peerGroup;
    Uint8List? peerKeyExchange;
    while (pos + 4 <= extsEnd && pos + 4 <= fullMsg.length) {
      final extType = (fullMsg[pos] << 8) | fullMsg[pos + 1];
      final extLen = (fullMsg[pos + 2] << 8) | fullMsg[pos + 3];
      pos += 4;
      if (extType == 0x0033 && pos + 4 <= fullMsg.length) {
        peerGroup = (fullMsg[pos] << 8) | fullMsg[pos + 1];
        final kLen = (fullMsg[pos + 2] << 8) | fullMsg[pos + 3];
        peerKeyExchange = fullMsg.sublist(pos + 4, pos + 4 + kLen);
      }
      pos += extLen;
    }

    if (peerGroup == null || peerKeyExchange == null) {
      throw const FormatException('ServerHello missing key_share');
    }

    final Uint8List sharedSecret;
    if (peerGroup == 0x001d) {
      sharedSecret =
          ModernProxyCrypto.x25519ScalarMult(_x25519Priv, peerKeyExchange);
    } else if (peerGroup == 0x0017) {
      sharedSecret = ModernProxyCrypto.computeP256SharedSecret(
        _p256Pair.priv,
        peerKeyExchange,
      );
    } else {
      throw UnsupportedError('Unsupported TLS 1.3 group: $peerGroup');
    }

    final hashLen = useSha384 ? 48 : 32;
    final zeroKey = Uint8List(hashLen);
    final earlySecret = ModernProxyCrypto.hkdfExtract(
      zeroKey,
      zeroKey,
      useSha384: useSha384,
    );
    final derivedEarly = ModernProxyCrypto.tls13DeriveSecret(
      earlySecret,
      'derived',
      const [],
      useSha384: useSha384,
    );
    _handshakeSecret = ModernProxyCrypto.hkdfExtract(
      derivedEarly,
      sharedSecret,
      useSha384: useSha384,
    );

    final transcriptBytes = _transcript.toBytes();
    clientHandshakeSecret = ModernProxyCrypto.tls13DeriveSecret(
      _handshakeSecret!,
      'c hs traffic',
      transcriptBytes,
      useSha384: useSha384,
    );
    serverHandshakeSecret = ModernProxyCrypto.tls13DeriveSecret(
      _handshakeSecret!,
      's hs traffic',
      transcriptBytes,
      useSha384: useSha384,
    );
    serverHelloDone = true;
  }

  void _verifyServerFinishedAndDeriveAppKeys(Uint8List serverFinishedMsg) {
    final hashLen = useSha384 ? 48 : 32;
    final serverFinKey = ModernProxyCrypto.tls13HkdfExpandLabel(
      serverHandshakeSecret!,
      'finished',
      const [],
      hashLen,
      useSha384: useSha384,
    );
    final transcriptBeforeSrvFin = _transcript.toBytes();
    final thash = useSha384
        ? ModernProxyCrypto.sha384(transcriptBeforeSrvFin)
        : ModernProxyCrypto.sha256(transcriptBeforeSrvFin);
    final expectedVerify = useSha384
        ? ModernProxyCrypto.hmacSha384(serverFinKey, thash)
        : ModernProxyCrypto.hmacSha256(serverFinKey, thash);

    final receivedVerify = serverFinishedMsg.sublist(4);
    if (receivedVerify.length != expectedVerify.length) {
      throw const FormatException('TLS 1.3 ServerFinished length mismatch');
    }
    var diff = 0;
    for (var i = 0; i < expectedVerify.length; i++) {
      diff |= receivedVerify[i] ^ expectedVerify[i];
    }
    if (diff != 0) {
      throw const FormatException('TLS 1.3 ServerFinished verify_data invalid');
    }

    _transcript.add(serverFinishedMsg);
    final transcriptThroughSrvFin = _transcript.toBytes();

    final derivedHs = ModernProxyCrypto.tls13DeriveSecret(
      _handshakeSecret!,
      'derived',
      const [],
      useSha384: useSha384,
    );
    final masterSecret = ModernProxyCrypto.hkdfExtract(
      derivedHs,
      Uint8List(hashLen),
      useSha384: useSha384,
    );

    clientAppSecret = ModernProxyCrypto.tls13DeriveSecret(
      masterSecret,
      'c ap traffic',
      transcriptThroughSrvFin,
      useSha384: useSha384,
    );
    serverAppSecret = ModernProxyCrypto.tls13DeriveSecret(
      masterSecret,
      's ap traffic',
      transcriptThroughSrvFin,
      useSha384: useSha384,
    );
    exporterMasterSecret = ModernProxyCrypto.tls13DeriveSecret(
      masterSecret,
      'exp master',
      transcriptThroughSrvFin,
      useSha384: useSha384,
    );

    // Build ClientFinished message
    final clientFinKey = ModernProxyCrypto.tls13HkdfExpandLabel(
      clientHandshakeSecret!,
      'finished',
      const [],
      hashLen,
      useSha384: useSha384,
    );
    final thashForCliFin = useSha384
        ? ModernProxyCrypto.sha384(transcriptThroughSrvFin)
        : ModernProxyCrypto.sha256(transcriptThroughSrvFin);
    final cliVerify = useSha384
        ? ModernProxyCrypto.hmacSha384(clientFinKey, thashForCliFin)
        : ModernProxyCrypto.hmacSha256(clientFinKey, thashForCliFin);

    clientFinishedMessage = Uint8List.fromList([
      0x14,
      0x00,
      0x00,
      cliVerify.length & 0xff,
      ...cliVerify,
    ]);
    _transcript.add(clientFinishedMessage!);
    handshakeComplete = true;
  }

  /// RFC 8446 §7.5 TLS 1.3 Keying Material Exporter (used by TUIC v5 authentication).
  Uint8List exportKeyingMaterial(
    String label,
    Uint8List context,
    int length,
  ) {
    final hashLen = useSha384 ? 48 : 32;
    final emptyHash = useSha384
        ? ModernProxyCrypto.sha384(const [])
        : ModernProxyCrypto.sha256(const []);
    final derivedSecret = ModernProxyCrypto.tls13HkdfExpandLabel(
      exporterMasterSecret!,
      label,
      emptyHash,
      hashLen,
      useSha384: useSha384,
    );
    final ctxHash = useSha384
        ? ModernProxyCrypto.sha384(context)
        : ModernProxyCrypto.sha256(context);
    return ModernProxyCrypto.tls13HkdfExpandLabel(
      derivedSecret,
      'exporter',
      ctxHash,
      length,
      useSha384: useSha384,
    );
  }
}

// =============================================================================
// Pure-Dart QUIC v1 Multiplexed Client Connection (RFC 9000 + RFC 9001)
// Supports Hysteria 2 (HTTP/3 + Salamander + Port Hopping) and TUIC v5!
// =============================================================================

class _CryptoReassembler {
  final Map<int, Uint8List> _chunks = {};
  int _contiguousOffset = 0;

  Uint8List push(int offset, Uint8List data) {
    if (data.isEmpty) return Uint8List(0);
    final end = offset + data.length;
    if (end <= _contiguousOffset) return Uint8List(0);
    if (offset < _contiguousOffset) {
      data = data.sublist(_contiguousOffset - offset);
      offset = _contiguousOffset;
    }
    final existing = _chunks[offset];
    if (existing == null || data.length > existing.length) {
      _chunks[offset] = data;
    }
    final out = BytesBuilder(copy: false);
    while (true) {
      int? bestOff;
      Uint8List? bestChunk;
      for (final e in _chunks.entries) {
        if (e.key <= _contiguousOffset &&
            e.key + e.value.length > _contiguousOffset) {
          bestOff = e.key;
          bestChunk = e.value;
          break;
        }
      }
      if (bestOff == null || bestChunk == null) break;
      _chunks.remove(bestOff);
      final slice = bestChunk.sublist(_contiguousOffset - bestOff);
      out.add(slice);
      _contiguousOffset += slice.length;
    }
    _chunks.removeWhere((k, v) => k + v.length <= _contiguousOffset);
    return out.takeBytes();
  }
}

class _QuicStreamHandle {
  final int streamId;
  final _QuicV1Session _session;
  final _CryptoReassembler _rxReassembler = _CryptoReassembler();
  final StreamController<Uint8List> _rxController = StreamController<Uint8List>();
  int sendOffset = 0;
  int recvBytesConsumed = 0;
  int maxStreamDataWindow = 6 * 1024 * 1024;
  int? finOffset;
  bool localClosed = false;
  bool remoteClosed = false;

  _QuicStreamHandle(this.streamId, this._session);

  Stream<Uint8List> get stream => _rxController.stream;

  void write(List<int> data, {bool fin = false}) {
    if (localClosed) return;
    if (fin) localClosed = true;
    _session._enqueueStreamWrite(streamId, sendOffset, Uint8List.fromList(data), fin: fin);
    sendOffset += data.length;
  }

  void onStreamFrame(int offset, Uint8List data, bool isFin) {
    if (remoteClosed) return;
    if (isFin) {
      finOffset = offset + data.length;
    }
    final ordered = _rxReassembler.push(offset, data);
    if (ordered.isNotEmpty && !_rxController.isClosed) {
      recvBytesConsumed += ordered.length;
      _rxController.add(ordered);
      if (recvBytesConsumed > maxStreamDataWindow - 3 * 1024 * 1024) {
        maxStreamDataWindow += 6 * 1024 * 1024;
        _session._sendMaxStreamData(streamId, maxStreamDataWindow);
      }
    }
    if (finOffset != null && _rxReassembler._contiguousOffset >= finOffset!) {
      remoteClosed = true;
      if (!_rxController.isClosed) _rxController.close();
      _session._streams.remove(streamId);
    }
  }

  void closeReset() {
    if (!localClosed) {
      localClosed = true;
      _session._sendResetStream(streamId, sendOffset);
    }
    remoteClosed = true;
    if (!_rxController.isClosed) _rxController.close();
    _session._streams.remove(streamId);
  }
}

class _SentOneRttPacket {
  final int pn;
  final Uint8List plainFrames;
  int sentAtMs;
  int retries = 0;

  _SentOneRttPacket({
    required this.pn,
    required this.plainFrames,
    required this.sentAtMs,
  });
}

class _QuicV1Session {
  static final Uint8List _quicV1InitialSalt = Uint8List.fromList([
    0x38, 0x76, 0x2c, 0xf7, 0xf5, 0x59, 0x34, 0xb3, 0x4d, 0x17,
    0x9a, 0xe6, 0xa4, 0xc8, 0x0c, 0xad, 0xcc, 0xbb, 0x7f, 0x0a,
  ]);

  final ModernProxyNodeConfig config;
  final List<String> alpnProtocols;
  final Random _rng = Random.secure();

  RawDatagramSocket? _udp;
  late InternetAddress _remoteAddr;
  late int _remotePort;

  late Uint8List _localScid;
  late Uint8List _peerDcid;
  Uint8List _retryToken = Uint8List(0);
  bool _peerScidLocked = false;
  bool _handledRetry = false;

  late _Tls13ClientMachine _tls;
  late _QuicTrafficKeys _clientInitialKeys;
  late _QuicTrafficKeys _serverInitialKeys;
  _QuicTrafficKeys? _clientHandshakeKeys;
  _QuicTrafficKeys? _serverHandshakeKeys;
  _QuicTrafficKeys? _clientAppKeys;
  _QuicTrafficKeys? _serverAppKeys;

  final _CryptoReassembler _initialCryptoRx = _CryptoReassembler();
  final _CryptoReassembler _handshakeCryptoRx = _CryptoReassembler();

  int _initialPn = 0;
  int _handshakePn = 0;
  int _appPn = 0;

  int _largestInitialPeerPn = -1;
  int _largestHandshakePeerPn = -1;
  int _largestAppPeerPn = -1;
  bool _appAckDirty = false;

  int _nextClientBidiStreamId = 0;
  int _nextClientUniStreamId = 2;
  int _connRecvBytes = 0;
  int _connMaxDataWindow = 16 * 1024 * 1024;

  final Map<int, _QuicStreamHandle> _streams = {};
  final Map<int, _SentOneRttPacket> _inFlightAppPackets = {};
  Uint8List? _lastClientHelloCrypto;
  Uint8List? _lastClientFinishedCrypto;

  final Completer<void> _handshakeCompleter = Completer<void>();
  Timer? _retransmitTimer;
  int lastActivityMs = DateTime.now().millisecondsSinceEpoch;
  int handshakeRttMs = 0;
  bool isClosed = false;

  // Authenticated Hysteria2 / TUIC session state
  bool hy2Authenticated = false;
  bool tuicAuthenticated = false;
  Future<bool>? _authFuture;

  _QuicV1Session({
    required this.config,
    required this.alpnProtocols,
  });

  bool get isHealthy =>
      !isClosed &&
      _tls.handshakeComplete &&
      (DateTime.now().millisecondsSinceEpoch - lastActivityMs) < 28000;

  void _deriveInitialKeys(Uint8List dcid) {
    final initialSecret = ModernProxyCrypto.hkdfExtract(_quicV1InitialSalt, dcid);
    final cliSec = ModernProxyCrypto.tls13HkdfExpandLabel(
      initialSecret,
      'client in',
      const [],
      32,
    );
    final srvSec = ModernProxyCrypto.tls13HkdfExpandLabel(
      initialSecret,
      'server in',
      const [],
      32,
    );
    _clientInitialKeys = _QuicTrafficKeys.fromSecret(cliSec, cipherSuite: 0x1301);
    _serverInitialKeys = _QuicTrafficKeys.fromSecret(srvSec, cipherSuite: 0x1301);
  }

  Future<void> connect({required Duration timeout}) async {
    final sw = Stopwatch()..start();
    final parsedIp = InternetAddress.tryParse(config.connectHost);
    if (parsedIp != null) {
      _remoteAddr = parsedIp;
    } else {
      final addrs =
          await InternetAddress.lookup(config.connectHost).timeout(timeout);
      if (addrs.isEmpty) {
        throw SocketException('Unable to resolve ${config.connectHost}');
      }
      _remoteAddr = addrs.firstWhere(
        (a) => a.type == InternetAddressType.IPv4,
        orElse: () => addrs.first,
      );
    }
    _remotePort = config.resolveDialPort(_rng);

    _udp = await RawDatagramSocket.bind(
      _remoteAddr.type == InternetAddressType.IPv6
          ? InternetAddress.anyIPv6
          : InternetAddress.anyIPv4,
      0,
    );

    _localScid = ModernProxyCrypto.randomBytes(8);
    _peerDcid = ModernProxyCrypto.randomBytes(8);
    _deriveInitialKeys(_peerDcid);

    _tls = _Tls13ClientMachine(
      sni: config.effectiveSni,
      alpnProtocols: alpnProtocols,
      isQuic: true,
      quicLocalScid: _localScid,
    );
    _lastClientHelloCrypto = _tls.buildClientHelloHandshake();

    _udp!.listen(
      (event) {
        if (event == RawSocketEvent.read) {
          Datagram? dg;
          while ((dg = _udp?.receive()) != null) {
            _onUdpDatagram(dg!.data);
          }
        }
      },
      onError: (Object e) {
        if (!_handshakeCompleter.isCompleted) {
          _handshakeCompleter.completeError(e);
        }
        close();
      },
      onDone: () {
        if (!_handshakeCompleter.isCompleted) {
          _handshakeCompleter.completeError(
            const SocketException('UDP socket closed'),
          );
        }
        close();
      },
    );

    _sendClientInitialPacket();
    _retransmitTimer = Timer.periodic(
      const Duration(milliseconds: 240),
      (_) => _onRetransmitTick(),
    );

    await _handshakeCompleter.future.timeout(
      timeout,
      onTimeout: () {
        close();
        throw TimeoutException('QUIC v1 handshake timed out');
      },
    );
    sw.stop();
    handshakeRttMs = sw.elapsedMilliseconds.clamp(1, 9999);
  }

  // ---------------------------------------------------------------------------
  // Salamander UDP Obfuscation (BLAKE2b-256(password || 8B_salt) XOR)
  // ---------------------------------------------------------------------------

  bool get _useSalamander =>
      config.obfs.toLowerCase().contains('salamander') &&
      config.obfsPassword.isNotEmpty;

  Uint8List _salamanderWrap(Uint8List plainUdp) {
    if (!_useSalamander) return plainUdp;
    final salt = ModernProxyCrypto.randomBytes(8);
    final psk = utf8.encode(config.obfsPassword);
    final mask = ModernProxyCrypto.blake2b256(
      Uint8List.fromList([...psk, ...salt]),
    );
    final out = Uint8List(8 + plainUdp.length);
    out.setRange(0, 8, salt);
    for (var i = 0; i < plainUdp.length; i++) {
      out[8 + i] = plainUdp[i] ^ mask[i & 31];
    }
    return out;
  }

  Uint8List? _salamanderUnwrap(Uint8List rawUdp) {
    if (!_useSalamander) return rawUdp;
    if (rawUdp.length <= 8) return null;
    final salt = rawUdp.sublist(0, 8);
    final psk = utf8.encode(config.obfsPassword);
    final mask = ModernProxyCrypto.blake2b256(
      Uint8List.fromList([...psk, ...salt]),
    );
    final out = Uint8List(rawUdp.length - 8);
    for (var i = 0; i < out.length; i++) {
      out[i] = rawUdp[8 + i] ^ mask[i & 31];
    }
    return out;
  }

  void _sendUdp(Uint8List quicDatagram) {
    if (isClosed || _udp == null) return;
    lastActivityMs = DateTime.now().millisecondsSinceEpoch;
    final wire = _salamanderWrap(quicDatagram);
    try {
      _udp!.send(wire, _remoteAddr, _remotePort);
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // QUIC Packet Framing & Protection
  // ---------------------------------------------------------------------------

  Uint8List _buildCryptoFrame(int offset, Uint8List data) {
    final b = BytesBuilder(copy: false);
    b.addByte(0x06);
    b.add(_QuicVarInt.encode(offset));
    b.add(_QuicVarInt.encode(data.length));
    b.add(data);
    return b.takeBytes();
  }

  Uint8List _buildAckFrame(int largestAcked) {
    final b = BytesBuilder(copy: false);
    b.addByte(0x02); // ACK
    b.add(_QuicVarInt.encode(largestAcked));
    b.add(_QuicVarInt.encode(0)); // ACK Delay = 0
    b.add(_QuicVarInt.encode(0)); // ACK Range Count = 0
    b.add(_QuicVarInt.encode(0)); // First ACK Range = 0
    return b.takeBytes();
  }

  Uint8List _protectLongHeaderPacket({
    required int longType, // 0 = Initial, 2 = Handshake
    required int pn,
    required _QuicTrafficKeys keys,
    required Uint8List plainPayload,
    Uint8List? token,
  }) {
    final pnBytes = Uint8List(2)
      ..[0] = (pn >> 8) & 0xff
      ..[1] = pn & 0xff;
    final firstByte = 0xc0 | ((longType & 0x03) << 4) | 0x01; // 2-byte PN
    final hdr = BytesBuilder(copy: false)
      ..addByte(firstByte)
      ..add(const [0x00, 0x00, 0x00, 0x01]) // Version 1
      ..addByte(_peerDcid.length)
      ..add(_peerDcid)
      ..addByte(_localScid.length)
      ..add(_localScid);

    if (longType == 0) {
      final tok = token ?? Uint8List(0);
      hdr.add(_QuicVarInt.encode(tok.length));
      hdr.add(tok);
    }

    // Ensure ciphertext (plainPayload.length + 16) + 2 >= 20 bytes for HP sample!
    var paddedPlain = plainPayload;
    if (paddedPlain.length < 4) {
      final p = Uint8List(4);
      p.setRange(0, paddedPlain.length, paddedPlain);
      paddedPlain = p;
    }

    final lengthVal = pnBytes.length + paddedPlain.length + 16;
    hdr.add(_QuicVarInt.encode(lengthVal));
    final pnOffset = hdr.length;
    hdr.add(pnBytes);

    final headerPlain = hdr.takeBytes();
    final sealedPayload = keys.seal(pn, headerPlain, paddedPlain);

    final pkt = Uint8List(headerPlain.length + sealedPayload.length);
    pkt.setRange(0, headerPlain.length, headerPlain);
    pkt.setRange(headerPlain.length, pkt.length, sealedPayload);

    final sampleOffset = pnOffset + 4;
    final sample = pkt.sublist(sampleOffset, sampleOffset + 16);
    final mask = keys.computeHpMask(sample);
    pkt[0] ^= (mask[0] & 0x0f);
    pkt[pnOffset] ^= mask[1];
    pkt[pnOffset + 1] ^= mask[2];
    return pkt;
  }

  Uint8List _protectShortHeaderPacket({
    required int pn,
    required _QuicTrafficKeys keys,
    required Uint8List plainPayload,
  }) {
    final pnBytes = Uint8List(4);
    ByteData.sublistView(pnBytes).setUint32(0, pn, Endian.big);
    const firstByte = 0x43; // Fixed bit (0x40) | 4-byte PN (0x03)
    final hdr = Uint8List(1 + _peerDcid.length + 4);
    hdr[0] = firstByte;
    hdr.setRange(1, 1 + _peerDcid.length, _peerDcid);
    final pnOffset = 1 + _peerDcid.length;
    hdr.setRange(pnOffset, pnOffset + 4, pnBytes);

    var paddedPlain = plainPayload;
    if (paddedPlain.length < 4) {
      final p = Uint8List(4);
      p.setRange(0, paddedPlain.length, paddedPlain);
      paddedPlain = p;
    }

    final sealed = keys.seal(pn, hdr, paddedPlain);
    final pkt = Uint8List(hdr.length + sealed.length);
    pkt.setRange(0, hdr.length, hdr);
    pkt.setRange(hdr.length, pkt.length, sealed);

    final sampleOffset = pnOffset + 4;
    final sample = pkt.sublist(sampleOffset, sampleOffset + 16);
    final mask = keys.computeHpMask(sample);
    pkt[0] ^= (mask[0] & 0x1f);
    for (var i = 0; i < 4; i++) {
      pkt[pnOffset + i] ^= mask[1 + i];
    }
    return pkt;
  }

  void _sendClientInitialPacket() {
    if (_lastClientHelloCrypto == null || isClosed) return;
    final frames = BytesBuilder(copy: false);
    if (_largestInitialPeerPn >= 0) {
      frames.add(_buildAckFrame(_largestInitialPeerPn));
    }
    frames.add(_buildCryptoFrame(0, _lastClientHelloCrypto!));
    final body = frames.takeBytes();
    // Pad Initial UDP datagram to >= 1200 bytes (RFC 9000 §14.1)
    final minPayload = max(body.length, 1150);
    final padded = Uint8List(minPayload);
    padded.setRange(0, body.length, body);

    final pkt = _protectLongHeaderPacket(
      longType: 0,
      pn: _initialPn++,
      keys: _clientInitialKeys,
      plainPayload: padded,
      token: _retryToken,
    );
    _sendUdp(pkt);
  }

  void _sendInitialAckOnly() {
    if (_largestInitialPeerPn < 0 || isClosed) return;
    final ack = _buildAckFrame(_largestInitialPeerPn);
    final pkt = _protectLongHeaderPacket(
      longType: 0,
      pn: _initialPn++,
      keys: _clientInitialKeys,
      plainPayload: ack,
      token: _retryToken,
    );
    _sendUdp(pkt);
  }

  void _sendClientHandshakePacket({required bool includeFinished}) {
    if (_clientHandshakeKeys == null || isClosed) return;
    final frames = BytesBuilder(copy: false);
    if (_largestHandshakePeerPn >= 0) {
      frames.add(_buildAckFrame(_largestHandshakePeerPn));
    }
    if (includeFinished && _lastClientFinishedCrypto != null) {
      frames.add(_buildCryptoFrame(0, _lastClientFinishedCrypto!));
    }
    final plain = frames.takeBytes();
    if (plain.isEmpty) return;
    final pkt = _protectLongHeaderPacket(
      longType: 2,
      pn: _handshakePn++,
      keys: _clientHandshakeKeys!,
      plainPayload: plain,
    );
    _sendUdp(pkt);
  }

  void _sendAppFrames(Uint8List frames, {bool trackRetransmit = true}) {
    if (_clientAppKeys == null || isClosed) return;
    final b = BytesBuilder(copy: false);
    if (_appAckDirty && _largestAppPeerPn >= 0) {
      b.add(_buildAckFrame(_largestAppPeerPn));
      _appAckDirty = false;
    }
    b.add(frames);
    final fullFrames = b.takeBytes();
    final pn = _appPn++;
    if (trackRetransmit) {
      _inFlightAppPackets[pn] = _SentOneRttPacket(
        pn: pn,
        plainFrames: frames,
        sentAtMs: DateTime.now().millisecondsSinceEpoch,
      );
    }
    final pkt = _protectShortHeaderPacket(
      pn: pn,
      keys: _clientAppKeys!,
      plainPayload: fullFrames,
    );
    _sendUdp(pkt);
  }

  // ---------------------------------------------------------------------------
  // Incoming QUIC Datagram Demux & Decryption
  // ---------------------------------------------------------------------------

  void _onUdpDatagram(Uint8List rawData) {
    if (isClosed) return;
    final data = _salamanderUnwrap(rawData);
    if (data == null || data.isEmpty) return;
    lastActivityMs = DateTime.now().millisecondsSinceEpoch;

    var offset = 0;
    while (offset < data.length) {
      final first = data[offset];
      if ((first & 0x80) != 0) {
        // Long Header Packet
        if (offset + 6 > data.length) break;
        final bd = ByteData.sublistView(data, offset);
        final version = bd.getUint32(1, Endian.big);
        final dcidLen = data[offset + 5];
        if (offset + 6 + dcidLen + 1 > data.length) break;
        final scidOffset = offset + 6 + dcidLen;
        final scidLen = data[scidOffset];
        var pos = scidOffset + 1 + scidLen;
        if (pos > data.length) break;
        final srvScid = data.sublist(scidOffset + 1, pos);

        if (version == 0) {
          // Version Negotiation
          break;
        }

        final longType = (first >> 4) & 0x03;
        if (longType == 3) {
          // Retry Packet (RFC 9000 §17.2.5): remainder minus 16B Retry Integrity Tag is Retry Token!
          if (!_handledRetry && data.length - pos > 16) {
            _handledRetry = true;
            _retryToken = data.sublist(pos, data.length - 16);
            _peerDcid = srvScid;
            _peerScidLocked = true;
            _deriveInitialKeys(_peerDcid);
            _sendClientInitialPacket();
          }
          break;
        }

        if (longType == 0) {
          final tokLenDec = _QuicVarInt.decode(data, pos);
          if (tokLenDec == null) break;
          pos += tokLenDec.bytesRead + tokLenDec.value;
        }
        final pktLenDec = _QuicVarInt.decode(data, pos);
        if (pktLenDec == null) break;
        pos += pktLenDec.bytesRead;
        final pnOffset = pos;
        final pktEnd = pnOffset + pktLenDec.value;
        if (pktEnd > data.length || pnOffset + 20 > data.length) break;

        final keys = longType == 0 ? _serverInitialKeys : _serverHandshakeKeys;
        if (keys != null) {
          final pktCopy = data.sublist(offset, pktEnd);
          final relPnOff = pnOffset - offset;
          final sample = pktCopy.sublist(relPnOff + 4, relPnOff + 20);
          final mask = keys.computeHpMask(sample);
          pktCopy[0] ^= (mask[0] & 0x0f);
          final pnLen = (pktCopy[0] & 0x03) + 1;
          var pn = 0;
          for (var i = 0; i < pnLen; i++) {
            pktCopy[relPnOff + i] ^= mask[1 + i];
            pn = (pn << 8) | pktCopy[relPnOff + i];
          }
          final fullPn = _reconstructPn(
            pn,
            pnLen * 8,
            longType == 0 ? _largestInitialPeerPn : _largestHandshakePeerPn,
          );
          final hdrPlain = pktCopy.sublist(0, relPnOff + pnLen);
          final ct = pktCopy.sublist(relPnOff + pnLen);
          final plain = keys.open(fullPn, hdrPlain, ct);
          if (plain != null) {
            if (!_peerScidLocked && srvScid.isNotEmpty) {
              _peerDcid = srvScid;
              _peerScidLocked = true;
            }
            if (longType == 0) {
              if (fullPn > _largestInitialPeerPn) {
                _largestInitialPeerPn = fullPn;
              }
              _processDecryptedFrames(plain, space: 0);
            } else if (longType == 2) {
              if (fullPn > _largestHandshakePeerPn) {
                _largestHandshakePeerPn = fullPn;
              }
              _processDecryptedFrames(plain, space: 1);
            }
          }
        }
        offset = pktEnd;
      } else {
        // 1-RTT Short Header Packet (consumes remainder of UDP datagram)
        final keys = _serverAppKeys;
        if (keys == null) break;
        final relPnOff = 1 + _localScid.length;
        if (offset + relPnOff + 20 > data.length) break;
        final pktCopy = data.sublist(offset);
        final sample = pktCopy.sublist(relPnOff + 4, relPnOff + 20);
        final mask = keys.computeHpMask(sample);
        pktCopy[0] ^= (mask[0] & 0x1f);
        final pnLen = (pktCopy[0] & 0x03) + 1;
        var pn = 0;
        for (var i = 0; i < pnLen; i++) {
          pktCopy[relPnOff + i] ^= mask[1 + i];
          pn = (pn << 8) | pktCopy[relPnOff + i];
        }
        final fullPn = _reconstructPn(pn, pnLen * 8, _largestAppPeerPn);
        final hdrPlain = pktCopy.sublist(0, relPnOff + pnLen);
        final ct = pktCopy.sublist(relPnOff + pnLen);
        final plain = keys.open(fullPn, hdrPlain, ct);
        if (plain != null) {
          if (fullPn > _largestAppPeerPn) {
            _largestAppPeerPn = fullPn;
          }
          _processDecryptedFrames(plain, space: 2);
          if (_appAckDirty) {
            final ack = _buildAckFrame(_largestAppPeerPn);
            _appAckDirty = false;
            final ackPkt = _protectShortHeaderPacket(
              pn: _appPn++,
              keys: _clientAppKeys!,
              plainPayload: ack,
            );
            _sendUdp(ackPkt);
          }
        }
        break;
      }
    }
  }

  static int _reconstructPn(int truncatedPn, int pnNbits, int largestPn) {
    if (largestPn < 0) return truncatedPn;
    final expectedPn = largestPn + 1;
    final pnWin = 1 << pnNbits;
    final pnHwin = pnWin >> 1;
    final pnMask = pnWin - 1;
    final candidatePn = (expectedPn & ~pnMask) | truncatedPn;
    if (candidatePn <= expectedPn - pnHwin && candidatePn < (1 << 52)) {
      return candidatePn + pnWin;
    }
    if (candidatePn > expectedPn + pnHwin && candidatePn >= pnWin) {
      return candidatePn - pnWin;
    }
    return candidatePn;
  }

  void _processDecryptedFrames(Uint8List buf, {required int space}) {
    var pos = 0;
    bool ackEliciting = false;
    while (pos < buf.length) {
      final frameTypeDec = _QuicVarInt.decode(buf, pos);
      if (frameTypeDec == null) break;
      final ft = frameTypeDec.value;
      pos += frameTypeDec.bytesRead;

      if (ft == 0x00) {
        // PADDING
        continue;
      } else if (ft == 0x01) {
        // PING
        ackEliciting = true;
      } else if (ft == 0x02 || ft == 0x03) {
        // ACK
        final largestDec = _QuicVarInt.decode(buf, pos);
        if (largestDec == null) break;
        pos += largestDec.bytesRead;
        final delayDec = _QuicVarInt.decode(buf, pos);
        if (delayDec == null) break;
        pos += delayDec.bytesRead;
        final rangeCountDec = _QuicVarInt.decode(buf, pos);
        if (rangeCountDec == null) break;
        pos += rangeCountDec.bytesRead;
        final firstRangeDec = _QuicVarInt.decode(buf, pos);
        if (firstRangeDec == null) break;
        pos += firstRangeDec.bytesRead;

        if (space == 2) {
          final minAcked = largestDec.value - firstRangeDec.value;
          _inFlightAppPackets.removeWhere(
            (pn, _) => pn >= minAcked && pn <= largestDec.value,
          );
        }

        for (var i = 0; i < rangeCountDec.value; i++) {
          final gap = _QuicVarInt.decode(buf, pos);
          if (gap == null) break;
          pos += gap.bytesRead;
          final ackRange = _QuicVarInt.decode(buf, pos);
          if (ackRange == null) break;
          pos += ackRange.bytesRead;
        }
        if (ft == 0x03) {
          for (var i = 0; i < 3; i++) {
            final ecn = _QuicVarInt.decode(buf, pos);
            if (ecn == null) break;
            pos += ecn.bytesRead;
          }
        }
      } else if (ft == 0x04) {
        // RESET_STREAM
        ackEliciting = true;
        final sid = _QuicVarInt.decode(buf, pos);
        if (sid == null) break;
        pos += sid.bytesRead;
        final err = _QuicVarInt.decode(buf, pos);
        if (err == null) break;
        pos += err.bytesRead;
        final fsz = _QuicVarInt.decode(buf, pos);
        if (fsz == null) break;
        pos += fsz.bytesRead;
        _streams[sid.value]?.closeReset();
      } else if (ft == 0x05) {
        // STOP_SENDING
        ackEliciting = true;
        final sid = _QuicVarInt.decode(buf, pos);
        if (sid == null) break;
        pos += sid.bytesRead;
        final err = _QuicVarInt.decode(buf, pos);
        if (err == null) break;
        pos += err.bytesRead;
      } else if (ft == 0x06) {
        // CRYPTO
        ackEliciting = true;
        final offDec = _QuicVarInt.decode(buf, pos);
        if (offDec == null) break;
        pos += offDec.bytesRead;
        final lenDec = _QuicVarInt.decode(buf, pos);
        if (lenDec == null || pos + lenDec.bytesRead + lenDec.value > buf.length) {
          break;
        }
        pos += lenDec.bytesRead;
        final cryptoChunk = buf.sublist(pos, pos + lenDec.value);
        pos += lenDec.value;

        if (space == 0) {
          final ordered = _initialCryptoRx.push(offDec.value, cryptoChunk);
          if (ordered.isNotEmpty) {
            _tls.feedHandshakeBytes(ordered);
            if (_tls.serverHelloDone && _serverHandshakeKeys == null) {
              _clientHandshakeKeys = _QuicTrafficKeys.fromSecret(
                _tls.clientHandshakeSecret!,
                cipherSuite: _tls.negotiatedCipherSuite,
              );
              _serverHandshakeKeys = _QuicTrafficKeys.fromSecret(
                _tls.serverHandshakeSecret!,
                cipherSuite: _tls.negotiatedCipherSuite,
              );
            }
          }
        } else if (space == 1) {
          final ordered = _handshakeCryptoRx.push(offDec.value, cryptoChunk);
          if (ordered.isNotEmpty) {
            _tls.feedHandshakeBytes(ordered);
            if (_tls.handshakeComplete && _clientAppKeys == null) {
              _clientAppKeys = _QuicTrafficKeys.fromSecret(
                _tls.clientAppSecret!,
                cipherSuite: _tls.negotiatedCipherSuite,
              );
              _serverAppKeys = _QuicTrafficKeys.fromSecret(
                _tls.serverAppSecret!,
                cipherSuite: _tls.negotiatedCipherSuite,
              );
              _lastClientFinishedCrypto = _tls.clientFinishedMessage;
              _sendInitialAckOnly();
              _sendClientHandshakePacket(includeFinished: true);
              if (!_handshakeCompleter.isCompleted) {
                _handshakeCompleter.complete();
              }
            }
          }
        }
      } else if (ft == 0x07) {
        // NEW_TOKEN
        ackEliciting = true;
        final lenDec = _QuicVarInt.decode(buf, pos);
        if (lenDec == null) break;
        pos += lenDec.bytesRead + lenDec.value;
      } else if (ft >= 0x08 && ft <= 0x0f) {
        // STREAM frame
        ackEliciting = true;
        final hasOff = (ft & 0x04) != 0;
        final hasLen = (ft & 0x02) != 0;
        final isFin = (ft & 0x01) != 0;
        final sidDec = _QuicVarInt.decode(buf, pos);
        if (sidDec == null) break;
        pos += sidDec.bytesRead;
        var sOffset = 0;
        if (hasOff) {
          final offDec = _QuicVarInt.decode(buf, pos);
          if (offDec == null) break;
          sOffset = offDec.value;
          pos += offDec.bytesRead;
        }
        int sLen;
        if (hasLen) {
          final lenDec = _QuicVarInt.decode(buf, pos);
          if (lenDec == null) break;
          sLen = lenDec.value;
          pos += lenDec.bytesRead;
        } else {
          sLen = buf.length - pos;
        }
        if (pos + sLen > buf.length) break;
        final sData = buf.sublist(pos, pos + sLen);
        pos += sLen;

        _connRecvBytes += sData.length;
        if (_connRecvBytes > _connMaxDataWindow - 8 * 1024 * 1024) {
          _connMaxDataWindow += 16 * 1024 * 1024;
          _sendMaxData(_connMaxDataWindow);
        }
        _streams[sidDec.value]?.onStreamFrame(sOffset, sData, isFin);
      } else if (ft == 0x10 || ft == 0x12 || ft == 0x13 || ft == 0x14 || ft == 0x19) {
        // MAX_DATA, MAX_STREAMS, DATA_BLOCKED, RETIRE_CONNECTION_ID (1 varint)
        ackEliciting = true;
        final v = _QuicVarInt.decode(buf, pos);
        if (v == null) break;
        pos += v.bytesRead;
      } else if (ft == 0x11 || ft == 0x15 || ft == 0x16 || ft == 0x17) {
        // MAX_STREAM_DATA, STREAM_DATA_BLOCKED, STREAMS_BLOCKED (2 varints)
        ackEliciting = true;
        final v1 = _QuicVarInt.decode(buf, pos);
        if (v1 == null) break;
        pos += v1.bytesRead;
        final v2 = _QuicVarInt.decode(buf, pos);
        if (v2 == null) break;
        pos += v2.bytesRead;
      } else if (ft == 0x18) {
        // NEW_CONNECTION_ID
        ackEliciting = true;
        final seq = _QuicVarInt.decode(buf, pos);
        if (seq == null) break;
        pos += seq.bytesRead;
        final rpt = _QuicVarInt.decode(buf, pos);
        if (rpt == null || pos + rpt.bytesRead >= buf.length) break;
        pos += rpt.bytesRead;
        final cidLen = buf[pos];
        pos += 1 + cidLen + 16; // CID + 16B stateless reset token
      } else if (ft == 0x1a) {
        // PATH_CHALLENGE (8 bytes) -> echo PATH_RESPONSE (0x1b)
        ackEliciting = true;
        if (pos + 8 > buf.length) break;
        final chall = buf.sublist(pos, pos + 8);
        pos += 8;
        if (space == 2) {
          _sendAppFrames(
            Uint8List.fromList([0x1b, ...chall]),
            trackRetransmit: false,
          );
        }
      } else if (ft == 0x1b) {
        // PATH_RESPONSE
        ackEliciting = true;
        pos += 8;
      } else if (ft == 0x1c || ft == 0x1d) {
        // CONNECTION_CLOSE
        close();
        break;
      } else if (ft == 0x1e) {
        // HANDSHAKE_DONE
        ackEliciting = true;
      } else {
        // Unknown / extension frame (e.g. DATAGRAM 0x30/0x31)
        break;
      }
    }

    if (ackEliciting) {
      if (space == 0) {
        _sendInitialAckOnly();
      } else if (space == 1 && !_tls.handshakeComplete) {
        _sendClientHandshakePacket(includeFinished: false);
      } else if (space == 2) {
        _appAckDirty = true;
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Stream Operations, Flow Control & Retransmission
  // ---------------------------------------------------------------------------

  _QuicStreamHandle openBidiStream() {
    final id = _nextClientBidiStreamId;
    _nextClientBidiStreamId += 4;
    final h = _QuicStreamHandle(id, this);
    _streams[id] = h;
    return h;
  }

  _QuicStreamHandle openUniStream() {
    final id = _nextClientUniStreamId;
    _nextClientUniStreamId += 4;
    final h = _QuicStreamHandle(id, this);
    _streams[id] = h;
    return h;
  }

  void _enqueueStreamWrite(
    int streamId,
    int startOffset,
    Uint8List data, {
    bool fin = false,
  }) {
    if (isClosed) return;
    const maxChunk = 1160;
    if (data.isEmpty) {
      final fb = BytesBuilder(copy: false)
        ..addByte(0x0e | (fin ? 0x01 : 0x00))
        ..add(_QuicVarInt.encode(streamId))
        ..add(_QuicVarInt.encode(startOffset))
        ..add(_QuicVarInt.encode(0));
      _sendAppFrames(fb.takeBytes());
      return;
    }
    for (var off = 0; off < data.length; off += maxChunk) {
      final end = min(off + maxChunk, data.length);
      final isLast = end == data.length;
      final slice = data.sublist(off, end);
      final frameType = 0x0e | ((fin && isLast) ? 0x01 : 0x00);
      final fb = BytesBuilder(copy: false)
        ..addByte(frameType)
        ..add(_QuicVarInt.encode(streamId))
        ..add(_QuicVarInt.encode(startOffset + off))
        ..add(_QuicVarInt.encode(slice.length))
        ..add(slice);
      _sendAppFrames(fb.takeBytes());
    }
  }

  void _sendMaxData(int maxData) {
    final fb = BytesBuilder(copy: false)
      ..addByte(0x10)
      ..add(_QuicVarInt.encode(maxData));
    _sendAppFrames(fb.takeBytes(), trackRetransmit: false);
  }

  void _sendMaxStreamData(int streamId, int maxStreamData) {
    final fb = BytesBuilder(copy: false)
      ..addByte(0x11)
      ..add(_QuicVarInt.encode(streamId))
      ..add(_QuicVarInt.encode(maxStreamData));
    _sendAppFrames(fb.takeBytes(), trackRetransmit: false);
  }

  void _sendResetStream(int streamId, int finalSize) {
    if (_clientAppKeys == null || isClosed) return;
    final fb = BytesBuilder(copy: false)
      ..addByte(0x04)
      ..add(_QuicVarInt.encode(streamId))
      ..add(_QuicVarInt.encode(0))
      ..add(_QuicVarInt.encode(finalSize));
    _sendAppFrames(fb.takeBytes(), trackRetransmit: false);
  }

  void _onRetransmitTick() {
    if (isClosed) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!_tls.handshakeComplete) {
      if (!_tls.serverHelloDone) {
        _sendClientInitialPacket();
      } else {
        _sendClientHandshakePacket(includeFinished: false);
      }
      return;
    }

    final toResend = <_SentOneRttPacket>[];
    final toDrop = <int>[];
    for (final p in _inFlightAppPackets.values) {
      if (nowMs - p.sentAtMs >= 320) {
        if (p.retries >= 4) {
          toDrop.add(p.pn);
        } else {
          p.retries++;
          p.sentAtMs = nowMs;
          toResend.add(p);
        }
      }
    }
    for (final pn in toDrop) {
      _inFlightAppPackets.remove(pn);
    }
    for (final p in toResend.take(6)) {
      final pkt = _protectShortHeaderPacket(
        pn: _appPn++,
        keys: _clientAppKeys!,
        plainPayload: p.plainFrames,
      );
      _sendUdp(pkt);
    }
  }

  // ---------------------------------------------------------------------------
  // Hysteria 2 HTTP/3 Authentication (`POST https://hysteria/auth` -> `233`)
  // ---------------------------------------------------------------------------

  Future<bool> authenticateHysteria2(Duration timeout) {
    if (hy2Authenticated) return Future.value(true);
    return _authFuture ??= _doAuthenticateHysteria2(timeout).whenComplete(() {
      _authFuture = null;
    });
  }

  Future<bool> _doAuthenticateHysteria2(Duration timeout) async {
    // 1. Open HTTP/3 Unidirectional Control Stream (stream 2): type 0x00 + empty SETTINGS [0x04, 0x00]
    final ctrlUni = openUniStream();
    ctrlUni.write(const [0x00, 0x04, 0x00], fin: false);

    // 2. Build QPACK Static/Literal Request Headers for `POST https://hysteria/auth`
    final qpack = BytesBuilder(copy: false)
      ..add(const [0x00, 0x00]) // Required Insert Count = 0, Delta Base = 0
      ..addByte(0xc0 | 20) // QPACK static #20 -> :method: POST
      ..addByte(0xc0 | 23); // QPACK static #23 -> :scheme: https

    void addQpackLiteralHeader(String name, String value) {
      final nb = utf8.encode(name.toLowerCase());
      final vb = utf8.encode(value);
      // Literal Field Line With Literal Name: 0010_0xxx (3-bit prefix for name length, H=0)
      if (nb.length < 7) {
        qpack.addByte(0x20 | nb.length);
      } else {
        qpack.addByte(0x27);
        var rem = nb.length - 7;
        while (rem >= 128) {
          qpack.addByte((rem & 0x7f) | 0x80);
          rem >>= 7;
        }
        qpack.addByte(rem);
      }
      qpack.add(nb);
      // Value length (7-bit prefix, H=0)
      if (vb.length < 127) {
        qpack.addByte(vb.length);
      } else {
        qpack.addByte(0x7f);
        var rem = vb.length - 127;
        while (rem >= 128) {
          qpack.addByte((rem & 0x7f) | 0x80);
          rem >>= 7;
        }
        qpack.addByte(rem);
      }
      qpack.add(vb);
    }

    addQpackLiteralHeader(':authority', 'hysteria');
    addQpackLiteralHeader(':path', '/auth');
    addQpackLiteralHeader('hysteria-auth', config.password);
    addQpackLiteralHeader('hysteria-cc-rx', '0');
    addQpackLiteralHeader(
      'hysteria-padding',
      base64Url.encode(ModernProxyCrypto.randomBytes(24)).replaceAll('=', ''),
    );

    final qpackBlock = qpack.takeBytes();
    final h3HeadersFrame = BytesBuilder(copy: false)
      ..add(_QuicVarInt.encode(0x01)) // HTTP/3 HEADERS frame
      ..add(_QuicVarInt.encode(qpackBlock.length))
      ..add(qpackBlock);

    final authStream = openBidiStream();
    authStream.write(h3HeadersFrame.takeBytes(), fin: true);

    final rxBuf = <int>[];
    final completer = Completer<bool>();
    late final StreamSubscription<Uint8List> sub;
    sub = authStream.stream.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        final status = _tryParseH3ResponseStatus(Uint8List.fromList(rxBuf));
        if (status != null && !completer.isCompleted) {
          completer.complete(status == 233);
        }
      },
      onError: (_) {
        if (!completer.isCompleted) completer.complete(false);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(false);
      },
    );

    final ok = await completer.future.timeout(timeout, onTimeout: () => false);
    await sub.cancel();
    hy2Authenticated = ok;
    if (!ok) close();
    return ok;
  }

  static int? _tryParseH3ResponseStatus(Uint8List data) {
    var pos = 0;
    while (pos < data.length) {
      final fType = _QuicVarInt.decode(data, pos);
      if (fType == null) return null;
      pos += fType.bytesRead;
      final fLen = _QuicVarInt.decode(data, pos);
      if (fLen == null || pos + fLen.bytesRead + fLen.value > data.length) {
        return null;
      }
      pos += fLen.bytesRead;
      if (fType.value == 0x01) {
        final block = data.sublist(pos, pos + fLen.value);
        return _decodeQpackStatusCode(block);
      }
      pos += fLen.value;
    }
    return null;
  }

  static int? _decodeQpackStatusCode(Uint8List block) {
    if (block.length < 3) return null;
    var pos = 0;

    ({int value, int nextPos})? readPrefixedInt(int start, int prefixBits) {
      if (start >= block.length) return null;
      final maxPrefix = (1 << prefixBits) - 1;
      var val = block[start] & maxPrefix;
      var p = start + 1;
      if (val < maxPrefix) return (value: val, nextPos: p);
      var m = 0;
      while (p < block.length) {
        final b = block[p++];
        val += (b & 0x7f) << m;
        if ((b & 0x80) == 0) return (value: val, nextPos: p);
        m += 7;
      }
      return null;
    }

    ({String text, int nextPos})? readQpackStr(int start, int lenPrefixBits) {
      if (start >= block.length) return null;
      final isHuffman = (block[start] & (1 << lenPrefixBits)) != 0;
      final lenRes = readPrefixedInt(start, lenPrefixBits);
      if (lenRes == null || lenRes.nextPos + lenRes.value > block.length) {
        return null;
      }
      final raw = block.sublist(lenRes.nextPos, lenRes.nextPos + lenRes.value);
      final decoded = isHuffman
          ? _HpackHuffmanDecoder.decode(raw)
          : latin1.decode(raw, allowInvalid: true);
      return (text: decoded, nextPos: lenRes.nextPos + lenRes.value);
    }

    // Skip Required Insert Count & Delta Base
    final ric = readPrefixedInt(pos, 8);
    if (ric == null) return null;
    final db = readPrefixedInt(ric.nextPos, 7);
    if (db == null) return null;
    pos = db.nextPos;

    const qpackStaticStatusMap = <int, int>{
      24: 103,
      25: 200,
      26: 304,
      27: 404,
      28: 503,
      63: 100,
      64: 204,
      65: 206,
      66: 302,
      67: 400,
      68: 403,
      69: 421,
      70: 425,
      71: 500,
    };

    while (pos < block.length) {
      final b = block[pos];
      if ((b & 0x80) != 0) {
        // Indexed Field Line (1_T_xxxxxx)
        final isStatic = (b & 0x40) != 0;
        final idxRes = readPrefixedInt(pos, 6);
        if (idxRes == null) break;
        pos = idxRes.nextPos;
        if (isStatic && qpackStaticStatusMap.containsKey(idxRes.value)) {
          return qpackStaticStatusMap[idxRes.value];
        }
      } else if ((b & 0x40) != 0) {
        // Literal Field Line With Name Reference (01_N_T_xxxx)
        final isStatic = (b & 0x10) != 0;
        final nameIdxRes = readPrefixedInt(pos, 4);
        if (nameIdxRes == null) break;
        final valRes = readQpackStr(nameIdxRes.nextPos, 7);
        if (valRes == null) break;
        pos = valRes.nextPos;
        if (isStatic && qpackStaticStatusMap.containsKey(nameIdxRes.value)) {
          return int.tryParse(valRes.text.trim());
        }
      } else if ((b & 0x20) != 0) {
        // Literal Field Line With Literal Name (001_N_H_xxx)
        final nameRes = readQpackStr(pos, 3);
        if (nameRes == null) break;
        final valRes = readQpackStr(nameRes.nextPos, 7);
        if (valRes == null) break;
        pos = valRes.nextPos;
        if (nameRes.text.toLowerCase() == ':status') {
          return int.tryParse(valRes.text.trim());
        }
      } else {
        break;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // TUIC v5 Authentication (`0x05 0x00 <UUID 16B> <TLS-Exporter Token 32B>`)
  // ---------------------------------------------------------------------------

  bool authenticateTuicV5(Uint8List uuidBytes, String uuidText, String password) {
    if (tuicAuthenticated) return true;
    final token = _tls.exportKeyingMaterial(
      uuidText,
      Uint8List.fromList(utf8.encode(password)),
      32,
    );
    final authUni = openUniStream();
    authUni.write([0x05, 0x00, ...uuidBytes, ...token], fin: true);
    tuicAuthenticated = true;
    return true;
  }

  void close() {
    if (isClosed) return;
    isClosed = true;
    _retransmitTimer?.cancel();
    _retransmitTimer = null;
    for (final s in _streams.values.toList()) {
      if (!s._rxController.isClosed) s._rxController.close();
    }
    _streams.clear();
    _inFlightAppPackets.clear();
    try {
      _udp?.close();
    } catch (_) {}
    _udp = null;
  }
}

/// Compact RFC 7541 / RFC 9204 Canonical Huffman Decoder for HTTP/2 & HTTP/3 QPACK strings.
class _HpackHuffmanDecoder {
  static const List<(int code, int bits)> _table = [
    (0x1ff8, 13), (0x7fffd8, 23), (0xfffffe2, 28), (0xfffffe3, 28), (0xfffffe4, 28), (0xfffffe5, 28), (0xfffffe6, 28), (0xfffffe7, 28),
    (0xfffffe8, 28), (0xffffea, 24), (0x3ffffffc, 30), (0xfffffe9, 28), (0xfffffea, 28), (0x3ffffffd, 30), (0xfffffeb, 28), (0xfffffec, 28),
    (0xfffffed, 28), (0xfffffee, 28), (0xfffffef, 28), (0xffffff0, 28), (0xffffff1, 28), (0xffffff2, 28), (0x3ffffffe, 30), (0xffffff3, 28),
    (0xffffff4, 28), (0xffffff5, 28), (0xffffff6, 28), (0xffffff7, 28), (0xffffff8, 28), (0xffffff9, 28), (0xffffffa, 28), (0xffffffb, 28),
    (0x14, 6), (0x3f8, 10), (0x3f9, 10), (0xffa, 12), (0x1ff9, 13), (0x15, 6), (0xf8, 8), (0x7fa, 11),
    (0x3fa, 10), (0x3fb, 10), (0xf9, 8), (0x7fb, 11), (0xfa, 8), (0x16, 6), (0x17, 6), (0x18, 6),
    (0x0, 5), (0x1, 5), (0x2, 5), (0x19, 6), (0x1a, 6), (0x1b, 6), (0x1c, 6), (0x1d, 6),
    (0x1e, 6), (0x1f, 6), (0x5c, 7), (0xfb, 8), (0x7ffc, 15), (0x20, 6), (0xffb, 12), (0x3fc, 10),
    (0x1ffa, 13), (0x21, 6), (0x5d, 7), (0x5e, 7), (0x5f, 7), (0x60, 7), (0x61, 7), (0x62, 7),
    (0x63, 7), (0x64, 7), (0x65, 7), (0x66, 7), (0x67, 7), (0x68, 7), (0x69, 7), (0x6a, 7),
    (0x6b, 7), (0x6c, 7), (0x6d, 7), (0x6e, 7), (0x6f, 7), (0x70, 7), (0x71, 7), (0x72, 7),
    (0xfc, 8), (0x73, 7), (0xfd, 8), (0x1ffb, 13), (0x7fff0, 19), (0x1ffc, 13), (0x3ffc, 14), (0x22, 6),
    (0x7ffd, 15), (0x3, 5), (0x23, 6), (0x4, 5), (0x24, 6), (0x5, 5), (0x25, 6), (0x26, 6),
    (0x27, 6), (0x6, 5), (0x74, 7), (0x75, 7), (0x28, 6), (0x29, 6), (0x2a, 6), (0x7, 5),
    (0x2b, 6), (0x76, 7), (0x2c, 6), (0x8, 5), (0x9, 5), (0x2d, 6), (0x77, 7), (0x78, 7),
    (0x79, 7), (0x7a, 7), (0x7b, 7), (0x7ffe, 15), (0x7fc, 11), (0x3ffd, 14), (0x1ffd, 13), (0xffffffc, 28),
    (0xfffe6, 20), (0x3fffd2, 22), (0xfffe7, 20), (0xfffe8, 20), (0x3fffd3, 22), (0x3fffd4, 22), (0x3fffd5, 22), (0x7fffd9, 23),
    (0x3fffd6, 22), (0x7fffda, 23), (0x7fffdb, 23), (0x7fffdc, 23), (0x7fffdd, 23), (0x7fffde, 23), (0xffffeb, 24), (0x7fffdf, 23),
    (0xffffec, 24), (0xffffed, 24), (0x3fffd7, 22), (0x7fffe0, 23), (0xffffee, 24), (0x7fffe1, 23), (0x7fffe2, 23), (0x7fffe3, 23),
    (0x7fffe4, 23), (0x1fffdc, 21), (0x3fffd8, 22), (0x7fffe5, 23), (0x3fffd9, 22), (0x7fffe6, 23), (0x7fffe7, 23), (0xffffef, 24),
    (0x3fffda, 22), (0x1fffdd, 21), (0xfffe9, 20), (0x3fffdb, 22), (0x3fffdc, 22), (0x7fffe8, 23), (0x7fffe9, 23), (0x1fffde, 21),
    (0x7fffea, 23), (0x3fffdd, 22), (0x3fffde, 22), (0xfffff0, 24), (0x1fffdf, 21), (0x3fffdf, 22), (0x7fffeb, 23), (0x7fffec, 23),
    (0x1fffe0, 21), (0x1fffe1, 21), (0x3fffe0, 22), (0x1fffe2, 21), (0x7fffed, 23), (0x3fffe1, 22), (0x7fffee, 23), (0x7fffef, 23),
    (0xfffea, 20), (0x3fffe2, 22), (0x3fffe3, 22), (0x3fffe4, 22), (0x7ffff0, 23), (0x3fffe5, 22), (0x3fffe6, 22), (0x7ffff1, 23),
    (0x3ffffe0, 26), (0x3ffffe1, 26), (0xfffeb, 20), (0x7fff1, 19), (0x3fffe7, 22), (0x7ffff2, 23), (0x3fffe8, 22), (0x1ffffec, 25),
    (0x3ffffe2, 26), (0x3ffffe3, 26), (0x3ffffe4, 26), (0x7ffffde, 27), (0x7ffffdf, 27), (0x3ffffe5, 26), (0xfffff1, 24), (0x1ffffed, 25),
    (0x7fff2, 19), (0x1fffe3, 21), (0x3ffffe6, 26), (0x7ffffe0, 27), (0x7ffffe1, 27), (0x3ffffe7, 26), (0x7ffffe2, 27), (0xfffff2, 24),
    (0x1fffe4, 21), (0x1fffe5, 21), (0x3ffffe8, 26), (0x3ffffe9, 26), (0xffffffd, 28), (0x7ffffe3, 27), (0x7ffffe4, 27), (0x7ffffe5, 27),
    (0xfffec, 20), (0xfffff3, 24), (0xfffed, 20), (0x1fffe6, 21), (0x3fffe9, 22), (0x1fffe7, 21), (0x1fffe8, 21), (0x7ffff3, 23),
    (0x3fffea, 22), (0x3fffeb, 22), (0x1ffffee, 25), (0x1ffffef, 25), (0xfffff4, 24), (0xfffff5, 24), (0x3ffffea, 26), (0x7ffff4, 23),
    (0x3ffffeb, 26), (0x7ffffe6, 27), (0x3ffffec, 26), (0x3ffffed, 26), (0x7ffffe7, 27), (0x7ffffe8, 27), (0x7ffffe9, 27), (0x7ffffea, 27),
    (0x7ffffeb, 27), (0xffffffe, 28), (0x7ffffec, 27), (0x7ffffed, 27), (0x7ffffee, 27), (0x7ffffef, 27), (0x7fffff0, 27), (0x3ffffee, 26),
  ];

  static final List<List<int>> _tree = _buildTree();

  static List<List<int>> _buildTree() {
    // Each node: [leftChildIdx, rightChildIdx, symbolOrMinus1]
    final nodes = <List<int>>[
      [-1, -1, -1],
    ];
    for (var sym = 0; sym < _table.length; sym++) {
      final (code, bits) = _table[sym];
      var cur = 0;
      for (var b = bits - 1; b >= 0; b--) {
        final bit = (code >> b) & 1;
        if (nodes[cur][bit] == -1) {
          nodes.add([-1, -1, -1]);
          nodes[cur][bit] = nodes.length - 1;
        }
        cur = nodes[cur][bit];
      }
      nodes[cur][2] = sym;
    }
    return nodes;
  }

  static String decode(Uint8List bytes) {
    final out = <int>[];
    var cur = 0;
    for (final byte in bytes) {
      for (var b = 7; b >= 0; b--) {
        final bit = (byte >> b) & 1;
        final next = _tree[cur][bit];
        if (next == -1) return latin1.decode(out, allowInvalid: true);
        cur = next;
        final sym = _tree[cur][2];
        if (sym >= 0) {
          out.add(sym);
          cur = 0;
        }
      }
    }
    return latin1.decode(out, allowInvalid: true);
  }
}

// =============================================================================
// Public Multi-Protocol Dispatcher:
// Hysteria2 (hy2), TUIC v5, VMess (AEAD & Legacy), VLESS (REALITY + Vision + gRPC),
// Shadowsocks-2022 + Stream + Obfs, and AnyTLS!
// =============================================================================

class ModernProxyProtocols {
  static final Map<String, _QuicV1Session> _quicPool = {};
  static final Map<String, Future<_QuicV1Session>> _quicPendingDials = {};

  static void clearPooledSessions() {
    for (final s in _quicPool.values.toList()) {
      s.close();
    }
    _quicPool.clear();
    _quicPendingDials.clear();
  }

  static Future<_QuicV1Session> _acquireQuicSession({
    required ModernProxyNodeConfig config,
    required List<String> alpn,
    required Duration timeout,
  }) async {
    final poolKey =
        '${config.id}|${config.connectHost}|${config.port}|${config.obfs}';
    final existing = _quicPool[poolKey];
    if (existing != null && existing.isHealthy) {
      return existing;
    }
    existing?.close();
    _quicPool.remove(poolKey);

    final inFlight = _quicPendingDials[poolKey];
    if (inFlight != null) {
      return inFlight;
    }

    final future = () async {
      final session = _QuicV1Session(config: config, alpnProtocols: alpn);
      await session.connect(timeout: timeout);
      _quicPool[poolKey] = session;
      return session;
    }();
    _quicPendingDials[poolKey] = future;
    try {
      return await future;
    } finally {
      _quicPendingDials.remove(poolKey);
    }
  }

  static Uint8List? parseUuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '').trim();
    if (hex.length != 32) return null;
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final v = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (v == null) return null;
      out[i] = v;
    }
    return out;
  }

  static Uint8List? decodeFlexibleBase64(String raw) {
    var clean = raw.trim().replaceAll('-', '+').replaceAll('_', '/');
    if (clean.isEmpty) return null;
    final mod = clean.length % 4;
    if (mod > 0) clean += '=' * (4 - mod);
    try {
      return base64Decode(clean);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 1. Hysteria 2 (`hy2` / `hysteria2`) over QUIC v1 + HTTP/3
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> connectHysteria2({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final alpnList = config.alpn.trim().isNotEmpty
        ? config.alpn
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : const ['h3'];

    final session = await _acquireQuicSession(
      config: config,
      alpn: alpnList,
      timeout: timeout,
    );
    final authed = await session.authenticateHysteria2(timeout);
    if (!authed) {
      session.close();
      return null;
    }

    final bidi = session.openBidiStream();
    final addrBytes = utf8.encode('$targetHost:$targetPort');
    final padLen = 8 + (addrBytes.length % 17);
    final padBytes = ModernProxyCrypto.randomBytes(padLen);

    final req = BytesBuilder(copy: false)
      ..add(_QuicVarInt.encode(0x401)) // Hysteria2 TCPRequest frame type
      ..add(_QuicVarInt.encode(addrBytes.length))
      ..add(addrBytes)
      ..add(_QuicVarInt.encode(padBytes.length))
      ..add(padBytes);
    if (initialPayload.isNotEmpty) {
      req.add(initialPayload);
    }
    bidi.write(req.takeBytes());

    final outController = StreamController<Uint8List>();
    final respCompleter = Completer<bool>();
    final rxHeaderBuf = <int>[];
    var headerParsed = false;

    bidi.stream.listen(
      (chunk) {
        if (headerParsed) {
          if (!outController.isClosed && chunk.isNotEmpty) {
            outController.add(chunk);
          }
          return;
        }
        rxHeaderBuf.addAll(chunk);
        final buf = Uint8List.fromList(rxHeaderBuf);
        if (buf.isEmpty) return;
        final status = buf[0];
        final msgLenDec = _QuicVarInt.decode(buf, 1);
        if (msgLenDec == null) return;
        final padOff = 1 + msgLenDec.bytesRead + msgLenDec.value;
        if (padOff > buf.length) return;
        final padLenDec = _QuicVarInt.decode(buf, padOff);
        if (padLenDec == null) return;
        final headerEnd = padOff + padLenDec.bytesRead + padLenDec.value;
        if (headerEnd > buf.length) return;

        headerParsed = true;
        final ok = status == 0x00;
        if (ok && buf.length > headerEnd && !outController.isClosed) {
          outController.add(buf.sublist(headerEnd));
        }
        rxHeaderBuf.clear();
        if (!respCompleter.isCompleted) {
          respCompleter.complete(ok);
        }
      },
      onError: (_) {
        if (!respCompleter.isCompleted) respCompleter.complete(false);
        if (!outController.isClosed) outController.close();
      },
      onDone: () {
        if (!respCompleter.isCompleted) respCompleter.complete(false);
        if (!outController.isClosed) outController.close();
      },
    );

    final ok =
        await respCompleter.future.timeout(timeout, onTimeout: () => false);
    if (!ok) {
      bidi.closeReset();
      if (!outController.isClosed) await outController.close();
      return null;
    }

    return ModernUpstreamTunnel(
      handshakeRttMs: session.handshakeRttMs,
      send: (d) {
        if (d.isEmpty) return;
        bidi.write(d);
      },
      stream: outController.stream,
      close: () {
        bidi.closeReset();
        if (!outController.isClosed) outController.close();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 2. TUIC v5 (`tuic`) over QUIC v1 + TLS 1.3 Exporter Auth
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> connectTuicV5({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final uuidStr = config.username.trim().isNotEmpty
        ? config.username.trim()
        : config.password.trim();
    final uuidBytes = parseUuidBytes(uuidStr);
    if (uuidBytes == null) return null;
    final tuicPass =
        config.username.trim().isNotEmpty ? config.password : '';

    final alpnList = config.alpn.trim().isNotEmpty
        ? config.alpn
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : const ['h3'];

    final session = await _acquireQuicSession(
      config: config,
      alpn: alpnList,
      timeout: timeout,
    );
    session.authenticateTuicV5(uuidBytes, uuidStr, tuicPass);

    final bidi = session.openBidiStream();
    final hostBytes = utf8.encode(targetHost);
    final req = <int>[
      0x05, // TUIC v5
      0x01, // Connect command
      0x03, // Domain address
      hostBytes.length & 0xff,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
      ...initialPayload,
    ];
    bidi.write(req);

    return ModernUpstreamTunnel(
      handshakeRttMs: session.handshakeRttMs,
      send: (d) {
        if (d.isEmpty) return;
        bidi.write(d);
      },
      stream: bidi.stream,
      close: bidi.closeReset,
    );
  }

  // ---------------------------------------------------------------------------
  // 3. VMess AEAD & Legacy (`vmess` over TCP / TLS / WS)
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> connectVmess({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final uuidBytes = parseUuidBytes(config.password);
    if (uuidBytes == null) return null;

    final transport = await openStreamTransport(config, timeout);
    if (transport == null) return null;

    final cmdKey = ModernProxyCrypto.md5([
      ...uuidBytes,
      ...utf8.encode('c48619fe-8f02-49e0-b9e9-edf763e17e21'),
    ]);

    final reqBodyIV = ModernProxyCrypto.randomBytes(16);
    final reqBodyKey = ModernProxyCrypto.randomBytes(16);
    final respHeaderV = ModernProxyCrypto._rng.nextInt(256);

    final cLower = config.cipher.toLowerCase().trim();
    // VMess security enum: 3 = AES-128-GCM, 4 = ChaCha20-Poly1305, 5 = None, 6 = Zero
    final int secType;
    if (cLower.contains('chacha20')) {
      secType = 4;
    } else if (cLower == 'none' || cLower == 'zero') {
      secType = 5;
    } else {
      secType = 3; // auto / aes-128-gcm
    }

    // Option: 0x01 (ChunkStream) | 0x04 (ChunkMasking via SHAKE128)
    final optByte = secType == 5 ? 0x00 : 0x05;
    final padLen = ModernProxyCrypto._rng.nextInt(16);
    final padding = ModernProxyCrypto.randomBytes(padLen);

    final hostBytes = utf8.encode(targetHost);
    final cmdBody = BytesBuilder(copy: false)
      ..addByte(0x01) // Ver = 1
      ..add(reqBodyIV)
      ..add(reqBodyKey)
      ..addByte(respHeaderV)
      ..addByte(optByte)
      ..addByte(((padLen & 0x0f) << 4) | (secType & 0x0f))
      ..addByte(0x00) // Reserved
      ..addByte(0x01) // Cmd = TCP (1)
      ..addByte((targetPort >> 8) & 0xff)
      ..addByte(targetPort & 0xff)
      ..addByte(0x02) // AddrType = Domain (2) in VMess
      ..addByte(hostBytes.length & 0xff)
      ..add(hostBytes)
      ..add(padding);

    final rawCmdBytes = cmdBody.takeBytes();
    final checksum = ModernProxyCrypto.fnv1a32(rawCmdBytes);
    final fullHeaderPlain = Uint8List(rawCmdBytes.length + 4)
      ..setRange(0, rawCmdBytes.length, rawCmdBytes);
    ByteData.sublistView(fullHeaderPlain)
        .setUint32(rawCmdBytes.length, checksum, Endian.big);

    // Build VMess AEAD Header (EAuID 16B + ELength 18B + Nonce 8B + EHeader)
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final authPlain = Uint8List(16);
    final authBd = ByteData.sublistView(authPlain);
    authBd.setUint32(0, (nowSec ~/ 0x100000000) & 0xffffffff, Endian.big);
    authBd.setUint32(4, nowSec & 0xffffffff, Endian.big);
    final rand4 = ModernProxyCrypto.randomBytes(4);
    authPlain.setRange(8, 12, rand4);
    authBd.setUint32(
      12,
      ModernProxyCrypto.crc32(authPlain.sublist(0, 12)),
      Endian.big,
    );

    final authIdKey = ModernProxyCrypto.vmessKdf(
      cmdKey,
      [utf8.encode('AES Auth ID Encryption')],
    ).sublist(0, 16);
    final eauid = ModernProxyCrypto.aesEcbEncryptBlock(authIdKey, authPlain);

    final connNonce = ModernProxyCrypto.randomBytes(8);
    final lenKey = ModernProxyCrypto.vmessKdf(
      cmdKey,
      [utf8.encode('VMess Header AEAD Key_Length'), eauid, connNonce],
    ).sublist(0, 16);
    final lenNonce = ModernProxyCrypto.vmessKdf(
      cmdKey,
      [utf8.encode('VMess Header AEAD Nonce_Length'), eauid, connNonce],
    ).sublist(0, 12);
    final plainLen2 = Uint8List(2)
      ..[0] = (fullHeaderPlain.length >> 8) & 0xff
      ..[1] = fullHeaderPlain.length & 0xff;
    final encHeaderLen = ModernProxyCrypto.aesGcmEncrypt(
      key: lenKey,
      nonce: lenNonce,
      plaintext: plainLen2,
      aad: eauid,
    );

    final hdrKey = ModernProxyCrypto.vmessKdf(
      cmdKey,
      [utf8.encode('VMess Header AEAD Key'), eauid, connNonce],
    ).sublist(0, 16);
    final hdrNonce = ModernProxyCrypto.vmessKdf(
      cmdKey,
      [utf8.encode('VMess Header AEAD Nonce'), eauid, connNonce],
    ).sublist(0, 12);
    final encHeader = ModernProxyCrypto.aesGcmEncrypt(
      key: hdrKey,
      nonce: hdrNonce,
      plaintext: fullHeaderPlain,
      aad: eauid,
    );

    // Body cipher & SHAKE128 chunk-length mask setup
    final reqMask = _VmessShake128Mask(reqBodyIV);
    var reqChunkCount = 0;

    Uint8List expandChaChaKey(Uint8List k16) {
      final first = ModernProxyCrypto.md5(k16);
      final second = ModernProxyCrypto.md5(first);
      return Uint8List.fromList([...first, ...second]);
    }

    final reqChaChaKey = secType == 4 ? expandChaChaKey(reqBodyKey) : null;

    Uint8List encodeVmessDataChunks(List<int> plain) {
      if (secType == 5) return Uint8List.fromList(plain);
      final out = BytesBuilder(copy: false);
      for (var off = 0; off < plain.length; off += 0x3f00) {
        final end = min(off + 0x3f00, plain.length);
        final slice = Uint8List.fromList(plain.sublist(off, end));
        final nonce = Uint8List(12);
        nonce[0] = (reqChunkCount >> 8) & 0xff;
        nonce[1] = reqChunkCount & 0xff;
        nonce.setRange(2, 12, reqBodyIV.sublist(2, 12));
        reqChunkCount++;

        final sealed = secType == 4
            ? ModernProxyCrypto.chacha20Poly1305Encrypt(
                key: reqChaChaKey!,
                nonce: nonce,
                plaintext: slice,
              )
            : ModernProxyCrypto.aesGcmEncrypt(
                key: reqBodyKey,
                nonce: nonce,
                plaintext: slice,
              );
        final maskedSize = (sealed.length ^ reqMask.nextUint16Mask()) & 0xffff;
        out.addByte((maskedSize >> 8) & 0xff);
        out.addByte(maskedSize & 0xff);
        out.add(sealed);
      }
      return out.takeBytes();
    }

    final firstWire = BytesBuilder(copy: false)
      ..add(eauid)
      ..add(encHeaderLen)
      ..add(connNonce)
      ..add(encHeader);
    if (initialPayload.isNotEmpty) {
      firstWire.add(encodeVmessDataChunks(initialPayload));
    }
    transport.send(firstWire.takeBytes());

    // Response AEAD Header & Chunk Stream Decoder
    final respBodyKey = ModernProxyCrypto.sha256(reqBodyKey).sublist(0, 16);
    final respBodyIV = ModernProxyCrypto.sha256(reqBodyIV).sublist(0, 16);
    final respChaChaKey = secType == 4 ? expandChaChaKey(respBodyKey) : null;
    final respMask = _VmessShake128Mask(respBodyIV);
    var respChunkCount = 0;

    final respLenKey = ModernProxyCrypto.vmessKdf(
      respBodyKey,
      [utf8.encode('AEAD Resp Header Len Key')],
    ).sublist(0, 16);
    final respLenNonce = ModernProxyCrypto.vmessKdf(
      respBodyIV,
      [utf8.encode('AEAD Resp Header Len IV')],
    ).sublist(0, 12);
    final respHdrKey = ModernProxyCrypto.vmessKdf(
      respBodyKey,
      [utf8.encode('AEAD Resp Header Key')],
    ).sublist(0, 16);
    final respHdrNonce = ModernProxyCrypto.vmessKdf(
      respBodyIV,
      [utf8.encode('AEAD Resp Header IV')],
    ).sublist(0, 12);

    final outController = StreamController<Uint8List>();
    final rxBuf = <int>[];
    int? expectedRespHdrLen;
    var respHeaderParsed = false;
    int? pendingChunkCipherLen;

    transport.stream.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        if (!respHeaderParsed) {
          if (expectedRespHdrLen == null) {
            if (rxBuf.length < 18) return;
            final decLen = ModernProxyCrypto.aesGcmDecrypt(
              key: respLenKey,
              nonce: respLenNonce,
              ciphertextWithTag: Uint8List.fromList(rxBuf.sublist(0, 18)),
            );
            if (decLen == null) {
              transport.close();
              if (!outController.isClosed) outController.close();
              return;
            }
            rxBuf.removeRange(0, 18);
            expectedRespHdrLen = (decLen[0] << 8) | decLen[1];
          }
          final needHdr = expectedRespHdrLen! + 16;
          if (rxBuf.length < needHdr) return;
          final decHdr = ModernProxyCrypto.aesGcmDecrypt(
            key: respHdrKey,
            nonce: respHdrNonce,
            ciphertextWithTag: Uint8List.fromList(rxBuf.sublist(0, needHdr)),
          );
          rxBuf.removeRange(0, needHdr);
          if (decHdr == null || decHdr.isEmpty || decHdr[0] != respHeaderV) {
            transport.close();
            if (!outController.isClosed) outController.close();
            return;
          }
          respHeaderParsed = true;
        }

        if (secType == 5) {
          if (rxBuf.isNotEmpty && !outController.isClosed) {
            outController.add(Uint8List.fromList(rxBuf));
            rxBuf.clear();
          }
          return;
        }

        while (true) {
          if (pendingChunkCipherLen == null) {
            if (rxBuf.length < 2) break;
            final rawLen = (rxBuf[0] << 8) | rxBuf[1];
            rxBuf.removeRange(0, 2);
            pendingChunkCipherLen =
                (rawLen ^ respMask.nextUint16Mask()) & 0xffff;
            if (pendingChunkCipherLen == 16) {
              // Empty AEAD padding/EOF chunk (0B plaintext + 16B tag)
            } else if (pendingChunkCipherLen == 0) {
              break;
            }
          }
          if (rxBuf.length < pendingChunkCipherLen!) break;
          final ctChunk =
              Uint8List.fromList(rxBuf.sublist(0, pendingChunkCipherLen!));
          rxBuf.removeRange(0, pendingChunkCipherLen!);
          final chunkLenVal = pendingChunkCipherLen!;
          pendingChunkCipherLen = null;

          final nonce = Uint8List(12);
          nonce[0] = (respChunkCount >> 8) & 0xff;
          nonce[1] = respChunkCount & 0xff;
          nonce.setRange(2, 12, respBodyIV.sublist(2, 12));
          respChunkCount++;

          final plainChunk = secType == 4
              ? ModernProxyCrypto.chacha20Poly1305Decrypt(
                  key: respChaChaKey!,
                  nonce: nonce,
                  ciphertextWithTag: ctChunk,
                )
              : ModernProxyCrypto.aesGcmDecrypt(
                  key: respBodyKey,
                  nonce: nonce,
                  ciphertextWithTag: ctChunk,
                );
          if (plainChunk == null) {
            transport.close();
            if (!outController.isClosed) outController.close();
            return;
          }
          if (plainChunk.isNotEmpty && !outController.isClosed) {
            outController.add(plainChunk);
          } else if (chunkLenVal == 16 && plainChunk.isEmpty) {
            // Standard VMess AEAD EOF marker
            if (!outController.isClosed) outController.close();
            return;
          }
        }
      },
      onError: (_) {
        if (!outController.isClosed) outController.close();
      },
      onDone: () {
        if (!outController.isClosed) outController.close();
      },
    );

    return ModernUpstreamTunnel(
      handshakeRttMs: transport.handshakeRttMs,
      send: (d) {
        if (d.isEmpty) return;
        transport.send(encodeVmessDataChunks(d));
      },
      stream: outController.stream,
      close: () {
        transport.close();
        if (!outController.isClosed) outController.close();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 4. VLESS Advanced (`security=reality`, `flow=xtls-rprx-vision`, WS, TCP)
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> connectVlessAdvanced({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final uuidBytes = parseUuidBytes(config.password);
    if (uuidBytes == null) return null;

    final isReality = config.publicKey.trim().isNotEmpty;
    final isVision = config.flow.toLowerCase().contains('vision');

    final ModernUpstreamTunnel? transport = isReality
        ? await _openRealityTls13TcpTransport(config, timeout)
        : await openStreamTransport(config, timeout);
    if (transport == null) return null;

    final addons = isVision
        ? Uint8List.fromList([0x0a, 0x10, ...utf8.encode('xtls-rprx-vision')])
        : Uint8List(0);

    final hostBytes = utf8.encode(targetHost);
    final vlessHdr = BytesBuilder(copy: false)
      ..addByte(0x00) // Version 0
      ..add(uuidBytes)
      ..addByte(addons.length)
      ..add(addons)
      ..addByte(0x01) // Command: TCP
      ..addByte((targetPort >> 8) & 0xff)
      ..addByte(targetPort & 0xff)
      ..addByte(0x02) // AddressType: Domain (2)
      ..addByte(hostBytes.length & 0xff)
      ..add(hostBytes);

    if (isVision) {
      // XTLS Vision first padding block: [UUID(16B), Cmd=0x01(PaddingEnd), ContentLen(2B), PadLen(2B), Content, Padding]
      final content = Uint8List.fromList(initialPayload);
      final padLen = content.length < 900 ? (120 + (content.length % 97)) : 16;
      final pad = ModernProxyCrypto.randomBytes(padLen);
      vlessHdr
        ..add(uuidBytes)
        ..addByte(0x01) // CommandPaddingEnd -> transitions to normal stream
        ..addByte((content.length >> 8) & 0xff)
        ..addByte(content.length & 0xff)
        ..addByte((padLen >> 8) & 0xff)
        ..addByte(padLen & 0xff)
        ..add(content)
        ..add(pad);
    } else if (initialPayload.isNotEmpty) {
      vlessHdr.add(initialPayload);
    }

    transport.send(vlessHdr.takeBytes());

    final outController = StreamController<Uint8List>();
    final rxBuf = <int>[];
    var vlessRespParsed = false;
    var visionFirstBlock = true;
    var visionPaddingActive = isVision;

    transport.stream.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        if (!vlessRespParsed) {
          if (rxBuf.length < 2) return;
          final addonLen = rxBuf[1];
          if (rxBuf.length < 2 + addonLen) return;
          rxBuf.removeRange(0, 2 + addonLen);
          vlessRespParsed = true;
        }

        while (visionPaddingActive && rxBuf.isNotEmpty) {
          final needPrefix = visionFirstBlock ? 21 : 5;
          if (rxBuf.length < needPrefix) return;
          final base = visionFirstBlock ? 16 : 0;
          final cmd = rxBuf[base];
          final contentLen = (rxBuf[base + 1] << 8) | rxBuf[base + 2];
          final padLen = (rxBuf[base + 3] << 8) | rxBuf[base + 4];
          final totalFrame = needPrefix + contentLen + padLen;
          if (rxBuf.length < totalFrame) return;

          visionFirstBlock = false;
          if (contentLen > 0 && !outController.isClosed) {
            outController.add(
              Uint8List.fromList(
                rxBuf.sublist(needPrefix, needPrefix + contentLen),
              ),
            );
          }
          rxBuf.removeRange(0, totalFrame);
          if (cmd == 0x01 || cmd == 0x02) {
            visionPaddingActive = false;
          }
        }

        if (!visionPaddingActive && rxBuf.isNotEmpty) {
          if (!outController.isClosed) {
            outController.add(Uint8List.fromList(rxBuf));
          }
          rxBuf.clear();
        }
      },
      onError: (_) {
        if (!outController.isClosed) outController.close();
      },
      onDone: () {
        if (!outController.isClosed) outController.close();
      },
    );

    return ModernUpstreamTunnel(
      handshakeRttMs: transport.handshakeRttMs,
      send: transport.send,
      stream: outController.stream,
      close: () {
        transport.close();
        if (!outController.isClosed) outController.close();
      },
    );
  }

  /// Opens a Pure-Dart TLS 1.3 TCP connection with Xray REALITY SessionId authentication.
  static Future<ModernUpstreamTunnel?> _openRealityTls13TcpTransport(
    ModernProxyNodeConfig config,
    Duration timeout,
  ) async {
    final pubKey = decodeFlexibleBase64(config.publicKey);
    if (pubKey == null || pubKey.length != 32) return null;

    Uint8List shortIdBytes = Uint8List(0);
    final sidHex = config.shortId.trim();
    if (sidHex.isNotEmpty && sidHex.length.isEven) {
      final out = <int>[];
      var validHex = true;
      for (var i = 0; i < sidHex.length; i += 2) {
        final b = int.tryParse(sidHex.substring(i, i + 2), radix: 16);
        if (b == null) {
          validHex = false;
          break;
        }
        out.add(b);
      }
      if (validHex) shortIdBytes = Uint8List.fromList(out);
    }

    final sw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      config.connectHost,
      config.port,
      timeout: timeout,
    );
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final tls = _Tls13ClientMachine(
      sni: config.effectiveSni,
      alpnProtocols: config.alpn.trim().isNotEmpty
          ? config.alpn.split(',').map((s) => s.trim()).toList()
          : const ['h2', 'http/1.1'],
      isQuic: false,
      realityPublicKey: pubKey,
      realityShortId: shortIdBytes,
    );

    final chMsg = tls.buildClientHelloHandshake();
    // TLS Record Type 0x16 (Handshake), Legacy Version 0x0301
    final chRecord = Uint8List(5 + chMsg.length)
      ..[0] = 0x16
      ..[1] = 0x03
      ..[2] = 0x01
      ..[3] = (chMsg.length >> 8) & 0xff
      ..[4] = chMsg.length & 0xff
      ..setRange(5, 5 + chMsg.length, chMsg);
    rawSocket.add(chRecord);

    Uint8List? cliHsKey, cliHsIv, srvHsKey, srvHsIv;
    Uint8List? cliApKey, cliApIv, srvApKey, srvApIv;
    var srvHsSeq = 0;
    var srvApSeq = 0;
    var cliApSeq = 0;

    Uint8List sealTls13Record(
      Uint8List key,
      Uint8List iv,
      int seq,
      int innerContentType,
      Uint8List content,
    ) {
      final nonce = Uint8List.fromList(iv);
      var rem = seq;
      for (var i = 11; i >= 4 && rem > 0; i--) {
        nonce[i] ^= (rem & 0xff);
        rem = rem ~/ 256;
      }
      final innerPlain = Uint8List(content.length + 1)
        ..setRange(0, content.length, content)
        ..[content.length] = innerContentType;
      final encLen = innerPlain.length + 16;
      final aad = Uint8List.fromList([
        0x17,
        0x03,
        0x03,
        (encLen >> 8) & 0xff,
        encLen & 0xff,
      ]);
      final isChaCha = tls.negotiatedCipherSuite == 0x1303;
      final sealed = isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Encrypt(
              key: key,
              nonce: nonce,
              plaintext: innerPlain,
              aad: aad,
            )
          : ModernProxyCrypto.aesGcmEncrypt(
              key: key,
              nonce: nonce,
              plaintext: innerPlain,
              aad: aad,
            );
      final out = Uint8List(5 + sealed.length)
        ..setRange(0, 5, aad)
        ..setRange(5, 5 + sealed.length, sealed);
      return out;
    }

    ({int innerType, Uint8List content})? openTls13Record(
      Uint8List key,
      Uint8List iv,
      int seq,
      Uint8List recordHeader5,
      Uint8List ciphertext,
    ) {
      final nonce = Uint8List.fromList(iv);
      var rem = seq;
      for (var i = 11; i >= 4 && rem > 0; i--) {
        nonce[i] ^= (rem & 0xff);
        rem = rem ~/ 256;
      }
      final isChaCha = tls.negotiatedCipherSuite == 0x1303;
      final dec = isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Decrypt(
              key: key,
              nonce: nonce,
              ciphertextWithTag: ciphertext,
              aad: recordHeader5,
            )
          : ModernProxyCrypto.aesGcmDecrypt(
              key: key,
              nonce: nonce,
              ciphertextWithTag: ciphertext,
              aad: recordHeader5,
            );
      if (dec == null || dec.isEmpty) return null;
      var end = dec.length - 1;
      while (end >= 0 && dec[end] == 0) {
        end--;
      }
      if (end < 0) return null;
      return (innerType: dec[end], content: dec.sublist(0, end));
    }

    (Uint8List, Uint8List) deriveTlsRecordKeyIv(Uint8List secret) {
      final use384 = tls.useSha384;
      final keyLen =
          (tls.negotiatedCipherSuite == 0x1302 || tls.negotiatedCipherSuite == 0x1303)
              ? 32
              : 16;
      return (
        ModernProxyCrypto.tls13HkdfExpandLabel(
          secret,
          'key',
          const [],
          keyLen,
          useSha384: use384,
        ),
        ModernProxyCrypto.tls13HkdfExpandLabel(
          secret,
          'iv',
          const [],
          12,
          useSha384: use384,
        ),
      );
    }

    final hsCompleter = Completer<bool>();
    final appController = StreamController<Uint8List>();
    final rxBuf = <int>[];

    rawSocket.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        while (rxBuf.length >= 5) {
          final recType = rxBuf[0];
          final recLen = (rxBuf[3] << 8) | rxBuf[4];
          if (rxBuf.length < 5 + recLen) break;
          final recHeader = Uint8List.fromList(rxBuf.sublist(0, 5));
          final recBody = Uint8List.fromList(rxBuf.sublist(5, 5 + recLen));
          rxBuf.removeRange(0, 5 + recLen);

          if (recType == 0x14) {
            // ChangeCipherSpec (ignored in TLS 1.3)
            continue;
          } else if (recType == 0x15) {
            // Alert
            if (!hsCompleter.isCompleted) hsCompleter.complete(false);
            if (!appController.isClosed) appController.close();
            rawSocket.destroy();
            return;
          } else if (recType == 0x16 && !tls.serverHelloDone) {
            try {
              tls.feedHandshakeBytes(recBody);
              if (tls.serverHelloDone) {
                (cliHsKey, cliHsIv) =
                    deriveTlsRecordKeyIv(tls.clientHandshakeSecret!);
                (srvHsKey, srvHsIv) =
                    deriveTlsRecordKeyIv(tls.serverHandshakeSecret!);
              }
            } catch (_) {
              if (!hsCompleter.isCompleted) hsCompleter.complete(false);
              rawSocket.destroy();
              return;
            }
          } else if (recType == 0x17) {
            if (!tls.handshakeComplete) {
              if (srvHsKey == null) continue;
              final opened = openTls13Record(
                srvHsKey!,
                srvHsIv!,
                srvHsSeq++,
                recHeader,
                recBody,
              );
              if (opened == null) {
                if (!hsCompleter.isCompleted) hsCompleter.complete(false);
                rawSocket.destroy();
                return;
              }
              if (opened.innerType == 0x16) {
                try {
                  tls.feedHandshakeBytes(opened.content);
                  if (tls.handshakeComplete) {
                    (cliApKey, cliApIv) =
                        deriveTlsRecordKeyIv(tls.clientAppSecret!);
                    (srvApKey, srvApIv) =
                        deriveTlsRecordKeyIv(tls.serverAppSecret!);
                    // Send ChangeCipherSpec + Encrypted ClientFinished
                    final ccs = Uint8List.fromList([0x14, 0x03, 0x03, 0x00, 0x01, 0x01]);
                    final finRec = sealTls13Record(
                      cliHsKey!,
                      cliHsIv!,
                      0,
                      0x16,
                      tls.clientFinishedMessage!,
                    );
                    rawSocket.add([...ccs, ...finRec]);
                    sw.stop();
                    if (!hsCompleter.isCompleted) hsCompleter.complete(true);
                  }
                } catch (_) {
                  if (!hsCompleter.isCompleted) hsCompleter.complete(false);
                  rawSocket.destroy();
                  return;
                }
              }
            } else {
              final opened = openTls13Record(
                srvApKey!,
                srvApIv!,
                srvApSeq++,
                recHeader,
                recBody,
              );
              if (opened == null) {
                if (!appController.isClosed) appController.close();
                rawSocket.destroy();
                return;
              }
              if (opened.innerType == 0x17 &&
                  opened.content.isNotEmpty &&
                  !appController.isClosed) {
                appController.add(opened.content);
              } else if (opened.innerType == 0x15) {
                if (!appController.isClosed) appController.close();
                rawSocket.destroy();
                return;
              }
            }
          }
        }
      },
      onError: (_) {
        if (!hsCompleter.isCompleted) hsCompleter.complete(false);
        if (!appController.isClosed) appController.close();
      },
      onDone: () {
        if (!hsCompleter.isCompleted) hsCompleter.complete(false);
        if (!appController.isClosed) appController.close();
      },
    );

    final ok = await hsCompleter.future.timeout(timeout, onTimeout: () => false);
    if (!ok) {
      rawSocket.destroy();
      if (!appController.isClosed) await appController.close();
      return null;
    }

    return ModernUpstreamTunnel(
      handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
      send: (d) {
        if (d.isEmpty || cliApKey == null) return;
        for (var off = 0; off < d.length; off += 15360) {
          final end = min(off + 15360, d.length);
          final rec = sealTls13Record(
            cliApKey!,
            cliApIv!,
            cliApSeq++,
            0x17,
            Uint8List.fromList(d.sublist(off, end)),
          );
          rawSocket.add(rec);
        }
      },
      stream: appController.stream,
      close: () {
        try {
          rawSocket.destroy();
        } catch (_) {}
        if (!appController.isClosed) appController.close();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 5. Shadowsocks-2022 (`2022-blake3-*`), Stream Ciphers (`cfb`/`ctr`/`rc4-md5`),
  //    and `simple-obfs` (`http` / `tls`) / `v2ray-plugin` (`ws`)
  // ---------------------------------------------------------------------------

  static bool isShadowsocksCipherSupported(String cipher) {
    final c = cipher.toLowerCase().trim();
    if (c.isEmpty ||
        c.contains('aes-128-gcm') ||
        c.contains('aes-192-gcm') ||
        c.contains('aes-256-gcm') ||
        c.contains('chacha20') ||
        c.contains('2022-blake3') ||
        c.contains('aes-128-cfb') ||
        c.contains('aes-192-cfb') ||
        c.contains('aes-256-cfb') ||
        c.contains('aes-128-ctr') ||
        c.contains('aes-192-ctr') ||
        c.contains('aes-256-ctr') ||
        c == 'rc4-md5' ||
        c == 'none' ||
        c == 'plain') {
      return true;
    }
    return false;
  }

  static Future<ModernUpstreamTunnel?> connectShadowsocks2022OrStream({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final c = config.cipher.toLowerCase().trim();
    final transport = await _openSsBaseTransport(config, timeout);
    if (transport == null) return null;

    final hostBytes = utf8.encode(targetHost);
    final socksAddr = <int>[
      0x03,
      hostBytes.length & 0xff,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
    ];

    // A. Shadowsocks-2022 SIP022 (`2022-blake3-aes-128-gcm` / `2022-blake3-aes-256-gcm` / `2022-blake3-chacha20-poly1305`)
    if (c.contains('2022-blake3')) {
      final is128 = c.contains('128');
      final isChaCha = c.contains('chacha20');
      final keyLen = is128 ? 16 : 32;
      // In SIP022 multi-user `upSK:uPSK`, client uses the last `:` segment
      final lastPass = config.password.contains(':')
          ? config.password.split(':').last
          : config.password;
      final pskRaw = decodeFlexibleBase64(lastPass);
      if (pskRaw == null || pskRaw.length < keyLen) {
        transport.close();
        return null;
      }
      final psk = pskRaw.sublist(0, keyLen);
      final clientSalt = ModernProxyCrypto.randomBytes(keyLen);
      final cliSubkey = ModernProxyCrypto.blake3DeriveKey(
        'shadowsocks 2022 session subkey',
        Uint8List.fromList([...psk, ...clientSalt]),
        outLen: keyLen,
      );

      var cliNonce = 0;
      Uint8List leNonce(int n) {
        final b = Uint8List(12);
        final bd = ByteData.sublistView(b);
        bd.setUint32(0, n & 0xffffffff, Endian.little);
        bd.setUint32(4, (n ~/ 0x100000000) & 0xffffffff, Endian.little);
        return b;
      }

      Uint8List seal(Uint8List sk, int n, Uint8List plain) => isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Encrypt(
              key: sk,
              nonce: leNonce(n),
              plaintext: plain,
            )
          : ModernProxyCrypto.aesGcmEncrypt(
              key: sk,
              nonce: leNonce(n),
              plaintext: plain,
            );

      Uint8List? open(Uint8List sk, int n, Uint8List ct) => isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Decrypt(
              key: sk,
              nonce: leNonce(n),
              ciphertextWithTag: ct,
            )
          : ModernProxyCrypto.aesGcmDecrypt(
              key: sk,
              nonce: leNonce(n),
              ciphertextWithTag: ct,
            );

      final padLen = initialPayload.isEmpty ? 32 : 0;
      final pad = ModernProxyCrypto.randomBytes(padLen);
      final varHeader = Uint8List.fromList([
        ...socksAddr,
        (padLen >> 8) & 0xff,
        padLen & 0xff,
        ...pad,
        ...initialPayload,
      ]);

      final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final fixedHdr = Uint8List(11);
      final fbd = ByteData.sublistView(fixedHdr);
      fixedHdr[0] = 0x00; // ClientStreamType = 0
      fbd.setUint32(1, (nowSec ~/ 0x100000000) & 0xffffffff, Endian.big);
      fbd.setUint32(5, nowSec & 0xffffffff, Endian.big);
      fbd.setUint16(9, varHeader.length, Endian.big);

      final firstPkt = BytesBuilder(copy: false)
        ..add(clientSalt)
        ..add(seal(cliSubkey, cliNonce++, fixedHdr))
        ..add(seal(cliSubkey, cliNonce++, varHeader));
      transport.send(firstPkt.takeBytes());

      Uint8List packChunks(List<int> data) {
        final out = BytesBuilder(copy: false);
        for (var off = 0; off < data.length; off += 0x3fff) {
          final end = min(off + 0x3fff, data.length);
          final slice = Uint8List.fromList(data.sublist(off, end));
          final len2 = Uint8List(2)
            ..[0] = (slice.length >> 8) & 0xff
            ..[1] = slice.length & 0xff;
          out.add(seal(cliSubkey, cliNonce++, len2));
          out.add(seal(cliSubkey, cliNonce++, slice));
        }
        return out.takeBytes();
      }

      final outController = StreamController<Uint8List>();
      final rxBuf = <int>[];
      Uint8List? srvSubkey;
      var srvNonce = 0;
      var srvFixedParsed = false;
      int? pendingLen;

      transport.stream.listen(
        (chunk) {
          rxBuf.addAll(chunk);
          if (srvSubkey == null) {
            if (rxBuf.length < keyLen) return;
            final srvSalt = Uint8List.fromList(rxBuf.sublist(0, keyLen));
            rxBuf.removeRange(0, keyLen);
            srvSubkey = ModernProxyCrypto.blake3DeriveKey(
              'shadowsocks 2022 session subkey',
              Uint8List.fromList([...psk, ...srvSalt]),
              outLen: keyLen,
            );
          }
          if (!srvFixedParsed) {
            final fixedNeed = (1 + 8 + keyLen + 2) + 16;
            if (rxBuf.length < fixedNeed) return;
            final decFixed = open(
              srvSubkey!,
              srvNonce++,
              Uint8List.fromList(rxBuf.sublist(0, fixedNeed)),
            );
            if (decFixed == null || decFixed[0] != 0x01) {
              transport.close();
              if (!outController.isClosed) outController.close();
              return;
            }
            rxBuf.removeRange(0, fixedNeed);
            pendingLen =
                (decFixed[9 + keyLen] << 8) | decFixed[10 + keyLen];
            srvFixedParsed = true;
          }
          while (true) {
            if (pendingLen == null) {
              if (rxBuf.length < 18) break;
              final decLen = open(
                srvSubkey!,
                srvNonce++,
                Uint8List.fromList(rxBuf.sublist(0, 18)),
              );
              if (decLen == null) {
                transport.close();
                if (!outController.isClosed) outController.close();
                return;
              }
              rxBuf.removeRange(0, 18);
              pendingLen = (decLen[0] << 8) | decLen[1];
            }
            final need = pendingLen! + 16;
            if (rxBuf.length < need) break;
            final decChunk = open(
              srvSubkey!,
              srvNonce++,
              Uint8List.fromList(rxBuf.sublist(0, need)),
            );
            rxBuf.removeRange(0, need);
            pendingLen = null;
            if (decChunk == null) {
              transport.close();
              if (!outController.isClosed) outController.close();
              return;
            }
            if (decChunk.isNotEmpty && !outController.isClosed) {
              outController.add(decChunk);
            }
          }
        },
        onError: (_) {
          if (!outController.isClosed) outController.close();
        },
        onDone: () {
          if (!outController.isClosed) outController.close();
        },
      );

      return ModernUpstreamTunnel(
        handshakeRttMs: transport.handshakeRttMs,
        send: (d) {
          if (d.isEmpty) return;
          transport.send(packChunks(d));
        },
        stream: outController.stream,
        close: () {
          transport.close();
          if (!outController.isClosed) outController.close();
        },
      );
    }

    // B. Legacy Shadowsocks Stream Ciphers (`aes-*-cfb`, `aes-*-ctr`, `rc4-md5`, `none`)
    Uint8List evpBytesToKey(String pass, int keyLen) {
      final passBytes = utf8.encode(pass);
      final blocks = <int>[];
      var prev = const <int>[];
      while (blocks.length < keyLen) {
        prev = ModernProxyCrypto.md5([...prev, ...passBytes]);
        blocks.addAll(prev);
      }
      return Uint8List.fromList(blocks.sublist(0, keyLen));
    }

    if (c == 'none' || c == 'plain') {
      transport.send([...socksAddr, ...initialPayload]);
      return transport;
    }

    final int keyLen = c.contains('128')
        ? 16
        : (c.contains('192') ? 24 : (c == 'rc4-md5' ? 16 : 32));
    final int ivLen = c.contains('chacha20-ietf') ? 12 : 16;
    final masterKey = evpBytesToKey(config.password, keyLen);
    final clientIv = ModernProxyCrypto.randomBytes(ivLen);

    pc.StreamCipher buildStreamCipher(bool forEncrypt, Uint8List iv) {
      if (c == 'rc4-md5') {
        final rc4Key = ModernProxyCrypto.md5([...masterKey, ...iv]);
        return pc.RC4Engine()..init(forEncrypt, pc.KeyParameter(rc4Key));
      }
      if (c.contains('ctr')) {
        return pc.SICStreamCipher(pc.AESEngine())
          ..init(
            forEncrypt,
            pc.ParametersWithIV(pc.KeyParameter(masterKey), iv),
          );
      }
      return pc.StreamCipher('AES/CFB-128')
        ..init(
          forEncrypt,
          pc.ParametersWithIV(pc.KeyParameter(masterKey), iv),
        );
    }

    final encCipher = buildStreamCipher(true, clientIv);
    final firstPlain = Uint8List.fromList([...socksAddr, ...initialPayload]);
    transport.send([...clientIv, ...encCipher.process(firstPlain)]);

    final outController = StreamController<Uint8List>();
    final ivBuf = <int>[];
    pc.StreamCipher? decCipher;

    transport.stream.listen(
      (chunk) {
        if (decCipher != null) {
          if (!outController.isClosed && chunk.isNotEmpty) {
            outController.add(decCipher!.process(chunk));
          }
          return;
        }
        ivBuf.addAll(chunk);
        if (ivBuf.length < ivLen) return;
        final srvIv = Uint8List.fromList(ivBuf.sublist(0, ivLen));
        final rem = Uint8List.fromList(ivBuf.sublist(ivLen));
        ivBuf.clear();
        decCipher = buildStreamCipher(false, srvIv);
        if (rem.isNotEmpty && !outController.isClosed) {
          outController.add(decCipher!.process(rem));
        }
      },
      onError: (_) {
        if (!outController.isClosed) outController.close();
      },
      onDone: () {
        if (!outController.isClosed) outController.close();
      },
    );

    return ModernUpstreamTunnel(
      handshakeRttMs: transport.handshakeRttMs,
      send: (d) {
        if (d.isEmpty) return;
        transport.send(encCipher.process(Uint8List.fromList(d)));
      },
      stream: outController.stream,
      close: () {
        transport.close();
        if (!outController.isClosed) outController.close();
      },
    );
  }

  /// Opens TCP / WebSocket (`v2ray-plugin`) / `simple-obfs` (`obfs=http`) transport for Shadowsocks.
  static Future<ModernUpstreamTunnel?> _openSsBaseTransport(
    ModernProxyNodeConfig config,
    Duration timeout,
  ) async {
    if (config.network.toLowerCase() == 'ws') {
      return openStreamTransport(config, timeout);
    }
    final sw = Stopwatch()..start();
    final rawSocket = await Socket.connect(
      config.connectHost,
      config.port,
      timeout: timeout,
    );
    sw.stop();
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final obfsMode = config.obfs.toLowerCase().trim();
    if (obfsMode == 'http') {
      final obfsHost = config.obfsPassword.isNotEmpty
          ? config.obfsPassword
          : (config.wsHost.isNotEmpty ? config.wsHost : 'www.bing.com');
      var sentFirst = false;
      var strippedHttpResp = false;
      final rxBuf = <int>[];
      final outCtrl = StreamController<Uint8List>();

      rawSocket.listen(
        (chunk) {
          if (strippedHttpResp) {
            if (!outCtrl.isClosed && chunk.isNotEmpty) outCtrl.add(chunk);
            return;
          }
          rxBuf.addAll(chunk);
          for (var i = 0; i <= rxBuf.length - 4; i++) {
            if (rxBuf[i] == 0x0d &&
                rxBuf[i + 1] == 0x0a &&
                rxBuf[i + 2] == 0x0d &&
                rxBuf[i + 3] == 0x0a) {
              strippedHttpResp = true;
              final rem = rxBuf.sublist(i + 4);
              rxBuf.clear();
              if (rem.isNotEmpty && !outCtrl.isClosed) {
                outCtrl.add(Uint8List.fromList(rem));
              }
              return;
            }
          }
        },
        onError: (_) {
          if (!outCtrl.isClosed) outCtrl.close();
        },
        onDone: () {
          if (!outCtrl.isClosed) outCtrl.close();
        },
      );

      return ModernUpstreamTunnel(
        handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
        send: (d) {
          if (!sentFirst) {
            sentFirst = true;
            final keyB64 = base64Encode(ModernProxyCrypto.randomBytes(16));
            final hdr = 'GET / HTTP/1.1\r\n'
                'Host: $obfsHost\r\n'
                'User-Agent: Mozilla/5.0\r\n'
                'Upgrade: websocket\r\n'
                'Connection: Upgrade\r\n'
                'Sec-WebSocket-Key: $keyB64\r\n'
                'Content-Length: ${d.length}\r\n\r\n';
            rawSocket.add([...latin1.encode(hdr), ...d]);
          } else {
            rawSocket.add(d);
          }
        },
        stream: outCtrl.stream,
        close: () {
          try {
            rawSocket.destroy();
          } catch (_) {}
          if (!outCtrl.isClosed) outCtrl.close();
        },
      );
    }

    final outCtrl = StreamController<Uint8List>();
    rawSocket.listen(
      (chunk) {
        if (!outCtrl.isClosed && chunk.isNotEmpty) outCtrl.add(chunk);
      },
      onError: (_) {
        if (!outCtrl.isClosed) outCtrl.close();
      },
      onDone: () {
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );
    return ModernUpstreamTunnel(
      handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
      send: rawSocket.add,
      stream: outCtrl.stream,
      close: () {
        try {
          rawSocket.destroy();
        } catch (_) {}
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 6. AnyTLS (`anytls`) over TLS
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> connectAnyTls({
    required ModernProxyNodeConfig config,
    required String targetHost,
    required int targetPort,
    required List<int> initialPayload,
    required Duration timeout,
  }) async {
    final tlsConfig = ModernProxyNodeConfig(
      id: config.id,
      protocol: config.protocol,
      server: config.server,
      connectHost: config.connectHost,
      port: config.port,
      password: config.password,
      sni: config.sni,
      skipCertVerify: config.skipCertVerify,
      tls: true,
    );
    final transport = await openStreamTransport(tlsConfig, timeout);
    if (transport == null) return null;

    final passHash = ModernProxyCrypto.sha256(utf8.encode(config.password));
    final hostBytes = utf8.encode(targetHost);
    final socksAddr = <int>[
      0x03,
      hostBytes.length & 0xff,
      ...hostBytes,
      (targetPort >> 8) & 0xff,
      targetPort & 0xff,
    ];

    const streamId = 1;
    Uint8List buildAnyTlsFrame(int cmd, int sid, List<int> payload) {
      final f = Uint8List(7 + payload.length);
      final bd = ByteData.sublistView(f);
      f[0] = cmd;
      bd.setUint32(1, sid, Endian.big);
      bd.setUint16(5, payload.length, Endian.big);
      if (payload.isNotEmpty) {
        f.setRange(7, 7 + payload.length, payload);
      }
      return f;
    }

    final firstPayload = <int>[...socksAddr, ...initialPayload];
    final initBurst = BytesBuilder(copy: false)
      ..add(passHash) // 32B SHA256(password)
      ..add(const [0x00, 0x00]) // padding0 length = 0
      ..add(buildAnyTlsFrame(0x01, streamId, const [])) // cmdSYN (1)
      ..add(buildAnyTlsFrame(0x02, streamId, firstPayload)); // cmdPSH (2)
    transport.send(initBurst.takeBytes());

    final outCtrl = StreamController<Uint8List>();
    final rxBuf = <int>[];
    transport.stream.listen(
      (chunk) {
        rxBuf.addAll(chunk);
        while (rxBuf.length >= 7) {
          final cmd = rxBuf[0];
          final bd = ByteData.sublistView(Uint8List.fromList(rxBuf.sublist(0, 7)));
          final sid = bd.getUint32(1, Endian.big);
          final len = bd.getUint16(5, Endian.big);
          if (rxBuf.length < 7 + len) break;
          final body = Uint8List.fromList(rxBuf.sublist(7, 7 + len));
          rxBuf.removeRange(0, 7 + len);
          if (cmd == 0x02 && sid == streamId && body.isNotEmpty) {
            if (!outCtrl.isClosed) outCtrl.add(body);
          } else if (cmd == 0x03 && sid == streamId) {
            if (!outCtrl.isClosed) outCtrl.close();
            return;
          } else if (cmd == 0x08) {
            // Heartbeat Request -> Heartbeat Response (0x09)
            transport.send(buildAnyTlsFrame(0x09, sid, const []));
          }
        }
      },
      onError: (_) {
        if (!outCtrl.isClosed) outCtrl.close();
      },
      onDone: () {
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );

    return ModernUpstreamTunnel(
      handshakeRttMs: transport.handshakeRttMs,
      send: (d) {
        if (d.isEmpty) return;
        for (var off = 0; off < d.length; off += 16384) {
          final end = min(off + 16384, d.length);
          transport.send(
            buildAnyTlsFrame(0x02, streamId, d.sublist(off, end)),
          );
        }
      },
      stream: outCtrl.stream,
      close: () {
        try {
          transport.send(buildAnyTlsFrame(0x03, streamId, const []));
        } catch (_) {}
        transport.close();
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Shared TCP / TLS / WebSocket / HTTP2-gRPC Stream Transport Builder
  // ---------------------------------------------------------------------------

  static Future<ModernUpstreamTunnel?> openStreamTransport(
    ModernProxyNodeConfig config,
    Duration timeout,
  ) async {
    final sni = config.effectiveSni;
    final net = config.network.toLowerCase().trim();
    final sw = Stopwatch()..start();

    // HTTP/2 gRPC (`gun`) transport for VLESS / Trojan / VMess
    if (net == 'grpc' || net == 'gun') {
      final rawSocket = await Socket.connect(
        config.connectHost,
        config.port,
        timeout: timeout,
      );
      try {
        rawSocket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      final Socket sock = config.tls
          ? await SecureSocket.secure(
              rawSocket,
              host: sni,
              supportedProtocols: const ['h2'],
              onBadCertificate: (_) => true,
            ).timeout(timeout)
          : rawSocket;
      sw.stop();

      final rawSvc = config.grpcServiceName.isNotEmpty
          ? config.grpcServiceName
          : config.wsPath.replaceFirst(RegExp(r'^/+'), '');
      final pathStr = rawSvc.isEmpty ? '/Tun' : '/$rawSvc/Tun';

      List<int> encodeHpackLiteral(String name, String value) {
        final nb = utf8.encode(name.toLowerCase());
        final vb = utf8.encode(value);
        List<int> hpackLen(int len) {
          if (len < 127) return [len];
          final out = <int>[127];
          var rem = len - 127;
          while (rem >= 128) {
            out.add((rem & 0x7f) | 0x80);
            rem >>= 7;
          }
          out.add(rem);
          return out;
        }

        return [0x00, ...hpackLen(nb.length), ...nb, ...hpackLen(vb.length), ...vb];
      }

      Uint8List buildH2Frame(int type, int flags, int streamId, List<int> payload) {
        final len = payload.length;
        final out = Uint8List(9 + len);
        out[0] = (len >> 16) & 0xff;
        out[1] = (len >> 8) & 0xff;
        out[2] = len & 0xff;
        out[3] = type & 0xff;
        out[4] = flags & 0xff;
        ByteData.sublistView(out).setUint32(5, streamId & 0x7fffffff, Endian.big);
        if (len > 0) out.setRange(9, 9 + len, payload);
        return out;
      }

      final hpackBlock = BytesBuilder(copy: false)
        ..addByte(0x83) // :method: POST
        ..addByte(config.tls ? 0x87 : 0x86) // :scheme: https / http
        ..add(encodeHpackLiteral(':path', pathStr))
        ..add(encodeHpackLiteral(':authority', sni))
        ..add(encodeHpackLiteral('content-type', 'application/grpc'))
        ..add(encodeHpackLiteral('te', 'trailers'));

      final initH2 = BytesBuilder(copy: false)
        ..add(ascii.encode('PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n'))
        ..add(buildH2Frame(0x04, 0x00, 0, const [])) // SETTINGS
        ..add(buildH2Frame(0x08, 0x00, 0, const [0x00, 0xf0, 0x00, 0x00])) // WINDOW_UPDATE
        ..add(buildH2Frame(0x01, 0x04, 1, hpackBlock.takeBytes())); // HEADERS (END_HEADERS)
      sock.add(initH2.takeBytes());

      Uint8List wrapGrpcTunChunk(List<int> data) {
        final varintBytes = <int>[];
        var v = data.length;
        while (v >= 0x80) {
          varintBytes.add((v & 0x7f) | 0x80);
          v >>= 7;
        }
        varintBytes.add(v);
        final grpcLen = 1 + varintBytes.length + data.length;
        final grpcMsg = Uint8List(5 + grpcLen);
        grpcMsg[0] = 0x00;
        ByteData.sublistView(grpcMsg).setUint32(1, grpcLen, Endian.big);
        grpcMsg[5] = 0x0a; // Protobuf field 1 bytes
        grpcMsg.setRange(6, 6 + varintBytes.length, varintBytes);
        grpcMsg.setRange(6 + varintBytes.length, 5 + grpcLen, data);
        return buildH2Frame(0x00, 0x00, 1, grpcMsg);
      }

      final outCtrl = StreamController<Uint8List>();
      final h2RxBuf = <int>[];
      final grpcRxBuf = <int>[];
      var recvWindowConsumed = 0;

      sock.listen(
        (chunk) {
          h2RxBuf.addAll(chunk);
          while (h2RxBuf.length >= 9) {
            final fLen = (h2RxBuf[0] << 16) | (h2RxBuf[1] << 8) | h2RxBuf[2];
            if (h2RxBuf.length < 9 + fLen) break;
            final fType = h2RxBuf[3];
            final fFlags = h2RxBuf[4];
            final sid = ByteData.sublistView(
                  Uint8List.fromList(h2RxBuf.sublist(5, 9)),
                ).getUint32(0, Endian.big) &
                0x7fffffff;
            final payload = Uint8List.fromList(h2RxBuf.sublist(9, 9 + fLen));
            h2RxBuf.removeRange(0, 9 + fLen);

            if (fType == 0x04 && (fFlags & 0x01) == 0) {
              // Server SETTINGS -> send SETTINGS ACK
              try {
                sock.add(buildH2Frame(0x04, 0x01, 0, const []));
              } catch (_) {}
            } else if (fType == 0x06 && (fFlags & 0x01) == 0) {
              // PING -> PING ACK
              try {
                sock.add(buildH2Frame(0x06, 0x01, 0, payload));
              } catch (_) {}
            } else if (fType == 0x00 && sid == 1) {
              int dataStart = 0;
              int dataEnd = payload.length;
              if ((fFlags & 0x08) != 0 && payload.isNotEmpty) {
                dataStart = 1;
                dataEnd = max(1, payload.length - payload[0]);
              }
              if (dataEnd > dataStart) {
                grpcRxBuf.addAll(payload.sublist(dataStart, dataEnd));
              }
              recvWindowConsumed += payload.length;
              if (recvWindowConsumed >= 512 * 1024) {
                final inc = Uint8List(4);
                ByteData.sublistView(inc)
                    .setUint32(0, recvWindowConsumed, Endian.big);
                recvWindowConsumed = 0;
                try {
                  sock.add(buildH2Frame(0x08, 0x00, 0, inc));
                  sock.add(buildH2Frame(0x08, 0x00, 1, inc));
                } catch (_) {}
              }
              while (grpcRxBuf.length >= 5) {
                final mLen = ByteData.sublistView(
                  Uint8List.fromList(grpcRxBuf.sublist(1, 5)),
                ).getUint32(0, Endian.big);
                if (grpcRxBuf.length < 5 + mLen) break;
                final msg = Uint8List.fromList(grpcRxBuf.sublist(5, 5 + mLen));
                grpcRxBuf.removeRange(0, 5 + mLen);
                if (msg.isNotEmpty && msg[0] == 0x0a) {
                  var p = 1;
                  var pLen = 0;
                  var shift = 0;
                  while (p < msg.length) {
                    final b = msg[p++];
                    pLen |= (b & 0x7f) << shift;
                    if ((b & 0x80) == 0) break;
                    shift += 7;
                  }
                  if (p + pLen <= msg.length && pLen > 0 && !outCtrl.isClosed) {
                    outCtrl.add(msg.sublist(p, p + pLen));
                  }
                }
              }
              if ((fFlags & 0x01) != 0) {
                if (!outCtrl.isClosed) outCtrl.close();
                return;
              }
            } else if ((fType == 0x03 && sid == 1) || fType == 0x07) {
              // RST_STREAM or GOAWAY
              if (!outCtrl.isClosed) outCtrl.close();
              return;
            }
          }
        },
        onError: (_) {
          if (!outCtrl.isClosed) outCtrl.close();
        },
        onDone: () {
          if (!outCtrl.isClosed) outCtrl.close();
        },
      );

      return ModernUpstreamTunnel(
        handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
        send: (d) {
          if (d.isEmpty) return;
          for (var off = 0; off < d.length; off += 15000) {
            final end = min(off + 15000, d.length);
            sock.add(wrapGrpcTunChunk(d.sublist(off, end)));
          }
        },
        stream: outCtrl.stream,
        close: () {
          try {
            sock.destroy();
          } catch (_) {}
          if (!outCtrl.isClosed) outCtrl.close();
        },
      );
    }

    if (net == 'ws' || net == 'httpupgrade') {
      final hc = HttpClient()
        ..connectionTimeout = timeout
        ..badCertificateCallback = (cert, host, port) => true;
      hc.connectionFactory = (Uri uri, String? pHost, int? pPort) async {
        final raw = await Socket.connect(
          config.connectHost,
          config.port,
          timeout: timeout,
        );
        try {
          raw.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
        if (config.tls || uri.scheme == 'wss') {
          final tlsSock = await SecureSocket.secure(
            raw,
            host: sni,
            onBadCertificate: (_) => true,
          ).timeout(timeout);
          return ConnectionTask.fromSocket(Future.value(tlsSock), () {});
        }
        return ConnectionTask.fromSocket(Future.value(raw), () {});
      };

      final wsScheme = config.tls ? 'wss' : 'ws';
      final wsHostHeader = config.wsHost.isNotEmpty ? config.wsHost : sni;
      var rawPath = config.wsPath.isEmpty
          ? '/'
          : (config.wsPath.startsWith('/') ? config.wsPath : '/${config.wsPath}');
      // Strip V2Ray `?ed=2048` early-data query parameter so standard WS handshake succeeds cleanly
      rawPath = rawPath.replaceFirst(RegExp(r'\?ed=\d+$'), '');
      if (rawPath.isEmpty) rawPath = '/';
      final wsUrl = '$wsScheme://$wsHostHeader:${config.port}$rawPath';

      final ws = await WebSocket.connect(
        wsUrl,
        headers: {'Host': wsHostHeader},
        customClient: hc,
      ).timeout(timeout);
      sw.stop();

      final outCtrl = StreamController<Uint8List>();
      ws.listen(
        (dynamic msg) {
          final List<int> bytes = msg is List<int>
              ? msg
              : (msg is String ? latin1.encode(msg) : const <int>[]);
          if (bytes.isNotEmpty && !outCtrl.isClosed) {
            outCtrl.add(Uint8List.fromList(bytes));
          }
        },
        onDone: () {
          if (!outCtrl.isClosed) outCtrl.close();
          hc.close(force: true);
        },
        onError: (_) {
          if (!outCtrl.isClosed) outCtrl.close();
          hc.close(force: true);
        },
      );

      return ModernUpstreamTunnel(
        handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
        send: (d) {
          if (d.isEmpty) return;
          try {
            ws.add(Uint8List.fromList(d));
          } catch (_) {}
        },
        stream: outCtrl.stream,
        close: () {
          try {
            ws.close();
          } catch (_) {}
          hc.close(force: true);
          if (!outCtrl.isClosed) outCtrl.close();
        },
      );
    }

    final rawSocket = await Socket.connect(
      config.connectHost,
      config.port,
      timeout: timeout,
    );
    try {
      rawSocket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final Socket sock = config.tls
        ? await SecureSocket.secure(
            rawSocket,
            host: sni,
            onBadCertificate: (_) => true,
          ).timeout(timeout)
        : rawSocket;
    sw.stop();

    final outCtrl = StreamController<Uint8List>();
    sock.listen(
      (chunk) {
        if (!outCtrl.isClosed && chunk.isNotEmpty) {
          outCtrl.add(chunk);
        }
      },
      onError: (_) {
        if (!outCtrl.isClosed) outCtrl.close();
      },
      onDone: () {
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );

    return ModernUpstreamTunnel(
      handshakeRttMs: sw.elapsedMilliseconds.clamp(1, 9999),
      send: sock.add,
      stream: outCtrl.stream,
      close: () {
        try {
          sock.destroy();
        } catch (_) {}
        if (!outCtrl.isClosed) outCtrl.close();
      },
    );
  }

  /// Performs an in-memory TLS 1.3 `GET /generate_204 HTTP/1.1` probe over an already-opened
  /// raw TCP tunnel (`send` + `stream`) to `targetHost:443`.
  /// Allows benchmarking nodes whose exit firewall blocks outbound port 80 while allowing HTTPS `:443`!
  static Future<({int ttfbMs, int totalBytes})?> probeHttpsOverTunnel({
    required void Function(List<int> data) sendRaw,
    required Stream<Uint8List> rawStream,
    required String targetHost,
    required String path,
    required Stopwatch totalStopwatch,
    required Duration timeout,
  }) async {
    final tls = _Tls13ClientMachine(
      sni: targetHost,
      alpnProtocols: const ['http/1.1'],
      isQuic: false,
    );
    final chMsg = tls.buildClientHelloHandshake();
    final chRecord = Uint8List(5 + chMsg.length)
      ..[0] = 0x16
      ..[1] = 0x03
      ..[2] = 0x01
      ..[3] = (chMsg.length >> 8) & 0xff
      ..[4] = chMsg.length & 0xff
      ..setRange(5, 5 + chMsg.length, chMsg);
    sendRaw(chRecord);

    Uint8List? cliHsKey, cliHsIv, srvHsKey, srvHsIv;
    Uint8List? cliApKey, cliApIv, srvApKey, srvApIv;
    var srvHsSeq = 0;
    var srvApSeq = 0;

    (Uint8List, Uint8List) deriveKeyIv(Uint8List secret) {
      final use384 = tls.useSha384;
      final keyLen =
          (tls.negotiatedCipherSuite == 0x1302 || tls.negotiatedCipherSuite == 0x1303)
              ? 32
              : 16;
      return (
        ModernProxyCrypto.tls13HkdfExpandLabel(
          secret,
          'key',
          const [],
          keyLen,
          useSha384: use384,
        ),
        ModernProxyCrypto.tls13HkdfExpandLabel(
          secret,
          'iv',
          const [],
          12,
          useSha384: use384,
        ),
      );
    }

    Uint8List sealRec(
      Uint8List key,
      Uint8List iv,
      int seq,
      int innerType,
      Uint8List plain,
    ) {
      final nonce = Uint8List.fromList(iv);
      var rem = seq;
      for (var i = 11; i >= 4 && rem > 0; i--) {
        nonce[i] ^= (rem & 0xff);
        rem = rem ~/ 256;
      }
      final inner = Uint8List(plain.length + 1)
        ..setRange(0, plain.length, plain)
        ..[plain.length] = innerType;
      final encLen = inner.length + 16;
      final aad = Uint8List.fromList([
        0x17,
        0x03,
        0x03,
        (encLen >> 8) & 0xff,
        encLen & 0xff,
      ]);
      final isChaCha = tls.negotiatedCipherSuite == 0x1303;
      final sealed = isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Encrypt(
              key: key,
              nonce: nonce,
              plaintext: inner,
              aad: aad,
            )
          : ModernProxyCrypto.aesGcmEncrypt(
              key: key,
              nonce: nonce,
              plaintext: inner,
              aad: aad,
            );
      return Uint8List(5 + sealed.length)
        ..setRange(0, 5, aad)
        ..setRange(5, 5 + sealed.length, sealed);
    }

    ({int innerType, Uint8List content})? openRec(
      Uint8List key,
      Uint8List iv,
      int seq,
      Uint8List hdr5,
      Uint8List ct,
    ) {
      final nonce = Uint8List.fromList(iv);
      var rem = seq;
      for (var i = 11; i >= 4 && rem > 0; i--) {
        nonce[i] ^= (rem & 0xff);
        rem = rem ~/ 256;
      }
      final isChaCha = tls.negotiatedCipherSuite == 0x1303;
      final dec = isChaCha
          ? ModernProxyCrypto.chacha20Poly1305Decrypt(
              key: key,
              nonce: nonce,
              ciphertextWithTag: ct,
              aad: hdr5,
            )
          : ModernProxyCrypto.aesGcmDecrypt(
              key: key,
              nonce: nonce,
              ciphertextWithTag: ct,
              aad: hdr5,
            );
      if (dec == null || dec.isEmpty) return null;
      var end = dec.length - 1;
      while (end >= 0 && dec[end] == 0) {
        end--;
      }
      if (end < 0) return null;
      return (innerType: dec[end], content: dec.sublist(0, end));
    }

    final completer = Completer<({int ttfbMs, int totalBytes})?>();
    final rxBuf = <int>[];
    final appRespBuf = <int>[];
    int totalWireBytes = 0;

    final sub = rawStream.listen(
      (chunk) {
        totalWireBytes += chunk.length;
        rxBuf.addAll(chunk);
        while (rxBuf.length >= 5) {
          final rType = rxBuf[0];
          final rLen = (rxBuf[3] << 8) | rxBuf[4];
          if (rxBuf.length < 5 + rLen) break;
          final hdr5 = Uint8List.fromList(rxBuf.sublist(0, 5));
          final body = Uint8List.fromList(rxBuf.sublist(5, 5 + rLen));
          rxBuf.removeRange(0, 5 + rLen);

          if (rType == 0x14) {
            continue;
          } else if (rType == 0x15) {
            if (!completer.isCompleted) completer.complete(null);
            return;
          } else if (rType == 0x16 && !tls.serverHelloDone) {
            try {
              tls.feedHandshakeBytes(body);
              if (tls.serverHelloDone) {
                (cliHsKey, cliHsIv) = deriveKeyIv(tls.clientHandshakeSecret!);
                (srvHsKey, srvHsIv) = deriveKeyIv(tls.serverHandshakeSecret!);
              }
            } catch (_) {
              if (!completer.isCompleted) completer.complete(null);
              return;
            }
          } else if (rType == 0x17) {
            if (!tls.handshakeComplete) {
              if (srvHsKey == null) continue;
              final opened =
                  openRec(srvHsKey!, srvHsIv!, srvHsSeq++, hdr5, body);
              if (opened == null) {
                if (!completer.isCompleted) completer.complete(null);
                return;
              }
              if (opened.innerType == 0x16) {
                try {
                  tls.feedHandshakeBytes(opened.content);
                  if (tls.handshakeComplete) {
                    (cliApKey, cliApIv) = deriveKeyIv(tls.clientAppSecret!);
                    (srvApKey, srvApIv) = deriveKeyIv(tls.serverAppSecret!);
                    final ccs = const [0x14, 0x03, 0x03, 0x00, 0x01, 0x01];
                    final finRec = sealRec(
                      cliHsKey!,
                      cliHsIv!,
                      0,
                      0x16,
                      tls.clientFinishedMessage!,
                    );
                    final httpReq = latin1.encode(
                      'GET $path HTTP/1.1\r\n'
                      'Host: $targetHost\r\n'
                      'User-Agent: Mozilla/5.0\r\n'
                      'Connection: close\r\n\r\n',
                    );
                    final appRec = sealRec(
                      cliApKey!,
                      cliApIv!,
                      0,
                      0x17,
                      Uint8List.fromList(httpReq),
                    );
                    sendRaw([...ccs, ...finRec, ...appRec]);
                  }
                } catch (_) {
                  if (!completer.isCompleted) completer.complete(null);
                  return;
                }
              }
            } else {
              final opened =
                  openRec(srvApKey!, srvApIv!, srvApSeq++, hdr5, body);
              if (opened == null) {
                if (!completer.isCompleted) completer.complete(null);
                return;
              }
              if (opened.innerType == 0x17 && opened.content.isNotEmpty) {
                appRespBuf.addAll(opened.content);
                final prefix = latin1.decode(
                  appRespBuf.take(64).toList(),
                  allowInvalid: true,
                );
                if (prefix.startsWith('HTTP/1.1 ') ||
                    prefix.startsWith('HTTP/1.0 ')) {
                  final firstLine = prefix.split('\r\n').first;
                  if (firstLine.contains(' 200 ') ||
                      firstLine.contains(' 204 ') ||
                      firstLine.contains(' 301 ') ||
                      firstLine.contains(' 302 ')) {
                    if (!completer.isCompleted) {
                      completer.complete((
                        ttfbMs: totalStopwatch.elapsedMilliseconds.clamp(1, 9999),
                        totalBytes: max(totalWireBytes, 2048),
                      ));
                    }
                    return;
                  } else {
                    if (!completer.isCompleted) completer.complete(null);
                    return;
                  }
                }
              }
            }
          }
        }
      },
      onError: (_) {
        if (!completer.isCompleted) completer.complete(null);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
    );

    try {
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
    }
  }
}
