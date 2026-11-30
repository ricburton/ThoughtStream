import SwiftUI

private let accent = Color(red: 0.39, green: 0.35, blue: 0.81)

struct StreamBrowser: View {
    @EnvironmentObject var workspace: Workspace
    @SceneStorage("primaryStream") private var primary = ""
    @SceneStorage("secondaryStream") private var secondary = ""
    @SceneStorage("split") private var split = false
    @State private var accountsOpen = false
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
                    split.toggle()
                } label: {
                    Image(systemName: split ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                        .frame(width: 44, height: 44)
                }
                .disabled(streams.count < 2)
                .accessibilityLabel(split ? "Show one stream" : "Show two streams")
                Button { accountsOpen = true } label: {
                    Image(systemName: "person.crop.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("Agent accounts")
            }
            .padding(.leading, 16).padding(.trailing, 6)
            Divider()
            if streams.isEmpty {
                ContentUnavailableView("No streams", systemImage: "text.bubble")
                Button("Connect an account") { accountsOpen = true }
            } else {
                HStack(spacing: 0) {
                    pager(selection: $primary, excluding: split ? secondary : "")
                    if split {
                        Divider()
                        pager(selection: $secondary, excluding: primary)
                    }
                }
            }
        }
        .tint(accent)
        .onChange(of: streams.map(\.id), initial: true) { _, _ in repairSelection() }
        .sheet(isPresented: $accountsOpen) {
            AccountsView { id in
                if secondary == id.uuidString { secondary = primary }
                primary = id.uuidString
                accountsOpen = false
            }
        }
        .alert("Workspace", isPresented: Binding(get: { workspace.notice != nil }, set: { if !$0 { workspace.notice = nil } })) {
            Button("OK") { workspace.notice = nil }
        } message: { Text(workspace.notice ?? "") }
    }

    private func repairSelection() {
        let ids = streams.map { $0.id.uuidString }
        if !ids.contains(primary) { primary = ids.first ?? "" }
        if !ids.contains(secondary) || secondary == primary { secondary = ids.first { $0 != primary } ?? "" }
        if ids.count < 2 { split = false }
    }

    private func pager(selection: Binding<String>, excluding: String) -> some View {
        let pages = streams.filter { $0.id.uuidString != excluding }
        return VStack(spacing: 0) {
            TabView(selection: selection) {
                ForEach(pages) { stream in
                    StreamPane(stream: stream, compact: split, connect: { accountsOpen = true })
                        .tag(stream.id.uuidString)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            Divider()
            Menu {
                ForEach(pages) { stream in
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
        }.frame(maxWidth: .infinity)
    }
}

private struct StreamPane: View {
    @EnvironmentObject var workspace: Workspace
    let stream: ThoughtStream
    let compact: Bool
    let connect: () -> Void
    private var account: Account? { workspace.library.accounts.first { $0.id == stream.accountID } }
    private var reply: String? { workspace.liveText[stream.id] }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 18 : 26) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(stream.accountID == nil ? "SAMPLE STREAM" : account?.provider.rawValue.uppercased() ?? "DISCONNECTED")
                                .font(.caption2.monospaced().weight(.semibold)).tracking(1.3).foregroundStyle(accent)
                            Text(stream.title).font(compact ? .title3.bold() : .largeTitle.bold())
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
                            if account != nil { Button("Retry reply") { workspace.send(stream.id) } }
                        }
                        if stream.entries.isEmpty { Text("Start a conversation with \(stream.signature).").foregroundStyle(.secondary) }
                        Color.clear.frame(height: 1).id("tail")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, compact ? 12 : 22).padding(.vertical, compact ? 16 : 24)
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
            Text(text).font(compact ? .subheadline : .body).lineSpacing(3).textSelection(.enabled)
        }
        .padding(role == .user ? 12 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(role == .user ? Color(uiColor: .secondarySystemBackground) : .clear, in: RoundedRectangle(cornerRadius: 12))
    }
}
