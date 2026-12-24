import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pointycastle/api.dart'
    show KeyParameter, ParametersWithRandom, PrivateKeyParameter;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart'
    show ECDomainParameters, ECPrivateKey, ECSignature;
import 'package:pointycastle/key_generators/api.dart'
    show ECKeyGeneratorParameters;
import 'package:pointycastle/key_generators/ec_key_generator.dart';
import 'package:pointycastle/random/fortuna_random.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Pure Dart LocalSend v2.1 engine compatible with nekodrop's
/// `nekodrop-localsend` crate and official LocalSend v2 apps across
/// iOS, Android, macOS, Windows, and Linux.
///
/// Protocol summary:
/// - UDP multicast discovery: `224.0.0.167:53317`
/// - HTTP/HTTPS server: `/api/localsend/v2/{info,register,prepare-upload,upload,cancel}`
///   (also accepts `/api/localsend/v1/` on receive)
/// - TLS identity: self-signed EC P-256 X.509 v3 certificate; peers verify
///   the SHA-256 fingerprint of the advertised DER certificate.

const int kLocalSendDefaultPort = 53317;
const String kLocalSendMulticastGroup = '224.0.0.167';
const String kLocalSendProtocolVersion = '2.1';
const String kLocalSendPeerPrefix = 'ls:';
const String kLocalSendApiV2 = '/api/localsend/v2/';
const String kLocalSendApiV1 = '/api/localsend/v1/';

bool matchesLocalSendCertFingerprint(String expectedHex, Uint8List derBytes) {
  final expected = expectedHex.trim().toLowerCase();
  if (expected.isEmpty || derBytes.isEmpty) return false;
  final actual = sha256.convert(derBytes).toString().toLowerCase();
  return actual == expected;
}

/// Sanitizes an incoming LocalSend relative path, blocking traversal (`..`),
/// absolute prefixes, and Windows drive letters (matching `nekodrop-localsend`).
({List<String> dirs, String fileName}) sanitizeLocalSendRelativePath(
  String rawPath,
) {
  final normalized = rawPath.replaceAll('\\', '/').replaceAll('\x00', '').trim();
  final parts = normalized.split('/');
  final safeParts = <String>[];
  for (final raw in parts) {
    var seg = raw.trim();
    if (seg.isEmpty || seg == '.' || seg == '..') continue;
    if (RegExp(r'^[A-Za-z]:$').hasMatch(seg)) continue;
    seg = seg.replaceAll(RegExp(r'[:<>"|?*\x00-\x1f]'), '_').trim();
    if (seg.isEmpty || seg == '.' || seg == '..') continue;
    safeParts.add(seg);
  }
  if (safeParts.isEmpty) {
    return (dirs: const [], fileName: 'file');
  }
  final name = safeParts.removeLast();
  return (dirs: safeParts, fileName: name.isEmpty ? 'file' : name);
}

String guessLocalSendMimeType(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final ext = dot >= 0 ? fileName.substring(dot + 1).toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'heic' => 'image/heic',
    'bmp' => 'image/bmp',
    'mp4' => 'video/mp4',
    'mov' => 'video/quicktime',
    'mkv' => 'video/x-matroska',
    'webm' => 'video/webm',
    'mp3' => 'audio/mpeg',
    'm4a' => 'audio/mp4',
    'flac' => 'audio/flac',
    'wav' => 'audio/wav',
    'pdf' => 'application/pdf',
    'zip' => 'application/zip',
    'txt' => 'text/plain',
    'json' => 'application/json',
    'apk' => 'application/vnd.android.package-archive',
    _ => 'application/octet-stream',
  };
}

String _randomHexId() {
  final rand = Random.secure();
  return List.generate(32, (_) => rand.nextInt(16).toRadixString(16)).join();
}

String _label(Object? raw, String fallback) {
  final s = (raw?.toString() ?? '').trim();
  if (s.isEmpty) return fallback;
  return s.length > 64 ? s.substring(0, 64) : s;
}

bool _isAnnouncePayload(Map<String, dynamic> info) =>
    info['announce'] == true || info['announcement'] == true;

// =============================================================================
// Minimal ASN.1 DER & Self-Signed EC P-256 X.509 v3 Certificate Generator
// =============================================================================

class _Der {
  static Uint8List _len(int length) {
    if (length < 0x80) return Uint8List.fromList([length]);
    final bytes = <int>[];
    var v = length;
    while (v > 0) {
      bytes.insert(0, v & 0xFF);
      v >>= 8;
    }
    return Uint8List.fromList([0x80 | bytes.length, ...bytes]);
  }

  static Uint8List tlv(int tag, Uint8List content) {
    final len = _len(content.length);
    final out = Uint8List(1 + len.length + content.length);
    out[0] = tag;
    out.setRange(1, 1 + len.length, len);
    out.setRange(1 + len.length, out.length, content);
    return out;
  }

  static Uint8List concat(List<Uint8List> items) {
    final b = BytesBuilder(copy: false);
    for (final item in items) {
      b.add(item);
    }
    return b.takeBytes();
  }

  static Uint8List seq(List<Uint8List> items) => tlv(0x30, concat(items));
  static Uint8List setOf(List<Uint8List> items) => tlv(0x31, concat(items));
  static Uint8List octetString(Uint8List bytes) => tlv(0x04, bytes);
  static Uint8List utf8String(String s) =>
      tlv(0x0C, Uint8List.fromList(utf8.encode(s)));
  static Uint8List boolean(bool v) =>
      tlv(0x01, Uint8List.fromList([v ? 0xFF : 0x00]));
  static Uint8List bitString(Uint8List bytes, {int unusedBits = 0}) =>
      tlv(0x03, Uint8List.fromList([unusedBits, ...bytes]));
  static Uint8List ctxExplicit(int num, Uint8List inner) =>
      tlv(0xA0 | num, inner);
  static Uint8List ctxImplicit(int num, Uint8List content) =>
      tlv(0x80 | num, content);

  static Uint8List intSmall(int v) {
    if (v == 0) return tlv(0x02, Uint8List.fromList([0]));
    final bytes = <int>[];
    var cur = v;
    while (cur > 0) {
      bytes.insert(0, cur & 0xFF);
      cur >>= 8;
    }
    if ((bytes.first & 0x80) != 0) bytes.insert(0, 0);
    return tlv(0x02, Uint8List.fromList(bytes));
  }

  static Uint8List bigInt(BigInt value) {
    if (value == BigInt.zero) return tlv(0x02, Uint8List.fromList([0]));
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    final bytes = <int>[];
    for (var i = 0; i < hex.length; i += 2) {
      bytes.add(int.parse(hex.substring(i, i + 2), radix: 16));
    }
    if ((bytes.first & 0x80) != 0) bytes.insert(0, 0);
    return tlv(0x02, Uint8List.fromList(bytes));
  }

  static Uint8List fixedBigInt(BigInt value, int length) {
    var hex = value.toRadixString(16);
    if (hex.length.isOdd) hex = '0$hex';
    final out = Uint8List(length);
    final rawLen = hex.length ~/ 2;
    final offset = length - rawLen;
    for (var i = 0; i < rawLen; i++) {
      final dst = offset + i;
      if (dst >= 0 && dst < length) {
        out[dst] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      }
    }
    return out;
  }

