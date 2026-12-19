import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar.github", category: "GitHubService")

enum GitHubServiceError: Error, Equatable {
    case notAuthenticated
    case fetchFailed(String)
    /// /notifications 404 — token lacks the `notifications` scope.
    case notificationsUnsupported
}

/// Wraps the `gh` CLI. All data comes from the GitHub GraphQL API (search) and
/// the REST notifications endpoint, scoped per authenticated account.
final class GitHubService: @unchecked Sendable {
    private static let graphQLQuery = """
        query($authoredQ: String!, $reviewQ: String!) {
          authored: search(query: $authoredQ, type: ISSUE, first: 30) {
            nodes { ...PRFields }
          }
          reviewRequested: search(query: $reviewQ, type: ISSUE, first: 30) {
            nodes { ...PRFields }
          }
        }
        fragment PRFields on PullRequest {
          number title url isDraft state updatedAt headRefName additions deletions
          author { login }
          repository { nameWithOwner }
          reviewDecision
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
        }
        """

    // MARK: - Accounts

    /// All github.com accounts authenticated in `gh`, active account first.
    func listAccounts() async throws -> [GitHubAccount] {
        let result = try await ShellCommand.runWithResult("gh", arguments: ["auth", "status"], timeout: 10)
        let accounts = GitHubParsing.parseAuthStatus(result.stdout + "\n" + result.stderr)
        guard !accounts.isEmpty else {
            throw GitHubServiceError.notAuthenticated
        }
        return accounts.sorted { $0.isActive && !$1.isActive }
    }

    // MARK: - Fetching

    func fetchPullRequests(account: String) async throws -> (my: [GitHubPullRequest], review: [GitHubPullRequest]) {
        let authoredQ = "is:pr is:open author:\(account)"
        let reviewQ = "is:pr is:open review-requested:\(account) OR is:pr is:open team-review-requested:\(account)"
        let output = try await authed(account) {
            "gh api graphql -f query=\(shellQuote(Self.graphQLQuery)) -f authoredQ=\(shellQuote(authoredQ)) -f reviewQ=\(shellQuote(reviewQ))"
        }

        guard let data = output.data(using: .utf8) else {
            throw GitHubServiceError.fetchFailed("empty response")
        }
        let response = try JSONDecoder().decode(SearchResponseDTO.self, from: data)
        guard let searchData = response.data else {
            let message = response.errors?.first?.message ?? "no data"
            throw GitHubServiceError.fetchFailed(message)
        }

        let my = searchData.authored.nodes.compactMap { $0 }.map { GitHubMapping.pullRequest($0, account: account) }
        var seen = Set(my.map(\.key))
        let review = searchData.reviewRequested.nodes.compactMap { $0 }
            .map { GitHubMapping.pullRequest($0, account: account) }
            .filter { seen.insert($0.key).inserted }
        return (my: my, review: review)
    }

    func fetchNotifications(account: String) async throws -> [GitHubNotification] {
        let result = try await authedResult(account) {
            "gh api 'notifications?per_page=50'"
        }
        guard result.exitCode == 0 else {
            if result.stderr.contains("404") || result.stdout.contains("HTTP 404") {
                throw GitHubServiceError.notificationsUnsupported
            }
            throw GitHubServiceError.fetchFailed(result.stderr.components(separatedBy: "\n").first ?? "request failed")
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw GitHubServiceError.fetchFailed("empty response")
        }
        return try JSONDecoder().decode([NotificationDTO].self, from: data)
            .filter(\.unread)
            .map { GitHubMapping.notification($0, account: account) }
    }

    enum NotificationPoll {
        /// 304 — feed unchanged since the stored ETag (doesn't count against rate limit).
        case unchanged
        /// 200 — new payload plus the ETag to store for the next conditional poll.
        case changed(notifications: [GitHubNotification], etag: String?)
    }

