import Foundation
@testable import GitHubPlugin
import Observation
import Testing

/// The bar redraws whenever something `snapshots` observers read is written, so a poll that
/// brings nothing new must not write.
@MainActor
struct WidgetRedrawTests {
    private func search(title: String) -> String {
        """
        {"data":{"authored":{"nodes":[{"number":1,"title":"\(title)","url":"https://github.com/o/r/pull/1",
        "isDraft":false,"updatedAt":"2026-12-01T00:00:00Z","repository":{"nameWithOwner":"o/r"}}]},
        "reviewRequested":{"nodes":[]}}}
        """
    }

    private func notifications(reason: String) -> String {
        """
        [{"id":"7","reason":"\(reason)","unread":true,"updated_at":"2026-12-01T00:00:00Z",
        "subject":{"title":"t","type":"PullRequest","url":null},"repository":{"full_name":"o/r"}}]
        """
    }

    private func github(status: Int = 200, body: String) -> FakeGitHub {
        FakeGitHub {
            $0.tokens = ["alice": "a1"]
            $0.validTokens = ["a1"]
            $0.reply = (status, [:], body)
        }
    }

    private func widget(_ github: FakeGitHub) -> GitHubWidget {
        GitHubWidget(service: github.service(), snapshots: [AccountSnapshot(login: "alice")])
    }

    /// Whether `action` notifies an observer of the snapshots.
    private func notifies(_ widget: GitHubWidget, _ action: () async -> Void) async -> Bool {
        let notified = Flag()
        withObservationTracking { _ = widget.snapshots } onChange: { notified.set() }
        await action()
        return notified.isSet
    }

    @Test
    func `the same pull requests do not notify observers`() async {
        let github = github(body: search(title: "one"))
        let widget = widget(github)
        #expect(await notifies(widget) { await widget.fetchPullRequests() })
        #expect(await !notifies(widget) { await widget.fetchPullRequests() })

        github.update { $0.reply.body = search(title: "two") }
        #expect(await notifies(widget) { await widget.fetchPullRequests() })
        #expect(widget.snapshots[0].myPRs.map(\.title) == ["two"])
    }

    @Test
    func `the same notifications do not notify observers`() async {
        let github = github(body: notifications(reason: "mention"))
        let widget = widget(github)
        var needPR = false
        #expect(await notifies(widget) { await widget.pollNotifications(&needPR) })
        #expect(await !notifies(widget) { await widget.pollNotifications(&needPR) })
        #expect(!needPR)
        #expect(widget.snapshots[0].notifications.map(\.reason) == ["mention"])
    }

    @Test
    func `a repeated failure notifies once and recovery notifies again`() async {
        let github = github(status: 502, body: "")
        let widget = widget(github)
        #expect(await notifies(widget) { await widget.fetchPullRequests() })
        #expect(widget.snapshots[0].error != nil)
        #expect(await !notifies(widget) { await widget.fetchPullRequests() })

        github.update { $0.reply = (200, [:], search(title: "one")) }
        #expect(await notifies(widget) { await widget.fetchPullRequests() })
        #expect(widget.snapshots[0].error == nil)
    }

    @Test
    func `a token without the notifications scope notifies once`() async {
        let widget = widget(github(status: 404, body: ""))
        var needPR = false
        #expect(await notifies(widget) { await widget.pollNotifications(&needPR) })
        #expect(widget.snapshots[0].notificationsUnsupported)
        #expect(await !notifies(widget) { await widget.pollNotifications(&needPR) })
    }
}

private final class Flag: @unchecked Sendable {
    private(set) var isSet = false
    func set() { isSet = true }
}
