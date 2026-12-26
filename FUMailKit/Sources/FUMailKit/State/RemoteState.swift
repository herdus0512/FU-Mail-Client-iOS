import Foundation

/// Whether the event stream is open, and what's wrong if anything is.
public struct Connection: Equatable, Sendable {
    public var connected = false
    /// Plain words: can't reach, token rejected, locked out…
    public var problem: String?

    public init(connected: Bool = false, problem: String? = nil) {
        self.connected = connected
        self.problem = problem
    }

    public enum Indicator: Sendable { case connected, connecting, failed }

    public var indicator: Indicator {
        if connected { return .connected }  // even when one request failed: the stream is fine
        return problem != nil ? .failed : .connecting
    }
}

/// Text typed into a card's sheet here, sent with Done but not yet echoed back by the Mac. Shown over
/// the Mac's copy until then, so an older `message_updated` can't undo it.
public struct TypedEdit: Equatable, Sendable {
    public var heading: String?
    public var body: String?
    public var suggestion: String?
    public var crmText: String?

    public init(heading: String? = nil, body: String? = nil, suggestion: String? = nil, crmText: String? = nil) {
        self.heading = heading
        self.body = body
        self.suggestion = suggestion
        self.crmText = crmText
    }

    public func apply(to message: inout ChatMessage) {
        switch message.card {
        case .notes(var card):
            if let heading { card.entry.heading = heading }
            if let body { card.entry.lines = body.components(separatedBy: "\n") }
            message.card = .notes(card)
        case .suggestedNote(var card):
            if let suggestion { card.note = suggestion }
            message.card = .suggestedNote(card)
        case .crm(var card):
            // While a rewrite streams in, its text wins.
            if let crmText, !card.rewriting { card.text = crmText }
            message.card = .crm(card)
        default:
            break
        }
    }

    func applied(to message: ChatMessage) -> ChatMessage {
        var copy = message
        apply(to: &copy)
        return copy
    }
}

/// A loaded chat whose copy here may be old, until it's fetched again.
public enum OutOfDate: Equatable, Sendable {
    /// Being fetched, or about to be.
    case updating
    /// The tries ran out.
    case failed

    /// What a triage card says about its buttons being off.
    public var notice: String {
        switch self {
        case .updating: "Updating this chat. The buttons are off until it's done."
        case .failed: "Couldn't update this chat, so the buttons are off. Reopen it to try again."
        }
    }
}

/// How a loaded chat is fetched again after reconnecting (`RemoteState.refetchPlan`).
public enum Refetch: String, Equatable, Sendable, Codable {
    /// Unchanged over there (well before this device was last up to date) and nothing was happening in it:
    /// the copy here stands.
    case skip
    /// A message was added, or may have been without its date showing it: only the messages after the newest one here (`?after=`).
    case newer
    /// Active, empty, or changed in place: its newest page again (`?limit=`).
    case full
}

/// Something the client has to fetch after applying an event.
public enum Effect: Equatable, Sendable { case refreshList, refreshInfo }

/// This device's copy of the Mac's state, kept up to date from the event stream. Everything here is a
/// pure function of the old state and what the Mac sent, so it's tested without a network. Mirrors the
/// Mac's `RemoteBackend` and the Android app's `RemoteState`.
public struct RemoteState: Equatable, Sendable {
    public var conversations: [Conversation] = []
    /// Conversations whose messages haven't been fetched yet.
    public var unloaded: Set<Conversation.ID> = []
    public var chatStatus: [Conversation.ID: String] = [:]
    public var busyMessages: Set<ChatMessage.ID> = []
    public var info: APIInfo?
    public var storeError: String?
    public var configError: String?
    /// Draft editors open on this device, with what's been typed here.
    public var editors: [UUID: EditorState] = [:]
    public var typed: [ChatMessage.ID: TypedEdit] = [:]
    public var connection = Connection()
    /// Loaded chats that may be old: marked as a refetch begins (a reconnect, config_changed), and cleared
    /// only by their own successful fetch.
    public var outOfDate: [Conversation.ID: OutOfDate] = [:]
    /// The Mac's slash commands, for suggestions while typing.
    public var commands: [Command] = []
    /// Chats with older messages over there than the ones here ("Show earlier messages").
    public var moreMessages: Set<Conversation.ID> = []
    /// Chats whose earlier page is being fetched.
    public var loadingEarlier: Set<Conversation.ID> = []
    /// Each chat's `changedAt` from the last list, from a Mac that sends it.
    public var changedAt: [Conversation.ID: Date] = [:]

