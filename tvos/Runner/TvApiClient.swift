import AVFoundation
import AudioToolbox
import CommonCrypto
import CoreMedia
import CryptoKit
import Foundation
import Network
import Security
import VideoToolbox

// MARK: - Real-Time Network Traffic & Proxy Telemetry Monitor (1:1 Match with LocalProxyTunnelBridge + VideoProxyStatsDetailPanel)

final class TvNetworkSpeedMonitor: @unchecked Sendable {
  static let shared = TvNetworkSpeedMonitor()
  private let lock = NSLock()
  private var downstreamSamples: [(timestampMs: Int64, bytes: Int)] = []
  private var upstreamSamples: [(timestampMs: Int64, bytes: Int)] = []
  private var _totalDownstreamBytes: Int64 = 0
  private var _totalUpstreamBytes: Int64 = 0
  private var _activeTunnelConnections: Int = 0
  private var _totalTunnelRequests: Int = 0

  var totalDownstreamBytes: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return _totalDownstreamBytes
  }

  var totalUpstreamBytes: Int64 {
    lock.lock()
    defer { lock.unlock() }
    return _totalUpstreamBytes
  }

  var activeTunnelConnections: Int {
    lock.lock()
    defer { lock.unlock() }
    return _activeTunnelConnections
  }

  var totalTunnelRequests: Int {
    lock.lock()
    defer { lock.unlock() }
    return _totalTunnelRequests
  }

  func incrementTunnelConnection() {
    lock.lock()
    _activeTunnelConnections += 1
    _totalTunnelRequests += 1
    lock.unlock()
  }

  func decrementTunnelConnection() {
    lock.lock()
    if _activeTunnelConnections > 0 {
      _activeTunnelConnections -= 1
    }
    lock.unlock()
  }

  func resetCounters() {
    lock.lock()
    _totalDownstreamBytes = 0
    _totalUpstreamBytes = 0
    _totalTunnelRequests = 0
    downstreamSamples.removeAll()
    upstreamSamples.removeAll()
    lock.unlock()
  }

  func recordDownstreamBytes(_ count: Int) {
    guard count > 0 else { return }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let bucketMs = nowMs - (nowMs % 50)
    lock.lock()
    _totalDownstreamBytes += Int64(count)
    if let lastIdx = downstreamSamples.indices.last, downstreamSamples[lastIdx].timestampMs == bucketMs {
      downstreamSamples[lastIdx].bytes += count
    } else {
      downstreamSamples.append((bucketMs, count))
      if downstreamSamples.count > 64 {
        let cutoff = nowMs - 2200
        downstreamSamples.removeAll { $0.timestampMs < cutoff }
      }
    }
    lock.unlock()
  }

  func recordUpstreamBytes(_ count: Int) {
    guard count > 0 else { return }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let bucketMs = nowMs - (nowMs % 50)
    lock.lock()
    _totalUpstreamBytes += Int64(count)
    if let lastIdx = upstreamSamples.indices.last, upstreamSamples[lastIdx].timestampMs == bucketMs {
      upstreamSamples[lastIdx].bytes += count
    } else {
      upstreamSamples.append((bucketMs, count))
      if upstreamSamples.count > 64 {
        let cutoff = nowMs - 2200
        upstreamSamples.removeAll { $0.timestampMs < cutoff }
      }
    }
    lock.unlock()
  }

  var recentDownstreamBytesPerSecond: Double {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let cutoff = nowMs - 1500
    lock.lock()
    downstreamSamples.removeAll { $0.timestampMs < cutoff }
    var totalBytes = 0
    var earliestMs = nowMs
    for s in downstreamSamples {
      totalBytes += s.bytes
      if s.timestampMs < earliestMs {
        earliestMs = s.timestampMs
      }
    }
    lock.unlock()
    guard totalBytes > 0 else { return 0.0 }
    let spanSec = max(0.35, min(1.5, Double(nowMs - earliestMs + 50) / 1000.0))
    return Double(totalBytes) / spanSec
  }

  var recentUpstreamBytesPerSecond: Double {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let cutoff = nowMs - 1800
    lock.lock()
    upstreamSamples.removeAll { $0.timestampMs < cutoff }
    var totalBytes = 0
    var earliestMs = nowMs
    for s in upstreamSamples {
      totalBytes += s.bytes
      if s.timestampMs < earliestMs {
        earliestMs = s.timestampMs
      }
    }
    lock.unlock()
    guard totalBytes > 0 else { return 0.0 }
    let spanSec = max(0.45, Double(nowMs - earliestMs) / 1000.0)
    return Double(totalBytes) / spanSec
  }
}

// MARK: - Local Client Proxy Tunnel Bridge for tvOS (Trojan / VLESS / Shadowsocks AEAD / SOCKS5 / HTTP + Real-Time Exit IP Probe)

struct TvParsedProxyNodeCredentials: Sendable {
  let id: String
  let name: String
  let proto: String
  let host: String
  let port: Int
  var username: String = ""
  var password: String = ""
  var cipher: String = "aes-256-gcm"
  var sni: String = ""
  var tls: Bool = false
  var network: String = "tcp"
  var wsHost: String = ""
  var wsPath: String = "/"
}

struct TvRealTimeProxyIpSnapshot: Sendable {
  let routeLabel: String
  let isUsingProxy: Bool
  let nodeName: String
  let protocolBadge: String
  let entryHostPort: String
  let entryResolvedIp: String
  let exitPublicIp: String
  let exitLocation: String
  let exitIsp: String
  let rttMs: Int
}

final class TvLocalProxyTunnelServer: @unchecked Sendable {
  static let shared = TvLocalProxyTunnelServer()

  private let lock = NSLock()
  private var listener: NWListener?
  private(set) var port: UInt16 = 0
  private let queue = DispatchQueue(label: "tv.liuguang.proxy.tunnel", qos: .userInitiated, attributes: .concurrent)
  private var activeNode: TvSubscriptionNode?
  private var activeCreds: TvParsedProxyNodeCredentials?
  private var lastKnownNode: TvSubscriptionNode?
  private var lastKnownCreds: TvParsedProxyNodeCredentials?
  private var fallbackCredsPool: [TvParsedProxyNodeCredentials] = []
  private var proxyEnabled: Bool = false
  private(set) var configRevision: UInt64 = 0
  private var ipCache: [String: (snapshot: TvRealTimeProxyIpSnapshot, timestampMs: Int64)] = [:]

  private init() {
    startListenerIfNeeded()
  }

  func configure(node: TvSubscriptionNode?, enabled: Bool) {
    startListenerIfNeeded()
    let parsed = node.map { Self.parseCredentials(from: $0) }
    lock.lock()
    let changed = (self.activeNode?.id != node?.id) || (self.proxyEnabled != (enabled && (parsed != nil)))
    self.activeNode = node
    self.activeCreds = parsed
    if let node, let parsed {
      self.lastKnownNode = node
      self.lastKnownCreds = parsed
    }
    self.proxyEnabled = enabled && (parsed != nil)
    if changed {
      self.configRevision &+= 1
    }
    lock.unlock()
    if let h = parsed?.host, !h.isEmpty {
      queue.async {
        _ = Self.resolveRealEntryIpSync(h)
      }
    }
  }

  func seedFallbackNode(_ node: TvSubscriptionNode?, backupNodes: [TvSubscriptionNode] = []) {
    startListenerIfNeeded()
    let parsedPrimary = node.map { Self.parseCredentials(from: $0) }
    var parsedPool: [TvParsedProxyNodeCredentials] = []
    if let p = parsedPrimary {
      parsedPool.append(p)
    }
    for n in backupNodes.prefix(8) where n.isSupportedByClientTunnel {
      let c = Self.parseCredentials(from: n)
      if !c.host.isEmpty && !parsedPool.contains(where: { $0.host == c.host && $0.port == c.port && $0.proto == c.proto }) {
        parsedPool.append(c)
      }
    }
    lock.lock()
    if let node, let parsedPrimary {
      self.lastKnownNode = node
      self.lastKnownCreds = parsedPrimary
    } else if self.lastKnownCreds == nil, let first = parsedPool.first {
      self.lastKnownCreds = first
    }
    if !parsedPool.isEmpty {
      self.fallbackCredsPool = parsedPool
    }
    lock.unlock()
    if let h = parsedPrimary?.host, !h.isEmpty {
      queue.async {
        _ = Self.resolveRealEntryIpSync(h)
      }
    }
  }

  var hasAvailableTunnelNode: Bool {
    lock.lock()
    defer { lock.unlock() }
    return (activeCreds != nil || lastKnownCreds != nil || !fallbackCredsPool.isEmpty) && port > 0
  }

  var currentActiveNode: TvSubscriptionNode? {
    lock.lock()
    defer { lock.unlock() }
    return proxyEnabled ? activeNode : nil
  }

  var isProxyActive: Bool {
    lock.lock()
    defer { lock.unlock() }
    return proxyEnabled && activeCreds != nil && port > 0
  }

  func proxyConnectionDictionary(allowFallbackNode: Bool = false) -> [AnyHashable: Any]? {
    lock.lock()
    let hasCreds = (proxyEnabled && activeCreds != nil) || (allowFallbackNode && (activeCreds != nil || lastKnownCreds != nil || !fallbackCredsPool.isEmpty))
    let p = Int(port)
    lock.unlock()
    guard hasCreds, p > 0 else { return nil }
    return [
      kCFNetworkProxiesHTTPEnable as String: 1,
      kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
      kCFNetworkProxiesHTTPPort as String: p,
      "HTTPSEnable": 1,
      "HTTPSProxy": "127.0.0.1",
      "HTTPSPort": p,
    ]
  }

  func makeProxiedUrlSession(timeoutRequest: TimeInterval = 12, timeoutResource: TimeInterval = 30) -> URLSession {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = timeoutRequest
    cfg.timeoutIntervalForResource = timeoutResource
    cfg.httpMaximumConnectionsPerHost = 24
    cfg.httpShouldSetCookies = true
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    if let dict = proxyConnectionDictionary() {
      cfg.connectionProxyDictionary = dict
    }
    return URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
  }

  func startListenerIfNeeded() {
    lock.lock()
    if let existing = listener {
      if case .ready = existing.state, port > 0 {
        lock.unlock()
        return
      }
      existing.cancel()
      listener = nil
      port = 0
    }
    lock.unlock()
    do {
      let params = NWParameters.tcp
      params.allowLocalEndpointReuse = true
      let nwListener = try NWListener(using: params, on: .any)
      nwListener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          if let p = nwListener.port?.rawValue, p > 0 {
            self.lock.lock()
            self.port = p
            self.lock.unlock()
          }
        case .failed, .cancelled:
          self.lock.lock()
          if self.listener === nwListener {
            self.port = 0
            self.listener = nil
          }
          self.lock.unlock()
        default:
          break
        }
      }
      nwListener.newConnectionHandler = { [weak self] conn in
        self?.handleClientConnection(conn)
      }
      nwListener.start(queue: queue)
      lock.lock()
      self.listener = nwListener
      lock.unlock()
    } catch {}
  }

  func handleEnterForeground() {
    Self.dnsLock.lock()
    Self.realEntryIpCache.removeAll()
    Self.dnsLock.unlock()

    lock.lock()
    ipCache.removeAll()
    configRevision &+= 1
    let activeHost = activeCreds?.host ?? lastKnownCreds?.host ?? ""
    lock.unlock()

    startListenerIfNeeded()
    if !activeHost.isEmpty {
      queue.async {
        _ = Self.resolveRealEntryIpSync(activeHost)
      }
    }
  }

  private func handleClientConnection(_ client: NWConnection) {
    client.start(queue: queue)
    client.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, _, err in
      guard let self, err == nil, let data, !data.isEmpty,
            let headerStr = String(data: data, encoding: .isoLatin1) else {
        client.cancel()
        return
      }
      let lines = headerStr.components(separatedBy: "\r\n")
      guard let firstLine = lines.first else {
        client.cancel()
        return
      }
      let parts = firstLine.components(separatedBy: " ")
      guard parts.count >= 2 else {
        client.cancel()
        return
      }
      let method = parts[0].uppercased()
      let target = parts[1]
      let isConnect = (method == "CONNECT")
      var targetHost = ""
      var targetPort = isConnect ? 443 : 80

      if isConnect {
        let hp = target.components(separatedBy: ":")
        targetHost = hp.first ?? ""
        if hp.count >= 2, let p = Int(hp.last ?? ""), p > 0 {
          targetPort = p
        }
      } else if let u = URL(string: target), let h = u.host, !h.isEmpty {
        targetHost = h
        targetPort = u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80)
      } else {
        for line in lines.dropFirst() where line.lowercased().hasPrefix("host:") {
          let hVal = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
          let hp = hVal.components(separatedBy: ":")
          targetHost = hp.first ?? ""
          if hp.count >= 2, let p = Int(hp.last ?? ""), p > 0 {
            targetPort = p
          }
          break
        }
      }

      guard !targetHost.isEmpty else {
        client.cancel()
        return
      }

      self.lock.lock()
      let creds = (self.proxyEnabled ? self.activeCreds : nil) ?? self.lastKnownCreds ?? self.fallbackCredsPool.first
      self.lock.unlock()

      if isConnect {
        let established = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
        client.send(content: established, completion: .contentProcessed { sendErr in
          guard sendErr == nil else {
            client.cancel()
            return
          }
          client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { firstPayload, _, _, rxErr in
            guard rxErr == nil, let firstPayload, !firstPayload.isEmpty else {
              client.cancel()
              return
            }
            TvNetworkSpeedMonitor.shared.recordUpstreamBytes(firstPayload.count)
            self.openTunnelAndBridge(
              client: client,
              creds: creds,
              targetHost: targetHost,
              targetPort: targetPort,
              initialPayload: firstPayload
            )
          }
        })
      } else {
        let rewritten = Self.rewriteOriginFormHttpRequest(lines: lines, rawData: data)
        TvNetworkSpeedMonitor.shared.recordUpstreamBytes(rewritten.count)
        self.openTunnelAndBridge(
          client: client,
          creds: creds,
          targetHost: targetHost,
          targetPort: targetPort,
          initialPayload: rewritten
        )
      }
    }
  }

  private static func rewriteOriginFormHttpRequest(lines: [String], rawData: Data) -> Data {
    guard !lines.isEmpty else { return rawData }
    var out = ""
    let parts = lines[0].components(separatedBy: " ")
    if parts.count >= 3, let u = URL(string: parts[1]), u.host != nil {
      let path = u.path.isEmpty ? "/" : u.path
      let query = (u.query != nil && !u.query!.isEmpty) ? "?\(u.query!)" : ""
      out += "\(parts[0]) \(path)\(query) \(parts[2])\r\n"
    } else {
      out += "\(lines[0])\r\n"
    }
    for l in lines.dropFirst() {
      if l.isEmpty { break }
      if l.lowercased().hasPrefix("proxy-connection:") { continue }
      out += "\(l)\r\n"
    }
    out += "\r\n"
    return Data(out.utf8)
  }

  private func openTunnelAndBridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials?,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    guard let creds else {
      openDirectBridge(client: client, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      return
    }

    let proto = creds.proto.lowercased()
    if proto == "trojan" {
      openTrojanBridge(client: client, creds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    } else if proto == "vless" {
      openVlessBridge(client: client, creds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    } else if proto == "ss" || proto == "shadowsocks" {
      openShadowsocksBridge(client: client, creds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    } else if proto == "socks5" || proto == "socks" {
      openSocks5Bridge(client: client, creds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    } else if proto == "http" || proto == "https" {
      openHttpProxyBridge(client: client, creds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    } else {
      openDirectBridge(client: client, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
    }
  }

  private func makeUpstreamConnection(host: String, port: Int, useTls: Bool, sni: String) -> NWConnection {
    let nwHost = NWEndpoint.Host(host)
    let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? .https
    if useTls {
      let tlsOptions = NWProtocolTLS.Options()
      let serverName = sni.isEmpty ? host : sni
      sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, serverName)
      sec_protocol_options_set_verify_block(
        tlsOptions.securityProtocolOptions,
        { _, _, completionHandler in completionHandler(true) },
        queue
      )
      let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
      return NWConnection(host: nwHost, port: nwPort, using: params)
    } else {
      return NWConnection(host: nwHost, port: nwPort, using: .tcp)
    }
  }

  private func openDirectBridge(
    client: NWConnection,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    let upstream = makeUpstreamConnection(host: targetHost, port: targetPort, useTls: false, sni: "")
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()
    upstream.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        upstream.send(content: initialPayload, completion: .contentProcessed { err in
          if err != nil {
            self?.closePair(client: client, upstream: upstream)
            return
          }
          self?.pipeRawBidirectional(client: client, upstream: upstream, stripVlessHeader: false)
        })
      case .failed, .cancelled:
        self?.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private static func isProbeOnlyHost(_ targetHost: String) -> Bool {
    let h = targetHost.lowercased()
    return h == "ip-api.com" || h == "www.cloudflare.com" || h == "cp.cloudflare.com" || h == "www.apple.com"
  }

  private func fallbackOrClose(
    client: NWConnection,
    upstream: NWConnection,
    failedCreds: TvParsedProxyNodeCredentials? = nil,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    if Self.isProbeOnlyHost(targetHost) {
      closePair(client: client, upstream: upstream)
      return
    }
    closePair(client: client, upstream: upstream, countDecrementOnly: true)
    if let failed = failedCreds {
      lock.lock()
      let nextAlt = fallbackCredsPool.first(where: { $0.host != failed.host || $0.port != failed.port })
      if let alt = nextAlt {
        // Rotate pool so dead primary isn't retried first on the very next request
        fallbackCredsPool.removeAll(where: { $0.host == failed.host && $0.port == failed.port })
        fallbackCredsPool.append(failed)
        if lastKnownCreds?.host == failed.host && lastKnownCreds?.port == failed.port {
          lastKnownCreds = alt
        }
      }
      lock.unlock()
      if let alt = nextAlt {
        openTunnelAndBridge(client: client, creds: alt, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
        return
      }
    }
    openDirectBridge(client: client, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
  }

  private func openTrojanBridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    let sni = creds.sni.isEmpty ? (creds.wsHost.isEmpty ? creds.host : creds.wsHost) : creds.sni
    let connectHost = Self.resolveRealEntryIpSync(creds.host)
    let upstream = makeUpstreamConnection(host: connectHost, port: creds.port, useTls: true, sni: sni)
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()
    var didFinishHandshakeOrFallback = false
    queue.asyncAfter(deadline: .now() + 2.8) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let shouldAbort = !didFinishHandshakeOrFallback
      if shouldAbort { didFinishHandshakeOrFallback = true }
      self.lock.unlock()
      if shouldAbort {
        self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      }
    }

    let passHash = Self.sha224Hex(creds.password)
    let hostBytes = Array(targetHost.utf8)
    var packet = Data()
    packet.append(contentsOf: passHash.utf8)
    packet.append(contentsOf: [0x0D, 0x0A, 0x01, 0x03, UInt8(hostBytes.count)])
    packet.append(contentsOf: hostBytes)
    packet.append(contentsOf: [UInt8((targetPort >> 8) & 0xFF), UInt8(targetPort & 0xFF), 0x0D, 0x0A])
    packet.append(initialPayload)

    let isWs = (creds.network.lowercased() == "ws")
    let wsHost = creds.wsHost.isEmpty ? sni : creds.wsHost
    let wsPath = creds.wsPath.isEmpty ? "/" : (creds.wsPath.hasPrefix("/") ? creds.wsPath : "/\(creds.wsPath)")

    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.lock.lock()
        guard !didFinishHandshakeOrFallback else {
          self.lock.unlock()
          return
        }
        didFinishHandshakeOrFallback = true
        self.lock.unlock()
        if isWs {
          self.performWebSocketUpgradeAndPipe(
            client: client,
            upstream: upstream,
            wsHost: wsHost,
            wsPath: wsPath,
            firstTunnelPacket: packet,
            stripVlessHeader: false
          )
        } else {
          upstream.send(content: packet, completion: .contentProcessed { err in
            if err != nil {
              self.closePair(client: client, upstream: upstream)
              return
            }
            self.pipeRawBidirectional(client: client, upstream: upstream, stripVlessHeader: false)
          })
        }
      case .failed:
        self.lock.lock()
        let canFallback = !didFinishHandshakeOrFallback
        if canFallback { didFinishHandshakeOrFallback = true }
        self.lock.unlock()
        if canFallback {
          self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
        }
      case .cancelled:
        self.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private func openVlessBridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    guard let uuidBytes = Self.parseUuidBytes(creds.password) else {
      if Self.isProbeOnlyHost(targetHost) {
        client.cancel()
      } else {
        openDirectBridge(client: client, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      }
      return
    }
    let sni = creds.sni.isEmpty ? (creds.wsHost.isEmpty ? creds.host : creds.wsHost) : creds.sni
    let connectHost = Self.resolveRealEntryIpSync(creds.host)
    let upstream = makeUpstreamConnection(host: connectHost, port: creds.port, useTls: creds.tls, sni: sni)
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()
    var didFinishHandshakeOrFallback = false
    queue.asyncAfter(deadline: .now() + 2.8) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let shouldAbort = !didFinishHandshakeOrFallback
      if shouldAbort { didFinishHandshakeOrFallback = true }
      self.lock.unlock()
      if shouldAbort {
        self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      }
    }

    let hostBytes = Array(targetHost.utf8)
    var packet = Data([0x00])
    packet.append(uuidBytes)
    packet.append(contentsOf: [
      0x00, // addon len 0
      0x01, // TCP
      UInt8((targetPort >> 8) & 0xFF),
      UInt8(targetPort & 0xFF),
      0x02, // Domain
      UInt8(hostBytes.count),
    ])
    packet.append(contentsOf: hostBytes)
    packet.append(initialPayload)

    let isWs = (creds.network.lowercased() == "ws")
    let wsHost = creds.wsHost.isEmpty ? sni : creds.wsHost
    let wsPath = creds.wsPath.isEmpty ? "/" : (creds.wsPath.hasPrefix("/") ? creds.wsPath : "/\(creds.wsPath)")

    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.lock.lock()
        guard !didFinishHandshakeOrFallback else {
          self.lock.unlock()
          return
        }
        didFinishHandshakeOrFallback = true
        self.lock.unlock()
        if isWs {
          self.performWebSocketUpgradeAndPipe(
            client: client,
            upstream: upstream,
            wsHost: wsHost,
            wsPath: wsPath,
            firstTunnelPacket: packet,
            stripVlessHeader: true
          )
        } else {
          upstream.send(content: packet, completion: .contentProcessed { err in
            if err != nil {
              self.closePair(client: client, upstream: upstream)
              return
            }
            self.pipeRawBidirectional(client: client, upstream: upstream, stripVlessHeader: true)
          })
        }
      case .failed:
        self.lock.lock()
        let canFallback = !didFinishHandshakeOrFallback
        if canFallback { didFinishHandshakeOrFallback = true }
        self.lock.unlock()
        if canFallback {
          self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
        }
      case .cancelled:
        self.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private func openSocks5Bridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    let connectHost = Self.resolveRealEntryIpSync(creds.host)
    let sni = creds.sni.isEmpty ? creds.host : creds.sni
    let upstream = makeUpstreamConnection(host: connectHost, port: creds.port, useTls: creds.tls, sni: sni)
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()

    func sendSocks5ConnectRequest() {
      let hostBytes = Array(targetHost.utf8)
      var connReq = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)])
      connReq.append(contentsOf: hostBytes)
      connReq.append(contentsOf: [UInt8((targetPort >> 8) & 0xFF), UInt8(targetPort & 0xFF)])
      upstream.send(content: connReq, completion: .contentProcessed { [weak self] cErr in
        guard let self, cErr == nil else {
          self?.closePair(client: client, upstream: upstream)
          return
        }
        upstream.receive(minimumIncompleteLength: 4, maximumLength: 64) { cResp, _, _, crErr in
          guard crErr == nil, let cResp, cResp.count >= 4, cResp[1] == 0x00 else {
            self.closePair(client: client, upstream: upstream)
            return
          }
          upstream.send(content: initialPayload, completion: .contentProcessed { pErr in
            guard pErr == nil else {
              self.closePair(client: client, upstream: upstream)
              return
            }
            self.pipeRawBidirectional(client: client, upstream: upstream, stripVlessHeader: false)
          })
        }
      })
    }

    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        let hasAuth = !creds.username.isEmpty || !creds.password.isEmpty
        let greet = hasAuth ? Data([0x05, 0x02, 0x00, 0x02]) : Data([0x05, 0x01, 0x00])
        upstream.send(content: greet, completion: .contentProcessed { err in
          guard err == nil else {
            self.closePair(client: client, upstream: upstream)
            return
          }
          upstream.receive(minimumIncompleteLength: 2, maximumLength: 16) { resp, _, _, rErr in
            guard rErr == nil, let resp, resp.count >= 2, resp[0] == 0x05 else {
              self.closePair(client: client, upstream: upstream)
              return
            }
            if resp[1] == 0x02 {
              let uBytes = Array(creds.username.utf8)
              let pBytes = Array(creds.password.utf8)
              var authPkt = Data([0x01, UInt8(clamping: uBytes.count)])
              authPkt.append(contentsOf: uBytes.prefix(255))
              authPkt.append(UInt8(clamping: pBytes.count))
              authPkt.append(contentsOf: pBytes.prefix(255))
              upstream.send(content: authPkt, completion: .contentProcessed { aErr in
                guard aErr == nil else {
                  self.closePair(client: client, upstream: upstream)
                  return
                }
                upstream.receive(minimumIncompleteLength: 2, maximumLength: 16) { aResp, _, _, arErr in
                  guard arErr == nil, let aResp, aResp.count >= 2, aResp[1] == 0x00 else {
                    self.closePair(client: client, upstream: upstream)
                    return
                  }
                  sendSocks5ConnectRequest()
                }
              })
            } else if resp[1] == 0x00 {
              sendSocks5ConnectRequest()
            } else {
              self.closePair(client: client, upstream: upstream)
            }
          }
        })
      case .failed:
        self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      case .cancelled:
        self.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private func openHttpProxyBridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    let connectHost = Self.resolveRealEntryIpSync(creds.host)
    let sni = creds.sni.isEmpty ? creds.host : creds.sni
    let upstream = makeUpstreamConnection(host: connectHost, port: creds.port, useTls: creds.tls || creds.proto.lowercased() == "https", sni: sni)
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()
    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        var connectHeader = "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n"
        if !creds.username.isEmpty || !creds.password.isEmpty {
          let rawAuth = "\(creds.username):\(creds.password)"
          let b64 = Data(rawAuth.utf8).base64EncodedString()
          connectHeader += "Proxy-Authorization: Basic \(b64)\r\n"
        }
        connectHeader += "\r\n"
        upstream.send(content: Data(connectHeader.utf8), completion: .contentProcessed { err in
          guard err == nil else {
            self.closePair(client: client, upstream: upstream)
            return
          }
          upstream.receive(minimumIncompleteLength: 12, maximumLength: 4096) { resp, _, _, rErr in
            guard rErr == nil, let resp, let str = String(data: resp, encoding: .isoLatin1), str.contains(" 200 ") else {
              self.closePair(client: client, upstream: upstream)
              return
            }
            upstream.send(content: initialPayload, completion: .contentProcessed { pErr in
              guard pErr == nil else {
                self.closePair(client: client, upstream: upstream)
                return
              }
              self.pipeRawBidirectional(client: client, upstream: upstream, stripVlessHeader: false)
            })
          }
        })
      case .failed:
        self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      case .cancelled:
        self.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private func openShadowsocksBridge(
    client: NWConnection,
    creds: TvParsedProxyNodeCredentials,
    targetHost: String,
    targetPort: Int,
    initialPayload: Data
  ) {
    let c = creds.cipher.lowercased()
    let isChaCha = c.contains("chacha20")
    let keyLen = isChaCha ? 32 : (c.contains("128") ? 16 : 32)
    let saltLen = keyLen
    let masterKey = Self.evpBytesToKey(password: creds.password, keyLen: keyLen)
    var clientSalt = Data(count: saltLen)
    for i in 0..<saltLen { clientSalt[i] = UInt8.random(in: 0...255) }
    let clientSubkey = Self.hkdfSha1(ikm: masterKey, salt: clientSalt, info: Data("ss-subkey".utf8), outLen: keyLen)

    let hostBytes = Array(targetHost.utf8)
    var plain = Data([0x03, UInt8(hostBytes.count)])
    plain.append(contentsOf: hostBytes)
    plain.append(contentsOf: [UInt8((targetPort >> 8) & 0xFF), UInt8(targetPort & 0xFF)])
    plain.append(initialPayload)

    var clientNonce: UInt64 = 0
    guard let firstEnc = Self.ssAeadPack(plain: plain, subkey: clientSubkey, isChaCha: isChaCha, nonceCounter: &clientNonce) else {
      if Self.isProbeOnlyHost(targetHost) {
        client.cancel()
      } else {
        openDirectBridge(client: client, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      }
      return
    }
    var firstPacket = clientSalt
    firstPacket.append(firstEnc)

    let connectHost = Self.resolveRealEntryIpSync(creds.host)
    let upstream = makeUpstreamConnection(host: connectHost, port: creds.port, useTls: false, sni: "")
    TvNetworkSpeedMonitor.shared.incrementTunnelConnection()
    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        upstream.send(content: firstPacket, completion: .contentProcessed { err in
          guard err == nil else {
            self.closePair(client: client, upstream: upstream)
            return
          }
          self.pipeShadowsocksBidirectional(
            client: client,
            upstream: upstream,
            masterKey: masterKey,
            clientSubkey: clientSubkey,
            initialClientNonce: clientNonce,
            saltLen: saltLen,
            keyLen: keyLen,
            isChaCha: isChaCha
          )
        })
      case .failed:
        self.fallbackOrClose(client: client, upstream: upstream, failedCreds: creds, targetHost: targetHost, targetPort: targetPort, initialPayload: initialPayload)
      case .cancelled:
        self.closePair(client: client, upstream: upstream)
      default:
        break
      }
    }
    upstream.start(queue: queue)
  }

  private static func encodeMaskedWebSocketBinaryFrame(_ payload: Data) -> Data {
    var frame = Data([0x82]) // FIN + Binary opcode
    let len = payload.count
    if len <= 125 {
      frame.append(UInt8(len) | 0x80)
    } else if len <= 65535 {
      frame.append(126 | 0x80)
      frame.append(UInt8((len >> 8) & 0xFF))
      frame.append(UInt8(len & 0xFF))
    } else {
      frame.append(127 | 0x80)
      let u64 = UInt64(len)
      for shift in stride(from: 56, through: 0, by: -8) {
        frame.append(UInt8((u64 >> shift) & 0xFF))
      }
    }
    let mask: [UInt8] = [
      UInt8.random(in: 0...255),
      UInt8.random(in: 0...255),
      UInt8.random(in: 0...255),
      UInt8.random(in: 0...255),
    ]
    frame.append(contentsOf: mask)
    var masked = Data(count: len)
    payload.withUnsafeBytes { rawPtr in
      guard let src = rawPtr.bindMemory(to: UInt8.self).baseAddress else { return }
      masked.withUnsafeMutableBytes { dstPtr in
        guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return }
        for i in 0..<len {
          dst[i] = src[i] ^ mask[i & 3]
        }
      }
    }
    frame.append(masked)
    return frame
  }

  private func performWebSocketUpgradeAndPipe(
    client: NWConnection,
    upstream: NWConnection,
    wsHost: String,
    wsPath: String,
    firstTunnelPacket: Data,
    stripVlessHeader: Bool
  ) {
    var rawKey = Data(count: 16)
    for i in 0..<16 { rawKey[i] = UInt8.random(in: 0...255) }
    let wsKey = rawKey.base64EncodedString()
    let upgradeReq =
      "GET \(wsPath) HTTP/1.1\r\n" +
      "Host: \(wsHost)\r\n" +
      "Upgrade: websocket\r\n" +
      "Connection: Upgrade\r\n" +
      "Sec-WebSocket-Key: \(wsKey)\r\n" +
      "Sec-WebSocket-Version: 13\r\n" +
      "User-Agent: Mozilla/5.0\r\n\r\n"

    upstream.send(content: Data(upgradeReq.utf8), completion: .contentProcessed { [weak self] err in
      guard let self, err == nil else {
        self?.closePair(client: client, upstream: upstream)
        return
      }
      var headerBuf = Data()
      func readUpgradeHeader() {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, isComplete, rErr in
          guard let self, rErr == nil, let chunk, !chunk.isEmpty else {
            self?.closePair(client: client, upstream: upstream)
            return
          }
          headerBuf.append(chunk)
          if let range = headerBuf.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {
            let headData = headerBuf.subdata(in: 0..<range.lowerBound)
            let headStr = String(data: headData, encoding: .isoLatin1) ?? ""
            guard headStr.contains(" 101 ") else {
              self.closePair(client: client, upstream: upstream)
              return
            }
            let leftover = headerBuf.subdata(in: range.upperBound..<headerBuf.count)
            let firstWsFrame = Self.encodeMaskedWebSocketBinaryFrame(firstTunnelPacket)
            upstream.send(content: firstWsFrame, completion: .contentProcessed { sErr in
              guard sErr == nil else {
                self.closePair(client: client, upstream: upstream)
                return
              }
              self.pipeWebSocketBidirectional(
                client: client,
                upstream: upstream,
                initialRxBuffer: leftover,
                stripVlessHeader: stripVlessHeader
              )
            })
          } else if headerBuf.count > 16384 || isComplete {
            self.closePair(client: client, upstream: upstream)
          } else {
            readUpgradeHeader()
          }
        }
      }
      readUpgradeHeader()
    })
  }

  private func pipeWebSocketBidirectional(
    client: NWConnection,
    upstream: NWConnection,
    initialRxBuffer: Data,
    stripVlessHeader: Bool
  ) {
    let wsLock = NSLock()
    var rxBuf = initialRxBuffer
    var vlessParsed = !stripVlessHeader
    var vlessBuf = Data()

    func extractFrames() -> Data {
      var extracted = Data()
      while rxBuf.count >= 2 {
        let b0 = rxBuf[rxBuf.startIndex]
        let b1 = rxBuf[rxBuf.startIndex + 1]
        let opcode = b0 & 0x0F
        let isMasked = (b1 & 0x80) != 0
        var payloadLen = Int(b1 & 0x7F)
        var headerLen = 2
        if payloadLen == 126 {
          guard rxBuf.count >= 4 else { break }
          payloadLen = (Int(rxBuf[rxBuf.startIndex + 2]) << 8) | Int(rxBuf[rxBuf.startIndex + 3])
          headerLen = 4
        } else if payloadLen == 127 {
          guard rxBuf.count >= 10 else { break }
          var len64: UInt64 = 0
          for i in 0..<8 {
            len64 = (len64 << 8) | UInt64(rxBuf[rxBuf.startIndex + 2 + i])
          }
          payloadLen = Int(clamping: len64)
          headerLen = 10
        }
        let maskLen = isMasked ? 4 : 0
        let totalFrameLen = headerLen + maskLen + payloadLen
        guard rxBuf.count >= totalFrameLen else { break }
        let payloadStart = rxBuf.startIndex + headerLen + maskLen
        var framePayload = rxBuf.subdata(in: payloadStart..<(payloadStart + payloadLen))
        if isMasked {
          let m0 = rxBuf[rxBuf.startIndex + headerLen]
          let m1 = rxBuf[rxBuf.startIndex + headerLen + 1]
          let m2 = rxBuf[rxBuf.startIndex + headerLen + 2]
          let m3 = rxBuf[rxBuf.startIndex + headerLen + 3]
          let mask = [m0, m1, m2, m3]
          for i in 0..<framePayload.count {
            framePayload[i] ^= mask[i & 3]
          }
        }
        rxBuf.removeSubrange(rxBuf.startIndex..<(rxBuf.startIndex + totalFrameLen))
        if opcode == 0x01 || opcode == 0x02 || opcode == 0x00 {
          if !vlessParsed {
            vlessBuf.append(framePayload)
            if vlessBuf.count >= 2 {
              let addonLen = Int(vlessBuf[1])
              if vlessBuf.count >= 2 + addonLen {
                vlessParsed = true
                extracted.append(vlessBuf.subdata(in: (2 + addonLen)..<vlessBuf.count))
                vlessBuf.removeAll()
              }
            }
          } else {
            extracted.append(framePayload)
          }
        }
      }
      return extracted
    }

    func pumpClientToUpstream() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordUpstreamBytes(data.count)
          let wsFrame = Self.encodeMaskedWebSocketBinaryFrame(data)
          upstream.send(content: wsFrame, completion: .contentProcessed { sErr in
            if sErr != nil || isComplete {
              self.closePair(client: client, upstream: upstream)
            } else {
              pumpClientToUpstream()
            }
          })
          return
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    func pumpUpstreamToClient() {
      upstream.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
          wsLock.lock()
          rxBuf.append(data)
          let outPlain = extractFrames()
          wsLock.unlock()
          if !outPlain.isEmpty {
            client.send(content: outPlain, completion: .contentProcessed { sErr in
              if sErr != nil || isComplete {
                self.closePair(client: client, upstream: upstream)
              } else {
                pumpUpstreamToClient()
              }
            })
            return
          } else if !isComplete && err == nil {
            pumpUpstreamToClient()
            return
          }
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    wsLock.lock()
    let initialPlain = extractFrames()
    wsLock.unlock()
    if !initialPlain.isEmpty {
      client.send(content: initialPlain, completion: .contentProcessed { _ in })
    }
    pumpClientToUpstream()
    pumpUpstreamToClient()
  }

  private func pipeShadowsocksBidirectional(
    client: NWConnection,
    upstream: NWConnection,
    masterKey: Data,
    clientSubkey: Data,
    initialClientNonce: UInt64,
    saltLen: Int,
    keyLen: Int,
    isChaCha: Bool
  ) {
    let stateLock = NSLock()
    var clientNonce = initialClientNonce
    var serverNonce: UInt64 = 0
    var serverSubkey: Data? = nil
    var rxBuf = Data()
    var pendingLen: Int? = nil

    func pumpClientToUpstream() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordUpstreamBytes(data.count)
          stateLock.lock()
          let packed = Self.ssAeadPack(plain: data, subkey: clientSubkey, isChaCha: isChaCha, nonceCounter: &clientNonce)
          stateLock.unlock()
          if let packed {
            upstream.send(content: packed, completion: .contentProcessed { sErr in
              if sErr != nil || isComplete {
                self.closePair(client: client, upstream: upstream)
              } else {
                pumpClientToUpstream()
              }
            })
            return
          }
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    func pumpUpstreamToClient() {
      upstream.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
          var outPlain = Data()
          var failed = false
          stateLock.lock()
          rxBuf.append(data)
          if serverSubkey == nil, rxBuf.count >= saltLen {
            let srvSalt = rxBuf.subdata(in: 0..<saltLen)
            rxBuf.removeSubrange(0..<saltLen)
            serverSubkey = Self.hkdfSha1(ikm: masterKey, salt: srvSalt, info: Data("ss-subkey".utf8), outLen: keyLen)
          }
          if let sKey = serverSubkey {
            while true {
              if pendingLen == nil {
                guard rxBuf.count >= 18 else { break }
                let encLen = rxBuf.subdata(in: 0..<18)
                guard let decLen = Self.ssAeadOpen(cipherWithTag: encLen, subkey: sKey, isChaCha: isChaCha, nonce: serverNonce) else {
                  failed = true
                  break
                }
                serverNonce += 1
                rxBuf.removeSubrange(0..<18)
                pendingLen = ((Int(decLen[0]) << 8) | Int(decLen[1])) & 0x3FFF
              }
              if let pLen = pendingLen {
                let need = pLen + 16
                guard rxBuf.count >= need else { break }
                let encPayload = rxBuf.subdata(in: 0..<need)
                guard let decPayload = Self.ssAeadOpen(cipherWithTag: encPayload, subkey: sKey, isChaCha: isChaCha, nonce: serverNonce) else {
                  failed = true
                  break
                }
                serverNonce += 1
                rxBuf.removeSubrange(0..<need)
                pendingLen = nil
                outPlain.append(decPayload)
              }
            }
          }
          stateLock.unlock()

          if failed {
            self.closePair(client: client, upstream: upstream)
            return
          }
          if !outPlain.isEmpty {
            client.send(content: outPlain, completion: .contentProcessed { sErr in
              if sErr != nil || isComplete {
                self.closePair(client: client, upstream: upstream)
              } else {
                pumpUpstreamToClient()
              }
            })
            return
          }
          if !isComplete && err == nil {
            pumpUpstreamToClient()
            return
          }
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    pumpClientToUpstream()
    pumpUpstreamToClient()
  }

  private func pipeRawBidirectional(
    client: NWConnection,
    upstream: NWConnection,
    stripVlessHeader: Bool
  ) {
    let vlessLock = NSLock()
    var vlessParsed = !stripVlessHeader
    var vlessBuf = Data()

    func pumpClientToUpstream() {
      client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordUpstreamBytes(data.count)
          upstream.send(content: data, completion: .contentProcessed { sErr in
            if sErr != nil || isComplete {
              self.closePair(client: client, upstream: upstream)
            } else {
              pumpClientToUpstream()
            }
          })
          return
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    func pumpUpstreamToClient() {
      upstream.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, err in
        guard let self else { return }
        if let data, !data.isEmpty {
          TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
          var forwardData = data
          vlessLock.lock()
          if !vlessParsed {
            vlessBuf.append(data)
            if vlessBuf.count >= 2 {
              let addonLen = Int(vlessBuf[1])
              if vlessBuf.count >= 2 + addonLen {
                vlessParsed = true
                forwardData = vlessBuf.subdata(in: (2 + addonLen)..<vlessBuf.count)
                vlessBuf.removeAll()
              } else {
                forwardData = Data()
              }
            } else {
              forwardData = Data()
            }
          }
          vlessLock.unlock()

          if !forwardData.isEmpty {
            client.send(content: forwardData, completion: .contentProcessed { sErr in
              if sErr != nil || isComplete {
                self.closePair(client: client, upstream: upstream)
              } else {
                pumpUpstreamToClient()
              }
            })
            return
          } else if !isComplete && err == nil {
            pumpUpstreamToClient()
            return
          }
        }
        if err != nil || isComplete {
          self.closePair(client: client, upstream: upstream)
        }
      }
    }

    pumpClientToUpstream()
    pumpUpstreamToClient()
  }

  private func closePair(client: NWConnection, upstream: NWConnection, countDecrementOnly: Bool = false) {
    TvNetworkSpeedMonitor.shared.decrementTunnelConnection()
    upstream.stateUpdateHandler = nil
    upstream.cancel()
    if !countDecrementOnly {
      client.cancel()
    }
  }

  // MARK: - Crypto & Node Credential Parser Helpers

  private static func sha224Hex(_ input: String) -> String {
    let data = Data(input.utf8)
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
    data.withUnsafeBytes { ptr in
      _ = CC_SHA224(ptr.baseAddress, CC_LONG(data.count), &digest)
    }
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private static func parseUuidBytes(_ uuidStr: String) -> Data? {
    let hex = uuidStr.replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard hex.count == 32 else { return nil }
    var out = Data(capacity: 16)
    var idx = hex.startIndex
    for _ in 0..<16 {
      let next = hex.index(idx, offsetBy: 2)
      guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
      out.append(b)
      idx = next
    }
    return out
  }

  private static func evpBytesToKey(password: String, keyLen: Int) -> Data {
    let passBytes = Data(password.utf8)
    var result = Data()
    var prev = Data()
    while result.count < keyLen {
      var input = prev
      input.append(passBytes)
      var md5 = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
      input.withUnsafeBytes { ptr in
        _ = CC_MD5(ptr.baseAddress, CC_LONG(input.count), &md5)
      }
      prev = Data(md5)
      result.append(prev)
    }
    return result.prefix(keyLen)
  }

  private static func hkdfSha1(ikm: Data, salt: Data, info: Data, outLen: Int) -> Data {
    var prk = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    salt.withUnsafeBytes { saltPtr in
      ikm.withUnsafeBytes { ikmPtr in
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), saltPtr.baseAddress, salt.count, ikmPtr.baseAddress, ikm.count, &prk)
      }
    }
    var okm = Data()
    var t = Data()
    var counter: UInt8 = 1
    while okm.count < outLen {
      var msg = t
      msg.append(info)
      msg.append(counter)
      var block = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
      msg.withUnsafeBytes { msgPtr in
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), prk, prk.count, msgPtr.baseAddress, msg.count, &block)
      }
      t = Data(block)
      okm.append(t)
      counter &+= 1
    }
    return okm.prefix(outLen)
  }

  private static func makeSsNonce(_ counter: UInt64) -> Data {
    var n = Data(repeating: 0, count: 12)
    var le = counter.littleEndian
    withUnsafeBytes(of: &le) { ptr in
      for i in 0..<8 { n[i] = ptr[i] }
    }
    return n
  }

  private static func ssAeadEncrypt(plain: Data, subkey: Data, isChaCha: Bool, nonce: UInt64) -> Data? {
    let nonceData = makeSsNonce(nonce)
    let key = SymmetricKey(data: subkey)
    do {
      if isChaCha {
        let chachaNonce = try ChaChaPoly.Nonce(data: nonceData)
        let sealed = try ChaChaPoly.seal(plain, using: key, nonce: chachaNonce)
        var out = Data(sealed.ciphertext)
        out.append(sealed.tag)
        return out
      } else {
        let aesNonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plain, using: key, nonce: aesNonce)
        var out = Data(sealed.ciphertext)
        out.append(sealed.tag)
        return out
      }
    } catch {
      return nil
    }
  }

  private static func ssAeadOpen(cipherWithTag: Data, subkey: Data, isChaCha: Bool, nonce: UInt64) -> Data? {
    guard cipherWithTag.count >= 16 else { return nil }
    let nonceData = makeSsNonce(nonce)
    let key = SymmetricKey(data: subkey)
    let ct = cipherWithTag.prefix(cipherWithTag.count - 16)
    let tag = cipherWithTag.suffix(16)
    do {
      if isChaCha {
        let chachaNonce = try ChaChaPoly.Nonce(data: nonceData)
        let box = try ChaChaPoly.SealedBox(nonce: chachaNonce, ciphertext: ct, tag: tag)
        return try ChaChaPoly.open(box, using: key)
      } else {
        let aesNonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: aesNonce, ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: key)
      }
    } catch {
      return nil
    }
  }

  private static func ssAeadPack(plain: Data, subkey: Data, isChaCha: Bool, nonceCounter: inout UInt64) -> Data? {
    var out = Data()
    var offset = 0
    while offset < plain.count {
      let end = min(offset + 0x3FFF, plain.count)
      let slice = plain.subdata(in: offset..<end)
      let lenData = Data([UInt8((slice.count >> 8) & 0xFF), UInt8(slice.count & 0xFF)])
      guard let encLen = ssAeadEncrypt(plain: lenData, subkey: subkey, isChaCha: isChaCha, nonce: nonceCounter) else { return nil }
      nonceCounter += 1
      guard let encPayload = ssAeadEncrypt(plain: slice, subkey: subkey, isChaCha: isChaCha, nonce: nonceCounter) else { return nil }
      nonceCounter += 1
      out.append(encLen)
      out.append(encPayload)
      offset = end
    }
    return out
  }

  static func parseCredentials(from node: TvSubscriptionNode) -> TvParsedProxyNodeCredentials {
    let raw = node.rawUri.trimmingCharacters(in: .whitespacesAndNewlines)
    var creds = TvParsedProxyNodeCredentials(
      id: node.id,
      name: node.displayTitle,
      proto: node.type.lowercased(),
      host: node.host,
      port: node.port
    )

    if raw.contains("server:") && raw.contains("port:") {
      // Clash YAML line
      func yamlVal(_ k: String) -> String {
        guard let r = raw.range(of: "\(k):") else { return "" }
        var s = String(raw[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let c = s.firstIndex(of: ",") { s = String(s[..<c]) }
        if let b = s.firstIndex(of: "}") { s = String(s[..<b]) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
      }
      let pw = yamlVal("password")
      let uuid = yamlVal("uuid")
      creds.password = !pw.isEmpty ? pw : uuid
      creds.username = yamlVal("username")
      let cipher = yamlVal("cipher")
      if !cipher.isEmpty { creds.cipher = cipher }
      let sni = yamlVal("sni")
      let servername = yamlVal("servername")
      creds.sni = !sni.isEmpty ? sni : servername
      let tlsStr = yamlVal("tls").lowercased()
      creds.tls = (tlsStr == "true" || tlsStr == "1" || creds.proto == "trojan")
      let net = yamlVal("network")
      if !net.isEmpty { creds.network = net.lowercased() }
      return creds
    }

    guard let schemeRange = raw.range(of: "://") else { return creds }
    let proto = String(raw[..<schemeRange.lowerBound]).lowercased()
    var body = String(raw[schemeRange.upperBound...])
    if let hashIdx = body.firstIndex(of: "#") {
      body = String(body[..<hashIdx])
    }

    if proto == "ss" || proto == "shadowsocks" {
      var queryPart = ""
      if let qIdx = body.firstIndex(of: "?") {
        queryPart = String(body[body.index(after: qIdx)...])
        body = String(body[..<qIdx])
      }
      if !body.contains("@"), let dec = decodeBase64(body), dec.contains("@") {
        body = dec
      }
      if let atIdx = body.lastIndex(of: "@") {
        var userInfo = String(body[..<atIdx])
        if !userInfo.contains(":"), let decUser = decodeBase64(userInfo), decUser.contains(":") {
          userInfo = decUser
        }
        if let colon = userInfo.firstIndex(of: ":") {
          creds.cipher = String(userInfo[..<colon])
          creds.password = String(userInfo[userInfo.index(after: colon)...]).removingPercentEncoding
            ?? String(userInfo[userInfo.index(after: colon)...])
        }
      }
      if !queryPart.isEmpty {
        // Optional plugin params
        _ = queryPart
      }
      return creds
    }

    if let comp = URLComponents(string: raw) {
      let user = (comp.user ?? "").removingPercentEncoding ?? (comp.user ?? "")
      let pass = (comp.password ?? "").removingPercentEncoding ?? (comp.password ?? "")
      if proto == "trojan" || proto == "vless" {
        creds.password = !pass.isEmpty ? pass : user
        creds.tls = (proto == "trojan")
      } else {
        creds.username = user
        creds.password = pass
      }
      for item in comp.queryItems ?? [] {
        let k = item.name.lowercased()
        let v = item.value ?? ""
        switch k {
        case "sni", "peer":
          if !v.isEmpty { creds.sni = v }
        case "security":
          if v.lowercased() == "tls" || v.lowercased() == "reality" || v.lowercased() == "xtls" {
            creds.tls = true
          }
        case "type", "net":
          if !v.isEmpty { creds.network = v.lowercased() }
        case "host":
          if !v.isEmpty { creds.wsHost = v }
        case "path":
          if !v.isEmpty { creds.wsPath = v }
        default:
          break
        }
      }
    }
    return creds
  }

  private static func decodeBase64(_ raw: String) -> String? {
    var padded = raw
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
      .components(separatedBy: .whitespacesAndNewlines)
      .joined()
    guard !padded.isEmpty else { return nil }
    while padded.count % 4 != 0 { padded.append("=") }
    guard let data = Data(base64Encoded: padded, options: .ignoreUnknownCharacters) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private static let dnsLock = NSLock()
  private static var realEntryIpCache: [String: (ip: String, expiresAtMs: Int64)] = [:]

  private static func isFakeOrBogusIp(_ ip: String) -> Bool {
    let s = ip.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return true }
    return s.hasPrefix("198.18.") ||
      s.hasPrefix("198.19.") ||
      s.hasPrefix("198.20.") ||
      s.hasPrefix("198.21.") ||
      s.hasPrefix("240.") ||
      s == "0.0.0.0" ||
      s == "255.255.255.255"
  }

  private static func isIpv4Literal(_ s: String) -> Bool {
    let parts = s.components(separatedBy: ".")
    guard parts.count == 4 else { return false }
    for p in parts {
      guard let v = UInt8(p), String(v) == p else { return false }
    }
    return true
  }

  static func resolveRealEntryIpSync(_ host: String) -> String {
    let clean = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return clean }
    if clean == "localhost" { return "127.0.0.1" }
    if isIpv4Literal(clean) || clean.contains(":") {
      return clean
    }

    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    dnsLock.lock()
    if let hit = realEntryIpCache[clean], nowMs < hit.expiresAtMs, !hit.ip.isEmpty {
      dnsLock.unlock()
      return hit.ip
    }
    dnsLock.unlock()

    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 2.0
    cfg.timeoutIntervalForResource = 2.5
    cfg.connectionProxyDictionary = [:]
    let directSession = URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
    defer { directSession.finishTasksAndInvalidate() }

    let encHost = clean.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clean

    // 1. Alibaba Public DoH (223.5.5.5 / 223.6.6.6)
    for dohIp in ["223.5.5.5", "223.6.6.6"] {
      guard let u = URL(string: "https://\(dohIp)/resolve?name=\(encHost)&type=A") else { continue }
      var req = URLRequest(url: u)
      req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
      let sem = DispatchSemaphore(value: 0)
      var resolvedIp: String? = nil
      let task = directSession.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        guard err == nil,
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let data,
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = dict["Answer"] as? [[String: Any]] else { return }
        for ans in answers {
          let type = (ans["type"] as? Int) ?? 0
          let candidate = (ans["data"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          if type == 1, isIpv4Literal(candidate), !isFakeOrBogusIp(candidate), !candidate.hasPrefix("127.") {
            resolvedIp = candidate
            break
          }
        }
      }
      task.resume()
      _ = sem.wait(timeout: .now() + 2.2)
      if let ip = resolvedIp {
        dnsLock.lock()
        realEntryIpCache[clean] = (ip, nowMs + 30 * 60 * 1000)
        dnsLock.unlock()
        return ip
      }
    }

    // 2. DNSPod HTTP DNS (119.29.29.29)
    if let u = URL(string: "http://119.29.29.29/d?dn=\(encHost)") {
      let sem = DispatchSemaphore(value: 0)
      var resolvedIp: String? = nil
      let task = directSession.dataTask(with: u) { data, resp, err in
        defer { sem.signal() }
        guard err == nil,
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let data,
              let text = String(data: data, encoding: .utf8) else { return }
        for part in text.components(separatedBy: CharacterSet(charactersIn: ";,")) {
          let candidate = part.trimmingCharacters(in: .whitespacesAndNewlines)
          if isIpv4Literal(candidate), !isFakeOrBogusIp(candidate), !candidate.hasPrefix("127.") {
            resolvedIp = candidate
            break
          }
        }
      }
      task.resume()
      _ = sem.wait(timeout: .now() + 2.0)
      if let ip = resolvedIp {
        dnsLock.lock()
        realEntryIpCache[clean] = (ip, nowMs + 30 * 60 * 1000)
        dnsLock.unlock()
        return ip
      }
    }

    // 3. Fallback to OS DNS only if not a Fake-IP
    let sysIp = resolveHostToIp(clean)
    if isIpv4Literal(sysIp) && !isFakeOrBogusIp(sysIp) {
      dnsLock.lock()
      realEntryIpCache[clean] = (sysIp, nowMs + 5 * 60 * 1000)
      dnsLock.unlock()
      return sysIp
    }
    return clean
  }

  static func resolveRealEntryIp(_ host: String) async -> String {
    await withCheckedContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        cont.resume(returning: resolveRealEntryIpSync(host))
      }
    }
  }

  private static func resolveHostToIp(_ host: String) -> String {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    hints.ai_family = AF_UNSPEC
    var res: UnsafeMutablePointer<addrinfo>? = nil
    let err = getaddrinfo(host, nil, &hints, &res)
    guard err == 0, let first = res else { return host }
    defer { freeaddrinfo(res) }
    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    if getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
      let ip = String(cString: hostBuf)
      if !ip.isEmpty { return ip }
    }
    return host
  }

  private func cachedIpSnapshot(key: String, nowMs: Int64) -> TvRealTimeProxyIpSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    guard let hit = ipCache[key], nowMs - hit.timestampMs < 25_000 else { return nil }
    return hit.snapshot
  }

  private func storeIpSnapshot(_ snapshot: TvRealTimeProxyIpSnapshot, forKey key: String, nowMs: Int64) {
    lock.lock()
    ipCache[key] = (snapshot, nowMs)
    lock.unlock()
  }

  func probeRealTimeIpInfo(
    node: TvSubscriptionNode?,
    routeMode: TvScenarioRouteMode,
    selectionMode: TvProxySelectionMode,
    forceRefresh: Bool = false
  ) async -> TvRealTimeProxyIpSnapshot {
    let isProxy = (routeMode == .proxyNode && node != nil)
    let isRelay = (routeMode == .serverRelay)
    let cacheKey = isProxy ? "node:\(node!.id)" : (isRelay ? "relay" : "direct")
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

    if !forceRefresh, let cached = cachedIpSnapshot(key: cacheKey, nowMs: nowMs) {
      return cached
    }

    let routeLabel: String = {
      if isProxy {
        return selectionMode == .autoFastest ? "代理加速 · 自动择优" : "代理加速 · 手动锁定"
      }
      if isRelay {
        return "服务端代理中转"
      }
      return "客户端直连模式"
    }()
    let nodeName = isProxy
      ? node!.displayTitle
      : (isRelay ? "主服务端中转 (/api/vod/proxy)" : "本机网络直连 (Direct)")
    let protoBadge = isProxy
      ? node!.type.uppercased()
      : (isRelay ? "HTTP-RELAY" : "DIRECT")
    let entryHostPort = isProxy ? "\(node!.host):\(node!.port)" : "本机网卡直出"
    let resolvedEntryHost = isProxy ? await Self.resolveRealEntryIp(node!.host) : ""
    let entryIp = isProxy ? "\(resolvedEntryHost):\(node!.port)" : "本机直连"

    if isProxy {
      configure(node: node, enabled: true)
    }

    let probeSession = isProxy
      ? makeProxiedUrlSession(timeoutRequest: 5, timeoutResource: 6)
      : {
          let cfg = URLSessionConfiguration.ephemeral
          cfg.timeoutIntervalForRequest = 4.5
          cfg.timeoutIntervalForResource = 5.5
          return URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
        }()
    defer { probeSession.finishTasksAndInvalidate() }

    var exitIp = ""
    var exitLoc = ""
    var exitIsp = ""
    var rttMs = isProxy ? (node?.latencyMs ?? 0) : 0

    // 1. Probe ip-api.com (Chinese location & ISP)
    if let u1 = URL(string: "http://ip-api.com/json/?lang=zh-CN&fields=status,country,regionName,city,isp,org,query") {
      let t0 = Date()
      var req = URLRequest(url: u1)
      req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
      if let (data, resp) = try? await probeSession.data(for: req),
         let http = resp as? HTTPURLResponse, http.statusCode == 200,
         let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         (dict["status"] as? String) == "success" {
        rttMs = max(1, Int(Date().timeIntervalSince(t0) * 1000))
        exitIp = (dict["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let country = (dict["country"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let region = (dict["regionName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let city = (dict["city"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !country.isEmpty { parts.append(country) }
        if !region.isEmpty && region != country { parts.append(region) }
        if !city.isEmpty && city != region { parts.append(city) }
        exitLoc = parts.joined(separator: " · ")
        exitIsp = (dict["isp"] as? String ?? dict["org"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    // 2. Fallback to Cloudflare cdn-cgi/trace
    if exitIp.isEmpty, let u2 = URL(string: "https://www.cloudflare.com/cdn-cgi/trace") {
      let t0 = Date()
      if let (data, resp) = try? await probeSession.data(from: u2),
         let http = resp as? HTTPURLResponse, http.statusCode == 200,
         let text = String(data: data, encoding: .utf8) {
        rttMs = max(1, Int(Date().timeIntervalSince(t0) * 1000))
        for line in text.components(separatedBy: "\n") {
          if line.hasPrefix("ip=") {
            exitIp = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
          } else if line.hasPrefix("loc=") {
            exitLoc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
          } else if line.hasPrefix("colo=") {
            exitIsp = "Cloudflare \(String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines))"
          }
        }
      }
    }

    let snapshot = TvRealTimeProxyIpSnapshot(
      routeLabel: routeLabel,
      isUsingProxy: isProxy || isRelay,
      nodeName: nodeName,
      protocolBadge: protoBadge,
      entryHostPort: entryHostPort,
      entryResolvedIp: entryIp,
      exitPublicIp: exitIp.isEmpty ? (isProxy ? "代理连接不可用" : "探测超时") : exitIp,
      exitLocation: exitLoc.isEmpty ? (isProxy ? "请切换可用节点或重新测速" : "本地网络") : exitLoc,
      exitIsp: exitIsp,
      rttMs: rttMs
    )
    if !exitIp.isEmpty {
      storeIpSnapshot(snapshot, forKey: cacheKey, nowMs: nowMs)
    }
    return snapshot
  }
}

// MARK: - Multi-Range Local HLS Accelerator Proxy for tvOS AVPlayer
// Solves two root causes of Apple TV live stream stalls:
// 1. Upstream IPTV CDNs throttle single TCP connections to ~110 KB/s (causing 3-4 MB .ts segments to take 28-40s and roll off the 3-segment sliding window).
//    By splitting each .ts segment into 8 parallel HTTP Range requests (HTTP 206), download speed increases 6x-8x (600+ KB/s, finishing in ~3s).
// 2. Upstream GSLB gateways (e.g. openresty 302 redirectors) return `Content-Type: text/html` on redirect and 3-segment sliding windows;
//    serving normalized `application/vnd.apple.mpegurl` and `video/mp2t` from `127.0.0.1` gives AVPlayer instant, stall-free playback.

actor TvHlsSegmentCacheActor {
  struct SegmentEntry {
    let seq: Int
    let infLine: String
    let absoluteUrl: String
  }

  private var generation: Int = 0
  private var gatewayUrl: String = ""
  private var streamUrl: String = ""
  private var headers: [String: String] = [:]
  private var cache: [String: Data] = [:]
  private var cacheOrder: [String] = []
  private var inFlight: [String: Task<Data?, Never>] = [:]
  private var slidingWindow: [SegmentEntry] = []
  private var vodSegmentUrls: [String] = []
  private var vodSegmentIndexByUrl: [String: Int] = [:]
  private var vodPlayheadIndex: Int = 0
  private var nextSeqNumber: Int = 1
  private var prefetchTask: Task<Void, Never>? = nil
  private var cachedRewrittenVodPlaylist: String? = nil

  func configureSession(gatewayUrl: String, resolvedUrl: String, headers: [String: String]) -> Int {
    prefetchTask?.cancel()
    prefetchTask = nil
    for (_, t) in inFlight { t.cancel() }
    inFlight.removeAll()
    cache.removeAll()
    cacheOrder.removeAll()
    slidingWindow.removeAll()
    vodSegmentUrls.removeAll()
    vodSegmentIndexByUrl.removeAll()
    vodPlayheadIndex = 0
    cachedRewrittenVodPlaylist = nil
    nextSeqNumber = 1
    generation &+= 1
    self.gatewayUrl = gatewayUrl
    self.streamUrl = resolvedUrl
    self.headers = headers
    return generation
  }

  func currentConfig() -> (gen: Int, gatewayUrl: String, streamUrl: String, headers: [String: String]) {
    (generation, gatewayUrl, streamUrl, headers)
  }

  func updateStreamUrl(_ newUrl: String, forGen gen: Int) {
    guard gen == generation, !newUrl.isEmpty else { return }
    if self.streamUrl != newUrl {
      self.streamUrl = newUrl
      self.cachedRewrittenVodPlaylist = nil
    }
  }

  func cachedVodPlaylist(forGen gen: Int) -> String? {
    guard gen == generation else { return nil }
    return cachedRewrittenVodPlaylist
  }

  func setCachedVodPlaylist(_ playlist: String, forGen gen: Int) {
    guard gen == generation else { return }
    cachedRewrittenVodPlaylist = playlist
  }

  func registerVodSegments(_ urls: [String], forGen gen: Int) {
    guard gen == generation else { return }
    vodSegmentUrls = urls
    vodPlayheadIndex = 0
    var indexMap: [String: Int] = [:]
    indexMap.reserveCapacity(urls.count)
    for (idx, u) in urls.enumerated() where indexMap[u] == nil {
      indexMap[u] = idx
    }
    vodSegmentIndexByUrl = indexMap
  }

  func nextVodSegmentsToPrefetch(
    after url: String? = nil,
    maxInFlight: Int = 16,
    lookahead: Int = 48,
    gen: Int
  ) -> [String] {
    guard gen == generation, !vodSegmentUrls.isEmpty else { return [] }
    if let u = url, let idx = vodSegmentIndexByUrl[u] {
      vodPlayheadIndex = idx
    }
    let availableSlots = max(0, maxInFlight - inFlight.count)
    guard availableSlots > 0 else { return [] }
    let start = max(0, vodPlayheadIndex)
    guard start < vodSegmentUrls.count else { return [] }
    let end = min(vodSegmentUrls.count, start + lookahead)
    var out: [String] = []
    for i in start..<end {
      let candidate = vodSegmentUrls[i]
      if cache[candidate] == nil && inFlight[candidate] == nil {
        out.append(candidate)
        if out.count >= availableSlots { break }
      }
    }
    return out
  }

  func mergeSlidingSegments(newSegments: [(inf: String, url: String)], forGen gen: Int) -> [SegmentEntry] {
    guard gen == generation else { return [] }
    for item in newSegments {
      if !slidingWindow.contains(where: { $0.absoluteUrl == item.url }) {
        slidingWindow.append(SegmentEntry(seq: nextSeqNumber, infLine: item.inf, absoluteUrl: item.url))
        nextSeqNumber += 1
      }
    }
    if slidingWindow.count > 6 {
      slidingWindow.removeFirst(slidingWindow.count - 6)
    }
    return slidingWindow
  }

  func cachedData(for url: String, gen: Int) -> Data? {
    guard gen == generation else { return nil }
    return cache[url]
  }

  func setPrefetchTask(_ task: Task<Void, Never>, forGen gen: Int) {
    guard gen == generation else {
      task.cancel()
      return
    }
    prefetchTask?.cancel()
    prefetchTask = task
  }

  func fetchOrJoinSegment(
    url: String,
    gen: Int,
    downloader: @Sendable @escaping (String, [String: String]) async -> Data?
  ) async -> Data? {
    guard gen == generation else { return nil }
    if let hit = cache[url] { return hit }
    if let existing = inFlight[url] {
      return await existing.value
    }
    let hdrs = self.headers
    let task = Task<Data?, Never> {
      await downloader(url, hdrs)
    }
    inFlight[url] = task
    let data = await task.value
    inFlight.removeValue(forKey: url)
    guard gen == generation, let valid = data, !valid.isEmpty else { return data }
    cache[url] = valid
    cacheOrder.append(url)
    if cacheOrder.count > 96 {
      let old = cacheOrder.removeFirst()
      cache.removeValue(forKey: old)
    }
    return valid
  }
}

// MARK: - Zero-Copy Hardware VideoToolbox / AudioToolbox HTTP-FLV Direct Engine (AVSampleBufferDisplayLayer + AVSampleBufferAudioRenderer)
// Bypasses AVPlayer's HLS/MPEG-TS demuxer completely for HTTP-FLV live streams (斗鱼一起看 / 虎牙一起看 / YY轮播),
// feeding H.264/HEVC NALUs and AAC audio packets directly into tvOS hardware decoders with 0ms segment wait!

final class TvDirectFlvHardwareEngine: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private static let activeEnginesLock = NSLock()
  private static var activeEngines = NSHashTable<TvDirectFlvHardwareEngine>.weakObjects()

  static func stopAllOtherEngines(except active: TvDirectFlvHardwareEngine?) {
    activeEnginesLock.lock()
    let others = activeEngines.allObjects.filter { $0 !== active }
    activeEnginesLock.unlock()
    for engine in others {
      engine.stop()
    }
  }

  let displayLayer = AVSampleBufferDisplayLayer()
  let audioRenderer = AVSampleBufferAudioRenderer()
  let synchronizer = AVSampleBufferRenderSynchronizer()

  private let lock = NSLock()
  private var buffer = Data()
  private var cursor = 0
  private var headerSkipped = false

  private var videoFormatDesc: CMVideoFormatDescription? = nil
  private var audioFormatDesc: CMAudioFormatDescription? = nil
  private var nalLengthSize: Int = 4
  private var videoCodecId: UInt8 = 0
  private var cachedH264Sps: Data? = nil
  private var cachedH264Pps: Data? = nil
  private var cachedHevcParamSets: [Data] = []

  private var lastVideoRawDtsMs: Int64 = -1
  private var normVideoDtsMs: Int64 = 0
  private var lastAudioRawDtsMs: Int64 = -1
  private var normAudioDtsMs: Int64 = 0
  private var audioSampleRate: Int32 = 48000
  private var nextAudioSamplePts: Int64 = -1
  private var renderedVideoFrameCount: Int = 0
  private var reconnectAttempts: Int = 0
  private var initialGatewayCandidate: (url: URL, headers: [String: String], useProxy: Bool)? = nil

  private var hasStartedSynchronizer = false
  private var hasRenderedFirstVideoFrame = false
  private var lastFrameReceivedAt: Date = Date()

  private var task: URLSessionDataTask?
  private var session: URLSession?
  private var mkvTask: Task<Void, Never>?
  private var mkvReaderId: UUID = UUID()
  private var isMkvMode: Bool = false
  private var mkvProxyUrl: URL? = nil
  private var mkvDurationSec: Double = 0
  private var mkvCurrentPositionSec: Double = 0
  private var mkvTargetSeekSec: Double? = nil
  private var mkvPlaybackRate: Float = 1.0
  private var mkvVideoTrackNum: Int = -1
  private var mkvAudioTrackNum: Int = -1
  private var mkvSelectedAudioTrackNum: Int = -1
  private var mkvAudioTrackPriority: Int = 0
  private var mkvAudioIsTrueHdCoreExtract: Bool = false
  private var mkvVideoWidth: Int32 = 3840
  private var mkvVideoHeight: Int32 = 2160
  private var mkvVideoFrameDurationMs: Int64 = 42
  private var mkvNextMonotonicDtsMs: Int64 = -1
  private var mkvMaxObservedPtsMs: Int64 = 0
  private var mkvNeedsKeyframeAfterFlush: Bool = false
  private var mkvRawCodecPrivate: Data = Data()
  private var mkvVideoContentCompPrefix: Data = Data()
  private var mkvAudioContentCompPrefix: Data = Data()
  private var mkvTimestampScaleNs: Int64 = 1_000_000
  private var mkvAudioFormatId: AudioFormatID = kAudioFormatMPEG4AAC
  private var mkvAudioFramesPerPacket: Int64 = 1024
  private var mkvAudioChannels: UInt32 = 2
  private var mkvAudioBitDepth: UInt32 = 16
  struct MkvAudioTrackCandidate: Sendable, Identifiable {
    var id: Int { trackNum }
    let trackNum: Int
    var demuxTrackNum: Int
    let codecId: String
    var demuxCodecId: String
    var displayTitle: String
    let detailSubtitle: String
    let language: String
    let channels: UInt32
    var demuxChannels: UInt32
    let sampleRate: Double
    var demuxSampleRate: Double
    let bitDepth: UInt32
    var demuxBitDepth: UInt32
    let codecPrivate: Data
    var demuxCodecPrivate: Data
    let compPrefix: Data
    var demuxCompPrefix: Data
    var isTrueHdCore: Bool
    var isHardwareSupported: Bool
    let isCommentary: Bool
    let priority: Int
  }

  private var mkvCuePoints: [(timeSec: Double, clusterFileOffset: Int64)] = []
  private var mkvAudioTracks: [MkvAudioTrackCandidate] = []
  private var isStopped = true
  private var isPaused = false

  private var candidates: [(url: URL, headers: [String: String], useProxy: Bool)] = []
  private var candidateIndex: Int = 0

  var onFirstFrameRendered: (@Sendable () -> Void)?
  var onAllCandidatesFailed: (@Sendable () -> Void)?
  var onMkvProgress: (@Sendable (_ positionSec: Double, _ durationSec: Double) -> Void)?

  var availableMkvAudioTracks: [MkvAudioTrackCandidate] {
    lock.lock()
    defer { lock.unlock() }
    return mkvAudioTracks
  }

  var currentMkvAudioTrackNum: Int {
    lock.lock()
    defer { lock.unlock() }
    return mkvSelectedAudioTrackNum > 0 ? mkvSelectedAudioTrackNum : mkvAudioTrackNum
  }

  private func applyMkvAudioCandidateLocked(_ candidate: MkvAudioTrackCandidate) {
    mkvSelectedAudioTrackNum = candidate.trackNum
    mkvAudioTrackNum = candidate.demuxTrackNum
    mkvAudioTrackPriority = candidate.priority
    mkvAudioIsTrueHdCoreExtract = candidate.isTrueHdCore
    mkvAudioContentCompPrefix = candidate.demuxCompPrefix
    nextAudioSamplePts = -1
    configureMkvAudioFormatLocked(
      codecId: candidate.isTrueHdCore ? "A_AC3" : candidate.demuxCodecId,
      codecPrivate: candidate.isTrueHdCore ? Data() : candidate.demuxCodecPrivate,
      sampleRate: candidate.demuxSampleRate,
      channels: candidate.isTrueHdCore ? min(6, candidate.demuxChannels) : candidate.demuxChannels,
      bitDepth: candidate.demuxBitDepth
    )
  }

  @discardableResult
  func selectMkvAudioTrack(trackNum: Int) -> String? {
    let curPos = currentPositionSec
    lock.lock()
    guard let chosen = mkvAudioTracks.first(where: { $0.trackNum == trackNum }) else {
      lock.unlock()
      return nil
    }
    let prevDemuxTrack = mkvAudioTrackNum
    applyMkvAudioCandidateLocked(chosen)
    let newDemuxTrack = mkvAudioTrackNum
    let title = chosen.displayTitle
    if isMkvMode && !isStopped && curPos > 0.5 && newDemuxTrack != prevDemuxTrack {
      // Re-seek to the current timestamp in RAM so the newly selected audio track starts playing at 0ms instead of after the 3.5s video lookahead buffer!
      mkvTargetSeekSec = curPos
    }
    lock.unlock()
    audioRenderer.flush()
    return title
  }

  func cycleMkvAudioTrack() -> String? {
    lock.lock()
    guard mkvAudioTracks.count > 1 else {
      let onlyTitle = mkvAudioTracks.first?.displayTitle
      lock.unlock()
      return onlyTitle
    }
    let activeId = mkvSelectedAudioTrackNum > 0 ? mkvSelectedAudioTrackNum : mkvAudioTrackNum
    let curIdx = mkvAudioTracks.firstIndex(where: { $0.trackNum == activeId }) ?? 0
    let nextTrack = mkvAudioTracks[(curIdx + 1) % mkvAudioTracks.count]
    lock.unlock()
    return selectMkvAudioTrack(trackNum: nextTrack.trackNum)
  }

  var currentDurationSec: Double {
    lock.lock()
    defer { lock.unlock() }
    return mkvDurationSec
  }

  var currentPositionSec: Double {
    lock.lock()
    defer { lock.unlock() }
    if isMkvMode && hasStartedSynchronizer {
      let t = CMTimeGetSeconds(synchronizer.currentTime())
      if t.isFinite && t >= 0 {
        return t
      }
    }
    return mkvCurrentPositionSec
  }

  override init() {
    super.init()
    Self.activeEnginesLock.lock()
    Self.activeEngines.add(self)
    Self.activeEnginesLock.unlock()
    self.displayLayer.videoGravity = .resizeAspect
    self.audioRenderer.volume = 1.0
    self.audioRenderer.isMuted = false
    self.synchronizer.addRenderer(self.displayLayer)
    self.synchronizer.addRenderer(self.audioRenderer)
  }

  deinit {
    stop()
  }

  var isActivelyPlaying: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !isStopped && !isPaused && hasRenderedFirstVideoFrame
  }

  var hasRecentFrames: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !isStopped && hasRenderedFirstVideoFrame && Date().timeIntervalSince(lastFrameReceivedAt) < 12.0
  }

  func start(
    primaryUrl: String,
    primaryHeaders: [String: String],
    gatewayUrl: String,
    gatewayHeaders: [String: String],
    serverProxyUrl: String,
    serverAuthHeaders: [String: String],
    forceProxyNode: Bool = false
  ) {
    Self.stopAllOtherEngines(except: self)
    stop()

    var list: [(url: URL, headers: [String: String], useProxy: Bool)] = []
    let hasProxyNode = TvLocalProxyTunnelServer.shared.hasAvailableTunnelNode
    func addCandidate(_ urlStr: String, _ hdrs: [String: String], _ proxy: Bool) {
      let clean = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty, let u = URL(string: clean) else { return }
      if !list.contains(where: { $0.url == u && $0.useProxy == proxy }) {
        list.append((u, hdrs, proxy))
      }
    }

    if forceProxyNode && hasProxyNode {
      addCandidate(primaryUrl, primaryHeaders, true)
      if gatewayUrl != primaryUrl {
        addCandidate(gatewayUrl, gatewayHeaders, true)
      }
      addCandidate(primaryUrl, primaryHeaders, false)
    } else {
      addCandidate(primaryUrl, primaryHeaders, false)
      if gatewayUrl != primaryUrl {
        addCandidate(gatewayUrl, gatewayHeaders, false)
      }
      if hasProxyNode {
        addCandidate(primaryUrl, primaryHeaders, true)
        if gatewayUrl != primaryUrl {
          addCandidate(gatewayUrl, gatewayHeaders, true)
        }
      }
    }

    guard !list.isEmpty else {
      onAllCandidatesFailed?()
      return
    }

    lock.lock()
    self.isStopped = false
    self.isPaused = false
    self.candidates = list
    self.candidateIndex = 0
    self.hasStartedSynchronizer = false
    self.hasRenderedFirstVideoFrame = false
    self.renderedVideoFrameCount = 0
    self.reconnectAttempts = 0
    let gwClean = gatewayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if !gwClean.isEmpty, let gwU = URL(string: gwClean) {
      self.initialGatewayCandidate = (gwU, gatewayHeaders, forceProxyNode && hasProxyNode)
    } else {
      self.initialGatewayCandidate = list.first
    }
    self.lastFrameReceivedAt = Date()
    lock.unlock()

    let first = list[0]
    launchCandidate(url: first.url, headers: first.headers, useProxy: first.useProxy, preserveTimeline: false)
  }

  func pause() {
    lock.lock()
    isPaused = true
    lock.unlock()
    synchronizer.rate = 0.0
  }

  func resume() {
    lock.lock()
    let started = hasStartedSynchronizer
    let rate = mkvPlaybackRate
    isPaused = false
    lock.unlock()
    if started {
      synchronizer.rate = rate
    }
  }

  func setPlaybackRate(_ rate: Float) {
    lock.lock()
    mkvPlaybackRate = max(0.5, min(2.0, rate))
    let started = hasStartedSynchronizer
    let paused = isPaused
    lock.unlock()
    if started && !paused {
      synchronizer.rate = mkvPlaybackRate
    }
  }

  func seek(to seconds: Double) {
    lock.lock()
    guard isMkvMode, !isStopped else {
      lock.unlock()
      return
    }
    let clamped = max(0, mkvDurationSec > 0 ? min(seconds, mkvDurationSec) : seconds)
    let proxyUrl = mkvProxyUrl
    mkvTargetSeekSec = clamped
    mkvCurrentPositionSec = clamped
    mkvNextMonotonicDtsMs = -1
    mkvMaxObservedPtsMs = 0
    nextAudioSamplePts = -1
    hasStartedSynchronizer = false
    mkvNeedsKeyframeAfterFlush = true
    lock.unlock()

    if let proxyUrl {
      TvLocalHlsProxyServer.shared.abortInFlightForEngineSeek(proxyUrl: proxyUrl)
    }
    synchronizer.rate = 0.0
    displayLayer.flush()
    audioRenderer.flush()
  }

  func stop() {
    lock.lock()
    isStopped = true
    isPaused = false
    let t = task
    let s = session
    let mt = mkvTask
    task = nil
    session = nil
    mkvTask = nil
    isMkvMode = false
    mkvProxyUrl = nil
    mkvDurationSec = 0
    mkvCurrentPositionSec = 0
    mkvTargetSeekSec = nil
    mkvVideoTrackNum = -1
    mkvAudioTrackNum = -1
    mkvSelectedAudioTrackNum = -1
    mkvAudioTrackPriority = 0
    mkvAudioIsTrueHdCoreExtract = false
    mkvVideoWidth = 3840
    mkvVideoHeight = 2160
    mkvVideoFrameDurationMs = 42
    mkvNextMonotonicDtsMs = -1
    mkvMaxObservedPtsMs = 0
    mkvNeedsKeyframeAfterFlush = false
    mkvRawCodecPrivate.removeAll()
    mkvCuePoints.removeAll()
    mkvAudioTracks.removeAll()
    mkvVideoContentCompPrefix.removeAll()
    mkvAudioContentCompPrefix.removeAll()
    buffer.removeAll(keepingCapacity: false)
    cursor = 0
    headerSkipped = false
    videoFormatDesc = nil
    audioFormatDesc = nil
    cachedH264Sps = nil
    cachedH264Pps = nil
    cachedHevcParamSets.removeAll()
    lastVideoRawDtsMs = -1
    normVideoDtsMs = 0
    lastAudioRawDtsMs = -1
    normAudioDtsMs = 0
    nextAudioSamplePts = -1
    renderedVideoFrameCount = 0
    reconnectAttempts = 0
    hasStartedSynchronizer = false
    hasRenderedFirstVideoFrame = false
    lock.unlock()

    t?.cancel()
    s?.invalidateAndCancel()
    mt?.cancel()
    synchronizer.rate = 0.0
    displayLayer.flushAndRemoveImage()
    audioRenderer.flush()
  }

  private func launchCandidate(url: URL, headers: [String: String], useProxy: Bool, preserveTimeline: Bool = false) {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = useProxy ? 6.5 : 3.8
    cfg.timeoutIntervalForResource = 7200
    cfg.httpShouldSetCookies = true
    if useProxy, let proxyDict = TvLocalProxyTunnelServer.shared.proxyConnectionDictionary(allowFallbackNode: true) {
      cfg.connectionProxyDictionary = proxyDict
    } else {
      cfg.connectionProxyDictionary = [:]
    }

    let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in headers where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if req.value(forHTTPHeaderField: "User-Agent") == nil {
      req.setValue("okHttp/Mod-1.5.0.0", forHTTPHeaderField: "User-Agent")
    }
    let t = sess.dataTask(with: req)

    lock.lock()
    guard !isStopped else {
      lock.unlock()
      sess.invalidateAndCancel()
      return
    }
    let oldTask = self.task
    let oldSess = self.session
    self.buffer.removeAll(keepingCapacity: true)
    self.cursor = 0
    self.headerSkipped = false
    self.lastVideoRawDtsMs = -1
    self.lastAudioRawDtsMs = -1
    self.renderedVideoFrameCount = 0
    if !preserveTimeline {
      self.videoFormatDesc = nil
      self.audioFormatDesc = nil
      self.cachedH264Sps = nil
      self.cachedH264Pps = nil
      self.cachedHevcParamSets.removeAll()
      self.normVideoDtsMs = 0
      self.normAudioDtsMs = 0
      self.nextAudioSamplePts = -1
      self.hasStartedSynchronizer = false
    }
    self.task = t
    self.session = sess
    lock.unlock()

    oldTask?.cancel()
    oldSess?.invalidateAndCancel()
    if !preserveTimeline {
      displayLayer.flush()
      audioRenderer.flush()
    }
    t.resume()
  }

  private func advanceCandidateLocked(preserveTimeline: Bool = false) {
    guard !isStopped else { return }
    candidateIndex += 1
    guard candidateIndex < candidates.count else {
      if preserveTimeline, reconnectAttempts < 6, let gw = initialGatewayCandidate {
        reconnectAttempts += 1
        let useProxy = (reconnectAttempts % 2 == 0) && TvLocalProxyTunnelServer.shared.hasAvailableTunnelNode
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) { [weak self] in
          self?.launchCandidate(url: gw.url, headers: gw.headers, useProxy: useProxy, preserveTimeline: true)
        }
        return
      }
      let cb = onAllCandidatesFailed
      DispatchQueue.main.async {
        cb?()
      }
      return
    }
    let next = candidates[candidateIndex]
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.06) { [weak self] in
      self?.launchCandidate(url: next.url, headers: next.headers, useProxy: next.useProxy, preserveTimeline: preserveTimeline)
    }
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    var req = request
    lock.lock()
    let curIdx = min(max(0, candidateIndex), max(0, candidates.count - 1))
    let hdrs = candidates.isEmpty ? [:] : candidates[curIdx].headers
    let wasUsingProxy = candidates.isEmpty ? false : candidates[curIdx].useProxy
    lock.unlock()
    for (k, v) in hdrs where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if wasUsingProxy,
       let target = req.url,
       let host = target.host?.lowercased() {
      let rLower = target.absoluteString.lowercased()
      if host.contains("douyucdn") || host.contains("huya.com") || host.contains("yy.com") || rLower.contains(".flv") {
        // Redirected from gateway (mursor.ottiptv.cc) via proxy to a domestic CDN .flv stream:
        // try direct connection to the domestic CDN first, and keep proxy connection to the CDN as the very next fallback!
        completionHandler(nil)
        var followHeaders = hdrs
        if let cookie = response.value(forHTTPHeaderField: "Set-Cookie"), !cookie.isEmpty, followHeaders["Cookie"] == nil {
          followHeaders["Cookie"] = cookie
        }
        lock.lock()
        let insertIdx = min(candidates.count, candidateIndex + 1)
        candidates.insert((target, followHeaders, true), at: insertIdx)
        candidates.insert((target, followHeaders, false), at: insertIdx)
        advanceCandidateLocked()
        lock.unlock()
        return
      }
    }
    completionHandler(req)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
      completionHandler(.cancel)
      lock.lock()
      if dataTask === self.task {
        advanceCandidateLocked()
      }
      lock.unlock()
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    guard !isStopped, task === self.task else {
      lock.unlock()
      return
    }
    // A live HTTP-FLV stream is continuous and should never complete while playing.
    // If it ends early (error != nil or unexpected EOF after a short GOP burst), advance or seamless-reconnect!
    let hadFirstFrame = hasRenderedFirstVideoFrame
    advanceCandidateLocked(preserveTimeline: hadFirstFrame)
    lock.unlock()
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
    lock.lock()
    defer { lock.unlock() }
    guard !isStopped, dataTask === self.task else { return }
    buffer.append(data)

    if !headerSkipped {
      if buffer.count - cursor >= 13 {
        guard buffer[cursor] == 0x46, buffer[cursor + 1] == 0x4C, buffer[cursor + 2] == 0x56 else {
          dataTask.cancel()
          advanceCandidateLocked()
          return
        }
        let h0 = Int(buffer[cursor + 5]) << 24
        let h1 = Int(buffer[cursor + 6]) << 16
        let h2 = Int(buffer[cursor + 7]) << 8
        let h3 = Int(buffer[cursor + 8])
        let headerOffset = h0 | h1 | h2 | h3
        if headerOffset < 9 || headerOffset > 1024 {
          dataTask.cancel()
          advanceCandidateLocked()
          return
        }
        if buffer.count - cursor >= headerOffset + 4 {
          cursor += headerOffset + 4
          headerSkipped = true
        }
      }
      if !headerSkipped { return }
    }

    while buffer.count - cursor >= 11 {
      let tagType = buffer[cursor]
      let dataSize = (Int(buffer[cursor + 1]) << 16) | (Int(buffer[cursor + 2]) << 8) | Int(buffer[cursor + 3])
      let totalNeeded = 11 + dataSize + 4
      if buffer.count - cursor < totalNeeded { break }
      let dtsLow = (Int(buffer[cursor + 4]) << 16) | (Int(buffer[cursor + 5]) << 8) | Int(buffer[cursor + 6])
      let dtsExt = Int(buffer[cursor + 7]) << 24
      let dtsMs = Int64(dtsLow | dtsExt)
      let body = buffer.subdata(in: (cursor + 11)..<(cursor + 11 + dataSize))
      cursor += totalNeeded
      decodeFlvTagLocked(tagType: tagType, dtsMs: dtsMs, body: body)
    }

    if cursor > 262144 {
      buffer.removeSubrange(0..<cursor)
      cursor = 0
    }
  }

  private static func splitAnnexBNalus(_ data: Data) -> [Data] {
    var nalus: [Data] = []
    let bytes = [UInt8](data)
    let count = bytes.count
    var start = -1
    var i = 0
    while i < count {
      var scLen = 0
      if i + 3 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
        scLen = 4
      } else if i + 2 < count && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
        scLen = 3
      }
      if scLen > 0 {
        if start >= 0 && i > start {
          nalus.append(Data(bytes[start..<i]))
        }
        start = i + scLen
        i += scLen
      } else {
        i += 1
      }
    }
    if start >= 0 && start < count {
      nalus.append(Data(bytes[start..<count]))
    }
    return nalus
  }

  private static func convertAnnexBToLengthPrefixed(_ data: Data) -> Data {
    packLengthPrefixedNalus(splitAnnexBNalus(data))
  }

  private static func packLengthPrefixedNalus(_ nalus: [Data]) -> Data {
    var out = Data()
    for n in nalus where !n.isEmpty {
      let l = n.count
      out.append(UInt8((l >> 24) & 0xFF))
      out.append(UInt8((l >> 16) & 0xFF))
      out.append(UInt8((l >> 8) & 0xFF))
      out.append(UInt8(l & 0xFF))
      out.append(n)
    }
    return out
  }

  private static func splitAvccNalus(_ data: Data, nalLengthSize: Int) -> [Data] {
    var nalus: [Data] = []
    var pos = 0
    while pos + nalLengthSize <= data.count {
      var len = 0
      for i in 0..<nalLengthSize {
        len = (len << 8) | Int(data[pos + i])
      }
      pos += nalLengthSize
      guard len > 0, pos + len <= data.count else { break }
      nalus.append(data.subdata(in: pos..<(pos + len)))
      pos += len
    }
    return nalus
  }

  private static func createH264FormatDesc(sps: Data, pps: Data, nalLengthSize: Int) -> CMVideoFormatDescription? {
    var fmt: CMFormatDescription? = nil
    sps.withUnsafeBytes { spsRaw in
      pps.withUnsafeBytes { ppsRaw in
        guard let p0 = spsRaw.bindMemory(to: UInt8.self).baseAddress,
              let p1 = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return }
        let ptrs: [UnsafePointer<UInt8>] = [p0, p1]
        let sizes: [Int] = [sps.count, pps.count]
        _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: kCFAllocatorDefault,
          parameterSetCount: 2,
          parameterSetPointers: ptrs,
          parameterSetSizes: sizes,
          nalUnitHeaderLength: Int32(nalLengthSize),
          formatDescriptionOut: &fmt
        )
      }
    }
    return fmt
  }

  private static func createHevcFormatDesc(paramSets: [Data], nalLengthSize: Int) -> CMVideoFormatDescription? {
    guard paramSets.count >= 3 else { return nil }
    var fmt: CMFormatDescription? = nil
    paramSets[0].withUnsafeBytes { r0 in
      paramSets[1].withUnsafeBytes { r1 in
        paramSets[2].withUnsafeBytes { r2 in
          guard let p0 = r0.bindMemory(to: UInt8.self).baseAddress,
                let p1 = r1.bindMemory(to: UInt8.self).baseAddress,
                let p2 = r2.bindMemory(to: UInt8.self).baseAddress else { return }
          let ptrs: [UnsafePointer<UInt8>] = [p0, p1, p2]
          let sizes: [Int] = [paramSets[0].count, paramSets[1].count, paramSets[2].count]
          _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: 3,
            parameterSetPointers: ptrs,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: Int32(nalLengthSize),
            extensions: nil,
            formatDescriptionOut: &fmt
          )
        }
      }
    }
    return fmt
  }

  private func decodeFlvTagLocked(tagType: UInt8, dtsMs: Int64, body: Data) {
    guard body.count >= 2 else { return }

    if tagType == 9, body.count >= 5 {
      let frameType = (body[0] >> 4) & 0x0F
      let codecId = body[0] & 0x0F
      guard codecId == 7 || codecId == 12 else { return } // 7 = H.264 (AVC), 12 = H.265 (HEVC)
      self.videoCodecId = codecId
      let pktType = body[1]
      var cts = (Int(body[2]) << 16) | (Int(body[3]) << 8) | Int(body[4])
      if (cts & 0x800000) != 0 { cts -= 0x1000000 }

      if pktType == 0 {
        if codecId == 7, body.count >= 11 {
          nalLengthSize = Int(body[9] & 0x03) + 1
          var pos = 10
          let numSps = Int(body[pos] & 0x1F)
          pos += 1
          var spsList: [Data] = []
          var ppsList: [Data] = []
          for _ in 0..<numSps {
            guard pos + 2 <= body.count else { break }
            let len = (Int(body[pos]) << 8) | Int(body[pos + 1])
            pos += 2
            guard pos + len <= body.count else { break }
            spsList.append(body.subdata(in: pos..<(pos + len)))
            pos += len
          }
          if pos < body.count {
            let numPps = Int(body[pos])
            pos += 1
            for _ in 0..<numPps {
              guard pos + 2 <= body.count else { break }
              let len = (Int(body[pos]) << 8) | Int(body[pos + 1])
              pos += 2
              guard pos + len <= body.count else { break }
              ppsList.append(body.subdata(in: pos..<(pos + len)))
              pos += len
            }
          }
          if let sps = spsList.first, let pps = ppsList.first {
            self.cachedH264Sps = sps
            self.cachedH264Pps = pps
            if let validFmt = Self.createH264FormatDesc(sps: sps, pps: pps, nalLengthSize: nalLengthSize) {
              self.videoFormatDesc = validFmt
            }
          }
        } else if codecId == 12, body.count > 5 {
          let payload = body.subdata(in: 5..<body.count)
          var paramSets: [Data] = []
          if payload.count >= 4 && ((payload[0] == 0 && payload[1] == 0 && payload[2] == 0 && payload[3] == 1) || (payload[0] == 0 && payload[1] == 0 && payload[2] == 1)) {
            nalLengthSize = 4
            for n in Self.splitAnnexBNalus(payload) where !n.isEmpty {
              let nType = (n[0] >> 1) & 0x3F
              if nType == 32 || nType == 33 || nType == 34 {
                paramSets.append(n)
              }
            }
          } else if payload.count >= 23 {
            nalLengthSize = Int(payload[21] & 0x03) + 1
            let numArrays = Int(payload[22])
            var pos = 23
            for _ in 0..<numArrays {
              guard pos + 3 <= payload.count else { break }
              let numNalus = (Int(payload[pos + 1]) << 8) | Int(payload[pos + 2])
              pos += 3
              for _ in 0..<numNalus {
                guard pos + 2 <= payload.count else { break }
                let len = (Int(payload[pos]) << 8) | Int(payload[pos + 1])
                pos += 2
                guard pos + len <= payload.count else { break }
                paramSets.append(payload.subdata(in: pos..<(pos + len)))
                pos += len
              }
            }
          }
          if paramSets.count >= 3 {
            self.cachedHevcParamSets = Array(paramSets.prefix(3))
            if let validFmt = Self.createHevcFormatDesc(paramSets: self.cachedHevcParamSets, nalLengthSize: nalLengthSize) {
              self.videoFormatDesc = validFmt
            }
          }
        }
      } else if pktType == 1, body.count > 5 {
        let isKeyframe = (frameType == 1)
        var rawPayload = body.subdata(in: 5..<body.count)
        let isAnnexB = rawPayload.count >= 4 && ((rawPayload[0] == 0 && rawPayload[1] == 0 && rawPayload[2] == 0 && rawPayload[3] == 1) || (rawPayload[0] == 0 && rawPayload[1] == 0 && rawPayload[2] == 1))
        if isAnnexB || videoFormatDesc == nil || isKeyframe {
          let nalus = isAnnexB ? Self.splitAnnexBNalus(rawPayload) : Self.splitAvccNalus(rawPayload, nalLengthSize: nalLengthSize)
          if codecId == 7 {
            var updated = false
            for n in nalus where !n.isEmpty {
              let nType = n[0] & 0x1F
              if nType == 7 {
                cachedH264Sps = n
                updated = true
              } else if nType == 8 {
                cachedH264Pps = n
                updated = true
              }
            }
            if (updated || videoFormatDesc == nil), let sps = cachedH264Sps, let pps = cachedH264Pps {
              if let validFmt = Self.createH264FormatDesc(sps: sps, pps: pps, nalLengthSize: isAnnexB ? 4 : nalLengthSize) {
                self.videoFormatDesc = validFmt
              }
            }
          } else if codecId == 12 {
            var vps: Data? = cachedHevcParamSets.count >= 1 ? cachedHevcParamSets[0] : nil
            var sps: Data? = cachedHevcParamSets.count >= 2 ? cachedHevcParamSets[1] : nil
            var pps: Data? = cachedHevcParamSets.count >= 3 ? cachedHevcParamSets[2] : nil
            var updated = false
            for n in nalus where !n.isEmpty {
              let nType = (n[0] >> 1) & 0x3F
              if nType == 32 { vps = n; updated = true }
              else if nType == 33 { sps = n; updated = true }
              else if nType == 34 { pps = n; updated = true }
            }
            if (updated || videoFormatDesc == nil), let v = vps, let s = sps, let p = pps {
              cachedHevcParamSets = [v, s, p]
              if let validFmt = Self.createHevcFormatDesc(paramSets: cachedHevcParamSets, nalLengthSize: isAnnexB ? 4 : nalLengthSize) {
                self.videoFormatDesc = validFmt
              }
            }
          }
          if isAnnexB {
            rawPayload = Self.packLengthPrefixedNalus(nalus)
          }
        }
        guard let fmt = videoFormatDesc else { return }

        if lastVideoRawDtsMs < 0 {
          guard isKeyframe else { return }
          lastVideoRawDtsMs = dtsMs
          if hasStartedSynchronizer && normVideoDtsMs > 0 {
            normVideoDtsMs += 40
          } else {
            normVideoDtsMs = 0
          }
        } else {
          var delta = dtsMs - lastVideoRawDtsMs
          if delta <= 0 || delta > 1200 {
            delta = 40
          }
          lastVideoRawDtsMs = dtsMs
          normVideoDtsMs += delta
        }
        let clampedCts = Int64(max(-500, min(1500, cts)))
        let ptsMs = max(0, normVideoDtsMs + clampedCts)

        let framePayload = rawPayload
        let len = framePayload.count
        guard len > 4 else { return }

        var blockBuf: CMBlockBuffer? = nil
        guard CMBlockBufferCreateWithMemoryBlock(
          allocator: kCFAllocatorDefault,
          memoryBlock: nil,
          blockLength: len,
          blockAllocator: kCFAllocatorDefault,
          customBlockSource: nil,
          offsetToData: 0,
          dataLength: len,
          flags: 0,
          blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let bb = blockBuf else { return }

        framePayload.withUnsafeBytes { rawPtr in
          if let base = rawPtr.baseAddress {
            _ = CMBlockBufferReplaceDataBytes(
              with: base,
              blockBuffer: bb,
              offsetIntoDestination: 0,
              dataLength: len
            )
          }
        }

        var timing = CMSampleTimingInfo(
          duration: CMTime(value: 40, timescale: 1000),
          presentationTimeStamp: CMTime(value: ptsMs, timescale: 1000),
          decodeTimeStamp: CMTime(value: normVideoDtsMs, timescale: 1000)
        )
        var sampleBuf: CMSampleBuffer? = nil
        guard CMSampleBufferCreateReady(
          allocator: kCFAllocatorDefault,
          dataBuffer: bb,
          formatDescription: fmt,
          sampleCount: 1,
          sampleTimingEntryCount: 1,
          sampleTimingArray: &timing,
          sampleSizeEntryCount: 1,
          sampleSizeArray: [len],
          sampleBufferOut: &sampleBuf
        ) == noErr, let sb = sampleBuf else { return }

        if displayLayer.status == .failed {
          displayLayer.flush()
        }
        displayLayer.enqueue(sb)
        renderedVideoFrameCount += 1
        lastFrameReceivedAt = Date()

        if !hasStartedSynchronizer {
          hasStartedSynchronizer = true
          if !isPaused {
            synchronizer.setRate(1.0, time: CMTime(value: 0, timescale: 1000))
          }
        }
        if !hasRenderedFirstVideoFrame {
          hasRenderedFirstVideoFrame = true
          let cb = onFirstFrameRendered
          DispatchQueue.main.async {
            cb?()
          }
        }
      }
    } else if tagType == 8, body.count >= 2 {
      let soundFmt = (body[0] >> 4) & 0x0F
      guard soundFmt == 10 else { return } // AAC
      let pktType = body[1]
      if pktType == 0, body.count >= 4 {
        let asc = body.subdata(in: 2..<body.count)
        let b0 = asc[0], b1 = asc[1]
        let freqIdx = Int(((b0 & 0x07) << 1) | ((b1 >> 7) & 0x01))
        var chanCfg = Int((b1 >> 3) & 0x0F)
        if chanCfg <= 0 || chanCfg > 8 { chanCfg = 2 }
        let sampleRates: [Float64] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let sr = (freqIdx < sampleRates.count) ? sampleRates[freqIdx] : 44100.0
        self.audioSampleRate = Int32(sr)
        var asbd = AudioStreamBasicDescription(
          mSampleRate: sr,
          mFormatID: kAudioFormatMPEG4AAC,
          mFormatFlags: 0,
          mBytesPerPacket: 0,
          mFramesPerPacket: 1024,
          mBytesPerFrame: 0,
          mChannelsPerFrame: UInt32(chanCfg),
          mBitsPerChannel: 0,
          mReserved: 0
        )
        var fmt: CMAudioFormatDescription? = nil
        asc.withUnsafeBytes { rawPtr in
          if let base = rawPtr.baseAddress {
            _ = CMAudioFormatDescriptionCreate(
              allocator: kCFAllocatorDefault,
              asbd: &asbd,
              layoutSize: 0,
              layout: nil,
              magicCookieSize: asc.count,
              magicCookie: base,
              extensions: nil,
              formatDescriptionOut: &fmt
            )
          }
        }
        if let validFmt = fmt {
          self.audioFormatDesc = validFmt
        }
      } else if pktType == 1, body.count > 2, let fmt = audioFormatDesc, lastVideoRawDtsMs >= 0 {
        let sr = max(8000, Int64(audioSampleRate))
        if lastAudioRawDtsMs < 0 {
          lastAudioRawDtsMs = dtsMs
          normAudioDtsMs = normVideoDtsMs
          if nextAudioSamplePts < 0 {
            nextAudioSamplePts = (max(0, normVideoDtsMs) * sr) / 1000
          }
        } else {
          var aDelta = dtsMs - lastAudioRawDtsMs
          if aDelta <= 0 || aDelta > 800 {
            aDelta = 21
          }
          lastAudioRawDtsMs = dtsMs
          normAudioDtsMs += aDelta
          let currentAudioMs = (nextAudioSamplePts * 1000) / sr
          if abs(currentAudioMs - normVideoDtsMs) > 1200 {
            normAudioDtsMs = normVideoDtsMs
            nextAudioSamplePts = (max(0, normVideoDtsMs) * sr) / 1000
          }
        }
        let samplePts = max(0, nextAudioSamplePts)
        nextAudioSamplePts = samplePts + 1024
        let rawAac = body.subdata(in: 2..<body.count)
        let len = rawAac.count
        guard len > 0 else { return }

        var blockBuf: CMBlockBuffer? = nil
        guard CMBlockBufferCreateWithMemoryBlock(
          allocator: kCFAllocatorDefault,
          memoryBlock: nil,
          blockLength: len,
          blockAllocator: kCFAllocatorDefault,
          customBlockSource: nil,
          offsetToData: 0,
          dataLength: len,
          flags: 0,
          blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let bb = blockBuf else { return }

        rawAac.withUnsafeBytes { rawPtr in
          if let base = rawPtr.baseAddress {
            _ = CMBlockBufferReplaceDataBytes(
              with: base,
              blockBuffer: bb,
              offsetIntoDestination: 0,
              dataLength: len
            )
          }
        }

        var pktDesc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(len))
        var sampleBuf: CMSampleBuffer? = nil
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
          allocator: kCFAllocatorDefault,
          dataBuffer: bb,
          formatDescription: fmt,
          sampleCount: 1,
          presentationTimeStamp: CMTime(value: samplePts, timescale: audioSampleRate),
          packetDescriptions: &pktDesc,
          sampleBufferOut: &sampleBuf
        ) == noErr, let sb = sampleBuf else { return }

        audioRenderer.enqueue(sb)
      }
    }
  }

  // MARK: - 30 GB – 100 GB+ Matroska (.mkv / .webm) Direct Hardware Streaming Engine (VidHub/KSPlayer-Grade 64-Bit Virtual File Demuxer -> VideoToolbox / AudioToolbox)

  func startMatroska(proxyUrlStr: String, resumeAtSeconds: Double = 0, rate: Float = 1.0) {
    Self.stopAllOtherEngines(except: self)
    stop()
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
    try? AVAudioSession.sharedInstance().setActive(true)
    audioRenderer.volume = 1.0
    audioRenderer.isMuted = false
    guard let proxyUrl = URL(string: proxyUrlStr) else {
      onAllCandidatesFailed?()
      return
    }
    lock.lock()
    self.isStopped = false
    self.isPaused = false
    self.isMkvMode = true
    self.mkvProxyUrl = proxyUrl
    self.mkvPlaybackRate = max(0.5, min(2.0, rate))
    self.mkvCurrentPositionSec = max(0, resumeAtSeconds)
    self.mkvTargetSeekSec = resumeAtSeconds > 1.0 ? resumeAtSeconds : nil
    self.hasStartedSynchronizer = false
    self.hasRenderedFirstVideoFrame = false
    self.lastFrameReceivedAt = Date()
    let readerId = UUID()
    self.mkvReaderId = readerId
    let streamTask = Task.detached(priority: .userInitiated) { [weak self] () -> Void in
      await self?.runMatroskaStreamLoop(proxyUrl: proxyUrl, reader: readerId)
    }
    self.mkvTask = streamTask
    lock.unlock()
  }

  private static func readEbmlId(_ bytes: [UInt8], at pos: inout Int, end: Int) -> UInt32? {
    guard pos < end else { return nil }
    let b0 = bytes[pos]
    guard b0 != 0 else { return nil }
    var len = 1
    var mask: UInt8 = 0x80
    while (b0 & mask) == 0 && len < 4 {
      mask >>= 1
      len += 1
    }
    guard pos + len <= end else { return nil }
    var val: UInt32 = 0
    for i in 0..<len {
      val = (val << 8) | UInt32(bytes[pos + i])
    }
    pos += len
    return val
  }

  private static func readEbmlSize(_ bytes: [UInt8], at pos: inout Int, end: Int) -> Int64? {
    guard pos < end else { return nil }
    let b0 = bytes[pos]
    guard b0 != 0 else { return nil }
    var len = 1
    var mask: UInt8 = 0x80
    while (b0 & mask) == 0 && len < 8 {
      mask >>= 1
      len += 1
    }
    guard pos + len <= end else { return nil }
    var val = Int64(b0 & ~mask)
    var allOnes = (b0 & ~mask) == (mask - 1)
    for i in 1..<len {
      let bi = bytes[pos + i]
      if bi != 0xFF { allOnes = false }
      val = (val << 8) | Int64(bi)
    }
    pos += len
    return allOnes ? -1 : val
  }

  private static func readEbmlSignedVint(_ bytes: [UInt8], at pos: inout Int, end: Int) -> Int64? {
    guard pos < end else { return nil }
    let b0 = bytes[pos]
    guard b0 != 0 else { return nil }
    var len = 1
    var mask: UInt8 = 0x80
    while (b0 & mask) == 0 && len < 8 {
      mask >>= 1
      len += 1
    }
    guard pos + len <= end else { return nil }
    var raw = Int64(b0 & ~mask)
    for i in 1..<len {
      raw = (raw << 8) | Int64(bytes[pos + i])
    }
    pos += len
    let bias: Int64 = (1 << (7 * len - 1)) - 1
    return raw - bias
  }

  private static func readEbmlUInt(_ bytes: [UInt8], from start: Int, length: Int) -> UInt64 {
    guard length > 0 else { return 0 }
    var v: UInt64 = 0
    let count = min(8, length)
    for i in 0..<count {
      v = (v << 8) | UInt64(bytes[start + i])
    }
    return v
  }

  private static func readEbmlFloat(_ bytes: [UInt8], from start: Int, length: Int) -> Double {
    if length == 4 {
      let u = UInt32(truncatingIfNeeded: readEbmlUInt(bytes, from: start, length: 4))
      return Double(Float(bitPattern: u))
    } else if length == 8 {
      let u = readEbmlUInt(bytes, from: start, length: 8)
      return Double(bitPattern: u)
    }
    return 0
  }

  private func parseMatroskaInfoElement(_ data: Data) {
    let bytes = [UInt8](data)
    let end = bytes.count
    var ipos = 0
    var scaleNs: Int64 = 1_000_000
    var rawDur: Double = 0
    while ipos < end {
      guard let iid = Self.readEbmlId(bytes, at: &ipos, end: end),
            let isize = Self.readEbmlSize(bytes, at: &ipos, end: end),
            isize >= 0, ipos + Int(isize) <= end else { break }
      let len = Int(isize)
      if iid == 0x2AD7B1 {
        scaleNs = max(1, Int64(Self.readEbmlUInt(bytes, from: ipos, length: len)))
      } else if iid == 0x4489 {
        rawDur = Self.readEbmlFloat(bytes, from: ipos, length: len)
      }
      ipos += len
    }
    lock.lock()
    mkvTimestampScaleNs = scaleNs
    if rawDur > 0 {
      mkvDurationSec = (rawDur * Double(scaleNs)) / 1_000_000_000.0
    }
    lock.unlock()
  }

  private func parseMatroskaTracksElement(_ data: Data) {
    let bytes = [UInt8](data)
    let end = bytes.count
    var tpos = 0
    while tpos < end {
      guard let tid = Self.readEbmlId(bytes, at: &tpos, end: end),
            let tsize = Self.readEbmlSize(bytes, at: &tpos, end: end),
            tsize >= 0, tpos + Int(tsize) <= end else { break }
      let entryEnd = tpos + Int(tsize)
      if tid == 0xAE { // TrackEntry
        parseMatroskaTrackEntry(bytes, from: tpos, to: entryEnd)
      }
      tpos = entryEnd
    }

    // Post-process Matroska audio tracks:
    // In Blu-ray Remux `.mkv` files, MakeMKV/mkvmerge places pure lossless `A_TRUEHD` (`0xF8726FBA` MLP) in one track
    // and separates its 640 kbps `A_AC3` / `A_EAC3` compatibility core into a companion track (so `A_TRUEHD` blocks have 0 embedded `0x0B77` frames).
    // Automatically bind any `A_TRUEHD` or `A_DTS` track to its matching-language hardware-decodable companion core track (`demuxTrackNum`)
    // so selecting TrueHD / DTS-HD in the audio track list always outputs real surround sound on Apple TV!
    lock.lock()
    let nativeTracks = mkvAudioTracks.filter { $0.isHardwareSupported }
    if !nativeTracks.isEmpty {
      func normLang(_ l: String) -> String {
        let lower = l.lowercased()
        if lower.isEmpty || lower == "und" || lower.hasPrefix("en") { return "en" }
        if lower.hasPrefix("cmn") { return "cmn" }
        if lower.hasPrefix("yue") { return "yue" }
        if lower.hasPrefix("chi") || lower.hasPrefix("zho") || lower.hasPrefix("zh") { return "zh" }
        return String(lower.prefix(3))
      }
      for idx in mkvAudioTracks.indices where !mkvAudioTracks[idx].isHardwareSupported {
        var trk = mkvAudioTracks[idx]
        let targetLang = normLang(trk.language)
        let sameLangCore = nativeTracks
          .filter { normLang($0.language) == targetLang && $0.isCommentary == trk.isCommentary }
          .max(by: { a, b in
            if a.channels != b.channels { return a.channels < b.channels }
            return a.priority < b.priority
          })
        let bestCore = sameLangCore
          ?? nativeTracks.filter { !$0.isCommentary }.max(by: { $0.priority < $1.priority })
          ?? nativeTracks.max(by: { $0.priority < $1.priority })
        if let core = bestCore {
          trk.demuxTrackNum = core.trackNum
          trk.demuxCodecId = core.codecId
          trk.demuxChannels = core.channels
          trk.demuxSampleRate = core.sampleRate
          trk.demuxBitDepth = core.bitDepth
          trk.demuxCodecPrivate = core.codecPrivate
          trk.demuxCompPrefix = core.compPrefix
          trk.isTrueHdCore = false
          trk.isHardwareSupported = true
          let coreChText = core.channels >= 6 ? "5.1" : "\(core.channels)ch"
          if !trk.displayTitle.contains("兼容核") && !trk.displayTitle.contains("杜比核") {
            trk.displayTitle = "\(trk.displayTitle) (杜比\(coreChText)核)"
          }
          mkvAudioTracks[idx] = trk
        }
      }
    }
    if let bestInitial = mkvAudioTracks.filter({ $0.isHardwareSupported }).max(by: { $0.priority < $1.priority }) ?? mkvAudioTracks.first {
      applyMkvAudioCandidateLocked(bestInitial)
    }
    lock.unlock()
  }

  private func parseMatroskaSeekHeadElement(_ data: Data, segmentDataStart: Int64) -> (infoOffset: Int64, tracksOffset: Int64, cuesOffset: Int64) {
    let bytes = [UInt8](data)
    let end = bytes.count
    var pos = 0
    var infoOff: Int64 = -1
    var tracksOff: Int64 = -1
    var cuesOff: Int64 = -1
    while pos < end {
      guard let eid = Self.readEbmlId(bytes, at: &pos, end: end),
            let esize = Self.readEbmlSize(bytes, at: &pos, end: end),
            esize >= 0, pos + Int(esize) <= end else { break }
      let entryEnd = pos + Int(esize)
      if eid == 0x4DBB { // Seek
        var spos = pos
        var seekId: UInt32 = 0
        var seekPos: Int64 = -1
        while spos < entryEnd {
          guard let sid = Self.readEbmlId(bytes, at: &spos, end: entryEnd),
                let ssize = Self.readEbmlSize(bytes, at: &spos, end: entryEnd),
                ssize >= 0, spos + Int(ssize) <= entryEnd else { break }
          let slen = Int(ssize)
          if sid == 0x53AB { // SeekID
            seekId = UInt32(truncatingIfNeeded: Self.readEbmlUInt(bytes, from: spos, length: slen))
          } else if sid == 0x53AC { // SeekPosition
            seekPos = Int64(Self.readEbmlUInt(bytes, from: spos, length: slen))
          }
          spos += slen
        }
        if seekPos >= 0 {
          let absOff = segmentDataStart + seekPos
          if seekId == 0x1549A966 { infoOff = absOff }
          else if seekId == 0x1654AE6B { tracksOff = absOff }
          else if seekId == 0x1C53BB6B { cuesOff = absOff }
        }
      }
      pos = entryEnd
    }
    return (infoOff, tracksOff, cuesOff)
  }

  private func parseMatroskaCuesElement(_ data: Data, segmentDataStart: Int64) {
    let bytes = [UInt8](data)
    let end = bytes.count
    var pos = 0
    lock.lock()
    let scaleNs = mkvTimestampScaleNs
    lock.unlock()
    var points: [(timeSec: Double, clusterFileOffset: Int64)] = []
    points.reserveCapacity(512)

    while pos < end {
      guard let eid = Self.readEbmlId(bytes, at: &pos, end: end),
            let esize = Self.readEbmlSize(bytes, at: &pos, end: end),
            esize >= 0, pos + Int(esize) <= end else { break }
      let pointEnd = pos + Int(esize)
      if eid == 0xBB { // CuePoint
        var cpos = pos
        var cueTimeTicks: Int64 = -1
        var clusterRelPos: Int64 = -1
        while cpos < pointEnd {
          guard let cid = Self.readEbmlId(bytes, at: &cpos, end: pointEnd),
                let csize = Self.readEbmlSize(bytes, at: &cpos, end: pointEnd),
                csize >= 0, cpos + Int(csize) <= pointEnd else { break }
          let clen = Int(csize)
          if cid == 0xB3 { // CueTime
            cueTimeTicks = Int64(Self.readEbmlUInt(bytes, from: cpos, length: clen))
          } else if cid == 0xB7 { // CueTrackPositions
            var tpos = cpos
            let tend = cpos + clen
            while tpos < tend {
              guard let tid = Self.readEbmlId(bytes, at: &tpos, end: tend),
                    let tsize = Self.readEbmlSize(bytes, at: &tpos, end: tend),
                    tsize >= 0, tpos + Int(tsize) <= tend else { break }
              let tlen = Int(tsize)
              if tid == 0xF1 && clusterRelPos < 0 { // CueClusterPosition
                clusterRelPos = Int64(Self.readEbmlUInt(bytes, from: tpos, length: tlen))
              }
              tpos += tlen
            }
          }
          cpos += clen
        }
        if cueTimeTicks >= 0 && clusterRelPos >= 0 {
          let sec = (Double(cueTimeTicks) * Double(scaleNs)) / 1_000_000_000.0
          points.append((sec, segmentDataStart + clusterRelPos))
        }
      }
      pos = pointEnd
    }
    if !points.isEmpty {
      points.sort { $0.timeSec < $1.timeSec }
      lock.lock()
      mkvCuePoints = points
      if mkvDurationSec <= 0, let lastSec = points.last?.timeSec, lastSec > 0 {
        mkvDurationSec = lastSec
      }
      lock.unlock()
    }
  }

  private func parseMatroskaTrackEntry(_ bytes: [UInt8], from start: Int, to end: Int) {
    var pos = start
    var trackNum = -1
    var trackType = 0
    var codecId = ""
    var rawTrackName = ""
    var trackName = ""
    var trackLang = ""
    var isDefaultTrack = true
    var isForcedTrack = false
    var codecPrivate = Data()
    var compPrefix = Data()
    var compAlgo = 3
    var sampleRate: Double = 48000
    var channels: UInt32 = 2
    var bitDepth: UInt32 = 16
    var videoWidth: Int32 = 3840
    var videoHeight: Int32 = 2160
    var defaultDurationNs: Int64 = 0

    while pos < end {
      guard let eid = Self.readEbmlId(bytes, at: &pos, end: end),
            let esize = Self.readEbmlSize(bytes, at: &pos, end: end),
            esize >= 0, pos + Int(esize) <= end else { break }
      let len = Int(esize)
      switch eid {
      case 0xD7: // TrackNumber
        trackNum = Int(Self.readEbmlUInt(bytes, from: pos, length: len))
      case 0x83: // TrackType (1 = video, 2 = audio)
        trackType = Int(Self.readEbmlUInt(bytes, from: pos, length: len))
      case 0x88: // FlagDefault
        isDefaultTrack = Self.readEbmlUInt(bytes, from: pos, length: len) != 0
      case 0x55AA: // FlagForced
        isForcedTrack = Self.readEbmlUInt(bytes, from: pos, length: len) != 0
      case 0x536E: // Name
        rawTrackName = (String(bytes: bytes[pos..<(pos + len)], encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        trackName = rawTrackName.lowercased()
      case 0x22B59C, 0x22B59D: // Language / LanguageBCP47
        let l = (String(bytes: bytes[pos..<(pos + len)], encoding: .utf8) ?? "").trimmingCharacters(in: .controlCharacters).lowercased()
        if !l.isEmpty { trackLang = l }
      case 0x23E383: // DefaultDuration (nanoseconds per frame)
        defaultDurationNs = Int64(Self.readEbmlUInt(bytes, from: pos, length: len))
      case 0x86: // CodecID
        codecId = String(bytes: bytes[pos..<(pos + len)], encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) ?? ""
      case 0x63A2: // CodecPrivate
        codecPrivate = Data(bytes[pos..<(pos + len)])
      case 0xE0: // Video
        var vpos = pos
        let vend = pos + len
        while vpos < vend {
          guard let vid = Self.readEbmlId(bytes, at: &vpos, end: vend),
                let vsize = Self.readEbmlSize(bytes, at: &vpos, end: vend),
                vsize >= 0, vpos + Int(vsize) <= vend else { break }
          let vlen = Int(vsize)
          if vid == 0xB0 { // PixelWidth
            let w = Int32(Self.readEbmlUInt(bytes, from: vpos, length: vlen))
            if w > 0 { videoWidth = w }
          } else if vid == 0xBA { // PixelHeight
            let h = Int32(Self.readEbmlUInt(bytes, from: vpos, length: vlen))
            if h > 0 { videoHeight = h }
          }
          vpos += vlen
        }
      case 0xE1: // Audio
        var apos = pos
        let aend = pos + len
        while apos < aend {
          guard let aid = Self.readEbmlId(bytes, at: &apos, end: aend),
                let asize = Self.readEbmlSize(bytes, at: &apos, end: aend),
                asize >= 0, apos + Int(asize) <= aend else { break }
          let alen = Int(asize)
          if aid == 0xB5 {
            let sr = Self.readEbmlFloat(bytes, from: apos, length: alen)
            if sr >= 8000 { sampleRate = sr }
          } else if aid == 0x9F {
            let ch = UInt32(Self.readEbmlUInt(bytes, from: apos, length: alen))
            if ch > 0 { channels = ch }
          } else if aid == 0x6264 {
            let bd = UInt32(Self.readEbmlUInt(bytes, from: apos, length: alen))
            if bd > 0 { bitDepth = bd }
          }
          apos += alen
        }
      case 0x6D80: // ContentEncodings
        var cpos = pos
        let cend = pos + len
        while cpos < cend {
          guard let cid = Self.readEbmlId(bytes, at: &cpos, end: cend),
                let csize = Self.readEbmlSize(bytes, at: &cpos, end: cend),
                csize >= 0, cpos + Int(csize) <= cend else { break }
          let clen = Int(csize)
          if cid == 0x6240 || cid == 0x5034 { // ContentEncoding / ContentCompression (step inside)
            continue
          } else if cid == 0x4254 { // ContentCompAlgo (3 = header stripping)
            compAlgo = Int(Self.readEbmlUInt(bytes, from: cpos, length: clen))
          } else if cid == 0x4255 { // ContentCompSettings (header stripping prefix bytes)
            compPrefix = Data(bytes[cpos..<(cpos + clen)])
          }
          cpos += clen
        }
      default:
        break
      }
      pos += len
    }

    guard trackNum > 0 else { return }
    let validPrefix = (compAlgo == 3) ? compPrefix : Data()
    lock.lock()
    defer { lock.unlock() }

    if trackType == 1 && mkvVideoTrackNum < 0 {
      if codecId.contains("V_MPEG4/ISO/AVC") || codecId.contains("V_MPEGH/ISO/HEVC") {
        mkvVideoTrackNum = trackNum
        mkvVideoWidth = videoWidth
        mkvVideoHeight = videoHeight
        if defaultDurationNs >= 8_000_000 && defaultDurationNs <= 100_000_000 {
          mkvVideoFrameDurationMs = max(16, min(66, defaultDurationNs / 1_000_000))
        }
        mkvVideoContentCompPrefix = validPrefix
        mkvRawCodecPrivate = codecPrivate
        if codecId.contains("V_MPEG4/ISO/AVC") {
          videoCodecId = 7
          configureMkvAvcCodecPrivateLocked(codecPrivate)
        } else {
          videoCodecId = 12
          configureMkvHevcCodecPrivateLocked(codecPrivate)
        }
      }
    } else if trackType == 2 {
      // Rank audio tracks in 50 GB 4K Blu-ray Remux .mkv files so we always pick the best Apple TV hardware-decoded track
      // (preferring primary EAC3/AC3/AAC/FLAC/ALAC/LPCM over commentary or TrueHD/DTS-HD)
      let isCommentary = trackName.contains("commentary") || trackName.contains("评论") || trackName.contains("导评") || trackName.contains("视觉障碍") || trackName.contains(" descriptive")
      let chBadge: String = {
        switch channels {
        case 8: return "7.1"
        case 7: return "6.1"
        case 6: return "5.1"
        case 2: return "2.0"
        case 1: return "1.0"
        default: return "\(channels)ch"
        }
      }()
      var priority = 0
      var isTrueHdCore = false
      var isHwSupported = true
      var shortCodec = "音频"
      if codecId.contains("A_EAC3") {
        priority = 110
        shortCodec = trackName.contains("atmos") ? "DD+ Atmos \(chBadge)" : "DD+ \(chBadge)"
      } else if codecId.contains("A_AC3") {
        priority = 105
        shortCodec = "AC3 \(chBadge)"
      } else if codecId.contains("A_AAC") {
        priority = 98
        shortCodec = "AAC \(chBadge)"
      } else if codecId.contains("A_FLAC") || codecId.contains("A_ALAC") {
        priority = 92
        shortCodec = codecId.contains("ALAC") ? "ALAC \(chBadge)" : "FLAC \(chBadge)"
      } else if codecId.contains("A_PCM/INT/LIT") || codecId.contains("A_PCM/INT/BIG") || codecId.contains("A_PCM/FLOAT/IEEE") {
        priority = 88
        shortCodec = "PCM \(chBadge)"
      } else if codecId.contains("A_MPEG/L3") || codecId.contains("A_MPEG/L2") || codecId.contains("A_OPUS") {
        priority = 82
        shortCodec = codecId.contains("OPUS") ? "Opus \(chBadge)" : "MP3 \(chBadge)"
      } else if codecId.contains("A_TRUEHD") {
        priority = 30
        isTrueHdCore = true
        isHwSupported = false
        shortCodec = trackName.contains("atmos") ? "TrueHD Atmos \(chBadge)" : "TrueHD \(chBadge)"
      } else if codecId.contains("A_DTS") {
        priority = 22
        isTrueHdCore = false
        isHwSupported = false
        shortCodec = (trackName.contains("ma") || codecId.contains("MA")) ? "DTS-HD \(chBadge)" : "DTS \(chBadge)"
      }
      if priority > 0 {
        if isDefaultTrack { priority += 4 }
        if isForcedTrack { priority += 2 }
        if channels >= 6 { priority += 5 }
        if trackLang.hasPrefix("chi") || trackLang.hasPrefix("zho") || trackLang.hasPrefix("cmn") || trackLang.hasPrefix("yue") || trackName.contains("国语") || trackName.contains("国配") || trackName.contains("粤语") {
          priority += 6
        } else if trackLang.hasPrefix("eng") || trackLang.isEmpty || trackLang == "und" {
          priority += 3
        }
        if isCommentary { priority -= 40 }

        let langBadge: String = {
          if trackName.contains("国语") || trackName.contains("国配") || trackLang.hasPrefix("cmn") { return "国语" }
          if trackName.contains("粤语") || trackLang.hasPrefix("yue") { return "粤语" }
          if trackName.contains("台配") || trackName.contains("台湾") { return "台配" }
          if trackLang.hasPrefix("chi") || trackLang.hasPrefix("zho") { return "中文" }
          if trackLang.hasPrefix("eng") { return "英语" }
          if trackLang.hasPrefix("jpn") { return "日语" }
          if trackLang.hasPrefix("kor") { return "韩语" }
          if trackLang.hasPrefix("fre") || trackLang.hasPrefix("fra") { return "法语" }
          if trackLang.hasPrefix("spa") { return "西语" }
          if trackLang.hasPrefix("ger") || trackLang.hasPrefix("deu") { return "德语" }
          if trackLang.hasPrefix("rus") { return "俄语" }
          if trackLang.hasPrefix("ita") { return "意语" }
          if !trackLang.isEmpty && trackLang != "und" { return trackLang.uppercased() }
          return "原音"
        }()
        let disp = "\(langBadge) · \(shortCodec)\(isCommentary ? " (评论)" : "")"
        let srText = String(format: "%.0f kHz", sampleRate >= 8000 ? sampleRate / 1000.0 : 48.0)
        let subParts = [rawTrackName, "\(chBadge)声道", srText, isDefaultTrack ? "默认轨" : ""].filter { !$0.isEmpty }
        let cand = MkvAudioTrackCandidate(
          trackNum: trackNum,
          demuxTrackNum: trackNum,
          codecId: codecId,
          demuxCodecId: codecId,
          displayTitle: disp,
          detailSubtitle: subParts.joined(separator: " · "),
          language: trackLang,
          channels: channels,
          demuxChannels: channels,
          sampleRate: sampleRate,
          demuxSampleRate: sampleRate,
          bitDepth: bitDepth,
          demuxBitDepth: bitDepth,
          codecPrivate: codecPrivate,
          demuxCodecPrivate: codecPrivate,
          compPrefix: validPrefix,
          demuxCompPrefix: validPrefix,
          isTrueHdCore: isTrueHdCore,
          isHardwareSupported: isHwSupported,
          isCommentary: isCommentary,
          priority: priority
        )
        mkvAudioTracks.append(cand)
        if isHwSupported && priority > mkvAudioTrackPriority {
          applyMkvAudioCandidateLocked(cand)
        }
      }
    }
  }

  private func configureMkvAvcCodecPrivateLocked(_ cp: Data) {
    guard cp.count >= 7 else { return }
    if cp[0] == 1 {
      nalLengthSize = Int(cp[4] & 0x03) + 1
      var pos = 5
      let numSps = Int(cp[pos] & 0x1F)
      pos += 1
      var spsList: [Data] = []
      var ppsList: [Data] = []
      for _ in 0..<numSps {
        guard pos + 2 <= cp.count else { break }
        let len = (Int(cp[pos]) << 8) | Int(cp[pos + 1])
        pos += 2
        guard pos + len <= cp.count else { break }
        spsList.append(cp.subdata(in: pos..<(pos + len)))
        pos += len
      }
      if pos < cp.count {
        let numPps = Int(cp[pos])
        pos += 1
        for _ in 0..<numPps {
          guard pos + 2 <= cp.count else { break }
          let len = (Int(cp[pos]) << 8) | Int(cp[pos + 1])
          pos += 2
          guard pos + len <= cp.count else { break }
          ppsList.append(cp.subdata(in: pos..<(pos + len)))
          pos += len
        }
      }
      if let sps = spsList.first, let pps = ppsList.first {
        cachedH264Sps = sps
        cachedH264Pps = pps
        // Always use 4-byte NALU header length for output sample buffers because we normalize every frame via `packLengthPrefixedNalus`
        videoFormatDesc = Self.createH264FormatDesc(sps: sps, pps: pps, nalLengthSize: 4)
      }
      if videoFormatDesc == nil {
        videoFormatDesc = Self.createVideoFormatDescFromRawExtensionAtom(
          codecType: kCMVideoCodecType_H264,
          atomKey: "avcC",
          rawConfig: cp,
          width: mkvVideoWidth,
          height: mkvVideoHeight
        )
      }
    } else {
      nalLengthSize = 4
      for n in Self.splitAnnexBNalus(cp) where !n.isEmpty {
        let nType = n[0] & 0x1F
        if nType == 7 { cachedH264Sps = n }
        else if nType == 8 { cachedH264Pps = n }
      }
      if let sps = cachedH264Sps, let pps = cachedH264Pps {
        videoFormatDesc = Self.createH264FormatDesc(sps: sps, pps: pps, nalLengthSize: 4)
      }
    }
  }

  private func configureMkvHevcCodecPrivateLocked(_ cp: Data) {
    var vpsList: [Data] = []
    var spsList: [Data] = []
    var ppsList: [Data] = []
    if cp.count >= 4 && ((cp[0] == 0 && cp[1] == 0 && cp[2] == 0 && cp[3] == 1) || (cp[0] == 0 && cp[1] == 0 && cp[2] == 1)) {
      nalLengthSize = 4
      for n in Self.splitAnnexBNalus(cp) where !n.isEmpty {
        let nType = (n[0] >> 1) & 0x3F
        if nType == 32 { vpsList.append(n) }
        else if nType == 33 { spsList.append(n) }
        else if nType == 34 { ppsList.append(n) }
      }
    } else if cp.count >= 23 {
      nalLengthSize = Int(cp[21] & 0x03) + 1
      let numArrays = Int(cp[22])
      var pos = 23
      for _ in 0..<numArrays {
        guard pos + 3 <= cp.count else { break }
        let nType = cp[pos] & 0x3F
        let numNalus = (Int(cp[pos + 1]) << 8) | Int(cp[pos + 2])
        pos += 3
        for _ in 0..<numNalus {
          guard pos + 2 <= cp.count else { break }
          let len = (Int(cp[pos]) << 8) | Int(cp[pos + 1])
          pos += 2
          guard pos + len <= cp.count else { break }
          let nalu = cp.subdata(in: pos..<(pos + len))
          pos += len
          if nType == 32 { vpsList.append(nalu) }
          else if nType == 33 { spsList.append(nalu) }
          else if nType == 34 { ppsList.append(nalu) }
        }
      }
    }
    if let v = vpsList.first, let s = spsList.first, let p = ppsList.first {
      cachedHevcParamSets = [v, s, p]
      var allSets: [Data] = []
      allSets.append(contentsOf: vpsList)
      allSets.append(contentsOf: spsList)
      allSets.append(contentsOf: ppsList)
      videoFormatDesc = Self.createHevcFormatDescAll(paramSets: allSets, nalLengthSize: 4)
        ?? Self.createHevcFormatDesc(paramSets: cachedHevcParamSets, nalLengthSize: 4)
    }
    if videoFormatDesc == nil && cp.count >= 23 {
      videoFormatDesc = Self.createVideoFormatDescFromRawExtensionAtom(
        codecType: kCMVideoCodecType_HEVC,
        atomKey: "hvcC",
        rawConfig: cp,
        width: mkvVideoWidth,
        height: mkvVideoHeight
      )
    }
  }

  private static func createHevcFormatDescAll(paramSets: [Data], nalLengthSize: Int) -> CMVideoFormatDescription? {
    guard paramSets.count >= 3 else { return nil }
    var ptrs: [UnsafePointer<UInt8>] = []
    var sizes: [Int] = []
    ptrs.reserveCapacity(paramSets.count)
    sizes.reserveCapacity(paramSets.count)
    // Copy into a contiguous pinned buffer so all pointers remain valid across the C call
    var flat = Data()
    var offsets: [Int] = []
    for ps in paramSets {
      offsets.append(flat.count)
      sizes.append(ps.count)
      flat.append(ps)
    }
    var fmt: CMFormatDescription? = nil
    flat.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
      for off in offsets {
        ptrs.append(base.advanced(by: off))
      }
      _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        allocator: kCFAllocatorDefault,
        parameterSetCount: paramSets.count,
        parameterSetPointers: ptrs,
        parameterSetSizes: sizes,
        nalUnitHeaderLength: Int32(nalLengthSize),
        extensions: nil,
        formatDescriptionOut: &fmt
      )
    }
    return fmt
  }

  /// Fallback that constructs a `CMVideoFormatDescription` directly from the raw `hvcC` or `avcC` atom (patching `lengthSizeMinusOne = 3` -> 4 bytes),
  /// matching Apple's native MP4 `stsd` demuxer when a 4K Blu-ray Remux SPS has custom VUI / Dolby Vision extensions.
  private static func createVideoFormatDescFromRawExtensionAtom(
    codecType: CMVideoCodecType,
    atomKey: String,
    rawConfig: Data,
    width: Int32,
    height: Int32
  ) -> CMVideoFormatDescription? {
    var patched = rawConfig
    if atomKey == "hvcC" && patched.count >= 23 {
      patched[21] = (patched[21] & 0xFC) | 0x03
    } else if atomKey == "avcC" && patched.count >= 7 {
      patched[4] = (patched[4] & 0xFC) | 0x03
    }
    let extDict: [CFString: Any] = [
      kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [
        atomKey as CFString: patched as CFData
      ] as CFDictionary
    ]
    var fmt: CMVideoFormatDescription? = nil
    _ = CMVideoFormatDescriptionCreate(
      allocator: kCFAllocatorDefault,
      codecType: codecType,
      width: max(320, width),
      height: max(240, height),
      extensions: extDict as CFDictionary,
      formatDescriptionOut: &fmt
    )
    return fmt
  }

  private func configureMkvAudioFormatLocked(codecId: String, codecPrivate: Data, sampleRate: Double, channels: UInt32, bitDepth: UInt32) {
    var sr = sampleRate >= 8000 ? sampleRate : 48000.0
    var ch = max(1, min(8, channels))
    var formatId: AudioFormatID = kAudioFormatMPEG4AAC
    var framesPerPkt: UInt32 = 1024
    var formatFlags: AudioFormatFlags = 0
    var bytesPerPkt: UInt32 = 0
    var bytesPerFrame: UInt32 = 0
    var bitsPerChan: UInt32 = 0
    var cookie = codecPrivate

    if codecId.contains("A_AAC") {
      formatId = kAudioFormatMPEG4AAC
      framesPerPkt = 1024
      if cookie.count >= 2 {
        let b0 = cookie[0], b1 = cookie[1]
        let freqIdx = Int(((b0 & 0x07) << 1) | ((b1 >> 7) & 0x01))
        let chanCfg = UInt32((b1 >> 3) & 0x0F)
        let sampleRates: [Float64] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        if freqIdx < sampleRates.count { sr = sampleRates[freqIdx] }
        if chanCfg > 0 && chanCfg <= 8 { ch = chanCfg }
      }
    } else if codecId.contains("A_AC3") {
      formatId = kAudioFormatAC3
      framesPerPkt = 1536
      cookie = Data()
    } else if codecId.contains("A_EAC3") {
      formatId = kAudioFormatEnhancedAC3
      framesPerPkt = 1536
      cookie = Data()
    } else if codecId.contains("A_MPEG/L3") {
      formatId = kAudioFormatMPEGLayer3
      framesPerPkt = 1152
      cookie = Data()
    } else if codecId.contains("A_MPEG/L2") {
      formatId = kAudioFormatMPEGLayer2
      framesPerPkt = 1152
      cookie = Data()
    } else if codecId.contains("A_FLAC") {
      formatId = kAudioFormatFLAC
      framesPerPkt = 4096
    } else if codecId.contains("A_ALAC") {
      formatId = kAudioFormatAppleLossless
      framesPerPkt = 4096
    } else if codecId.contains("A_OPUS") {
      formatId = kAudioFormatOpus
      framesPerPkt = 960
      sr = 48000.0
    } else if codecId.contains("A_PCM/INT/LIT") {
      formatId = kAudioFormatLinearPCM
      formatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked
      bitsPerChan = (bitDepth == 24 || bitDepth == 32) ? bitDepth : 16
      framesPerPkt = 1
      bytesPerFrame = (bitsPerChan / 8) * ch
      bytesPerPkt = bytesPerFrame
      cookie = Data()
    } else if codecId.contains("A_PCM/INT/BIG") {
      formatId = kAudioFormatLinearPCM
      formatFlags = kLinearPCMFormatFlagIsBigEndian | kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked
      bitsPerChan = (bitDepth == 24 || bitDepth == 32) ? bitDepth : 16
      framesPerPkt = 1
      bytesPerFrame = (bitsPerChan / 8) * ch
      bytesPerPkt = bytesPerFrame
      cookie = Data()
    } else if codecId.contains("A_PCM/FLOAT/IEEE") {
      formatId = kAudioFormatLinearPCM
      formatFlags = kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked
      bitsPerChan = (bitDepth == 64) ? 64 : 32
      framesPerPkt = 1
      bytesPerFrame = (bitsPerChan / 8) * ch
      bytesPerPkt = bytesPerFrame
      cookie = Data()
    }

    self.audioSampleRate = Int32(sr)
    self.mkvAudioFormatId = formatId
    self.mkvAudioFramesPerPacket = Int64(framesPerPkt)
    self.mkvAudioChannels = ch
    self.mkvAudioBitDepth = bitDepth
    if (formatId == kAudioFormatAC3 || formatId == kAudioFormatEnhancedAC3) && cookie.isEmpty {
      // Defer `CMAudioFormatDescription` creation until the first `0x0B 0x77` syncframe arrives in `enqueueMatroskaAudioFrame`
      // so we build an exact `dac3` (for AC-3) or `dec3` (for E-AC-3) magic cookie instead of a cookie-less descriptor that stalls `audioRenderer`!
      self.audioFormatDesc = nil
    } else {
      self.audioFormatDesc = Self.createMkvAudioFormatDesc(
        formatId: formatId,
        formatFlags: formatFlags,
        sampleRate: sr,
        channels: ch,
        bitsPerChan: bitsPerChan,
        bytesPerPkt: bytesPerPkt,
        framesPerPkt: framesPerPkt,
        bytesPerFrame: bytesPerFrame,
        cookie: cookie
      )
    }
  }

  private static func standardAudioChannelLayoutTag(for channels: UInt32) -> AudioChannelLayoutTag {
    switch channels {
    case 1: return kAudioChannelLayoutTag_Mono
    case 2: return kAudioChannelLayoutTag_Stereo
    case 3: return kAudioChannelLayoutTag_MPEG_3_0_A
    case 4: return kAudioChannelLayoutTag_MPEG_4_0_A
    case 5: return kAudioChannelLayoutTag_MPEG_5_0_A
    case 6: return kAudioChannelLayoutTag_MPEG_5_1_A
    case 7: return kAudioChannelLayoutTag_MPEG_6_1_A
    case 8: return kAudioChannelLayoutTag_MPEG_7_1_A
    default: return kAudioChannelLayoutTag_Stereo
    }
  }

  private static func createMkvAudioFormatDesc(
    formatId: AudioFormatID,
    formatFlags: AudioFormatFlags,
    sampleRate: Double,
    channels: UInt32,
    bitsPerChan: UInt32,
    bytesPerPkt: UInt32,
    framesPerPkt: UInt32,
    bytesPerFrame: UInt32,
    cookie: Data
  ) -> CMAudioFormatDescription? {
    var asbd = AudioStreamBasicDescription(
      mSampleRate: sampleRate,
      mFormatID: formatId,
      mFormatFlags: formatFlags,
      mBytesPerPacket: bytesPerPkt,
      mFramesPerPacket: framesPerPkt,
      mBytesPerFrame: bytesPerFrame,
      mChannelsPerFrame: channels,
      mBitsPerChannel: bitsPerChan,
      mReserved: 0
    )
    var acl = AudioChannelLayout()
    acl.mChannelLayoutTag = standardAudioChannelLayoutTag(for: channels)
    let aclSize = MemoryLayout<AudioChannelLayout>.size

    var fmt: CMAudioFormatDescription? = nil
    if !cookie.isEmpty {
      withUnsafePointer(to: &acl) { aclPtr in
        cookie.withUnsafeBytes { rawPtr in
          if let base = rawPtr.baseAddress {
            _ = CMAudioFormatDescriptionCreate(
              allocator: kCFAllocatorDefault,
              asbd: &asbd,
              layoutSize: aclSize,
              layout: aclPtr,
              magicCookieSize: cookie.count,
              magicCookie: base,
              extensions: nil,
              formatDescriptionOut: &fmt
            )
          }
        }
      }
      if fmt == nil && formatId == kAudioFormatMPEG4AAC {
        let esds = buildAacEsdsMagicCookie(from: cookie)
        withUnsafePointer(to: &acl) { aclPtr in
          esds.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
              _ = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: aclSize,
                layout: aclPtr,
                magicCookieSize: esds.count,
                magicCookie: base,
                extensions: nil,
                formatDescriptionOut: &fmt
              )
            }
          }
        }
      }
    } else {
      withUnsafePointer(to: &acl) { aclPtr in
        _ = CMAudioFormatDescriptionCreate(
          allocator: kCFAllocatorDefault,
          asbd: &asbd,
          layoutSize: aclSize,
          layout: aclPtr,
          magicCookieSize: 0,
          magicCookie: nil,
          extensions: nil,
          formatDescriptionOut: &fmt
        )
      }
    }
    return fmt
  }

  private static func buildAacEsdsMagicCookie(from asc: Data) -> Data {
    let ascBytes = [UInt8](asc.isEmpty ? Data([0x11, 0x90]) : asc)
    let ascLen = ascBytes.count
    var esds: [UInt8] = [
      0x03, UInt8(23 + ascLen),
      0x00, 0x00,
      0x00,
      0x04, UInt8(15 + ascLen),
      0x40,
      0x15,
      0x00, 0x00, 0x00,
      0x00, 0x01, 0xF4, 0x00,
      0x00, 0x01, 0xF4, 0x00,
      0x05, UInt8(ascLen)
    ]
    esds.append(contentsOf: ascBytes)
    esds.append(contentsOf: [0x06, 0x01, 0x02])
    return Data(esds)
  }

  private func runMatroskaStreamLoop(proxyUrl: URL, reader: UUID) async {
    let isCurrentTask: () -> Bool = { [weak self] in
      guard let self = self else { return false }
      self.lock.lock()
      let ok = !self.isStopped && self.isMkvMode && self.mkvReaderId == reader
      self.lock.unlock()
      return ok
    }
    guard isCurrentTask(),
          let probed = await TvLocalHlsProxyServer.shared.probeMediaMetaForEngine(proxyUrl: proxyUrl),
          isCurrentTask() else {
      let cb = onAllCandidatesFailed
      DispatchQueue.main.async { cb?() }
      return
    }
    let targetKey = probed.targetKey
    let remoteUrl = probed.remoteUrl
    let headers = probed.headers
    let meta = probed.meta
    let totalSize = meta.totalSize
    let blockSize = TvLocalHlsProxyServer.engineBlockSize
    let maxBlockIndex = max(0, (totalSize - 1) / blockSize)

    // Local 2-block MRU cache so sequential EBML header/frame reads within a 4 MB block have 0 lock overhead
    var localBlock0: (idx: Int64, data: Data)? = nil
    var localBlock1: (idx: Int64, data: Data)? = nil
    var didKickInitialPrefetch = false

    func getBlock(_ idx: Int64) async -> Data? {
      if idx < 0 || idx > maxBlockIndex { return nil }
      if let b0 = localBlock0, b0.idx == idx { return b0.data }
      if let b1 = localBlock1, b1.idx == idx {
        localBlock1 = localBlock0
        localBlock0 = b1
        return b1.data
      }
      var fetchedBlock: Data? = nil
      for retry in 0..<4 {
        if Task.isCancelled { return nil }
        self.lock.lock()
        let stoppedNow = self.isStopped
        let hasPendingSeek = (self.mkvTargetSeekSec != nil)
        self.lock.unlock()
        if stoppedNow { return nil }
        if hasPendingSeek && retry > 0 { return nil }
        if let f = await TvLocalHlsProxyServer.shared.fetchMediaBlockForEngine(
          targetKey: targetKey,
          remoteUrl: remoteUrl,
          headers: headers,
          blockIndex: idx,
          meta: meta,
          reader: reader
        ), !f.isEmpty {
          fetchedBlock = f
          break
        }
        self.lock.lock()
        let abortForSeek = (self.mkvTargetSeekSec != nil)
        self.lock.unlock()
        if abortForSeek { return nil }
        if retry < 3 {
          try? await Task.sleep(nanoseconds: UInt64((retry + 1) * 180_000_000))
        }
      }
      guard let fetched = fetchedBlock else {
        return nil
      }
      localBlock1 = localBlock0
      localBlock0 = (idx, fetched)
      return fetched
    }

    func readVirtualBytes(at fileOffset: Int64, count: Int) async -> Data? {
      guard fileOffset >= 0, fileOffset < totalSize, count > 0 else { return nil }
      let clampedCount = Int(min(Int64(count), totalSize - fileOffset))
      if fileOffset + Int64(clampedCount) <= Int64(meta.headerChunk.count) {
        if !didKickInitialPrefetch {
          didKickInitialPrefetch = true
          TvLocalHlsProxyServer.shared.kickEnginePrefetchWindow(
            targetKey: targetKey,
            remoteUrl: remoteUrl,
            blockIndex: 0,
            meta: meta,
            reader: reader
          )
        }
        return meta.headerChunk.subdata(in: Int(fileOffset)..<(Int(fileOffset) + clampedCount))
      }
      let firstIdx = fileOffset / blockSize
      let offsetInFirst = Int(fileOffset % blockSize)
      guard let firstBlock = await getBlock(firstIdx) else { return nil }
      if offsetInFirst + clampedCount <= firstBlock.count {
        return firstBlock.subdata(in: offsetInFirst..<(offsetInFirst + clampedCount))
      }
      var out = Data(capacity: clampedCount)
      if offsetInFirst < firstBlock.count {
        out.append(firstBlock.subdata(in: offsetInFirst..<firstBlock.count))
      }
      var curBlockIdx = firstIdx + 1
      while out.count < clampedCount && curBlockIdx <= maxBlockIndex {
        guard let nextBlock = await getBlock(curBlockIdx), !nextBlock.isEmpty else {
          break
        }
        let needed = clampedCount - out.count
        if nextBlock.count <= needed {
          out.append(nextBlock)
        } else {
          out.append(nextBlock.subdata(in: 0..<needed))
        }
        curBlockIdx += 1
      }
      return out.isEmpty ? nil : out
    }

    func readEbmlHeaderAt(_ fileOffset: Int64) async -> (id: UInt32, size: Int64, bodyOffset: Int64)? {
      guard let prefix = await readVirtualBytes(at: fileOffset, count: 16), prefix.count >= 2 else {
        return nil
      }
      let bytes = [UInt8](prefix)
      var pos = 0
      guard let eid = Self.readEbmlId(bytes, at: &pos, end: bytes.count),
            let esize = Self.readEbmlSize(bytes, at: &pos, end: bytes.count) else {
        return nil
      }
      return (eid, esize, fileOffset + Int64(pos))
    }

    // 1. Parse top-level EBML Header & Segment elements (`SeekHead`, `Info`, `Tracks`, `Cues`) using 64-bit virtual file offsets.
    // Any huge element before the first `Cluster` (such as 10 MB – 50 MB `Attachments` font packs or `Chapters`/`Tags`/`Void`)
    // is skipped in 0ms by advancing `filePos = bodyOffset + esize` without downloading the skipped blocks!
    var filePos: Int64 = 0
    var segmentDataStart: Int64 = 0
    var firstClusterFileOffset: Int64 = -1
    var seekHeadInfoOffset: Int64 = -1
    var seekHeadTracksOffset: Int64 = -1
    var seekHeadCuesOffset: Int64 = -1
    var didParseInfo = false
    var didParseTracks = false

    var headerSteps = 0
    while filePos < totalSize && headerSteps < 256 && !Task.isCancelled {
      headerSteps += 1
      guard let hdr = await readEbmlHeaderAt(filePos) else { break }
      let eid = hdr.id
      let esize = hdr.size
      let bodyStart = hdr.bodyOffset

      if eid == 0x1A45DFA3 { // EBML Header
        guard esize >= 0 else { break }
        filePos = bodyStart + esize
        continue
      }
      if eid == 0x18538067 { // Segment container: step inside
        segmentDataStart = bodyStart
        filePos = bodyStart
        continue
      }
      if eid == 0x1F43B675 { // First Cluster reached!
        firstClusterFileOffset = filePos
        break
      }
      guard esize >= 0 else { break }
      let nextElemPos = bodyStart + esize

      if eid == 0x114D9B74 && esize > 0 && esize <= 524_288 { // SeekHead
        if let seekData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          let parsedSeek = parseMatroskaSeekHeadElement(seekData, segmentDataStart: segmentDataStart)
          if parsedSeek.infoOffset > 0 { seekHeadInfoOffset = parsedSeek.infoOffset }
          if parsedSeek.tracksOffset > 0 { seekHeadTracksOffset = parsedSeek.tracksOffset }
          if parsedSeek.cuesOffset > 0 { seekHeadCuesOffset = parsedSeek.cuesOffset }
        }
      } else if eid == 0x1549A966 && esize > 0 && esize <= 2_097_152 { // Info
        if let infoData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          parseMatroskaInfoElement(infoData)
          didParseInfo = true
        }
      } else if eid == 0x1654AE6B && esize > 0 && esize <= 16_777_216 { // Tracks
        if let tracksData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          parseMatroskaTracksElement(tracksData)
          didParseTracks = true
        }
      } else if eid == 0x1C53BB6B && esize > 0 && esize <= 16_777_216 { // Cues (if located near front of file)
        if let cuesData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          parseMatroskaCuesElement(cuesData, segmentDataStart: segmentDataStart)
        }
      }
      // Attachments (0x1941A469), Chapters (0x1043A770), Tags (0x1254C367), Void (0xEC), etc. are skipped in 0ms!
      filePos = nextElemPos
    }

    // If `Info` or `Tracks` was located after `Cluster`s and referenced via `SeekHead`, jump directly to its 64-bit offset and parse it
    if !didParseInfo && seekHeadInfoOffset > 0 && seekHeadInfoOffset < totalSize {
      if let hdr = await readEbmlHeaderAt(seekHeadInfoOffset),
         hdr.id == 0x1549A966, hdr.size > 0, hdr.size <= 2_097_152,
         let infoData = await readVirtualBytes(at: hdr.bodyOffset, count: Int(hdr.size)) {
        parseMatroskaInfoElement(infoData)
      }
    }
    if !didParseTracks && seekHeadTracksOffset > 0 && seekHeadTracksOffset < totalSize {
      if let hdr = await readEbmlHeaderAt(seekHeadTracksOffset),
         hdr.id == 0x1654AE6B, hdr.size > 0, hdr.size <= 16_777_216,
         let tracksData = await readVirtualBytes(at: hdr.bodyOffset, count: Int(hdr.size)) {
        parseMatroskaTracksElement(tracksData)
      }
    }

    lock.lock()
    let hasVideoTrack = (mkvVideoTrackNum > 0)
    let durSec = mkvDurationSec
    let vTrackNum = mkvVideoTrackNum
    let aTrackNum = mkvAudioTrackNum
    lock.unlock()

    guard hasVideoTrack, firstClusterFileOffset >= 0 else {
      let cb = onAllCandidatesFailed
      DispatchQueue.main.async { cb?() }
      return
    }
    if durSec > 0, let progCb = onMkvProgress {
      DispatchQueue.main.async { progCb(0, durSec) }
    }

    // Helper to load `Cues` (`0x1C53BB6B`) if its block is already cached in `tgBlockCache` (0ms)
    var didAttemptRemoteCuesLoad = false
    func tryLoadCuesIfCached() async {
      lock.lock()
      let hasCues = !mkvCuePoints.isEmpty
      lock.unlock()
      if hasCues || didAttemptRemoteCuesLoad || seekHeadCuesOffset <= 0 || seekHeadCuesOffset >= totalSize {
        return
      }
      let cuesBlock = seekHeadCuesOffset / blockSize
      guard TvLocalHlsProxyServer.shared.isEngineBlockCached(targetKey: targetKey, blockIndex: cuesBlock) else {
        return
      }
      didAttemptRemoteCuesLoad = true
      if let hdr = await readEbmlHeaderAt(seekHeadCuesOffset),
         hdr.id == 0x1C53BB6B, hdr.size > 0, hdr.size <= 16_777_216,
         let cuesData = await readVirtualBytes(at: hdr.bodyOffset, count: Int(hdr.size)) {
        parseMatroskaCuesElement(cuesData, segmentDataStart: segmentDataStart)
      }
    }

    // Scans from `approxOffset` to locate a verified `Cluster` (`0x1F 0x43 0xB6 0x75`) header in-memory at 0ms
    func findVerifiedClusterOffset(from approxOffset: Int64) async -> Int64? {
      let startBlock = max(0, min(maxBlockIndex, approxOffset / blockSize))
      let endBlock = min(maxBlockIndex, startBlock + 12)
      for bIdx in startBlock...endBlock {
        lock.lock()
        let hasNewerSeek = (mkvTargetSeekSec != nil)
        lock.unlock()
        if hasNewerSeek { return nil }
        guard let bData = await getBlock(bIdx), !bData.isEmpty else { continue }
        let searchFrom = (bIdx == startBlock) ? Int(max(0, approxOffset - bIdx * blockSize)) : 0
        var candidateInBlock = searchFrom
        while let hit = Self.findMatroskaClusterMagic(in: bData, from: candidateInBlock) {
          let candidateFileOffset = bIdx * blockSize + Int64(hit)
          // Fast in-memory verification when at least 24 bytes after `hit` exist inside `bData`
          if hit + 24 <= bData.count {
            let slice = [UInt8](bData.subdata(in: hit..<(hit + 24)))
            var spos = 0
            if let cid = Self.readEbmlId(slice, at: &spos, end: slice.count),
               cid == 0x1F43B675,
               let _ = Self.readEbmlSize(slice, at: &spos, end: slice.count),
               let childId = Self.readEbmlId(slice, at: &spos, end: slice.count),
               (childId == 0xE7 || childId == 0xA3 || childId == 0xA0 || childId == 0xA7 || childId == 0xAB) {
              return candidateFileOffset
            }
          } else if let clusterHdr = await readEbmlHeaderAt(candidateFileOffset),
                    clusterHdr.id == 0x1F43B675,
                    let firstChildHdr = await readEbmlHeaderAt(clusterHdr.bodyOffset),
                    (firstChildHdr.id == 0xE7 || firstChildHdr.id == 0xA3 || firstChildHdr.id == 0xA0 || firstChildHdr.id == 0xA7 || firstChildHdr.id == 0xAB) {
            return candidateFileOffset
          }
          candidateInBlock = hit + 4
        }
      }
      return nil
    }

    filePos = firstClusterFileOffset
    var currentClusterTimestamp: Int64 = 0
    var waitingForKeyframeAfterSeek = false
    var currentBlockGroupEnd: Int64 = -1
    var currentBlockGroupData: Data? = nil
    var currentBlockGroupHasReference = false
    var lastProgressReportAt = Date.distantPast

    while filePos < totalSize && !Task.isCancelled {
      lock.lock()
      let vTrackNum = mkvVideoTrackNum
      let aTrackNum = mkvAudioTrackNum
      if isStopped || mkvReaderId != reader {
        lock.unlock()
        break
      }
      let paused = isPaused
      let seekTarget = mkvTargetSeekSec
      if seekTarget != nil {
        mkvTargetSeekSec = nil
      }
      let knownDur = mkvDurationSec
      lock.unlock()

      if let targetSec = seekTarget {
        waitingForKeyframeAfterSeek = true
        currentBlockGroupEnd = -1
        currentBlockGroupData = nil
        currentBlockGroupHasReference = false

        // Always reset synchronizer & monotonic DTS state on the demuxer loop thread so no in-flight pre-seek frame
        // could have polluted `hasStartedSynchronizer` or `mkvNextMonotonicDtsMs` after `seek(to:)` was called!
        lock.lock()
        mkvCurrentPositionSec = targetSec
        mkvNextMonotonicDtsMs = -1
        mkvMaxObservedPtsMs = 0
        nextAudioSamplePts = -1
        hasStartedSynchronizer = false
        mkvNeedsKeyframeAfterFlush = true
        lock.unlock()
        synchronizer.rate = 0.0
        displayLayer.flush()
        audioRenderer.flush()

        if targetSec <= 1.0 {
          filePos = firstClusterFileOffset
          await TvLocalHlsProxyServer.shared.preemptAndPrimeForSeek(
            targetKey: targetKey,
            remoteUrl: remoteUrl,
            targetBlock: firstClusterFileOffset / blockSize,
            meta: meta,
            reader: reader
          )
        } else {
          await tryLoadCuesIfCached()
          lock.lock()
          let cues = mkvCuePoints
          let latestDur = mkvDurationSec > 0 ? mkvDurationSec : knownDur
          lock.unlock()

          var resolvedClusterOffset: Int64? = nil
          if !cues.isEmpty {
            // Binary search `mkvCuePoints` for the last CuePoint <= targetSec
            var lo = 0
            var hi = cues.count - 1
            var bestIdx = 0
            while lo <= hi {
              let mid = (lo + hi) / 2
              if cues[mid].timeSec <= targetSec {
                bestIdx = mid
                lo = mid + 1
              } else {
                hi = mid - 1
              }
            }
            resolvedClusterOffset = cues[bestIdx].clusterFileOffset
          }
          if let exactOff = resolvedClusterOffset, exactOff >= firstClusterFileOffset && exactOff < totalSize {
            filePos = exactOff
            await TvLocalHlsProxyServer.shared.preemptAndPrimeForSeek(
              targetKey: targetKey,
              remoteUrl: remoteUrl,
              targetBlock: exactOff / blockSize,
              meta: meta,
              reader: reader
            )
          } else {
            let ratio = (latestDur > 1.0) ? min(0.992, max(0.0, targetSec / latestDur)) : 0.0
            let approxOff = max(firstClusterFileOffset, Int64(Double(totalSize - firstClusterFileOffset) * ratio) + firstClusterFileOffset)
            await TvLocalHlsProxyServer.shared.preemptAndPrimeForSeek(
              targetKey: targetKey,
              remoteUrl: remoteUrl,
              targetBlock: approxOff / blockSize,
              meta: meta,
              reader: reader
            )
            if let verifiedOff = await findVerifiedClusterOffset(from: approxOff) {
              filePos = verifiedOff
            } else {
              lock.lock()
              let interruptedByNewSeek = (mkvTargetSeekSec != nil)
              lock.unlock()
              if interruptedByNewSeek {
                continue
              }
              filePos = firstClusterFileOffset
            }
          }
        }
      }

      if paused {
        try? await Task.sleep(nanoseconds: 40_000_000)
        continue
      }

      // Backpressure control: compare monotonically increasing `mkvMaxObservedPtsMs` against synchronizer clock
      // so B-frame PTS oscillations never confuse backpressure throttling!
      lock.lock()
      let syncStarted = hasStartedSynchronizer
      let maxQueuedPtsMs = mkvMaxObservedPtsMs
      lock.unlock()
      if syncStarted {
        let curSyncSec = CMTimeGetSeconds(synchronizer.currentTime())
        if curSyncSec.isFinite && curSyncSec >= 0 {
          if Date().timeIntervalSince(lastProgressReportAt) >= 0.45 {
            lastProgressReportAt = Date()
            lock.lock()
            let prevPos = mkvCurrentPositionSec
            mkvCurrentPositionSec = curSyncSec
            let d = mkvDurationSec
            let rate = mkvPlaybackRate
            lock.unlock()
            if let progCb = onMkvProgress {
              DispatchQueue.main.async { progCb(curSyncSec, d) }
            }
            // Watchdog: if `synchronizer.currentTime()` hasn't moved while frames are queued ahead (e.g. `audioRenderer` stalled),
            // flush `audioRenderer` and re-kick `synchronizer.setRate` so video playback never deadlocks at 3.5s!
            let stalledClock = abs(curSyncSec - prevPos) < 0.01 && (Double(maxQueuedPtsMs) / 1000.0) > curSyncSec + 2.0
            if stalledClock || audioRenderer.status == .failed || displayLayer.status == .failed {
              if audioRenderer.status == .failed {
                audioRenderer.flush()
              }
              if displayLayer.status == .failed {
                displayLayer.flush()
              }
              let resumeTime = CMTime(value: max(0, Int64(curSyncSec * 1000.0)), timescale: 1000)
              synchronizer.setRate(rate, time: resumeTime)
            }
          }
          let aheadSec = (Double(maxQueuedPtsMs) / 1000.0) - curSyncSec
          if aheadSec > 3.5 && aheadSec < 600.0 {
            try? await Task.sleep(nanoseconds: 25_000_000)
            continue
          }
        }
      }

      // Check if we just exited a `BlockGroup` (`0xA0`) container
      if currentBlockGroupEnd > 0 && filePos >= currentBlockGroupEnd {
        if let pendingBlock = currentBlockGroupData {
          decodeMatroskaBlock(
            pendingBlock,
            isSimpleBlock: false,
            isBlockGroupKeyframe: !currentBlockGroupHasReference,
            clusterTimestamp: currentClusterTimestamp,
            waitingForKeyframe: &waitingForKeyframeAfterSeek
          )
        }
        currentBlockGroupEnd = -1
        currentBlockGroupData = nil
        currentBlockGroupHasReference = false
      }

      guard let hdr = await readEbmlHeaderAt(filePos) else {
        lock.lock()
        let hasSeek = (mkvTargetSeekSec != nil)
        lock.unlock()
        if hasSeek { continue }
        if let nextCluster = await findVerifiedClusterOffset(from: filePos + 1) {
          filePos = nextCluster
          continue
        }
        break
      }
      let eid = hdr.id
      let esize = hdr.size
      let bodyStart = hdr.bodyOffset

      // Container elements that we step into directly: Segment (0x18538067), Cluster (0x1F43B675), BlockGroup (0xA0)
      if eid == 0x18538067 || eid == 0x1F43B675 {
        filePos = bodyStart
        continue
      }
      if eid == 0xA0 { // BlockGroup
        currentBlockGroupEnd = (esize >= 0) ? (bodyStart + esize) : -1
        currentBlockGroupData = nil
        currentBlockGroupHasReference = false
        filePos = bodyStart
        continue
      }

      guard esize >= 0, bodyStart + esize <= totalSize else {
        if let nextCluster = await findVerifiedClusterOffset(from: filePos + 1) {
          filePos = nextCluster
          continue
        }
        break
      }
      let nextElemPos = bodyStart + esize

      if eid == 0xE7 && esize <= 8 { // Cluster Timestamp
        if let tsData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          let tsBytes = [UInt8](tsData)
          currentClusterTimestamp = Int64(bitPattern: Self.readEbmlUInt(tsBytes, from: 0, length: tsBytes.count))
        }
      } else if eid == 0xFB && currentBlockGroupEnd > 0 { // ReferenceBlock inside BlockGroup -> marks P/B-frame!
        currentBlockGroupHasReference = true
      } else if (eid == 0xA3 || eid == 0xA1) && esize >= 4 { // SimpleBlock (0xA3) or Block (0xA1)
        // Fast track-number filter: peek first 4 bytes of the block so we skip unused TrueHD/DTS-HD/PGS subtitle tracks in 0ms without copying their payload!
        if let trackPeek = await readVirtualBytes(at: bodyStart, count: min(4, Int(esize))) {
          let peekBytes = [UInt8](trackPeek)
          var ppos = 0
          if let rawTrack = Self.readEbmlSize(peekBytes, at: &ppos, end: peekBytes.count) {
            let trackNum = Int(rawTrack)
            if trackNum == vTrackNum || trackNum == aTrackNum {
              if let fullBlock = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
                if eid == 0xA1 && currentBlockGroupEnd > 0 {
                  currentBlockGroupData = fullBlock
                } else {
                  decodeMatroskaBlock(
                    fullBlock,
                    isSimpleBlock: eid == 0xA3,
                    isBlockGroupKeyframe: true,
                    clusterTimestamp: currentClusterTimestamp,
                    waitingForKeyframe: &waitingForKeyframeAfterSeek
                  )
                }
              }
            }
          }
        }
      } else if eid == 0x1C53BB6B && esize > 0 && esize <= 16_777_216 { // Cues encountered at end of stream
        if let cuesData = await readVirtualBytes(at: bodyStart, count: Int(esize)) {
          parseMatroskaCuesElement(cuesData, segmentDataStart: segmentDataStart)
        }
      }

      filePos = nextElemPos
    }
  }

  private static func findMatroskaClusterMagic(in data: Data, from startOffset: Int) -> Int? {
    guard data.count >= startOffset + 4 else { return nil }
    return data.withUnsafeBytes { rawBuf -> Int? in
      guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
      let limit = data.count - 4
      var i = max(0, startOffset)
      while i <= limit {
        if ptr[i] == 0x1F && ptr[i + 1] == 0x43 && ptr[i + 2] == 0xB6 && ptr[i + 3] == 0x75 {
          return i
        }
        i += 1
      }
      return nil
    }
  }

  private func decodeMatroskaBlock(
    _ block: Data,
    isSimpleBlock: Bool,
    isBlockGroupKeyframe: Bool,
    clusterTimestamp: Int64,
    waitingForKeyframe: inout Bool
  ) {
    guard block.count >= 4 else { return }
    let bytes = [UInt8](block)
    var pos = 0
    guard let rawTrackVint = Self.readEbmlSize(bytes, at: &pos, end: bytes.count),
          pos + 3 <= bytes.count else { return }
    let trackNum = Int(rawTrackVint)
    let relTs = Int16(bitPattern: (UInt16(bytes[pos]) << 8) | UInt16(bytes[pos + 1]))
    let flags = bytes[pos + 2]
    pos += 3

    lock.lock()
    let hasPendingSeek = (mkvTargetSeekSec != nil)
    let vTrack = mkvVideoTrackNum
    let aTrack = mkvAudioTrackNum
    let scaleNs = mkvTimestampScaleNs
    let vPrefix = mkvVideoContentCompPrefix
    let aPrefix = mkvAudioContentCompPrefix
    let frameDurMs = mkvVideoFrameDurationMs
    let isTrueHdCore = mkvAudioIsTrueHdCoreExtract
    lock.unlock()

    guard !hasPendingSeek, (trackNum == vTrack || trackNum == aTrack) else { return }

    let absTicks = max(0, clusterTimestamp + Int64(relTs))
    let ptsMs = (absTicks * scaleNs) / 1_000_000
    let isKeyframe = isSimpleBlock ? ((flags & 0x80) != 0) : isBlockGroupKeyframe
    let lacing = (flags >> 1) & 0x03

    var framePayloads: [Data] = []
    if lacing == 0 {
      if pos < block.count {
        framePayloads.append(block.subdata(in: pos..<block.count))
      }
    } else if pos < block.count {
      let numFrames = Int(bytes[pos]) + 1
      pos += 1
      var frameSizes: [Int] = []
      if lacing == 1 { // Xiph lacing
        var sum = 0
        for _ in 0..<(numFrames - 1) {
          var sz = 0
          while pos < bytes.count {
            let b = Int(bytes[pos])
            pos += 1
            sz += b
            if b < 255 { break }
          }
          frameSizes.append(sz)
          sum += sz
        }
        let lastSz = max(0, (block.count - pos) - sum)
        frameSizes.append(lastSz)
      } else if lacing == 3 { // EBML lacing
        var sum = 0
        var prevSz = 0
        for i in 0..<(numFrames - 1) {
          if i == 0 {
            guard let firstSz = Self.readEbmlSize(bytes, at: &pos, end: bytes.count), firstSz >= 0 else { break }
            prevSz = Int(firstSz)
          } else {
            guard let delta = Self.readEbmlSignedVint(bytes, at: &pos, end: bytes.count) else { break }
            prevSz = max(0, prevSz + Int(delta))
          }
          frameSizes.append(prevSz)
          sum += prevSz
        }
        let lastSz = max(0, (block.count - pos) - sum)
        frameSizes.append(lastSz)
      } else if lacing == 2 { // Fixed-size lacing
        let rem = block.count - pos
        let each = numFrames > 0 ? (rem / numFrames) : rem
        frameSizes = Array(repeating: each, count: numFrames)
      }
      for sz in frameSizes where sz > 0 && pos + sz <= block.count {
        framePayloads.append(block.subdata(in: pos..<(pos + sz)))
        pos += sz
      }
    }

    if trackNum == vTrack {
      for (idx, var rawFrame) in framePayloads.enumerated() {
        if !vPrefix.isEmpty {
          var restored = vPrefix
          restored.append(rawFrame)
          rawFrame = restored
        }
        let hasKeyframeNalu = Self.containsKeyframeNalu(rawFrame, codecId: videoCodecId, nalLengthSize: nalLengthSize)
        let effectiveKeyframe = isKeyframe || hasKeyframeNalu
        if waitingForKeyframe {
          if !effectiveKeyframe {
            continue
          }
          waitingForKeyframe = false
        }
        enqueueMatroskaVideoFrame(rawFrame, ptsMs: ptsMs + Int64(idx) * frameDurMs, isKeyframe: effectiveKeyframe)
      }
    } else if trackNum == aTrack && !waitingForKeyframe {
      var audioIdx = 0
      for var rawAudio in framePayloads {
        if !aPrefix.isEmpty {
          var restored = aPrefix
          restored.append(rawAudio)
          rawAudio = restored
        }
        if isTrueHdCore {
          for coreFrame in Self.extractEmbeddedAc3FramesFromTrueHd(rawAudio) {
            enqueueMatroskaAudioFrame(coreFrame, basePtsMs: ptsMs, frameOffsetIndex: audioIdx)
            audioIdx += 1
          }
        } else {
          enqueueMatroskaAudioFrame(rawAudio, basePtsMs: ptsMs, frameOffsetIndex: audioIdx)
          audioIdx += 1
        }
      }
    }
  }

  /// Extracts standard AC-3 (`0x0B 0x77`) syncframes interleaved inside a Blu-ray Dolby TrueHD stream
  private static func extractEmbeddedAc3FramesFromTrueHd(_ data: Data) -> [Data] {
    guard data.count >= 8 else { return [] }
    // AC-3 frame size table (in 16-bit words) for 48 kHz (`fscod == 0`) by `frmsizecod` (`0..37`)
    let ac3Words48k: [Int] = [
      64, 64, 80, 80, 96, 96, 112, 112, 128, 128, 160, 160, 192, 192, 224, 224,
      256, 256, 320, 320, 384, 384, 448, 448, 512, 512, 640, 640, 768, 768, 896, 896,
      1024, 1024, 1152, 1152, 1280, 1280
    ]
    let bytes = [UInt8](data)
    var results: [Data] = []
    var i = 0
    while i + 7 < bytes.count {
      if bytes[i] == 0x0B && bytes[i + 1] == 0x77 {
        let fscod = Int((bytes[i + 4] >> 6) & 0x03)
        let frmsizecod = Int(bytes[i + 4] & 0x3F)
        let bsid = Int((bytes[i + 5] >> 3) & 0x1F)
        if fscod == 0 && frmsizecod < ac3Words48k.count && bsid <= 10 {
          let frameBytes = ac3Words48k[frmsizecod] * 2
          if i + frameBytes <= bytes.count {
            results.append(data.subdata(in: i..<(i + frameBytes)))
            i += frameBytes
            continue
          }
        }
      }
      i += 1
    }
    return results
  }

  /// Deterministically extracts NALUs from a Matroska video block without falling for the false-positive `00 00 01` Annex-B trap
  /// when the first 4-byte HVCC/AVCC length-prefixed NALU (typically an x265/HDR10 `PREFIX_SEI`) happens to be 256..511 bytes (`0x00 0x00 0x01 0xXX`)!
  private static func extractMkvFrameNalus(_ payload: Data, nalLengthSize: Int) -> [Data] {
    guard payload.count >= 4 else { return [] }
    let primaryLenSize = (1...4).contains(nalLengthSize) ? nalLengthSize : 4
    let candidateLenSizes = primaryLenSize == 4 ? [4] : [primaryLenSize, 4]

    for lenSize in candidateLenSizes {
      var nalus: [Data] = []
      var pos = 0
      var consumedCleanly = false
      while pos + lenSize <= payload.count {
        var len = 0
        for i in 0..<lenSize {
          len = (len << 8) | Int(payload[pos + i])
        }
        if len == 0 {
          pos += lenSize
          continue
        }
        guard len > 0, pos + lenSize + len <= payload.count else {
          nalus.removeAll()
          break
        }
        pos += lenSize
        nalus.append(payload.subdata(in: pos..<(pos + len)))
        pos += len
        if pos >= payload.count - lenSize {
          consumedCleanly = true
        }
      }
      if consumedCleanly && !nalus.isEmpty {
        return nalus
      }
    }

    // Fallback: try non-strict AVCC if it covers at least 90% of the payload, otherwise Annex-B start codes
    let avcc = splitAvccNalus(payload, nalLengthSize: primaryLenSize)
    let avccBytes = avcc.reduce(0) { $0 + $1.count + primaryLenSize }
    if !avcc.isEmpty && avccBytes >= (payload.count * 9) / 10 {
      return avcc
    }
    let annexB = splitAnnexBNalus(payload)
    return !annexB.isEmpty ? annexB : avcc
  }

  private static func containsKeyframeNalu(_ payload: Data, codecId: UInt8, nalLengthSize: Int) -> Bool {
    let nalus = extractMkvFrameNalus(payload, nalLengthSize: nalLengthSize)
    for n in nalus where !n.isEmpty {
      if codecId == 7 {
        let t = n[0] & 0x1F
        if t == 5 || t == 7 { return true }
      } else if codecId == 12 {
        let t = (n[0] >> 1) & 0x3F
        if (16...21).contains(t) || t == 32 || t == 33 { return true }
      }
    }
    return false
  }

  /// Sanitizes every H.264 / HEVC video frame before feeding `VideoToolbox` (`AVSampleBufferDisplayLayer`):
  /// 1) Splits length-prefixed HVCC/AVCC NALUs first (avoiding false-positive Annex-B detection on 256..511-byte `PREFIX_SEI` NALUs).
  /// 2) Extracts in-band `VPS/SPS/PPS` parameter sets dynamically if `videoFormatDesc` wasn't initialized from `CodecPrivate`.
  /// 3) Strips Dolby Vision Profile 7 Dual-Layer Enhancement Layer NALUs (`nal_unit_type == 63`, `nal_unit_type == 62`, or `nuh_layer_id > 0`)
  ///    and AUD/Filler NALUs so 50 GB – 100 GB 4K Blu-ray Remux `.mkv` files never trigger `kVTVideoDecoderBadDataErr (-12909)`.
  /// 4) Repacks all clean VCL + SEI NALUs with standard 4-byte length prefixes (`nalUnitHeaderLength = 4`) and attaches `DTS <= PTS` timing for hardware B-frame reordering.
  private func enqueueMatroskaVideoFrame(_ rawPayload: Data, ptsMs: Int64, isKeyframe: Bool) {
    lock.lock()
    defer { lock.unlock() }
    guard !isStopped else { return }

    let rawNalus = Self.extractMkvFrameNalus(rawPayload, nalLengthSize: nalLengthSize)

    var cleanNalus: [Data] = []
    cleanNalus.reserveCapacity(rawNalus.count)

    if videoCodecId == 7 {
      for n in rawNalus where !n.isEmpty {
        let nType = n[0] & 0x1F
        if nType == 7 {
          cachedH264Sps = n
        } else if nType == 8 {
          cachedH264Pps = n
        } else if nType >= 1 && nType <= 6 {
          cleanNalus.append(n)
        }
      }
      if videoFormatDesc == nil, let sps = cachedH264Sps, let pps = cachedH264Pps {
        videoFormatDesc = Self.createH264FormatDesc(sps: sps, pps: pps, nalLengthSize: 4)
      }
    } else if videoCodecId == 12 {
      var vpsList: [Data] = []
      var spsList: [Data] = []
      var ppsList: [Data] = []
      for n in rawNalus where n.count >= 2 {
        let nType = (n[0] >> 1) & 0x3F
        let layerId = ((n[0] & 0x01) << 5) | ((n[1] >> 3) & 0x1F)
        // Strip Dolby Vision Profile 7 Enhancement Layer NALUs (`layerId > 0` or `nType == 63`) and RPU (`nType == 62`) / AUD (`nType == 35`)
        if layerId > 0 || nType == 63 || nType == 62 || nType == 35 || nType == 38 {
          continue
        }
        if nType == 32 {
          vpsList.append(n)
        } else if nType == 33 {
          spsList.append(n)
        } else if nType == 34 {
          ppsList.append(n)
        } else if nType <= 21 || nType == 39 || nType == 40 {
          cleanNalus.append(n)
        }
      }
      if !vpsList.isEmpty && !spsList.isEmpty && !ppsList.isEmpty {
        cachedHevcParamSets = [vpsList[0], spsList[0], ppsList[0]]
        if videoFormatDesc == nil {
          var allSets: [Data] = []
          allSets.append(contentsOf: vpsList)
          allSets.append(contentsOf: spsList)
          allSets.append(contentsOf: ppsList)
          videoFormatDesc = Self.createHevcFormatDescAll(paramSets: allSets, nalLengthSize: 4)
            ?? Self.createHevcFormatDesc(paramSets: cachedHevcParamSets, nalLengthSize: 4)
            ?? Self.createVideoFormatDescFromRawExtensionAtom(
              codecType: kCMVideoCodecType_HEVC,
              atomKey: "hvcC",
              rawConfig: mkvRawCodecPrivate,
              width: mkvVideoWidth,
              height: mkvVideoHeight
            )
        }
      }
    }

    guard !cleanNalus.isEmpty, var fmt = videoFormatDesc else { return }
    let framePayload = Self.packLengthPrefixedNalus(cleanNalus)
    let len = framePayload.count
    guard len > 4 else { return }

    // Maintain a strictly monotonically increasing Decode Timestamp (`dtsMs`) while shifting Presentation Timestamp (`ptsMs`)
    // by +2 frame durations (`bFrameReorderDelayMs`) so `DTS <= PTS` always holds for out-of-order B-frames in `AVSampleBufferDisplayLayer`!
    let frameDur = max(16, mkvVideoFrameDurationMs)
    let bFrameReorderDelayMs = frameDur * 2
    if mkvNextMonotonicDtsMs < 0 || abs(ptsMs - mkvNextMonotonicDtsMs) > 2500 {
      mkvNextMonotonicDtsMs = max(0, ptsMs)
    }
    let dtsMs = min(mkvNextMonotonicDtsMs, ptsMs + bFrameReorderDelayMs)
    mkvNextMonotonicDtsMs = max(mkvNextMonotonicDtsMs + frameDur, dtsMs + 1)
    let adjustedPtsMs = max(dtsMs, ptsMs + bFrameReorderDelayMs)
    normVideoDtsMs = dtsMs
    if ptsMs > mkvMaxObservedPtsMs || abs(ptsMs - mkvMaxObservedPtsMs) > 2500 {
      mkvMaxObservedPtsMs = ptsMs
    }

    var blockBuf: CMBlockBuffer? = nil
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: len,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: len,
      flags: 0,
      blockBufferOut: &blockBuf
    ) == kCMBlockBufferNoErr, let bb = blockBuf else { return }

    framePayload.withUnsafeBytes { rawPtr in
      if let base = rawPtr.baseAddress {
        _ = CMBlockBufferReplaceDataBytes(
          with: base,
          blockBuffer: bb,
          offsetIntoDestination: 0,
          dataLength: len
        )
      }
    }

    var timing = CMSampleTimingInfo(
      duration: CMTime(value: frameDur, timescale: 1000),
      presentationTimeStamp: CMTime(value: adjustedPtsMs, timescale: 1000),
      decodeTimeStamp: CMTime(value: dtsMs, timescale: 1000)
    )
    var sampleBuf: CMSampleBuffer? = nil
    guard CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault,
      dataBuffer: bb,
      formatDescription: fmt,
      sampleCount: 1,
      sampleTimingEntryCount: 1,
      sampleTimingArray: &timing,
      sampleSizeEntryCount: 1,
      sampleSizeArray: [len],
      sampleBufferOut: &sampleBuf
    ) == noErr, let sb = sampleBuf else { return }

      if !isKeyframe && !mkvNeedsKeyframeAfterFlush,
         let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
         CFArrayGetCount(attachments) > 0 {
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
          dict,
          Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
          Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
      }

      if displayLayer.status == .failed {
        displayLayer.flush()
        mkvNeedsKeyframeAfterFlush = true
      }
      if mkvNeedsKeyframeAfterFlush {
        guard isKeyframe else { return }
        mkvNeedsKeyframeAfterFlush = false
      }
      displayLayer.enqueue(sb)
    if displayLayer.status == .failed && isKeyframe && !mkvRawCodecPrivate.isEmpty {
      displayLayer.flush()
      if let rawFmt = Self.createVideoFormatDescFromRawExtensionAtom(
        codecType: videoCodecId == 12 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
        atomKey: videoCodecId == 12 ? "hvcC" : "avcC",
        rawConfig: mkvRawCodecPrivate,
        width: mkvVideoWidth,
        height: mkvVideoHeight
      ) {
        videoFormatDesc = rawFmt
        fmt = rawFmt
        var retrySb: CMSampleBuffer? = nil
        if CMSampleBufferCreateReady(
          allocator: kCFAllocatorDefault,
          dataBuffer: bb,
          formatDescription: fmt,
          sampleCount: 1,
          sampleTimingEntryCount: 1,
          sampleTimingArray: &timing,
          sampleSizeEntryCount: 1,
          sampleSizeArray: [len],
          sampleBufferOut: &retrySb
        ) == noErr, let validRetry = retrySb {
          displayLayer.enqueue(validRetry)
        }
      }
    }
    renderedVideoFrameCount += 1
    lastFrameReceivedAt = Date()

    if !hasStartedSynchronizer {
      hasStartedSynchronizer = true
      mkvCurrentPositionSec = Double(ptsMs) / 1000.0
      let startTime = CMTime(value: adjustedPtsMs, timescale: 1000)
      if !isPaused {
        synchronizer.setRate(mkvPlaybackRate, time: startTime)
      } else {
        synchronizer.setRate(0.0, time: startTime)
      }
    }
    if !hasRenderedFirstVideoFrame {
      hasRenderedFirstVideoFrame = true
      let cb = onFirstFrameRendered
      DispatchQueue.main.async { cb?() }
    }
  }

  /// Dynamically builds either an 11-byte MP4 `dac3` (`AC3SpecificBox`) or 13-byte MP4 `dec3` (`EC3SpecificBox`) atom magic cookie
  /// (including the 8-byte `[size(4) + 'dac3'/'dec3'(4)]` MP4 box header!) from the first AC-3 / E-AC-3 (`0x0B 0x77`) syncframe.
  /// Without the 8-byte MP4 atom header, CoreMedia sets `ChannelLayoutTag: 0xffff0000` (unknown layout), causing tvOS `AVSampleBufferAudioRenderer` to output silence!
  private static func buildAc3OrEac3FormatDescFromFrame(
    _ frame: Data,
    formatId: AudioFormatID,
    defaultSampleRate: Double,
    defaultChannels: UInt32
  ) -> (desc: CMAudioFormatDescription, framesPerPacket: Int64)? {
    guard frame.count >= 7, frame[0] == 0x0B, frame[1] == 0x77 else { return nil }
    let bsid = UInt32((frame[5] >> 3) & 0x1F)
    let rates: [Double] = [48000.0, 44100.0, 32000.0, defaultSampleRate]
    let chTable: [UInt32] = [2, 1, 2, 3, 3, 4, 4, 5]

    if bsid > 10 || formatId == kAudioFormatEnhancedAC3 {
      // E-AC-3 (`dec3` / `EC3SpecificBox`): 8-byte MP4 box header `[0x00,0x00,0x00,0x0D,'d','e','c','3']` + 5-byte payload = 13 bytes
      let frmsiz = ((UInt32(frame[2] & 0x07) << 8) | UInt32(frame[3]))
      let fscod = UInt32((frame[4] >> 6) & 0x03)
      let numblkscod = Int((frame[4] >> 4) & 0x03)
      let acmod = UInt32((frame[4] >> 1) & 0x07)
      let lfeon = UInt32(frame[4] & 0x01)
      let blocksPerFrame: [Int] = [1, 2, 3, 6]
      let blks = (fscod == 3) ? 6 : blocksPerFrame[min(3, numblkscod)]
      let framesPerPkt = UInt32(blks * 256)
      let sr = rates[Int(min(3, fscod))]
      let ch = min(8, chTable[Int(min(7, acmod))] + lfeon)
      let dataRate = min(0x1FFF, ((frmsiz + 1) * 48) / UInt32(max(1, blks)))
      let hdr16 = UInt16((dataRate << 3) & 0xFFF8)
      let sub24: UInt32 = (fscod << 22) | (min(31, bsid) << 17) | (acmod << 9) | (lfeon << 8)
      let cookie = Data([
        0x00, 0x00, 0x00, 0x0D,
        0x64, 0x65, 0x63, 0x33, // 'dec3'
        UInt8((hdr16 >> 8) & 0xFF),
        UInt8(hdr16 & 0xFF),
        UInt8((sub24 >> 16) & 0xFF),
        UInt8((sub24 >> 8) & 0xFF),
        UInt8(sub24 & 0xFF)
      ])
      if let desc = createMkvAudioFormatDesc(
        formatId: kAudioFormatEnhancedAC3,
        formatFlags: 0,
        sampleRate: sr,
        channels: ch > 0 ? ch : defaultChannels,
        bitsPerChan: 0,
        bytesPerPkt: 0,
        framesPerPkt: framesPerPkt,
        bytesPerFrame: 0,
        cookie: cookie
      ) {
        return (desc, Int64(framesPerPkt))
      }
      return nil
    } else {
      // Standard AC-3 (`dac3` / `AC3SpecificBox`): 8-byte MP4 box header `[0x00,0x00,0x00,0x0B,'d','a','c','3']` + 3-byte payload = 11 bytes
      let fscod = UInt32((frame[4] >> 6) & 0x03)
      let frmsizecod = UInt32(frame[4] & 0x3F)
      let bsmod = UInt32(frame[5] & 0x07)
      let acmod = UInt32((frame[6] >> 5) & 0x07)
      let sr = rates[Int(min(3, fscod))]
      // Parse `lfeon` bit from AC-3 bit stream after `acmod` (and optional `cmixlev`/`surmixlev`/`dsurmod`)
      var bitOffset = 56 // byte 7 bit 0 (after 16-bit syncword + 16-bit crc1 + 8-bit fscod/frmsizecod + 8-bit bsid/bsmod + 3-bit acmod = 51 bits)
      bitOffset = 51
      if (acmod & 0x01) != 0 && acmod != 0x01 { bitOffset += 2 } // cmixlev
      if (acmod & 0x04) != 0 { bitOffset += 2 } // surmixlev
      if acmod == 0x02 { bitOffset += 2 } // dsurmod
      let lfeon: UInt32 = {
        let byteIdx = bitOffset / 8
        let bitInByte = 7 - (bitOffset % 8)
        guard byteIdx < frame.count else { return (defaultChannels >= 6) ? 1 : 0 }
        return UInt32((frame[byteIdx] >> bitInByte) & 0x01)
      }()
      let ch = min(8, chTable[Int(min(7, acmod))] + lfeon)
      let dac3Val: UInt32 = (fscod << 22) | (bsid << 17) | (bsmod << 14) | (acmod << 11) | (lfeon << 10) | ((frmsizecod >> 1) << 5)
      let cookie = Data([
        0x00, 0x00, 0x00, 0x0B,
        0x64, 0x61, 0x63, 0x33, // 'dac3'
        UInt8((dac3Val >> 16) & 0xFF),
        UInt8((dac3Val >> 8) & 0xFF),
        UInt8(dac3Val & 0xFF)
      ])
      if let desc = createMkvAudioFormatDesc(
        formatId: kAudioFormatAC3,
        formatFlags: 0,
        sampleRate: sr,
        channels: ch > 0 ? ch : defaultChannels,
        bitsPerChan: 0,
        bytesPerPkt: 0,
        framesPerPkt: 1536,
        bytesPerFrame: 0,
        cookie: cookie
      ) {
        return (desc, 1536)
      }
      return nil
    }
  }

  private func enqueueMatroskaAudioFrame(_ rawAudio: Data, basePtsMs: Int64, frameOffsetIndex: Int) {
    lock.lock()
    defer { lock.unlock() }
    guard !isStopped else { return }
    let len = rawAudio.count
    guard len > 0 else { return }

    if audioFormatDesc == nil && (mkvAudioFormatId == kAudioFormatAC3 || mkvAudioFormatId == kAudioFormatEnhancedAC3) {
      if let built = Self.buildAc3OrEac3FormatDescFromFrame(
        rawAudio,
        formatId: mkvAudioFormatId,
        defaultSampleRate: Double(audioSampleRate),
        defaultChannels: mkvAudioChannels
      ) {
        audioFormatDesc = built.desc
        mkvAudioFramesPerPacket = built.framesPerPacket
      }
    }
    guard let fmt = audioFormatDesc else { return }

    let sr = max(8000, Int64(audioSampleRate))
    let framesPerPkt = max(1, mkvAudioFramesPerPacket)
    let bFrameReorderDelayMs = max(16, mkvVideoFrameDurationMs) * 2
    let shiftedPtsMs = basePtsMs + bFrameReorderDelayMs
    let targetSamplePts = ((shiftedPtsMs * sr) / 1000) + Int64(frameOffsetIndex) * framesPerPkt
    let samplePts: Int64
    if frameOffsetIndex > 0 && nextAudioSamplePts > 0 {
      samplePts = nextAudioSamplePts
    } else if nextAudioSamplePts > 0 && abs(targetSamplePts - nextAudioSamplePts) <= sr / 10 {
      // Lock to sample-accurate contiguous PTS when within 100ms of cluster/block millisecond timestamp
      // so integer ms rounding (`256ms` vs `256.0ms`) never introduces micro-gaps or overlaps in `audioRenderer`!
      samplePts = nextAudioSamplePts
    } else {
      samplePts = targetSamplePts
    }
    nextAudioSamplePts = samplePts + framesPerPkt

    var blockBuf: CMBlockBuffer? = nil
    guard CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: len,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: len,
      flags: 0,
      blockBufferOut: &blockBuf
    ) == kCMBlockBufferNoErr, let bb = blockBuf else { return }

    rawAudio.withUnsafeBytes { rawPtr in
      if let base = rawPtr.baseAddress {
        _ = CMBlockBufferReplaceDataBytes(
          with: base,
          blockBuffer: bb,
          offsetIntoDestination: 0,
          dataLength: len
        )
      }
    }

    var sampleBuf: CMSampleBuffer? = nil
    if mkvAudioFormatId == kAudioFormatLinearPCM {
      let bytesPerFrame = max(1, Int((mkvAudioBitDepth / 8) * mkvAudioChannels))
      let numSamples = max(1, len / bytesPerFrame)
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: audioSampleRate),
        presentationTimeStamp: CMTime(value: samplePts, timescale: audioSampleRate),
        decodeTimeStamp: .invalid
      )
      guard CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: bb,
        formatDescription: fmt,
        sampleCount: numSamples,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 1,
        sampleSizeArray: [bytesPerFrame],
        sampleBufferOut: &sampleBuf
      ) == noErr else { return }
    } else {
      var pktDesc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(len))
      guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault,
        dataBuffer: bb,
        formatDescription: fmt,
        sampleCount: 1,
        presentationTimeStamp: CMTime(value: samplePts, timescale: audioSampleRate),
        packetDescriptions: &pktDesc,
        sampleBufferOut: &sampleBuf
      ) == noErr else { return }
    }

    if let sb = sampleBuf {
      if audioRenderer.status == .failed {
        audioRenderer.flush()
      }
      audioRenderer.enqueue(sb)
    }
  }
}

// MARK: - Real-Time HTTP-FLV to MPEG-TS / HLS Remuxer (for 斗鱼一起看 / 虎牙一起看 / YY轮播 & FLV Live Streams on tvOS AVPlayer)

final class TvFlvToTsRemuxer {
  private var nalLengthSize: Int = 4
  private var spsPpsAnnexB = Data()
  private var adtsProfile: Int = 1
  private var adtsFreqIdx: Int = 4
  private var adtsChanCfg: Int = 2
  private var hasAudioConfig: Bool = false

  private var patCC: UInt8 = 0
  private var pmtCC: UInt8 = 0
  private var videoCC: UInt8 = 0
  private var audioCC: UInt8 = 0

  private(set) var currentSegment = Data()
  private var currentSegmentStartDts: Int64 = -1
  private var lastVideoRawDtsMs: Int64 = -1
  private var normalizedVideoDts90k: Int64 = 90_000
  private var lastAudioRawDtsMs: Int64 = -1
  private var normalizedAudioPts90k: Int64 = 90_000
  private var hasEmittedFirstSegment: Bool = false

  func resetSegment(atDts dts90k: Int64) {
    currentSegment.removeAll(keepingCapacity: true)
    currentSegmentStartDts = dts90k
    currentSegment.append(makePatPacket())
    currentSegment.append(makePmtPacket())
  }

  func feedFlvTag(tagType: UInt8, dtsMs: Int64, body: Data, onSegmentReady: (Data, Double) -> Void) {
    guard body.count >= 2 else { return }

    if tagType == 8 {
      let soundFmt = (body[0] >> 4) & 0x0F
      guard soundFmt == 10 else { return } // AAC
      let pktType = body[1]
      if pktType == 0, body.count >= 4 {
        let b0 = body[2], b1 = body[3]
        let objType = Int((b0 >> 3) & 0x1F)
        adtsFreqIdx = Int(((b0 & 0x07) << 1) | ((b1 >> 7) & 0x01))
        adtsChanCfg = Int((b1 >> 3) & 0x0F)
        if adtsChanCfg == 0 { adtsChanCfg = 2 }
        adtsProfile = (objType == 5 || objType == 29) ? 1 : max(0, min(3, objType - 1))
        hasAudioConfig = true
      } else if pktType == 1, hasAudioConfig, body.count > 2, currentSegmentStartDts >= 0, lastVideoRawDtsMs >= 0 {
        // Normalize audio PTS monotonically and keep it locked within 1.0s of normalizedVideoDts90k
        // (Douyu/Huya SCDN nodes often send stale sequence header timestamps or 31,900,000 ms DTS jumps)
        if lastAudioRawDtsMs < 0 {
          lastAudioRawDtsMs = dtsMs
          normalizedAudioPts90k = normalizedVideoDts90k
        } else {
          var aDeltaMs = dtsMs - lastAudioRawDtsMs
          if aDeltaMs <= 0 || aDeltaMs > 800 {
            aDeltaMs = 21
          }
          lastAudioRawDtsMs = dtsMs
          normalizedAudioPts90k += aDeltaMs * 90
          if abs(normalizedAudioPts90k - normalizedVideoDts90k) > 90_000 {
            normalizedAudioPts90k = normalizedVideoDts90k
          }
        }
        let relDts90k = max(currentSegmentStartDts, normalizedAudioPts90k)
        let rawAac = body.subdata(in: 2..<body.count)
        let frameLen = rawAac.count + 7
        var adts = Data(count: 7)
        adts[0] = 0xFF
        adts[1] = 0xF1
        adts[2] = UInt8(((adtsProfile & 0x03) << 6) | ((adtsFreqIdx & 0x0F) << 2) | ((adtsChanCfg >> 2) & 0x01))
        adts[3] = UInt8(((adtsChanCfg & 0x03) << 6) | ((frameLen >> 11) & 0x03))
        adts[4] = UInt8((frameLen >> 3) & 0xFF)
        adts[5] = UInt8(((frameLen & 0x07) << 5) | 0x1F)
        adts[6] = 0xFC
        var payload = adts
        payload.append(rawAac)
        let pes = makePesPacket(streamId: 0xC0, payload: payload, pts: relDts90k, dts: nil)
        packetizeIntoTs(pid: 0x0101, pes: pes, pcr: nil, isKeyframe: false, cc: &audioCC, into: &currentSegment)
      }
    } else if tagType == 9 {
      let frameType = (body[0] >> 4) & 0x0F
      let codecId = body[0] & 0x0F
      guard codecId == 7, body.count >= 5 else { return } // H.264 / AVC
      let pktType = body[1]
      var cts = (Int(body[2]) << 16) | (Int(body[3]) << 8) | Int(body[4])
      if (cts & 0x800000) != 0 { cts -= 0x1000000 }

      if pktType == 0, body.count >= 11 {
        nalLengthSize = Int(body[9] & 0x03) + 1
        var pos = 10
        var annexB = Data()
        let numSps = Int(body[pos] & 0x1F)
        pos += 1
        for _ in 0..<numSps {
          guard pos + 2 <= body.count else { break }
          let spsLen = (Int(body[pos]) << 8) | Int(body[pos + 1])
          pos += 2
          guard pos + spsLen <= body.count else { break }
          annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
          annexB.append(body.subdata(in: pos..<(pos + spsLen)))
          pos += spsLen
        }
        if pos < body.count {
          let numPps = Int(body[pos])
          pos += 1
          for _ in 0..<numPps {
            guard pos + 2 <= body.count else { break }
            let ppsLen = (Int(body[pos]) << 8) | Int(body[pos + 1])
            pos += 2
            guard pos + ppsLen <= body.count else { break }
            annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            annexB.append(body.subdata(in: pos..<(pos + ppsLen)))
            pos += ppsLen
          }
        }
        if !annexB.isEmpty {
          spsPpsAnnexB = annexB
        }
      } else if pktType == 1, body.count > 5, !spsPpsAnnexB.isEmpty {
        let isKeyframe = (frameType == 1)
        // Normalize video DTS via bounded frame-to-frame deltas so any 31,900,000 ms SCDN timestamp jump
        // or timestamp wraparound is clamped to a clean 40ms (25fps) increment!
        if lastVideoRawDtsMs < 0 {
          guard isKeyframe else { return }
          lastVideoRawDtsMs = dtsMs
          normalizedVideoDts90k = 90_000
        } else {
          var vDeltaMs = dtsMs - lastVideoRawDtsMs
          if vDeltaMs <= 0 || vDeltaMs > 1200 {
            vDeltaMs = 40
          }
          lastVideoRawDtsMs = dtsMs
          normalizedVideoDts90k += vDeltaMs * 90
        }
        let clampedCts = max(-500, min(1500, cts))
        let relDts90k = normalizedVideoDts90k
        let relPts90k = max(0, relDts90k + Int64(clampedCts) * 90)

        if currentSegmentStartDts < 0 {
          guard isKeyframe else { return }
          resetSegment(atDts: relDts90k)
        } else {
          let durSec = Double(relDts90k - currentSegmentStartDts) / 90_000.0
          // Emit the first two TS segments at ~1.0s each so `/flv_live.m3u8` has >= 2 segments ready within ~2.0s
          // (tvOS AVPlayer requires >= 2 segments in a live HLS playlist before entering `.readyToPlay`),
          // and subsequent segments at ~1.6s even when Douyu/Huya uses 8s–10s GOPs.
          let targetSegDur = hasEmittedFirstSegment ? 1.6 : 1.0
          if ((isKeyframe && durSec >= 0.85) || durSec >= targetSegDur) && !currentSegment.isEmpty {
            hasEmittedFirstSegment = true
            onSegmentReady(currentSegment, max(0.5, min(durSec, 6.0)))
            resetSegment(atDts: relDts90k)
          }
        }
        guard currentSegmentStartDts >= 0 else { return }

        var annexB = Data([0x00, 0x00, 0x00, 0x01, 0x09, 0xF0]) // H.264 AUD
        if isKeyframe || currentSegment.count <= 376 {
          annexB.append(spsPpsAnnexB)
        }
        var pos = 5
        var hasVideoNalu = false
        while pos + nalLengthSize <= body.count {
          var naluLen = 0
          for i in 0..<nalLengthSize {
            naluLen = (naluLen << 8) | Int(body[pos + i])
          }
          pos += nalLengthSize
          guard naluLen > 0, pos + naluLen <= body.count else { break }
          let naluType = body[pos] & 0x1F
          if naluType != 9 {
            annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
            annexB.append(body.subdata(in: pos..<(pos + naluLen)))
            hasVideoNalu = true
          }
          pos += naluLen
        }
        guard hasVideoNalu else { return }
        let pes = makePesPacket(streamId: 0xE0, payload: annexB, pts: relPts90k, dts: relDts90k)
        packetizeIntoTs(pid: 0x0100, pes: pes, pcr: relDts90k, isKeyframe: isKeyframe, cc: &videoCC, into: &currentSegment)
      }
    }
  }

  private func makePesPacket(streamId: UInt8, payload: Data, pts: Int64, dts: Int64?) -> Data {
    let hasDts = (dts != nil && dts! != pts)
    let ptsDtsFlags: UInt8 = hasDts ? 0xC0 : 0x80
    let headerDataLen: UInt8 = hasDts ? 10 : 5
    let totalPesLen = Int(headerDataLen) + 3 + payload.count
    let pesPacketLen: UInt16 = (streamId == 0xE0 || totalPesLen > 65535) ? 0 : UInt16(totalPesLen)

    var out = Data(capacity: 9 + Int(headerDataLen) + payload.count)
    out.append(contentsOf: [0x00, 0x00, 0x01, streamId])
    out.append(UInt8((pesPacketLen >> 8) & 0xFF))
    out.append(UInt8(pesPacketLen & 0xFF))
    out.append(0x80)
    out.append(ptsDtsFlags)
    out.append(headerDataLen)
    out.append(encodeTimestamp(prefix: hasDts ? 0x30 : 0x20, ts: pts))
    if let d = dts, hasDts {
      out.append(encodeTimestamp(prefix: 0x10, ts: d))
    }
    out.append(payload)
    return out
  }

  private func encodeTimestamp(prefix: UInt8, ts: Int64) -> Data {
    let v = UInt64(ts) & 0x1FFFFFFFF
    var b = Data(count: 5)
    b[0] = prefix | UInt8(((v >> 30) & 0x07) << 1) | 0x01
    b[1] = UInt8((v >> 22) & 0xFF)
    b[2] = UInt8(((v >> 15) & 0x7F) << 1) | 0x01
    b[3] = UInt8((v >> 7) & 0xFF)
    b[4] = UInt8((v & 0x7F) << 1) | 0x01
    return b
  }

  private func packetizeIntoTs(pid: UInt16, pes: Data, pcr: Int64?, isKeyframe: Bool, cc: inout UInt8, into out: inout Data) {
    var offset = 0
    var first = true
    while offset < pes.count {
      var pkt = Data(repeating: 0xFF, count: 188)
      pkt[0] = 0x47
      pkt[1] = (first ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
      pkt[2] = UInt8(pid & 0xFF)

      var headerLen = 4
      var needAdaptation = false
      var adaptFlags: UInt8 = 0
      var pcrBytes: Data? = nil

      if first && (pcr != nil || isKeyframe) {
        needAdaptation = true
        if isKeyframe { adaptFlags |= 0x40 }
        if let pcrVal = pcr {
          adaptFlags |= 0x10
          var pb = Data(count: 6)
          let base = UInt64(max(0, pcrVal)) & 0x1FFFFFFFF
          pb[0] = UInt8((base >> 25) & 0xFF)
          pb[1] = UInt8((base >> 17) & 0xFF)
          pb[2] = UInt8((base >> 9) & 0xFF)
          pb[3] = UInt8((base >> 1) & 0xFF)
          pb[4] = UInt8(((base & 0x01) << 7) | 0x7E)
          pb[5] = 0x00
          pcrBytes = pb
        }
      }

      let minAdaptLen = needAdaptation ? (1 + (pcrBytes?.count ?? 0)) : 0
      let maxPayloadAfterMinAdapt = 188 - 4 - (needAdaptation ? (1 + minAdaptLen) : 0)
      let remainingPes = pes.count - offset

      if remainingPes < maxPayloadAfterMinAdapt {
        needAdaptation = true
        let targetPayload = remainingPes
        let totalAdaptField = 188 - 4 - targetPayload
        let adaptLen = totalAdaptField - 1
        pkt[3] = 0x30 | (cc & 0x0F)
        pkt[4] = UInt8(adaptLen)
        if adaptLen >= 1 {
          pkt[5] = adaptFlags
          if let pb = pcrBytes, adaptLen >= 1 + pb.count {
            pkt.replaceSubrange(6..<(6 + pb.count), with: pb)
          }
        }
        headerLen = 4 + totalAdaptField
      } else if needAdaptation {
        pkt[3] = 0x30 | (cc & 0x0F)
        pkt[4] = UInt8(minAdaptLen)
        pkt[5] = adaptFlags
        if let pb = pcrBytes {
          pkt.replaceSubrange(6..<(6 + pb.count), with: pb)
        }
        headerLen = 4 + 1 + minAdaptLen
      } else {
        pkt[3] = 0x10 | (cc & 0x0F)
        headerLen = 4
      }

      cc = (cc + 1) & 0x0F
      let copyLen = min(188 - headerLen, remainingPes)
      pkt.replaceSubrange(headerLen..<(headerLen + copyLen), with: pes.subdata(in: offset..<(offset + copyLen)))
      offset += copyLen
      first = false
      out.append(pkt)
    }
  }

  private func makePatPacket() -> Data {
    var pkt = Data(repeating: 0xFF, count: 188)
    pkt[0] = 0x47
    pkt[1] = 0x40
    pkt[2] = 0x00
    pkt[3] = 0x10 | (patCC & 0x0F)
    patCC = (patCC + 1) & 0x0F
    pkt[4] = 0x00
    let section: [UInt8] = [
      0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
      0x00, 0x01, 0xF0, 0x00
    ]
    let crc = crc32Mpeg2(section)
    pkt.replaceSubrange(5..<(5 + section.count), with: section)
    pkt[5 + section.count] = UInt8((crc >> 24) & 0xFF)
    pkt[6 + section.count] = UInt8((crc >> 16) & 0xFF)
    pkt[7 + section.count] = UInt8((crc >> 8) & 0xFF)
    pkt[8 + section.count] = UInt8(crc & 0xFF)
    return pkt
  }

  private func makePmtPacket() -> Data {
    var pkt = Data(repeating: 0xFF, count: 188)
    pkt[0] = 0x47
    pkt[1] = 0x50
    pkt[2] = 0x00
    pkt[3] = 0x10 | (pmtCC & 0x0F)
    pmtCC = (pmtCC + 1) & 0x0F
    pkt[4] = 0x00
    let section: [UInt8] = [
      0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
      0xE1, 0x00, 0xF0, 0x00,
      0x1B, 0xE1, 0x00, 0xF0, 0x00,
      0x0F, 0xE1, 0x01, 0xF0, 0x00
    ]
    let crc = crc32Mpeg2(section)
    pkt.replaceSubrange(5..<(5 + section.count), with: section)
    pkt[5 + section.count] = UInt8((crc >> 24) & 0xFF)
    pkt[6 + section.count] = UInt8((crc >> 16) & 0xFF)
    pkt[7 + section.count] = UInt8((crc >> 8) & 0xFF)
    pkt[8 + section.count] = UInt8(crc & 0xFF)
    return pkt
  }

  private func crc32Mpeg2(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFFFFFF
    for b in bytes {
      crc ^= UInt32(b) << 24
      for _ in 0..<8 {
        if (crc & 0x80000000) != 0 {
          crc = (crc << 1) ^ 0x04C11DB7
        } else {
          crc <<= 1
        }
      }
    }
    return crc
  }
}

final class TvLiveFlvSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var buffer = Data()
  private var cursor = 0
  private var headerSkipped = false
  private var remuxer = TvFlvToTsRemuxer()
  private var segments: [(seq: Int, dur: Double, data: Data)] = []
  private var nextSeq = 1
  private var task: URLSessionDataTask?
  private var session: URLSession?
  private var isStopped = false
  private var initialUrl: URL?
  private var initialHeaders: [String: String] = [:]
  private var fallbackUrl: URL?
  private var fallbackHeaders: [String: String] = [:]
  private var retryCount = 0

  func start(
    url: URL,
    headers: [String: String],
    fallbackUrl: URL? = nil,
    fallbackHeaders: [String: String] = [:]
  ) {
    lock.lock()
    self.initialUrl = url
    self.initialHeaders = headers
    self.fallbackUrl = fallbackUrl
    self.fallbackHeaders = fallbackHeaders
    self.retryCount = 0
    lock.unlock()
    launchRequest(url: url, headers: headers)
  }

  private func launchRequest(url: URL, headers: [String: String], forceDirect: Bool = false, forceProxy: Bool = false) {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = forceProxy ? 7.5 : 4.2
    cfg.timeoutIntervalForResource = 7200
    cfg.httpShouldSetCookies = true
    let urlLower = url.absoluteString.lowercased()
    let isDomesticCdn = !forceProxy && (
      forceDirect
      || TvLocalHlsProxyServer.isDomesticOrLocalUrl(urlLower)
      || urlLower.contains("douyucdn")
      || urlLower.contains("douyu")
      || urlLower.contains("huya.com")
      || urlLower.contains("msstatic.com")
      || urlLower.contains("yy.com")
      || urlLower.contains(".flv")
    )
    if forceProxy, let proxyDict = TvLocalProxyTunnelServer.shared.proxyConnectionDictionary(allowFallbackNode: true) {
      cfg.connectionProxyDictionary = proxyDict
    } else if !isDomesticCdn,
              TvLocalProxyTunnelServer.shared.isProxyActive,
              let proxyDict = TvLocalProxyTunnelServer.shared.proxyConnectionDictionary() {
      cfg.connectionProxyDictionary = proxyDict
    }
    let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    for (k, v) in headers where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if req.value(forHTTPHeaderField: "User-Agent") == nil {
      req.setValue("okHttp/Mod-1.5.0.0", forHTTPHeaderField: "User-Agent")
    }
    let t = sess.dataTask(with: req)
    lock.lock()
    guard !isStopped else {
      lock.unlock()
      sess.invalidateAndCancel()
      return
    }
    let oldTask = self.task
    let oldSess = self.session
    self.buffer.removeAll(keepingCapacity: true)
    self.cursor = 0
    self.headerSkipped = false
    self.remuxer = TvFlvToTsRemuxer()
    self.task = t
    self.session = sess
    lock.unlock()
    oldTask?.cancel()
    oldSess?.invalidateAndCancel()
    t.resume()
  }

  private func scheduleRetryLocked() {
    guard !isStopped, retryCount < 4 else { return }
    retryCount += 1
    let attempt = retryCount
    let hasDistinctFallback = (fallbackUrl != nil && fallbackUrl != initialUrl)
    // Attempt 1: If direct connection to initialUrl timed out (e.g. overseas SCDN IP 183.239.202.x:8080 unreachable from local ISP)
    // and we have a client proxy tunnel node available, immediately try initialUrl via the proxy tunnel (1:1 match with Flutter's LocalProxyTunnelBridge)!
    // Attempt 2: Try fallbackUrl (e.g. mursor.ottiptv.cc gateway) directly.
    // Attempt 3: Try fallbackUrl via proxy tunnel (which auto-switches to direct on 301/302 redirect to domestic CDN!).
    // Attempt 4: Final direct retry on initialUrl.
    let nextUrl: URL
    let nextHeaders: [String: String]
    let useProxy: Bool
    let useForceDirect: Bool

    switch attempt {
    case 1:
      if TvLocalProxyTunnelServer.shared.hasAvailableTunnelNode {
        nextUrl = initialUrl ?? fallbackUrl!
        nextHeaders = initialHeaders
        useProxy = true
        useForceDirect = false
      } else if hasDistinctFallback, let fb = fallbackUrl {
        nextUrl = fb
        nextHeaders = fallbackHeaders
        useProxy = false
        useForceDirect = true
      } else if let initUrl = initialUrl {
        nextUrl = initUrl
        nextHeaders = initialHeaders
        useProxy = false
        useForceDirect = true
      } else {
        return
      }
    case 2:
      if hasDistinctFallback, let fb = fallbackUrl {
        nextUrl = fb
        nextHeaders = fallbackHeaders
        useProxy = false
        useForceDirect = true
      } else if let initUrl = initialUrl {
        nextUrl = initUrl
        nextHeaders = initialHeaders
        useProxy = TvLocalProxyTunnelServer.shared.hasAvailableTunnelNode
        useForceDirect = !useProxy
      } else {
        return
      }
    case 3:
      if hasDistinctFallback, let fb = fallbackUrl, TvLocalProxyTunnelServer.shared.hasAvailableTunnelNode {
        nextUrl = fb
        nextHeaders = fallbackHeaders
        useProxy = true
        useForceDirect = false
      } else if let initUrl = initialUrl {
        nextUrl = initUrl
        nextHeaders = initialHeaders
        useProxy = false
        useForceDirect = true
      } else {
        return
      }
    default:
      guard let initUrl = initialUrl else { return }
      nextUrl = initUrl
      nextHeaders = initialHeaders
      useProxy = false
      useForceDirect = true
    }

    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { [weak self] in
      guard let self else { return }
      self.launchRequest(url: nextUrl, headers: nextHeaders, forceDirect: useForceDirect, forceProxy: useProxy)
    }
  }

  func stop() {
    lock.lock()
    isStopped = true
    let t = task
    let s = session
    task = nil
    session = nil
    segments.removeAll()
    buffer.removeAll()
    lock.unlock()
    t?.cancel()
    s?.invalidateAndCancel()
  }

  func snapshotSegments() -> [(seq: Int, dur: Double, data: Data)] {
    lock.lock()
    defer { lock.unlock() }
    return segments
  }

  func segmentData(seq: Int) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return segments.first(where: { $0.seq == seq })?.data
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    var req = request
    lock.lock()
    let hdrs = initialHeaders
    lock.unlock()
    for (k, v) in hdrs where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let redirectedHost = req.url?.host,
       let target = req.url {
      let rLower = target.absoluteString.lowercased()
      if TvLocalHlsProxyServer.isDomesticOrLocalUrl(rLower)
          || redirectedHost.lowercased().contains("douyucdn")
          || redirectedHost.lowercased().contains("huya.com")
          || redirectedHost.lowercased().contains("yy.com")
          || rLower.contains(".flv") {
        // Redirected from gateway (e.g. mursor.ottiptv.cc) to a domestic Douyu/Huya CDN stream:
        // update initialUrl to the resolved CDN URL and connect directly first (with automatic proxy fallback on retry)!
        completionHandler(nil)
        var followHeaders = hdrs
        if let cookie = response.value(forHTTPHeaderField: "Set-Cookie"), !cookie.isEmpty, followHeaders["Cookie"] == nil {
          followHeaders["Cookie"] = cookie
        }
        lock.lock()
        self.initialUrl = target
        self.initialHeaders = followHeaders
        self.retryCount = 0
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          self?.launchRequest(url: target, headers: followHeaders, forceDirect: true, forceProxy: false)
        }
        return
      }
    }
    completionHandler(req)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
      completionHandler(.cancel)
      lock.lock()
      if dataTask === self.task {
        scheduleRetryLocked()
      }
      lock.unlock()
      return
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard error != nil else { return }
    lock.lock()
    if task === self.task, segments.isEmpty {
      scheduleRetryLocked()
    }
    lock.unlock()
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
    lock.lock()
    defer { lock.unlock() }
    guard !isStopped, dataTask === self.task else { return }
    buffer.append(data)
    if !headerSkipped {
      if buffer.count - cursor >= 13 {
        guard buffer[cursor] == 0x46, buffer[cursor + 1] == 0x4C, buffer[cursor + 2] == 0x56 else {
          dataTask.cancel()
          scheduleRetryLocked()
          return
        }
        let h0 = Int(buffer[cursor + 5]) << 24
        let h1 = Int(buffer[cursor + 6]) << 16
        let h2 = Int(buffer[cursor + 7]) << 8
        let h3 = Int(buffer[cursor + 8])
        let headerOffset = h0 | h1 | h2 | h3
        if buffer.count - cursor >= headerOffset + 4 {
          cursor += headerOffset + 4
          headerSkipped = true
        }
      }
      if !headerSkipped { return }
    }
    while buffer.count - cursor >= 11 {
      let tagType = buffer[cursor]
      let dataSize = (Int(buffer[cursor + 1]) << 16) | (Int(buffer[cursor + 2]) << 8) | Int(buffer[cursor + 3])
      let totalNeeded = 11 + dataSize + 4
      if buffer.count - cursor < totalNeeded { break }
      let dtsLow = (Int(buffer[cursor + 4]) << 16) | (Int(buffer[cursor + 5]) << 8) | Int(buffer[cursor + 6])
      let dtsExt = Int(buffer[cursor + 7]) << 24
      let dtsMs = Int64(dtsLow | dtsExt)
      let body = buffer.subdata(in: (cursor + 11)..<(cursor + 11 + dataSize))
      cursor += totalNeeded
      remuxer.feedFlvTag(tagType: tagType, dtsMs: dtsMs, body: body) { segData, dur in
        let seq = self.nextSeq
        self.nextSeq += 1
        self.segments.append((seq: seq, dur: dur, data: segData))
        if self.segments.count > 12 {
          self.segments.removeFirst(self.segments.count - 12)
        }
      }
    }
    if cursor > 262144 {
      buffer.removeSubrange(0..<cursor)
      cursor = 0
    }
  }
}

final class TvContinuousStreamSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
  static let shared = TvContinuousStreamSessionDelegate()

  enum Mode {
    case headerProbe(
      maxBytes: Int,
      continuation: CheckedContinuation<(Data, HTTPURLResponse)?, Error>
    )
    case rangeBlock(
      startOffset: Int64,
      expectedBytes: Int,
      continuation: CheckedContinuation<Data?, Never>
    )
    case multiBlockStream(
      startOffset: Int64,
      sliceLengths: [Int],
      onSliceReady: @Sendable (Int, Data) -> Bool,
      continuation: CheckedContinuation<Int, Never>
    )
    case fullSegment(
      continuation: CheckedContinuation<Data?, Never>
    )
    case continuousRange(
      conn: NWConnection,
      continuation: CheckedContinuation<Bool, Never>
    )
    case passthrough(
      conn: NWConnection,
      isHead: Bool,
      continuation: CheckedContinuation<Bool, Never>
    )
  }

  private final class TaskContext: @unchecked Sendable {
    var mode: Mode
    var buffer = Data()
    var httpResponse: HTTPURLResponse?
    var mergedCookieHeader: String = ""
    var headersSent = false
    var pendingSendBytes: Int = 0
    var isSuspended = false
    var isFinished = false
    var didTransferAnyBytes = false
    var emittedSliceCount: Int = 0
    var isExtractingSlices = false
    var pendingCompletion = false

    init(mode: Mode) {
      self.mode = mode
    }
  }

  private struct SessionTaskKey: Hashable {
    let sessionId: ObjectIdentifier
    let taskId: Int
  }

  private let lock = NSLock()
  private var contexts: [SessionTaskKey: TaskContext] = [:]
  private var recentRedirectCookiesByUrl: [String: String] = [:]

  func consumeRedirectCookie(for urlStr: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return recentRedirectCookiesByUrl[urlStr]
  }

  func readHeaderPrefix(
    request: URLRequest,
    session: URLSession,
    maxBytes: Int = 524288
  ) async throws -> (Data, HTTPURLResponse)? {
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, HTTPURLResponse)?, Error>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(mode: .headerProbe(maxBytes: maxBytes, continuation: cont))
        ctx.buffer.reserveCapacity(min(maxBytes, 524288))
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  func fetchRangeBlock(
    request: URLRequest,
    session: URLSession,
    startOffset: Int64,
    expectedBytes: Int
  ) async -> Data? {
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(
          mode: .rangeBlock(
            startOffset: startOffset,
            expectedBytes: expectedBytes,
            continuation: cont
          )
        )
        ctx.buffer.reserveCapacity(min(expectedBytes, 4_194_304))
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  /// Streams a contiguous 16-block (`64 MB`) range over a single HTTP request and emits each `4 MB` block via `onSliceReady`
  /// the instant its bytes arrive in `didReceive data`, eliminating per-block TCP reconnects and avoiding 115 CDN's `c=2` (`115 pmt X-2`) HTTP 403 limit!
  func streamMultiBlockRange(
    request: URLRequest,
    session: URLSession,
    startOffset: Int64,
    sliceLengths: [Int],
    onSliceReady: @escaping @Sendable (Int, Data) -> Bool
  ) async -> Int {
    guard !sliceLengths.isEmpty else { return 0 }
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Int, Never>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(
          mode: .multiBlockStream(
            startOffset: startOffset,
            sliceLengths: sliceLengths,
            onSliceReady: onSliceReady,
            continuation: cont
          )
        )
        ctx.buffer.reserveCapacity(min(sliceLengths[0] + 262_144, 4_456_448))
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  func fetchSegmentData(
    request: URLRequest,
    session: URLSession
  ) async -> Data? {
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(mode: .fullSegment(continuation: cont))
        ctx.buffer.reserveCapacity(1_048_576)
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  func streamRangeToConnection(
    conn: NWConnection,
    request: URLRequest,
    session: URLSession
  ) async -> Bool {
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(mode: .continuousRange(conn: conn, continuation: cont))
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  func streamPassthroughToConnection(
    conn: NWConnection,
    request: URLRequest,
    session: URLSession,
    isHead: Bool
  ) async -> Bool {
    let taskBox = NSLock()
    var createdTask: URLSessionDataTask?
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
        let task = session.dataTask(with: request)
        let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
        let ctx = TaskContext(mode: .passthrough(conn: conn, isHead: isHead, continuation: cont))
        lock.lock()
        contexts[key] = ctx
        lock.unlock()
        taskBox.lock()
        createdTask = task
        taskBox.unlock()
        task.resume()
      }
    } onCancel: {
      taskBox.lock()
      let t = createdTask
      taskBox.unlock()
      t?.cancel()
    }
  }

  private func finishContext(
    key: SessionTaskKey,
    headerResult: Result<(Data, HTTPURLResponse)?, Error>? = nil,
    streamSuccess: Bool? = nil
  ) {
    lock.lock()
    guard let ctx = contexts.removeValue(forKey: key), !ctx.isFinished else {
      lock.unlock()
      return
    }
    ctx.isFinished = true
    lock.unlock()

    switch ctx.mode {
    case .headerProbe(_, let cont):
      if let res = headerResult {
        cont.resume(with: res)
      } else if let http = ctx.httpResponse, !ctx.buffer.isEmpty {
        cont.resume(returning: (ctx.buffer, http))
      } else {
        cont.resume(returning: nil)
      }
    case .rangeBlock(_, let expectedBytes, let cont):
      if ctx.buffer.count == expectedBytes {
        cont.resume(returning: ctx.buffer)
      } else {
        cont.resume(returning: nil)
      }
    case .multiBlockStream(_, _, _, let cont):
      cont.resume(returning: ctx.emittedSliceCount)
    case .fullSegment(let cont):
      if !ctx.buffer.isEmpty {
        cont.resume(returning: ctx.buffer)
      } else {
        cont.resume(returning: nil)
      }
    case .continuousRange(_, let cont):
      cont.resume(returning: streamSuccess ?? ctx.didTransferAnyBytes)
    case .passthrough(let conn, _, let cont):
      conn.cancel()
      cont.resume(returning: streamSuccess ?? ctx.headersSent)
    }
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
    var redirected = request
    if let orig = task.originalRequest {
      // Unconditionally preserve User-Agent (e.g. 115Browser/AList UA), Range, and Accept-Encoding across cross-domain 301/302 redirects!
      for headerName in ["User-Agent", "Range", "Accept-Encoding"] {
        if let val = orig.value(forHTTPHeaderField: headerName), !val.isEmpty {
          redirected.setValue(val, forHTTPHeaderField: headerName)
        }
      }
      var mergedCookie = orig.value(forHTTPHeaderField: "Cookie") ?? ""
      if let sc = response.value(forHTTPHeaderField: "Set-Cookie") ?? response.value(forHTTPHeaderField: "set-cookie"),
         let firstPair = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
         firstPair.contains("=") {
        if !mergedCookie.contains(firstPair) {
          mergedCookie = mergedCookie.isEmpty ? firstPair : "\(mergedCookie); \(firstPair)"
        }
      }
      if !mergedCookie.isEmpty {
        redirected.setValue(mergedCookie, forHTTPHeaderField: "Cookie")
        lock.lock()
        if let ctx = contexts[key] {
          ctx.mergedCookieHeader = mergedCookie
        }
        if recentRedirectCookiesByUrl.count > 64 {
          recentRedirectCookiesByUrl.removeAll(keepingCapacity: true)
        }
        if let origUrlStr = orig.url?.absoluteString {
          recentRedirectCookiesByUrl[origUrlStr] = mergedCookie
        }
        if let destUrlStr = request.url?.absoluteString {
          recentRedirectCookiesByUrl[destUrlStr] = mergedCookie
        }
        lock.unlock()
      }
      if let origReferer = orig.value(forHTTPHeaderField: "Referer"), !origReferer.isEmpty {
        redirected.setValue(origReferer, forHTTPHeaderField: "Referer")
      }
    }
    completionHandler(redirected)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: dataTask.taskIdentifier)
    lock.lock()
    guard let ctx = contexts[key], !ctx.isFinished else {
      lock.unlock()
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      lock.unlock()
      finishContext(key: key, headerResult: .success(nil), streamSuccess: false)
      completionHandler(.cancel)
      return
    }
    ctx.httpResponse = http
    if let sc = http.value(forHTTPHeaderField: "Set-Cookie") ?? http.value(forHTTPHeaderField: "set-cookie"),
       let firstPair = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
       firstPair.contains("=") {
      var merged = ctx.mergedCookieHeader.isEmpty
        ? (dataTask.originalRequest?.value(forHTTPHeaderField: "Cookie") ?? "")
        : ctx.mergedCookieHeader
      if !merged.contains(firstPair) {
        merged = merged.isEmpty ? firstPair : "\(merged); \(firstPair)"
      }
      ctx.mergedCookieHeader = merged
      if let uStr = http.url?.absoluteString {
        recentRedirectCookiesByUrl[uStr] = merged
      }
    }

    switch ctx.mode {
    case .headerProbe(let maxBytes, _):
      if http.statusCode == 200 && (http.expectedContentLength < 0 || http.expectedContentLength > Int64(maxBytes)) {
        lock.unlock()
        finishContext(
          key: key,
          headerResult: .failure(NSError(domain: "TvMediaHeader", code: -200, userInfo: nil))
        )
        completionHandler(.cancel)
        return
      }
      let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? http.value(forHTTPHeaderField: "content-range") ?? ""
      guard http.statusCode == 206 || http.statusCode == 200,
            http.statusCode != 206 || contentRange.lowercased().hasPrefix("bytes 0-") else {
        lock.unlock()
        finishContext(key: key, headerResult: .success(nil))
        completionHandler(.cancel)
        return
      }
      lock.unlock()
      completionHandler(.allow)

    case .rangeBlock(let startOffset, _, _), .multiBlockStream(let startOffset, _, _, _):
      let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? http.value(forHTTPHeaderField: "content-range") ?? ""
      guard http.statusCode == 206,
            contentRange.isEmpty || contentRange.lowercased().hasPrefix("bytes \(startOffset)-") else {
        lock.unlock()
        finishContext(key: key)
        completionHandler(.cancel)
        return
      }
      lock.unlock()
      completionHandler(.allow)

    case .fullSegment:
      guard (200..<300).contains(http.statusCode) else {
        lock.unlock()
        finishContext(key: key)
        completionHandler(.cancel)
        return
      }
      lock.unlock()
      completionHandler(.allow)

    case .continuousRange:
      guard http.statusCode == 206 || http.statusCode == 200 else {
        lock.unlock()
        finishContext(key: key, streamSuccess: false)
        completionHandler(.cancel)
        return
      }
      lock.unlock()
      completionHandler(.allow)

    case .passthrough(let conn, let isHead, _):
      guard (200...299).contains(http.statusCode) || http.statusCode == 416 else {
        lock.unlock()
        finishContext(key: key, streamSuccess: false)
        completionHandler(.cancel)
        return
      }
      var headers = ["HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))"]
      for name in ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"] {
        if let value = http.value(forHTTPHeaderField: name) {
          headers.append("\(name): \(value)")
        }
      }
      headers.append("Connection: close")
      let encoded = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
      ctx.headersSent = true
      lock.unlock()
      conn.send(content: encoded, completion: .contentProcessed { [weak self] err in
        if err != nil || isHead {
          dataTask.cancel()
          self?.finishContext(key: key, streamSuccess: err == nil)
        }
      })
      if isHead {
        completionHandler(.cancel)
      } else {
        completionHandler(.allow)
      }
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard !data.isEmpty else { return }
    let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: dataTask.taskIdentifier)
    TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)

    lock.lock()
    guard let ctx = contexts[key], !ctx.isFinished else {
      lock.unlock()
      dataTask.cancel()
      return
    }

    switch ctx.mode {
    case .headerProbe(let maxBytes, _):
      let remaining = maxBytes - ctx.buffer.count
      if remaining > 0 {
        if data.count <= remaining {
          ctx.buffer.append(data)
        } else {
          ctx.buffer.append(data.subdata(in: 0..<remaining))
        }
      }
      if ctx.buffer.count >= maxBytes, let http = ctx.httpResponse {
        // Cancel only if the server ignored our upper bound (`expectedContentLength > maxBytes` or `statusCode == 200`);
        // for an exact `HTTP 206` (`expectedContentLength == maxBytes`), let `didCompleteWithError` fire 0ms later so the warm TCP socket stays in the Keep-Alive pool!
        if http.statusCode == 200 || http.expectedContentLength < 0 || http.expectedContentLength > Int64(maxBytes) {
          let finalData = ctx.buffer
          lock.unlock()
          dataTask.cancel()
          finishContext(key: key, headerResult: .success((finalData, http)))
          return
        }
      }
      lock.unlock()

    case .rangeBlock(_, let expectedBytes, _):
      let remaining = expectedBytes - ctx.buffer.count
      let overflowed = data.count > remaining
      if remaining > 0 {
        if !overflowed {
          ctx.buffer.append(data)
        } else {
          ctx.buffer.append(data.subdata(in: 0..<remaining))
        }
      }
      let openEndedResponse: Bool = {
        guard let http = ctx.httpResponse else { return false }
        return http.expectedContentLength < 0 || http.expectedContentLength > Int64(expectedBytes)
      }()
      if overflowed || (ctx.buffer.count >= expectedBytes && openEndedResponse) {
        lock.unlock()
        dataTask.cancel()
        finishContext(key: key)
        return
      }
      // For exact HTTP 206 Range blocks (`expectedContentLength == expectedBytes`), let `didCompleteWithError` fire 0ms later
      // so CFNetwork marks the warm high-cwnd TCP socket as idle in the Keep-Alive pool BEFORE the worker launches its next Range request!
      lock.unlock()

    case .multiBlockStream(_, let sliceLengths, let onSliceReady, _):
      ctx.buffer.append(data)
      if ctx.isExtractingSlices {
        lock.unlock()
        return
      }
      ctx.isExtractingSlices = true
      while ctx.emittedSliceCount < sliceLengths.count {
        let need = sliceLengths[ctx.emittedSliceCount]
        if ctx.buffer.count < need {
          break
        }
        let slice = Data(ctx.buffer.prefix(need))
        ctx.buffer.removeSubrange(0..<need)
        let idx = ctx.emittedSliceCount
        ctx.emittedSliceCount += 1
        let reachedAll = ctx.emittedSliceCount >= sliceLengths.count
        lock.unlock()
        let keepGoing = onSliceReady(idx, slice)
        if !keepGoing {
          dataTask.cancel()
          finishContext(key: key)
          return
        }
        if reachedAll {
          finishContext(key: key)
          return
        }
        lock.lock()
        guard let stillActive = contexts[key], !stillActive.isFinished else {
          lock.unlock()
          return
        }
      }
      ctx.isExtractingSlices = false
      let shouldFinishNow = ctx.pendingCompletion || ctx.emittedSliceCount >= sliceLengths.count
      lock.unlock()
      if shouldFinishNow {
        finishContext(key: key)
      }

    case .fullSegment:
      ctx.buffer.append(data)
      lock.unlock()

    case .continuousRange(let conn, _), .passthrough(let conn, _, _):
      ctx.didTransferAnyBytes = true
      ctx.pendingSendBytes += data.count
      if ctx.pendingSendBytes > 6 * 1024 * 1024 && !ctx.isSuspended {
        ctx.isSuspended = true
        dataTask.suspend()
      }
      lock.unlock()

      conn.send(content: data, completion: .contentProcessed { [weak self] err in
        guard let self else { return }
        if err != nil {
          dataTask.cancel()
          self.finishContext(key: key, streamSuccess: false)
          return
        }
        self.lock.lock()
        if let activeCtx = self.contexts[key], !activeCtx.isFinished {
          activeCtx.pendingSendBytes = max(0, activeCtx.pendingSendBytes - data.count)
          if activeCtx.isSuspended && activeCtx.pendingSendBytes < 3 * 1024 * 1024 {
            activeCtx.isSuspended = false
            self.lock.unlock()
            dataTask.resume()
            return
          }
        }
        self.lock.unlock()
      })
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let key = SessionTaskKey(sessionId: ObjectIdentifier(session), taskId: task.taskIdentifier)
    lock.lock()
    guard let ctx = contexts[key], !ctx.isFinished else {
      lock.unlock()
      return
    }
    if ctx.isExtractingSlices {
      ctx.pendingCompletion = true
      lock.unlock()
      return
    }
    let http = ctx.httpResponse
    let buf = ctx.buffer
    let didTransfer = ctx.didTransferAnyBytes
    lock.unlock()

    switch ctx.mode {
    case .headerProbe:
      if let http, !buf.isEmpty {
        finishContext(key: key, headerResult: .success((buf, http)))
      } else {
        finishContext(key: key, headerResult: .success(nil))
      }
    case .rangeBlock, .multiBlockStream, .fullSegment:
      finishContext(key: key)
    case .continuousRange:
      finishContext(key: key, streamSuccess: error == nil && didTransfer)
    case .passthrough:
      finishContext(key: key, streamSuccess: error == nil || didTransfer)
    }
  }
}

final class TvLocalHlsProxyServer: @unchecked Sendable {
  static let shared = TvLocalHlsProxyServer()

  private var listener: NWListener?
  private(set) var port: UInt16 = 0
  private let queue = DispatchQueue(label: "tv.liuguang.hls.proxy", qos: .userInitiated, attributes: .concurrent)
  private let store = TvHlsSegmentCacheActor()
  private let directUrlSession: URLSession
  private let directStreamSession: URLSession
  // 16 independent ephemeral URLSession instances so HTTP/2 (`h2`) CDNs (AList / 115 / Aliyun / Quark / Baidu)
  // are physically forced to open 16 separate TCP sockets instead of coalescing onto 1 single 10 MB/s HTTP/2 connection!
  private let directStreamSessionPool: [URLSession]
  private var cachedProxyUrlSession: URLSession? = nil
  private var cachedProxyPort: UInt16 = 0
  private var cachedProxyRevision: UInt64 = 0
  private let sessionLock = NSLock()
  private let flvLock = NSLock()
  private var activeFlvSession: TvLiveFlvSession? = nil
  private var activeFlvGeneration: Int = 0
  private let tgLock = NSLock()
  private var tgHeadersByUrl: [String: [String: String]] = [:]
  private var tgHeaderOrder: [String] = []
  private var tgForceDirectUrls = Set<String>()
  private var tgResolvedCdnUrlByUrl: [String: URL] = [:]
  private var tgFallbackUrlByUrl: [String: URL] = [:]
  private var tgPlaybackReaderByUrl: [String: UUID] = [:]
  private var tgActiveReadersByUrl: [String: [UUID: (blockIndex: Int64, updatedAt: Date)]] = [:]
  private var tgRangeUnsupported = Set<String>()
  private var tgPassthroughTasks: [String: [UUID: Task<Bool, Never>]] = [:]
  private var tgVideoMetaCache: [String: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)] = [:]
  private var tgMetaOrder: [String] = []
  private var tgMetaInFlight: [String: Task<(totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?, Never>] = [:]
  private final class TgBlockWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var value: Data? = nil
    private var continuations: [CheckedContinuation<Data?, Never>] = []
    var batchTask: Task<Void, Never>? = nil
    let batchId: UUID
    let blockIndex: Int64

    init(blockIndex: Int64, batchId: UUID) {
      self.blockIndex = blockIndex
      self.batchId = batchId
    }

    func wait() async -> Data? {
      await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
        lock.lock()
        if resolved {
          let v = value
          lock.unlock()
          cont.resume(returning: v)
        } else {
          continuations.append(cont)
          lock.unlock()
        }
      }
    }

    func resolve(_ data: Data?) {
      lock.lock()
      guard !resolved else {
        lock.unlock()
        return
      }
      resolved = true
      value = data
      let list = continuations
      continuations.removeAll()
      lock.unlock()
      for c in list {
        c.resume(returning: data)
      }
    }
  }

  private static let tgBlockSize: Int64 = 4_194_304 // 4 MB block slice size
  static var engineBlockSize: Int64 { tgBlockSize }
  private static let tgMaxCachedBlocks: Int = 160 // 160 x 4 MB = 640 MB shared in-memory ring cache on Apple TV 4K (safe 256 MB headroom above 96-block lookahead!)
  private static let tgBatchBlocksPerStream: Int64 = 16 // 16 x 4 MB = 64 MB continuous stream per HTTP request (zero per-block reconnect overhead!)
  private static let tgMaxConcurrentPrefetchPerUrl = 4
  private static let tgDomesticConcurrentPrefetchPerUrl = 4
  private static let tgLookaheadBlocks = 96 // 96 x 4 MB = 384 MB continuous forward lookahead window (always fits inside 640 MB ring cache with 64-block eviction margin!)
  private var tgBlockCache: [String: Data] = [:]
  private var tgBlockOrder: [String] = []
  private var tgInFlightBlocks: [String: Task<Data?, Never>] = [:]
  private var tgInFlightWaiters: [String: TgBlockWaiter] = [:]
  private var tgInFlightIsPrefetch: [String: Bool] = [:]
  private var tgActivePrefetchCountByUrl: [String: Int] = [:]
  private var tgActiveBatchIdsByUrl: [String: Set<UUID>] = [:]
  private var tgPreferDirectByUrl: [String: Date] = [:]
  private var tgPlayheadBlockByUrl: [String: Int64] = [:]
  private var tgTailProbeBlockByUrl: [String: Int64] = [:]
  private var tgLastAccessByUrl: [String: Date] = [:]
  private var tgActiveBackgroundUrl: String = ""

  /// Respects 115 CDN's signed ticket concurrency parameter (`&c=2` -> `{"status":403,"message":"115 pmt 3-2"}`)
  /// so we NEVER exceed the CDN's per-ticket connection permit limit while streaming 64 MB continuous multi-block batches at full 1 Gbps speed!
  private func maxPrefetchWorkers(for targetUrl: String) -> Int {
    tgLock.lock()
    let resolvedStr = tgResolvedCdnUrlByUrl[targetUrl]?.absoluteString ?? ""
    tgLock.unlock()
    for candidate in [resolvedStr, targetUrl] where !candidate.isEmpty {
      let lower = candidate.lowercased()
      if let comp = URLComponents(string: candidate),
         let cStr = comp.queryItems?.first(where: { $0.name == "c" })?.value,
         let cVal = Int(cStr), (1...8).contains(cVal) {
        return cVal
      }
      if lower.contains("115cdn") || lower.contains("115.com") || lower.contains("115vod") || lower.contains("anxia.com") {
        return 2
      }
    }
    if isForceDirectTarget(targetUrl) || Self.isDomesticOrLocalUrl(targetUrl) {
      return Self.tgDomesticConcurrentPrefetchPerUrl
    }
    return Self.tgMaxConcurrentPrefetchPerUrl
  }

  private var urlSession: URLSession {
    let isProxyActive = TvLocalProxyTunnelServer.shared.isProxyActive
    let curPort = TvLocalProxyTunnelServer.shared.port
    let curRev = TvLocalProxyTunnelServer.shared.configRevision
    sessionLock.lock()
    defer { sessionLock.unlock() }
    guard isProxyActive else {
      cachedProxyUrlSession?.finishTasksAndInvalidate()
      cachedProxyUrlSession = nil
      return directUrlSession
    }
    if let existing = cachedProxyUrlSession, cachedProxyPort == curPort, cachedProxyRevision == curRev {
      return existing
    }
    cachedProxyUrlSession?.finishTasksAndInvalidate()
    let fresh = TvLocalProxyTunnelServer.shared.makeProxiedUrlSession(timeoutRequest: 15, timeoutResource: 180)
    cachedProxyUrlSession = fresh
    cachedProxyPort = curPort
    cachedProxyRevision = curRev
    return fresh
  }

  nonisolated static func isDomesticOrLocalUrl(_ urlStr: String) -> Bool {
    let lower = urlStr.lowercased()
    return lower.contains("115.com")
      || lower.contains("115cdn")
      || lower.contains("115vod")
      || lower.contains("anxia.com")
      || lower.contains("baidupcs")
      || lower.contains("baidu.com")
      || lower.contains("aliyundrive")
      || lower.contains("alipan")
      || lower.contains("quark.cn")
      || lower.contains("uc.cn")
      || lower.contains("189.cn")
      || lower.contains("ctyun")
      || lower.contains("139.com")
      || lower.contains("weiyun")
      || lower.contains("xunlei")
      || lower.contains("pikpak")
      || lower.contains("://192.168.")
      || lower.contains("://10.")
      || lower.contains("://172.")
      || lower.contains("://100.")
      || lower.contains("://127.0.0.1")
      || lower.contains("://localhost")
      || lower.contains(".local")
      || lower.contains(".lan")
  }

  /// Domestic cloud drives (115 / Baidu / Aliyun / Quark / 189) and local LAN storage (AList / WebDAV) bind download tickets to domestic/local IP
  /// and must bypass the overseas proxy tunnel (`directUrlSession`).
  private func preferredSession(for targetUrl: String) -> URLSession {
    if Self.isDomesticOrLocalUrl(targetUrl) || isForceDirectTarget(targetUrl) {
      return directUrlSession
    }
    return urlSession
  }

  private func isForceDirectTarget(_ targetUrl: String) -> Bool {
    tgLock.lock()
    defer { tgLock.unlock() }
    return tgForceDirectUrls.contains(targetUrl)
  }

  private init() {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 18
    cfg.timeoutIntervalForResource = 180
    cfg.httpMaximumConnectionsPerHost = 64
    cfg.httpShouldSetCookies = false
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    self.directUrlSession = URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)

    var pool: [URLSession] = []
    pool.reserveCapacity(16)
    for _ in 0..<16 {
      let streamCfg = URLSessionConfiguration.ephemeral
      streamCfg.timeoutIntervalForRequest = 25
      streamCfg.timeoutIntervalForResource = 28800
      streamCfg.httpMaximumConnectionsPerHost = 64
      streamCfg.httpShouldSetCookies = false
      streamCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
      streamCfg.networkServiceType = .avStreaming
      pool.append(
        URLSession(
          configuration: streamCfg,
          delegate: TvContinuousStreamSessionDelegate.shared,
          delegateQueue: nil
        )
      )
    }
    self.directStreamSessionPool = pool
    self.directStreamSession = pool[0]
    startListenerIfNeeded()
  }

  private func directStreamSession(forSlot slot: Int64) -> URLSession {
    let count = directStreamSessionPool.count
    guard count > 0 else { return directStreamSession }
    let idx = Int(UInt64(bitPattern: slot) % UInt64(count))
    return directStreamSessionPool[idx]
  }

  private func startListenerIfNeeded() {
    if let existing = listener {
      if case .ready = existing.state, port > 0 {
        return
      }
      existing.cancel()
      listener = nil
      port = 0
    }
    do {
      let nwListener = try NWListener(using: .tcp, on: .any)
      nwListener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          if let p = nwListener.port?.rawValue, p > 0 {
            self?.port = p
          }
        case .failed, .cancelled:
          self?.port = 0
          self?.listener = nil
        default:
          break
        }
      }
      nwListener.newConnectionHandler = { [weak self] conn in
        self?.handleConnection(conn)
      }
      nwListener.start(queue: queue)
      self.listener = nwListener
    } catch {}
  }

  func handleEnterBackground() {
    stopActiveFlvSession()
    listener?.cancel()
    listener = nil
    port = 0
    Task {
      _ = await store.configureSession(gatewayUrl: "", resolvedUrl: "", headers: [:])
    }
  }

  func handleEnterForeground() {
    TvLocalProxyTunnelServer.shared.handleEnterForeground()
    sessionLock.lock()
    cachedProxyUrlSession?.invalidateAndCancel()
    cachedProxyUrlSession = nil
    cachedProxyPort = 0
    cachedProxyRevision = 0
    sessionLock.unlock()

    directUrlSession.reset {}
    var waitersToResolve: [TgBlockWaiter] = []
    tgLock.lock()
    for (_, w) in tgInFlightWaiters {
      w.batchTask?.cancel()
      waitersToResolve.append(w)
    }
    tgInFlightWaiters.removeAll()
    for (_, task) in tgInFlightBlocks {
      task.cancel()
    }
    tgInFlightBlocks.removeAll()
    tgInFlightIsPrefetch.removeAll()
    tgActivePrefetchCountByUrl.removeAll()
    tgActiveBatchIdsByUrl.removeAll()
    for (_, task) in tgMetaInFlight {
      task.cancel()
    }
    tgMetaInFlight.removeAll()
    tgLock.unlock()
    for w in waitersToResolve {
      w.resolve(nil)
    }

    startListenerIfNeeded()
  }

  func prepareProxyPlaylistUrl(gatewayUrl: String, resolvedUrl: String, headers: [String: String]) async -> String? {
    startListenerIfNeeded()
    for _ in 0..<25 {
      if port > 0 { break }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard port > 0 else { return nil }
    stopActiveFlvSession()
    let gen = await store.configureSession(gatewayUrl: gatewayUrl, resolvedUrl: resolvedUrl, headers: headers)
    return "http://127.0.0.1:\(port)/live.m3u8?gen=\(gen)"
  }

  func currentUpstreamConfig() async -> (gatewayUrl: String, streamUrl: String, headers: [String: String]) {
    let cfg = await store.currentConfig()
    return (cfg.gatewayUrl, cfg.streamUrl, cfg.headers)
  }

  func prepareFlvProxyPlaylistUrl(
    targetUrl: String,
    headers: [String: String],
    fallbackUrl: String = "",
    fallbackHeaders: [String: String] = [:]
  ) async -> String? {
    startListenerIfNeeded()
    for _ in 0..<25 {
      if port > 0 { break }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard port > 0, let u = URL(string: targetUrl) else { return nil }
    let fbUrl = fallbackUrl.isEmpty ? nil : URL(string: fallbackUrl)
    let gen = startNewFlvSession(url: u, headers: headers, fallbackUrl: fbUrl, fallbackHeaders: fallbackHeaders)
    return "http://127.0.0.1:\(port)/flv_live.m3u8?gen=\(gen)"
  }

  /// Creates a relay URL scoped to one playback and its authentication headers,
  /// and immediately pre-starts the VidHub-grade 2 MB Range block prefetcher at `t = 0ms`!
  func prepareTelegramVideoProxyUrl(
    remoteUrl: String,
    headers: [String: String],
    extHint: String = ".mp4",
    forceDirectConnection: Bool = false,
    fallbackRemoteUrl: String = ""
  ) -> String {
    startListenerIfNeeded()
    guard port > 0 else { return remoteUrl }
    let playbackId = UUID().uuidString
    let key = "\(remoteUrl)#\(playbackId)"
    var cleanHeaders: [String: String] = [:]
    for (k, v) in headers {
      let trimmedVal = v.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedVal.isEmpty else { continue }
      switch k.lowercased() {
      case "user-agent": cleanHeaders["User-Agent"] = trimmedVal
      case "cookie": cleanHeaders["Cookie"] = trimmedVal
      case "referer": cleanHeaders["Referer"] = trimmedVal
      case "origin": cleanHeaders["Origin"] = trimmedVal
      case "authorization": cleanHeaders["Authorization"] = trimmedVal
      default: cleanHeaders[k] = trimmedVal
      }
    }
    let lowerUrl = remoteUrl.lowercased()
    if lowerUrl.contains("115cdn") || lowerUrl.contains("115.com") || lowerUrl.contains("115vod") {
      // Only fill in Apple TV's local 115 cookie for direct 115 Cloud Drive links (never overwrite or pollute AList 302 links when AList didn't specify a cookie!)
      if cleanHeaders["Cookie"] == nil && fallbackRemoteUrl.isEmpty {
        let full115Cookie = TvM115AuthCookieStore.shared.cookieHeader(forUrl: remoteUrl)
        if !full115Cookie.isEmpty {
          cleanHeaders["Cookie"] = full115Cookie
        }
      }
      if cleanHeaders["User-Agent"] == nil {
        cleanHeaders["User-Agent"] = TvM115AuthCookieStore.browserUserAgent
      }
      if cleanHeaders["Referer"] == nil {
        cleanHeaders["Referer"] = "https://115.com/"
      }
    } else if forceDirectConnection && cleanHeaders["User-Agent"] == nil {
      cleanHeaders["User-Agent"] = TvM115AuthCookieStore.browserUserAgent
    }
    var cleanExt = extHint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if cleanExt.isEmpty {
      let pathExt = ((URL(string: remoteUrl)?.path ?? "") as NSString).pathExtension.lowercased()
      if !pathExt.isEmpty && pathExt.count <= 5 {
        cleanExt = ".\(pathExt)"
      }
    }
    if cleanExt.isEmpty || !cleanExt.hasPrefix(".") {
      cleanExt = cleanExt.isEmpty ? ".mp4" : ".\(cleanExt)"
    }
    let reqPath = "/tg_video\(cleanExt)"

    tgLock.lock()
    tgHeadersByUrl[key] = cleanHeaders
    if !fallbackRemoteUrl.isEmpty, fallbackRemoteUrl != remoteUrl, let fbU = URL(string: fallbackRemoteUrl) {
      tgFallbackUrlByUrl[key] = fbU
    }
    if forceDirectConnection || Self.isDomesticOrLocalUrl(remoteUrl) {
      tgForceDirectUrls.insert(key)
    }
    tgActiveBackgroundUrl = key
    tgPlayheadBlockByUrl[key] = 0
    tgLastAccessByUrl[key] = Date()
    tgHeaderOrder.append(key)
    while tgHeaderOrder.count > 64,
          let index = tgHeaderOrder.firstIndex(where: { tgVideoMetaCache[$0] == nil && tgMetaInFlight[$0] == nil }) {
      let evicted = tgHeaderOrder.remove(at: index)
      tgHeadersByUrl.removeValue(forKey: evicted)
      tgForceDirectUrls.remove(evicted)
      tgResolvedCdnUrlByUrl.removeValue(forKey: evicted)
      tgFallbackUrlByUrl.removeValue(forKey: evicted)
      tgActiveReadersByUrl.removeValue(forKey: evicted)
    }
    tgLock.unlock()

    // Pre-start the 512 KB header probe + parallel 2 MB block prefetcher immediately (before AVPlayer even sends its first request!)
    let isAudioExt = [".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus", ".ape", ".wma", ".aiff"].contains(cleanExt)
    if !isAudioExt, let targetU = URL(string: remoteUrl) {
      Task.detached(priority: .userInitiated) { [weak self] in
        guard let self = self else { return }
        if let meta = await self.ensureTelegramVideoMeta(targetUrl: key, url: targetU, requestPath: reqPath),
           meta.totalSize > 0,
           !meta.contentType.hasPrefix("audio/") {
          let effectiveUrl = self.resolvedCdnUrl(for: key, fallback: targetU)
          self.pumpTelegramSlidingWindow(targetUrl: key, url: effectiveUrl, meta: meta)
        }
      }
    }

    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&+=?#")
    let enc = remoteUrl.addingPercentEncoding(withAllowedCharacters: allowed) ?? remoteUrl
    if cleanExt == ".ts" || cleanExt == ".m2ts" || cleanExt == ".mts" {
      return "http://127.0.0.1:\(port)/virtual_ts.m3u8?u=\(enc)&playback=\(playbackId)"
    }
    return "http://127.0.0.1:\(port)\(reqPath)?u=\(enc)&playback=\(playbackId)"
  }

  private func resolvedCdnUrl(for targetUrl: String, fallback: URL) -> URL {
    tgLock.lock()
    defer { tgLock.unlock() }
    return tgResolvedCdnUrlByUrl[targetUrl] ?? fallback
  }

  private func fallbackRemoteUrl(for targetUrl: String) -> URL? {
    tgLock.lock()
    defer { tgLock.unlock() }
    return tgFallbackUrlByUrl[targetUrl]
  }

  func releaseTelegramVideoProxyUrl(_ url: URL) {
    guard url.host == "127.0.0.1", (url.path.hasPrefix("/tg_video") || url.path == "/virtual_ts.m3u8" || url.path == "/virtual_ts_seg.ts"),
          let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
          let remoteUrl = query.first(where: { $0.name == "u" })?.value,
          let playbackId = query.first(where: { $0.name == "playback" })?.value else { return }
    let key = "\(remoteUrl)#\(playbackId)"
    let prefix = "\(key)#"
    tgLock.lock()
    tgHeadersByUrl.removeValue(forKey: key)
    tgForceDirectUrls.remove(key)
    tgResolvedCdnUrlByUrl.removeValue(forKey: key)
    tgFallbackUrlByUrl.removeValue(forKey: key)
    tgHeaderOrder.removeAll { $0 == key }
    tgPlaybackReaderByUrl.removeValue(forKey: key)
    tgActiveReadersByUrl.removeValue(forKey: key)
    tgRangeUnsupported.remove(key)
    let passthrough = tgPassthroughTasks.removeValue(forKey: key)
    tgVideoMetaCache.removeValue(forKey: key)
    tgMetaOrder.removeAll { $0 == key }
    let probe = tgMetaInFlight.removeValue(forKey: key)
    var blockTasks: [Task<Data?, Never>] = []
    var waitersToResolve: [TgBlockWaiter] = []
    for blockKey in tgInFlightBlocks.keys.filter({ $0.hasPrefix(prefix) }) {
      if let task = tgInFlightBlocks.removeValue(forKey: blockKey) {
        blockTasks.append(task)
      }
      if let w = tgInFlightWaiters.removeValue(forKey: blockKey) {
        w.batchTask?.cancel()
        waitersToResolve.append(w)
      }
      tgInFlightIsPrefetch.removeValue(forKey: blockKey)
    }
    for blockKey in tgBlockOrder.filter({ $0.hasPrefix(prefix) }) {
      tgBlockCache.removeValue(forKey: blockKey)
    }
    tgBlockOrder.removeAll { $0.hasPrefix(prefix) }
    tgPlayheadBlockByUrl.removeValue(forKey: key)
    tgTailProbeBlockByUrl.removeValue(forKey: key)
    tgLastAccessByUrl.removeValue(forKey: key)
    tgActivePrefetchCountByUrl.removeValue(forKey: key)
    tgActiveBatchIdsByUrl.removeValue(forKey: key)
    tgPreferDirectByUrl.removeValue(forKey: key)
    if tgActiveBackgroundUrl == key { tgActiveBackgroundUrl = "" }
    tgLock.unlock()
    probe?.cancel()
    for task in blockTasks { task.cancel() }
    for w in waitersToResolve { w.resolve(nil) }
    if let passthrough {
      for task in passthrough.values { task.cancel() }
    }
  }

  private static func inferMediaMimeType(pathOrUrl: String) -> String? {
    let lower = pathOrUrl.lowercased()
    if lower.hasSuffix(".mp3") { return "audio/mpeg" }
    if lower.hasSuffix(".flac") { return "audio/flac" }
    if lower.hasSuffix(".wav") { return "audio/wav" }
    if lower.hasSuffix(".m4a") || lower.hasSuffix(".alac") { return "audio/mp4" }
    if lower.hasSuffix(".aac") { return "audio/aac" }
    if lower.hasSuffix(".ogg") || lower.hasSuffix(".opus") { return "audio/ogg" }
    if lower.hasSuffix(".aiff") || lower.hasSuffix(".aif") { return "audio/aiff" }
    if lower.hasSuffix(".wma") { return "audio/x-ms-wma" }
    if lower.hasSuffix(".ape") { return "audio/x-ape" }
    if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") { return "video/mp4" }
    if lower.hasSuffix(".mov") { return "video/quicktime" }
    return nil
  }

  private func getTgHeadersAndMeta(
    for targetUrl: String
  ) -> (headers: [String: String], meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?) {
    tgLock.lock()
    defer { tgLock.unlock() }
    let hdrs = tgHeadersByUrl[targetUrl] ?? [:]
    let meta = tgVideoMetaCache[targetUrl]
    return (hdrs, meta)
  }

  private func storeTgMeta(
    _ resolved: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    for targetUrl: String
  ) {
    tgLock.lock()
    defer { tgLock.unlock() }
    guard tgHeadersByUrl[targetUrl] != nil else { return }
    if tgVideoMetaCache[targetUrl] == nil {
      tgMetaOrder.append(targetUrl)
      if tgMetaOrder.count > 24 {
        let old = tgMetaOrder.removeFirst()
        tgVideoMetaCache.removeValue(forKey: old)
      }
    }
    tgVideoMetaCache[targetUrl] = resolved
  }

  /// Normalizes WAV and lossless audio headers for tvOS AVPlayer (`CoreAudio`):
  /// 1) Strips any leading `ID3v2` tag prepended before `RIFF....WAVE` or `fLaC` so `RIFF` starts at byte offset 0.
  /// 2) Auto-detects misnamed `fLaC` or `MP3` files carrying a `.wav` extension and returns their real MIME type.
  /// 3) Fixes bogus `0xFFFFFFFF` / `0` RIFF and `data` chunk sizes in streaming/unfinalized WAV headers.
  /// 4) Converts `WAVE_FORMAT_EXTENSIBLE` (`0xFFFE`) with PCM (`0x0001`) or IEEE Float (`0x0003`) SubFormat GUID to standard PCM/Float (`0x0001`/`0x0003`) so tvOS `AVPlayer` natively decodes 24-bit/32-bit/multi-channel `.wav` files.
  private static func normalizeWavOrAudioHeaderChunk(
    rawChunk: Data,
    rawTotalSize: Int64,
    defaultContentType: String
  ) -> (headerChunk: Data, stripPrefixBytes: Int, effectiveTotalSize: Int64, contentType: String) {
    var bytes = [UInt8](rawChunk)
    var stripPrefix = 0
    var contentType = defaultContentType

    if bytes.count < 16 {
      return (rawChunk, 0, rawTotalSize, contentType)
    }

    // 1. Check for leading ID3v2 tag (`"ID3"`) before `RIFF....WAVE` or `fLaC`
    if bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33 && bytes.count >= 10 {
      let id3Flags = Int(bytes[5])
      let id3Size = ((Int(bytes[6]) & 0x7F) << 21)
        | ((Int(bytes[7]) & 0x7F) << 14)
        | ((Int(bytes[8]) & 0x7F) << 7)
        | (Int(bytes[9]) & 0x7F)
      let footerLen = (id3Flags & 0x10) != 0 ? 10 : 0
      var tagTotal = 10 + id3Size + footerLen
      if tagTotal > 10 && tagTotal + 16 <= bytes.count {
        while tagTotal + 12 < bytes.count && bytes[tagTotal] == 0x00 {
          tagTotal += 1
        }
        if bytes[tagTotal] == 0x52 && bytes[tagTotal + 1] == 0x49 &&
            bytes[tagTotal + 2] == 0x46 && bytes[tagTotal + 3] == 0x46 &&
            bytes[tagTotal + 8] == 0x57 && bytes[tagTotal + 9] == 0x41 &&
            bytes[tagTotal + 10] == 0x56 && bytes[tagTotal + 11] == 0x45 {
          stripPrefix = tagTotal
          bytes = Array(bytes[tagTotal...])
          contentType = "audio/wav"
        } else if bytes[tagTotal] == 0x66 && bytes[tagTotal + 1] == 0x4C &&
            bytes[tagTotal + 2] == 0x61 && bytes[tagTotal + 3] == 0x43 {
          stripPrefix = tagTotal
          bytes = Array(bytes[tagTotal...])
          contentType = "audio/flac"
        }
      }
    }

    let effectiveTotal = max(Int64(bytes.count), rawTotalSize - Int64(stripPrefix))

    // 2. Detect true container magic if a `.wav` file is actually FLAC or MP3
    if bytes.count >= 4 {
      if bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43 {
        contentType = "audio/flac"
        return (Data(bytes), stripPrefix, effectiveTotal, contentType)
      }
      if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) ||
          (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
        if contentType == "audio/wav" {
          contentType = "audio/mpeg"
        }
        return (Data(bytes), stripPrefix, effectiveTotal, contentType)
      }
    }

    // 3. Inspect and sanitize `RIFF....WAVE` header
    if bytes.count >= 44 &&
        bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
        bytes[8] == 0x57 && bytes[9] == 0x41 && bytes[10] == 0x56 && bytes[11] == 0x45 {
      contentType = "audio/wav"
      let riffChunkSize = UInt32(bytes[4])
        | (UInt32(bytes[5]) << 8)
        | (UInt32(bytes[6]) << 16)
        | (UInt32(bytes[7]) << 24)
      let expectedRiffSize = effectiveTotal > 8
        ? UInt32(clamping: min(effectiveTotal - 8, 0xFFFFFFF0))
        : 0
      if expectedRiffSize > 36 &&
          (riffChunkSize == 0 || riffChunkSize == 0xFFFFFFFF || riffChunkSize == 0x7FFFFFFF) {
        bytes[4] = UInt8(expectedRiffSize & 0xFF)
        bytes[5] = UInt8((expectedRiffSize >> 8) & 0xFF)
        bytes[6] = UInt8((expectedRiffSize >> 16) & 0xFF)
        bytes[7] = UInt8((expectedRiffSize >> 24) & 0xFF)
      }

      var pos = 12
      while pos + 8 <= bytes.count {
        let c0 = bytes[pos]
        let c1 = bytes[pos + 1]
        let c2 = bytes[pos + 2]
        let c3 = bytes[pos + 3]
        let cSize = Int(UInt32(bytes[pos + 4])
          | (UInt32(bytes[pos + 5]) << 8)
          | (UInt32(bytes[pos + 6]) << 16)
          | (UInt32(bytes[pos + 7]) << 24))

        // `fmt ` chunk (`66 6D 74 20`)
        if c0 == 0x66 && c1 == 0x6D && c2 == 0x74 && c3 == 0x20 {
          if pos + 8 + 16 <= bytes.count {
            let formatTag = Int(bytes[pos + 8]) | (Int(bytes[pos + 9]) << 8)
            let channels = Int(bytes[pos + 10]) | (Int(bytes[pos + 11]) << 8)
            let blockAlign = Int(bytes[pos + 20]) | (Int(bytes[pos + 21]) << 8)
            var bitsPerSample = Int(bytes[pos + 22]) | (Int(bytes[pos + 23]) << 8)
            if bitsPerSample == 0 && channels > 0 && blockAlign > 0 {
              bitsPerSample = (blockAlign * 8) / channels
              if bitsPerSample > 0 && bitsPerSample <= 64 {
                bytes[pos + 22] = UInt8(bitsPerSample & 0xFF)
                bytes[pos + 23] = UInt8((bitsPerSample >> 8) & 0xFF)
              }
            }
            // WAVE_FORMAT_EXTENSIBLE (0xFFFE): rewrite wFormatTag to underlying subformat (0x0001 PCM or 0x0003 IEEE Float)
            // so Apple TV's CoreAudio WAVE parser accepts 24-bit/32-bit WAV streams directly
            if formatTag == 0xFFFE && cSize >= 40 && pos + 8 + 40 <= bytes.count {
              let validBits = Int(bytes[pos + 26]) | (Int(bytes[pos + 27]) << 8)
              if validBits == 0 && bitsPerSample > 0 {
                bytes[pos + 26] = UInt8(bitsPerSample & 0xFF)
                bytes[pos + 27] = UInt8((bitsPerSample >> 8) & 0xFF)
              }
              let subFormatTag = Int(bytes[pos + 32]) | (Int(bytes[pos + 33]) << 8)
              if (subFormatTag == 0x0001 || subFormatTag == 0x0003) && channels <= 2 {
                bytes[pos + 8] = UInt8(subFormatTag & 0xFF)
                bytes[pos + 9] = UInt8((subFormatTag >> 8) & 0xFF)
              }
            }
          }
        }

        // `data` chunk (`64 61 74 61`)
        if c0 == 0x64 && c1 == 0x61 && c2 == 0x74 && c3 == 0x61 {
          let dataPayloadOffset = Int64(pos + 8)
          let remainingBytes = effectiveTotal - dataPayloadOffset
          if remainingBytes > 0 &&
              (cSize <= 0 || cSize == -1 || UInt32(bitPattern: Int32(truncatingIfNeeded: cSize)) == 0xFFFFFFFF || UInt32(bitPattern: Int32(truncatingIfNeeded: cSize)) == 0x7FFFFFFF) {
            let fixedDataSize = UInt32(clamping: min(remainingBytes, 0xFFFFFFF0))
            bytes[pos + 4] = UInt8(fixedDataSize & 0xFF)
            bytes[pos + 5] = UInt8((fixedDataSize >> 8) & 0xFF)
            bytes[pos + 6] = UInt8((fixedDataSize >> 16) & 0xFF)
            bytes[pos + 7] = UInt8((fixedDataSize >> 24) & 0xFF)
          }
          break
        }

        if cSize < 0 || cSize > bytes.count { break }
        let step = 8 + cSize + (cSize % 2 == 1 ? 1 : 0)
        if step <= 8 { break }
        pos += step
      }
    }

    if (bytes[0] == 0x00 && bytes[1] == 0x00 && bytes[2] == 0x00 && bytes.count >= 12) {
      return (patchMp4Hev1ToHvc1IfNeeded(rawChunk), 0, rawTotalSize, contentType)
    }

    return (Data(bytes), stripPrefix, effectiveTotal, contentType)
  }

  /// Patches `hev1` FourCC inside MP4 `stsd` video sample description atoms to `hvc1` so tvOS `AVPlayer` natively hardware-decodes
  /// 30 GB – 100 GB+ 4K HEVC `.mp4` / `.mov` / `.m4v` files muxed with `hev1` (even when `stsd` straddles a block boundary).
  static func patchMp4Hev1ToHvc1IfNeeded(_ data: Data) -> Data {
    guard data.count >= 16 else { return data }
    var out = data
    var patched = false
    out.withUnsafeMutableBytes { rawBuf in
      guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
      let count = data.count
      var i = 0
      while i + 12 <= count {
        // 1. Match `"stsd"` (`0x73, 0x74, 0x73, 0x64`) followed 12 bytes later by `"hev1"`
        if i + 20 <= count && ptr[i] == 0x73 && ptr[i + 1] == 0x74 && ptr[i + 2] == 0x73 && ptr[i + 3] == 0x64 {
          let tagOff = i + 16
          if ptr[tagOff] == 0x68 && ptr[tagOff + 1] == 0x65 && ptr[tagOff + 2] == 0x76 && ptr[tagOff + 3] == 0x31 {
            ptr[tagOff] = 0x68     // 'h'
            ptr[tagOff + 1] = 0x76 // 'v'
            ptr[tagOff + 2] = 0x63 // 'c'
            ptr[tagOff + 3] = 0x31 // '1'
            patched = true
          }
          i += 16
          continue
        }
        // 2. Match standalone MP4 visual sample entry box header `"hev1" + 6 zero reserved bytes + data_reference_index (00 01)`
        if ptr[i] == 0x68 && ptr[i + 1] == 0x65 && ptr[i + 2] == 0x76 && ptr[i + 3] == 0x31 &&
            ptr[i + 4] == 0x00 && ptr[i + 5] == 0x00 && ptr[i + 6] == 0x00 &&
            ptr[i + 7] == 0x00 && ptr[i + 8] == 0x00 && ptr[i + 9] == 0x00 &&
            ptr[i + 10] == 0x00 && ptr[i + 11] == 0x01 {
          ptr[i] = 0x68     // 'h'
          ptr[i + 1] = 0x76 // 'v'
          ptr[i + 2] = 0x63 // 'c'
          ptr[i + 3] = 0x31 // '1'
          patched = true
          i += 12
          continue
        }
        i += 1
      }
    }
    return patched ? out : data
  }

  /// Exposed helper for `TvDirectFlvHardwareEngine` (Matroska `.mkv` / `.webm` hardware mode) to probe metadata and fetch 4 MB blocks
  /// directly from the shared Range block cache (`tgBlockCache`).
  func probeMediaMetaForEngine(
    proxyUrl: URL
  ) async -> (targetKey: String, remoteUrl: URL, headers: [String: String], meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int))? {
    guard let comp = URLComponents(url: proxyUrl, resolvingAgainstBaseURL: false),
          let remoteStr = comp.queryItems?.first(where: { $0.name == "u" })?.value,
          let remoteUrl = URL(string: remoteStr),
          let playbackId = comp.queryItems?.first(where: { $0.name == "playback" })?.value else {
      return nil
    }
    let key = "\(remoteStr)#\(playbackId)"
    beginTelegramPlaybackRead(targetUrl: key, reader: UUID())
    guard let meta = await ensureTelegramVideoMeta(targetUrl: key, url: remoteUrl, requestPath: proxyUrl.path),
          meta.totalSize > 0 else {
      return nil
    }
    let hdrs = getTgHeadersAndMeta(for: key).headers
    let effectiveUrl = resolvedCdnUrl(for: key, fallback: remoteUrl)
    pumpTelegramSlidingWindow(targetUrl: key, url: effectiveUrl, meta: meta)
    return (key, effectiveUrl, hdrs, meta)
  }

  func isEngineBlockCached(targetKey: String, blockIndex: Int64) -> Bool {
    let key = "\(targetKey)#\(blockIndex)"
    tgLock.lock()
    defer { tgLock.unlock() }
    return tgBlockCache[key] != nil
  }

  /// Synchronously cancels all active in-flight block downloads for `proxyUrl` and resolves their waiters with `nil`
  /// so the Matroska demuxer loop wakes up in 0ms when the user triggers a new seek!
  func abortInFlightForEngineSeek(proxyUrl: URL) {
    guard let comp = URLComponents(url: proxyUrl, resolvingAgainstBaseURL: false),
          let remoteStr = comp.queryItems?.first(where: { $0.name == "u" })?.value,
          let playbackId = comp.queryItems?.first(where: { $0.name == "playback" })?.value else {
      return
    }
    let targetKey = "\(remoteStr)#\(playbackId)"
    let prefix = "\(targetKey)#"
    var waitersToResolve: [TgBlockWaiter] = []
    var tasksToCancel: [Task<Data?, Never>] = []
    var batchTasksToCancel: [Task<Void, Never>] = []

    tgLock.lock()
    for bKey in Array(tgInFlightBlocks.keys) where bKey.hasPrefix(prefix) {
      if let t = tgInFlightBlocks.removeValue(forKey: bKey) {
        tasksToCancel.append(t)
      }
      if let w = tgInFlightWaiters.removeValue(forKey: bKey) {
        if let bt = w.batchTask {
          batchTasksToCancel.append(bt)
        }
        waitersToResolve.append(w)
      }
      tgInFlightIsPrefetch.removeValue(forKey: bKey)
    }
    tgActiveBatchIdsByUrl.removeValue(forKey: targetKey)
    tgActivePrefetchCountByUrl[targetKey] = 0
    tgLock.unlock()

    for bt in batchTasksToCancel { bt.cancel() }
    for t in tasksToCancel { t.cancel() }
    for w in waitersToResolve { w.resolve(nil) }
  }

  /// Preempts any out-of-window prefetch batch streams and immediately starts a fresh 64 MB continuous stream
  /// starting right at `targetBlock` so post-seek playback resumes in < 0.3s without `HTTP 403 (115 pmt 3-2)`.
  func preemptAndPrimeForSeek(
    targetKey: String,
    remoteUrl: URL,
    targetBlock: Int64,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    reader: UUID
  ) async {
    let key = "\(targetKey)#\(targetBlock)"
    let prefix = "\(targetKey)#"
    let maxBlockIndex = max(0, (meta.totalSize - 1) / Self.tgBlockSize)
    var didCancelAnyBatch = false
    var waitersToResolve: [TgBlockWaiter] = []
    var tasksToCancel: [Task<Data?, Never>] = []
    var batchTasksToCancel: [Task<Void, Never>] = []

    tgLock.lock()
    let alreadyCached = (tgBlockCache[key] != nil)
    // Check if an existing in-flight batch is already about to deliver `targetBlock` within 0...2 blocks
    var alreadyNearInFlight = false
    if tgInFlightBlocks[key] != nil {
      let minInFlight = tgInFlightWaiters.values
        .filter { $0.batchId == tgInFlightWaiters[key]?.batchId }
        .map { $0.blockIndex }
        .min() ?? targetBlock
      if targetBlock - minInFlight <= 2 {
        alreadyNearInFlight = true
      }
    }
    if !alreadyCached && !alreadyNearInFlight {
      var cancelledBatchIds = Set<UUID>()
      for (bKey, w) in tgInFlightWaiters where bKey.hasPrefix(prefix) {
        cancelledBatchIds.insert(w.batchId)
      }
      for bKey in Array(tgInFlightBlocks.keys) where bKey.hasPrefix(prefix) {
        if let w = tgInFlightWaiters.removeValue(forKey: bKey) {
          if let bt = w.batchTask {
            batchTasksToCancel.append(bt)
          }
          waitersToResolve.append(w)
        }
        if let t = tgInFlightBlocks.removeValue(forKey: bKey) {
          tasksToCancel.append(t)
        }
        tgInFlightIsPrefetch.removeValue(forKey: bKey)
      }
      if !cancelledBatchIds.isEmpty || !tasksToCancel.isEmpty {
        didCancelAnyBatch = true
      }
      tgActiveBatchIdsByUrl.removeValue(forKey: targetKey)
      tgActivePrefetchCountByUrl[targetKey] = 0
    }
    tgPlayheadBlockByUrl[targetKey] = targetBlock
    var readers = tgActiveReadersByUrl[targetKey] ?? [:]
    readers[reader] = (targetBlock, Date())
    tgActiveReadersByUrl[targetKey] = readers
    tgLock.unlock()

    for bt in batchTasksToCancel { bt.cancel() }
    for t in tasksToCancel { t.cancel() }
    for w in waitersToResolve { w.resolve(nil) }

    if didCancelAnyBatch {
      // Brief 25ms pause after cancelling old TCP stream so 115 CDN's `c=2` connection permit is released cleanly
      try? await Task.sleep(nanoseconds: 25_000_000)
    }
    _ = updateTelegramPlayhead(targetUrl: targetKey, blockIndex: targetBlock, maxBlockIndex: maxBlockIndex, reader: reader)
    let effectiveUrl = resolvedCdnUrl(for: targetKey, fallback: remoteUrl)
    pumpTelegramSlidingWindow(targetUrl: targetKey, url: effectiveUrl, meta: meta)
  }

  func kickEnginePrefetchWindow(
    targetKey: String,
    remoteUrl: URL,
    blockIndex: Int64,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    reader: UUID
  ) {
    let maxBlockIndex = max(0, (meta.totalSize - 1) / Self.tgBlockSize)
    if updateTelegramPlayhead(targetUrl: targetKey, blockIndex: blockIndex, maxBlockIndex: maxBlockIndex, reader: reader) {
      pumpTelegramSlidingWindow(targetUrl: targetKey, url: remoteUrl, meta: meta)
    }
  }

  func fetchMediaBlockForEngine(
    targetKey: String,
    remoteUrl: URL,
    headers: [String: String],
    blockIndex: Int64,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    reader: UUID
  ) async -> Data? {
    let maxBlockIndex = max(0, (meta.totalSize - 1) / Self.tgBlockSize)
    if updateTelegramPlayhead(targetUrl: targetKey, blockIndex: blockIndex, maxBlockIndex: maxBlockIndex, reader: reader) {
      pumpTelegramSlidingWindow(targetUrl: targetKey, url: remoteUrl, meta: meta)
    }
    let latestHdrs = getTgHeadersAndMeta(for: targetKey).headers
    let data = await getOrFetchTelegramBlock(
      targetUrl: targetKey,
      url: remoteUrl,
      headers: latestHdrs.isEmpty ? headers : latestHdrs,
      blockIndex: blockIndex,
      meta: meta,
      isPrefetch: false
    )
    pumpTelegramSlidingWindow(targetUrl: targetKey, url: remoteUrl, meta: meta)
    return data
  }

  private func startNewFlvSession(
    url: URL,
    headers: [String: String],
    fallbackUrl: URL? = nil,
    fallbackHeaders: [String: String] = [:]
  ) -> Int {
    flvLock.lock()
    let old = activeFlvSession
    activeFlvGeneration &+= 1
    let gen = activeFlvGeneration
    let flvSess = TvLiveFlvSession()
    activeFlvSession = flvSess
    flvLock.unlock()
    old?.stop()
    flvSess.start(url: url, headers: headers, fallbackUrl: fallbackUrl, fallbackHeaders: fallbackHeaders)
    return gen
  }

  private func currentFlvSessionSnapshot() -> (TvLiveFlvSession?, Int) {
    flvLock.lock()
    defer { flvLock.unlock() }
    return (activeFlvSession, activeFlvGeneration)
  }

  private func stopActiveFlvSession() {
    flvLock.lock()
    let old = activeFlvSession
    activeFlvSession = nil
    flvLock.unlock()
    old?.stop()
  }

  private func handleConnection(_ conn: NWConnection) {
    conn.start(queue: queue)
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
      guard let self = self,
            let data = data,
            let reqStr = String(data: data, encoding: .utf8),
            let firstLine = reqStr.components(separatedBy: "\r\n").first else {
        conn.cancel()
        return
      }
      let parts = firstLine.components(separatedBy: " ")
      guard parts.count >= 2 else {
        conn.cancel()
        return
      }
      let method = parts[0].uppercased()
      let pathAndQuery = parts[1]

      var rangeHeader: String? = nil
      for line in reqStr.components(separatedBy: "\r\n") {
        if line.lowercased().hasPrefix("range:") {
          rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
          break
        }
      }

      let reqTask = Task {
        await self.processRequest(method: method, pathAndQuery: pathAndQuery, rangeHeader: rangeHeader, conn: conn)
      }
      conn.stateUpdateHandler = { state in
        switch state {
        case .cancelled, .failed:
          reqTask.cancel()
        default:
          break
        }
      }
    }
  }

  /// Extracts the first PAT (`PID 0x0000`) and PMT MPEG-TS 188-byte packets from `headerChunk` so virtual HLS segments
  /// for 30 GB – 100 GB+ `.ts` and `.m2ts` Blu-ray streams always start with valid PSI tables after any user seek.
  private static func extractTsPatPmtPrefix(from rawHeader: Data) -> (isM2ts192: Bool, patPmtPackets: Data) {
    let bytes = [UInt8](rawHeader)
    let count = bytes.count
    guard count >= 576 else { return (false, Data()) }
    var is192 = false
    if bytes[4] == 0x47 && bytes[196] == 0x47 && bytes[388] == 0x47 {
      is192 = true
    }
    let normalized = is192 ? convertM2ts192ToTs188(rawHeader) : alignToTs188(rawHeader)
    let nBytes = [UInt8](normalized)
    var patPacket: Data? = nil
    var pmtPid: Int = -1
    var pmtPacket: Data? = nil
    var pos = 0
    while pos + 188 <= nBytes.count {
      if nBytes[pos] == 0x47 {
        let pusi = (nBytes[pos + 1] & 0x40) != 0
        let pid = ((Int(nBytes[pos + 1]) & 0x1F) << 8) | Int(nBytes[pos + 2])
        let adaptCtrl = (nBytes[pos + 3] >> 4) & 0x03
        var payloadOff = pos + 4
        if adaptCtrl == 2 || adaptCtrl == 0 {
          pos += 188
          continue
        }
        if adaptCtrl == 3 {
          let adaptLen = Int(nBytes[payloadOff])
          payloadOff += 1 + adaptLen
        }
        if pusi && payloadOff < pos + 188 {
          let pointerField = Int(nBytes[payloadOff])
          payloadOff += 1 + pointerField
        }
        if pid == 0x0000 && patPacket == nil && payloadOff + 12 <= pos + 188 {
          patPacket = normalized.subdata(in: pos..<(pos + 188))
          let sectionLen = ((Int(nBytes[payloadOff + 1]) & 0x0F) << 8) | Int(nBytes[payloadOff + 2])
          let tableEnd = min(pos + 188, payloadOff + 3 + sectionLen - 4)
          var entryPos = payloadOff + 8
          while entryPos + 4 <= tableEnd {
            let progNum = (Int(nBytes[entryPos]) << 8) | Int(nBytes[entryPos + 1])
            let candidatePid = ((Int(nBytes[entryPos + 2]) & 0x1F) << 8) | Int(nBytes[entryPos + 3])
            if progNum != 0 && candidatePid > 0x001F {
              pmtPid = candidatePid
              break
            }
            entryPos += 4
          }
        } else if pmtPid > 0 && pid == pmtPid && pmtPacket == nil {
          pmtPacket = normalized.subdata(in: pos..<(pos + 188))
        }
        if patPacket != nil && pmtPacket != nil {
          break
        }
      }
      pos += 188
    }
    var prefix = Data()
    if let pat = patPacket { prefix.append(pat) }
    if let pmt = pmtPacket { prefix.append(pmt) }
    return (is192, prefix)
  }

  /// Strips the 4-byte BDAV `TP_extra_header` from 192-byte Blu-ray `.m2ts` / `.mts` packets to produce standard 188-byte `0x47` MPEG-TS packets.
  private static func convertM2ts192ToTs188(_ data: Data) -> Data {
    let count = data.count
    guard count >= 192 else { return data }
    return data.withUnsafeBytes { rawBuf -> Data in
      guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return data }
      var start = 0
      let scanLimit = min(count - 384, 2048)
      while start <= scanLimit {
        if ptr[start + 4] == 0x47 && ptr[start + 196] == 0x47 {
          break
        }
        start += 1
      }
      var out = Data(capacity: (count / 192) * 188)
      var i = start
      while i + 192 <= count {
        if ptr[i + 4] == 0x47 {
          out.append(ptr.advanced(by: i + 4), count: 188)
          i += 192
        } else if ptr[i] == 0x47 && i + 188 <= count {
          out.append(ptr.advanced(by: i), count: 188)
          i += 188
        } else {
          i += 1
        }
      }
      return out
    }
  }

  /// Aligns raw `.ts` chunk bytes to the first verified 188-byte `0x47` MPEG-TS packet boundary.
  private static func alignToTs188(_ data: Data) -> Data {
    let count = data.count
    guard count >= 376 else { return data }
    return data.withUnsafeBytes { rawBuf -> Data in
      guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return data }
      var start = 0
      let scanLimit = min(count - 376, 1024)
      while start <= scanLimit {
        if ptr[start] == 0x47 && ptr[start + 188] == 0x47 {
          break
        }
        start += 1
      }
      let alignedLen = ((count - start) / 188) * 188
      guard alignedLen > 0 else { return data }
      return Data(bytes: ptr.advanced(by: start), count: alignedLen)
    }
  }

  private func processRequest(method: String, pathAndQuery: String, rangeHeader: String?, conn: NWConnection) async {
    let comp = URLComponents(string: "http://127.0.0.1\(pathAndQuery)")
    let path = comp?.path ?? ""
    let genParam = Int(comp?.queryItems?.first(where: { $0.name == "gen" })?.value ?? "")

    if path == "/flv_live.m3u8" {
      let (sess, curFlvGen) = currentFlvSessionSnapshot()
      guard let flvSession = sess, (genParam == nil || genParam == curFlvGen) else {
        sendResponse(conn: conn, status: "404 Not Found", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
    // Wait up to 22 seconds (`220 * 100ms`) for the first 2 segments so that if direct connection times out (4.2s)
      // and switches to the client proxy node fallback, `/flv_live.m3u8` still returns `200 OK` without premature `502 Bad Gateway`!
      for tick in 0..<220 {
        let count = flvSession.snapshotSegments().count
        if count >= 2 || (count >= 1 && tick >= 120) { break }
        try? await Task.sleep(nanoseconds: 100_000_000)
      }
      let allSegs = flvSession.snapshotSegments()
      guard !allSegs.isEmpty else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      let segs = Array(allSegs.suffix(5))
      let firstSeq = segs.first?.seq ?? 1
      let maxDur = max(2, Int(ceil(segs.map { $0.dur }.max() ?? 2.0)))
      let localPort = self.port
      var m3u8 = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(maxDur)\n#EXT-X-MEDIA-SEQUENCE:\(firstSeq)\n"
      for seg in segs {
        m3u8 += String(format: "#EXTINF:%.3f,\nhttp://127.0.0.1:%d/flv_seg.ts?gen=%d&seq=%d\n", seg.dur, localPort, curFlvGen, seg.seq)
      }
      let body = Data(m3u8.utf8)
      sendResponse(
        conn: conn,
        status: "200 OK",
        contentType: "application/vnd.apple.mpegurl",
        body: body,
        isHead: method == "HEAD"
      )
      return
    }

    if path == "/flv_seg.ts",
       let seqStr = comp?.queryItems?.first(where: { $0.name == "seq" })?.value,
       let seq = Int(seqStr) {
      let (sess, _) = currentFlvSessionSnapshot()
      guard let flvSession = sess, let segData = flvSession.segmentData(seq: seq) else {
        sendResponse(conn: conn, status: "404 Not Found", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      if let rangeStr = rangeHeader,
         rangeStr.lowercased().hasPrefix("bytes="),
         let (slice, contentRange) = Self.sliceData(segData, rangeSpec: String(rangeStr.dropFirst(6))) {
        sendResponse(
          conn: conn,
          status: "206 Partial Content",
          contentType: "video/mp2t",
          extraHeaders: ["Content-Range: \(contentRange)", "Accept-Ranges: bytes"],
          body: slice,
          isHead: method == "HEAD"
        )
      } else {
        sendResponse(
          conn: conn,
          status: "200 OK",
          contentType: "video/mp2t",
          extraHeaders: ["Accept-Ranges: bytes"],
          body: segData,
          isHead: method == "HEAD"
        )
      }
      return
    }

    if path == "/live.m3u8" {
      let cfg = await store.currentConfig()
      let activeGen = genParam ?? cfg.gen
      guard let m3u8Text = await fetchAndRewritePlaylist(cfg: cfg, activeGen: activeGen) else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      let body = Data(m3u8Text.utf8)
      sendResponse(
        conn: conn,
        status: "200 OK",
        contentType: "application/vnd.apple.mpegurl",
        body: body,
        isHead: method == "HEAD"
      )
      return
    }

    if path == "/seg.ts",
       let targetUrl = comp?.queryItems?.first(where: { $0.name == "u" })?.value,
       !targetUrl.isEmpty {
      let cfg = await store.currentConfig()
      let activeGen = genParam ?? cfg.gen
      let sessionRef = self.preferredSession(for: targetUrl)
      let fallbackSessionRef = self.directUrlSession

      // Trigger self-driving 16-worker parallel VOD/115/AList .ts segment prefetcher across the next 48 segments!
      pumpVodSegmentPrefetch(afterUrl: targetUrl, activeGen: activeGen)

      let data = await store.fetchOrJoinSegment(url: targetUrl, gen: activeGen) { urlStr, hdrs in
        await Self.downloadSegmentMultiRange(
          urlStr: urlStr,
          headers: hdrs,
          session: sessionRef,
          fallbackDirectSession: fallbackSessionRef
        )
      }
      pumpVodSegmentPrefetch(afterUrl: nil, activeGen: activeGen)
      guard let fullData = data, !fullData.isEmpty else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }

      if let rangeStr = rangeHeader,
         rangeStr.lowercased().hasPrefix("bytes="),
         let (slice, contentRange) = Self.sliceData(fullData, rangeSpec: String(rangeStr.dropFirst(6))) {
        sendResponse(
          conn: conn,
          status: "206 Partial Content",
          contentType: "video/mp2t",
          extraHeaders: ["Content-Range: \(contentRange)", "Accept-Ranges: bytes"],
          body: slice,
          isHead: method == "HEAD"
        )
      } else {
        sendResponse(
          conn: conn,
          status: "200 OK",
          contentType: "video/mp2t",
          extraHeaders: ["Accept-Ranges: bytes"],
          body: fullData,
          isHead: method == "HEAD"
        )
      }
      return
    }

    if path == "/virtual_ts.m3u8",
       let targetUrl = comp?.queryItems?.first(where: { $0.name == "u" })?.value,
       let remoteUrl = URL(string: targetUrl),
       let playbackId = comp?.queryItems?.first(where: { $0.name == "playback" })?.value {
      let key = "\(targetUrl)#\(playbackId)"
      guard let meta = await ensureTelegramVideoMeta(targetUrl: key, url: remoteUrl, requestPath: "/tg_video.ts"),
            meta.totalSize > 0 else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      var allowed = CharacterSet.urlQueryAllowed
      allowed.remove(charactersIn: "&+=?#")
      let enc = targetUrl.addingPercentEncoding(withAllowedCharacters: allowed) ?? targetUrl
      let localPort = self.port
      // Each virtual segment maps to 2 x 2 MB blocks (`4 MB`), converting 192-byte Blu-ray BDAV `.m2ts` or 188-byte `.ts` on the fly
      let segByteSpan: Int64 = Self.tgBlockSize * 2
      let totalSegs = Int(max(1, (meta.totalSize + segByteSpan - 1) / segByteSpan))
      var lines: [String] = [
        "#EXTM3U",
        "#EXT-X-VERSION:3",
        "#EXT-X-PLAYLIST-TYPE:VOD",
        "#EXT-X-TARGETDURATION:6",
        "#EXT-X-MEDIA-SEQUENCE:0"
      ]
      lines.reserveCapacity(totalSegs * 2 + 8)
      for segIdx in 0..<totalSegs {
        lines.append("#EXTINF:5.000,")
        lines.append("http://127.0.0.1:\(localPort)/virtual_ts_seg.ts?u=\(enc)&playback=\(playbackId)&idx=\(segIdx)")
      }
      lines.append("#EXT-X-ENDLIST")
      let body = Data((lines.joined(separator: "\n") + "\n").utf8)
      sendResponse(
        conn: conn,
        status: "200 OK",
        contentType: "application/vnd.apple.mpegurl",
        body: body,
        isHead: method == "HEAD"
      )
      return
    }

    if path == "/virtual_ts_seg.ts",
       let targetUrl = comp?.queryItems?.first(where: { $0.name == "u" })?.value,
       let remoteUrl = URL(string: targetUrl),
       let playbackId = comp?.queryItems?.first(where: { $0.name == "playback" })?.value,
       let idxStr = comp?.queryItems?.first(where: { $0.name == "idx" })?.value,
       let segIdx = Int64(idxStr), segIdx >= 0 {
      let key = "\(targetUrl)#\(playbackId)"
      guard let meta = await ensureTelegramVideoMeta(targetUrl: key, url: remoteUrl, requestPath: "/tg_video.ts"),
            meta.totalSize > 0 else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      let effectiveUrl = resolvedCdnUrl(for: key, fallback: remoteUrl)
      let hdrs = getTgHeadersAndMeta(for: key).headers
      let maxBlockIndex = max(0, (meta.totalSize - 1) / Self.tgBlockSize)
      let b0 = segIdx * 2
      let b1 = b0 + 1
      guard b0 <= maxBlockIndex else {
        sendResponse(conn: conn, status: "404 Not Found", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      let reader = UUID()
      beginTelegramPlaybackRead(targetUrl: key, reader: reader)
      defer { finishTelegramPlaybackRead(targetUrl: key, reader: reader) }
      if updateTelegramPlayhead(targetUrl: key, blockIndex: b0, maxBlockIndex: maxBlockIndex, reader: reader) {
        pumpTelegramSlidingWindow(targetUrl: key, url: effectiveUrl, meta: meta)
      }
      guard let d0 = await getOrFetchTelegramBlock(
        targetUrl: key,
        url: effectiveUrl,
        headers: hdrs,
        blockIndex: b0,
        meta: meta,
        isPrefetch: false
      ), !d0.isEmpty else {
        sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
        return
      }
      var rawSeg = d0
      if b1 <= maxBlockIndex,
         let d1 = await getOrFetchTelegramBlock(
           targetUrl: key,
           url: effectiveUrl,
           headers: hdrs,
           blockIndex: b1,
           meta: meta,
           isPrefetch: false
         ), !d1.isEmpty {
        rawSeg.append(d1)
      }
      pumpTelegramSlidingWindow(targetUrl: key, url: effectiveUrl, meta: meta)

      let psi = Self.extractTsPatPmtPrefix(from: meta.headerChunk)
      let normalizedPayload = psi.isM2ts192 ? Self.convertM2ts192ToTs188(rawSeg) : Self.alignToTs188(rawSeg)
      var finalTs = Data()
      if segIdx > 0 && !psi.patPmtPackets.isEmpty {
        finalTs.reserveCapacity(psi.patPmtPackets.count + normalizedPayload.count)
        finalTs.append(psi.patPmtPackets)
      }
      finalTs.append(normalizedPayload)
      sendResponse(
        conn: conn,
        status: "200 OK",
        contentType: "video/mp2t",
        extraHeaders: ["Accept-Ranges: bytes"],
        body: finalTs,
        isHead: method == "HEAD"
      )
      return
    }

    if path.hasPrefix("/tg_video"),
       let targetUrl = comp?.queryItems?.first(where: { $0.name == "u" })?.value,
       let remoteUrl = URL(string: targetUrl),
       let playbackId = comp?.queryItems?.first(where: { $0.name == "playback" })?.value {
      await streamTelegramVideoChunked(
        targetUrl: "\(targetUrl)#\(playbackId)",
        url: remoteUrl,
        requestPath: path,
        method: method,
        rangeHeader: rangeHeader,
        conn: conn
      )
      return
    }

    sendResponse(conn: conn, status: "404 Not Found", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
  }

  /// Deduplicated 512 KB (`bytes=0-524287`) initial header + metadata probe for Telegram / 115 / AList media streams.
  private func ensureTelegramVideoMeta(
    targetUrl: String,
    url: URL,
    requestPath: String
  ) async -> (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)? {
    let hdrs = getTgHeadersAndMeta(for: targetUrl).headers
    let fbUrl = fallbackRemoteUrl(for: targetUrl)
    let state = lookupOrRegisterTelegramMetaProbe(targetUrl: targetUrl) {
      return Task<(totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?, Never> { [weak self] in
        guard let self = self else { return nil }
        let primarySession = self.preferredTelegramOrMediaSession(for: targetUrl)
        var candidateUrls: [URL] = [url]
        if let fb = fbUrl, fb != url {
          candidateUrls.append(fb)
        }
        for attempt in 0..<4 {
          if Task.isCancelled { return nil }
          let activeProbeUrl = (attempt >= 2 && candidateUrls.count > 1) ? candidateUrls[1] : candidateUrls[0]
          var req = URLRequest(url: activeProbeUrl)
          req.httpMethod = "GET"
          req.timeoutInterval = (attempt == 0 && primarySession !== self.directUrlSession && primarySession !== self.directStreamSession) ? 7.5 : 15.0
          for (k, v) in hdrs where !v.isEmpty {
            req.setValue(v, forHTTPHeaderField: k)
          }
          // Probe first 512 KB (`bytes=0-524287`) with exclusive bandwidth so startup & MP4/MKV header parsing complete fast
          req.setValue("bytes=0-524287", forHTTPHeaderField: "Range")
          let sess = attempt == 0 ? primarySession : self.directStreamSession
          do {
            guard let (d, h) = try await Self.readMediaHeader(req, session: sess),
                  !d.isEmpty else { continue }
            if attempt > 0 {
              self.markTelegramUrlPreferDirect(targetUrl)
            }
            let finalCdnUrl = h.url ?? activeProbeUrl
            self.tgLock.lock()
            if finalCdnUrl != url {
              self.tgResolvedCdnUrlByUrl[targetUrl] = finalCdnUrl
            }
            // Persist any Set-Cookie (`acw_tc`, etc.) received during 302 redirects or 206 response into `tgHeadersByUrl[targetUrl]`
            // so all subsequent direct Range block fetches to `finalCdnUrl` carry the exact CDN session cookie!
            let redirectCookie = TvContinuousStreamSessionDelegate.shared.consumeRedirectCookie(for: activeProbeUrl.absoluteString)
              ?? TvContinuousStreamSessionDelegate.shared.consumeRedirectCookie(for: finalCdnUrl.absoluteString)
            var currentCookie = self.tgHeadersByUrl[targetUrl]?["Cookie"] ?? ""
            if let rc = redirectCookie, !rc.isEmpty {
              for pair in rc.components(separatedBy: ";") {
                let cleanPair = pair.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanPair.contains("=") && !currentCookie.contains(cleanPair) {
                  currentCookie = currentCookie.isEmpty ? cleanPair : "\(currentCookie); \(cleanPair)"
                }
              }
            }
            if let sc = h.value(forHTTPHeaderField: "Set-Cookie") ?? h.value(forHTTPHeaderField: "set-cookie"),
               let firstPair = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
               firstPair.contains("=") && !currentCookie.contains(firstPair) {
              currentCookie = currentCookie.isEmpty ? firstPair : "\(currentCookie); \(firstPair)"
            }
            if !currentCookie.isEmpty {
              self.tgHeadersByUrl[targetUrl]?["Cookie"] = currentCookie
            }
            self.tgLock.unlock()

            if sess !== self.directStreamSession {
              TvNetworkSpeedMonitor.shared.recordDownstreamBytes(d.count)
            }
            let rawCt = (h.value(forHTTPHeaderField: "Content-Type") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ct: String
            if rawCt.isEmpty || rawCt.lowercased().contains("octet-stream") || rawCt.lowercased().contains("force-download") {
              ct = Self.inferMediaMimeType(pathOrUrl: requestPath)
                ?? Self.inferMediaMimeType(pathOrUrl: finalCdnUrl.path)
                ?? "video/mp4"
            } else {
              ct = rawCt
            }
            var totalSize: Int64 = Int64(d.count)
            if let cr = h.value(forHTTPHeaderField: "Content-Range") ?? h.value(forHTTPHeaderField: "content-range"),
               let slash = cr.lastIndex(of: "/"),
               let parsedTotal = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
               parsedTotal > 0 {
              totalSize = parsedTotal
            } else if h.expectedContentLength > Int64(d.count) {
              totalSize = h.expectedContentLength
            }
            let normalized = Self.normalizeWavOrAudioHeaderChunk(
              rawChunk: d,
              rawTotalSize: totalSize,
              defaultContentType: ct
            )
            let resolved = (
              totalSize: normalized.effectiveTotalSize,
              contentType: normalized.contentType,
              headerChunk: normalized.headerChunk,
              stripPrefixBytes: normalized.stripPrefixBytes
            )
            self.storeTgMeta(resolved, for: targetUrl)
            return resolved
          } catch MediaHeaderError.rangeUnsupported {
            self.markMediaRangeUnsupported(targetUrl)
            return nil
          } catch {
            if attempt == 0 && primarySession !== self.directUrlSession && primarySession !== self.directStreamSession {
              self.markTelegramUrlPreferDirect(targetUrl)
            }
          }
          try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
      }
    }
    if let cached = state.cached {
      return cached
    }
    guard let task = state.task else { return nil }
    let res = await task.value
    if state.isCreator {
      clearTelegramMetaInFlight(targetUrl: targetUrl)
    }
    return res
  }

  private enum MediaHeaderError: Error {
    case rangeUnsupported
  }

  private func markMediaRangeUnsupported(_ targetUrl: String) {
    tgLock.lock()
    defer { tgLock.unlock() }
    if tgHeadersByUrl[targetUrl] != nil { tgRangeUnsupported.insert(targetUrl) }
  }

  private static func readMediaHeader(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse)? {
    if session === TvLocalHlsProxyServer.shared.directStreamSession {
      do {
        return try await TvContinuousStreamSessionDelegate.shared.readHeaderPrefix(
          request: request,
          session: session,
          maxBytes: 524288
        )
      } catch {
        let nsErr = error as NSError
        if nsErr.domain == "TvMediaHeader" && nsErr.code == -200 {
          throw MediaHeaderError.rangeUnsupported
        }
        throw error
      }
    }
    let (data, response) = try await session.data(for: request)
    if let http = response as? HTTPURLResponse, http.statusCode == 200,
       http.expectedContentLength < 0 || http.expectedContentLength > 524288 || data.count > 524288 {
      throw MediaHeaderError.rangeUnsupported
    }
    guard let http = response as? HTTPURLResponse,
          http.statusCode == 206 || http.statusCode == 200,
          http.statusCode != 206 || http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes 0-") == true else {
      return nil
    }
    let headerSlice = data.count > 524288 ? data.subdata(in: 0..<524288) : data
    return (headerSlice, http)
  }

  private func registerMediaPassthrough(
    targetUrl: String,
    id: UUID,
    makeTask: () -> Task<Bool, Never>
  ) -> Task<Bool, Never>? {
    tgLock.lock()
    defer { tgLock.unlock() }
    guard tgHeadersByUrl[targetUrl] != nil, tgRangeUnsupported.contains(targetUrl) else { return nil }
    let task = makeTask()
    tgPassthroughTasks[targetUrl, default: [:]][id] = task
    return task
  }

  private func clearMediaPassthrough(targetUrl: String, id: UUID) {
    tgLock.lock()
    defer { tgLock.unlock() }
    tgPassthroughTasks[targetUrl]?.removeValue(forKey: id)
  }

  private func streamMediaPassthrough(
    conn: NWConnection,
    request: URLRequest,
    session: URLSession,
    isHead: Bool
  ) async -> Bool {
    return await TvContinuousStreamSessionDelegate.shared.streamPassthroughToConnection(
      conn: conn,
      request: request,
      session: directStreamSession,
      isHead: isHead
    )
  }

  private func lookupOrRegisterTelegramMetaProbe(
    targetUrl: String,
    makeTask: () -> Task<(totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?, Never>
  ) -> (
    cached: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?,
    task: Task<(totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)?, Never>?,
    isCreator: Bool
  ) {
    tgLock.lock()
    defer { tgLock.unlock() }
    if let existingMeta = tgVideoMetaCache[targetUrl] {
      return (existingMeta, nil, false)
    }
    guard tgHeadersByUrl[targetUrl] != nil, !tgRangeUnsupported.contains(targetUrl) else { return (nil, nil, false) }
    if let inFlight = tgMetaInFlight[targetUrl] {
      return (nil, inFlight, false)
    }
    let created = makeTask()
    tgMetaInFlight[targetUrl] = created
    return (nil, created, true)
  }

  private func clearTelegramMetaInFlight(targetUrl: String) {
    tgLock.lock()
    tgMetaInFlight.removeValue(forKey: targetUrl)
    tgLock.unlock()
  }

  /// Reads bounded byte ranges and prefetches ahead of all active reader connections using 2 MB blocks.
  private func streamTelegramVideoChunked(
    targetUrl: String,
    url u: URL,
    requestPath: String = "/tg_video.mp4",
    method: String,
    rangeHeader: String?,
    conn: NWConnection
  ) async {
    guard let meta = await ensureTelegramVideoMeta(targetUrl: targetUrl, url: u, requestPath: requestPath),
          meta.totalSize > 0 else {
      let hdrs = getTgHeadersAndMeta(for: targetUrl).headers
      let id = UUID()
      if let task = registerMediaPassthrough(targetUrl: targetUrl, id: id, makeTask: {
        Task {
          var request = URLRequest(url: u)
          request.httpMethod = method
          for (name, value) in hdrs { request.setValue(value, forHTTPHeaderField: name) }
          request.setValue(rangeHeader, forHTTPHeaderField: "Range")
          return await self.streamMediaPassthrough(
            conn: conn, request: request,
            session: self.preferredTelegramOrMediaSession(for: targetUrl),
            isHead: method == "HEAD")
        }
      }) {
        let didStream = await task.value
        clearMediaPassthrough(targetUrl: targetUrl, id: id)
        if didStream { return }
      }
      sendResponse(conn: conn, status: "502 Bad Gateway", contentType: "text/plain", body: Data(), isHead: method == "HEAD")
      return
    }

    let hdrs = getTgHeadersAndMeta(for: targetUrl).headers
    let effectiveUrl = resolvedCdnUrl(for: targetUrl, fallback: u)
    let allowParallelLookahead = !meta.contentType.hasPrefix("audio/")

    var reqStart: Int64 = 0
    var reqEnd = meta.totalSize - 1
    let isPartial = rangeHeader != nil
    if let header = rangeHeader {
      guard let range = Self.resolveMediaByteRange(header, size: meta.totalSize) else {
        sendResponse(conn: conn, status: "416 Range Not Satisfiable", contentType: "text/plain",
                     extraHeaders: ["Content-Range: bytes */\(meta.totalSize)"], body: Data(), isHead: method == "HEAD")
        return
      }
      reqStart = range.lowerBound
      reqEnd = range.upperBound
    }
    let contentLen = reqEnd - reqStart + 1
    if method == "HEAD" {
      let hdr = [
        "HTTP/1.1 \(isPartial ? "206 Partial Content" : "200 OK")",
        "Content-Type: \(meta.contentType)",
        "Content-Length: \(contentLen)",
        "Accept-Ranges: bytes",
        isPartial ? "Content-Range: bytes \(reqStart)-\(reqEnd)/\(meta.totalSize)" : nil,
        "Connection: close",
        "\r\n"
      ].compactMap { $0 }.joined(separator: "\r\n")
      conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
      return
    }

    let prefetch = allowParallelLookahead
    let reader = UUID()
    if prefetch { beginTelegramPlaybackRead(targetUrl: targetUrl, reader: reader) }
    defer {
      if prefetch { finishTelegramPlaybackRead(targetUrl: targetUrl, reader: reader) }
    }

    // 2. Fast-path: serve small header/moov probes directly from cached 512 KB headerChunk in 0ms,
    // while immediately pumping the parallel sliding window in the background!
    if reqEnd < Int64(meta.headerChunk.count) {
      if prefetch {
        pumpTelegramSlidingWindow(targetUrl: targetUrl, url: effectiveUrl, meta: meta)
      }
      let slice = meta.headerChunk.subdata(in: Int(reqStart)..<(Int(reqEnd) + 1))
      sendResponse(
        conn: conn,
        status: isPartial ? "206 Partial Content" : "200 OK",
        contentType: meta.contentType,
        extraHeaders: isPartial
          ? ["Content-Range: bytes \(reqStart)-\(reqEnd)/\(meta.totalSize)", "Accept-Ranges: bytes"]
          : ["Accept-Ranges: bytes"],
        body: slice,
        isHead: false
      )
      return
    }

    // Stream the requested range from the shared parallel 2 MB block cache.
    let hdrLines = [
      "HTTP/1.1 \(isPartial ? "206 Partial Content" : "200 OK")",
      "Content-Type: \(meta.contentType)",
      "Content-Length: \(contentLen)",
      "Accept-Ranges: bytes",
      isPartial ? "Content-Range: bytes \(reqStart)-\(reqEnd)/\(meta.totalSize)" : nil,
      "Access-Control-Allow-Origin: *",
      "Connection: close"
    ].compactMap { $0 }
    let hdrPayload = Data((hdrLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    guard await sendDataAsync(conn: conn, data: hdrPayload) else {
      conn.cancel()
      return
    }

    var cursor = reqStart
    // If starting within cached 512 KB headerChunk, flush the cached prefix immediately so AVPlayer starts decoding at 0ms
    if cursor < Int64(meta.headerChunk.count) {
      let cachedEnd = min(reqEnd, Int64(meta.headerChunk.count) - 1)
      let prefixSlice = meta.headerChunk.subdata(in: Int(cursor)..<(Int(cachedEnd) + 1))
      guard await sendDataAsync(conn: conn, data: prefixSlice) else {
        conn.cancel()
        return
      }
      cursor = cachedEnd + 1
    }

    let blockSize = Self.tgBlockSize
    let maxBlockIndex = max(0, (meta.totalSize - 1) / blockSize)
    while cursor <= reqEnd {
      let blockIndex = cursor / blockSize
      let blockStart = blockIndex * blockSize
      let blockEnd = min(meta.totalSize - 1, blockStart + blockSize - 1)

      if prefetch && updateTelegramPlayhead(targetUrl: targetUrl, blockIndex: blockIndex, maxBlockIndex: maxBlockIndex, reader: reader) {
        pumpTelegramSlidingWindow(targetUrl: targetUrl, url: effectiveUrl, meta: meta)
      }

      guard let blockData = await getOrFetchTelegramBlock(
        targetUrl: targetUrl,
        url: effectiveUrl,
        headers: hdrs,
        blockIndex: blockIndex,
        meta: meta,
        isPrefetch: false
      ), !blockData.isEmpty else {
        conn.cancel()
        return
      }

      if prefetch {
        pumpTelegramSlidingWindow(targetUrl: targetUrl, url: effectiveUrl, meta: meta)
      }

      let sliceStart = Int(max(0, cursor - blockStart))
      let desiredEnd = min(reqEnd, blockEnd)
      let sliceEnd = min(blockData.count, Int(desiredEnd - blockStart + 1))
      guard sliceStart < sliceEnd else {
        conn.cancel()
        return
      }
      let outSlice = (sliceStart == 0 && sliceEnd == blockData.count)
        ? blockData
        : blockData.subdata(in: sliceStart..<sliceEnd)

      guard await sendDataAsync(conn: conn, data: outSlice) else {
        conn.cancel()
        return
      }
      cursor += Int64(outSlice.count)
    }

    conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
      conn.cancel()
    })
  }

  private static func resolveMediaByteRange(_ header: String, size: Int64) -> ClosedRange<Int64>? {
    guard header.lowercased().hasPrefix("bytes=") else { return nil }
    let fields = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
    guard fields.count == 2 else { return nil }
    if fields[0].isEmpty {
      guard let suffix = Int64(fields[1]), suffix > 0 else { return nil }
      return max(0, size - suffix)...(size - 1)
    }
    guard let start = Int64(fields[0]), start >= 0, start < size,
          let end = fields[1].isEmpty ? size - 1 : Int64(fields[1]), end >= start else { return nil }
    return start...min(size - 1, end)
  }

  private func beginTelegramPlaybackRead(targetUrl: String, reader: UUID) {
    tgLock.lock()
    defer { tgLock.unlock() }
    if tgHeadersByUrl[targetUrl] != nil {
      tgPlaybackReaderByUrl[targetUrl] = reader
      tgActiveBackgroundUrl = targetUrl
      tgLastAccessByUrl[targetUrl] = Date()
    }
  }

  private func finishTelegramPlaybackRead(targetUrl: String, reader: UUID) {
    tgLock.lock()
    tgActiveReadersByUrl[targetUrl]?.removeValue(forKey: reader)
    if tgPlaybackReaderByUrl[targetUrl] == reader {
      tgLastAccessByUrl[targetUrl] = Date()
    }
    tgLock.unlock()
  }

  private func updateTelegramPlayhead(targetUrl: String, blockIndex: Int64, maxBlockIndex: Int64, reader: UUID) -> Bool {
    let prefix = "\(targetUrl)#"
    let now = Date()
    tgLock.lock()
    defer { tgLock.unlock() }
    guard tgHeadersByUrl[targetUrl] != nil else { return false }
    tgPlaybackReaderByUrl[targetUrl] = reader
    tgActiveBackgroundUrl = targetUrl
    tgLastAccessByUrl[targetUrl] = now

    // Track every concurrent AVPlayer / demuxer connection (`reader: UUID`) independently so that
    // concurrent video + audio + tail `moov` Range requests on a 50 GB – 100 GB file NEVER cancel each other's in-flight downloads!
    var readers = tgActiveReadersByUrl[targetUrl] ?? [:]
    let prevReaderBlock = readers[reader]?.blockIndex
    readers[reader] = (blockIndex, now)
    for (rId, info) in readers where rId != reader && now.timeIntervalSince(info.updatedAt) > 3.0 {
      readers.removeValue(forKey: rId)
    }
    tgActiveReadersByUrl[targetUrl] = readers

    let currentPlayhead = tgPlayheadBlockByUrl[targetUrl] ?? 0
    let tailWindowBlocks: Int64 = maxBlockIndex > 256 ? 128 : 32
    let isTailMetadataProbe = maxBlockIndex > 16
      && blockIndex >= max(4, maxBlockIndex - tailWindowBlocks)
      && currentPlayhead < maxBlockIndex - (tailWindowBlocks * 2)
    if isTailMetadataProbe {
      tgTailProbeBlockByUrl[targetUrl] = blockIndex
    } else {
      tgPlayheadBlockByUrl[targetUrl] = blockIndex
      if blockIndex > 2 && blockIndex < maxBlockIndex - tailWindowBlocks {
        tgTailProbeBlockByUrl.removeValue(forKey: targetUrl)
      }
    }

    let activeBlocks = readers.values.map { $0.blockIndex }
    let targetBlockKey = "\(targetUrl)#\(blockIndex)"
    let isUncachedTarget = (tgBlockCache[targetBlockKey] == nil && tgInFlightBlocks[targetBlockKey] == nil)
    let didThisReaderJump = (prevReaderBlock != nil) && (abs(blockIndex - (prevReaderBlock ?? blockIndex)) > 24 || (isUncachedTarget && abs(blockIndex - (prevReaderBlock ?? blockIndex)) > 2))
    let lookahead = Int64(Self.tgLookaheadBlocks)
    var cancelledBatches = Set<UUID>()
    for (key, task) in Array(tgInFlightBlocks) where tgInFlightIsPrefetch[key] == true {
      if !key.hasPrefix(prefix) {
        if let w = tgInFlightWaiters[key] { w.batchTask?.cancel() }
        task.cancel()
      } else if didThisReaderJump,
                let index = Int64(key.dropFirst(prefix.count)) {
        // Cancel any in-flight prefetch block that falls outside the lookahead window of ALL active reader connections
        // and is not in the tail metadata region (`maxBlockIndex - 32 .. maxBlockIndex`), freeing the worker slot immediately.
        let isNeededByAnyReader = activeBlocks.contains { rBlock in
          index >= rBlock - 1 && index <= rBlock + lookahead
        }
        if !isNeededByAnyReader && index < maxBlockIndex - 32 {
          if let w = tgInFlightWaiters.removeValue(forKey: key) {
            cancelledBatches.insert(w.batchId)
            w.batchTask?.cancel()
            w.resolve(nil)
          }
          tgInFlightBlocks.removeValue(forKey: key)
          tgInFlightIsPrefetch.removeValue(forKey: key)
          task.cancel()
        }
      }
    }
    if !cancelledBatches.isEmpty, var activeSet = tgActiveBatchIdsByUrl[targetUrl] {
      for bId in cancelledBatches {
        let stillHasBlocks = tgInFlightWaiters.contains { $0.key.hasPrefix(prefix) && $0.value.batchId == bId }
        if !stillHasBlocks {
          activeSet.remove(bId)
        }
      }
      tgActiveBatchIdsByUrl[targetUrl] = activeSet
      tgActivePrefetchCountByUrl[targetUrl] = activeSet.count
    }
    return true
  }

  private func preferredTelegramOrMediaSession(for targetUrl: String) -> URLSession {
    if isForceDirectTarget(targetUrl) || Self.isDomesticOrLocalUrl(targetUrl) || !TvLocalProxyTunnelServer.shared.isProxyActive {
      return directStreamSession
    }
    if targetUrl.contains("/api/telegram/") || targetUrl.contains("/api/files/") {
      tgLock.lock()
      let preferDirectAt = tgPreferDirectByUrl[targetUrl]
      tgLock.unlock()
      if let ts = preferDirectAt, Date().timeIntervalSince(ts) < 300 {
        return directStreamSession
      }
    }
    return urlSession
  }

  private func markTelegramUrlPreferDirect(_ targetUrl: String) {
    guard targetUrl.contains("/api/telegram/") || targetUrl.contains("/api/files/") else { return }
    tgLock.lock()
    guard tgHeadersByUrl[targetUrl] != nil else {
      tgLock.unlock()
      return
    }
    if tgPreferDirectByUrl.count > 64 {
      tgPreferDirectByUrl.removeAll(keepingCapacity: true)
    }
    tgPreferDirectByUrl[targetUrl] = Date()
    tgLock.unlock()
  }

  /// Keeps a 768 MB (`192 x 4 MB`) window of completed blocks ahead of the playhead using continuous 64 MB (`16 x 4 MB`) multi-block streams.
  /// By streaming 64 MB per HTTP request within the CDN's exact connection permit limit (e.g. `c=2` on 115cdn.net),
  /// TCP congestion window ramps to 50–100+ MB/s without per-block reconnect stalls and with 0% `HTTP 403 (115 pmt X-2)` errors!
  private func pumpTelegramSlidingWindow(
    targetUrl: String,
    url: URL,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int)
  ) {
    let blockSize = Self.tgBlockSize
    let maxBlockIndex = max(0, (meta.totalSize - 1) / blockSize)
    let maxWorkersForTarget = maxPrefetchWorkers(for: targetUrl)
    let lookaheadForTarget = Int64(Self.tgLookaheadBlocks)
    let effectiveUrl = resolvedCdnUrl(for: targetUrl, fallback: url)

    tgLock.lock()
    guard tgActiveBackgroundUrl == targetUrl, tgHeadersByUrl[targetUrl] != nil else {
      tgLock.unlock()
      return
    }
    let now = Date()
    let playhead = tgPlayheadBlockByUrl[targetUrl] ?? 0
    let tailProbe = tgTailProbeBlockByUrl[targetUrl]
    let activeReaderBlocks = (tgActiveReadersByUrl[targetUrl] ?? [:])
      .values
      .filter { now.timeIntervalSince($0.updatedAt) <= 3.0 }
      .sorted { $0.updatedAt > $1.updatedAt }
      .map { $0.blockIndex }
    let hdrs = tgHeadersByUrl[targetUrl] ?? [:]

    var plannedBatches: [(batchId: UUID, startBlock: Int64, endBlock: Int64, waiters: [TgBlockWaiter], slot: Int64)] = []
    var reservedInThisPass = Set<Int64>()

    func isBlockAvailableToClaim(_ idx: Int64) -> Bool {
      guard idx >= 0 && idx <= maxBlockIndex && !reservedInThisPass.contains(idx) else { return false }
      let key = "\(targetUrl)#\(idx)"
      return tgBlockCache[key] == nil && tgInFlightBlocks[key] == nil && tgInFlightWaiters[key] == nil
    }

    func tryClaimContiguousBatch(from anchor: Int64, maxSpan: Int64, maxBlocksInBatch: Int64, requireMinBatchAfterFarOffset: Bool = false) -> (Int64, Int64)? {
      let limit = min(maxBlockIndex, anchor + maxSpan)
      var cur = max(0, anchor)
      while cur <= limit {
        if isBlockAvailableToClaim(cur) {
          let s = cur
          var e = s
          let maxE = min(limit, s + maxBlocksInBatch - 1)
          while e + 1 <= maxE && isBlockAvailableToClaim(e + 1) {
            e += 1
          }
          // When >128 MB (`32 blocks`) ahead of `anchor` is already cached, wait until at least 8 blocks (`32 MB`)
          // are available to claim (or we reach `maxBlockIndex`) so workers always stream full 32 MB–64 MB continuous
          // batches instead of firing 1-block micro-requests every 2 seconds as the playhead advances!
          if requireMinBatchAfterFarOffset && s > anchor + 32 && (e - s + 1) < 8 && e < maxBlockIndex {
            cur = e + 1
            continue
          }
          for b in s...e {
            reservedInThisPass.insert(b)
          }
          return (s, e)
        }
        cur += 1
      }
      return nil
    }

    var activeCount = tgActivePrefetchCountByUrl[targetUrl] ?? 0
    var slotSeed: Int64 = playhead + Int64(activeCount)

    // 1. Primary forward continuous stream batches from `playhead` across the 384 MB lookahead window
    while activeCount < maxWorkersForTarget {
      var claimed: (Int64, Int64)? = nil
      // First ensure the immediate playhead window (`playhead ... playhead + 96`) is claimed
      claimed = tryClaimContiguousBatch(
        from: playhead,
        maxSpan: lookaheadForTarget,
        maxBlocksInBatch: Self.tgBatchBlocksPerStream,
        requireMinBatchAfterFarOffset: true
      )
      if claimed == nil {
        for rBlock in activeReaderBlocks where rBlock != playhead {
          if let hit = tryClaimContiguousBatch(from: rBlock, maxSpan: 15, maxBlocksInBatch: 8) {
            claimed = hit
            break
          }
        }
      }
      if claimed == nil, let tp = tailProbe {
        claimed = tryClaimContiguousBatch(from: tp, maxSpan: 7, maxBlocksInBatch: 4)
      }
      guard let (sBlock, eBlock) = claimed else {
        break
      }

      let batchId = UUID()
      var activeSet = tgActiveBatchIdsByUrl[targetUrl] ?? Set<UUID>()
      activeSet.insert(batchId)
      tgActiveBatchIdsByUrl[targetUrl] = activeSet
      activeCount = activeSet.count
      tgActivePrefetchCountByUrl[targetUrl] = activeCount
      var batchWaiters: [TgBlockWaiter] = []
      batchWaiters.reserveCapacity(Int(eBlock - sBlock + 1))
      for b in sBlock...eBlock {
        let bKey = "\(targetUrl)#\(b)"
        let waiter = TgBlockWaiter(blockIndex: b, batchId: batchId)
        tgInFlightWaiters[bKey] = waiter
        tgInFlightIsPrefetch[bKey] = true
        tgInFlightBlocks[bKey] = Task<Data?, Never> {
          await waiter.wait()
        }
        batchWaiters.append(waiter)
      }
      plannedBatches.append((batchId, sBlock, eBlock, batchWaiters, slotSeed))
      slotSeed += 1
    }
    tgLock.unlock()

    for batch in plannedBatches {
      let bTask = Task.detached(priority: batch.startBlock <= playhead + 4 ? .userInitiated : .utility) { [weak self] in
        guard let self = self else { return }
        await self.runTelegramMultiBlockBatch(
          batchId: batch.batchId,
          targetUrl: targetUrl,
          url: effectiveUrl,
          headers: hdrs,
          startBlock: batch.startBlock,
          endBlock: batch.endBlock,
          meta: meta,
          waiters: batch.waiters,
          slot: batch.slot
        )
      }
      tgLock.lock()
      for w in batch.waiters {
        w.batchTask = bTask
      }
      tgLock.unlock()
    }
  }

  /// Streams a contiguous batch of `startBlock ... endBlock` (`up to 16 x 4 MB = 64 MB`) over a single HTTP request,
  /// committing each 4 MB block to `tgBlockCache` and waking up any waiting player read the instant that 4 MB boundary arrives!
  private func runTelegramMultiBlockBatch(
    batchId: UUID,
    targetUrl: String,
    url: URL,
    headers: [String: String],
    startBlock: Int64,
    endBlock: Int64,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    waiters: [TgBlockWaiter],
    slot: Int64
  ) async {
    let blockSize = Self.tgBlockSize
    let prefixOffset = Int64(meta.stripPrefixBytes)
    let primarySession = preferredTelegramOrMediaSession(for: targetUrl)
    let cdnUrl = resolvedCdnUrl(for: targetUrl, fallback: url)
    let fbUrl = fallbackRemoteUrl(for: targetUrl)
    let latestHeaders = getTgHeadersAndMeta(for: targetUrl).headers
    let effectiveHeaders = latestHeaders.isEmpty ? headers : latestHeaders
    let count = Int(endBlock - startBlock + 1)

    var nextUnresolvedIdx = 0
    // Fast-path: if `startBlock == 0` and the entire file fits inside the 512 KB `meta.headerChunk`
    if startBlock == 0 && !meta.headerChunk.isEmpty {
      let expected0 = Int(min(meta.totalSize - 1, blockSize - 1) + 1)
      if meta.headerChunk.count >= expected0 {
        let patched0 = Self.patchMp4Hev1ToHvc1IfNeeded(meta.headerChunk.subdata(in: 0..<expected0))
        storeCompletedBatchBlock(targetUrl: targetUrl, blockIndex: 0, data: patched0, waiter: waiters[0])
        nextUnresolvedIdx = 1
      }
    }

    for attempt in 0..<3 {
      if Task.isCancelled || nextUnresolvedIdx >= count { break }
      let curStartBlock = startBlock + Int64(nextUnresolvedIdx)
      var sliceLengths: [Int] = []
      sliceLengths.reserveCapacity(count - nextUnresolvedIdx)
      var wireStart: Int64 = curStartBlock * blockSize + prefixOffset
      if curStartBlock == 0 && !meta.headerChunk.isEmpty {
        wireStart = Int64(meta.headerChunk.count) + prefixOffset
      }
      var wireEnd: Int64 = wireStart - 1
      for idx in nextUnresolvedIdx..<count {
        let b = startBlock + Int64(idx)
        let bStart = b * blockSize
        let bEnd = min(meta.totalSize - 1, bStart + blockSize - 1)
        let fullLen = Int(bEnd - bStart + 1)
        let wireLen = (b == 0 && !meta.headerChunk.isEmpty) ? max(0, fullLen - meta.headerChunk.count) : fullLen
        sliceLengths.append(wireLen)
        wireEnd += Int64(wireLen)
      }
      guard wireStart <= wireEnd, !sliceLengths.isEmpty else { break }

      let reqUrl: URL = {
        if attempt <= 1 { return cdnUrl }
        return fbUrl ?? url
      }()
      var req = URLRequest(url: reqUrl)
      req.httpMethod = "GET"
      req.timeoutInterval = 22.0
      for (k, v) in effectiveHeaders where !v.isEmpty {
        req.setValue(v, forHTTPHeaderField: k)
      }
      req.setValue("bytes=\(wireStart)-\(wireEnd)", forHTTPHeaderField: "Range")
      req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

      let baseIdxForAttempt = nextUnresolvedIdx
      let poolSess = (attempt > 0 || primarySession === directStreamSession)
        ? directStreamSession(forSlot: slot &+ Int64(attempt))
        : primarySession
      let emitted = await TvContinuousStreamSessionDelegate.shared.streamMultiBlockRange(
        request: req,
        session: poolSess,
        startOffset: wireStart,
        sliceLengths: sliceLengths
      ) { [weak self] relIdx, wireSlice in
        guard let self = self else { return false }
        let absIdx = baseIdxForAttempt + relIdx
        let b = startBlock + Int64(absIdx)
        let bStart = b * blockSize
        let bEnd = min(meta.totalSize - 1, bStart + blockSize - 1)
        let expectedBlockLen = Int(bEnd - bStart + 1)
        let rawBlock: Data
        if b == 0 && !meta.headerChunk.isEmpty {
          var combined = Data(capacity: meta.headerChunk.count + wireSlice.count)
          combined.append(meta.headerChunk)
          combined.append(wireSlice)
          rawBlock = combined.count <= expectedBlockLen ? combined : combined.subdata(in: 0..<expectedBlockLen)
        } else {
          rawBlock = wireSlice
        }
        let patched = Self.patchMp4Hev1ToHvc1IfNeeded(rawBlock)
        return self.storeCompletedBatchBlock(
          targetUrl: targetUrl,
          blockIndex: b,
          data: patched,
          waiter: waiters[absIdx]
        )
      }
      nextUnresolvedIdx = max(nextUnresolvedIdx, baseIdxForAttempt + emitted)
      if nextUnresolvedIdx >= count || Task.isCancelled {
        break
      }
      try? await Task.sleep(nanoseconds: UInt64((attempt + 1) * 140_000_000))
    }

    // Finalize any remaining blocks in the batch and release our worker slot (idempotent via `batchId`)
    var shouldPump = false
    tgLock.lock()
    for idx in nextUnresolvedIdx..<count {
      let b = startBlock + Int64(idx)
      let bKey = "\(targetUrl)#\(b)"
      if tgInFlightWaiters[bKey]?.batchId == batchId {
        tgInFlightBlocks.removeValue(forKey: bKey)
        tgInFlightWaiters.removeValue(forKey: bKey)
        tgInFlightIsPrefetch.removeValue(forKey: bKey)
      }
    }
    if var activeSet = tgActiveBatchIdsByUrl[targetUrl], activeSet.remove(batchId) != nil {
      tgActiveBatchIdsByUrl[targetUrl] = activeSet
      tgActivePrefetchCountByUrl[targetUrl] = activeSet.count
    }
    shouldPump = (tgActiveBackgroundUrl == targetUrl && tgHeadersByUrl[targetUrl] != nil && !Task.isCancelled)
    tgLock.unlock()

    for idx in nextUnresolvedIdx..<count {
      waiters[idx].resolve(nil)
    }

    if shouldPump && !meta.contentType.hasPrefix("audio/") {
      pumpTelegramSlidingWindow(targetUrl: targetUrl, url: url, meta: meta)
    }
  }

  /// Stores a freshly sliced 4 MB block in `tgBlockCache`, wakes any awaiting player continuation at 0ms,
  /// and returns `false` only if this stream was superseded or jumped past by a large seek.
  private func storeCompletedBatchBlock(
    targetUrl: String,
    blockIndex: Int64,
    data: Data,
    waiter: TgBlockWaiter
  ) -> Bool {
    let key = "\(targetUrl)#\(blockIndex)"
    let prefix = "\(targetUrl)#"
    var keepStreaming = true
    tgLock.lock()
    guard tgHeadersByUrl[targetUrl] != nil else {
      tgLock.unlock()
      waiter.resolve(nil)
      return false
    }
    tgInFlightBlocks.removeValue(forKey: key)
    tgInFlightWaiters.removeValue(forKey: key)
    tgInFlightIsPrefetch.removeValue(forKey: key)
    if !data.isEmpty {
      let curPlayhead = tgPlayheadBlockByUrl[targetUrl] ?? 0
      if tgBlockCache[key] == nil {
        tgBlockOrder.append(key)
        while tgBlockOrder.count > Self.tgMaxCachedBlocks {
          if let inactiveIdx = tgBlockOrder.firstIndex(where: { !$0.hasPrefix(prefix) }) {
            let evictedKey = tgBlockOrder.remove(at: inactiveIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else if let playedIdx = tgBlockOrder.firstIndex(where: {
            guard $0.hasPrefix(prefix), let bIdx = Int64($0.dropFirst(prefix.count)) else { return false }
            return bIdx < curPlayhead - 2
          }) {
            let evictedKey = tgBlockOrder.remove(at: playedIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else if let furthestIdx = tgBlockOrder.enumerated().max(by: { a, b in
            let aBlk = Int64(a.element.dropFirst(prefix.count)) ?? -1
            let bBlk = Int64(b.element.dropFirst(prefix.count)) ?? -1
            return aBlk < bBlk
          })?.offset {
            // Never evict `curPlayhead + 1` via `removeFirst()`! Always evict the block furthest in the future (`max blockIndex`).
            let evictedKey = tgBlockOrder.remove(at: furthestIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else {
            let evictedKey = tgBlockOrder.removeFirst()
            tgBlockCache.removeValue(forKey: evictedKey)
          }
        }
      }
      tgBlockCache[key] = data
      let lookahead = Int64(Self.tgLookaheadBlocks)
      let tailProbe = tgTailProbeBlockByUrl[targetUrl] ?? -999
      let withinWindow = (blockIndex >= curPlayhead - 1 && blockIndex <= curPlayhead + lookahead)
        || abs(blockIndex - tailProbe) <= 8
      keepStreaming = (tgActiveBackgroundUrl == targetUrl) && withinWindow
    }
    tgLock.unlock()
    waiter.resolve(data.isEmpty ? nil : data)
    return keepStreaming
  }

  /// Cancels the furthest active prefetch batch stream for `targetUrl` so an urgent on-demand seek/tail probe
  /// can immediately acquire one of the CDN's `c=2` connection permits without triggering `HTTP 403 (115 pmt 3-2)`.
  private func cancelFurthestPrefetchBatch(for targetUrl: String, neededBlock: Int64) -> Bool {
    let prefix = "\(targetUrl)#"
    var batchToCancel: Task<Void, Never>? = nil
    var batchIdToCancel: UUID? = nil
    var furthestDist: Int64 = -1
    var waitersToResolve: [TgBlockWaiter] = []
    var tasksToCancel: [Task<Data?, Never>] = []

    tgLock.lock()
    for (k, waiter) in tgInFlightWaiters where k.hasPrefix(prefix) {
      let dist = abs(waiter.blockIndex - neededBlock)
      if dist > furthestDist, let bt = waiter.batchTask {
        furthestDist = dist
        batchToCancel = bt
        batchIdToCancel = waiter.batchId
      }
    }
    if let bId = batchIdToCancel {
      for (k, waiter) in Array(tgInFlightWaiters) where k.hasPrefix(prefix) && waiter.batchId == bId {
        tgInFlightWaiters.removeValue(forKey: k)
        tgInFlightIsPrefetch.removeValue(forKey: k)
        if let t = tgInFlightBlocks.removeValue(forKey: k) {
          tasksToCancel.append(t)
        }
        waitersToResolve.append(waiter)
      }
      if var activeSet = tgActiveBatchIdsByUrl[targetUrl], activeSet.remove(bId) != nil {
        tgActiveBatchIdsByUrl[targetUrl] = activeSet
        tgActivePrefetchCountByUrl[targetUrl] = activeSet.count
      }
    }
    tgLock.unlock()

    if let bt = batchToCancel {
      bt.cancel()
      for t in tasksToCancel { t.cancel() }
      for w in waitersToResolve { w.resolve(nil) }
      return true
    }
    return false
  }

  private func lookupOrRegisterTelegramBlockFetch(
    key: String,
    targetUrl: String,
    isPrefetch: Bool,
    makeTask: () -> Task<Data?, Never>
  ) -> (cached: Data?, task: Task<Data?, Never>?, isCreator: Bool) {
    let maxWorkers = maxPrefetchWorkers(for: targetUrl)
    tgLock.lock()
    defer { tgLock.unlock() }
    guard tgHeadersByUrl[targetUrl] != nil else { return (nil, nil, false) }
    if let cached = tgBlockCache[key] {
      if let pos = tgBlockOrder.firstIndex(of: key) {
        tgBlockOrder.remove(at: pos)
        tgBlockOrder.append(key)
      }
      return (cached, nil, false)
    }
    if let inFlight = tgInFlightBlocks[key] {
      // Only decrement `tgActivePrefetchCountByUrl` for standalone single-block prefetches;
      // multi-block batch streams (`tgInFlightWaiters[key] != nil`) manage their own single worker slot in `runTelegramMultiBlockBatch`!
      if !isPrefetch && tgInFlightIsPrefetch[key] == true && tgInFlightWaiters[key] == nil {
        tgInFlightIsPrefetch[key] = false
        tgActivePrefetchCountByUrl[targetUrl] = max(0, (tgActivePrefetchCountByUrl[targetUrl] ?? 1) - 1)
      }
      return (nil, inFlight, false)
    }
    if isPrefetch {
      if tgActiveBackgroundUrl != targetUrl {
        return (nil, nil, false)
      }
      let active = tgActivePrefetchCountByUrl[targetUrl] ?? 0
      if active >= maxWorkers {
        return (nil, nil, false)
      }
      tgActivePrefetchCountByUrl[targetUrl] = active + 1
    }
    let created = makeTask()
    tgInFlightBlocks[key] = created
    tgInFlightIsPrefetch[key] = isPrefetch
    return (nil, created, true)
  }

  private func completeTelegramBlockFetch(
    key: String,
    targetUrl: String,
    url: URL,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    isPrefetch: Bool,
    result: Data?
  ) {
    var shouldPump = false
    let prefix = "\(targetUrl)#"
    tgLock.lock()
    guard tgHeadersByUrl[targetUrl] != nil else {
      tgLock.unlock()
      return
    }
    let wasPrefetch = tgInFlightIsPrefetch[key] ?? isPrefetch
    tgInFlightBlocks.removeValue(forKey: key)
    tgInFlightIsPrefetch.removeValue(forKey: key)
    if wasPrefetch {
      let cur = tgActivePrefetchCountByUrl[targetUrl] ?? 1
      tgActivePrefetchCountByUrl[targetUrl] = max(0, cur - 1)
    }
    if let valid = result, !valid.isEmpty {
      let curPlayhead = tgPlayheadBlockByUrl[targetUrl] ?? 0
      if tgBlockCache[key] == nil {
        tgBlockOrder.append(key)
        while tgBlockOrder.count > Self.tgMaxCachedBlocks {
          // 1. Prefer evicting blocks from inactive URLs first
          if let inactiveIdx = tgBlockOrder.firstIndex(where: { !$0.hasPrefix(prefix) }) {
            let evictedKey = tgBlockOrder.remove(at: inactiveIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else if let playedIdx = tgBlockOrder.firstIndex(where: {
            guard $0.hasPrefix(prefix), let bIdx = Int64($0.dropFirst(prefix.count)) else { return false }
            return bIdx < curPlayhead - 2
          }) {
            // 2. Evict already-played blocks (`bIdx < curPlayhead - 2`) so future prefetched blocks in the lookahead window are never evicted!
            let evictedKey = tgBlockOrder.remove(at: playedIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else if let furthestIdx = tgBlockOrder.enumerated().max(by: { a, b in
            let aBlk = Int64(a.element.dropFirst(prefix.count)) ?? -1
            let bBlk = Int64(b.element.dropFirst(prefix.count)) ?? -1
            return aBlk < bBlk
          })?.offset {
            let evictedKey = tgBlockOrder.remove(at: furthestIdx)
            tgBlockCache.removeValue(forKey: evictedKey)
          } else {
            let evictedKey = tgBlockOrder.removeFirst()
            tgBlockCache.removeValue(forKey: evictedKey)
          }
        }
      }
      tgBlockCache[key] = valid
      shouldPump = (tgActiveBackgroundUrl == targetUrl)
    }
    tgLock.unlock()

    // Self-driving continuation: immediately launch the next 4 MB block in the 768 MB lookahead window!
    if shouldPump && !meta.contentType.hasPrefix("audio/") {
      pumpTelegramSlidingWindow(targetUrl: targetUrl, url: url, meta: meta)
    }
  }

  private func getOrFetchTelegramBlock(
    targetUrl: String,
    url: URL,
    headers: [String: String],
    blockIndex: Int64,
    meta: (totalSize: Int64, contentType: String, headerChunk: Data, stripPrefixBytes: Int),
    isPrefetch: Bool,
    retryCancelledPrefetch: Bool = true
  ) async -> Data? {
    let blockSize = Self.tgBlockSize
    let logicalStart = blockIndex * blockSize
    let logicalEnd = min(meta.totalSize - 1, logicalStart + blockSize - 1)
    guard logicalStart <= logicalEnd else { return nil }
    let effectiveUrl = resolvedCdnUrl(for: targetUrl, fallback: url)

    let key = "\(targetUrl)#\(blockIndex)"
    if !isPrefetch {
      let maxWorkers = maxPrefetchWorkers(for: targetUrl)
      var needPreempt = false
      var alreadyKnown = false
      tgLock.lock()
      if tgBlockCache[key] != nil || tgInFlightBlocks[key] != nil {
        alreadyKnown = true
      } else if (tgActivePrefetchCountByUrl[targetUrl] ?? 0) >= maxWorkers {
        needPreempt = true
      }
      tgLock.unlock()

      if !alreadyKnown {
        if needPreempt && cancelFurthestPrefetchBatch(for: targetUrl, neededBlock: blockIndex) {
          // Wait briefly for the cancelled prefetch stream's TCP FIN to release one of the CDN's `c=2` connection permits
          try? await Task.sleep(nanoseconds: 65_000_000)
        }
        if !meta.contentType.hasPrefix("audio/") {
          pumpTelegramSlidingWindow(targetUrl: targetUrl, url: effectiveUrl, meta: meta)
        }
      }
    }

    let state = lookupOrRegisterTelegramBlockFetch(
      key: key,
      targetUrl: targetUrl,
      isPrefetch: isPrefetch
    ) {
      Task<Data?, Never> { [weak self] in
        guard let self = self else { return nil }
        var fetchedResult: Data? = nil
        defer {
          self.completeTelegramBlockFetch(
            key: key,
            targetUrl: targetUrl,
            url: effectiveUrl,
            meta: meta,
            isPrefetch: isPrefetch,
            result: Task.isCancelled ? nil : fetchedResult
          )
        }
        let prefixOffset = Int64(meta.stripPrefixBytes)
        let expectedBlockLen = Int(logicalEnd - logicalStart + 1)

        // For Block 0, reuse the already-normalized 512 KB `meta.headerChunk` prefix (`0..<headerChunk.count`)
        if blockIndex == 0 && !meta.headerChunk.isEmpty {
          if meta.headerChunk.count >= expectedBlockLen {
            fetchedResult = Self.patchMp4Hev1ToHvc1IfNeeded(meta.headerChunk.subdata(in: 0..<expectedBlockLen))
            return fetchedResult
          }
          let remStart = Int64(meta.headerChunk.count) + prefixOffset
          let remEnd = logicalEnd + prefixOffset
          guard let tailData = await self.fetchTelegramRangeChunk(
            targetUrl: targetUrl,
            url: effectiveUrl,
            headers: headers,
            start: remStart,
            end: remEnd
          ) else {
            return nil
          }
          var combined = Data(capacity: meta.headerChunk.count + tailData.count)
          combined.append(meta.headerChunk)
          combined.append(tailData)
          let clamped = combined.count <= expectedBlockLen ? combined : combined.subdata(in: 0..<expectedBlockLen)
          fetchedResult = Self.patchMp4Hev1ToHvc1IfNeeded(clamped)
          return fetchedResult
        }

        let upStart = logicalStart + prefixOffset
        let upEnd = logicalEnd + prefixOffset
        if let rawData = await self.fetchTelegramRangeChunk(
          targetUrl: targetUrl,
          url: effectiveUrl,
          headers: headers,
          start: upStart,
          end: upEnd
        ) {
          fetchedResult = Self.patchMp4Hev1ToHvc1IfNeeded(rawData)
        }
        return fetchedResult
      }
    }

    if let cached = state.cached {
      return cached
    }
    guard let fetchTask = state.task else {
      return nil
    }
    let result = await fetchTask.value
    if result == nil && !isPrefetch && retryCancelledPrefetch && fetchTask.isCancelled {
      return await getOrFetchTelegramBlock(targetUrl: targetUrl, url: effectiveUrl, headers: headers,
        blockIndex: blockIndex, meta: meta, isPrefetch: false, retryCancelledPrefetch: false)
    }
    return result
  }

  private func fetchTelegramRangeChunk(
    targetUrl: String,
    url: URL,
    headers: [String: String],
    start: Int64,
    end: Int64
  ) async -> Data? {
    let expected = Int(end - start + 1)
    let primarySession = preferredTelegramOrMediaSession(for: targetUrl)
    let cdnUrl = resolvedCdnUrl(for: targetUrl, fallback: url)
    let fbUrl = fallbackRemoteUrl(for: targetUrl)
    let latestHeaders = getTgHeadersAndMeta(for: targetUrl).headers
    let effectiveHeaders = latestHeaders.isEmpty ? headers : latestHeaders
    let blockSlot = start / Self.tgBlockSize

    for attempt in 0..<4 {
      if Task.isCancelled { return nil }
      let reqUrl: URL = {
        if attempt <= 1 { return cdnUrl }
        if attempt == 2 { return url }
        return fbUrl ?? url
      }()
      var req = URLRequest(url: reqUrl)
      req.httpMethod = "GET"
      req.timeoutInterval = (attempt == 0 && primarySession !== directUrlSession && primarySession !== directStreamSession) ? 7.5 : 18.0
      for (k, v) in effectiveHeaders where !v.isEmpty {
        req.setValue(v, forHTTPHeaderField: k)
      }
      req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
      req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let useDirectPool = (attempt > 0 || primarySession === directStreamSession)
      if useDirectPool {
        // Dispatch across 16 independent URLSession instances so HTTP/2 (`h2`) CDNs open 16 separate physical TCP sockets
        let poolSess = directStreamSession(forSlot: blockSlot &+ Int64(attempt))
        if let d = await TvContinuousStreamSessionDelegate.shared.fetchRangeBlock(
          request: req,
          session: poolSess,
          startOffset: start,
          expectedBytes: expected
        ), d.count == expected {
          if attempt > 0 && primarySession !== directStreamSession {
            markTelegramUrlPreferDirect(targetUrl)
          }
          return d
        }
      } else if let (d, r) = try? await primarySession.data(for: req),
         let h = r as? HTTPURLResponse,
         h.statusCode == 206,
         h.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(start)-\(end)/") == true,
         d.count == expected {

        if attempt > 0 && primarySession !== directUrlSession {
          markTelegramUrlPreferDirect(targetUrl)
        }
        TvNetworkSpeedMonitor.shared.recordDownstreamBytes(d.count)
        return d
      } else if attempt == 0 && primarySession !== directUrlSession && primarySession !== directStreamSession {
        markTelegramUrlPreferDirect(targetUrl)
      }
      try? await Task.sleep(nanoseconds: UInt64((attempt + 1) * 150_000_000))
    }
    return nil
  }

  private func sendDataAsync(conn: NWConnection, data: Data) async -> Bool {
    await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
      conn.send(content: data, completion: .contentProcessed { err in
        cont.resume(returning: err == nil)
      })
    }
  }

  private static let directFailedLock = NSLock()
  private static var directFailedHostTimestamps: [String: TimeInterval] = [:]
  private static let directFailedHostTtl: TimeInterval = 600

  private static func hostCacheKey(for url: URL) -> String {
    let host = (url.host ?? "").lowercased()
    if let port = url.port {
      return "\(host):\(port)"
    }
    return host
  }

  private static func isHostMarkedDirectFailed(_ url: URL) -> Bool {
    let key = hostCacheKey(for: url)
    guard !key.isEmpty else { return false }
    directFailedLock.lock()
    defer { directFailedLock.unlock() }
    guard let ts = directFailedHostTimestamps[key] else { return false }
    if Date().timeIntervalSince1970 - ts > directFailedHostTtl {
      directFailedHostTimestamps.removeValue(forKey: key)
      return false
    }
    return true
  }

  private static func markHostDirectFailed(_ url: URL) {
    let key = hostCacheKey(for: url)
    guard !key.isEmpty, !isDomesticOrLocalUrl(url.absoluteString) else { return }
    directFailedLock.lock()
    directFailedHostTimestamps[key] = Date().timeIntervalSince1970
    directFailedLock.unlock()
  }

  private static func clearHostDirectFailed(_ url: URL) {
    let key = hostCacheKey(for: url)
    guard !key.isEmpty else { return }
    directFailedLock.lock()
    directFailedHostTimestamps.removeValue(forKey: key)
    directFailedLock.unlock()
  }

  static func unwrapServerVodProxyLinesInM3u8(_ text: String) -> String {
    guard text.contains("/api/vod/proxy") else { return text }
    func extractInnerUrl(_ raw: String) -> String? {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.contains("/api/vod/proxy") else { return nil }
      let full = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://"))
        ? trimmed
        : "http://localhost\(trimmed.hasPrefix("/") ? "" : "/")\(trimmed)"
      guard let comp = URLComponents(string: full),
            let inner = comp.queryItems?.first(where: { $0.name == "url" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
            inner.hasPrefix("http://") || inner.hasPrefix("https://") else {
        return nil
      }
      return inner
    }

    let lines = text.components(separatedBy: .newlines)
    var out: [String] = []
    out.reserveCapacity(lines.count)
    for raw in lines {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty {
        out.append("")
        continue
      }
      if line.hasPrefix("#") {
        if line.contains("/api/vod/proxy"),
           let uriRange = line.range(of: "URI=\"") {
          let afterStart = uriRange.upperBound
          if let endQuote = line[afterStart...].firstIndex(of: "\"") {
            let rawUri = String(line[afterStart..<endQuote])
            if let inner = extractInnerUrl(rawUri) {
              out.append(String(line[..<afterStart]) + inner + String(line[endQuote...]))
              continue
            }
          }
        }
        out.append(line)
      } else {
        out.append(extractInnerUrl(line) ?? line)
      }
    }
    return out.joined(separator: "\n")
  }

  private static func hasDisguisedImageHeaderMagic(_ data: Data) -> Bool {
    guard data.count >= 4 else { return false }
    let b0 = data[data.startIndex]
    let b1 = data[data.startIndex + 1]
    let b2 = data[data.startIndex + 2]
    let b3 = data[data.startIndex + 3]
    if b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47 { return true } // PNG
    if b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF { return true } // JPEG
    if b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38 { return true } // GIF8
    if b0 == 0x42 && b1 == 0x4D { return true } // BMP
    if b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46 { return true } // RIFF/WebP
    if b0 == 0x00 && b1 == 0x00 && b2 == 0x01 && b3 == 0x00 { return true } // ICO
    return false
  }

  static func stripDisguisedTsImageHeader(_ data: Data) -> Data {
    guard data.count >= 377,
          data[data.startIndex] != 0x47,
          hasDisguisedImageHeaderMagic(data) else {
      return data
    }
    let maxScan = min(data.count - 376, 4096)
    let base = data.startIndex
    for i in 1..<maxScan {
      if data[base + i] == 0x47 && data[base + i + 188] == 0x47 && data[base + i + 376] == 0x47 {
        return data.subdata(in: (base + i)..<data.endIndex)
      }
    }
    return data
  }

  private static func buildServerProxyFallbackRequest(
    targetUrl: String,
    headers: [String: String],
    timeout: TimeInterval
  ) -> URLRequest? {
    let rawBase = UserDefaults.standard.string(forKey: "tv_server_url") ?? "https://jp2.linsionwinwin.top:8081"
    let base = TvApiClient.normalizeBaseUrl(rawBase)
    guard !base.isEmpty,
          let target = URL(string: targetUrl),
          let host = target.host?.lowercased(),
          !host.isEmpty,
          host != "127.0.0.1",
          host != "localhost",
          !isDomesticOrLocalUrl(targetUrl) else {
      return nil
    }
    if let baseHost = URL(string: base)?.host?.lowercased(),
       host == baseHost,
       target.path.lowercased().hasPrefix("/api/") {
      return nil
    }
    var cleanHeaders: [String: String] = [:]
    for (k, v) in headers {
      let lower = k.lowercased()
      if lower != "cookie" && lower != "authorization" && lower != "host" && !v.isEmpty {
        cleanHeaders[k] = v
      }
    }
    guard var comp = URLComponents(string: "\(base)/api/vod/proxy") else { return nil }
    var items = [URLQueryItem(name: "url", value: targetUrl)]
    if !cleanHeaders.isEmpty,
       let jsonData = try? JSONSerialization.data(withJSONObject: cleanHeaders) {
      let b64 = jsonData.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
      items.append(URLQueryItem(name: "headers", value: b64))
    }
    comp.queryItems = items
    guard let proxyUrl = comp.url else { return nil }
    var req = URLRequest(url: proxyUrl)
    req.httpMethod = "GET"
    req.timeoutInterval = timeout
    req.setValue(
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
      forHTTPHeaderField: "User-Agent"
    )
    let secret = (UserDefaults.standard.string(forKey: "tv_auth_secret") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !secret.isEmpty {
      let token = secret.hasPrefix("auth_") ? secret : "auth_\(secret)"
      req.setValue("access_token=\(token)", forHTTPHeaderField: "Cookie")
    }
    return req
  }

  private func fetchAndRewritePlaylist(
    cfg: (gen: Int, gatewayUrl: String, streamUrl: String, headers: [String: String]),
    activeGen: Int
  ) async -> String? {
    if let cachedVod = await store.cachedVodPlaylist(forGen: activeGen) {
      return cachedVod
    }
    var activeStreamUrl = cfg.streamUrl
    var playlistFetch = await fetchRawPlaylist(urlStr: activeStreamUrl, headers: cfg.headers)
    if playlistFetch == nil, !cfg.gatewayUrl.isEmpty, cfg.gatewayUrl != activeStreamUrl {
      if let refreshed = await fetchRawPlaylist(urlStr: cfg.gatewayUrl, headers: cfg.headers) {
        playlistFetch = refreshed
        activeStreamUrl = refreshed.finalUrl.absoluteString
        await store.updateStreamUrl(activeStreamUrl, forGen: activeGen)
      }
    }
    guard var (text, finalUrl) = playlistFetch else { return nil }
    text = Self.unwrapServerVodProxyLinesInM3u8(text)

    // If this is a master playlist (#EXT-X-STREAM-INF), follow up to 2 levels of variant media playlists immediately
    let hasSeparateAudioRendition = text.range(
      of: "#EXT-X-MEDIA:[^\\r\\n]*TYPE=AUDIO[^\\r\\n]*URI=\"[^\"]+\"",
      options: [.regularExpression, .caseInsensitive]
    ) != nil
    for _ in 0..<2 where !hasSeparateAudioRendition {
      if !text.contains("#EXT-X-STREAM-INF") { break }
      let mLines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      let variants = mLines.filter { !$0.isEmpty && !$0.hasPrefix("#") }
      guard let bestVariant = variants.last ?? variants.first,
            let variantUrl = URL(string: bestVariant, relativeTo: finalUrl)?.absoluteURL,
            let childFetch = await fetchRawPlaylist(urlStr: variantUrl.absoluteString, headers: cfg.headers) else {
        break
      }
      text = Self.unwrapServerVodProxyLinesInM3u8(childFetch.text)
      finalUrl = childFetch.finalUrl
      await store.updateStreamUrl(finalUrl.absoluteString, forGen: activeGen)
    }

    let shouldFilterAds = (UserDefaults.standard.object(forKey: "tv_ad_filter") as? Bool) ?? true
    if shouldFilterAds && text.contains("#EXT-X-DISCONTINUITY") {
      text = TvApiClient.stripDiscontinuityAdsAndAbsolutize(m3u8Text: text, baseUrl: finalUrl)
    }

    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&+=?#")
    let localPort = self.port

    let lines = text.components(separatedBy: .newlines)
    var headerLines: [String] = ["#EXTM3U", "#EXT-X-VERSION:3"]
    var targetDurationLine = "#EXT-X-TARGETDURATION:10"
    var parsedSegments: [(inf: String, url: String, discontinuity: Bool, keyLine: String?, mapLine: String?)] = []
    var pendingInf: String? = nil
    var pendingDiscontinuity = false
    var currentKeyLine: String? = nil
    var currentMapLine: String? = nil
    var hasEndListTag = false
    var isExplicitVodTag = false

    for raw in lines {
      let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if t.isEmpty { continue }
      let upper = t.uppercased()
      if upper.hasPrefix("#EXT-X-TARGETDURATION") {
        targetDurationLine = t
      } else if upper.hasPrefix("#EXT-X-PLAYLIST-TYPE:VOD") {
        isExplicitVodTag = true
      } else if upper.hasPrefix("#EXT-X-ENDLIST") {
        hasEndListTag = true
      } else if upper.hasPrefix("#EXT-X-DISCONTINUITY") && !upper.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
        pendingDiscontinuity = true
      } else if upper.hasPrefix("#EXT-X-KEY") {
        currentKeyLine = Self.rewriteAttributeUriThroughProxy(
          in: t,
          baseUrl: finalUrl,
          localPort: localPort,
          activeGen: activeGen,
          allowed: allowed
        )
      } else if upper.hasPrefix("#EXT-X-MAP") {
        currentMapLine = Self.rewriteAttributeUriThroughProxy(
          in: t,
          baseUrl: finalUrl,
          localPort: localPort,
          activeGen: activeGen,
          allowed: allowed
        )
      } else if upper.hasPrefix("#EXTINF") {
        pendingInf = t
      } else if !t.hasPrefix("#") {
        let absSegUrl = URL(string: t, relativeTo: finalUrl)?.absoluteURL.absoluteString ?? t
        parsedSegments.append((
          inf: pendingInf ?? "#EXTINF:10.0,",
          url: absSegUrl,
          discontinuity: pendingDiscontinuity,
          keyLine: currentKeyLine,
          mapLine: currentMapLine
        ))
        pendingInf = nil
        pendingDiscontinuity = false
      }
    }

    // CRITICAL DISTINCTION:
    // - For VOD / finite playlists (`#EXT-X-ENDLIST` or `#EXT-X-PLAYLIST-TYPE:VOD` or >15 segments, such as 115 / AList movies),
    //   we MUST preserve ALL segments in exact sequential order (`0..<count`) and emit `#EXT-X-ENDLIST` so AVPlayer displays the exact full movie duration and plays sequentially!
    // - ONLY for genuine live TV streams (<=15 segments without `#EXT-X-ENDLIST`) do we use the 6-segment live sliding window (`mergeSlidingSegments`).
    let isVodPlaylist = hasEndListTag || isExplicitVodTag || parsedSegments.count > 15
    if isVodPlaylist {
      headerLines.append("#EXT-X-PLAYLIST-TYPE:VOD")
      headerLines.append(targetDurationLine)
      headerLines.append("#EXT-X-MEDIA-SEQUENCE:0")
      var lastEmittedKey: String? = nil
      var lastEmittedMap: String? = nil
      for seg in parsedSegments {
        if seg.discontinuity {
          headerLines.append("#EXT-X-DISCONTINUITY")
        }
        if seg.keyLine != lastEmittedKey {
          if let k = seg.keyLine {
            headerLines.append(k)
          }
          lastEmittedKey = seg.keyLine
        }
        if seg.mapLine != lastEmittedMap {
          if let m = seg.mapLine {
            headerLines.append(m)
          }
          lastEmittedMap = seg.mapLine
        }
        headerLines.append(seg.inf)
        let enc = seg.url.addingPercentEncoding(withAllowedCharacters: allowed) ?? seg.url
        headerLines.append("http://127.0.0.1:\(localPort)/seg.ts?gen=\(activeGen)&u=\(enc)")
      }
      headerLines.append("#EXT-X-ENDLIST")
      let rewritten = headerLines.joined(separator: "\n") + "\n"
      let allVodUrls = parsedSegments.map(\.url)
      await store.registerVodSegments(allVodUrls, forGen: activeGen)
      await store.setCachedVodPlaylist(rewritten, forGen: activeGen)

      // Immediately unleash the self-driving 16-worker parallel VOD/115/AList .ts segment prefetcher across the first 48 segments!
      pumpVodSegmentPrefetch(afterUrl: nil, activeGen: activeGen)
      return rewritten
    }

    if let k = currentKeyLine {
      headerLines.append(k)
    }
    if let m = currentMapLine {
      headerLines.append(m)
    }
    let simpleSegments = parsedSegments.map { (inf: $0.inf, url: $0.url) }
    let window = await store.mergeSlidingSegments(newSegments: simpleSegments, forGen: activeGen)
    guard !window.isEmpty else { return text }

    let firstSeq = window.first?.seq ?? 1
    headerLines.append(targetDurationLine)
    headerLines.append("#EXT-X-MEDIA-SEQUENCE:\(firstSeq)")

    for seg in window {
      headerLines.append(seg.infLine)
      let enc = seg.absoluteUrl.addingPercentEncoding(withAllowedCharacters: allowed) ?? seg.absoluteUrl
      headerLines.append("http://127.0.0.1:\(localPort)/seg.ts?gen=\(activeGen)&u=\(enc)")
    }

    // Prefetch up to the first 3 live segments in parallel
    let urlsToPrefetch = Array(window.prefix(3).map { $0.absoluteUrl })
    let sessionRef = self.preferredSession(for: activeStreamUrl)
    let fallbackSessionRef = self.directUrlSession
    let storeRef = self.store
    let pTask = Task {
      for segUrl in urlsToPrefetch {
        if Task.isCancelled { break }
        if await storeRef.cachedData(for: segUrl, gen: activeGen) != nil { continue }
        _ = await storeRef.fetchOrJoinSegment(url: segUrl, gen: activeGen) { u, h in
          await Self.downloadSegmentMultiRange(
            urlStr: u,
            headers: h,
            session: sessionRef,
            fallbackDirectSession: fallbackSessionRef
          )
        }
      }
    }
    await store.setPrefetchTask(pTask, forGen: activeGen)

    return headerLines.joined(separator: "\n") + "\n"
  }

  /// Self-driving 16-worker parallel `.ts` segment prefetcher that keeps up to 48 segments ahead of the playhead cached in RAM.
  private func pumpVodSegmentPrefetch(afterUrl: String?, activeGen: Int) {
    let storeRef = self.store
    let fallbackSessionRef = self.directUrlSession
    Task.detached(priority: .userInitiated) { [weak self] in
      guard let self = self else { return }
      let nextUrls = await storeRef.nextVodSegmentsToPrefetch(
        after: afterUrl,
        maxInFlight: 16,
        lookahead: 48,
        gen: activeGen
      )
      for segUrl in nextUrls {
        let sessionRef = self.preferredSession(for: segUrl)
        Task.detached(priority: .userInitiated) { [weak self] in
          if Task.isCancelled { return }
          if await storeRef.cachedData(for: segUrl, gen: activeGen) != nil { return }
          _ = await storeRef.fetchOrJoinSegment(url: segUrl, gen: activeGen) { u, h in
            await Self.downloadSegmentMultiRange(
              urlStr: u,
              headers: h,
              session: sessionRef,
              fallbackDirectSession: fallbackSessionRef
            )
          }
          self?.pumpVodSegmentPrefetch(afterUrl: nil, activeGen: activeGen)
        }
      }
    }
  }

  private func unwrapPlaylistResponseIfNeeded(
    data: Data,
    responseUrl: URL,
    headers: [String: String],
    session: URLSession
  ) async -> (text: String, finalUrl: URL)? {
    guard let text = String(data: data, encoding: .utf8)?.replacingOccurrences(of: "\u{FEFF}", with: "") else {
      return nil
    }
    if text.contains("#EXTM3U") {
      return (text, responseUrl)
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var extractedNextUrl: String? = nil
    var nextHeaders = headers
    if trimmed.hasPrefix("{"),
       let jsonData = trimmed.data(using: .utf8),
       let dict = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
      let rawU = (dict["direct_url"] as? String)
        ?? (dict["url"] as? String)
        ?? ((dict["data"] as? [String: Any])?["url"] as? String)
        ?? ""
      if !rawU.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let split = TvApiClient.splitUrlAndInlineHeaders(rawU)
        for (k, v) in split.headers { nextHeaders[k] = v }
        extractedNextUrl = URL(string: split.cleanUrl, relativeTo: responseUrl)?.absoluteURL.absoluteString ?? split.cleanUrl
      }
    } else if let htmlExtracted = TvApiClient.tryDecryptMacCmsPlayerAaaaUrl(html: trimmed, baseUrl: responseUrl) {
      let unwrapped = TvApiClient.unwrapEmbeddedDirectStreamUrl(htmlExtracted, baseHeaders: nextHeaders)
      nextHeaders = unwrapped.headers
      if nextHeaders["Referer"] == nil, let scheme = responseUrl.scheme, let host = responseUrl.host {
        nextHeaders["Referer"] = "\(scheme)://\(host)/"
      }
      extractedNextUrl = URL(string: unwrapped.url, relativeTo: responseUrl)?.absoluteURL.absoluteString ?? unwrapped.url
    }

    if let nextUrlStr = extractedNextUrl,
       let nextUrl = URL(string: nextUrlStr),
       nextUrl != responseUrl {
      var req = URLRequest(url: nextUrl)
      req.httpMethod = "GET"
      req.timeoutInterval = 7.5
      for (k, v) in nextHeaders where !v.isEmpty {
        req.setValue(v, forHTTPHeaderField: k)
      }
      if let (nextData, nextResp) = try? await session.data(for: req),
         let http = nextResp as? HTTPURLResponse,
         (200..<300).contains(http.statusCode),
         let nextText = String(data: nextData, encoding: .utf8),
         nextText.contains("#EXTM3U") {
        TvNetworkSpeedMonitor.shared.recordDownstreamBytes(nextData.count)
        return (nextText, nextResp.url ?? nextUrl)
      }
    }
    return nil
  }

  private func fetchRawPlaylist(urlStr: String, headers: [String: String]) async -> (text: String, finalUrl: URL)? {
    let unwrappedInput = TvApiClient.unwrapEmbeddedDirectStreamUrl(urlStr, baseHeaders: headers)
    var effectiveUrlStr = unwrappedInput.url
    let effectiveHeaders = unwrappedInput.headers
    var logicalFinalUrl = URL(string: effectiveUrlStr)
    var preferServerProxyFirst = false
    if effectiveUrlStr.contains("/api/vod/proxy"),
       let comp = URLComponents(string: effectiveUrlStr),
       let inner = comp.queryItems?.first(where: { $0.name == "url" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
       let innerUrl = URL(string: inner),
       inner.hasPrefix("http") {
      effectiveUrlStr = inner
      logicalFinalUrl = innerUrl
      preferServerProxyFirst = true
    }
    guard let u = URL(string: effectiveUrlStr),
          let logicalBase = logicalFinalUrl else { return nil }

    // ONLY use server proxy if the URL was explicitly a `/api/vod/proxy` server relay URL chosen by the user!
    if preferServerProxyFirst {
      if let srvReq = Self.buildServerProxyFallbackRequest(targetUrl: effectiveUrlStr, headers: effectiveHeaders, timeout: 8.5),
         let (data, resp) = try? await directUrlSession.data(for: srvReq),
         let http = resp as? HTTPURLResponse,
         (200..<300).contains(http.statusCode),
         let resolved = await unwrapPlaylistResponseIfNeeded(data: data, responseUrl: logicalBase, headers: effectiveHeaders, session: directUrlSession) {
        TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
        return resolved
      }
    }

    var req = URLRequest(url: u)
    req.httpMethod = "GET"
    req.timeoutInterval = 8.0
    for (k, v) in effectiveHeaders where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    let sess = preferredSession(for: effectiveUrlStr)
    if sess === directUrlSession {
      if let data = await TvContinuousStreamSessionDelegate.shared.fetchSegmentData(request: req, session: directStreamSession),
         let resolved = await unwrapPlaylistResponseIfNeeded(data: data, responseUrl: logicalBase, headers: effectiveHeaders, session: directUrlSession) {
        return resolved
      }
    }
    if let (data, resp) = try? await sess.data(for: req),
       let http = resp as? HTTPURLResponse,
       (200..<300).contains(http.statusCode),
       let finalUrl = resp.url,
       let resolved = await unwrapPlaylistResponseIfNeeded(data: data, responseUrl: finalUrl, headers: effectiveHeaders, session: sess) {
      TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
      return resolved
    }
    // If proxy node failed or blocked the VOD CDN, immediately fall back to directStreamSession / directUrlSession
    if sess !== directUrlSession {
      var directReq = req
      directReq.timeoutInterval = 8.0
      if let data = await TvContinuousStreamSessionDelegate.shared.fetchSegmentData(request: directReq, session: directStreamSession),
         let resolved = await unwrapPlaylistResponseIfNeeded(data: data, responseUrl: logicalBase, headers: effectiveHeaders, session: directUrlSession) {
        return resolved
      }
      if let (data, resp) = try? await directUrlSession.data(for: directReq),
         let http = resp as? HTTPURLResponse,
         (200..<300).contains(http.statusCode),
         let finalUrl = resp.url,
         let resolved = await unwrapPlaylistResponseIfNeeded(data: data, responseUrl: finalUrl, headers: effectiveHeaders, session: directUrlSession) {
        TvNetworkSpeedMonitor.shared.recordDownstreamBytes(data.count)
        return resolved
      }
    }
    return nil
  }

  /// Downloads a `.ts` segment using 8 parallel HTTP Range requests (`HTTP 206 Partial Content`) when supported on throttled overseas IPTV CDNs,
  /// or via `directStreamSession` (`TvContinuousStreamSessionDelegate`) with real-time packet-level speed metering and 302 redirect header preservation.
  /// Never automatically falls back to `/api/vod/proxy` server relay!
  private static func downloadSegmentMultiRange(
    urlStr: String,
    headers: [String: String],
    session: URLSession,
    fallbackDirectSession: URLSession? = nil
  ) async -> Data? {
    guard let u = URL(string: urlStr) else { return nil }
    let directSession = fallbackDirectSession ?? session
    let streamSession = TvLocalHlsProxyServer.shared.directStreamSession

    if TvLocalProxyTunnelServer.shared.isProxyActive && !isDomesticOrLocalUrl(urlStr) {
      var totalLength = 0
      var supportsRange = false
      do {
        var headReq = URLRequest(url: u)
        headReq.httpMethod = "HEAD"
        headReq.timeoutInterval = 2.5
        for (k, v) in headers where !v.isEmpty {
          headReq.setValue(v, forHTTPHeaderField: k)
        }
        let (_, resp) = try await session.data(for: headReq)
        if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
          totalLength = Int(resp.expectedContentLength)
          let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? http.value(forHTTPHeaderField: "accept-ranges") ?? "").lowercased()
          supportsRange = acceptRanges.contains("bytes")
        }
      } catch {}

      if totalLength > 320_000 && supportsRange {
        let parts = 8
        let chunkSize = (totalLength + parts - 1) / parts
        let multiResult: Data? = await withTaskGroup(of: (Int, Data?)?.self) { group in
          for i in 0..<parts {
            let start = i * chunkSize
            let end = min(totalLength - 1, (i + 1) * chunkSize - 1)
            if start > end { continue }
            group.addTask {
              for attempt in 0..<2 {
                if Task.isCancelled { return nil }
                var rReq = URLRequest(url: u)
                rReq.httpMethod = "GET"
                rReq.timeoutInterval = attempt == 0 ? 5.5 : 8.0
                for (k, v) in headers where !v.isEmpty {
                  rReq.setValue(v, forHTTPHeaderField: k)
                }
                rReq.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                if let (d, r) = try? await session.data(for: rReq),
                   let h = r as? HTTPURLResponse,
                   h.statusCode == 206,
                   d.count == (end - start + 1) {
                  TvNetworkSpeedMonitor.shared.recordDownstreamBytes(d.count)
                  return (i, d)
                }
              }
              return (i, nil)
            }
          }

          var chunks = Array<Data?>(repeating: nil, count: parts)
          for await item in group {
            guard let (idx, d) = item, let validChunk = d else {
              group.cancelAll()
              return nil
            }
            chunks[idx] = validChunk
          }
          var combined = Data(capacity: totalLength)
          for c in chunks {
            guard let c = c else { return nil }
            combined.append(c)
          }
          return combined.count == totalLength ? combined : nil
        }

        if let fastData = multiResult {
          return stripDisguisedTsImageHeader(fastData)
        }
      }
    }

    var getReq = URLRequest(url: u)
    getReq.httpMethod = "GET"
    getReq.timeoutInterval = 18.0
    for (k, v) in headers where !v.isEmpty {
      getReq.setValue(v, forHTTPHeaderField: k)
    }

    if session === directSession {
      if let d = await TvContinuousStreamSessionDelegate.shared.fetchSegmentData(
        request: getReq,
        session: streamSession
      ), !d.isEmpty {
        return stripDisguisedTsImageHeader(d)
      }
    } else {
      if let (d, r) = try? await session.data(for: getReq),
         let h = r as? HTTPURLResponse,
         (200..<300).contains(h.statusCode),
         !d.isEmpty {
        TvNetworkSpeedMonitor.shared.recordDownstreamBytes(d.count)
        return stripDisguisedTsImageHeader(d)
      }
    }

    // Fallback to direct streaming session if proxy tunnel timed out or was rejected by the video CDN
    if let d = await TvContinuousStreamSessionDelegate.shared.fetchSegmentData(
      request: getReq,
      session: streamSession
    ), !d.isEmpty {
      return stripDisguisedTsImageHeader(d)
    }
    return nil
  }

  private static func rewriteAttributeUriThroughProxy(
    in line: String,
    baseUrl: URL,
    localPort: UInt16,
    activeGen: Int,
    allowed: CharacterSet
  ) -> String {
    guard let uriRange = line.range(of: "URI=\"") else { return line }
    let afterStart = uriRange.upperBound
    guard let endQuote = line[afterStart...].firstIndex(of: "\"") else { return line }
    let rawUri = String(line[afterStart..<endQuote])
    guard let absUri = URL(string: rawUri, relativeTo: baseUrl)?.absoluteURL.absoluteString else { return line }
    let enc = absUri.addingPercentEncoding(withAllowedCharacters: allowed) ?? absUri
    let proxied = "http://127.0.0.1:\(localPort)/seg.ts?gen=\(activeGen)&u=\(enc)"
    return String(line[..<afterStart]) + proxied + String(line[endQuote...])
  }

  private static func sliceData(_ data: Data, rangeSpec: String) -> (Data, String)? {
    let total = data.count
    guard total > 0 else { return nil }
    let parts = rangeSpec.components(separatedBy: "-")
    guard parts.count == 2, let start = Int(parts[0]), start >= 0, start < total else { return nil }
    let end: Int
    if parts[1].isEmpty {
      end = total - 1
    } else if let parsedEnd = Int(parts[1]) {
      end = min(total - 1, parsedEnd)
    } else {
      return nil
    }
    guard start <= end else { return nil }
    let slice = data.subdata(in: start..<(end + 1))
    return (slice, "bytes \(start)-\(end)/\(total)")
  }

  private func sendResponse(
    conn: NWConnection,
    status: String,
    contentType: String,
    extraHeaders: [String] = [],
    body: Data,
    isHead: Bool
  ) {
    var headerLines = [
      "HTTP/1.1 \(status)",
      "Content-Type: \(contentType)",
      "Content-Length: \(body.count)",
      "Access-Control-Allow-Origin: *",
      "Connection: close"
    ]
    headerLines.append(contentsOf: extraHeaders)
    let headerStr = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
    var payload = Data(headerStr.utf8)
    if !isHead && !body.isEmpty {
      payload.append(body)
    }
    conn.send(content: payload, completion: .contentProcessed { _ in
      conn.cancel()
    })
  }
}

final class InsecureSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    var redirected = request
    if let orig = task.originalRequest {
      for headerName in ["User-Agent", "Range", "Accept-Encoding"] {
        if redirected.value(forHTTPHeaderField: headerName) == nil,
           let val = orig.value(forHTTPHeaderField: headerName), !val.isEmpty {
          redirected.setValue(val, forHTTPHeaderField: headerName)
        }
      }
      var mergedCookie = orig.value(forHTTPHeaderField: "Cookie") ?? ""
      if let sc = response.value(forHTTPHeaderField: "Set-Cookie") ?? response.value(forHTTPHeaderField: "set-cookie"),
         let firstPair = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
         firstPair.contains("=") {
        if !mergedCookie.contains(firstPair) {
          mergedCookie = mergedCookie.isEmpty ? firstPair : "\(mergedCookie); \(firstPair)"
        }
      }
      if !mergedCookie.isEmpty {
        redirected.setValue(mergedCookie, forHTTPHeaderField: "Cookie")
      }
      if let origReferer = orig.value(forHTTPHeaderField: "Referer"), !origReferer.isEmpty {
        redirected.setValue(origReferer, forHTTPHeaderField: "Referer")
      }
    }
    completionHandler(redirected)
  }
}

final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    // Stop at redirect response so caller can inspect Location header without streaming video body
    completionHandler(nil)
  }
}

final class TvApiClient {
  var baseUrl: String
  var authSecret: String
  var preferDirectPlayback: Bool
  let session: URLSession
  let imageSession: URLSession
  let noRedirectSession: URLSession

  init(baseUrl: String, authSecret: String, preferDirectPlayback: Bool = true) {
    self.baseUrl = TvApiClient.normalizeBaseUrl(baseUrl)
    self.authSecret = authSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    self.preferDirectPlayback = preferDirectPlayback
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = 14
    config.timeoutIntervalForResource = 45
    config.httpMaximumConnectionsPerHost = 24
    config.httpShouldSetCookies = true
    self.session = URLSession(
      configuration: config,
      delegate: InsecureSessionDelegate(),
      delegateQueue: nil
    )

    let imgConfig = URLSessionConfiguration.default
    imgConfig.timeoutIntervalForRequest = 12
    imgConfig.timeoutIntervalForResource = 28
    imgConfig.httpMaximumConnectionsPerHost = 16
    imgConfig.httpShouldSetCookies = true
    self.imageSession = URLSession(
      configuration: imgConfig,
      delegate: InsecureSessionDelegate(),
      delegateQueue: nil
    )

    let redirConfig = URLSessionConfiguration.ephemeral
    redirConfig.timeoutIntervalForRequest = 2.5
    redirConfig.timeoutIntervalForResource = 3.5
    self.noRedirectSession = URLSession(
      configuration: redirConfig,
      delegate: NoRedirectSessionDelegate(),
      delegateQueue: nil
    )
    _ = TvLocalHlsProxyServer.shared
  }

  func handleEnterBackground() {
    TvLocalHlsProxyServer.shared.handleEnterBackground()
  }

  func handleEnterForeground() {
    redirectUrlCache.removeAll()
    session.reset {}
    imageSession.reset {}
    noRedirectSession.reset {}
    TvLocalHlsProxyServer.shared.handleEnterForeground()
    TvSmbClient.shared.handleEnterForeground()
  }

  static func normalizeBaseUrl(_ raw: String) -> String {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed.isEmpty ? "https://jp2.linsionwinwin.top:8081" : trimmed
  }

  var cookieHeaderValue: String {
    let secret = authSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !secret.isEmpty else { return "" }
    let token = secret.hasPrefix("auth_") ? secret : "auth_\(secret)"
    return "access_token=\(token)"
  }

  var authHeaders: [String: String] {
    var headers: [String: String] = [
      "Accept": "application/json",
      "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    ]
    let cookie = cookieHeaderValue
    if !cookie.isEmpty {
      headers["Cookie"] = cookie
    }
    return headers
  }

  func makeEndpointUrl(_ path: String, queryItems: [URLQueryItem] = []) -> URL? {
    let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
    guard var components = URLComponents(string: "\(baseUrl)\(normalizedPath)") else {
      return nil
    }
    if !queryItems.isEmpty {
      components.queryItems = (components.queryItems ?? []) + queryItems
    }
    return components.url
  }

  func buildProxiedImageUrl(_ rawUrl: String) -> String {
    let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    if trimmed.hasPrefix("/api/vod/image") {
      return "\(baseUrl)\(trimmed)"
    }
    if trimmed.contains("/api/telegram/") {
      return trimmed.hasPrefix("http") ? trimmed : "\(baseUrl)\(trimmed)"
    }
    return makeEndpointUrl("/api/vod/image", queryItems: [URLQueryItem(name: "url", value: trimmed)])?.absoluteString ?? trimmed
  }

  private static let inlineHeaderRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: "@(Referer|Referrer|User-Agent|UA|Cookie|Origin|Authorization|Accept)=",
    options: [.caseInsensitive]
  )

  private static let cctvMatchRegex: NSRegularExpression? = try? NSRegularExpression(
    pattern: "^CCTV(\\d+\\+?)"
  )

  private var liveChannelListCache: [String: [TvLiveChannel]] = [:]
  private var redirectUrlCache: [String: (url: String, expiresAt: Date)] = [:]

  nonisolated static func splitUrlAndInlineHeaders(_ rawUrl: String) -> (cleanUrl: String, headers: [String: String]) {
    var working = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !working.isEmpty else { return ("", [:]) }

    // Ultra-fast path for standard URLs without inline @Header=, |Header=, or $suffix
    if !working.contains("@") && !working.contains("|") && !working.contains("$") {
      while working.hasSuffix("?") {
        working.removeLast()
      }
      return (working, [:])
    }

    if working.contains("$"), !working.hasPrefix("http") {
      let parts = working.components(separatedBy: "$")
      if let last = parts.last, last.hasPrefix("http") {
        working = last.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    var headers: [String: String] = [:]
    func putHeader(_ rawKey: String, _ rawVal: String) {
      let k = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
      let v = (rawVal.removingPercentEncoding ?? rawVal).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !k.isEmpty, !v.isEmpty else { return }
      let lower = k.lowercased()
      if lower == "user-agent" || lower == "ua" {
        headers["User-Agent"] = v
      } else if lower == "referer" || lower == "referrer" {
        headers["Referer"] = v
      } else if lower == "origin" {
        headers["Origin"] = v
      } else if lower == "cookie" {
        headers["Cookie"] = v
      } else {
        headers[k] = v
      }
    }

    if working.contains("@"), let regex = inlineHeaderRegex {
      let nsWorking = working as NSString
      let matches = regex.matches(in: working, range: NSRange(location: 0, length: nsWorking.length))
      if let first = matches.first {
        for (i, m) in matches.enumerated() {
          let key = nsWorking.substring(with: m.range(at: 1))
          let valStart = m.range.location + m.range.length
          let valEnd = (i + 1 < matches.count) ? matches[i + 1].range.location : nsWorking.length
          if valEnd > valStart {
            var val = nsWorking.substring(with: NSRange(location: valStart, length: valEnd - valStart))
            if let pIdx = val.firstIndex(of: "|") {
              val = String(val[..<pIdx])
            }
            putHeader(key, val)
          }
        }
        working = nsWorking.substring(to: first.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    if let pipeIdx = working.firstIndex(of: "|") {
      let tail = String(working[working.index(after: pipeIdx)...])
      working = String(working[..<pipeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
      for kv in tail.components(separatedBy: "&") {
        if let eq = kv.firstIndex(of: "=") {
          putHeader(String(kv[..<eq]), String(kv[kv.index(after: eq)...]))
        }
      }
    }

    if let dollarIdx = working.firstIndex(of: "$"), working.hasPrefix("http") {
      working = String(working[..<dollarIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    while working.hasSuffix("?") {
      working.removeLast()
    }
    return (working, headers)
  }

  func requestJson(
    url: URL,
    method: String = "GET",
    body: Any? = nil,
    extraHeaders: [String: String] = [:],
    includeAuth: Bool = true,
    timeout: TimeInterval = 22
  ) async throws -> Any {
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = timeout
    if includeAuth {
      for (k, v) in authHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
    } else {
      req.setValue(
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
        forHTTPHeaderField: "User-Agent"
      )
      req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
    }
    for (k, v) in extraHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let body = body {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.data(for: req)
    } catch {
      session.reset {}
      TvLocalHlsProxyServer.shared.handleEnterForeground()
      (data, response) = try await session.data(for: req)
    }
    if let http = response as? HTTPURLResponse {
      if http.statusCode == 401 || http.statusCode == 403 {
        throw NSError(
          domain: "TvApiClient",
          code: http.statusCode,
          userInfo: [NSLocalizedDescriptionKey: "登录认证失败 (\(http.statusCode))，请检查服务器地址与访问密码"]
        )
      }
      if http.statusCode < 200 || http.statusCode >= 300 {
        var msg = "请求失败 (HTTP \(http.statusCode))"
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = dict["error"] as? String, !err.isEmpty {
          msg = err
        }
        throw NSError(domain: "TvApiClient", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
      }
    }
    if data.isEmpty { return [:] as [String: Any] }
    if let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
      return obj
    }
    if let str = String(data: data, encoding: .utf8),
       let brace = str.firstIndex(of: "{"),
       let sliceData = String(str[brace...]).data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: sliceData, options: [.fragmentsAllowed]) {
      return obj
    }
    throw NSError(domain: "TvApiClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "返回数据格式无法解析"])
  }

  func login(password: String) async -> Bool {
    guard let url = makeEndpointUrl("/api/login") else { return false }
    do {
      var req = URLRequest(url: url)
      req.httpMethod = "POST"
      req.timeoutInterval = 12
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: ["password": password])
      let (_, response) = try await session.data(for: req)
      if let http = response as? HTTPURLResponse, http.statusCode == 200 {
        self.authSecret = password
        return true
      }
      return false
    } catch {
      return false
    }
  }

  // MARK: - 1. VOD Sources / List / Search / Detail

  func fetchVodSources() async throws -> [TvVodSource] {
    var results: [TvVodSource] = []

    if let settingsUrl = makeEndpointUrl("/api/settings"),
       let json = try? await requestJson(url: settingsUrl) as? [String: Any],
       let rawCustom = json["vod_sources"] as? [[String: Any]] {
      for (idx, item) in rawCustom.enumerated() {
        let name = Self.stringValue(item["name"], fallback: "资源站 \(idx + 1)")
        let api = Self.stringValue(item["api"], fallback: Self.stringValue(item["url"])).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.isEmpty else { continue }
        results.append(
          TvVodSource(
            id: "custom_\(idx)",
            name: name,
            api: api,
            isTvBox: false,
            customIndex: idx,
            tvboxType: 1,
            tvboxSiteIndex: -1,
            tvboxSourceIndex: -1,
            tvboxSourceName: "",
            searchable: true
          )
        )
      }
    }

    if let tvboxUrl = makeEndpointUrl("/api/tvbox/sites"),
       let rawAny = try? await requestJson(url: tvboxUrl) {
      let rawSites: [[String: Any]]
      if let arr = rawAny as? [[String: Any]] {
        rawSites = arr
      } else if let dict = rawAny as? [String: Any], let arr = dict["sites"] as? [[String: Any]] {
        rawSites = arr
      } else {
        rawSites = []
      }

      for (idx, item) in rawSites.enumerated() {
        let type = Self.intValue(item["type"], fallback: 1)
        let api = Self.stringValue(item["api"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (type == 0 || type == 1 || type == 3 || type == 4), !api.isEmpty else { continue }
        let siteIndex = Self.intValue(item["site_index"], fallback: idx)
        let sourceIndex = Self.intValue(item["source_index"], fallback: 0)
        let name = Self.stringValue(item["name"], fallback: "TVBox 站点")
        let sourceName = Self.stringValue(item["source_name"])
        let searchable = Self.intValue(item["searchable"], fallback: 1) != 0
        results.append(
          TvVodSource(
            id: "tvbox_\(sourceIndex)_\(siteIndex)",
            name: name,
            api: api,
            isTvBox: true,
            customIndex: -1,
            tvboxType: type,
            tvboxSiteIndex: siteIndex,
            tvboxSourceIndex: sourceIndex,
            tvboxSourceName: sourceName,
            searchable: searchable
          )
        )
      }
    }

    return results
  }

  private func canDirectCms(_ source: TvVodSource) -> Bool {
    guard preferDirectPlayback else { return false }
    if source.isTvBox && source.tvboxType != 1 { return false }
    let api = source.api.trimmingCharacters(in: .whitespacesAndNewlines)
    guard api.hasPrefix("http://") || api.hasPrefix("https://") else { return false }
    if api.contains("://127.0.0.1") || api.contains("://localhost") { return false }
    let lower = api.lowercased()
    if lower.hasSuffix(".js") || lower.hasSuffix(".py") || lower.contains("/xml") || lower.contains("/vod/at/xml") {
      return false
    }
    return true
  }

  private func makeDirectCmsUrl(_ api: String, params: [URLQueryItem]) -> URL? {
    guard var comp = URLComponents(string: api) else { return nil }
    var existing = (comp.queryItems ?? []).filter { item in
      !(params.contains(where: { $0.name == "ac" }) && item.name == "ac")
    }
    existing.append(contentsOf: params)
    comp.queryItems = existing
    return comp.url
  }

  func fetchVodList(
    source: TvVodSource,
    page: Int = 1,
    typeId: String? = nil
  ) async throws -> TvVodListResponse {
    let cleanTypeId = (typeId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    if canDirectCms(source) {
      var detailParams = [
        URLQueryItem(name: "ac", value: "detail"),
        URLQueryItem(name: "pg", value: String(page)),
      ]
      if !cleanTypeId.isEmpty {
        detailParams.append(URLQueryItem(name: "t", value: cleanTypeId))
      }
      if let directUrl = makeDirectCmsUrl(source.api, params: detailParams),
         let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 5.5) as? [String: Any],
         let rawList = dict["list"] as? [[String: Any]],
         !rawList.isEmpty {
        var rawClasses = (dict["class"] as? [[String: Any]]) ?? []
        if rawClasses.isEmpty, page == 1, cleanTypeId.isEmpty,
           let listUrl = makeDirectCmsUrl(
             source.api,
             params: [URLQueryItem(name: "ac", value: "list"), URLQueryItem(name: "pg", value: "1")]
           ),
           let classDict = try? await requestJson(url: listUrl, includeAuth: false, timeout: 4.5) as? [String: Any],
           let fetchedClasses = classDict["class"] as? [[String: Any]] {
          rawClasses = fetchedClasses
        }
        let parsed = Self.parseVodListDict(dict, overrideClasses: rawClasses, source: source, page: page)
        if !parsed.items.isEmpty {
          return parsed
        }
      }
    }

    var query = source.queryItems + [URLQueryItem(name: "pg", value: String(page))]
    if !cleanTypeId.isEmpty {
      query.append(URLQueryItem(name: "t", value: cleanTypeId))
    }
    guard let url = makeEndpointUrl("/api/vod/list", queryItems: query) else {
      return TvVodListResponse(categories: [], items: [], pageCount: 1, resolvedTypeId: nil)
    }

    if let dict = try? await requestJson(url: url, timeout: source.isTvBox ? 16 : 14) as? [String: Any] {
      var parsed = Self.parseVodListDict(dict, overrideClasses: nil, source: source, page: page)
      // Auto-fetch first category if TVBox spider returns empty home list but non-empty categories
      if cleanTypeId.isEmpty && page == 1 && parsed.items.isEmpty && !parsed.categories.isEmpty {
        let firstCatId = parsed.categories[0].typeId
        if !firstCatId.isEmpty {
          let catQuery = source.queryItems + [
            URLQueryItem(name: "pg", value: "1"),
            URLQueryItem(name: "t", value: firstCatId),
          ]
          if let catUrl = makeEndpointUrl("/api/vod/list", queryItems: catQuery),
             let catDict = try? await requestJson(url: catUrl, timeout: 16) as? [String: Any] {
            let catParsed = Self.parseVodListDict(catDict, overrideClasses: nil, source: source, page: 1)
            if !catParsed.items.isEmpty {
              parsed = TvVodListResponse(
                categories: parsed.categories,
                items: catParsed.items,
                pageCount: catParsed.pageCount,
                resolvedTypeId: firstCatId
              )
            }
          }
        }
      }
      if !parsed.items.isEmpty || !parsed.categories.isEmpty {
        return parsed
      }
    }

    // Fallback for TVBox type==1 standard HTTP CMS JSON
    if source.isTvBox && source.tvboxType == 1 && (source.api.hasPrefix("http://") || source.api.hasPrefix("https://")) {
      var detailParams = [
        URLQueryItem(name: "ac", value: "detail"),
        URLQueryItem(name: "pg", value: String(page)),
      ]
      if !cleanTypeId.isEmpty {
        detailParams.append(URLQueryItem(name: "t", value: cleanTypeId))
      }
      if let directUrl = makeDirectCmsUrl(source.api, params: detailParams),
         let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 6) as? [String: Any] {
        return Self.parseVodListDict(dict, overrideClasses: nil, source: source, page: page)
      }
    }

    return TvVodListResponse(categories: [], items: [], pageCount: 1, resolvedTypeId: nil)
  }

  func searchVod(source: TvVodSource, keyword: String) async -> [TvVodItem] {
    let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    if canDirectCms(source),
       let directUrl = makeDirectCmsUrl(
         source.api,
         params: [
           URLQueryItem(name: "ac", value: "detail"),
           URLQueryItem(name: "wd", value: trimmed),
         ]
       ),
       let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 5.5) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]],
       !rawList.isEmpty {
      return rawList.compactMap { Self.parseVodItem($0, source: source) }
    }

    let query = source.queryItems + [URLQueryItem(name: "wd", value: trimmed)]
    if let url = makeEndpointUrl("/api/vod/search", queryItems: query),
       let dict = try? await requestJson(url: url, timeout: source.isTvBox ? 15 : 12) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]],
       !rawList.isEmpty {
      return rawList.compactMap { Self.parseVodItem($0, source: source) }
    }

    if source.isTvBox && source.tvboxType == 1,
       let directUrl = makeDirectCmsUrl(
         source.api,
         params: [
           URLQueryItem(name: "ac", value: "detail"),
           URLQueryItem(name: "wd", value: trimmed),
         ]
       ),
       let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 6) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]] {
      return rawList.compactMap { Self.parseVodItem($0, source: source) }
    }

    return []
  }

  func fetchVodDetail(source: TvVodSource, vodId: String) async throws -> TvVodDetail? {
    if canDirectCms(source),
       let directUrl = makeDirectCmsUrl(
         source.api,
         params: [
           URLQueryItem(name: "ac", value: "detail"),
           URLQueryItem(name: "ids", value: vodId),
         ]
       ),
       let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 4.5) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]],
       let first = rawList.first {
      let detail = Self.parseVodDetail(first)
      if !detail.playGroups.isEmpty {
        return detail
      }
    }

    let query = source.queryItems + [URLQueryItem(name: "ids", value: vodId)]
    if let url = makeEndpointUrl("/api/vod/detail", queryItems: query),
       let dict = try? await requestJson(url: url, timeout: source.isTvBox ? 16 : 14) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]],
       let first = rawList.first {
      return Self.parseVodDetail(first)
    }

    if source.isTvBox && source.tvboxType == 1,
       let directUrl = makeDirectCmsUrl(
         source.api,
         params: [
           URLQueryItem(name: "ac", value: "detail"),
           URLQueryItem(name: "ids", value: vodId),
         ]
       ),
       let dict = try? await requestJson(url: directUrl, includeAuth: false, timeout: 6) as? [String: Any],
       let rawList = dict["list"] as? [[String: Any]],
       let first = rawList.first {
      return Self.parseVodDetail(first)
    }

    return nil
  }

  // MARK: - 2. Playback URL Resolution & M3U8 Ad Stripping

  private nonisolated static func isLikelyDirectMediaUri(_ uri: URL) -> Bool {
    guard let scheme = uri.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
      return false
    }
    let pathLower = uri.path.lowercased()
    if pathLower.hasSuffix(".html") || pathLower.hasSuffix(".htm") || pathLower.hasSuffix(".shtml") {
      return false
    }
    return pathLower.hasSuffix(".m3u8")
      || pathLower.hasSuffix(".mp4")
      || pathLower.hasSuffix(".flv")
      || pathLower.hasSuffix(".ts")
      || pathLower.hasSuffix(".mkv")
      || pathLower.hasSuffix(".webm")
      || pathLower.hasSuffix(".m4v")
      || pathLower.contains(".m3u8/")
  }

  nonisolated static func unwrapEmbeddedDirectStreamUrl(
    _ rawUrl: String,
    baseHeaders: [String: String] = [:]
  ) -> (url: String, headers: [String: String]) {
    var currentRaw = rawUrl
    var mergedHeaders = baseHeaders
    let queryKeys = ["url", "v", "src", "play", "video", "u", "vid", "m3u8", "target", "id"]

    for depth in 0..<2 {
      let split = splitUrlAndInlineHeaders(currentRaw)
      for (k, v) in split.headers { mergedHeaders[k] = v }
      guard let uri = URL(string: split.cleanUrl),
            let scheme = uri.scheme?.lowercased(),
            scheme == "http" || scheme == "https" else {
        return (split.cleanUrl, mergedHeaders)
      }
      if isLikelyDirectMediaUri(uri) {
        return (split.cleanUrl, mergedHeaders)
      }

      var candidates: [String] = []
      if let comp = URLComponents(url: uri, resolvingAgainstBaseURL: false) {
        if let qItems = comp.queryItems {
          for k in queryKeys {
            if let val = qItems.first(where: { $0.name.lowercased() == k })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
              candidates.append(val)
            }
          }
        }
        if let frag = comp.fragment?.trimmingCharacters(in: .whitespacesAndNewlines), !frag.isEmpty {
          if frag.hasPrefix("http://") || frag.hasPrefix("https://") || frag.lowercased().hasPrefix("http%3a") || frag.lowercased().hasPrefix("https%3a") {
            candidates.append(frag)
          } else if frag.contains("="),
                    let fragComp = URLComponents(string: "http://localhost/?\(frag)"),
                    let fItems = fragComp.queryItems {
            for k in queryKeys {
              if let val = fItems.first(where: { $0.name.lowercased() == k })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                 !val.isEmpty {
                candidates.append(val)
              }
            }
          }
        }
      }

      var unwrappedInner: String? = nil
      for var candidate in candidates {
        for _ in 0..<2 {
          if candidate.lowercased().hasPrefix("http%3a") || candidate.lowercased().hasPrefix("https%3a") {
            if let dec = candidate.removingPercentEncoding {
              candidate = dec.trimmingCharacters(in: .whitespacesAndNewlines)
            }
          }
        }
        if !candidate.hasPrefix("http://") && !candidate.hasPrefix("https://") && !candidate.hasPrefix("//") && candidate.hasPrefix("aHR0c") {
          var padded = candidate
          let rem = padded.count % 4
          if rem > 0 { padded += String(repeating: "=", count: 4 - rem) }
          if let b64Data = Data(base64Encoded: padded),
             let decoded = String(data: b64Data, encoding: .utf8),
             (decoded.hasPrefix("http://") || decoded.hasPrefix("https://")) {
            candidate = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
          }
        }
        if candidate.hasPrefix("//") && candidate.count > 4 {
          candidate = "\(scheme):\(candidate)"
        }
        let innerSplit = splitUrlAndInlineHeaders(candidate)
        guard let innerUri = URL(string: innerSplit.cleanUrl),
              let innerScheme = innerUri.scheme?.lowercased(),
              innerScheme == "http" || innerScheme == "https" else {
          continue
        }
        if isLikelyDirectMediaUri(innerUri) {
          for (k, v) in innerSplit.headers { mergedHeaders[k] = v }
          if mergedHeaders["Referer"] == nil, let host = uri.host {
            mergedHeaders["Referer"] = "\(scheme)://\(host)/"
          }
          return (innerSplit.cleanUrl, mergedHeaders)
        }
        if depth == 0 && (innerUri.query != nil || innerUri.fragment != nil) {
          for (k, v) in innerSplit.headers { mergedHeaders[k] = v }
          if mergedHeaders["Referer"] == nil, let host = uri.host {
            mergedHeaders["Referer"] = "\(scheme)://\(host)/"
          }
          unwrappedInner = innerSplit.cleanUrl
          break
        }
      }
      if let next = unwrappedInner {
        currentRaw = next
        continue
      }
      return (split.cleanUrl, mergedHeaders)
    }
    let finalSplit = splitUrlAndInlineHeaders(currentRaw)
    for (k, v) in finalSplit.headers { mergedHeaders[k] = v }
    return (finalSplit.cleanUrl, mergedHeaders)
  }

  static func isDirectPlayableUrl(_ rawUrl: String) -> Bool {
    let unwrapped = unwrapEmbeddedDirectStreamUrl(rawUrl)
    guard let uri = URL(string: unwrapped.url) else { return false }
    return isLikelyDirectMediaUri(uri)
  }

  private nonisolated static func normalizeExtractedCandidateUrl(_ rawCandidate: String, baseUrl: URL?) -> String? {
    var candidate = rawCandidate
      .replacingOccurrences(of: "\\/", with: "/")
      .replacingOccurrences(of: "&amp;", with: "&")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty else { return nil }

    if !candidate.contains("/") && !candidate.contains(":") && candidate.hasPrefix("aHR0c") {
      var padded = candidate
      let rem = padded.count % 4
      if rem > 0 { padded += String(repeating: "=", count: 4 - rem) }
      if let b64Data = Data(base64Encoded: padded),
         let decoded = String(data: b64Data, encoding: .utf8) {
        candidate = (decoded.removingPercentEncoding ?? decoded)
          .replacingOccurrences(of: "\\/", with: "/")
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    if candidate.lowercased().hasPrefix("http%3a")
        || candidate.lowercased().hasPrefix("https%3a")
        || candidate.lowercased().hasPrefix("%2f") {
      if let dec = candidate.removingPercentEncoding {
        candidate = dec.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    if candidate.hasPrefix("http://") || candidate.hasPrefix("https://") || candidate.hasPrefix("//") {
      if candidate.hasPrefix("//"), let scheme = baseUrl?.scheme {
        return "\(scheme):\(candidate)"
      }
      return TvVodDetail.normalizeTvboxEpisodeUrl(candidate)
    }
    if let base = baseUrl,
       (candidate.hasPrefix("/") || candidate.contains(".m3u8") || candidate.contains(".mp4") || candidate.contains(".flv")),
       let resolved = URL(string: candidate, relativeTo: base)?.absoluteURL.absoluteString {
      return resolved
    }
    return nil
  }

  nonisolated static func tryDecryptMacCmsPlayerAaaaUrl(html: String, baseUrl: URL?) -> String? {
    let nsHtml = html as NSString
    let fullRange = NSRange(location: 0, length: nsHtml.length)

    // 1. Check `player_aaaa = {...}` / `player_data = {...}`
    if let playerRegex = try? NSRegularExpression(
      pattern: "player_(?:aaaa|data|xxxx|config)\\s*=\\s*(\\{[\\s\\S]*?\\})\\s*(?:;|</script>|\\r|\\n)",
      options: [.caseInsensitive]
    ) {
      for match in playerRegex.matches(in: html, range: fullRange) where match.numberOfRanges > 1 {
        let jsonStr = nsHtml.substring(with: match.range(at: 1))
        if let jsonData = jsonStr.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
          var rawUrl = stringValue(obj["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
          let encrypt = intValue(obj["encrypt"], fallback: 0)
          if !rawUrl.isEmpty {
            if encrypt == 1 {
              rawUrl = rawUrl.removingPercentEncoding ?? rawUrl
            } else if encrypt == 2 {
              var padded = rawUrl
              let rem = padded.count % 4
              if rem > 0 { padded += String(repeating: "=", count: 4 - rem) }
              if let b64Data = Data(base64Encoded: padded),
                 let decodedB64 = String(data: b64Data, encoding: .utf8) {
                rawUrl = decodedB64.removingPercentEncoding ?? decodedB64
              }
            }
            if let normalized = normalizeExtractedCandidateUrl(rawUrl, baseUrl: baseUrl), !normalized.isEmpty {
              return normalized
            }
          }
        }
      }
    }

    // 2. Check `atob("...")`
    if let atobRegex = try? NSRegularExpression(
      pattern: "atob\\(\\s*[\"']([A-Za-z0-9+/=]{16,})[\"']\\s*\\)",
      options: [.caseInsensitive]
    ) {
      for match in atobRegex.matches(in: html, range: fullRange) where match.numberOfRanges > 1 {
        var b64 = nsHtml.substring(with: match.range(at: 1))
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        if let b64Data = Data(base64Encoded: b64),
           let decoded = String(data: b64Data, encoding: .utf8),
           (decoded.contains(".m3u8") || decoded.contains(".mp4") || decoded.contains(".flv")),
           let normalized = normalizeExtractedCandidateUrl(decoded, baseUrl: baseUrl),
           !normalized.isEmpty {
          return normalized
        }
      }
    }

    let normalizedHtml = html.replacingOccurrences(of: "\\/", with: "/")
    let nsNorm = normalizedHtml as NSString
    let normRange = NSRange(location: 0, length: nsNorm.length)

    // 3. Check `/share/` JS variables (`var main = "/.../index.m3u8"`, `var url = "..."`, `MacPlayer.PlayUrl = "..."`)
    if let jsVarRegex = try? NSRegularExpression(
      pattern: "(?:(?:var|let|const)\\s+(?:main|url|playUrl|vurl|videoUrl|m3u8|purl|vid)\\s*=|MacPlayer\\.PlayUrl\\s*=|[\"']?(?:url|videoUrl|m3u8|src)[\"']?\\s*:)\\s*[\"']([^\"'<>]+?\\.(?:m3u8|mp4|flv)(?:\\?[^\"'<>]*)?)[\"']",
      options: [.caseInsensitive]
    ), let m = jsVarRegex.firstMatch(in: normalizedHtml, range: normRange), m.numberOfRanges > 1 {
      let candidate = nsNorm.substring(with: m.range(at: 1))
      if let normalized = normalizeExtractedCandidateUrl(candidate, baseUrl: baseUrl), !normalized.isEmpty {
        return normalized
      }
    }

    // 4. Direct absolute `http(s)://...(.m3u8|.mp4|.flv)`
    if let directRegex = try? NSRegularExpression(
      pattern: "(https?://[^\\s\"'<>\\\\]+?\\.(?:m3u8|mp4|flv)(?:\\?[^\\s\"'<>\\\\]*)?)",
      options: [.caseInsensitive]
    ), let m = directRegex.firstMatch(in: normalizedHtml, range: normRange), m.numberOfRanges > 1 {
      return TvVodDetail.normalizeTvboxEpisodeUrl(nsNorm.substring(with: m.range(at: 1)))
    }

    // 5. Root-relative or protocol-relative `"/.../index.m3u8"`
    if baseUrl != nil,
       let relRegex = try? NSRegularExpression(
         pattern: "[\"']((?://|/)[^\\s\"'<>\\\\]+?\\.(?:m3u8|mp4|flv)(?:\\?[^\\s\"'<>\\\\]*)?)[\"']",
         options: [.caseInsensitive]
       ),
       let m = relRegex.firstMatch(in: normalizedHtml, range: normRange),
       m.numberOfRanges > 1 {
      let candidate = nsNorm.substring(with: m.range(at: 1))
      if let normalized = normalizeExtractedCandidateUrl(candidate, baseUrl: baseUrl), !normalized.isEmpty {
        return normalized
      }
    }

    return nil
  }

  func tryClientSideResolveTvboxStream(
    rawUrl: String,
    baseHeaders: [String: String],
    timeout: TimeInterval = 5.0
  ) async -> (url: String, headers: [String: String])? {
    let unwrapped = Self.unwrapEmbeddedDirectStreamUrl(rawUrl, baseHeaders: baseHeaders)
    var currentUrlStr = unwrapped.url
    var headers: [String: String] = [
      "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    ]
    for (k, v) in unwrapped.headers where !v.isEmpty {
      headers[k] = v
    }
    if Self.isDirectPlayableUrl(currentUrlStr) {
      return (currentUrlStr, headers)
    }
    guard var currentUrl = URL(string: currentUrlStr),
          let scheme = currentUrl.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
      return nil
    }

    for hop in 0..<3 {
      var req = URLRequest(url: currentUrl)
      req.httpMethod = "GET"
      req.timeoutInterval = timeout
      for (k, v) in headers where !v.isEmpty {
        req.setValue(v, forHTTPHeaderField: k)
      }
      guard let (data, resp) = try? await noRedirectSession.data(for: req),
            let http = resp as? HTTPURLResponse else {
        return nil
      }
      if let sc = http.value(forHTTPHeaderField: "Set-Cookie") ?? http.value(forHTTPHeaderField: "set-cookie"),
         let firstPair = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
         firstPair.contains("=") {
        let existing = headers["Cookie"] ?? ""
        if !existing.contains(firstPair) {
          headers["Cookie"] = existing.isEmpty ? firstPair : "\(existing); \(firstPair)"
        }
      }
      let code = http.statusCode
      if [301, 302, 303, 307, 308].contains(code),
         let loc = http.value(forHTTPHeaderField: "Location") ?? http.value(forHTTPHeaderField: "location"),
         !loc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
         let nextUrl = URL(string: loc.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: currentUrl)?.absoluteURL {
        let nextUnwrapped = Self.unwrapEmbeddedDirectStreamUrl(nextUrl.absoluteString, baseHeaders: headers)
        currentUrlStr = nextUnwrapped.url
        headers = nextUnwrapped.headers
        if Self.isDirectPlayableUrl(currentUrlStr) {
          return (currentUrlStr, headers)
        }
        guard let nextParsed = URL(string: currentUrlStr) else { return nil }
        currentUrl = nextParsed
        continue
      }
      guard (200..<400).contains(code) else { return nil }

      let mime = (http.mimeType ?? "").lowercased()
      if mime.contains("video/") || mime.contains("mpegurl") || mime.contains("m3u") {
        return (currentUrl.absoluteString, headers)
      }
      guard !data.isEmpty else { return nil }
      if let text = String(data: data, encoding: .utf8)?.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines) {
        if text.hasPrefix("#EXTM3U") || text.hasPrefix("#EXT") {
          return (currentUrl.absoluteString, headers)
        }
        if text.hasPrefix("{"),
           let jsonData = text.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
          let rawU = Self.stringValue(dict["direct_url"], fallback: Self.stringValue(dict["url"], fallback: Self.stringValue((dict["data"] as? [String: Any])?["url"])))
          if !rawU.isEmpty {
            let split = Self.splitUrlAndInlineHeaders(rawU)
            for (k, v) in split.headers { headers[k] = v }
            let resolvedStr = URL(string: split.cleanUrl, relativeTo: currentUrl)?.absoluteURL.absoluteString ?? split.cleanUrl
            if Self.isDirectPlayableUrl(resolvedStr) || hop >= 2 {
              return (resolvedStr, headers)
            }
            if let nextParsed = URL(string: resolvedStr) {
              currentUrl = nextParsed
              continue
            }
          }
        }
        if let extracted = Self.tryDecryptMacCmsPlayerAaaaUrl(html: text, baseUrl: currentUrl), !extracted.isEmpty {
          var nextHeaders = headers
          if let s = currentUrl.scheme, let h = currentUrl.host {
            nextHeaders["Referer"] = "\(s)://\(h)/"
          }
          let unwrappedExtracted = Self.unwrapEmbeddedDirectStreamUrl(extracted, baseHeaders: nextHeaders)
          if Self.isDirectPlayableUrl(unwrappedExtracted.url) || hop >= 2 {
            return (unwrappedExtracted.url, unwrappedExtracted.headers)
          }
          if let nextParsed = URL(string: unwrappedExtracted.url), nextParsed != currentUrl {
            headers = unwrappedExtracted.headers
            currentUrl = nextParsed
            continue
          }
          return (unwrappedExtracted.url, unwrappedExtracted.headers)
        }
      }
      break
    }
    return nil
  }

  func buildServerProxyUrl(targetUrl: String, headers: [String: String] = [:]) -> String {
    guard var comp = URLComponents(string: "\(baseUrl)/api/vod/proxy") else { return targetUrl }
    var items = [URLQueryItem(name: "url", value: targetUrl)]
    if !headers.isEmpty,
       let jsonData = try? JSONSerialization.data(withJSONObject: headers) {
      let b64 = jsonData.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
      items.append(URLQueryItem(name: "headers", value: b64))
    }
    comp.queryItems = items
    return comp.url?.absoluteString ?? targetUrl
  }

  func resolvePlayback(
    source: TvVodSource,
    playFrom: String,
    rawUrl: String,
    forceServerRelay: Bool = false
  ) async -> TvResolvedPlayback {
    let unwrappedEpisode = Self.unwrapEmbeddedDirectStreamUrl(rawUrl)
    if !forceServerRelay && preferDirectPlayback && Self.isDirectPlayableUrl(unwrappedEpisode.url) {
      var headers: [String: String] = [
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
      ]
      for (k, v) in unwrappedEpisode.headers { headers[k] = v }
      let proxy = buildServerProxyUrl(targetUrl: unwrappedEpisode.url, headers: headers)
      return TvResolvedPlayback(
        directUrl: unwrappedEpisode.url,
        serverProxyUrl: proxy,
        headers: headers,
        parseVia: "客户端零延迟直连",
        backendProxyPlayback: false
      )
    }

    let isHttpEpisode = unwrappedEpisode.url.hasPrefix("http://") || unwrappedEpisode.url.hasPrefix("https://")
    // If `preferDirectPlayback` is enabled and the episode is an HTTP(S) share/wrapper URL,
    // try fast client-side resolution first (up to 3.8s) or fall back to backend `/api/vod/play`.
    async let parallelClientSniff: (url: String, headers: [String: String])? = (!forceServerRelay && isHttpEpisode)
      ? await tryClientSideResolveTvboxStream(rawUrl: unwrappedEpisode.url, baseHeaders: unwrappedEpisode.headers, timeout: 4.5)
      : nil

    let query = source.queryItems + [
      URLQueryItem(name: "flag", value: playFrom),
      URLQueryItem(name: "id", value: rawUrl),
    ]
    if let url = makeEndpointUrl("/api/vod/play", queryItems: query),
       let dict = try? await requestJson(url: url, timeout: source.isTvBox ? 12 : 9) as? [String: Any] {
      var headers: [String: String] = unwrappedEpisode.headers
      let rawHeaderMap = (dict["header"] as? [String: Any]) ?? (dict["headers"] as? [String: Any]) ?? [:]
      for (k, v) in rawHeaderMap {
        let sv = Self.stringValue(v)
        if !sv.isEmpty { headers[k] = sv }
      }

      let rawDirect = Self.stringValue(dict["direct_url"], fallback: Self.stringValue(dict["url"]))
      let unwrappedDirect = Self.unwrapEmbeddedDirectStreamUrl(rawDirect, baseHeaders: headers)
      headers = unwrappedDirect.headers
      var direct = unwrappedDirect.url
      var serverProxy = Self.stringValue(dict["server_proxy_url"], fallback: Self.stringValue(dict["proxy_url"]))

      let needSniffOrParse = Self.intValue(dict["parse"], fallback: 0) == 1
        || Self.intValue(dict["jx"], fallback: 0) == 1
        || (!direct.isEmpty && !Self.isDirectPlayableUrl(direct))

      if needSniffOrParse && direct.hasPrefix("http") && !direct.contains("/api/vod/proxy") {
        if let sniffed = await parallelClientSniff, !sniffed.url.isEmpty {
          direct = sniffed.url
          for (k, v) in sniffed.headers { headers[k] = v }
          serverProxy = buildServerProxyUrl(targetUrl: direct, headers: headers)
        } else if direct != unwrappedEpisode.url,
                  let sniffed2 = await tryClientSideResolveTvboxStream(rawUrl: direct, baseHeaders: headers, timeout: 4.5),
                  !sniffed2.url.isEmpty {
          direct = sniffed2.url
          for (k, v) in sniffed2.headers { headers[k] = v }
          serverProxy = buildServerProxyUrl(targetUrl: direct, headers: headers)
        }
      }

      if serverProxy.hasPrefix("/") {
        serverProxy = "\(baseUrl)\(serverProxy)"
      }
      if direct.isEmpty {
        direct = !serverProxy.isEmpty ? serverProxy : unwrappedEpisode.url
      }
      if serverProxy.isEmpty {
        serverProxy = buildServerProxyUrl(targetUrl: direct, headers: headers)
      }

      var backendProxy = forceServerRelay
      if !backendProxy, direct.isEmpty {
        if (dict["force_proxy"] as? Bool) == true {
          backendProxy = true
        } else if let cfg = dict["player_config"] as? [String: Any],
                  (cfg["backend_proxy_playback"] as? Bool) == true {
          backendProxy = true
        }
      }

      return TvResolvedPlayback(
        directUrl: backendProxy ? serverProxy : direct,
        serverProxyUrl: serverProxy,
        headers: headers,
        parseVia: forceServerRelay ? "服务端代理中转" : Self.stringValue(dict["parse_via"], fallback: "服务端解析"),
        backendProxyPlayback: backendProxy
      )
    }

    if let sniffed = await parallelClientSniff, !sniffed.url.isEmpty {
      let sniffedProxy = buildServerProxyUrl(targetUrl: sniffed.url, headers: sniffed.headers)
      return TvResolvedPlayback(
        directUrl: forceServerRelay ? sniffedProxy : sniffed.url,
        serverProxyUrl: sniffedProxy,
        headers: sniffed.headers,
        parseVia: "客户端智能嗅探解析",
        backendProxyPlayback: forceServerRelay
      )
    }

    let fallbackProxy = buildServerProxyUrl(targetUrl: unwrappedEpisode.url, headers: unwrappedEpisode.headers)
    return TvResolvedPlayback(
      directUrl: forceServerRelay ? fallbackProxy : unwrappedEpisode.url,
      serverProxyUrl: fallbackProxy,
      headers: unwrappedEpisode.headers,
      parseVia: "直连回退",
      backendProxyPlayback: forceServerRelay
    )
  }

  func prepareAdFilteredStreamIfPossible(
    streamUrl: String,
    headers: [String: String],
    enableAdFilter: Bool
  ) async -> String {
    // AVPlayer on tvOS/iOS forbids loading HLS `.m3u8` playlists from `file://` URLs.
    // Discontinuity ad stripping is now performed in-memory inside `TvLocalHlsProxyServer.fetchAndRewritePlaylist`
    // and served over `http://127.0.0.1:<port>/live.m3u8`.
    return streamUrl
  }

  static func stripDiscontinuityAdsAndAbsolutize(m3u8Text: String, baseUrl: URL) -> String {
    let lines = m3u8Text.components(separatedBy: .newlines)
    var headerLines: [String] = []
    struct Block {
      var lines: [String] = []
      var segmentCount: Int = 0
      var durationSum: Double = 0
      var entryKeyLine: String? = nil
    }
    var blocks: [Block] = [Block()]
    var seenFirstSegmentOrDiscontinuity = false
    var activeKeyLine: String? = nil

    for rawLine in lines {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { continue }
      let upper = line.uppercased()

      if upper.hasPrefix("#EXT-X-DISCONTINUITY") && !upper.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
        seenFirstSegmentOrDiscontinuity = true
        var nextBlock = Block()
        nextBlock.entryKeyLine = activeKeyLine
        blocks.append(nextBlock)
        continue
      }

      if upper.hasPrefix("#EXT-X-KEY") {
        activeKeyLine = line
        seenFirstSegmentOrDiscontinuity = true
        blocks[blocks.count - 1].lines.append(line)
        continue
      }

      if !seenFirstSegmentOrDiscontinuity && line.hasPrefix("#") && !upper.hasPrefix("#EXTINF") {
        headerLines.append(line)
        continue
      }

      seenFirstSegmentOrDiscontinuity = true
      if upper.hasPrefix("#EXTINF:") {
        let numPart = line
          .replacingOccurrences(of: "#EXTINF:", with: "")
          .components(separatedBy: ",")
          .first ?? "0"
        let dur = Double(numPart.trimmingCharacters(in: .whitespaces)) ?? 0
        blocks[blocks.count - 1].durationSum += dur
        blocks[blocks.count - 1].lines.append(line)
      } else if line.hasPrefix("#") {
        blocks[blocks.count - 1].lines.append(line)
      } else {
        let absUrl = URL(string: line, relativeTo: baseUrl)?.absoluteURL.absoluteString ?? line
        blocks[blocks.count - 1].segmentCount += 1
        blocks[blocks.count - 1].lines.append(absUrl)
      }
    }

    let nonEmptyBlocks = blocks.filter { $0.segmentCount > 0 }
    guard nonEmptyBlocks.count > 1 else {
      return m3u8Text
    }

    var out: [String] = headerLines
    var emittedBlockCount = 0
    for b in nonEmptyBlocks {
      let isLikelyAd = b.segmentCount <= 5 && b.durationSum <= 28.0 && nonEmptyBlocks.count >= 2
      if isLikelyAd { continue }
      if emittedBlockCount > 0 {
        out.append("#EXT-X-DISCONTINUITY")
      }
      let firstHasKey = b.lines.first?.uppercased().hasPrefix("#EXT-X-KEY") == true
      if !firstHasKey, let entryKey = b.entryKeyLine {
        out.append(entryKey)
      }
      out.append(contentsOf: b.lines)
      emittedBlockCount += 1
    }
    if !out.contains(where: { $0.hasPrefix("#EXT-X-ENDLIST") }) {
      out.append("#EXT-X-ENDLIST")
    }
    return out.joined(separator: "\n")
  }

  // MARK: - 3. Live TV Sources & Channels

  func fetchLiveSources() async -> [TvLiveSource] {
    guard let url = makeEndpointUrl("/api/tvbox/lives"),
          let rawAny = try? await requestJson(url: url, timeout: 25) else {
      return []
    }
    let rawLives: [[String: Any]]
    if let arr = rawAny as? [[String: Any]] {
      rawLives = arr
    } else if let dict = rawAny as? [String: Any], let arr = dict["lives"] as? [[String: Any]] {
      rawLives = arr
    } else {
      rawLives = []
    }
    return rawLives.enumerated().map { idx, item in
      TvLiveSource(
        name: Self.stringValue(item["name"], fallback: "直播源 \(idx + 1)"),
        url: Self.stringValue(item["url"]),
        ua: Self.stringValue(item["ua"]),
        origin: Self.stringValue(item["origin"]),
        referer: Self.stringValue(item["referer"]),
        sourceName: Self.stringValue(item["source_name"]),
        sourceIndex: Self.intValue(item["source_index"], fallback: 0),
        liveIndex: Self.intValue(item["live_index"], fallback: idx),
        isCustom: (item["is_custom"] as? Bool) == true
      )
    }
  }

  private func buildCandidateLivePlaylistUrls(_ rawUrl: String) -> [String] {
    let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var list: [String] = []
    func addUnique(_ u: String) {
      let c = u.trimmingCharacters(in: .whitespacesAndNewlines)
      if !c.isEmpty && !list.contains(c) {
        list.append(c)
      }
    }

    // Extract canonical raw.githubusercontent.com URL even if wrapped in ghfast.top / gh-proxy.com / ghproxy.net
    var canonicalRawGhUrl: String? = nil
    if let r = trimmed.range(of: "https://raw.githubusercontent.com/", options: .caseInsensitive) {
      canonicalRawGhUrl = String(trimmed[r.lowerBound...])
    } else if let r = trimmed.range(of: "http://raw.githubusercontent.com/", options: .caseInsensitive) {
      canonicalRawGhUrl = "https://" + String(trimmed[r.lowerBound...].dropFirst(7))
    } else if let r = trimmed.range(of: "raw.githubusercontent.com/", options: .caseInsensitive) {
      canonicalRawGhUrl = "https://" + String(trimmed[r.lowerBound...])
    }

    if let rawGh = canonicalRawGhUrl {
      addUnique("https://gh-proxy.com/\(rawGh)")
      addUnique(rawGh)
      addUnique(trimmed)
      addUnique("https://ghfast.top/\(rawGh)")
    } else {
      addUnique(trimmed)
    }
    return list
  }

  /// Races candidate playlist URLs in parallel and returns the first valid M3U/TXT body (1:1 match with _fetchPlaylistTextFastest in api_client.dart)
  private func fetchLivePlaylistText(from candidates: [String], headers: [String: String], timeout: TimeInterval = 7) async -> String? {
    guard !candidates.isEmpty else { return nil }
    let sessionRef = self.session
    return await withTaskGroup(of: String?.self) { group in
      for urlStr in candidates {
        group.addTask {
          guard let directUrl = URL(string: urlStr) else { return nil }
          do {
            var req = URLRequest(url: directUrl)
            req.timeoutInterval = timeout
            for (k, v) in headers {
              req.setValue(v, forHTTPHeaderField: k)
            }
            let (data, response) = try await sessionRef.data(for: req)
            if let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               let body = String(data: data, encoding: .utf8) {
              let clean = body.trimmingCharacters(in: .whitespacesAndNewlines)
              if !clean.isEmpty
                  && !clean.hasPrefix("<!DOCTYPE")
                  && !clean.lowercased().hasPrefix("<html")
                  && (clean.contains("#EXTM3U") || clean.contains("#EXTINF") || clean.contains("#genre#") || clean.contains("://")) {
                return clean
              }
            }
          } catch {}
          return nil
        }
      }
      for await res in group {
        if let valid = res, !valid.isEmpty {
          group.cancelAll()
          return valid
        }
      }
      return nil
    }
  }

  func fetchLiveChannels(source: TvLiveSource, forceRefresh: Bool = false) async -> [TvLiveChannel] {
    if !forceRefresh, let cached = liveChannelListCache[source.id], !cached.isEmpty {
      return cached
    }

    let srcUrl = source.url.trimmingCharacters(in: .whitespacesAndNewlines)
    let isLoopback = srcUrl.contains("://127.0.0.1") || srcUrl.contains("://localhost")
    let isFanmingming = srcUrl.lowercased().contains("fanmingming/live")
      || source.name.lowercased().contains("fanmingming")
      || source.name.uppercased().contains("IPV6")
    let defaultHeaders = source.defaultHeaders

    if !srcUrl.isEmpty && !isLoopback {
      var combinedParts: [String] = []
      if isFanmingming {
        let supUrls = [
          "https://raw.githubusercontent.com/Guovin/iptv-api/gd/output/result.m3u",
          "https://raw.githubusercontent.com/Guovin/iptv-api/gd/output/ipv6/result.m3u",
        ]
        for supUrl in supUrls {
          if let supText = await fetchLivePlaylistText(
            from: buildCandidateLivePlaylistUrls(supUrl),
            headers: defaultHeaders,
            timeout: 5.5
          ), !supText.isEmpty {
            combinedParts.append(supText)
          }
        }
      }
      if let body = await fetchLivePlaylistText(
        from: buildCandidateLivePlaylistUrls(srcUrl),
        headers: defaultHeaders,
        timeout: 6.5
      ), !body.isEmpty {
        combinedParts.append(body)
      }
      if !combinedParts.isEmpty {
        let joinedText = combinedParts.joined(separator: "\n")
        let parsed = await Task.detached(priority: .userInitiated) {
          Self.parseLivePlaylistText(joinedText, defaultHeaders: defaultHeaders)
        }.value
        if !parsed.isEmpty {
          liveChannelListCache[source.id] = parsed
          return parsed
        }
      }
    }

    let query = [
      URLQueryItem(name: "tvbox_source", value: String(source.sourceIndex)),
      URLQueryItem(name: "tvbox_live", value: String(source.liveIndex)),
    ]
    guard let url = makeEndpointUrl("/api/tvbox/live/channels", queryItems: query),
          let rawAny = try? await requestJson(url: url, timeout: 18) else {
      return []
    }

    if let rawList = rawAny as? [[String: Any]] {
      let parsed = rawList.compactMap { item -> TvLiveChannel? in
        let name = Self.stringValue(item["name"], fallback: "未命名频道")
        let group = Self.normalizeLiveGroupName(Self.stringValue(item["group"], fallback: "默认频道"))
        let logo = Self.stringValue(item["logo"])
        let rawUrls = (item["urls"] as? [Any])?.map { Self.stringValue($0) }.filter { !$0.isEmpty } ?? []
        guard !rawUrls.isEmpty else { return nil }
        var headers = defaultHeaders
        if let hMap = item["headers"] as? [String: Any] {
          for (k, v) in hMap {
            let sv = Self.stringValue(v)
            if !sv.isEmpty { headers[k] = sv }
          }
        }
        return TvLiveChannel(
          name: name,
          group: group,
          urls: Self.prioritizeLiveUrlsForAppleTv(rawUrls),
          logo: logo,
          headers: headers
        )
      }
      if !parsed.isEmpty { liveChannelListCache[source.id] = parsed }
      return parsed
    }

    if let dict = rawAny as? [String: Any], let rawGroups = dict["groups"] as? [[String: Any]] {
      var channels: [TvLiveChannel] = []
      for g in rawGroups {
        let groupName = Self.normalizeLiveGroupName(Self.stringValue(g["group"], fallback: "默认频道"))
        let rawChs = (g["channels"] as? [[String: Any]]) ?? []
        for ch in rawChs {
          let name = Self.stringValue(ch["name"], fallback: "未命名频道")
          let logo = Self.stringValue(ch["logo"])
          let urls = (ch["urls"] as? [Any])?.map { Self.stringValue($0) }.filter { !$0.isEmpty } ?? []
          if !urls.isEmpty {
            channels.append(
              TvLiveChannel(
                name: name,
                group: groupName,
                urls: Self.prioritizeLiveUrlsForAppleTv(urls),
                logo: logo,
                headers: defaultHeaders
              )
            )
          }
        }
      }
      if !channels.isEmpty { liveChannelListCache[source.id] = channels }
      return channels
    }
    return []
  }

  /// Prioritizes IPv4 HLS (.m3u8) streams first for Apple TV's AVPlayer, and pushes known dead archived [2409:8087:8:21::18]:6610 URLs to the very end.
  nonisolated static func prioritizeLiveUrlsForAppleTv(_ urls: [String]) -> [String] {
    let hasActiveUrls = urls.contains { !$0.contains("[2409:8087:8:21::18]:6610") }
    let filtered = hasActiveUrls
      ? urls.filter { !$0.contains("[2409:8087:8:21::18]:6610") }
      : urls

    func score(_ raw: String) -> Int {
      if raw.contains("[2409:8087:8:21::18]:6610") { return 99 }
      let lower = raw.lowercased()
      let isIpv6 = lower.contains("://[")
      let isFlv = lower.contains(".flv")
      let isM3u8 = lower.contains(".m3u8")
      // Preserve speed-tested order of all IPv4 .m3u8 URLs from the live playlist
      if !isIpv6 && isM3u8 { return 0 }
      if !isIpv6 && !isFlv { return 1 }
      if isIpv6 && isM3u8 { return 2 }
      if !isIpv6 && isFlv { return 3 }
      return 4
    }
    return filtered.enumerated().sorted { a, b in
      let sa = score(a.element)
      let sb = score(b.element)
      if sa != sb { return sa < sb }
      return a.offset < b.offset
    }.map { $0.element }
  }

  /// Strips emoji prefixes from live group titles (e.g. `📺央视频道` -> `央视频道`) so Guovin and fanmingming groups merge cleanly
  nonisolated static func normalizeLiveGroupName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "默认分组" }
    let filteredScalars = trimmed.unicodeScalars.filter { scalar in
      if scalar.isASCII { return true }
      let v = scalar.value
      if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
        return true
      }
      return false
    }
    let clean = String(String.UnicodeScalarView(filteredScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    return clean.isEmpty ? trimmed : clean
  }

  /// Normalizes channel names (`CCTV-1`, `CCTV1`, `CCTV-1 综合` -> `CCTV1`) to merge signal lines across playlists (1:1 match with api_client.dart)
  nonisolated static func normalizeChannelMatchKey(_ name: String) -> String {
    let upper = name.uppercased()
      .replacingOccurrences(of: " ", with: "")
      .replacingOccurrences(of: "-", with: "")
      .replacingOccurrences(of: "_", with: "")
    if upper.hasPrefix("CCTV"),
       let regex = cctvMatchRegex,
       let match = regex.firstMatch(in: upper, range: NSRange(location: 0, length: (upper as NSString).length)) {
      let num = (upper as NSString).substring(with: match.range(at: 1))
      return "CCTV\(num)"
    }
    return upper
  }

  nonisolated static func parseLivePlaylistText(_ content: String, defaultHeaders: [String: String]) -> [TvLiveChannel] {
    let lines = content.components(separatedBy: .newlines)
    let isM3u = content.contains("#EXTM3U") || content.contains("#EXTINF")
    var groupedMap: [String: TvLiveChannel] = [:]
    var matchKeyToOrderedKey: [String: String] = [:]
    var orderedKeys: [String] = []

    func addChannel(name: String, group: String, urls: [String], logo: String, headers: [String: String]) {
      let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "直播频道"
        : name.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanGroup = normalizeLiveGroupName(group)

      if cleanGroup.contains("更新时间") || cleanGroup.contains("公告") || cleanName.contains("更新时间") {
        return
      }
      if urls.contains(where: { $0.contains("feiyang666999/testvideo") }) {
        return
      }

      var extractedHeaders = headers
      var validUrls: [String] = []
      for raw in urls {
        let split = splitUrlAndInlineHeaders(raw)
        for (hk, hv) in split.headers {
          extractedHeaders[hk] = hv
        }
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if split.cleanUrl.hasPrefix("http://") || split.cleanUrl.hasPrefix("https://") {
          validUrls.append(u)
        }
      }
      guard !validUrls.isEmpty else { return }

      let matchKey = normalizeChannelMatchKey(cleanName)
      let key = matchKeyToOrderedKey[matchKey] ?? "\(cleanGroup)@@\(cleanName)"
      if matchKeyToOrderedKey[matchKey] == nil {
        matchKeyToOrderedKey[matchKey] = key
      }

      if let existing = groupedMap[key] {
        var merged = existing.urls
        for u in validUrls where !merged.contains(u) {
          merged.append(u)
        }
        groupedMap[key] = TvLiveChannel(
          name: existing.name,
          group: existing.group,
          urls: prioritizeLiveUrlsForAppleTv(merged),
          logo: existing.logo.isEmpty ? logo : existing.logo,
          headers: existing.headers.merging(extractedHeaders) { _, new in new }
        )
      } else {
        orderedKeys.append(key)
        groupedMap[key] = TvLiveChannel(
          name: cleanName,
          group: cleanGroup,
          urls: prioritizeLiveUrlsForAppleTv(validUrls),
          logo: logo,
          headers: extractedHeaders
        )
      }
    }

    if isM3u {
      var currentName = "频道"
      var currentGroup = "默认分组"
      var currentLogo = ""
      var currentHeaders = defaultHeaders

      for raw in lines {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { continue }
        if line.hasPrefix("#EXTINF") {
          currentName = line.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? "频道"
          currentGroup = extractAttr(line, key: "group-title") ?? "默认分组"
          currentLogo = extractAttr(line, key: "tvg-logo") ?? ""
          if let ua = extractAttr(line, key: "http-user-agent") ?? extractAttr(line, key: "user-agent"), !ua.isEmpty {
            currentHeaders["User-Agent"] = ua
          }
          if let ref = extractAttr(line, key: "http-referrer") ?? extractAttr(line, key: "referer"), !ref.isEmpty {
            currentHeaders["Referer"] = ref
          }
        } else if line.uppercased().hasPrefix("#EXTVLCOPT:") {
          let opt = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces)
          if opt.lowercased().hasPrefix("http-user-agent=") {
            currentHeaders["User-Agent"] = String(opt.dropFirst(16)).trimmingCharacters(in: .whitespaces)
          } else if opt.lowercased().hasPrefix("http-referrer=") {
            currentHeaders["Referer"] = String(opt.dropFirst(14)).trimmingCharacters(in: .whitespaces)
          }
        } else if !line.hasPrefix("#") {
          addChannel(name: currentName, group: currentGroup, urls: [line], logo: currentLogo, headers: currentHeaders)
          currentHeaders = defaultHeaders
        }
      }
    } else {
      var currentGroup = "默认分组"
      for raw in lines {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
        guard let comma = line.firstIndex(of: ",") else { continue }
        let left = String(line[..<comma]).trimmingCharacters(in: .whitespaces)
        let right = String(line[line.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
        if right.lowercased().contains("#genre#") {
          currentGroup = left.isEmpty ? "默认分组" : left
          continue
        }
        let urls = right.components(separatedBy: "#").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        addChannel(name: left, group: currentGroup, urls: urls, logo: "", headers: defaultHeaders)
      }
    }
    return orderedKeys.compactMap { groupedMap[$0] }
  }

  /// Resolves HTTP 301/302/303/307/308 redirects on live `.m3u8` gateway URLs (such as openresty GSLB redirectors)
  /// and verifies that the final endpoint returns a valid `#EXTM3U` playlist before handing it to tvOS AVPlayer.
  private func resolveAndVerifyM3u8Url(initialUrl: String, headers: [String: String], timeout: TimeInterval = 3.2) async -> (finalUrl: String, isVerifiedM3u8: Bool) {
    let now = Date()
    if let cached = redirectUrlCache[initialUrl], cached.expiresAt > now {
      return (cached.url, true)
    }
    guard let startUrl = URL(string: initialUrl),
          let scheme = startUrl.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
      return (initialUrl, false)
    }
    if initialUrl.contains("://[") {
      return (initialUrl, false)
    }

    let lower = initialUrl.lowercased()
    if lower.contains(".m3u8") {
      do {
        var req = URLRequest(url: startUrl)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        for (k, v) in headers where !v.trimmingCharacters(in: .whitespaces).isEmpty {
          req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.data(for: req)
    } catch {
      session.reset {}
      TvLocalHlsProxyServer.shared.handleEnterForeground()
      (data, response) = try await session.data(for: req)
    }
        if let http = response as? HTTPURLResponse,
           (200..<300).contains(http.statusCode),
           let finalUrlStr = response.url?.absoluteString,
           let text = String(data: data, encoding: .utf8),
           text.contains("#EXTM3U") {
          redirectUrlCache[initialUrl] = (finalUrlStr, now.addingTimeInterval(75))
          return (finalUrlStr, true)
        }
      } catch {}
    }

    // Fallback: single-hop Location check via noRedirectSession for non-m3u8 redirectors
    var currentUrl = startUrl
    for _ in 0..<2 {
      do {
        var req = URLRequest(url: currentUrl)
        req.httpMethod = "GET"
        req.timeoutInterval = 2.0
        for (k, v) in headers where !v.trimmingCharacters(in: .whitespaces).isEmpty {
          req.setValue(v, forHTTPHeaderField: k)
        }
        let (_, response) = try await noRedirectSession.data(for: req)
        guard let http = response as? HTTPURLResponse else { break }
        let code = http.statusCode
        if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308),
           let loc = (http.value(forHTTPHeaderField: "Location") ?? http.value(forHTTPHeaderField: "location"))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !loc.isEmpty,
           let nextUrl = URL(string: loc, relativeTo: currentUrl)?.absoluteURL {
          currentUrl = nextUrl
          continue
        }
        break
      } catch {
        break
      }
    }
    return (currentUrl.absoluteString, false)
  }

  /// Resolves a Live TV channel URL for Apple TV (pre-resolving gateway redirects, racing backup lines if the primary gateway is dead, and preparing server proxy fallback).
  func resolveLivePlayback(
    source: TvLiveSource?,
    channel: TvLiveChannel,
    urlIndex: Int,
    forceServerRelay: Bool = false
  ) async -> TvResolvedPlayback {
    let safeIdx = min(max(0, urlIndex), max(0, channel.urls.count - 1))
    var chosenRawUrl = channel.urls.isEmpty ? "" : channel.urls[safeIdx]
    var split = Self.splitUrlAndInlineHeaders(chosenRawUrl)

    func buildHeaders(for inlineHeaders: [String: String], urlHint: String) -> [String: String] {
      let lowerUrl = urlHint.lowercased()
      let isFlvGateway = lowerUrl.contains("ottiptv.cc")
        || lowerUrl.contains("/douyu/")
        || lowerUrl.contains("/huya/")
        || lowerUrl.contains("/yy/")
        || lowerUrl.contains("douyucdn")
      let defaultUa = isFlvGateway ? "okHttp/Mod-1.5.0.0" : "okhttp/3.15"
      var h: [String: String] = ["User-Agent": defaultUa]
      if let src = source {
        for (k, v) in src.defaultHeaders where !v.isEmpty {
          if isFlvGateway && k.lowercased() == "user-agent" && v.lowercased() == "okhttp/3.15" {
            continue
          }
          h[k] = v
        }
      }
      for (k, v) in channel.headers where !v.isEmpty {
        if isFlvGateway && k.lowercased() == "user-agent" && v.lowercased() == "okhttp/3.15" {
          continue
        }
        h[k] = v
      }
      for (k, v) in inlineHeaders where !v.isEmpty { h[k] = v }
      return h
    }

    var mergedHeaders = buildHeaders(for: split.headers, urlHint: split.cleanUrl)
    var directCleanUrl = split.cleanUrl
    let lowerInitial = directCleanUrl.lowercased()
    var isKnownFlvGateway = lowerInitial.contains("/douyu/")
      || lowerInitial.contains("/huya/")
      || lowerInitial.contains("/yy/")
      || lowerInitial.contains("ottiptv.cc")
      || lowerInitial.contains("douyucdn")
      || lowerInitial.contains(".flv")

    // For FLV gateways (e.g. mursor.ottiptv.cc/douyu/...), first try resolving the 301/302 Location directly
    // from the Apple TV's own IP/ISP so Douyu/Huya GSLB assigns a CDN node optimal for the client's network!
    var clientResolvedFlvUrl = ""
    if !forceServerRelay && isKnownFlvGateway && !lowerInitial.contains(".flv") {
      if let gUrl = URL(string: split.cleanUrl) {
        var req = URLRequest(url: gUrl)
        req.httpMethod = "GET"
        req.timeoutInterval = 1.8
        for (k, v) in mergedHeaders where !v.isEmpty {
          req.setValue(v, forHTTPHeaderField: k)
        }
        if let (_, resp) = try? await noRedirectSession.data(for: req),
           let http = resp as? HTTPURLResponse,
           (http.statusCode == 301 || http.statusCode == 302 || http.statusCode == 303 || http.statusCode == 307 || http.statusCode == 308),
           let loc = (http.value(forHTTPHeaderField: "Location") ?? http.value(forHTTPHeaderField: "location"))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !loc.isEmpty,
           let nextUrl = URL(string: loc, relativeTo: gUrl)?.absoluteURL {
          clientResolvedFlvUrl = nextUrl.absoluteString
          directCleanUrl = clientResolvedFlvUrl
        }
        // If direct TLS handshake to mursor.ottiptv.cc was reset/timed out by ISP, resolve the 301/302 Location via the client's local proxy node if available!
        if clientResolvedFlvUrl.isEmpty,
           let proxyDict = TvLocalProxyTunnelServer.shared.proxyConnectionDictionary(allowFallbackNode: true) {
          let pCfg = URLSessionConfiguration.ephemeral
          pCfg.timeoutIntervalForRequest = 2.5
          pCfg.timeoutIntervalForResource = 3.2
          pCfg.connectionProxyDictionary = proxyDict
          let proxiedNoRedir = URLSession(configuration: pCfg, delegate: NoRedirectSessionDelegate(), delegateQueue: nil)
          defer { proxiedNoRedir.finishTasksAndInvalidate() }
          if let (_, resp) = try? await proxiedNoRedir.data(for: req),
             let http = resp as? HTTPURLResponse,
             (http.statusCode == 301 || http.statusCode == 302 || http.statusCode == 303 || http.statusCode == 307 || http.statusCode == 308),
             let loc = (http.value(forHTTPHeaderField: "Location") ?? http.value(forHTTPHeaderField: "location"))?.trimmingCharacters(in: .whitespacesAndNewlines),
             !loc.isEmpty,
             let nextUrl = URL(string: loc, relativeTo: gUrl)?.absoluteURL {
            clientResolvedFlvUrl = nextUrl.absoluteString
            directCleanUrl = clientResolvedFlvUrl
          }
        }
      }
    }

    // If this is a TVBox live source and the URL is a gateway (or Douyu/Huya/YY room link),
    // ask `/api/tvbox/live/play` for the exact headers/UA and resolved URL (as primary when client redirect didn't resolve, or as fallback!).
    let lowerInitialPath = (URL(string: directCleanUrl)?.path ?? "").lowercased()
    let isStandardM3u8OrTs = lowerInitialPath.hasSuffix(".m3u8")
      || lowerInitialPath.hasSuffix(".ts")
      || lowerInitialPath.contains(".m3u8/")
      || lowerInitialPath.contains("/pltv/")
      || directCleanUrl.contains("://[")

    if ((!isStandardM3u8OrTs || isKnownFlvGateway) && clientResolvedFlvUrl.isEmpty) || forceServerRelay {
      let srcIdx = source?.sourceIndex ?? 0
      let liveIdx: Int = {
        if let s = source, !s.isCustom { return s.liveIndex }
        if lowerInitial.contains("/douyu/") { return 5 }
        if lowerInitial.contains("/huya/") { return 4 }
        if lowerInitial.contains("/yy/") { return 6 }
        return 0
      }()
      let query = [
        URLQueryItem(name: "tvbox_source", value: String(srcIdx)),
        URLQueryItem(name: "tvbox_live", value: String(liveIdx)),
        URLQueryItem(name: "url", value: split.cleanUrl),
      ]
      if let endpoint = makeEndpointUrl("/api/tvbox/live/play", queryItems: query),
         let dict = try? await requestJson(url: endpoint, timeout: 5) as? [String: Any] {
        let resolvedDirect = Self.stringValue(dict["direct_url"], fallback: Self.stringValue(dict["url"]))
        if !resolvedDirect.isEmpty && !resolvedDirect.contains("/api/vod/proxy") {
          let s2 = Self.splitUrlAndInlineHeaders(resolvedDirect)
          if !s2.cleanUrl.isEmpty, clientResolvedFlvUrl.isEmpty {
            directCleanUrl = s2.cleanUrl
          }
          for (k, v) in s2.headers where !v.isEmpty { mergedHeaders[k] = v }
        }
        if let hMap = (dict["headers"] as? [String: Any]) ?? (dict["header"] as? [String: Any]) {
          for (k, v) in hMap {
            let sv = Self.stringValue(v)
            if !sv.isEmpty { mergedHeaders[k] = sv }
          }
        }
      }
      if directCleanUrl.lowercased().contains(".flv") || directCleanUrl.lowercased().contains("douyucdn") {
        isKnownFlvGateway = true
      }
    }

    if !forceServerRelay && !directCleanUrl.isEmpty && !isKnownFlvGateway {
      let primaryRes = await resolveAndVerifyM3u8Url(initialUrl: directCleanUrl, headers: mergedHeaders, timeout: 2.8)
      if primaryRes.isVerifiedM3u8 {
        directCleanUrl = primaryRes.finalUrl
      } else if channel.urls.count > 1 {
        // Primary line did not verify as #EXTM3U in 2.8s -> race up to 3 backup lines in parallel so dead GSLB gateways are skipped immediately!
        var candidates: [(idx: Int, cleanUrl: String, headers: [String: String], rawUrl: String)] = []
        for offset in 1..<channel.urls.count {
          let cIdx = (safeIdx + offset) % channel.urls.count
          let cRaw = channel.urls[cIdx]
          let cSplit = Self.splitUrlAndInlineHeaders(cRaw)
          if cSplit.cleanUrl.lowercased().contains(".m3u8") && !cSplit.cleanUrl.contains("://[") {
            candidates.append((cIdx, cSplit.cleanUrl, buildHeaders(for: cSplit.headers, urlHint: cSplit.cleanUrl), cRaw))
            if candidates.count >= 3 { break }
          }
        }
        if !candidates.isEmpty {
          let sessionRef = self.session
          if let winner = await withTaskGroup(of: (finalUrl: String, headers: [String: String], rawUrl: String)?.self) { group -> (finalUrl: String, headers: [String: String], rawUrl: String)? in
            for cand in candidates {
              group.addTask {
                guard let u = URL(string: cand.cleanUrl) else { return nil }
                do {
                  var req = URLRequest(url: u)
                  req.httpMethod = "GET"
                  req.timeoutInterval = 3.2
                  for (k, v) in cand.headers where !v.isEmpty {
                    req.setValue(v, forHTTPHeaderField: k)
                  }
                  let (data, resp) = try await sessionRef.data(for: req)
                  if let http = resp as? HTTPURLResponse,
                     (200..<300).contains(http.statusCode),
                     let finalStr = resp.url?.absoluteString,
                     let text = String(data: data, encoding: .utf8),
                     text.contains("#EXTM3U") {
                    return (finalStr, cand.headers, cand.rawUrl)
                  }
                } catch {}
                return nil
              }
            }
            for await res in group {
              if let valid = res {
                group.cancelAll()
                return valid
              }
            }
            return nil
          } {
            directCleanUrl = winner.finalUrl
            mergedHeaders = winner.headers
            chosenRawUrl = winner.rawUrl
            split = Self.splitUrlAndInlineHeaders(chosenRawUrl)
          } else {
            directCleanUrl = primaryRes.finalUrl
          }
        } else {
          directCleanUrl = primaryRes.finalUrl
        }
      } else {
        directCleanUrl = primaryRes.finalUrl
      }
    }

    let proxyUrl = buildServerProxyUrl(targetUrl: directCleanUrl, headers: mergedHeaders)
    let isFlvStream = isKnownFlvGateway || directCleanUrl.lowercased().contains(".flv")

    if isFlvStream {
      let preferDirectFlv = !forceServerRelay
      let flvTarget = preferDirectFlv ? directCleanUrl : proxyUrl
      // Do NOT pre-open `TvLocalHlsProxyServer.shared.prepareFlvProxyPlaylistUrl` here!
      // `TvDirectFlvHardwareEngine` renders FLV directly via `AVSampleBufferDisplayLayer`, and opening a parallel
      // `TvLiveFlvSession` to the same single-use `wsAuth` Douyu/Huya FLV URL causes the CDN to kick the second connection.
      return TvResolvedPlayback(
        directUrl: flvTarget,
        serverProxyUrl: proxyUrl,
        headers: mergedHeaders,
        parseVia: preferDirectFlv ? "硬件FLV直连" : "服务端代理+硬件FLV",
        backendProxyPlayback: !preferDirectFlv,
        isFlvHardwareStream: true,
        flvPrimaryUrl: flvTarget,
        flvGatewayUrl: split.cleanUrl
      )
    }

    let needsProxyFirst = forceServerRelay
    var finalDirectUrl = directCleanUrl
    var parseViaLabel = "客户端直连"
    if !needsProxyFirst
        && TvLocalProxyTunnelServer.shared.isProxyActive
        && directCleanUrl.lowercased().contains(".m3u8")
        && !directCleanUrl.contains("://[") {
      if let localAcceleratedUrl = await TvLocalHlsProxyServer.shared.prepareProxyPlaylistUrl(
        gatewayUrl: split.cleanUrl,
        resolvedUrl: directCleanUrl,
        headers: mergedHeaders
      ) {
        finalDirectUrl = localAcceleratedUrl
        parseViaLabel = "代理多连接加速"
      }
    }

    return TvResolvedPlayback(
      directUrl: needsProxyFirst ? proxyUrl : finalDirectUrl,
      serverProxyUrl: proxyUrl,
      headers: mergedHeaders,
      parseVia: needsProxyFirst ? "服务端代理中转" : parseViaLabel,
      backendProxyPlayback: needsProxyFirst
    )
  }

  private nonisolated static func extractAttr(_ line: String, key: String) -> String? {
    guard let range = line.range(of: "\(key)=\"", options: .caseInsensitive) else { return nil }
    let sub = line[range.upperBound...]
    guard let endQuote = sub.firstIndex(of: "\"") else { return nil }
    return String(sub[..<endQuote])
  }

  // MARK: - 4. Library (Favorites & History)

  func fetchLibrary() async -> (favorites: [TvLibraryItem], history: [TvLibraryItem]) {
    guard let url = makeEndpointUrl("/api/tvbox/library"),
          let dict = try? await requestJson(url: url) as? [String: Any] else {
      return ([], [])
    }
    let favRaw = (dict["favorites"] as? [[String: Any]]) ?? []
    let histRaw = (dict["history"] as? [[String: Any]]) ?? []
    return (
      favRaw.map(Self.parseLibraryItem),
      histRaw.map(Self.parseLibraryItem)
    )
  }

  func upsertLibraryItem(kind: String, item: TvLibraryItem) async {
    guard let url = makeEndpointUrl("/api/tvbox/library") else { return }
    let payload: [String: Any] = [
      "kind": kind,
      "item": [
        "source": item.source,
        "source_name": item.sourceName,
        "vod_id": item.vodId,
        "title": item.title,
        "poster": item.poster,
        "pic": item.poster,
        "remark": item.remark,
        "episode": item.episode,
        "line": item.line,
        "position": item.position,
        "duration": item.duration,
        "updated": item.updated,
      ],
    ]
    _ = try? await requestJson(url: url, method: "PUT", body: payload)
  }

  func deleteLibraryItem(kind: String, source: String? = nil, vodId: String? = nil) async {
    var query = [URLQueryItem(name: "kind", value: kind)]
    var body: [String: Any] = ["kind": kind]
    if let source = source, !source.isEmpty {
      query.append(URLQueryItem(name: "source", value: source))
      body["source"] = source
    }
    if let vodId = vodId, !vodId.isEmpty {
      query.append(URLQueryItem(name: "vod_id", value: vodId))
      body["vod_id"] = vodId
    }
    if (source == nil || source!.isEmpty) && (vodId == nil || vodId!.isEmpty) {
      query.append(URLQueryItem(name: "clear", value: "1"))
      body["clear"] = true
    }
    guard let url = makeEndpointUrl("/api/tvbox/library", queryItems: query) else { return }
    _ = try? await requestJson(url: url, method: "DELETE", body: body)
  }

  // MARK: - 5. Downloads & Webpage Video Extractor

  func fetchDownloadTasks() async -> [TvDownloadTask] {
    guard let url = makeEndpointUrl("/api/tasks"),
          let rawAny = try? await requestJson(url: url),
          let rawList = rawAny as? [[String: Any]] else {
      return []
    }
    return rawList.map { item in
      TvDownloadTask(
        id: Self.stringValue(item["id"]),
        url: Self.stringValue(item["url"]),
        name: Self.stringValue(item["name"], fallback: "未命名任务"),
        status: Self.stringValue(item["status"], fallback: "Pending"),
        progress: Self.doubleValue(item["progress"], fallback: 0),
        speed: Self.doubleValue(item["speed"], fallback: 0),
        totalSegments: Self.intValue(item["total_segments"], fallback: 0),
        downloadedSegments: Self.intValue(item["downloaded_segments"], fallback: 0),
        urlType: Self.stringValue(item["url_type"], fallback: "m3u8"),
        outputFile: Self.stringValue(item["output_file"]),
        error: Self.stringValue(item["error"])
      )
    }
  }

  @discardableResult
  func createDownloadTask(
    url: String,
    name: String,
    headers: [String: String] = [:],
    telegramAccountId: String? = nil,
    forceDuplicate: Bool = false
  ) async throws -> String? {
    guard let endpoint = makeEndpointUrl("/api/download") else { return nil }
    var payload: [String: Any] = [
      "url": url.trimmingCharacters(in: .whitespacesAndNewlines),
      "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
    ]
    if !headers.isEmpty {
      payload["headers"] = headers
    }
    if let accId = telegramAccountId, !accId.isEmpty {
      payload["telegram_account_id"] = accId
    }
    if forceDuplicate {
      payload["force_duplicate"] = true
    }
    let res = try await requestJson(url: endpoint, method: "POST", body: payload)
    if let dict = res as? [String: Any] {
      let id = Self.stringValue(dict["id"])
      let dupId = Self.stringValue(dict["duplicate_of_task_id"])
      return !dupId.isEmpty ? dupId : (!id.isEmpty ? id : nil)
    }
    return nil
  }

  func retryDownloadTask(id: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/tasks/\(id)/retry") else { return }
    _ = try await requestJson(url: endpoint, method: "POST")
  }

  func deleteDownloadTask(id: String, deleteFiles: Bool = false) async throws {
    guard let endpoint = makeEndpointUrl(
      "/api/tasks/\(id)",
      queryItems: [URLQueryItem(name: "delete_files", value: deleteFiles ? "true" : "false")]
    ) else { return }
    _ = try await requestJson(url: endpoint, method: "DELETE")
  }

  func uploadTaskTo115(id: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/115/upload/\(id)") else { return }
    _ = try await requestJson(url: endpoint, method: "POST")
  }

  func extractWebVideo(urlOrText: String) async throws -> [TvExtractedCandidate] {
    guard let endpoint = makeEndpointUrl("/api/web/extract") else { return [] }
    let rawAny = try await requestJson(
      url: endpoint,
      method: "POST",
      body: ["url": urlOrText.trimmingCharacters(in: .whitespacesAndNewlines)],
      timeout: 40
    )
    guard let dict = rawAny as? [String: Any] else { return [] }
    let rawList = (dict["candidates"] as? [[String: Any]])
      ?? (dict["items"] as? [[String: Any]])
      ?? (dict["videos"] as? [[String: Any]])
      ?? (dict["list"] as? [[String: Any]])
      ?? []
    var result: [TvExtractedCandidate] = rawList.compactMap { item in
      let u = Self.stringValue(item["url"])
      guard !u.isEmpty else { return nil }
      var headers: [String: String] = [:]
      if let hMap = (item["headers"] as? [String: Any]) ?? (item["header"] as? [String: Any]) {
        for (k, v) in hMap {
          let sv = Self.stringValue(v)
          if !sv.isEmpty { headers[k] = sv }
        }
      }
      return TvExtractedCandidate(
        url: u,
        title: Self.stringValue(item["title"], fallback: Self.stringValue(item["name"], fallback: "提取视频")),
        type: Self.stringValue(item["type"], fallback: Self.stringValue(item["url_type"], fallback: "m3u8")),
        headers: headers
      )
    }
    if result.isEmpty, let u = dict["url"] as? String, !u.isEmpty {
      result.append(TvExtractedCandidate(url: u, title: "提取视频", type: "m3u8", headers: [:]))
    }
    return result
  }

  // MARK: - 6. Server Media Library (/api/files) & Multi-Storage (AList / WebDAV / 115 / Local Cache)

  func fetchFiles(path: String = "") async throws -> TvFileListing {
    var query: [URLQueryItem] = []
    if !path.isEmpty {
      query.append(URLQueryItem(name: "path", value: path))
    }
    guard let endpoint = makeEndpointUrl("/api/files", queryItems: query),
          let dict = try await requestJson(url: endpoint) as? [String: Any] else {
      return TvFileListing(path: "", parent: "", root: "/", entries: [])
    }
    let rawEntries = (dict["entries"] as? [[String: Any]]) ?? []
    let entries = rawEntries.map { item in
      TvFileEntry(
        name: Self.stringValue(item["name"]),
        path: Self.stringValue(item["path"]),
        size: Int64(Self.intValue(item["size"], fallback: 0)),
        modTime: Self.stringValue(item["mod_time"]),
        isDir: (item["is_dir"] as? Bool) == true,
        isMp4: (item["is_mp4"] as? Bool) == true,
        ext: Self.stringValue(item["ext"]),
        mountId: "builtin_server",
        sourceKind: .server
      )
    }
    return TvFileListing(
      path: Self.stringValue(dict["path"]),
      parent: Self.stringValue(dict["parent"]),
      root: Self.stringValue(dict["root"], fallback: "/"),
      entries: entries
    )
  }

  func buildFileStreamUrl(path: String) -> String {
    makeEndpointUrl("/api/files/open", queryItems: [URLQueryItem(name: "path", value: path)])?.absoluteString ?? ""
  }

  func buildFileDownloadUrl(path: String) -> String {
    makeEndpointUrl("/api/files/download", queryItems: [URLQueryItem(name: "path", value: path)])?.absoluteString
      ?? buildFileStreamUrl(path: path)
  }

  func fetchFilePreviewText(urlStr: String, headers: [String: String] = [:], maxBytes: Int = 65536) async throws -> String {
    guard let u = URL(string: urlStr) else {
      throw NSError(domain: "TvApiClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的文件预览地址"])
    }
    func buildRequest(withRange: Bool) -> URLRequest {
      var req = URLRequest(url: u)
      req.timeoutInterval = 14
      if withRange {
        req.setValue("bytes=0-\(max(1024, maxBytes - 1))", forHTTPHeaderField: "Range")
      }
      if urlStr.hasPrefix(baseUrl), !authSecret.isEmpty {
        req.setValue("Bearer \(authSecret)", forHTTPHeaderField: "Authorization")
        req.setValue(authSecret, forHTTPHeaderField: "X-Auth-Secret")
      }
      for (k, v) in headers where !v.isEmpty {
        req.setValue(v, forHTTPHeaderField: k)
      }
      return req
    }

    var fetchedData: Data? = nil
    if let (d, resp) = try? await session.data(for: buildRequest(withRange: true)),
       let http = resp as? HTTPURLResponse,
       (200..<300).contains(http.statusCode),
       !d.isEmpty {
      fetchedData = d
    } else {
      let (d, _) = try await session.data(for: buildRequest(withRange: false))
      fetchedData = d
    }

    let data = fetchedData ?? Data()
    let slice = data.count > maxBytes ? data.prefix(maxBytes) : data[...]
    if let utf8 = String(data: Data(slice), encoding: .utf8) {
      return utf8
    }
    if let gbk = String(data: Data(slice), encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))) {
      return gbk
    }
    return String(decoding: slice, as: UTF8.self)
  }

  func fetchFilePreviewImageData(urlStr: String, headers: [String: String] = [:]) async -> Data? {
    guard let u = URL(string: urlStr) else { return nil }
    var req = URLRequest(url: u)
    req.timeoutInterval = 18
    if urlStr.hasPrefix(baseUrl), !authSecret.isEmpty {
      req.setValue("Bearer \(authSecret)", forHTTPHeaderField: "Authorization")
      req.setValue(authSecret, forHTTPHeaderField: "X-Auth-Secret")
    }
    for (k, v) in headers where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let (data, resp) = try? await imageSession.data(for: req),
       let http = resp as? HTTPURLResponse,
       (200..<300).contains(http.statusCode),
       !data.isEmpty {
      return data
    }
    return nil
  }

  func convertFileToMp4(path: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/files/convert") else { return }
    var cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
    while cleanPath.hasPrefix("/") {
      cleanPath.removeFirst()
    }
    _ = try await requestJson(url: endpoint, method: "POST", body: ["path": cleanPath])
  }

  func uploadFileTo115(path: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/files/upload-115") else { return }
    var cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
    while cleanPath.hasPrefix("/") {
      cleanPath.removeFirst()
    }
    _ = try await requestJson(url: endpoint, method: "POST", body: ["path": cleanPath])
  }

  func renameFile(path: String, newName: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/files/rename") else { return }
    _ = try await requestJson(url: endpoint, method: "POST", body: ["path": path, "new_name": newName])
  }

  func createDirectory(parentPath: String, name: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/files/mkdir") else { return }
    _ = try await requestJson(url: endpoint, method: "POST", body: ["path": parentPath, "name": name])
  }

  func deleteFile(path: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/files", queryItems: [URLQueryItem(name: "path", value: path)]) else { return }
    _ = try await requestJson(url: endpoint, method: "DELETE")
  }

  /// Uploads raw file data to the backend server directory:
  /// 1) Tries `POST /api/files/upload?path=<dir>&name=<filename>` or multipart `/api/files/upload`
  /// 2) If backend is an older version without `/api/files/upload`, automatically falls back to saving on Apple TV local HTTP server and triggering `POST /api/download` so the backend server pulls it!
  func uploadDataToServerDirectory(
    fileData: Data,
    fileName: String,
    targetDir: String,
    lanBaseUrl: String? = nil,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let totalBytes = Int64(fileData.count)
    onProgress(0, totalBytes)
    if let endpoint = makeEndpointUrl(
      "/api/files/upload",
      queryItems: [
        URLQueryItem(name: "path", value: targetDir),
        URLQueryItem(name: "name", value: fileName)
      ]
    ) {
      let boundary = "----TvUploadBoundary\(Int(Date().timeIntervalSince1970 * 1000))"
      var body = Data()
      body.append(Data("--\(boundary)\r\n".utf8))
      body.append(Data("Content-Disposition: form-data; name=\"path\"\r\n\r\n\(targetDir)\r\n".utf8))
      body.append(Data("--\(boundary)\r\n".utf8))
      body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
      body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
      body.append(fileData)
      body.append(Data("\r\n--\(boundary)--\r\n".utf8))

      var req = URLRequest(url: endpoint)
      req.httpMethod = "POST"
      req.timeoutInterval = 300
      req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
      if !authSecret.isEmpty {
        req.setValue("Bearer \(authSecret)", forHTTPHeaderField: "Authorization")
        req.setValue(authSecret, forHTTPHeaderField: "X-Auth-Secret")
      }
      if let (_, resp) = try? await TvStreamingHttpTransfer.shared.upload(
        request: req,
        data: body,
        logicalTotalBytes: totalBytes,
        onProgress: onProgress
      ),
      let http = resp as? HTTPURLResponse,
      (200..<300).contains(http.statusCode) {
        onProgress(totalBytes, totalBytes)
        return
      }
    }

    // Fallback: if `/api/files/upload` is not supported on backend, save to local staging and trigger `/api/download` if LAN reachable
    if let lan = lanBaseUrl, !lan.isEmpty {
      let encodedName = fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileName
      let pullUrl = "\(lan)/local-cache/\(encodedName)"
      _ = try await createDownloadTask(url: pullUrl, name: fileName)
      onProgress(totalBytes, totalBytes)
      return
    }
    throw NSError(
      domain: "TvApiClient",
      code: -404,
      userInfo: [NSLocalizedDescriptionKey: "当前服务端暂未开启 /api/files/upload 直传接口，文件已自动存入本机离线缓存或请挂载 AList/WebDAV 上传"]
    )
  }

  // MARK: - 7. 115 Cloud Drive & Server Settings & Proxy

  func fetch115Status() async -> [String: Any] {
    guard let endpoint = makeEndpointUrl("/api/115/status"),
          let dict = try? await requestJson(url: endpoint) as? [String: Any] else {
      return [:]
    }
    return dict
  }

  func login115WithCookie(cookie: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/115/login") else { return }
    let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
    _ = try await requestJson(url: endpoint, method: "POST", body: ["cookies": trimmed, "cookie": trimmed])
  }

  func fetch115QrCode() async throws -> [String: Any] {
    guard let endpoint = makeEndpointUrl("/api/115/qrcode"),
          let dict = try await requestJson(url: endpoint) as? [String: Any] else {
      return [:]
    }
    return dict
  }

  func check115QrCode(token: String) async -> [String: Any] {
    guard let endpoint = makeEndpointUrl("/api/115/check-qrcode", queryItems: [URLQueryItem(name: "token", value: token)]),
          let dict = try? await requestJson(url: endpoint) as? [String: Any] else {
      return [:]
    }
    return dict
  }

  func logout115() async throws {
    guard let endpoint = makeEndpointUrl("/api/115/logout") else { return }
    _ = try await requestJson(url: endpoint, method: "POST")
  }

  func fetchServerSettings() async -> [String: Any] {
    guard let endpoint = makeEndpointUrl("/api/settings"),
          let dict = try? await requestJson(url: endpoint) as? [String: Any] else {
      return [:]
    }
    return dict
  }

  func saveServerSettings(_ settings: [String: Any]) async throws {
    guard let endpoint = makeEndpointUrl("/api/settings") else { return }
    _ = try await requestJson(url: endpoint, method: "POST", body: settings)
  }

  func restartServerService() async throws {
    guard let endpoint = makeEndpointUrl("/api/system/restart") else { return }
    _ = try await requestJson(url: endpoint, method: "POST")
  }

  func fetchProxyConfig() async -> (services: [TvProxyServiceConfig], statuses: [TvProxyRuntimeStatus]) {
    guard let endpoint = makeEndpointUrl("/api/proxy"),
          let dict = try? await requestJson(url: endpoint) as? [String: Any] else {
      return ([], [])
    }
    let rawServices = (dict["services"] as? [[String: Any]]) ?? []
    let rawStatuses = (dict["statuses"] as? [[String: Any]]) ?? []
    let services = rawServices.map { item in
      TvProxyServiceConfig(
        id: Self.stringValue(item["id"]),
        name: Self.stringValue(item["name"]),
        proto: Self.stringValue(item["protocol"], fallback: "http"),
        listenHost: Self.stringValue(item["listen_host"], fallback: "127.0.0.1"),
        port: Self.intValue(item["port"], fallback: 3128),
        enabled: (item["enabled"] as? Bool) == true,
        username: Self.stringValue(item["username"]),
        password: Self.stringValue(item["password"]),
        cipher: Self.stringValue(item["cipher"], fallback: "aes-256-gcm")
      )
    }
    let statuses = rawStatuses.map { item in
      TvProxyRuntimeStatus(
        id: Self.stringValue(item["id"]),
        running: (item["running"] as? Bool) == true || Self.stringValue(item["status"]) == "running",
        address: Self.stringValue(item["address"], fallback: Self.stringValue(item["listen_address"])),
        error: Self.stringValue(item["error"], fallback: Self.stringValue(item["last_error"])),
        activeConnections: Self.intValue(item["active_connections"], fallback: 0),
        totalConnections: Self.intValue(item["total_connections"], fallback: 0)
      )
    }
    return (services, statuses)
  }

  func testProxyService(id: String) async throws {
    guard let endpoint = makeEndpointUrl("/api/proxy/test") else { return }
    _ = try await requestJson(url: endpoint, method: "POST", body: ["id": id])
  }

  struct SubscriptionFetchResult {
    let nodes: [TvSubscriptionNode]
    let uploadBytes: Int64?
    let downloadBytes: Int64?
    let totalBytes: Int64?
    let expireTimestampSec: Int64?
    let error: String?
  }

  func fetchSubscriptionDetail(
    urlStr: String,
    subId: String,
    subName: String
  ) async -> SubscriptionFetchResult {
    let trimmedUrl = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmedUrl) else {
      return SubscriptionFetchResult(
        nodes: [],
        uploadBytes: nil,
        downloadBytes: nil,
        totalBytes: nil,
        expireTimestampSec: nil,
        error: "订阅链接格式无效"
      )
    }

    var candidateSessions: [(sess: URLSession, targetUrl: URL, extraHeaders: [String: String], ua: String)] = []
    if let proxyDict = TvLocalProxyTunnelServer.shared.proxyConnectionDictionary(allowFallbackNode: true) {
      let pCfg = URLSessionConfiguration.ephemeral
      pCfg.timeoutIntervalForRequest = 6.5
      pCfg.timeoutIntervalForResource = 12
      pCfg.connectionProxyDictionary = proxyDict
      let proxiedSess = URLSession(configuration: pCfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
      candidateSessions.append((proxiedSess, url, [:], "v2rayNG/1.8.19"))
    }
    let dCfg = URLSessionConfiguration.ephemeral
    dCfg.timeoutIntervalForRequest = 5.5
    dCfg.timeoutIntervalForResource = 10
    dCfg.connectionProxyDictionary = [:]
    let directSess = URLSession(configuration: dCfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
    candidateSessions.append((directSess, url, [:], "v2rayNG/1.8.19"))
    candidateSessions.append((directSess, url, [:], "Clash.Meta/v1.18.1"))

    let rCfg = URLSessionConfiguration.ephemeral
    rCfg.timeoutIntervalForRequest = 10
    rCfg.timeoutIntervalForResource = 16
    rCfg.connectionProxyDictionary = [:]
    let relaySess = URLSession(configuration: rCfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
    for ua in ["v2rayNG/1.8.19", "Clash.Meta/v1.18.1"] {
      let relayStr = buildServerProxyUrl(targetUrl: trimmedUrl, headers: ["User-Agent": ua])
      if let relayUrl = URL(string: relayStr) {
        var relayHdrs = authHeaders
        if !authSecret.isEmpty {
          relayHdrs["Authorization"] = "Bearer \(authSecret)"
          relayHdrs["X-Auth-Secret"] = authSecret
        }
        candidateSessions.append((relaySess, relayUrl, relayHdrs, ua))
      }
    }

    var uniqueSessionsToClose: [URLSession] = [directSess, relaySess]
    if let first = candidateSessions.first?.sess, first !== directSess && first !== relaySess {
      uniqueSessionsToClose.append(first)
    }
    defer {
      for s in uniqueSessionsToClose {
        s.finishTasksAndInvalidate()
      }
    }

    var lastErr: String = "拉取订阅为空"
    for cand in candidateSessions {
      do {
        var req = URLRequest(url: cand.targetUrl)
        req.timeoutInterval = 10
        req.setValue(cand.ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in cand.extraHeaders where !v.isEmpty {
          req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, resp) = try await cand.sess.data(for: req)
        var upload: Int64? = nil
        var download: Int64? = nil
        var total: Int64? = nil
        var expire: Int64? = nil
        if let http = resp as? HTTPURLResponse {
          for (k, v) in http.allHeaderFields {
            if String(describing: k).lowercased() == "subscription-userinfo" {
              let rawInfo = String(describing: v)
              let parsedInfo = Self.parseSubscriptionUserInfoHeader(rawInfo)
              upload = parsedInfo.upload
              download = parsedInfo.download
              total = parsedInfo.total
              expire = parsedInfo.expire
              break
            }
          }
        }
        guard let rawText = String(data: data, encoding: .utf8), !rawText.isEmpty else { continue }
        let parsed = await Task.detached(priority: .userInitiated) {
          Self.parseSubscriptionText(rawText, subId: subId, subName: subName)
        }.value
        if !parsed.isEmpty {
          return SubscriptionFetchResult(
            nodes: parsed,
            uploadBytes: upload,
            downloadBytes: download,
            totalBytes: total,
            expireTimestampSec: expire,
            error: nil
          )
        }
      } catch {
        lastErr = error.localizedDescription
        continue
      }
    }
    return SubscriptionFetchResult(
      nodes: [],
      uploadBytes: nil,
      downloadBytes: nil,
      totalBytes: nil,
      expireTimestampSec: nil,
      error: lastErr
    )
  }

  func fetchSubscriptionNodes(urlStr: String) async -> [TvSubscriptionNode] {
    let res = await fetchSubscriptionDetail(urlStr: urlStr, subId: "sub_default", subName: "默认订阅")
    return res.nodes
  }

  private nonisolated static func parseSubscriptionUserInfoHeader(_ raw: String) -> (upload: Int64?, download: Int64?, total: Int64?, expire: Int64?) {
    var up: Int64? = nil
    var down: Int64? = nil
    var tot: Int64? = nil
    var exp: Int64? = nil
    for part in raw.components(separatedBy: ";") {
      let kv = part.components(separatedBy: "=")
      guard kv.count == 2 else { continue }
      let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let valStr = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
      guard let val = Int64(valStr) else { continue }
      switch key {
      case "upload": up = val
      case "download": down = val
      case "total": tot = val
      case "expire": exp = val
      default: break
      }
    }
    return (up, down, tot, exp)
  }

  nonisolated static func parseSubscriptionText(
    _ rawText: String,
    subId: String = "manual",
    subName: String = "手动导入"
  ) -> [TvSubscriptionNode] {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    var decoded = trimmed
    if !trimmed.contains("://") && !trimmed.contains("proxies:") {
      if let str = decodeBase64Flexible(trimmed) {
        decoded = str
      }
    }

    var nodes: [TvSubscriptionNode] = []
    var seenKeys = Set<String>()

    for rawLine in decoded.components(separatedBy: .newlines) {
      if nodes.count >= 120 { break }
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasPrefix("#") { continue }

      // Stop immediately when Clash YAML reaches proxy-groups or rules (avoids iterating 15,000+ rule lines!)
      if line.hasPrefix("proxy-groups:") || line.hasPrefix("rules:") || line.hasPrefix("rule-providers:") {
        break
      }

      if let schemeRange = line.range(of: "://") {
        let proto = String(line[..<schemeRange.lowerBound]).lowercased()
        let bodyAfterScheme = String(line[schemeRange.upperBound...])

        // 1. vmess://base64_json
        if proto == "vmess" {
          let cleanB64 = bodyAfterScheme.components(separatedBy: "#").first ?? bodyAfterScheme
          if let jsonStr = decodeBase64Flexible(cleanB64),
             let jsonData = jsonStr.data(using: .utf8),
             let dict = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
            let name = stringValue(dict["ps"], fallback: "VMESS").trimmingCharacters(in: .whitespacesAndNewlines)
            let host = stringValue(dict["add"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let port = intValue(dict["port"], fallback: 0)
            if !host.isEmpty && port > 0 && !isInfoNodeName(name) {
              let dedup = "VMESS_\(host)_\(port)_\(name)"
              if seenKeys.insert(dedup).inserted {
                nodes.append(
                  TvSubscriptionNode(
                    id: "\(subId)_\(nodes.count)_VMESS_\(host)_\(port)",
                    name: name,
                    type: "VMESS",
                    host: host,
                    port: port,
                    subscriptionId: subId,
                    subscriptionName: subName,
                    rawUri: line
                  )
                )
              }
            }
          }
          continue
        }

        // 2. ss://, trojan://, vless://, hy2://, hysteria2://, socks5://, http://
        var name = proto.uppercased()
        if let hashIdx = line.lastIndex(of: "#") {
          let frag = String(line[line.index(after: hashIdx)...])
          name = (frag.removingPercentEncoding ?? frag).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var candidateLine = bodyAfterScheme
        if let hIdx = candidateLine.firstIndex(of: "#") {
          candidateLine = String(candidateLine[..<hIdx])
        }
        if !candidateLine.contains("@"), let decodedSS = decodeBase64Flexible(candidateLine), decodedSS.contains("@") {
          candidateLine = decodedSS
        }

        var hostPortPart = candidateLine
        if let atIdx = candidateLine.lastIndex(of: "@") {
          hostPortPart = String(candidateLine[candidateLine.index(after: atIdx)...])
        }
        if let qIdx = hostPortPart.firstIndex(of: "?") { hostPortPart = String(hostPortPart[..<qIdx]) }
        if let sIdx = hostPortPart.firstIndex(of: "/") { hostPortPart = String(hostPortPart[..<sIdx]) }
        let parts = hostPortPart.components(separatedBy: ":")
        if parts.count >= 2, let p = Int(parts.last ?? ""), p > 0 {
          let host = parts.dropLast().joined(separator: ":")
          let isDummyLocal = (subId != "manual" && subId != "server") &&
            (host == "127.0.0.1" || host == "0.0.0.0" || host == "localhost" || p <= 1)
          if !host.isEmpty && !isDummyLocal && !isInfoNodeName(name) {
            let upProto = proto.uppercased()
            let dedup = "\(upProto)_\(host)_\(p)_\(name)"
            if seenKeys.insert(dedup).inserted {
              nodes.append(
                TvSubscriptionNode(
                  id: "\(subId)_\(nodes.count)_\(upProto)_\(host)_\(p)",
                  name: name,
                  type: upProto,
                  host: host,
                  port: p,
                  subscriptionId: subId,
                  subscriptionName: subName,
                  rawUri: line
                )
              )
            }
          }
        }
      } else if line.contains("server:") && line.contains("port:") {
        // Inline Clash YAML proxy line `{name: ..., server: ..., port: ..., type: ...}`
        let name = extractYamlField(line, key: "name") ?? "节点"
        let server = extractYamlField(line, key: "server") ?? ""
        let port = Int(extractYamlField(line, key: "port") ?? "0") ?? 0
        let type = (extractYamlField(line, key: "type") ?? "PROXY").uppercased()
        let isDummyLocal = (subId != "manual" && subId != "server") &&
          (server == "127.0.0.1" || server == "0.0.0.0" || server == "localhost" || port <= 1)
        if !server.isEmpty && port > 0 && !isDummyLocal && !isInfoNodeName(name) {
          let dedup = "\(type)_\(server)_\(port)_\(name)"
          if seenKeys.insert(dedup).inserted {
            nodes.append(
              TvSubscriptionNode(
                id: "\(subId)_\(nodes.count)_\(type)_\(server)_\(port)",
                name: name,
                type: type,
                host: server,
                port: port,
                subscriptionId: subId,
                subscriptionName: subName,
                rawUri: line
              )
            )
          }
        }
      }
    }
    return nodes
  }

  private nonisolated static func isInfoNodeName(_ name: String) -> Bool {
    let keywords = ["剩余流量", "套餐到期", "官网", "重置", "不支持", "推荐客户端", "防失联", "群组", "公告", "网址", "过期", "到期"]
    for kw in keywords where name.contains(kw) {
      return true
    }
    return false
  }

  private nonisolated static func decodeBase64Flexible(_ raw: String) -> String? {
    var padded = raw
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
      .components(separatedBy: .whitespacesAndNewlines)
      .joined()
    guard !padded.isEmpty else { return nil }
    while padded.count % 4 != 0 { padded.append("=") }
    guard let data = Data(base64Encoded: padded, options: .ignoreUnknownCharacters) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private nonisolated static func extractYamlField(_ line: String, key: String) -> String? {
    guard let r = line.range(of: "\(key):") else { return nil }
    var sub = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
    if let comma = sub.firstIndex(of: ",") { sub = String(sub[..<comma]) }
    if let brace = sub.firstIndex(of: "}") { sub = String(sub[..<brace]) }
    return sub.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
  }

  // MARK: - 8. Telegram Full Client API

  func fetchTelegramAccounts() async -> (activeId: String, accounts: [TvTelegramAccount]) {
    guard let url = makeEndpointUrl("/api/telegram/accounts"),
          let dict = try? await requestJson(url: url) as? [String: Any] else {
      return ("default", [])
    }
    let activeId = Self.stringValue(dict["active_id"], fallback: "default")
    let rawList = (dict["accounts"] as? [[String: Any]]) ?? []
    let accounts = rawList.map { item in
      TvTelegramAccount(
        id: Self.stringValue(item["id"], fallback: "default"),
        name: Self.stringValue(item["name"], fallback: "默认账号"),
        username: Self.stringValue(item["username"]),
        userId: Self.stringValue(item["user_id"]),
        avatar: Self.stringValue(item["avatar"], fallback: Self.stringValue(item["photo"]))
      )
    }
    return (activeId, accounts)
  }

  func setActiveTelegramAccount(_ accountId: String) async {
    guard let url = makeEndpointUrl("/api/telegram/accounts/active") else { return }
    _ = try? await requestJson(url: url, method: "POST", body: ["account_id": accountId])
  }

  func createTelegramAccount(name: String) async throws -> TvTelegramAccount {
    guard let url = makeEndpointUrl("/api/telegram/accounts"),
          let dict = try await requestJson(url: url, method: "POST", body: ["name": name]) as? [String: Any] else {
      throw NSError(domain: "TvApiClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "创建账号失败"])
    }
    return TvTelegramAccount(
      id: Self.stringValue(dict["id"], fallback: "default"),
      name: Self.stringValue(dict["name"], fallback: name),
      username: Self.stringValue(dict["username"]),
      userId: Self.stringValue(dict["user_id"]),
      avatar: Self.stringValue(dict["avatar"])
    )
  }

  func fetchTelegramStatus(accountId: String) async -> TvTelegramAuthStatus {
    guard let url = makeEndpointUrl("/api/telegram/status", queryItems: [URLQueryItem(name: "account_id", value: accountId)]),
          let dict = try? await requestJson(url: url, timeout: 30) as? [String: Any] else {
      return TvTelegramAuthStatus()
    }
    return TvTelegramAuthStatus(
      configured: (dict["configured"] as? Bool) == true,
      authorized: (dict["authorized"] as? Bool) == true,
      codeSent: (dict["code_sent"] as? Bool) == true,
      passwordRequired: (dict["password_required"] as? Bool) == true
    )
  }

  func saveTelegramApiConfig(accountId: String, apiId: Int, apiHash: String, proxyUrl: String = "") async throws {
    guard let url = makeEndpointUrl("/api/telegram/config", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return }
    _ = try await requestJson(
      url: url,
      method: "POST",
      body: [
        "api_id": apiId,
        "api_hash": apiHash.trimmingCharacters(in: .whitespacesAndNewlines),
        "proxy_url": proxyUrl.trimmingCharacters(in: .whitespacesAndNewlines),
      ]
    )
  }

  func sendTelegramLoginCode(accountId: String, phone: String) async throws {
    guard let url = makeEndpointUrl("/api/telegram/send-code", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return }
    _ = try await requestJson(url: url, method: "POST", body: ["phone": phone], timeout: 45)
  }

  func submitTelegramLogin(accountId: String, code: String, password: String = "") async throws -> TvTelegramAuthStatus {
    guard let url = makeEndpointUrl("/api/telegram/login", queryItems: [URLQueryItem(name: "account_id", value: accountId)]),
          let dict = try await requestJson(
            url: url,
            method: "POST",
            body: ["code": code, "password": password],
            timeout: 45
          ) as? [String: Any] else {
      return TvTelegramAuthStatus(authorized: true)
    }
    return TvTelegramAuthStatus(
      configured: (dict["configured"] as? Bool) == true,
      authorized: (dict["authorized"] as? Bool) == true,
      codeSent: (dict["code_sent"] as? Bool) == true,
      passwordRequired: (dict["password_required"] as? Bool) == true
    )
  }

  func fetchTelegramFolders(accountId: String) async -> [TvTelegramFolder] {
    guard let url = makeEndpointUrl("/api/telegram/folders", queryItems: [URLQueryItem(name: "account_id", value: accountId)]),
          let dict = try? await requestJson(url: url, timeout: 25) as? [String: Any],
          let raw = dict["folders"] as? [[String: Any]] else {
      return [TvTelegramFolder(key: "0", title: "全部会话", emoji: "")]
    }
    let folders = raw.map { item in
      TvTelegramFolder(
        key: Self.stringValue(item["key"], fallback: "0"),
        title: Self.stringValue(item["title"], fallback: "全部会话"),
        emoji: Self.stringValue(item["emoji"])
      )
    }
    return folders.isEmpty ? [TvTelegramFolder(key: "0", title: "全部会话", emoji: "")] : folders
  }

  func fetchTelegramChats(accountId: String, folder: String = "0", cursor: String = "") async -> (chats: [TvTelegramChat], nextCursor: String) {
    var query = [
      URLQueryItem(name: "account_id", value: accountId),
      URLQueryItem(name: "limit", value: "60"),
    ]
    if folder.hasPrefix("filter:") {
      query.append(URLQueryItem(name: "folder", value: "0"))
      query.append(URLQueryItem(name: "filter_id", value: String(folder.dropFirst(7))))
    } else {
      query.append(URLQueryItem(name: "folder", value: folder))
    }
    if !cursor.isEmpty {
      query.append(URLQueryItem(name: "cursor", value: cursor))
    }
    guard let url = makeEndpointUrl("/api/telegram/chats", queryItems: query),
          let dict = try? await requestJson(url: url, timeout: 35) as? [String: Any] else {
      return ([], "")
    }
    let nextCursor = Self.stringValue(dict["next_cursor"])
    let rawChats = (dict["chats"] as? [[String: Any]]) ?? []
    let chats = rawChats.map { item -> TvTelegramChat in
      let rawPeer = Self.stringValue(item["peer"], fallback: Self.stringValue(item["id"]))
      let kindStr = Self.stringValue(item["kind"])
      let typeHint = Self.stringValue(item["type"], fallback: Self.stringValue(item["peer_type"]))
      let readOnly = (item["read_only"] as? Bool) == true
      let isSelf = (item["self"] as? Bool) == true
      let isBroadcast = (item["broadcast"] as? Bool) == true
        || (item["is_broadcast"] as? Bool) == true
        || kindStr.contains("频道")
      let canonicalPeer = TvTelegramChat.resolveCanonicalPeer(
        rawPeer: rawPeer,
        kind: kindStr,
        typeHint: typeHint,
        broadcast: isBroadcast,
        readOnly: readOnly,
        isSelf: isSelf
      )
      return TvTelegramChat(
        peer: canonicalPeer,
        title: Self.stringValue(item["title"], fallback: "对话"),
        kind: kindStr,
        preview: Self.stringValue(item["preview"], fallback: Self.stringValue(item["last_message"])),
        avatar: Self.stringValue(item["avatar"], fallback: Self.stringValue(item["photo"])),
        avatarPhotoId: Self.stringValue(item["avatar_photo_id"]),
        avatarDcId: Self.intValue(item["avatar_dc_id"], fallback: 0),
        date: Self.intValue(item["date"], fallback: 0),
        unread: Self.intValue(item["unread"], fallback: Self.intValue(item["unread_count"], fallback: 0)),
        readOnly: readOnly,
        broadcast: isBroadcast || (readOnly && !isSelf && canonicalPeer.hasPrefix("channel:") && !kindStr.contains("群")),
        isSelf: isSelf,
        isContact: (item["contact"] as? Bool) == true,
        muted: folder == "1"
          || (item["muted"] as? Bool) == true
          || (item["is_muted"] as? Bool) == true
          || (item["notification_muted"] as? Bool) == true
          || (item["silent"] as? Bool) == true
          || (item["ignored"] as? Bool) == true
          || (item["archived"] as? Bool) == true
          || Self.intValue(item["folder_id"], fallback: 0) == 1
          || Self.intValue(item["mute_until"], fallback: 0) > Int(Date().timeIntervalSince1970),
        topMessageId: Self.intValue(item["top_message_id"], fallback: 0),
        readOutboxMaxId: Self.intValue(item["read_outbox_max_id"], fallback: 0)
      )
    }
    return (chats, nextCursor)
  }

  func fetchTelegramMessages(accountId: String, peer: String, offsetId: Int = 0) async -> (messages: [TvTelegramMessage], nextOffset: Int) {
    var query = [
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "offset_id", value: String(offsetId)),
      URLQueryItem(name: "limit", value: "50"),
      URLQueryItem(name: "mark_read", value: "1"),
    ]
    if !accountId.isEmpty {
      query.append(URLQueryItem(name: "account_id", value: accountId))
    }
    guard let url = makeEndpointUrl("/api/telegram/messages", queryItems: query),
          let dict = try? await requestJson(url: url, timeout: 35) as? [String: Any] else {
      return ([], 0)
    }
    let nextOffset = Self.intValue(dict["next_offset"], fallback: 0)
    let rawMsgs = (dict["messages"] as? [[String: Any]]) ?? []
    var messages = rawMsgs.compactMap(Self.parseTelegramMessage)
    messages.sort { $0.id < $1.id }
    return (messages, rawMsgs.isEmpty ? 0 : nextOffset)
  }

  func markTelegramChatRead(accountId: String, peer: String, maxId: Int = 0) async {
    guard let url = makeEndpointUrl("/api/telegram/read", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return }
    var body: [String: Any] = ["peer": peer]
    if maxId > 0 { body["max_id"] = maxId }
    _ = try? await requestJson(url: url, method: "POST", body: body, timeout: 6)
  }

  func sendTelegramTextMessage(accountId: String, peer: String, text: String, replyTo: Int = 0) async throws -> TvTelegramMessage? {
    guard let url = makeEndpointUrl("/api/telegram/send", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return nil }
    let randomHex = String(format: "%016llx", UInt64.random(in: 1...UInt64.max))
    let res = try await requestJson(
      url: url,
      method: "POST",
      body: [
        "peer": peer,
        "text": text,
        "reply_to": replyTo,
        "random_id": randomHex,
      ],
      timeout: 30
    )
    if let dict = res as? [String: Any],
       let msgDict = dict["message"] as? [String: Any] {
      return Self.parseTelegramMessage(msgDict)
    }
    return nil
  }

  func deleteTelegramMessages(accountId: String, peer: String, messageIds: [Int], revoke: Bool = true) async throws {
    guard let url = makeEndpointUrl("/api/telegram/delete-messages", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return }
    _ = try await requestJson(
      url: url,
      method: "POST",
      body: [
        "peer": peer,
        "ids": messageIds,
        "revoke": revoke,
      ],
      timeout: 20
    )
  }

  func fetchTelegramFilePreview(accountId: String, peer: String, messageId: Int) async throws -> TvTelegramFilePreview {
    let items = [
      URLQueryItem(name: "account_id", value: accountId),
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "message_id", value: String(messageId)),
    ]
    guard let url = makeEndpointUrl("/api/telegram/file-preview", queryItems: items),
          let dict = try await requestJson(url: url, timeout: 25) as? [String: Any] else {
      throw NSError(domain: "TvApiClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法加载文件预览"])
    }
    return TvTelegramFilePreview(
      title: Self.stringValue(dict["name"], fallback: Self.stringValue(dict["title"], fallback: "文件预览")),
      content: Self.stringValue(dict["content"], fallback: Self.stringValue(dict["text"])),
      mimeType: Self.stringValue(dict["mime_type"]),
      size: Int64(Self.intValue(dict["size"], fallback: 0))
    )
  }

  func pressTelegramButton(accountId: String, peer: String, messageId: Int, button: TvTelegramMessageButton) async -> String {
    guard let url = makeEndpointUrl("/api/telegram/button", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return "" }
    let randomHex = String(format: "%016llx", UInt64.random(in: 1...UInt64.max))
    guard let dict = try? await requestJson(
      url: url,
      method: "POST",
      body: [
        "peer": peer,
        "message_id": messageId,
        "row": button.row,
        "column": button.column,
        "token": button.token,
        "random_id": randomHex,
      ],
      timeout: 25
    ) as? [String: Any] else {
      return ""
    }
    return Self.stringValue(dict["notice"], fallback: Self.stringValue(dict["message_text"]))
  }

  func performTelegramConversationAction(accountId: String, peer: String, action: String) async throws {
    guard let url = makeEndpointUrl("/api/telegram/conversation-action", queryItems: [URLQueryItem(name: "account_id", value: accountId)]) else { return }
    let normPeer = TvTelegramChat.normalizePeerIdentifier(peer)
    let numId = TvTelegramChat.extractNumericPeerId(normPeer)
    var primaryPeer = normPeer.isEmpty ? peer : normPeer
    if action == "leave" && !numId.isEmpty && primaryPeer.hasPrefix("user:") {
      primaryPeer = "channel:\(numId)"
    }
    do {
      _ = try await requestJson(
        url: url,
        method: "POST",
        body: ["peer": primaryPeer, "action": action],
        timeout: 30
      )
      return
    } catch {
      guard !numId.isEmpty else { throw error }
      var fallbacks: [(String, String)] = []
      if action == "leave" {
        if primaryPeer != "channel:\(numId)" { fallbacks.append(("channel:\(numId)", "leave")) }
        if primaryPeer != "chat:\(numId)" { fallbacks.append(("chat:\(numId)", "leave")) }
      } else if action == "delete_contact" {
        fallbacks.append(("channel:\(numId)", "leave"))
        fallbacks.append(("chat:\(numId)", "leave"))
      }
      for (fbPeer, fbAction) in fallbacks {
        if let _ = try? await requestJson(
          url: url,
          method: "POST",
          body: ["peer": fbPeer, "action": fbAction],
          timeout: 30
        ) {
          return
        }
      }
      throw error
    }
  }

  func telegramAvatarUrl(accountId: String, peer: String, photoId: String, dcId: Int) -> String {
    let items = [
      URLQueryItem(name: "account_id", value: accountId),
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "photo_id", value: photoId),
      URLQueryItem(name: "dc_id", value: String(dcId)),
    ]
    return makeEndpointUrl("/api/telegram/avatar", queryItems: items)?.absoluteString ?? ""
  }

  func telegramVideoUrl(accountId: String, peer: String, messageId: Int) -> String {
    var items = [
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "message_id", value: String(messageId)),
    ]
    if !accountId.isEmpty {
      items.append(URLQueryItem(name: "account_id", value: accountId))
    }
    return makeEndpointUrl("/api/telegram/video", queryItems: items)?.absoluteString ?? ""
  }

  func telegramAcceleratedVideoUrl(accountId: String, peer: String, messageId: Int) -> String {
    let raw = telegramVideoUrl(accountId: accountId, peer: peer, messageId: messageId)
    guard !raw.isEmpty else { return "" }
    return TvLocalHlsProxyServer.shared.prepareTelegramVideoProxyUrl(remoteUrl: raw, headers: authHeaders)
  }

  func telegramThumbnailUrl(accountId: String, peer: String, messageId: Int) -> String {
    var items = [
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "message_id", value: String(messageId)),
    ]
    if !accountId.isEmpty {
      items.append(URLQueryItem(name: "account_id", value: accountId))
    }
    return makeEndpointUrl("/api/telegram/thumbnail", queryItems: items)?.absoluteString ?? ""
  }

  func telegramFileContentUrl(accountId: String, peer: String, messageId: Int) -> String {
    var items = [
      URLQueryItem(name: "peer", value: peer),
      URLQueryItem(name: "message_id", value: String(messageId)),
    ]
    if !accountId.isEmpty {
      items.append(URLQueryItem(name: "account_id", value: accountId))
    }
    return makeEndpointUrl("/api/telegram/file-content", queryItems: items)?.absoluteString ?? ""
  }

  func telegramAcceleratedFileContentUrl(accountId: String, peer: String, messageId: Int) -> String {
    let raw = telegramFileContentUrl(accountId: accountId, peer: peer, messageId: messageId)
    guard !raw.isEmpty else { return "" }
    return TvLocalHlsProxyServer.shared.prepareTelegramVideoProxyUrl(remoteUrl: raw, headers: authHeaders)
  }

  // MARK: - Parsers

  private static func parseTelegramMessage(_ item: [String: Any]) -> TvTelegramMessage? {
    let msgId = intValue(item["id"], fallback: 0)
    guard msgId > 0 else { return nil }
    let text = stringValue(item["text"])
    let date = intValue(item["date"], fallback: 0)
    let sender = stringValue(item["sender"])
    let senderPeer = stringValue(item["sender_peer"], fallback: stringValue(item["from_peer"], fallback: stringValue(item["sender_id"]))).trimmingCharacters(in: .whitespacesAndNewlines)
    let senderAvatar = stringValue(item["sender_avatar"], fallback: stringValue(item["avatar"])).trimmingCharacters(in: .whitespacesAndNewlines)
    let outgoing = (item["outgoing"] as? Bool) == true
    let groupedId = stringValue(item["grouped_id"])
    let replyToId = intValue(item["reply_to_id"], fallback: 0)

    var links: [String] = []
    if let rawLinks = item["links"] as? [Any] {
      for l in rawLinks {
        let s = stringValue(l).trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty && !links.contains(s) { links.append(s) }
      }
    }
    if let rawTextLinks = item["text_links"] as? [[String: Any]] {
      for tl in rawTextLinks {
        let u = stringValue(tl["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty && !links.contains(u) { links.append(u) }
      }
    }

    var parsedAtt: TvTelegramAttachment? = nil
    if let attDict = item["attachment"] as? [String: Any] {
      let att = TvTelegramAttachment(
        kind: stringValue(attDict["kind"], fallback: "file"),
        name: stringValue(attDict["name"]),
        fileName: stringValue(attDict["file_name"]),
        title: stringValue(attDict["title"]),
        performer: stringValue(attDict["performer"]),
        voice: (attDict["voice"] as? Bool) == true,
        size: Int64(intValue(attDict["size"], fallback: 0)),
        mimeType: stringValue(attDict["mime_type"]),
        duration: intValue(attDict["duration"], fallback: 0),
        width: intValue(attDict["width"], fallback: 0),
        height: intValue(attDict["height"], fallback: 0),
        url: stringValue(attDict["url"]),
        thumbnail: stringValue(attDict["thumbnail"]),
        hasThumbnail: (attDict["has_thumbnail"] as? Bool) == true
      )
      if !att.url.isEmpty || att.hasThumbnail || !att.fileName.isEmpty || !att.name.isEmpty || att.size > 0 {
        parsedAtt = att
      }
    }

    var buttonRows: [[TvTelegramMessageButton]] = []
    if let rawBtns = item["buttons"] as? [[[String: Any]]] {
      for (rIdx, row) in rawBtns.enumerated() {
        var parsedRow: [TvTelegramMessageButton] = []
        for (cIdx, cell) in row.enumerated() {
          let label = stringValue(cell["text"], fallback: stringValue(cell["label"]))
          guard !label.isEmpty else { continue }
          let u = stringValue(cell["url"])
          let kind = stringValue(cell["kind"], fallback: u.isEmpty ? "callback" : "url").lowercased()
          let token = stringValue(cell["token"], fallback: stringValue(cell["data"]))
          parsedRow.append(
            TvTelegramMessageButton(row: rIdx, column: cIdx, text: label, kind: kind, url: u, token: token)
          )
        }
        if !parsedRow.isEmpty { buttonRows.append(parsedRow) }
      }
    }

    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && parsedAtt == nil
        && buttonRows.isEmpty
        && links.isEmpty {
      return nil
    }

    return TvTelegramMessage(
      id: msgId,
      date: date,
      sender: sender,
      senderPeer: senderPeer,
      senderAvatar: senderAvatar,
      text: text,
      outgoing: outgoing,
      groupedId: groupedId,
      replyToId: replyToId,
      links: links,
      buttons: buttonRows,
      attachment: parsedAtt
    )
  }

  private static func parseVodListDict(
    _ dict: [String: Any],
    overrideClasses: [[String: Any]]?,
    source: TvVodSource,
    page: Int
  ) -> TvVodListResponse {
    let rawClasses = (overrideClasses != nil && !overrideClasses!.isEmpty)
      ? overrideClasses!
      : ((dict["class"] as? [[String: Any]]) ?? (dict["categories"] as? [[String: Any]]) ?? [])

    var categories: [TvVodCategory] = []
    var seenCatIds = Set<String>()
    for item in rawClasses {
      let tid = stringValue(item["type_id"], fallback: stringValue(item["id"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let tname = stringValue(item["type_name"], fallback: stringValue(item["name"])).trimmingCharacters(in: .whitespacesAndNewlines)
      if !tid.isEmpty && tid.lowercased() != "null" && !tname.isEmpty && !seenCatIds.contains(tid) {
        seenCatIds.insert(tid)
        categories.append(TvVodCategory(typeId: tid, typeName: tname))
      }
    }

    let rawList = (dict["list"] as? [[String: Any]]) ?? []
    var items: [TvVodItem] = []
    for rawItem in rawList {
      if let parsed = parseVodItem(rawItem, source: source) {
        items.append(parsed)
      }
      if rawClasses.isEmpty {
        let tid = stringValue(rawItem["type_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tname = stringValue(rawItem["type_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tid.isEmpty && tid.lowercased() != "null" && !tname.isEmpty && !seenCatIds.contains(tid) {
          seenCatIds.insert(tid)
          categories.append(TvVodCategory(typeId: tid, typeName: tname))
        }
      }
    }

    let total = intValue(dict["total"], fallback: items.count)
    var pageCount = intValue(dict["pagecount"], fallback: intValue(dict["page_count"], fallback: 0))
    if pageCount <= 1 {
      if total > items.count && !items.isEmpty {
        let limit = max(1, intValue(dict["limit"], fallback: items.count))
        pageCount = max(page, (total + limit - 1) / limit)
      } else if dict["pagecount"] == nil && items.count >= 15 {
        pageCount = page + 1
      } else if pageCount <= 0 {
        pageCount = 1
      }
    }

    return TvVodListResponse(categories: categories, items: items, pageCount: pageCount, resolvedTypeId: nil)
  }

  private static func parseVodItem(_ item: [String: Any], source: TvVodSource) -> TvVodItem? {
    var vodId = stringValue(item["vod_id"], fallback: stringValue(item["id"])).trimmingCharacters(in: .whitespacesAndNewlines)
    if vodId.lowercased() == "null" { vodId = "" }
    let vodName = stringValue(item["vod_name"], fallback: stringValue(item["name"], fallback: "未命名影片")).trimmingCharacters(in: .whitespacesAndNewlines)
    if vodId.isEmpty && !vodName.isEmpty && vodName != "未命名影片" {
      vodId = "msearch:\(vodName)"
    }
    guard !vodId.isEmpty else { return nil }
    return TvVodItem(
      vodId: vodId,
      vodName: vodName,
      vodPic: stringValue(item["vod_pic"], fallback: stringValue(item["pic"])).trimmingCharacters(in: .whitespacesAndNewlines),
      vodRemarks: stringValue(item["vod_remarks"], fallback: stringValue(item["remarks"])).trimmingCharacters(in: .whitespacesAndNewlines),
      vodYear: stringValue(item["vod_year"], fallback: stringValue(item["year"])).trimmingCharacters(in: .whitespacesAndNewlines),
      typeName: stringValue(item["type_name"]).trimmingCharacters(in: .whitespacesAndNewlines),
      source: source
    )
  }

  private static func parseVodDetail(_ item: [String: Any]) -> TvVodDetail {
    let vodId = stringValue(item["vod_id"], fallback: stringValue(item["id"])).trimmingCharacters(in: .whitespacesAndNewlines)
    let playFrom = stringValue(item["vod_play_from"], fallback: stringValue(item["play_from"]))
    let playUrl = stringValue(
      item["vod_play_url"],
      fallback: stringValue(item["vod_url"], fallback: stringValue(item["play_url"]))
    )
    return TvVodDetail(
      vodId: vodId,
      vodName: stringValue(item["vod_name"], fallback: stringValue(item["name"], fallback: "未命名影片")),
      vodPic: stringValue(item["vod_pic"], fallback: stringValue(item["pic"])),
      vodRemarks: stringValue(item["vod_remarks"]),
      vodYear: stringValue(item["vod_year"]),
      vodArea: stringValue(item["vod_area"]),
      vodActor: stringValue(item["vod_actor"]),
      vodDirector: stringValue(item["vod_director"]),
      vodContent: stringValue(item["vod_content"], fallback: stringValue(item["vod_blurb"]))
        .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        .replacingOccurrences(of: "&nbsp;", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines),
      typeName: stringValue(item["type_name"], fallback: stringValue(item["vod_type"])),
      playGroups: TvVodDetail.parsePlayGroups(playFrom: playFrom, playUrl: playUrl, fallbackVodId: vodId)
    )
  }

  private static func parseLibraryItem(_ item: [String: Any]) -> TvLibraryItem {
    TvLibraryItem(
      source: stringValue(item["source"]),
      sourceName: stringValue(item["source_name"]),
      vodId: stringValue(item["vod_id"]),
      title: stringValue(item["title"]),
      poster: stringValue(item["poster"], fallback: stringValue(item["pic"])),
      remark: stringValue(item["remark"]),
      episode: stringValue(item["episode"]),
      line: stringValue(item["line"]),
      position: doubleValue(item["position"], fallback: 0),
      duration: doubleValue(item["duration"], fallback: 0),
      updated: Int64(intValue(item["updated"], fallback: intValue(item["updated_at"], fallback: 0)))
    )
  }

  nonisolated static func stringValue(_ any: Any?, fallback: String = "") -> String {
    guard let any = any, !(any is NSNull) else { return fallback }
    if let s = any as? String {
      return (s == "<null>" || s == "null") ? fallback : s
    }
    if let n = any as? NSNumber { return n.stringValue }
    let desc = String(describing: any)
    return (desc == "<null>" || desc == "null") ? fallback : desc
  }

  nonisolated static func intValue(_ any: Any?, fallback: Int = 0) -> Int {
    guard let any = any, !(any is NSNull) else { return fallback }
    if let i = any as? Int { return i }
    if let n = any as? NSNumber { return n.intValue }
    if let s = any as? String, let i = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
      return i
    }
    return fallback
  }

  nonisolated static func doubleValue(_ any: Any?, fallback: Double = 0) -> Double {
    guard let any = any, !(any is NSNull) else { return fallback }
    if let d = any as? Double { return d }
    if let n = any as? NSNumber { return n.doubleValue }
    if let s = any as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
      return d
    }
    return fallback
  }
}

// MARK: - 8. Official 115 Cloud Drive Local Direct Client (m115 RSA+XOR Crypto + QR Login + Direct Domestic CDN Stream Resolver)

enum TvM115Crypto {
  private static let xorKeySeed: [UInt8] = [
    0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
    0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
    0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
    0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
    0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
    0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
    0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
    0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
    0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
    0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
    0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
    0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
    0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
    0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
    0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
    0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
    0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
    0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
  ]

  private static let xorClientKey: [UInt8] = [
    0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18,
    0x4c, 0x01, 0x3f, 0x46
  ]

  // 1024-bit RSA modulus from elevengo/internal/crypto/m115/rsa.go (big-endian 128 bytes)
  private static let rsaModulusBytes: [UInt8] = [
    0x86, 0x86, 0x98, 0x0c, 0x0f, 0x5a, 0x24, 0xc4, 0xb9, 0xd4, 0x30, 0x20, 0xcd, 0x2c, 0x22, 0x70,
    0x3f, 0xf3, 0xf4, 0x50, 0x75, 0x65, 0x29, 0x05, 0x8b, 0x1c, 0xf8, 0x8f, 0x09, 0xb8, 0x60, 0x21,
    0x36, 0x47, 0x71, 0x98, 0xa6, 0xe2, 0x68, 0x31, 0x49, 0x65, 0x9b, 0xd1, 0x22, 0xc3, 0x35, 0x92,
    0xfd, 0xb5, 0xad, 0x47, 0x94, 0x4a, 0xd1, 0xea, 0x4d, 0x36, 0xc6, 0xb1, 0x72, 0xaa, 0xd6, 0x33,
    0x8c, 0x3b, 0xb6, 0xac, 0x62, 0x27, 0x50, 0x2d, 0x01, 0x09, 0x93, 0xac, 0x96, 0x7d, 0x1a, 0xef,
    0x00, 0xf0, 0xc8, 0xe0, 0x38, 0xde, 0x2e, 0x4d, 0x3b, 0xc2, 0xec, 0x36, 0x8a, 0xf2, 0xe9, 0xf1,
    0x0a, 0x6f, 0x1e, 0xda, 0x4f, 0x72, 0x62, 0xf1, 0x36, 0x42, 0x0c, 0x07, 0xc3, 0x31, 0xb8, 0x71,
    0xbf, 0x13, 0x9f, 0x74, 0xf3, 0x01, 0x0e, 0x3c, 0x4f, 0xe5, 0x7d, 0xf3, 0xaf, 0xb7, 0x16, 0x83
  ]

  static func generateKey() -> [UInt8] {
    (0..<16).map { _ in UInt8.random(in: 0...255) }
  }

  static func encode(input: Data, key: [UInt8]) -> String {
    var payload = Array(input)
    xorTransform(&payload, key: xorDeriveKey(seed: key, size: 4))
    payload.reverse()
    xorTransform(&payload, key: xorClientKey)
    var buf = Array(key.prefix(16))
    buf.append(contentsOf: payload)
    let encrypted = rsaEncrypt(buf)
    return Data(encrypted).base64EncodedString()
  }

  static func decode(input: String, key: [UInt8]) -> Data? {
    guard let rawData = Data(base64Encoded: input, options: .ignoreUnknownCharacters) else {
      return nil
    }
    let decrypted = rsaDecrypt(Array(rawData))
    guard decrypted.count > 16 else { return nil }
    let head16 = Array(decrypted[0..<16])
    var output = Array(decrypted[16...])
    xorTransform(&output, key: xorDeriveKey(seed: head16, size: 12))
    output.reverse()
    xorTransform(&output, key: xorDeriveKey(seed: key, size: 4))
    return Data(output)
  }

  private static func xorDeriveKey(seed: [UInt8], size: Int) -> [UInt8] {
    var key = [UInt8](repeating: 0, count: size)
    for i in 0..<size {
      let a = (UInt16(seed[i]) + UInt16(xorKeySeed[size * i])) & 0xff
      key[i] = UInt8(a) ^ xorKeySeed[size * (size - i - 1)]
    }
    return key
  }

  private static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
    let dataSize = data.count
    let keySize = key.count
    guard keySize > 0 else { return }
    let mod = dataSize % 4
    if mod > 0 {
      for i in 0..<mod {
        data[i] ^= key[i % keySize]
      }
    }
    for i in mod..<dataSize {
      data[i] ^= key[(i - mod) % keySize]
    }
  }

  private static func rsaEncrypt(_ input: [UInt8]) -> [UInt8] {
    let keyLength = 128
    var out: [UInt8] = []
    var cursor = 0
    while cursor < input.count {
      let remain = input.count - cursor
      let sliceSize = min(keyLength - 11, remain)
      let slice = Array(input[cursor..<(cursor + sliceSize)])
      cursor += sliceSize

      let padSize = keyLength - slice.count - 3
      var block = [UInt8](repeating: 0, count: keyLength)
      block[0] = 0
      block[1] = 2
      for i in 0..<padSize {
        block[2 + i] = UInt8.random(in: 1...255)
      }
      block[padSize + 2] = 0
      for i in 0..<slice.count {
        block[padSize + 3 + i] = slice[i]
      }
      out.append(contentsOf: rsaModExp65537(block))
    }
    return out
  }

  private static func rsaDecrypt(_ input: [UInt8]) -> [UInt8] {
    let keyLength = 128
    var out: [UInt8] = []
    var cursor = 0
    while cursor < input.count {
      let sliceSize = min(keyLength, input.count - cursor)
      var slice = Array(input[cursor..<(cursor + sliceSize)])
      cursor += sliceSize
      if slice.count < keyLength {
        slice = [UInt8](repeating: 0, count: keyLength - slice.count) + slice
      }
      let ret = rsaModExp65537(slice)
      // Strip leading zeros and PKCS#1 padding up to the first 0x00 separator after non-zero bytes
      var seenNonZero = false
      var startIdx: Int? = nil
      for (idx, b) in ret.enumerated() {
        if b != 0 {
          seenNonZero = true
        } else if seenNonZero {
          startIdx = idx + 1
          break
        }
      }
      if let s = startIdx, s < ret.count {
        out.append(contentsOf: ret[s...])
      }
    }
    return out
  }

  /// Computes `block ^ 65537 mod rsaModulusBytes` using 128-byte (1024-bit) big-endian arithmetic
  private static func rsaModExp65537(_ block: [UInt8]) -> [UInt8] {
    let mod = bytesToLimbs(rsaModulusBytes)
    let base = bytesToLimbs(block)
    var acc = base
    // 65537 = 2^16 + 1 -> 16 modular squarings + 1 modular multiplication
    for _ in 0..<16 {
      acc = mulMod1024(acc, acc, mod)
    }
    acc = mulMod1024(acc, base, mod)
    return limbsToBytes(acc)
  }

  // Little-endian 32 x UInt32 limbs (limb 0 = least significant 32 bits)
  private static func bytesToLimbs(_ bytes: [UInt8]) -> [UInt32] {
    var padded = bytes
    if padded.count < 128 {
      padded = [UInt8](repeating: 0, count: 128 - padded.count) + padded
    } else if padded.count > 128 {
      padded = Array(padded.suffix(128))
    }
    var limbs = [UInt32](repeating: 0, count: 32)
    for i in 0..<32 {
      let baseIdx = 124 - i * 4
      let w = (UInt32(padded[baseIdx]) << 24)
        | (UInt32(padded[baseIdx + 1]) << 16)
        | (UInt32(padded[baseIdx + 2]) << 8)
        | UInt32(padded[baseIdx + 3])
      limbs[i] = w
    }
    return limbs
  }

  private static func limbsToBytes(_ limbs: [UInt32]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 128)
    for i in 0..<32 {
      let baseIdx = 124 - i * 4
      let w = limbs[i]
      out[baseIdx] = UInt8((w >> 24) & 0xff)
      out[baseIdx + 1] = UInt8((w >> 16) & 0xff)
      out[baseIdx + 2] = UInt8((w >> 8) & 0xff)
      out[baseIdx + 3] = UInt8(w & 0xff)
    }
    return out
  }

  private static func mulMod1024(_ a: [UInt32], _ b: [UInt32], _ mod: [UInt32]) -> [UInt32] {
    var prod = [UInt32](repeating: 0, count: 64)
    for i in 0..<32 {
      var carry: UInt64 = 0
      let ai = UInt64(a[i])
      for j in 0..<32 {
        let sum = UInt64(prod[i + j]) + ai * UInt64(b[j]) + carry
        prod[i + j] = UInt32(truncatingIfNeeded: sum)
        carry = sum >> 32
      }
      prod[i + 32] = UInt32(truncatingIfNeeded: carry)
    }

    // Bitwise shift-and-subtract reduction of 2048-bit `prod` modulo 1024-bit `mod`
    var rem = [UInt32](repeating: 0, count: 33)
    for bitIdx in stride(from: 2047, through: 0, by: -1) {
      let wordIdx = bitIdx >> 5
      let bitOffset = bitIdx & 31
      let inBit = (prod[wordIdx] >> bitOffset) & 1

      var carry = inBit
      for k in 0..<33 {
        let nextCarry = rem[k] >> 31
        rem[k] = (rem[k] << 1) | carry
        carry = nextCarry
      }

      // Compare rem >= mod
      var ge = rem[32] > 0
      if !ge {
        for k in stride(from: 31, through: 0, by: -1) {
          if rem[k] != mod[k] {
            ge = rem[k] > mod[k]
            break
          }
          if k == 0 {
            ge = true
          }
        }
      }

      if ge {
        var borrow: Int64 = 0
        for k in 0..<32 {
          let diff = Int64(rem[k]) - Int64(mod[k]) - borrow
          if diff < 0 {
            rem[k] = UInt32(truncatingIfNeeded: diff + (1 << 32))
            borrow = 1
          } else {
            rem[k] = UInt32(truncatingIfNeeded: diff)
            borrow = 0
          }
        }
        rem[32] = UInt32( max(0, Int64(rem[32]) - borrow) )
      }
    }
    return Array(rem[0..<32])
  }
}

final class TvM115AuthCookieStore: @unchecked Sendable {
  static let shared = TvM115AuthCookieStore()
  static let browserUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36 115Browser/27.0.5.7"

  private let lock = NSLock()
  private var cdnAuthCookiesByUrl: [String: String] = [:]
  private var latestCdnAuthCookie: String = ""
  private var pickcodeUrlCache: [String: (url: String, ts: TimeInterval)] = [:]

  func cachedUrl(forPickcode pc: String) -> String? {
    let now = Date().timeIntervalSince1970
    lock.lock()
    defer { lock.unlock() }
    if let hit = pickcodeUrlCache[pc], now - hit.ts < 12.0 {
      return hit.url
    }
    return nil
  }

  func recordResolved(pickcode: String, url: String, authPair: String) {
    lock.lock()
    defer { lock.unlock() }
    if !authPair.isEmpty {
      if cdnAuthCookiesByUrl.count > 128 {
        cdnAuthCookiesByUrl.removeAll(keepingCapacity: true)
      }
      cdnAuthCookiesByUrl[url] = authPair
      latestCdnAuthCookie = authPair
    }
    pickcodeUrlCache[pickcode] = (url, Date().timeIntervalSince1970)
  }

  func cookieHeader(forUrl urlStr: String = "", baseCookie: String? = nil) -> String {
    let base = (baseCookie ?? UserDefaults.standard.string(forKey: "tv_local_115_cookie") ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    lock.lock()
    let extra = cdnAuthCookiesByUrl[urlStr] ?? latestCdnAuthCookie
    lock.unlock()
    guard !extra.isEmpty else { return base }
    if base.contains(extra) { return base }
    return base.isEmpty ? extra : "\(base); \(extra)"
  }
}

@MainActor
final class TvLocal115DirectClient {
  static let shared = TvLocal115DirectClient()

  nonisolated static let browserUserAgent = TvM115AuthCookieStore.browserUserAgent

  private let session: URLSession
  private let defaultsKeyCookie = "tv_local_115_cookie"
  private let defaultsKeyUserName = "tv_local_115_user_name"
  private let defaultsKeyTargetFolderName = "tv_local_115_folder_name"
  private let defaultsKeyTargetFolderCid = "tv_local_115_folder_cid"
  nonisolated static let defaultTargetFolderName = "流光115加速"

  var targetFolderName: String {
    get {
      let raw = (UserDefaults.standard.string(forKey: defaultsKeyTargetFolderName) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return raw.isEmpty ? Self.defaultTargetFolderName : raw
    }
    set {
      let clean = newValue
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "\\", with: "_")
        .replacingOccurrences(of: ":", with: "_")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let nextName = clean.isEmpty ? Self.defaultTargetFolderName : clean
      if nextName != targetFolderName {
        UserDefaults.standard.set(nextName, forKey: defaultsKeyTargetFolderName)
        UserDefaults.standard.removeObject(forKey: defaultsKeyTargetFolderCid)
      }
    }
  }

  var targetFolderCid: String {
    get {
      (UserDefaults.standard.string(forKey: defaultsKeyTargetFolderCid) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    set {
      UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: defaultsKeyTargetFolderCid)
    }
  }

  /// Finds or creates the designated 115 upload folder (default `/流光115加速`) in 115 root (`cid=0`),
  /// caches its `cid`, and syncs `"eleven_dir_id": cid` to the backend server's `/api/settings`.
  func ensureAccelerationFolderCid(syncToServerApi: TvApiClient? = nil, forceVerify: Bool = false) async -> String {
    guard hasLocalCookie else { return "0" }
    let folderName = targetFolderName
    let cachedCid = targetFolderCid
    if !forceVerify && !cachedCid.isEmpty && cachedCid != "0" {
      if let api = syncToServerApi {
        Task {
          await self.syncFolderCidToServer(api: api, targetCid: cachedCid)
        }
      }
      return cachedCid
    }

    var resolvedCid = ""
    if let listUrl = URL(string: "https://webapi.115.com/files?aid=1&cid=0&o=user_ptime&asc=0&offset=0&limit=115&show_dir=1&format=json"),
       let entries = await fetchFileEntries(from: listUrl) {
      for item in entries {
        let fid = TvApiClient.stringValue(item["fid"], fallback: TvApiClient.stringValue(item["file_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
        let cid = TvApiClient.stringValue(item["cid"], fallback: TvApiClient.stringValue(item["category_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = TvApiClient.stringValue(item["n"], fallback: TvApiClient.stringValue(item["file_name"])).trimmingCharacters(in: .whitespacesAndNewlines)
        let isDir = (fid.isEmpty || fid == "0") && !cid.isEmpty && cid != "0"
        if isDir && name.lowercased() == folderName.lowercased() {
          resolvedCid = cid
          break
        }
      }
    }

    if resolvedCid.isEmpty, let addUrl = URL(string: "https://webapi.115.com/files/add") {
      var req = URLRequest(url: addUrl)
      req.httpMethod = "POST"
      req.timeoutInterval = 12
      for (k, v) in requestHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
      req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      let encName = folderName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? folderName
      req.httpBody = "pid=0&cname=\(encName)".data(using: .utf8)
      if let (data, _) = try? await session.data(for: req),
         let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        let directCid = TvApiClient.stringValue(root["cid"], fallback: TvApiClient.stringValue(root["file_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
        if !directCid.isEmpty && directCid != "0" {
          resolvedCid = directCid
        } else if let dataObj = root["data"] as? [String: Any] {
          let nestedCid = TvApiClient.stringValue(dataObj["cid"], fallback: TvApiClient.stringValue(dataObj["category_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
          if !nestedCid.isEmpty && nestedCid != "0" {
            resolvedCid = nestedCid
          }
        }
      }
    }

    if !resolvedCid.isEmpty && resolvedCid != "0" {
      targetFolderCid = resolvedCid
      if let api = syncToServerApi {
        await syncFolderCidToServer(api: api, targetCid: resolvedCid)
      }
      return resolvedCid
    }
    return !cachedCid.isEmpty ? cachedCid : "0"
  }

  private func syncFolderCidToServer(api: TvApiClient, targetCid: String) async {
    guard !targetCid.isEmpty && targetCid != "0" else { return }
    var settings = await api.fetchServerSettings()
    guard !settings.isEmpty else { return }
    let cur = TvApiClient.stringValue(settings["eleven_dir_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
    if cur != targetCid {
      settings["eleven_dir_id"] = targetCid
      try? await api.saveServerSettings(settings)
    }
  }

  func move115FileToFolder(fid: String, targetCid: String) async {
    guard hasLocalCookie,
          !fid.isEmpty, fid != "0",
          !targetCid.isEmpty, targetCid != "0",
          let moveUrl = URL(string: "https://webapi.115.com/files/move") else { return }
    var req = URLRequest(url: moveUrl)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = "pid=\(targetCid)&fid[0]=\(fid)&nodup=1".data(using: .utf8)
    _ = try? await session.data(for: req)
  }

  func cookieHeader(forUrl urlStr: String = "") -> String {
    TvM115AuthCookieStore.shared.cookieHeader(forUrl: urlStr, baseCookie: savedCookie)
  }

  func streamHeaders(forUrl urlStr: String = "") -> [String: String] {
    var h: [String: String] = [
      "User-Agent": Self.browserUserAgent,
      "Referer": "https://115.com/"
    ]
    let ck = cookieHeader(forUrl: urlStr)
    if !ck.isEmpty {
      h["Cookie"] = ck
    }
    return h
  }

  private init() {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 18
    cfg.timeoutIntervalForResource = 35
    cfg.httpShouldSetCookies = false
    self.session = URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
  }

  var savedCookie: String {
    get {
      (UserDefaults.standard.string(forKey: defaultsKeyCookie) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    set {
      UserDefaults.standard.set(Self.normalizeCookieString(newValue), forKey: defaultsKeyCookie)
    }
  }

  var savedUserName: String {
    get {
      UserDefaults.standard.string(forKey: defaultsKeyUserName) ?? ""
    }
    set {
      UserDefaults.standard.set(newValue, forKey: defaultsKeyUserName)
    }
  }

  var hasLocalCookie: Bool {
    let c = savedCookie
    return c.contains("UID=") && c.contains("CID=") && c.contains("SEID=")
  }

  var requestHeaders: [String: String] {
    var h: [String: String] = [
      "User-Agent": Self.browserUserAgent,
      "Accept": "application/json, text/plain, */*",
      "Referer": "https://115.com/",
      "Origin": "https://115.com"
    ]
    let ck = savedCookie
    if !ck.isEmpty {
      h["Cookie"] = ck
    }
    return h
  }

  static func normalizeCookieString(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    var kvMap: [String: String] = [:]
    var extraPairs: [String] = []
    let coreKeys: Set<String> = ["UID", "CID", "SEID", "KID"]
    for part in trimmed.components(separatedBy: ";") {
      let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
      let kv = p.components(separatedBy: "=")
      if kv.count >= 2 {
        let origK = kv[0].trimmingCharacters(in: .whitespaces)
        let upperK = origK.uppercased()
        let v = kv.dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces)
        if !upperK.isEmpty && !v.isEmpty {
          if coreKeys.contains(upperK) {
            kvMap[upperK] = v
          } else {
            extraPairs.append("\(origK)=\(v)")
          }
        }
      }
    }
    var ordered: [String] = []
    for k in ["UID", "CID", "SEID", "KID"] {
      if let v = kvMap[k], !v.isEmpty {
        ordered.append("\(k)=\(v)")
      }
    }
    ordered.append(contentsOf: extraPairs)
    return ordered.isEmpty ? trimmed : ordered.joined(separator: "; ")
  }

  /// Verifies whether the local 115 Cookie is valid by calling `https://my.115.com/?ct=ajax&ac=nav` directly from Apple TV
  func verifyStatus() async -> (loggedIn: Bool, userName: String) {
    guard hasLocalCookie,
          let u = URL(string: "https://my.115.com/?ct=ajax&ac=nav") else {
      return (false, "")
    }
    var req = URLRequest(url: u)
    req.timeoutInterval = 10
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    guard let (data, _) = try? await session.data(for: req),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return (true, savedUserName.isEmpty ? "115 会员" : savedUserName)
    }
    let state = (dict["state"] as? Bool) == true || TvApiClient.intValue(dict["state"]) == 1
    if state, let info = dict["data"] as? [String: Any] {
      let name = TvApiClient.stringValue(info["user_name"], fallback: TvApiClient.stringValue(info["user_id"], fallback: "115 用户"))
      savedUserName = name
      return (true, name)
    }
    return (false, "")
  }

  /// Starts an official 115 QR Code login session directly from Apple TV (`https://qrcodeapi.115.com/api/1.0/web/1.0/token`)
  func startQrCodeSession() async throws -> (uid: String, time: Int64, sign: String, qrContent: String, imageUrl: String) {
    guard let u = URL(string: "https://qrcodeapi.115.com/api/1.0/web/1.0/token") else {
      throw NSError(domain: "TvLocal115", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的二维码请求地址"])
    }
    var req = URLRequest(url: u)
    req.timeoutInterval = 12
    req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
    let (data, _) = try await session.data(for: req)
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let dataDict = root["data"] as? [String: Any] else {
      throw NSError(domain: "TvLocal115", code: -2, userInfo: [NSLocalizedDescriptionKey: "解析 115 二维码数据失败"])
    }
    let uid = TvApiClient.stringValue(dataDict["uid"])
    let time = Int64(TvApiClient.intValue(dataDict["time"]))
    let sign = TvApiClient.stringValue(dataDict["sign"])
    let qrContent = TvApiClient.stringValue(dataDict["qrcode"], fallback: "https://115.com/scan/dg-\(uid)")
    let imageUrl = "https://qrcodeapi.115.com/api/1.0/web/1.0/qrcode?qrfrom=1&client=0&uid=\(uid)"
    guard !uid.isEmpty, !sign.isEmpty else {
      throw NSError(domain: "TvLocal115", code: -3, userInfo: [NSLocalizedDescriptionKey: "获取 115 二维码 UID 失败"])
    }
    return (uid, time, sign, qrContent, imageUrl)
  }

  /// Polls 115 QR code status (`https://qrcodeapi.115.com/get/status/`) and exchanges for Cookie when status == 2
  func pollQrCodeStatus(uid: String, time: Int64, sign: String) async -> (status: Int, message: String, cookie: String?, userName: String?) {
    var comp = URLComponents(string: "https://qrcodeapi.115.com/get/status/")
    comp?.queryItems = [
      URLQueryItem(name: "uid", value: uid),
      URLQueryItem(name: "time", value: String(time)),
      URLQueryItem(name: "sign", value: sign),
      URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970)))
    ]
    guard let u = comp?.url else {
      return (-1, "二维码轮询地址无效", nil, nil)
    }
    var req = URLRequest(url: u)
    req.timeoutInterval = 30
    req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
    guard let (data, _) = try? await session.data(for: req),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return (0, "等待手机 115 网盘 App 扫码...", nil, nil)
    }
    let state = TvApiClient.intValue(root["state"], fallback: 1)
    if state == 0 {
      return (-2, "二维码已过期，请刷新二维码", nil, nil)
    }
    let dataDict = (root["data"] as? [String: Any]) ?? [:]
    let status = TvApiClient.intValue(dataDict["status"], fallback: 0)
    switch status {
    case 0:
      return (0, "请使用手机 115 网盘 App 扫描二维码", nil, nil)
    case 1:
      return (1, "✓ 已扫码，请在手机 115 App 上点击「确认登录」", nil, nil)
    case 2:
      if let loginRes = await exchangeQrCodeForCookie(uid: uid) {
        self.savedCookie = loginRes.cookie
        self.savedUserName = loginRes.userName
        return (2, "✓ 115 网盘扫码登录成功！", loginRes.cookie, loginRes.userName)
      }
      return (-1, "扫码成功但获取 Cookie 失败，请重试", nil, nil)
    case -2:
      return (-2, "已取消扫码或二维码已过期", nil, nil)
    default:
      return (status, TvApiClient.stringValue(dataDict["msg"], fallback: "等待扫码确认..."), nil, nil)
    }
  }

  private func exchangeQrCodeForCookie(uid: String) async -> (cookie: String, userName: String)? {
    // Prefer "tv" / "ios" / "android" / "mac" before "web" so Apple TV session does not conflict with Web browsers or AList "web" cookies
    for app in ["tv", "ios", "android", "mac", "web"] {
      guard let u = URL(string: "https://passportapi.115.com/app/1.0/\(app)/1.0/login/qrcode") else { continue }
      var req = URLRequest(url: u)
      req.httpMethod = "POST"
      req.timeoutInterval = 12
      req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
      req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      let bodyStr = "account=\(uid)&app=\(app)"
      req.httpBody = bodyStr.data(using: .utf8)
      guard let (data, _) = try? await session.data(for: req),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let dataDict = root["data"] as? [String: Any],
            let cookieDict = dataDict["cookie"] as? [String: Any] else {
        continue
      }
      let uidVal = TvApiClient.stringValue(cookieDict["UID"])
      let cidVal = TvApiClient.stringValue(cookieDict["CID"])
      let seidVal = TvApiClient.stringValue(cookieDict["SEID"])
      let kidVal = TvApiClient.stringValue(cookieDict["KID"])
      guard !uidVal.isEmpty && !cidVal.isEmpty && !seidVal.isEmpty else { continue }
      var parts = ["UID=\(uidVal)", "CID=\(cidVal)", "SEID=\(seidVal)"]
      if !kidVal.isEmpty {
        parts.append("KID=\(kidVal)")
      }
      let userName = TvApiClient.stringValue(
        dataDict["user_name"],
        fallback: TvApiClient.stringValue(dataDict["user_id"], fallback: "115 用户")
      )
      return (parts.joined(separator: "; "), userName)
    }
    return nil
  }

  /// Searches 115 Cloud Drive directly from Apple TV for a video file matching `keywords` and resolves its official 115 domestic CDN direct playback URL.
  func findAndResolveDirectPlayUrl(
    keywords: [String],
    allowNewestRecentFallbackAfter: Date? = nil
  ) async -> (proxyStreamUrl: String, directCdnUrl: String, headers: [String: String], fileName: String)? {
    guard hasLocalCookie else { return nil }

    let accelCid = await ensureAccelerationFolderCid()

    let cleanKeywords = keywords
      .map { Self.cleanMatchToken($0) }
      .filter { !$0.isEmpty }

    var candidateFiles: [[String: Any]] = []
    var seenPickcodes = Set<String>()

    func appendFiles(_ list: [[String: Any]], fromTargetFolder: Bool = false) {
      for item in list {
        let pc = TvApiClient.stringValue(item["pc"], fallback: TvApiClient.stringValue(item["pick_code"]))
        let fid = TvApiClient.stringValue(item["fid"], fallback: TvApiClient.stringValue(item["file_id"]))
        guard !pc.isEmpty, !fid.isEmpty, seenPickcodes.insert(pc).inserted else { continue }
        var copy = item
        if fromTargetFolder {
          copy["_from_target_folder"] = true
        }
        candidateFiles.append(copy)
      }
    }

    // 1. Priority 0ms lookup: List the designated 115 acceleration folder (`/流光115加速`) directly
    // (bypasses 115's search indexing delay so newly uploaded files are found immediately)
    if !accelCid.isEmpty && accelCid != "0",
       let targetUrl = URL(string: "https://webapi.115.com/files?aid=1&cid=\(accelCid)&o=user_ptime&asc=0&offset=0&limit=45&show_dir=1&format=json"),
       let targetEntries = await fetchFileEntries(from: targetUrl) {
      appendFiles(targetEntries, fromTargetFolder: true)
    }

    // 2. Also list newest files in root (`cid=0`) and `/流光115加速` or `/115open` directory sorted by `user_ptime` desc
    if let rootUrl = URL(string: "https://webapi.115.com/files?aid=1&cid=0&o=user_ptime&asc=0&offset=0&limit=50&show_dir=1&format=json"),
       let rootEntries = await fetchFileEntries(from: rootUrl) {
      appendFiles(rootEntries)
      let targetLower = targetFolderName.lowercased()
      for entry in rootEntries {
        let fid = TvApiClient.stringValue(entry["fid"])
        let cid = TvApiClient.stringValue(entry["cid"])
        let name = TvApiClient.stringValue(entry["n"]).lowercased()
        if fid.isEmpty && !cid.isEmpty && cid != accelCid &&
            (name == targetLower || name == "115open" || name.contains("115") || name.contains("download")) {
          if let subUrl = URL(string: "https://webapi.115.com/files?aid=1&cid=\(cid)&o=user_ptime&asc=0&offset=0&limit=40&show_dir=1&format=json"),
             let subEntries = await fetchFileEntries(from: subUrl) {
            appendFiles(subEntries, fromTargetFolder: name == targetLower)
          }
        }
      }
    }

    // 3. Search by keyword via `webapi.115.com/files/search`
    for kw in keywords.prefix(3) {
      let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      var comp = URLComponents(string: "https://webapi.115.com/files/search")
      comp?.queryItems = [
        URLQueryItem(name: "aid", value: "1"),
        URLQueryItem(name: "cid", value: "0"),
        URLQueryItem(name: "search_value", value: trimmed),
        URLQueryItem(name: "type", value: "4"),
        URLQueryItem(name: "offset", value: "0"),
        URLQueryItem(name: "limit", value: "25"),
        URLQueryItem(name: "format", value: "json"),
        URLQueryItem(name: "show_dir", value: "1")
      ]
      if let u = comp?.url, let list = await fetchFileEntries(from: u) {
        appendFiles(list)
      }
    }

    guard !candidateFiles.isEmpty else { return nil }

    // 4. Match file by normalized name or newest uploaded timestamp
    var matchedItem: [String: Any]? = nil
    for item in candidateFiles {
      let rawName = TvApiClient.stringValue(item["n"], fallback: TvApiClient.stringValue(item["file_name"]))
      let cleanName = Self.cleanMatchToken(rawName)
      guard !cleanName.isEmpty else { continue }
      if cleanKeywords.contains(where: { kw in
        Self.matchesCleanKeyword(cleanName: cleanName, cleanKw: kw)
      }) {
        matchedItem = item
        break
      }
    }

    // Fallback: if we just waited for an upload after `allowNewestRecentFallbackAfter`, pick the newest video uploaded since then
    if matchedItem == nil, let minDate = allowNewestRecentFallbackAfter {
      let minEpoch = Int64(minDate.timeIntervalSince1970) - 90
      for item in candidateFiles {
        let tp = Int64(TvApiClient.intValue(item["tp"], fallback: TvApiClient.intValue(item["te"], fallback: TvApiClient.intValue(item["tu"], fallback: TvApiClient.intValue(item["t"])))))
        let iv = TvApiClient.intValue(item["iv"], fallback: 0)
        let ico = TvApiClient.stringValue(item["ico"]).lowercased()
        let isVideo = iv == 1 || ["mp4", "f4v", "mkv", "ts", "mov", "flv", "avi", "rmvb", "wmv", "webm"].contains(ico)
        if isVideo && tp >= minEpoch {
          matchedItem = item
          break
        }
      }
      if matchedItem == nil {
        for item in candidateFiles {
          guard (item["_from_target_folder"] as? Bool) == true else { continue }
          let iv = TvApiClient.intValue(item["iv"], fallback: 0)
          let ico = TvApiClient.stringValue(item["ico"]).lowercased()
          let isVideo = iv == 1 || ["mp4", "f4v", "mkv", "ts", "mov", "flv", "avi", "rmvb", "wmv", "webm"].contains(ico)
          if isVideo {
            matchedItem = item
            break
          }
        }
      }
    }

    guard let winner = matchedItem else { return nil }
    let pickcode = TvApiClient.stringValue(winner["pc"], fallback: TvApiClient.stringValue(winner["pick_code"]))
    let fid = TvApiClient.stringValue(winner["fid"], fallback: TvApiClient.stringValue(winner["file_id"]))
    let itemCid = TvApiClient.stringValue(winner["cid"], fallback: TvApiClient.stringValue(winner["parent_id"]))
    let fileName = TvApiClient.stringValue(winner["n"], fallback: TvApiClient.stringValue(winner["file_name"], fallback: "115 视频"))
    let ico = TvApiClient.stringValue(winner["ico"]).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    let nameExt = (fileName as NSString).pathExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    let rawExt = !ico.isEmpty ? ".\(ico)" : (!nameExt.isEmpty ? ".\(nameExt)" : ".mp4")
    let needsHlsTranscode = [".f4v", ".flv", ".mkv", ".avi", ".rmvb", ".wmv", ".ts", ".webm", ".iso"].contains(rawExt)
    guard !pickcode.isEmpty else { return nil }

    // If the file landed in 115 root (`cid == 0`, e.g. via CloudDrive2 FUSE mount),
    // automatically move it into the designated folder (`/流光115加速`)
    if (itemCid.isEmpty || itemCid == "0") && !accelCid.isEmpty && accelCid != "0" && !fid.isEmpty {
      Task {
        await self.move115FileToFolder(fid: fid, targetCid: accelCid)
      }
    }

    var hlsUrl: String? = nil
    if needsHlsTranscode {
      hlsUrl = await resolvePickcodeHlsM3u8Url(pickcode: pickcode)
    }

    var directUrl = await resolvePickcodeStreamUrl(pickcode: pickcode)
    if directUrl == nil && hlsUrl == nil {
      hlsUrl = await resolvePickcodeHlsM3u8Url(pickcode: pickcode)
    }
    if directUrl == nil {
      directUrl = hlsUrl
    }
    guard let validDirectUrl = directUrl, !validDirectUrl.isEmpty else {
      return nil
    }

    let hdrs = streamHeaders(forUrl: validDirectUrl)
    var proxiedHlsUrl: String? = nil
    if let hls = hlsUrl, !hls.isEmpty {
      proxiedHlsUrl = await TvLocalHlsProxyServer.shared.prepareProxyPlaylistUrl(
        gatewayUrl: hls,
        resolvedUrl: hls,
        headers: hdrs
      )
    }

    let proxyUrl: String
    let primaryDirectUrl: String
    if needsHlsTranscode, let phls = proxiedHlsUrl, !phls.isEmpty {
      // Non-MP4 containers (.f4v / .flv / .mkv / .avi / .ts): tvOS AVPlayer MUST play the local-proxied 115 HLS .m3u8 transcode stream!
      proxyUrl = phls
      primaryDirectUrl = phls
    } else if validDirectUrl.lowercased().contains(".m3u8") {
      let phls = await TvLocalHlsProxyServer.shared.prepareProxyPlaylistUrl(
        gatewayUrl: validDirectUrl,
        resolvedUrl: validDirectUrl,
        headers: hdrs
      ) ?? validDirectUrl
      proxyUrl = phls
      primaryDirectUrl = phls
    } else {
      proxyUrl = TvLocalHlsProxyServer.shared.prepareTelegramVideoProxyUrl(
        remoteUrl: validDirectUrl,
        headers: hdrs,
        extHint: rawExt,
        forceDirectConnection: true
      )
      primaryDirectUrl = proxyUrl
    }
    return (proxyStreamUrl: proxyUrl, directCdnUrl: primaryDirectUrl, headers: hdrs, fileName: fileName)
  }

  private func fetchFileEntries(from url: URL) async -> [[String: Any]]? {
    var req = URLRequest(url: url)
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    guard let (data, _) = try? await session.data(for: req),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let arr = root["data"] as? [[String: Any]] else {
      return nil
    }
    return arr
  }

  /// Resolves a 115 `pickcode` to an official 115 domestic CDN direct URL using:
  /// 1) `proapi.115.com/app/chrome/downurl` (m115 encrypted original MP4 direct CDN link)
  /// 2) `webapi.115.com/files/download?pickcode=...`
  /// 3) `webapi.115.com/files/video?pickcode=...`
  func resolvePickcodeStreamUrl(pickcode: String, forceRefresh: Bool = false) async -> String? {
    let cleanPc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanPc.isEmpty else { return nil }
    if !forceRefresh, let hit = TvM115AuthCookieStore.shared.cachedUrl(forPickcode: cleanPc) {
      return hit
    }

    // 1. Primary: `proapi.115.com/app/chrome/downurl` (Original MP4/WAV/FLAC lossless CDN direct link + `auth_cookie`)
    let nowSec = Int(Date().timeIntervalSince1970)
    if let downEndpoint = URL(string: "https://proapi.115.com/app/chrome/downurl?t=\(nowSec)"),
       let paramData = try? JSONSerialization.data(withJSONObject: ["pickcode": cleanPc]) {
      let key = TvM115Crypto.generateKey()
      let encodedData = TvM115Crypto.encode(input: paramData, key: key)
      var allowed = CharacterSet.alphanumerics
      allowed.insert(charactersIn: "-._~")
      let formEncoded = encodedData.addingPercentEncoding(withAllowedCharacters: allowed) ?? encodedData
      var req = URLRequest(url: downEndpoint)
      req.httpMethod = "POST"
      req.timeoutInterval = 12
      for (k, v) in requestHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
      req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      req.httpBody = "data=\(formEncoded)".data(using: .utf8)

      if let (respData, resp) = try? await session.data(for: req),
         let root = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
         let encryptedPayload = root["data"] as? String,
         let decryptedData = TvM115Crypto.decode(input: encryptedPayload, key: key),
         let resultDict = try? JSONSerialization.jsonObject(with: decryptedData) as? [String: Any] {
        var setCookiePair = ""
        if let http = resp as? HTTPURLResponse,
           let sc = http.value(forHTTPHeaderField: "Set-Cookie") ?? http.value(forHTTPHeaderField: "set-cookie"),
           let first = sc.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines),
           first.contains("=") {
          setCookiePair = first
        }
        for (_, val) in resultDict {
          if let info = val as? [String: Any] {
            if let urlObj = info["url"] as? [String: Any] {
              let cdnUrl = TvApiClient.stringValue(urlObj["url"])
              if cdnUrl.hasPrefix("http") {
                var authPair = setCookiePair
                if let ac = urlObj["auth_cookie"] as? [String: Any] {
                  let acName = TvApiClient.stringValue(ac["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                  let acVal = TvApiClient.stringValue(ac["value"]).trimmingCharacters(in: .whitespacesAndNewlines)
                  if !acName.isEmpty && !acVal.isEmpty {
                    let pair = "\(acName)=\(acVal)"
                    authPair = authPair.isEmpty ? pair : (authPair.contains(pair) ? authPair : "\(authPair); \(pair)")
                  }
                }
                TvM115AuthCookieStore.shared.recordResolved(pickcode: cleanPc, url: cdnUrl, authPair: authPair)
                return cdnUrl
              }
            } else if let cdnUrl = info["url"] as? String, cdnUrl.hasPrefix("http") {
              TvM115AuthCookieStore.shared.recordResolved(pickcode: cleanPc, url: cdnUrl, authPair: setCookiePair)
              return cdnUrl
            }
          }
        }
      }
    }

    // 2. Fallback 1: `webapi.115.com/files/download?pickcode=...`
    if let dlUrl = URL(string: "https://webapi.115.com/files/download?pickcode=\(pickcode)") {
      var req = URLRequest(url: dlUrl)
      req.timeoutInterval = 10
      for (k, v) in requestHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
      if let (data, _) = try? await session.data(for: req),
         let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        let fileUrl = TvApiClient.stringValue(root["file_url"])
        if fileUrl.hasPrefix("http") {
          return fileUrl
        }
        if let dataObj = root["data"] as? [String: Any] {
          let nestedUrl = TvApiClient.stringValue(dataObj["file_url"], fallback: TvApiClient.stringValue(dataObj["url"]))
          if nestedUrl.hasPrefix("http") {
            return nestedUrl
          }
        }
      }
    }

    // 3. Fallback 2: `webapi.115.com/files/video?pickcode=...`
    if let hlsUrl = await resolvePickcodeHlsM3u8Url(pickcode: pickcode) {
      return hlsUrl
    }

    return nil
  }

  private static func extract115MediaUrl(_ value: Any?) -> String? {
    guard let value else { return nil }
    if let str = value as? String {
      let text = str.trimmingCharacters(in: .whitespacesAndNewlines)
      let abs = text.hasPrefix("//") ? "https:\(text)" : text
      if (abs.hasPrefix("http://") || abs.hasPrefix("https://")),
         let u = URL(string: abs),
         !(u.host ?? "").isEmpty {
        return abs
      }
      return nil
    }
    if let arr = value as? [Any] {
      let dicts = arr.compactMap { $0 as? [String: Any] }
      if !dicts.isEmpty {
        let sorted = dicts.sorted {
          TvApiClient.intValue($0["definition"], fallback: 0) > TvApiClient.intValue($1["definition"], fallback: 0)
        }
        for item in sorted {
          if let hit = extract115MediaUrl(item) { return hit }
        }
      }
      for item in arr.reversed() {
        if let hit = extract115MediaUrl(item) { return hit }
      }
      return nil
    }
    if let dict = value as? [String: Any] {
      for key in ["video_urls", "video_url", "m3u8_url", "url", "file_url"] {
        if let hit = extract115MediaUrl(dict[key]) { return hit }
      }
    }
    return nil
  }

  /// Resolves 115's official cloud transcode HLS `.m3u8` stream URL (`webapi.115.com/files/video?pickcode=...`),
  /// essential for playing non-MP4 containers (`.mkv`, `.avi`, `.rmvb`, `.wmv`, `.flv`, `.ts`) on tvOS `AVPlayer`.
  func resolvePickcodeHlsM3u8Url(pickcode: String) async -> String? {
    let cleanPc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanPc.isEmpty,
          let vidUrl = URL(string: "https://webapi.115.com/files/video?pickcode=\(cleanPc)") else {
      return nil
    }
    var req = URLRequest(url: vidUrl)
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let (data, _) = try? await session.data(for: req),
       let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let hit = Self.extract115MediaUrl(root["video_urls"])
          ?? Self.extract115MediaUrl(root["video_url"])
          ?? Self.extract115MediaUrl(root["data"]) {
        return hit
      }
    }
    return nil
  }

  /// Resolves a full-resolution original image URL for a 115 image file via `webapi.115.com/files/image?pickcode=...`,
  /// falling back to `resolvePickcodeStreamUrl` so Apple TV image preview always displays crystal-clear 4K/original images instead of 100x100 icons.
  func resolvePickcodeImageUrl(pickcode: String) async -> String? {
    guard !pickcode.isEmpty else { return nil }
    if let imgEndpoint = URL(string: "https://webapi.115.com/files/image?pickcode=\(pickcode)") {
      var req = URLRequest(url: imgEndpoint)
      req.timeoutInterval = 12
      for (k, v) in requestHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
      if let (data, _) = try? await session.data(for: req),
         let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let dataDict = root["data"] as? [String: Any] {
        for key in ["origin_url", "source_url", "url", "file_url"] {
          let u = TvApiClient.stringValue(dataDict[key])
          if u.hasPrefix("http") {
            return u
          }
        }
      }
    }
    return await resolvePickcodeStreamUrl(pickcode: pickcode)
  }

  func fetch115ImageData(urlStr: String) async -> Data? {
    guard let u = URL(string: urlStr) else { return nil }
    var req = URLRequest(url: u)
    req.timeoutInterval = 18
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let (data, resp) = try? await session.data(for: req),
       let http = resp as? HTTPURLResponse,
       (200..<300).contains(http.statusCode),
       !data.isEmpty {
      return data
    }
    return nil
  }

  private static func cleanMatchToken(_ raw: String) -> String {
    var s = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
    if let regex = try? NSRegularExpression(pattern: "^tg_\\d+_") {
      let range = NSRange(s.startIndex..<s.endIndex, in: s)
      s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
    }
    for _ in 0..<3 {
      var stripped = false
      for ext in [".mp4", ".f4v", ".ts", ".mkv", ".mov", ".flv", ".avi", ".rmvb", ".wmv", ".webm", ".m3u8"] {
        if s.lowercased().hasSuffix(ext) {
          s = String(s.dropLast(ext.count))
          stripped = true
        }
      }
      if !stripped { break }
    }
    if let puncRegex = try? NSRegularExpression(pattern: #"[《》【】\[\]\(\)（）\-—_·:\s]+"#) {
      let range = NSRange(s.startIndex..<s.endIndex, in: s)
      s = puncRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
    }
    return s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func matchesCleanKeyword(cleanName: String, cleanKw: String) -> Bool {
    guard !cleanName.isEmpty, !cleanKw.isEmpty else { return false }
    if cleanName == cleanKw || cleanName.contains(cleanKw) || cleanKw.contains(cleanName) {
      return true
    }
    func normEpisodeNum(_ input: String) -> String {
      guard let rx = try? NSRegularExpression(pattern: #"第0*(\d+)[集话期]?"#) else { return input }
      let range = NSRange(input.startIndex..<input.endIndex, in: input)
      return rx.stringByReplacingMatches(in: input, range: range, withTemplate: "$1")
    }
    let n1 = normEpisodeNum(cleanName)
    let n2 = normEpisodeNum(cleanKw)
    if n1 == n2 || n1.contains(n2) || n2.contains(n1) {
      return true
    }
    if let seasonRx = try? NSRegularExpression(pattern: #"第[一二三四五六七八九十\d]+季"#) {
      let s1 = seasonRx.stringByReplacingMatches(in: n1, range: NSRange(n1.startIndex..<n1.endIndex, in: n1), withTemplate: "")
      let s2 = seasonRx.stringByReplacingMatches(in: n2, range: NSRange(n2.startIndex..<n2.endIndex, in: n2), withTemplate: "")
      if s1.count >= 2 && s2.count >= 2 && (s1 == s2 || s1.contains(s2) || s2.contains(s1)) {
        return true
      }
    }
    return false
  }

  // MARK: - 115 Cloud Drive File Manager Directory Browser & File Operations

  private var cidParentMap: [String: String] = ["0": ""]
  private var cidNameMap: [String: String] = ["0": "115根目录"]

  func registerFolder(cid: String, parentCid: String, name: String) {
    guard !cid.isEmpty else { return }
    cidParentMap[cid] = parentCid
    if !name.isEmpty {
      cidNameMap[cid] = name
    }
  }

  func parentCid(for cid: String) -> String {
    if cid.isEmpty || cid == "0" || cid == "/" { return "" }
    return cidParentMap[cid] ?? "0"
  }

  func list115Directory(
    cid: String,
    mountId: String = "builtin_115",
    page: Int = 1,
    perPage: Int = 100
  ) async throws -> TvFileListing {
    guard hasLocalCookie else {
      throw NSError(domain: "TvLocal115", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先扫码或输入 Cookie 登录 115 网盘账号"])
    }
    let cleanCid = (cid.isEmpty || cid == "/") ? "0" : cid
    let safeLimit = max(20, min(115, perPage))
    let offset = max(0, (page - 1) * safeLimit)
    let candidateUrls: [String] = [
      "https://webapi.115.com/files?aid=1&cid=\(cleanCid)&o=user_ptime&asc=0&offset=\(offset)&limit=\(safeLimit)&show_dir=1&format=json",
      "https://aps.115.com/natsort/files.php?aid=1&cid=\(cleanCid)&o=file_name&asc=1&offset=\(offset)&limit=\(safeLimit)&show_dir=1&natsort=1&format=json",
      "https://webapi.115.com/files?aid=1&cid=\(cleanCid)&o=user_ptime&asc=0&offset=\(offset)&limit=40&show_dir=1&format=json",
      "https://proapi.115.com/android/2.0/ufile/files?aid=1&cid=\(cleanCid)&o=user_ptime&asc=0&offset=\(offset)&limit=\(safeLimit)&show_dir=1"
    ]

    var root: [String: Any] = [:]
    var rawItems: [[String: Any]] = []
    var anyStateOk = false

    for urlStr in candidateUrls {
      guard let listUrl = URL(string: urlStr) else { continue }
      var req = URLRequest(url: listUrl)
      req.timeoutInterval = 15
      for (k, v) in requestHeaders {
        req.setValue(v, forHTTPHeaderField: k)
      }
      if let (data, _) = try? await session.data(for: req),
         let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if root.isEmpty {
          root = dict
        }
        let stateVal = dict["state"]
        let isStateOk = (stateVal as? Bool) == true || TvApiClient.intValue(stateVal, fallback: 0) == 1
        let errNo = TvApiClient.intValue(dict["errNo"], fallback: TvApiClient.intValue(dict["errno"], fallback: TvApiClient.intValue(dict["errCode"], fallback: 0)))
        if isStateOk {
          anyStateOk = true
          root = dict
        }
        if let arr = (dict["data"] as? [Any])?.compactMap({ $0 as? [String: Any] }) {
          if !arr.isEmpty {
            root = dict
            rawItems = arr
            anyStateOk = true
            break
          } else if isStateOk && errNo == 0 {
            // Genuinely empty directory with state == true and errNo == 0
            root = dict
            rawItems = []
            break
          }
        }
      }
    }

    if rawItems.isEmpty && !anyStateOk {
      let errNo = TvApiClient.intValue(root["errNo"], fallback: TvApiClient.intValue(root["errno"], fallback: TvApiClient.intValue(root["errCode"], fallback: 0)))
      let errMsg = TvApiClient.stringValue(root["error"], fallback: TvApiClient.stringValue(root["msg"]))
      if errNo == 99 || errNo == 990001 || errMsg.contains("登录") {
        // Clear expired/kicked cookie so UI immediately shows the 115 QR login button
        self.savedCookie = ""
        throw NSError(
          domain: "TvLocal115",
          code: 401,
          userInfo: [NSLocalizedDescriptionKey: "115 网盘登录已过期或被其他设备/AList顶下线，请点击「立即扫码登录 115 网盘」重新授权"]
        )
      }
      if !errMsg.isEmpty {
        throw NSError(
          domain: "TvLocal115",
          code: errNo != 0 ? errNo : -1,
          userInfo: [NSLocalizedDescriptionKey: "115 接口返回：\(errMsg) (code \(errNo))"]
        )
      }
    }

    // Parse 115 path array if returned (`path: [{name: ..., cid: ...}]`)
    var resolvedParent = parentCid(for: cleanCid)
    if let pathArr = (root["path"] as? [Any])?.compactMap({ $0 as? [String: Any] }), !pathArr.isEmpty {
      var prevCid = ""
      for seg in pathArr {
        let scid = TvApiClient.stringValue(seg["cid"], fallback: "0")
        let sname = TvApiClient.stringValue(seg["name"], fallback: "目录")
        if !prevCid.isEmpty && scid != prevCid {
          cidParentMap[scid] = prevCid
        }
        cidNameMap[scid] = sname
        prevCid = scid
      }
      if pathArr.count >= 2 {
        resolvedParent = TvApiClient.stringValue(pathArr[pathArr.count - 2]["cid"], fallback: "0")
      } else if cleanCid != "0" {
        resolvedParent = "0"
      } else {
        resolvedParent = ""
      }
    }

    var entries: [TvFileEntry] = []
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm"

    for item in rawItems {
      let fid = TvApiClient.stringValue(item["fid"], fallback: TvApiClient.stringValue(item["file_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let itemCid = TvApiClient.stringValue(item["cid"], fallback: TvApiClient.stringValue(item["category_id"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let hasValidFid = !fid.isEmpty && fid != "0"
      let fcStr = TvApiClient.stringValue(item["fc"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let isDir: Bool
      if fcStr == "0" {
        isDir = true
      } else if fcStr == "1" {
        isDir = false
      } else {
        isDir = !hasValidFid && !itemCid.isEmpty && itemCid != "0"
      }
      let folderCid = hasValidFid ? fid : itemCid
      if isDir && (folderCid.isEmpty || folderCid == "0" || folderCid == cleanCid) {
        continue
      }
      let name = TvApiClient.stringValue(
        item["n"],
        fallback: TvApiClient.stringValue(
          item["ns"],
          fallback: TvApiClient.stringValue(
            item["fn"],
            fallback: TvApiClient.stringValue(item["file_name"], fallback: "未命名")
          )
        )
      )
      let rawSizeStr = TvApiClient.stringValue(item["s"], fallback: TvApiClient.stringValue(item["fs"], fallback: "0"))
      let size = Int64(rawSizeStr) ?? Int64(TvApiClient.intValue(item["s"], fallback: 0))
      let pickcode = TvApiClient.stringValue(item["pc"], fallback: TvApiClient.stringValue(item["pick_code"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let ico = TvApiClient.stringValue(item["ico"]).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
      let nameExt = (name as NSString).pathExtension.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
      let rawExt = !ico.isEmpty ? ico : nameExt
      let is115Video = TvApiClient.intValue(item["iv"], fallback: 0) == 1 || item["vdi"] != nil
      let ext: String
      if isDir {
        ext = ""
      } else if !rawExt.isEmpty {
        ext = ".\(rawExt)"
      } else if is115Video {
        ext = ".mp4"
      } else {
        ext = ""
      }
      let ts = TvApiClient.intValue(item["te"], fallback: TvApiClient.intValue(item["tp"], fallback: TvApiClient.intValue(item["t"], fallback: 0)))
      let modStr = ts > 100000 ? df.string(from: Date(timeIntervalSince1970: TimeInterval(ts))) : TvApiClient.stringValue(item["te"])
      let thumb = TvApiClient.stringValue(item["u"])
      let entryPath = isDir ? folderCid : (hasValidFid ? fid : pickcode)
      if isDir {
        registerFolder(cid: folderCid, parentCid: cleanCid, name: name)
      }
      entries.append(
        TvFileEntry(
          name: name,
          path: entryPath,
          size: size,
          modTime: modStr,
          isDir: isDir,
          isMp4: ext == ".mp4" || (is115Video && ext.isEmpty),
          ext: ext,
          mountId: mountId,
          sourceKind: .cloud115,
          rawDownloadUrl: "",
          thumbUrl: thumb,
          pickcode115: pickcode,
          fid115: isDir ? folderCid : fid,
          cid115: isDir ? folderCid : cleanCid
        )
      )
    }

    let totalCount = max(entries.count, TvApiClient.intValue(root["count"], fallback: entries.count))
    return TvFileListing(
      path: cleanCid,
      parent: cleanCid == "0" ? "" : resolvedParent,
      root: "0",
      entries: entries,
      totalCount: totalCount,
      currentPage: page
    )
  }

  func create115Folder(parentCid: String, name: String) async throws {
    guard hasLocalCookie,
          let u = URL(string: "https://webapi.115.com/files/add") else { return }
    let pid = (parentCid.isEmpty || parentCid == "/") ? "0" : parentCid
    var req = URLRequest(url: u)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let encodedName = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
    req.httpBody = "pid=\(pid)&cname=\(encodedName)".data(using: .utf8)
    _ = try await session.data(for: req)
  }

  func rename115File(fid: String, newName: String) async throws {
    guard hasLocalCookie,
          let u = URL(string: "https://webapi.115.com/files/batch_rename") else { return }
    var req = URLRequest(url: u)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let encodedName = newName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? newName
    req.httpBody = "files_new_name[\(fid)]=\(encodedName)".data(using: .utf8)
    _ = try await session.data(for: req)
  }

  func delete115File(fid: String, parentCid: String) async throws {
    guard hasLocalCookie,
          let u = URL(string: "https://rb.115.com/2.0/rb/delete") else { return }
    let pid = (parentCid.isEmpty || parentCid == "/") ? "0" : parentCid
    var req = URLRequest(url: u)
    req.httpMethod = "POST"
    req.timeoutInterval = 12
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = "pid=\(pid)&fid[0]=\(fid)&ignore_warn=1".data(using: .utf8)
    _ = try await session.data(for: req)
  }

  func copyOrMove115Entries(fids: [String], targetCid: String, isMove: Bool) async throws {
    let cleanIds = fids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard hasLocalCookie, !cleanIds.isEmpty else { return }
    let endpoint = isMove ? "https://webapi.115.com/files/move" : "https://webapi.115.com/files/copy"
    guard let u = URL(string: endpoint) else { return }
    let pid = (targetCid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || targetCid == "/") ? "0" : targetCid.trimmingCharacters(in: .whitespacesAndNewlines)
    var parts: [String] = ["pid=\(pid)"]
    for (i, id) in cleanIds.enumerated() {
      parts.append("fid[\(i)]=\(id)")
    }
    if isMove {
      parts.append("move_notsame=1")
    }
    var req = URLRequest(url: u)
    req.httpMethod = "POST"
    req.timeoutInterval = 15
    for (k, v) in requestHeaders {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = parts.joined(separator: "&").data(using: .utf8)
    _ = try await session.data(for: req)
  }

  /// Directly uploads raw file bytes to 115 Cloud Drive on Apple TV using 115's
  /// `sampleinitupload.php` OSS form upload (or falls back to server relay for >200MB files).
  func uploadDataTo115(
    parentCid: String,
    fileName: String,
    fileData: Data,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    guard hasLocalCookie else {
      throw NSError(domain: "Tv115Upload", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先扫码登录 115 网盘账号"])
    }
    let cleanCid = (parentCid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || parentCid == "/")
      ? "0"
      : parentCid.trimmingCharacters(in: .whitespacesAndNewlines)
    let totalBytes = Int64(fileData.count)
    onProgress(0, totalBytes)

    // 1. Get user_id from https://proapi.115.com/app/uploadinfo
    guard let infoUrl = URL(string: "https://proapi.115.com/app/uploadinfo") else {
      throw NSError(domain: "Tv115Upload", code: -1, userInfo: [NSLocalizedDescriptionKey: "115 上传地址无效"])
    }
    var infoReq = URLRequest(url: infoUrl)
    infoReq.timeoutInterval = 15
    for (k, v) in requestHeaders {
      infoReq.setValue(v, forHTTPHeaderField: k)
    }
    let (infoData, _) = try await session.data(for: infoReq)
    let infoJson = (try? JSONSerialization.jsonObject(with: infoData) as? [String: Any]) ?? [:]
    let userId = "\(infoJson["user_id"] ?? "")".trimmingCharacters(in: .whitespacesAndNewlines)
    guard !userId.isEmpty else {
      throw NSError(domain: "Tv115Upload", code: -1, userInfo: [NSLocalizedDescriptionKey: "115 未返回上传凭证，请重新登录 115"])
    }

    // 2. Initialize upload ticket via https://uplb.115.com/3.0/sampleinitupload.php
    guard let sampleInitUrl = URL(string: "https://uplb.115.com/3.0/sampleinitupload.php") else {
      throw NSError(domain: "Tv115Upload", code: -1, userInfo: [NSLocalizedDescriptionKey: "115 初始化地址无效"])
    }
    let target = "U_1_\(cleanCid)"
    var initReq = URLRequest(url: sampleInitUrl)
    initReq.httpMethod = "POST"
    initReq.timeoutInterval = 15
    for (k, v) in requestHeaders {
      initReq.setValue(v, forHTTPHeaderField: k)
    }
    initReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    var comp = URLComponents()
    comp.queryItems = [
      URLQueryItem(name: "userid", value: userId),
      URLQueryItem(name: "filename", value: fileName),
      URLQueryItem(name: "filesize", value: "\(totalBytes)"),
      URLQueryItem(name: "target", value: target)
    ]
    initReq.httpBody = (comp.percentEncodedQuery ?? "").data(using: .utf8)
    let (initData, _) = try await session.data(for: initReq)
    let initJson = (try? JSONSerialization.jsonObject(with: initData) as? [String: Any]) ?? [:]
    let host = (initJson["host"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let objectKey = (initJson["object"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let policy = (initJson["policy"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let accessId = (initJson["accessid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let callback = (initJson["callback"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let signature = (initJson["signature"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    guard !host.isEmpty, !objectKey.isEmpty, let ossUrl = URL(string: host) else {
      throw NSError(domain: "Tv115Upload", code: -1, userInfo: [NSLocalizedDescriptionKey: "115 未返回 OSS 上传节点参数"])
    }

    // 3. Build multipart/form-data payload and upload to Aliyun OSS
    let boundary = "----Tv115UploadBoundary\(Int(Date().timeIntervalSince1970 * 1000))"
    var body = Data()
    func appendField(_ name: String, _ value: String) {
      body.append("--\(boundary)\r\n".data(using: .utf8)!)
      body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
      body.append("\(value)\r\n".data(using: .utf8)!)
    }
    appendField("success_action_status", "200")
    appendField("name", fileName)
    appendField("target", target)
    appendField("key", objectKey)
    appendField("policy", policy)
    appendField("OSSAccessKeyId", accessId)
    appendField("callback", callback)
    appendField("signature", signature)
    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
    body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
    body.append(fileData)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

    var ossReq = URLRequest(url: ossUrl)
    ossReq.httpMethod = "POST"
    ossReq.timeoutInterval = 3600
    ossReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    ossReq.setValue("\(body.count)", forHTTPHeaderField: "Content-Length")

    onProgress(totalBytes / 3, totalBytes)
    let (respData, resp) = try await session.upload(for: ossReq, from: body)
    if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      let msg = String(data: respData, encoding: .utf8) ?? "HTTP \(http.statusCode)"
      throw NSError(domain: "Tv115Upload", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "115 OSS 上传失败：\(msg.prefix(120))"])
    }
    onProgress(totalBytes, totalBytes)
  }

  /// Unwraps any local loopback proxy URL (`http://127.0.0.1:<port>/live.m3u8?gen=...` or `http://127.0.0.1:<port>/tg_video.mp4?u=...`),
  /// server proxy URL (`/api/vod/proxy?url=...&headers=...`), or inline TVBox pipe header (`url|User-Agent=...&Referer=...`)
  /// into its real remote upstream URL and merged HTTP headers so the backend server or 115 offline cloud can download it.
  nonisolated static func unwrapDownloadTargetUrlAndHeaders(
    rawUrl: String,
    baseHeaders: [String: String] = [:],
    hlsUpstreamUrl: String = "",
    hlsUpstreamHeaders: [String: String] = [:]
  ) -> (url: String, headers: [String: String]) {
    var currentUrl = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    var mergedHeaders: [String: String] = [:]
    for (k, v) in baseHeaders {
      let tk = k.trimmingCharacters(in: .whitespacesAndNewlines)
      let tv = v.trimmingCharacters(in: .whitespacesAndNewlines)
      if !tk.isEmpty && !tv.isEmpty {
        mergedHeaders[tk] = tv
      }
    }

    for _ in 0..<4 {
      if currentUrl.isEmpty { break }

      // 1. Split inline TVBox pipe headers (`https://...|User-Agent=...&Referer=...`) and strip `$label`
      let split = TvApiClient.splitUrlAndInlineHeaders(currentUrl)
      currentUrl = split.cleanUrl
      for (k, v) in split.headers where !k.isEmpty && !v.isEmpty {
        mergedHeaders[k] = v
      }

      guard let comp = URLComponents(string: currentUrl) else { break }
      let host = (comp.host ?? "").lowercased()
      let path = comp.path

      // 2. Unwrap Apple TV local loopback proxy (`127.0.0.1` / `localhost`)
      if host == "127.0.0.1" || host == "localhost" {
        if let uParam = comp.queryItems?.first(where: { $0.name == "u" || $0.name == "url" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           uParam.hasPrefix("http://") || uParam.hasPrefix("https://") {
          currentUrl = uParam
          continue
        }
        if path == "/live.m3u8" && !hlsUpstreamUrl.isEmpty {
          currentUrl = hlsUpstreamUrl
          for (k, v) in hlsUpstreamHeaders where !k.isEmpty && !v.isEmpty {
            mergedHeaders[k] = v
          }
          continue
        }
      }

      // 3. Unwrap backend `/api/vod/proxy?url=<url>&headers=<base64url_json>`
      if path.hasSuffix("/api/vod/proxy") {
        let innerU = (comp.queryItems?.first(where: { $0.name == "url" })?.value ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let encH = (comp.queryItems?.first(where: { $0.name == "headers" })?.value ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !encH.isEmpty {
          var b64 = encH
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
          while b64.count % 4 != 0 {
            b64.append("=")
          }
          if let hData = Data(base64Encoded: b64),
             let hDict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
            for (k, v) in hDict {
              let vs = TvApiClient.stringValue(v).trimmingCharacters(in: .whitespacesAndNewlines)
              if !k.isEmpty && !vs.isEmpty {
                mergedHeaders[k] = vs
              }
            }
          }
        }
        mergedHeaders.removeValue(forKey: "Authorization")
        mergedHeaders.removeValue(forKey: "X-Auth-Secret")
        if innerU.hasPrefix("http://") || innerU.hasPrefix("https://") {
          currentUrl = innerU
          continue
        }
      }

      break
    }

    return (currentUrl, mergedHeaders)
  }

  private func extractUidFromCookie() -> String {
    for part in savedCookie.components(separatedBy: ";") {
      let kv = part.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "=")
      if kv.count >= 2 && kv[0].trimmingCharacters(in: .whitespaces).uppercased() == "UID" {
        let rawVal = kv.dropFirst().joined(separator: "=").trimmingCharacters(in: .whitespaces)
        return rawVal.components(separatedBy: "_").first ?? ""
      }
    }
    return ""
  }

  /// Submits candidate video URLs to 115's official Cloud Offline Download (`离线下载` `lixian.115.com/lixian/?ct=lixian&ac=add_task_url`)
  /// into `/流光115加速` (`wp_path_id = targetFolderCid`) when the overseas backend server cannot download the stream.
  func try115CloudOfflineLixianFallback(
    candidateUrls: [String],
    searchKeywords: [String],
    pipelineStartedAt: Date,
    onProgressUpdate: @escaping (_ stageTitle: String, _ detailText: String, _ progress: Double) -> Void
  ) async -> (proxyStreamUrl: String, directCdnUrl: String, headers: [String: String], fileName: String)? {
    guard hasLocalCookie else { return nil }
    let uid = extractUidFromCookie()
    guard !uid.isEmpty else { return nil }

    var eligibleUrls: [String] = []
    for raw in candidateUrls {
      let u = Self.unwrapDownloadTargetUrlAndHeaders(rawUrl: raw).url
      guard !u.isEmpty else { continue }
      let lower = u.lowercased()
      if lower.contains("127.0.0.1")
          || lower.contains("localhost")
          || lower.contains("/api/telegram/")
          || lower.contains("/api/vod/proxy")
          || lower.contains(".m3u8") {
        continue
      }
      if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("magnet:") || lower.hasPrefix("ed2k://") {
        if !eligibleUrls.contains(u) {
          eligibleUrls.append(u)
        }
      }
    }
    guard !eligibleUrls.isEmpty else { return nil }

    onProgressUpdate(
      "服务器下载受限 · 正在切换 115 官方云端离线下载...",
      "正在向 115 离线下载中心提交视频直链...",
      0.65
    )

    let accelCid = await ensureAccelerationFolderCid()
    var sign = ""
    var timeStr = String(Int(Date().timeIntervalSince1970))
    if let spaceUrl = URL(string: "https://115.com/?ct=offline&ac=space&_=\(timeStr)") {
      var req = URLRequest(url: spaceUrl)
      req.timeoutInterval = 10
      for (k, v) in requestHeaders { req.setValue(v, forHTTPHeaderField: k) }
      if let (data, _) = try? await session.data(for: req),
         let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        sign = TvApiClient.stringValue(dict["sign"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let t = TvApiClient.stringValue(dict["time"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { timeStr = t }
      }
    }

    var addedInfoHash = ""
    var addedName = ""
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")

    for targetUrl in eligibleUrls {
      guard !Task.isCancelled else { return nil }
      let encUrl = targetUrl.addingPercentEncoding(withAllowedCharacters: allowed) ?? targetUrl
      var formParts = [
        "url=\(encUrl)",
        "uid=\(uid)",
        "time=\(timeStr)"
      ]
      if !accelCid.isEmpty && accelCid != "0" {
        formParts.append("wp_path_id=\(accelCid)")
        formParts.append("savepath=")
      }
      if !sign.isEmpty {
        formParts.append("sign=\(sign)")
      }
      let bodyData = formParts.joined(separator: "&").data(using: .utf8)

      for endpoint in [
        "https://lixian.115.com/lixian/?ct=lixian&ac=add_task_url",
        "https://115.com/web/lixian/?ct=lixian&ac=add_task_url"
      ] {
        guard let u = URL(string: endpoint) else { continue }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        for (k, v) in requestHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData
        if let (data, _) = try? await session.data(for: req),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
          let stateOk = (dict["state"] as? Bool) == true
            || TvApiClient.intValue(dict["state"]) == 1
            || TvApiClient.intValue(dict["errcode"], fallback: -1) == 0
            || TvApiClient.intValue(dict["errno"], fallback: -1) == 0
          let ih = TvApiClient.stringValue(dict["info_hash"]).trimmingCharacters(in: .whitespacesAndNewlines)
          let nm = TvApiClient.stringValue(dict["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
          if stateOk || !ih.isEmpty {
            addedInfoHash = ih
            addedName = nm
            break
          }
        }
      }
      if !addedInfoHash.isEmpty || !addedName.isEmpty { break }
    }

    guard !addedInfoHash.isEmpty || !addedName.isEmpty else { return nil }

    var mergedKeywords: [String] = []
    if !addedName.isEmpty { mergedKeywords.append(addedName) }
    mergedKeywords.append(contentsOf: searchKeywords)

    for _ in 0..<25 {
      guard !Task.isCancelled else { return nil }
      if let resolved = await findAndResolveDirectPlayUrl(
        keywords: mergedKeywords,
        allowNewestRecentFallbackAfter: pipelineStartedAt
      ) {
        return resolved
      }

      if let listUrl = URL(string: "https://lixian.115.com/lixian/?ct=lixian&ac=task_lists") {
        var req = URLRequest(url: listUrl)
        req.timeoutInterval = 10
        for (k, v) in requestHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if let (data, _) = try? await session.data(for: req),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let tasks = dict["tasks"] as? [[String: Any]] {
          if let matched = tasks.first(where: { item in
            let ih = TvApiClient.stringValue(item["info_hash"])
            let nm = TvApiClient.stringValue(item["name"])
            return (!addedInfoHash.isEmpty && ih == addedInfoHash) || (!addedName.isEmpty && nm == addedName)
          }) {
            let status = TvApiClient.intValue(matched["status"], fallback: 0)
            let pct = TvApiClient.doubleValue(matched["percentDone"], fallback: TvApiClient.doubleValue(matched["percent"], fallback: 0))
            let fid = TvApiClient.stringValue(matched["file_id"], fallback: TvApiClient.stringValue(matched["delete_file_id"]))
            let name = TvApiClient.stringValue(matched["name"])
            onProgressUpdate(
              "阶段 2/3 · 115 官方云端正在离线下载该视频...",
              String(format: "115 云端离线进度 %.1f%% · %@", pct, name),
              0.68 + (min(100.0, max(0.0, pct)) / 100.0) * 0.22
            )
            if status == -1 { break }
            if (status == 2 || pct >= 100.0) && !fid.isEmpty && fid != "0" && !accelCid.isEmpty && accelCid != "0" {
              Task {
                await self.move115FileToFolder(fid: fid, targetCid: accelCid)
              }
            }
          }
        }
      }

      try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    return nil
  }
}

// MARK: - Streaming Upload & Download Engine with Real-Time Progress Callbacks

final class TvStreamingHttpTransfer: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
  static let shared = TvStreamingHttpTransfer()

  private final class ActiveContext: @unchecked Sendable {
    let onProgress: @Sendable (Int64, Int64) -> Void
    let logicalTotalBytes: Int64
    var expectedBytes: Int64 = 0
    var receivedBytes: Int64 = 0
    var fileHandle: FileHandle?
    var destFileUrl: URL?
    var responseData = Data()
    var response: URLResponse?
    var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    var lastReportTime: TimeInterval = 0

    init(
      logicalTotalBytes: Int64 = 0,
      destFileUrl: URL? = nil,
      onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
      self.logicalTotalBytes = logicalTotalBytes
      self.destFileUrl = destFileUrl
      self.onProgress = onProgress
    }
  }

  private let lock = NSLock()
  private var contexts: [Int: ActiveContext] = [:]
  private var activeTasks: [String: URLSessionTask] = [:]
  private lazy var transferSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 60
    cfg.timeoutIntervalForResource = 7200
    return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
  }()

  func cancelTransfer(id: String) {
    lock.lock()
    let task = activeTasks.removeValue(forKey: id)
    lock.unlock()
    task?.cancel()
  }

  func upload(
    transferId: String = UUID().uuidString,
    request: URLRequest,
    data: Data,
    logicalTotalBytes: Int64 = 0,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> (Data, URLResponse) {
    let total = logicalTotalBytes > 0 ? logicalTotalBytes : Int64(data.count)
    return try await withCheckedThrowingContinuation { cont in
      let task = transferSession.uploadTask(with: request, from: data)
      let ctx = ActiveContext(logicalTotalBytes: total, onProgress: onProgress)
      ctx.continuation = cont
      lock.lock()
      contexts[task.taskIdentifier] = ctx
      activeTasks[transferId] = task
      lock.unlock()
      task.resume()
    }
  }

  func downloadToFile(
    transferId: String,
    request: URLRequest,
    destinationUrl: URL,
    expectedSizeHint: Int64 = 0,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws -> URL {
    let fm = FileManager.default
    let parentDir = destinationUrl.deletingLastPathComponent()
    try? fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
    if fm.fileExists(atPath: destinationUrl.path) {
      try? fm.removeItem(at: destinationUrl)
    }
    fm.createFile(atPath: destinationUrl.path, contents: nil)
    let handle = try FileHandle(forWritingTo: destinationUrl)

    _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
      let task = transferSession.dataTask(with: request)
      let ctx = ActiveContext(logicalTotalBytes: expectedSizeHint, destFileUrl: destinationUrl, onProgress: onProgress)
      ctx.fileHandle = handle
      ctx.expectedBytes = expectedSizeHint
      ctx.continuation = cont
      lock.lock()
      contexts[task.taskIdentifier] = ctx
      activeTasks[transferId] = task
      lock.unlock()
      task.resume()
    }
    return destinationUrl
  }

  // URLSession Delegates
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64,
    totalBytesExpectedToSend: Int64
  ) {
    lock.lock()
    let ctx = contexts[task.taskIdentifier]
    lock.unlock()
    guard let ctx = ctx else { return }
    let total = ctx.logicalTotalBytes > 0 ? ctx.logicalTotalBytes : max(totalBytesExpectedToSend, totalBytesSent)
    let clampedSent = min(total, totalBytesSent)
    let now = Date().timeIntervalSince1970
    if now - ctx.lastReportTime >= 0.12 || clampedSent >= total {
      ctx.lastReportTime = now
      ctx.onProgress(clampedSent, total)
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    lock.lock()
    let ctx = contexts[dataTask.taskIdentifier]
    lock.unlock()
    if let ctx = ctx {
      ctx.response = response
      if response.expectedContentLength > 0 {
        ctx.expectedBytes = response.expectedContentLength
      }
      if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
        completionHandler(.allow)
        return
      }
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    let ctx = contexts[dataTask.taskIdentifier]
    lock.unlock()
    guard let ctx = ctx else { return }
    if let fh = ctx.fileHandle {
      try? fh.write(contentsOf: data)
      ctx.receivedBytes += Int64(data.count)
      let total = max(ctx.expectedBytes, ctx.logicalTotalBytes)
      let now = Date().timeIntervalSince1970
      if now - ctx.lastReportTime >= 0.12 || (total > 0 && ctx.receivedBytes >= total) {
        ctx.lastReportTime = now
        ctx.onProgress(ctx.receivedBytes, total)
      }
    } else {
      ctx.responseData.append(data)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    let ctx = contexts.removeValue(forKey: task.taskIdentifier)
    activeTasks = activeTasks.filter { $0.value.taskIdentifier != task.taskIdentifier }
    lock.unlock()
    guard let ctx = ctx else { return }
    try? ctx.fileHandle?.close()
    if let error = error {
      if let dest = ctx.destFileUrl {
        try? FileManager.default.removeItem(at: dest)
      }
      ctx.continuation?.resume(throwing: error)
      return
    }
    let resp = ctx.response ?? task.response ?? URLResponse()
    if let http = resp as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
      if let dest = ctx.destFileUrl {
        try? FileManager.default.removeItem(at: dest)
      }
      let msg = String(data: ctx.responseData, encoding: .utf8) ?? "HTTP \(http.statusCode)"
      ctx.continuation?.resume(
        throwing: NSError(
          domain: "TvStreamingHttpTransfer",
          code: http.statusCode,
          userInfo: [NSLocalizedDescriptionKey: "传输返回 HTTP \(http.statusCode): \(msg.prefix(120))"]
        )
      )
      return
    }
    if ctx.fileHandle != nil {
      let total = max(ctx.receivedBytes, max(ctx.expectedBytes, ctx.logicalTotalBytes))
      ctx.onProgress(ctx.receivedBytes, total)
    }
    ctx.continuation?.resume(returning: (ctx.responseData, resp))
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
       let trust = challenge.protectionSpace.serverTrust {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.performDefaultHandling, nil)
    }
  }
}

// MARK: - AList / OpenList v3 & Standard WebDAV Remote Storage Client

final class TvRemoteStorageClient: @unchecked Sendable {
  static let shared = TvRemoteStorageClient()

  private let session: URLSession
  private let lock = NSLock()
  private var cachedAlistTokens: [String: String] = [:]

  private init() {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 30
    cfg.timeoutIntervalForResource = 120
    self.session = URLSession(configuration: cfg, delegate: InsecureSessionDelegate(), delegateQueue: nil)
  }

  static func normalizePath(_ raw: String) -> String {
    let noNewlines = raw.trimmingCharacters(in: .newlines)
    let checkTrimmed = noNewlines.trimmingCharacters(in: .whitespaces)
    if checkTrimmed.isEmpty || checkTrimmed == "/" { return "/" }
    // Preserve trailing spaces inside folder names when the path already starts with "/"
    var p = noNewlines.hasPrefix("/") ? noNewlines : "/\(checkTrimmed)"
    while p.count > 1 && p.hasSuffix("/") {
      p.removeLast()
    }
    return p
  }

  static func parentPath(of path: String) -> String {
    let norm = normalizePath(path)
    if norm == "/" { return "" }
    guard let lastSlash = norm.lastIndex(of: "/"), lastSlash != norm.startIndex else {
      return "/"
    }
    return String(norm[..<lastSlash])
  }

  static func joinPath(_ dir: String, _ name: String) -> String {
    let normDir = normalizePath(dir)
    let cleanName = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if normDir == "/" {
      return "/\(cleanName)"
    }
    return "\(normDir)/\(cleanName)"
  }

  static func encodeUrlPathSegments(_ path: String) -> String {
    let norm = normalizePath(path)
    if norm == "/" { return "/" }
    var segAllowed = CharacterSet.urlPathAllowed
    segAllowed.remove(charactersIn: "/&+=?;#@[]")
    let parts = norm.split(separator: "/", omittingEmptySubsequences: false).map { seg -> String in
      let s = String(seg)
      if s.isEmpty { return "" }
      return s.addingPercentEncoding(withAllowedCharacters: segAllowed) ?? s
    }
    let joined = parts.joined(separator: "/")
    return joined.hasPrefix("/") ? joined : "/\(joined)"
  }

  private static func cleanBaseUrl(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
      s = "http://\(s)"
    }
    while s.hasSuffix("/") {
      s.removeLast()
    }
    return s
  }

  // MARK: 1. AList / OpenList v3 Protocol

  private func getCachedAlistToken(_ mountId: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return cachedAlistTokens[mountId]
  }

  private func setCachedAlistToken(_ token: String, for mountId: String) {
    lock.lock()
    defer { lock.unlock() }
    cachedAlistTokens[mountId] = token
  }

  func resolveAlistToken(for mount: TvStorageMount, forceRefresh: Bool = false) async throws -> String {
    let explicitToken = mount.token.trimmingCharacters(in: .whitespacesAndNewlines)
    if !explicitToken.isEmpty && !forceRefresh {
      return explicitToken
    }
    if let cached = getCachedAlistToken(mount.id), !cached.isEmpty, !forceRefresh {
      return cached
    }
    let user = mount.username.trimmingCharacters(in: .whitespacesAndNewlines)
    let pass = mount.password
    if user.isEmpty && pass.isEmpty {
      return "" // Guest access
    }
    let base = Self.cleanBaseUrl(mount.baseUrl)
    guard let loginUrl = URL(string: "\(base)/api/auth/login") else {
      throw NSError(domain: "TvAList", code: -1, userInfo: [NSLocalizedDescriptionKey: "AList 地址格式无效"])
    }
    var req = URLRequest(url: loginUrl)
    req.httpMethod = "POST"
    req.timeoutInterval = 20
    req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: [
      "username": user,
      "password": pass
    ])
    let (data, _) = try await session.data(for: req)
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(domain: "TvAList", code: -2, userInfo: [NSLocalizedDescriptionKey: "AList 登录响应解析失败"])
    }
    let code = TvApiClient.intValue(root["code"], fallback: 500)
    if code != 200 {
      let msg = TvApiClient.stringValue(root["message"], fallback: "AList 登录失败 (code \(code))")
      throw NSError(domain: "TvAList", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    let dataDict = (root["data"] as? [String: Any]) ?? [:]
    let token = TvApiClient.stringValue(dataDict["token"])
    setCachedAlistToken(token, for: mount.id)
    return token
  }

  private func alistJsonRequest(
    mount: TvStorageMount,
    endpointPath: String,
    body: [String: Any]
  ) async throws -> [String: Any] {
    let base = Self.cleanBaseUrl(mount.baseUrl)
    guard let url = URL(string: "\(base)\(endpointPath)") else {
      throw NSError(domain: "TvAList", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 AList 接口地址"])
    }
    var lastError: Error? = nil
    for attempt in 0..<2 {
      do {
        let token = try await resolveAlistToken(for: mount, forceRefresh: attempt > 0)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(TvLocal115DirectClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
        if !token.isEmpty {
          req.setValue(token, forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if (httpCode == 401 || httpCode == 403) && attempt == 0 && (!mount.username.isEmpty || !mount.password.isEmpty) {
          continue
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          throw NSError(domain: "TvAList", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法解析 AList JSON 响应"])
        }
        let code = TvApiClient.intValue(root["code"], fallback: 200)
        if (code == 401 || code == 403) && attempt == 0 && (!mount.username.isEmpty || !mount.password.isEmpty) {
          continue
        }
        if code != 200 {
          let msg = TvApiClient.stringValue(root["message"], fallback: "AList 请求失败 (\(code))")
          throw NSError(domain: "TvAList", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return root
      } catch {
        lastError = error
        if (error as NSError).domain == "TvAList" {
          throw error
        }
      }
    }
    throw lastError ?? NSError(domain: "TvAList", code: -3, userInfo: [NSLocalizedDescriptionKey: "AList 网络请求失败"])
  }

  func listAlistDirectory(
    mount: TvStorageMount,
    path: String,
    page: Int = 1,
    perPage: Int = 250
  ) async throws -> TvFileListing {
    let effectivePath = path.isEmpty ? Self.normalizePath(mount.rootPath) : Self.normalizePath(path)
    let safePage = max(1, page)
    let safePerPage = max(50, min(500, perPage))
    var root: [String: Any]
    do {
      root = try await alistJsonRequest(
        mount: mount,
        endpointPath: "/api/fs/list",
        body: [
          "path": effectivePath,
          "password": "",
          "page": safePage,
          "per_page": safePerPage,
          "refresh": false
        ]
      )
    } catch {
      // Fallback for AList / OpenList drivers that reject pagination (`per_page > 0`)
      root = try await alistJsonRequest(
        mount: mount,
        endpointPath: "/api/fs/list",
        body: [
          "path": effectivePath,
          "password": "",
          "page": 1,
          "per_page": 0,
          "refresh": true
        ]
      )
    }
    var dataDict = (root["data"] as? [String: Any]) ?? [:]
    var rawContent = (dataDict["content"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    // If an uncached cloud folder (115 / Aliyun / Baidu / PikPak / Quark / SMB) returned null/empty content with `refresh: false`,
    // automatically retry once with `refresh: true, per_page: 0` so AList forces the storage driver to populate the directory!
    if rawContent.isEmpty && safePage == 1 {
      if let refreshedRoot = try? await alistJsonRequest(
        mount: mount,
        endpointPath: "/api/fs/list",
        body: [
          "path": effectivePath,
          "password": "",
          "page": 1,
          "per_page": 0,
          "refresh": true
        ]
      ) {
        let refreshedData = (refreshedRoot["data"] as? [String: Any]) ?? [:]
        let refreshedContent = (refreshedData["content"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        if !refreshedContent.isEmpty {
          dataDict = refreshedData
          rawContent = refreshedContent
        }
      }
    }
    let totalRemote = TvApiClient.intValue(dataDict["total"], fallback: rawContent.count)
    let base = Self.cleanBaseUrl(mount.baseUrl)
    var entries: [TvFileEntry] = []
    var seenPaths = Set<String>()
    entries.reserveCapacity(rawContent.count)

    for item in rawContent {
      let rawName = TvApiClient.stringValue(item["name"]).trimmingCharacters(in: .newlines)
      guard !rawName.isEmpty else { continue }
      let isDir = (item["is_dir"] as? Bool) == true
        || TvApiClient.intValue(item["is_dir"], fallback: 0) == 1
        || TvApiClient.stringValue(item["is_dir"]).lowercased() == "true"
      let sizeStr = TvApiClient.stringValue(item["size"], fallback: "0")
      let size = Int64(sizeStr) ?? Int64(TvApiClient.intValue(item["size"], fallback: 0))
      let rawMod = TvApiClient.stringValue(item["modified"])
      let modTime = rawMod.count > 16 ? String(rawMod.prefix(16)).replacingOccurrences(of: "T", with: " ") : rawMod
      let sign = TvApiClient.stringValue(item["sign"])
      let thumb = TvApiClient.stringValue(item["thumb"])
      let itemPath = Self.joinPath(effectivePath, rawName)
      guard seenPaths.insert(itemPath).inserted else { continue }
      let ext = isDir ? "" : ".\((rawName as NSString).pathExtension.lowercased())"
      var directDownload = ""
      if !isDir {
        let encodedPath = Self.encodeUrlPathSegments(itemPath)
        directDownload = sign.isEmpty ? "\(base)/d\(encodedPath)" : "\(base)/d\(encodedPath)?sign=\(sign)"
      }
      entries.append(
        TvFileEntry(
          name: rawName,
          path: itemPath,
          size: size,
          modTime: modTime,
          isDir: isDir,
          isMp4: ext == ".mp4",
          ext: ext,
          mountId: mount.id,
          sourceKind: .alist,
          rawDownloadUrl: directDownload,
          thumbUrl: thumb
        )
      )
    }

    return TvFileListing(
      path: effectivePath,
      parent: Self.parentPath(of: effectivePath),
      root: Self.normalizePath(mount.rootPath),
      entries: entries,
      totalCount: max(totalRemote, entries.count),
      currentPage: safePage
    )
  }

  func resolveAlistDirectUrl(mount: TvStorageMount, path: String, fallbackUrl: String = "") async throws -> String {
    let info = try await resolveAlistStreamInfo(mount: mount, path: path, fallbackUrl: fallbackUrl)
    return info.url
  }

  /// Resolves an AList file's direct stream URL, required upstream HTTP headers (e.g. `115Browser` User-Agent / Cookie from `data["header"]`),
  /// and AList `/d/<path>?sign=...` server proxy fallback URL.
  func resolveAlistStreamInfo(
    mount: TvStorageMount,
    path: String,
    fallbackUrl: String = ""
  ) async throws -> (url: String, headers: [String: String], alistProxyUrl: String) {
    let root = try await alistJsonRequest(
      mount: mount,
      endpointPath: "/api/fs/get",
      body: [
        "path": Self.normalizePath(path),
        "password": ""
      ]
    )
    let dataDict = (root["data"] as? [String: Any]) ?? [:]
    let rawUrl = TvApiClient.stringValue(dataDict["raw_url"])
    let sign = TvApiClient.stringValue(dataDict["sign"])
    let base = Self.cleanBaseUrl(mount.baseUrl)
    let norm = Self.normalizePath(path)
    let encodedPath = Self.encodeUrlPathSegments(norm)
    let alistProxyUrl: String = {
      if !sign.isEmpty {
        return "\(base)/d\(encodedPath)?sign=\(sign)"
      }
      if !fallbackUrl.isEmpty {
        return fallbackUrl
      }
      return "\(base)/d\(encodedPath)"
    }()

    var extractedHeaders: [String: String] = [:]
    if let hDict = (dataDict["header"] as? [String: Any]) ?? (dataDict["headers"] as? [String: Any]) {
      for (k, v) in hDict {
        let canonicalKey: String = {
          switch k.lowercased() {
          case "user-agent": return "User-Agent"
          case "cookie": return "Cookie"
          case "referer": return "Referer"
          case "origin": return "Origin"
          case "authorization": return "Authorization"
          default: return k
          }
        }()
        if let arr = v as? [Any], !arr.isEmpty {
          let sep = canonicalKey == "Cookie" ? "; " : ", "
          let sv = arr.map { TvApiClient.stringValue($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: sep)
          if !sv.isEmpty { extractedHeaders[canonicalKey] = sv }
        } else {
          let sv = TvApiClient.stringValue(v).trimmingCharacters(in: .whitespacesAndNewlines)
          if !sv.isEmpty { extractedHeaders[canonicalKey] = sv }
        }
      }
    }

    let primaryUrl = rawUrl.hasPrefix("http") ? rawUrl : alistProxyUrl
    if extractedHeaders["User-Agent"] == nil {
      extractedHeaders["User-Agent"] = TvLocal115DirectClient.browserUserAgent
    }
    if primaryUrl.lowercased().contains("115cdn") || primaryUrl.lowercased().contains("115.com") {
      if extractedHeaders["Referer"] == nil {
        extractedHeaders["Referer"] = "https://115.com/"
      }
    }
    return (url: primaryUrl, headers: extractedHeaders, alistProxyUrl: alistProxyUrl)
  }

  /// Queries AList's `/api/fs/other` (`method: "video_preview"`) to obtain official cloud-transcoded HLS `.m3u8` streams
  /// for non-MP4 containers (`.mkv`, `.avi`, `.rmvb`, `.wmv`, `.ts`) hosted on 115 / AliyunDrive / Baidu / Quark / 189 / PikPak.
  func resolveAlistVideoPreviewHlsUrl(mount: TvStorageMount, path: String) async -> (url: String, headers: [String: String])? {
    guard let root = try? await alistJsonRequest(
      mount: mount,
      endpointPath: "/api/fs/other",
      body: [
        "path": Self.normalizePath(path),
        "password": "",
        "method": "video_preview"
      ]
    ),
    let dataDict = root["data"] as? [String: Any],
    let playInfo = (dataDict["video_preview_play_info"] as? [String: Any]) ?? dataDict as [String: Any]? else {
      return nil
    }
    let taskList = (playInfo["live_transcoding_task_list"] as? [[String: Any]])
      ?? (playInfo["live_transcoding_subtitle_task_list"] as? [[String: Any]])
      ?? []
    for item in taskList.reversed() {
      let u = TvApiClient.stringValue(item["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let abs = u.hasPrefix("//") ? "https:\(u)" : u
      if abs.hasPrefix("http://") || abs.hasPrefix("https://") {
        var hdrs: [String: String] = ["User-Agent": TvLocal115DirectClient.browserUserAgent]
        if abs.lowercased().contains("115") {
          hdrs["Referer"] = "https://115.com/"
          let ck = TvM115AuthCookieStore.shared.cookieHeader(forUrl: abs)
          if !ck.isEmpty { hdrs["Cookie"] = ck }
        }
        return (abs, hdrs)
      }
    }
    return nil
  }

  func createAlistFolder(mount: TvStorageMount, parentPath: String, name: String) async throws {
    let fullPath = Self.joinPath(parentPath, name)
    _ = try await alistJsonRequest(
      mount: mount,
      endpointPath: "/api/fs/mkdir",
      body: ["path": fullPath]
    )
  }

  func renameAlistEntry(mount: TvStorageMount, path: String, newName: String) async throws {
    _ = try await alistJsonRequest(
      mount: mount,
      endpointPath: "/api/fs/rename",
      body: [
        "path": Self.normalizePath(path),
        "name": newName
      ]
    )
  }

  func deleteAlistEntries(mount: TvStorageMount, dirPath: String, names: [String]) async throws {
    _ = try await alistJsonRequest(
      mount: mount,
      endpointPath: "/api/fs/remove",
      body: [
        "dir": Self.normalizePath(dirPath),
        "names": names
      ]
    )
  }

  func copyOrMoveAlistEntries(
    mount: TvStorageMount,
    srcDir: String,
    dstDir: String,
    names: [String],
    isMove: Bool
  ) async throws {
    _ = try await alistJsonRequest(
      mount: mount,
      endpointPath: isMove ? "/api/fs/move" : "/api/fs/copy",
      body: [
        "src_dir": Self.normalizePath(srcDir),
        "dst_dir": Self.normalizePath(dstDir),
        "names": names
      ]
    )
  }

  func uploadToAlist(
    transferId: String,
    mount: TvStorageMount,
    targetDir: String,
    fileName: String,
    fileData: Data,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let base = Self.cleanBaseUrl(mount.baseUrl)
    guard let putUrl = URL(string: "\(base)/api/fs/put") else {
      throw NSError(domain: "TvAList", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 AList 上传地址"])
    }
    let token = try await resolveAlistToken(for: mount)
    let destPath = Self.joinPath(targetDir, fileName)
    let encodedPath = destPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? destPath

    var req = URLRequest(url: putUrl)
    req.httpMethod = "PUT"
    req.timeoutInterval = 3600
    if !token.isEmpty {
      req.setValue(token, forHTTPHeaderField: "Authorization")
    }
    req.setValue(encodedPath, forHTTPHeaderField: "File-Path")
    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    req.setValue("\(fileData.count)", forHTTPHeaderField: "Content-Length")

    let (respData, _) = try await TvStreamingHttpTransfer.shared.upload(
      transferId: transferId,
      request: req,
      data: fileData,
      logicalTotalBytes: Int64(fileData.count),
      onProgress: onProgress
    )
    if let root = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] {
      let code = TvApiClient.intValue(root["code"], fallback: 200)
      if code != 200 {
        let msg = TvApiClient.stringValue(root["message"], fallback: "AList 上传失败 (\(code))")
        throw NSError(domain: "TvAList", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
      }
    }
  }

  // MARK: 2. Standard WebDAV Protocol (Compatible with AList WebDAV, Synology, Nextcloud, rclone, CloudDrive2)

  func webdavAuthHeaders(for mount: TvStorageMount) -> [String: String] {
    var headers: [String: String] = [:]
    if !mount.username.isEmpty || !mount.password.isEmpty {
      let raw = "\(mount.username):\(mount.password)"
      let b64 = Data(raw.utf8).base64EncodedString()
      headers["Authorization"] = "Basic \(b64)"
    } else if !mount.token.isEmpty {
      headers["Authorization"] = "Bearer \(mount.token)"
    }
    return headers
  }

  func buildWebdavUrl(mount: TvStorageMount, path: String, isDirectory: Bool = false) -> URL? {
    let base = Self.cleanBaseUrl(mount.baseUrl)
    let norm = Self.normalizePath(path)
    let segments = norm.split(separator: "/").map { seg in
      String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
    }
    let joined = segments.isEmpty ? "/" : "/\(segments.joined(separator: "/"))"
    let suffix = (isDirectory && !joined.hasSuffix("/")) ? "\(joined)/" : joined
    return URL(string: "\(base)\(suffix)")
  }

  func listWebdavDirectory(mount: TvStorageMount, path: String) async throws -> TvFileListing {
    let effectivePath = path.isEmpty ? Self.normalizePath(mount.rootPath) : Self.normalizePath(path)
    guard let url = buildWebdavUrl(mount: mount, path: effectivePath, isDirectory: true) else {
      throw NSError(domain: "TvWebDAV", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebDAV 地址格式无效"])
    }
    var req = URLRequest(url: url)
    req.httpMethod = "PROPFIND"
    req.timeoutInterval = 20
    req.setValue("1", forHTTPHeaderField: "Depth")
    req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    for (k, v) in webdavAuthHeaders(for: mount) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    let (data, resp) = try await session.data(for: req)
    if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
      throw NSError(domain: "TvWebDAV", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "WebDAV 连接失败 (HTTP \(http.statusCode))"])
    }
    let xmlStr = String(data: data, encoding: .utf8) ?? ""
    let basePathOnServer = URL(string: Self.cleanBaseUrl(mount.baseUrl))?.path ?? ""
    let entries = Self.parseWebdavPropfindXml(
      xml: xmlStr,
      mount: mount,
      currentPath: effectivePath,
      serverBasePrefix: basePathOnServer
    )
    return TvFileListing(
      path: effectivePath,
      parent: Self.parentPath(of: effectivePath),
      root: Self.normalizePath(mount.rootPath),
      entries: entries
    )
  }

  private static func parseWebdavPropfindXml(
    xml: String,
    mount: TvStorageMount,
    currentPath: String,
    serverBasePrefix: String
  ) -> [TvFileEntry] {
    var entries: [TvFileEntry] = []
    let pattern = "<(?:[a-zA-Z0-9]+:)?response[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9]+:)?response>"
    guard let respRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
      return entries
    }
    let nsXml = xml as NSString
    let matches = respRegex.matches(in: xml, range: NSRange(location: 0, length: nsXml.length))
    let normCurrent = normalizePath(currentPath)

    func extractTag(_ block: String, tag: String) -> String {
      let p = "<(?:[a-zA-Z0-9]+:)?\(tag)[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9]+:)?\(tag)>"
      guard let rx = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]),
            let m = rx.firstMatch(in: block, range: NSRange(location: 0, length: (block as NSString).length)),
            m.numberOfRanges >= 2 else {
        return ""
      }
      return (block as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    for m in matches where m.numberOfRanges >= 2 {
      let block = nsXml.substring(with: m.range(at: 1))
      let rawHref = extractTag(block, tag: "href")
      guard !rawHref.isEmpty else { continue }
      let decodedHref: String = {
        if let u = URL(string: rawHref) {
          return u.path.removingPercentEncoding ?? u.path
        }
        return rawHref.removingPercentEncoding ?? rawHref
      }()
      var relativePath = decodedHref
      let cleanPrefix = serverBasePrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if !cleanPrefix.isEmpty {
        let prefixWithSlash = "/\(cleanPrefix)"
        if relativePath.hasPrefix(prefixWithSlash) {
          relativePath = String(relativePath.dropFirst(prefixWithSlash.count))
        }
      }
      let normHrefPath = normalizePath(relativePath)
      if normHrefPath == normCurrent {
        continue // Skip the current folder itself
      }
      let isDir = block.range(of: "collection", options: .caseInsensitive) != nil || decodedHref.hasSuffix("/")
      let displayName = extractTag(block, tag: "displayname").removingPercentEncoding
        ?? (normHrefPath as NSString).lastPathComponent
      let name = displayName.isEmpty ? (normHrefPath as NSString).lastPathComponent : displayName
      guard !name.isEmpty else { continue }
      let sizeStr = extractTag(block, tag: "getcontentlength")
      let size = Int64(sizeStr) ?? 0
      let modTime = extractTag(block, tag: "getlastmodified")
      let ext = isDir ? "" : ".\((name as NSString).pathExtension.lowercased())"
      let directUrl = TvRemoteStorageClient.shared.buildWebdavUrl(mount: mount, path: normHrefPath, isDirectory: isDir)?.absoluteString ?? ""

      entries.append(
        TvFileEntry(
          name: name,
          path: normHrefPath,
          size: size,
          modTime: modTime,
          isDir: isDir,
          isMp4: ext == ".mp4",
          ext: ext,
          mountId: mount.id,
          sourceKind: .webdav,
          rawDownloadUrl: directUrl
        )
      )
    }
    return entries
  }

  func createWebdavFolder(mount: TvStorageMount, parentPath: String, name: String) async throws {
    let fullPath = Self.joinPath(parentPath, name)
    guard let url = buildWebdavUrl(mount: mount, path: fullPath, isDirectory: true) else { return }
    var req = URLRequest(url: url)
    req.httpMethod = "MKCOL"
    req.timeoutInterval = 15
    for (k, v) in webdavAuthHeaders(for: mount) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    _ = try await session.data(for: req)
  }

  func deleteWebdavEntry(mount: TvStorageMount, path: String, isDir: Bool = false) async throws {
    guard let url = buildWebdavUrl(mount: mount, path: path, isDirectory: isDir) else { return }
    var req = URLRequest(url: url)
    req.httpMethod = "DELETE"
    req.timeoutInterval = 15
    for (k, v) in webdavAuthHeaders(for: mount) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    _ = try await session.data(for: req)
  }

  func moveOrCopyWebdavEntry(
    mount: TvStorageMount,
    srcPath: String,
    dstPath: String,
    isMove: Bool
  ) async throws {
    guard let srcUrl = buildWebdavUrl(mount: mount, path: srcPath),
          let dstUrl = buildWebdavUrl(mount: mount, path: dstPath) else { return }
    var req = URLRequest(url: srcUrl)
    req.httpMethod = isMove ? "MOVE" : "COPY"
    req.timeoutInterval = 20
    req.setValue(dstUrl.absoluteString, forHTTPHeaderField: "Destination")
    req.setValue("T", forHTTPHeaderField: "Overwrite")
    for (k, v) in webdavAuthHeaders(for: mount) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    _ = try await session.data(for: req)
  }

  func uploadToWebdav(
    transferId: String,
    mount: TvStorageMount,
    targetDir: String,
    fileName: String,
    fileData: Data,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let destPath = Self.joinPath(targetDir, fileName)
    guard let putUrl = buildWebdavUrl(mount: mount, path: destPath) else {
      throw NSError(domain: "TvWebDAV", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 WebDAV 上传地址"])
    }
    var req = URLRequest(url: putUrl)
    req.httpMethod = "PUT"
    req.timeoutInterval = 3600
    for (k, v) in webdavAuthHeaders(for: mount) {
      req.setValue(v, forHTTPHeaderField: k)
    }
    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    req.setValue("\(fileData.count)", forHTTPHeaderField: "Content-Length")

    _ = try await TvStreamingHttpTransfer.shared.upload(
      transferId: transferId,
      request: req,
      data: fileData,
      logicalTotalBytes: Int64(fileData.count),
      onProgress: onProgress
    )
  }
}

// MARK: - 3. Pure Swift SMB2 (SMB 2.0.2 / 2.1 + NTLMv2 + SRVSVC + Local HTTP Range Proxy) Client for Apple TV

final class TvSmbClient: @unchecked Sendable {
  static let shared = TvSmbClient()

  private let lock = NSLock()
  private var registeredMounts: [String: TvStorageMount] = [:]
  private var fileHeaderCache: [String: (totalSize: Int64, headerChunk: Data, cachedAt: Date)] = [:]
  private var fileHeaderOrder: [String] = []
  private var listener: NWListener?
  private(set) var proxyPort: UInt16 = 0
  private let proxyQueue = DispatchQueue(label: "tv.liuguang.smb.proxy", qos: .userInitiated, attributes: .concurrent)

  private func cachedSmbHeader(for key: String) -> (totalSize: Int64, headerChunk: Data)? {
    lock.lock()
    defer { lock.unlock() }
    guard let hit = fileHeaderCache[key] else { return nil }
    if Date().timeIntervalSince(hit.cachedAt) > 180 {
      fileHeaderCache.removeValue(forKey: key)
      fileHeaderOrder.removeAll { $0 == key }
      return nil
    }
    return (hit.totalSize, hit.headerChunk)
  }

  private func storeSmbHeader(key: String, totalSize: Int64, headerChunk: Data) {
    guard totalSize > 0, !headerChunk.isEmpty else { return }
    lock.lock()
    defer { lock.unlock() }
    if fileHeaderCache[key] == nil {
      fileHeaderOrder.append(key)
      while fileHeaderOrder.count > 24 {
        let old = fileHeaderOrder.removeFirst()
        fileHeaderCache.removeValue(forKey: old)
      }
    }
    fileHeaderCache[key] = (totalSize, headerChunk, Date())
  }

  private init() {
    startProxyServerIfNeeded()
  }

  func registerMount(_ mount: TvStorageMount) {
    guard mount.kind == .smb else { return }
    lock.lock()
    registeredMounts[mount.id] = mount
    lock.unlock()
    startProxyServerIfNeeded()
  }

  func getRegisteredMount(_ id: String) -> TvStorageMount? {
    lock.lock()
    defer { lock.unlock() }
    return registeredMounts[id]
  }

  static func parseSmbTarget(mount: TvStorageMount, requestedPath: String) -> (
    host: String,
    port: UInt16,
    share: String,
    relPath: String,
    virtualPath: String
  ) {
    var rawBase = mount.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
    let lower = rawBase.lowercased()
    if lower.hasPrefix("smb://") {
      rawBase = String(rawBase.dropFirst(6))
    } else if lower.hasPrefix("cifs://") {
      rawBase = String(rawBase.dropFirst(7))
    } else if lower.hasPrefix("http://") {
      rawBase = String(rawBase.dropFirst(7))
    } else if lower.hasPrefix("https://") {
      rawBase = String(rawBase.dropFirst(8))
    }
    while rawBase.hasPrefix("/") {
      rawBase.removeFirst()
    }

    if let atRange = rawBase.range(of: "@") {
      let slashRange = rawBase.range(of: "/")
      if slashRange == nil || atRange.lowerBound < slashRange!.lowerBound {
        rawBase = String(rawBase[atRange.upperBound...])
      }
    }

    var hostPort = rawBase
    var baseSubPath = ""
    if let firstSlash = rawBase.firstIndex(of: "/") {
      hostPort = String(rawBase[..<firstSlash])
      baseSubPath = String(rawBase[rawBase.index(after: firstSlash)...])
    }

    var host = hostPort.trimmingCharacters(in: .whitespacesAndNewlines)
    var port: UInt16 = 445
    if host.hasPrefix("["), let closeBracket = host.firstIndex(of: "]") {
      let ipv6 = String(host[host.index(after: host.startIndex)..<closeBracket])
      let rest = String(host[host.index(after: closeBracket)...])
      if rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) {
        port = p
      }
      host = ipv6
    } else if let colonIdx = host.lastIndex(of: ":") {
      let pStr = String(host[host.index(after: colonIdx)...])
      if let p = UInt16(pStr), p > 0 {
        port = p
        host = String(host[..<colonIdx])
      }
    }

    let reqTrim = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
    let rootTrim = mount.rootPath.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
    var effectiveVirtual = reqTrim.isEmpty ? rootTrim : reqTrim
    if effectiveVirtual.isEmpty { effectiveVirtual = "/" }
    if !effectiveVirtual.hasPrefix("/") { effectiveVirtual = "/\(effectiveVirtual)" }

    let baseSegments = baseSubPath.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let reqSegments = effectiveVirtual.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

    let allSegments: [String]
    if !baseSegments.isEmpty {
      if reqSegments.isEmpty {
        allSegments = baseSegments
      } else if reqSegments[0].lowercased() == baseSegments[0].lowercased() {
        allSegments = reqSegments
      } else {
        allSegments = baseSegments + reqSegments
      }
    } else {
      allSegments = reqSegments
    }

    let normVirtual = allSegments.isEmpty ? "/" : "/\(allSegments.joined(separator: "/"))"
    guard let share = allSegments.first else {
      return (host, port, "", "", "/")
    }
    let relPath = allSegments.count > 1 ? allSegments.dropFirst().joined(separator: "\\") : ""
    return (host, port, share, relPath, normVirtual)
  }

  func buildLocalStreamUrl(mount: TvStorageMount, virtualPath: String, fileNameHint: String? = nil) async -> String {
    registerMount(mount)
    for _ in 0..<25 {
      lock.lock()
      let p = proxyPort
      lock.unlock()
      if p > 0 { break }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return buildLocalStreamUrlSync(mount: mount, virtualPath: virtualPath, fileNameHint: fileNameHint)
  }

  func buildLocalStreamUrlSync(mount: TvStorageMount, virtualPath: String, fileNameHint: String? = nil) -> String {
    registerMount(mount)
    lock.lock()
    let p = proxyPort
    lock.unlock()
    let normPath = TvRemoteStorageClient.normalizePath(virtualPath)
    let rawName = (fileNameHint?.isEmpty == false)
      ? fileNameHint!
      : ((normPath as NSString).lastPathComponent.isEmpty ? "stream.mp4" : (normPath as NSString).lastPathComponent)
    let encName = rawName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "stream.mp4"
    var comps = URLComponents()
    comps.scheme = "http"
    comps.host = "127.0.0.1"
    comps.port = Int(p > 0 ? p : 18089)
    comps.path = "/smb-stream/\(encName)"
    comps.queryItems = [
      URLQueryItem(name: "mount", value: mount.id),
      URLQueryItem(name: "path", value: normPath)
    ]
    return comps.url?.absoluteString ?? "http://127.0.0.1:\(p)/smb-stream"
  }

  private func startProxyServerIfNeeded() {
    lock.lock()
    if let existing = listener {
      if case .ready = existing.state, proxyPort > 0 {
        lock.unlock()
        return
      }
      existing.cancel()
      listener = nil
      proxyPort = 0
    }
    lock.unlock()

    do {
      let params = NWParameters.tcp
      params.allowLocalEndpointReuse = true
      let nwListener = try NWListener(using: params, on: .any)
      nwListener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          if let p = nwListener.port?.rawValue, p > 0 {
            self.lock.lock()
            self.proxyPort = p
            self.lock.unlock()
          }
        case .failed, .cancelled:
          self.lock.lock()
          if self.listener === nwListener {
            self.proxyPort = 0
            self.listener = nil
          }
          self.lock.unlock()
        default:
          break
        }
      }
      nwListener.newConnectionHandler = { [weak self] conn in
        self?.handleProxyClient(conn)
      }
      nwListener.start(queue: proxyQueue)
      lock.lock()
      self.listener = nwListener
      lock.unlock()
    } catch {}
  }

  func handleEnterForeground() {
    startProxyServerIfNeeded()
  }

  private func handleProxyClient(_ client: NWConnection) {
    client.start(queue: proxyQueue)
    client.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, _, err in
      guard let self, err == nil, let data, !data.isEmpty,
            let reqStr = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
        client.cancel()
        return
      }
      Task {
        await self.processProxyHttpRequest(client: client, requestString: reqStr)
      }
    }
  }

  private func processProxyHttpRequest(client: NWConnection, requestString: String) async {
    let lines = requestString.components(separatedBy: "\r\n")
    guard let firstLine = lines.first else {
      client.cancel()
      return
    }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2 else {
      client.cancel()
      return
    }
    let method = parts[0].uppercased()
    let rawUri = String(parts[1])
    guard let comps = URLComponents(string: "http://127.0.0.1\(rawUri)"),
          comps.path.hasPrefix("/smb-stream") else {
      await Self.sendRawHttp(client: client, header: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.cancel()
      return
    }

    let mountId = comps.queryItems?.first(where: { $0.name == "mount" })?.value ?? ""
    let filePath = comps.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
    guard let mount = getRegisteredMount(mountId), !filePath.isEmpty else {
      await Self.sendRawHttp(client: client, header: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.cancel()
      return
    }

    let target = Self.parseSmbTarget(mount: mount, requestedPath: filePath)
    guard !target.host.isEmpty, !target.share.isEmpty, !target.relPath.isEmpty else {
      await Self.sendRawHttp(client: client, header: "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.cancel()
      return
    }

    var rangeHeader: String?
    for line in lines.dropFirst() {
      if line.lowercased().hasPrefix("range:") {
        rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        break
      }
    }

    let cacheKey = "\(mount.id)::\(target.share)::\(target.relPath)"
    let mime = Self.guessMimeType(target.relPath)

    // Fast path: serve HEAD and initial 256 KB header probes directly from RAM cache in 0ms without opening a new SMB connection
    if let cached = cachedSmbHeader(for: cacheKey) {
      let totalSize = cached.totalSize
      var start: Int64 = 0
      var end: Int64 = totalSize > 0 ? (totalSize - 1) : 0
      var isPartial = false
      if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes="), totalSize > 0 {
        let spec = rh.dropFirst(6).split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if let dashIdx = spec.firstIndex(of: "-") {
          let sStr = String(spec[..<dashIdx]).trimmingCharacters(in: .whitespaces)
          let eStr = String(spec[spec.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)
          if sStr.isEmpty, let suffix = Int64(eStr) {
            start = max(0, totalSize - suffix)
            end = totalSize - 1
            isPartial = true
          } else if let sVal = Int64(sStr) {
            start = sVal
            if let eVal = Int64(eStr) {
              end = min(totalSize - 1, eVal)
            } else {
              end = totalSize - 1
            }
            isPartial = true
          }
        }
      }
      if method == "HEAD" || (start >= 0 && end >= start && end < Int64(cached.headerChunk.count)) {
        let contentLength = max(Int64(0), end - start + 1)
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
        var hdr = "\(statusLine)\r\nContent-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
        if isPartial && totalSize > 0 {
          hdr += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        hdr += "Connection: close\r\n\r\n"
        if await Self.sendRawHttp(client: client, header: hdr), method != "HEAD", contentLength > 0 {
          let slice = cached.headerChunk.subdata(in: Int(start)..<(Int(end) + 1))
          _ = await Self.sendRawData(client: client, data: slice)
        }
        client.cancel()
        return
      }
    }

    do {
      let conn = try await TvSmb2Session.connectAndAuthenticate(
        host: target.host,
        port: target.port,
        username: mount.username,
        password: mount.password,
        domainHint: mount.token
      )
      var fileId: Data?
      do {
        try await conn.treeConnect(shareName: target.share)
        let opened = try await conn.openFileForRead(relPath: target.relPath)
        fileId = opened.fileId
        let totalSize = opened.fileSize

        var start: Int64 = 0
        var end: Int64 = totalSize > 0 ? (totalSize - 1) : 0
        var isPartial = false
        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes="), totalSize > 0 {
          let spec = rh.dropFirst(6).split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
          if let dashIdx = spec.firstIndex(of: "-") {
            let sStr = String(spec[..<dashIdx]).trimmingCharacters(in: .whitespaces)
            let eStr = String(spec[spec.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)
            if sStr.isEmpty, let suffix = Int64(eStr) {
              start = max(0, totalSize - suffix)
              end = totalSize - 1
              isPartial = true
            } else if let sVal = Int64(sStr) {
              start = sVal
              if let eVal = Int64(eStr) {
                end = min(totalSize - 1, eVal)
              } else {
                end = totalSize - 1
              }
              isPartial = true
            }
          }
        }

        if totalSize > 0 && (start < 0 || start >= totalSize || start > end) {
          let hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(totalSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          await Self.sendRawHttp(client: client, header: hdr)
          try? await conn.closeFile(fileId: opened.fileId)
          conn.close()
          client.cancel()
          return
        }

        let contentLength: Int64 = totalSize > 0 ? (end - start + 1) : 0
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
        var hdr = "\(statusLine)\r\nContent-Type: \(mime)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLength)\r\n"
        if isPartial && totalSize > 0 {
          hdr += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        hdr += "Connection: close\r\n\r\n"
        let hdrOk = await Self.sendRawHttp(client: client, header: hdr)
        if !hdrOk || method == "HEAD" || contentLength <= 0 {
          try? await conn.closeFile(fileId: opened.fileId)
          conn.close()
          client.cancel()
          return
        }

        var offset = start
        var remaining = contentLength
        let chunkSize = Int64(conn.safeReadChunkSize)
        var capturedHeader = Data()
        let shouldCaptureHeader = (start == 0 && cachedSmbHeader(for: cacheKey) == nil)
        while remaining > 0 {
          let toRead = Int(min(remaining, chunkSize))
          let chunk = try await conn.readFileChunk(fileId: opened.fileId, offset: UInt64(offset), length: UInt32(toRead))
          if chunk.isEmpty { break }
          if shouldCaptureHeader && capturedHeader.count < 262144 {
            let need = min(chunk.count, 262144 - capturedHeader.count)
            capturedHeader.append(chunk.subdata(in: 0..<need))
            if capturedHeader.count >= min(Int(totalSize), 262144) {
              storeSmbHeader(key: cacheKey, totalSize: totalSize, headerChunk: capturedHeader)
            }
          }
          TvNetworkSpeedMonitor.shared.recordDownstreamBytes(chunk.count)
          let sentOk = await Self.sendRawData(client: client, data: chunk)
          if !sentOk { break }
          offset += Int64(chunk.count)
          remaining -= Int64(chunk.count)
        }
        if shouldCaptureHeader && !capturedHeader.isEmpty {
          storeSmbHeader(key: cacheKey, totalSize: totalSize, headerChunk: capturedHeader)
        }
      } catch {}
      if let fid = fileId {
        try? await conn.closeFile(fileId: fid)
      }
      conn.close()
      client.cancel()
    } catch {
      await Self.sendRawHttp(client: client, header: "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.cancel()
    }
  }

  private static func sendRawHttp(client: NWConnection, header: String) async -> Bool {
    await sendRawData(client: client, data: Data(header.utf8))
  }

  private static func sendRawData(client: NWConnection, data: Data) async -> Bool {
    await withCheckedContinuation { cont in
      client.send(content: data, completion: .contentProcessed { err in
        cont.resume(returning: err == nil)
      })
    }
  }

  private static func guessMimeType(_ path: String) -> String {
    let lower = path.lowercased()
    if lower.hasSuffix(".mp4") || lower.hasSuffix(".m4v") { return "video/mp4" }
    if lower.hasSuffix(".mkv") { return "video/x-matroska" }
    if lower.hasSuffix(".mov") { return "video/quicktime" }
    if lower.hasSuffix(".ts") { return "video/mp2t" }
    if lower.hasSuffix(".flv") { return "video/x-flv" }
    if lower.hasSuffix(".avi") { return "video/x-msvideo" }
    if lower.hasSuffix(".mp3") { return "audio/mpeg" }
    if lower.hasSuffix(".flac") { return "audio/flac" }
    if lower.hasSuffix(".wav") { return "audio/wav" }
    if lower.hasSuffix(".m4a") || lower.hasSuffix(".aac") { return "audio/mp4" }
    if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
    if lower.hasSuffix(".png") { return "image/png" }
    return "application/octet-stream"
  }

  // MARK: - Directory Listing & File Operations

  func listSmbDirectory(mount: TvStorageMount, path: String) async throws -> TvFileListing {
    registerMount(mount)
    let target = Self.parseSmbTarget(mount: mount, requestedPath: path)
    guard !target.host.isEmpty else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "请输入有效的 SMB 服务器 IP 或主机名"])
    }

    let conn = try await TvSmb2Session.connectAndAuthenticate(
      host: target.host,
      port: target.port,
      username: mount.username,
      password: mount.password,
      domainHint: mount.token
    )
    defer { conn.close() }

    if target.share.isEmpty {
      let shares = try await conn.enumerateShares()
      let entries = shares.map { shareName in
        TvFileEntry(
          name: shareName,
          path: "/\(shareName)",
          size: 0,
          modTime: "SMB 共享目录",
          isDir: true,
          isMp4: false,
          ext: "",
          mountId: mount.id,
          sourceKind: .smb
        )
      }
      return TvFileListing(path: "/", parent: "", root: "/", entries: entries)
    }

    try await conn.treeConnect(shareName: target.share)
    let rawEntries = try await conn.queryDirectory(relPath: target.relPath)
    var entries: [TvFileEntry] = []
    for item in rawEntries {
      if item.name == "." || item.name == ".." { continue }
      let itemVirtual = TvRemoteStorageClient.joinPath(target.virtualPath, item.name)
      let ext = item.isDir ? "" : ((item.name as NSString).pathExtension.isEmpty ? "" : ".\((item.name as NSString).pathExtension.lowercased())")
      let directUrl = item.isDir ? "" : buildLocalStreamUrlSync(mount: mount, virtualPath: itemVirtual, fileNameHint: item.name)
      entries.append(
        TvFileEntry(
          name: item.name,
          path: itemVirtual,
          size: item.size,
          modTime: item.modTime,
          isDir: item.isDir,
          isMp4: ext == ".mp4",
          ext: ext,
          mountId: mount.id,
          sourceKind: .smb,
          rawDownloadUrl: directUrl
        )
      )
    }
    return TvFileListing(
      path: target.virtualPath,
      parent: TvRemoteStorageClient.parentPath(of: target.virtualPath),
      root: TvRemoteStorageClient.normalizePath(mount.rootPath),
      entries: entries
    )
  }

  func createSmbFolder(mount: TvStorageMount, parentPath: String, name: String) async throws {
    let fullVirtual = TvRemoteStorageClient.joinPath(parentPath, name)
    let target = Self.parseSmbTarget(mount: mount, requestedPath: fullVirtual)
    guard !target.share.isEmpty, !target.relPath.isEmpty else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先进入具体的 SMB 共享目录后再新建文件夹"])
    }
    let conn = try await TvSmb2Session.connectAndAuthenticate(
      host: target.host,
      port: target.port,
      username: mount.username,
      password: mount.password,
      domainHint: mount.token
    )
    defer { conn.close() }
    try await conn.treeConnect(shareName: target.share)
    try await conn.createDirectory(relPath: target.relPath)
  }

  func deleteSmbEntry(mount: TvStorageMount, virtualPath: String, isDir: Bool) async throws {
    let target = Self.parseSmbTarget(mount: mount, requestedPath: virtualPath)
    guard !target.share.isEmpty, !target.relPath.isEmpty else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法删除 SMB 根共享目录"])
    }
    let conn = try await TvSmb2Session.connectAndAuthenticate(
      host: target.host,
      port: target.port,
      username: mount.username,
      password: mount.password,
      domainHint: mount.token
    )
    defer { conn.close() }
    try await conn.treeConnect(shareName: target.share)
    try await conn.deleteEntryRecursive(relPath: target.relPath, isDir: isDir)
  }

  func moveOrCopySmbEntry(
    mount: TvStorageMount,
    srcVirtualPath: String,
    dstVirtualPath: String,
    isMove: Bool
  ) async throws {
    let srcTarget = Self.parseSmbTarget(mount: mount, requestedPath: srcVirtualPath)
    let dstTarget = Self.parseSmbTarget(mount: mount, requestedPath: dstVirtualPath)
    guard !srcTarget.share.isEmpty, !srcTarget.relPath.isEmpty,
          !dstTarget.share.isEmpty, !dstTarget.relPath.isEmpty else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB 路径无效，请确认处于共享目录内"])
    }
    let conn = try await TvSmb2Session.connectAndAuthenticate(
      host: srcTarget.host,
      port: srcTarget.port,
      username: mount.username,
      password: mount.password,
      domainHint: mount.token
    )
    defer { conn.close() }
    try await conn.treeConnect(shareName: srcTarget.share)
    if isMove && srcTarget.share.lowercased() == dstTarget.share.lowercased() {
      try await conn.renameEntry(srcRelPath: srcTarget.relPath, dstRelPath: dstTarget.relPath)
      return
    }
    let openedSrc = try await conn.openFileForRead(relPath: srcTarget.relPath)
    let dstId = try await conn.openFileForWrite(relPath: dstTarget.relPath)
    var offset: Int64 = 0
    let chunkSize = Int64(conn.safeWriteChunkSize)
    while offset < openedSrc.fileSize {
      let toRead = Int(min(chunkSize, openedSrc.fileSize - offset))
      let chunk = try await conn.readFileChunk(fileId: openedSrc.fileId, offset: UInt64(offset), length: UInt32(toRead))
      if chunk.isEmpty { break }
      try await conn.writeFileChunk(fileId: dstId, offset: UInt64(offset), data: chunk)
      offset += Int64(chunk.count)
    }
    try? await conn.closeFile(fileId: openedSrc.fileId)
    try? await conn.closeFile(fileId: dstId)
    if isMove {
      try await conn.deleteEntryRecursive(relPath: srcTarget.relPath, isDir: false)
    }
  }

  func uploadToSmb(
    mount: TvStorageMount,
    targetDir: String,
    fileName: String,
    fileData: Data,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let fullVirtual = TvRemoteStorageClient.joinPath(targetDir, fileName)
    let target = Self.parseSmbTarget(mount: mount, requestedPath: fullVirtual)
    guard !target.share.isEmpty, !target.relPath.isEmpty else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先进入具体的 SMB 共享目录后再上传文件"])
    }
    let conn = try await TvSmb2Session.connectAndAuthenticate(
      host: target.host,
      port: target.port,
      username: mount.username,
      password: mount.password,
      domainHint: mount.token
    )
    defer { conn.close() }
    try await conn.treeConnect(shareName: target.share)
    let fileId = try await conn.openFileForWrite(relPath: target.relPath)
    defer {
      Task { try? await conn.closeFile(fileId: fileId) }
    }
    let totalBytes = Int64(fileData.count)
    let chunkSize = conn.safeWriteChunkSize
    var offset = 0
    while offset < fileData.count {
      let end = min(fileData.count, offset + chunkSize)
      let chunk = fileData.subdata(in: offset..<end)
      try await conn.writeFileChunk(fileId: fileId, offset: UInt64(offset), data: chunk)
      offset = end
      onProgress(Int64(offset), totalBytes)
    }
  }
}

private final class TvSmb2Session: @unchecked Sendable {
  let host: String
  let port: UInt16
  private let conn: NWConnection
  private let queue = DispatchQueue(label: "tv.liuguang.smb2.session", qos: .userInitiated)
  private var rxBuffer = Data()

  private var messageId: UInt64 = 0
  private var sessionId: UInt64 = 0
  private var treeId: UInt32 = 0
  private var serverSecurityMode: UInt16 = 0
  private var maxReadSize: Int = 262144
  private var maxWriteSize: Int = 262144
  private var signingKey: Data?

  var safeReadChunkSize: Int { min(maxReadSize, 262144) }
  var safeWriteChunkSize: Int { min(maxWriteSize, 262144) }

  private init(host: String, port: UInt16, conn: NWConnection) {
    self.host = host
    self.port = port
    self.conn = conn
  }

  static func connectAndAuthenticate(
    host: String,
    port: UInt16,
    username: String,
    password: String,
    domainHint: String
  ) async throws -> TvSmb2Session {
    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 SMB 端口: \(port)"])
    }
    let nwConn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    let session = TvSmb2Session(host: host, port: port, conn: nwConn)
    try await session.startConnection()
    do {
      try await session.negotiate()
      try await session.authenticate(rawUsername: username, password: password, domainHint: domainHint)
      return session
    } catch {
      session.close()
      throw error
    }
  }

  private func startConnection() async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let box = NSLock()
      var resumed = false
      conn.stateUpdateHandler = { state in
        switch state {
        case .ready:
          box.lock()
          if !resumed {
            resumed = true
            box.unlock()
            cont.resume()
          } else {
            box.unlock()
          }
        case .failed(let err):
          box.lock()
          if !resumed {
            resumed = true
            box.unlock()
            cont.resume(throwing: err)
          } else {
            box.unlock()
          }
        case .cancelled:
          box.lock()
          if !resumed {
            resumed = true
            box.unlock()
            cont.resume(throwing: NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB 连接已取消"]))
          } else {
            box.unlock()
          }
        default:
          break
        }
      }
      conn.start(queue: queue)
    }
  }

  func close() {
    conn.cancel()
  }

  private func sendAndReceive(
    command: UInt16,
    body: Data,
    flags: UInt32 = 0,
    creditCharge: UInt16 = 1,
    allowMoreProcessing: Bool = false,
    allowNoMoreFiles: Bool = false
  ) async throws -> Data {
    let effCharge: UInt16 = command == 0 ? 0 : max(1, creditCharge)
    let msgId = messageId
    // MS-SMB2 3.2.4.1.4: multi-credit requests consume `CreditCharge` consecutive sequence numbers
    messageId &+= UInt64(max(1, effCharge))

    var packet = Data(count: 64 + body.count)
    packet[0] = 0xFE
    packet[1] = 0x53
    packet[2] = 0x4D
    packet[3] = 0x42
    packet.setLE16(at: 4, 64)
    packet.setLE16(at: 6, effCharge)
    packet.setLE32(at: 8, 0)
    packet.setLE16(at: 12, command)
    packet.setLE16(at: 14, max(128, effCharge))
    let shouldSign = signingKey != nil && command != 0 && command != 1 && ((serverSecurityMode & 0x03) != 0)
    let effFlags = shouldSign ? (flags | 0x00000008) : flags
    packet.setLE32(at: 16, effFlags)
    packet.setLE32(at: 20, 0)
    packet.setLE64(at: 24, msgId)
    packet.setLE32(at: 32, 0xFEFF)
    packet.setLE32(at: 36, treeId)
    packet.setLE64(at: 40, sessionId)
    packet.replaceSubrange(64..<(64 + body.count), with: body)

    if shouldSign, let key = signingKey {
      let mac = HMAC<SHA256>.authenticationCode(for: packet, using: SymmetricKey(data: key))
      let sig = Data(mac.prefix(16))
      packet.replaceSubrange(48..<64, with: sig)
    }

    var frame = Data(count: 4 + packet.count)
    let len = packet.count
    frame[0] = 0x00
    frame[1] = UInt8((len >> 16) & 0xFF)
    frame[2] = UInt8((len >> 8) & 0xFF)
    frame[3] = UInt8(len & 0xFF)
    frame.replaceSubrange(4..<(4 + len), with: packet)

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      conn.send(content: frame, completion: .contentProcessed { err in
        if let err {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
      })
    }

    while true {
      let resp = try await readOnePacket()
      guard resp.count >= 64 else {
        throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB2 响应包长度不足"])
      }
      let status = resp.getLE32(at: 8)
      let respFlags = resp.getLE32(at: 16)
      if status == 0x00000103 && (respFlags & 0x00000002) != 0 {
        continue
      }
      let rSess = resp.getLE64(at: 40)
      if rSess != 0 { sessionId = rSess }
      let rTree = resp.getLE32(at: 36)
      if rTree != 0 && command == 0x0003 { treeId = rTree }

      if status == 0x00000000
          || (allowMoreProcessing && status == 0xC0000016)
          || (allowNoMoreFiles && (status == 0x80000006 || status == 0x00000107)) {
        return resp
      }
      throw NSError(domain: "TvSMB", code: Int(status), userInfo: [NSLocalizedDescriptionKey: Self.formatNtStatus(status, command: command)])
    }
  }

  private func readOnePacket() async throws -> Data {
    while true {
      if rxBuffer.count >= 4 {
        let b1 = Int(rxBuffer[rxBuffer.startIndex + 1])
        let b2 = Int(rxBuffer[rxBuffer.startIndex + 2])
        let b3 = Int(rxBuffer[rxBuffer.startIndex + 3])
        let pktLen = (b1 << 16) | (b2 << 8) | b3
        if rxBuffer.count >= 4 + pktLen {
          let start = rxBuffer.startIndex + 4
          let end = start + pktLen
          let pkt = Data(rxBuffer[start..<end])
          rxBuffer.removeSubrange(rxBuffer.startIndex..<end)
          return pkt
        }
      }
      let chunk = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { data, _, _, err in
          if let err {
            cont.resume(throwing: err)
          } else if let data, !data.isEmpty {
            cont.resume(returning: data)
          } else {
            cont.resume(throwing: NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB 服务器已断开连接"]))
          }
        }
      }
      rxBuffer.append(chunk)
    }
  }

  private func negotiate() async throws {
    var body = Data(count: 40)
    body.setLE16(at: 0, 36)
    body.setLE16(at: 2, 2)
    body.setLE16(at: 4, 0x0001)
    // Advertise SMB2_GLOBAL_CAP_LARGE_MTU (0x00000004) for 256 KB multi-credit reads
    body.setLE32(at: 8, 0x00000004)
    for i in 0..<16 {
      body[12 + i] = UInt8((i * 19 + 0x37) & 0xFF)
    }
    body.setLE16(at: 36, 0x0202)
    body.setLE16(at: 38, 0x0210)

    let resp = try await sendAndReceive(command: 0x0000, body: body)
    if resp.count >= 64 + 48 {
      let dialect = resp.getLE16(at: 64 + 4)
      serverSecurityMode = resp.getLE16(at: 64 + 2)
      let serverCaps = resp.getLE32(at: 64 + 24)
      let supportsLargeMtu = dialect >= 0x0210 && (serverCaps & 0x00000004) != 0
      let capLimit = supportsLargeMtu ? 262144 : 65536
      let maxR = Int(resp.getLE32(at: 64 + 40))
      let maxW = Int(resp.getLE32(at: 64 + 44))
      maxReadSize = maxR >= 4096 ? min(maxR, capLimit) : 65536
      maxWriteSize = maxW >= 4096 ? min(maxW, capLimit) : 65536
    }
  }

  private func authenticate(rawUsername: String, password: String, domainHint: String) async throws {
    var user = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
    var domain = domainHint.trimmingCharacters(in: .whitespacesAndNewlines)
    if let backIdx = user.firstIndex(of: "\\") {
      if domain.isEmpty { domain = String(user[..<backIdx]) }
      user = String(user[user.index(after: backIdx)...])
    } else if let atIdx = user.firstIndex(of: "@") {
      if domain.isEmpty { domain = String(user[user.index(after: atIdx)...]) }
      user = String(user[..<atIdx])
    }

    do {
      try await performNtlmSessionSetup(user: user, password: password, domain: domain)
    } catch {
      if user.isEmpty && password.isEmpty {
        sessionId = 0
        signingKey = nil
        try await performNtlmSessionSetup(user: "guest", password: "", domain: domain)
        return
      }
      throw error
    }
  }

  private func performNtlmSessionSetup(user: String, password: String, domain: String) async throws {
    let type1 = TvNtlmHelper.buildType1Message()
    let secOut1 = TvNtlmHelper.wrapSpnegoInit(type1)
    let resp1 = try await sendAndReceive(command: 0x0001, body: buildSessionSetupBody(secOut1), allowMoreProcessing: true)
    if resp1.getLE32(at: 8) == 0x00000000 { return }

    let secOff = Int(resp1.getLE16(at: 64 + 4))
    let secLen = Int(resp1.getLE16(at: 64 + 6))
    guard secLen >= 8, secOff + secLen <= resp1.count else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB2 NTLM 质询包无效"])
    }
    let serverSec = resp1.subdata(in: secOff..<(secOff + secLen))
    let usedSpnego = !serverSec.isEmpty && serverSec[0] == 0xA1
    let chall = try TvNtlmHelper.extractType2Challenge(serverSec)

    let auth = TvNtlmHelper.buildType3Message(
      username: user,
      password: password,
      domain: domain,
      serverChallenge: chall.serverChallenge,
      targetInfo: chall.targetInfo,
      negotiateFlags: chall.flags
    )
    let secOut3 = usedSpnego ? TvNtlmHelper.wrapSpnegoResp(auth.type3) : auth.type3
    _ = try await sendAndReceive(command: 0x0001, body: buildSessionSetupBody(secOut3))
    if !user.isEmpty && !password.isEmpty {
      signingKey = auth.sessionBaseKey
    }
  }

  private func buildSessionSetupBody(_ secBuf: Data) -> Data {
    var out = Data(count: 24 + secBuf.count)
    out.setLE16(at: 0, 25)
    out[2] = 0
    out[3] = 0x01
    out.setLE16(at: 12, 64 + 24)
    out.setLE16(at: 14, UInt16(secBuf.count))
    out.replaceSubrange(24..<(24 + secBuf.count), with: secBuf)
    return out
  }

  func treeConnect(shareName: String) async throws {
    let unc = "\\\\\(host)\\\(shareName)"
    let pathBytes = unc.utf16LEData
    var body = Data(count: 8 + pathBytes.count)
    body.setLE16(at: 0, 9)
    body.setLE16(at: 4, 64 + 8)
    body.setLE16(at: 6, UInt16(pathBytes.count))
    body.replaceSubrange(8..<(8 + pathBytes.count), with: pathBytes)
    _ = try await sendAndReceive(command: 0x0003, body: body)
  }

  func enumerateShares() async throws -> [String] {
    try await treeConnect(shareName: "IPC$")
    let pipe = try await createRaw(
      path: "srvsvc",
      desiredAccess: 0x0012019F,
      fileAttributes: 0,
      shareAccess: 0x07,
      createDisposition: 1,
      createOptions: 0
    )
    defer {
      Task { try? await closeFile(fileId: pipe.fileId) }
    }
    let bindPkt = Data([
      0x05, 0x00, 0x0B, 0x03, 0x10, 0x00, 0x00, 0x00,
      0x48, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
      0xB8, 0x10, 0xB8, 0x10, 0x00, 0x00, 0x00, 0x00,
      0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
      0xC8, 0x4F, 0x32, 0x4B, 0x70, 0x16, 0xD3, 0x01,
      0x12, 0x78, 0x5A, 0x47, 0xBF, 0x6E, 0xE1, 0x88,
      0x03, 0x00, 0x00, 0x00,
      0x04, 0x5D, 0x88, 0x8A, 0xEB, 0x1C, 0xC9, 0x11,
      0x9F, 0xE8, 0x08, 0x00, 0x2B, 0x10, 0x48, 0x60,
      0x02, 0x00, 0x00, 0x00
    ])
    try await writeFileChunk(fileId: pipe.fileId, offset: 0, data: bindPkt)
    let bindAck = try await readFileChunk(fileId: pipe.fileId, offset: 0, length: 4096)
    guard bindAck.count >= 24, bindAck[2] == 0x0C else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB SRVSVC 共享枚举失败，请直接填写共享目录名（如 /Movies）"])
    }

    let serverUnc = "\\\\\(host)\0"
    let uncBytes = serverUnc.utf16LEData
    let charCount = UInt32(serverUnc.utf16.count)
    var stub = Data()
    func addU32(_ v: UInt32) {
      var le = v.littleEndian
      stub.append(Data(bytes: &le, count: 4))
    }
    addU32(0x00020000)
    addU32(charCount)
    addU32(0)
    addU32(charCount)
    stub.append(uncBytes)
    while (stub.count % 4) != 0 { stub.append(0) }
    addU32(1)
    addU32(1)
    addU32(0x00020004)
    addU32(0)
    addU32(0)
    addU32(0xFFFFFFFF)
    addU32(0x00020008)
    addU32(0)

    var rpcReq = Data(count: 24 + stub.count)
    rpcReq[0] = 5
    rpcReq[1] = 0
    rpcReq[2] = 0
    rpcReq[3] = 0x03
    rpcReq.setLE32(at: 4, 0x10)
    rpcReq.setLE16(at: 8, UInt16(rpcReq.count))
    rpcReq.setLE16(at: 10, 0)
    rpcReq.setLE32(at: 12, 2)
    rpcReq.setLE32(at: 16, UInt32(stub.count))
    rpcReq.setLE16(at: 20, 0)
    rpcReq.setLE16(at: 22, 15)
    rpcReq.replaceSubrange(24..<(24 + stub.count), with: stub)

    try await writeFileChunk(fileId: pipe.fileId, offset: 0, data: rpcReq)
    var rpcStubOut = Data()
    while true {
      let frag = try await readFileChunk(fileId: pipe.fileId, offset: 0, length: 16384)
      guard frag.count >= 24, frag[2] == 0x02 else { break }
      let flags = frag[3]
      let fragLen = min(frag.count, Int(frag.getLE16(at: 8)))
      if fragLen > 24 {
        rpcStubOut.append(frag.subdata(in: 24..<fragLen))
      }
      if (flags & 0x02) != 0 { break }
    }
    return Self.parseNetrShareEnumLevel1(rpcStubOut)
  }

  private static func parseNetrShareEnumLevel1(_ stub: Data) -> [String] {
    guard stub.count >= 24 else { return [] }
    let entriesRead = Int(stub.getLE32(at: 12))
    let arrayPtr = stub.getLE32(at: 16)
    guard entriesRead > 0, arrayPtr != 0, entriesRead <= 2048 else { return [] }
    var pos = 24
    guard pos + entriesRead * 12 <= stub.count else { return [] }

    var headers: [(namePtr: UInt32, type: UInt32, remarkPtr: UInt32)] = []
    for _ in 0..<entriesRead {
      headers.append((stub.getLE32(at: pos), stub.getLE32(at: pos + 4), stub.getLE32(at: pos + 8)))
      pos += 12
    }

    func readNdrString() -> String {
      while (pos % 4) != 0 && pos < stub.count { pos += 1 }
      guard pos + 12 <= stub.count else { return "" }
      let actualCount = Int(stub.getLE32(at: pos + 8))
      pos += 12
      let byteLen = actualCount * 2
      guard byteLen > 0, pos + byteLen <= stub.count else {
        pos = min(stub.count, pos + max(0, byteLen))
        return ""
      }
      let strData = stub.subdata(in: pos..<(pos + byteLen))
      pos += byteLen
      while (pos % 4) != 0 && pos < stub.count { pos += 1 }
      var s = String(data: strData, encoding: .utf16LittleEndian) ?? ""
      if s.hasSuffix("\0") { s.removeLast() }
      return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var shares: [String] = []
    for h in headers {
      let name = h.namePtr != 0 ? readNdrString() : ""
      if h.remarkPtr != 0 { _ = readNdrString() }
      if !name.isEmpty && (h.type & 0x03) == 0 && !name.hasSuffix("$") {
        shares.append(name)
      }
    }
    return shares
  }

  func queryDirectory(relPath: String) async throws -> [(name: String, size: Int64, modTime: String, isDir: Bool)] {
    let cleanRel = relPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    let opened = try await createRaw(
      path: cleanRel,
      desiredAccess: 0x00120089,
      fileAttributes: 0x00000010,
      shareAccess: 0x00000007,
      createDisposition: 1,
      createOptions: 0x00000001
    )
    defer {
      Task { try? await closeFile(fileId: opened.fileId) }
    }
    var entries: [(name: String, size: Int64, modTime: String, isDir: Bool)] = []
    var firstCall = true
    let patternBytes = "*".utf16LEData

    while true {
      var body = Data(count: 32 + patternBytes.count)
      body.setLE16(at: 0, 33)
      body[2] = 0x25
      body[3] = firstCall ? 0x01 : 0x00
      body.replaceSubrange(8..<24, with: opened.fileId)
      body.setLE16(at: 24, 64 + 32)
      body.setLE16(at: 26, UInt16(patternBytes.count))
      body.setLE32(at: 28, 65536)
      body.replaceSubrange(32..<(32 + patternBytes.count), with: patternBytes)
      firstCall = false

      let resp = try await sendAndReceive(command: 0x000E, body: body, allowNoMoreFiles: true)
      if resp.getLE32(at: 8) == 0x80000006 || resp.count < 64 + 8 { break }
      let outOff = Int(resp.getLE16(at: 64 + 2))
      let outLen = Int(resp.getLE32(at: 64 + 4))
      guard outLen > 0, outOff + outLen <= resp.count else { break }

      let dirBuf = resp.subdata(in: outOff..<(outOff + outLen))
      var offset = 0
      while offset + 104 <= dirBuf.count {
        let nextOff = Int(dirBuf.getLE32(at: offset))
        let lastWrite = dirBuf.getLE64(at: offset + 16)
        let eof = Int64(bitPattern: dirBuf.getLE64(at: offset + 40))
        let attr = dirBuf.getLE32(at: offset + 56)
        let nameLen = Int(dirBuf.getLE32(at: offset + 60))
        if nameLen > 0 && offset + 104 + nameLen <= dirBuf.count {
          let nameData = dirBuf.subdata(in: (offset + 104)..<(offset + 104 + nameLen))
          let name = String(data: nameData, encoding: .utf16LittleEndian) ?? ""
          let isDir = (attr & 0x00000010) != 0
          entries.append((name: name, size: max(0, eof), modTime: Self.formatFileTime(lastWrite), isDir: isDir))
        }
        if nextOff == 0 { break }
        offset += nextOff
      }
    }
    return entries
  }

  private static func formatFileTime(_ ft: UInt64) -> String {
    guard ft > 116444736000000000 else { return "" }
    let unixSec = TimeInterval((ft / 10_000_000) - 11644473600)
    let dt = Date(timeIntervalSince1970: unixSec)
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd HH:mm"
    return fmt.string(from: dt)
  }

  func openFileForRead(relPath: String) async throws -> (fileId: Data, fileSize: Int64, isDir: Bool) {
    let cleanRel = relPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    return try await createRaw(
      path: cleanRel,
      desiredAccess: 0x00120089,
      fileAttributes: 0x00000080,
      shareAccess: 0x00000007,
      createDisposition: 1,
      createOptions: 0x00000040
    )
  }

  func openFileForWrite(relPath: String) async throws -> Data {
    let cleanRel = relPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    let res = try await createRaw(
      path: cleanRel,
      desiredAccess: 0x00120196,
      fileAttributes: 0x00000080,
      shareAccess: 0x00000007,
      createDisposition: 5,
      createOptions: 0x00000040
    )
    return res.fileId
  }

  func createDirectory(relPath: String) async throws {
    let cleanRel = relPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    let res = try await createRaw(
      path: cleanRel,
      desiredAccess: 0x00120089,
      fileAttributes: 0x00000010,
      shareAccess: 0x00000007,
      createDisposition: 2,
      createOptions: 0x00000001
    )
    try await closeFile(fileId: res.fileId)
  }

  func deleteEntryRecursive(relPath: String, isDir: Bool) async throws {
    let cleanRel = relPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    if isDir {
      let children = try await queryDirectory(relPath: cleanRel)
      for child in children where child.name != "." && child.name != ".." {
        try await deleteEntryRecursive(relPath: "\(cleanRel)\\\(child.name)", isDir: child.isDir)
      }
    }
    let opened = try await createRaw(
      path: cleanRel,
      desiredAccess: 0x00010080,
      fileAttributes: isDir ? 0x00000010 : 0x00000080,
      shareAccess: 0x00000007,
      createDisposition: 1,
      createOptions: isDir ? 0x00000001 : 0x00000040
    )
    try await setInfo(fileId: opened.fileId, fileInfoClass: 0x0D, infoBuffer: Data([1]))
    try await closeFile(fileId: opened.fileId)
  }

  func renameEntry(srcRelPath: String, dstRelPath: String) async throws {
    let cleanSrc = srcRelPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    let cleanDst = dstRelPath.replacingOccurrences(of: "/", with: "\\").trimmingCharacters(in: CharacterSet(charactersIn: "\\"))
    let opened = try await createRaw(
      path: cleanSrc,
      desiredAccess: 0x00110080,
      fileAttributes: 0,
      shareAccess: 0x00000007,
      createDisposition: 1,
      createOptions: 0
    )
    let dstBytes = cleanDst.utf16LEData
    var infoBuf = Data(count: 20 + dstBytes.count)
    infoBuf[0] = 1
    infoBuf.setLE32(at: 16, UInt32(dstBytes.count))
    infoBuf.replaceSubrange(20..<(20 + dstBytes.count), with: dstBytes)
    try await setInfo(fileId: opened.fileId, fileInfoClass: 0x0A, infoBuffer: infoBuf)
    try await closeFile(fileId: opened.fileId)
  }

  private func setInfo(fileId: Data, fileInfoClass: UInt8, infoBuffer: Data) async throws {
    var body = Data(count: 32 + infoBuffer.count)
    body.setLE16(at: 0, 33)
    body[2] = 0x01
    body[3] = fileInfoClass
    body.setLE32(at: 4, UInt32(infoBuffer.count))
    body.setLE16(at: 8, 64 + 32)
    body.replaceSubrange(16..<32, with: fileId)
    body.replaceSubrange(32..<(32 + infoBuffer.count), with: infoBuffer)
    _ = try await sendAndReceive(command: 0x0011, body: body)
  }

  private func createRaw(
    path: String,
    desiredAccess: UInt32,
    fileAttributes: UInt32,
    shareAccess: UInt32,
    createDisposition: UInt32,
    createOptions: UInt32
  ) async throws -> (fileId: Data, fileSize: Int64, isDir: Bool) {
    let nameBytes = path.isEmpty ? Data() : path.utf16LEData
    let bufBytes = nameBytes.isEmpty ? Data([0]) : nameBytes
    var body = Data(count: 56 + bufBytes.count)
    body.setLE16(at: 0, 57)
    body.setLE32(at: 4, 2)
    body.setLE32(at: 24, desiredAccess)
    body.setLE32(at: 28, fileAttributes)
    body.setLE32(at: 32, shareAccess)
    body.setLE32(at: 36, createDisposition)
    body.setLE32(at: 40, createOptions)
    body.setLE16(at: 44, 64 + 56)
    body.setLE16(at: 46, UInt16(nameBytes.count))
    body.replaceSubrange(56..<(56 + bufBytes.count), with: bufBytes)

    let resp = try await sendAndReceive(command: 0x0005, body: body)
    guard resp.count >= 64 + 80 else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "SMB2_CREATE 响应异常"])
    }
    let eof = Int64(bitPattern: resp.getLE64(at: 64 + 48))
    let attr = resp.getLE32(at: 64 + 56)
    let fileId = resp.subdata(in: (64 + 64)..<(64 + 80))
    return (fileId: fileId, fileSize: max(0, eof), isDir: (attr & 0x00000010) != 0)
  }

  func readFileChunk(fileId: Data, offset: UInt64, length: UInt32) async throws -> Data {
    var body = Data(count: 49)
    body.setLE16(at: 0, 49)
    body[2] = 0x50
    body.setLE32(at: 4, length)
    body.setLE64(at: 8, offset)
    body.replaceSubrange(16..<32, with: fileId)

    let charge = UInt16(max(1, (Int(length) - 1) / 65536 + 1))
    let resp = try await sendAndReceive(command: 0x0008, body: body, creditCharge: charge, allowNoMoreFiles: true)
    if resp.getLE32(at: 8) == 0x00000107 || resp.count < 64 + 16 {
      return Data()
    }
    let dataOff = Int(resp[64 + 2])
    let dataLen = Int(resp.getLE32(at: 64 + 4))
    guard dataLen > 0, dataOff + dataLen <= resp.count else { return Data() }
    return resp.subdata(in: dataOff..<(dataOff + dataLen))
  }

  func writeFileChunk(fileId: Data, offset: UInt64, data: Data) async throws {
    var body = Data(count: 48 + data.count)
    body.setLE16(at: 0, 49)
    body.setLE16(at: 2, 64 + 48)
    body.setLE32(at: 4, UInt32(data.count))
    body.setLE64(at: 8, offset)
    body.replaceSubrange(16..<32, with: fileId)
    body.replaceSubrange(48..<(48 + data.count), with: data)
    let charge = UInt16(max(1, (max(1, data.count) - 1) / 65536 + 1))
    _ = try await sendAndReceive(command: 0x0009, body: body, creditCharge: charge)
  }

  func closeFile(fileId: Data) async throws {
    var body = Data(count: 24)
    body.setLE16(at: 0, 24)
    body.replaceSubrange(8..<24, with: fileId)
    _ = try await sendAndReceive(command: 0x0006, body: body)
  }

  private static func formatNtStatus(_ status: UInt32, command: UInt16) -> String {
    let hex = String(format: "0x%08X", status)
    switch status {
    case 0xC000006D, 0xC000006A, 0xC000006E:
      return "SMB 账号或密码错误 (\(hex))"
    case 0xC0000022:
      return "SMB 权限不足：拒绝访问 (\(hex))"
    case 0xC00000CC:
      return "SMB 共享目录名不存在，请检查共享路径 (\(hex))"
    case 0xC0000034, 0xC000003A:
      return "SMB 指定的文件或目录不存在 (\(hex))"
    default:
      return "SMB 请求失败 (命令 \(command), 状态 \(hex))"
    }
  }
}

private enum TvNtlmHelper {
  static let ntlmSig = Data([0x4E, 0x54, 0x4C, 0x4D, 0x53, 0x53, 0x50, 0x00])
  static let defaultFlags: UInt32 = 0xA0088215

  static func buildType1Message() -> Data {
    var out = Data(count: 32)
    out.replaceSubrange(0..<8, with: ntlmSig)
    out.setLE32(at: 8, 1)
    out.setLE32(at: 12, defaultFlags)
    return out
  }

  static func extractType2Challenge(_ secBuf: Data) throws -> (serverChallenge: Data, targetInfo: Data, flags: UInt32) {
    guard let range = secBuf.range(of: ntlmSig),
          range.lowerBound + 32 <= secBuf.count else {
      throw NSError(domain: "TvSMB", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到 NTLMSSP 质询头"])
    }
    let msg = secBuf.subdata(in: range.lowerBound..<secBuf.count)
    let flags = msg.getLE32(at: 20)
    let serverChallenge = msg.subdata(in: 24..<32)
    var targetInfo = Data()
    if msg.count >= 48 {
      let tiLen = Int(msg.getLE16(at: 40))
      let tiOff = Int(msg.getLE32(at: 44))
      if tiLen > 0, tiOff >= 48, tiOff + tiLen <= msg.count {
        targetInfo = msg.subdata(in: tiOff..<(tiOff + tiLen))
      }
    }
    return (serverChallenge, targetInfo, flags)
  }

  static func buildType3Message(
    username: String,
    password: String,
    domain: String,
    serverChallenge: Data,
    targetInfo: Data,
    negotiateFlags: UInt32
  ) -> (type3: Data, sessionBaseKey: Data) {
    let flags = (negotiateFlags & ~UInt32(0x40000000)) | 0x00088205
    let isAnonymous = username.isEmpty && password.isEmpty

    let ntChallengeResp: Data
    let lmChallengeResp: Data
    let sessionBaseKey: Data

    if isAnonymous {
      ntChallengeResp = Data()
      lmChallengeResp = Data([0])
      sessionBaseKey = Data(count: 16)
    } else {
      let ntHash = md4(password.utf16LEData)
      let userDomData = "\(username.uppercased())\(domain)".utf16LEData
      let ntlmv2Key = hmacMd5(key: ntHash, data: userDomData)

      var clientChallenge = Data(count: 8)
      for i in 0..<8 { clientChallenge[i] = UInt8.random(in: 0...255) }

      let unixMs = UInt64(Date().timeIntervalSince1970 * 1000)
      let filetime = (unixMs + 11644473600000) * 10000
      let effTi = targetInfo.isEmpty ? Data([0, 0, 0, 0]) : targetInfo

      var blob = Data(count: 28 + effTi.count + 4)
      blob[0] = 0x01
      blob[1] = 0x01
      blob.setLE64(at: 8, filetime)
      blob.replaceSubrange(16..<24, with: clientChallenge)
      blob.replaceSubrange(28..<(28 + effTi.count), with: effTi)

      var challAndBlob = Data(serverChallenge)
      challAndBlob.append(blob)
      let ntProofStr = hmacMd5(key: ntlmv2Key, data: challAndBlob)

      var ntResp = Data(ntProofStr)
      ntResp.append(blob)
      ntChallengeResp = ntResp

      var challAndClient = Data(serverChallenge)
      challAndClient.append(clientChallenge)
      var lmResp = hmacMd5(key: ntlmv2Key, data: challAndClient)
      lmResp.append(clientChallenge)
      lmChallengeResp = lmResp

      sessionBaseKey = hmacMd5(key: ntlmv2Key, data: ntProofStr)
    }

    let domainBytes = domain.utf16LEData
    let userBytes = username.utf16LEData
    let wsBytes = "APPLETV".utf16LEData

    let headerLen = 64
    let domOff = headerLen
    let userOff = domOff + domainBytes.count
    let wsOff = userOff + userBytes.count
    let lmOff = wsOff + wsBytes.count
    let ntOff = lmOff + lmChallengeResp.count
    let skOff = ntOff + ntChallengeResp.count

    var out = Data(count: skOff)
    out.replaceSubrange(0..<8, with: ntlmSig)
    out.setLE32(at: 8, 3)

    func setSec(_ fieldOff: Int, _ len: Int, _ off: Int) {
      out.setLE16(at: fieldOff, UInt16(len))
      out.setLE16(at: fieldOff + 2, UInt16(len))
      out.setLE32(at: fieldOff + 4, UInt32(off))
    }

    setSec(12, lmChallengeResp.count, lmOff)
    setSec(20, ntChallengeResp.count, ntOff)
    setSec(28, domainBytes.count, domOff)
    setSec(36, userBytes.count, userOff)
    setSec(44, wsBytes.count, wsOff)
    setSec(52, 0, skOff)
    out.setLE32(at: 60, flags)

    out.replaceSubrange(domOff..<userOff, with: domainBytes)
    out.replaceSubrange(userOff..<wsOff, with: userBytes)
    out.replaceSubrange(wsOff..<lmOff, with: wsBytes)
    out.replaceSubrange(lmOff..<ntOff, with: lmChallengeResp)
    out.replaceSubrange(ntOff..<skOff, with: ntChallengeResp)

    return (out, sessionBaseKey)
  }

  private static func asn1Wrap(_ tag: UInt8, _ content: Data) -> Data {
    var out = Data([tag])
    let len = content.count
    if len < 0x80 {
      out.append(UInt8(len))
    } else if len <= 0xFF {
      out.append(contentsOf: [0x81, UInt8(len)])
    } else {
      out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
    }
    out.append(content)
    return out
  }

  static func wrapSpnegoInit(_ type1: Data) -> Data {
    let ntlmOid = Data([0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A])
    let spnegoOid = Data([0x06, 0x06, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x02])
    let mechTypes = asn1Wrap(0xA0, asn1Wrap(0x30, ntlmOid))
    let mechToken = asn1Wrap(0xA2, asn1Wrap(0x04, type1))
    var seqContent = Data(mechTypes)
    seqContent.append(mechToken)
    let negInit = asn1Wrap(0xA0, asn1Wrap(0x30, seqContent))
    var appContent = Data(spnegoOid)
    appContent.append(negInit)
    return asn1Wrap(0x60, appContent)
  }

  static func wrapSpnegoResp(_ type3: Data) -> Data {
    let respTok = asn1Wrap(0xA2, asn1Wrap(0x04, type3))
    return asn1Wrap(0xA1, asn1Wrap(0x30, respTok))
  }

  static func hmacMd5(key: Data, data: Data) -> Data {
    let mac = HMAC<Insecure.MD5>.authenticationCode(for: data, using: SymmetricKey(data: key))
    return Data(mac)
  }

  /// Pure Swift RFC 1320 MD4 implementation
  static func md4(_ input: Data) -> Data {
    let origBitLen = UInt64(input.count * 8)
    let padLen = (56 - ((input.count + 1) % 64) + 64) % 64
    var padded = Data(count: input.count + 1 + padLen + 8)
    padded.replaceSubrange(0..<input.count, with: input)
    padded[input.count] = 0x80
    padded.setLE64(at: padded.count - 8, origBitLen)

    var a: UInt32 = 0x67452301
    var b: UInt32 = 0xEFCDAB89
    var c: UInt32 = 0x98BADCFE
    var d: UInt32 = 0x10325476

    func rotl(_ x: UInt32, _ s: UInt32) -> UInt32 { (x << s) | (x >> (32 - s)) }
    func f(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (~x & z) }
    func g(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (x & z) | (y & z) }
    func h(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { x ^ y ^ z }

    var x = [UInt32](repeating: 0, count: 16)
    for offset in stride(from: 0, to: padded.count, by: 64) {
      for i in 0..<16 {
        x[i] = padded.getLE32(at: offset + i * 4)
      }
      let aa = a, bb = b, cc = c, dd = d

      let r1s: [UInt32] = [3, 7, 11, 19]
      for i in 0..<16 {
        let t = a &+ f(b, c, d) &+ x[i]
        a = d; d = c; c = b; b = rotl(t, r1s[i % 4])
      }

      let r2k = [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]
      let r2s: [UInt32] = [3, 5, 9, 13]
      for i in 0..<16 {
        let t = a &+ g(b, c, d) &+ x[r2k[i]] &+ 0x5A827999
        a = d; d = c; c = b; b = rotl(t, r2s[i % 4])
      }

      let r3k = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]
      let r3s: [UInt32] = [3, 9, 11, 15]
      for i in 0..<16 {
        let t = a &+ h(b, c, d) &+ x[r3k[i]] &+ 0x6ED9EBA1
        a = d; d = c; c = b; b = rotl(t, r3s[i % 4])
      }

      a = a &+ aa
      b = b &+ bb
      c = c &+ cc
      d = d &+ dd
    }

    var out = Data(count: 16)
    out.setLE32(at: 0, a)
    out.setLE32(at: 4, b)
    out.setLE32(at: 8, c)
    out.setLE32(at: 12, d)
    return out
  }
}

private extension String {
  var utf16LEData: Data {
    self.data(using: .utf16LittleEndian) ?? Data()
  }
}

private extension Data {
  mutating func setLE16(at offset: Int, _ val: UInt16) {
    self[offset] = UInt8(val & 0xFF)
    self[offset + 1] = UInt8((val >> 8) & 0xFF)
  }

  mutating func setLE32(at offset: Int, _ val: UInt32) {
    self[offset] = UInt8(val & 0xFF)
    self[offset + 1] = UInt8((val >> 8) & 0xFF)
    self[offset + 2] = UInt8((val >> 16) & 0xFF)
    self[offset + 3] = UInt8((val >> 24) & 0xFF)
  }

  mutating func setLE64(at offset: Int, _ val: UInt64) {
    for i in 0..<8 {
      self[offset + i] = UInt8((val >> (i * 8)) & 0xFF)
    }
  }

  func getLE16(at offset: Int) -> UInt16 {
    let i0 = self.startIndex + offset
    return UInt16(self[i0]) | (UInt16(self[i0 + 1]) << 8)
  }

  func getLE32(at offset: Int) -> UInt32 {
    let i0 = self.startIndex + offset
    return UInt32(self[i0])
      | (UInt32(self[i0 + 1]) << 8)
      | (UInt32(self[i0 + 2]) << 16)
      | (UInt32(self[i0 + 3]) << 24)
  }

  func getLE64(at offset: Int) -> UInt64 {
    let i0 = self.startIndex + offset
    var res: UInt64 = 0
    for i in 0..<8 {
      res |= (UInt64(self[i0 + i]) << (i * 8))
    }
    return res
  }
}


// MARK: - Open Online Music Streaming Sources Service (1:1 Parity with OpenMusicSourcesService in Dart)

final class TvOpenMusicSourcesService: @unchecked Sendable {
  static let shared = TvOpenMusicSourcesService()

  static let prefCustomSourcesKey = "m3u8_custom_open_music_sources_v1"
  static let defaultUserAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

  static let jooxHkHeaders: [String: String] = [
    "Referer": "https://www.joox.com/",
    "Origin": "https://www.joox.com",
    "X-Forwarded-For": "203.198.7.66"
  ]

  static let builtInSources: [TvOpenMusicSourceConfig] = [
    TvOpenMusicSourceConfig(
      id: "online_gd_joox",
      name: "JOOX 无损音源",
      subtitle: "支持 2000k FLAC 无损直连 · JOOX 港台热榜 · 同步歌词 · 高清封面",
      badge: "FLAC 无损",
      sourceProtocol: .gdStudio,
      baseUrl: "https://music-api.gdstudio.xyz/api.php",
      serverParam: "joox",
      categories: [
        TvOpenMusicCategory(id: "周杰伦", label: "周杰伦"),
        TvOpenMusicCategory(id: "joox_top_1", label: "🇭🇰 粤语热播榜"),
        TvOpenMusicCategory(id: "joox_top_3", label: "🔥 华语热播榜"),
        TvOpenMusicCategory(id: "陈奕迅", label: "陈奕迅"),
        TvOpenMusicCategory(id: "林俊杰", label: "林俊杰"),
        TvOpenMusicCategory(id: "邓紫棋", label: "邓紫棋"),
        TvOpenMusicCategory(id: "王菲", label: "王菲"),
        TvOpenMusicCategory(id: "张学友", label: "张学友"),
        TvOpenMusicCategory(id: "Beyond", label: "Beyond"),
        TvOpenMusicCategory(id: "孙燕姿", label: "孙燕姿"),
        TvOpenMusicCategory(id: "王力宏", label: "王力宏"),
        TvOpenMusicCategory(id: "陶喆", label: "陶喆"),
        TvOpenMusicCategory(id: "粤语金曲", label: "粤语金曲"),
        TvOpenMusicCategory(id: "华语无损经典", label: "华语经典"),
        TvOpenMusicCategory(id: "joox_top_4", label: "🌍 欧美热播榜"),
        TvOpenMusicCategory(id: "joox_top_5", label: "🇯🇵 日韩热播榜")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_gd_netease",
      name: "网易云开放聚合",
      subtitle: "多镜像直连容灾 · 支持无限分页与随机换批 · 全曲库检索",
      badge: "Meting 聚合",
      sourceProtocol: .gdStudio,
      baseUrl: "https://music-api.gdstudio.xyz/api.php",
      serverParam: "netease",
      categories: [
        TvOpenMusicCategory(id: "华语流行", label: "华语流行"),
        TvOpenMusicCategory(id: "经典老歌", label: "经典老歌"),
        TvOpenMusicCategory(id: "粤语经典", label: "粤语经典"),
        TvOpenMusicCategory(id: "热门飙升", label: "热门飙升"),
        TvOpenMusicCategory(id: "民谣吉他", label: "民谣吉他"),
        TvOpenMusicCategory(id: "古风国风", label: "古风国风"),
        TvOpenMusicCategory(id: "纯音乐钢琴", label: "纯音乐"),
        TvOpenMusicCategory(id: "影视原声 OST", label: "影视原声"),
        TvOpenMusicCategory(id: "摇滚经典", label: "摇滚经典"),
        TvOpenMusicCategory(id: "欧美经典", label: "欧美金曲"),
        TvOpenMusicCategory(id: "日韩流行", label: "日韩流行"),
        TvOpenMusicCategory(id: "爵士蓝调", label: "爵士蓝调")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_meting_charts",
      name: "开放音乐热歌榜",
      subtitle: "免输入即点即播 · 12 大全量实时榜单 · 支持跨榜加载更多",
      badge: "实时榜单",
      sourceProtocol: .metingChart,
      baseUrl: "https://api.injahow.cn/meting/",
      serverParam: "netease",
      supportsSearch: true,
      categories: [
        TvOpenMusicCategory(id: "3778678", label: "🔥 热歌榜"),
        TvOpenMusicCategory(id: "19723756", label: "🚀 飙升榜"),
        TvOpenMusicCategory(id: "3779629", label: "✨ 新歌榜"),
        TvOpenMusicCategory(id: "2884035", label: "🎸 原创榜"),
        TvOpenMusicCategory(id: "2250011882", label: "🎵 抖音热歌"),
        TvOpenMusicCategory(id: "1978921795", label: "🎧 电音榜"),
        TvOpenMusicCategory(id: "71384707", label: "🎻 古典榜"),
        TvOpenMusicCategory(id: "2809513713", label: "🌍 欧美热歌"),
        TvOpenMusicCategory(id: "60198", label: "🇺🇸 Billboard"),
        TvOpenMusicCategory(id: "71385702", label: "🌸 ACG动漫"),
        TvOpenMusicCategory(id: "745956260", label: "🇰🇷 韩语榜"),
        TvOpenMusicCategory(id: "60131", label: "🇯🇵 Oricon榜")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_radiobrowser",
      name: "Radio Browser 全球开源电台",
      subtitle: "社区开源 40,000+ 音乐台 · 支持分页翻页与随机探索全球电台",
      badge: "开源电台",
      sourceProtocol: .radioBrowser,
      baseUrl: "https://de1.api.radio-browser.info",
      isLiveRadio: true,
      categories: [
        TvOpenMusicCategory(id: "flac", label: "🏆 无损 FLAC 台"),
        TvOpenMusicCategory(id: "chinese", label: "🇨🇳 华语电台"),
        TvOpenMusicCategory(id: "cantonese", label: "🇭🇰 粤语港台"),
        TvOpenMusicCategory(id: "jazz", label: "🎷 爵士 Jazz"),
        TvOpenMusicCategory(id: "classical", label: "🎹 古典交响"),
        TvOpenMusicCategory(id: "lofi", label: "☕ Lo-Fi 轻音"),
        TvOpenMusicCategory(id: "chillout", label: "🌙 Chillout"),
        TvOpenMusicCategory(id: "pop", label: "🎤 流行热歌"),
        TvOpenMusicCategory(id: "rock", label: "🎸 经典摇滚"),
        TvOpenMusicCategory(id: "80s", label: "📻 复古 80s/90s")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_somafm",
      name: "SomaFM 独立无广告音乐台",
      subtitle: "旧金山公益无广告 Hi-Fi 电台 · 全频道 MP3 / AAC 高码率直连",
      badge: "无广告电台",
      sourceProtocol: .somaFm,
      baseUrl: "https://somafm.com/channels.json",
      isLiveRadio: true,
      categories: [
        TvOpenMusicCategory(id: "all", label: "✨ 全部频道"),
        TvOpenMusicCategory(id: "ambient", label: "🌌 环境冥想"),
        TvOpenMusicCategory(id: "electronica", label: "🎛️ 电子律动"),
        TvOpenMusicCategory(id: "jazz", label: "🎷 爵士 Lounge"),
        TvOpenMusicCategory(id: "indie", label: "🎸 独立摇滚"),
        TvOpenMusicCategory(id: "chill", label: "☕ Chill 慢调")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_archive",
      name: "Archive.org 开源无损馆",
      subtitle: "互联网档案馆 35,000+ 公共无损 FLAC / MP3 · 支持无限翻页与换批",
      badge: "开源馆藏",
      sourceProtocol: .internetArchive,
      baseUrl: "https://archive.org",
      categories: [
        TvOpenMusicCategory(id: "piano", label: "🎹 钢琴独奏"),
        TvOpenMusicCategory(id: "classical", label: "🎻 古典交响"),
        TvOpenMusicCategory(id: "jazz", label: "🎷 爵士现场"),
        TvOpenMusicCategory(id: "acoustic guitar", label: "🎸 原声吉他"),
        TvOpenMusicCategory(id: "ambient", label: "🌿 环境纯音"),
        TvOpenMusicCategory(id: "violin OR cello", label: "🎼 提琴室内乐"),
        TvOpenMusicCategory(id: "folk", label: "🪕 世界民谣"),
        TvOpenMusicCategory(id: "symphony orchestra", label: "🎺 管弦乐团")
      ]
    ),
    TvOpenMusicSourceConfig(
      id: "online_hearthis",
      name: "HearThis 独立电音社区",
      subtitle: "全球独立音乐人与 DJ 直连流媒体 · 双页并发获取更多新曲",
      badge: "独立社区",
      sourceProtocol: .hearThis,
      baseUrl: "https://api-v2.hearthis.at",
      categories: [
        TvOpenMusicCategory(id: "popular", label: "🔥 热门精选"),
        TvOpenMusicCategory(id: "new", label: "✨ 最新上传"),
        TvOpenMusicCategory(id: "chillout", label: "☕ Chillout"),
        TvOpenMusicCategory(id: "ambient", label: "🌌 Ambient"),
        TvOpenMusicCategory(id: "lofi", label: "🎧 Lo-Fi"),
        TvOpenMusicCategory(id: "house", label: "🎛️ House"),
        TvOpenMusicCategory(id: "techno", label: "⚡ Techno"),
        TvOpenMusicCategory(id: "jazz", label: "🎷 Jazz"),
        TvOpenMusicCategory(id: "acoustic", label: "🎸 Acoustic")
      ]
    )
  ]

  static let allChartIds: [String] = [
    "3778678", "19723756", "3779629", "2884035", "2250011882", "1978921795",
    "71384707", "2809513713", "60198", "71385702", "745956260", "60131"
  ]

  static let genreQueryPools: [String: [String]] = [
    "粤语金曲": ["粤语经典金曲", "张学友 陈奕迅 粤语", "Beyond 张国荣 谭咏麟", "王菲 陈慧娴 杨千嬅", "李克勤 古巨基 张敬轩", "容祖儿 卫兰 谢安琪"],
    "华语无损经典": ["华语经典老歌", "周杰伦 林俊杰 陈奕迅", "王菲 孙燕姿 梁静茹", "李宗盛 罗大佑 周华健", "伍佰 张震岳 许巍", "蔡琴 邓丽君 费玉清"],
    "华语流行": ["华语流行热歌", "华语金曲精选", "国语热门单曲", "林俊杰 邓紫棋 薛之谦", "周深 毛不易 李荣浩"],
    "经典老歌": ["华语怀旧经典老歌", "90年代经典金曲", "80年代怀旧金曲", "周华健 张信哲 张宇", "邓丽君 蔡琴 齐秦"],
    "粤语经典": ["粤语怀旧金曲", "香港8090粤语经典", "张国荣 梅艳芳 陈百强", "张学友 刘德华 黎明", "陈慧娴 林忆莲 叶倩文"],
    "热门飙升": ["2025热歌流行", "华语新歌热播", "热门单曲精选", "车载流行热歌", "KTV必点金曲"],
    "民谣吉他": ["民谣吉他弹唱", "赵雷 宋冬野 马頔", "陈粒 房东的猫 好妹妹", "朴树 许巍 李健"],
    "古风国风": ["古风国风精选", "国风戏腔经典", "银临 河图 双笙", "中国风古筝琵琶"],
    "纯音乐钢琴": ["纯音乐钢琴曲", "久石让 坂本龙一", "理查德克莱德曼 钢琴", "治愈轻音乐纯音"],
    "影视原声 OST": ["影视原声 OST", "经典电影主题曲", "宫崎骏 久石让 原声", "韩剧经典 OST"],
    "摇滚经典": ["华语摇滚经典", "伍佰 Beyond 痛仰", "汪峰 郑钧 许巍", "Queen Bon Jovi"],
    "欧美经典": ["欧美流行经典", "Taylor Swift Adele Bruno Mars", "Ed Sheeran Coldplay", "Westlife Backstreet Boys"],
    "欧美流行": ["欧美热门流行", "Taylor Swift The Weeknd", "Coldplay Imagine Dragons", "Billie Eilish Dua Lipa"],
    "日韩流行": ["日语流行经典 J-Pop", "米津玄师 YOASOBI 宇多田光", "韩语流行 K-Pop 热门", "IU BIGBANG BLACKPINK"],
    "爵士蓝调": ["Jazz Vocal 爵士人声", "Norah Jones 小野丽莎 Bossa Nova", "爵士钢琴萨克斯", "Blues 蓝调经典"]
  ]

  private let lock = NSLock()
  private var loadedCustom = false
  private var _customSources: [TvOpenMusicSourceConfig] = []
  private var cachedSomaChannels: [[String: Any]]? = nil
  private var cachedSomaAt: Date = .distantPast
  private var chartFullCache: [String: (tracks: [TvFileEntry], fetchedAt: Date)] = [:]
  private var jooxSingerIdCache: [String: String] = [:]
  private var categoryVisitCounts: [String: Int] = [:]

  private init() {
    ensureInitialized()
  }

  func ensureInitialized() {
    lock.lock()
    defer { lock.unlock() }
    if loadedCustom { return }
    loadedCustom = true
    guard let raw = UserDefaults.standard.string(forKey: Self.prefCustomSourcesKey),
          let data = raw.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
      return
    }
    _customSources = arr.map { TvOpenMusicSourceConfig.fromCustomDict($0) }
  }

  var allSources: [TvOpenMusicSourceConfig] {
    ensureInitialized()
    lock.lock()
    defer { lock.unlock() }
    return Self.builtInSources + _customSources
  }

  var customSources: [TvOpenMusicSourceConfig] {
    ensureInitialized()
    lock.lock()
    defer { lock.unlock() }
    return _customSources
  }

  func sourceById(_ id: String) -> TvOpenMusicSourceConfig? {
    allSources.first(where: { $0.id == id })
  }

  func sourceDisplayName(_ mountId: String) -> String {
    sourceById(mountId)?.name ?? "开源在线音乐"
  }

  func addCustomSource(_ source: TvOpenMusicSourceConfig) {
    ensureInitialized()
    lock.lock()
    _customSources.removeAll(where: { $0.id == source.id })
    _customSources.append(source)
    let dicts = _customSources.map { $0.toCustomDict() }
    lock.unlock()
    if let data = try? JSONSerialization.data(withJSONObject: dicts),
       let raw = String(data: data, encoding: .utf8) {
      UserDefaults.standard.set(raw, forKey: Self.prefCustomSourcesKey)
    }
  }

  func removeCustomSource(_ sourceId: String) {
    ensureInitialized()
    lock.lock()
    _customSources.removeAll(where: { $0.id == sourceId })
    let dicts = _customSources.map { $0.toCustomDict() }
    lock.unlock()
    if let data = try? JSONSerialization.data(withJSONObject: dicts),
       let raw = String(data: data, encoding: .utf8) {
      UserDefaults.standard.set(raw, forKey: Self.prefCustomSourcesKey)
    }
  }

  private func nextVisitSeed(sourceId: String, categoryId: String, page: Int, randomize: Bool) -> Int {
    lock.lock()
    defer { lock.unlock() }
    if page == 1 {
      let key = "\(sourceId)::\(categoryId)"
      let prev = categoryVisitCounts[key] ?? 0
      categoryVisitCounts[key] = prev + 1
      return randomize ? (prev + 1 + Int.random(in: 0..<5)) : prev
    }
    return randomize ? (1 + Int.random(in: 0..<6)) : 0
  }

  private func getCachedJooxSingerId(_ query: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return jooxSingerIdCache[query]
  }

  private func setCachedJooxSingerId(_ query: String, id: String) {
    lock.lock()
    defer { lock.unlock() }
    jooxSingerIdCache[query] = id
  }

  private func getCachedChart(_ key: String) -> [TvFileEntry]? {
    lock.lock()
    defer { lock.unlock() }
    if let c = chartFullCache[key], Date().timeIntervalSince(c.fetchedAt) < 600 {
      return c.tracks
    }
    return nil
  }

  private func setCachedChart(_ key: String, tracks: [TvFileEntry]) {
    lock.lock()
    defer { lock.unlock() }
    chartFullCache[key] = (tracks: tracks, fetchedAt: Date())
  }

  private func getCachedSoma() -> [[String: Any]]? {
    lock.lock()
    defer { lock.unlock() }
    if let ch = cachedSomaChannels, Date().timeIntervalSince(cachedSomaAt) < 900 {
      return ch
    }
    return nil
  }

  private func setCachedSoma(_ channels: [[String: Any]]) {
    lock.lock()
    defer { lock.unlock() }
    cachedSomaChannels = channels
    cachedSomaAt = Date()
  }

  private func httpGetText(
    _ url: URL,
    headers: [String: String] = [:],
    timeoutSec: TimeInterval = 9.0
  ) async throws -> String {
    var req = URLRequest(url: url, timeoutInterval: timeoutSec)
    req.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    for (k, v) in headers where !v.isEmpty {
      req.setValue(v, forHTTPHeaderField: k)
    }
    let (data, resp) = try await URLSession.shared.data(for: req)
    if let http = resp as? HTTPURLResponse, (http.statusCode < 200 || http.statusCode >= 400) {
      throw NSError(domain: "TvOpenMusic", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
    }
    return String(decoding: data, as: UTF8.self)
  }

  private func dedupeAndShuffle(_ items: [TvFileEntry], shuffle: Bool, maxItems: Int? = nil) -> [TvFileEntry] {
    var seen = Set<String>()
    var unique: [TvFileEntry] = []
    for item in items {
      let key = "\(item.mountId)::\(item.path)::\(item.name.lowercased())"
      if seen.insert(key).inserted {
        unique.append(item)
      }
    }
    if shuffle && unique.count > 2 {
      unique.shuffle()
    }
    if let m = maxItems, unique.count > m {
      return Array(unique.prefix(m))
    }
    return unique
  }

  private func resolveRotatedCategoryQuery(_ categoryId: String, seed: Int) -> String {
    guard let pool = Self.genreQueryPools[categoryId], !pool.isEmpty else {
      return categoryId
    }
    return pool[abs(seed) % pool.count]
  }

  // MARK: - 1. Browse & Search

  func browseCategory(
    source: TvOpenMusicSourceConfig,
    categoryId: String,
    limit: Int = 60,
    page: Int = 1,
    randomize: Bool = false
  ) async throws -> [TvFileEntry] {
    let safePage = max(1, page)
    let visitSeed = nextVisitSeed(sourceId: source.id, categoryId: categoryId, page: safePage, randomize: randomize)
    let shouldShuffle = randomize || visitSeed > 0
    let effectivePage = safePage > 1 ? safePage : (visitSeed > 0 ? (1 + (visitSeed % 5)) : 1)

    switch source.sourceProtocol {
    case .gdStudio:
      if categoryId.hasPrefix("joox_top_") {
        let topId = Int(categoryId.replacingOccurrences(of: "joox_top_", with: "")) ?? 1
        let list = await fetchJooxOfficialToplist(source: source, topId: topId, limit: limit, page: effectivePage, randomize: shouldShuffle)
        if !list.isEmpty { return list }
      }
      let q = resolveRotatedCategoryQuery(categoryId, seed: visitSeed + (safePage - 1))
      let subPage = Self.genreQueryPools[categoryId] != nil ? (1 + ((effectivePage - 1) / 2)) : effectivePage
      return try await searchSource(source: source, query: q, limit: limit, page: subPage, randomize: shouldShuffle)

    case .metingChart:
      return await fetchMetingPlaylistTracks(source: source, playlistId: categoryId, limit: limit, page: safePage, visitSeed: visitSeed, randomize: shouldShuffle)

    case .radioBrowser:
      return await browseRadioBrowserCategory(source: source, categoryId: categoryId, limit: limit, page: effectivePage, randomize: shouldShuffle)

    case .somaFm:
      return await fetchSomaFmChannels(source: source, genreFilter: categoryId, page: safePage, randomize: shouldShuffle)

    case .internetArchive:
      return await searchInternetArchiveAudio(source: source, query: categoryId, limit: min(max(limit, 40), 60), page: effectivePage, randomize: shouldShuffle)

    case .hearThis:
      if categoryId == "popular" || categoryId == "new" {
        return await fetchHearThisFeed(source: source, feedType: categoryId == "new" ? "" : "popular", limit: limit, page: effectivePage, randomize: shouldShuffle)
      }
      return await searchHearThis(source: source, query: categoryId, limit: limit, page: effectivePage, randomize: shouldShuffle)

    case .customMeting:
      let q = resolveRotatedCategoryQuery(categoryId, seed: visitSeed + (safePage - 1))
      return try await searchSource(source: source, query: q, limit: limit, page: effectivePage, randomize: shouldShuffle)

    case .openSubsonic:
      return await browseOpenSubsonic(source: source, mode: categoryId, limit: limit, page: effectivePage, randomize: shouldShuffle)

    case .customPlaylistUrl:
      let all = await fetchCustomPlaylistUrl(source: source)
      return shouldShuffle ? all.shuffled() : all
    }
  }

  func searchSource(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int = 60,
    page: Int = 1,
    randomize: Bool = false
  ) async throws -> [TvFileEntry] {
    let safePage = max(1, page)
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty {
      let firstCat = source.categories.first?.id ?? "popular"
      return try await browseCategory(source: source, categoryId: firstCat, limit: limit, page: safePage, randomize: randomize)
    }

    switch source.sourceProtocol {
    case .gdStudio:
      let server = source.serverParam.isEmpty ? "netease" : source.serverParam
      if server == "joox" {
        return await searchJooxLosslessDirect(source: source, query: q, limit: limit, page: safePage, randomize: randomize)
      }
      let ne = await searchNetEaseDirectWeb(mountId: source.id, query: q, limit: limit, page: safePage, randomize: randomize)
      if !ne.isEmpty { return ne }
      return await searchKuwoLosslessCatalog(mountId: source.id, query: q, limit: limit, page: safePage, randomize: randomize)

    case .metingChart:
      let ne = await searchNetEaseDirectWeb(mountId: source.id, query: q, limit: limit, page: safePage, randomize: randomize)
      if !ne.isEmpty { return ne }
      return await searchKuwoLosslessCatalog(mountId: source.id, query: q, limit: limit, page: safePage, randomize: randomize)

    case .radioBrowser:
      return await searchRadioBrowser(source: source, query: q, limit: limit, page: safePage, randomize: randomize)

    case .somaFm:
      let all = await fetchSomaFmChannels(source: source, genreFilter: "all", page: safePage, randomize: randomize)
      let lower = q.lowercased()
      return all.filter { $0.name.lowercased().contains(lower) || $0.path.lowercased().contains(lower) }

    case .internetArchive:
      return await searchInternetArchiveAudio(source: source, query: q, limit: min(max(limit, 40), 60), page: safePage, randomize: randomize)

    case .hearThis:
      return await searchHearThis(source: source, query: q, limit: limit, page: safePage, randomize: randomize)

    case .customMeting:
      return await searchCustomMeting(source: source, query: q, limit: limit, page: safePage, randomize: randomize)

    case .openSubsonic:
      return await searchOpenSubsonic(source: source, query: q, limit: limit, page: safePage)

    case .customPlaylistUrl:
      let all = await fetchCustomPlaylistUrl(source: source)
      let lower = q.lowercased()
      return all.filter { $0.name.lowercased().contains(lower) }
    }
  }

  func searchAllOnlineSources(
    query: String,
    perSourceLimit: Int = 28,
    page: Int = 1
  ) async -> [TvFileEntry] {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty { return [] }
    let primaryIds: Set<String> = ["online_gd_joox", "online_gd_netease", "online_hearthis", "online_radiobrowser"]
    let targets = Self.builtInSources.filter { primaryIds.contains($0.id) } + customSources

    var merged: [TvFileEntry] = []
    await withTaskGroup(of: [TvFileEntry].self) { group in
      for src in targets {
        group.addTask {
          (try? await self.searchSource(source: src, query: q, limit: perSourceLimit, page: page)) ?? []
        }
      }
      for await batch in group {
        merged.append(contentsOf: batch)
      }
    }
    return dedupeAndShuffle(merged, shuffle: false)
  }

  // MARK: - 2. JOOX Official + 2000kbps Lossless FLAC Engine

  static func unescapeMusicText(_ input: String) -> String {
    if input.isEmpty { return "" }
    return input
      .replacingOccurrences(of: "&nbsp;", with: " ")
      .replacingOccurrences(of: "&apos;", with: "'")
      .replacingOccurrences(of: "&#39;", with: "'")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "\\u0026", with: "&")
      .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func tryDecodeJooxBase64(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    if trimmed.count % 4 != 0 || trimmed.range(of: #"^[A-Za-z0-9+/]+=*$"#, options: .regularExpression) == nil {
      return unescapeMusicText(trimmed)
    }
    guard let data = Data(base64Encoded: trimmed), !data.isEmpty,
          let decoded = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !decoded.isEmpty else {
      return unescapeMusicText(trimmed)
    }
    for scalar in decoded.unicodeScalars {
      let v = scalar.value
      if (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) || v == 0xFFFD {
        return unescapeMusicText(trimmed)
      }
    }
    return unescapeMusicText(decoded)
  }

  static func parseKuwoLooseJson(_ raw: String) -> [String: Any]? {
    guard let firstIdx = raw.firstIndex(of: "{"),
          let lastIdx = raw.lastIndex(of: "}"),
          firstIdx < lastIdx else { return nil }
    let slice = String(raw[firstIdx...lastIdx])
    if let d = slice.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
      return obj
    }

    let chars = Array(slice)
    var out = String()
    out.reserveCapacity(chars.count + 64)
    var inSingle = false
    var inDouble = false
    var i = 0
    while i < chars.count {
      let ch = chars[i]
      if !inSingle && !inDouble {
        if ch == "'" {
          out.append("\"")
          inSingle = true
        } else if ch == "\"" {
          out.append("\"")
          inDouble = true
        } else {
          out.append(ch)
        }
      } else if inSingle {
        if ch == "\\" && i + 1 < chars.count {
          let next = chars[i + 1]
          if next == "'" {
            out.append("'")
            i += 1
          } else if next == "\"" {
            out.append("\\\"")
            i += 1
          } else if next == "\\" {
            out.append("\\\\")
            i += 1
          } else if "bfnrtu/".contains(next) {
            out.append("\\")
            out.append(next)
            i += 1
          } else {
            out.append("\\\\")
            out.append(next)
            i += 1
          }
        } else if ch == "\"" {
          out.append("\\\"")
        } else if ch == "\n" {
          out.append("\\n")
        } else if ch == "\r" {
          out.append("\\r")
        } else if ch == "\t" {
          out.append("\\t")
        } else if ch == "'" {
          out.append("\"")
          inSingle = false
        } else {
          out.append(ch)
        }
      } else {
        if ch == "\\" && i + 1 < chars.count {
          out.append(ch)
          out.append(chars[i + 1])
          i += 1
        } else if ch == "\"" {
          out.append("\"")
          inDouble = false
        } else {
          out.append(ch)
        }
      }
      i += 1
    }

    guard let d = out.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
      return nil
    }
    return obj
  }

  private func buildOnlineResolverUrl(host: String, pathSegment: String, query: [String: String]) -> String {
    var comps = URLComponents()
    comps.scheme = "online"
    comps.host = host
    let encSeg = pathSegment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pathSegment
    comps.percentEncodedPath = "/\(encSeg)"
    comps.queryItems = query.compactMap { k, v in
      v.isEmpty ? nil : URLQueryItem(name: k, value: v)
    }
    return comps.string ?? "online://\(host)/\(encSeg)"
  }

  private func fetchJooxOfficialToplist(
    source: TvOpenMusicSourceConfig,
    topId: Int,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let ids = topId == 5 ? [5, 2] : [topId]
    let startIdx = max(0, (page - 1) * limit)
    let endIdx = startIdx + max(limit, 50) - 1
    var out: [TvFileEntry] = []

    for tid in ids {
      var comps = URLComponents(string: "https://api.joox.com/web-fcgi-bin/web_toplist_detail")!
      comps.queryItems = [
        URLQueryItem(name: "topid", value: "\(tid)"),
        URLQueryItem(name: "sin", value: "\(ids.count > 1 ? startIdx / 2 : startIdx)"),
        URLQueryItem(name: "ein", value: "\(ids.count > 1 ? endIdx / 2 : endIdx)"),
        URLQueryItem(name: "country", value: "hk"),
        URLQueryItem(name: "lang", value: "zh_TW")
      ]
      guard let url = comps.url,
            let body = try? await httpGetText(url, headers: Self.jooxHkHeaders, timeoutSec: 6),
            let d = body.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
            let songlist = json["songlist"] as? [[String: Any]] else { continue }

      for item in songlist {
        let songId = TvApiClient.stringValue(item["songid"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = Self.unescapeMusicText(TvApiClient.stringValue(item["name"]))
        var artist = Self.unescapeMusicText(TvApiClient.stringValue(item["artist"]))
        if artist.isEmpty, let sl = item["singer_list"] as? [[String: Any]] {
          artist = sl.map { Self.tryDecodeJooxBase64(TvApiClient.stringValue($0["name"])) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        }
        if songId.isEmpty || title.isEmpty { continue }
        let album = Self.unescapeMusicText(TvApiClient.stringValue(item["albumname"]))
        let cover = TvApiClient.stringValue(item["albumurl"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = artist.isEmpty ? "\(title).flac" : "\(artist) - \(title).flac"
        let resolver = buildOnlineResolverUrl(
          host: "joox",
          pathSegment: songId,
          query: ["joox_id": songId, "title": title, "artist": artist, "album": album]
        )
        out.append(
          TvFileEntry(
            name: displayName,
            path: "joox::top::\(tid)::\(songId)",
            size: 0,
            modTime: album,
            isDir: false,
            isMp4: false,
            ext: ".flac",
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: resolver,
            thumbUrl: cover
          )
        )
      }
    }

    if out.count < limit / 2 {
      let kw: String
      switch topId {
      case 1: kw = "粤语热门新歌"
      case 3: kw = "华语热门新歌"
      case 4: kw = "欧美流行热榜"
      case 2, 5: kw = "日韩热门金曲"
      default: kw = "华语无损热歌"
      }
      let extra = await searchKuwoLosslessCatalog(mountId: source.id, query: kw, limit: limit, page: page, randomize: randomize)
      out.append(contentsOf: extra)
    }
    return dedupeAndShuffle(out, shuffle: randomize, maxItems: limit)
  }

  private func searchJooxOfficialSingerSongs(
    mountId: String,
    query: String,
    limit: Int,
    page: Int
  ) async -> [TvFileEntry] {
    var singerId = getCachedJooxSingerId(query)
    if singerId == nil {
      var sComps = URLComponents(string: "https://api.joox.com/web-fcgi-bin/web_search")!
      sComps.queryItems = [
        URLQueryItem(name: "country", value: "hk"),
        URLQueryItem(name: "lang", value: "zh_TW"),
        URLQueryItem(name: "search_input", value: query),
        URLQueryItem(name: "sin", value: "0"),
        URLQueryItem(name: "ein", value: "5")
      ]
      if let sUrl = sComps.url,
         let sBody = try? await httpGetText(sUrl, headers: Self.jooxHkHeaders, timeoutSec: 5),
         let sData = sBody.data(using: .utf8),
         let sJson = try? JSONSerialization.jsonObject(with: sData) as? [String: Any] {
        let cand = TvApiClient.stringValue(sJson["dinfo1"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cand.isEmpty, Int(cand) != nil {
          singerId = cand
          setCachedJooxSingerId(query, id: cand)
        }
      }
    }
    guard let sid = singerId, !sid.isEmpty else { return [] }

    let sin = max(0, (page - 1) * limit)
    let ein = sin + limit - 1
    var tComps = URLComponents(string: "https://api.joox.com/web-fcgi-bin/web_album_singer")!
    tComps.queryItems = [
      URLQueryItem(name: "cmd", value: "2"),
      URLQueryItem(name: "singerid", value: sid),
      URLQueryItem(name: "sin", value: "\(sin)"),
      URLQueryItem(name: "ein", value: "\(ein)"),
      URLQueryItem(name: "country", value: "hk"),
      URLQueryItem(name: "lang", value: "zh_TW")
    ]
    guard let tUrl = tComps.url,
          let tBody = try? await httpGetText(tUrl, headers: Self.jooxHkHeaders, timeoutSec: 6),
          let tData = tBody.data(using: .utf8),
          let tJson = try? JSONSerialization.jsonObject(with: tData) as? [String: Any],
          let songlist = tJson["songlist"] as? [[String: Any]] else { return [] }

    var out: [TvFileEntry] = []
    for s in songlist {
      let songId = TvApiClient.stringValue(s["songid"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = Self.tryDecodeJooxBase64(TvApiClient.stringValue(s["songname"]))
      let artist = Self.tryDecodeJooxBase64(TvApiClient.stringValue(s["singername"]))
      let album = Self.tryDecodeJooxBase64(TvApiClient.stringValue(s["albumname"]))
      if songId.isEmpty || title.isEmpty { continue }
      let cover = TvApiClient.stringValue(s["albummid"], fallback: TvApiClient.stringValue(s["singermid"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let displayName = artist.isEmpty ? "\(title).flac" : "\(artist) - \(title).flac"
      let resolver = buildOnlineResolverUrl(
        host: "joox",
        pathSegment: songId,
        query: ["joox_id": songId, "title": title, "artist": artist, "album": album]
      )
      out.append(
        TvFileEntry(
          name: displayName,
          path: "joox::singer::\(sid)::\(songId)",
          size: 0,
          modTime: album,
          isDir: false,
          isMp4: false,
          ext: ".flac",
          mountId: mountId,
          sourceKind: .server,
          rawDownloadUrl: resolver,
          thumbUrl: cover
        )
      )
    }
    return out
  }

  private func searchKuwoLosslessCatalog(
    mountId: String,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let wantAccompaniment = query.contains("伴奏")
    let fetchCount = min(max(limit + 15, 45), 100)
    var comps = URLComponents(string: "http://search.kuwo.cn/r.s")!
    comps.queryItems = [
      URLQueryItem(name: "all", value: query),
      URLQueryItem(name: "ft", value: "music"),
      URLQueryItem(name: "itemset", value: "web_2013"),
      URLQueryItem(name: "client", value: "kt"),
      URLQueryItem(name: "pn", value: "\(max(0, page - 1))"),
      URLQueryItem(name: "rn", value: "\(fetchCount)"),
      URLQueryItem(name: "rformat", value: "json"),
      URLQueryItem(name: "encoding", value: "utf8"),
      URLQueryItem(name: "vipver", value: "1"),
      URLQueryItem(name: "show_copyright_off", value: "1")
    ]
    guard let url = comps.url,
          let body = try? await httpGetText(url, timeoutSec: 7),
          let parsed = Self.parseKuwoLooseJson(body),
          let abslist = parsed["abslist"] as? [[String: Any]] else { return [] }

    var flacTracks: [TvFileEntry] = []
    var stdTracks: [TvFileEntry] = []

    for rawItem in abslist {
      let rid = TvApiClient.stringValue(rawItem["DC_TARGETID"], fallback: TvApiClient.stringValue(rawItem["MUSICRID"]))
        .replacingOccurrences(of: "MUSIC_", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let rawTitle = Self.unescapeMusicText(TvApiClient.stringValue(rawItem["SONGNAME"], fallback: TvApiClient.stringValue(rawItem["NAME"])))
      let artist = Self.unescapeMusicText(TvApiClient.stringValue(rawItem["ARTIST"])).replacingOccurrences(of: "&", with: " / ")
      if rid.isEmpty || rawTitle.isEmpty { continue }

      let dur = Int(TvApiClient.stringValue(rawItem["DURATION"])) ?? 0
      if dur > 0 && dur < 45 { continue }
      if !wantAccompaniment && (rawTitle.contains("伴奏") || rawTitle.contains("(片段)")) { continue }

      var cleanTitle = rawTitle
      if let r = cleanTitle.range(of: "-《") {
        let prefix = String(cleanTitle[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !prefix.isEmpty { cleanTitle = prefix }
      }

      let album = Self.unescapeMusicText(TvApiClient.stringValue(rawItem["ALBUM"]))
      let minfo = "\(TvApiClient.stringValue(rawItem["MINFO"])) \(TvApiClient.stringValue(rawItem["FORMATS"]))".lowercased()
      let hasFlac = minfo.contains("flac") || minfo.contains("2000")
      let ext = hasFlac ? ".flac" : ".mp3"

      var cover = TvApiClient.stringValue(rawItem["hts_MVPIC"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let albShort = TvApiClient.stringValue(rawItem["web_albumpic_short"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let artShort = TvApiClient.stringValue(rawItem["web_artistpic_short"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if cover.isEmpty && !albShort.isEmpty {
        cover = "https://img2.kuwo.cn/star/albumcover/\(albShort.replacingOccurrences(of: "120/", with: "500/"))"
      } else if cover.isEmpty && !artShort.isEmpty {
        cover = "https://img1.kuwo.cn/star/starheads/\(artShort.replacingOccurrences(of: "120/", with: "500/"))"
      }
      if cover.isEmpty {
        cover = "online-pic://joox/\(rid)"
      }

      let displayName = artist.isEmpty ? "\(cleanTitle)\(ext)" : "\(artist) - \(cleanTitle)\(ext)"
      let resolver = buildOnlineResolverUrl(
        host: "joox",
        pathSegment: "kw_\(rid)",
        query: ["rid": rid, "title": cleanTitle, "artist": artist, "album": album]
      )
      let entry = TvFileEntry(
        name: displayName,
        path: "joox::kw::\(rid)",
        size: 0,
        modTime: album,
        isDir: false,
        isMp4: false,
        ext: ext,
        mountId: mountId,
        sourceKind: .server,
        rawDownloadUrl: resolver,
        thumbUrl: cover
      )
      if hasFlac {
        flacTracks.append(entry)
      } else {
        stdTracks.append(entry)
      }
    }

    if randomize {
      flacTracks.shuffle()
      stdTracks.shuffle()
    }
    let combined = flacTracks + stdTracks
    return combined.count > limit ? Array(combined.prefix(limit)) : combined
  }

  private func searchJooxLosslessDirect(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    async let kwTask = searchKuwoLosslessCatalog(mountId: source.id, query: query, limit: limit, page: page, randomize: randomize)
    async let jxTask = searchJooxOfficialSingerSongs(mountId: source.id, query: query, limit: max(20, limit / 2), page: page)
    let (kwTracks, jxTracks) = await (kwTask, jxTask)

    var merged: [TvFileEntry] = []
    var seenNorm = Set<String>()
    func normKey(_ e: TvFileEntry) -> String {
      let stem = (e.name as NSString).deletingPathExtension.lowercased()
      return stem.replacingOccurrences(of: #"[\s\-_/·()（）]+"#, with: "", options: .regularExpression)
    }
    for t in kwTracks where seenNorm.insert(normKey(t)).inserted {
      merged.append(t)
    }
    for t in jxTracks where seenNorm.insert(normKey(t)).inserted {
      merged.append(t)
    }
    if merged.isEmpty {
      return await searchNetEaseDirectWeb(mountId: source.id, query: query, limit: limit, page: page, randomize: randomize)
    }
    if randomize && merged.count > 2 {
      merged.shuffle()
    }
    return merged.count > limit ? Array(merged.prefix(limit)) : merged
  }

  // MARK: - 3. NetEase, Meting Charts, RadioBrowser, SomaFM, Archive.org, HearThis, Custom

  private func searchNetEaseDirectWeb(
    mountId: String,
    query: String,
    limit: Int,
    page: Int = 1,
    randomize: Bool = false
  ) async -> [TvFileEntry] {
    let safeLimit = min(max(limit, 20), 100)
    let offset = max(0, (page - 1) * safeLimit)
    var comps = URLComponents(string: "https://music.163.com/api/search/get/web")!
    comps.queryItems = [
      URLQueryItem(name: "s", value: query),
      URLQueryItem(name: "type", value: "1"),
      URLQueryItem(name: "offset", value: "\(offset)"),
      URLQueryItem(name: "limit", value: "\(safeLimit)")
    ]
    guard let url = comps.url,
          let body = try? await httpGetText(url, headers: ["Referer": "https://music.163.com/"]),
          let d = body.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let res = json["result"] as? [String: Any],
          let songs = res["songs"] as? [[String: Any]] else { return [] }

    var out: [TvFileEntry] = []
    for s in songs {
      let id = TvApiClient.stringValue(s["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = TvApiClient.stringValue(s["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if id.isEmpty || title.isEmpty { continue }
      let artists = (s["artists"] as? [[String: Any]]) ?? []
      let artist = artists.map { TvApiClient.stringValue($0["name"]).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .joined(separator: " / ")
      let albMap = s["album"] as? [String: Any]
      let album = TvApiClient.stringValue(albMap?["name"])
      let cover = TvApiClient.stringValue(
        albMap?["picUrl"],
        fallback: TvApiClient.stringValue((albMap?["artist"] as? [String: Any])?["img1v1Url"])
      )
      let displayName = artist.isEmpty ? "\(title).mp3" : "\(artist) - \(title).mp3"
      let resolver = buildOnlineResolverUrl(
        host: "netease",
        pathSegment: id,
        query: ["title": title, "artist": artist]
      )
      out.append(
        TvFileEntry(
          name: displayName,
          path: "netease::\(id)",
          size: 0,
          modTime: album,
          isDir: false,
          isMp4: false,
          ext: ".mp3",
          mountId: mountId,
          sourceKind: .server,
          rawDownloadUrl: resolver,
          thumbUrl: cover
        )
      )
    }
    return dedupeAndShuffle(out, shuffle: randomize, maxItems: limit)
  }

  private func loadFullChartOnce(source: TvOpenMusicSourceConfig, playlistId: String) async -> [TvFileEntry] {
    let cacheKey = "\(source.id)::\(playlistId)"
    if let c = getCachedChart(cacheKey) { return c }

    let base = source.baseUrl.isEmpty ? "https://api.injahow.cn/meting/" : source.baseUrl
    if var comps = URLComponents(string: base) {
      comps.queryItems = [
        URLQueryItem(name: "server", value: source.serverParam.isEmpty ? "netease" : source.serverParam),
        URLQueryItem(name: "type", value: "playlist"),
        URLQueryItem(name: "id", value: playlistId)
      ]
      if let u = comps.url,
         let body = try? await httpGetText(u),
         let d = body.data(using: .utf8),
         let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
         !list.isEmpty {
        var out: [TvFileEntry] = []
        for item in list {
          let title = TvApiClient.stringValue(item["name"], fallback: TvApiClient.stringValue(item["title"])).trimmingCharacters(in: .whitespacesAndNewlines)
          let artist = TvApiClient.stringValue(item["artist"], fallback: TvApiClient.stringValue(item["author"])).trimmingCharacters(in: .whitespacesAndNewlines)
          let streamUrl = TvApiClient.stringValue(item["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
          if title.isEmpty || streamUrl.isEmpty { continue }
          let pic = TvApiClient.stringValue(item["pic"])
          let lrc = TvApiClient.stringValue(item["lrc"])
          let songId = URLComponents(string: streamUrl)?.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
          let resolver = !songId.isEmpty
            ? buildOnlineResolverUrl(host: "netease", pathSegment: songId, query: ["meting_url": streamUrl, "title": title, "artist": artist, "lrc_url": lrc])
            : streamUrl
          let displayName = artist.isEmpty ? "\(title).mp3" : "\(artist) - \(title).mp3"
          out.append(
            TvFileEntry(
              name: displayName,
              path: "chart::\(playlistId)::\(!songId.isEmpty ? songId : "\(out.count)")",
              size: 0,
              modTime: "",
              isDir: false,
              isMp4: false,
              ext: ".mp3",
              mountId: source.id,
              sourceKind: .server,
              rawDownloadUrl: resolver,
              thumbUrl: pic
            )
          )
        }
        if !out.isEmpty {
          setCachedChart(cacheKey, tracks: out)
          return out
        }
      }
    }

    var fbComps = URLComponents(string: "https://music.163.com/api/playlist/detail")!
    fbComps.queryItems = [URLQueryItem(name: "id", value: playlistId)]
    if let u = fbComps.url,
       let body = try? await httpGetText(u, headers: ["Referer": "https://music.163.com/"]),
       let d = body.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let res = json["result"] as? [String: Any],
       let tracks = res["tracks"] as? [[String: Any]] {
      var out: [TvFileEntry] = []
      for s in tracks {
        let id = TvApiClient.stringValue(s["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = TvApiClient.stringValue(s["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty || title.isEmpty { continue }
        let artists = (s["artists"] as? [[String: Any]]) ?? []
        let artist = artists.map { TvApiClient.stringValue($0["name"]) }.filter { !$0.isEmpty }.joined(separator: " / ")
        let cover = TvApiClient.stringValue((s["album"] as? [String: Any])?["picUrl"])
        let resolver = buildOnlineResolverUrl(host: "netease", pathSegment: id, query: ["title": title, "artist": artist])
        out.append(
          TvFileEntry(
            name: artist.isEmpty ? "\(title).mp3" : "\(artist) - \(title).mp3",
            path: "chart::\(playlistId)::\(id)",
            size: 0,
            modTime: "",
            isDir: false,
            isMp4: false,
            ext: ".mp3",
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: resolver,
            thumbUrl: cover
          )
        )
      }
      if !out.isEmpty {
        setCachedChart(cacheKey, tracks: out)
      }
      return out
    }
    return []
  }

  private func fetchMetingPlaylistTracks(
    source: TvOpenMusicSourceConfig,
    playlistId: String,
    limit: Int,
    page: Int,
    visitSeed: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let fullPrimary = await loadFullChartOnce(source: source, playlistId: playlistId)
    let pIdx = Self.allChartIds.firstIndex(of: playlistId) ?? 0

    if randomize {
      let sibId = Self.allChartIds[(pIdx + 1 + abs(visitSeed) % max(1, Self.allChartIds.count - 1)) % Self.allChartIds.count]
      let sib = await loadFullChartOnce(source: source, playlistId: sibId)
      return dedupeAndShuffle(fullPrimary + sib, shuffle: true, maxItems: limit)
    }

    let start = max(0, (page - 1) * limit)
    if start < fullPrimary.count {
      let slice = Array(fullPrimary.dropFirst(start).prefix(limit))
      if slice.count >= limit { return slice }
      let nextId = Self.allChartIds[(pIdx + 1) % Self.allChartIds.count]
      let nextTracks = await loadFullChartOnce(source: source, playlistId: nextId)
      return dedupeAndShuffle(slice + nextTracks, shuffle: false, maxItems: limit)
    }

    let extraHop = ((start - fullPrimary.count) / max(1, limit)) + 1
    let chainedId = Self.allChartIds[(pIdx + extraHop) % Self.allChartIds.count]
    let chained = await loadFullChartOnce(source: source, playlistId: chainedId)
    guard !chained.isEmpty else { return [] }
    let subOff = (start - fullPrimary.count) % chained.count
    let rotated = Array(chained.dropFirst(subOff)) + Array(chained.prefix(subOff))
    return Array(rotated.prefix(limit))
  }

  private func browseRadioBrowserCategory(
    source: TvOpenMusicSourceConfig,
    categoryId: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let orders = ["clickcount", "votes", "clicktrend", "bitrate"]
    let order = randomize ? (orders.randomElement() ?? "clickcount") : "clickcount"
    var params: [String: String] = [
      "limit": "\(limit)",
      "offset": "\(max(0, (page - 1) * limit))",
      "hidebroken": "true",
      "order": order,
      "reverse": "true"
    ]
    if categoryId == "flac" {
      params["codec"] = "FLAC"
    } else if categoryId == "chinese" {
      params["language"] = "chinese"
    } else if categoryId == "cantonese" {
      params["language"] = "cantonese"
    } else {
      params["tag"] = categoryId
    }
    let list = await queryRadioBrowserStations(source: source, params: params)
    return dedupeAndShuffle(list, shuffle: randomize, maxItems: limit)
  }

  private func searchRadioBrowser(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let list = await queryRadioBrowserStations(
      source: source,
      params: [
        "name": query,
        "limit": "\(limit)",
        "offset": "\(max(0, (page - 1) * limit))",
        "hidebroken": "true",
        "order": "clickcount",
        "reverse": "true"
      ]
    )
    return dedupeAndShuffle(list, shuffle: randomize, maxItems: limit)
  }

  private func queryRadioBrowserStations(
    source: TvOpenMusicSourceConfig,
    params: [String: String]
  ) async -> [TvFileEntry] {
    let mirrors = ["de1.api.radio-browser.info", "fi1.api.radio-browser.info", "at1.api.radio-browser.info"]
    for host in mirrors {
      var comps = URLComponents(string: "https://\(host)/json/stations/search")!
      comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
      guard let url = comps.url,
            let body = try? await httpGetText(url),
            let d = body.data(using: .utf8),
            let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { continue }
      var out: [TvFileEntry] = []
      var seen = Set<String>()
      for item in arr {
        let streamUrl = TvApiClient.stringValue(item["url_resolved"], fallback: TvApiClient.stringValue(item["url"])).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = TvApiClient.stringValue(item["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if streamUrl.isEmpty || rawName.isEmpty || !streamUrl.hasPrefix("http") || !seen.insert(streamUrl).inserted { continue }
        let codec = TvApiClient.stringValue(item["codec"], fallback: "MP3").uppercased()
        let bitrate = Int(TvApiClient.stringValue(item["bitrate"])) ?? 0
        let country = TvApiClient.stringValue(item["countrycode"])
        let favicon = TvApiClient.stringValue(item["favicon"])
        let uuid = TvApiClient.stringValue(item["stationuuid"], fallback: streamUrl)
        let ext = codec.contains("FLAC") ? ".flac" : (codec.contains("AAC") ? ".aac" : (codec.contains("OGG") ? ".ogg" : ".mp3"))
        let tag = [country, bitrate > 0 ? "\(bitrate)k" : ""].filter { !$0.isEmpty }.joined(separator: " ")
        let cleanName = rawName.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let displayName = tag.isEmpty ? "全球电台 - \(cleanName)\(ext)" : "\(tag) - \(cleanName)\(ext)"
        out.append(
          TvFileEntry(
            name: displayName,
            path: "live::rb::\(uuid)",
            size: 0,
            modTime: codec,
            isDir: false,
            isMp4: false,
            ext: ext,
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: streamUrl,
            thumbUrl: favicon
          )
        )
      }
      return out
    }
    return []
  }

  private func fetchSomaFmChannels(
    source: TvOpenMusicSourceConfig,
    genreFilter: String,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    var channels = getCachedSoma()
    if channels == nil, let u = URL(string: source.baseUrl),
       let body = try? await httpGetText(u),
       let d = body.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
       let chs = json["channels"] as? [[String: Any]] {
      channels = chs
      setCachedSoma(chs)
    }
    guard let channels = channels else { return [] }

    let filter = genreFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let synonyms: [String]
    switch filter {
    case "ambient": synonyms = ["ambient", "drone", "space", "chill", "sleep"]
    case "electronica": synonyms = ["electronic", "synth", "beat", "techno", "idm"]
    case "jazz": synonyms = ["jazz", "lounge", "bossa", "soul", "funk"]
    case "indie": synonyms = ["indie", "rock", "alternative", "folk", "pop"]
    case "chill": synonyms = ["chill", "downtempo", "lounge", "ambient", "groove"]
    default: synonyms = (filter.isEmpty || filter == "all") ? [] : [filter]
    }

    var out: [TvFileEntry] = []
    for ch in channels {
      let id = TvApiClient.stringValue(ch["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = TvApiClient.stringValue(ch["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let desc = TvApiClient.stringValue(ch["description"])
      let genre = TvApiClient.stringValue(ch["genre"])
      if id.isEmpty || title.isEmpty { continue }
      if !synonyms.isEmpty {
        let hay = "\(genre) \(desc) \(title)".lowercased()
        if !synonyms.contains(where: { hay.contains($0) }) { continue }
      }
      let cover = TvApiClient.stringValue(ch["xlimage"], fallback: TvApiClient.stringValue(ch["largeimage"], fallback: TvApiClient.stringValue(ch["image"])))
      if page <= 1 {
        out.append(
          TvFileEntry(
            name: "SomaFM - \(title) (\(genre)).mp3",
            path: "live::somafm::\(id) \(desc)",
            size: 0,
            modTime: desc,
            isDir: false,
            isMp4: false,
            ext: ".mp3",
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: "https://ice2.somafm.com/\(id)-128-mp3",
            thumbUrl: cover
          )
        )
      } else if page == 2 {
        out.append(
          TvFileEntry(
            name: "SomaFM Hi-Fi - \(title) (\(genre) 128k AAC).aac",
            path: "live::somafm::aac::\(id) \(desc)",
            size: 0,
            modTime: desc,
            isDir: false,
            isMp4: false,
            ext: ".aac",
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: "https://ice2.somafm.com/\(id)-128-aac",
            thumbUrl: cover
          )
        )
      }
    }
    if randomize && out.count > 2 { out.shuffle() }
    return out
  }

  private func searchInternetArchiveAudio(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let sorts = ["downloads desc", "week desc", "month desc", "avg_rating desc", "publicdate desc"]
    let chosenSort = randomize ? (sorts.randomElement() ?? "downloads desc") : "downloads desc"
    let advQ = "mediatype:audio AND (format:FLAC OR format:\"VBR MP3\") AND (\(query)) AND NOT access-restricted-item:true"
    var comps = URLComponents(string: "https://archive.org/advancedsearch.php")!
    comps.queryItems = [
      URLQueryItem(name: "q", value: advQ),
      URLQueryItem(name: "fl[]", value: "identifier"),
      URLQueryItem(name: "fl[]", value: "title"),
      URLQueryItem(name: "fl[]", value: "creator"),
      URLQueryItem(name: "fl[]", value: "format"),
      URLQueryItem(name: "sort[]", value: chosenSort),
      URLQueryItem(name: "rows", value: "\(limit)"),
      URLQueryItem(name: "page", value: "\(max(1, page))"),
      URLQueryItem(name: "output", value: "json")
    ]
    guard let url = comps.url,
          let body = try? await httpGetText(url),
          let d = body.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let resp = json["response"] as? [String: Any],
          let docs = resp["docs"] as? [[String: Any]] else { return [] }

    var out: [TvFileEntry] = []
    for doc in docs {
      let identifier = TvApiClient.stringValue(doc["identifier"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = TvApiClient.stringValue(doc["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if identifier.isEmpty || title.isEmpty { continue }
      let creator: String
      if let arr = doc["creator"] as? [Any], let first = arr.first {
        creator = TvApiClient.stringValue(first)
      } else {
        creator = TvApiClient.stringValue(doc["creator"])
      }
      let formats = (doc["format"] as? [Any])?.map { TvApiClient.stringValue($0).uppercased() } ?? []
      let hasFlac = formats.contains(where: { $0.contains("FLAC") })
      let ext = hasFlac ? ".flac" : ".mp3"
      out.append(
        TvFileEntry(
          name: creator.isEmpty ? "\(title)\(ext)" : "\(creator) - \(title)\(ext)",
          path: "archive::\(identifier)",
          size: 0,
          modTime: "Archive.org",
          isDir: false,
          isMp4: false,
          ext: ext,
          mountId: source.id,
          sourceKind: .server,
          rawDownloadUrl: "online://archive/\(identifier)",
          thumbUrl: "https://archive.org/services/img/\(identifier)"
        )
      )
    }
    return dedupeAndShuffle(out, shuffle: randomize, maxItems: limit)
  }

  private func fetchHearThisFeed(
    source: TvOpenMusicSourceConfig,
    feedType: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let p1 = (max(1, page) - 1) * 2 + 1
    let pages = limit > 20 ? [p1, p1 + 1] : [p1]
    var all: [TvFileEntry] = []
    await withTaskGroup(of: [TvFileEntry].self) { group in
      for p in pages {
        group.addTask {
          var comps = URLComponents(string: "https://api-v2.hearthis.at/feed/")!
          var items = [URLQueryItem(name: "page", value: "\(p)"), URLQueryItem(name: "count", value: "20")]
          if !feedType.isEmpty { items.insert(URLQueryItem(name: "type", value: feedType), at: 0) }
          comps.queryItems = items
          guard let u = comps.url, let body = try? await self.httpGetText(u) else { return [] }
          return self.parseHearThisTracks(mountId: source.id, rawJson: body)
        }
      }
      for await b in group { all.append(contentsOf: b) }
    }
    return dedupeAndShuffle(all, shuffle: randomize, maxItems: limit)
  }

  private func searchHearThis(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let p1 = (max(1, page) - 1) * 2 + 1
    let pages = limit > 20 ? [p1, p1 + 1] : [p1]
    var all: [TvFileEntry] = []
    await withTaskGroup(of: [TvFileEntry].self) { group in
      for p in pages {
        group.addTask {
          var comps = URLComponents(string: "https://api-v2.hearthis.at/search")!
          comps.queryItems = [
            URLQueryItem(name: "t", value: query),
            URLQueryItem(name: "page", value: "\(p)"),
            URLQueryItem(name: "count", value: "20")
          ]
          guard let u = comps.url, let body = try? await self.httpGetText(u) else { return [] }
          return self.parseHearThisTracks(mountId: source.id, rawJson: body)
        }
      }
      for await b in group { all.append(contentsOf: b) }
    }
    return dedupeAndShuffle(all, shuffle: randomize, maxItems: limit)
  }

  private func parseHearThisTracks(mountId: String, rawJson: String) -> [TvFileEntry] {
    guard let d = rawJson.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
    var out: [TvFileEntry] = []
    for item in arr {
      let id = TvApiClient.stringValue(item["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = TvApiClient.stringValue(item["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let streamUrl = TvApiClient.stringValue(item["stream_url"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if id.isEmpty || title.isEmpty || streamUrl.isEmpty { continue }
      let artist = TvApiClient.stringValue((item["user"] as? [String: Any])?["username"])
      let genre = TvApiClient.stringValue(item["genre"])
      let thumb = TvApiClient.stringValue(item["artwork_url"], fallback: TvApiClient.stringValue(item["thumb"]))
      out.append(
        TvFileEntry(
          name: artist.isEmpty ? "\(title).mp3" : "\(artist) - \(title).mp3",
          path: "hearthis::\(id)",
          size: 0,
          modTime: genre,
          isDir: false,
          isMp4: false,
          ext: ".mp3",
          mountId: mountId,
          sourceKind: .server,
          rawDownloadUrl: streamUrl,
          thumbUrl: thumb
        )
      )
    }
    return out
  }

  private func searchCustomMeting(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let base = source.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty { return [] }
    let server = source.serverParam.isEmpty ? "netease" : source.serverParam
    guard var comps = URLComponents(string: base) else { return [] }
    comps.queryItems = [
      URLQueryItem(name: "server", value: server),
      URLQueryItem(name: "type", value: "search"),
      URLQueryItem(name: "id", value: query),
      URLQueryItem(name: "keyword", value: query),
      URLQueryItem(name: "page", value: "\(page)"),
      URLQueryItem(name: "limit", value: "\(limit)")
    ]
    guard let u = comps.url,
          let body = try? await httpGetText(u),
          let d = body.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
    let skipCount = (page > 1 && arr.count > limit) ? (page - 1) * limit : 0
    var out: [TvFileEntry] = []
    for item in arr.dropFirst(skipCount).prefix(limit) {
      let title = TvApiClient.stringValue(item["name"], fallback: TvApiClient.stringValue(item["title"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let artist = TvApiClient.stringValue(item["artist"], fallback: TvApiClient.stringValue(item["author"])).trimmingCharacters(in: .whitespacesAndNewlines)
      let url = TvApiClient.stringValue(item["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let id = TvApiClient.stringValue(item["url_id"], fallback: TvApiClient.stringValue(item["id"])).trimmingCharacters(in: .whitespacesAndNewlines)
      if title.isEmpty || (url.isEmpty && id.isEmpty) { continue }
      var effUrl = url
      if effUrl.isEmpty, var uc = URLComponents(string: base) {
        uc.queryItems = [
          URLQueryItem(name: "server", value: server),
          URLQueryItem(name: "type", value: "url"),
          URLQueryItem(name: "id", value: id)
        ]
        effUrl = uc.string ?? ""
      }
      if effUrl.isEmpty { continue }
      out.append(
        TvFileEntry(
          name: artist.isEmpty ? "\(title).mp3" : "\(artist) - \(title).mp3",
          path: "custom_meting::\(source.id)::\(!id.isEmpty ? id : "\(out.count)")",
          size: 0,
          modTime: "",
          isDir: false,
          isMp4: false,
          ext: ".mp3",
          mountId: source.id,
          sourceKind: .server,
          rawDownloadUrl: effUrl,
          thumbUrl: TvApiClient.stringValue(item["pic"])
        )
      )
    }
    return dedupeAndShuffle(out, shuffle: randomize, maxItems: limit)
  }

  private func cleanBase(_ url: String) -> String {
    var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
    if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
      s = "https://\(s)"
    }
    while s.hasSuffix("/") { s.removeLast() }
    return s
  }

  private func subsonicAuthItems(_ source: TvOpenMusicSourceConfig) -> [URLQueryItem] {
    let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
    let salt = String((0..<8).map { _ in chars.randomElement()! })
    let digest = Insecure.MD5.hash(data: Data("\(source.password)\(salt)".utf8))
    let token = digest.map { String(format: "%02x", $0) }.joined()
    return [
      URLQueryItem(name: "u", value: source.username),
      URLQueryItem(name: "t", value: token),
      URLQueryItem(name: "s", value: salt),
      URLQueryItem(name: "v", value: "1.16.1"),
      URLQueryItem(name: "c", value: "LiuguangHiFiTV"),
      URLQueryItem(name: "f", value: "json")
    ]
  }

  private func browseOpenSubsonic(
    source: TvOpenMusicSourceConfig,
    mode: String,
    limit: Int,
    page: Int,
    randomize: Bool
  ) async -> [TvFileEntry] {
    let base = cleanBase(source.baseUrl)
    if !randomize && (mode == "newest" || mode == "frequent"),
       var comps = URLComponents(string: "\(base)/rest/getAlbumList2.view") {
      comps.queryItems = subsonicAuthItems(source) + [
        URLQueryItem(name: "type", value: mode),
        URLQueryItem(name: "size", value: "8"),
        URLQueryItem(name: "offset", value: "\(max(0, (page - 1) * 6))")
      ]
      if let u = comps.url,
         let body = try? await httpGetText(u),
         let d = body.data(using: .utf8),
         let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
         let resp = json["subsonic-response"] as? [String: Any],
         let al2 = resp["albumList2"] as? [String: Any],
         let albums = al2["album"] as? [[String: Any]] {
        var tracks: [TvFileEntry] = []
        for alb in albums.prefix(6) {
          let albId = TvApiClient.stringValue(alb["id"])
          if albId.isEmpty { continue }
          if var dComps = URLComponents(string: "\(base)/rest/getAlbum.view") {
            dComps.queryItems = subsonicAuthItems(source) + [URLQueryItem(name: "id", value: albId)]
            if let du = dComps.url,
               let db = try? await httpGetText(du),
               let dd = db.data(using: .utf8),
               let dj = try? JSONSerialization.jsonObject(with: dd) as? [String: Any],
               let dr = dj["subsonic-response"] as? [String: Any],
               let da = dr["album"] as? [String: Any],
               let songs = da["song"] as? [[String: Any]] {
              tracks.append(contentsOf: parseSubsonicSongs(source: source, songs: songs))
            }
          }
        }
        if !tracks.isEmpty { return Array(tracks.prefix(limit)) }
      }
    }

    guard var comps = URLComponents(string: "\(base)/rest/getRandomSongs.view") else { return [] }
    comps.queryItems = subsonicAuthItems(source) + [URLQueryItem(name: "size", value: "\(limit)")]
    guard let u = comps.url,
          let body = try? await httpGetText(u),
          let d = body.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let resp = json["subsonic-response"] as? [String: Any],
          let rs = resp["randomSongs"] as? [String: Any],
          let songs = rs["song"] as? [[String: Any]] else { return [] }
    return parseSubsonicSongs(source: source, songs: songs)
  }

  private func searchOpenSubsonic(
    source: TvOpenMusicSourceConfig,
    query: String,
    limit: Int,
    page: Int
  ) async -> [TvFileEntry] {
    let base = cleanBase(source.baseUrl)
    guard var comps = URLComponents(string: "\(base)/rest/search3.view") else { return [] }
    comps.queryItems = subsonicAuthItems(source) + [
      URLQueryItem(name: "query", value: query),
      URLQueryItem(name: "songCount", value: "\(limit)"),
      URLQueryItem(name: "songOffset", value: "\(max(0, (page - 1) * limit))"),
      URLQueryItem(name: "albumCount", value: "0"),
      URLQueryItem(name: "artistCount", value: "0")
    ]
    guard let u = comps.url,
          let body = try? await httpGetText(u),
          let d = body.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let resp = json["subsonic-response"] as? [String: Any],
          let sr = resp["searchResult3"] as? [String: Any],
          let songs = sr["song"] as? [[String: Any]] else { return [] }
    return parseSubsonicSongs(source: source, songs: songs)
  }

  private func parseSubsonicSongs(source: TvOpenMusicSourceConfig, songs: [[String: Any]]) -> [TvFileEntry] {
    var out: [TvFileEntry] = []
    for s in songs {
      let id = TvApiClient.stringValue(s["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
      let title = TvApiClient.stringValue(s["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if id.isEmpty || title.isEmpty { continue }
      let artist = TvApiClient.stringValue(s["artist"])
      let suffix = TvApiClient.stringValue(s["suffix"], fallback: "mp3").lowercased()
      let size = Int64(TvApiClient.stringValue(s["size"])) ?? 0
      let coverId = TvApiClient.stringValue(s["coverArt"], fallback: id)
      let ext = ".\(suffix)"
      let encSrc = source.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? source.id
      let encId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
      let encCov = coverId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? coverId
      out.append(
        TvFileEntry(
          name: artist.isEmpty ? "\(title)\(ext)" : "\(artist) - \(title)\(ext)",
          path: "subsonic::\(source.id)::\(id)",
          size: size,
          modTime: TvApiClient.stringValue(s["album"]),
          isDir: false,
          isMp4: false,
          ext: ext,
          mountId: source.id,
          sourceKind: .server,
          rawDownloadUrl: "online://subsonic/\(encSrc)/\(encId)",
          thumbUrl: "online-pic://subsonic/\(encSrc)/\(encCov)"
        )
      )
    }
    return out
  }

  private func fetchCustomPlaylistUrl(source: TvOpenMusicSourceConfig) async -> [TvFileEntry] {
    guard let u = URL(string: source.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
          let body = try? await httpGetText(u) else { return [] }
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("[") || trimmed.hasPrefix("{"),
       let d = trimmed.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: d) {
      let list: [[String: Any]]
      if let a = obj as? [[String: Any]] {
        list = a
      } else if let m = obj as? [String: Any] {
        list = (m["songs"] as? [[String: Any]]) ?? (m["tracks"] as? [[String: Any]]) ?? []
      } else {
        list = []
      }
      var out: [TvFileEntry] = []
      for item in list {
        let title = TvApiClient.stringValue(item["name"], fallback: TvApiClient.stringValue(item["title"]))
        let artist = TvApiClient.stringValue(item["artist"], fallback: TvApiClient.stringValue(item["author"]))
        let stream = TvApiClient.stringValue(item["url"], fallback: TvApiClient.stringValue(item["src"]))
        if title.isEmpty || stream.isEmpty { continue }
        let ext = stream.lowercased().contains(".flac") ? ".flac" : ".mp3"
        out.append(
          TvFileEntry(
            name: artist.isEmpty ? "\(title)\(ext)" : "\(artist) - \(title)\(ext)",
            path: "m3u_json::\(source.id)::\(out.count)",
            size: 0,
            modTime: "",
            isDir: false,
            isMp4: false,
            ext: ext,
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: stream,
            thumbUrl: TvApiClient.stringValue(item["pic"], fallback: TvApiClient.stringValue(item["cover"]))
          )
        )
      }
      if !out.isEmpty { return out }
    }

    var out: [TvFileEntry] = []
    var pendingTitle = ""
    var pendingLogo = ""
    for rawLine in trimmed.components(separatedBy: .newlines) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { continue }
      if line.hasPrefix("#EXTINF:") {
        if let r = line.range(of: #"tvg-logo="([^"]+)""#, options: .regularExpression) {
          pendingLogo = String(line[r]).replacingOccurrences(of: "tvg-logo=\"", with: "").replacingOccurrences(of: "\"", with: "")
        }
        if let c = line.firstIndex(of: ",") {
          pendingTitle = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
      } else if !line.hasPrefix("#") && (line.hasPrefix("http://") || line.hasPrefix("https://")) {
        let title = pendingTitle.isEmpty ? "在线曲目 \(out.count + 1)" : pendingTitle
        let ext = line.lowercased().contains(".flac") ? ".flac" : ".mp3"
        out.append(
          TvFileEntry(
            name: title.hasSuffix(ext) ? title : "\(title)\(ext)",
            path: "m3u::\(source.id)::\(out.count)",
            size: 0,
            modTime: "",
            isDir: false,
            isMp4: false,
            ext: ext,
            mountId: source.id,
            sourceKind: .server,
            rawDownloadUrl: line,
            thumbUrl: pendingLogo
          )
        )
        pendingTitle = ""
        pendingLogo = ""
      }
    }
    return out
  }

  // MARK: - 4. Stream Endpoint, HD Cover & Synchronized LRC Resolution

  private func extractTitleAndArtist(entry: TvFileEntry, comps: URLComponents?) -> (title: String, artist: String) {
    let qItems = comps?.queryItems ?? []
    var title = qItems.first(where: { $0.name == "title" })?.value ?? ""
    var artist = qItems.first(where: { $0.name == "artist" })?.value ?? ""
    if !title.isEmpty { return (title, artist) }

    let stem = (entry.name as NSString).deletingPathExtension
    if let r = stem.range(of: " - ") {
      artist = String(stem[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      title = String(stem[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      title = stem.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return (title, artist)
  }

  private func lookupKuwoRid(title: String, artist: String) async -> String? {
    let q = [artist, title].filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty { return nil }
    var comps = URLComponents(string: "http://search.kuwo.cn/r.s")!
    comps.queryItems = [
      URLQueryItem(name: "all", value: q),
      URLQueryItem(name: "ft", value: "music"),
      URLQueryItem(name: "itemset", value: "web_2013"),
      URLQueryItem(name: "client", value: "kt"),
      URLQueryItem(name: "pn", value: "0"),
      URLQueryItem(name: "rn", value: "10"),
      URLQueryItem(name: "rformat", value: "json"),
      URLQueryItem(name: "encoding", value: "utf8"),
      URLQueryItem(name: "vipver", value: "1"),
      URLQueryItem(name: "show_copyright_off", value: "1")
    ]
    guard let url = comps.url,
          let body = try? await httpGetText(url, timeoutSec: 6),
          let parsed = Self.parseKuwoLooseJson(body),
          let abslist = parsed["abslist"] as? [[String: Any]] else { return nil }

    let tLower = title.lowercased()
    let aLower = artist.lowercased()
    var firstValid: String?
    var flacMatch: String?

    for item in abslist {
      let rid = TvApiClient.stringValue(item["DC_TARGETID"]).replacingOccurrences(of: "MUSIC_", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
      if rid.isEmpty { continue }
      let dur = Int(TvApiClient.stringValue(item["DURATION"])) ?? 0
      if dur > 0 && dur < 45 { continue }
      let sName = Self.unescapeMusicText(TvApiClient.stringValue(item["SONGNAME"])).lowercased()
      if !tLower.contains("伴奏") && sName.contains("伴奏") { continue }
      if firstValid == nil { firstValid = rid }
      let sArtist = Self.unescapeMusicText(TvApiClient.stringValue(item["ARTIST"])).lowercased()
      let isFlac = "\(TvApiClient.stringValue(item["MINFO"])) \(TvApiClient.stringValue(item["FORMATS"]))".lowercased().contains("flac")
      let tOk = tLower.isEmpty || sName.contains(tLower) || tLower.contains(sName)
      let aOk = aLower.isEmpty || sArtist.contains(aLower)
      if tOk && aOk && isFlac { return rid }
      if tOk && isFlac && flacMatch == nil { flacMatch = rid }
    }
    return flacMatch ?? firstValid
  }

  private func tryResolveLosslessByRidOrQuery(
    rid: String?,
    title: String,
    artist: String,
    label: String
  ) async -> (url: String, headers: [String: String], subtitle: String)? {
    var effRid = (rid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if effRid.isEmpty {
      effRid = (await lookupKuwoRid(title: title, artist: artist)) ?? ""
    }
    guard !effRid.isEmpty else { return nil }

    for br in ["2000kflac", "320kmp3"] {
      var comps = URLComponents(string: "http://nmobi.kuwo.cn/mobi.s")!
      comps.queryItems = [
        URLQueryItem(name: "f", value: "web"),
        URLQueryItem(name: "user", value: "0"),
        URLQueryItem(name: "type", value: "convert_url_with_sign"),
        URLQueryItem(name: "br", value: br),
        URLQueryItem(name: "source", value: "kwplayer_ar_5.1.0.0_B_jiakong_vh.apk"),
        URLQueryItem(name: "rid", value: effRid)
      ]
      if let u = comps.url,
         let body = try? await httpGetText(u, timeoutSec: 6),
         let d = body.data(using: .utf8),
         let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
         let data = json["data"] as? [String: Any] {
        let streamUrl = TvApiClient.stringValue(data["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let dur = Int(TvApiClient.stringValue(data["duration"])) ?? 0
        let fmt = TvApiClient.stringValue(data["format"]).lowercased()
        let realBr = TvApiClient.stringValue(data["bitrate"])
        if streamUrl.hasPrefix("http") && (dur == 0 || dur > 30) {
          let isFlac = fmt == "flac" || streamUrl.lowercased().contains(".flac")
          let qNote = isFlac
            ? "FLAC 无损直连\(!realBr.isEmpty ? " (\(realBr)kbps)" : "")"
            : "\(!realBr.isEmpty ? "\(realBr)kbps " : "")高清直连"
          return (streamUrl, ["User-Agent": Self.defaultUserAgent], "\(label) · \(qNote)")
        }
      }
    }

    var antiComps = URLComponents(string: "http://antiserver.kuwo.cn/anti.s")!
    antiComps.queryItems = [
      URLQueryItem(name: "type", value: "convert_url3"),
      URLQueryItem(name: "br", value: "320kmp3"),
      URLQueryItem(name: "format", value: "mp3"),
      URLQueryItem(name: "rid", value: "MUSIC_\(effRid)")
    ]
    if let u = antiComps.url,
       let body = try? await httpGetText(u, timeoutSec: 6),
       let d = body.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
      let streamUrl = TvApiClient.stringValue(json["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
      if streamUrl.hasPrefix("http") {
        return (streamUrl, ["User-Agent": Self.defaultUserAgent], "\(label) · 320kbps 高清直连")
      }
    }
    return nil
  }

  func resolveOnlineTrackEndpoint(_ entry: TvFileEntry) async throws -> (url: String, headers: [String: String], subtitle: String) {
    let raw = entry.rawDownloadUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    let label = sourceDisplayName(entry.mountId)

    if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
      var hdrs = ["User-Agent": Self.defaultUserAgent]
      if raw.contains("163.com") || raw.contains("126.net") { hdrs["Referer"] = "https://music.163.com/" }
      if raw.contains("joox.com") { hdrs["Referer"] = "https://www.joox.com/" }
      return (raw, hdrs, "\(label) · 在线直连")
    }

    guard let comps = URLComponents(string: raw), comps.scheme == "online", let host = comps.host else {
      throw NSError(domain: "TvOpenMusic", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的在线音源链接"])
    }

    let pathSegs = comps.path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
    let qItems = comps.queryItems ?? []

    switch host {
    case "joox", "gdstudio":
      let ridHint = qItems.first(where: { $0.name == "rid" })?.value
        ?? (pathSegs.first?.hasPrefix("kw_") == true ? String(pathSegs.first!.dropFirst(3)) : "")
      let meta = extractTitleAndArtist(entry: entry, comps: comps)
      if let lossless = await tryResolveLosslessByRidOrQuery(rid: ridHint, title: meta.title, artist: meta.artist, label: label) {
        return lossless
      }
      if !meta.title.isEmpty {
        let neHits = await searchNetEaseDirectWeb(mountId: entry.mountId, query: "\(meta.artist) \(meta.title)", limit: 3)
        if let first = neHits.first {
          let neId = first.path.replacingOccurrences(of: "netease::", with: "")
          return ("https://music.163.com/song/media/outer/url?id=\(neId).mp3", ["User-Agent": Self.defaultUserAgent, "Referer": "https://music.163.com/"], "\(label) · 官方外链直连")
        }
      }
      throw NSError(domain: "TvOpenMusic", code: -2, userInfo: [NSLocalizedDescriptionKey: "该曲目暂无可用无损直链，请尝试切换其他曲目或音源"])

    case "netease":
      let songId = pathSegs.first ?? ""
      let metingHint = qItems.first(where: { $0.name == "meting_url" })?.value ?? ""
      if metingHint.hasPrefix("http") {
        return (metingHint, ["User-Agent": Self.defaultUserAgent], "\(label) · Meting 直连")
      }
      let meta = extractTitleAndArtist(entry: entry, comps: comps)
      if !meta.title.isEmpty,
         let lossless = await tryResolveLosslessByRidOrQuery(rid: nil, title: meta.title, artist: meta.artist, label: label) {
        return lossless
      }
      return ("https://music.163.com/song/media/outer/url?id=\(songId).mp3", ["User-Agent": Self.defaultUserAgent, "Referer": "https://music.163.com/"], "\(label) · 官方外链直连")

    case "archive":
      let identifier = pathSegs.first ?? ""
      guard let metaUrl = URL(string: "https://archive.org/metadata/\(identifier)"),
            let body = try? await httpGetText(metaUrl),
            let d = body.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
            let files = json["files"] as? [[String: Any]] else {
        throw NSError(domain: "TvOpenMusic", code: -3, userInfo: [NSLocalizedDescriptionKey: "无法获取 Archive.org 曲目元数据"])
      }
      var bestFlac: String?
      var bestMp3: String?
      var bestOgg: String?
      for f in files {
        let n = TvApiClient.stringValue(f["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n.hasPrefix("_") { continue }
        let lower = n.lowercased()
        if lower.hasSuffix(".flac") && bestFlac == nil { bestFlac = n }
        else if lower.hasSuffix(".mp3") && bestMp3 == nil { bestMp3 = n }
        else if (lower.hasSuffix(".ogg") || lower.hasSuffix(".opus")) && bestOgg == nil { bestOgg = n }
      }
      guard let chosen = bestFlac ?? bestMp3 ?? bestOgg else {
        throw NSError(domain: "TvOpenMusic", code: -4, userInfo: [NSLocalizedDescriptionKey: "未找到可流式播放的 FLAC/MP3 音轨"])
      }
      let encId = identifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? identifier
      let encFile = chosen.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
      return ("https://archive.org/download/\(encId)/\(encFile)", ["User-Agent": Self.defaultUserAgent], "\(label) · \(bestFlac != nil ? "FLAC 无损馆藏" : "MP3 馆藏直连")")

    case "subsonic":
      let srcId = pathSegs.count > 0 ? pathSegs[0] : ""
      let songId = pathSegs.count > 1 ? pathSegs[1] : ""
      guard let src = sourceById(srcId),
            var sc = URLComponents(string: "\(cleanBase(src.baseUrl))/rest/stream.view") else {
        throw NSError(domain: "TvOpenMusic", code: -5, userInfo: [NSLocalizedDescriptionKey: "未找到对应的 OpenSubsonic 音源配置"])
      }
      sc.queryItems = subsonicAuthItems(src) + [URLQueryItem(name: "id", value: songId)]
      return (sc.string ?? "", ["User-Agent": Self.defaultUserAgent], "\(src.name) · OpenSubsonic 原生无损流")

    default:
      throw NSError(domain: "TvOpenMusic", code: -6, userInfo: [NSLocalizedDescriptionKey: "未知在线音乐协议: \(host)"])
    }
  }

  func resolveTrackCoverUrl(_ entry: TvFileEntry) async -> String? {
    let raw = entry.thumbUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if raw.isEmpty { return nil }
    if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
    let norm = raw.replacingOccurrences(of: "online_pic://", with: "online-pic://")
    guard let comps = URLComponents(string: norm), comps.scheme == "online-pic", let host = comps.host else { return nil }
    let segs = comps.path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }

    if host == "joox", let rid = segs.first, !rid.isEmpty {
      var ic = URLComponents(string: "http://m.kuwo.cn/newh5/singles/songinfoandlrc")!
      ic.queryItems = [URLQueryItem(name: "musicId", value: rid)]
      if let u = ic.url,
         let body = try? await httpGetText(u, timeoutSec: 5),
         let d = body.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
         let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
         let data = json["data"] as? [String: Any],
         let info = data["songinfo"] as? [String: Any] {
        let pic = TvApiClient.stringValue(info["pic"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if pic.hasPrefix("http") {
          return pic.replacingOccurrences(of: "/240/", with: "/500/")
        }
      }
    } else if host == "subsonic", segs.count >= 2, let src = sourceById(segs[0]),
              var sc = URLComponents(string: "\(cleanBase(src.baseUrl))/rest/getCoverArt.view") {
      sc.queryItems = subsonicAuthItems(src) + [
        URLQueryItem(name: "id", value: segs[1]),
        URLQueryItem(name: "size", value: "500")
      ]
      return sc.string
    }
    return nil
  }

  func fetchTrackRawLrc(_ entry: TvFileEntry) async -> String? {
    let raw = entry.rawDownloadUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let comps = URLComponents(string: raw), comps.scheme == "online", let host = comps.host else { return nil }
    let qItems = comps.queryItems ?? []
    let segs = comps.path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }

    if host == "joox" || host == "gdstudio" {
      let jooxId = qItems.first(where: { $0.name == "joox_id" })?.value ?? ""
      if !jooxId.isEmpty {
        var lc = URLComponents(string: "https://api.joox.com/web-fcgi-bin/web_lyric")!
        lc.queryItems = [
          URLQueryItem(name: "musicid", value: jooxId),
          URLQueryItem(name: "lang", value: "zh_TW"),
          URLQueryItem(name: "country", value: "hk")
        ]
        if let u = lc.url,
           let body = try? await httpGetText(u, headers: Self.jooxHkHeaders, timeoutSec: 5),
           let sIdx = body.firstIndex(of: "{"),
           let eIdx = body.lastIndex(of: "}"),
           sIdx < eIdx,
           let d = String(body[sIdx...eIdx]).data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
          let b64 = TvApiClient.stringValue(json["lyric"]).trimmingCharacters(in: .whitespacesAndNewlines)
          if !b64.isEmpty, let ld = Data(base64Encoded: b64), let lrc = String(data: ld, encoding: .utf8), !lrc.isEmpty {
            return lrc
          }
        }
      }

      var rid = qItems.first(where: { $0.name == "rid" })?.value ?? ""
      if rid.isEmpty {
        let meta = extractTitleAndArtist(entry: entry, comps: comps)
        rid = (await lookupKuwoRid(title: meta.title, artist: meta.artist)) ?? ""
      }
      if !rid.isEmpty {
        return await fetchKuwoFormattedLrc(rid: rid)
      }
    } else if host == "netease" {
      let lrcUrl = qItems.first(where: { $0.name == "lrc_url" })?.value ?? ""
      if lrcUrl.hasPrefix("http"), let u = URL(string: lrcUrl),
         let lrc = try? await httpGetText(u, timeoutSec: 5), !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return lrc
      }
      if let songId = segs.first, !songId.isEmpty {
        var lc = URLComponents(string: "https://music.163.com/api/song/lyric")!
        lc.queryItems = [
          URLQueryItem(name: "id", value: songId),
          URLQueryItem(name: "lv", value: "1"),
          URLQueryItem(name: "kv", value: "1"),
          URLQueryItem(name: "tv", value: "-1")
        ]
        if let u = lc.url,
           let body = try? await httpGetText(u, headers: ["Referer": "https://music.163.com/"], timeoutSec: 5),
           let d = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let lrcObj = json["lrc"] as? [String: Any] {
          let lrc = TvApiClient.stringValue(lrcObj["lyric"]).trimmingCharacters(in: .whitespacesAndNewlines)
          if !lrc.isEmpty { return lrc }
        }
      }
    }
    return nil
  }

  private func fetchKuwoFormattedLrc(rid: String) async -> String? {
    var ic = URLComponents(string: "http://m.kuwo.cn/newh5/singles/songinfoandlrc")!
    ic.queryItems = [URLQueryItem(name: "musicId", value: rid)]
    guard let u = ic.url,
          let body = try? await httpGetText(u, timeoutSec: 5),
          let d = body.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let data = json["data"] as? [String: Any],
          let lrclist = data["lrclist"] as? [[String: Any]],
          !lrclist.isEmpty else { return nil }
    var lines: [String] = []
    for row in lrclist {
      let sec = Double(TvApiClient.stringValue(row["time"])) ?? 0
      let text = Self.unescapeMusicText(TvApiClient.stringValue(row["lineLyric"]))
      if text.isEmpty { continue }
      let mins = Int(sec) / 60
      let rem = sec - Double(mins * 60)
      lines.append(String(format: "[%02d:%05.2f]%@", mins, rem, text))
    }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
}
