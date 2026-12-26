import Foundation
import Testing
@testable import FUMailKit

/// The copy kept on the device between launches: what's kept of it, the file, and a client that starts from
/// it and catches up from there.
@MainActor
struct CacheTests {
    private let desktop = Pager()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "fumail-cache-\(UUID().uuidString)")
    private var file: URL { folder.appending(path: "chat-cache.json") }
    private func store(_ key: String = "K") -> ChatCacheStore { ChatCacheStore(url: file, key: key) }

    private func message(_ name: String) -> ChatMessage {
        ChatMessage(id: id(name), role: .assistant, text: "text \(name)", createdAt: t0)
    }

    private func chatWith(_ name: String, messages count: Int) -> Conversation {
        Conversation(id: id(name), title: name, createdAt: t0, updatedAt: t0,
                     messages: (1...max(1, count)).prefix(count).map { message("\(name)-\($0)") })
    }

    private func client(_ cache: ChatCacheStore?) -> RemoteClient {
        RemoteClient(transport: desktop, backoff: Backoff(first: .milliseconds(20), max: .milliseconds(100)),
                     retryPauses: [.seconds(60)], cache: cache, cacheDelay: .milliseconds(20))
    }

    private func shown(_ client: RemoteClient) -> [UUID] { client.state.conversation(chat)?.messages.map(\.id) ?? [] }

    /// Connects, opens the chat and leaves it, as the app going to the background.
    private func openAndLeave(_ cache: ChatCacheStore) async {
        let first = client(cache)
        first.start()
        await eventually("connected") { first.state.connection.connected && first.state.conversations.count == 1 }
        first.loadMessages(chat)
        await eventually("the chat") { !first.state.unloaded.contains(chat) }
        first.stop()
        first.close()
    }

    // MARK: What's kept

    @Test func keepsTheListAndTheNewestPageOfTheChatsOpenedMostRecently() {
        var state = RemoteState()
        state.conversations = (1...12).map { chatWith("C\($0)", messages: 40) } + [chatWith("NEVER", messages: 0)]
        state.unloaded = [id("NEVER")]
        let opened = (1...12).map { id("C\($0)") }
        let snapshot = ChatCache.snapshot(of: state, recent: opened, upToDateAt: t0, owed: [:], key: "K",
                                          keep: 10, messages: 30)
        #expect(snapshot.conversations.map(\.id) == opened + [id("NEVER")])  // the whole list stays
        #expect(snapshot.keptChats == 10)
        for index in 1...10 {
            let kept = snapshot.conversations.first { $0.id == id("C\(index)") }
            #expect(kept?.messages.map(\.id) == (11...40).map { id("C\(index)-\($0)") })  // the newest 30
            #expect(snapshot.moreMessages.contains(id("C\(index)")))  // the rest still come from the Mac
        }
        #expect(snapshot.unloaded == [id("C11"), id("C12"), id("NEVER")])
        #expect(snapshot.conversations.filter { snapshot.unloaded.contains($0.id) }.allSatisfy { $0.messages.isEmpty })
    }

    @Test func aChatThatsGoneOrStillEmptyIsntKept() {
        var state = RemoteState()
        state.conversations = [chatWith("C1", messages: 3), chatWith("EMPTY", messages: 0)]
        let snapshot = ChatCache.snapshot(of: state, recent: [id("GONE"), id("EMPTY"), id("C1")], upToDateAt: nil,
                                          owed: [:], key: "K")
        #expect(snapshot.conversations.map(\.id) == [id("C1")])  // made here: the Mac doesn't have it yet
        #expect(snapshot.recent == [id("EMPTY"), id("C1")])
        #expect(snapshot.keptChats == 1)
    }

    @Test func aChatThatWasBusyOrOutOfDateIsFetchedInFullOnReconnecting() {
        var state = RemoteState()
        state.conversations = [chatWith("C1", messages: 2), chatWith("C2", messages: 2), chatWith("C3", messages: 2),
                               chatWith("C4", messages: 2)]
        state.chatStatus[id("C1")] = "Answering…"
        state.outOfDate[id("C2")] = .failed
        let snapshot = ChatCache.snapshot(of: state, recent: [id("C1"), id("C2"), id("C3"), id("C4")], upToDateAt: t0,
                                          owed: [id("C2"): .newer, id("C3"): .newer], key: "K")
        #expect(snapshot.owed == [id("C1"): .full, id("C2"): .full, id("C3"): .newer])
    }

    @Test func keepsAsManyMessagesAsAChatOpensAt() {
        #expect(ChatCache.keptMessages == RemoteClient.pageLimit)
    }

    // MARK: The file

    @Test func theFileGivesBackWhatWasSavedForTheSameMacAndToken() throws {
        var state = RemoteState()
        state.conversations = [chatWith("C1", messages: 2)]
        state.changedAt[id("C1")] = t0 + 5
        let snapshot = ChatCache.snapshot(of: state, recent: [id("C1")], upToDateAt: t0, owed: [id("C1"): .newer], key: "K")
        #expect(store().save(snapshot) != nil)
        #expect(store().load() == snapshot)
        #expect((try? file.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true)
    }

    @Test func anotherMacsOrTokensCopyIsDeletedNotShown() {
        var state = RemoteState()
        state.conversations = [chatWith("C1", messages: 2)]
        store("K").save(ChatCache.snapshot(of: state, recent: [], upToDateAt: nil, owed: [:], key: "K"))
        #expect(store("OTHER").load() == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theKeyNamesTheAddressAndTheTokenWithoutTheToken() {
        let key = ChatCache.key(address: "https://mac.example/", token: "secret-token")
        #expect(key == ChatCache.key(address: " https://mac.example", token: "secret-token"))
        #expect(key != ChatCache.key(address: "https://mac.example", token: "another"))
        #expect(key != ChatCache.key(address: "https://other.example", token: "secret-token"))
        #expect(!key.contains("secret"))
    }

    // MARK: A client starting from it

    @Test func theChatsShowFromTheCopyBeforeTheMacIsReached() async {
        await openAndLeave(store())
        let later = client(store())  // not started: the Mac isn't reached yet
        #expect(later.state.conversations.map(\.id) == [chat])
        #expect(shown(later) == names(16, 45).map(id))
        #expect(later.state.moreMessages.contains(chat))
        #expect(!later.state.connection.connected)
        #expect(later.cacheSummary?.chats == 1)
        later.close()
    }

    @Test func anUnchangedChatIsntFetchedAgainAfterARestart() async {
        await openAndLeave(store())
        let asked = desktop.chatGets().count
        let later = client(store())
        later.start()
        await eventually("connected and up to date") { later.state.connection.connected && later.state.outOfDate.isEmpty }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(desktop.chatGets().count == asked)
        #expect(shown(later) == names(16, 45).map(id))
        later.close()
    }

    @Test func aChatChangedWhileAwayFetchesOnlyWhatsNew() async {
        await openAndLeave(store())
        desktop.set {
            $0.messages += names(46, 47)
            $0.updatedAt = "2026-11-24T09:05:00Z"
        }
        let later = client(store())
        later.start()
        await eventually("the new messages") { shown(later).count == 32 }
        #expect(desktop.chatGets().last == "GET /v1/conversations/\(chat)?after=\(id("M45"))")
        #expect(shown(later) == names(16, 47).map(id))
        later.close()
    }

    @Test func clearingKeepsOnlyTheList() async {
        await openAndLeave(store())
        let later = client(store())
        later.clearCache()
        #expect(later.cacheSummary?.chats == 0)
        #expect(store().load()?.conversations.map(\.id) == [chat])
        #expect(store().load()?.unloaded == [chat])
        later.close()
    }

    @Test func aCopyThatCantBeReadYetIsReadOnStartAndNotSavedOverMeanwhile() async throws {
        await openAndLeave(store())
        // As a file iOS keeps locked until the device is unlocked.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let later = client(store())
        #expect(later.state.conversations.isEmpty)
        later.loadMessages(chat)  // would save soon after
        try? await Task.sleep(for: .milliseconds(100))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(store().load()?.keptChats == 1)  // not saved over
        later.start()
        #expect(shown(later) == names(16, 45).map(id))
        later.close()
    }

    @Test func turnedOnAgainWhatsHereIsKept() async {
        let first = client(nil)
        first.start()
        await eventually("connected") { first.state.connection.connected && first.state.conversations.count == 1 }
        first.loadMessages(chat)
        await eventually("the chat") { !first.state.unloaded.contains(chat) }
        first.setCache(store())
        #expect(store().load()?.keptChats == 1)
        #expect(first.cacheSummary?.chats == 1)
        first.close()
    }

    @Test func turnedOffNothingMoreIsSaved() async {
        let first = client(store())
        first.setCache(nil)
        first.start()
        await eventually("connected") { first.state.connection.connected && first.state.conversations.count == 1 }
        first.loadMessages(chat)
        await eventually("the chat") { !first.state.unloaded.contains(chat) }
        first.stop()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(first.cacheSummary == nil)
        first.close()
    }
}
