import Foundation
import Synchronization
import Testing
@testable import FUMailKit

private let chat = id("PAGED")

private func names(_ from: Int, _ to: Int) -> [String] { (from...to).map { String(format: "M%02d", $0) } }

/// A stand-in Mac with one chat, answering `?limit=`, `?after=` and `?before=` as the Mac's API does (or, with
/// `honoursPaging` off, as a Mac from before paging: the whole chat, whatever was asked). As Android's `Pager`.
final class Pager: DesktopTransport {
    struct State: Sendable {
        /// Every request, with its query.
        var requests: [String] = []
        var messages = names(1, 45)
        var busy: Set<String> = []
        var updatedAt = "2026-11-24T09:00:00Z"
        var changedAt: String?
        var honoursPaging = true
        /// Holds back the answer to `?before=` / `?after=` while true (it's written when asked).
        var holdBefore = false
        var holdAfter = false
        /// The next `?after=` fails (500).
        var failAfter = false
        /// `?limit=` fails (500) while true.
        var failLimit = false
        /// `/v1/info` fails (500) while true, after the list has been answered.
        var failInfo = false
        /// The list fails (500) while true.
        var failList = false
        /// What M45 says: changed in place.
        var lastText = "text M45"
        var stream: AsyncThrowingStream<StreamItem, Error>.Continuation?
    }

    let display = "http://fake-mac:8765"
    let state = Mutex(State())

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    var requests: [String] { state.withLock { $0.requests } }
    func chatGets() -> [String] { requests.filter { $0.hasPrefix("GET /v1/conversations/\(chat.uuidString)") } }
    func count(_ request: String) -> Int { requests.filter { $0 == request }.count }
    func push(_ event: String) { _ = state.withLock { $0.stream }?.yield(.data(event)) }
    func drop() { state.withLock { $0.stream }?.finish(throwing: URLError(.networkConnectionLost)) }

    static func message(_ name: String) -> String {
        #"{"id":"\#(id(name))","role":"assistant","text":"text \#(name)","createdAt":"2026-11-24T09:00:00Z"}"#
    }