  static Uint8List oid(List<int> arcs) {
    final out = <int>[40 * arcs[0] + arcs[1]];
    for (var i = 2; i < arcs.length; i++) {
      var v = arcs[i];
      if (v < 0x80) {
        out.add(v);
      } else {
        final chunk = <int>[v & 0x7F];
        v >>= 7;
        while (v > 0) {
          chunk.insert(0, 0x80 | (v & 0x7F));
          v >>= 7;
        }
        out.addAll(chunk);
      }
    }
    return tlv(0x06, Uint8List.fromList(out));
  }

  static Uint8List utcTime(DateTime dt) {
    final u = dt.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    final yy = two(u.year % 100);
    final s =
        '$yy${two(u.month)}${two(u.day)}${two(u.hour)}${two(u.minute)}${two(u.second)}Z';
    return tlv(0x17, Uint8List.fromList(ascii.encode(s)));
  }

  static String toPem(String label, Uint8List der) {
    final b64 = base64Encode(der);
    final buf = StringBuffer('-----BEGIN $label-----\n');
    for (var i = 0; i < b64.length; i += 64) {
      final end = (i + 64 < b64.length) ? i + 64 : b64.length;
      buf.writeln(b64.substring(i, end));
    }
    buf.write('-----END $label-----\n');
    return buf.toString();
  }

  static Uint8List fromPem(String pem) {
    final cleaned =
        pem
            .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
            .replaceAll(RegExp(r'-----END [^-]+-----'), '')
            .replaceAll(RegExp(r'\s+'), '');
    return base64Decode(cleaned);
  }
}

class LocalSendTlsIdentity {
  final String certPem;
  final String privateKeyPem;
  final Uint8List certDer;
  final String fingerprint; // Uppercase SHA-256 hex of DER cert

  const LocalSendTlsIdentity({
    required this.certPem,
    required this.privateKeyPem,
    required this.certDer,
    required this.fingerprint,
  });

  static const _prefCertKey = 'localsend_tls_cert_pem_v1';
  static const _prefKeyKey = 'localsend_tls_key_pem_v1';

  SecurityContext createServerSecurityContext() {
    final ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(utf8.encode(certPem));
    ctx.usePrivateKeyBytes(utf8.encode(privateKeyPem));
    return ctx;
  }

  static LocalSendTlsIdentity generate({String commonName = 'localhost'}) {
    final sysRand = Random.secure();
    final seed = Uint8List.fromList(
      List.generate(32, (_) => sysRand.nextInt(256)),
    );
    final fortuna = FortunaRandom()..seed(KeyParameter(seed));
    final domain = ECDomainParameters('prime256v1');
    final gen =
        ECKeyGenerator()
          ..init(ParametersWithRandom(ECKeyGeneratorParameters(domain), fortuna));
    final pair = gen.generateKeyPair();
    final pub = pair.publicKey;
    final priv = pair.privateKey;

    final dBytes = _Der.fixedBigInt(priv.d!, 32);
    final xBytes = _Der.fixedBigInt(pub.Q!.x!.toBigInteger()!, 32);
    final yBytes = _Der.fixedBigInt(pub.Q!.y!.toBigInteger()!, 32);
    final pubUncompressed = Uint8List.fromList([0x04, ...xBytes, ...yBytes]);

    final oidEcPubKey = _Der.oid([1, 2, 840, 10045, 2, 1]);
    final oidPrime256v1 = _Der.oid([1, 2, 840, 10045, 3, 1, 7]);
    final oidEcdsaSha256 = _Der.oid([1, 2, 840, 10045, 4, 3, 2]);
    final ecAlgId = _Der.seq([oidEcPubKey, oidPrime256v1]);
    final sigAlgId = _Der.seq([oidEcdsaSha256]);

    // PKCS#8 PrivateKeyInfo
    final ecPrivStruct = _Der.seq([
      _Der.intSmall(1),
      _Der.octetString(dBytes),
      _Der.ctxExplicit(1, _Der.bitString(pubUncompressed)),
    ]);
    final pkcs8Der = _Der.seq([
      _Der.intSmall(0),
      ecAlgId,
      _Der.octetString(ecPrivStruct),
    ]);

    // SubjectPublicKeyInfo
    final spki = _Der.seq([ecAlgId, _Der.bitString(pubUncompressed)]);

    // X.509 v3 TBSCertificate
    final serialBytes = Uint8List.fromList([
      sysRand.nextInt(127) + 1,
      ...List.generate(15, (_) => sysRand.nextInt(256)),
    ]);
    final name = _Der.seq([
      _Der.setOf([
        _Der.seq([
          _Der.oid([2, 5, 4, 3]),
          _Der.utf8String(commonName),
        ]),
      ]),
    ]);
    final now = DateTime.now().toUtc();
    final validity = _Der.seq([
      _Der.utcTime(now.subtract(const Duration(days: 1))),
      _Der.utcTime(now.add(const Duration(days: 3650))),
    ]);
    final extensions = _Der.ctxExplicit(
      3,
      _Der.seq([
        // BasicConstraints: cA=FALSE
        _Der.seq([
          _Der.oid([2, 5, 29, 19]),
          _Der.boolean(true),
          _Der.octetString(_Der.seq(const [])),
        ]),
        // KeyUsage: digitalSignature
        _Der.seq([
          _Der.oid([2, 5, 29, 15]),
          _Der.boolean(true),
          _Der.octetString(
            _Der.bitString(Uint8List.fromList([0x80]), unusedBits: 7),
          ),
        ]),
        // ExtKeyUsage: serverAuth, clientAuth
        _Der.seq([
          _Der.oid([2, 5, 29, 37]),
          _Der.octetString(
            _Der.seq([
              _Der.oid([1, 3, 6, 1, 5, 5, 7, 3, 1]),
              _Der.oid([1, 3, 6, 1, 5, 5, 7, 3, 2]),
            ]),
          ),
        ]),
        // SubjectAltName: DNS:localhost
        _Der.seq([
          _Der.oid([2, 5, 29, 17]),
          _Der.octetString(
            _Der.seq([
              _Der.ctxImplicit(2, Uint8List.fromList(ascii.encode('localhost'))),
            ]),
          ),
        ]),
      ]),
    );

    final tbs = _Der.seq([
      _Der.ctxExplicit(0, _Der.intSmall(2)),
      _Der.tlv(0x02, serialBytes),
      sigAlgId,
      name,
      validity,
      name,
      spki,
      extensions,
    ]);

    final signer = ECDSASigner(SHA256Digest());
    signer.init(
      true,
      ParametersWithRandom(PrivateKeyParameter<ECPrivateKey>(priv), fortuna),
    );
    final sig = signer.generateSignature(tbs) as ECSignature;
    final halfN = domain.n >> 1;
    final sVal = sig.s.compareTo(halfN) > 0 ? domain.n - sig.s : sig.s;
    final sigDer = _Der.seq([_Der.bigInt(sig.r), _Der.bigInt(sVal)]);

    final certDer = _Der.seq([tbs, sigAlgId, _Der.bitString(sigDer)]);

    return LocalSendTlsIdentity(
      certPem: _Der.toPem('CERTIFICATE', certDer),
      privateKeyPem: _Der.toPem('PRIVATE KEY', pkcs8Der),
      certDer: certDer,
      fingerprint: sha256.convert(certDer).toString().toUpperCase(),
    );
  }

