import Foundation
import Observation

/// How long to wait before reconnecting: 1 s, doubling, at most 30 s (as the Mac's remote mode).
public struct Backoff: Sendable {
    public var first: Duration
    public var max: Duration

    public init(first: Duration = .seconds(1), max: Duration = .seconds(30)) {
        self.first = first
        self.max = max
    }

    public func next(after current: Duration) -> Duration { Swift.min(current * 2, max) }
}

/// Uses the Mac's FU Mail through its API. `state` is a copy of the Mac's state kept up to date from
/// the event stream, which is open between `start()` and `stop()` (the app on screen). Mirrors the
/// Mac's `RemoteBackend` and the Android app's `RemoteClient`; like Android, text typed into a card's
/// sheet or the draft editor is sent once (Done, Write, Save), never while typing.
@MainActor
@Observable
public final class RemoteClient {
    public private(set) var state = RemoteState()

    /// The Mac's API, at the address in Settings.
    @ObservationIgnored public let transport: any DesktopTransport
    @ObservationIgnored private let backoff: Backoff
    @ObservationIgnored private let typedHold: Duration
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    /// Set by `close()`: this connection is finished (Settings changed); nothing more is sent or shown.
    @ObservationIgnored private var closed = false
    /// Card actions and typed text go out one at a time, in order (Done, then Insert).
    @ObservationIgnored private var actionChain: Task<Void, Never>?

    /// A chat's fetch while it's open, with the events that came meanwhile.
    private struct OpenFetch {
        var id: Conversation.ID
        var round: Int
        var events: [APIEvent] = []
    }

