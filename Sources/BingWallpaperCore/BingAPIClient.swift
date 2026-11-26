import Foundation

public enum BingAPIError: LocalizedError, Equatable {
    case badStatus(Int)
    case invalidResponse
    case circuitOpen(until: Date)

    public var errorDescription: String? {
        switch self {
        case .badStatus(let code): String(format: String(localized: "服务器返回 HTTP %@"), "\(code)")
        case .invalidResponse: String(localized: "服务器响应无效")
        case .circuitOpen: String(localized: "网络连续失败，稍后自动重试")
        }
    }
}

/// `services.bingapis.com` v2 接口。都是公开 GET，不带密钥。
/// 开源版固定走官方地址。商店包可以在 Info.plist 写入国内和海外两个地址：
/// `WallpaperAPIBaseURL`、`WallpaperAPIOverseasBaseURL`。系统地区是中国大陆时先用国内，
/// 其他地区先用海外；选中的那台失败再试另一台。两个都没写时仍走官方接口。
public actor BingAPIClient {
    public nonisolated static let officialBaseURL = URL(string: "https://services.bingapis.com/ge-apps/api/v2/")!
    public nonisolated static let domesticInfoKey = "WallpaperAPIBaseURL"
    public nonisolated static let overseasInfoKey = "WallpaperAPIOverseasBaseURL"

    public nonisolated static var baseURL: URL {
        configuredEndpoints().first ?? officialBaseURL
    }

    /// 空值和非法地址都回到官方接口。没有结尾斜杠时补上，避免后面的路径把最后一段盖掉。
    public nonisolated static func resolvedBaseURL(_ configured: String?) -> URL {
        optionalBaseURL(configured) ?? officialBaseURL
    }

    /// 商店包的尝试顺序。只配置了一台时不分地区。都没配置时只有官方接口。
    public nonisolated static func endpointOrder(
        domestic: String?,
        overseas: String?,
        regionIsChina: Bool
    ) -> [URL] {
        let home = optionalBaseURL(domestic)
        let abroad = optionalBaseURL(overseas)
        switch (home, abroad) {
        case (nil, nil):
            return [officialBaseURL]
        case (let home?, nil):
            return [home]
        case (nil, let abroad?):
            return [abroad]
        case (let home?, let abroad?):
            return regionIsChina ? [home, abroad] : [abroad, home]
        }
    }

    public nonisolated static func regionIsChina(_ region: Locale.Region? = Locale.current.region) -> Bool {
        // Locale.Region("cn").identifier 保持构造时的大小写，系统里的地区代码则是 "CN"。
        region?.identifier.uppercased() == "CN"
    }

    public nonisolated static func configuredEndpoints(
        bundle: Bundle = .main,
        regionIsChina: Bool = regionIsChina()
    ) -> [URL] {
        let domestic = bundle.object(forInfoDictionaryKey: domesticInfoKey) as? String
        let overseas = bundle.object(forInfoDictionaryKey: overseasInfoKey) as? String
        return endpointOrder(domestic: domestic, overseas: overseas, regionIsChina: regionIsChina)
    }

    private nonisolated static func optionalBaseURL(_ configured: String?) -> URL? {
        guard let configured, !configured.isEmpty else { return nil }
        let raw = configured.hasSuffix("/") ? configured : configured + "/"
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url
    }

    private let session: URLSession
    private let retry: RetryPolicy
    private var breaker: CircuitBreaker

    public init(session: URLSession = .shared, retry: RetryPolicy = .init(), breaker: CircuitBreaker = .init()) {
        self.session = session
        self.retry = retry
        self.breaker = breaker
    }

    /// 每日图或主题图目录。每日图一次返回约 8 天。
    public func hpImages(market: String, theme: String, bicFilterEnabled: Bool) async throws -> [BingImage] {
        let data = try await fetch(path: "bwc/hpimages", query: Self.hpImagesQuery(
            market: market, theme: theme, bicFilterEnabled: bicFilterEnabled
        ))
        return try JSONDecoder().decode(HPImagesResponse.self, from: data).images
    }

    public func themeCategories(market: String) async throws -> [ThemeCategory] {
        let data = try await fetch(path: "BWC/GetThemeCategories", query: [URLQueryItem(name: "mkt", value: market)])
        return try ThemeCategory.decodeList(from: data)
    }

    /// `defaultBrowser` / `dhpSetToBing` / `dseSetToBing` 是 Windows 上的默认项状态，Mac 上不适用，保持空值。
    public static func hpImagesURL(market: String, theme: String, bicFilterEnabled: Bool) -> URL {
        url(base: baseURL, path: "bwc/hpimages", query: hpImagesQuery(
            market: market, theme: theme, bicFilterEnabled: bicFilterEnabled
        ))
    }

    private static func hpImagesQuery(market: String, theme: String, bicFilterEnabled: Bool) -> [URLQueryItem] {
        [
            URLQueryItem(name: "mkt", value: market),
            URLQueryItem(name: "theme", value: theme),
            URLQueryItem(name: "defaultBrowser", value: ""),
            URLQueryItem(name: "dhpSetToBing", value: "false"),
            URLQueryItem(name: "dseSetToBing", value: "false"),
            URLQueryItem(name: "IsBicFilterEnabled", value: bicFilterEnabled ? "true" : "false"),
        ]
    }

    private static func url(base: URL, path: String, query: [URLQueryItem]) -> URL {
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        return components.url!
    }

    /// 按 `configuredEndpoints()` 的顺序请求。只有一台时沿用原来的重试；有两台时各试一次，
    /// 好让连不上的节点马上让给另一台。全部失败才记一次熔断。
    private func fetch(path: String, query: [URLQueryItem]) async throws -> Data {
        try breaker.check()
        let bases = Self.configuredEndpoints()
        let attempts = bases.count > 1 ? 1 : retry.maxAttempts
        var last: Error = BingAPIError.invalidResponse
        for base in bases {
            do {
                let data = try await load(Self.url(base: base, path: path, query: query), attempts: attempts)
                breaker.recordSuccess()
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = error
            }
        }
        breaker.recordFailure()
        throw last
    }

    private func load(_ url: URL, attempts: Int) async throws -> Data {
        let policy = RetryPolicy(maxAttempts: attempts, baseDelay: retry.baseDelay)
        return try await withRetry(policy) {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw BingAPIError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw BingAPIError.badStatus(http.statusCode) }
            return data
        }
    }
}
