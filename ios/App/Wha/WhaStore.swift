import BraceletCore
import Foundation
import Network
import Security
import SwiftUI
import UIKit

/// The pages reached from "Today".
enum WhaRoute: Hashable {
    case band, streak, recordings, privacy, account, subscription, help, notListening, pairAgain, pairBand, agent, voice, advanced, about
    case moment(Conversation, day: Date)
    case block(RecordingCard, day: Date)
}

/// The onboarding steps.
enum OnboardingStep: Hashable {
    case signUp, signIn, pair, doubleTap, tripleTap, voice, agent, computer, sent
}

enum WhaKeychain {
    private static let service = (Bundle.main.bundleIdentifier ?? "com.example.bracelet") + ".account"

    static func read() -> String? {
        var result: AnyObject?
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnData as String: true]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ token: String?) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        SecItemDelete(query as CFDictionary)
        guard let token else { return }
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// State specific to the interface: account, navigation, today's list, deletions in progress.
@MainActor
final class WhaStore: ObservableObject {
    private enum Keys {
        static let onboarded = "whaOnboarded", email = "whaEmail", name = "whaName", bandName = "whaBandName"
        static let developer = "whaDeveloper", web = "whaSearchWeb", todos = "whaTodosCache", todosDay = "whaTodosDay"
        static let daily = "whaDailyList", dailyDay = "whaDailyDay"
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var action: String?
    }

    /// A deletion that can still be undone.
    struct PendingDeletion {
        var label: String
        var target: DeletionTarget
        /// The keys hidden while the deletion is pending.
        var keys: [String]
        var task: Task<Void, Never>
    }

    static let undoDelay: Duration = .seconds(5)
    /// The phone's account leaves or changes: the upload queues must be emptied.
    static let accountLeft = Notification.Name("whaAccountLeft")

    let source: any ConversationDataSource
    let sender: any MuseSender
    let accounts: AccountClient
    /// Sample data: no network, no keychain.
    let isSample: Bool
    /// Consent and voice print of the open account.
    let voice: VoiceAccount
    private let defaults: UserDefaults
    private let memory: TodoMemory

    // Simple version: the old "Your band" screen no longer exists, whatever path leads to it.
    @Published var path: [WhaRoute] = [] {
        didSet { if WhaSimple.enabled, path.contains(.band) { path.removeAll { $0 == .band } } }
    }
    @Published var onboarding: [OnboardingStep] = []
    @Published private(set) var onboarded: Bool
    @Published private(set) var email: String
    /// Said by the service for this account: opens the hidden Help menu.
    @Published private(set) var developer: Bool
    @Published var name: String { didSet { defaults.set(name, forKey: Keys.name) } }
    @Published var bandName: String { didSet { defaults.set(bandName, forKey: Keys.bandName) } }
    @Published var searchWeb: Bool { didSet { defaults.set(searchWeb, forKey: Keys.web) } }
    @Published private(set) var todos: [Todo] = []
    private var session = UUID().uuidString
    private var leftAt: Date?
    /// The list prepared by the server; nil: overview then conversations.
    @Published private(set) var daily: DailyList?
    /// The server is preparing a new one.
    @Published private(set) var todayUpdating = false
    /// The open card, and the texts corrected before sending.
    @Published private(set) var openTodo: Todo?
    @Published var drafts: [String: String] = [:]
    private var flushingFeedback = false
    @Published private(set) var online = true
    @Published private(set) var toast: Toast?
    @Published private(set) var hiddenConversations: Set<String> = []
    @Published private(set) var recordingsRevision = 0
    private var pending: [String: PendingDeletion] = [:]
    private var undoKey: String?
    private var toastTask: Task<Void, Never>?
    private var dayTasks: [String] = []
    private var dayKey = ""
    private var taskCache: [Int: (stamp: String, tasks: [String])] = [:]
    /// Changes with the account: a reply requested before no longer applies.
    private var epoch = 0
    private let monitor = NWPathMonitor()