    /// Goes up on each reconnect, config_changed and return from the background. A fetch from an earlier
    /// round may be old: its answer isn't shown.
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var lastFetch = 0
    /// Open fetches by number (in the order they started), and the latest one shown of each chat.
    @ObservationIgnored private var fetches: [Int: OpenFetch] = [:]
    @ObservationIgnored private var shownFetch: [Conversation.ID: Int] = [:]
    /// Retries of chats that are out of date, one per chat; and config_changed's refetch.
    @ObservationIgnored private var retries: [Conversation.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var refetch: Task<Void, Never>?
    @ObservationIgnored private let retryPauses: [Duration]
    /// What each out-of-date chat still has to fetch, until that works: from the last resync's plan, or its
    /// newest page after config_changed. Kept over a reconnect, as the dates here no longer show it.
    @ObservationIgnored private var owed: [Conversation.ID: Refetch] = [:]
    /// When the chats here were last known to match the Mac's: the last event or catch-up. The API's dates are
    /// whole seconds, so the next catch-up asks again for chats changed around then or since (`dateLeeway`).
    @ObservationIgnored private var upToDateAt: Date?

    /// Where the copy is kept between launches (`ChatCache`); nil keeps nothing.
    @ObservationIgnored private var cache: ChatCacheStore?
    /// The chats opened here, most recent first: the first ones keep their messages in the cache.
    @ObservationIgnored private var recent: [Conversation.ID] = []
    @ObservationIgnored private var cacheSave: Task<Void, Never>?
    @ObservationIgnored private let cacheDelay: Duration
    /// What the cache holds, for Settings: nil when nothing is kept.
    public private(set) var cacheSummary: CacheSummary?

    public struct CacheSummary: Equatable, Sendable {
        /// Chats with messages kept.
        public var chats: Int
        public var bytes: Int
    }

    /// Messages per page of a chat (`?limit=`), as the Mac's.
    public static let pageLimit = 30

    public var display: String { transport.display }

    /// With `cache`, the copy kept there last time shows at once, until the Mac's comes; and it's kept there
    /// from now on.
    public init(transport: any DesktopTransport, backoff: Backoff = Backoff(), typedHold: Duration = .seconds(1),
                retryPauses: [Duration] = [2, 4, 8, 16, 30].map { .seconds($0) }, now: @escaping @Sendable () -> Date = { .now },
                cache: ChatCacheStore? = nil, cacheDelay: Duration = .seconds(1)) {
        self.transport = transport
        self.backoff = backoff
        self.typedHold = typedHold
        self.retryPauses = retryPauses
        self.now = now
        self.cache = cache
        self.cacheDelay = cacheDelay
        restoreCache()
    }

    /// Whether the cache has been read (or there was none to read).
    @ObservationIgnored private var cacheRead = false

    /// The copy kept last time, shown until the Mac's comes. Not read while the device is locked (iOS may
    /// start the app then): tried again on `start()`, and nothing is saved over it until it's been read.
    private func restoreCache() {
        guard let cache, !cacheRead else { return }
        switch cache.read() {
        case .locked:
            return
        case .nothing:
            cacheRead = true
        case .kept(let snapshot):
            cacheRead = true
            guard state.conversations.isEmpty else { return }  // the Mac's came first
            state.restore(snapshot)
            // As it was when it was saved: the catch-up on connecting fetches what changed since.
            upToDateAt = snapshot.savedAt
            owed = snapshot.owed
            recent = snapshot.recent
            cacheSummary = CacheSummary(chats: snapshot.keptChats, bytes: cache.size ?? 0)
        }
    }

    // MARK: Connection

    /// Opens the event stream (the app came on screen), fetching everything shown once it's open.
    public func start() {
        guard !closed, eventsTask == nil else { return }
        restoreCache()
        startRound()
        eventsTask = Task { await runEvents() }
    }

    /// Closes the event stream (the app went to the background). The copy is kept, and fetched again on `start()`.
    public func stop() {
        eventsTask?.cancel()
        eventsTask = nil
        stopUpdating()
        state.connection.connected = false
        saveCache()
    }

    /// This connection is finished (Settings changed). Nothing more is kept in the cache.
    public func close() {
        cacheSave?.cancel()
        cacheSave = nil
        closed = true
        stop()
        actionChain?.cancel()
    }

    // MARK: Cache

    /// Keeps the copy in `store` from now on, or (nil) stops keeping it. Deleting the file is the caller's.
    public func setCache(_ store: ChatCacheStore?) {
        cache = store
        // Turned on: what's here now is what's kept (the file went when it was turned off).
        cacheRead = true
        if store == nil {
            cacheSave?.cancel()
            cacheSave = nil
            cacheSummary = nil
        } else {
            saveCache()
        }
    }

    /// Deletes what's kept: only the list is kept again, and the chats opened from now on.
    public func clearCache() {
        recent = []
        cache?.clear()
        saveCache()
    }

    /// Saves a moment after the last change, not on every one (an answer streams in as many).
    private func scheduleCacheSave() {
        guard cache != nil, !closed, cacheSave == nil else { return }
        cacheSave = Task {
            try? await Task.sleep(for: cacheDelay)
            guard !Task.isCancelled else { return }
            cacheSave = nil
            saveCache()
        }
    }

    private func saveCache() {
        cacheSave?.cancel()
        cacheSave = nil
        guard let cache, !closed, cacheRead else { return }
        let snapshot = ChatCache.snapshot(of: state, recent: recent, upToDateAt: upToDateAt, owed: owed, key: cache.key)
        recent = snapshot.recent
        if let bytes = cache.save(snapshot) {
            cacheSummary = CacheSummary(chats: snapshot.keptChats, bytes: bytes)
        }
    }

    private func runEvents() async {
        var pause = backoff.first
        while !Task.isCancelled, !closed {
            do {
                for try await item in transport.events() {
                    switch item {
                    case .opened:
                        // Anything that changed while disconnected: fetch it now that events will follow.
                        startRound()
                        update { $0.markLoadedOutOfDate() }
                        await resync()
                        if !Task.isCancelled {
                            state.connection.connected = true
                            // Without a plan for it (the list failed), its newest page.
                            for id in state.outOfDate.keys {
                                owed[id] = owed[id] ?? .full
                                startRetries(id)
                            }
                        }
                        pause = backoff.first
                    case .data(let text):
                        // This device may have just been given triage's cards (or lost them): fetch the
                        // chats again. Marked here, before the next event is read; fetched beside it.
                        if receive(text)?.type == "config_changed" {
                            startRound()
                            update { $0.markLoadedOutOfDate() }
                            for id in state.outOfDate.keys { owed[id] = .full }
                            refetch = Task { await refetchLoaded(retrying: true) }
                        }
                    }
                }
                throw RemoteProblem(.unreachable, "The connection to \(display) closed.")
            } catch {
                if Task.isCancelled || closed { break }
                stopUpdating()
                state.connection.connected = false
                state.connection.problem = Problems.describe(error, url: display).message
                try? await Task.sleep(for: pause)
                pause = backoff.next(after: pause)
            }
        }
    }

    /// One event's data from the stream. Events this version can't read are skipped.
    @discardableResult
    func receive(_ text: String) -> APIEvent? {
        guard let event = try? APICoding.decoder.decode(APIEvent.self, from: Data(text.utf8)) else { return nil }
        apply(event)
        markUpToDate(at: now())
        return event
    }

    /// Not while a loaded chat is still out of date: what it missed is from before this, and the next
    /// catch-up has to look for it.
    private func markUpToDate(at date: Date) {
        guard !closed, state.outOfDate.isEmpty else { return }
        upToDateAt = date
    }

    func apply(_ event: APIEvent) {
        guard !closed else { return }
        defer { scheduleCacheSave() }
        record(event)
        // Its newest message here won't be the one before those it missed any more: `?after=` would skip them.
        if event.type == "message_appended", let id = event.conversationID, owed[id] == .newer { owed[id] = .full }
        for effect in state.apply(event) {
            switch effect {
            case .refreshList: run(quiet: true) { try await self.refreshList() }
            case .refreshInfo:
                run(quiet: true) { try await self.refreshInfo() }
                run(quiet: true) { try await self.refreshCommands() }
            }
        }
    }

    /// The details, the conversation list, every loaded conversation, and this device's draft editors.
    /// Everything at once, not one after another: over Cloudflare or a slow link, each request is a
    /// trip there and back, and "Connected" waits for all of them. The banner shows the first thing
    /// that failed.
    private func resync() async {
        var failed = false
        func report(_ error: Error) {
            guard !failed, !(error is CancellationError) else { return }
            failed = true
            update { $0.connection.problem = Problems.describe(error, url: display).message }
        }
        // What each loaded chat was like before the list, to see which changed over there.
        let before = state
        // What's fetched is at least as new as this; by the end, it may be seconds old.
        let began = now()
        // On its own, so a failure below doesn't leave old suggestions showing.
        async let commands: Void = refreshCommands()
        var planned = false
        /// How each chat is fetched, kept until it has been.
        func plan() -> [Conversation.ID: Refetch] {
            planned = true
            let plan = state.refetchPlan(before: before, upToDateAt: upToDateAt, owed: owed)
            owed = plan.filter { $0.value != .skip }
            return plan
        }
        do {
            async let info: Void = refreshInfo()
            async let list: Void = refreshList()
            async let editors = get([EditorState].self, "/v1/editors")
            try await info
            state.connection.problem = nil
            try await list
            // The chats already open here (the list says which are still there and which changed), all at
            // once too.
            if let failure = await refetchLoaded(plan: plan()) { report(failure) }
            let openEditors = try await editors
            update { $0.setEditors(openEditors) }
        } catch {
            // The list may have come even so, and moved the dates here.
            if !planned { _ = plan() }
            report(error)
        }
        do {
            try await commands
        } catch {
            report(error)
        }
        if !Task.isCancelled { markUpToDate(at: began) }
    }

    /// A new round: what's being fetched from before it may be old, and so may the events recorded for it.
    private func startRound() {
        round += 1
        for number in fetches.keys { fetches[number]?.events = [] }
        stopUpdating()
    }

    /// No refetch or retry goes on while disconnected, or past the start of a newer one.
    private func stopUpdating() {
        refetch?.cancel()
        refetch = nil
        retries.values.forEach { $0.cancel() }
        retries = [:]
    }

    /// Kept for each open fetch of the event's chat, to apply again over its answer. `busy` doesn't say
    /// which chat it's for.
    private func record(_ event: APIEvent) {
        switch event.type {
        case "message_appended", "message_updated", "chat_status":
            for (number, fetch) in fetches where fetch.id == event.conversationID { fetches[number]?.events.append(event) }
        case "busy":
            for number in fetches.keys { fetches[number]?.events.append(event) }
        default:
            break
        }
    }

    /// Fetches a chat that's out of date until it works, or the tries run out. Only ever the chat itself,
    /// never an action, and without the banner.
    private func startRetries(_ id: Conversation.ID, atOnce: Bool = false) {
        guard !closed, state.connection.connected, state.outOfDate[id] != nil else { return }
        retries[id]?.cancel()
        update { $0.outOfDate[id] = .updating }
        let pauses = (atOnce ? [.zero] : []) + retryPauses
        retries[id] = Task {
            for pause in pauses {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled, state.outOfDate[id] != nil else { return }
                try? await fetchConversation(id, newer: owed[id] == .newer)
                guard !Task.isCancelled, state.outOfDate[id] != nil else { return }
            }
            update { $0.outOfDate[id] = .failed }
        }
    }

    /// Every loaded conversation again, as `plan` says (without one, each one's newest page): an unchanged
    /// one is up to date as it is. One that can't be fetched is left as it was (and out of date; with
    /// `retrying`, tried again from here), and the rest still are. Returns the first failure.
    @discardableResult
    private func refetchLoaded(plan: [Conversation.ID: Refetch] = [:], retrying: Bool = false) async -> Error? {
        let open = state.conversations.map(\.id).filter { !state.unloaded.contains($0) }
        for id in open where plan[id] == .skip { update { $0.outOfDate[id] = nil } }
        return await withTaskGroup(of: Error?.self) { group in
            for id in open where plan[id] != .skip {
                let newer = plan[id] == .newer
                group.addTask {
                    do {
                        try await self.fetchConversation(id, newer: newer)
                        return nil
                    } catch {
                        if retrying, !Task.isCancelled { await self.startRetries(id) }
                        return error
                    }
                }
            }
            var first: Error?
            for await failure in group { first = first ?? failure }
            return first
        }
    }

    /// The slash commands. A Mac from before `/v1/commands` answers 404: no suggestions then.
    private func refreshCommands() async throws {
        let commands: [Command]
        do {
            commands = try await get([Command].self, "/v1/commands")
        } catch let problem as RemoteProblem where problem.kind == .notFound {
            commands = []
        }
        update { $0.commands = commands }
    }

    private func refreshInfo() async throws {
        let info = try await get(APIInfo.self, "/v1/info")
        update { $0.setInfo(info) }
    }

    private func refreshList() async throws {
        let items = try await get([ConversationListItem].self, "/v1/conversations")
        update { $0.setList(items) }
    }

    /// A conversation's newest page (`?limit=`), or with `newer` only the messages after the newest one here
    /// (`?after=`). An empty chat made here isn't saved over there until it's used, so a
    /// Mac that restarted no longer has it: it's dropped (a new chat would only give it back, and sending
    /// in it fails).
    ///
    /// An answer is shown, its chat's events since the fetch began are applied over it, and the chat counts
    /// as up to date, all at once. One from before a reconnect, config_changed or the background isn't
    /// shown (the chat is fetched again), nor one that started before another that's been shown.
    private func fetchConversation(_ id: Conversation.ID, newer: Bool = false) async throws {
        while !closed {
            try Task.checkCancellation()
            lastFetch += 1
            let number = lastFetch
            fetches[number] = OpenFetch(id: id, round: round)
            let after = newer && !state.unloaded.contains(id) ? state.conversation(id)?.messages.last?.id : nil
            let query = after.map { "after=\($0.uuidString)" } ?? "limit=\(Self.pageLimit)"
            let answer: Result<ConversationDetail, Error>
            do {
                answer = .success(try await get(ConversationDetail.self, "/v1/conversations/\(id.uuidString)?\(query)"))
            } catch {
                answer = .failure(error)
            }
            guard let fetch = fetches.removeValue(forKey: number) else { return }
            try Task.checkCancellation()
            if fetch.round != round {
                // A loaded chat is being fetched again already; one never loaded isn't.
                if state.unloaded.contains(id) { continue } else { return }
            }
            // Deleted meanwhile (here or there): its answer doesn't bring it back.
            guard state.conversation(id) != nil, number > shownFetch[id] ?? 0 else { return }
            switch answer {
            case .success(let detail):
                shownFetch[id] = number
                owed[id] = nil
                update { $0.setDetail(detail, after: after, reapplying: fetch.events) }
            case .failure(let problem as RemoteProblem) where problem.kind == .notFound && state.isEmptyChat(id):
                update { $0.removeConversation(id) }  // checked just now: nothing can have arrived in between
            case .failure(let error):
                throw error
            }
            return
        }
    }

    private func update(_ change: (inout RemoteState) -> Void) {
        guard !closed else { return }
        change(&state)
        scheduleCacheSave()
    }

    /// Runs a request in the background. A failure shows in the banner, or goes to `onFailure`; with
    /// `quiet` (a refresh nobody asked for), a failure is dropped (the next resync fetches it anyway),
    /// and a success leaves the banner: it may be a refusal that hasn't been read yet.
    @discardableResult
    private func run(quiet: Bool = false, onFailure: (@MainActor (String) -> Void)? = nil,
                     _ work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task { await perform(quiet: quiet, onFailure: onFailure, work) }
    }

    private func perform(quiet: Bool = false, onFailure: (@MainActor (String) -> Void)? = nil,
                         _ work: @MainActor () async throws -> Void) async {
        do {
            try await work()
            // A request worked: a banner left over from an earlier one is stale once the stream is up.
            if !quiet { update { if $0.connection.connected { $0.connection.problem = nil } } }
        } catch is CancellationError {
        } catch {
            guard !closed, !quiet else { return }
            let message = Problems.describe(error, url: display).message
            if let onFailure { onFailure(message) } else { update { $0.connection.problem = message } }
        }
    }

    /// Runs `work` after every action queued before it.
    private func enqueue(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = actionChain
        actionChain = Task {
            await previous?.value
            await perform(work)
        }
    }

    /// Clears the banner (the user dismissed it).
    public func dismissProblem() {
        update { $0.connection.problem = nil }
    }

    // MARK: Conversations

    /// A conversation was opened: fetches a saved one's messages the first time, and tries again at once
    /// when it's out of date (unless it's being fetched right now).
    public func loadMessages(_ id: Conversation.ID) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        scheduleCacheSave()
        if state.unloaded.contains(id) {
            run { try await self.fetchConversation(id) }
        } else if !fetches.values.contains(where: { $0.id == id && $0.round == round }) {
            startRetries(id, atOnce: true)
        }
    }

