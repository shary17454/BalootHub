import SwiftUI
import Combine
import BalootEngine

struct OnlineSeat: Decodable, Identifiable, Sendable {
    let seat: Int
    let name: String
    let ready: Bool
    var id: Int { seat }
}
struct OnlineCard: Decodable, Identifiable, Sendable {
    let id: String
    let label: String

    var playingCard: PlayingCard? {
        guard let id = UUID(uuidString: id),
              let suit = Suit.allCases.first(where: { label.hasSuffix($0.symbol) }),
              let rank = Rank.allCases.first(where: { $0.shortLabel + suit.symbol == label }) else { return nil }
        return PlayingCard(id: id, suit: suit, rank: rank)
    }
}
struct OnlineChoice: Decodable, Identifiable, Sendable { let id: Int; let label: String }
struct OnlineTableCard: Decodable, Identifiable, Sendable { let id: String; let playerID: String; let label: String }
struct OnlinePlayer: Decodable, Identifiable, Sendable {
    let id: String; let name: String; let seat: Int; let teamID: String; let count: Int
}
struct OnlineScore: Decodable, Sendable { let teamPoints: [String: Int] }
struct OnlineGame: Decodable, Sendable {
    let phase: String; let round: Int; let playerID: String; let players: [OnlinePlayer]
    let hand: [OnlineCard]; let turnPlayerID: String?; let actions: [OnlineChoice]
    let upCard: OnlineCard?
    let completedTricks: Int; let bidding: [String]; let table: [OnlineTableCard]; let result: OnlineScore?

    func action(for card: OnlineCard) -> OnlineChoice? {
        guard phase == "playing", let player = players.first(where: { $0.id == playerID }) else { return nil }
        // The existing server identifies plays by a summary and a revision-scoped index.
        return actions.first { $0.label == "\(player.name) لعب \(card.label)" }
    }
}
struct OnlineRoom: Decodable, Sendable {
    let code: String; let token: String?; let revision: Int; let seat: Int
    let started: Bool; let host: Bool; let players: [OnlineSeat]; let game: OnlineGame?
}

@MainActor
final class OnlineBalootModel: ObservableObject {
    @Published private(set) var room: OnlineRoom?
    @Published private(set) var busy = false
    @Published private var actionError: String?
    @Published private var refreshError: String?

    var error: String? { actionError ?? refreshError }

    private var token: String?
    private var operation = 0
    private var isRefreshing = false
    private let base = URL(string: "https://romantic-creation-production-019c.up.railway.app")!
    private let send: (URLRequest) async throws -> (Data, URLResponse)

    convenience init() {
        let session = URLSession(configuration: .ephemeral)
        self.init(send: { try await session.data(for: $0) })
    }

    init(send: @escaping (URLRequest) async throws -> (Data, URLResponse)) {
        self.send = send
    }

    private func request(_ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (data, response) = try await send(request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch response.statusCode {
        case 200..<300: return data
        case 404, 410: throw OnlineError.closed
        case 409:
            let reason = try? JSONDecoder().decode(ServerFailure.self, from: data).error
            if reason == "stale_revision" { throw OnlineError.staleRevision }
            if reason == "not_ready" { throw OnlineError.message("انتظر حتى يصبح اللاعبون الأربعة جاهزين") }
            if reason == "room_full" { throw OnlineError.message("الغرفة مكتملة") }
            if reason == "match_started" { throw OnlineError.message("بدأت المباراة في هذه الغرفة") }
            throw OnlineError.message("تغيّرت حالة الغرفة، حدّث المحاولة")
        case 429: throw OnlineError.message("طلبات كثيرة، انتظر قليلًا ثم حاول")
        default: throw OnlineError.message("تعذر تنفيذ الطلب، تحقق من الغرفة والدور والاتصال")
        }
    }

    private struct ServerFailure: Decodable { let error: String }

    private enum OnlineError: LocalizedError {
        case closed
        case staleRevision
        case message(String)

        var errorDescription: String? {
            switch self {
            case .closed: "الغرفة غير موجودة أو انتهت"
            case .staleRevision: "تغيّرت حالة المباراة. راجع الحركات المتاحة ثم أعد اختيار حركتك"
            case .message(let message): message
            }
        }
    }

    private func update(_ data: Data) throws {
        let next = try JSONDecoder().decode(OnlineRoom.self, from: data)
        if let room, next.code == room.code, next.revision < room.revision { return }
        if let newToken = next.token { token = newToken }
        room = next
    }

    private func clearRoom() {
        room = nil
        token = nil
    }

    private func beginAction() {
        operation &+= 1
        busy = true
        actionError = nil
        refreshError = nil
    }

    func enter(name: String, code: String?) async {
        guard room == nil, !busy else { return }
        beginAction()
        defer { busy = false }
        do {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw OnlineError.message("اكتب اسمًا مستعارًا") }
            let path: String
            if let code {
                let value = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard value.count == 8, value.allSatisfy({ "0123456789ABCDEF".contains($0) }) else {
                    throw OnlineError.message("رمز الغرفة ثمانية أحرف وأرقام")
                }
                path = "v1/rooms/\(value)/join"
            } else {
                path = "v1/rooms"
            }
            try update(await request(path, body: JSONEncoder().encode(["name": trimmed])))
        } catch { actionError = error.localizedDescription }
    }

