import SwiftUI
import Combine

struct OnlineSeat: Decodable, Identifiable, Sendable {
    let seat: Int
    let name: String
    let ready: Bool
    var id: Int { seat }
}
struct OnlineCard: Decodable, Identifiable, Sendable { let id: String; let label: String }
struct OnlineChoice: Decodable, Identifiable, Sendable { let id: Int; let label: String }
struct OnlineTableCard: Decodable, Identifiable, Sendable { let id: String; let playerID: String; let label: String }
struct OnlinePlayer: Decodable, Identifiable, Sendable {
    let id: String; let name: String; let seat: Int; let teamID: String; let count: Int
}
struct OnlineScore: Decodable, Sendable { let teamPoints: [String: Int] }
struct OnlineGame: Decodable, Sendable {
    let phase: String; let round: Int; let playerID: String; let players: [OnlinePlayer]
    let hand: [OnlineCard]; let turnPlayerID: String?; let actions: [OnlineChoice]
    let completedTricks: Int; let bidding: [String]; let table: [OnlineTableCard]; let result: OnlineScore?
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
        Form {
            if let room = model.room {
                Section("الغرفة \(room.code)") {
                    ShareLink(item: room.code) { Label("مشاركة رمز الغرفة", systemImage: "square.and.arrow.up") }
                    ForEach(room.players) { player in
                        Text("\(player.seat + 1)  \(player.name.isEmpty ? "مقعد شاغر" : player.name) \(player.ready ? "✓" : "")")
                    }
                    if !room.started {
                        Button("تغيير الجاهزية") { Task { await model.action("ready") } }
                        if room.host { Button("بدء المباراة") { Task { await model.action("start") } } }
                    }
                }
                if let game = room.game {
                    Section("الجولة \(game.round) — الأكلات \(game.completedTricks) من ٨") {
                        if let player = game.players.first(where: { $0.id == game.turnPlayerID }) { Text("الدور: \(player.name)") }
                        ForEach(game.players) { Text("\($0.name): \($0.count) ورقة") }
                        ForEach(Array(game.bidding.enumerated()), id: \.offset) { Text($0.element) }
                    }
                    Section("أوراقك") {
                        ScrollView(.horizontal) {
                            HStack { ForEach(game.hand) { card in Text(card.label).padding(10).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8)) } }
                        }
                    }
                    Section("أوراق الطاولة") {
                        ForEach(game.table) { card in
                            Text("\(game.players.first { $0.id == card.playerID }?.name ?? "لاعب"): \(card.label)")
                        }
                    }
                    if !game.actions.isEmpty {
                        Section("الحركات المتاحة حسب قواعد البلوت") {
                            ForEach(game.actions) { choice in Button(choice.label) { Task { await model.action("action", index: choice.id) } } }
                        }
                    }
                    if let result = game.result {
                        Section("نتيجة الجولة") {
                            ForEach(result.teamPoints.keys.sorted(), id: \.self) { team in
                                let members = game.players.filter { $0.teamID == team }.map(\.name).joined(separator: " و ")
                                Text("\(members): \(result.teamPoints[team] ?? 0)")
                            }
                            if room.host { Button("الجولة التالية") { Task { await model.action("next") } } }
                        }
                    }
                }
                Section {
                    Button("تحديث") { Task { await model.refresh() } }
                    Button("مغادرة الغرفة", role: .destructive) {
                        if room.started {
                            confirmLeavingMatch = true
                        } else {
                            Task { await model.action("leave") }
                        }
                    }
                    Text("مغادرة مباراة جارية تغلق الغرفة للجميع، تبقى جلستك محفوظة في الذاكرة عند انقطاع الشبكة ما دامت هذه الشاشة مفتوحة")
                }
            } else {
                Section("اللعب مع ثلاثة أصدقاء") {
                    TextField("اسم مستعار", text: $name).textContentType(.nickname)
                    Button("إنشاء غرفة خاصة") { Task { await model.enter(name: name, code: nil) } }
                    TextField("رمز الغرفة", text: $code).textInputAutocapitalization(.characters).autocorrectionDisabled()
                    Button("الانضمام إلى غرفة") { Task { await model.enter(name: name, code: code) } }
                }
                Section("الخصوصية") {
                    Text("عند إنشاء غرفة أو الانضمام ترسل الخدمة الاسم المستعار وحركات اللعب إلى الخادم لإدارة المباراة، لا ترسل أوراق خصومك إلى جهازك ولا تستخدم الميكروفون، الغرف مؤقتة وتنتهي بعد الخمول، اللعب المحلي متاح دون اتصال")
                }
            }
            if let error = model.error { Section { Text(error).foregroundStyle(.red) } }
            if model.busy { ProgressView("جارٍ الاتصال") }
        }
        .disabled(model.busy)
        .navigationTitle("بلوت عبر الإنترنت")
        .confirmationDialog("مغادرة المباراة؟", isPresented: $confirmLeavingMatch, titleVisibility: .visible) {
            Button("مغادرة الغرفة", role: .destructive) { Task { await model.action("leave") } }
        } message: {
            Text("ستنتهي المباراة وتُغلق الغرفة لجميع اللاعبين.")
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }
}