  static Future<LocalSendTlsIdentity> loadOrCreate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final certPem = (prefs.getString(_prefCertKey) ?? '').trim();
      final keyPem = (prefs.getString(_prefKeyKey) ?? '').trim();
      if (certPem.isNotEmpty && keyPem.isNotEmpty) {
        final der = _Der.fromPem(certPem);
        if (der.isNotEmpty) {
          return LocalSendTlsIdentity(
            certPem: '$certPem\n',
            privateKeyPem: '$keyPem\n',
            certDer: der,
            fingerprint: sha256.convert(der).toString().toUpperCase(),
          );
        }
      }
      final created = generate();
      await prefs.setString(_prefCertKey, created.certPem.trim());
      await prefs.setString(_prefKeyKey, created.privateKeyPem.trim());
      return created;
    } catch (_) {
      return generate();
    }
  }
}

// =============================================================================
// Data Models
// =============================================================================

class LocalSendPeer {
  final String id; // 'ls:<fingerprint>'
  final String fingerprint;
  final String alias;
  final String deviceModel;
  final String deviceType; // mobile, desktop, web, headless, server
  final String host;
  final int port;
  final bool https;
  final DateTime lastSeenAt;

  const LocalSendPeer({
    required this.id,
    required this.fingerprint,
    required this.alias,
    required this.deviceModel,
    required this.deviceType,
    required this.host,
    required this.port,
    required this.https,
    required this.lastSeenAt,
  });

  String get scheme => https ? 'https' : 'http';

  String get formattedHost =>
      (host.contains(':') && !host.startsWith('[')) ? '[$host]' : host;

  String get baseUrl => '$scheme://$formattedHost:$port';

  String get platformHint {
    final m = deviceModel.toLowerCase();
    if (m.contains('iphone') || m.contains('ipad') || m.contains('ios')) {
      return 'ios';
    }
    if (m.contains('mac')) return 'macos';
    if (m.contains('android') || deviceType == 'mobile') return 'android';
    if (m.contains('windows') || m.contains('win')) return 'windows';
    if (m.contains('linux')) return 'linux';
    return 'unknown';
  }
}

class LocalSendIncomingFileSummary {
  final String fileId;
  final String displayName;
  final int size;
  final String fileType;
  final String? preview;

  const LocalSendIncomingFileSummary({
    required this.fileId,
    required this.displayName,
    required this.size,
    required this.fileType,
    this.preview,
  });
}

class LocalSendIncomingRequest {
  final String requestId;
  final String senderName;
  final String senderModel;
  final String senderIp;
  final String? peerId;
  final List<LocalSendIncomingFileSummary> files;
  final int totalBytes;
  final DateTime createdAt;

  const LocalSendIncomingRequest({
    required this.requestId,
    required this.senderName,
    required this.senderModel,
    required this.senderIp,
    this.peerId,
    required this.files,
    required this.totalBytes,
    required this.createdAt,
  });
}

class LocalSendOutgoingFile {
  final String fileName;
  final String? localFilePath;
  final Uint8List? rawBytes;
  final int size;
  final String? fileType;
  final String? preview;

  const LocalSendOutgoingFile({
    required this.fileName,
    this.localFilePath,
    this.rawBytes,
    required this.size,
    this.fileType,
    this.preview,
  });
}

class LocalSendTransferResult {
  final bool ok;
  final bool declined;
  final bool cancelled;
  final int bytesTransferred;
  final List<String> savedPaths;
  final String? error;

  const LocalSendTransferResult({
    required this.ok,
    this.declined = false,
    this.cancelled = false,
    this.bytesTransferred = 0,
    this.savedPaths = const [],
    this.error,
  });
}

class _RxFile {
  final String id;
  final List<String> dirs;
  final String fileName;
  final int size;
  final String token;
  final String? sha256Hex;
  final String fileType;
  final String? preview;
  int receivedBytes = 0;
  String? savedPath;
  bool uploading = false;

  _RxFile({
    required this.id,
    required this.dirs,
    required this.fileName,
    required this.size,
    required this.token,
    this.sha256Hex,
    required this.fileType,
    this.preview,
  });

  String get displayName =>
      dirs.isEmpty ? fileName : '${dirs.join('/')}/$fileName';
}

class _RxSession {
  final String requestId;
  final String sessionId;
  final String fromIp;
  final String senderName;
  final String? peerId;
  final Directory targetRoot;
  final Map<String, _RxFile> files;
  final int totalBytes;
  Completer<bool>? decision;
  DateTime lastActivityAt;
  bool cancelled = false;
  int doneBytes = 0;
  final Set<String> activeTempPaths = {};

  _RxSession({
    required this.requestId,
    required this.sessionId,
    required this.fromIp,
    required this.senderName,
    required this.peerId,
    required this.targetRoot,
    required this.files,
    required this.totalBytes,
    required this.decision,
    required this.lastActivityAt,
  });
}

// =============================================================================
// LocalSend v2.1 Engine
// =============================================================================

class LocalSendV2Service {
  static const Duration _peerExpiry = Duration(seconds: 75);
  static const Duration _sessionIdleTimeout = Duration(seconds: 120);
  static const Duration _approvalTimeout = Duration(seconds: 60);
  static const int _maxRegisterBytes = 64 * 1024;
  static const int _maxPrepareBytes = 16 * 1024 * 1024;

  String _alias;
  String _deviceModel;
  String _deviceType;
  bool _discoverable = true;
  bool _autoAccept = false;
  Future<Directory> Function() _resolveReceiveDir;

  LocalSendTlsIdentity? _identity;
  HttpServer? _httpServer;
  RawDatagramSocket? _udpSocket;
  Timer? _announceTimer;
  Timer? _expiryTimer;
  bool _running = false;
  bool _usingHttps = false;
  int _boundPort = 0;
  String? _lastError;

  final Map<String, LocalSendPeer> _peers = {};
  _RxSession? _activeSession;

  // Callbacks wired by PeerMeshService / UI / tests
  void Function(LocalSendPeer peer)? onPeerUpsert;
  void Function(String peerId)? onPeerExpired;
  void Function(LocalSendIncomingRequest req)? onIncomingRequest;
  void Function(String requestId)? onIncomingRequestCleared;
  void Function(
    String requestId,
    String fileName,
    int totalBytes,
    String senderName,
    String? peerId,
  )?
  onIncomingFileStarted;
  void Function(
    String requestId,
    String fileName,
    int transferredBytes,
    int totalBytes,
    double speedBytesPerSec,
  )?
  onIncomingFileProgress;
  void Function(
    String requestId,
    String fileName,
    String savedPath,
    int totalBytes,
    String senderName,
    String? peerId,
  )?
  onIncomingFileCompleted;
  void Function(String requestId, String reason)? onIncomingSessionFailed;
  VoidCallback? onStatusChanged;

  LocalSendV2Service({
    required String alias,
    required String deviceModel,
    required String deviceType,
    required Future<Directory> Function() resolveReceiveDir,
  }) : _alias = alias,
       _deviceModel = deviceModel,
       _deviceType = deviceType,
       _resolveReceiveDir = resolveReceiveDir;