    init(source: any ConversationDataSource, sender: any MuseSender, accounts: AccountClient = AccountClient(),
         defaults: UserDefaults = .standard, isSample: Bool = false) {
        self.source = source
        self.sender = sender
        self.accounts = accounts
        self.defaults = defaults
        self.isSample = isSample
        voice = VoiceAccount(isSample: isSample) { defaults.string(forKey: Keys.email) ?? "" }
        memory = TodoMemory(defaults: defaults)
        onboarded = defaults.bool(forKey: Keys.onboarded)
        email = defaults.string(forKey: Keys.email) ?? ""
        developer = defaults.bool(forKey: Keys.developer)
        name = defaults.string(forKey: Keys.name) ?? ""
        bandName = defaults.string(forKey: Keys.bandName) ?? ""
        searchWeb = defaults.bool(forKey: Keys.web)
        dayKey = defaults.string(forKey: Keys.todosDay) ?? ""
        // The last list stays shown offline, on the same day only.
        if dayKey == ParisDay.string(from: source.today) { dayTasks = defaults.stringArray(forKey: Keys.todos) ?? [] }
        if defaults.string(forKey: Keys.dailyDay) == ParisDay.string(from: source.today) {
            daily = defaults.data(forKey: Keys.daily).flatMap { try? JSONDecoder().decode(DailyList.self, from: $0) }
        }
        rebuildTodos()
        if !isSample {
            monitor.pathUpdateHandler = { [weak self] path in
                let up = path.status == .satisfied
                Task { @MainActor in self?.online = up }
            }
            monitor.start(queue: .global(qos: .utility))
        }
    }

    func setSampleOffline() { online = false }

    // MARK: - Account

    var displayName: String { name.isEmpty ? (email.split(separator: "@").first.map { String($0).capitalized } ?? "") : name }

    private var deviceName: String { UIDevice.current.model }

    /// The name given to the band at pairing.
    var bandTitle: String {
        let clean = bandName.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "Your band" : clean
    }


    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// Offline, the service's last reply stays valid.
    func refreshDeveloper() async {
        guard !isSample, let token = WhaKeychain.read(),
              let value = try? await accounts.isDeveloper(token: token), token == WhaKeychain.read() else { return }
        setDeveloper(value)
        JournalAuth.noteDeveloper(value, account: email)
    }

    /// Everything here that comes from the account or is waiting to leave for it. Recorded audio is not touched.
    private func clearAccountData() {
        epoch += 1
        for item in pending.values { item.task.cancel() }
        pending = [:]
        undoKey = nil
        toastTask?.cancel()
        toast = nil
        hiddenConversations = []
        recordingsRevision += 1
        dayKey = ""
        dayTasks = []
        taskCache = [:]
        defaults.removeObject(forKey: Keys.todos)
        defaults.removeObject(forKey: Keys.todosDay)
        defaults.removeObject(forKey: MusePendingSend.defaultKey)
        forgetDaily()
        todayUpdating = false
        TaskFeedbackQueue(defaults: defaults).clear()
        memory.clear()
        rebuildTodos()
        guard !isSample else { return }
        HealthMonitor.shared.reset()
        NotificationCenter.default.post(name: Self.accountLeft, object: nil)
    }

    /// An account other than the previous one: its settings are not the old one's.
    private func clearPreferences() {
        name = ""; bandName = ""
        searchWeb = false
        if !isSample { UserDefaults.standard.removeObject(forKey: TelemetryReporter.consentKey) }
    }

    private func setDeveloper(_ value: Bool) {
        developer = value
        defaults.set(value, forKey: Keys.developer)
    }

    func setSampleDeveloper() { developer = true }

    /// The service sends the install link to the account's address, and only to it.
    /// The open account's subscription; nil: none. The samples choose it with -subscription.
    func membership() async throws -> Membership? {
        if isSample { return try WhaSample.membership() }
        guard !email.isEmpty, let token = WhaKeychain.read() else { return nil }
        return try await accounts.membership(token: token)
    }

    func setMembership(canceled: Bool) async throws -> Membership? {
        if isSample { return try WhaSample.membership(canceled: canceled) }
        guard let token = WhaKeychain.read() else { throw AccountError.wrongCredentials }
        return try await accounts.setMembership(canceled: canceled, token: token)
    }

    func emailDownloadLink() async throws {
        if isSample {
            try await Task.sleep(for: .seconds(0.4))
            #if DEBUG
            if WhaSample.linkFails { throw AccountError.offline }
            #endif
            return
        }
        guard let token = WhaKeychain.read() else { throw AccountError.wrongCredentials }
        try await accounts.emailDownloadLink(token: token)
    }