    func refresh() async {
        guard let room, !busy, !isRefreshing else { return }
        let refreshOperation = operation
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let data = try await request("v1/rooms/\(room.code)")
            guard refreshOperation == operation, !Task.isCancelled else { return }
            try update(data)
            refreshError = nil
        } catch {
            guard refreshOperation == operation, !Task.isCancelled,
                  (error as? URLError)?.code != .cancelled else { return }
            if case OnlineError.closed = error { clearRoom() }
            refreshError = error.localizedDescription
        }
    }

    func action(_ op: String, index: Int? = nil) async {
        guard let room, !busy else { return }
        beginAction()
        defer { busy = false }

        do {
            var body: [String: Any] = ["revision": room.revision]
            if op == "ready" {
                body["ready"] = !(room.players.first { $0.seat == room.seat }?.ready ?? false)
            }
            if let index { body["index"] = index }
            let data = try await request("v1/rooms/\(room.code)/\(op)", body: JSONSerialization.data(withJSONObject: body))
            if op == "leave" {
                clearRoom()
            } else {
                try update(data)
            }
        } catch OnlineError.staleRevision {
            // Never replay a move index against a new set of legal moves.
            do {
                try update(await request("v1/rooms/\(room.code)"))
                actionError = OnlineError.staleRevision.localizedDescription
            } catch {
                if case OnlineError.closed = error { clearRoom() }
                actionError = error.localizedDescription
            }
        } catch {
            if case OnlineError.closed = error { clearRoom() }
            actionError = error.localizedDescription
        }
    }
}

