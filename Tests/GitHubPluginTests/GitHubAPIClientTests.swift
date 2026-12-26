import Foundation
@testable import GitHubPlugin
import os
import Testing

/// A stand-in for `gh auth token` and api.github.com. Only `validTokens` are accepted.
private final class FakeGitHub: Sendable {
    struct State {
        /// What `gh auth token -u <login>` prints.
        var tokens: [String: String] = [:]
        var validTokens: Set<String> = []
        var loginStamp: Date? = Date(timeIntervalSince1970: 0)
        /// Status, headers and body for an accepted request.
        var reply: (status: Int, headers: [String: String], body: String) = (200, [:], "[]")

        var tokenReads: [String] = []
        var requests: [URLRequest] = []
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(_ configure: (inout State) -> Void) {
        state.withLockUnchecked { configure(&$0) }
    }

    func update(_ change: (inout State) -> Void) {
        state.withLockUnchecked { change(&$0) }
    }

    var tokenReads: [String] { state.withLockUnchecked { $0.tokenReads } }
    var requests: [URLRequest] { state.withLockUnchecked { $0.requests } }
    var sentTokens: [String?] { requests.map { $0.value(forHTTPHeaderField: "Authorization") } }

    func service() -> GitHubService {
        let tokens = GitHubTokenStore(
            fetch: { login in
                try self.state.withLockUnchecked { state in
                    state.tokenReads.append(login)
                    guard let token = state.tokens[login] else {
                        throw GitHubServiceError.fetchFailed("no gh token")
                    }
                    return token
                }
            },
            loginStamp: { self.state.withLockUnchecked { $0.loginStamp } }
        )
        return GitHubService(api: GitHubAPIClient(tokens: tokens) { request in
            self.state.withLockUnchecked { state in
                state.requests.append(request)
                let token = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count)
                let accepted = token.map { state.validTokens.contains(String($0)) } ?? false
                let reply = accepted ? state.reply : (401, [:], #"{"message":"Bad credentials"}"#)
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: reply.0, httpVersion: "HTTP/2", headerFields: reply.1
                )!
                return (Data(reply.2.utf8), response)
            }
        })
    }
}

private let emptySearch = #"{"data":{"authored":{"nodes":[]},"reviewRequested":{"nodes":[]}}}"#

struct TokenReuseTests {
    @Test
    func `reads the token once for many requests`() async throws {
        let github = FakeGitHub {
            $0.tokens = ["alice": "a1"]
            $0.validTokens = ["a1"]
        }
        let service = github.service()
        for _ in 0 ..< 3 {
            _ = try await service.pollNotifications(account: "alice", etag: nil)
        }
        #expect(github.tokenReads == ["alice"])
        #expect(github.sentTokens == ["Bearer a1", "Bearer a1", "Bearer a1"])
    }

    @Test
    func `each account uses its own token`() async throws {
        let github = FakeGitHub {
            $0.tokens = ["alice": "a1", "bob": "b1"]
            $0.validTokens = ["a1", "b1"]
        }
        let service = github.service()
        for login in ["alice", "bob", "alice", "bob"] {
            _ = try await service.fetchNotifications(account: login)
        }
        #expect(github.tokenReads == ["alice", "bob"])
        #expect(github.sentTokens == ["Bearer a1", "Bearer b1", "Bearer a1", "Bearer b1"])
    }

    @Test
    func `401 reads the token again and repeats the request`() async throws {
        let github = FakeGitHub {
            $0.tokens = ["alice": "a1", "bob": "b1"]
            $0.validTokens = ["a1", "b1"]
        }
        let service = github.service()
        _ = try await service.fetchNotifications(account: "alice")
        _ = try await service.fetchNotifications(account: "bob")

        github.update {
            $0.tokens["alice"] = "a2"
            $0.validTokens = ["a2", "b1"]
        }
        _ = try await service.fetchNotifications(account: "alice")
        _ = try await service.fetchNotifications(account: "alice")
        _ = try await service.fetchNotifications(account: "bob")
        #expect(github.tokenReads == ["alice", "bob", "alice"])
        #expect(github.sentTokens.suffix(4) == ["Bearer a1", "Bearer a2", "Bearer a2", "Bearer b1"])
    }

    @Test
    func `401 with an unchanged token fails without repeating the request`() async {
        let github = FakeGitHub { $0.tokens = ["alice": "revoked"] }
        let service = github.service()
        await #expect(throws: GitHubServiceError.fetchFailed("HTTP 401")) {
            try await service.fetchNotifications(account: "alice")
        }
        #expect(github.requests.count == 1)

