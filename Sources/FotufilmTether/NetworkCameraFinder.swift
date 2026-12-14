#if os(macOS) || os(iOS)
import Darwin
import Foundation
#if os(macOS)
import SystemConfiguration
#endif
import dnssd

/// Finds cameras on the network while a scan session looks for one and none is on USB. A
/// camera is found three ways: it announces itself (Bonjour's `_ptp._tcp`, as PTP/IP cameras
/// do); it answers where a camera was before, where the person said one is, or at the network's
/// router, which a camera that makes its own Wi-Fi network is; or the one address
/// `FOTUFILM_TETHER_ADDRESS` names answers, which then is the only place looked.
///
/// Asking never waits: the looking is done behind, and an answer is what has been found so far.
final class NetworkCameraFinder {
    static let shared = NetworkCameraFinder()

    struct Options {
        /// The one address to look at, and nowhere else.
        var only: NetworkCameraAddress?
        /// Whether cameras that announce themselves are listened for.
        var listens = true
        var router: () -> String? = NetworkCameraFinder.router
        var memory = NetworkCameraMemory()
        /// Seconds between looks at the addresses, and how long one may take to answer.
        var every: TimeInterval = 3
        var patience: TimeInterval = 0.4
        /// Seconds a camera stays listed after it last answered, so one slow answer does not
        /// drop it.
        var hold: TimeInterval = 8
        /// Seconds after the last asking that the listening stops.
        var idle: TimeInterval = 10

        static var standard: Options {
            var options = Options()
            options.only = ProcessInfo.processInfo.environment["FOTUFILM_TETHER_ADDRESS"]
                .flatMap { NetworkCameraAddress($0) }
            return options
        }
    }

    private struct Found {
        var name: String
        var seen: Date
        /// Announced by the camera, so there for as long as its announcement stands.
        var announced = false
    }

    private let options: Options
    private let queue = DispatchQueue(label: "fotufilm-camera-finder")
    private let lock = NSLock()
    private var found: [NetworkCameraAddress: Found] = [:]
    private var asked = Date.distantPast
    private var looked = Date.distantPast
    private var looking = false
    private var said: NetworkCameraAddress?

    // The listening, on `queue` alone.
    private var browse: DNSServiceRef?
    private var resolves: [String: Resolve] = [:]

    init(options: Options = .standard) {
        self.options = options
    }

    deinit {
        resolves.values.forEach { $0.cancel() }
        if let browse { DNSServiceRefDeallocate(browse) }
    }

    /// The cameras found on the network so far. `address` is where the person said one is.
    /// The addresses are looked at behind the answer, which so comes at once; `patient`, the
    /// first look after a while is waited for instead, so that a camera on the network is in
    /// the same answer as the ones the caller already has.
    func cameras(address: String? = nil, patient: Bool = false) -> [TetherCameraDescription] {
        let now = Date()
        lock.lock()
        asked = now
        said = address.flatMap { NetworkCameraAddress($0) }
        let due = !looking && now.timeIntervalSince(looked) >= options.every
        let stale = now.timeIntervalSince(looked) > options.hold
        if due { looking = true }
        var listed = listedLocked(now)
        lock.unlock()
        if due, patient, stale {
            queue.sync { self.look() }
            listed = lock.withLock { listedLocked(Date()) }
        } else if due {
            queue.async { self.look() }
        }
        return listed
    }

    private func listedLocked(_ now: Date) -> [TetherCameraDescription] {
        found.filter { $0.value.announced || now.timeIntervalSince($0.value.seen) <= options.hold }
            .sorted { ($0.key.host, $0.key.port) < ($1.key.host, $1.key.port) }
            .map { TetherCameraDescription(id: $0.key.id, name: $0.value.name, connection: .network) }
    }

