import Foundation
import PiSwiftAI
import PokiCore
import SwiftUI

struct TaskMemoryUse: Equatable, Codable {
    struct Note: Equatable, Codable {
        var id: String
        var updatedAtSeconds: Int64
    }

    var notes: [Note]
    var skills: [String]
}

/// One thing in the conversation, in the order it is drawn.
struct ChatEntry: Identifiable, Equatable, Codable {
    enum Kind: Equatable, Codable {
        /// "Today 9:41 AM" above a conversation.
        case time(Date)
        case you(String, delivered: Bool)
        case poki(String)
        /// The steps of a task, in one Poki bubble.
        case plan([PlanStep])
        /// One grey line, centred: waiting for, or the result of, an approval.
        case note(ChatNote)
        /// An outside agent's own look or do, as one grey line (`ok` nil while it runs).
        case step(String, ok: Bool?)
        /// An outside agent's request to Poki (`ask_poki`), on the requester's side.
        case request(String, from: String)
        /// A question from the chat's model (ask_user), with its options while it waits.
        case question(ChatQuestion)
        /// The owner's answer to a question: drawn as their message, but never read as a request or a
        /// yes to a step (`ownerContext` leaves it out), since the model wrote what it answers.
        case answer(String)
        /// Poki's browser, where a task began using it: above the answer the task gives. The live page
        /// while it is this conversation's page in use, then the site it showed.
        case browser(BrowserVisit)
        /// A finished task's choices in their app's look (finish_task's card).
        case card(ResultCard)
    }
    let id: UUID
    var kind: Kind
    var at: Date = Date()
    /// A task's short name from the model ("Text Mom"), on its plan entry. Absent in conversations
    /// saved before it existed and when the model gave none: the card then shows what was asked.
    var title: String?
    /// How a task ended, on its plan entry, for the folded card's second line: the app it was in,
    /// when it ended and how many steps the model had planned. Absent while it runs and in
    /// conversations saved before these existed: the card then counts the steps, as it did.
    var app: String?
    var ended: Date?
    var total: Int?
    var stopped: Bool?
    var resultSummary: String?
    var interrupted: Bool?
    var saveFailed: Bool?
    var failed: Bool?
    var memoryUse: TaskMemoryUse?
    /// How the model said the whole task ended (finish_task's success), on its plan entry. Nil when it
    /// never said, and in conversations saved before this existed: the card then reads the steps.
    var succeeded: Bool?
    /// The small pictures of the photos and PDFs sent with your message (`ChatAttachment.thumbnail`).
    var attachments: [Data]?
    var textDocuments: [ChatTextDocument]?
    var continuationChoices: [String]?
    var continuedTask: String?
    var countedScrollRequestID: UUID?
    /// The item you selected on a result card; nil while it is the one Poki suggested.
    var chosen: String?
    init(_ kind: Kind) { id = UUID(); self.kind = kind }
    /// A voice transcript is rebuilt from its lines as the call progresses.
    /// Reuse the line's identity so earlier messages keep their search targets.
    init(_ kind: Kind, id: UUID) { self.id = id; self.kind = kind }

    /// The same delimited owner request for the model, consent evidence and task routing.
    var requestText: String {
        let caption: String
        switch kind { case .you(let text, _), .request(let text, _): caption = text; default: return "" }
        return ([caption] + (textDocuments ?? []).map(\.modelText)).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Browser visits belong to the request around this card, including after restoring a conversation.
    static func taskUsedBrowser(in entries: [ChatEntry], at index: Int) -> Bool {
        func isRequest(_ entry: ChatEntry) -> Bool {
            switch entry.kind { case .you, .request: true; default: false }
        }
        let start = entries[..<index].lastIndex(where: isRequest) ?? entries.startIndex
        let end = entries[(index + 1)...].firstIndex(where: isRequest) ?? entries.endIndex
        return entries[start..<end].contains { if case .browser = $0.kind { true } else { false } }
    }

    var isPoki: Bool { switch kind { case .poki, .plan, .card, .question: true; default: false } }
}

/// A question the chat's model asked the owner with ask_user: one sentence, two or three options (the
/// suggested one first), and how it ended. The model wrote all of it, so it never goes on an approval
/// card and answers nothing an approval asks.
struct ChatQuestion: Equatable, Codable {
    enum State: String, Codable { case asking, answered, stopped }
    struct Option: Equatable, Codable {
        var label: String
        /// The app the option is to use, as the model named it (a bundle ID or a name): its icon leads
        /// the option when Poki has one.
        var app: String?
        /// One emoji leading an option that is not an app, when the model gave one.
        var emoji: String?
    }
    var id: String
    var text: String
    var options: [Option]
    /// The first option is the one the model suggests.
    var suggested: Bool
    /// The owner may type an answer of their own.
    var other: Bool
    var state: State = .asking
    /// Bundle IDs returned by `find_app` during the same task that authorized an option's app icon.
    var foundApps: [String]? = nil

    /// ask_user's arguments, or nil when they are not one question with two or three labelled options.
    init?(id: String, arguments args: [String: Any]) {
        guard let text = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let list = args["options"] as? [[String: Any]], (2...3).contains(list.count) else { return nil }
        var options: [Option] = []
        var pick: Int?
        for item in list {
            guard let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
            let app = (item["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            options.append(Option(label: label, app: app?.isEmpty == false ? app : nil, emoji: Self.emoji(item["emoji"])))
            if item["recommended"] as? Bool == true, pick == nil { pick = options.count - 1 }
        }
        if let pick { options.insert(options.remove(at: pick), at: 0) }
        self.id = id
        self.text = text
        self.options = options
        suggested = pick != nil
        other = args["allow_other"] as? Bool ?? true
    }

    init(id: String, text: String, options: [Option], suggested: Bool, other: Bool = true, state: State = .asking, foundApps: [String]? = nil) {
        self.id = id; self.text = text; self.options = options; self.suggested = suggested; self.other = other; self.state = state; self.foundApps = foundApps
    }

    /// True when the question or any option asks the owner for a password, passcode, PIN,
    /// verification or one-time code, payment card number, or account credentials.
    var requestsSecretOrCredential: Bool {
        Self.requestsSecretOrCredential(text) || options.contains { Self.requestsSecretOrCredential($0.label) }
    }

    static func requestsSecretOrCredential(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return secretPromptPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    private static let secretPromptPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(
            pattern: #"\b(?:password|passcode|passphrase|secret\s+key|private\s+key|api\s+key|access\s+token|seed\s+phrase|recovery\s+phrase|social\s+security|ssn)\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\b(?:card\s+number|credit\s+card\s+number|debit\s+card\s+number|bank\s+account(?:\s+number)?|account\s+number|routing\s+number|account\s+credentials?|login\s+credentials?)\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\b(?:otp|2fa|mfa|totp|cvv|cvc)\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\b(?:verification|verify|security|auth(?:entication)?|login|sign[- ]?in|sms|text|email|one[- ]?time|2fa|mfa|totp|confirmation|recovery|backup|pass|access|secret|pin|unlock)\s+codes?\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\b\d+\s*-?\s*digit\s+(?:code|pin|passcode|number)\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\bcode\s+(?:you\s+(?:just\s+)?(?:got|received)|sent\s+to|from\s+(?:sms|text|email|authenticator))\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"\bpin\s*(?:code|number)\b|\b(?:enter|type|give|provide|share|send|input|your|the|unlock|lock|screen|atm|sim|bank|card|\d+\s*-?\s*digit)\s+pin\b"#,
            options: [.caseInsensitive]
        ),
        try! NSRegularExpression(
            pattern: #"验证码|驗證碼|校验码|校驗碼|动态码|動態碼|短信码|簡訊碼|安全码|安全碼|确认码|確認碼|授权码|授權碼|恢复码|恢復碼|备用码|備用碼|一次性.{0,4}(?:码|碼)|(?:\d|四|六)\s*位(?:验证|驗證|安全|动态|動態|短信|簡訊)?(?:码|碼|密码|密碼)|密码|密碼|口令|密钥|密鑰|私钥|私鑰|助记词|助記詞|银行卡|銀行卡|信用卡号|信用卡號|储蓄卡号|儲蓄卡號|卡号|卡號|身份证号|身份證號|银行账号|銀行帳號|银行账户|銀行帳戶|账户号|帳戶號|(?:输入|填|提供|告诉我|发给我|輸入|告訴我|發給我).{0,6}(?:账号|帳號|账户|帳戶)"#
        ),
    ]

    /// Resolves an option's app icon only when its own label names that app or `find_app` returned it
    /// in the same task, preventing a model from attaching an unrelated app icon to arbitrary text.
    @MainActor
    static func trustedApp(for option: Option, foundApps: Set<String> = []) -> String? {
        let labelApps = AppIconStore.bundleIDs(namedIn: option.label)
        let allowedFromLabel = Set(labelApps.map { $0.lowercased() })
        let allowedFromFind = Set(foundApps.map { $0.lowercased() })
        if let named = option.app, let id = AppIconStore.bundleID(named) {
            let key = id.lowercased()
            if allowedFromLabel.contains(key) || allowedFromFind.contains(key) {
                return id
            }
        }
        return labelApps.count == 1 ? labelApps[0] : nil
    }

    /// Drops any model-supplied option app ID that is neither named in that option's label nor
    /// returned by `find_app` during this task, and records matched `find_app` IDs for rendering.
    @MainActor
    func sanitizingApps(allowedFromFindApp found: Set<String>) -> ChatQuestion {
        var sanitized = self
        var trustedFound: [String] = []
        let allowedFind = Set(found.map { $0.lowercased() })
        sanitized.options = options.map { option in
            var copy = option
            if let named = option.app, let id = AppIconStore.bundleID(named) {
                let key = id.lowercased()
                let labelApps = Set(AppIconStore.bundleIDs(namedIn: option.label).map { $0.lowercased() })
                if labelApps.contains(key) {
                    copy.app = id
                } else if allowedFind.contains(key) {
                    copy.app = id
                    if !trustedFound.contains(id) { trustedFound.append(id) }
                } else {
                    copy.app = nil
                }
            } else {
                copy.app = nil
            }
            return copy
        }
        sanitized.foundApps = trustedFound.isEmpty ? nil : trustedFound
        return sanitized
    }

    /// One emoji as the option's icon; anything else (words, several emoji, a digit) is dropped.
    static func emoji(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), text.count == 1,
              let character = text.first else { return nil }
        let scalars = character.unicodeScalars
        let isEmoji = scalars.contains { $0.properties.isEmojiPresentation }
            || (scalars.first?.properties.isEmoji == true && scalars.contains { $0.value == 0xFE0F })
        return isEmoji ? text : nil
    }
}

struct PlanStep: Identifiable, Equatable, Codable {
    enum State: String, Equatable, Codable { case current, waiting, done, failed }
    let id: UUID
    var text: String
    var state: State
    init(_ text: String, state: State = .current) { id = UUID(); self.text = text; self.state = state }

    /// The step at `index` failed and a later step was done: the task went another way past it (a
    /// skill that was not there, then the app opened directly), so it is not where the task failed.
    static func recovered(_ steps: [PlanStep], at index: Int) -> Bool {
        guard steps.indices.contains(index), steps[index].state == .failed else { return false }
        return steps[(index + 1)...].contains { $0.state == .done }
    }
}

enum ChatNote: Equatable, Codable {
    case waiting
    case approved(Date)
    case declined
    case expired
    case problem(String)
    /// The auto-classifier (testing): the chat model is deciding, or decided, with its reason.
    case modelChecking
    case modelApproved(String)
    case modelDeclined(String)
    /// An approval with what was asked and how it was answered, drawn as a card.
    case approval(ApprovalNote)
}

/// What Poki's browser showed in a task, for its card once the live page is no longer this card's.
struct BrowserVisit: Equatable, Codable {
    var host = ""
    var title = ""
}

/// One approval in the chat: the step, why it needed an answer, who answered and what they said.
struct ApprovalNote: Equatable, Codable {
    enum State: String, Codable { case asking, allowed, refused, expired }
    var id: String
    var summary: String
    var app: String
    /// PokiCore's reason for asking: `sending a message ("send")`.
    var why: String
    /// The auto-classifier answers; false when the owner does.
    var byModel: Bool
    var state: State
    /// The model's reason, when it answered.
    var reason = ""
    /// A refusal the owner can lift by saying yes in the chat (With Message Reply).
    var reply = false
    var answered: Date?
    /// An answer from Screen History: what its card shows (SensesShareCard).
    var history: SensesShare? = nil
}

/// The chat: the owner's messages, Poki's answers and the steps it takes, and the model loop that runs
/// on this iPhone with the owner's own key (ESP-174). Its prompt and tools are the Mac Poki Agent's
/// (`Harness`): PokiCore's `look` and `do`, with the same approval rules as an agent on a computer, and
/// the agent's `report_plan` and `finish_task`, which drive the plan bubble.
@MainActor
@Observable
final class ChatModel {
    @ObservationIgnored private(set) var entriesRevision: UInt64 = 0
    private(set) var entries: [ChatEntry] = [] {
        didSet {
            entriesRevision &+= 1
            persist()
        }
    }
    /// The browser card that shows the live page: the one this conversation's latest browsing task added.
    private(set) var liveBrowser: UUID?
    private(set) var running = false
    /// The model has the turn: nothing from it yet since the owner's message or the last tool answer
    /// (the chat shows the typing bubble).
    private(set) var awaitingModel = false
    /// This conversation in the Sessions list.
    private(set) var sessionID = UUID().uuidString.lowercased()
    /// An in-app chat, or a task an outside agent handed to Poki (`ask_poki`).
    let kind: SavedSession.Kind
    /// The agent that handed the task over, for `.handoff`.
    let requester: String?
    /// The tool calls of this conversation, for "save a routine from this session" (SessionStore.record).
    private(set) var calls: [CallRecord] = []
    /// Told when a task ends, with its calls and finish_task's verdict.
    static var afterTask: (@MainActor (TaskRecord) -> Void)?
    /// A board's sample conversation, for screenshots.
    let isSample = UserDefaults.standard.string(forKey: "pokiChat") != nil
    private let app: AppModel
    private let store: SessionStore
    private let localization: AppLocalization
    /// The model's side of the conversation: pi's loop (ESP-177), or for Anthropic and OpenAI with
    /// `-chatEngine direct`, the provider's own API in its own form.
    private var loop: PiLoop?
    /// For the log's line at the end of each task: when it began, the tool calls, finish_task's verdict.
    private var taskStart = Date()
    private var toolCalls = 0
    private var taskCalls: [CallRecord] = []
    private var taskResult: TaskResult?
    private var messageScroll: MessageScroll?
    private var countedScrollReplyQuestion: String?
    private var pendingCountedScroll: (requestID: UUID, progress: MessageScroll)?
    private var messageScreen: PokiCore.NumberedScreen?
    private var messagePane: String?

    private var offeredMemories: [MemoryNote] = []
    private var pendingMemoryWrites: [(write: TaskMemoryWrite, skillName: String?)] = []
    /// The task under way as the owner asked it.
    private var taskText = ""
    private var taskRequestID: UUID?
    private var client: ModelClient?
    private var restoredSession: SavedSession?
    /// Read against the switches as they stand when a prompt is built, so a toggle in an open session applies.
    private var restoredContext: String? { restoredSession?.modelContext }
    /// The plan the model published with report_plan; the bubble shows its steps up to the current one.
    private var modelPlan: [String]?