    /// "Show earlier messages": the page before the oldest message here (`?before=…&limit=`), put first. Not
    /// while one is on its way, or when the Mac said there are no more. If the chat was fetched again
    /// meanwhile (its oldest message changed), the page is dropped: it may not join up.
    public func loadEarlierMessages(_ id: Conversation.ID) {
        guard state.moreMessages.contains(id), !state.loadingEarlier.contains(id), !state.unloaded.contains(id),
              let oldest = state.conversation(id)?.messages.first?.id else { return }
        update { $0.loadingEarlier.insert(id) }
        run {
            defer { self.update { $0.loadingEarlier.remove(id) } }
            let detail = try await self.get(ConversationDetail.self,
                                            "/v1/conversations/\(id.uuidString)?before=\(oldest.uuidString)&limit=\(Self.pageLimit)")
            self.update { state in
                guard state.conversation(id)?.messages.first?.id == oldest else { return }
                state.setEarlier(detail, in: id)
            }
        }
    }

    /// A new chat (or the empty one there already is). nil when it couldn't be made (the banner says why).
    public func startConversation() async -> Conversation.ID? {
        if let empty = state.conversations.first(where: { $0.messages.isEmpty && !state.unloaded.contains($0.id) }) {
            return empty.id
        }
        do {
            let created = try await transport.send("POST", "/v1/conversations", body: nil)
            guard let id = (try? JSONValue.parse(created))?["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else {
                throw RemoteProblem(.badResponse, "\(display) didn't say which chat it made.")
            }
            update { $0.addConversation(id, now: now()) }
            return id
        } catch {
            update { $0.connection.problem = Problems.describe(error, url: display).message }
            return nil
        }
    }