    public init() {}

    public func conversation(_ id: Conversation.ID) -> Conversation? {
        conversations.first { $0.id == id }
    }

    /// Known to have no messages (rather than not fetched yet).
    public func isEmptyChat(_ id: Conversation.ID) -> Bool {
        !unloaded.contains(id) && conversation(id)?.messages.isEmpty == true
    }

    public func isAnswering(_ id: Conversation.ID) -> Bool { chatStatus[id] != nil }

    /// Whether a message's card is the Mac's current one and can take an action: connected, its chat not
    /// out of date, and not busy.
    public func canAct(on messageID: ChatMessage.ID, in id: Conversation.ID) -> Bool {
        connection.connected && outOfDate[id] == nil && !busyMessages.contains(messageID)
    }

    /// Something is happening in it: an answer being written, or a card busy.
    public func isActive(_ id: Conversation.ID) -> Bool {
        chatStatus[id] != nil || conversation(id)?.messages.contains { busyMessages.contains($0.id) } == true
    }

    /// How long before `upToDateAt` a chat's last change may be and still hide another in its second: that second,
    /// and some for this device's clock being ahead of the Mac's, or an event slow to arrive.
    static let dateLeeway: TimeInterval = 10

    /// After reconnecting: how each loaded chat in this state (the list just applied) is fetched again,
    /// compared with `before` (the state before the list). `upToDateAt`: when this device was last up to date.
    /// - Skipped: nothing was happening in it, it has messages here, and its `changedAt` (falling back to
    ///   `updatedAt`) is unchanged, and from more than `dateLeeway` before `upToDateAt`.
    /// - Its newest page in full (`?limit=`): one that was active (`busyMessages` only covers the messages
    ///   returned, so `?after=` would leave older ones busy), one that's empty here (an empty chat made here
    ///   isn't listed until used, and a 404 must still drop it), and one changed in place (`changedAt` moved
    ///   while `updatedAt` didn't, or past it: a card action, a placeholder replaced, a summary filled in),
    ///   which `?after=` wouldn't bring.
    /// - Otherwise only its newer messages (`?after=`). Also when its date is unchanged but later than
    ///   `dateLeeway` before `upToDateAt`: the API's dates are whole seconds, so a message added later in the
    ///   same second doesn't show in them.
    ///
    /// `owed`: fetches planned earlier that haven't worked yet. The list they came from already moved the dates
    /// here, so comparing dates no longer shows them: each chat gets at least what it's owed.
    public func refetchPlan(before: RemoteState, upToDateAt: Date?,
                            owed: [Conversation.ID: Refetch] = [:]) -> [Conversation.ID: Refetch] {
        var plan: [Conversation.ID: Refetch] = [:]
        for conversation in conversations where !unloaded.contains(conversation.id) {
            let id = conversation.id
            guard let old = before.conversation(id), !conversation.messages.isEmpty else {
                plan[id] = .full
                continue
            }
            let wasChanged = before.changedAt[id] ?? old.updatedAt
            let nowChanged = changedAt[id] ?? conversation.updatedAt
            let added = old.updatedAt != conversation.updatedAt
            let changed = wasChanged != nowChanged
            let inPlace = changed && (!added || nowChanged > conversation.updatedAt)
            let active = before.isActive(id)
            let owes = owed[id] ?? .skip
            let mayHideOne = upToDateAt.map { nowChanged >= $0 - Self.dateLeeway } ?? false
            plan[id] = if active || inPlace || owes == .full { .full } else if changed || mayHideOne || owes == .newer { .newer } else { .skip }
        }
        return plan
    }

    /// Every loaded chat may be old: a refetch begins.
    public mutating func markLoadedOutOfDate() {
        for conversation in conversations where !unloaded.contains(conversation.id) { outOfDate[conversation.id] = .updating }
    }