    /// "Contact us": the message goes to the wha. server; it is only said to be sent if the service confirmed it.
    func sendContact(_ message: String, replyTo: String = "") async throws {
        if isSample {
            try await Task.sleep(for: .seconds(0.4))
            #if DEBUG
            if WhaSample.contactFails { throw AccountError.offline }
            #endif
        } else {
            try await accounts.contact(message: message, email: email.isEmpty ? replyTo : email, token: WhaKeychain.read(),
                                       device: deviceName, app: Self.appVersion)
        }
        show("Message sent")
    }

    func signUp(email: String, password: String, invite: String) async throws {
        let token = isSample ? "sample" : try await accounts.signUp(email: email, password: password, invite: invite, device: deviceName)
        keep(token: token, email: email)
    }

    func signIn(email: String, password: String) async throws {
        let token = isSample ? "sample" : try await accounts.signIn(email: email, password: password, device: deviceName)
        keep(token: token, email: email)
    }

    private func keep(token: String, email: String) {
        let address = AccountClient.normalized(email: email)
        if !isSample && JournalAuth.claim(address) {
            clearAccountData()
            clearPreferences()
        }
        if !isSample { WhaKeychain.write(token) }
        self.email = address
        defaults.set(self.email, forKey: Keys.email)
        setDeveloper(false)
        voice.reload()
        Task { await refreshDeveloper() }
    }

    func finishOnboarding() {
        onboarded = true
        defaults.set(true, forKey: Keys.onboarded)
        onboarding = []
        path = []
    }

    func signOut() async {
        // What was requested still leaves under this account, as long as its token is valid.
        await commitPending()
        await voice.sync()
        await flushFeedback()
        if !isSample, let token = WhaKeychain.read() { try? await accounts.signOut(token: token) }
        leave()
    }

    /// The account is only erased here if the service confirmed it.
    func deleteAccount() async throws {
        // Voice first: the operator's journal is not erased with the account. Without confirmation, nothing is deleted.
        guard await voice.eraseBeforeAccountDeletion() else { throw AccountError.offline }
        if !isSample {
            guard let token = WhaKeychain.read() else { throw AccountError.wrongCredentials }
            try await accounts.deleteAccount(token: token)
        }
        clearPreferences()
        voice.forget(owner: email)
        leave()
    }

    private func leave() {
        // Records who owns what was captured so far, while the email is still there.
        if !isSample { _ = JournalAuth.owners() }
        voice.discard(owner: email)
        clearAccountData()
        if !isSample { WhaKeychain.write(nil) }
        email = ""
        defaults.removeObject(forKey: Keys.email)
        setDeveloper(false)
        voice.reload()
        onboarded = false
        defaults.set(false, forKey: Keys.onboarded)
        path = []
        onboarding = []
    }

    // MARK: - Today's list

    /// The server's list if it has one; otherwise the overview then the conversations.
    func refreshToday() async {
        let today = source.today, asked = epoch
        await flushFeedback()
        let answer = await source.todayList()
        guard asked == epoch else { return }
        switch answer {
        case .list(let list):
            todayUpdating = list.updating
            if list.isGenerated {
                daily = list
                defaults.set(try? JSONEncoder().encode(list), forKey: Keys.daily)
                defaults.set(ParisDay.string(from: today), forKey: Keys.dailyDay)
                rebuildTodos()
                return
            }
        case .missing:
            todayUpdating = false
        case .unreachable:
            todayUpdating = false
            // The last list stays shown, on the same day only.
            if daily != nil, defaults.string(forKey: Keys.dailyDay) == ParisDay.string(from: today) { return }
        }
        if daily != nil {
            forgetDaily()
            rebuildTodos()
        }
        let report = await source.report(on: today)
        guard report.failure == nil, asked == epoch else { return }
        let key = ParisDay.string(from: today)
        var tasks = report.overview.flatMap(\.tasks)
        // The overview is only made overnight: during the day, the tasks are those of the conversations.
        if tasks.isEmpty {
            let found = await conversationTasks(report.conversations)
            guard asked == epoch else { return }
            // A missing detail must not make lines already shown disappear.
            tasks = (found.complete || key != dayKey ? [] : dayTasks) + found.tasks
        }
        var seen: Set<String> = []
        dayKey = key
        dayTasks = tasks.filter { seen.insert($0).inserted }
        defaults.set(dayKey, forKey: Keys.todosDay)
        defaults.set(dayTasks, forKey: Keys.todos)
        rebuildTodos()
    }