    private func row(_ now: State) -> String {
        #"{"id":"\#(chat)","title":"T","createdAt":"2026-11-24T09:00:00Z","updatedAt":"\#(now.updatedAt)""#
            + (now.changedAt.map { #","changedAt":"\#($0)""# } ?? "")
    }

    func send(_ method: String, _ fullPath: String, body: Data?) async throws -> Data {
        let now = state.withLock { state in
            state.requests.append("\(method) \(fullPath)")
            return state
        }
        let path = String(fullPath.prefix { $0 != "?" })
        let answer: String = switch "\(method) \(path)" {
        case "GET /v1/info": try await info(now)
        case "GET /v1/editors", "GET /v1/commands": "[]"
        case "GET /v1/conversations" where now.failList: throw Problems.forStatus(500, reason: "list broke", url: display)
        case "GET /v1/conversations": "[\(row(now))}]"
        case "GET /v1/conversations/\(chat.uuidString)": try await detail(fullPath, now)
        default: #"{"ok":true}"#
        }
        return Data(answer.utf8)
    }

    private func info(_ now: State) async throws -> String {
        guard now.failInfo else { return try fixture("info.json") }
        await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        throw Problems.forStatus(500, reason: "info broke", url: display)
    }

    /// As the Mac's `GET conversations/{id}`.
    private func detail(_ fullPath: String, _ now: State) async throws -> String {
        let query = URLComponents(string: "http://x\(fullPath)")?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let byID = Dictionary(uniqueKeysWithValues: now.messages.map { (id($0).uuidString, $0) })
        let after = value("after").flatMap { byID[$0] }
        let before = value("before").flatMap { byID[$0] }
        let limit = value("limit").flatMap(Int.init).map { max(1, $0) }
        let all = now.messages
        var hasMore: Bool?
        let page: [String]
        if !now.honoursPaging {
            page = all
        } else if value("after") != nil {
            page = after.flatMap { all.firstIndex(of: $0) }.map { Array(all[($0 + 1)...]) } ?? all
        } else if value("before") != nil {
            let prefix = before.flatMap { all.firstIndex(of: $0) }.map { Array(all[..<$0]) } ?? []
            hasMore = limit.map { prefix.count > $0 } ?? false
            page = limit.map { Array(prefix.suffix($0)) } ?? prefix
        } else if let limit {
            hasMore = all.count > limit
            page = Array(all.suffix(limit))
        } else {
            page = all
        }
        if value("before") != nil { await held { $0.holdBefore } }
        if value("after") != nil {
            if state.withLock({ state in defer { state.failAfter = false }; return state.failAfter }) {
                throw Problems.forStatus(500, reason: "after broke", url: display)
            }
            await held { $0.holdAfter }
        }
        if value("limit") != nil, now.failLimit { throw Problems.forStatus(500, reason: "limit broke", url: display) }
        let messages = page.map(Self.message).joined(separator: ",").replacingOccurrences(of: "text M45", with: now.lastText)
        let busy = page.filter(now.busy.contains).map { "\"\(id($0))\"" }.joined(separator: ",")
        return #"{"conversation":\#(row(now)),"messages":[\#(messages)]},"#
            + #""answering":false,"busyMessages":[\#(busy)]"# + (hasMore.map { #","hasMore":\#($0)"# } ?? "") + "}"
    }

    private func held(_ is: @escaping @Sendable (State) -> Bool) async {
        while state.withLock({ `is`($0) }) { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value }
    }

    func health() async throws {}

    func events() -> AsyncThrowingStream<StreamItem, Error> {
        let (stream, continuation) = AsyncThrowingStream<StreamItem, Error>.makeStream()
        set {
            $0.requests.append("GET /v1/events")
            $0.stream = continuation
        }
        continuation.yield(.opened)
        return stream
    }
}

/// Reconnecting fetches only chats that changed (and only what's new in them); older messages come a page at a
/// time. The same cases as Android's `PagingTest`.
@MainActor
struct PagingTests {
    private let desktop = Pager()

    private func ids(_ list: [String]) -> [UUID] { list.map(id) }
    private func shown(_ client: RemoteClient) -> [UUID] { client.state.conversation(chat)?.messages.map(\.id) ?? [] }
    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    private func open(now: @escaping @Sendable () -> Date = { .now }) async -> RemoteClient {
        let client = RemoteClient(transport: desktop, backoff: Backoff(first: .milliseconds(20), max: .milliseconds(100)),
                                  retryPauses: [.seconds(60)], now: now)
        client.start()
        await eventually("connected") { client.state.connection.connected && client.state.conversations.count == 1 }
        client.loadMessages(chat)
        await eventually("the chat") { !client.state.unloaded.contains(chat) }
        return client
    }

    private func reconnect(_ client: RemoteClient) async {
        let before = desktop.count("GET /v1/commands")
        desktop.drop()
        await eventually("reconnected and up to date") {
            desktop.count("GET /v1/commands") > before && client.state.connection.connected && client.state.outOfDate.isEmpty
        }
    }

    // MARK: Opening and paging

    @Test func aChatOpensAtItsNewestPage() async {
        let client = await open()
        #expect(desktop.chatGets() == ["GET /v1/conversations/\(chat)?limit=30"])
        #expect(shown(client) == ids(names(16, 45)))
        #expect(client.state.moreMessages.contains(chat))
        client.close()
    }

    @Test func earlierMessagesArePutFirstAPageAtATime() async {
        desktop.set { $0.messages.insert(contentsOf: (1...30).map { String(format: "N%02d", $0) }, at: 0) }  // 75 in all
        let client = await open()
        client.loadEarlierMessages(chat)
        await eventually("the first earlier page") { shown(client).count == 60 }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?before=\(id("M16"))&limit=30")
        #expect(Array(shown(client).suffix(45)) == ids(names(1, 45)))
        #expect(client.state.moreMessages.contains(chat))
        client.loadEarlierMessages(chat)
        await eventually("the last earlier page") { shown(client).count == 75 }
        #expect(shown(client) == ids(desktop.state.withLock { $0.messages }))
        #expect(!client.state.moreMessages.contains(chat))
        #expect(!client.state.loadingEarlier.contains(chat))
        let asked = desktop.chatGets().count
        client.loadEarlierMessages(chat)  // nothing more over there: not asked
        await settle()
        #expect(desktop.chatGets().count == asked)
        client.close()
    }

    @Test func anEarlierPageForAChatFetchedAgainMeanwhileIsDropped() async {
        let client = await open()
        desktop.set { $0.holdBefore = true }
        client.loadEarlierMessages(chat)
        await eventually("asked") { desktop.chatGets().last?.contains("before=") == true }
        #expect(client.state.loadingEarlier.contains(chat))
        // Five new messages, then a config reload: its newest page starts at M21, so the page before M16 no longer joins up.
        desktop.set { $0.messages += names(46, 50) }
        desktop.push(#"{"type":"config_changed"}"#)
        await eventually("fetched again") { shown(client) == ids(names(21, 50)) }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        desktop.set { $0.holdBefore = false }
        await eventually("the page ended") { !client.state.loadingEarlier.contains(chat) }
        #expect(shown(client) == ids(names(21, 50)))
        #expect(client.state.moreMessages.contains(chat))
        client.close()
    }

    // MARK: Reconnecting

    @Test func anUnchangedChatIsNotFetchedAgain() async {
        let client = await open()
        let asked = desktop.chatGets().count
        await reconnect(client)
        await settle()
        #expect(desktop.chatGets().count == asked)
        #expect(shown(client) == ids(names(16, 45)))
        client.close()
    }

    @Test func aChangedChatFetchesOnlyWhatsNew() async {
        let client = await open()
        desktop.set {
            $0.messages += names(46, 47)
            $0.updatedAt = "2026-11-24T09:05:00Z"
        }
        await reconnect(client)
        await eventually("the new messages") { shown(client).count == 32 }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(client) == ids(names(16, 47)))
        #expect(client.state.conversation(chat)?.updatedAt == t0 + 3_600 * 24 * 11 + 3_600 + 300)
        #expect(client.state.moreMessages.contains(chat))  // the earlier ones are still there to fetch
        client.close()
    }

    @Test func aMacThatIgnoresAfterGivesTheWholeChatWhichReplacesTheCopy() async {
        let client = await open()
        #expect(shown(client) == ids(names(16, 45)))  // only the newest page here
        desktop.set {
            $0.honoursPaging = false  // e.g. an older FU Mail on the Mac again
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:05:00Z"
        }
        await reconnect(client)
        await eventually("the new message") { shown(client).contains(id("M46")) }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(client) == ids(names(1, 46)))  // in order: not M16…M45, then M01…M15 and M46
        client.close()
    }

    @Test func aMessageThatCameAsAnEventDuringADeltaIsntTakenForAWholeChat() async {
        let client = await open()
        // Changed while away, and its ?after= fails on reconnecting: it's out of date, to be tried again.
        desktop.set {
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:05:00Z"
            $0.failAfter = true
        }
        let before = desktop.count("GET /v1/commands")
        desktop.drop()
        await eventually("reconnected, the chat still out of date") {
            desktop.count("GET /v1/commands") > before && client.state.connection.connected && client.state.outOfDate[chat] != nil
        }
        // Reopened: tried again with ?after=M45, and M46 arrives as an event while that's on its way.
        desktop.set { $0.holdAfter = true }
        let asked = desktop.chatGets().count
        client.loadMessages(chat)
        await eventually("asked again") { desktop.chatGets().count > asked }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        desktop.push(#"{"type":"message_appended","conversationID":"\#(chat)","message":\#(Pager.message("M46"))}"#)
        await eventually("the event") { shown(client).last == id("M46") }
        desktop.set { $0.holdAfter = false }  // its answer has M46 again
        await eventually("up to date") { client.state.outOfDate.isEmpty }
        #expect(shown(client) == ids(names(16, 46)))  // appended once, not replaced by the whole chat
        client.close()
    }

    @Test func aChatThatWasBusyGetsItsNewestPageInFull() async {
        let client = await open()
        desktop.set { $0.busy.insert("M45") }
        desktop.push(#"{"type":"busy","messageID":"\#(id("M45"))","busy":true}"#)
        await eventually("busy here") { client.state.busyMessages.contains(id("M45")) }
        desktop.set { $0.busy = [] }  // finished while this device wasn't listening; updatedAt unchanged
        let asked = desktop.chatGets().count
        await reconnect(client)
        #expect(desktop.chatGets().count == asked + 1)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        #expect(!client.state.busyMessages.contains(id("M45")))
        client.close()
    }

    @Test func aChatThatWasAnsweringGetsItsNewestPageInFull() async {
        let client = await open()
        desktop.push(#"{"type":"chat_status","conversationID":"\#(chat)","status":"Checking…"}"#)
        await eventually("answering here") { client.state.isAnswering(chat) }
        let asked = desktop.chatGets().count
        await reconnect(client)
        #expect(desktop.chatGets().count == asked + 1)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        #expect(!client.state.isAnswering(chat))
        client.close()
    }

    @Test func changedAtIsComparedWhenTheMacSendsIt() async {
        desktop.set { $0.changedAt = "2026-11-24T09:00:00Z" }
        let client = await open()
        var asked = desktop.chatGets().count
        await reconnect(client)
        await settle()
        #expect(desktop.chatGets().count == asked)  // same changedAt: skipped
        // A card changed in place: updatedAt stays, ?after= would bring nothing.
        desktop.set { $0.changedAt = "2026-11-24T09:01:00Z" }
        await reconnect(client)
        #expect(desktop.chatGets().count == asked + 1)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        // A message added, nothing after it: only what's new.
        desktop.set {
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:02:00Z"
            $0.changedAt = "2026-11-24T09:02:00Z"
        }
        await reconnect(client)
        await eventually("the new message") { shown(client).contains(id("M46")) }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        // A message added, then its card changed after it (changedAt past updatedAt): the newest page.
        asked = desktop.chatGets().count
        desktop.set {
            $0.messages.append("M47")
            $0.updatedAt = "2026-11-24T09:03:00Z"
            $0.changedAt = "2026-11-24T09:04:00Z"
        }
        await reconnect(client)
        #expect(desktop.chatGets().count == asked + 1)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        #expect(shown(client) == ids(names(18, 47)))
        client.close()
    }

    // MARK: The same second (the API's dates are whole seconds)

    /// This device's clock, in seconds after the chat's first `updatedAt` (2026-11-24T09:00:00Z).
    private final class Clock: Sendable {
        private let seconds: Mutex<Double>
        init(_ seconds: Double) { self.seconds = Mutex(seconds) }
        func set(_ value: Double) { seconds.withLock { $0 = value } }
        var now: Date { t0 + 3_600 * 24 * 11 + 3_600 + seconds.withLock { $0 } }
    }

    @Test func aMessageInTheSameSecondAsTheLastUpdateIsFetched() async {
        let clock = Clock(0.4)
        let client = await open { clock.now }
        // Added while away, in the second this device was last up to date: the list looks unchanged.
        desktop.set { $0.messages.append("M46") }
        clock.set(20)
        await reconnect(client)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(client) == ids(names(16, 46)))
        // Up to date well after that second now: skipped again.
        let asked = desktop.chatGets().count
        await reconnect(client)
        await settle()
        #expect(desktop.chatGets().count == asked)
        client.close()
    }

    @Test func aClockSomeSecondsAheadDoesntHideTheSameSecond() async {
        let clock = Clock(8)
        let client = await open { clock.now }
        desktop.set { $0.messages.append("M46") }
        await reconnect(client)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(client).last == id("M46"))
        client.close()
    }

    @Test func anEventMovesWhenThisDeviceWasLastUpToDate() async {
        let clock = Clock(0.4)
        let client = await open { clock.now }
        clock.set(20)
        desktop.push(#"{"type":"busy","messageID":"\#(id("X"))","busy":true}"#)
        await eventually("the event") { client.state.busyMessages.contains(id("X")) }
        let asked = desktop.chatGets().count
        await reconnect(client)
        await settle()
        #expect(desktop.chatGets().count == asked)  // last changed twenty seconds before: nothing can be missing
        client.close()
    }

    @Test func aMessageAddedDuringASlowCatchUpIsFetchedNextTime() async {
        let clock = Clock(0.4)
        let client = await open { clock.now }
        clock.set(300.3)
        desktop.set {
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:05:00Z"
            $0.holdAfter = true
        }
        let (asked, commands) = (desktop.chatGets().count, desktop.count("GET /v1/commands"))
        desktop.drop()
        await eventually("asked for what's new") { desktop.chatGets().count > asked }
        // Added in the same second, after the answer was written; its event is lost. The answer takes half a minute.
        desktop.set { $0.messages.append("M47") }
        clock.set(330)
        desktop.set { $0.holdAfter = false }
        await eventually("caught up") {
            desktop.count("GET /v1/commands") > commands && client.state.connection.connected && client.state.outOfDate.isEmpty
        }
        #expect(shown(client).last == id("M46"))
        await reconnect(client)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M46"))")
        #expect(shown(client).last == id("M47"))
        client.close()
    }

    @Test func aFailedCatchUpDoesntCountAsUpToDate() async {
        let clock = Clock(0.4)
        let client = await open { clock.now }
        clock.set(330)
        desktop.set {
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:05:00Z"
            $0.failAfter = true
        }
        let commands = desktop.count("GET /v1/commands")
        desktop.drop()
        await eventually("reconnected, the chat still out of date") {
            desktop.count("GET /v1/commands") > commands && client.state.connection.connected && client.state.outOfDate[chat] != nil
        }
        // An event, then another drop: the list has the dates from last time, but M46 never came.
        desktop.push(#"{"type":"busy","messageID":"\#(id("X"))","busy":true}"#)
        await eventually("the event") { client.state.busyMessages.contains(id("X")) }
        await reconnect(client)
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(client).last == id("M46"))
        client.close()
    }

    // MARK: A fetch that failed is still owed after another reconnect

    private func lastText(_ client: RemoteClient) -> String? {
        client.state.conversation(chat)?.messages.first { $0.id == id("M45") }?.text
    }

    /// Dropped, then connected again with the chat's fetch (or the info) failed.
    private func reconnectFailing(_ client: RemoteClient) async {
        let commands = desktop.count("GET /v1/commands")
        desktop.drop()
        await eventually("reconnected, the chat still out of date") {
            desktop.count("GET /v1/commands") > commands && client.state.connection.connected && client.state.outOfDate[chat] != nil
        }
    }

    @Test func aFailedFullFetchIsMadeAgainAfterAnotherReconnect() async {
        desktop.set { $0.changedAt = "2026-11-24T09:00:00Z" }
        let client = await open()
        desktop.set {
            $0.lastText = "changed"
            $0.changedAt = "2026-11-24T09:01:00Z"
            $0.failLimit = true
        }
        await reconnectFailing(client)
        #expect(lastText(client) == "text M45")
        desktop.set { $0.failLimit = false }
        await reconnect(client)  // the list is as it was last time
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        #expect(lastText(client) == "changed")
        // Fetched: nothing is owed any more.
        let asked = desktop.chatGets().count
        await reconnect(client)
        await settle()
        #expect(desktop.chatGets().count == asked)
        client.close()
    }

    @Test func aChangeListedWhenTheInfoFailedIsFetchedAfterAnotherReconnect() async {
        desktop.set { $0.changedAt = "2026-11-24T09:00:00Z" }
        let client = await open()
        desktop.set {
            $0.lastText = "changed"
            $0.changedAt = "2026-11-24T09:01:00Z"
            $0.failInfo = true
        }
        await reconnectFailing(client)
        desktop.set { $0.failInfo = false }
        await reconnect(client)
        #expect(lastText(client) == "changed")
        client.close()
    }

    @Test func aMessageMissedBeforeANewerOneArrivesIsStillFetched() async {
        let client = await open()
        desktop.set {
            $0.messages.append("M46")
            $0.updatedAt = "2026-11-24T09:05:00Z"
            $0.failAfter = true
        }
        await reconnectFailing(client)
        // ?after= the newest message here would skip M46 now.
        desktop.set { $0.messages.append("M47") }
        desktop.push(#"{"type":"message_appended","conversationID":"\#(chat)","message":\#(Pager.message("M47"))}"#)
        await eventually("the event") { shown(client).last == id("M47") }
        client.loadMessages(chat)  // reopened: tried again at once
        await eventually("up to date") { client.state.outOfDate.isEmpty }
        #expect(Array(shown(client).suffix(3)) == ids(["M45", "M46", "M47"]))
        client.close()
    }

    @Test func aChangeFromWhileTheListFailedIsFetchedLater() async {
        desktop.set { $0.changedAt = "2026-11-24T09:00:00Z" }
        let client = await open()
        desktop.set {
            $0.lastText = "changed"
            $0.changedAt = "2026-11-24T09:01:00Z"
            $0.failList = true
        }
        await reconnectFailing(client)
        // Connected, and a list asked for by an event moves the dates here.
        desktop.set { $0.failList = false }
        desktop.push(#"{"type":"conversations_changed"}"#)
        await eventually("the list") { client.state.changedAt[chat] == t0 + 3_600 * 24 * 11 + 3_600 + 60 }
        await reconnect(client)
        #expect(lastText(client) == "changed")
        client.close()
    }

    @Test func aFailedConfigReloadIsMadeAgainAfterAReconnect() async {
        let client = await open()
        desktop.set {
            $0.lastText = "changed"
            $0.failLimit = true
        }
        let asked = desktop.chatGets().count
        desktop.push(#"{"type":"config_changed"}"#)
        await eventually("asked") { desktop.chatGets().count > asked && client.state.outOfDate[chat] != nil }
        desktop.set { $0.failLimit = false }
        await reconnect(client)
        #expect(lastText(client) == "changed")
        client.close()
    }

    @Test func aConfigReloadStillFetchesTheNewestPage() async {
        let client = await open()
        let asked = desktop.chatGets().count
        desktop.push(#"{"type":"config_changed"}"#)
        await eventually("fetched again") { desktop.chatGets().count > asked }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?limit=30")
        client.close()
    }
}

/// The pure parts: the plan, and joining a page onto the copy. As Android's `PagingStateTest`.
struct PagingStateTests {
    private func message(_ name: String) -> ChatMessage { ChatMessage(id: id(name), role: .assistant, text: name, createdAt: t0) }
    private func conversation(_ messages: [String], updatedAt: Date = t0) -> Conversation {
        Conversation(id: chat, title: "T", createdAt: t0, updatedAt: updatedAt, messages: messages.map(message))
    }
    private func detail(_ messages: [String], hasMore: Bool? = nil, busy: [String] = [], status: String? = nil,
                        updatedAt: Date = t0) -> ConversationDetail {
        ConversationDetail(conversation: conversation(messages, updatedAt: updatedAt), chatStatus: status, answering: false,
                           busyMessages: busy.map(id), hasMore: hasMore)
    }
    private func row(_ updatedAt: Date = t0, changedAt: Date? = nil) -> ConversationListItem {
        ConversationListItem(id: chat, title: "T", createdAt: t0, updatedAt: updatedAt, changedAt: changedAt)
    }
    private func loaded(_ messages: [String]) -> RemoteState {
        var state = RemoteState()
        state.conversations = [conversation(messages)]
        return state
    }
    private func plan(_ before: RemoteState, _ item: ConversationListItem, upToDateAt: Date? = nil) -> Refetch? {
        var after = before
        after.setList([item])
        return after.refetchPlan(before: before, upToDateAt: upToDateAt)[chat]
    }
    private func shown(_ state: RemoteState) -> [UUID]? { state.conversation(chat)?.messages.map(\.id) }

    @Test func thePlanSkipsUnchangedAndFetchesNewerOrFull() {
        let before = loaded(["M1", "M2"])
        #expect(plan(before, row()) == .skip)
        #expect(plan(before, row(t0 + 1)) == .newer)
        var answering = before
        answering.chatStatus[chat] = "Checking…"
        #expect(plan(answering, row()) == .full)
        var busy = before
        busy.busyMessages = [id("M2")]
        #expect(plan(busy, row(t0 + 1)) == .full)
        #expect(plan(loaded([]), row()) == .full)  // empty here: always asked (the Mac may have lost it)
    }

    @Test func thePlanComparesChangedAtWhenSent() {
        var listed = loaded(["M1"])
        listed.setList([row(changedAt: t0)])
        #expect(plan(listed, row(changedAt: t0)) == .skip)
        // Changed in place (updatedAt the same): the whole newest page, since ?after= brings only new messages.
        #expect(plan(listed, row(changedAt: t0 + 1)) == .full)
        // A message added and nothing since: only what's new.
        #expect(plan(listed, row(t0 + 1, changedAt: t0 + 1)) == .newer)
        // A message added, then something changed in place after it: the whole page.
        #expect(plan(listed, row(t0 + 1, changedAt: t0 + 2)) == .full)
        // A Mac that starts sending changedAt equal to updatedAt: nothing changed.
        #expect(plan(loaded(["M1"]), row(changedAt: t0)) == .skip)
    }

    @Test func thePlanFetchesNewerForAChangeInTheSecondItWasLastUpToDate() {
        let before = loaded(["M1", "M2"])
        // The dates are the same, but a message later in that second would look so too.
        #expect(plan(before, row(), upToDateAt: t0) == .newer)
        #expect(plan(before, row(), upToDateAt: t0 + 0.9) == .newer)
        #expect(plan(before, row(), upToDateAt: t0 + 10) == .newer)  // the boundary
        #expect(plan(before, row(), upToDateAt: t0 - 60) == .newer)  // changed since
        #expect(plan(before, row(), upToDateAt: t0 + 10.1) == .skip)
        #expect(plan(before, row(), upToDateAt: nil) == .skip)
        // changedAt is what's compared when the Mac sends it.
        var listed = before
        listed.setList([row(changedAt: t0 + 10)])
        #expect(plan(listed, row(changedAt: t0 + 10), upToDateAt: t0 + 10.5) == .newer)
        #expect(plan(listed, row(changedAt: t0 + 10), upToDateAt: t0 + 21) == .skip)
    }

    @Test func theSameSecondDoesntTurnAFullFetchIntoNewer() {
        var answering = loaded(["M1"])
        answering.chatStatus[chat] = "Checking…"
        #expect(plan(answering, row(), upToDateAt: t0) == .full)
        #expect(plan(loaded([]), row(), upToDateAt: t0) == .full)
        #expect(plan(loaded(["M1"]), row(changedAt: t0 + 1), upToDateAt: t0) == .full)  // changed in place
    }

    @Test func thePlanFetchesWhatsStillOwed() {
        func plan(_ item: ConversationListItem, owed: Refetch) -> Refetch? {
            let before = loaded(["M1"])
            var after = before
            after.setList([item])
            return after.refetchPlan(before: before, upToDateAt: nil, owed: [chat: owed])[chat]
        }
        #expect(plan(row(), owed: .newer) == .newer)
        #expect(plan(row(), owed: .full) == .full)
        #expect(plan(row(t0 + 1), owed: .full) == .full)  // a new message since doesn't make it less
        #expect(plan(row(changedAt: t0 + 1), owed: .newer) == .full)
    }

    @Test func newerMessagesAreAppendedOnce() {
        var state = loaded(["M1", "M2"])
        state.moreMessages = [chat]
        state.busyMessages = [id("M1")]
        state.setNewer(detail(["M3", "M4"], busy: ["M4"], updatedAt: t0 + 9), after: id("M2"))
        #expect(shown(state) == ["M1", "M2", "M3", "M4"].map(id))
        #expect(state.busyMessages == [id("M1"), id("M4")])  // only the messages it sent are changed
        #expect(state.conversation(chat)?.updatedAt == t0 + 9)
        #expect(state.moreMessages.contains(chat))  // ?after= says nothing about older ones
    }

    @Test func newerMessagesGoBeforeOneThatCameAsAnEvent() {
        // M4 came as an event while ?after=M2 was on its way; its answer was written before M4.
        var state = loaded(["M1", "M2", "M4"])
        state.setNewer(detail(["M3"]), after: id("M2"))
        #expect(shown(state) == ["M1", "M2", "M3", "M4"].map(id))
    }

    @Test func aWholeChatSentForAfterReplacesTheCopy() {
        // Only the newest page is here; a Mac before paging sends everything: it replaces the copy, in order.
        var state = loaded(["M3", "M4"])
        state.setNewer(detail(["M1", "M2", "M3", "M4", "M5"]), after: id("M4"))
        #expect(shown(state) == ["M1", "M2", "M3", "M4", "M5"].map(id))
    }

    @Test func aMessageThatCameAsAnEventDuringTheFetchIsntTakenForAWholeChat() {
        // M3 came as an event while ?after=M2 was on its way: the answer (M3) is already here, but it's no whole chat.
        var state = loaded(["M1", "M2", "M3"])
        state.setNewer(detail(["M3"]), after: id("M2"))
        #expect(shown(state) == ["M1", "M2", "M3"].map(id))
        // And replayed over the answer, it isn't added twice.
        var replayed = loaded(["M1", "M2"])
        let event = APIEvent(type: "message_appended", conversationID: chat, message: message("M3"))
        replayed.setDetail(detail(["M3"]), after: id("M2"), reapplying: [event])
        #expect(shown(replayed) == ["M1", "M2", "M3"].map(id))
    }

    @Test func earlierMessagesArePutFirstWithoutDuplicates() {
        var start = loaded(["M3", "M4"])
        start.moreMessages = [chat]
        start.loadingEarlier = [chat]
        var more = start
        more.setEarlier(detail(["M1", "M2", "M3"], hasMore: true), in: chat)
        #expect(shown(more) == ["M1", "M2", "M3", "M4"].map(id))
        #expect(more.moreMessages.contains(chat))
        #expect(!more.loadingEarlier.contains(chat))
        // The Mac says there are more but sent nothing new: the button goes, rather than asking forever.
        var nothingNew = more
        nothingNew.setEarlier(detail(["M1"], hasMore: true), in: chat)
        #expect(!nothingNew.moreMessages.contains(chat))
        var last = more
        last.setEarlier(detail(["M0"], hasMore: false), in: chat)
        #expect(!last.moreMessages.contains(chat))
        #expect(shown(last)?.first == id("M0"))
    }

    @Test func hasMoreFromAFullFetchShowsTheButton() {
        var state = RemoteState()
        state.conversations = [conversation([])]
        state.unloaded = [chat]
        var paged = state
        paged.setDetail(detail(["M2", "M3"], hasMore: true))
        #expect(paged.moreMessages.contains(chat))
        var old = state
        old.setDetail(detail(["M2", "M3"]))  // a Mac before paging
        #expect(!old.moreMessages.contains(chat))
    }

    @Test func changedAtIsDecodedAndOptional() throws {
        let rows = try decode([ConversationListItem].self, #"""
            [{"id":"\#(chat)","title":"T","createdAt":"2026-11-24T09:00:00Z","updatedAt":"2026-11-24T09:00:00Z","changedAt":"2026-11-24T09:01:00Z"},
             {"id":"\#(id("OLD"))","title":"T","createdAt":"2026-11-24T09:00:00Z","updatedAt":"2026-11-24T09:00:00Z"}]
            """#)
        #expect(rows[0].changedAt == rows[0].updatedAt + 60)
        #expect(rows[1].changedAt == nil)
        let paged = try decode(ConversationDetail.self, #"""
            {"conversation":{"id":"\#(chat)","title":"T","createdAt":"2026-11-24T09:00:00Z","updatedAt":"2026-11-24T09:00:00Z","messages":[]},"answering":false,"busyMessages":[],"hasMore":true}
            """#)
        #expect(paged.hasMore == true)
    }
}

/// Original | HTML | Summary is each device's own: choosing a tab sends only what fills in a missing HTML body or summary.
struct ThreadTabTests {
    private func thread() throws -> ThreadCard {
        let html = try fixture("thread-message.json")
            .replacingOccurrences(of: #""card":{"thread":{"_0":{"#, with: #""card":{"thread":{"_0":{"canShowHTML":true,"#)
        guard case .thread(let card) = try decode(ChatMessage.self, html).card else { throw CancellationError() }
        return card
    }

    @Test func originalSendsNothing() throws {
        var card = try thread()
        #expect(card.actions(selecting: .original) == [])
        card.side = .summary  // the Mac's side doesn't matter
        card.showingHTML = true
        #expect(card.actions(selecting: .original) == [])
    }

    @Test func htmlIsFetchedOnlyWhenAMessageHasNone() throws {
        var card = try thread()
        #expect(card.messages.contains { $0.bodyHTML == nil })
        #expect(card.actions(selecting: .html) == [.showHTML(on: true)])
        for index in card.messages.indices { card.messages[index].bodyHTML = "<p>Hi</p>" }
        #expect(card.actions(selecting: .html) == [])
        card.showingHTML = false  // even when the Mac's card says it isn't showing HTML
        #expect(card.actions(selecting: .html) == [])
    }

    @Test func theSummaryIsWrittenOnlyWhenThereIsNone() throws {
        var card = try thread()
        card.summary = nil
        #expect(card.actions(selecting: .summary) == [.setSide(.summary)])
        card.summary = ThreadCard.Summary(text: "Bob asks about Q4.", state: .done, by: "local")
        #expect(card.actions(selecting: .summary) == [])
        card.summary = ThreadCard.Summary(text: "", state: .writing, by: "local")
        #expect(card.actions(selecting: .summary) == [])  // already being written
    }

    /// The summary's three states as the Mac (and the TUI's --serve, after 2.10.7) send them while the
    /// Summary tab's summary is written.
    @Test func theSummaryStatesDecodeAsTheServersSendThem() throws {
        let writing = try decode(ThreadCard.Summary.self, #"{"text":"","state":{"writing":{}},"by":"local · gemma"}"#)
        #expect(writing == ThreadCard.Summary(text: "", state: .writing, by: "local · gemma"))
        let failed = try decode(ThreadCard.Summary.self, #"{"text":"","state":{"failed":{"_0":"The model timed out."}},"by":"local · gemma"}"#)
        #expect(failed.state == .failed("The model timed out."))
        let done = try decode(ThreadCard.Summary.self, #"{"text":"Bob asks about Q4.","state":{"done":{}},"by":""}"#)
        #expect(done == ThreadCard.Summary(text: "Bob asks about Q4.", state: .done, by: ""))
        // Any summary on the card, in whatever state, isn't asked for again by the tab (as on the Mac): a
        // failed one has Try again (`summarize` with `again`).
        var card = try thread()
        for summary in [writing, failed, done] {
            card.summary = summary
            #expect(card.actions(selecting: .summary).isEmpty)
        }
    }

    @Test func theTabShownFallsBackFromHTMLWhenItIsntOffered() throws {
        var card = try thread()
        #expect(card.shownTab(.html) == .html)
        card.archived = true
        #expect(card.shownTab(.html) == .original)
        #expect(card.shownTab(.summary) == .summary)
    }
}
