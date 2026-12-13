import Foundation
import dnssd
import os

private let rfbBonjourLog = Logger(subsystem: "com.mesutcy.remotedesktop", category: "RFBBonjour")

/// A Mac advertising built-in macOS Screen Sharing (`_rfb._tcp`) on the local network.
public struct DiscoveredRFBHost: Identifiable, Hashable, Sendable {
    public var id: String { serviceKey }
    public let serviceKey: String
    public let displayName: String
    public let hostname: String
    public let resolvedIP: String?
    public let port: UInt16
    public let lastSeen: Date

    /// Best host address to dial: numeric IP if resolved on LAN, otherwise Bonjour `.local` hostname.
    public var connectHost: String {
        resolvedIP ?? hostname
    }

    public init(
        serviceKey: String,
        displayName: String,
        hostname: String,
        resolvedIP: String?,
        port: UInt16,
        lastSeen: Date = Date()
    ) {
        self.serviceKey = serviceKey
        self.displayName = displayName
        self.hostname = hostname
        self.resolvedIP = resolvedIP
        self.port = port
        self.lastSeen = lastSeen
    }
}

/// Non-blocking DNS-SD browser for `_rfb._tcp` (macOS Screen Sharing / VNC) services.
/// Driven on a dedicated GCD queue via `DNSServiceSetDispatchQueue` so it never blocks
/// the main thread and never opens speculative TCP connections during discovery.
public final class RFBBonjourBrowser: @unchecked Sendable {
    public static let serviceType = "_rfb._tcp"

    private let queue = DispatchQueue(label: "com.mesutcy.remotedesktop.rfb.bonjour", qos: .utility)
    private var browseRef: DNSServiceRef?
    private var resolveRefs: [String: DNSServiceRef] = [:]
    private var addrRefs: [String: DNSServiceRef] = [:]
    private var pendingHostnames: [String: (displayName: String, hostname: String, port: UInt16)] = [:]
    private var discovered: [String: DiscoveredRFBHost] = [:]
    private var onChange: (([DiscoveredRFBHost]) -> Void)?
    private var generation: UInt64 = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(onChange: @escaping @Sendable ([DiscoveredRFBHost]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            let activeGeneration = self.generation
            let hadDiscovered = !self.discovered.isEmpty
            self.teardownOnQueue()
            self.onChange = onChange

            var ref: DNSServiceRef?
            let context = Unmanaged.passUnretained(self).toOpaque()
            let err = DNSServiceBrowse(
                &ref,
                0,
                0,
                Self.serviceType,
                "local.",
                rfbBrowseCallback,
                context
            )
            guard err == kDNSServiceErr_NoError, let ref else {
                rfbBonjourLog.error("DNSServiceBrowse(_rfb._tcp) failed: \(err)")
                if hadDiscovered { self.emitOnQueue() }
                return
            }
            DNSServiceSetDispatchQueue(ref, self.queue)
            self.browseRef = ref

            // If we left Wi-Fi or Screen Sharing turned off on every Mac, mDNS may emit zero callbacks.
            // Sweep after a short grace window so stale LAN Macs clear without causing normal refresh flicker.
            self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.generation == activeGeneration, self.discovered.isEmpty else { return }
                self.emitOnQueue()
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.teardownOnQueue()
            self?.onChange = nil
        }
    }

    private func teardownOnQueue() {
        if let browseRef {
            DNSServiceRefDeallocate(browseRef)
            self.browseRef = nil
        }
        for ref in resolveRefs.values { DNSServiceRefDeallocate(ref) }
        resolveRefs.removeAll()
        for ref in addrRefs.values { DNSServiceRefDeallocate(ref) }
        addrRefs.removeAll()
        pendingHostnames.removeAll()
        discovered.removeAll()
    }

    fileprivate func handleBrowse(
        flags: DNSServiceFlags,
        interfaceIndex: UInt32,
        name: String,
        regtype: String,
        domain: String
    ) {
        let key = "\(name).\(regtype)\(domain)"
        let isAdd = (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0
        if isAdd {
            startResolve(serviceKey: key, interfaceIndex: interfaceIndex, name: name, regtype: regtype, domain: domain)
        } else {
            if let ref = resolveRefs.removeValue(forKey: key) { DNSServiceRefDeallocate(ref) }
            if let ref = addrRefs.removeValue(forKey: key) { DNSServiceRefDeallocate(ref) }
            pendingHostnames.removeValue(forKey: key)
            if discovered.removeValue(forKey: key) != nil {
                emitOnQueue()
            }
        }
    }

    private func startResolve(
        serviceKey: String,
        interfaceIndex: UInt32,
        name: String,
        regtype: String,
        domain: String
    ) {
        if let existing = resolveRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(existing)
        }
        let ctx = ResolveContext(browser: self, serviceKey: serviceKey, displayName: name)
        let opaque = Unmanaged.passRetained(ctx).toOpaque()
        var ref: DNSServiceRef?
        let err = DNSServiceResolve(
            &ref,
            0,
            interfaceIndex,
            name,
            regtype,
            domain,
            rfbResolveCallback,
            opaque
        )
        guard err == kDNSServiceErr_NoError, let ref else {
            Unmanaged<ResolveContext>.fromOpaque(opaque).release()
            return
        }
        DNSServiceSetDispatchQueue(ref, queue)
        resolveRefs[serviceKey] = ref
    }

    fileprivate func handleResolve(
        serviceKey: String,
        displayName: String,
        hostTarget: String,
        portNetworkOrder: UInt16,
        interfaceIndex: UInt32
    ) {
        if let ref = resolveRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(ref)
        }
        let port = UInt16(bigEndian: portNetworkOrder)
        let cleanHost = hostTarget.hasSuffix(".") ? String(hostTarget.dropLast()) : hostTarget
        pendingHostnames[serviceKey] = (displayName, cleanHost, port)

