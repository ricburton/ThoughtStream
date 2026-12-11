import SwiftUI

private let accent = Color(red: 0.39, green: 0.35, blue: 0.81)

struct KeyboardDismissToolbar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
            } label: {
                Label("Hide keyboard", systemImage: "keyboard.chevron.compact.down")
            }
        }
    }
}

private enum ChatZoom: String {
    case one, two, three, four, below, all

    func columns(count: Int) -> Int {
        switch self {
        case .one, .below: return min(1, count)
        case .two, .four: return min(2, count)
        case .three: return min(3, count)
        case .all: return count
        }
    }

    var symbol: String {
        switch self {
        case .one: return "rectangle"
        case .two: return "rectangle.split.2x1"
        case .three, .all: return "rectangle.split.3x1"
        case .below: return "rectangle.split.1x2"
        case .four: return "square.grid.2x2"
        }
    }

    func afterPinch(_ scale: CGFloat, count: Int, threeAvailable: Bool, fourAvailable: Bool) -> Self {
        guard count > 1 else { return .one }
        if scale < 0.89 {
            if self == .three && fourAvailable && count >= 4 && scale >= 0.62 { return .four }
            if self == .two && threeAvailable && count >= 3 && scale >= 0.62 { return .three }
            if count > 2 && (self != .one || scale < 0.62) { return .all }
            return .two
        }
        if scale > 1.13 {
            if self == .all && scale < 1.50 && fourAvailable && count >= 4 { return .four }
            if self == .four && scale < 1.50 { return .three }
            if self == .all && scale < 1.50 { return threeAvailable && count >= 3 ? .three : .two }
            if self == .three && scale < 1.50 { return .two }
            return .one
        }
        return self
    }
}

private struct AccountSheet: Identifiable {
    let streamID: UUID?
    var id: UUID? { streamID }
}

struct StreamBrowser: View {
    @EnvironmentObject var workspace: Workspace
    @SceneStorage("primaryStream") private var primary = ""
    @SceneStorage("chatStripZoom") private var compactZoom = ChatZoom.one
    @SceneStorage("expandedPhoneChatZoom") private var expandedZoom = ChatZoom.two
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @GestureState private var dragOffset: CGFloat = 0
    @State private var pinch: MagnifyGesture.Value?
    @GestureState private var isPinching = false
    @State private var matchedEntry: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var accountSheet: AccountSheet?
    @State private var navigatorOpen = false
    @State private var overviewDensity: CGFloat = 1

    @State private var commandsOpen = false
    @State private var pendingCommand: (() -> Void)?
    @AppStorage("chatActivityLogs") private var showLogs = false

    private var streams: [ThoughtStream] { workspace.library.streams.filter { $0.isClosed != true } }
    private var currentID: UUID? { UUID(uuidString: primary) ?? streams.first?.id }

    private var expandedPhone: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    private var zoom: ChatZoom {
        get {
            let choice = expandedPhone ? expandedZoom : compactZoom
            if streams.count < 2 { return .one }
            if choice == .four && streams.count < 4 { return streams.count == 3 ? .three : .two }
            if streams.count == 2 && (choice == .all || choice == .three) { return .two }
            return choice
        }
        nonmutating set {
            if expandedPhone { expandedZoom = newValue }
            else { compactZoom = newValue }
        }
    }