    public func delete(_ id: Conversation.ID) {
        update { $0.removeConversation(id) }
        run { _ = try await self.transport.send("DELETE", "/v1/conversations/\(id.uuidString)", body: nil) }
    }

    public func rename(_ id: Conversation.ID, to title: String) {
        let trimmed = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !trimmed.isEmpty, state.conversation(id) != nil else { return }
        update { $0.rename(id, to: trimmed) }
        run { _ = try await self.post("PATCH", "/v1/conversations/\(id.uuidString)", ["title": .string(trimmed)]) }
    }

    /// What was typed in the composer: a slash command or a question.
    public func send(_ text: String, in id: Conversation.ID) {
        expectReply(in: id)
        run { _ = try await self.post("POST", "/v1/conversations/\(id.uuidString)/send", ["text": .string(text)]) }
    }

    /// Conversations where something was just asked for here (an email opened, a command sent, Add to
    /// note…), and when: the chat shows what arrives next even if it was scrolled up.
    @ObservationIgnored private var expecting: [Conversation.ID: Date] = [:]

    private func expectReply(in id: Conversation.ID) {
        expecting[id] = now()
    }

    /// Whether a new message in `id` answers something asked for here in the last 30 seconds. Answers
    /// once: the next message after it is shown only if the chat is following.
    public func takeExpectedReply(in id: Conversation.ID) -> Bool {
        guard let asked = expecting.removeValue(forKey: id) else { return false }
        return now().timeIntervalSince(asked) < 30
    }