        // Publish immediately with `.local` hostname, then refine with numeric IPv4/IPv6.
        let existingIP = discovered[serviceKey]?.resolvedIP
        discovered[serviceKey] = DiscoveredRFBHost(
            serviceKey: serviceKey,
            displayName: displayName,
            hostname: cleanHost,
            resolvedIP: existingIP,
            port: port == 0 ? 5900 : port
        )
        emitOnQueue()

        startAddrInfo(serviceKey: serviceKey, hostTarget: hostTarget, interfaceIndex: interfaceIndex)
    }

    private func startAddrInfo(serviceKey: String, hostTarget: String, interfaceIndex: UInt32) {
        if let existing = addrRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(existing)
        }
        let ctx = AddrContext(browser: self, serviceKey: serviceKey)
        let opaque = Unmanaged.passRetained(ctx).toOpaque()
        var ref: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(
            &ref,
            0,
            interfaceIndex,
            DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6),
            hostTarget,
            rfbAddrInfoCallback,
            opaque
        )
        guard err == kDNSServiceErr_NoError, let ref else {
            Unmanaged<AddrContext>.fromOpaque(opaque).release()
            return
        }
        DNSServiceSetDispatchQueue(ref, queue)
        addrRefs[serviceKey] = ref
    }

    fileprivate func handleAddrInfo(
        serviceKey: String,
        flags: DNSServiceFlags,
        sockaddrPtr: UnsafePointer<sockaddr>?
    ) {
        let moreComing = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
        if let sockaddrPtr, let ip = numericAddress(from: sockaddrPtr), let meta = pendingHostnames[serviceKey] {
            // Prefer IPv4 over IPv6 when both resolve so users see clean LAN addresses.
            let currentIP = discovered[serviceKey]?.resolvedIP
            let isIPv4 = !ip.contains(":")
            let shouldUpdate = currentIP == nil || (isIPv4 && (currentIP?.contains(":") == true))
            if shouldUpdate {
                discovered[serviceKey] = DiscoveredRFBHost(
                    serviceKey: serviceKey,
                    displayName: meta.displayName,
                    hostname: meta.hostname,
                    resolvedIP: ip,
                    port: meta.port == 0 ? 5900 : meta.port
                )
                emitOnQueue()
            }
        }
        if !moreComing, let ref = addrRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(ref)
        }
    }

    private func emitOnQueue() {
        let sorted = discovered.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        let callback = onChange
        callback?(sorted)
    }

    private func numericAddress(from ptr: UnsafePointer<sockaddr>) -> String? {
        let family = Int32(ptr.pointee.sa_family)
        let length: socklen_t
        switch family {
        case AF_INET: length = socklen_t(MemoryLayout<sockaddr_in>.size)
        case AF_INET6: length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        default: return nil
        }
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(ptr, length, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        let ip = String(cString: buf)
        if ip.isEmpty || ip == "127.0.0.1" || ip == "::1" || ip.hasPrefix("fe80:") {
            return nil
        }
        return ip
    }
}

private final class ResolveContext {
    weak var browser: RFBBonjourBrowser?
    let serviceKey: String
    let displayName: String
    init(browser: RFBBonjourBrowser, serviceKey: String, displayName: String) {
        self.browser = browser
        self.serviceKey = serviceKey
        self.displayName = displayName
    }
}

private final class AddrContext {
    weak var browser: RFBBonjourBrowser?
    let serviceKey: String
    init(browser: RFBBonjourBrowser, serviceKey: String) {
        self.browser = browser
        self.serviceKey = serviceKey
    }
}

private let rfbBrowseCallback: DNSServiceBrowseReply = { _, flags, interfaceIndex, errorCode, serviceName, regtype, replyDomain, context in
    guard errorCode == kDNSServiceErr_NoError,
          let context,
          let serviceName,
          let regtype,
          let replyDomain else { return }
    let browser = Unmanaged<RFBBonjourBrowser>.fromOpaque(context).takeUnretainedValue()
    browser.handleBrowse(
        flags: flags,
        interfaceIndex: interfaceIndex,
        name: String(cString: serviceName),
        regtype: String(cString: regtype),
        domain: String(cString: replyDomain)
    )
}

private let rfbResolveCallback: DNSServiceResolveReply = { _, _, interfaceIndex, errorCode, _, hosttarget, port, _, _, context in
    guard let context else { return }
    let ctx = Unmanaged<ResolveContext>.fromOpaque(context).takeRetainedValue()
    guard errorCode == kDNSServiceErr_NoError, let hosttarget else { return }
    ctx.browser?.handleResolve(
        serviceKey: ctx.serviceKey,
        displayName: ctx.displayName,
        hostTarget: String(cString: hosttarget),
        portNetworkOrder: port,
        interfaceIndex: interfaceIndex
    )
}

private let rfbAddrInfoCallback: DNSServiceGetAddrInfoReply = { _, flags, _, errorCode, _, address, _, context in
    guard let context else { return }
    let moreComing = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
    let ctx: AddrContext
    if moreComing {
        ctx = Unmanaged<AddrContext>.fromOpaque(context).takeUnretainedValue()
    } else {
        ctx = Unmanaged<AddrContext>.fromOpaque(context).takeRetainedValue()
    }
    guard errorCode == kDNSServiceErr_NoError else { return }
    ctx.browser?.handleAddrInfo(serviceKey: ctx.serviceKey, flags: flags, sockaddrPtr: address)
}