    var body: some View {
        GeometryReader { window in
            let threeAvailable = window.size.width > window.size.height && window.size.width >= 600
            let fourAvailable = expandedPhone && threeAvailable
            let wide = window.size.width >= 680
            let trayWidth = wide ? min(360, max(260, window.size.width * 0.32)) : min(340, window.size.width * 0.86)
            VStack(spacing: 0) {
                controls(width: window.size.width, threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                Divider()
                HStack(spacing: 0) {
                    if navigatorOpen {
                        ChatNavigator(streams: workspace.library.streams, current: currentID,
                                      open: openFromNavigator, close: toggleNavigator)
                            .frame(width: trayWidth)
                            .zIndex(1)
                            .transition(.move(edge: .leading))
                        Divider()
                    }
                    NavigationStack {
                        Group {
                            if streams.isEmpty {
                                VStack {
                                    ContentUnavailableView("No chats", systemImage: "text.bubble")
                                    Button("Connect an account") { showAccounts() }
                                }
                            } else if zoom == .all {
                                overviewGrid(threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                            } else if zoom == .four || zoom == .below {
                                paneGrid(columns: zoom == .four ? 2 : 1, threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                            } else {
                                strip(threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                            }
                        }
                        .toolbar(.hidden, for: .navigationBar)
                        .toolbar { KeyboardDismissToolbar() }
                    }
                    .frame(width: max(1, window.size.width - (navigatorOpen && wide ? trayWidth + 1 : 0)))
                    .contentShape(Rectangle())
                    .allowsHitTesting(!navigatorOpen || wide)
                    .accessibilityHidden(navigatorOpen && !wide)
                }
                .frame(width: window.size.width, alignment: .leading)
                .clipped()
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-workspace")
        }
        .tint(accent)
        .onChange(of: streams.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0.uuidString == primary }) { primary = ids.first?.uuidString ?? "" }
        }
        .sheet(item: $accountSheet) { sheet in
            AccountsView(attachTo: sheet.streamID) { id in
                changeZoom(.one, at: id)
                accountSheet = nil
            }
        }
        .alert("Workspace", isPresented: Binding(get: { workspace.notice != nil }, set: { if !$0 { workspace.notice = nil } })) {
            Button("OK") { workspace.notice = nil }
        } message: { Text(workspace.notice ?? "") }
    }

    private func toggleNavigator() {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { navigatorOpen.toggle() }
    }

    private func openFromNavigator(_ id: UUID, _ entry: UUID?) {
        if workspace.library.streams.first(where: { $0.id == id })?.isClosed == true {
            do { try workspace.setClosed(false, id: id) }
            catch { workspace.notice = error.localizedDescription; return }
        }
        changeZoom(zoom == .four && entry == nil ? .four : .one, at: id)
        matchedEntry = entry
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { navigatorOpen = false }
    }

    private func controls(width: CGFloat, threeAvailable: Bool, fourAvailable: Bool) -> some View {
        HStack(spacing: 0) {
            Button(action: toggleNavigator) {
                HStack(spacing: 5) {
                    Image(systemName: "sidebar.left")
                    if width >= 550 { Text("All Chats").font(.subheadline.weight(.semibold)) }
                }.padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("All Chats sidebar").accessibilityIdentifier("Chat navigator")
            .accessibilityValue(navigatorOpen ? "Open" : "Closed")
            Spacer(minLength: 0)
            tool("Commands", "command") { commandsOpen = true }
                .keyboardShortcut("k")
            tool("Agent accounts", "gearshape") { showAccounts() }
                .keyboardShortcut(",")
            Menu {
                Button("One chat") { changeZoom(.one, at: currentID) }
                if streams.count > 1 { Button("Two chats") { changeZoom(.two, at: currentID) } }
                if streams.count >= 3 {
                    Button("Three chats") { changeZoom(.three, at: currentID) }
                }
                if fourAvailable && streams.count >= 4 { Button("Four chats") { changeZoom(.four, at: currentID) } }
                if streams.count > 2 { Button("All chats") { changeZoom(.all, at: currentID) } }
                Button("Rebalance") { rebalance(threeAvailable, fourAvailable) }
            } label: {
                Image(systemName: zoom.symbol).frame(width: 44, height: 44)
            }.accessibilityLabel("Chat zoom").accessibilityValue(zoom.rawValue)
                .disabled(streams.count < 2)
            if width >= 364 {
                tool("Previous chat", "arrow.left") { move(-1) }.keyboardShortcut("[").disabled(streams.count < 2)
                tool("Next chat", "arrow.right") { move(1) }.keyboardShortcut("]").disabled(streams.count < 2)
            }
            if width >= 550 {
                tool("Split below", "rectangle.split.1x2") { createChat(below: true) }.disabled(streams.isEmpty)
            }
            tool("New chat", "square.and.pencil") { createChat() }.keyboardShortcut("n")
            Button(action: toggleLogs) {
                HStack(spacing: 5) {
                    Image(systemName: showLogs ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
                    if width >= 550 { Text("Logs").font(.subheadline.weight(.semibold)) }
                }.padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Model logs").accessibilityValue(showLogs ? "On" : "Off")
        }
        .padding(.horizontal, 6)
        .sheet(isPresented: $commandsOpen, onDismiss: {
            pendingCommand?()
            pendingCommand = nil
        }) {
            CommandList(commands: commands(threeAvailable, fourAvailable)) { action in
                pendingCommand = action
                commandsOpen = false
            }
        }
    }

    private func toggleLogs() {
        showLogs.toggle()
        if showLogs && zoom == .all { changeZoom(.one, at: currentID) }
    }

    private func tool(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 44, height: 44) }
            .accessibilityLabel(title)
    }

    private func commands(_ threeAvailable: Bool, _ fourAvailable: Bool) -> [ChatCommand] {
        var list = [ChatCommand("New chat", "square.and.pencil") { createChat() },
                    ChatCommand("All Chats sidebar", "sidebar.left", action: toggleNavigator),
                    ChatCommand("Settings", "gearshape") { showAccounts() }]
        if !streams.isEmpty {
            list.append(contentsOf: [
                ChatCommand("Close chat", "xmark") { if let id = currentID { closeChat(id) } },
                ChatCommand("Split below", "rectangle.split.1x2") { createChat(below: true) },
                ChatCommand("Rebalance", "rectangle.split.3x1") { rebalance(threeAvailable, fourAvailable) },
                ChatCommand(showLogs ? "Hide logs" : "Show logs", "list.bullet.rectangle", action: toggleLogs)
            ])
        }
        if streams.count > 1 {
            list.append(ChatCommand("Previous chat", "arrow.left") { move(-1) })
            list.append(ChatCommand("Next chat", "arrow.right") { move(1) })
        }
        if streams.count >= 3 {
            list.append(ChatCommand("Three chats", "rectangle.split.3x1") { changeZoom(.three, at: currentID) })
        }
        if fourAvailable && streams.count >= 4 {
            list.append(ChatCommand("Four chats", "square.grid.2x2") { changeZoom(.four, at: currentID) })
        }
        return list
    }

    private func rebalance(_ threeAvailable: Bool, _ fourAvailable: Bool) {
        let level: ChatZoom = fourAvailable && streams.count >= 4 ? .four : threeAvailable && streams.count >= 3 ? .three : streams.count > 1 ? .two : .one
        changeZoom(level, at: currentID)
    }

    private func showAccounts(for stream: ThoughtStream? = nil) {
        let target = stream.flatMap { $0.needsAccount || $0.accountID != nil ? $0.id : nil }
        accountSheet = AccountSheet(streamID: target)
    }

    private func move(_ delta: Int) {
        guard let index = streams.firstIndex(where: { $0.id == currentID }) else { return }
        let next = (index + delta + streams.count) % streams.count
        changeZoom(zoom, at: streams[next].id)
    }

    private func createChat(below: Bool = false) {
        let previous = currentID
        let accountID = streams.first { $0.id == previous }?.accountID
        let account = workspace.library.accounts.first { $0.id == accountID } ?? workspace.library.accounts.first
        do {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            try withTransaction(transaction) {
                let id = try workspace.newStream(for: account, after: previous)
                navigatorOpen = false
                primary = (below ? previous ?? id : id).uuidString
                zoom = below && previous != nil ? .below : .one
                matchedEntry = nil
                pinch = nil
            }
        } catch { workspace.notice = error.localizedDescription }
    }

    private func closeChat(_ id: UUID) {
        guard let index = streams.firstIndex(where: { $0.id == id }) else { return }
        do {
            try workspace.setClosed(true, id: id)
            if currentID == id || !streams.contains(where: { $0.id == currentID }) {
                primary = streams.isEmpty ? "" : streams[min(index, streams.count - 1)].id.uuidString
            }
        } catch { workspace.notice = error.localizedDescription }
    }

    private func changeZoom(_ level: ChatZoom, at id: UUID?) {
        guard let id else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
            pinch = nil
            matchedEntry = nil
            primary = id.uuidString
            zoom = level
        }
    }

    private func card(_ stream: ThoughtStream, overview: CGFloat, visible: Bool) -> some View {
        ChatCard(stream: stream, zoom: zoom, overview: overview, visible: visible, focused: stream.id == currentID,
                 matchedEntry: stream.id == currentID ? matchedEntry : nil, open: { changeZoom(.one, at: stream.id) },
                 close: { closeChat(stream.id) }, connect: { showAccounts(for: stream) })
    }

    private func overviewProgress(scale: CGFloat, count: Int, threeAvailable: Bool) -> CGFloat {
        guard count > 2 else { return 0 }
        if zoom == .all { return max(0, min(1, (1.50 - scale) / 0.50)) }
        let start: CGFloat = zoom == .one || (zoom == .two && threeAvailable) ? 0.72 : 0.92
        return max(0, min(1, (start - scale) / 0.26))
    }

    private func paneGrid(columns: Int, threeAvailable: Bool, fourAvailable: Bool) -> some View {
        GeometryReader { bounds in
            let chats = streams
            let focus = chats.firstIndex { $0.id == currentID } ?? 0
            let capacity = columns * 2
            let first = min(focus, max(0, chats.count - capacity))
            let visible = Array(chats.dropFirst(first).prefix(capacity))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
                ForEach(visible) { chat in
                    card(chat, overview: 0, visible: true)
                        .frame(height: bounds.size.height / 2)
                        .highPriorityGesture(MagnifyGesture().onEnded { value in
                            let next = zoom.afterPinch(value.magnification, count: chats.count,
                                                       threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                            if next != zoom { changeZoom(next, at: chat.id) }
                        })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(uiColor: .secondarySystemBackground))
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { value in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) * 1.5, abs(dx) > bounds.size.width * 0.12 else { return }
                let next = min(max(0, first + (dx < 0 ? 1 : -1)), max(0, chats.count - capacity))
                if next != first { changeZoom(zoom, at: chats[next].id) }
            })
        }
    }

    private func overviewGrid(threeAvailable: Bool, fourAvailable: Bool) -> some View {
        GeometryReader { bounds in
            let grid = OverviewGrid(size: bounds.size, count: streams.count, density: overviewDensity)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: grid.columns), spacing: 0) {
                        ForEach(streams) { stream in
                            card(stream, overview: 1, visible: true)
                                .frame(height: grid.height)
                                .id(stream.id)
                                .highPriorityGesture(MagnifyGesture().onEnded { value in
                                    if value.magnification < 0.89 {
                                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                                            overviewDensity = max(0.55, overviewDensity * value.magnification)
                                        }
                                    } else if value.magnification > 1.13 {
                                        let next = zoom.afterPinch(value.magnification, count: streams.count,
                                                                   threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                                        changeZoom(next, at: stream.id)
                                    }
                                })
                        }
                    }
                }
                .onChange(of: currentID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .background(Color(uiColor: .secondarySystemBackground))
        }
    }