        // Signing in again recovers on the next poll.
        github.update {
            $0.tokens["alice"] = "a2"
            $0.validTokens = ["a2"]
        }
        await #expect(throws: Never.self) {
            try await service.fetchNotifications(account: "alice")
        }
    }

    @Test
    func `a change of the gh login reads the token again while the old one still works`() async throws {
        let github = FakeGitHub {
            $0.tokens = ["alice": "narrow"]
            $0.validTokens = ["narrow", "wide"]
        }
        let service = github.service()
        _ = try await service.fetchNotifications(account: "alice")
        github.update {
            $0.tokens["alice"] = "wide"
            $0.loginStamp = Date(timeIntervalSince1970: 1)
        }
        _ = try await service.fetchNotifications(account: "alice")
        _ = try await service.fetchNotifications(account: "alice")
        #expect(github.tokenReads == ["alice", "alice"])
        #expect(github.sentTokens == ["Bearer narrow", "Bearer wide", "Bearer wide"])
    }

    @Test
    func `a failed token read is not remembered`() async throws {
        let github = FakeGitHub { $0.validTokens = ["a1"] }
        let service = github.service()
        await #expect(throws: GitHubServiceError.self) {
            try await service.fetchNotifications(account: "alice")
        }
        github.update { $0.tokens["alice"] = "a1" }
        _ = try await service.fetchNotifications(account: "alice")
        #expect(github.sentTokens == ["Bearer a1"])
    }
}

struct RequestTests {
    private func github(status: Int = 200, headers: [String: String] = [:], body: String = "[]") -> FakeGitHub {
        FakeGitHub {
            $0.tokens = ["alice": "a1"]
            $0.validTokens = ["a1"]
            $0.reply = (status, headers, body)
        }
    }

    @Test
    func `poll returns the ETag and sends it back`() async throws {
        let github = github(headers: ["Etag": #"W/"abc""#])
        let service = github.service()
        guard case let .changed(_, etag) = try await service.pollNotifications(account: "alice", etag: nil) else {
            Issue.record("expected .changed")
            return
        }
        #expect(etag == #"W/"abc""#)

        github.update { $0.reply = (304, [:], "") }
        guard case .unchanged = try await service.pollNotifications(account: "alice", etag: etag) else {
            Issue.record("expected .unchanged")
            return
        }
        #expect(github.requests.map { $0.value(forHTTPHeaderField: "If-None-Match") } == [nil, #"W/"abc""#])
        #expect(github.requests.last?.url?.absoluteString == "https://api.github.com/notifications?per_page=50")
    }

    @Test
    func `404 means the token cannot read notifications`() async {
        let service = github(status: 404).service()
        await #expect(throws: GitHubServiceError.notificationsUnsupported) {
            try await service.pollNotifications(account: "alice", etag: nil)
        }
        await #expect(throws: GitHubServiceError.notificationsUnsupported) {
            try await service.fetchNotifications(account: "alice")
        }
    }

    @Test(arguments: [403, 429, 502])
    func `a rate limit or server error fails without reading the token again`(status: Int) async {
        let github = github(status: status)
        let service = github.service()
        await #expect(throws: GitHubServiceError.fetchFailed("HTTP \(status)")) {
            try await service.pollNotifications(account: "alice", etag: "x")
        }
        await #expect(throws: GitHubServiceError.fetchFailed("HTTP \(status)")) {
            try await service.fetchPullRequests(account: "alice")
        }
        #expect(github.tokenReads == ["alice"])
        #expect(github.requests.count == 2)
    }

    @Test
    func `pull request search posts the queries as GraphQL variables`() async throws {
        let github = github(body: emptySearch)
        let prs = try await github.service().fetchPullRequests(account: "alice")
        #expect(prs.my.isEmpty && prs.review.isEmpty)

        let request = try #require(github.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.github.com/graphql")
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["variables"] as? [String: String] == [
            "authoredQ": "is:pr is:open author:alice",
            "reviewQ": "is:pr is:open review-requested:alice OR is:pr is:open team-review-requested:alice",
        ])
        #expect((body["query"] as? String)?.contains("statusCheckRollup") == true)
    }

    @Test
    func `a GraphQL error fails the fetch even with partial data`() async {
        let body = #"{"data":{"authored":{"nodes":[]},"reviewRequested":{"nodes":[]}},"errors":[{"message":"limited"}]}"#
        let service = github(body: body).service()
        await #expect(throws: GitHubServiceError.fetchFailed("limited")) {
            try await service.fetchPullRequests(account: "alice")
        }
    }
}

struct GitHubCLITests {
    @Test
    func `finds hosts file like gh does`() {
        #expect(GitHubCLI.hostsFile(environment: ["GH_CONFIG_DIR": "/g", "XDG_CONFIG_HOME": "/x"]) == "/g/hosts.yml")
        #expect(GitHubCLI.hostsFile(environment: ["XDG_CONFIG_HOME": "/x"]) == "/x/gh/hosts.yml")
        #expect(GitHubCLI.hostsFile(environment: ["GH_CONFIG_DIR": ""]) == NSHomeDirectory() + "/.config/gh/hosts.yml")
    }

    @Test
    func `modification date follows a symbolic link and notices a rewrite`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("hosts.yml")
        let link = directory.appendingPathComponent("link.yml")
        #expect(GitHubCLI.modificationDate(ofFile: link.path) == nil)

        try Data("a".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let old = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        #expect(GitHubCLI.modificationDate(ofFile: link.path) == old)
        try Data("b".utf8).write(to: file)
        #expect(GitHubCLI.modificationDate(ofFile: link.path) != old)
    }
}
