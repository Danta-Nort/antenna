// SPDX-License-Identifier: AGPL-3.0-only
// Chat folders (CONTROL §51, D-230): All, People, Agents and the owner's own, as Telegram's. Like the Flutter app
// (lib/state/folders.dart) this keeps nothing of its own: the core keeps the folders in its encrypted store on this
// device and answers every folder command with the whole list (`folders`, `folder_set`, `folder_order`,
// `folder_delete`, `folders_main`, `folders_kind`), and the `folders_changed` event brings changes made elsewhere. A core
// from before folders answers `unknown_command`: then there is no folder bar and the list is as it was.
//
// What a chat is (person or agent) is for sorting only (D-206): the owner's word first (`folders_kind`), then Antenna
// Support, a contact whose proven `@name` is in the catalog or starts with the factory's assistant prefix, and a
// contact whose node says it is a service node; everything else, groups included, is a person.

import Foundation
import SwiftUI

enum FolderID {
    static let all = "all"
    static let people = "people"
    static let agents = "agents"
    static let builtins = [all, people, agents]
}

let maxFolders = 20
let maxFolderName = 24

struct ChatFolder: Decodable, Hashable, Identifiable, Sendable {
    var id: String
    var builtin: Bool = false
    var name: String?
    var icon: String?
    var hidden: Bool = false
    var chats: [String] = []

    init(id: String, builtin: Bool = false, name: String? = nil, icon: String? = nil, hidden: Bool = false, chats: [String] = []) {
        self.id = id; self.builtin = builtin; self.name = name; self.icon = icon; self.hidden = hidden; self.chats = chats
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        builtin = try c.decodeIfPresent(Bool.self, forKey: .builtin) ?? false
        name = try c.decodeIfPresent(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        chats = try c.decodeIfPresent([String].self, forKey: .chats) ?? []
    }

    private enum Keys: String, CodingKey { case id, builtin, name, icon, hidden, chats }
}

struct ChatFoldersInfo: Decodable, Hashable, Sendable {
    var folders: [ChatFolder]
    var main: String?
    /// The owner's word on chats: row → `person` or `agent`.
    var kinds: [String: String] = [:]

    static let empty = ChatFoldersInfo(folders: FolderID.builtins.map { ChatFolder(id: $0, builtin: true) })

    init(folders: [ChatFolder], main: String? = nil, kinds: [String: String] = [:]) {
        self.folders = folders; self.main = main; self.kinds = kinds
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        folders = try c.decodeIfPresent([ChatFolder].self, forKey: .folders) ?? []
        main = try c.decodeIfPresent(String.self, forKey: .main)
        struct Kind: Decodable { var chat: String; var kind: String }
        let list = try c.decodeIfPresent([Kind].self, forKey: .kinds) ?? []
        kinds = Dictionary(list.map { ($0.chat, $0.kind) }, uniquingKeysWith: { $1 })
    }

    private enum Keys: String, CodingKey { case folders, main, kinds }

    func byID(_ id: String) -> ChatFolder? { folders.first { $0.id == id } }
}

/// One chat as the folders see it: a contact (`link:<hex>`) or a group (`group:<hex>`).
struct FolderChat: Hashable, Identifiable, Sendable {
    var row: String
    var title: String
    var unread: Int = 0
    var contact: AgentContact?
    var id: String { row }
}

@MainActor @Observable
final class Folders {
    private(set) var info = ChatFoldersInfo.empty
    /// nil until the first answer; false: the core knows no folders (no bar).
    private(set) var supported: Bool?
    var catalog = AgentCatalog.empty
    /// Every chat the folders sort and count. The chat list may set it from its own model; `load()` fills it from the core.
    var chats: [FolderChat] = []
    /// The folder being deleted for 6 s: gone from the row, back with Undo.
    private(set) var undoing: String?
    var orderDraft: [String]?
    var failure: String?
    private var unreadByRow: [String: Int] = [:]

    private let core: any CoreCalling
    private var listener: Task<Void, Never>?
    private var undoTask: Task<Void, Never>?

    init(core: any CoreCalling) {
        self.core = core
    }

    // MARK: Loading