    private func strip(threeAvailable: Bool, fourAvailable: Bool) -> some View {
        GeometryReader { viewport in
            let streams = self.streams
            let width = viewport.size.width
            let columns = max(1, zoom.columns(count: streams.count))
            let focus = streams.firstIndex(where: { $0.id == currentID }) ?? 0
            let lastLeading = max(0, streams.count - columns)
            let leading = min(focus, lastLeading)
            let pitch = width / CGFloat(columns)
            let livePitch = min(width, max(width / CGFloat(streams.count), pitch * (pinch?.magnification ?? 1)))
            let overview = overviewProgress(scale: pinch?.magnification ?? 1, count: streams.count,
                                            threeAvailable: threeAvailable)
            let anchor = (pinch?.startAnchor.x ?? 0) * width
            // Keep the point between the fingers fixed as every card changes width.
            let anchoredOffset = (CGFloat(leading) + anchor / max(.ulpOfOne, pitch)) * livePitch - anchor
            let offset = min(max(0, anchoredOffset - dragOffset), max(0, livePitch * CGFloat(streams.count) - width))
            let firstVisible = Int(floor(offset / max(.ulpOfOne, livePitch)))
            let lastVisible = Int(ceil((offset + width) / max(.ulpOfOne, livePitch)))

            HStack(spacing: 0) {
                ForEach(Array(streams.enumerated()), id: \.element.id) { index, stream in
                    let visible = index >= leading && index < leading + columns
                    Group {
                        if index >= firstVisible - 1 && index <= lastVisible + 1 {
                            card(stream, overview: overview, visible: visible)
                        } else {
                            Color.clear
                        }
                    }
                    .disabled(pinch != nil)
                    .accessibilityHidden(!visible)
                    .frame(width: livePitch, height: viewport.size.height)
                }
            }
            .offset(x: -offset)
            .frame(width: width, height: viewport.size.height, alignment: .leading)
            .clipped()
            .background(Color(uiColor: .secondarySystemBackground))
            .contentShape(Rectangle())
            .highPriorityGesture(MagnifyGesture()
                .updating($isPinching) { _, active, _ in active = true }
                .onChanged { value in pinch = value }
                .onEnded { value in
                    let next = zoom.afterPinch(value.magnification, count: streams.count, threeAvailable: threeAvailable, fourAvailable: fourAvailable)
                    guard next != zoom else {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) { pinch = nil }
                        return
                    }
                    let column = min(columns - 1, max(0, Int(value.startAnchor.x * CGFloat(columns))))
                    changeZoom(next, at: streams[min(leading + column, streams.count - 1)].id)
                })
            .onChange(of: isPinching) { _, active in
                if !active && pinch != nil {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) { pinch = nil }
                }
            }
            .simultaneousGesture(DragGesture(minimumDistance: 12)
                .updating($dragOffset) { value, state, _ in
                    if pinch == nil && abs(value.translation.width) > abs(value.translation.height) {
                        state = value.translation.width
                    }
                }
                .onEnded { value in
                    let dx = value.translation.width
                    guard pinch == nil, columns < streams.count, abs(dx) > abs(value.translation.height),
                          max(abs(dx), abs(value.predictedEndTranslation.width)) > pitch * 0.23 else { return }
                    let next = min(max(0, leading + (dx < 0 ? 1 : -1)), lastLeading)
                    changeZoom(zoom, at: streams[next].id)
                })
            .accessibilityScrollAction { edge in
                guard edge == .leading || edge == .trailing else { return }
                let next = min(max(0, leading + (edge == .trailing ? 1 : -1)), lastLeading)
                changeZoom(zoom, at: streams[next].id)
            }
        }
    }
}

