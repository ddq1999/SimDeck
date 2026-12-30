import Foundation

struct GatewayHealthResult {
    let isReachable: Bool
    let statusCode: Int?
    let latencyMs: Int
    let message: String
}

final class GatewayClient {
    private let session: URLSession
    private let keychain: KeychainStore

    init(keychain: KeychainStore, session: URLSession = .shared) {
        self.keychain = keychain
        self.session = session
    }

    func tokenKey(for endpointID: UUID) -> String {
        "gateway.token.\(endpointID.uuidString)"
    }

    @discardableResult
    func saveToken(_ token: String, for endpointID: UUID) -> Bool {
        if token.isEmpty {
            return keychain.delete(for: tokenKey(for: endpointID))
        } else {
            return keychain.set(token, for: tokenKey(for: endpointID))
        }
    }

    func loadToken(for endpointID: UUID) -> String? {
        keychain.get(for: tokenKey(for: endpointID))
    }

    static func validatedURL(_ raw: String) -> URL? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              !value.hasSuffix(":"), parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return parts.url
    }

    func probe(endpoint: GatewayEndpoint) async -> GatewayHealthResult {
        guard let baseURL = Self.validatedURL(endpoint.baseURLString) else {
            return GatewayHealthResult(isReachable: false, statusCode: nil, latencyMs: 0, message: "无效的 HTTP/HTTPS 地址")
        }

        let isRootPath = baseURL.path.isEmpty || baseURL.path == "/"
        let token = endpoint.requiresToken ? (loadToken(for: endpoint.id) ?? "") : ""

        func makeRequest(for targetURL: URL) -> URLRequest {
            var req = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            req.httpMethod = "GET"
            if endpoint.requiresToken, !token.isEmpty {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            return req
        }

        let start = Date()
        do {
            let response: URLResponse
            if endpoint.requiresToken && isRootPath,
               var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
                comps.path = "/api/status"
                if let statusURL = comps.url {
                    let (_, statusResp) = try await session.data(for: makeRequest(for: statusURL))
                    if (statusResp as? HTTPURLResponse)?.statusCode == 404 {
                        let (_, fallbackResp) = try await session.data(for: makeRequest(for: baseURL))
                        response = fallbackResp
                    } else {
                        response = statusResp
                    }
                } else {
                    let (_, directResp) = try await session.data(for: makeRequest(for: baseURL))
                    response = directResp
                }
            } else {
                let (_, directResp) = try await session.data(for: makeRequest(for: baseURL))
                response = directResp
            }

            let latency = Int(Date().timeIntervalSince(start) * 1000)
            let code = (response as? HTTPURLResponse)?.statusCode
            let ok: Bool = {
                guard let code else { return true }
                if endpoint.requiresToken && (code == 401 || code == 403) {
                    return false
                }
                return (200...399).contains(code)
            }()
            let msg: String = {
                guard let code else { return "已连通 · \(latency) ms" }
                if endpoint.requiresToken && (code == 401 || code == 403) {
                    return "认证失败 (HTTP \(code)) · \(latency) ms"
                }
                return "HTTP \(code) · \(latency) ms"
            }()
            return GatewayHealthResult(
                isReachable: ok,
                statusCode: code,
                latencyMs: latency,
                message: msg
            )
        } catch {
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            return GatewayHealthResult(
                isReachable: false,
                statusCode: nil,
                latencyMs: latency,
                message: error.localizedDescription
            )
        }
    }
}