struct OnlineBalootView: View {
    @StateObject private var model = OnlineBalootModel()
    @State private var name = ""
    @State private var code = ""
    @State private var confirmLeavingMatch = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let room = model.room, let game = room.game {
                match(room, game: game)
            } else {
                lobby
            }
        }
        .disabled(model.busy)
        .overlay(alignment: .bottomTrailing) {
            if model.busy {
                ProgressView().padding(12).background(.regularMaterial, in: Circle())
                    .padding(12).accessibilityLabel("جارٍ الاتصال")
            }
        }
        .navigationTitle(model.room?.game == nil ? "العب مع الأصدقاء" : "طاولة الأصدقاء")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("مغادرة المباراة؟", isPresented: $confirmLeavingMatch, titleVisibility: .visible) {
            Button("مغادرة الغرفة", role: .destructive) { Task { await model.action("leave") } }
        } message: {
            Text("ستنتهي المباراة وتُغلق الغرفة لجميع اللاعبين.")
        }
        .task(id: scenePhase == .active ? model.room?.code : nil) {
            guard scenePhase == .active, model.room != nil else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }

    private var lobby: some View {
        Form {
            if let room = model.room {
                let occupied = room.players.filter { !$0.name.isEmpty }
                let ready = room.players.first { $0.seat == room.seat }?.ready == true
                let canStart = occupied.count == 4 && occupied.allSatisfy(\.ready)

                Section {
                    ShareLink(item: room.code) {
                        Label("دعوة الأصدقاء", systemImage: "square.and.arrow.up")
                    }
                    ForEach(room.players) { player in
                        HStack {
                            Text(player.name.isEmpty ? "مقعد شاغر" : player.name)
                            if !player.name.isEmpty {
                                Spacer()
                                Text(player.ready ? "جاهز" : "غير جاهز")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button(ready ? "إلغاء جاهزيتي" : "أنا جاهز") {
                        Task { await model.action("ready") }
                    }
                    if room.host {
                        Button("بدء المباراة") { Task { await model.action("start") } }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canStart)
                    }
                } header: {
                    Text("غرفة \(room.code) · \(occupied.count) من ٤")
                } footer: {
                    Text("تبدأ المباراة عندما يجتمع أربعة لاعبين ويؤكد كل منهم جاهزيته.")
                }
                Section { roomControls(started: room.started) }
            } else {
                Section {
                    TextField("اسمك المستعار", text: $name).textContentType(.nickname)
                } header: {
                    Text("مباراة بلوت مباشرة لأربعة لاعبين")
                } footer: {
                    Text("يظهر اسمك المستعار لأصدقائك في الغرفة.")
                }
                Section("إنشاء غرفة") {
                    Button("أنشئ غرفة وادعُ أصدقاءك") { Task { await model.enter(name: name, code: nil) } }
                }
                Section("الانضمام إلى غرفة") {
                    TextField("رمز الدعوة", text: $code)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("انضم بالرمز") { Task { await model.enter(name: name, code: code) } }
                }
                DisclosureGroup("خصوصية الغرف") {
                    Text("تُرسل الأسماء المستعارة وحركات اللعب إلى خدمة الغرف لإدارة المباراة. الغرف مؤقتة، واللعب المحلي متاح دون اتصال.")
                        .font(.footnote)
                }
            }
            if let error = model.error { Section { Text(error).foregroundStyle(.red) } }
        }
    }

    private func match(_ room: OnlineRoom, game: OnlineGame) -> some View {
        let cardActions = game.hand.compactMap { game.action(for: $0)?.id }
        let otherActions = game.actions.filter { !cardActions.contains($0.id) }
        return ScrollView {
            VStack(spacing: 12) {
                Text("الجولة \(game.round) · الأكلات \(game.completedTricks) من ٨")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(turnLabel(game))
                    .font(.headline).multilineTextAlignment(.center)
                if let error = model.error {
                    Text(error).foregroundStyle(.red).font(.subheadline)
                }
                felt(room: room, game: game)
                if game.phase == "bidding", let upCard = game.upCard {
                    HStack {
                        Text("الورقة المكشوفة")
                        face(id: upCard.id, label: upCard.label)
                    }
                }
                if !otherActions.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(otherActions) { choice in
                            Button(choice.label) { play(choice) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
                if !game.hand.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(!cardActions.isEmpty ? "اضغط ورقة متاحة للعبها" : "أوراقك").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 60), spacing: 8)], spacing: 8) {
                            ForEach(game.hand) { card in
                                if let choice = game.action(for: card) {
                                    Button { play(choice) } label: {
                                        face(id: card.id, label: card.label, playable: true)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityHint("العب هذه الورقة")
                                } else {
                                    face(id: card.id, label: card.label)
                                }
                            }
                        }
                    }
                }
                if let result = game.result {
                    VStack(spacing: 8) {
                        Text("نتيجة الجولة").font(.headline)
                        ForEach(result.teamPoints.keys.sorted(), id: \.self) { team in
                            let names = game.players.filter { $0.teamID == team }.map(\.name).joined(separator: " و ")
                            Text("\(names): \(result.teamPoints[team] ?? 0)")
                        }
                        if room.host {
                            Button("الجولة التالية") { Task { await model.action("next") } }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                }
                if !game.bidding.isEmpty {
                    DisclosureGroup("سجل المزايدة") {
                        ForEach(Array(game.bidding.enumerated()), id: \.offset) { Text($0.element) }
                    }
                }
            }
            .padding(16)
            .adaptiveContentWidth(AppLayout.wideContentWidth)
        }
        .refreshable { await model.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("الغرفة", systemImage: "ellipsis.circle") { roomControls(started: true) }
            }
        }
    }

    private func felt(room: OnlineRoom, game: OnlineGame) -> some View {
        VStack(spacing: 10) {
            seat((room.seat + 2) % 4, game: game)
            HStack(alignment: .top, spacing: 8) {
                seat((room.seat + 1) % 4, game: game)
                VStack(spacing: 4) {
                    Image(systemName: "suit.spade.fill").accessibilityHidden(true)
                    Text("وسط الطاولة").font(.caption)
                }
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity, minHeight: 50)
                seat((room.seat + 3) % 4, game: game)
            }
            seat(room.seat, game: game)
        }
        .padding(12)
        .background(Color(red: 0.04, green: 0.25, blue: 0.19), in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder
    private func seat(_ number: Int, game: OnlineGame) -> some View {
        if let player = game.players.first(where: { $0.seat == number }) {
            let isTurn = game.turnPlayerID == player.id
            VStack(spacing: 4) {
                Label(player.id == game.playerID ? "أنت" : player.name, systemImage: isTurn ? "arrowtriangle.forward.fill" : "person.fill")
                    .font(.caption.bold()).multilineTextAlignment(.center)
                    .accessibilityAddTraits(isTurn ? [.isSelected] : [])
                Text("\(player.count) ورقة").font(.caption2)
                if let played = game.table.first(where: { $0.playerID == player.id }) {
                    face(id: played.id, label: played.label)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(6)
            .background(.white.opacity(isTurn ? 0.2 : 0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private func face(id: String, label: String, playable: Bool = false) -> some View {
        if let card = OnlineCard(id: id, label: label).playingCard {
            PlayingCardFaceView(card: card, isHighlighted: playable, width: 44)
        } else {
            Text(label).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func turnLabel(_ game: OnlineGame) -> String {
        if game.result != nil { return "انتهت الجولة" }
        guard let player = game.players.first(where: { $0.id == game.turnPlayerID }) else {
            return "بانتظار حركة"
        }
        if player.id == game.playerID {
            return game.phase == "bidding" ? "دورك في المزايدة" : "دورك الآن"
        }
        return "الدور على \(player.name)"
    }

    private func play(_ choice: OnlineChoice) {
        Task { await model.action("action", index: choice.id) }
    }

    @ViewBuilder
    private func roomControls(started: Bool) -> some View {
        Button("تحديث") { Task { await model.refresh() } }
        Button("مغادرة الغرفة", role: .destructive) {
            if started {
                confirmLeavingMatch = true
            } else {
                Task { await model.action("leave") }
            }
        }
    }
}