private struct OverviewGrid {
    let columns: Int
    let height: CGFloat

    init(size: CGSize, count: Int, density: CGFloat) {
        // Choose the arrangement that gives each preview the most usable area at its natural aspect.
        let maxColumns = max(1, min(count, Int(size.width / (120 * density))))
        let minHeight = 150 * density
        var bestScore: CGFloat = -1
        var bestColumns = 1
        var bestHeight = minHeight
        for candidate in 1...maxColumns {
            let rows = max(1, (count + candidate - 1) / candidate)
            let width = size.width / CGFloat(candidate)
            let fitHeight = size.height / CGFloat(rows)
            let score = min(width, fitHeight * 1.05)
            if score >= bestScore {
                bestScore = score
                bestColumns = candidate
                bestHeight = fitHeight
            }
        }
        columns = bestColumns
        height = max(minHeight, bestHeight)
    }
}

private struct ChatCard: View {
    let stream: ThoughtStream
    let zoom: ChatZoom
    let overview: CGFloat
    let visible: Bool
    let focused: Bool
    let matchedEntry: UUID?
    let open: () -> Void
    let close: () -> Void
    let connect: () -> Void

    var body: some View {
        GeometryReader { bounds in
            let inset = min(5, bounds.size.width * 0.05)
            let width = max(1, bounds.size.width - 2 * inset)
            let fullHeight = max(1, bounds.size.height - 16)
            let miniatureHeight = zoom == .all ? fullHeight : min(fullHeight, width * 1.85)
            let height = fullHeight + (miniatureHeight - fullHeight) * overview
            let shape = RoundedRectangle(cornerRadius: 14)
            ZStack {
                if overview < 1 {
                    StreamPane(stream: stream, compact: zoom != .one, matchedEntry: matchedEntry, connect: connect)
                        .opacity(1 - overview)
                        .allowsHitTesting(zoom != .all)
                }
                if overview > 0 {
                    Button(action: open) {
                        ChatThumbnail(stream: stream, width: width, height: height)
                            .frame(width: width, height: height, alignment: .top)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open() }
                    .accessibilityLabel(stream.title)
                    .accessibilityIdentifier("thumbnail-" + stream.title)
                    .accessibilityHidden(zoom != .all)
                    .allowsHitTesting(zoom == .all)
                    .opacity(overview)
                }
            }
            .frame(width: width, height: height)
            .background(Color(uiColor: .systemBackground))
            .clipShape(shape)
            .overlay(alignment: .topTrailing) {
                let target = min(44, width, height / 2)
                if visible {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: min(16, target * 0.45), weight: .semibold))
                            .frame(width: target, height: target)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close " + stream.title)
                    .keyboardShortcut(focused ? KeyboardShortcut("w") : nil)
                }
            }
            .overlay {
                shape.strokeBorder(.quaternary).allowsHitTesting(false)
                if focused { shape.strokeBorder(accent, lineWidth: 2).opacity(overview).allowsHitTesting(false) }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }.tint(accent)
    }
}