    public func stopAnswering(in id: Conversation.ID) {
        run { _ = try await self.transport.send("POST", "/v1/conversations/\(id.uuidString)/stop", body: nil) }
    }

    /// A list row: opens the email in the chat.
    public func openEmail(_ ref: EmailRef, in id: Conversation.ID) {
        expectReply(in: id)
        run { _ = try await self.post("POST", "/v1/conversations/\(id.uuidString)/open", ["ref": try APICoding.body(ref)]) }
    }

    /// The thread's draft question, answered: Edit draft (`edit`) opens the newest draft, else Write another
    /// sends the reply. Checked again when its turn comes; if the card changed, nothing is sent.
    public func answerDraftQuestion(_ question: ThreadDraftQuestion, edit: Bool, on messageID: ChatMessage.ID,
                                    in id: Conversation.ID) {
        if edit { expectReply(in: id) }
        enqueue {
            guard question.holds(self.state, on: messageID, in: id) else {
                throw RemoteProblem(.changed, TriageConfirmation.changed)
            }
            if edit {
                _ = try await self.post("POST", "/v1/conversations/\(id.uuidString)/open", ["draft": try APICoding.body(question.draft)])
            } else {
                try await self.postAction(question.reply, on: messageID, in: id)
            }
        }
    }

    /// A quick action's card, asked for at once without a chat.
    public func quickLook(_ kind: QuickLook) async -> QuickLook.Answer {
        await kind.fetch(transport)
    }

