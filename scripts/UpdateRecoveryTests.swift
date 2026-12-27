import Foundation

final class TestDefaults {
    static let shared = TestDefaults()
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}

struct TestBundle {
    static let main = TestBundle()
    let infoDictionary: [String: Any]? = ["CFBundleShortVersionString": "1.0.9", "CFBundleVersion": "17"]
}

final class TestSession {
    static let shared = TestSession()
    struct Task {
        let request: URLRequest
        let completion: (Data?, URLResponse?, Error?) -> Void
        func resume() { TestSession.shared.pending.append(self) }
        func cancel() {}
    }
    var pending: [Task] = []
    func dataTask(with request: URLRequest, completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) -> Task {
        Task(request: request, completion: completionHandler)
    }

    func finish(_ status: Int = 200, data: Data? = nil, error: Error? = nil, index: Int = 0) {
        let task = pending.remove(at: index)
        let response = HTTPURLResponse(url: task.request.url!, statusCode: status, httpVersion: nil, headerFields: nil)
        task.completion(data, response, error)
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
}

final class NSWorkspace {
    static let shared = NSWorkspace()
    var opened: [URL] = []
    var acceptsOpen = true
    @discardableResult
    func open(_ url: URL) -> Bool {
        opened.append(url)
        return acceptsOpen
    }
}

final class NSAlert {
    enum Choice { case alertFirstButtonReturn, alertSecondButtonReturn, alertThirdButtonReturn }
    enum Style { case informational, warning }
    var messageText = ""
    var informativeText = ""
    var alertStyle = Style.informational
    var buttons: [String] = []
    static var presented: [NSAlert] = []
    static var answers: [Choice] = []
    func addButton(withTitle title: String) { buttons.append(title) }
    @discardableResult
    func runModal() -> Choice {
        NSAlert.presented.append(self)
        return NSAlert.answers.isEmpty ? .alertThirdButtonReturn : NSAlert.answers.removeFirst()
    }
}

let checker = UpdateChecker.shared
let session = TestSession.shared
let browser = NSWorkspace.shared
let preferences = TestDefaults.shared
let feed = Data("""
{"version":"1.0.10","build":18,"downloadURL":"https://superdimmer.com/releases/SuperDimmer-v1.0.10.dmg","releaseNotesURL":"https://superdimmer.com/release-notes/v1.0.10.html","minSystemVersion":"14.0"}
""".utf8)

func expectFailure(_ reason: String) {
    precondition(NSAlert.presented.count == 1 && NSAlert.presented[0].alertStyle == .warning, reason)
    precondition(preferences.object(forKey: "lastUpdateCheckDate") == nil)
    NSAlert.presented.removeAll()
}

checker.checkForUpdatesAutomatically()
session.finish(error: URLError(.notConnectedToInternet))
precondition(NSAlert.presented.isEmpty)
checker.checkForUpdatesAutomatically()
session.finish(503)
precondition(NSAlert.presented.isEmpty)
checker.checkForUpdatesManually()
NSAlert.answers = [.alertFirstButtonReturn]
session.finish(error: URLError(.timedOut))
precondition(NSAlert.presented.last?.buttons.first == "Try Again" && session.pending.count == 1)
expectFailure("Timeout")
session.finish(503)
expectFailure("HTTP error")
checker.checkForUpdatesManually()
session.finish()
expectFailure("Missing feed")
checker.checkForUpdatesManually()
session.finish(data: Data("{".utf8))
expectFailure("Invalid JSON")
checker.checkForUpdatesManually()
session.finish(error: URLError(.cancelled))
expectFailure("Interrupted check")
print("PASS automatic failures stay quiet, manual failures are visible and retryable")

checker.checkForUpdatesAutomatically()
checker.checkForUpdatesManually()
session.finish(data: feed, index: 1)
session.finish(data: feed)
precondition(NSAlert.presented.count == 1, "An outdated response produced a second alert")
precondition(browser.opened.isEmpty)
precondition(preferences.object(forKey: "lastUpdateCheckDate") != nil)
checker.checkForUpdatesAutomatically()
precondition(session.pending.isEmpty)
print("PASS overlapping attempts, Later and 24-hour success throttle")

NSAlert.presented.removeAll()
checker.checkForUpdatesManually()
NSAlert.answers = [.alertSecondButtonReturn]
session.finish(data: feed)
precondition(browser.opened.last?.path == "/release-notes/v1.0.10.html")
checker.checkForUpdatesManually()
NSAlert.answers = [.alertFirstButtonReturn]
browser.acceptsOpen = false
session.finish(data: feed)
precondition(browser.opened.last?.path == "/releases/SuperDimmer-v1.0.10.dmg")
precondition(NSAlert.presented.last?.alertStyle == .warning, "Browser refused the download without feedback")
browser.acceptsOpen = true
checker.checkForUpdatesManually()
NSAlert.answers = [.alertFirstButtonReturn]
session.finish(data: feed)
precondition(browser.opened.count == 3 && NSAlert.presented.last?.alertStyle == .informational)
checker.checkForUpdatesManually()
NSAlert.answers = [.alertFirstButtonReturn]
let invalidFeed = String(decoding: feed, as: UTF8.self).replacingOccurrences(of: "https://superdimmer.com/releases/", with: "file:///")
session.finish(data: Data(invalidFeed.utf8))
precondition(browser.opened.count == 3 && NSAlert.presented.last?.alertStyle == .warning)
print("PASS release notes, browser refusal, invalid link and manual download retry")

NSAlert.presented.removeAll()
checker.checkForUpdatesManually()
checker.isBetaChannelEnabled = true
session.finish(data: feed)
precondition(NSAlert.presented.last?.alertStyle == .warning, "A stale stable feed was presented as beta")
checker.checkForUpdatesManually()
precondition(session.pending.first?.request.url?.path == "/version-beta.json")
session.finish(data: feed)
precondition(NSAlert.presented.last?.messageText.contains("Beta") == true)
print("PASS channel switch while a request is in flight")