private struct ChatThumbnail: View {
    let stream: ThoughtStream
    let width: CGFloat
    let height: CGFloat

    @ScaledMetric(relativeTo: .headline) private var headlineSize: CGFloat = 17
    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12

    var body: some View {
        let scale = min(1, width / 120)
        let shape = RoundedRectangle(cornerRadius: 12 * scale)
        VStack(alignment: .leading, spacing: 7 * scale) {
            Color.clear.frame(height: max(0, min(44, width, height / 2) - 17 * scale))
            Text(stream.title).font(.system(size: headlineSize * scale, weight: .semibold)).lineLimit(3)
            Text(stream.signature).foregroundStyle(.secondary).lineLimit(1)
            Divider()
            ForEach(stream.entries.suffix(2)) { entry in
                Text(entry.text).foregroundStyle(entry.role == .user ? .primary : .secondary).lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: captionSize * scale))
        .padding(10 * scale)
        .frame(width: width, height: height, alignment: .topLeading)
        .background(Color(uiColor: .systemBackground), in: shape)
        .overlay { shape.strokeBorder(.quaternary) }
        .clipShape(shape)
        .contentShape(Rectangle())
    }
}

private struct ChatCommand: Identifiable {
    let title: String
    let icon: String
    let action: () -> Void
    var id: String { title }