    /// Folders, the catalog (who is an agent) and the chats, once; then the event stream keeps the folders current.
    func load() async {
        await refreshFolders()
        if let c = try? await core.agentCatalog() { catalog = c }
        await reloadChats()
        listen()
    }

    func refreshFolders() async {
        do {
            info = try await core.call("folders", [:], as: ChatFoldersInfo.self)
            supported = true
        } catch let e as CoreError where ["unknown_cmd", "unknown_command", "not_implemented", "bad_request"].contains(e.code) {
            supported = false
        } catch {
            if supported == nil { supported = false }
        }
    }

    /// Contacts and groups from the core (best effort for groups: an older core has none).
    func reloadChats() async {
        var rows: [FolderChat] = []
        for c in (try? await core.agentContacts()) ?? [] where !c.blocked {
            rows.append(FolderChat(row: c.row, title: c.displayName, unread: c.unread, contact: c))
        }
        if let ok = try? await core.call("group_list", [:]), case .array(let groups)? = ok["groups"] {
            for g in groups {
                guard let id = g["group_id"]?.string, g["status"]?.string != "declined" else { continue }
                var unread = 0
                if case .int(let n)? = g["unread"] { unread = Int(n) }
                rows.append(FolderChat(row: "group:\(id)", title: g["name"]?.string ?? "", unread: unread))
            }
        }
        chats = rows
    }