    /// The app this task is for (`TaskApps`), for its card and its conversation's row. A task that has
    /// opened or acted in no app has none: its card never shows the app the task before it ended in.
    private(set) var taskApp: String?
    /// What the task under way opened and acted in, and what it was asked, for `taskApp`.
    private var taskApps = TaskApps()
    /// Bundle IDs returned by `find_app` during the current task, allowed as option app icons.
    private var taskFoundApps: Set<String> = []
    private var taskRequest = ""
    private enum ToolRoute { case app, web }
    private var toolRoute: ToolRoute?
    private var usesSplitView = false
    private var splitViewSession: String?
    var isRunningInSplitView: Bool { running && usesSplitView }
    private var hasSplitViewRead = false
    private var lastSplitViewSide: String?
    private var lastSplitViewLayout: String?
    private(set) var waitingForSplitView = false
    private var expectedSplitViewApps: Set<String>?
    /// The whole plan the model published, for the task card's steps still to come.
    var planSteps: [String]? { modelPlan }
    private var task: Task<Void, Never>?
    private var stopAsked = false
    /// Counts tasks. Stop moves it on, so what a stopped task still does while its last step ends is
    /// not written into the chat or over the next task.
    private var runToken = 0
    /// The question the task under way waits on (ask_user), and the model's call that waits with it.
    private(set) var waitingQuestion: ChatQuestion?
    private var questionAnswer: CheckedContinuation<(text: String, picked: Bool)?, Never>?
    /// The task under way may ask the owner (ask_user): its prompt names the tool and the model has it.
    private var taskAsks = false
    private var secretQuestionRefusals = 0
    /// The plan bubble of the task under way.
    private var planID: UUID?
    private var noteID: UUID?
    /// The result card of the task under way, which a second finish_task replaces.
    private var cardID: UUID?

    /// A ceiling for a runaway model's quota use. On an unchanged screen, PiLoop stops after
    /// `stallSteps` identical calls or `stallPairs` repetitions of a call pair. Waiting for the owner
    /// or runner startup resets that history, but does not remove this ceiling.
    static let maxTurns = 500

    init(app: AppModel, kind: SavedSession.Kind = .poki, requester: String? = nil, sessionID: String? = nil,
         store: SessionStore? = nil, localization: AppLocalization = .shared) {
        let store = store ?? .shared
        self.app = app
        self.store = store
        self.localization = localization
        if let sessionID { self.sessionID = sessionID }
        self.kind = kind
        self.requester = requester
        app.addShellObserver { [weak self] event in self?.observe(event) }
        app.addApprovalObserver { [weak self] id in self?.waitsForOwner(id) }
        if kind == .handoff { return }
        app.addApprovalModeObserver { [weak self] in self?.approvalsChanged() }
        app.addStopAskingObserver { [weak self] in self?.approvalsStopped() }
        // A live voice conversation is part of this chat: what was said and done stays in its history.
        if requester == nil { app.voice.onConversationEnded = { [weak self] lines, started in self?.appendVoice(lines, started: started) } }
        if let scene = UserDefaults.standard.string(forKey: "pokiChat") { loadSample(scene); return }
        // The last in-app conversation comes back at launch, as in Messages.
        if store.isInitialReady {
            if let last = store.latestPoki(), Date().timeIntervalSince(last.updated) < 12 * 3600 {
                restore(last)
            } else {
                greet()
            }
        } else {
            greet()
            store.whenInitialReady { [weak self] in
                self?.restoreLatestIfUntouched()
            }
        }
    }

    private var userChoseConversation = false
    private(set) var hasDraft = false

    func setDraftActivity(_ active: Bool) {
        hasDraft = active
    }

    private var hasUserMessages: Bool {
        entries.contains {
            if case .you = $0.kind { return true }
            if case .request = $0.kind { return true }
            return false
        }
    }

    private func restoreLatestIfUntouched() {
        guard !running, !isSample, kind == .poki, !userChoseConversation, !hasDraft, !hasUserMessages else { return }
        guard let last = store.latestPoki(), Date().timeIntervalSince(last.updated) < 12 * 3600 else { return }
        restore(last)
    }

    private var greeting: [ChatEntry] {
        [ChatEntry(.time(Date())),
         ChatEntry(.poki(localization.text(LocalizedStringResource("Hi, I’m Poki. Tell me what to do on this iPhone.")))),
         ChatEntry(.poki(app.asksBeforeSensitiveSteps ? localization.text(LocalizedStringResource("I’ll ask before anything you can’t undo."))
                         : localization.text(ApprovalCopy.neverAskGreeting)))]
    }

    private var greetingIDs: [UUID] = []

    private func greet() {
        entries = greeting
        greetingIDs = entries.map(\.id)
    }

    /// Only the untouched, in-memory introduction is UI copy. Saved/user/model messages stay as
    /// written; changing language must not replace a conversation or its entries' identities.
    func languageChanged() {
        guard !running, !isSample, !greetingIDs.isEmpty, entries.map(\.id) == greetingIDs else { return }
        let translated = greeting
        for index in entries.indices.dropFirst() { entries[index].kind = translated[index].kind }
    }


    /// Asking was turned on or off: a conversation that holds only the greeting says what holds now.
    private func approvalsChanged() {
        guard !running, !isSample, !entries.contains(where: { if case .you = $0.kind { return true }; if case .request = $0.kind { return true }; return false }) else { return }
        greet()
    }

    /// Don’t Ask Again turned approvals off: one line in the chat, with the way back.
    private func approvalsStopped() {
        guard !isSample else { return }
        add(.poki(AppLocalization.text(LocalizedStringResource("Approvals are off. Turn them back on in [Settings › Approvals](poki://approvals)."))))
    }

    /// A live voice conversation that just ended, into this chat's history (and its saved session).
    func appendVoice(_ lines: [VoiceLine], started: Date) {
        entries.append(contentsOf: SessionStore.entries(voice: lines, started: started))
    }

    func newConversation() {
        userChoseConversation = true
        stop()
        if isDemo { entries = [ChatEntry(.time(Date()))] + greeting.dropFirst(); return }
        loop = nil
        client = nil
        restoredSession = nil
        pendingCountedScroll = nil
        calls = []
        planID = nil; noteID = nil; cardID = nil; modelPlan = nil
        sessionID = UUID().uuidString.lowercased()
        greet()
    }

    /// The conversation `id` left the list, archived or deleted, maybe while its task still runs and a
    /// reply is on the way. When it is this chat's, the task stops, nothing more is written into the
    /// conversation (not the Stopped line, not a reply that comes in late), and a new one starts.
    func conversationLeft(_ id: String) {
        guard id == sessionID else { return }
        leavingRemoved = true
        defer { leavingRemoved = false }
        newConversation()
    }

    /// Set while `conversationLeft` ends a removed conversation, so its last lines do not save it back.
    private var leavingRemoved = false
    private var preservingArchiveForClarification = false

    private func applyRestoredSession(_ session: SavedSession) {
        userChoseConversation = true
        loop = nil
        client = nil
        pendingCountedScroll = nil
        planID = nil; noteID = nil; cardID = nil; modelPlan = nil
        sessionID = session.id
        calls = session.calls
        restoredSession = session
        entries = session.entries.isEmpty ? greeting : session.entries
    }

    /// Opens a saved in-app conversation again. The words come back; the model starts with what is on
    /// screen as context only from the next message on (pi's messages are not kept on disk).
    func restore(_ session: SavedSession) {
        guard session.kind == .poki, !running else { return }
        applyRestoredSession(session)
    }

    /// The conversation as the Sessions list keeps it. Greeting-only conversations are not saved.
    private func persist() {
        guard !isSample, !leavingRemoved, hasUserMessages else { return }
        store.save(chat: self, preservingArchive: preservingArchiveForClarification)
    }

    var savedCalls: [CallRecord] { calls }

    /// The first thing asked, for the Sessions row.
    var title: String {
        for entry in entries {
            switch entry.kind {
            case .you(let text, _), .request(let text, _): return text
            default: continue
            }
        }
        return AppLocalization.text(LocalizedStringResource("New conversation"))
    }

    // MARK: Sending

    func send(_ text: String, inSplitView: Bool = false) {
        // Words typed while a question waits are the owner's own answer to it.
        if waitingQuestion != nil { answer(text, picked: false); return }
        send(text, again: false, inSplitView: inSplitView)
    }

    /// A task Voice dictation sends: Voice waits for the task's end to speak the reply, and nobody looks
    /// at the chat to answer a question, so the model gets neither ask_user nor the prompt that asks.
    func send(spoken text: String) {
        send(text, again: false, asking: false)
    }

    var countedScrollQuestion: UUID? {
        guard kind == .poki, let last = entries.last, case .poki = last.kind,
              last.countedScrollRequestID != nil else { return nil }
        return last.id
    }

    static var attachmentsNotAllowedWithAnswerMessage: String {
        AppLocalization.text(LocalizedStringResource("Attachments can’t be sent with an answer."))
    }

    /// A message with photos or PDFs from the plus menu: the model reads their pictures with the words.
    /// The words may be left out.
    func send(_ text: String, attachments: [ChatAttachment], replyingTo: UUID? = nil) {
        if waitingQuestion != nil {
            if !attachments.isEmpty {
                add(.note(.problem(Self.attachmentsNotAllowedWithAnswerMessage)))
                return
            }
            answer(text, picked: false)
            return
        }
        lastImages = attachments.flatMap(\.images)
        let documents = attachments.compactMap { attachment in
            attachment.textContent.map { ChatTextDocument(name: attachment.label, content: $0) }
        }
        send(text, again: false, thumbnails: attachments.filter { !$0.thumbnail.isEmpty }.map(\.thumbnail),
             documents: documents, chooseWorkspace: true, replyingTo: replyingTo)
    }

    /// The last message again, after a problem (the Retry button under it).
    func retry() {
        guard !running, let last = entries.last(where: { if case .you = $0.kind { return true }; return false }), case .you(let text, _) = last.kind else { return }
        while let tail = entries.last, case .note(.problem) = tail.kind { entries.removeLast() }
        send(text, again: true, documents: last.textDocuments ?? [], inSplitView: usesSplitView && expectedSplitViewApps == nil, chooseWorkspace: true)
    }

    /// The conversation ended on a problem the owner can try again.
    var canRetry: Bool {
        guard !running, let tail = entries.last, case .note(.problem) = tail.kind else { return false }
        return entries.contains { if case .you = $0.kind { return true }; return false }
    }

    /// What the model reads when the owner sent pictures without words.
    private static let picturesOnly = "(The owner sent the attached pictures without a message.)"
    /// The pictures of the owner's last message, sent again with it by Try Again.
    private var lastImages: [Data] = []

    /// Keep captions and file contents separate until the approval context is packed.
    var ownerContext: [ApprovalClassifier.ContextTurn] {
        entries.suffix(30).compactMap { entry in
            switch entry.kind {
            case .you(let text, _):
                .init(text: "Owner: \(text)", documents: entry.textDocuments ?? [])
            case .request(let text, let from):
                .init(text: "Request from \(from): \(text)", documents: entry.textDocuments ?? [])
            case .poki(let text):
                .init(text: "Assistant: \(String(text.prefix(400)))")
            default: nil
            }
        }
    }

    private struct PreparedSend {
        enum Engine {
            case direct(ModelClient, String, [MemoryNote])
            case pi(Model)
        }
        let text: String
        let you: ChatEntry
        let message: String
        let runSession: String
        let provider: ModelProvider
        let model: String
        let continuation: String?
        let countedScroll: MessageScroll?
        let isRetry: Bool
        let inSplitView: Bool
        let asking: Bool
        let images: [Data]
        let namedApps: [String]
        let engine: Engine
    }

    private func send(_ text: String, again: Bool, thumbnails: [Data] = [], documents: [ChatTextDocument] = [],
                      inSplitView: Bool = false, chooseWorkspace: Bool = false, replyingTo: UUID? = nil,
                      asking: Bool = true) {
        if let message = app.signer.installMessage {
            add(.note(.problem(message)))
            return
        }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Pictures may go without words, and Try Again sends them again.
        guard !text.isEmpty || !documents.isEmpty || !thumbnails.isEmpty || (again && !lastImages.isEmpty), !running else { return }
        if isDemo { playDemo(text); return }
        // Another conversation (an outside agent's hand-off) is working the phone: one task at a time.
        if kind == .poki, let busy = ChatModel.delegatedBusy {
            var entry = ChatEntry(.you(text, delivered: false))
            if !documents.isEmpty { entry.textDocuments = documents }
            entries.append(entry)
            add(.note(.problem(AppLocalization.text(LocalizedStringResource("Poki is working on a task for \(busy). Try again when it’s done.")))))
            return
        }
        let isContinuation = replyingTo == nil && kind == .poki && thumbnails.isEmpty && lastImages.isEmpty
            && (ChatContinuation.mayNeedSavedSessions(text) || entries.last?.continuationChoices != nil)
        if kind == .poki, !store.isInitialReady || (isContinuation && !store.isLoaded) {
            running = true
            awaitingModel = !app.hasVisibleDuoCompanion
            stopAsked = false
            runToken += 1
            let token = runToken
            let previous = task
            let capturedImages = lastImages
            task = Task { [weak self] in
                await previous?.value
                guard let self, !Task.isCancelled, self.runToken == token else { return }
                if !self.store.isInitialReady {
                    await self.store.waitUntilInitialReady()
                    guard !Task.isCancelled, self.runToken == token else { return }
                    if !again, !self.userChoseConversation, !self.hasUserMessages,
                       let last = self.store.latestPoki(), Date().timeIntervalSince(last.updated) < 12 * 3600 {
                        self.applyRestoredSession(last)
                    }
                }
                if isContinuation, !self.store.isLoaded {
                    await self.store.waitUntilLoaded()
                    guard !Task.isCancelled, self.runToken == token else { return }
                }
                self.lastImages = capturedImages
                guard let prepared = self.prepareSend(text, again: again, thumbnails: thumbnails, documents: documents,
                                                      inSplitView: inSplitView, chooseWorkspace: chooseWorkspace,
                                                      replyingTo: replyingTo, asking: asking) else {
                    self.running = false
                    self.awaitingModel = false
                    return
                }
                await self.executePreparedSend(prepared, token: token)
            }
            return
        }
        guard let prepared = prepareSend(text, again: again, thumbnails: thumbnails, documents: documents,
                                         inSplitView: inSplitView, chooseWorkspace: chooseWorkspace,
                                         replyingTo: replyingTo, asking: asking) else { return }
        running = true
        awaitingModel = !app.hasVisibleDuoCompanion
        stopAsked = false
        runToken += 1
        let token = runToken
        let previous = task
        task = Task { [weak self] in
            // A stopped task may still be ending its last step: this one starts after it.
            await previous?.value
            guard let self, self.runToken == token else { return }
            await self.executePreparedSend(prepared, token: token)
        }
    }

    /// The model may ask the owner (ask_user) in the in-app chat only: an outside agent's task waits for
    /// its end and has nobody to answer. A task from Voice dictation does not ask either (`taskAsks`).
    private var asks: Bool { kind == .poki }

