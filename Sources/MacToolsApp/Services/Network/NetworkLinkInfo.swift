import Darwin
import Foundation

/// Facts about the broadband link, shown as separate cards under the test controls.
struct NetworkLinkInfo: Codable, Equatable {
    var publicIP: String?
    var organization: String?
    var asn: String?
    /// City and province of the exit IP — the region the user's carrier link belongs to.
    var location: String?
    /// City and province of the CDN endpoint the test actually measured against.
    var nodeLocation: String?
}

/// Fills the node cards automatically.
///
/// `networkQuality` reports throughput only, so the exit IP and ISP come from public IP services,
/// and the test server location comes from resolving the endpoint the measurement talks to and
/// looking up that address. Several providers are tried in turn: ipinfo.io rate-limits shared
/// proxy exits, so ipwho.is and ip.sb keep the cards filled even when a proxy is on.
/// Every step is best-effort: a missing field leaves one card as "未获取" instead of blocking.
enum NetworkLinkInfoLoader {
    static let appleHost = "mensura.cdn-apple.com"
    static let cloudflareHost = "speed.cloudflare.com"

    static func fetch(serverHost: String?) async -> NetworkLinkInfo? {
        async let client = fetchClient()
        async let node = nodeLocation(host: serverHost)
        let (clientInfo, nodeLocation) = await (client, node)
        guard clientInfo != nil || nodeLocation != nil else { return nil }
        return NetworkLinkInfo(
            publicIP: clientInfo?.publicIP,
            organization: clientInfo?.organization,
            asn: clientInfo?.asn,
            location: clientInfo?.location,
            nodeLocation: nodeLocation
        )
    }

    // MARK: - Client IP and ISP

    private struct ClientInfo {
        var publicIP: String?
        var organization: String?
        var asn: String?
        var location: String?
    }

    private static func fetchClient() async -> ClientInfo? {
        // ipip.net answers for mainland carrier IPs with the province and city the address block
        // is registered to, which is far closer to the user than a global provider's guess. The
        // global providers still supply the AS number and stand in when ipip is unreachable.
        async let chinese = fetchClientFromIPIP()
        var provider = await fetchClientFromIPWho()
        if provider == nil { provider = await fetchClientFromIPSb() }
        if provider == nil { provider = await fetchClientFromIPInfo() }
        let local = await chinese

        guard provider != nil || local != nil else { return nil }
        var info = ClientInfo(
            publicIP: local?.publicIP ?? provider?.publicIP,
            organization: local?.organization ?? provider?.organization,
            asn: provider?.asn,
            location: local?.location ?? provider?.location
        )

        // Providers answer with the IPv6 exit on dual-stack links; the card reads better with a
        // plain IPv4 address, so ask again over IPv4 whenever the answer is missing or IPv6.
        if info.publicIP?.contains(":") ?? true, let ipv4 = await fetchIPv4() {
            info.publicIP = ipv4
        }
        return info
    }

    /// Parses ipip.net's plain-text answer, e.g. "当前 IP：1.2.3.4  来自于：中国 浙江 宁波  移动".
    private static func fetchClientFromIPIP() async -> ClientInfo? {
        guard let text = await fetchText("https://myip.ipip.net") else { return nil }
        let parts = text.components(separatedBy: "来自于：")
        guard parts.count == 2 else { return nil }
        let publicIP = parts[0]
            .replacingOccurrences(of: "当前 IP：", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var segments = parts[1]
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        if let first = segments.first, first == "中国" || first.lowercased() == "china" {
            segments.removeFirst()
        }
        var organization: String?
        if let last = segments.last, isCarrierName(last) {
            organization = last
            segments.removeLast()
        }
        let location = segments.reversed().joined(separator: " · ")
        guard !publicIP.isEmpty || !location.isEmpty else { return nil }
        return ClientInfo(
            publicIP: publicIP.isEmpty ? nil : publicIP,
            organization: organization.map(carrierDisplayName),
            asn: nil,
            location: location.isEmpty ? nil : location
        )
    }

    private static func isCarrierName(_ value: String) -> Bool {
        ["移动", "联通", "电信", "广电", "铁通", "教育网", "长城宽带", "鹏博", "歌华"]
            .contains { value.contains($0) }
    }

    private static func fetchClientFromIPWho() async -> ClientInfo? {
        guard let object = await fetchJSON("https://ipwho.is/"),
              object["success"] as? Bool != false
        else { return nil }
        let connection = object["connection"] as? [String: Any]
        let organization = (connection?["isp"] as? String) ?? (connection?["org"] as? String)
        let asn = (connection?["asn"] as? NSNumber).map { "AS\($0.intValue)" }
        return clientInfo(
            ip: object["ip"] as? String,
            organization: organization,
            asn: asn,
            location: place(
                city: object["city"] as? String,
                region: object["region"] as? String,
                country: object["country"] as? String
            )
        )
    }

    private static func fetchClientFromIPSb() async -> ClientInfo? {
        guard let object = await fetchJSON("https://api.ip.sb/geoip") else { return nil }
        let organization = (object["isp"] as? String) ?? (object["organization"] as? String)
        let asn = (object["asn"] as? NSNumber).map { "AS\($0.intValue)" }
        return clientInfo(
            ip: object["ip"] as? String,
            organization: organization,
            asn: asn,
            location: place(
                city: object["city"] as? String,
                region: object["region"] as? String,
                country: object["country"] as? String
            )
        )
    }

    private static func fetchClientFromIPInfo() async -> ClientInfo? {
        guard let object = await fetchJSON("https://ipinfo.io/json") else { return nil }
        let organization = (object["org"] as? String).map(stripASPrefix)
        return clientInfo(
            ip: object["ip"] as? String,
            organization: organization?.name,
            asn: organization?.asn,
            location: place(
                city: object["city"] as? String,
                region: object["region"] as? String,
                country: object["country"] as? String
            )
        )
    }

    private static func clientInfo(
        ip: String?,
        organization: String?,
        asn: String?,
        location: String?
    ) -> ClientInfo? {
        guard ip != nil || organization != nil || asn != nil || location != nil else { return nil }
        return ClientInfo(
            publicIP: ip,
            organization: organization.map(carrierDisplayName),
            asn: asn,
            location: location
        )
    }

    /// Short Chinese carrier name for the card; unknown operators keep the provider's wording.
    private static func carrierDisplayName(_ raw: String) -> String {
        let value = raw.lowercased()
        if value.contains("移动") || value.contains("china mobile") || value.contains("cmcc") { return "中国移动" }
        if value.contains("联通") || value.contains("china unicom") || value.contains("unicom") { return "中国联通" }
        if value.contains("电信") || value.contains("china telecom") || value.contains("chinanet") { return "中国电信" }
        if value.contains("广电") || value.contains("china broadcasting") || value.contains("broadnet") { return "中国广电" }
        if value.contains("cernet") || value.contains("education network") { return "中国教育网" }
        return raw
    }

    /// Turns "AS56041 China Mobile communications corporation" into a display name and AS number.
    private static func stripASPrefix(_ value: String) -> (name: String, asn: String?) {
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].hasPrefix("AS") else {
            return (value, nil)
        }
        return (parts[1], parts[0])
    }