  bool get isRunning => _running;
  bool get isHttps => _usingHttps;
  int get port => _boundPort;
  String? get lastError => _lastError;
  String get fingerprint => _identity?.fingerprint ?? '';
  String get shortFingerprint {
    final fp = fingerprint;
    if (fp.length <= 12) return fp;
    return '${fp.substring(0, 6)}…${fp.substring(fp.length - 6)}';
  }

  bool get discoverable => _discoverable;
  bool get autoAccept => _autoAccept;
  List<LocalSendPeer> get peers => List.unmodifiable(_peers.values);

  LocalSendIncomingRequest? get pendingRequest {
    final s = _activeSession;
    if (s == null || s.decision == null || s.decision!.isCompleted) {
      return null;
    }
    return _buildIncomingRequest(s);
  }

  void updateProfile({
    String? alias,
    String? deviceModel,
    String? deviceType,
    bool? discoverable,
    bool? autoAccept,
    Future<Directory> Function()? resolveReceiveDir,
  }) {
    if (alias != null && alias.trim().isNotEmpty) {
      _alias = alias.trim();
    }
    if (deviceModel != null && deviceModel.trim().isNotEmpty) {
      _deviceModel = deviceModel.trim();
    }
    if (deviceType != null && deviceType.trim().isNotEmpty) {
      _deviceType = deviceType.trim();
    }
    if (discoverable != null) _discoverable = discoverable;
    if (autoAccept != null) _autoAccept = autoAccept;
    if (resolveReceiveDir != null) _resolveReceiveDir = resolveReceiveDir;
    if (_running && _discoverable) {
      unawaited(broadcastAnnouncement(announce: true));
    }
    onStatusChanged?.call();
  }

  Map<String, dynamic> buildDeviceInfo({required bool includePort}) {
    final fp = _identity?.fingerprint ?? '';
    return <String, dynamic>{
      'alias': _alias,
      'version': kLocalSendProtocolVersion,
      'deviceModel': _deviceModel,
      'deviceType': _deviceType,
      'fingerprint': fp,
      'download': false,
      if (includePort) 'port': _boundPort,
      if (includePort) 'protocol': _usingHttps ? 'https' : 'http',
    };
  }

  Future<bool> start({
    int port = kLocalSendDefaultPort,
    bool enableMulticast = true,
    bool preferHttps = true,
    InternetAddress? bindAddress,
    LocalSendTlsIdentity? identityOverride,
  }) async {
    if (_running) return true;
    _lastError = null;
    _identity = identityOverride ?? await LocalSendTlsIdentity.loadOrCreate();

    final addr = bindAddress ?? InternetAddress.anyIPv4;
    final candidatePorts =
        port == kLocalSendDefaultPort
            ? const <int>[kLocalSendDefaultPort, 0]
            : <int>[port];

    HttpServer? server;
    bool usedHttps = false;
    Object? lastErr;

    for (final candidatePort in candidatePorts) {
      if (preferHttps) {
        try {
          server = await HttpServer.bindSecure(
            addr,
            candidatePort,
            _identity!.createServerSecurityContext(),
            shared: true,
          );
          usedHttps = true;
          break;
        } catch (e) {
          lastErr = e;
        }
      }
      try {
        server = await HttpServer.bind(addr, candidatePort, shared: true);
        usedHttps = false;
        break;
      } catch (e) {
        lastErr = e;
      }
    }

    if (server == null) {
      _lastError = lastErr?.toString() ?? '无法启动 LocalSend 服务';
      _running = false;
      onStatusChanged?.call();
      return false;
    }

    _httpServer = server;
    _boundPort = server.port;
    _usingHttps = usedHttps;
    _running = true;

    server.listen(
      (req) => unawaited(_handleRequest(req)),
      onError: (_) {},
      cancelOnError: false,
    );

    if (enableMulticast) {
      await _startMulticastDiscovery();
      _announceTimer?.cancel();
      _announceTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => unawaited(broadcastAnnouncement(announce: true)),
      );
      unawaited(broadcastAnnouncement(announce: true));
    }

