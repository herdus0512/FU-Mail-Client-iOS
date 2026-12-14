import Foundation
import Synchronization
import Testing
@testable import FUMailKit

/// Home Screen quick actions (as the Android app's long-press shortcuts), against a stand-in Mac.
@MainActor
struct QuickLookTests {
    final class Stub: DesktopTransport {
        let display = "http://fake-mac:8765"
        let answers: [String: Result<String, RemoteProblem>]
        let asked = Mutex<[String]>([])
        init(_ answers: [String: Result<String, RemoteProblem>]) { self.answers = answers }

        func send(_ method: String, _ path: String, body: Data?) async throws -> Data {
            asked.withLock { $0.append("\(method) \(path)" + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? "")) }
            switch answers["\(method) \(path)"] ?? .success(#"{"ok":true}"#) {
            case .success(let text): return Data(text.utf8)
            case .failure(let problem): throw problem
            }
        }
        func health() async throws {}
        func events() -> AsyncThrowingStream<StreamItem, Error> { AsyncThrowingStream { _ in } }
    }

    private let draft = #"{"server":"tb","account":"work","draftID":"9","to":[{"email":"bob@x.com"}],"subject":"Re: Q4","headerMessageID":"<d@x>"}"#

    @Test func theTypesMatchInfoPlist() {
        #expect(QuickLook.allCases.map(\.rawValue) == ["rest-of-today", "pending-drafts"])
        #expect(QuickLook.allCases.map(\.title) == ["Rest of today", "Pending drafts"])
    }

    @Test func restOfTodayAsksForTheCalendarCard() async {
        let stub = Stub(["GET /v1/calendar/now": .success(#"{"kind":{"days":{"_0":1}},"events":[],"problems":[],"duplicatesRemoved":0}"#)])
        guard case .card(.events(let card)) = await QuickLook.restOfToday.fetch(stub) else { Issue.record("no card"); return }
        #expect(card.events.isEmpty)
        #expect(stub.asked.withLock { $0 } == ["GET /v1/calendar/now"])
    }

    @Test func pendingDraftsAsksForTheDrafts() async {
        let stub = Stub(["GET /v1/drafts?limit=10": .success(#"{"items":[\#(draft)],"problems":[]}"#)])
        guard case .card(.draftList(let card)) = await QuickLook.pendingDrafts.fetch(stub) else { Issue.record("no card"); return }
        #expect(card.items.map(\.draftID) == ["9"])
        #expect(stub.asked.withLock { $0 } == ["GET /v1/drafts?limit=10"])
    }

    @Test func aProblemIsSaidAsSiriSaysIt() async {
        let refused = RemoteProblem(.unreachable, "Can't reach it.")
        let stub = Stub(["GET /v1/calendar/now": .failure(refused)])
        let answer = await QuickLook.restOfToday.fetch(stub)
        #expect(answer == .problem(RestOfToday.sentence(for: refused, url: stub.display)))
        #expect(QuickLook.siriSummary(answer) == RestOfToday.sentence(for: refused, url: stub.display))
    }

    @Test func siriSummaryReportsCountsOnly() throws {
        let noEvents = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[],"problems":[],"duplicatesRemoved":0}"#)
        #expect(QuickLook.siriSummary(.card(.events(noEvents))) == "Nothing more on today.")
        let oneEvent = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[{"server":"google","eventID":"1","title":"Standup","allDay":false,"organizedByMe":false,"recurring":false}],"problems":[],"duplicatesRemoved":0}"#)
        #expect(QuickLook.siriSummary(.card(.events(oneEvent))) == "You have 1 event left today.")
        let twoEvents = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[{"server":"google","eventID":"1","title":"Standup","allDay":false,"organizedByMe":false,"recurring":false},{"server":"google","eventID":"2","title":"Lunch","allDay":false,"organizedByMe":false,"recurring":false}],"problems":[],"duplicatesRemoved":0}"#)
        #expect(QuickLook.siriSummary(.card(.events(twoEvents))) == "You have 2 events left today.")

        let noDrafts = try decode(DraftListCard.self, #"{"items":[],"problems":[]}"#)
        #expect(QuickLook.siriSummary(.card(.draftList(noDrafts))) == "No drafts waiting.")
        let oneDraft = try decode(DraftListCard.self, #"{"items":[\#(draft)],"problems":[]}"#)
        #expect(QuickLook.siriSummary(.card(.draftList(oneDraft))) == "You have 1 pending draft.")
        let twoDrafts = try decode(DraftListCard.self, #"{"items":[\#(draft),\#(draft)],"problems":[]}"#)
        #expect(QuickLook.siriSummary(.card(.draftList(twoDrafts))) == "You have 2 pending drafts.")
    }

    @Test func siriReadsTheEventsOut() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        let au = Locale(identifier: "en_AU")
        func event(_ id: Int, _ title: String, start: String?, allDay: Bool = false) -> String {
            let when = start.map { #","start":"\#($0)""# } ?? ""
            return #"{"server":"google","eventID":"\#(id)","title":"\#(title)","allDay":\#(allDay),"organizedByMe":false,"#
                + #""recurring":false\#(when)}"#
        }
        let card = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":["#
            + [event(1, "Supplier call", start: "2026-12-14T10:30:00Z"), event(2, "Leave", start: nil, allDay: true),
               event(3, "Ignivo review", start: "2026-12-14T13:00:00Z")].joined(separator: ",")
            + #"],"problems":[],"duplicatesRemoved":0}"#)
        let spoken = QuickLook.readOut(.card(.events(card)), timeZone: utc, locale: au)
        #expect(spoken.hasPrefix("You have 3 events left today: 10:30"))
        #expect(spoken.contains("Supplier call; all day, Leave; 1:00"))
        #expect(spoken.hasSuffix(", ig nee voh review."))

        let none = try decode(EventListCard.self, #"{"kind":{"days":{"_0":1}},"events":[],"problems":[],"duplicatesRemoved":0}"#)
        #expect(QuickLook.readOut(.card(.events(none))) == "Nothing more on today.")
    }

    @Test func siriReadsTheDraftsOutAndCountsTheRest() throws {
        let named = #"{"server":"tb","account":"work","draftID":"1","to":[{"name":"Dana","email":"d@x.com"},"#
            + #"{"email":"e@x.com"}],"subject":"Fwd: RE: Supplier contract","headerMessageID":"<a@x>"}"#
        let blank = #"{"server":"tb","account":"work","draftID":"2","to":[],"subject":" ","headerMessageID":"<b@x>"}"#
        let two = try decode(DraftListCard.self, #"{"items":[\#(named),\#(blank)],"problems":[]}"#)
        #expect(QuickLook.readOut(.card(.draftList(two)))
                == "You have 2 pending drafts: to Dana and 1 more, Supplier contract; to nobody yet, no subject.")

        let ten = try decode(DraftListCard.self, #"{"items":["# + Array(repeating: draft, count: 10).joined(separator: ",")
                             + #"],"problems":[]}"#)
        let spoken = QuickLook.readOut(.card(.draftList(ten)))
        #expect(spoken.hasPrefix("You have 10 pending drafts: to bob@x.com, Q4; "))
        #expect(spoken.hasSuffix("; and 2 more."))
        #expect(spoken.components(separatedBy: "to bob@x.com, Q4").count - 1 == QuickLook.maxReadOutItems)
    }

    @Test func aProblemIsReadOutAsIs() {
        #expect(QuickLook.readOut(.problem("Can't reach it.")) == "Can't reach it.")
    }

    @Test func aDraftOpensInANewChat() async throws {
        let stub = Stub(["POST /v1/conversations": .success(#"{"id":"\#(id("NEW").uuidString)"}"#)])
        let client = RemoteClient(transport: stub)
        let summary = try decode(DraftSummary.self, draft)
        #expect(await client.openDraftInNewChat(summary) == id("NEW"))
        await eventually("opened") { stub.asked.withLock { $0 }.count == 2 }
        #expect(stub.asked.withLock { $0 } == [
            "POST /v1/conversations",
            #"POST /v1/conversations/\#(id("NEW"))/open {"draft":{"account":"work","draftID":"9","headerMessageID":"<d@x>","server":"tb","#
                + #""subject":"Re: Q4","to":[{"email":"bob@x.com"}]}}"#,
        ])
        client.close()
    }
}
