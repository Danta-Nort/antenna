// SPDX-License-Identifier: AGPL-3.0-only
// The Agents tab (D-205; experimental), as Telegram's bots, the GPT Store and Poe show theirs: the person's own agents
// first ("Mine": the personal assistant pinned on top, then the others, then Support), "Create an assistant" when the server
// has an assistant factory, then the catalog by category as one-line rows with one button, Open. Open shows the agent's
// profile in a sheet with one button, Message, which adds the agent when needed and opens its chat. Pull to refresh; plain
// words for loading, empty and offline. A conversation is another area's: `onOpen(contactID)` opens it.

import SwiftUI

struct AgentsTab: View {
    /// Opens the conversation with this contact (its link ID).
    var onOpen: (String) -> Void
    /// Called with the pending contact's id when the agent was added but is not reachable yet.
    var onPending: (String) -> Void = { _ in }

    @Environment(\.core) private var core
    @Environment(Folders.self) private var folders: Folders?
    @State private var model: AgentsModel?
    @State private var profile: CatalogAgent?
    @State private var creatingSheet = false
    @State private var failed = false

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                Color.clear
            }
        }
        .navigationTitle(tr("navAgents"))
        .task {
            let m = AgentsModel(core: core)
            model = m
            await m.ensureLoaded()
        }
        .alert(tr("agentsWriteFailed"), isPresented: $failed) { Button(tr("commonClose"), role: .cancel) {} }
    }

    @ViewBuilder private func content(_ model: AgentsModel) -> some View {
        let lang = Locale.current.identifier(.bcp47)
        let mine = model.mine(kinds: folders?.info.kinds ?? [:])
        let factory = model.catalog.assistantFactory
        let sections = model.catalog.categories.compactMap { c -> (CatalogCategory, [CatalogAgent])? in
            let agents = model.catalog.listed(in: c.id)
            return agents.isEmpty ? nil : (c, agents)
        }
        List {
            if !mine.isEmpty {
                Section {
                    ForEach(mine) { a in MineRow(agent: a, lang: lang) { onOpen(a.contact.linkId) } }
                } header: {
                    Text(tr("agentsMine")).accessibilityIdentifier("agents-mine")
                }
            }
            if factory != nil {
                Section {
                    CreateRow(creating: model.creating) { creatingSheet = true }
                }
            }
            if !sections.isEmpty {
                Section {
                    EmptyView()
                } header: {
                    Text(tr("agentsCatalog")).font(.title2.bold()).foregroundStyle(.primary).textCase(nil)
                        .accessibilityIdentifier("agents-catalog")
                }
                ForEach(sections, id: \.0.id) { category, agents in
                    Section {
                        ForEach(agents) { a in CatalogRow(agent: a, lang: lang) { profile = a } }
                    } header: {
                        Text(catalogText(category.title, lang: lang)).accessibilityIdentifier("agents-category-\(category.id)")
                    }
                }
            }
            switch model.load {
            case .loading where mine.isEmpty && sections.isEmpty:
                Section { AgentsNote(text: tr("agentsLoading"), symbol: nil).id("agents-loading") }
            case .failed:
                Section { AgentsNote(text: tr("agentsOffline"), symbol: "icloud.slash").id("agents-offline") }
            case .ready where sections.isEmpty && factory == nil && mine.isEmpty:
                Section { AgentsNote(text: tr("agentsEmpty"), symbol: "sparkles").id("agents-empty") }
            default: EmptyView()
            }
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("agents-tab")
        .refreshable { await model.refresh() }
        .sheet(item: $profile) { a in
            AgentProfileSheet(agent: a, contact: model.contact(ofAgent: a.at), lang: lang) {
                let r = await model.openAgent(a.at)
                handle(r)
                return r != .failed
            }
        }
        .sheet(isPresented: $creatingSheet) {
            CreateAssistantSheet { name, icon in
                Task {
                    let r = await model.createAssistant(name: name, icon: icon, lang: Locale.current.language.languageCode?.identifier)
                    handle(r)
                }
            }
        }
    }

    private func handle(_ r: AgentChatOutcome) {
        switch r {
        case .opened(let id): onOpen(id)
        case .pending(let id): onPending(id)
        case .failed: failed = true
        }
    }
}

private struct AgentsNote: View {
    let text: String
    let symbol: String?

    var body: some View {
        VStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .listRowBackground(Color.clear)
    }
}

private struct MineRow: View {
    let agent: MyAgent
    let lang: String
    let open: () -> Void
    @Environment(AgentLive.self) private var live: AgentLive?

    private var name: String { agent.contact.displayName }