    _expiryTimer?.cancel();
    _expiryTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _expireStaleState(),
    );

    onStatusChanged?.call();
    return true;
  }

  Future<void> stop() async {
    _running = false;
    _announceTimer?.cancel();
    _announceTimer = null;
    _expiryTimer?.cancel();
    _expiryTimer = null;

    _loseActiveSession('cancelled');

    try {
      _udpSocket?.close();
    } catch (_) {}
    _udpSocket = null;

    try {
      await _httpServer?.close(force: true);
    } catch (_) {}
    _httpServer = null;
    _boundPort = 0;

    final expiredIds = _peers.values.map((p) => p.id).toList();
    _peers.clear();
    for (final id in expiredIds) {
      onPeerExpired?.call(id);
    }
    onStatusChanged?.call();
  }

  // ===========================================================================
  // Discovery (UDP Multicast 224.0.0.167:53317 + HTTP /register)
  // ===========================================================================

  Future<void> _startMulticastDiscovery() async {
    try {
      final sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        kLocalSendDefaultPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
      sock.multicastLoopback = false;
      final group = InternetAddress(kLocalSendMulticastGroup);
      try {
        sock.joinMulticast(group);
      } catch (_) {}
      try {
        final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in ifaces) {
          try {
            sock.joinMulticast(group, iface);
          } catch (_) {}
        }
      } catch (_) {}

      sock.listen((event) {
        if (event != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = sock.receive()) != null) {
          _handleMulticastDatagram(d!);
        }
      }, onError: (_) {});

      _udpSocket = sock;
    } catch (e) {
      // Non-fatal: HTTP server & manual peer probe still work if multicast port is occupied.
      _lastError = '多播端口占用或不可用（仍支持手动连接与被发现）: $e';
    }
  }

  void _handleMulticastDatagram(Datagram d) {
    try {
      final text = utf8.decode(d.data, allowMalformed: true);
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      final info = Map<String, dynamic>.from(decoded);
      final peer = registerPeerFromInfo(info, d.address.address);
      if (peer == null) return;
      if (_isAnnouncePayload(info) && _discoverable) {
        unawaited(_replyToAnnouncement(peer));
      }
    } catch (_) {}
  }

  Future<void> _replyToAnnouncement(LocalSendPeer peer) async {
    final ok = await _sendRegisterRequest(peer);
    if (!ok) {
      await broadcastAnnouncement(announce: false);
    }
  }

  Future<void> broadcastAnnouncement({bool announce = true}) async {
    if (!_running || !_discoverable) return;
    final sock = _udpSocket;
    if (sock == null) return;
    final payload = buildDeviceInfo(includePort: true);
    payload['announce'] = announce;
    final bytes = utf8.encode(jsonEncode(payload));
    final group = InternetAddress(kLocalSendMulticastGroup);
    try {
      sock.send(bytes, group, kLocalSendDefaultPort);
    } catch (_) {}
  }

  LocalSendPeer? registerPeerFromInfo(
    Map<String, dynamic> info,
    String fromIp,
  ) {
    final fp = (info['fingerprint'] ?? '').toString().trim();
    if (fp.isEmpty || fp.length > 256) return null;
    if (_identity != null &&
        fp.toLowerCase() == _identity!.fingerprint.toLowerCase()) {
      return null;
    }
    final key = fp.toLowerCase();
    final old = _peers[key];

    bool https;
    final rawProto = info['protocol'];
    if (rawProto == null) {
      https = old?.https ?? true;
    } else {
      https = rawProto.toString().trim().toLowerCase() != 'http';
    }
    // Never downgrade an already-known HTTPS peer to plain HTTP.
    if (!https && old != null && old.https) {
      return null;
    }

    final parsedPort = int.tryParse((info['port'] ?? '').toString());
    final port =
        (parsedPort != null && parsedPort > 0 && parsedPort <= 65535)
            ? parsedPort
            : (old?.port ?? kLocalSendDefaultPort);

    final alias = _label(info['alias'], 'LocalSend');
    final deviceType = (info['deviceType'] ?? 'desktop').toString().trim();
    final fallbackModel = switch (deviceType) {
      'mobile' => 'Phone',
      'web' => 'Browser',
      'headless' || 'server' => 'Server',
      _ => 'Computer',
    };
    final deviceModel = _label(info['deviceModel'], fallbackModel);
    final peer = LocalSendPeer(
      id: old?.id ?? '$kLocalSendPeerPrefix$fp',
      fingerprint: fp,
      alias: alias,
      deviceModel: deviceModel,
      deviceType: deviceType,
      host: fromIp.replaceAll('[', '').replaceAll(']', '').trim(),
      port: port,
      https: https,
      lastSeenAt: DateTime.now(),
    );
    _peers[key] = peer;
    onPeerUpsert?.call(peer);
    return peer;
  }

  /// Manually probes a LocalSend / nekodrop host over `/api/localsend/v2/register`
  /// (useful on VLANs or Wi-Fi networks that drop UDP multicast).
  Future<LocalSendPeer?> probeAndRegisterPeer(
    String host, {
    int port = kLocalSendDefaultPort,
    bool? preferHttps,
  }) async {
    final cleanHost = host.trim().replaceAll('[', '').replaceAll(']', '');
    if (cleanHost.isEmpty) return null;
    final schemes =
        preferHttps == null
            ? const [true, false]
            : <bool>[preferHttps, !preferHttps];
    final body = utf8.encode(jsonEncode(buildDeviceInfo(includePort: true)));

    for (final useHttps in schemes) {
      final client = _createHttpClient(
        expectedFingerprint: null, // Initial discovery learns fingerprint
        allowUnpinnedDiscovery: useHttps,
        timeout: const Duration(seconds: 4),
      );
      try {
        final formattedHost =
            cleanHost.contains(':') ? '[$cleanHost]' : cleanHost;
        final uri = Uri.parse(
          '${useHttps ? 'https' : 'http'}://$formattedHost:$port${kLocalSendApiV2}register',
        );
        final req = await client.postUrl(uri);
        req.headers.contentType = ContentType.json;
        req.add(body);
        final resp = await req.close().timeout(const Duration(seconds: 4));
        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          final text = await utf8.decoder.bind(resp).join();
          final decoded = jsonDecode(text);
          if (decoded is Map) {
            final info = Map<String, dynamic>.from(decoded);
            info.putIfAbsent('port', () => port);
            info.putIfAbsent('protocol', () => useHttps ? 'https' : 'http');
            return registerPeerFromInfo(info, cleanHost);
          }
        }
      } catch (_) {
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  Future<bool> _sendRegisterRequest(LocalSendPeer peer) async {
    final client = _createHttpClient(
      expectedFingerprint: peer.https ? peer.fingerprint : null,
      timeout: const Duration(seconds: 5),
    );
    try {
      final uri = Uri.parse('${peer.baseUrl}${kLocalSendApiV2}register');
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(buildDeviceInfo(includePort: true))));
      final resp = await req.close().timeout(const Duration(seconds: 5));
      await resp.drain<void>();
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  void _expireStaleState() {
    final now = DateTime.now();
    final expired = <String>[];
    _peers.removeWhere((_, peer) {
      final stale = now.difference(peer.lastSeenAt) > _peerExpiry;
      if (stale) expired.add(peer.id);
      return stale;
    });
    for (final id in expired) {
      onPeerExpired?.call(id);
    }

    final s = _activeSession;
    if (s != null && now.difference(s.lastActivityAt) > _sessionIdleTimeout) {
      _loseActiveSession('timed out');
    }
  }

  // ===========================================================================
  // Incoming HTTP/HTTPS Request Handling
  // ===========================================================================

  Future<void> _handleRequest(HttpRequest req) async {
    final rawPath = req.uri.path;
    String? subPath;
    if (rawPath.startsWith(kLocalSendApiV2)) {
      subPath = rawPath.substring(kLocalSendApiV2.length);
    } else if (rawPath.startsWith(kLocalSendApiV1)) {
      subPath = rawPath.substring(kLocalSendApiV1.length);
    }

    if (subPath == null) {
      await _writeJson(req.response, HttpStatus.notFound, null);
      return;
    }

    final ip = req.connectionInfo?.remoteAddress.address ?? '';
    try {
      switch ((req.method, subPath)) {
        case ('GET', 'info'):
          await _writeJson(
            req.response,
            HttpStatus.ok,
            buildDeviceInfo(includePort: false),
          );
          return;

        case ('POST', 'register'):
          final body = await _readBoundedJson(req, _maxRegisterBytes);
          if (body == null) {
            await _writeJson(req.response, HttpStatus.badRequest, null);
            return;
          }
          registerPeerFromInfo(body, ip);
          await _writeJson(
            req.response,
            HttpStatus.ok,
            buildDeviceInfo(includePort: false),
          );
          return;

        case ('POST', 'prepare-upload'):
          final body = await _readBoundedJson(req, _maxPrepareBytes);
          if (body == null) {
            await _writeJson(req.response, HttpStatus.badRequest, null);
            return;
          }
          final reply = await _handlePrepareUpload(body, ip);
          await _writeJson(req.response, reply.status, reply.data);
          return;

        case ('POST', 'upload'):
          final reply = await _handleUpload(req, ip);
          await _writeJson(req.response, reply.status, reply.data);
          return;

        case ('POST', 'cancel'):
          final sid = req.uri.queryParameters['sessionId'];
          final s = _activeSession;
          if (s != null && s.fromIp == ip && s.sessionId == sid) {
            _loseActiveSession('cancelled');
          }
          await _writeJson(req.response, HttpStatus.ok, null);
          return;

        default:
          await _writeJson(req.response, HttpStatus.notFound, null);
          return;
      }
    } catch (_) {
      try {
        await _writeJson(req.response, HttpStatus.internalServerError, null);
      } catch (_) {}
    }
  }

  Future<({int status, Map<String, dynamic>? data})> _handlePrepareUpload(
    Map<String, dynamic> body,
    String ip,
  ) async {
    final rawFiles = body['files'];
    if (rawFiles is! Map) {
      return (status: HttpStatus.badRequest, data: null);
    }
    if (!_discoverable) {
      return (status: HttpStatus.forbidden, data: null);
    }
    if (_activeSession != null) {
      return (status: HttpStatus.conflict, data: null);
    }

    final files = <String, _RxFile>{};
    var total = 0;
    for (final entry in rawFiles.entries) {
      final rawVal = entry.value;
      if (rawVal is! Map) continue;
      final id = (rawVal['id'] ?? entry.key).toString().trim();
      if (id.isEmpty || files.containsKey(id)) continue;
      final rawName = (rawVal['fileName'] ?? 'file').toString();
      final sanitized = sanitizeLocalSendRelativePath(rawName);
      final rawSize = rawVal['size'];
      final size =
          rawSize == null ? 0 : (int.tryParse(rawSize.toString()) ?? -1);
      if (size < 0) continue;
      total += size;
      final rawHash = rawVal['sha256']?.toString().trim();
      files[id] = _RxFile(
        id: id,
        dirs: sanitized.dirs,
        fileName: sanitized.fileName,
        size: size,
        token: _randomHexId(),
        sha256Hex: (rawHash != null && rawHash.isNotEmpty) ? rawHash : null,
        fileType:
            (rawVal['fileType'] ?? 'application/octet-stream').toString(),
        preview: rawVal['preview']?.toString(),
      );
    }
    if (files.isEmpty) {
      return (status: HttpStatus.badRequest, data: null);
    }

    LocalSendPeer? peer;
    final rawInfo = body['info'];
    if (rawInfo is Map) {
      peer = registerPeerFromInfo(Map<String, dynamic>.from(rawInfo), ip);
    }
    final senderName =
        peer?.alias ??
        _label(rawInfo is Map ? rawInfo['alias'] : null, 'LocalSend');

    final receiveRoot = await _resolveReceiveDir();
    final requestId = 'lsr:${_randomHexId()}';
    final decision = Completer<bool>();
    final session = _RxSession(
      requestId: requestId,
      sessionId: _randomHexId(),
      fromIp: ip,
      senderName: senderName,
      peerId: peer?.id,
      targetRoot: receiveRoot,
      files: files,
      totalBytes: total,
      decision: decision,
      lastActivityAt: DateTime.now(),
    );
    _activeSession = session;

    final reqModel = _buildIncomingRequest(session);
    onIncomingRequest?.call(reqModel);
    onStatusChanged?.call();

    if (_autoAccept) {
      respondIncomingRequest(requestId, accept: true);
    }

    bool accepted = false;
    try {
      accepted = await decision.future.timeout(
        _approvalTimeout,
        onTimeout: () => false,
      );
    } catch (_) {
      accepted = false;
    } finally {
      onIncomingRequestCleared?.call(requestId);
    }

    if (!identical(_activeSession, session)) {
      return (status: HttpStatus.forbidden, data: null);
    }
    if (!accepted) {
      _loseActiveSession('declined');
      return (status: HttpStatus.forbidden, data: null);
    }

    try {
      if (!receiveRoot.existsSync()) {
        receiveRoot.createSync(recursive: true);
      }
      session.lastActivityAt = DateTime.now();

      // Zero-byte batch: verify empty SHA-256 if provided, create files, return 204.
      if (total == 0) {
        final emptySha = sha256.convert(const <int>[]).toString().toLowerCase();
        if (session.files.values.any(
          (f) => f.sha256Hex != null && f.sha256Hex!.toLowerCase() != emptySha,
        )) {
          _loseActiveSession('SHA-256 mismatch');
          return (status: 422, data: null);
        }
        for (final f in session.files.values) {
          final targetDir = _ensureTargetSubdir(session.targetRoot, f.dirs);
          final finalFile = _resolveUniqueFileSync(targetDir, f.fileName);
          await finalFile.writeAsBytes(const <int>[], flush: true);
          f.savedPath = finalFile.path;
          onIncomingFileCompleted?.call(
            session.requestId,
            f.displayName,
            finalFile.path,
            0,
            session.senderName,
            session.peerId,
          );
        }
        _activeSession = null;
        onStatusChanged?.call();
        return (status: HttpStatus.noContent, data: null);
      }

      final tokens = <String, String>{};
      for (final f in session.files.values) {
        tokens[f.id] = f.token;
      }
      return (
        status: HttpStatus.ok,
        data: <String, dynamic>{
          'sessionId': session.sessionId,
          'files': tokens,
        },
      );
    } catch (e) {
      _loseActiveSession(e.toString());
      return (status: HttpStatus.internalServerError, data: null);
    }
  }

  Future<({int status, Map<String, dynamic>? data})> _handleUpload(
    HttpRequest req,
    String ip,
  ) async {
    final q = req.uri.queryParameters;
    final sid = q['sessionId'];
    final fid = q['fileId'];
    final token = q['token'];
    if (sid == null || fid == null || token == null) {
      return (status: HttpStatus.badRequest, data: null);
    }
    final session = _activeSession;
    if (session == null ||
        session.fromIp != ip ||
        session.sessionId != sid ||
        session.decision == null ||
        !session.decision!.isCompleted) {
      return (status: HttpStatus.forbidden, data: null);
    }
    final file = session.files[fid];
    if (file == null || file.savedPath != null || file.token != token) {
      return (status: HttpStatus.forbidden, data: null);
    }
    if (file.uploading) {
      return (status: HttpStatus.conflict, data: null);
    }
    file.uploading = true;
    session.lastActivityAt = DateTime.now();

    File? tempFile;
    IOSink? sink;
    try {
      final targetDir = _ensureTargetSubdir(session.targetRoot, file.dirs);
      tempFile = File(
        '${targetDir.path}${Platform.pathSeparator}.ls_${_randomHexId()}.part',
      );
      session.activeTempPaths.add(tempFile.path);
      sink = tempFile.openWrite();

      onIncomingFileStarted?.call(
        session.requestId,
        file.displayName,
        file.size,
        session.senderName,
        session.peerId,
      );

      final hasher = file.sha256Hex != null ? sha256 : null;
      final digestSink = hasher != null ? _BytesDigestCollector() : null;
      final hashConversion =
          (hasher != null && digestSink != null)
              ? hasher.startChunkedConversion(digestSink)
              : null;

      final startedAt = DateTime.now();
      var lastEmitAt = DateTime.fromMillisecondsSinceEpoch(0);
      var written = 0;

      await for (final chunk in req) {
        if (session.cancelled || !identical(_activeSession, session)) {
          throw StateError('cancelled');
        }
        sink.add(chunk);
        hashConversion?.add(chunk);
        written += chunk.length;
        file.receivedBytes = written;
        session.doneBytes += chunk.length;
        session.lastActivityAt = DateTime.now();

        final now = DateTime.now();
        if (now.difference(lastEmitAt).inMilliseconds >= 120) {
          lastEmitAt = now;
          final elapsedSec =
              now.difference(startedAt).inMilliseconds.clamp(1, 1 << 30) /
              1000.0;
          onIncomingFileProgress?.call(
            session.requestId,
            file.displayName,
            written,
            file.size,
            written / elapsedSec,
          );
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;
      hashConversion?.close();

      if (written != file.size) {
        throw StateError('short upload ($written != ${file.size})');
      }

      if (file.sha256Hex != null && digestSink != null) {
        final actualHex = digestSink.digestHex.toLowerCase();
        if (actualHex != file.sha256Hex!.toLowerCase()) {
          session.doneBytes -= file.receivedBytes;
          file.receivedBytes = 0;
          session.activeTempPaths.remove(tempFile.path);
          if (tempFile.existsSync()) tempFile.deleteSync();
          file.uploading = false;
          return (status: 422, data: null);
        }
      }

      final finalFile = _resolveUniqueFileSync(targetDir, file.fileName);
      await tempFile.rename(finalFile.path);
      session.activeTempPaths.remove(tempFile.path);
      tempFile = null;

      file.savedPath = finalFile.path;
      file.uploading = false;
      onIncomingFileCompleted?.call(
        session.requestId,
        file.displayName,
        finalFile.path,
        file.size,
        session.senderName,
        session.peerId,
      );

      if (session.files.values.every((f) => f.savedPath != null)) {
        _activeSession = null;
        onStatusChanged?.call();
      }
      return (status: HttpStatus.ok, data: null);
    } catch (e) {
      file.uploading = false;
      try {
        await sink?.close();
      } catch (_) {}
      if (tempFile != null) {
        session.activeTempPaths.remove(tempFile.path);
        try {
          if (tempFile.existsSync()) tempFile.deleteSync();
        } catch (_) {}
      }
      if (identical(_activeSession, session)) {
        _loseActiveSession(e.toString());
      }
      return (status: HttpStatus.internalServerError, data: null);
    }
  }

  void respondIncomingRequest(String requestId, {required bool accept}) {
    final s = _activeSession;
    if (s == null || s.requestId != requestId) return;
    final c = s.decision;
    if (c != null && !c.isCompleted) {
      c.complete(accept);
    } else if (!accept) {
      _loseActiveSession('cancelled');
    }
  }

  void _loseActiveSession(String reason) {
    final s = _activeSession;
    if (s == null) return;
    _activeSession = null;
    s.cancelled = true;
    final c = s.decision;
    if (c != null && !c.isCompleted) {
      c.complete(false);
    }
    for (final p in s.activeTempPaths) {
      try {
        final f = File(p);
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    s.activeTempPaths.clear();
    onIncomingRequestCleared?.call(s.requestId);
    onIncomingSessionFailed?.call(s.requestId, reason);
    onStatusChanged?.call();
  }

  LocalSendIncomingRequest _buildIncomingRequest(_RxSession s) {
    return LocalSendIncomingRequest(
      requestId: s.requestId,
      senderName: s.senderName,
      senderModel: 'LocalSend',
      senderIp: s.fromIp,
      peerId: s.peerId,
      files:
          s.files.values
              .map(
                (f) => LocalSendIncomingFileSummary(
                  fileId: f.id,
                  displayName: f.displayName,
                  size: f.size,
                  fileType: f.fileType,
                  preview: f.preview,
                ),
              )
              .toList(),
      totalBytes: s.totalBytes,
      createdAt: DateTime.now(),
    );
  }

  Directory _ensureTargetSubdir(Directory root, List<String> dirs) {
    if (dirs.isEmpty) return root;
    var cur = root;
    for (final seg in dirs) {
      cur = Directory('${cur.path}${Platform.pathSeparator}$seg');
    }
    final normRoot = root.absolute.path;
    final normCur = cur.absolute.path;
    if (normCur != normRoot &&
        !normCur.startsWith('$normRoot${Platform.pathSeparator}')) {
      throw const FileSystemException('Path traversal blocked');
    }
    if (!cur.existsSync()) {
      cur.createSync(recursive: true);
    }
    return cur;
  }

  File _resolveUniqueFileSync(Directory dir, String fileName) {
    final safe =
        fileName.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim().isEmpty
            ? 'file'
            : fileName.replaceAll(RegExp(r'[/\\:\x00-\x1f]'), '_').trim();
    var candidate = File('${dir.path}${Platform.pathSeparator}$safe');
    if (!candidate.existsSync()) return candidate;
    final dot = safe.lastIndexOf('.');
    final stem = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    for (var i = 1; i < 1000; i++) {
      candidate = File('${dir.path}${Platform.pathSeparator}$stem ($i)$ext');
      if (!candidate.existsSync()) return candidate;
    }
    return File(
      '${dir.path}${Platform.pathSeparator}${stem}_${DateTime.now().millisecondsSinceEpoch}$ext',
    );
  }

  // ===========================================================================
  // Outgoing Transfer (`prepare-upload` -> `upload` -> `cancel`)
  // ===========================================================================

  Future<LocalSendTransferResult> sendFiles({
    required LocalSendPeer peer,
    required List<LocalSendOutgoingFile> files,
    bool Function()? isCancelled,
    void Function(int transferredBytes, int totalBytes, double speedBytesPerSec)?
    onProgress,
    void Function(VoidCallback abort)? onRegisterAborter,
  }) async {
    if (files.isEmpty) {
      return const LocalSendTransferResult(ok: false, error: '没有可发送的文件');
    }
    _identity ??= await LocalSendTlsIdentity.loadOrCreate();

    final filesMap = <String, Map<String, dynamic>>{};
    final indexed = <(String id, LocalSendOutgoingFile file)>[];
    for (var i = 0; i < files.length; i++) {
      final f = files[i];
      final id = '${i.toRadixString(16).padLeft(8, '0')}${_randomHexId()}';
      final meta = <String, dynamic>{
        'id': id,
        'fileName': f.fileName,
        'size': f.size,
        'fileType': f.fileType ?? guessLocalSendMimeType(f.fileName),
      };
      if (f.preview != null && f.preview!.isNotEmpty) {
        meta['preview'] = f.preview;
      }
      if (f.localFilePath != null && f.localFilePath!.isNotEmpty) {
        try {
          final stat = await File(f.localFilePath!).stat();
          meta['metadata'] = {
            'modified': stat.modified.toUtc().toIso8601String(),
          };
        } catch (_) {}
      }
      filesMap[id] = meta;
      indexed.add((id, f));
    }

    final preparePayload = utf8.encode(
      jsonEncode({
        'info': buildDeviceInfo(includePort: true),
        'files': filesMap,
      }),
    );

    HttpClient? activeClient;
    var aborted = false;
    void abort() {
      aborted = true;
      try {
        activeClient?.close(force: true);
      } catch (_) {}
    }

    onRegisterAborter?.call(abort);

    bool cancelledNow() => aborted || (isCancelled?.call() == true);

    String? sessionId;
    var useHttps = peer.https;
    try {
      activeClient = _createHttpClient(
        expectedFingerprint: useHttps ? peer.fingerprint : null,
        timeout: const Duration(seconds: 6),
      );
      final prepareUri = Uri.parse(
        '${useHttps ? 'https' : 'http'}://${peer.formattedHost}:${peer.port}${kLocalSendApiV2}prepare-upload',
      );
      final prepareReq = await activeClient.postUrl(prepareUri);
      prepareReq.headers.contentType = ContentType.json;
      prepareReq.contentLength = preparePayload.length;
      prepareReq.add(preparePayload);
      final prepareResp = await prepareReq.close().timeout(
        const Duration(seconds: 180),
      );

      final code = prepareResp.statusCode;
      final respBody = await utf8.decoder.bind(prepareResp).join();
      if (cancelledNow()) {
        return const LocalSendTransferResult(ok: false, cancelled: true);
      }

      if (code == HttpStatus.noContent) {
        return const LocalSendTransferResult(ok: true, bytesTransferred: 0);
      }
      if (code == HttpStatus.unauthorized) {
        return const LocalSendTransferResult(
          ok: false,
          error: '对方要求输入 PIN 码（当前暂不支持）',
        );
      }
      if (code == HttpStatus.conflict) {
        return const LocalSendTransferResult(
          ok: false,
          error: '对方正在处理另一个传输任务，请稍后重试',
        );
      }
      if (code == HttpStatus.forbidden) {
        return const LocalSendTransferResult(
          ok: false,
          declined: true,
          error: '对方已拒绝接收',
        );
      }
      if (code != HttpStatus.ok) {
        return LocalSendTransferResult(
          ok: false,
          error: 'prepare-upload 失败 (HTTP $code)',
        );
      }

      final decoded = jsonDecode(respBody);
      if (decoded is! Map) {
        return const LocalSendTransferResult(
          ok: false,
          error: '无效的 prepare-upload 响应',
        );
      }
      sessionId = (decoded['sessionId'] ?? '').toString().trim();
      final tokenMap = decoded['files'];
      if (sessionId.isEmpty || tokenMap is! Map) {
        return const LocalSendTransferResult(
          ok: false,
          error: '响应缺少 sessionId 或文件令牌',
        );
      }

      var totalBytes = 0;
      final accepted = <(String id, LocalSendOutgoingFile file, String token)>[];
      for (final (id, file) in indexed) {
        final t = tokenMap[id]?.toString();
        if (t != null && t.isNotEmpty) {
          totalBytes += file.size;
          accepted.add((id, file, t));
        }
      }

      var doneBytes = 0;
      final startedAt = DateTime.now();
      var lastEmitAt = DateTime.fromMillisecondsSinceEpoch(0);

      for (final (id, file, token) in accepted) {
        if (cancelledNow()) {
          await _sendCancel(peer, sessionId, useHttps);
          return LocalSendTransferResult(
            ok: false,
            cancelled: true,
            bytesTransferred: doneBytes,
          );
        }

        final uploadUri = Uri.parse(
          '${useHttps ? 'https' : 'http'}://${peer.formattedHost}:${peer.port}${kLocalSendApiV2}upload'
          '?sessionId=${Uri.encodeQueryComponent(sessionId)}'
          '&fileId=${Uri.encodeQueryComponent(id)}'
          '&token=${Uri.encodeQueryComponent(token)}',
        );
        final uploadReq = await activeClient.postUrl(uploadUri);
        uploadReq.headers.contentType = ContentType.binary;
        uploadReq.contentLength = file.size;

        if (file.rawBytes != null) {
          final raw = file.rawBytes!;
          const chunkSize = 64 * 1024;
          for (var offset = 0; offset < raw.length; offset += chunkSize) {
            if (cancelledNow()) {
              await _sendCancel(peer, sessionId, useHttps);
              return LocalSendTransferResult(
                ok: false,
                cancelled: true,
                bytesTransferred: doneBytes,
              );
            }
            final end =
                (offset + chunkSize < raw.length)
                    ? offset + chunkSize
                    : raw.length;
            uploadReq.add(raw.sublist(offset, end));
            doneBytes += end - offset;
            final now = DateTime.now();
            if (now.difference(lastEmitAt).inMilliseconds >= 100 ||
                doneBytes == totalBytes) {
              lastEmitAt = now;
              final sec =
                  now.difference(startedAt).inMilliseconds.clamp(1, 1 << 30) /
                  1000.0;
              onProgress?.call(doneBytes, totalBytes, doneBytes / sec);
            }
          }
        } else if (file.localFilePath != null &&
            file.localFilePath!.isNotEmpty) {
          final stream = File(file.localFilePath!).openRead();
          await for (final chunk in stream) {
            if (cancelledNow()) {
              await _sendCancel(peer, sessionId, useHttps);
              return LocalSendTransferResult(
                ok: false,
                cancelled: true,
                bytesTransferred: doneBytes,
              );
            }
            uploadReq.add(chunk);
            doneBytes += chunk.length;
            final now = DateTime.now();
            if (now.difference(lastEmitAt).inMilliseconds >= 100 ||
                doneBytes == totalBytes) {
              lastEmitAt = now;
              final sec =
                  now.difference(startedAt).inMilliseconds.clamp(1, 1 << 30) /
                  1000.0;
              onProgress?.call(doneBytes, totalBytes, doneBytes / sec);
            }
          }
        }

        final uploadResp = await uploadReq.close();
        await uploadResp.drain<void>();
        if (uploadResp.statusCode < 200 || uploadResp.statusCode >= 300) {
          await _sendCancel(peer, sessionId, useHttps);
          return LocalSendTransferResult(
            ok: false,
            bytesTransferred: doneBytes,
            error: '上传 ${file.fileName} 失败 (HTTP ${uploadResp.statusCode})',
          );
        }
      }

      return LocalSendTransferResult(
        ok: true,
        bytesTransferred: doneBytes,
      );
    } catch (e) {
      if (sessionId != null && sessionId.isNotEmpty) {
        await _sendCancel(peer, sessionId, useHttps);
      }
      if (cancelledNow()) {
        return const LocalSendTransferResult(ok: false, cancelled: true);
      }
      return LocalSendTransferResult(
        ok: false,
        error:
            '无法连接 LocalSend 接收端（请确认对方已打开 nekodrop / LocalSend 并处于同一局域网）：$e',
      );
    } finally {
      activeClient?.close(force: true);
    }
  }

  Future<void> _sendCancel(
    LocalSendPeer peer,
    String sessionId,
    bool useHttps,
  ) async {
    final client = _createHttpClient(
      expectedFingerprint: useHttps ? peer.fingerprint : null,
      timeout: const Duration(seconds: 3),
    );
    try {
      final uri = Uri.parse(
        '${useHttps ? 'https' : 'http'}://${peer.formattedHost}:${peer.port}${kLocalSendApiV2}cancel'
        '?sessionId=${Uri.encodeQueryComponent(sessionId)}',
      );
      final req = await client.postUrl(uri);
      final resp = await req.close().timeout(const Duration(seconds: 3));
      await resp.drain<void>();
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  HttpClient _createHttpClient({
    required String? expectedFingerprint,
    bool allowUnpinnedDiscovery = false,
    Duration timeout = const Duration(seconds: 5),
  }) {
    final client = HttpClient();
    client.connectionTimeout = timeout;
    client.idleTimeout = const Duration(seconds: 15);
    // Bypass system HTTP proxies for local LAN peer traffic.
    client.findProxy = (_) => 'DIRECT';
    client.badCertificateCallback = (X509Certificate cert, String host, int port) {
      if (allowUnpinnedDiscovery) return true;
      if (expectedFingerprint == null || expectedFingerprint.trim().isEmpty) {
        return false;
      }
      return matchesLocalSendCertFingerprint(expectedFingerprint, cert.der);
    };
    return client;
  }

  Future<Map<String, dynamic>?> _readBoundedJson(
    HttpRequest req,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in req) {
      if (builder.length + chunk.length > maxBytes) {
        return null;
      }
      builder.add(chunk);
    }
    if (builder.length == 0) return null;
    try {
      final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  Future<void> _writeJson(
    HttpResponse resp,
    int status,
    Map<String, dynamic>? body,
  ) async {
    resp.statusCode = status;
    if (body != null) {
      resp.headers.contentType = ContentType.json;
      resp.write(jsonEncode(body));
    }
    await resp.close();
  }
}

class _BytesDigestCollector implements Sink<Digest> {
  Digest? _digest;

  String get digestHex => _digest?.toString() ?? '';

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}
