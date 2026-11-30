import SwiftUI

private let accent = Color(red: 0.39, green: 0.35, blue: 0.81)

struct StreamBrowser: View {
    @EnvironmentObject var workspace: Workspace
    @SceneStorage("primaryStream") private var primary = ""
    @SceneStorage("secondaryStream") private var secondary = ""
    @SceneStorage("thirdStream") private var third = ""
    @SceneStorage("fourthStream") private var fourth = ""
    @SceneStorage("chatOverview") private var overview = false
    @SceneStorage("split") private var split = false
    @State private var accountsOpen = false
    @State private var reconnectingStreamID: UUID?
    private var streams: [ThoughtStream] { workspace.library.streams }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.headline.weight(.heavy)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(accent.gradient, in: RoundedRectangle(cornerRadius: 9))
                Text("ThoughtStream").font(.headline)
                Spacer()
                Button {
                    repairSelection()
                    if overview {
                        overview = false
                        split = false
                    } else {
                        split.toggle()
                    }
                } label: {
                    Image(systemName: overview ? "square.grid.2x2.fill" : split ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                        .frame(width: 44, height: 44)
                }
                .disabled(streams.count < 2)
                .accessibilityLabel(overview || split ? "Show one stream" : "Show two streams")
                Button { reconnectingStreamID = nil; accountsOpen = true } label: {
                    Image(systemName: "person.crop.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("Agent accounts")
            }
            .padding(.leading, 16).padding(.trailing, 6)
            Divider()
            if streams.isEmpty {
                ContentUnavailableView("No streams", systemImage: "text.bubble")
                Button("Connect an account") { reconnectingStreamID = nil; accountsOpen = true }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        pager(slot: 0)
                        if (split || overview) && streams.count > 1 {
                            Divider()
                            pager(slot: 1)
                        }
                    }
                    if overview && streams.count > 2 {
                        Divider()
                        HStack(spacing: 0) {
                            pager(slot: 2)
                            if streams.count > 3 {
                                Divider()
                                pager(slot: 3)
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .simultaneousGesture(MagnifyGesture().onEnded { value in
                    if value.magnification < 0.8 && streams.count > 1 {
                        overview = true
                    } else if value.magnification > 1.25 && (overview || split) {
                        let row = overview && streams.count > 2 && value.startAnchor.y >= 0.5 ? 1 : 0
                        let column = value.startAnchor.x >= 0.5 ? 1 : 0
                        let slot = min(row * 2 + column, streams.count - 1)
                        select(selection(at: slot).wrappedValue, in: 0)
                        overview = false
                        split = false
                    }
                })
            }
        }
        .tint(accent)
        .onChange(of: streams.map(\.id), initial: true) { _, _ in repairSelection() }
        .sheet(isPresented: $accountsOpen) {
            AccountsView(reconnectingStreamID: reconnectingStreamID) { id in
                select(id.uuidString, in: 0)
                accountsOpen = false
            }
        }
        .alert("Workspace", isPresented: Binding(get: { workspace.notice != nil }, set: { if !$0 { workspace.notice = nil } })) {
            Button("OK") { workspace.notice = nil }
        } message: { Text(workspace.notice ?? "") }
    }

    private func repairSelection() {
        let ids = streams.map { $0.id.uuidString }
        var available = Set(ids)
        // Reserve saved selections before filling vacant panes.
        var vacant: [Int] = []
        for slot in 0..<4 {
            let saved = selection(at: slot)
            if slot >= ids.count { saved.wrappedValue = "" }
            else if available.remove(saved.wrappedValue) == nil { vacant.append(slot) }
        }
        var remaining = ids.filter { available.contains($0) }.makeIterator()
        for slot in vacant { selection(at: slot).wrappedValue = remaining.next() ?? "" }
        if ids.count < 2 { split = false; overview = false }
    }

    private func selection(at slot: Int) -> Binding<String> {
        switch slot {
        case 0: return $primary
        case 1: return $secondary
        case 2: return $third
        default: return $fourth
        }
    }

    private func select(_ id: String, in slot: Int) {
        let current = selection(at: slot)
        guard current.wrappedValue != id else { return }
        if let other = (0..<4).first(where: { selection(at: $0).wrappedValue == id }) {
            selection(at: other).wrappedValue = current.wrappedValue
        }
        current.wrappedValue = id
    }

    private func pager(slot: Int) -> some View {
        let selection = Binding(get: { self.selection(at: slot).wrappedValue }, set: { select($0, in: slot) })
        return VStack(spacing: 0) {
            TabView(selection: selection) {
                ForEach(streams) { stream in
                    StreamPane(stream: stream, compact: split || overview, overview: overview,
                               connect: {
                                   reconnectingStreamID = stream.accountID == nil ? nil : stream.id
                                   accountsOpen = true
                               })
                        .tag(stream.id.uuidString)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            Divider()
            Menu {
                ForEach(streams) { stream in
                    Button { selection.wrappedValue = stream.id.uuidString } label: {
                        if stream.id.uuidString == selection.wrappedValue { Label(stream.title, systemImage: "checkmark") }
                        else { Text(stream.title) }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.stack")
                    Text("Stream \((streams.firstIndex { $0.id.uuidString == selection.wrappedValue } ?? 0) + 1) of \(streams.count)")
                    Image(systemName: "chevron.down").imageScale(.small)
                }.font(.caption.weight(.medium)).frame(maxWidth: .infinity, minHeight: 42)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StreamPane: View {
    @EnvironmentObject var workspace: Workspace
    let stream: ThoughtStream
    let compact: Bool
    let overview: Bool
    @ScaledMetric(relativeTo: .caption2) private var overviewTextSize: CGFloat = 10
    let connect: () -> Void
    private var account: Account? { workspace.library.accounts.first { $0.id == stream.accountID } }
    private var reply: String? { workspace.liveText[stream.id] ?? workspace.unsavedReplies[stream.id] }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: overview ? 8 : compact ? 18 : 26) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(stream.accountID == nil ? "SAMPLE STREAM" : account?.provider.rawValue.uppercased() ?? "DISCONNECTED")
                                .font(.caption2.monospaced().weight(.semibold)).tracking(1.3).foregroundStyle(accent)
                            Text(stream.title).font(overview ? .caption.bold() : compact ? .title3.bold() : .largeTitle.bold())
                                .fixedSize(horizontal: false, vertical: true)
                            Text(account?.model ?? stream.signature)
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Divider()
                        ForEach(stream.entries) { message in
                            messageView(message.role, text: message.text)
                        }
                        if let reply {
                            if reply.isEmpty { ProgressView("Waiting for reply").font(.caption) }
                            else { messageView(.assistant, text: reply) }
                        }
                        if let error = stream.error {
                            Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                            if workspace.unsavedReplies[stream.id] != nil {
                                Button("Save reply") { workspace.saveReply(stream.id) }
                            } else if account != nil {
                                Button("Retry reply") { workspace.send(stream.id) }
                            }
                        }
                        if stream.entries.isEmpty { Text("Start a conversation with \(stream.signature).").foregroundStyle(.secondary) }
                        Color.clear.frame(height: 1).id("tail")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, overview ? 7 : compact ? 12 : 22).padding(.vertical, overview ? 8 : compact ? 16 : 24)
                }
                .onChange(of: stream.entries.count) { _, _ in proxy.scrollTo("tail", anchor: .bottom) }
                .onChange(of: reply?.count) { _, count in if count != nil { proxy.scrollTo("tail", anchor: .bottom) } }
            }
            if account != nil {
                HStack(alignment: .bottom, spacing: 5) {
                    TextField("Message", text: Binding(get: { stream.draft }, set: { workspace.setDraft($0, id: stream.id) }), axis: .vertical)
                        .lineLimit(1...4).padding(10)
                    Button { workspace.send(stream.id) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title2).frame(width: 42, height: 42)
                    }
                    .accessibilityLabel("Send message")
                    .disabled(stream.pending || stream.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                .padding(8)
            } else {
                Button(action: connect) {
                    Label("Connect account", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 40)
                }.buttonStyle(.bordered).padding(8)
            }
        }
    }

    @ViewBuilder
    private func messageView(_ role: Role, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(role == .user ? "You" : stream.signature, systemImage: role == .user ? "person.fill" : "line.3.horizontal.decrease")
                .font(.caption.weight(.semibold)).foregroundStyle(role == .user ? Color.secondary : accent)
            Text(text).font(overview ? .system(size: overviewTextSize) : compact ? .subheadline : .body)
                .lineSpacing(overview ? 1 : 3).textSelection(.enabled)
        }
        .padding(role == .user ? (overview ? 6 : 12) : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(role == .user ? Color(uiColor: .secondarySystemBackground) : .clear, in: RoundedRectangle(cornerRadius: 12))
    }
}
