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
    private let queueKey = DispatchSpecificKey<Void>()

    // All mutable fields below are strictly accessed on `queue`.
    private var browseRef: DNSServiceRef?
    private var browseContext: BrowseContext?
    private var resolveRefs: [String: DNSServiceRef] = [:]
    private var resolveContexts: [String: ResolveContext] = [:]
    private var addrRefs: [String: DNSServiceRef] = [:]
    private var addrContexts: [String: AddrContext] = [:]
    private var pendingHostnames: [String: (displayName: String, hostname: String, port: UInt16)] = [:]
    private var discovered: [String: DiscoveredRFBHost] = [:]
    private var onChange: (@Sendable ([DiscoveredRFBHost]) -> Void)?
    private var generation: UInt64 = 0

    public init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        // Synchronously deallocate every DNSServiceRef and release owned contexts on `queue`
        // so no DNS-SD callback can ever outlive this browser or its context objects.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            teardownOnQueue()
            onChange = nil
        } else {
            queue.sync {
                teardownOnQueue()
                onChange = nil
            }
        }
    }

    public func start(onChange: @escaping @Sendable ([DiscoveredRFBHost]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.generation &+= 1
            let activeGeneration = self.generation
            let hadDiscovered = !self.discovered.isEmpty
            self.teardownOnQueue()
            self.onChange = onChange

            let ctx = BrowseContext(browser: self)
            let opaque = Unmanaged.passUnretained(ctx).toOpaque()
            var ref: DNSServiceRef?
            let err = DNSServiceBrowse(
                &ref,
                0,
                0,
                Self.serviceType,
                "local.",
                rfbBrowseCallback,
                opaque
            )
            guard err == kDNSServiceErr_NoError, let ref else {
                rfbBonjourLog.error("DNSServiceBrowse(_rfb._tcp) failed: \(err)")
                if hadDiscovered { self.emitOnQueue() }
                return
            }
            let queueErr = DNSServiceSetDispatchQueue(ref, self.queue)
            guard queueErr == kDNSServiceErr_NoError else {
                rfbBonjourLog.error("DNSServiceSetDispatchQueue(browse) failed: \(queueErr)")
                DNSServiceRefDeallocate(ref)
                if hadDiscovered { self.emitOnQueue() }
                return
            }
            self.browseContext = ctx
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
            guard let self else { return }
            self.generation &+= 1
            self.teardownOnQueue()
            self.onChange = nil
        }
    }

    private func teardownOnQueue() {
        if let browseRef {
            DNSServiceRefDeallocate(browseRef)
            self.browseRef = nil
        }
        self.browseContext = nil
        for ref in resolveRefs.values { DNSServiceRefDeallocate(ref) }
        resolveRefs.removeAll()
        resolveContexts.removeAll()
        for ref in addrRefs.values { DNSServiceRefDeallocate(ref) }
        addrRefs.removeAll()
        addrContexts.removeAll()
        pendingHostnames.removeAll()
        discovered.removeAll()
    }

    private func removeResolveOnQueue(serviceKey: String, expectedContext: ResolveContext? = nil) {
        if let expectedContext, resolveContexts[serviceKey] !== expectedContext {
            return
        }
        if let ref = resolveRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(ref)
        }
        resolveContexts.removeValue(forKey: serviceKey)
    }

    private func removeAddrOnQueue(serviceKey: String, expectedContext: AddrContext? = nil) {
        if let expectedContext, addrContexts[serviceKey] !== expectedContext {
            return
        }
        if let ref = addrRefs.removeValue(forKey: serviceKey) {
            DNSServiceRefDeallocate(ref)
        }
        addrContexts.removeValue(forKey: serviceKey)
    }

    fileprivate func handleBrowseError(_ errorCode: DNSServiceErrorType, context: BrowseContext) {
        rfbBonjourLog.error("DNSServiceBrowse callback error: \(errorCode)")
        guard browseContext === context else { return }
        if let browseRef {
            DNSServiceRefDeallocate(browseRef)
            self.browseRef = nil
        }
        browseContext = nil
    }

    fileprivate func handleBrowse(
        flags: DNSServiceFlags,
        interfaceIndex: UInt32,
        name: String,
        regtype: String,
        domain: String,
        context: BrowseContext
    ) {
        guard browseContext === context else { return }
        let key = "\(name).\(regtype)\(domain)"
        let isAdd = (flags & DNSServiceFlags(kDNSServiceFlagsAdd)) != 0
        if isAdd {
            startResolve(serviceKey: key, interfaceIndex: interfaceIndex, name: name, regtype: regtype, domain: domain)
        } else {
            removeResolveOnQueue(serviceKey: key)
            removeAddrOnQueue(serviceKey: key)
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
        removeResolveOnQueue(serviceKey: serviceKey)
        let ctx = ResolveContext(browser: self, serviceKey: serviceKey, displayName: name)
        let opaque = Unmanaged.passUnretained(ctx).toOpaque()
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
            rfbBonjourLog.error("DNSServiceResolve failed for \(serviceKey, privacy: .public): \(err)")
            return
        }
        let queueErr = DNSServiceSetDispatchQueue(ref, queue)
        guard queueErr == kDNSServiceErr_NoError else {
            rfbBonjourLog.error("DNSServiceSetDispatchQueue(resolve) failed: \(queueErr)")
            DNSServiceRefDeallocate(ref)
            return
        }
        resolveContexts[serviceKey] = ctx
        resolveRefs[serviceKey] = ref
    }

    fileprivate func handleResolveError(_ errorCode: DNSServiceErrorType, context: ResolveContext) {
        let key = context.serviceKey
        rfbBonjourLog.error("DNSServiceResolve callback error for \(key, privacy: .public): \(errorCode)")
        removeResolveOnQueue(serviceKey: key, expectedContext: context)
    }

    fileprivate func handleResolve(
        context: ResolveContext,
        hostTarget: String,
        portNetworkOrder: UInt16,
        interfaceIndex: UInt32
    ) {
        let serviceKey = context.serviceKey
        let displayName = context.displayName
        guard resolveContexts[serviceKey] === context else { return }
        removeResolveOnQueue(serviceKey: serviceKey, expectedContext: context)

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
        removeAddrOnQueue(serviceKey: serviceKey)
        let ctx = AddrContext(browser: self, serviceKey: serviceKey)
        let opaque = Unmanaged.passUnretained(ctx).toOpaque()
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
            rfbBonjourLog.error("DNSServiceGetAddrInfo failed for \(serviceKey, privacy: .public): \(err)")
            return
        }
        let queueErr = DNSServiceSetDispatchQueue(ref, queue)
        guard queueErr == kDNSServiceErr_NoError else {
            rfbBonjourLog.error("DNSServiceSetDispatchQueue(addrInfo) failed: \(queueErr)")
            DNSServiceRefDeallocate(ref)
            return
        }
        addrContexts[serviceKey] = ctx
        addrRefs[serviceKey] = ref
    }

    fileprivate func handleAddrInfoError(
        _ errorCode: DNSServiceErrorType,
        flags: DNSServiceFlags,
        context: AddrContext
    ) {
        let key = context.serviceKey
        let moreComing = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
        guard addrContexts[key] === context else { return }
        if errorCode != kDNSServiceErr_NoSuchRecord || !moreComing {
            rfbBonjourLog.error("DNSServiceGetAddrInfo callback error for \(key, privacy: .public): \(errorCode)")
            removeAddrOnQueue(serviceKey: key, expectedContext: context)
        }
    }

    fileprivate func handleAddrInfo(
        context: AddrContext,
        flags: DNSServiceFlags,
        sockaddrPtr: UnsafePointer<sockaddr>?
    ) {
        let serviceKey = context.serviceKey
        guard addrContexts[serviceKey] === context else { return }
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
        if !moreComing {
            removeAddrOnQueue(serviceKey: serviceKey, expectedContext: context)
        }
    }

    private func emitOnQueue() {
        let sorted = discovered.values.sorted {
            let nameCmp = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            return $0.id < $1.id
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

private final class BrowseContext {
    weak var browser: RFBBonjourBrowser?
    init(browser: RFBBonjourBrowser) {
        self.browser = browser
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
    guard let context else { return }
    let ctx = Unmanaged<BrowseContext>.fromOpaque(context).takeUnretainedValue()
    guard let browser = ctx.browser else { return }
    guard errorCode == kDNSServiceErr_NoError else {
        browser.handleBrowseError(errorCode, context: ctx)
        return
    }
    guard let serviceName, let regtype, let replyDomain else { return }
    browser.handleBrowse(
        flags: flags,
        interfaceIndex: interfaceIndex,
        name: String(cString: serviceName),
        regtype: String(cString: regtype),
        domain: String(cString: replyDomain),
        context: ctx
    )
}

private let rfbResolveCallback: DNSServiceResolveReply = { _, _, interfaceIndex, errorCode, _, hosttarget, port, _, _, context in
    guard let context else { return }
    let ctx = Unmanaged<ResolveContext>.fromOpaque(context).takeUnretainedValue()
    guard let browser = ctx.browser else { return }
    guard errorCode == kDNSServiceErr_NoError, let hosttarget else {
        browser.handleResolveError(errorCode, context: ctx)
        return
    }
    browser.handleResolve(
        context: ctx,
        hostTarget: String(cString: hosttarget),
        portNetworkOrder: port,
        interfaceIndex: interfaceIndex
    )
}

private let rfbAddrInfoCallback: DNSServiceGetAddrInfoReply = { _, flags, _, errorCode, _, address, _, context in
    guard let context else { return }
    let ctx = Unmanaged<AddrContext>.fromOpaque(context).takeUnretainedValue()
    guard let browser = ctx.browser else { return }
    guard errorCode == kDNSServiceErr_NoError else {
        browser.handleAddrInfoError(errorCode, flags: flags, context: ctx)
        return
    }
    browser.handleAddrInfo(context: ctx, flags: flags, sockaddrPtr: address)
}