    // MARK: - Server location

    /// Resolves a server host and looks its address up, so the card can name the real endpoint
    /// (Apple picks one per run, independent of the host used for DNS here).
    static func nodeLocation(host: String?) async -> String? {
        guard let host, let address = resolveIPv4(host) else { return nil }
        if let place = await lookupPlaceIPWho(address) { return place }
        if let place = await lookupPlaceIPSb(address) { return place }
        return await lookupPlaceIPInfo(address)
    }

    private static func lookupPlaceIPWho(_ address: String) async -> String? {
        guard let object = await fetchJSON("https://ipwho.is/\(address)"),
              object["success"] as? Bool != false
        else { return nil }
        return place(
            city: object["city"] as? String,
            region: object["region"] as? String,
            country: object["country"] as? String
        )
    }

    private static func lookupPlaceIPSb(_ address: String) async -> String? {
        guard let object = await fetchJSON("https://api.ip.sb/geoip/\(address)") else { return nil }
        return place(
            city: object["city"] as? String,
            region: object["region"] as? String,
            country: object["country"] as? String
        )
    }

    private static func lookupPlaceIPInfo(_ address: String) async -> String? {
        guard let object = await fetchJSON("https://ipinfo.io/\(address)/json") else { return nil }
        return place(
            city: object["city"] as? String,
            region: object["region"] as? String,
            country: object["country"] as? String
        )
    }

    /// "City · Region" with repeated names collapsed; the country stands in when both are absent.
    private static func place(city: String?, region: String?, country: String?) -> String? {
        var parts: [String] = []
        for raw in [city, region].compactMap({ $0 }) {
            let value = localizedPlace(raw)
            if !value.isEmpty && !parts.contains(value) { parts.append(value) }
        }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        if let country, !country.isEmpty { return localizedPlace(country) }
        return nil
    }

    /// Chinese names for the places the geo services report. Unknown values keep the original
    /// wording so foreign endpoints stay readable.
    private static func localizedPlace(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return placeNames[key] ?? raw
    }