    /// Conditional poll: sends If-None-Match with the stored ETag.
    /// `gh api -i` prints headers + body on stdout for any status, so we parse
    /// the status line rather than relying on the exit code.
    func pollNotifications(account: String, etag: String?) async throws -> NotificationPoll {
        var header = ""
        if let etag {
            header = " -H \(shellQuote("If-None-Match: \(etag)"))"
        }
        let result = try await authedResult(account) {
            "gh api 'notifications?per_page=50' -i\(header)"
        }
        let output = result.stdout
        if result.stderr.contains("404") || output.hasPrefix("HTTP/2.0 404") || output.hasPrefix("HTTP/1.1 404") {
            throw GitHubServiceError.notificationsUnsupported
        }
        if output.contains("HTTP/2.0 304") || output.contains("HTTP/1.1 304") {
            return .unchanged
        }
        guard output.contains("HTTP/2.0 200") || output.contains("HTTP/1.1 200") else {
            throw GitHubServiceError.fetchFailed(result.stderr.components(separatedBy: "\n").first ?? "request failed")
        }
        let headerEnd = output.range(of: "\n\n") ?? output.range(of: "\r\n\r\n")
        let (headers, body) = headerEnd.map {
            (String(output[..<$0.lowerBound]), String(output[$0.upperBound...]))
        } ?? ("", output)
        let newETag = headers
            .components(separatedBy: "\n")
            .first { $0.lowercased().hasPrefix("etag:") }
            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let data = body.data(using: .utf8) else {
            throw GitHubServiceError.fetchFailed("empty response")
        }
        let notifications = try JSONDecoder().decode([NotificationDTO].self, from: data)
            .filter(\.unread)
            .map { GitHubMapping.notification($0, account: account) }
        return .changed(notifications: notifications, etag: newETag)
    }

    /// Fetch a full snapshot for one account. Section-level failures degrade to
    /// empty lists; a total failure sets `error`.
    func fetchSnapshot(account: GitHubAccount, includeNotifications: Bool) async -> AccountSnapshot {
        var snapshot = AccountSnapshot(login: account.login)
        do {
            let prs = try await fetchPullRequests(account: account.login)
            snapshot.myPRs = prs.my
            snapshot.reviewPRs = prs.review
        } catch {
            logger.debug("fetchPullRequests(\(account.login)) failed: \(error.localizedDescription)")
            snapshot.error = error.localizedDescription
        }
        if includeNotifications {
            do {
                snapshot.notifications = try await fetchNotifications(account: account.login)
            } catch GitHubServiceError.notificationsUnsupported {
                snapshot.notificationsUnsupported = true
            } catch {
                logger.debug("fetchNotifications(\(account.login)) failed: \(error.localizedDescription)")
            }
        }
        return snapshot
    }

    // MARK: - Shell Helpers

    /// Run a command with `GH_TOKEN` resolved for the given account so the plugin
    /// works with non-active gh accounts too.
    private func authed(_ account: String, command: () -> String) async throws -> String {
        let tokenExpr = "$(gh auth token -u \(shellQuote(account)) -h github.com)"
        return try await ShellCommand.run(
            "GH_TOKEN=\(tokenExpr) \(command())",
            timeout: 15
        )
    }

    private func authedResult(_ account: String, command: () -> String) async throws -> ShellCommandResult {
        let tokenExpr = "$(gh auth token -u \(shellQuote(account)) -h github.com)"
        return try await ShellCommand.runWithResult(
            "GH_TOKEN=\(tokenExpr) \(command())",
            timeout: 15
        )
    }

    private func shellQuote(_ value: String) -> String {
        ShellQuoting.word(value)
    }
}

// MARK: - Parsing