    private func listen() {
        guard listener == nil else { return }
        let stream = core.events()
        listener = Task { [weak self] in
            for await line in stream where line.kind == "folders_changed" {
                if let i = try? line.decode(ChatFoldersInfo.self) { self?.apply(i) }
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func apply(_ i: ChatFoldersInfo) {
        info = i
        supported = true
    }

    // MARK: What the bar shows

    var rowFolders: [ChatFolder] { info.folders.filter { !$0.hidden && $0.id != undoing } }
    var ownFolders: [ChatFolder] { info.folders.filter { !$0.builtin && $0.id != undoing } }

    /// The folder to show for `selected`: All when it is gone, hidden or the core has no folders.
    func shown(_ selected: String) -> String {
        guard supported == true else { return FolderID.all }
        return rowFolders.contains { $0.id == selected } ? selected : FolderID.all
    }

    /// The folder whose chats come first in All ("Show first").
    var mainFolder: String? {
        guard supported == true, let id = info.main, id != FolderID.all, id != undoing, info.byID(id) != nil else { return nil }
        return id
    }

    func rowIsAgent(_ row: String) -> Bool {
        if let word = info.kinds[row] { return word == "agent" }
        guard row.hasPrefix("link:"), let c = chats.first(where: { $0.row == row })?.contact else { return false }
        return looksLikeAgent(c)
    }

    func looksLikeAgent(_ c: AgentContact) -> Bool {
        c.isSupport || catalog.agent(c.username) != nil || catalog.isFactoryAssistant(c.username) || c.peerService
    }

    func contains(_ row: String, in folder: String) -> Bool {
        switch folder {
        case FolderID.all: true
        case FolderID.people: !rowIsAgent(row)
        case FolderID.agents: rowIsAgent(row)
        default: info.byID(folder)?.chats.contains(row) ?? false
        }
    }

    /// The chat list's own unread counts by row (they win over what `load()` read), kept current by the shell.
    func setUnread(_ counts: [String: Int]) { unreadByRow = counts }

    func unread(in folder: String) -> Int {
        chats.filter { contains($0.row, in: folder) }.reduce(0) { $0 + (unreadByRow[$1.row] ?? $1.unread) }
    }

    /// `items` as the folder `selected` shows them; in All the chats of the main folder come first.
    func filter<T>(_ items: [T], in selected: String, row: (T) -> String) -> [T] {
        let id = shown(selected)
        let inFolder = items.filter { contains(row($0), in: id) }
        guard id == FolderID.all, let main = mainFolder else { return inFolder }
        return inFolder.filter { contains(row($0), in: main) } + inFolder.filter { !contains(row($0), in: main) }
    }

    // MARK: Changes (each answers with the whole list)

    @discardableResult
    private func run(_ cmd: String, _ args: [String: CoreValue]) async -> Bool {
        do {
            info = try await core.call(cmd, args, as: ChatFoldersInfo.self)
            supported = true
            failure = nil
            return true
        } catch let e as CoreError {
            failure = e.message
        } catch {
            failure = error.localizedDescription
        }
        return false
    }

    /// A new folder of the owner's own; returns its ID so the bar can select it.
    func create(name: String, icon: String?, chats: [String]) async -> String? {
        let before = Set(info.folders.map(\.id))
        var args: [String: CoreValue] = ["name": .string(name), "chats": .array(chats.map { .string($0) })]
        if let icon { args["icon"] = .string(icon) }
        guard await run("folder_set", args) else { return nil }
        return info.folders.first { !before.contains($0.id) }?.id
    }

    func edit(_ id: String, name: String?, icon: String?, chats: [String]?) async -> Bool {
        var args: [String: CoreValue] = ["id": .string(id)]
        if let name { args["name"] = .string(name) }
        if let icon { args["icon"] = .string(icon) }
        if let chats { args["chats"] = .array(chats.map { .string($0) }) }
        return await run("folder_set", args)
    }

    func hide(_ id: String, hidden: Bool = true) async {
        await run("folder_set", ["id": .string(id), "hidden": .bool(hidden)])
    }

    func order(_ ids: [String]) async -> Bool {
        await run("folder_order", ["ids": .array(ids.map { .string($0) })])
    }

    func setMain(_ id: String?) async {
        await run("folders_main", ["id": id.map { .string($0) } ?? .null])
    }

    /// The owner's word that a chat is a person or an agent; nil forgets it.
    func setKind(_ row: String, _ kind: String?) async {
        await run("folders_kind", ["chat": .string(row), "kind": kind.map { .string($0) } ?? .null])
    }

    func setChat(_ row: String, in folder: String, _ inIt: Bool) async {
        guard let f = info.byID(folder), !f.builtin else { return }
        var chats = f.chats.filter { $0 != row }
        if inIt { chats.append(row) }
        _ = await edit(folder, name: nil, icon: nil, chats: chats)
    }

    /// Delete with a 6 s Undo: the folder leaves the row at once and goes for good when the time is up.
    func startDelete(_ id: String, undoFor: Duration = .seconds(6)) {
        undoTask?.cancel()
        if let old = undoing { Task { await commitDelete(old) } }
        undoing = id
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: undoFor)
            if !Task.isCancelled { await self?.commitDelete(id) }
        }
    }

    func undoDelete() {
        undoTask?.cancel()
        undoing = nil
    }

    func commitDelete(_ id: String) async {
        guard undoing == id else { return }
        await run("folder_delete", ["id": .string(id)])
        undoing = nil
    }
}

// MARK: - Look

/// SF Symbols for the icon names of the app's set (folder_row.dart `folderIcons`).
struct FolderSymbol: Hashable {
    var name: String
    var symbol: String
    init(_ name: String, _ symbol: String) { self.name = name; self.symbol = symbol }
}

let folderSymbols: [FolderSymbol] = [
    FolderSymbol("folder", "folder"), FolderSymbol("star", "star"), FolderSymbol("heart", "heart"), FolderSymbol("home", "house"),
    FolderSymbol("family", "figure.2.and.child.holdinghands"), FolderSymbol("work", "briefcase"), FolderSymbol("school", "graduationcap"),
    FolderSymbol("travel", "airplane"), FolderSymbol("shopping", "bag"), FolderSymbol("money", "banknote"), FolderSymbol("health", "cross.case"),
    FolderSymbol("sport", "soccerball"), FolderSymbol("games", "gamecontroller"), FolderSymbol("music", "music.note"),
    FolderSymbol("code", "chevron.left.forwardslash.chevron.right"), FolderSymbol("bot", "sparkles"),
]

func folderSymbol(_ f: ChatFolder) -> String {
    switch f.id {
    case FolderID.all: "bubble.left.and.bubble.right"
    case FolderID.people: "person"
    case FolderID.agents: "sparkles"
    default: folderSymbols.first { $0.name == f.icon }?.symbol ?? "folder"
    }
}

func folderTitle(_ f: ChatFolder) -> String {
    switch f.id {
    case FolderID.all: tr("folderAll")
    case FolderID.people: tr("folderPeople")
    case FolderID.agents: tr("folderAgents")
    default: f.name ?? ""
    }
}