    /// A draft from a quick action's list: opened in a new chat (its card has Edit). nil when no chat could
    /// be made (the banner says why).
    public func openDraftInNewChat(_ draft: DraftSummary) async -> Conversation.ID? {
        guard let id = await startConversation() else { return nil }
        openDraft(draft, in: id)
        return id
    }

    /// A drafts-list row: opens the draft in the chat.
    public func openDraft(_ draft: DraftSummary, in id: Conversation.ID) {
        expectReply(in: id)
        run { _ = try await self.post("POST", "/v1/conversations/\(id.uuidString)/open", ["draft": try APICoding.body(draft)]) }
    }

    // MARK: Cards

    public func cardAction(_ action: CardAction, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        switch action {
        case .crmRewrite:
            // The rewrite streams into the card's text: what was typed before mustn't cover it.
            update { $0.typed[messageID]?.crmText = nil }
        case .addToNotes, .addTask, .noteViewPostCRM, .downloadAttachment, .archiveEmail:
            expectReply(in: id)  // each adds a new card or confirmation below
        default:
            break
        }
        enqueue {
            if action.isTriage, !self.state.canAct(on: messageID, in: id) {
                throw RemoteProblem(.changed, TriageConfirmation.changed)
            }
            try await self.postAction(action, on: messageID, in: id)
        }
    }

    /// A triage card's button, after its confirmation. Checked again when its turn comes: if the card no
    /// longer shows what was confirmed, nothing is sent, and the banner says so.
    public func triageAction(_ confirmation: TriageConfirmation, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        expectReply(in: id)  // when it can't be done, a message below says why
        enqueue {
            guard confirmation.holds(self.state, on: messageID, in: id) else {
                throw RemoteProblem(.changed, TriageConfirmation.changed)
            }
            try await self.postAction(confirmation.action, on: messageID, in: id)
        }
    }

