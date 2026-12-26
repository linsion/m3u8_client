import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// Supported proxy modes for saved SSH terminal profiles.
enum TerminalProxyMode {
  none,
  socks5,
  http,
  appGlobal,
}

TerminalProxyMode parseTerminalProxyMode(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'socks5':
    case 'socks':
      return TerminalProxyMode.socks5;
    case 'http':
    case 'https':
      return TerminalProxyMode.http;
    case 'appglobal':
    case 'app_global':
    case 'global':
    case 'node':
      return TerminalProxyMode.appGlobal;
    default:
      return TerminalProxyMode.none;
  }
}

/// Network options applied when opening an SSH2 terminal connection.
class TerminalConnectionOptions {
  final bool useSystemDns;
  final String customDns;
  final String proxyMode; // 'none', 'socks5', 'http', 'appGlobal'
  final String proxyHost;
  final int proxyPort;
  final String proxyUsername;
  final String proxyPassword;
  final String proxyNodeId;

  const TerminalConnectionOptions({
    this.useSystemDns = true,
    this.customDns = '',
    this.proxyMode = 'none',
    this.proxyHost = '',
    this.proxyPort = 1080,
    this.proxyUsername = '',
    this.proxyPassword = '',
    this.proxyNodeId = '',
  });
}

/// Validates a custom DNS string. Returns null if valid, or an error message.
/// Accepts either an empty string, an HTTP(S) DoH URL, or an IPv4/IPv6 literal
/// (optionally with `:port`, e.g. `223.5.5.5` or `1.1.1.1:53` or `[::1]:53`).
String? validateCustomDnsInput(String raw) {
  final clean = raw.trim();
  if (clean.isEmpty) return null;
  if (clean.startsWith('http://') || clean.startsWith('https://')) {
    final uri = Uri.tryParse(clean);
    if (uri == null || uri.host.isEmpty) {
      return 'DoH 地址格式无效，示例：https://dns.alidns.com/resolve';
    }
    return null;
  }
  final parsed = _parseIpAndPort(clean, defaultPort: 53);
  if (parsed == null) {
    return 'DNS 地址无效，请输入 IP（如 223.5.5.5）或 DoH URL';
  }
  if (parsed.port < 1 || parsed.port > 65535) {
    return 'DNS 端口必须在 1-65535 之间';
  }
  return null;
}

({InternetAddress address, int port})? _parseIpAndPort(
  String raw, {
  required int defaultPort,
}) {
  final clean = raw.trim();
  if (clean.isEmpty) return null;
  if (clean.startsWith('[')) {
    final closeIdx = clean.indexOf(']');
    if (closeIdx <= 1) return null;
    final hostPart = clean.substring(1, closeIdx);
    final addr = InternetAddress.tryParse(hostPart);
    if (addr == null) return null;
    final rest = clean.substring(closeIdx + 1);
    if (rest.isEmpty) return (address: addr, port: defaultPort);
    if (!rest.startsWith(':')) return null;
    final port = int.tryParse(rest.substring(1));
    if (port == null) return null;
    return (address: addr, port: port);
  }
  final direct = InternetAddress.tryParse(clean);
  if (direct != null) {
    return (address: direct, port: defaultPort);
  }
  final lastColon = clean.lastIndexOf(':');
  if (lastColon > 0 && clean.indexOf(':') == lastColon) {
    final hostPart = clean.substring(0, lastColon);
    final portPart = clean.substring(lastColon + 1);
    final addr = InternetAddress.tryParse(hostPart);
    final port = int.tryParse(portPart);
    if (addr != null && port != null) {
      return (address: addr, port: port);
    }
  }
  return null;
}

bool _isLiteralIpOrLocalhost(String host) {
  final clean = host.trim();
  if (clean.isEmpty) return false;
  if (clean.toLowerCase() == 'localhost') return true;
  final unbracketed = (clean.startsWith('[') && clean.endsWith(']'))
      ? clean.substring(1, clean.length - 1)
      : clean;
  return InternetAddress.tryParse(unbracketed) != null;
}