    private func expireAskingQuestions() {
        var expired = false
        for i in entries.indices {
            guard case .question(var question) = entries[i].kind, question.state == .asking else { continue }
            question.state = .stopped
            entries[i].kind = .question(question)
            expired = true
        }
        if expired { QuestionNotice.cancel() }
    }

    private func prepareSend(_ text: String, again: Bool, thumbnails: [Data], documents: [ChatTextDocument],
                             inSplitView: Bool, chooseWorkspace: Bool, replyingTo: UUID?,
                             asking: Bool = true) -> PreparedSend? {
        expireAskingQuestions()
        let replyRequestID = replyingTo.flatMap { $0 == countedScrollQuestion ? entries.last?.countedScrollRequestID : nil }
        let previousRequest = again ? entries.last(where: { if case .you = $0.kind { true } else { false } }) : nil
        var resumedTask = previousRequest?.countedScrollRequestID == nil ? previousRequest?.continuedTask : nil
        if !again, replyRequestID == nil, kind == .poki, thumbnails.isEmpty, lastImages.isEmpty {
            switch ChatContinuation.resolve(text, current: sessionID, choices: entries.last?.continuationChoices,
                                            sessions: store.sessions) {
            case .newTask: break
            case .resume(let session):
                resumedTask = session.continuationTask
                if session.id != sessionID { applyRestoredSession(session) }
            case .clarify(let sessions):
                // Recording a clarification must not make an archived task eligible to resume.
                preservingArchiveForClarification = true
                defer { preservingArchiveForClarification = false }
                entries.append(ChatEntry(.you(text, delivered: true)))
                let question = AppLocalization.text(LocalizedStringResource("Which task would you like to continue?"))
                let explanation: String
                if sessions.isEmpty {
                    explanation = AppLocalization.text(LocalizedStringResource("I couldn't find a matching task. Tell me what you wanted to do and where it stopped."))
                } else {
                    explanation = AppLocalization.text(LocalizedStringResource("Here are your recent tasks. Reply with a number or the task's name."))
                }
                let options = sessions.enumerated().map {
                    "\($0.offset + 1). \(String(($0.element.continuationTask ?? $0.element.title).prefix(160)))"
                }.joined(separator: "\n")
                var reply = ChatEntry(.poki([question, explanation, options].filter { !$0.isEmpty }.joined(separator: "\n\n")))
                reply.continuationChoices = sessions.map(\.id)
                entries.append(reply)
                return nil
            }
        }
        let answeredID = again ? previousRequest?.countedScrollRequestID : replyRequestID
        let answeredRequest = entries.first { $0.id == answeredID }
        let linkedTask: String?
        var countedScrollRequestID: UUID?
        var countedScroll: MessageScroll?
        let continuation: String?
        if let resumedTask {
            countedScroll = MessageScroll(request: resumedTask)
            linkedTask = resumedTask
            continuation = "The owner selected this saved task to resume: \(resumedTask). Recheck the current screen and continue from the saved progress; do not substitute a task from long-term memory."
        } else if let answeredRequest, case .you(let requestedText, _) = answeredRequest.kind {
            linkedTask = requestedText
            countedScrollRequestID = answeredRequest.id
            if let pendingCountedScroll, pendingCountedScroll.requestID == answeredRequest.id {
                countedScroll = pendingCountedScroll.progress
                countedScroll?.rereadAfterReply()
            } else {
                countedScroll = MessageScroll(request: requestedText)
            }
            continuation = "The owner's latest message answers your question about this task: \(requestedText). Recheck the current screen before continuing. Verify the requested count before completing it."
        } else {
            countedScroll = MessageScroll(request: text)
            linkedTask = nil
            continuation = nil
        }
        // A pause of half an hour or more gets its own time line, as in Messages.
        if !again, let lastAt = entries.last?.at, Date().timeIntervalSince(lastAt) > 1800 { entries.append(ChatEntry(.time(Date()))) }
        var entry = ChatEntry(kind == .handoff ? .request(text, from: requester ?? "") : .you(text, delivered: false))
        entry.continuedTask = linkedTask
        entry.countedScrollRequestID = countedScrollRequestID
        if !thumbnails.isEmpty { entry.attachments = thumbnails }
        else if let previousRequest { entry.attachments = previousRequest.attachments }
        else { lastImages = [] }
        if !documents.isEmpty { entry.textDocuments = documents }
        entries.append(entry)
        let you = entry
        let message = you.requestText
        usesSplitView = inSplitView
        splitViewSession = inSplitView ? UUID().uuidString : nil
        expectedSplitViewApps = nil
        hasSplitViewRead = false
        lastSplitViewSide = nil
        lastSplitViewLayout = nil
        waitingForSplitView = false
        if kind == .poki { Haptics.sent() }
        let provider = ModelKeys.selectedProvider
        let key = ModelKeys.key(provider)
        let available = provider.signsIn ? ChatGPTAccount.signedIn : key != nil || provider == .custom && ModelKeys.hasUsableKey
        // POKI_LOCAL_CHAT: a chosen local model needs no key and no account.
        // Loading is lazy: the client loads (or downloads) on its first turn, so this
        // must not wait for `ready`.
        let localReady = LocalChatPick.current != nil
        guard localReady || (provider.wired && available) else {
            add(.poki(provider.signsIn ? AppLocalization.text(LocalizedStringResource("Sign in to ChatGPT first. Open Settings, then Models."))
                                       : AppLocalization.text(LocalizedStringResource("Add a model key first. Open Settings, then Models."))))
            return nil
        }
        let runSession = sessionID
        let model = ModelKeys.selectedModel
        // The first message names the chat: a few words from the chat's own model, in the background.
        if kind == .poki, !again, entries.filter({ if case .you = $0.kind { return true }; return false }).count == 1,
           let piModel = provider.piModel(model) {
            let id = sessionID
            let store = self.store
            Task { if let name = await SessionNamer.name(for: message, provider: provider, model: piModel, sessionID: id) { store.setAutoName(id, name) } }
        }
        planID = nil; noteID = nil; cardID = nil; modelPlan = nil
        taskRequestID = you.id
        taskApp = nil
        taskApps = TaskApps(); taskRequest = linkedTask ?? text; toolRoute = nil
        let taskAsks = asks && asking && !inSplitView
        self.taskAsks = taskAsks
        secretQuestionRefusals = 0
        let images = lastImages
        let namedApps = chooseWorkspace && kind == .poki && app.canPlanSplitView
            ? AppIconStore.bundleIDs(namedIn: text) : []
        // POKI_LOCAL_CHAT: the model runs in this process. No key, no request, no URLSession.
        if let local = LocalChatPick.current {
            let context = Harness.taskInstructions(for: taskRequest,
                                                   asking: taskAsks,
                                                   includeMemoryAttribution: !SkillStore.shared.notes.isEmpty,
                                                   includeCountedScroll: countedScroll != nil,
                                                   includeCountedScrollReply: kind == .poki && countedScroll != nil)
            let localInstructions = [context.text, restoredContext, continuation].compactMap { $0 }.joined(separator: "\n\n")
            if client?.signature != "local/\(local.id)" { client = LocalModelClient() }
            if let client {
                return PreparedSend(text: text, you: you, message: message, runSession: runSession,
                                    provider: .custom, model: local.id,
                                    continuation: continuation, countedScroll: countedScroll, isRetry: again,
                                    inSplitView: inSplitView, asking: taskAsks, images: images, namedApps: namedApps,
                                    engine: .direct(client, localInstructions, context.notes))
            }
        }
        if !inSplitView, namedApps.count < 2, Self.direct, provider == .anthropic || provider == .openai, let key {
            let context = Harness.taskInstructions(for: taskRequest,
                                                   asking: taskAsks,
                                                   includeMemoryAttribution: !SkillStore.shared.notes.isEmpty,
                                                   includeCountedScroll: countedScroll != nil,
                                                   includeCountedScrollReply: kind == .poki && countedScroll != nil)
            let instructions = [context.text, restoredContext, continuation].compactMap { $0 }.joined(separator: "\n\n")
            // Another model starts a new conversation on the model's side; the chat on screen stays.
            if client?.signature != "\(provider.rawValue)/\(model)" {
                client = provider == .openai ? OpenAIClient(key: key, model: model) : AnthropicClient(key: key, model: model)
            }
            guard let client else { return nil }
            return PreparedSend(text: text, you: you, message: message, runSession: runSession, provider: provider, model: model,
                                continuation: continuation, countedScroll: countedScroll, isRetry: again,
                                inSplitView: inSplitView, asking: taskAsks, images: images, namedApps: namedApps,
                                engine: .direct(client, instructions, context.notes))
        }
        guard let piModel = provider.piModel(model) else {
            add(.note(.problem(AppLocalization.text(LocalizedStringResource("pi has no model \(model) for \(provider.name).")))))
            return nil
        }
        return PreparedSend(text: text, you: you, message: message, runSession: runSession, provider: provider, model: model,
                            continuation: continuation, countedScroll: countedScroll, isRetry: again,
                            inSplitView: inSplitView, asking: taskAsks, images: images, namedApps: namedApps,
                            engine: .pi(piModel))
    }

    private func showCountedScrollQuestion(replyingTo id: UUID) -> String? {
        guard let text = countedScrollReplyQuestion, let messageScroll,
              let request = entries.last(where: { $0.id == id }) else { return nil }
        let original = request.countedScrollRequestID ?? id
        pendingCountedScroll = (original, messageScroll)
        var question = ChatEntry(.poki(text))
        question.countedScrollRequestID = original
        if running { Haptics.received() }
        entries.append(question)
        return text
    }

    private func executePreparedSend(_ prepared: PreparedSend, token: Int) async {
        await PhoneOperationCancellation.$automation.withValue(app.host.automationCancellation) {
            await executePreparedSendInAutomationScope(prepared, token: token)
        }
    }

    private func executePreparedSendInAutomationScope(_ prepared: PreparedSend, token: Int) async {
        persist()
        store.flush(sessionID: sessionID)
        let localTask = "\(prepared.runSession)#\(token)"
        switch prepared.engine {
        case .direct(let client, let instructions, let notes):
            let captureTaskID = await began("direct", prepared.provider, prepared.model, task: prepared.text, countedScroll: prepared.countedScroll, isRetry: prepared.isRetry)
            defer { app.chatCaptureTaskEnded(captureTaskID) }
            guard runToken == token, !Task.isCancelled else { app.finishTask(switching: false, localTask: localTask); return }
            offeredMemories = notes
            taskAsks = prepared.asking
            awaitingModel = true
            client.say(prepared.message)
            taskResultCardMode = Harness.resultCardMode(for: taskRequest, rendersCards: kind == .poki)
            let completed = await run(client, instructions: instructions, delivered: prepared.you.id, token: token)
            let current = runToken == token
            finishTaskSaves(completed: completed, stopped: stopAsked || countedScrollReplyQuestion != nil, token: token)
            if current { finishPlan(stopped: stopAsked) }
            // The direct engine does not say when its task ends: the quiet wait finishes the run.
            if !current || app.drivesDuoCompanion { app.finishTask(switching: current && !stopAsked, localTask: localTask) } else {
                app.chatReleasesRun()
                app.clearTaskScreenshots(localTask: localTask)
            }
            logEnd("direct", outcome: nil, session: prepared.runSession, text: prepared.text, stopped: !current)
            if current { running = false; awaitingModel = false }
        case .pi(let piModel):
            let timing = ChatStepTiming(session: prepared.runSession, task: prepared.you.id)
            timing.record("task_start", "engine=pi")
            var pair: [String] = []
            if !prepared.inSplitView, prepared.namedApps.count >= 2 {
                let plannedAt = ContinuousClock.now
                let plannerTiming = ChatStepTiming(session: prepared.runSession, task: prepared.you.id, flow: "workspace")
                let choice = await chooseSplitView(text: prepared.text, apps: prepared.namedApps, provider: prepared.provider, model: piModel,
                                                   sessionID: prepared.runSession, timing: plannerTiming)
                guard runToken == token else { return }
                AppLog.shared.add("chat", "workspace planning took \(plannedAt.duration(to: .now))")
                switch choice {
                case .split(let apps):
                    pair = apps
                    usesSplitView = true
                    splitViewSession = UUID().uuidString
                    expectedSplitViewApps = Set(apps)
                    AppLog.shared.add("chat", "workspace planning selected Split View")
                case .normal:
                    AppLog.shared.add("chat", "workspace planning selected normal chat")
                case .failed(let words):
                    AppLog.shared.add("chat", "workspace planning failed before any phone action")
                    add(.note(.problem(words)))
                    running = false
                    awaitingModel = false
                    lastOutcome = .failed(words)
                    return
                }
            }
            let splitSession = splitViewSession
            let captureTaskID = await began("pi", prepared.provider, prepared.model, task: prepared.text,
                        countedScroll: prepared.countedScroll, isRetry: prepared.isRetry, splitViewSession: splitSession)
            defer { app.chatCaptureTaskEnded(captureTaskID) }
            guard runToken == token, !Task.isCancelled else { app.finishTask(switching: false, localTask: localTask); return }
            awaitingModel = true
            if let splitSession, pair.count == 2 {
                phoneStepUnderWay = true
                let preparation = await openSplitViewPair(pair, session: splitSession, token: token)
                phoneStepUnderWay = false
                guard runToken == token, preparation == .confirmed else {
                    let declined = preparation == .authorizationDeclined || preparation == .manualUnlockRequired
                    await app.finishSplitViewTask(localSession: splitSession, pairConfirmed: false, authorizationDeclined: declined) {
                        self.runToken != token || Task.isCancelled
                    }
                    if runToken == token {
                        let outcome: PiLoop.Outcome
                        switch preparation {
                        case .manualUnlockRequired: outcome = .manualUnlockRequired
                        case .authorizationDeclined: outcome = .authorizationDeclined
                        default: outcome = .failed(Self.splitViewSetupMessage(pair[0], pair[1]))
                        }
                        ended(outcome, delivered: prepared.you.id)
                        logEnd("pi", outcome: outcome, session: prepared.runSession, text: prepared.text, stopped: declined)
                        running = false
                        awaitingModel = false
                        lastOutcome = outcome
                    }
                    return
                }
                AppLog.shared.add("chat", "workspace planning confirmed the requested Split View apps")
            }
            let loop = modelLoop(provider: prepared.provider, model: piModel, inSplitView: splitSession != nil, sessionID: prepared.runSession)
            let taskPrompt = prepared.continuation == nil ? prepared.message : taskRequest
            let includeMemoryAttribution = !SkillStore.shared.notes.isEmpty
            let includeCountedScroll = prepared.countedScroll != nil
            let includeCountedScrollReply = kind == .poki && includeCountedScroll
            let includeAskUser = prepared.asking && splitSession == nil
            taskAsks = includeAskUser
            let rendersCards = kind == .poki
            let resultCardMode = Harness.resultCardMode(for: taskPrompt, rendersCards: rendersCards)
            taskResultCardMode = resultCardMode
            let context = Harness.taskInstructions(for: taskPrompt,
                                                   inSplitView: splitSession != nil,
                                                   asking: includeAskUser,
                                                   includeMemoryAttribution: includeMemoryAttribution,
                                                   includeCountedScroll: includeCountedScroll,
                                                   includeCountedScrollReply: includeCountedScrollReply)
            offeredMemories = context.notes
            // Connectors: the accounts used automatically and those the message mentions with @.
            let mentioned = ConnectorTools.mentioned(in: prepared.message)
            await ConnectorTools.prepare(mentioned)
            loop.connectorTools = splitSession != nil ? [] : ConnectorTools.tools(mentioned: mentioned) { [weak self] connector, summary, always in
                await self?.app.clearConnectorStep(connector: connector, summary: summary, always: always) ?? false
            }
            let instructions = [context.text, restoredContext, prepared.continuation,
                                Harness.connectorInstructions(loop.connectorTools.isEmpty ? [] : MCPConnectors.shared.connected.map(\.name))].compactMap { $0 }.joined(separator: "\n\n")
            let outcome = await loop.run(prepared.message.isEmpty ? Self.picturesOnly : prepared.message,
                                         images: prepared.images, instructions: instructions, maxTurns: Self.maxTurns,
                                         includeMemoryAttribution: includeMemoryAttribution,
                                         includeCountedScroll: includeCountedScroll,
                                         includeCountedScrollReply: includeCountedScrollReply,
                                         includeAskUser: includeAskUser,
                                         rendersCards: rendersCards,
                                         resultCardMode: resultCardMode,
                                         timing: timing) { [weak self] text in
                guard let self, self.runToken == token else { return }
                self.markDelivered(prepared.you.id)
                self.awaitingModel = false
                if self.messageScroll == nil { self.add(.poki(text)) }
            }
            if let splitSession {
                await app.finishSplitViewTask(localSession: splitSession, authorizationDeclined: outcome == .authorizationDeclined || outcome == .manualUnlockRequired) {
                    self.runToken != token || Task.isCancelled || outcome == .stopped
                }
            }
            let current = runToken == token
            if current { _ = finishMessageScroll(outcome) }
            finishTaskSaves(completed: outcome == .done,
                            stopped: outcome == .stopped || outcome == .authorizationDeclined || outcome == .manualUnlockRequired || outcome == .waitingForReply,
                            token: token)
            if current { ended(outcome, delivered: prepared.you.id, localTask: localTask) }
            else if splitSession == nil { app.finishTask(switching: false, localTask: localTask) }
            else { app.clearTaskScreenshots(localTask: localTask) }
            logEnd("pi", outcome: outcome, session: prepared.runSession, text: prepared.text, stopped: !current || outcome == .authorizationDeclined || outcome == .manualUnlockRequired)
            guard current else { return }
            running = false
            awaitingModel = false
            lastOutcome = outcome
        }
    }