    private var line: String {
        if agent.support { return tr("supportDescription") }
        if let e = agent.entry, !catalogText(e.line, lang: lang).isEmpty { return catalogText(e.line, lang: lang) }
        if agent.assistant { return tr("agentsPersonalAssistant") }
        return agent.contact.username.map { "@\($0)" } ?? ""
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                AgentAvatar(name: name, icon: agent.entry?.icon, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    if let status = live?.statusText(agent.contact.linkId) {
                        Text(status).font(.subheadline).foregroundStyle(Color.accentColor).lineLimit(1)
                            .accessibilityIdentifier("agent-status-\(agent.contact.linkId)")
                    } else {
                        Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if agent.assistant { Image(systemName: "pin.fill").font(.footnote).foregroundStyle(.tertiary) }
            }
            .frame(minHeight: 52)
        }
        .accessibilityIdentifier("agents-mine-\(agent.contact.username ?? agent.contact.linkId)")
    }
}

private struct CatalogRow: View {
    let agent: CatalogAgent
    let lang: String
    let open: () -> Void

    var body: some View {
        let name = catalogText(agent.name, lang: lang)
        let line = catalogText(agent.line, lang: lang)
        HStack(spacing: 12) {
            AgentAvatar(name: name, icon: agent.icon, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.headline).lineLimit(1)
                if !line.isEmpty { Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            Button(tr("agentsOpen"), action: open)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("agents-open-\(agent.at)")
        }
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents-card-\(agent.at)")
    }
}

private struct CreateRow: View {
    let creating: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.accentColor.opacity(0.15))
                    if creating { ProgressView() } else { Image(systemName: "plus").font(.title3.weight(.semibold)) }
                }
                .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("agentsCreateAssistant")).font(.headline).foregroundStyle(Color.accentColor)
                    Text(creating ? tr("agentsCreatingAssistant") : tr("agentsCreateAssistantLine"))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(minHeight: 56)
        }
        .disabled(creating)
        .accessibilityIdentifier("agents-create")
    }
}

// MARK: - Profile

/// The agent's profile as a contact's: a big picture, the name, `@name`, its one line, and Message.
struct AgentProfileSheet: View {
    let agent: CatalogAgent
    let contact: AgentContact?
    let lang: String
    /// Adds the agent when needed and opens its chat; true when it worked.
    let write: () async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var busy = false

    var body: some View {
        let name = contact?.displayName ?? catalogText(agent.name, lang: lang)
        let line = catalogText(agent.line, lang: lang)
        VStack(spacing: 12) {
            AgentAvatar(name: name, icon: agent.icon, size: 96).padding(.top, 24)
            Text(name).font(.title2.bold()).accessibilityIdentifier("agent-profile-name")
            Text("@\(agent.at)").foregroundStyle(.secondary).accessibilityIdentifier("agent-profile-username")
            if !line.isEmpty || agent.isAssistant {
                Text(line.isEmpty ? tr("agentsPersonalAssistant") : line)
                    .multilineTextAlignment(.center).padding(.horizontal)
                    .accessibilityIdentifier("agent-profile-line")
            }
            Spacer(minLength: 12)
            Button {
                guard !busy else { return }
                busy = true
                Task {
                    let ok = await write()
                    busy = false
                    if ok { dismiss() }
                }
            } label: {
                HStack {
                    if busy { ProgressView() } else { Image(systemName: "bubble.left") }
                    Text(tr("agentsWrite"))
                }
                .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy)
            .accessibilityIdentifier("agent-write")
        }
        .padding(16)
        .presentationDetents([.medium])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-profile")
    }
}

// MARK: - Create an assistant

struct CreateAssistantSheet: View {
    var create: (_ name: String, _ icon: String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var icon: String?
    @FocusState private var focused: Bool

    /// The first few drawn animals the app ships.
    private static let animals = ["fox", "owl", "bear", "cat", "dog", "panda", "koala", "rabbit"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(tr("agentsAssistantName"), text: $name, prompt: Text(tr("agentsAssistantNameHint")))
                        .textInputAutocapitalization(.words)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(done)
                        .onChange(of: name) { _, v in if v.count > 64 { name = String(v.prefix(64)) } }
                        .accessibilityIdentifier("assistant-name")
                } footer: {
                    Text(tr("agentsCreateAssistantLine"))
                }
                Section(tr("agentsAssistantIcon")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.animals, id: \.self) { a in
                                let id = "set1/\(a)"
                                Button { icon = icon == id ? nil : id } label: {
                                    AgentAvatar(name: a, icon: id, size: 48)
                                        .padding(2)
                                        .overlay(Circle().stroke(icon == id ? Color.accentColor : .clear, lineWidth: 2))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(a)
                                .accessibilityIdentifier("assistant-icon-\(id)")
                            }
                        }
                    }
                }
            }
            .navigationTitle(tr("agentsCreateAssistant"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("agentsCreate"), role: .confirm, action: done)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("assistant-create")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }

    private func done() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        create(n, icon)
        dismiss()
    }
}