    /// One event from the Mac, applied to the copy here; returns what to fetch because of it.
    @discardableResult
    public mutating func apply(_ event: APIEvent) -> [Effect] {
        switch event.type {
        case "conversations_changed":
            return [.refreshList]
        case "message_appended":
            return appending(event)
        case "message_updated":
            updating(event)
        case "chat_status":
            guard let id = event.conversationID else { break }
            chatStatus[id] = event.status
        case "busy":
            guard let id = event.messageID else { break }
            if event.busy == true { busyMessages.insert(id) } else { busyMessages.remove(id) }
        case "store_error":
            storeError = event.error
        case "config_changed":
            return [.refreshInfo]
        case "editor_opened":
            if let editor = event.editor { editors[editor.id] = editor }
        case "editor_updated":
            // Only this device's editors: another device's is never in `editors`.
            if let fresh = event.editor, let mine = editors[fresh.id] { editors[fresh.id] = mine.updated(from: fresh) }
        case "editor_closed":
            if let id = event.editorID { editors[id] = nil }
        default:
            break
        }
        return []
    }

    private mutating func appending(_ event: APIEvent) -> [Effect] {
        guard let id = event.conversationID, let message = event.message else { return [] }
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return [.refreshList] }
        // Not loaded yet: it's fetched in full when opened.
        guard !unloaded.contains(id), !conversations[index].messages.contains(where: { $0.id == message.id }) else { return [] }
        conversations[index].append(message)
        return []
    }

    private mutating func updating(_ event: APIEvent) {
        guard let id = event.conversationID, let incoming = event.message,
              let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let message = typed[incoming.id]?.applied(to: incoming) ?? incoming
        conversations[index].update(message.id) { $0 = message }
    }

    /// `GET /v1/conversations`: the list, keeping messages already loaded.
    public mutating func setList(_ items: [ConversationListItem]) {
        let known = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<Conversation.ID>()
        var list: [Conversation] = []
        for item in items where seen.insert(item.id).inserted {
            var conversation = known[item.id] ?? Conversation(id: item.id, title: item.title, createdAt: item.createdAt,
                                                              updatedAt: item.updatedAt)
            if known[item.id] == nil { unloaded.insert(item.id) }
            conversation.title = item.title
            conversation.updatedAt = item.updatedAt
            list.append(conversation)
        }
        // A conversation made here that's still empty isn't saved over there yet: keep it.
        for conversation in conversations
        where conversation.messages.isEmpty && !unloaded.contains(conversation.id) && !seen.contains(conversation.id) {
            list.append(conversation)
        }
        let ids = Set(list.map(\.id))
        conversations = list
        unloaded = unloaded.filter { ids.contains($0) }
        outOfDate = outOfDate.filter { ids.contains($0.key) }
        moreMessages = moreMessages.filter { ids.contains($0) }
        changedAt = Dictionary(items.compactMap { item in item.changedAt.map { (item.id, $0) } },
                               uniquingKeysWith: { first, _ in first })
    }

    /// `GET /v1/conversations/{id}`: its messages and what's happening in it.
    public mutating func setDetail(_ detail: ConversationDetail) {
        var conversation = detail.conversation
        conversation.messages = conversation.messages.map { typed[$0.id]?.applied(to: $0) ?? $0 }
        if let index = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[index] = conversation
        } else {
            conversations.append(conversation)
        }
        unloaded.remove(conversation.id)
        for message in conversation.messages {
            if detail.busyMessages.contains(message.id) { busyMessages.insert(message.id) } else { busyMessages.remove(message.id) }
        }
        chatStatus[conversation.id] = detail.chatStatus
        if detail.hasMore == true { moreMessages.insert(conversation.id) } else { moreMessages.remove(conversation.id) }
    }

    /// `GET /v1/conversations/{id}?after=<after>`: the messages added since, appended, with its title and
    /// `updatedAt`. A Mac before paging ignores `?after=` and sends the whole chat, which always has `after`
    /// itself (an answer to `?after=` never does): then it replaces the copy, as `setDetail`. Not "its first
    /// message is already here": with only the newest page here, a whole chat starts with one this copy never
    /// had. Nor "any of them is already here": one may have come as an event during the fetch. Busy marks are
    /// set only for the messages it sent; whether there are earlier ones is unchanged.
    public mutating func setNewer(_ detail: ConversationDetail, after: ChatMessage.ID) {
        let id = detail.conversation.id
        let returned = detail.conversation.messages
        guard let index = conversations.firstIndex(where: { $0.id == id }), !returned.contains(where: { $0.id == after }) else {
            setDetail(detail)
            return
        }
        let known = Set(conversations[index].messages.map(\.id))
        let added = returned.filter { !known.contains($0.id) }.map { typed[$0.id]?.applied(to: $0) ?? $0 }
        // Right after `after` and what's here of the answer: one that came as an event since is newer.
        let last = conversations[index].messages.lastIndex { message in
            message.id == after || returned.contains { $0.id == message.id }
        }
        conversations[index].messages.insert(contentsOf: added, at: last.map { $0 + 1 } ?? conversations[index].messages.count)
        conversations[index].title = detail.conversation.title
        conversations[index].updatedAt = detail.conversation.updatedAt
        for message in added {
            if detail.busyMessages.contains(message.id) { busyMessages.insert(message.id) } else { busyMessages.remove(message.id) }
        }
        chatStatus[id] = detail.chatStatus
    }

    /// `GET /v1/conversations/{id}?before=<oldest here>&limit=`: older messages, put first (only those not
    /// here already). "Show earlier messages" stays while the Mac says there are more and this page brought
    /// something new.
    public mutating func setEarlier(_ detail: ConversationDetail, in id: Conversation.ID) {
        loadingEarlier.remove(id)
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let known = Set(conversations[index].messages.map(\.id))
        let older = detail.conversation.messages.filter { !known.contains($0.id) }.map { typed[$0.id]?.applied(to: $0) ?? $0 }
        conversations[index].messages.insert(contentsOf: older, at: 0)
        for message in older where detail.busyMessages.contains(message.id) { busyMessages.insert(message.id) }
        if detail.hasMore == true, !older.isEmpty { moreMessages.insert(id) } else { moreMessages.remove(id) }
    }

    /// A fetch's answer, then its chat's events that came while it was open, in order (the answer may be
    /// older than them), and only then the chat counts as up to date. With `after`, the answer is to
    /// `?after=` (`setNewer`).
    public mutating func setDetail(_ detail: ConversationDetail, after: ChatMessage.ID? = nil, reapplying events: [APIEvent]) {
        let id = detail.conversation.id
        if let after { setNewer(detail, after: after) } else { setDetail(detail) }
        for event in events {
            if event.type == "busy" {
                // Recorded whichever chat it's for: only this chat's is older than what's shown.
                guard let messageID = event.messageID,
                      conversation(id)?.messages.contains(where: { $0.id == messageID }) == true else { continue }
            }
            apply(event)
        }
        outOfDate[id] = nil
    }

    /// `GET /v1/editors` after reconnecting: an editor opened while this device wasn't listening is
    /// added, and one saved or closed meanwhile is dropped. One already open here keeps what was typed.
    public mutating func setEditors(_ open: [EditorState]) {
        let ids = Set(open.map(\.id))
        editors = editors.filter { ids.contains($0.key) }
        for editor in open where editors[editor.id] == nil { editors[editor.id] = editor }
    }

    public mutating func setInfo(_ info: APIInfo) {
        self.info = info
        configError = info.configError
        storeError = info.storeError
    }

    /// A conversation just made with `POST /v1/conversations`.
    public mutating func addConversation(_ id: Conversation.ID, now: Date) {
        if !conversations.contains(where: { $0.id == id }) {
            conversations.append(Conversation(id: id, createdAt: now))
        }
        unloaded.remove(id)
    }

    public mutating func removeConversation(_ id: Conversation.ID) {
        conversations.removeAll { $0.id == id }
        unloaded.remove(id)
        chatStatus[id] = nil
        outOfDate[id] = nil
        moreMessages.remove(id)
        loadingEarlier.remove(id)
        changedAt[id] = nil
    }

    public mutating func rename(_ id: Conversation.ID, to title: String) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].title = title
    }

    /// Shows typed text on its card at once (Done in a sheet), until the Mac has caught up.
    public mutating func type(_ edit: TypedEdit, on messageID: ChatMessage.ID, in conversationID: Conversation.ID) {
        typed[messageID] = edit
        if let index = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[index].update(messageID) { edit.apply(to: &$0) }
        }
    }

    public mutating func editor(_ id: UUID, _ change: (inout EditorState) -> Void) {
        guard var editor = editors[id] else { return }
        change(&editor)
        editors[id] = editor
    }
}

extension EditorState {
    /// An editor update from the Mac. The body comes back while it's being written (and the update
    /// that ends the writing carries the finished body); otherwise what's typed here stands.
    func updated(from fresh: EditorState) -> EditorState {
        var copy = self
        let wasWriting = if case .writing = status { true } else { false }
        let writing = if case .writing = fresh.status { true } else { false }
        if writing || wasWriting { copy.form.body = fresh.form.body }
        copy.status = fresh.status
        return copy
    }
}