    /// Open in browser on a draft card: the link to open, or nil (no link, or the draft is gone). A
    /// Google Mail or new Outlook (M365) link goes stale whenever the draft is saved, so the Mac fetches the draft again
    /// first (`refresh_draft`): this waits until the card has been busy and isn't any more, or the
    /// card changed, at most `timeout`, or `noBusyAfter` when it never goes busy (a Mac before 3.4.0),
    /// and then gives the card's link as it is by then. Other links come back at once.
    public func draftLinkToOpen(on messageID: ChatMessage.ID, in id: Conversation.ID, timeout: Duration = .seconds(5),
                                noBusyAfter: Duration = .milliseconds(1500)) async -> URL? {
        func draft() -> DraftCard? {
            guard case .draft(let card) = state.conversation(id)?.messages.first(where: { $0.id == messageID })?.card
            else { return nil }
            return card
        }
        guard let before = draft(), before.gone != true else { return nil }
        guard before.linkGoesStale else { return before.link.flatMap(URL.init(string:)) }
        cardAction(.refreshDraft, on: messageID, in: id)
        let clock = ContinuousClock()
        let started = clock.now
        var wasBusy = false
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            let busy = state.busyMessages.contains(messageID)
            wasBusy = wasBusy || busy
            if (wasBusy && !busy) || draft() != before { break }
            let waited = clock.now - started
            if waited >= timeout || (!wasBusy && waited >= noBusyAfter) { break }
        }
        guard let after = draft(), after.gone != true else { return nil }
        return after.link.flatMap(URL.init(string:))
    }

    /// Done in a notes card's Edit sheet: the entry's heading and lines.
    public func editNoteEntry(heading: String, body: String, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        sendTyped(TypedEdit(heading: heading, body: body), .editNoteEntry(heading: heading, body: body), on: messageID, in: id)
    }

    /// Done in a suggested note's Edit sheet.
    public func updateSuggestion(_ text: String, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        sendTyped(TypedEdit(suggestion: text), .updateSuggestion(text), on: messageID, in: id)
    }

    /// Done in a CRM card's Edit sheet.
    public func setCRMText(_ text: String, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        sendTyped(TypedEdit(crmText: text), .crmSetText(text), on: messageID, in: id)
    }

    /// Shows typed text at once and sends it; it keeps showing a moment longer, until the Mac has caught up.
    private func sendTyped(_ edit: TypedEdit, _ action: CardAction, on messageID: ChatMessage.ID, in id: Conversation.ID) {
        update { $0.type(edit, on: messageID, in: id) }
        enqueue { try await self.postAction(action, on: messageID, in: id) }
        Task {
            await actionChain?.value
            try? await Task.sleep(for: typedHold)
            update { if $0.typed[messageID] == edit { $0.typed[messageID] = nil } }
        }
    }

    private func postAction(_ action: CardAction, on messageID: ChatMessage.ID, in id: Conversation.ID) async throws {
        _ = try await transport.send("POST", "/v1/conversations/\(id.uuidString)/messages/\(messageID.uuidString)/action",
                                     body: Data(action.json.serialized().utf8))
    }

    /// Every note in the configured folders, for "None of these…" on a notes card.
    public func vaultNotes() async throws -> [NoteFile] { try await get([NoteFile].self, "/v1/notes/vault") }

    /// Every note CRM updates can go in, for "None of these…" on a CRM card.
    public func crmNotes() async throws -> [NoteFile] { try await get([NoteFile].self, "/v1/crm/notes") }

    public func searchHistory(_ query: String) async throws -> [SearchHit] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        // Everything but letters and digits encoded, so `&`, `+` and `=` stay part of the words.
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return try await get([SearchHit].self, "/v1/history/search?q=\(encoded)")
    }

    /// The obsidian:// link for a note, when the Mac says which vault it's in.
    public func obsidianURL(_ path: String) -> URL? {
        state.info?.obsidianVault.flatMap { Notes.obsidianURL(path: path, vault: $0) }
    }

    /// The web link for a memo ("memos/abc123"), when the Mac says where Memos is.
    public func memosURL(_ path: String) -> URL? {
        state.info?.memosURL.flatMap { Notes.memosURL(path: path, memosURL: $0) }
    }

    /// `GET /health`, then `GET /v1/info`: what Settings' Test shows. Throws a `RemoteProblem` saying
    /// which one failed (the address, or the token).
    public static func check(_ transport: any DesktopTransport) async throws -> APIInfo {
        try await transport.health()
        do {
            return try APICoding.decoder.decode(APIInfo.self, from: try await transport.send("GET", "/v1/info", body: nil))
        } catch {
            throw Problems.describe(error, url: transport.display)
        }
    }

    // MARK: Draft editors

    /// What's typed into the editor stays here until Write, Reply all or Save.
    public func editForm(_ editorID: UUID, _ change: (inout DraftForm) -> Void) {
        update { $0.editor(editorID) { change(&$0.form) } }
    }

    public func editInstructions(_ editorID: UUID, _ text: String) {
        update { $0.editor(editorID) { $0.instructions = text } }
    }

    /// Writes (or rewrites) the body with the instructions. `form` and `instructions`, when given, are
    /// what the editor screen has typed (it may keep its own copy while typing); else the copy here.
    public func write(_ editorID: UUID, form: DraftForm? = nil, instructions: String? = nil) {
        guard let editor = typedInto(editorID, form, instructions), !editor.status.isBusy else { return }
        update { $0.editor(editorID) { $0.status = .writing(display) } }
        run(onFailure: { self.failed(editorID, $0) }) {
            _ = try await self.post("POST", "/v1/editors/\(editorID.uuidString)/write", try Self.edits(editor))
        }
    }

    /// Known contacts for recipient autocomplete (`GET /v1/contacts`).
    public func contacts() async throws -> [ContactEntry] {
        try await get([ContactEntry].self, "/v1/contacts")
    }

    /// Switches the From account in a `/compose` draft editor.
    public func selectAccount(_ editorID: UUID, account: ComposeAccount) {
        run(onFailure: { self.failed(editorID, $0) }) {
            let body: JSONValue = [
                "server": .string(account.server),
                "account": account.account.map(JSONValue.string) ?? .null,
                "email": account.email.map(JSONValue.string) ?? .null
            ]
            let answer = try await self.post("POST", "/v1/editors/\(editorID.uuidString)/account", body)
            let fresh = try APICoding.decoder.decode(EditorState.self, from: answer)
            self.update { $0.editors[editorID] = fresh }
        }
    }

    /// Reply all on or off; the Mac fills in Cc.
    public func setReplyAll(_ editorID: UUID, _ on: Bool) {
        update { $0.editor(editorID) { $0.form.replyAll = on } }
        run {
            let answer = try await self.post("POST", "/v1/editors/\(editorID.uuidString)/reply-all", ["on": .bool(on)])
            let fresh = try APICoding.decoder.decode(EditorState.self, from: answer)
            self.update {
                $0.editor(editorID) {
                    $0.form.cc = fresh.form.cc
                    $0.form.replyAll = fresh.form.replyAll
                }
            }
        }
    }

    /// Saves to the server's drafts; the Mac closes the editor (`editor_closed`) when it's done.
    public func save(_ editorID: UUID, form: DraftForm? = nil, instructions: String? = nil) {
        guard let editor = typedInto(editorID, form, instructions), editor.canSave, !editor.status.isBusy else { return }
        update { $0.editor(editorID) { $0.status = .saving } }
        run(onFailure: { self.failed(editorID, $0) }) {
            _ = try await self.post("POST", "/v1/editors/\(editorID.uuidString)/save", try Self.edits(editor))
        }
    }

    /// Closes the editor without saving.
    public func closeEditor(_ editorID: UUID) {
        guard state.editors[editorID] != nil else { return }
        update { $0.editors[editorID] = nil }
        run { _ = try await self.transport.send("DELETE", "/v1/editors/\(editorID.uuidString)", body: nil) }
    }

    private func typedInto(_ editorID: UUID, _ form: DraftForm?, _ instructions: String?) -> EditorState? {
        update {
            $0.editor(editorID) { editor in
                if let form { editor.form = form }
                if let instructions { editor.instructions = instructions }
            }
        }
        return state.editors[editorID]
    }

    private func failed(_ editorID: UUID, _ message: String) {
        update { $0.editor(editorID) { $0.status = .failed(message) } }
    }

    private static func edits(_ editor: EditorState) throws -> JSONValue {
        ["form": try APICoding.body(editor.form), "instructions": .string(editor.instructions)]
    }

    /// Asks the Mac to read its config file again.
    public func reloadConfig() {
        run { _ = try await self.transport.send("POST", "/v1/config/reload", body: nil) }
    }

    // MARK: HTTP

    private func post(_ method: String, _ path: String, _ body: JSONValue) async throws -> Data {
        try await transport.send(method, path, body: Data(body.serialized().utf8))
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String) async throws -> T {
        let data = try await transport.send("GET", path, body: nil)
        do {
            return try APICoding.decoder.decode(type, from: data)
        } catch {
            throw Problems.describe(error, url: display)
        }
    }
}