    init(_ title: String, _ icon: String, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }
}

private struct FindField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(10).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal).padding(.vertical, 5)
    }
}

private struct CommandList: View {
    let commands: [ChatCommand]
    let run: (@escaping () -> Void) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(commands.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { command in
                Button { run(command.action) } label: {
                    Label(command.title, systemImage: command.icon)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { FindField(prompt: "Find a command", text: $search) }
            .navigationTitle("Commands")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                KeyboardDismissToolbar()
            }
        }
    }
}

private struct ChatNavigator: View {
    @EnvironmentObject var workspace: Workspace
    let streams: [ThoughtStream]
    let current: UUID?
    let open: (UUID, UUID?) -> Void
    @State private var query = ""
    let close: () -> Void

    private struct Result: Identifiable {
        let stream: ThoughtStream
        var entry: Entry?
        var snippet: String?
        var id: UUID { stream.id }
    }

    private var results: [Result] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return streams.compactMap { stream in
            let preview: String
            if !stream.draft.isEmpty { preview = "Draft · " + stream.draft }
            else if let error = stream.error { preview = error }
            else if let live = workspace.liveText[stream.id], !live.isEmpty { preview = live }
            else if stream.pending { preview = "Waiting for reply" }
            else { preview = stream.entries.last?.text ?? stream.signature }
            if term.isEmpty || stream.title.localizedCaseInsensitiveContains(term) ||
                stream.signature.localizedCaseInsensitiveContains(term) { return Result(stream: stream, snippet: preview) }
            for entry in stream.entries.reversed() {
                if let match = entry.text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) {
                    let start = entry.text.index(match.lowerBound, offsetBy: -28, limitedBy: entry.text.startIndex) ?? entry.text.startIndex
                    let excerpt = (start == entry.text.startIndex ? "" : "…") + String(entry.text[start...].prefix(140))
                    return Result(stream: stream, entry: entry, snippet: excerpt)
                }
            }
            return nil
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(results) { result in
                        let stream = result.stream
                        Button { open(stream.id, result.entry?.id) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(stream.title).foregroundStyle(.primary)
                                    Text(result.snippet ?? stream.signature)
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if stream.isClosed == true { Text("Closed").font(.caption).foregroundStyle(.secondary) }
                                if stream.id == current { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(stream.title)
                        .accessibilityValue(result.snippet ?? stream.signature)
                        .accessibilityIdentifier("navigator-" + stream.title)
                        .id(stream.id)
                    }
                }
                .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            }
            .safeAreaInset(edge: .top, spacing: 0) { FindField(prompt: "Find a chat", text: $query) }
            .listStyle(.plain)
            .navigationTitle("All Chats").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) }
                KeyboardDismissToolbar()
            }
        }
    }
}

