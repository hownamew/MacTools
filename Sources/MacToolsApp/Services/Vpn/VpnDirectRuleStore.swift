import Foundation
import Observation

/// Hosts that must always bypass the proxy.
///
/// Government and some domestic service sites are only reachable from a local network, and a
/// remote exit node turns them into timeouts. The list is stored as plain hosts and emitted as
/// `DIRECT` rules ahead of the subscription's catch-all rule, so entries keep working while the
/// proxy is on.
@Observable
@MainActor
final class VpnDirectRuleStore {
    /// Hosts in the order they were added.
    private(set) var hosts: [String]

    /// Called after any change, so a running kernel can reload the rewritten config.
    @ObservationIgnored var onChange: (() -> Void)?

    private static let storageKey = "vpn.directHosts"

    init() {
        if let stored = UserDefaults.standard.stringArray(forKey: Self.storageKey) {
            hosts = stored
        } else {
            // Seeded once with the central government domain so the list is not empty on first
            // use; removing it later is permanent because the key then exists.
            hosts = ["gov.cn"]
        }
    }

    /// Adds a domain, URL or IPv4 address. Returns the message to show when it is rejected.
    @discardableResult
    func add(_ input: String) -> String? {
        guard let host = Self.normalize(input) else {
            return "请输入域名、网址或 IP 地址，例如 gov.cn"
        }
        guard !hosts.contains(host) else { return "该站点已在直连列表中" }
        hosts.append(host)
        persist()
        return nil
    }

    func remove(_ host: String) {
        hosts.removeAll { $0 == host }
        persist()
    }

    /// One `DIRECT` rule per host, in list order.
    var rules: [String] {
        hosts.map(Self.rule)
    }

    private func persist() {
        UserDefaults.standard.set(hosts, forKey: Self.storageKey)
        onChange?()
    }

    static func rule(for host: String) -> String {
        isIPv4(host)
            ? "IP-CIDR,\(host)/32,DIRECT,no-resolve"
            : "DOMAIN-SUFFIX,\(host),DIRECT"
    }

    /// Turns a pasted URL or bare host into the suffix the rule matches: `https://www.gov.cn/a`
    /// becomes `gov.cn`, so one entry covers every subdomain.
    static func normalize(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }

        if let url = URL(string: text), let host = url.host, !host.isEmpty {
            text = host
        }
        if let boundary = text.firstIndex(where: { "/?#".contains($0) }) {
            text = String(text[..<boundary])
        }
        if let colon = text.firstIndex(of: ":") {
            text = String(text[..<colon])
        }
        if text.hasPrefix("*.") {
            text.removeFirst(2)
        }
        if text.hasPrefix("www.") {
            text.removeFirst(4)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "."))

        guard !text.isEmpty, text.contains(".") else { return nil }
        guard text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }
        if isIPv4(text) { return text }

        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.contains(where: { $0.isEmpty || $0.hasPrefix("-") || $0.hasSuffix("-") }) else {
            return nil
        }
        return text
    }

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard part.count <= 3, let value = Int(part), (0...255).contains(value) else { return false }
            return part == "0" || !part.hasPrefix("0")
        }
    }
}