/// Custom [SSHSocket] adapter that preserves any initial bytes read during a
/// SOCKS5 or HTTP CONNECT handshake so the SSH server banner is never lost.
class BufferedSSHSocket implements SSHSocket {
  final Socket _socket;
  final StreamController<Uint8List> _controller = StreamController<Uint8List>();
  final Completer<void> _doneCompleter = Completer<void>();
  StreamSubscription<Uint8List>? _sub;
  bool _closed = false;

  BufferedSSHSocket._({
    required Socket socket,
    required StreamSubscription<Uint8List> existingSub,
    required List<int> initialBytes,
    required void Function(void Function(Uint8List)) rebindData,
    required void Function(void Function(Object, StackTrace)) rebindError,
    required void Function(void Function()) rebindDone,
  }) : _socket = socket {
    _sub = existingSub;
    if (initialBytes.isNotEmpty) {
      _controller.add(Uint8List.fromList(initialBytes));
    }
    rebindData((chunk) {
      if (!_controller.isClosed) {
        _controller.add(chunk);
      }
    });
    rebindError((err, st) {
      if (!_controller.isClosed) {
        _controller.addError(err, st);
      }
      _finishDone();
    });
    rebindDone(() {
      if (!_controller.isClosed) {
        _controller.close();
      }
      _finishDone();
    });
  }

  void _finishDone() {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }

  @override
  Stream<Uint8List> get stream => _controller.stream;

  @override
  StreamSink<List<int>> get sink => _socket;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _sub?.cancel();
    _sub = null;
    try {
      await _socket.close();
    } catch (_) {}
    if (!_controller.isClosed) {
      await _controller.close();
    }
    _finishDone();
  }

  @override
  void destroy() {
    if (_closed) return;
    _closed = true;
    unawaited(_sub?.cancel());
    _sub = null;
    try {
      _socket.destroy();
    } catch (_) {}
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
    _finishDone();
  }

  @override
  Future<void> flush() async {
    await _socket.flush();
  }

  @override
  String toString() {
    final address = '${_socket.remoteAddress.host}:${_socket.remotePort}';
    return 'BufferedSSHSocket($address)';
  }
}

class _SocketSSHSocket implements SSHSocket {
  final Socket _socket;

  _SocketSSHSocket(this._socket);

  @override
  Stream<Uint8List> get stream => _socket;

  @override
  StreamSink<List<int>> get sink => _socket;

  @override
  Future<void> get done => _socket.done;

  @override
  Future<void> close() => _socket.close();

  @override
  void destroy() => _socket.destroy();

  @override
  Future<void> flush() => _socket.flush();

  @override
  String toString() {
    final address = '${_socket.remoteAddress.host}:${_socket.remotePort}';
    return '_SocketSSHSocket($address)';
  }
}

/// Connects SSH2 sockets with optional non-system DNS (custom UDP DNS / DoH)
/// and proxy tunneling (SOCKS5 / HTTP CONNECT / app proxy bridge).
class TerminalNetworkConnector {
  TerminalNetworkConnector._();

  static final Random _rand = Random.secure();