    private func conversationTasks(_ conversations: [Conversation]) async -> (tasks: [String], complete: Bool) {
        var tasks: [String] = []
        var complete = true
        let asked = epoch
        for talk in conversations.sorted(by: { $0.start < $1.start }) {
            if let ready = talk.detail { tasks += ready.tasks; continue }
            guard let id = talk.remoteID, talk.hasRemoteDetail else { continue }
            // A conversation that changed is read again; the others are not read every five minutes.
            let stamp = "\(talk.minutes)|\(talk.summary)"
            if let known = taskCache[id], known.stamp == stamp { tasks += known.tasks; continue }
            do {
                let detail = try await source.detail(id: id)
                guard asked == epoch else { return ([], false) }
                taskCache[id] = (stamp, detail.tasks)
                tasks += detail.tasks
            } catch {
                complete = false
                tasks += taskCache[id]?.tasks ?? []
            }
        }
        return (tasks, complete)
    }

    private func forgetDaily() {
        daily = nil
        openTodo = nil
        drafts = [:]
        defaults.removeObject(forKey: Keys.daily)
        defaults.removeObject(forKey: Keys.dailyDay)
    }

    private func rebuildTodos() {
        let hidden = memory.hidden
        var list = daily.map { Todo.list($0, hidden: hidden) } ?? Todo.list(day: dayKey, tasks: dayTasks, hidden: hidden)
        // A rebuilt list does not remove the card being corrected.
        if let open = openTodo, !hidden.contains(open.id), !list.contains(where: { $0.id == open.id }) {
            let place = todos.firstIndex { $0.id == open.id } ?? list.count
            list.insert(open, at: min(place, list.count))
        }
        // An action already shown another day does not come back.
        let day = ParisDay.string(from: source.today)
        list = list.filter { $0.id == openTodo?.id || todoMemory.isFresh($0.text, day) }
        todos = Array(list.prefix(3))  // three at most: the list is never scrolled
    }

    private var questionMemory: SeenMemory { SeenMemory(defaults: defaults, key: "whaSeenQuestions") }
    private var todoMemory: SeenMemory { SeenMemory(defaults: defaults, key: "whaSeenTodos") }

    /// Three questions not yet asked, nor shown in a past session.
    var suggestions: [String] {
        let all = daily?.questions(or: TodayView.suggestions) ?? TodayView.suggestions
        return Array(all.filter { questionMemory.isFresh($0, session) }.prefix(3))
    }

    func noteSuggestionsShown() { questionMemory.show(suggestions, session) }
    func noteTodosShown() { todoMemory.show(todos.map(\.text), ParisDay.string(from: source.today)) }

    func used(suggestion: String) {
        questionMemory.use(suggestion)
        objectWillChange.send()
    }

    /// A session: a launch, or a return after 30 minutes out of the app.
    func appLeft() { leftAt = Date() }
    func appReturned() {
        guard let leftAt, Date().timeIntervalSince(leftAt) > 30 * 60 else { return }
        session = UUID().uuidString
        rebuildTodos()
        objectWillChange.send()
    }

    func open(_ todo: Todo?) {
        openTodo = todo
        rebuildTodos()
    }

    /// The text as shown and as it will leave.
    func text(of todo: Todo) -> String { drafts[todo.id] ?? todo.text }

    private func settle(_ todo: Todo) {
        memory.hide(todo.id)
        drafts[todo.id] = nil
        if openTodo?.id == todo.id { openTodo = nil }
        rebuildTodos()
    }

    /// The server learns what was sent or dismissed; offline, the feedback waits.
    private func report(_ todo: Todo, _ action: TaskFeedback.Action, text: String) {
        guard let id = todo.serverID else { return }
        TaskFeedbackQueue(defaults: defaults).add(TaskFeedback(id: id, action: action, text: text))
        Task { await flushFeedback() }
    }

    func flushFeedback() async {
        guard !flushingFeedback else { return }
        flushingFeedback = true
        defer { flushingFeedback = false }
        let source = source
        await TaskFeedbackQueue(defaults: defaults).flush { await source.sendFeedback($0) }
    }

