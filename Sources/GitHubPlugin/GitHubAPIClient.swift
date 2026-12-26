import Foundation
import StatusBarKit

// MARK: - Tokens

/// Holds the token of each gh login in memory, so requests do not start `gh` every time.
/// Tokens are never written to disk, logs, or settings.
actor GitHubTokenStore {
    typealias Fetch = @Sendable (_ login: String) async throws -> String

    private struct Entry {
        let token: String
        let loginStamp: Date?
    }

    private var entries: [String: Entry] = [:]
    private let fetch: Fetch
    private let loginStamp: @Sendable () -> Date?

    /// - Parameter loginStamp: changes whenever the accounts signed in to `gh` change. A token
    ///   read under an older stamp is read again, so a re-login (for example to add the
    ///   `notifications` scope) takes effect even though the old token still works.
    init(
        fetch: @escaping Fetch = GitHubCLI.token(for:),
        loginStamp: @escaping @Sendable () -> Date? = GitHubCLI.loginStamp
    ) {
        self.fetch = fetch
        self.loginStamp = loginStamp
    }

    func token(for login: String) async throws -> String {
        if let entry = entries[login], entry.loginStamp == loginStamp() {
            return entry.token
        }
        return try await read(login)
    }

    /// The token to use after GitHub answered 401 to `rejected`.
    func token(for login: String, replacing rejected: String) async throws -> String {
        if let entry = entries[login], entry.token != rejected {
            return entry.token
        }
        return try await read(login)
    }

    private func read(_ login: String) async throws -> String {
        // Read before the fetch: a login that happens during it must count as newer.
        let stamp = loginStamp()
        entries[login] = nil
        let token = try await fetch(login)
        entries[login] = Entry(token: token, loginStamp: stamp)
        return token
    }
}

// MARK: - gh CLI

enum GitHubCLI {
    /// The stored token for `login`. For a login that is not signed in, the active account's
    /// token, which is what `gh` itself uses when it gets an empty `GH_TOKEN`.
    static func token(for login: String) async throws -> String {
        for selection in [["-u", login], []] {
            let result = try await ShellCommand.runWithResult(
                "gh", arguments: ["auth", "token", "-h", "github.com"] + selection, timeout: 15
            )
            if result.exitCode == 0, !result.stdout.isEmpty {
                return result.stdout
            }
        }
        throw GitHubServiceError.fetchFailed("no gh token for \(login)")
    }

    /// Modification date of gh's `hosts.yml`, which `gh auth login`, `refresh`, `switch` and
    /// `logout` rewrite even when the tokens themselves are in the keychain.
    @Sendable
    static func loginStamp() -> Date? {
        modificationDate(ofFile: hostsFile(environment: ProcessInfo.processInfo.environment))
    }

    static func hostsFile(environment: [String: String]) -> String {
        func directory(_ key: String) -> String? {
            environment[key].flatMap { $0.isEmpty ? nil : $0 }
        }
        let config = directory("GH_CONFIG_DIR")
            ?? directory("XDG_CONFIG_HOME").map { $0 + "/gh" }
            ?? NSHomeDirectory() + "/.config/gh"
        return config + "/hosts.yml"
    }

    /// Follows symbolic links, unlike `FileManager.attributesOfItem`.
    static func modificationDate(ofFile path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    }
}

// MARK: - HTTP

/// Calls api.github.com in process, as one gh account per request.
struct GitHubAPIClient: Sendable {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct Response {
        let status: Int
        let etag: String?
        let body: Data
    }

    private static let baseURL = "https://api.github.com/"

    /// No cache and no cookies: conditional requests are handled by the caller, which must see
    /// the 304 itself, and nothing from the responses is kept on disk.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    private let tokens: GitHubTokenStore
    private let send: Send

    init(
        tokens: GitHubTokenStore = GitHubTokenStore(),
        send: @escaping Send = { try await GitHubAPIClient.session.data(for: $0) }
    ) {
        self.tokens = tokens
        self.send = send
    }

    func get(_ path: String, etag: String? = nil, account: String) async throws -> Response {
        var request = Self.request(path)
        if let etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        return try await perform(request, account: account)
    }

    func graphQL(query: String, variables: [String: String], account: String) async throws -> Response {
        struct Body: Encodable {
            let query: String
            let variables: [String: String]
        }
        var request = Self.request("graphql")
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(Body(query: query, variables: variables))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await perform(request, account: account)
    }

    private static func request(_ path: String) -> URLRequest {
        // Paths are literals in this module, so they always form a URL.
        var request = URLRequest(url: URL(string: baseURL + path)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("statusbar-plugin-github", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Sends the request, and once more with a newly read token when GitHub answers 401.
    private func perform(_ request: URLRequest, account: String) async throws -> Response {
        let token = try await tokens.token(for: account)
        let response = try await attempt(request, token: token)
        guard response.status == 401 else { return response }
        let newToken = try await tokens.token(for: account, replacing: token)
        guard newToken != token else { return response }
        return try await attempt(request, token: newToken)
    }

    private func attempt(_ request: URLRequest, token: String) async throws -> Response {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubServiceError.fetchFailed("no HTTP response")
        }
        return Response(status: http.statusCode, etag: http.value(forHTTPHeaderField: "ETag"), body: body)
    }
}