  /// Resolves [host] according to [useSystemDns] and [customDns].
  /// - When [useSystemDns] is true (or [host] is already an IP/localhost),
  ///   returns [host] unchanged so the OS resolver handles it.
  /// - When [useSystemDns] is false:
  ///   - If [customDns] is an `http://`/`https://` DoH URL, queries it.
  ///   - If [customDns] is an IP (optional `:port`), sends a direct UDP DNS query.
  ///   - If [customDns] is empty, races built-in DoH endpoints (223.5.5.5,
  ///     1.1.1.1, DNSPod 119.29.29.29) without touching system DNS.
  static Future<String> resolveHost(
    String host, {
    required bool useSystemDns,
    String customDns = '',
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final cleanHost = host.trim();
    if (cleanHost.isEmpty) return cleanHost;
    if (_isLiteralIpOrLocalhost(cleanHost)) {
      if (cleanHost.startsWith('[') && cleanHost.endsWith(']')) {
        return cleanHost.substring(1, cleanHost.length - 1);
      }
      return cleanHost;
    }
    if (useSystemDns) {
      return cleanHost;
    }

    final cleanDns = customDns.trim();
    if (cleanDns.isNotEmpty) {
      if (cleanDns.startsWith('http://') || cleanDns.startsWith('https://')) {
        final ip = await _resolveViaDohUrl(
          dohUrl: cleanDns,
          host: cleanHost,
          timeout: timeout,
        );
        if (ip != null && ip.isNotEmpty) return ip;
        throw SocketException('自定义 DoH 解析失败：$cleanHost ($cleanDns)');
      }
      final parsed = _parseIpAndPort(cleanDns, defaultPort: 53);
      if (parsed == null) {
        throw SocketException('自定义 DNS 地址无效：$cleanDns');
      }
      final ip = await resolveViaUdpDns(
        serverAddress: parsed.address,
        serverPort: parsed.port,
        host: cleanHost,
        timeout: timeout,
      );
      if (ip != null && ip.isNotEmpty) return ip;
      throw SocketException(
        '自定义 DNS (${parsed.address.address}:${parsed.port}) 无法解析 $cleanHost',
      );
    }

    final ip = await _resolveViaPublicDohRace(cleanHost, timeout: timeout);
    if (ip != null && ip.isNotEmpty) return ip;
    throw SocketException('DoH 域名解析失败（已跳过系统 DNS）：$cleanHost');
  }

  /// Opens an [SSHSocket] honoring DNS and proxy options.
  ///
  /// [resolveAppProxyPort] is called only when `proxyMode == 'appGlobal'` and
  /// must return a local HTTP CONNECT bridge port on `127.0.0.1` (or `<= 0` if
  /// unavailable).
  static Future<({SSHSocket socket, String description, String? resolvedIp})>
      connectSshSocket({
    required String host,
    required int port,
    required TerminalConnectionOptions options,
    Future<int> Function(String nodeId)? resolveAppProxyPort,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final cleanHost = host.trim();
    if (cleanHost.isEmpty) {
      throw const SocketException('目标主机地址不能为空');
    }

    final mode = parseTerminalProxyMode(options.proxyMode);
    final dnsTimeout = Duration(seconds: min(timeout.inSeconds, 6).clamp(2, 6));

    if (mode == TerminalProxyMode.none) {
      final target = await resolveHost(
        cleanHost,
        useSystemDns: options.useSystemDns,
        customDns: options.customDns,
        timeout: dnsTimeout,
      );
      final resolvedIp =
          (!options.useSystemDns && target != cleanHost) ? target : null;
      final socket = await Socket.connect(target, port, timeout: timeout);
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      final desc = resolvedIp != null
          ? '直连 ($target)'
          : '直连';
      return (
        socket: _SocketSSHSocket(socket),
        description: desc,
        resolvedIp: resolvedIp,
      );
    }

    if (mode == TerminalProxyMode.appGlobal) {
      if (resolveAppProxyPort == null) {
        throw const SocketException('未找到可用的流光代理服务');
      }
      final bridgePort = await resolveAppProxyPort(options.proxyNodeId.trim());
      if (bridgePort <= 0) {
        throw const SocketException('未配置可用的流光代理节点，请先在代理页面添加节点或改用自定义代理');
      }
      final targetForProxy =
          (!options.useSystemDns && options.customDns.trim().isNotEmpty)
              ? await resolveHost(
                  cleanHost,
                  useSystemDns: false,
                  customDns: options.customDns,
                  timeout: dnsTimeout,
                )
              : cleanHost;
      final resolvedIp =
          targetForProxy != cleanHost ? targetForProxy : null;
      final sshSock = await connectViaHttpProxy(
        proxyHost: '127.0.0.1',
        proxyPort: bridgePort,
        targetHost: targetForProxy,
        targetPort: port,
        timeout: timeout,
      );
      return (
        socket: sshSock,
        description: '流光代理节点 (127.0.0.1:$bridgePort)',
        resolvedIp: resolvedIp,
      );
    }

    final cleanProxyHost = options.proxyHost.trim();
    if (cleanProxyHost.isEmpty ||
        options.proxyPort < 1 ||
        options.proxyPort > 65535) {
      throw const SocketException('代理地址或端口无效');
    }

    final connectProxyHost = options.useSystemDns
        ? cleanProxyHost
        : await resolveHost(
            cleanProxyHost,
            useSystemDns: false,
            customDns: options.customDns,
            timeout: dnsTimeout,
          );

    // If custom DNS is explicitly provided, resolve target locally using that
    // DNS server so the proxy connects straight to the resolved IP.
    // Otherwise send the hostname to the proxy for remote DNS resolution
    // (avoids leaking queries to the OS system DNS).
    final targetForProxy =
        (!options.useSystemDns && options.customDns.trim().isNotEmpty)
            ? await resolveHost(
                cleanHost,
                useSystemDns: false,
                customDns: options.customDns,
                timeout: dnsTimeout,
              )
            : cleanHost;
    final resolvedIp = targetForProxy != cleanHost ? targetForProxy : null;

    if (mode == TerminalProxyMode.socks5) {
      final sshSock = await connectViaSocks5Proxy(
        proxyHost: connectProxyHost,
        proxyPort: options.proxyPort,
        targetHost: targetForProxy,
        targetPort: port,
        username: options.proxyUsername,
        password: options.proxyPassword,
        timeout: timeout,
      );
      return (
        socket: sshSock,
        description: 'SOCKS5 ($cleanProxyHost:${options.proxyPort})',
        resolvedIp: resolvedIp,
      );
    }

    final sshSock = await connectViaHttpProxy(
      proxyHost: connectProxyHost,
      proxyPort: options.proxyPort,
      targetHost: targetForProxy,
      targetPort: port,
      username: options.proxyUsername,
      password: options.proxyPassword,
      timeout: timeout,
    );
    return (
      socket: sshSock,
      description: 'HTTP 代理 ($cleanProxyHost:${options.proxyPort})',
      resolvedIp: resolvedIp,
    );
  }

  /// Opens a TCP tunnel to [targetHost]:[targetPort] through a SOCKS5 proxy
  /// (RFC 1928 + RFC 1929 username/password auth).
  static Future<SSHSocket> connectViaSocks5Proxy({
    required String proxyHost,
    required int proxyPort,
    required String targetHost,
    required int targetPort,
    String username = '',
    String password = '',
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final socket = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final rx = _SocketByteReader(socket);
    try {
      final hasAuth = username.isNotEmpty || password.isNotEmpty;
      if (hasAuth) {
        socket.add(const [0x05, 0x02, 0x00, 0x02]);
      } else {
        socket.add(const [0x05, 0x01, 0x00]);
      }
      await socket.flush();

      final greeting = await rx.readExact(2, timeout: timeout);
      if (greeting[0] != 0x05) {
        throw SocketException('SOCKS5 代理协议版本异常: 0x${greeting[0].toRadixString(16)}');
      }
      final method = greeting[1];
      if (method == 0xFF) {
        throw const SocketException('SOCKS5 代理拒绝了认证方式');
      }
      if (method == 0x02) {
        final uBytes = utf8.encode(username);
        final pBytes = utf8.encode(password);
        if (uBytes.length > 255 || pBytes.length > 255) {
          throw const SocketException('SOCKS5 用户名或密码过长（最大 255 字节）');
        }
        final authReq = BytesBuilder(copy: false)
          ..addByte(0x01)
          ..addByte(uBytes.length)
          ..add(uBytes)
          ..addByte(pBytes.length)
          ..add(pBytes);
        socket.add(authReq.toBytes());
        await socket.flush();
        final authResp = await rx.readExact(2, timeout: timeout);
        if (authResp[1] != 0x00) {
          throw const SocketException('SOCKS5 代理账号或密码认证失败');
        }
      } else if (method != 0x00) {
        throw SocketException('SOCKS5 代理返回不支持的认证方式: 0x${method.toRadixString(16)}');
      }

      final cleanTarget = (targetHost.startsWith('[') && targetHost.endsWith(']'))
          ? targetHost.substring(1, targetHost.length - 1)
          : targetHost;
      final parsedIp = InternetAddress.tryParse(cleanTarget);
      final req = BytesBuilder(copy: false)
        ..addByte(0x05)
        ..addByte(0x01) // CONNECT
        ..addByte(0x00); // RSV
      if (parsedIp != null && parsedIp.type == InternetAddressType.IPv4) {
        req.addByte(0x01);
        req.add(parsedIp.rawAddress);
      } else if (parsedIp != null &&
          parsedIp.type == InternetAddressType.IPv6) {
        req.addByte(0x04);
        req.add(parsedIp.rawAddress);
      } else {
        final hostBytes = utf8.encode(cleanTarget);
        if (hostBytes.length > 255) {
          throw const SocketException('目标域名过长（SOCKS5 限制 255 字节）');
        }
        req.addByte(0x03);
        req.addByte(hostBytes.length);
        req.add(hostBytes);
      }
      req.addByte((targetPort >> 8) & 0xFF);
      req.addByte(targetPort & 0xFF);

      socket.add(req.toBytes());
      await socket.flush();

      final replyHead = await rx.readExact(4, timeout: timeout);
      if (replyHead[0] != 0x05) {
        throw const SocketException('SOCKS5 CONNECT 响应格式异常');
      }
      if (replyHead[1] != 0x00) {
        throw SocketException(_describeSocks5Error(replyHead[1]));
      }
      final atyp = replyHead[3];
      int addrLen;
      switch (atyp) {
        case 0x01:
          addrLen = 4;
          break;
        case 0x04:
          addrLen = 16;
          break;
        case 0x03:
          final lenByte = await rx.readExact(1, timeout: timeout);
          addrLen = lenByte[0];
          break;
        default:
          throw SocketException('SOCKS5 返回未知地址类型: $atyp');
      }
      await rx.readExact(addrLen + 2, timeout: timeout);
      return rx.detachAsSSHSocket();
    } catch (e) {
      await rx.disposeWithSocket();
      rethrow;
    }
  }

  static String _describeSocks5Error(int code) {
    switch (code) {
      case 0x01:
        return 'SOCKS5 连接失败：代理服务器内部错误';
      case 0x02:
        return 'SOCKS5 连接失败：规则不允许连接';
      case 0x03:
        return 'SOCKS5 连接失败：网络不可达';
      case 0x04:
        return 'SOCKS5 连接失败：目标主机不可达';
      case 0x05:
        return 'SOCKS5 连接失败：目标端口拒绝连接';
      case 0x06:
        return 'SOCKS5 连接失败：TTL 已过期';
      case 0x07:
        return 'SOCKS5 连接失败：不支持的命令';
      case 0x08:
        return 'SOCKS5 连接失败：不支持的地址类型';
      default:
        return 'SOCKS5 连接失败 (错误码 0x${code.toRadixString(16)})';
    }
  }

  /// Opens a TCP tunnel to [targetHost]:[targetPort] through an HTTP CONNECT
  /// proxy with optional Basic authentication.
  static Future<SSHSocket> connectViaHttpProxy({
    required String proxyHost,
    required int proxyPort,
    required String targetHost,
    required int targetPort,
    String username = '',
    String password = '',
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final socket = await Socket.connect(proxyHost, proxyPort, timeout: timeout);
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final rx = _SocketByteReader(socket);
    try {
      final cleanTarget = (targetHost.startsWith('[') && targetHost.endsWith(']'))
          ? targetHost.substring(1, targetHost.length - 1)
          : targetHost;
      final isIpv6 = cleanTarget.contains(':');
      final authority =
          isIpv6 ? '[$cleanTarget]:$targetPort' : '$cleanTarget:$targetPort';
      final buf = StringBuffer()
        ..write('CONNECT $authority HTTP/1.1\r\n')
        ..write('Host: $authority\r\n')
        ..write('Proxy-Connection: Keep-Alive\r\n');
      if (username.isNotEmpty || password.isNotEmpty) {
        final token = base64Encode(utf8.encode('$username:$password'));
        buf.write('Proxy-Authorization: Basic $token\r\n');
      }
      buf.write('\r\n');

      socket.add(latin1.encode(buf.toString()));
      await socket.flush();

      final headerBytes = await rx.readUntilHeaderEnd(timeout: timeout);
      final headerText = latin1.decode(headerBytes, allowInvalid: true);
      final firstLine = headerText.split('\r\n').first.trim();
      final parts = firstLine.split(RegExp(r'\s+'));
      final statusCode = parts.length >= 2 ? int.tryParse(parts[1]) : null;
      if (statusCode == null || statusCode < 200 || statusCode >= 300) {
        throw SocketException('HTTP 代理 CONNECT 失败：$firstLine');
      }
      return rx.detachAsSSHSocket();
    } catch (e) {
      await rx.disposeWithSocket();
      rethrow;
    }
  }

  /// Sends a pure-Dart RFC 1035 UDP DNS A-record query directly to
  /// [serverAddress]:[serverPort] without consulting the OS system resolver.
  static Future<String?> resolveViaUdpDns({
    required InternetAddress serverAddress,
    int serverPort = 53,
    required String host,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final txId = _rand.nextInt(0x10000);
    final query = _buildDnsQueryPacket(host, txId: txId);
    final bindAddr = serverAddress.type == InternetAddressType.IPv6
        ? InternetAddress.anyIPv6
        : InternetAddress.anyIPv4;
    final socket = await RawDatagramSocket.bind(bindAddr, 0);
    final completer = Completer<String?>();
    StreamSubscription<RawSocketEvent>? sub;
    try {
      sub = socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final dg = socket.receive();
          if (dg == null || dg.data.length < 12) return;
          final ip = _parseDnsAResponse(dg.data, expectedTxId: txId);
          if (ip != null && !completer.isCompleted) {
            completer.complete(ip);
          }
        },
        onError: (Object err) {
          if (!completer.isCompleted) completer.complete(null);
        },
      );
      socket.send(query, serverAddress, serverPort);
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub?.cancel();
      socket.close();
    }
  }

  static Uint8List _buildDnsQueryPacket(String host, {required int txId}) {
    final cleanHost = host.endsWith('.') ? host.substring(0, host.length - 1) : host;
    final out = BytesBuilder(copy: false)
      // Header (12 bytes)
      ..addByte((txId >> 8) & 0xFF)
      ..addByte(txId & 0xFF)
      ..addByte(0x01) // RD = 1
      ..addByte(0x00)
      ..addByte(0x00)
      ..addByte(0x01) // QDCOUNT = 1
      ..addByte(0x00)
      ..addByte(0x00) // ANCOUNT = 0
      ..addByte(0x00)
      ..addByte(0x00) // NSCOUNT = 0
      ..addByte(0x00)
      ..addByte(0x00); // ARCOUNT = 0
    for (final label in cleanHost.split('.')) {
      final bytes = ascii.encode(label);
      if (bytes.isEmpty || bytes.length > 63) {
        throw SocketException('无效的域名标签：$label');
      }
      out.addByte(bytes.length);
      out.add(bytes);
    }
    out
      ..addByte(0x00) // end of QNAME
      ..addByte(0x00)
      ..addByte(0x01) // QTYPE = A
      ..addByte(0x00)
      ..addByte(0x01); // QCLASS = IN
    return out.toBytes();
  }

  static String? _parseDnsAResponse(
    Uint8List data, {
    required int expectedTxId,
  }) {
    if (data.length < 12) return null;
    final txId = (data[0] << 8) | data[1];
    if (txId != expectedTxId) return null;
    final flags = (data[2] << 8) | data[3];
    if ((flags & 0x8000) == 0) return null; // Not a response
    final rcode = flags & 0x000F;
    if (rcode != 0) return null;
    final qdCount = (data[4] << 8) | data[5];
    final anCount = (data[6] << 8) | data[7];
    int offset = 12;

    int skipName(int pos) {
      var cur = pos;
      var guard = 0;
      while (cur < data.length && guard < 128) {
        guard++;
        final len = data[cur];
        if (len == 0) return cur + 1;
        if ((len & 0xC0) == 0xC0) {
          return cur + 2; // compression pointer
        }
        cur += 1 + len;
      }
      return data.length;
    }

    for (var i = 0; i < qdCount; i++) {
      offset = skipName(offset) + 4;
      if (offset > data.length) return null;
    }

    for (var i = 0; i < anCount; i++) {
      offset = skipName(offset);
      if (offset + 10 > data.length) return null;
      final type = (data[offset] << 8) | data[offset + 1];
      final cls = (data[offset + 2] << 8) | data[offset + 3];
      final rdLen = (data[offset + 8] << 8) | data[offset + 9];
      offset += 10;
      if (offset + rdLen > data.length) return null;
      if (type == 1 && cls == 1 && rdLen == 4) {
        return '${data[offset]}.${data[offset + 1]}.${data[offset + 2]}.${data[offset + 3]}';
      }
      offset += rdLen;
    }
    return null;
  }

  static Future<String?> _resolveViaDohUrl({
    required String dohUrl,
    required String host,
    required Duration timeout,
  }) async {
    final hc = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (cert, h, p) => true;
    try {
      final sep = dohUrl.contains('?') ? '&' : '?';
      final uri = Uri.parse(
        '$dohUrl${sep}name=${Uri.encodeQueryComponent(host)}&type=A',
      );
      final req = await hc.getUrl(uri).timeout(timeout);
      req.headers.set('Accept', 'application/dns-json');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join();
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['Answer'] is List) {
        for (final ans in decoded['Answer'] as List) {
          if (ans is Map && (ans['type'] == 1 || ans['type'] == 28)) {
            final candidate = (ans['data'] ?? '').toString().trim();
            if (InternetAddress.tryParse(candidate) != null) {
              return candidate;
            }
          }
        }
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      hc.close(force: true);
    }
  }

  static Future<String?> _resolveViaPublicDohRace(
    String host, {
    required Duration timeout,
  }) async {
    final hc = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = ((_) => 'DIRECT')
      ..badCertificateCallback = (cert, h, p) => true;
    try {
      final winner = Completer<String?>();
      final encHost = Uri.encodeQueryComponent(host);

      Future<void> queryJson(String url) async {
        try {
          final req = await hc.getUrl(Uri.parse(url)).timeout(timeout);
          req.headers.set('Accept', 'application/dns-json');
          final resp = await req.close().timeout(timeout);
          if (resp.statusCode == 200) {
            final body = await resp.transform(utf8.decoder).join();
            final decoded = jsonDecode(body);
            if (decoded is Map && decoded['Answer'] is List) {
              for (final ans in decoded['Answer'] as List) {
                if (ans is Map && (ans['type'] == 1 || ans['type'] == 28)) {
                  final candidate = (ans['data'] ?? '').toString().trim();
                  if (InternetAddress.tryParse(candidate) != null) {
                    if (!winner.isCompleted) winner.complete(candidate);
                    return;
                  }
                }
              }
            }
          }
        } catch (_) {}
      }

      Future<void> queryDnspod() async {
        try {
          final uri = Uri.parse('http://119.29.29.29/d?dn=$encHost');
          final req = await hc.getUrl(uri).timeout(timeout);
          final resp = await req.close().timeout(timeout);
          if (resp.statusCode == 200) {
            final body = (await resp.transform(utf8.decoder).join()).trim();
            for (final part in body.split(RegExp(r'[;,]'))) {
              final candidate = part.trim();
              if (InternetAddress.tryParse(candidate) != null) {
                if (!winner.isCompleted) winner.complete(candidate);
                return;
              }
            }
          }
        } catch (_) {}
      }

      final tasks = <Future<void>>[
        queryJson('https://223.5.5.5/resolve?name=$encHost&type=A'),
        queryDnspod(),
        queryJson('https://1.1.1.1/dns-query?name=$encHost&type=A'),
      ];
      unawaited(
        Future.wait(tasks).whenComplete(() {
          if (!winner.isCompleted) winner.complete(null);
        }),
      );
      return await winner.future.timeout(timeout, onTimeout: () => null);
    } finally {
      hc.close(force: true);
    }
  }
}

/// Single-subscription reader over a [Socket] that buffers unread bytes during
/// proxy handshake and seamlessly hands off remaining bytes to
/// [BufferedSSHSocket].
class _SocketByteReader {
  final Socket _socket;
  final List<int> _buffer = <int>[];
  Completer<void>? _waiter;
  Object? _error;
  bool _eof = false;
  late final StreamSubscription<Uint8List> _sub;
  void Function(Uint8List)? _onData;
  void Function(Object, StackTrace)? _onError;
  void Function()? _onDone;

  _SocketByteReader(this._socket) {
    _sub = _socket.listen(
      (chunk) {
        if (_onData != null) {
          _onData!(chunk);
          return;
        }
        _buffer.addAll(chunk);
        final w = _waiter;
        _waiter = null;
        if (w != null && !w.isCompleted) w.complete();
      },
      onError: (Object err, StackTrace st) {
        if (_onError != null) {
          _onError!(err, st);
          return;
        }
        _error = err;
        final w = _waiter;
        _waiter = null;
        if (w != null && !w.isCompleted) w.complete();
      },
      onDone: () {
        if (_onDone != null) {
          _onDone!();
          return;
        }
        _eof = true;
        final w = _waiter;
        _waiter = null;
        if (w != null && !w.isCompleted) w.complete();
      },
      cancelOnError: false,
    );
  }

  Future<void> _waitForMore(DateTime deadline) async {
    final remain = deadline.difference(DateTime.now());
    if (remain <= Duration.zero) {
      throw const SocketException('代理握手超时');
    }
    final w = Completer<void>();
    _waiter = w;
    try {
      await w.future.timeout(remain);
    } on TimeoutException {
      if (identical(_waiter, w)) _waiter = null;
      throw const SocketException('代理握手超时');
    }
  }

  Future<Uint8List> readExact(
    int count, {
    required Duration timeout,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (_buffer.length < count) {
      if (_error != null) {
        throw SocketException('代理连接异常：$_error');
      }
      if (_eof) {
        throw const SocketException('代理连接已提前关闭');
      }
      await _waitForMore(deadline);
    }
    final out = Uint8List.fromList(_buffer.sublist(0, count));
    _buffer.removeRange(0, count);
    return out;
  }

  Future<List<int>> readUntilHeaderEnd({
    required Duration timeout,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      for (var i = 0; i <= _buffer.length - 4; i++) {
        if (_buffer[i] == 13 &&
            _buffer[i + 1] == 10 &&
            _buffer[i + 2] == 13 &&
            _buffer[i + 3] == 10) {
          final headerEnd = i + 4;
          final out = _buffer.sublist(0, headerEnd);
          _buffer.removeRange(0, headerEnd);
          return out;
        }
      }
      if (_buffer.length > 16384) {
        throw const SocketException('HTTP 代理响应头过大');
      }
      if (_error != null) {
        throw SocketException('代理连接异常：$_error');
      }
      if (_eof) {
        throw const SocketException('HTTP 代理未返回完整响应头即断开');
      }
      await _waitForMore(deadline);
    }
  }

  BufferedSSHSocket detachAsSSHSocket() {
    final leftover = List<int>.from(_buffer);
    _buffer.clear();
    return BufferedSSHSocket._(
      socket: _socket,
      existingSub: _sub,
      initialBytes: leftover,
      rebindData: (cb) => _onData = cb,
      rebindError: (cb) => _onError = cb,
      rebindDone: (cb) => _onDone = cb,
    );
  }

  Future<void> disposeWithSocket() async {
    await _sub.cancel();
    try {
      _socket.destroy();
    } catch (_) {}
  }
}