    func skip(_ todo: Todo) {
        let final = MusePendingSend.request(from: text(of: todo))
        report(todo, .dismissed, text: final.isEmpty ? todo.text : final)
        settle(todo)
    }

    /// ↗: the task only leaves the list if the server confirmed reception.
    func send(_ todo: Todo) async {
        let asked = epoch
        let final = MusePendingSend.request(from: text(of: todo))
        if await sendText(final), asked == epoch {
            report(todo, .sent, text: final)
            settle(todo)
        }
    }

    @discardableResult
    func sendText(_ text: String) async -> Bool {
        let request = String(MusePendingSend.request(from: text).prefix(MusePendingSend.maximumLength / 2))
        guard !request.isEmpty else { return false }
        let queue = MusePendingSend(defaults: defaults)
        let id = queue.clientID(for: request)
        let asked = epoch
        do {
            try await sender.send(clientID: id, request: request)
            guard asked == epoch else { return false }
            queue.confirm(id)
            show("Sent to your agent")
            return true
        } catch let error as MuseSendFailure where error.status == 403 {
            // Nothing is sent again by itself: as long as no agent is linked, the answer would be the same.
            show("No agent is connected to your account.", for: .seconds(4))
            return false
        } catch {
            show(online ? "Not sent. Try again." : "Not sent: no internet.")
            return false
        }
    }

    // MARK: - Messages

    func show(_ text: String, action: String? = nil, for duration: Duration = .seconds(2.4)) {
        let value = Toast(text: text, action: action)
        toast = value
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled, self?.toast == value { self?.toast = nil }
        }
    }

    // MARK: - Deletions

    /// The row disappears at once; the server is only called after the undo delay.
    func delete(_ conversation: Conversation) {
        guard let target = conversation.deletionTarget else { return }
        schedule(key: conversation.rowKey, hide: [conversation.rowKey], label: conversation.title, target: target)
    }

    /// A whole card: its block, or its conversations.
    func delete(_ card: RecordingCard) {
        guard let target = card.target else { return }
        let count = card.conversations.count
        let label = count == 1 ? card.conversations[0].title : count > 1 ? "\(count) conversations" : "Block"
        schedule(key: card.key, hide: [card.key] + card.conversations.map(\.rowKey), label: label, target: target)
    }

    private func schedule(key: String, hide: [String], label: String, target: DeletionTarget) {
        guard pending[key] == nil else { return }
        hiddenConversations.formUnion(hide)
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.undoDelay)
            if !Task.isCancelled { await self?.commit(key) }
        }
        pending[key] = PendingDeletion(label: label, target: target, keys: hide, task: task)
        undoKey = key
        show("\(label) deleted", action: "Undo", for: Self.undoDelay)
    }

    func undoDelete() {
        guard let key = undoKey, let item = pending.removeValue(forKey: key) else { return }
        item.task.cancel()
        hiddenConversations.subtract(item.keys)
        toast = nil
        undoKey = nil
    }

    /// The app goes to the background: what was waiting is sent now.
    func flushDeletions() {
        for key in Array(pending.keys) {
            pending[key]?.task.cancel()
            Task { await commit(key) }
        }
    }

    private func commitPending() async {
        for key in Array(pending.keys) {
            pending[key]?.task.cancel()
            await commit(key)
        }
    }

    private func commit(_ key: String) async {
        guard let item = pending.removeValue(forKey: key) else { return }
        if undoKey == key { undoKey = nil; toast = nil }
        let asked = epoch
        do {
            _ = try await source.delete(item.target)
            recordingsRevision += 1
        } catch {
            guard asked == epoch else { return }
            hiddenConversations.subtract(item.keys)
            show("Not deleted: \(item.label)")
        }
    }

    /// Removes a single day's conversations from the journal (batches of 500). Pending deletions
    /// go first; stops at the first error.
    /// - Returns: the number of conversations removed.
    @discardableResult
    func deleteDay(_ day: Date, ids: [Int]) async throws -> Int {
        await commitPending()
        var count = 0
        for batch in DeletionTarget.batches(ids: ids) { count += try await source.delete(batch) }
        if ParisDay.string(from: day) == ParisDay.string(from: source.today) {
            dayTasks = []
            forgetDaily()
            defaults.removeObject(forKey: Keys.todos)
            rebuildTodos()
        }
        recordingsRevision += 1
        return count
    }
}