    private static let placeNames: [String: String] = [
        // Provinces
        "jiangsu": "江苏省", "jiangsu sheng": "江苏省",
        "zhejiang": "浙江省", "zhejiang sheng": "浙江省",
        "guangdong": "广东省", "guangdong sheng": "广东省",
        "shandong": "山东省", "shandong sheng": "山东省",
        "henan": "河南省", "henan sheng": "河南省",
        "sichuan": "四川省", "sichuan sheng": "四川省",
        "hubei": "湖北省", "hubei sheng": "湖北省",
        "hunan": "湖南省", "hunan sheng": "湖南省",
        "fujian": "福建省", "fujian sheng": "福建省",
        "anhui": "安徽省", "anhui sheng": "安徽省",
        "jiangxi": "江西省", "jiangxi sheng": "江西省",
        "hebei": "河北省", "hebei sheng": "河北省",
        "shanxi": "山西省", "shanxi sheng": "山西省",
        "shaanxi": "陕西省", "shaanxi sheng": "陕西省",
        "liaoning": "辽宁省", "liaoning sheng": "辽宁省",
        "jilin": "吉林省", "jilin sheng": "吉林省",
        "heilongjiang": "黑龙江省", "heilongjiang sheng": "黑龙江省",
        "yunnan": "云南省", "yunnan sheng": "云南省",
        "guizhou": "贵州省", "guizhou sheng": "贵州省",
        "gansu": "甘肃省", "gansu sheng": "甘肃省",
        "qinghai": "青海省", "qinghai sheng": "青海省",
        "hainan": "海南省", "hainan sheng": "海南省",
        "taiwan": "台湾", "taiwan sheng": "台湾",
        // Autonomous regions and municipalities
        "xinjiang": "新疆", "xinjiang uygur zizhiqu": "新疆",
        "xizang": "西藏", "tibet": "西藏", "xizang zizhiqu": "西藏",
        "guangxi": "广西", "guangxi zhuangzu zizhiqu": "广西",
        "ningxia": "宁夏", "ningxia huizu zizhiqu": "宁夏",
        "nei mongol zizhiqu": "内蒙古", "inner mongolia": "内蒙古", "neimenggu": "内蒙古",
        "beijing": "北京市", "beijing shi": "北京市",
        "shanghai": "上海市", "shanghai shi": "上海市",
        "tianjin": "天津市", "tianjin shi": "天津市",
        "chongqing": "重庆市", "chongqing shi": "重庆市",
        "hong kong": "香港", "macau": "澳门", "macao": "澳门",
        // Cities
        "nanjing": "南京", "zhenjiang": "镇江", "suzhou": "苏州", "wuxi": "无锡",
        "changzhou": "常州", "nantong": "南通", "yangzhou": "扬州", "xuzhou": "徐州",
        "yancheng": "盐城", "lianyungang": "连云港", "huaian": "淮安", "huai'an": "淮安",
        "suqian": "宿迁",
        "hangzhou": "杭州", "ningbo": "宁波", "wenzhou": "温州", "jiaxing": "嘉兴",
        "shaoxing": "绍兴", "jinhua": "金华",
        "guangzhou": "广州", "shenzhen": "深圳", "dongguan": "东莞", "foshan": "佛山",
        "zhuhai": "珠海", "zhongshan": "中山", "huizhou": "惠州", "shantou": "汕头",
        "chengdu": "成都", "wuhan": "武汉", "changsha": "长沙", "xian": "西安", "xi'an": "西安",
        "zhengzhou": "郑州", "jinan": "济南", "qingdao": "青岛", "yantai": "烟台",
        "dalian": "大连", "shenyang": "沈阳", "changchun": "长春", "harbin": "哈尔滨",
        "hefei": "合肥", "nanchang": "南昌", "fuzhou": "福州", "xiamen": "厦门",
        "quanzhou": "泉州", "kunming": "昆明", "guiyang": "贵阳", "nanning": "南宁",
        "haikou": "海口", "sanya": "三亚", "lanzhou": "兰州", "xining": "西宁",
        "yinchuan": "银川", "urumqi": "乌鲁木齐", "lhasa": "拉萨", "hohhot": "呼和浩特",
        "taipei": "台北", "kaohsiung": "高雄", "taichung": "台中",
        // Common overseas endpoints
        "tokyo": "东京", "osaka": "大阪", "seoul": "首尔", "singapore": "新加坡",
        "los angeles": "洛杉矶", "san jose": "圣何塞", "new york": "纽约",
        "london": "伦敦", "frankfurt": "法兰克福", "amsterdam": "阿姆斯特丹",
        "sydney": "悉尼",
        "china": "中国", "united states": "美国", "japan": "日本", "south korea": "韩国",
        "korea": "韩国", "germany": "德国", "united kingdom": "英国",
        "australia": "澳大利亚", "canada": "加拿大", "france": "法国",
        "netherlands": "荷兰", "russia": "俄罗斯", "india": "印度"
    ]

    // MARK: - Networking

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        // Identify the carrier link, not the proxy: an empty proxy dictionary bypasses the system
        // proxy for this request.
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }

    /// IPv6-only answers are common on mobile broadband, so the address is fetched again over IPv4.
    private static func fetchIPv4() async -> String? {
        guard let text = await fetchText("https://ipv4.icanhazip.com") else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let octets = value.split(separator: ".")
        guard octets.count == 4, octets.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return value
    }

    private static func fetchJSON(_ urlString: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("MacTools/1.1", forHTTPHeaderField: "User-Agent")

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private static func fetchText(_ urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("MacTools/1.1", forHTTPHeaderField: "User-Agent")

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    /// DNS resolution through getaddrinfo so CNAME chains and anycast addresses resolve normally.
    private static func resolveIPv4(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }

        var pointer: UnsafeMutablePointer<addrinfo>? = result
        while let info = pointer {
            if let address = info.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                let sockaddr = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr
                }
                var mutableAddress = sockaddr
                if inet_ntop(AF_INET, &mutableAddress, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    return String(cString: buffer)
                }
            }
            pointer = info.pointee.ai_next
        }
        return nil
    }
}
