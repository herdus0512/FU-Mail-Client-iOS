import CryptoKit
import Foundation

/// What's kept on this device between launches, so the chats open at once and while the Mac can't be
/// reached: the whole chat list, and only the newest page of the chats opened most recently. As the Mac's
/// remote-mode offline cache (`RemoteCacheSnapshot`), but limited, since this is a phone: the rest come
/// from the Mac when opened.
public struct ChatCacheSnapshot: Codable, Equatable, Sendable {
    /// Another version's file is not read.
    public static let currentVersion = 1

    public var version = currentVersion
    /// Which Mac, and which token, it's from (a hash of both): the copy of another isn't shown.
    public var key: String
    /// The list; only the chats in `recent`'s first ones have messages, the rest are in `unloaded`.
    public var conversations: [Conversation]
    public var unloaded: Set<Conversation.ID>
    public var moreMessages: Set<Conversation.ID>
    public var changedAt: [Conversation.ID: Date]
    public var info: APIInfo?
    /// When this copy was last known to match the Mac's (`upToDateAt`).
    public var savedAt: Date?
    /// Chats whose copy here still has to be fetched again, which their dates don't show.
    public var owed: [Conversation.ID: Refetch]
    /// The chats opened here, most recent first.
    public var recent: [Conversation.ID]

    /// How many chats have messages kept.
    public var keptChats: Int { conversations.count - unloaded.count }
}

public enum ChatCache {
    /// Chats whose messages are kept.
    public static let keptChats = 10
    /// Messages kept of each: the newest page, as a chat opens at.
    public static let keptMessages = 30  // RemoteClient.pageLimit: a chat opens at its newest page

    /// The hash naming a Mac's address and token. The token itself is never written.
    public static func key(address: String, token: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        let digest = SHA256.hash(data: Data((normalized + "\n" + token).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The copy to keep of `state`. Every chat on the list stays (its title and dates). The `keep` chats opened
    /// most recently that have messages here keep the newest `messages` of them; the others are kept as not
    /// loaded, and come from the Mac when opened. A chat made here that's still empty isn't kept: the Mac
    /// doesn't have it until it's used. One that was busy or out of date is fetched in full when it reconnects.
    public static func snapshot(of state: RemoteState, recent: [Conversation.ID], upToDateAt: Date?,
                                owed: [Conversation.ID: Refetch], key: String,
                                keep: Int = keptChats, messages: Int = keptMessages) -> ChatCacheSnapshot {
        func hasMessages(_ id: Conversation.ID) -> Bool {
            !state.unloaded.contains(id) && state.conversation(id)?.messages.isEmpty == false
        }
        let opened = recent.filter { state.conversation($0) != nil }
        let kept = Set(opened.filter(hasMessages).prefix(keep))
        var conversations: [Conversation] = []
        var unloaded = Set<Conversation.ID>()
        var more = Set<Conversation.ID>()
        var stillOwed: [Conversation.ID: Refetch] = [:]
        for var conversation in state.conversations {
            let id = conversation.id
            if !state.unloaded.contains(id), conversation.messages.isEmpty { continue }
            if kept.contains(id) {
                if conversation.messages.count > messages {
                    conversation.messages = Array(conversation.messages.suffix(messages))
                    more.insert(id)
                }
                if state.moreMessages.contains(id) { more.insert(id) }
                if state.isActive(id) || state.outOfDate[id] != nil {
                    stillOwed[id] = .full
                } else if let owes = owed[id] {
                    stillOwed[id] = owes
                }
            } else {
                conversation.messages = []
                unloaded.insert(id)
            }
            conversations.append(conversation)
        }
        let listed = Set(conversations.map(\.id))
        return ChatCacheSnapshot(key: key, conversations: conversations, unloaded: unloaded, moreMessages: more,
                                 changedAt: state.changedAt.filter { listed.contains($0.key) }, info: state.info,
                                 savedAt: upToDateAt, owed: stillOwed, recent: opened)
    }
}

extension RemoteState {
    /// A copy kept on this device, shown until the Mac's comes (`ChatCache`).
    public mutating func restore(_ snapshot: ChatCacheSnapshot) {
        conversations = snapshot.conversations
        let ids = Set(snapshot.conversations.map(\.id))
        unloaded = snapshot.unloaded.intersection(ids)
        moreMessages = snapshot.moreMessages.intersection(ids)
        changedAt = snapshot.changedAt.filter { ids.contains($0.key) }
        if let info = snapshot.info { setInfo(info) }
    }
}

/// The file the copy is kept in: in Application Support, readable only while the device is unlocked, and not
/// in backups. One at a time: a copy from another Mac or token is deleted when it's read.
public final class ChatCacheStore: Sendable {
    public let url: URL
    public let key: String

    public init(url: URL = ChatCacheStore.defaultURL, key: String) {
        self.url = url
        self.key = key
    }

    public static var defaultURL: URL { URL.applicationSupportDirectory.appending(path: "chat-cache.json") }

    public enum Read: Equatable, Sendable {
        /// None kept for this Mac and token.
        case nothing
        /// There's a file, but it can't be read now: the device is locked (iOS may start the app then).
        case locked
        case kept(ChatCacheSnapshot)
    }

    /// The copy kept for this Mac and token. Another's (or another version's, or one that can't be read as
    /// one) is deleted.
    public func read() -> Read {
        guard FileManager.default.fileExists(atPath: url.path) else { return .nothing }
        guard let data = try? Data(contentsOf: url) else { return .locked }
        guard let snapshot = try? APICoding.decoder.decode(ChatCacheSnapshot.self, from: data),
              snapshot.version == ChatCacheSnapshot.currentVersion, snapshot.key == key else {
            clear()
            return .nothing
        }
        return .kept(snapshot)
    }

    /// `read()`'s copy, if there is one.
    public func load() -> ChatCacheSnapshot? {
        if case .kept(let snapshot) = read() { snapshot } else { nil }
    }

    /// Writes it in place at once (never half written). The size written, or nil when it couldn't be.
    @discardableResult
    public func save(_ snapshot: ChatCacheSnapshot) -> Int? {
        guard let data = try? APICoding.encoder.encode(snapshot) else { return nil }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: url, options: [.atomic])
            #endif
            var file = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
            return data.count
        } catch {
            return nil
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: url)
    }

    /// The file's size, or nil when there's none.
    public var size: Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }
}