    private enum WorkspaceChoice { case split([String]), normal, failed(String) }

    private enum PairCheck { case confirmed, unavailable, differentPair, stopped, authorizationDeclined, manualUnlockRequired }

    private func phoneSetupInterruption(_ answer: PokiCore.ToolAnswer) -> PairCheck? {
        if answer.automationAuthorizationDeclined { return .authorizationDeclined }
        if answer.manualUnlockRequired { return .manualUnlockRequired }
        return nil
    }

    private func openSplitViewPair(_ pair: [String], session: String, token: Int) async -> PairCheck {
        guard await app.reserveSplitViewWorkspace(session: session), !Task.isCancelled else { return .unavailable }
        let currentTask = task
        let background = UIApplication.shared.beginBackgroundTask(withName: "Open Poki Split View") { currentTask?.cancel() }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        let expected = Set(pair)
        // Opening one member can restore an existing pair. Anchor a new workspace with the
        // destination, then open the source beside it, preserving the destination's last window.
        let anchor = pair[1]
        let source = pair[0]
        if let reason = phoneSetupInterruption(await activateForSplitView(anchor, session: session)) { return reason }
        let initial = await confirmSplitViewPair(expected, session: session, token: token, seconds: 12)
        switch initial {
        case .confirmed, .stopped, .authorizationDeclined, .manualUnlockRequired: return initial
        case .unavailable, .differentPair: break
        }
        guard runToken == token, !Task.isCancelled, let target = KnownApps.find(anchor) else { return .unavailable }
        guard await app.clearSplitViewPaneForSetup(session: session), runToken == token, !Task.isCancelled else { return .unavailable }
        AppLog.shared.add("chat", "opening the requested apps through the system Split View menu")
        if let reason = phoneSetupInterruption(await activateForSplitView("com.apple.springboard", session: session)) { return reason }
        do {
            guard try await selectLauncherItem([target.english, target.simplified, target.traditional], menu: false, session: session) else { return .unavailable }
            guard try await selectLauncherItem(["Open in Split View", "以分屏浏览打开", "以分割顯示方式打開", "以分割顯示打開"], menu: true, session: session) else { return .unavailable }
            try await Task.sleep(for: .seconds(1))
        } catch { return .unavailable }
        guard runToken == token, !Task.isCancelled else { return .stopped }
        if let reason = phoneSetupInterruption(await activateForSplitView(source, session: session)) { return reason }
        return await confirmSplitViewPair(expected, session: session, token: token, seconds: 35)
    }

    private func activateForSplitView(_ bundle: String, session: String) async -> PokiCore.ToolAnswer {
        let request: JSON = ["actions": [["launch": .string(bundle)]]]
        return await app.runTool("do", arguments: request.serialized(), localSession: session)
    }

    private func selectLauncherItem(_ labels: [String], menu: Bool, session: String) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            try Task.checkCancellation()
            do {
                if try await app.openSplitViewLauncherItem(labels: labels, menu: menu, session: session) { return true }
            } catch let error as RunnerError where error.delivery == .notSent && error.message.contains("nothing lands late") {
                // The earlier system activation is still draining. This step sent no input.
            }
            try await Task.sleep(for: .milliseconds(550))
        } while ContinuousClock.now < deadline
        return false
    }

    private func confirmSplitViewPair(_ pair: Set<String>, session: String, token: Int, seconds: Int) async -> PairCheck {
        let deadline = ContinuousClock.now + .seconds(seconds)
        var pane = "left"
        while runToken == token, !Task.isCancelled, ContinuousClock.now < deadline {
            let read = await app.runTool("look", arguments: "{\"pane\":\"\(pane)\"}", localSession: session, expectedApps: pair)
            if let reason = phoneSetupInterruption(read) { return reason }
            if read.text.contains("screen: locked") { return .stopped }
            if read.text.contains("do not match the planned Split View pair") { return .differentPair }
            // Keep the initial layout so a rotation before the model's first read also triggers recovery.
            if !read.isError, read.jpeg != nil, let observed = read.splitView {
                lastSplitViewSide = observed.side
                lastSplitViewLayout = observed.layout
                return .confirmed
            }
            // Either pane verifies both app identities. Try the other if the first cannot be read.
            pane = pane == "left" ? "right" : "left"
            try? await Task.sleep(for: .seconds(1))
        }
        return Task.isCancelled || runToken != token ? .stopped : .unavailable
    }

    private func chooseSplitView(text: String, apps: [String], provider: ModelProvider, model: Model,
                                 sessionID: String, timing: ChatStepTiming) async -> WorkspaceChoice {
        let names = apps.enumerated().map { "\($0.offset + 1). \(AppIconStore.name($0.element) ?? $0.element)" }.joined(separator: "\n")
        let instructions = "Choose whether two candidate iPhone apps should work side by side for the owner's request. A word may describe an item and just happen to match an app name (for example 写一封邮件 can describe a message, or 照片 can mean an image in Safari). Select only the two apps actually requested. For a side-by-side task such as dragging, comparing, or transferring between two apps, output SPLIT followed by their two numbers separated by spaces, source first if there is a source. Otherwise output NORMAL. Output only that line."
        let planner = PiLoop(provider: provider, model: model, sessionID: sessionID, tools: []) { _ in
            PokiCore.ToolAnswer(text: "Planning only.", jpeg: nil, isError: true)
        }
        var answer = ""
        let outcome = await withTaskCancellationHandler {
            await planner.run("Apps: \(names)\nRequest: \(text)", instructions: instructions, maxTurns: 1, timing: timing) { answer += $0 }
        } onCancel: {
            Task { @MainActor in planner.stop() }
        }
        if case .failed(let words) = outcome { return .failed(words) }
        let words = answer.split(whereSeparator: \.isWhitespace)
        if outcome == .done {
            if words == ["NORMAL"] { return .normal }
            if words.count == 3, words[0] == "SPLIT", let first = Int(words[1]), let second = Int(words[2]),
               first != second, (1...apps.count).contains(first), (1...apps.count).contains(second) {
                return .split([apps[first - 1], apps[second - 1]])
            }
        }
        return .failed(Self.splitViewPlanningMessage)
    }

    static func splitViewSetupMessage(_ source: String, _ destination: String) -> String {
        let sourceName = AppName.display(source) ?? source
        let destinationName = AppName.display(destination) ?? destination
        return AppLocalization.text(LocalizedStringResource("Open \(sourceName) and \(destinationName) together on the unfolded iPhone, then return to Poki and retry. Pair them with the divider to open them together next time."))
    }

    static var splitViewPlanningMessage: String {
        AppLocalization.text(LocalizedStringResource("Poki couldn't determine whether to use Split View. Try sending the task again."))
    }