enum GitHubParsing {
    /// Parse `gh auth status` output into accounts. Looks like:
    ///   github.com
    ///     ✓ Logged in to github.com account alice (keyring)
    ///     - Active account: true
    static func parseAuthStatus(_ text: String) -> [GitHubAccount] {
        var accounts: [GitHubAccount] = []
        var pending: GitHubAccount?
        for line in text.split(separator: "\n") {
            if let match = line.firstMatch(of: /Logged in to (\S+) account (\S+)/) {
                if let pending { accounts.append(pending) }
                pending = GitHubAccount(
                    login: String(match.2),
                    host: String(match.1),
                    isActive: false
                )
            } else if pending != nil, line.contains("Active account: true") {
                pending?.isActive = true
            }
        }
        if let pending { accounts.append(pending) }
        return accounts.filter { $0.host == "github.com" && isValidLogin($0.login) }
    }

    /// GitHub logins are alnum + hyphen — reject anything else before shell use.
    static func isValidLogin(_ login: String) -> Bool {
        !login.isEmpty && login.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

// MARK: - Change Detection (pure, for toast dedup)

enum GitHubChanges {
    /// PR keys in `current` that were not in `previousKeys`.
    static func newReviewRequests(previousKeys: Set<String>, current: [GitHubPullRequest]) -> [GitHubPullRequest] {
        current.filter { !previousKeys.contains($0.key) }
    }

    /// PRs whose review decision transitioned to APPROVED or CHANGES_REQUESTED
    /// from a different, previously-known value.
    static func decisionChanges(
        previous: [String: ReviewDecision],
        current: [GitHubPullRequest]
    ) -> [(pr: GitHubPullRequest, decision: ReviewDecision)] {
        current.compactMap { pr in
            guard let old = previous[pr.key],
                old != pr.reviewDecision,
                pr.reviewDecision == .approved || pr.reviewDecision == .changesRequested
            else { return nil }
            return (pr, pr.reviewDecision)
        }
    }
}

// MARK: - Shell Quoting

enum ShellQuoting {
    /// One single-quoted shell word. Works per Unicode scalar: String's default comparison
    /// treats an apostrophe followed by a combining mark as a different character, so
    /// `replacingOccurrences` would leave it unescaped while bash still sees a quote.
    static func word(_ value: String) -> String {
        var quoted = "'"
        for scalar in value.unicodeScalars {
            if scalar == "'" {
                quoted += #"'\''"#
            } else {
                quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "'"
    }
}

// MARK: - Opening Links

enum GitHubLinks {
    /// RFC 3986 unreserved and reserved characters, plus `%` for percent-encoded octets.
    private static let allowedCharacters = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%".unicodeScalars
    )

    /// The URL in the form handed to `open`, or `nil` when it must not be opened. Only https
    /// pages on github.com are opened: the URLs come from gh/API output, and `open` would also
    /// launch apps for other schemes (file:, custom URL schemes). Control characters are
    /// rejected outright (an embedded NUL makes Process raise an Objective-C exception that
    /// takes the host down). The result is ASCII only, with `'` encoded as `%27`, so it can be
    /// single-quoted for a shell without any escaping.
    static func openableURL(_ string: String) -> String? {
        guard !string.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
            let url = URL(string: string, encodingInvalidCharacters: true),
            url.scheme?.lowercased() == "https",
            url.host(percentEncoded: false)?.lowercased() == "github.com",
            url.user == nil, url.password == nil, url.port == nil
        else { return nil }
        // absoluteString percent-encodes non-ASCII and other characters a URL cannot hold.
        let serialized = url.absoluteString
        guard serialized.unicodeScalars.allSatisfy(allowedCharacters.contains) else { return nil }
        var result = ""
        for scalar in serialized.unicodeScalars {
            if scalar == "'" {
                result += "%27"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// Toast actions only take a shell string (run with `bash -c`), so the validated URL is
    /// passed as one single-quoted word. `nil` when the URL is not openable.
    static func openShellCommand(_ url: String) -> String? {
        guard let safe = openableURL(url) else { return nil }
        return "/usr/bin/open \(ShellQuoting.word(safe))"
    }

    /// Opens the page with an argv process: nothing in the URL is parsed by a shell.
    static func open(_ url: String) async {
        guard let safe = openableURL(url) else { return }
        _ = try? await ShellCommand.run("/usr/bin/open", arguments: [safe])
    }
}