private struct StreamPane: View {
    @EnvironmentObject var workspace: Workspace
    let stream: ThoughtStream
    let compact: Bool
    let matchedEntry: UUID?
    @AppStorage("chatActivityLogs") private var showLogs = false
    let connect: () -> Void
    private var account: Account? { workspace.library.accounts.first { $0.id == stream.accountID } }
    private var reply: String? { workspace.liveText[stream.id] ?? workspace.unsavedReplies[stream.id]?.text ?? stream.interruptedReply }

    var body: some View {
        VStack(spacing: 0) {
            Text(stream.needsAccount ? "NEW CHAT" : stream.accountID == nil ? "SAMPLE STREAM" : account?.provider.rawValue.uppercased() ?? "DISCONNECTED")
                .font(.caption2.monospaced().weight(.semibold)).tracking(1.3).foregroundStyle(accent)
                .padding(.leading, compact ? 12 : 22)
                .padding(.trailing, 44)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? 18 : 26) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(stream.title).font(compact ? .title3.bold() : .largeTitle.bold())
                                .accessibilityIdentifier("pane-title-" + stream.title)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(stream.needsAccount ? "Connect an account to send" : account?.model ?? stream.signature)
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Divider()
                        ForEach(stream.entries) { message in
                            if showLogs {
                                Text(message.date.formatted(date: .abbreviated, time: .standard) + " · " + message.role.rawValue)
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            messageView(message.role, text: message.text, citations: message.citations ?? [])
                                .id(message.id)
                            if showLogs, let events = message.modelLog, !events.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Label("Model activity", systemImage: "list.bullet.rectangle").font(.caption.bold())
                                    ForEach(events) { event in
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text(event.time.formatted(date: .omitted, time: .standard))
                                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                            Text(event.message).font(.caption).textSelection(.enabled)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        if let reply {
                            if !reply.isEmpty { messageView(.assistant, text: reply) }
                            if let activity = workspace.webActivity[stream.id] {
                                ProgressView(activity).font(.caption)
                            } else if reply.isEmpty { ProgressView("Waiting for reply").font(.caption) }
                        }
                        if let error = stream.error {
                            Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                            if workspace.unsavedReplies[stream.id] != nil {
                                Button("Save reply") { workspace.saveReply(stream.id) }
                            } else if account != nil {
                                Button("Retry reply") { workspace.send(stream.id) }
                            }
                        }
                        if stream.entries.isEmpty && !stream.needsAccount { Text("Start a conversation with \(stream.signature).").foregroundStyle(.secondary) }
                        Color.clear.frame(height: 1).id("tail")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, compact ? 12 : 22).padding(.bottom, compact ? 16 : 24)
                }
                .onChange(of: matchedEntry, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: stream.entries.count) { _, _ in proxy.scrollTo("tail", anchor: .bottom) }
                .onChange(of: reply?.count) { _, count in if count != nil { proxy.scrollTo("tail", anchor: .bottom) } }
            }
            if account != nil || stream.needsAccount {
                HStack(alignment: .bottom, spacing: 5) {
                    if account != nil {
                        Menu {
                            Toggle("Web research", isOn: Binding(get: { stream.usesWebResearch },
                                set: { workspace.setWebResearch($0, id: stream.id) }))
                        } label: {
                            Image(systemName: "globe").frame(minWidth: 36, minHeight: 44)
                                .foregroundStyle(stream.usesWebResearch ? accent : Color.secondary)
                        }
                        .accessibilityLabel("Web research")
                        .accessibilityValue(stream.usesWebResearch ? "On" : "Off")
                    }
                    TextField("Message", text: Binding(get: { stream.draft }, set: { workspace.setDraft($0, id: stream.id) }), axis: .vertical)
                        .lineLimit(1...4).padding(10)
                    Button { if account == nil { connect() } else { workspace.send(stream.id) } } label: {
                        Image(systemName: account == nil ? "person.badge.plus" : "arrow.up.circle.fill").font(.title2).frame(width: 42, height: 42)
                    }
                    .accessibilityLabel(account == nil ? "Connect account" : "Send message")
                    .disabled(stream.pending || (account != nil && stream.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                .padding(8)
            } else {
                Button(action: connect) {
                    ViewThatFits(in: .horizontal) {
                        Label("Connect account", systemImage: "person.badge.plus").fixedSize()
                        Image(systemName: "person.badge.plus")
                    }.font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 40)
                }.accessibilityLabel("Connect account").buttonStyle(.bordered).padding(8)
            }
        }
    }

    @ViewBuilder
    private func messageView(_ role: Role, text: String, citations: [WebCitation] = []) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(role == .user ? "You" : stream.signature, systemImage: role == .user ? "person.fill" : "line.3.horizontal.decrease")
                .font(.caption.weight(.semibold)).foregroundStyle(role == .user ? Color.secondary : accent)
            if role == .assistant {
                MarkdownReplyView(source: text, citations: citations, compact: compact).equatable()
            } else {
                Text(verbatim: text).font(compact ? .subheadline : .body)
                    .lineSpacing(3).textSelection(.enabled)
            }
        }
        .padding(role == .user ? 12 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(role == .user ? Color(uiColor: .secondarySystemBackground) : .clear, in: RoundedRectangle(cornerRadius: 12))
    }
}