    private func modelLoop(provider: ModelProvider, model: Model, inSplitView: Bool, sessionID: String) -> PiLoop {
        let changedWorkspace = loop.map { $0.inSplitView != inSplitView } ?? false
        if let loop, loop.provider == provider, loop.model.id == model.id,
           loop.model.baseUrl == model.baseUrl, loop.model.provider == model.provider, loop.model.api == model.api,
           loop.model.reasoning == model.reasoning, loop.hasCurrentCustomBackups, loop.sessionID == sessionID,
           !changedWorkspace { return loop }
        // A different workspace starts without old screen evidence.
        let next = PiLoop(provider: provider, model: model, sessionID: sessionID,
                          tools: Harness.toolSpecs(inSplitView: inSplitView, includeScreenHistory: true,
                                                   includeMemoryAttribution: true,
                                                   includeAskUser: asks && !inSplitView,
                                                   resultCardMode: .all),
                          inSplitView: inSplitView, carrying: changedWorkspace ? [] : loop?.messages ?? []) { [weak self] call in
            guard let self else { return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true) }
            return await self.perform(call)
        }
        loop = next
        return next
    }

    /// Every provider runs on pi. `-chatEngine direct` sends Anthropic and OpenAI through their own APIs
    /// instead; that code goes once the phone acceptance with the owner's OpenAI key has passed on pi.
    private static var direct: Bool { UserDefaults.standard.string(forKey: "chatEngine") == "direct" }

    private var captureTaskID = UUID()

    private func began(_ engine: String, _ provider: ModelProvider, _ model: String, task: String,
                       countedScroll: MessageScroll?, isRetry: Bool, splitViewSession: String? = nil) async -> UUID {
        let taskID = UUID()
        captureTaskID = taskID
        taskStart = Date(); toolCalls = 0; taskResult = nil; taskText = task
        countedScrollReplyQuestion = nil
        pendingCountedScroll = nil
        messageScroll = countedScroll
        messageScreen = nil
        messagePane = nil
        taskCalls.removeAll()
        taskFoundApps.removeAll()
        offeredMemories.removeAll()
        pendingMemoryWrites.removeAll()
        taskResultCardMode = .all
        if isRetry { _ = taskCardIndex(create: true) }
        // Split View needs both apps before the first model tool runs.
        if splitViewSession != nil { app.prepareForTask() }
        await app.chatTaskBegan(splitViewSession: splitViewSession)
        // find_app and the task's icons see the phone's current apps.
        InstalledApps.shared.refreshSoon()
        AppLog.shared.add("chat", "task started: \(engine), \(provider.rawValue)/\(model)")
        return taskID
    }

    private func finishTaskSaves(completed: Bool, stopped: Bool, token: Int) {
        guard runToken == token else { return }
        defer {
            pendingMemoryWrites.removeAll()
            offeredMemories.removeAll()
        }
        guard !Task.isCancelled else { return }
        let saveFailed = completed && !stopped && taskResult?.success == true && saveTaskMemory(token: token)
        guard let index = taskCardIndex(create: saveFailed) else { return }
        if saveFailed { entries[index].saveFailed = true }
        else if !stopped, !completed || taskResult?.success == false {
            entries[index].failed = true
        }
    }

    private func taskCardIndex(create: Bool) -> Int? {
        if let planID, let index = entries.firstIndex(where: { $0.id == planID }) { return index }
        guard create, let taskRequestID, let request = entries.firstIndex(where: { $0.id == taskRequestID }) else { return nil }
        var card = ChatEntry(.plan([]))
        card.at = taskStart
        planID = card.id
        entries.insert(card, at: request + 1)
        return request + 1
    }

    private func recordMemoryUse(_ ids: [String], skill: String? = nil) {
        guard !ids.isEmpty || skill != nil else { return }
        var reported = Set(ids.prefix(20))
        let notes = offeredMemories.reversed().compactMap { note -> TaskMemoryUse.Note? in
            guard reported.remove(note.id) != nil else { return nil }
            return TaskMemoryUse.Note(id: note.id, updatedAtSeconds: Int64((note.edited ?? note.at).timeIntervalSince1970))
        }
        guard !notes.isEmpty || skill != nil, let index = taskCardIndex(create: true) else { return }
        let previous = entries[index].memoryUse
        var use = previous ?? TaskMemoryUse(notes: [], skills: [])
        for note in notes {
            if let index = use.notes.firstIndex(where: { $0.id == note.id }) { use.notes[index] = note }
            else { use.notes.append(note) }
        }
        if let skill, !use.skills.contains(skill) { use.skills.append(skill) }
        guard use != previous else { return }
        entries[index].memoryUse = use
        store.flush(sessionID: sessionID)
    }

    private struct ActionMemory {
        var direct: [String] = []
        var steps: [Int: [String]] = [:]
    }

    private static func takeActionMemory(from action: inout [String: Any], fallback: [String]) -> ActionMemory {
        let direct = action.removeValue(forKey: "used_memory_ids") as? [String] ?? fallback
        if action["run"] != nil {
            guard var run = action["run"] as? [String: Any] else { return ActionMemory() }
            let ids = run.removeValue(forKey: "step_memory_ids") as? [String: [String]] ?? [:]
            action["run"] = run
            var steps: [Int: [String]] = [:]
            for (key, notes) in ids {
                guard let number = Int(key), number > 0, String(number) == key else { continue }
                steps[number - 1] = notes
            }
            return ActionMemory(steps: steps)
        }
        guard let path = action["path"] else { return ActionMemory(direct: direct) }
        var options = path as? [String: Any]
        guard var steps = (options?["steps"] ?? path) as? [[String: Any]] else { return ActionMemory() }
        var ids: [Int: [String]] = [:]
        for index in steps.indices {
            ids[index] = steps[index].removeValue(forKey: "used_memory_ids") as? [String]
        }
        if options != nil {
            options?["steps"] = steps
            action["path"] = options
        } else {
            action["path"] = steps
        }
        return ActionMemory(steps: ids)
    }

    private func saveTaskMemory(token: Int) -> Bool {
        guard !pendingMemoryWrites.isEmpty, var result = taskResult else { return false }
        let unsaved = app.saveTaskMemories(pendingMemoryWrites.map(\.write), conversation: sessionID, task: "\(sessionID)#\(token)")
        guard !unsaved.isEmpty else { return false }
        let failures = unsaved.map { index in
            if let name = pendingMemoryWrites[index].skillName {
                return AppLocalization.text(LocalizedStringResource("Couldn’t save the skill “\(name)”."))
            }
            return AppLocalization.text(LocalizedStringResource("Couldn’t save that memory."))
        }
        let notice = failures.joined(separator: "\n")
        add(.poki(notice))
        let requiredSaveFailed = unsaved.contains { !pendingMemoryWrites[$0].write.optional }
        if requiredSaveFailed {
            result.success = false
            result.summary = notice
            taskResult = result
        }
        return requiredSaveFailed
    }

    private func logEnd(_ engine: String, outcome: PiLoop.Outcome?, session: String, text: String, stopped: Bool) {
        let stopAsked = stopped || self.stopAsked
        let seconds = String(format: "%.1f", Date().timeIntervalSince(taskStart))
        let verdict = taskResult.map { $0.success ? "success" : "failure" } ?? "not called"
        let ending = outcome.map { if case .failed = $0 { "failed" } else { "\($0)" } } ?? (stopAsked ? "stopped" : "ended")
        AppLog.shared.add("chat", "task ended: \(engine), \(ending) after \(seconds) s, \(toolCalls) tool calls, finish_task \(verdict)")
        let record = TaskRecord(session: session, task: text, calls: taskCalls, result: taskResult,
                                seconds: Date().timeIntervalSince(taskStart))
        Self.afterTask?(record)
        if !isSample {
            ChatDebugLog.add(ChatDebugLog.entry(model: "\(engine), \(ModelKeys.selectedProvider.rawValue)/\(ModelKeys.selectedModel)",
                                                named: AppIconStore.bundleIDs(namedIn: record.task), calls: record.calls,
                                                finished: taskResult?.success, seconds: record.seconds))
        }
        store.taskEnded(session, success: taskResult?.success, stopped: stopAsked)
        if kind == .poki, taskResult?.success == true { Haptics.done() }
    }

    private var lastOutcome: PiLoop.Outcome?

    /// Runs a task an outside agent handed over (`ask_poki`) and answers with Poki's last words, how the
    /// task ended, and finish_task's summary and answer.
    func runDelegated(_ task: String) async -> (text: String, success: Bool?) {
        if let message = app.signer.installMessage { return (message, false) }
        guard !Task.isCancelled else { return ("Poki's task was cancelled.", false) }
        guard !running, ChatModel.delegatedBusy == nil else { return ("Poki is already running a task.", false) }
        ChatModel.delegatedBusy = requester ?? AppLocalization.text(LocalizedStringResource("an agent"))
        defer { ChatModel.delegatedBusy = nil }
        lastOutcome = nil
        send(task)
        if running, let started = self.task {
            let token = runToken
            await withTaskCancellationHandler {
                await started.value
            } onCancel: {
                Task { @MainActor in
                    guard self.runToken == token, self.running else { return }
                    self.stop()
                }
            }
            if Task.isCancelled {
                return ("Stopped. Poki's task was cancelled.", false)
            }
        }
        let replies = entries.compactMap { entry -> String? in if case .poki(let text) = entry.kind { return text }; return nil }
        var lines: [String] = []
        if let taskResult {
            lines.append("result: \(taskResult.success ? "done" : "not done"): \(taskResult.summary)")
            if let answer = taskResult.answerLine { lines.append(answer) }
        }
        if let last = replies.last { lines.append("Poki said: \(last)") }
        if case .failed(let why)? = lastOutcome { lines.append("error: \(why)") }
        if lastOutcome == nil, let tail = entries.last, case .note(.problem(let why)) = tail.kind { lines.append("error: \(why)") }
        if lines.isEmpty { lines.append("Poki ended without an answer.") }
        return (lines.joined(separator: "\n"), taskResult?.success)
    }

    /// The display name of the agent whose hand-off is running, while one runs.
    static var delegatedBusy: String?

    private func ended(_ outcome: PiLoop.Outcome, delivered youID: UUID, localTask: String? = nil) {
        let stopped = outcome == .stopped || outcome == .authorizationDeclined || outcome == .manualUnlockRequired
        // The turn is over: the phone goes back to the app the task began in (Poki's chat, where the
        // reply is), or stays where it is and the reply goes out as a notification that can be answered
        // there (Advanced › When a Task Ends).
        var reply: String?
        let waitingForReply = outcome == .waitingForReply
        if waitingForReply {
            markDelivered(youID)
            reply = showCountedScrollQuestion(replyingTo: youID)
        } else if let counted = finishMessageScroll(outcome) {
            if outcome == .done { markDelivered(youID) }
            reply = counted
            add(.poki(counted))
        } else {
            switch outcome {
            case .done:
                markDelivered(youID)
                reply = entries.reversed().lazy.compactMap { entry -> String? in if case .poki(let text) = entry.kind { return text }; return nil }.first
            case .waitingForReply: break
            case .stopped, .authorizationDeclined: add(.poki(AppLocalization.text(LocalizedStringResource("Stopped."))))
            case .manualUnlockRequired:
                reply = Self.manualUnlockMessage
                add(.poki(Self.manualUnlockMessage))
            case .overTurns:
                reply = AppLocalization.text(LocalizedStringResource("I stopped after \(Self.maxTurns) steps. Tell me how to go on."))
                add(.poki(reply ?? ""))
            case .stuck:
                reply = stuckWords()
                add(.poki(reply ?? ""))
            case .failed(let words):
                reply = words
                add(.note(.problem(words)))
            }
        }
        finishPlan(stopped: stopped || waitingForReply)
        if stopped {
            app.chatTaskStopped()
            if outcome == .manualUnlockRequired { app.stopForManualUnlock(Self.manualUnlockMessage) }
            if !usesSplitView { app.finishTask(switching: outcome == .stopped, localTask: localTask) }
            else if let localTask { app.clearTaskScreenshots(localTask: localTask) }
        } else {
            // A finished run on the Live Activity says what it came to: finish_task's summary when the
            // task succeeded, else the task itself. A failure's summary under Done would read as success.
            app.chatTaskEnded(reply: reply, session: sessionID, acted: toolCalls > 0, inSplitView: usesSplitView,
                              result: taskResult.flatMap { $0.success ? $0.summary : nil }, task: taskText, localTask: localTask)
        }
    }

    private func finishMessageScroll(_ outcome: PiLoop.Outcome) -> String? {
        guard let messageScroll else { return nil }
        if let taskResult { return taskResult.summary }
        let verified = outcome == .done && messageScroll.verifiedTarget(in: messageScreen, pane: messagePane)
        let reason: String?
        switch outcome {
        case .done: reason = nil
        case .waitingForReply: return nil
        case .stopped, .authorizationDeclined: reason = AppLocalization.text(LocalizedStringResource("The task was stopped."))
        case .manualUnlockRequired: reason = Self.manualUnlockMessage
        case .overTurns: reason = AppLocalization.text(LocalizedStringResource("I stopped after \(Self.maxTurns) steps."))
        case .stuck: reason = stuckWords()
        case .failed(let words): reason = words
        }
        let result = TaskResult(success: verified, summary: messageScroll.summary(success: verified, reason: reason))
        recordTaskResult(result)
        return result.summary
    }

    private static var manualUnlockMessage: String {
        AppLocalization.text(LocalizedStringResource("Poki could not confirm the unlock. Unlock your iPhone manually and check your saved passcode."))
    }

    /// Where the task is stuck: the app it was working in, when it is one Poki can name.
    private func stuckWords() -> String {
        guard let name = AppName.display(taskApp) else {
            return AppLocalization.text(LocalizedStringResource("I’m stuck on the same screen. Tell me how to go on."))
        }
        return AppLocalization.text(LocalizedStringResource("I’m stuck on the same screen in \(name). Tell me how to go on."))
    }

    /// Ends the task now, as far as the chat goes: it takes the next message at once, and nothing more
    /// is sent to the model or the phone. A step under way stops before its next action; the action
    /// the phone is doing finishes, and until then the chat says Stopping, not Stopped. The next task
    /// waits for it.
    func stop() { stop(endingAutomation: true) }

    func stop(endingAutomation: Bool) {
        if isDemo { stopDemo(); return }
        guard running else { return }
        stopAsked = true
        waitingForSplitView = false
        loop?.stop()
        task?.cancel()
        // A question waiting for its answer holds the task: it ends unanswered.
        endQuestion(nil)
        // A browser step waiting for a page or for the owner ends too.
        PokiBrowser.shared.taskStopped()
        answerContext(nil)
        // A step waiting for an approval would hold the task until the approval ran out.
        if kind == .poki, ChatModel.delegatedBusy == nil { for approval in app.approvals { app.resolve(approval, approved: false) } }
        finishPlan(stopped: true)
        app.chatTaskStopped()
        runToken += 1
        running = false
        awaitingModel = false
        if endingAutomation { app.pauseRunner(fromOutside: true) }
        let stoppedText = finishMessageScroll(.stopped) ?? AppLocalization.text(LocalizedStringResource("Stopped."))
        guard phoneStepUnderWay else { add(.poki(stoppedText)); return }
        let stopping = ChatEntry(.poki(AppLocalization.text(LocalizedStringResource("Stopping…"))))
        entries.append(stopping)
        let session = sessionID
        let stopped = task
        Task { [weak self] in
            await stopped?.value
            _ = await self?.app.phoneSettles(within: 30)
            guard let self, self.sessionID == session else {
                self?.store.finishStopping(stopping.id, in: session, text: stoppedText)
                return
            }
            guard let i = self.entries.firstIndex(where: { $0.id == stopping.id }) else { return }
            self.entries[i].kind = .poki(stoppedText)
            self.persist()
        }
    }

    /// A look or do of this chat is on its way to the phone.
    private var phoneStepUnderWay = false
    /// Active result-card schema scope for the running task (shared by direct and Pi engines).
    private var taskResultCardMode: Harness.ResultCardMode = .all

    private func observeTaskApp(_ bundleID: String) {
        if kind == .poki {
            taskResultCardMode = taskResultCardMode.including(app: bundleID)
        }
        loop?.observeApp(bundleID)
    }

    private func run(_ client: ModelClient, instructions: String, delivered youID: UUID, token: Int) async -> Bool {
        // Stop has moved the token on (and said Stopped): this task writes nothing more.
        var stopped: Bool { runToken != token || Task.isCancelled }
        for _ in 0..<Self.maxTurns {
            let turn: ModelTurn
            let declared = Harness.toolSpecs(inSplitView: false,
                                             includeScreenHistory: HistoryCapture.agentQueryAllowed,
                                             includeMemoryAttribution: !SkillStore.shared.notes.isEmpty,
                                             includeCountedScroll: messageScroll != nil,
                                             includeCountedScrollReply: kind == .poki && messageScroll != nil,
                                             includePersonalContext: SensesContext.offered,
                                             includeAskUser: taskAsks,
                                             resultCardMode: taskResultCardMode)
            do {
                turn = try await client.next(instructions: Harness.historyInstructions(instructions, allowed: HistoryCapture.agentQueryAllowed),
                                             tools: declared)
            } catch {
                client.forgetUnansweredQuestion()
                if stopped { return false }
                if let counted = finishMessageScroll(.failed(error.localizedDescription)) {
                    add(.poki(counted))
                } else {
                    add(.note(.problem(error.localizedDescription)))
                }
                return false
            }
            if stopped { client.forgetUnansweredQuestion(); return false }
            markDelivered(youID)
            if messageScroll == nil { for text in turn.texts { add(.poki(text)) } }
            switch turn.ending {
            case .tools:
                var phoneStop: PiLoop.Outcome?
                for call in turn.calls {
                    if stopped || phoneStop != nil {
                        client.answer(call, PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true))
                        continue
                    }
                    guard declared.contains(where: { $0.name == call.name }) else {
                        client.answer(call, PokiCore.ToolAnswer(text: "This tool is not available. Use only the tools you were given.", jpeg: nil, isError: true))
                        continue
                    }
                    let revision = call.name == "screen_history" ? HistoryCapture.agentQueryRevision : nil
                    let answer = await perform(call)
                    client.answer(call, call.name == "screen_history"
                        ? HistoryCapture.validateAgentAnswer(answer, revision: revision) : answer)
                    if answer.automationAuthorizationDeclined { phoneStop = .authorizationDeclined }
                    if answer.manualUnlockRequired { phoneStop = .manualUnlockRequired }
                }
                if stopped { return false }
                if countedScrollReplyQuestion != nil {
                    _ = showCountedScrollQuestion(replyingTo: youID)
                    finishPlan(stopped: true)
                    return false
                }
                if let phoneStop {
                    stopAsked = true
                    ended(phoneStop, delivered: youID)
                    return false
                }
            case .again:
                continue
            case .refused:
                let reason = AppLocalization.text(LocalizedStringResource("The model declined this request."))
                let words = finishMessageScroll(.failed(reason)) ?? reason
                add(.poki(words))
                return false
            case .cutOff:
                let reason = AppLocalization.text(LocalizedStringResource("The answer was cut off."))
                let counted = finishMessageScroll(.failed(reason))
                if let counted { add(.poki(counted)) } else { add(.note(.problem(reason))) }
                return false
            case .done:
                if let counted = finishMessageScroll(.done) { add(.poki(counted)) }
                return true
            }
        }
        let counted = finishMessageScroll(.overTurns)
        add(.poki(counted ?? AppLocalization.text(LocalizedStringResource("I stopped after \(Self.maxTurns) steps. Tell me how to go on."))))
        return false
    }

    /// The phone's tools go to PokiCore, while the chat handles task state here.
    private func perform(_ call: ToolCall) async -> PokiCore.ToolAnswer {
        let session = sessionID
        let token = runToken
        awaitingModel = false
        let started = Date()
        let historyRevision = call.name == "screen_history" ? HistoryCapture.agentQueryRevision : nil
        let rawAnswer = await performCall(call)
        // Main-actor boundary: validate again after the await before recording or returning
        // any private text. A valid answer may have become stale on the way back from Core.
        let answer = call.name == "screen_history"
            ? HistoryCapture.validateAgentAnswer(rawAnswer, revision: historyRevision) : rawAnswer
        let record = CallRecord(name: call.name, arguments: call.arguments, answer: String(answer.text.prefix(2000)), ms: Int(Date().timeIntervalSince(started) * 1000), ok: !answer.isError)
        taskCalls.append(record)
        guard sessionID == session else {
            store.appendCall(record, to: session)
            return answer
        }
        if runToken == token {
            offeredMemories.append(contentsOf: answer.offeredMemories)
        }
        // A launch that went through says which app the task is for; a refused one says nothing.
        if runToken == token, call.name == "do", !answer.isError {
            for app in TaskApps.launches(inArguments: call.arguments) {
                taskApps.launch(app)
                observeTaskApp(app)
            }
            taskApp = taskApps.target(request: taskRequest)
        }
        if runToken == token, (call.name == "do" || call.name == "look"), !answer.isError,
           let readApp = answer.readApp {
            observeTaskApp(readApp)
        }
        let deliveredAnswer: PokiCore.ToolAnswer
        if runToken == token, (call.name == "do" || call.name == "look"), taskResultCardMode == .none {
            deliveredAnswer = Harness.strippingScreenshotID(from: answer)
        } else {
            deliveredAnswer = answer
        }
        calls.append(record)
        if runToken == token, !stopAsked, running { awaitingModel = true }
        persist()
        return deliveredAnswer
    }

    private func performCall(_ call: ToolCall) async -> PokiCore.ToolAnswer {
        guard !PhoneOperationCancellation.stopped else { return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true) }
        toolCalls += 1
        if countedScrollReplyQuestion != nil {
            return PokiCore.ToolAnswer(text: "Waiting for the owner's reply. No action was sent.", jpeg: nil, isError: true)
        }
        let session = sessionID
        let taskToken = runToken
        let localTask = "\(session)#\(taskToken)"
        let args = (call.arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        if usesSplitView {
            switch call.name {
            case "look":
                if let pane = args["pane"] as? String {
                    hasSplitViewRead = false
                    guard pane == "left" || pane == "right" else {
                        return splitViewRefusal("Choose left or right with look. This task keeps both apps in Split View.")
                    }
                } else if !hasSplitViewRead {
                    return splitViewRefusal("Use look with pane left or right to confirm the two visible apps first.")
                }
            case "do":
                guard hasSplitViewRead else {
                    return splitViewRefusal("Use look with pane left or right to confirm the two visible apps first.")
                }
                let actions = args["actions"] as? [[String: Any]] ?? []
                if args["finish"] as? Bool == true || actions.contains(where: { $0["launch"] != nil || $0["run"] != nil || $0["path"] != nil || $0["button"] != nil }) {
                    return splitViewRefusal("Keep both apps in place. Do not launch apps, use hardware buttons, or run skills. Finish with finish_task.")
                }
            case "report_plan", "finish_task", "count_messages", Harness.countedScrollReplyTool, "status", SensesContext.name, Harness.hideLiveActivity.name: break
            default:
                return splitViewRefusal("Use the two visible apps with look and do for this task.")
            }
        }
        switch call.name {
        case Harness.hideLiveActivity.name:
            guard running, !stopAsked, !Task.isCancelled else {
                return .init(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)
            }
            return await app.hideLiveActivityForCapture(task: .chat(captureTaskID))
        case Harness.countedScrollReplyTool:
            guard kind == .poki, messageScroll != nil, taskResult == nil,
                  let question = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !question.isEmpty else {
                return PokiCore.ToolAnswer(text: "Use a nonempty question during an active counted scroll in the owner's chat.", jpeg: nil, isError: true)
            }
            countedScrollReplyQuestion = question
            return PokiCore.ToolAnswer(text: "Waiting for the owner's reply.", jpeg: nil, isError: false)
        case "report_plan":
            guard let steps = args["steps"] as? [String], (1...8).contains(steps.count), let current = args["currentStep"] as? Int, (1...steps.count).contains(current) else {
                return PokiCore.ToolAnswer(text: Harness.invalidPlan, jpeg: nil, isError: true)
            }
            let title = Self.shortTitle(args["title"]), to = Self.shortTitle(args["to"])
            showPlan(steps, current: current, title: title, to: to)
            if let title { nameTask(title) }
            return PokiCore.ToolAnswer(text: Harness.planPublished, jpeg: nil, isError: false)
        case "ask_user":
            guard taskAsks else {
                return PokiCore.ToolAnswer(text: secretQuestionRefusals >= 2 ? Harness.secretQuestionDisabled : Harness.invalidQuestion,
                                           jpeg: nil, isError: true)
            }
            guard waitingQuestion == nil, let question = ChatQuestion(id: call.id, arguments: args) else {
                return PokiCore.ToolAnswer(text: Harness.invalidQuestion, jpeg: nil, isError: true)
            }
            if question.requestsSecretOrCredential {
                AppLog.shared.add("chat", "refused ask_user requesting a secret or verification code")
                secretQuestionRefusals += 1
                if secretQuestionRefusals >= 2 {
                    taskAsks = false
                    loop?.disableAskUser()
                    return PokiCore.ToolAnswer(text: Harness.secretQuestionDisabled, jpeg: nil, isError: true)
                }
                return PokiCore.ToolAnswer(text: Harness.secretQuestionRefused, jpeg: nil, isError: true)
            }
            return await ask(question.sanitizingApps(allowedFromFindApp: taskFoundApps))
        case "count_messages":
            guard var scroll = messageScroll, args["target"] as? Int == scroll.target, let refs = args["refs"] as? [Int] else {
                return PokiCore.ToolAnswer(text: "Use the owner's requested target and the current message refs.", jpeg: nil, isError: true)
            }
            if let refusal = selectRoute(.app) { return refusal }
            let answer = scroll.count(refs, in: messageScreen, pane: messagePane)
            messageScroll = scroll
            return answer
        case "get_screenshot":
            return await app.runTool(call.name, arguments: call.arguments, localTask: localTask)
        case "finish_task":
            guard var result = try? JSONDecoder().decode(TaskResult.self, from: Data(call.arguments.utf8)) else {
                return PokiCore.ToolAnswer(text: Harness.invalidResult, jpeg: nil, isError: true)
            }
            if var scroll = messageScroll {
                if result.success && !scroll.verifiedTarget(in: messageScreen, pane: messagePane) {
                    let answer = scroll.rejectCompletion()
                    messageScroll = scroll
                    return answer
                }
                result = TaskResult(success: result.success, summary: scroll.summary(
                    success: result.success, reason: scroll.observedStopReason ?? result.summary))
            }
            recordTaskResult(result)
            // An outside agent reads the reply, not the card: its tasks answer in words.
            var card = result.success && kind == .poki ? result.card : nil
            // The pictures are only ever cut from the phone's screen, never taken from the model.
            card?.pictures = nil
            if let shown = card {
                card?.pictures = await app.itemPictures(for: shown, localTask: localTask)
                if sessionID != session || runToken != taskToken { card = nil }
            }
            if let card { showCard(card) }
            return PokiCore.ToolAnswer(text: Harness.recorded(result, cardShown: card != nil), jpeg: nil, isError: false)
        case SensesContext.name:
            return await personalContext(args)
        case let name where WebTools.names.contains(name):
            if let refusal = selectRoute(.web) { return refusal }
            let ids = args["used_memory_ids"] as? [String] ?? []
            let taskToken = runToken
            showBrowser(opening: name == "web_open")
            return await WebTools.perform(name, arguments: call.arguments, onActionSucceeded: ids.isEmpty ? nil : { [weak self] in
                guard let self, self.runToken == taskToken, !self.stopAsked else { return }
                self.recordMemoryUse(ids)
            })
        case "find_app":
            let found = await InstalledApps.shared.findResult(name: args["name"] as? String, purpose: args["purpose"] as? String)
            for id in found.bundleIDs {
                taskFoundApps.insert(id.lowercased())
                if let resolved = AppIconStore.bundleID(id) {
                    taskFoundApps.insert(resolved.lowercased())
                }
            }
            return PokiCore.ToolAnswer(text: found.text, jpeg: nil, isError: found.isError)
        case "skills", "routines":
            // A page write waits for the task's end like a note does: a failed task keeps nothing.
            if let action = args["action"] as? String, ["save", "remember", "write_page"].contains(action) {
                let required = action == "save" ? "name" : "text"
                guard let value = (args[required] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                    return PokiCore.ToolAnswer(text: "Give the \(required) to save.", jpeg: nil, isError: true)
                }
                let write = TaskMemoryWrite(arguments: call.arguments, optional: args["optional"] as? Bool == true)
                pendingMemoryWrites.append((write, action == "save" ? value : nil))
                return PokiCore.ToolAnswer(text: "Queued. This is saved only if the task finishes successfully.", jpeg: nil, isError: false)
            }
            return await app.runTool(call.name, arguments: call.arguments, conversation: sessionID)
        case "look", "do":
            if let refusal = selectRoute(.app) { return refusal }
            let actions = args["actions"] as? [[String: Any]] ?? []
            let scrolls = actions.filter { $0["drag"] != nil || $0["swipe"] != nil || $0["scroll_to"] != nil }
            var phoneArgs = args
            var notesByAction: [ActionMemory] = []
            if call.name == "do", var actions = args["actions"] as? [[String: Any]] {
                let singleActionIDs = actions.count == 1 ? args["used_memory_ids"] as? [String] ?? [] : []
                notesByAction = actions.indices.map { index in
                    Self.takeActionMemory(from: &actions[index], fallback: singleActionIDs)
                }
                phoneArgs.removeValue(forKey: "used_memory_ids")
                phoneArgs["actions"] = actions
            }
            var countedDistance: Double?
            if call.name == "do", args["finish"] as? Bool == true, let scroll = messageScroll {
                return scroll.progress(error: true)
            }
            if call.name == "do", let messageScroll, messageScroll.started, !actions.isEmpty {
                if messageScroll.reachedTarget || messageScroll.reachedTop || messageScroll.needsCount {
                    return messageScroll.progress(error: true)
                }
                let skipsReads = actions.contains { $0["run"] != nil || $0["path"] != nil }
                if actions.count > 1 || skipsReads {
                    return PokiCore.ToolAnswer(text: "Send one scroll at a time and verify the next screen before continuing.", jpeg: nil, isError: true)
                }
                if let scroll = scrolls.first {
                    guard let bounded = messageScroll.boundedDrag(scroll["drag"]) else {
                        return messageScroll.progress(error: true)
                    }
                    phoneArgs["actions"] = [bounded.action]
                    phoneArgs["full"] = true
                    phoneArgs.removeValue(forKey: "app")
                    countedDistance = bounded.distance
                }
            }
            if call.name == "do", actions.isEmpty, args["finish"] as? Bool == true, args["app"] == nil {
                let line = await app.finishEmptyDo(localSession: splitViewSession)
                return PokiCore.ToolAnswer(text: line ?? "finish: Poki will return when the task ends.", jpeg: nil, isError: false)
            }
            phoneStepUnderWay = true
            defer { phoneStepUnderWay = false }
            let phoneArguments: String
            if call.name == "do", let data = try? JSONSerialization.data(withJSONObject: phoneArgs) {
                phoneArguments = String(decoding: data, as: UTF8.self)
            } else {
                phoneArguments = call.arguments
            }
            let response = await app.runTool(call.name, arguments: phoneArguments, localSession: splitViewSession,
                                             expectedApps: expectedSplitViewApps, localTask: localTask,
                                             offeredMemoryIDs: Set(offeredMemories.map(\.id))) { [weak self, notesByAction] index, step, skill in
                guard let self, self.runToken == taskToken, !self.stopAsked, notesByAction.indices.contains(index) else { return }
                let action = notesByAction[index]
                let ids = step.map { action.steps[$0] ?? [] } ?? action.direct
                self.recordMemoryUse(ids, skill: skill)
            }
            guard taskToken == runToken else { return response }
            messageScreen = response.isError || response.waitingForOwner ? nil : response.numberedScreen
            messagePane = response.splitView?.side ?? lastSplitViewSide
            if call.name == "do", !scrolls.isEmpty || (messageScroll?.started == true && !actions.isEmpty) {
                messageScroll?.actionTookPlace(error: response.isError, distance: countedDistance)
            }
            guard usesSplitView else { return response }
            let changedLayout = call.name == "look" && lastSplitViewLayout != nil &&
                response.splitView.map { $0.layout != lastSplitViewLayout } == true
            if let previous = lastSplitViewSide, response.splitViewNeedsRead || changedLayout {
                hasSplitViewRead = false
                messageScreen = nil
                let side = (args["pane"] as? String) ?? previous
                return await recoverSplitView(side: side, token: taskToken,
                                              layoutSeen: changedLayout,
                                              action: call.name == "do" ? response : nil)
            }
            if call.name == "look", let read = response.splitView, response.jpeg != nil {
                recordSplitViewRead(read)
            }
            return response
        case "screen_history":
            return PokiCore.ToolAnswer(text: "This tool is not available. Ask through personal_context when the owner lets you.", jpeg: nil, isError: true)
        default:
            // A routine made while the usual app came from a habit learned from Screen History would
            // keep the guess after the owner forgot it. A note is the owner's own words and is saved.
            if call.name == "routines", args["action"] as? String == "save", SensesMemories.shared.usualAppLine(for: taskRequest) != nil {
                return PokiCore.ToolAnswer(text: "Not saved: this task's app came from a habit learned from Screen History, which the owner can forget or turn off, so no routine is kept for it.", jpeg: nil, isError: false)
            }
            return await app.runTool(call.name, arguments: call.arguments)
        }
    }

    // MARK: Questions

    /// Shows the model's question in the chat and waits, with no time limit, for the owner's answer: an
    /// option, their own words, or nothing when the task is stopped. The Live Activity says a question
    /// waits; one notification reminds the owner after ten minutes.
    private func ask(_ question: ChatQuestion) async -> PokiCore.ToolAnswer {
        entries.append(ChatEntry(.question(question)))
        Haptics.received()
        waitingQuestion = question
        app.chatQuestionAsked(id: question.id, text: question.text)
        AppLog.shared.add("chat", "asked the owner (\(question.options.count) options)")
        let answer = await withCheckedContinuation { questionAnswer = $0 }
        guard let answer else { return PokiCore.ToolAnswer(text: Harness.questionStopped, jpeg: nil, isError: true) }
        return PokiCore.ToolAnswer(text: Harness.answered(answer.text, picked: answer.picked), jpeg: nil, isError: false)
    }

    /// The owner's answer to the latest question: an option they tapped (`picked`) or their own words.
    /// The options fold away and the answer stays in the chat as their message. Inactive questions
    /// cannot be answered or start a new task.
    func answer(_ text: String, picked: Bool) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSample,
              let i = entries.lastIndex(where: { if case .question(let q) = $0.kind { q.state == .asking } else { false } }),
              case .question(var question) = entries[i].kind else { return }
        guard waitingQuestion?.id == question.id, picked || question.other else { return }
        question.state = .answered
        entries[i].kind = .question(question)
        let reply = ChatEntry(.answer(text))
        entries.append(reply)
        Haptics.sent()
        AppLog.shared.add("chat", "the owner answered (\(picked ? "an option" : "own words"))")
        waitingQuestion = nil
        app.chatQuestionEnded(id: question.id, answered: true)
        if running { awaitingModel = true }
        questionAnswer?.resume(returning: (text, picked))
        questionAnswer = nil
    }

    /// The question's task stopped: the question stays in the chat without its options, unanswered.
    private func endQuestion(_ answer: (text: String, picked: Bool)?) {
        guard let question = waitingQuestion else { return }
        waitingQuestion = nil
        if let i = entries.lastIndex(where: { if case .question(let q) = $0.kind { q.id == question.id } else { false } }),
           case .question(var shown) = entries[i].kind {
            shown.state = .stopped
            entries[i].kind = .question(shown)
        }
        app.chatQuestionEnded(id: question.id, answered: false)
        questionAnswer?.resume(returning: answer)
        questionAnswer = nil
    }

    private func recordTaskResult(_ result: TaskResult) {
        taskResult = result
        updatePlan { steps in
            for i in steps.indices where steps[i].state == .current || steps[i].state == .waiting {
                steps[i].state = result.success ? .done : .failed
            }
        }
        if messageScroll != nil, let planID, let index = entries.firstIndex(where: { $0.id == planID }) {
            entries[index].resultSummary = result.success ? nil : result.summary
        }
    }

    private func recordSplitViewRead(_ read: PokiCore.SplitViewRead) {
        hasSplitViewRead = true
        lastSplitViewSide = read.side
        lastSplitViewLayout = read.layout
        if expectedSplitViewApps == nil { expectedSplitViewApps = Set([read.app, read.otherApp]) }
    }

    /// Keep the model call suspended while the owner restores the workspace. Every retry only reads.
    private func recoverSplitView(side: String, token: Int, layoutSeen: Bool,
                                  action: PokiCore.ToolAnswer?) async -> PokiCore.ToolAnswer {
        waitingForSplitView = true
        app.chatWaitingForSplitView(true)
        AppLog.shared.add("chat", "Split View changed; waiting to read the workspace again")
        defer {
            if runToken == token {
                waitingForSplitView = false
                app.chatWaitingForSplitView(false)
            }
        }
        let session = splitViewSession
        let expected = expectedSplitViewApps
        let otherSide = side == "left" ? "right" : "left"
        var otherRead: PokiCore.SplitViewRead?
        var wait = layoutSeen ? Duration.milliseconds(350) : .seconds(2)
        while runToken == token, !Task.isCancelled {
            do { try await Task.sleep(for: wait) } catch { break }
            guard runToken == token, !Task.isCancelled else { break }
            // End on the pane expected by the original call, so the model's next action uses
            // the same side as the fresh screenshot it receives here.
            let pane = otherRead == nil ? otherSide : side
            let read = await app.runTool("look", arguments: #"{"pane":"\#(pane)","full":true}"#,
                                         localSession: session, expectedApps: expected, localTask: "\(sessionID)#\(token)")
            if read.automationAuthorizationDeclined || read.manualUnlockRequired { return read }
            guard runToken == token, !Task.isCancelled else { break }
            guard !read.isError, read.jpeg != nil, let observed = read.splitView, observed.side == pane else {
                otherRead = nil
                wait = .seconds(2)
                app.chatWaitingForSplitView(true)
                continue
            }
            if pane == otherSide {
                otherRead = observed
                wait = .milliseconds(350)
                continue
            }
            guard let otherRead, otherRead.layout == observed.layout,
                  otherRead.app == observed.otherApp, otherRead.otherApp == observed.app else {
                otherRead = nil
                continue
            }
            recordSplitViewRead(observed)
            AppLog.shared.add("chat", "Split View restored; the model received a fresh pane read")
            let previous = action.map { "\nPrevious action result. Check what actually happened before attempting any remaining step.\n\($0.text)\n" } ?? ""
            return PokiCore.ToolAnswer(text: "Split View was restored. Replan the remaining steps from the fresh layout. Old coordinates, element numbers, and pending gestures are invalid.\n\(previous)\n\(read.text)",
                                       jpeg: read.jpeg, isError: action != nil, splitView: observed)
        }
        return splitViewRefusal("Task stopped while waiting for Split View.")
    }

    private func splitViewRefusal(_ message: String) -> PokiCore.ToolAnswer {
        PokiCore.ToolAnswer(text: "not_sent: " + message, jpeg: nil, isError: true)
    }

    private func selectRoute(_ next: ToolRoute) -> PokiCore.ToolAnswer? {
        let hasExplicitApp = !AppIconStore.bundleIDs(namedIn: taskRequest).isEmpty
        let mixed = hasExplicitApp && (modelPlan?.count ?? 0) > 1
        if let toolRoute, toolRoute != next, !mixed {
            let text = toolRoute == .web
                ? "This task is using the sandbox browser. Phone controls were not started. Continue with web tools, or stop and ask the owner if a separate app task is needed."
                : "This task is using phone controls. The sandbox browser was not opened. Continue in the requested app, or stop and ask the owner if a separate website task is needed."
            return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: true)
        }
        toolRoute = next
        return nil
    }

    /// The bubble shows the model's steps up to the current one: those before it done, it under way. A step
    /// appears when the model reaches it, as the board draws them.
    private func showPlan(_ plan: [String], current: Int, title: String?, to: String?) {
        modelPlan = plan
        app.chatPlan(steps: plan, current: current, title: title, to: to)
        updatePlan { steps in
            if steps.count > current { steps.removeLast(steps.count - current) }
            for i in 0..<current {
                let state: PlanStep.State = i < current - 1 ? .done : (steps.indices.contains(i) && steps[i].state == .waiting ? .waiting : .current)
                if steps.indices.contains(i) { steps[i].text = plan[i]; steps[i].state = state } else { steps.append(PlanStep(plan[i], state: state)) }
            }
        }
    }

    /// The model's name for the task, kept on the task's plan entry: the card's title.
    private func nameTask(_ title: String) {
        guard let id = planID, let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].title = title
    }

    /// A title is a few words on one line. A sentence is not one (over 40 characters): the card
    /// keeps what was asked.
    static func shortTitle(_ value: Any?) -> String? {
        guard let line = (value as? String)?.split(whereSeparator: \.isNewline).first else { return nil }
        let title = line.trimmingCharacters(in: .whitespaces)
        return title.isEmpty || title.count > 40 ? nil : title
    }

    // MARK: Steps and approvals from PokiCore

    private func observe(_ event: ShellEvent) {
        guard running else { return }
        switch event {
        case .toolStarted(let name, let summary, let session):
            guard session == nil else { return }
            guard name == "do", modelPlan == nil else { return }
            updatePlan { steps in
                for i in steps.indices where steps[i].state == .current { steps[i].state = .done }
                steps.append(PlanStep(ActivityWords.label(summary)))
            }
        case .toolFinished(let summary, let delivery, let stepApp, _, _, let session):
            guard session == nil else { return }
            if summary != "Look at the screen" {
                taskApps.step(in: stepApp)
                taskApp = taskApps.target(request: taskRequest)
            }
            guard summary != "Look at the screen", modelPlan == nil else { return }
            let failed = delivery.hasPrefix("failed")
            let waiting = delivery.contains("approval_required")
            updatePlan { steps in
                guard let i = steps.lastIndex(where: { $0.state == .current || $0.state == .waiting }) else { return }
                steps[i].state = failed ? .failed : waiting ? .current : .done
            }
        case .approvalRequested(let approval):
            updatePlan { steps in
                if let i = steps.lastIndex(where: { $0.state == .current }) {
                    steps[i].state = .waiting
                } else {
                    steps.append(PlanStep(approval.summary, state: .waiting))
                }
            }
            let route = ApprovalClassifier.route(approval, voiceOn: app.voice.isOn, storage: app.storage)
            // Asking is off: the step goes straight through, with nothing to show.
            guard route != .allow else { break }
            // Each approval has its own card: it stays in the conversation with its answer.
            noteID = nil
            asked = ApprovalNote(id: approval.id, summary: approval.summary, app: approval.app, why: approval.reason,
                                 byModel: route != .owner, state: .asking)
            setNote(.approval(asked!))
        case .approvalEnded(let id, let approved):
            updatePlan { steps in
                for i in steps.indices where steps[i].state == .waiting { steps[i].state = approved == true ? .current : .failed }
            }
            guard var note = asked, note.id == id else { break }
            note.state = approved == true ? .allowed : approved == false ? .refused : .expired
            note.byModel = ApprovalClassifier.modelAnswered(id)
            note.reason = note.byModel ? (ApprovalClassifier.verdicts[id]?.reason ?? "") : ""
            note.reply = note.byModel && ApprovalClassifier.mode(in: app.storage) == .reply
            note.answered = Date()
            asked = nil
            setNote(.approval(note))
            noteID = nil
        // The agent handed a screen to the person (a passcode, a payment): the current step waits for
        // them, as for an approval, until they tap Done on the Live Activity.
        case .handoffRequested:
            updatePlan { steps in
                if let i = steps.lastIndex(where: { $0.state == .current }) { steps[i].state = .waiting }
            }
        case .handoffEnded:
            updatePlan { steps in
                for i in steps.indices where steps[i].state == .waiting { steps[i].state = .current }
            }
        case .relay, .session, .stepIntent, .sessionNote: break
        }
    }

    private func updatePlan(_ change: (inout [PlanStep]) -> Void) {
        if let id = planID, let i = entries.firstIndex(where: { $0.id == id }), case .plan(var steps) = entries[i].kind {
            change(&steps)
            entries[i].kind = .plan(steps)
            return
        }
        var steps: [PlanStep] = []
        change(&steps)
        guard !steps.isEmpty else { return }
        let entry = ChatEntry(.plan(steps))
        planID = entry.id
        entries.append(entry)
    }

    private func showCard(_ card: ResultCard) {
        if let id = cardID, let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i].kind = .card(card)
            entries[i].chosen = nil
            return
        }
        let entry = ChatEntry(.card(card))
        cardID = entry.id
        entries.append(entry)
    }

    /// You selected another item on a result card: the one thing the card keeps, saved with the chat.
    func choose(_ item: String, on entry: UUID) {
        guard let i = entries.firstIndex(where: { $0.id == entry }), case .card(let card) = entries[i].kind,
              card.items.contains(where: { $0.id == item }) else { return }
        let chosen = item == card.recommended ? nil : item
        if entries[i].chosen != chosen { entries[i].chosen = chosen }
    }

    /// The task's first browser step puts the browser's card in the conversation at that point, so it
    /// comes before the answer the browsing leads to. One card per task; the last task's card stops
    /// being the live one and keeps what it showed.
    private func showBrowser(opening: Bool) {
        guard opening || PokiBrowser.shared.isOpen else { return }
        let task = entries.lastIndex { switch $0.kind { case .you, .request: true; default: false } } ?? -1
        guard !entries[(task + 1)...].contains(where: { if case .browser = $0.kind { true } else { false } }) else { return }
        keepBrowserVisit()
        let card = ChatEntry(.browser(BrowserVisit()))
        entries.append(card)
        liveBrowser = card.id
    }

    /// The live card keeps the site and the page's title, for when it shows them in place of the page:
    /// in a later task, after Close and in the saved conversation.
    private func keepBrowserVisit() {
        let browser = PokiBrowser.shared
        guard let id = liveBrowser, let i = entries.firstIndex(where: { $0.id == id }), browser.isOpen else { return }
        entries[i].kind = .browser(BrowserVisit(host: browser.host, title: browser.title))
    }

    private func finishPlan(stopped: Bool = false) {
        keepBrowserVisit()
        if !stopped {
            updatePlan { steps in
                for i in steps.indices where steps[i].state == .current { steps[i].state = .done }
            }
        }
        guard let id = planID, let i = entries.firstIndex(where: { $0.id == id }), entries[i].ended == nil else { return }
        entries[i].ended = Date()
        entries[i].app = taskApp
        entries[i].total = modelPlan?.count
        entries[i].succeeded = taskResult?.success
        if stopped { entries[i].stopped = true }
    }

    /// The approval the chat is showing as asked, until its answer comes.
    private var asked: ApprovalNote?

    /// The model would not allow it and the owner is asked on a card: the chat's card says so.
    private func waitsForOwner(_ id: String) {
        guard var note = asked, note.id == id else { return }
        note.byModel = false
        note.reason = ApprovalClassifier.verdicts[id]?.reason ?? ""
        asked = note
        setNote(.approval(note))
    }

    private func setNote(_ note: ChatNote) {
        if let id = noteID, let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i].kind = .note(note)
        } else {
            let entry = ChatEntry(.note(note))
            noteID = entry.id
            entries.append(entry)
        }
    }

    private func add(_ kind: ChatEntry.Kind) {
        if case .poki = kind, self.kind == .poki, running { Haptics.received() }
        entries.append(ChatEntry(kind))
    }

    private func markDelivered(_ id: UUID) {
        guard let i = entries.firstIndex(where: { $0.id == id }), case .you(let text, false) = entries[i].kind else { return }
        entries[i].kind = .you(text, delivered: true)
    }

    // MARK: Screenshots

    /// The boards' stories (ESP-326), for the sample scenes and the demo.
    enum Sample {
        static var mom: String { AppLocalization.text(LocalizedStringResource("Text Mom I’m running 10 min late")) }
        static var momSteps: [String] {
            [AppLocalization.text(LocalizedStringResource("Open WhatsApp")), AppLocalization.text(LocalizedStringResource("Find the chat with Mom")),
             AppLocalization.text(LocalizedStringResource("Type “Running 10 min late. Save me a seat!”")), AppLocalization.text(LocalizedStringResource("Send it"))]
        }
        static var coffee: String { AppLocalization.text(LocalizedStringResource("Order my usual coffee")) }
        /// The tasks' short names, as the model gives them with its plan.
        static var momTitle: String { AppLocalization.text(LocalizedStringResource("Text Mom")) }
        static var coffeeTitle: String { AppLocalization.text(LocalizedStringResource("Order the usual")) }
        static var coffeeSteps: [String] {
            [AppLocalization.text(LocalizedStringResource("Open Blue Door Coffee")), AppLocalization.text(LocalizedStringResource("Reorder “Oat flat white, large”")),
             AppLocalization.text(LocalizedStringResource("Pay $5.40")), AppLocalization.text(LocalizedStringResource("Confirm pickup at 9:55"))]
        }
        /// The demo's own story, for the home page's suggestion "Messages Text Mom I’m on my way".
        static var demoSteps: [String] {
            [AppLocalization.text(LocalizedStringResource("Open Messages")), AppLocalization.text(LocalizedStringResource("Find the chat with Mom")),
             AppLocalization.text(LocalizedStringResource("Type “On my way!”")), AppLocalization.text(LocalizedStringResource("Send it"))]
        }
        static var demoApproval: PendingApproval {
            PendingApproval(id: "demo", app: "Messages", summary: AppLocalization.text(LocalizedStringResource("Send “On my way!” to Mom")),
                            reason: "sending a message (\"send\")", expires: Date().addingTimeInterval(48))
        }
        /// The app the scene's task is in, for the task card.
        static func app(_ scene: String?) -> String {
            switch scene {
            case "handoff": "Blue Door Coffee"
            case "demo": "Messages"
            case "answered": "Safari"
            default: "WhatsApp"
            }
        }
        /// `-pokiChat question|questionApps|questionMeaning|answered`: the questions of the boards.
        static var concert: String { AppLocalization.text(LocalizedStringResource("Find Saturday’s concert tickets on Damai")) }
        static var concertQuestion: ChatQuestion {
            ChatQuestion(id: "sample-question", text: AppLocalization.text(LocalizedStringResource("Damai isn’t installed. Search on the web, or install it first?")),
                         options: [.init(label: AppLocalization.text(LocalizedStringResource("Search on the web")), app: "com.apple.mobilesafari"),
                                   .init(label: AppLocalization.text(LocalizedStringResource("Install it first")))], suggested: true,
                         foundApps: ["com.apple.mobilesafari"])
        }
        static var concertSteps: [String] {
            [AppLocalization.text(LocalizedStringResource("Open Damai’s website in Safari")), AppLocalization.text(LocalizedStringResource("Find Saturday’s shows")), AppLocalization.text(LocalizedStringResource("Pick the seats"))]
        }
        static func question(_ scene: String) -> (asked: String, question: ChatQuestion) {
            switch scene {
            case "questionApps":
                (AppLocalization.text(LocalizedStringResource("Order my usual beef noodles")),
                 ChatQuestion(id: "sample-apps", text: AppLocalization.text(LocalizedStringResource("Meituan Waimai, Ele.me and JD Takeaway can all deliver it. Which one?")),
                              options: [.init(label: AppLocalization.text(LocalizedStringResource("Meituan Waimai")), app: "com.meituan.itakeaway"),
                                        .init(label: AppLocalization.text(LocalizedStringResource("Ele.me")), app: "me.ele.ios.eleme"),
                                        .init(label: AppLocalization.text(LocalizedStringResource("JD Takeaway")), app: "com.360buy.jdmobile")], suggested: true))
            case "questionMeaning":
                (AppLocalization.text(LocalizedStringResource("Book a ticket to Shanghai for tomorrow")),
                 ChatQuestion(id: "sample-meaning", text: AppLocalization.text(LocalizedStringResource("A train ticket, or a flight?")),
                              options: [.init(label: AppLocalization.text(LocalizedStringResource("Train ticket")), emoji: "🚄"),
                                        .init(label: AppLocalization.text(LocalizedStringResource("Flight")), emoji: "✈️")], suggested: false))
            default: (concert, concertQuestion)
            }
        }
        /// The step a scene's approval card asks about. `-pokiApprovalReason 'a payment ("pay")'` gives
        /// it another of PokiCore's reasons, for the screenshots of each kind's question.
        static var approval: PendingApproval {
            PendingApproval(id: "sample", app: "WhatsApp", summary: AppLocalization.text(LocalizedStringResource("Send “Running 10 min late. Save me a seat!” to Mom")),
                            reason: reason, expires: Date().addingTimeInterval(48))
        }
        static var reason: String { UserDefaults.standard.string(forKey: "pokiApprovalReason") ?? "sending a message (\"send\")" }
    }

    /// `-pokiChat empty|working|approval|handoff|failed|approved|rested|demo`: the boards' conversations, for
    /// the build's screenshots only. Nothing is sent.
    private func loadSample(_ scene: String) {
        let start = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date()) ?? Date()
        entries = greeting
        entries[0] = ChatEntry(.time(start))
        guard scene != "empty", scene != "demo", scene != "backdrop" else { return }
        func steps(_ texts: [String], done: Int, then state: PlanStep.State?) -> ChatEntry {
            var steps = texts.prefix(done).map { PlanStep($0, state: .done) }
            if let state, texts.count > done { steps.append(PlanStep(texts[done], state: state)) }
            var plan = ChatEntry(.plan(steps))
            plan.at = Date().addingTimeInterval(-42)
            plan.title = texts == Sample.coffeeSteps ? Sample.coffeeTitle : Sample.momTitle
            // A finished one took the boards' 58 seconds in the scene's app.
            if state == nil { plan.at = Date().addingTimeInterval(-58); plan.ended = Date(); plan.app = Sample.app(scene); plan.total = texts.count }
            return plan
        }
        let onIt = ChatEntry(.poki(AppLocalization.text(LocalizedStringResource("On it."))))
        switch scene {
        case "working":
            // Poki has the phone: two steps done, the third under way, the last still to come.
            modelPlan = Sample.momSteps
            entries = [ChatEntry(.time(start)), ChatEntry(.you(Sample.mom, delivered: true)), onIt, steps(Sample.momSteps, done: 2, then: .current)]
        case "approval", "setupHint":
            // The last step waits for your answer (the chat shows its card above the message field).
            modelPlan = Sample.momSteps
            entries = [ChatEntry(.time(start)), ChatEntry(.you(Sample.mom, delivered: true)), onIt, steps(Sample.momSteps, done: 3, then: .waiting)]
        case "handoff":
            // The phone is back with you for the passcode: the step waits, the card says it is your turn.
            modelPlan = Sample.coffeeSteps
            entries = [ChatEntry(.time(start)), ChatEntry(.you(Sample.coffee, delivered: true)), onIt, steps(Sample.coffeeSteps, done: 2, then: .waiting)]
        #if DEBUG
        case "card":
            // A finished search with its result card (Taobao's list), for the card's look.
            let json = #"{"app":"com.taobao.taobao4iphone","kind":"\#(Taobao.kind)","recommended":"a","primary":{"label":"查看","say":"打开 {title}"},"items":[{"id":"a","title":"象印保温杯 480ml","price":"¥199","sold":"3000+人付款"},{"id":"b","title":"膳魔师保温杯 500ml","price":"¥229","sold":"1万+人付款"},{"id":"c","title":"虎牌保温杯 360ml","price":"¥169","sold":"800+人付款"}]}"#
            var entriesNow = [ChatEntry(.time(start)), ChatEntry(.you("找一款保温杯", delivered: true)), onIt, steps(Sample.momSteps, done: 4, then: nil)]
            if let card = try? JSONDecoder().decode(ResultCard.self, from: Data(json.utf8)), card.problem == nil { entriesNow.append(ChatEntry(.card(card))) }
            entries = entriesNow
        #endif
        case "question", "questionApps", "questionMeaning":
            // Poki asked and waits: the options under its question, the message field takes an answer.
            let (asked, question) = Sample.question(scene)
            waitingQuestion = question
            entries = [ChatEntry(.time(start)), ChatEntry(.you(asked, delivered: true)), ChatEntry(.question(question))]
        case "answered":
            // The owner tapped the suggested option: the question stays, the answer under it, the task goes on.
            var question = Sample.concertQuestion
            question.state = .answered
            modelPlan = Sample.concertSteps
            var plan = steps(Sample.concertSteps, done: 0, then: .current)
            plan.title = AppLocalization.text(LocalizedStringResource("Find concert tickets"))
            entries = [ChatEntry(.time(start)), ChatEntry(.you(Sample.concert, delivered: true)), ChatEntry(.question(question)),
                       ChatEntry(.answer(question.options[0].label)), plan]
        case "failed":
            var plan = ChatEntry(.plan([PlanStep(AppLocalization.text(LocalizedStringResource("Open Notification Center")), state: .done),
                                        PlanStep(AppLocalization.text(LocalizedStringResource("Tap Clear All")), state: .failed)]))
            plan.title = AppLocalization.text(LocalizedStringResource("Clear notifications"))
            plan.ended = Date(); plan.total = 3
            entries = [ChatEntry(.time(start)), ChatEntry(.you(AppLocalization.text(LocalizedStringResource("Clear my notifications")), delivered: true)), onIt, plan,
                       ChatEntry(.note(.problem(AppLocalization.text(LocalizedStringResource("I tripped. I lost my grip on your phone at step 2, so I stopped before touching anything else.")))))]
        default:
            entries = [ChatEntry(.time(start)), ChatEntry(.you(Sample.mom, delivered: true)), onIt, steps(Sample.momSteps, done: 4, then: nil),
                       ChatEntry(.note(.approved(start.addingTimeInterval(60)))),
                       ChatEntry(.poki(AppLocalization.text(LocalizedStringResource("Sent. Mom has it. Anything else?"))))]
        }
    }

    // MARK: Demo

    /// `-pokiChat demo`: the chat starts on the greeting and plays the boards' "Text Mom" story when a
    /// message is sent, with nothing behind it: no model, no phone, no Live Activity, no sound. It
    /// exists to record the main flow on a simulator, where no real task can run.
    let isDemo = UserDefaults.standard.string(forKey: "pokiChat") == "demo"
    /// The step the demo waits on your answer for.
    private(set) var demoAsk: PendingApproval?

    /// An answer from Screen History waits for the owner before it goes to the model (SensesContext).
    struct ContextAsk: Equatable {
        let id = UUID()
        var expires: Date
    }
    private(set) var contextAsk: ContextAsk?
    private var contextAnswer: CheckedContinuation<Bool?, Never>?

    /// The owner's answer to the card, or nil when it ran out or the task stopped.
    func answerContext(_ approved: Bool?) {
        guard let waiting = contextAnswer else { return }
        contextAnswer = nil
        contextAsk = nil
        waiting.resume(returning: approved)
    }

    /// Poki's model asked Screen History something. The model on this iPhone writes the answer and
    /// judges it; the answer goes to Poki's model only when that judge or the owner said yes.
    private func personalContext(_ args: [String: Any]) async -> PokiCore.ToolAnswer {
        let question = args["question"] as? String ?? ""
        let hours = (args["hours"] as? Int) ?? (args["hours"] as? Double).map { Int($0) } ?? 24
        switch await SensesContext.draft(question: question, hours: hours, task: taskRequest) {
        case .unavailable(let why):
            return PokiCore.ToolAnswer(text: why, jpeg: nil, isError: true)
        case .nothing:
            return PokiCore.ToolAnswer(text: SensesContext.nothingFound, jpeg: nil, isError: false)
        case .summary(let text, let share, let reason, let shown):
            if stopAsked || !running { return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true) }
            noteID = nil
            var note = ApprovalNote(id: "context-\(UUID().uuidString)", summary: text, app: AppLocalization.text(LocalizedStringResource("Screen History")),
                                    why: "", byModel: share, state: share ? .allowed : .asking, reason: reason, history: shown)
            var approved: Bool? = true
            if share {
                note.answered = Date()
                setNote(.approval(note))
            } else {
                setNote(.approval(note))
                let ask = ContextAsk(expires: Date().addingTimeInterval(120))
                Haptics.received()
                approved = await withCheckedContinuation { (waiting: CheckedContinuation<Bool?, Never>) in
                    contextAnswer = waiting
                    contextAsk = ask
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(120))
                        if self?.contextAsk?.id == ask.id { self?.answerContext(nil) }
                    }
                }
                note.state = approved == true ? .allowed : approved == false ? .refused : .expired
                note.reason = ""
                note.answered = Date()
                setNote(.approval(note))
            }
            noteID = nil
            SensesContext.record(shared: approved == true, question: question)
            guard approved == true else { return PokiCore.ToolAnswer(text: SensesContext.notShared, jpeg: nil, isError: true) }
            return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false)
        }
    }
    private var demoTask: Task<Void, Never>?

    private func playDemo(_ text: String) {
        entries.append(ChatEntry(.you(text, delivered: false)))
        let youID = entries[entries.count - 1].id
        running = true
        awaitingModel = true
        planID = nil
        taskApp = Sample.app("demo")
        demoTask = Task { [weak self] in
            func wait(_ seconds: Double) async -> Bool {
                try? await Task.sleep(for: .seconds(seconds))
                return !Task.isCancelled && self != nil
            }
            guard await wait(1.1), let self else { return }
            self.awaitingModel = false
            self.markDelivered(youID)
            self.entries.append(ChatEntry(.poki(AppLocalization.text(LocalizedStringResource("On it.")))))
            self.modelPlan = Sample.demoSteps
            guard await wait(0.7) else { return }
            self.updatePlan { $0.append(PlanStep(Sample.demoSteps[0])) }
            self.nameTask(Sample.momTitle)
            for i in 1..<3 {
                guard await wait(1.5) else { return }
                self.updatePlan { steps in
                    for j in steps.indices where steps[j].state == .current { steps[j].state = .done }
                    steps.append(PlanStep(Sample.demoSteps[i]))
                }
            }
            guard await wait(1.9) else { return }
            self.updatePlan { steps in
                for j in steps.indices where steps[j].state == .current { steps[j].state = .done }
                steps.append(PlanStep(Sample.demoSteps[3], state: .waiting))
            }
            guard await wait(0.5) else { return }
            self.demoAsk = Sample.demoApproval
        }
    }

    /// Your answer to the demo's approval card.
    func answerDemo(_ approved: Bool) {
        guard demoAsk != nil else { return }
        demoAsk = nil
        updatePlan { steps in for j in steps.indices where steps[j].state == .waiting { steps[j].state = approved ? .current : .failed } }
        demoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(approved ? 1.3 : 0.5))
            guard !Task.isCancelled, let self else { return }
            self.finishPlan()
            self.running = false
            self.entries.append(ChatEntry(.poki(approved ? AppLocalization.text(LocalizedStringResource("Sent. Mom has it. Anything else?")) : AppLocalization.text(LocalizedStringResource("Okay, I didn’t send it.")))))
        }
    }

    private func stopDemo() {
        demoTask?.cancel()
        demoAsk = nil
        awaitingModel = false
        guard running else { return }
        finishPlan(stopped: true)
        running = false
        entries.append(ChatEntry(.poki(AppLocalization.text(LocalizedStringResource("Stopped.")))))
    }
}