    private func look() {
        var candidates: [NetworkCameraAddress] = []
        if let only = options.only {
            candidates = [only]
        } else {
            if options.listens { listen() }
            let said = lock.withLock { self.said }
            let router = options.router().map { NetworkCameraAddress(host: $0) }
            for candidate in [said].compactMap({ $0 }) + options.memory.addresses + [router].compactMap({ $0 })
            where !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        // Each address is knocked at, no more: a camera is not spoken to until it is connected.
        var answered = [Bool](repeating: false, count: candidates.count)
        let patience = options.patience
        answered.withUnsafeMutableBufferPointer { answers in
            let answers = UnsafeMutableBufferPointer(rebasing: answers[...])
            DispatchQueue.concurrentPerform(iterations: candidates.count) { index in
                let socket = try? TetherSocket(host: candidates[index].host, port: candidates[index].port,
                                               timeout: patience)
                socket?.close()
                answers[index] = socket != nil
            }
        }
        let now = Date()
        lock.lock()
        for (candidate, answer) in zip(candidates, answered) where answer {
            if found[candidate]?.announced == true { continue }
            found[candidate] = Found(name: "Camera at \(candidate.host)", seen: now)
        }
        found = found.filter { $0.value.announced || now.timeIntervalSince($0.value.seen) <= options.hold }
        looked = now
        looking = false
        lock.unlock()
        queue.asyncAfter(deadline: .now() + options.idle + 0.1) { [weak self] in self?.rest() }
    }

    /// Stops listening once nobody has asked for a while.
    private func rest() {
        guard Date().timeIntervalSince(lock.withLock { asked }) >= options.idle else { return }
        resolves.values.forEach { $0.cancel() }
        resolves.removeAll()
        if let browse { DNSServiceRefDeallocate(browse) }
        browse = nil
        lock.withLock { found = found.filter { !$0.value.announced } }
    }

    #if os(macOS)
    /// The address of the network's router, as the system has it.
    static func router() -> String? {
        let state = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        return state?["Router"] as? String
    }
    #else
    /// The address of the network's router. The system does not say it here: it is taken to be
    /// the first address of the Wi-Fi network this device is on, which is where a camera that
    /// makes its own network is.
    static func router() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard String(cString: interface.ifa_name) == "en0",
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = interface.ifa_netmask else { continue }
            let here = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let net = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let router = (here & net) + 1
            guard net != 0, net != .max, router != here else { continue }
            return "\(router >> 24).\((router >> 16) & 255).\((router >> 8) & 255).\(router & 255)"
        }
        return nil
    }
    #endif

    // ── Cameras that announce themselves ──────────────────────────────────────────────────────

    /// One announced camera being asked where it is.
    private final class Resolve {
        let name: String
        unowned let finder: NetworkCameraFinder
        var reference: DNSServiceRef?
        var address: NetworkCameraAddress?

        init(name: String, finder: NetworkCameraFinder) {
            self.name = name
            self.finder = finder
        }

        func cancel() {
            if let reference { DNSServiceRefDeallocate(reference) }
            reference = nil
        }
    }

    private func listen() {
        guard browse == nil else { return }
        var reference: DNSServiceRef?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceBrowse(&reference, 0, 0, "_ptp._tcp", nil, { _, flags, interface, status, name, type, domain, context in
            guard status == kDNSServiceErr_NoError, let name, let type, let domain, let context else { return }
            let finder = Unmanaged<NetworkCameraFinder>.fromOpaque(context).takeUnretainedValue()
            finder.announced(String(cString: name), type: String(cString: type), domain: String(cString: domain),
                             interface: interface, there: flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0)
        }, context)
        guard status == kDNSServiceErr_NoError, let reference else { return }
        DNSServiceSetDispatchQueue(reference, queue)
        browse = reference
    }

    private func announced(_ name: String, type: String, domain: String, interface: UInt32, there: Bool) {
        let key = "\(name).\(type)\(domain)"
        if let gone = resolves.removeValue(forKey: key) {
            gone.cancel()
            if let address = gone.address { lock.withLock { found[address] = nil } }
        }
        guard there else { return }
        let resolve = Resolve(name: name, finder: self)
        let status = DNSServiceResolve(&resolve.reference, 0, interface, name, type, domain, { _, _, _, status, _, host, port, _, _, context in
            guard status == kDNSServiceErr_NoError, let host, let context else { return }
            let resolve = Unmanaged<Resolve>.fromOpaque(context).takeUnretainedValue()
            resolve.finder.resolved(resolve, host: String(cString: host), port: UInt16(bigEndian: port))
        }, Unmanaged.passUnretained(resolve).toOpaque())
        guard status == kDNSServiceErr_NoError, let reference = resolve.reference else { return }
        DNSServiceSetDispatchQueue(reference, queue)
        resolves[key] = resolve
    }

    private func resolved(_ resolve: Resolve, host: String, port: UInt16) {
        // Where it is has been said once; its leaving is heard from the listening.
        resolve.cancel()
        // The camera is where its name leads; the number is found off this queue, which a slow
        // answer would hold up.
        let named = host.hasSuffix(".") ? String(host.dropLast()) : host
        DispatchQueue.global(qos: .utility).async { [weak self, weak resolve] in
            let address = NetworkCameraAddress(host: Self.number(of: named) ?? named, port: port)
            self?.queue.async {
                guard let self, let resolve, self.resolves.values.contains(where: { $0 === resolve }) else { return }
                self.lock.withLock {
                    if let old = resolve.address, old != address { self.found[old] = nil }
                    self.found[address] = Found(name: resolve.name, seen: Date(), announced: true)
                }
                resolve.address = address
            }
        }
    }

    /// The IPv4 address of a host's name; nil when it has none.
    static func number(of host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &found) == 0, let first = found else { return nil }
        defer { freeaddrinfo(first) }
        var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &text, socklen_t(text.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: text)
    }
}
#endif