/// One tool call of a conversation, without its picture.
struct CallRecord: Codable, Equatable {
    var name: String
    var arguments: String
    var answer: String
    var ms: Int
    var ok: Bool
}

/// A finished task, for memory and routines.
struct TaskRecord {
    var session: String
    var task: String
    var calls: [CallRecord]
    /// What finish_task said; nil when the model never called it.
    var result: TaskResult?
    var seconds: Double
}

/// finish_task's arguments: the verdict, the summary, the requested facts, and the answer's kind with
/// the screen elements it read them from.
struct TaskResult: Decodable, Equatable {
    struct Detail: Decodable, Equatable {
        var label: String
        var value: String
    }
    struct Answer: Decodable, Equatable {
        enum Kind: String, Decodable { case action, field, list }
        struct Item: Decodable, Equatable {
            var ref: String
            var field: String
            var prefix: String?
            var suffix: String?
        }
        var kind: Kind
        var items: [Item]?
        var startRef: String?
        var endRef: String?
        enum CodingKeys: String, CodingKey { case kind, items, startRef = "start_ref", endRef = "end_ref" }
    }
    var success: Bool
    var summary: String
    var details: [Detail]
    var answer: Answer?
    /// The result card, when the model sent one that can be drawn.
    var card: ResultCard?
    /// Why the card the model sent cannot be drawn: its reply then gives the whole result in words.
    var cardProblem: String?

    private enum CodingKeys: String, CodingKey { case success, summary, details, answer, card }

    init(success: Bool, summary: String) {
        self.success = success
        self.summary = summary
        details = []
    }

    /// success and summary are required, as task-runner.mjs requires them; details, answer and card are
    /// kept when they are well formed. A card that is not loses only itself, never the result.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = try c.decode(Bool.self, forKey: .success)
        summary = try c.decode(String.self, forKey: .summary)
        details = (try? c.decodeIfPresent([Detail].self, forKey: .details)) ?? []
        answer = (try? c.decodeIfPresent(Answer.self, forKey: .answer)) ?? nil
        guard c.contains(.card), (try? c.decodeNil(forKey: .card)) == false else { return }
        do {
            var card = try c.decode(ResultCard.self, forKey: .card)
            if let problem = card.problem {
                cardProblem = problem
            } else {
                if card.nextProblem != nil { card.next = nil }
                self.card = card
            }
        } catch {
            cardProblem = "the card is not in the described form: " + Self.place(error)
        }
    }

    /// Where a card stopped decoding ("missing card.items.0.title"), for the model to see what to fix.
    private static func place(_ error: Error) -> String {
        func path(_ keys: [CodingKey]) -> String { keys.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") }
        switch error as? DecodingError {
        case .keyNotFound(let key, let context): return "missing " + path(context.codingPath + [key])
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return path(context.codingPath) + ", " + context.debugDescription
        default: return "unreadable"
        }
    }

    /// The requested facts for whoever handed the task over, such as "answer (field): Battery: 81%".
    var answerLine: String? {
        let facts = details.map { "\($0.label): \($0.value)" }.joined(separator: "; ")
        guard let kind = answer?.kind else { return facts.isEmpty ? nil : "details: \(facts)" }
        return "answer (\(kind.rawValue))" + (facts.isEmpty ? "" : ": \(facts)")
    }
}

/// Light taps for the chat, as Messages gives them.
@MainActor
enum Haptics {
    static func sent() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func received() { UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.6) }
    static func done() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
}
