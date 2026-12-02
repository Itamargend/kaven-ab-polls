import Foundation
import SwiftSignalKit
import TelegramCore

/// Kaven A/B polls on the reader's side (see KAVEN.md): which version of a poll this account sees, the vote lock (a
/// version's picture stays blurred until tapped; its video has to be played to the end), and the event log. Same
/// rules as Android's `KavenAbPolls.java`.
public enum KavenAbPolls {
    public static func poll(of message: EngineRawMessage) -> TelegramMediaPoll? {
        return message.media.first(where: { $0 is TelegramMediaPoll }) as? TelegramMediaPoll
    }

    /// The tag of a poll with versions, or nil for an ordinary poll.
    public static func tag(of poll: TelegramMediaPoll) -> KavenAbTag? {
        for option in poll.options {
            if let tag = KavenAbTag.decode(option.opaqueIdentifier) {
                return tag
            }
        }
        return nil
    }

    public static func tag(of message: EngineRawMessage) -> KavenAbTag? {
        return self.poll(of: message).flatMap { self.tag(of: $0) }
    }

    public static func userId(_ accountPeerId: EnginePeer.Id) -> Int64 {
        return accountPeerId.id._internalGetInt64Value()
    }

    private static let cacheLock = NSLock()
    private static var knownQuestionCounts: [String: Int] = [:]
    private static var demoReaderLastCheck: TimeInterval = 0.0
    private static var demoReaderCached: Character?

    /// Optional debug/simulator-only demo reader override ("A", "B", or "N") via `--kaven-demo-reader=A`
    /// or `Documents/kaven_demo_reader.txt`. Returns nil in normal operation.
    public static func demoReaderVersion() -> Character? {
        #if DEBUG || targetEnvironment(simulator)
        for arg in ProcessInfo.processInfo.arguments {
            if arg.hasPrefix("--kaven-demo-reader=") {
                let val = arg.dropFirst("--kaven-demo-reader=".count).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if val == "A" { return KavenAbTag.versionA }
                if val == "B" { return KavenAbTag.versionB }
                if val == "N" { return KavenAbTag.versionNeutral }
            }
        }
        let now = Date().timeIntervalSinceReferenceDate
        self.cacheLock.lock()
        if now - self.demoReaderLastCheck < 0.5 {
            let cached = self.demoReaderCached
            self.cacheLock.unlock()
            return cached
        }
        self.demoReaderLastCheck = now
        self.cacheLock.unlock()

        var found: Character?
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let fileURL = docs.appendingPathComponent("kaven_demo_reader.txt")
            if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if trimmed == "A" {
                    found = KavenAbTag.versionA
                } else if trimmed == "B" {
                    found = KavenAbTag.versionB
                } else if trimmed == "N" {
                    found = KavenAbTag.versionNeutral
                }
            }
        }
        self.cacheLock.lock()
        self.demoReaderCached = found
        self.cacheLock.unlock()
        return found
        #else
        return nil
        #endif
    }

    /// Scans a batch of chat messages before hiding so we know how many questions each poll group has
    /// ("Question 1 of 3") and which questions this account has already answered or seen closed.
    public static func observeHistory(_ messages: [EngineRawMessage], accountPeerId: EnginePeer.Id) {
        for message in messages {
            self.observeMessage(message, accountPeerId: accountPeerId)
        }
    }

    public static func observeMessage(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) {
        guard let poll = self.poll(of: message), let tag = self.tag(of: poll) else {
            return
        }
        let countKey = self.questionCountKey(peerId: message.id.peerId, groupId: tag.groupId, accountPeerId: accountPeerId)
        let candidateCount = tag.questionIndex + 1
        self.cacheLock.lock()
        let prev = self.knownQuestionCounts[countKey]
        let stored = prev ?? max(1, UserDefaults.standard.integer(forKey: countKey))
        if candidateCount > stored {
            self.knownQuestionCounts[countKey] = candidateCount
            UserDefaults.standard.set(candidateCount, forKey: countKey)
        } else if prev == nil {
            self.knownQuestionCounts[countKey] = stored
        }
        self.cacheLock.unlock()

        let isVoted = poll.results.voters?.contains(where: { $0.selected }) ?? false
        if !self.isWrongVersion(message, accountPeerId: accountPeerId) && (isVoted || poll.isClosed) {
            self.markAnsweredQuiet(peerId: message.id.peerId, groupId: tag.groupId, questionIndex: tag.questionIndex, accountPeerId: accountPeerId)
        }
    }

    public static func questionCount(peerId: EnginePeer.Id, groupId: String, accountPeerId: EnginePeer.Id, minCount: Int = 1) -> Int {
        let countKey = self.questionCountKey(peerId: peerId, groupId: groupId, accountPeerId: accountPeerId)
        self.cacheLock.lock()
        defer { self.cacheLock.unlock() }
        if let cached = self.knownQuestionCounts[countKey] {
            return max(cached, minCount)
        }
        let stored = max(minCount, UserDefaults.standard.integer(forKey: countKey))
        self.knownQuestionCounts[countKey] = stored
        return stored
    }

    /// True when this message is a version of a poll that this account doesn't see.
    public static func isWrongVersion(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        guard let tag = self.tag(of: message) else {
            return false
        }
        if message.flags.contains(.Failed) {
            return false
        }
        if let forced = self.demoReaderVersion() {
            let target: Character = (forced == KavenAbTag.versionNeutral && tag.versionCount < 3) ? KavenAbTag.versionB : forced
            return target != tag.version
        }
        return tag.version(forUserId: self.userId(accountPeerId)) != tag.version
    }

    /// True when this is a follow-up question waiting for the reader to answer the question before it.
    public static func isWaitingPreviousQuestion(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        guard let poll = self.poll(of: message), let tag = self.tag(of: poll) else {
            return false
        }
        if message.flags.contains(.Failed) || tag.questionIndex <= 0 {
            return false
        }
        if poll.isClosed || (poll.results.voters?.contains(where: { $0.selected }) ?? false) {
            return false
        }
        return !self.isAnswered(peerId: message.id.peerId, groupId: tag.groupId, questionIndex: tag.questionIndex - 1, accountPeerId: accountPeerId)
    }

    /// True when this message should stay hidden from this account: either another version of the poll, or a follow-up
    /// question waiting for the previous question to be answered. A version that failed to send stays visible.
    public static func isHiddenVersion(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        return self.isWrongVersion(message, accountPeerId: accountPeerId) || self.isWaitingPreviousQuestion(message, accountPeerId: accountPeerId)
    }

    /// True only for channel owners/admins (or poll creator) on a sent versioned poll. Readers never see results.
    public static func canCompareResults(_ message: EngineRawMessage) -> Bool {
        if self.demoReaderVersion() != nil {
            return false
        }
        guard let poll = self.poll(of: message), self.tag(of: poll) != nil else {
            return false
        }
        if message.forwardInfo != nil || message.id.namespace != Namespaces.Message.Cloud || message.flags.contains(.Unsent) || message.flags.contains(.Failed) {
            return false
        }
        if poll.isCreator {
            return true
        }
        if let channel = message.peers[message.id.peerId] as? TelegramChannel {
            if channel.flags.contains(.isCreator) || (channel.adminRights?.rights.contains(.canPostMessages) == true) {
                return true
            }
        }
        return false
    }

    private static func answeredKey(peerId: EnginePeer.Id, groupId: String, questionIndex: Int, accountPeerId: EnginePeer.Id) -> String {
        return "kaven_ab_polls.\(accountPeerId.toInt64()).answered.\(peerId.toInt64()).\(groupId).\(questionIndex)"
    }

    private static func questionCountKey(peerId: EnginePeer.Id, groupId: String, accountPeerId: EnginePeer.Id) -> String {
        return "kaven_ab_polls.\(accountPeerId.toInt64()).qcount.\(peerId.toInt64()).\(groupId)"
    }

    public static func isAnswered(peerId: EnginePeer.Id, groupId: String, questionIndex: Int, accountPeerId: EnginePeer.Id) -> Bool {
        return UserDefaults.standard.object(forKey: self.answeredKey(peerId: peerId, groupId: groupId, questionIndex: questionIndex, accountPeerId: accountPeerId)) != nil
    }

    private static func markAnsweredQuiet(peerId: EnginePeer.Id, groupId: String, questionIndex: Int, accountPeerId: EnginePeer.Id) {
        let key = self.answeredKey(peerId: peerId, groupId: groupId, questionIndex: questionIndex, accountPeerId: accountPeerId)
        if UserDefaults.standard.object(forKey: key) == nil {
            UserDefaults.standard.set(NSNumber(value: self.nowMilliseconds()), forKey: key)
        }
    }

    public static func markAnswered(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) {
        guard let tag = self.tag(of: message) else {
            return
        }
        self.markAnsweredQuiet(peerId: message.id.peerId, groupId: tag.groupId, questionIndex: tag.questionIndex, accountPeerId: accountPeerId)
        let messageId = message.id
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: self.didChangeNotification, object: nil, userInfo: ["messageId": messageId, "reveal": true])
        }
    }

    // MARK: Deleting every version

    /// Deletes the messages, and for a poll with versions every other version too (KAVEN.md): otherwise the others
    /// stay in the chat for the readers assigned to them. The others are deleted the same way (for everyone or here).
    public static func deleteMessages(engine: TelegramEngine, messageIds: [EngineMessage.Id], type: InteractiveMessagesDeletionType, deleteAllInGroup: Bool = false) {
        let _ = (self.withOtherVersions(engine: engine, messageIds: messageIds)
        |> mapToSignal { messageIds -> Signal<Void, NoError> in
            return engine.messages.deleteMessagesInteractively(messageIds: messageIds, type: type, deleteAllInGroup: deleteAllInGroup)
        }).startStandalone()
    }

    /// The messages plus every other version and question of any poll with versions among them: same chat and poll group.
    /// Up to 10 questions × 3 versions = 30 messages are sent together, so search ±50 IDs around each deleted message.
    public static func withOtherVersions(engine: TelegramEngine, messageIds: [EngineMessage.Id]) -> Signal<[EngineMessage.Id], NoError> {
        return engine.data.get(EngineDataMap(messageIds.map(TelegramEngine.EngineData.Item.Messages.Message.init(id:))))
        |> mapToSignal { originals -> Signal<[EngineMessage.Id], NoError> in
            var polls: [(peerId: EnginePeer.Id, groupId: String)] = []
            var candidates: [EngineMessage.Id] = []
            for id in messageIds {
                guard let message = originals[id] ?? nil, let tag = self.tag(of: message._asMessage()) else {
                    continue
                }
                polls.append((id.peerId, tag.groupId))
                for delta: Int32 in -50 ... 50 where delta != 0 {
                    let candidate = EngineMessage.Id(peerId: id.peerId, namespace: id.namespace, id: id.id &+ delta)
                    if !messageIds.contains(candidate) && !candidates.contains(candidate) {
                        candidates.append(candidate)
                    }
                }
            }
            if candidates.isEmpty {
                return .single(messageIds)
            }
            return engine.data.get(EngineDataMap(candidates.map(TelegramEngine.EngineData.Item.Messages.Message.init(id:))))
            |> map { found -> [EngineMessage.Id] in
                var result = messageIds
                for candidate in candidates {
                    guard let message = found[candidate] ?? nil, let tag = self.tag(of: message._asMessage()) else {
                        continue
                    }
                    if polls.contains(where: { $0.peerId == candidate.peerId && $0.groupId == tag.groupId }) {
                        result.append(candidate)
                    }
                }
                return result
            }
        }
    }

    /// A version's picture or video sits on the question (an answer with media can't carry a tag).
    public static func hasPicture(_ poll: TelegramMediaPoll) -> Bool {
        return poll.attachedMedia is TelegramMediaImage
    }

    public static func hasVideo(_ poll: TelegramMediaPoll) -> Bool {
        if let file = poll.attachedMedia as? TelegramMediaFile, file.isVideo {
            return true
        }
        return false
    }

    /// What still stands between this account and the vote.
    public enum LockReason {
        case none
        /// The version's picture hasn't been tapped yet.
        case picture
        /// The version's video hasn't been played to the end yet.
        case video
    }

    /// The lock on a poll with versions. A poll already voted on, or closed, is never locked.
    public static func lockReason(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> LockReason {
        guard let poll = self.poll(of: message), self.tag(of: poll) != nil else {
            return .none
        }
        if poll.isClosed {
            return .none
        }
        if let voters = poll.results.voters, voters.contains(where: { $0.selected }) {
            return .none
        }
        if self.hasPicture(poll) {
            return self.isRevealed(message, accountPeerId: accountPeerId) ? .none : .picture
        }
        if self.hasVideo(poll) {
            return self.isWatched(message, accountPeerId: accountPeerId) ? .none : .video
        }
        return .none
    }

    /// True while this account can't vote yet.
    public static func isVoteLocked(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        return self.lockReason(message, accountPeerId: accountPeerId) != .none
    }

    // MARK: Reveal state, per account

    /// Keyed by the poll's group and question, not the message ID: a poll that was just posted has a temporary local
    /// ID until the server confirms it, and a tap made in that moment must still count afterwards.
    private static func revealKey(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> String {
        let prefix = "kaven_ab_polls.\(accountPeerId.toInt64()).revealed.\(message.id.peerId.toInt64())"
        if let tag = self.tag(of: message) {
            return "\(prefix).\(tag.groupId).\(tag.questionIndex)"
        }
        return "\(prefix).\(message.id.namespace).\(message.id.id)"
    }

    private static func watchedKey(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> String {
        return self.revealKey(message, accountPeerId: accountPeerId).replacingOccurrences(of: ".revealed.", with: ".watched.")
    }

    public static func isWatched(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        return UserDefaults.standard.object(forKey: self.watchedKey(message, accountPeerId: accountPeerId)) != nil
    }

    /// Posted on the main queue after a version's video was played to the end, with the message ID as `messageId`,
    /// so an open chat can unlock the poll.
    public static let didChangeNotification = Notification.Name("KavenAbPollsDidChange")

    /// Remembers that the version's video was played to the end, logs it, and tells open chats.
    public static func markWatched(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) {
        if self.isWatched(message, accountPeerId: accountPeerId) {
            return
        }
        let now = self.nowMilliseconds()
        UserDefaults.standard.set(NSNumber(value: now), forKey: self.watchedKey(message, accountPeerId: accountPeerId))
        self.logEvent(type: "watched", message: message, accountPeerId: accountPeerId, tag: self.tag(of: message), answerIndex: nil, at: now)
        let messageId = message.id
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: self.didChangeNotification, object: nil, userInfo: ["messageId": messageId])
        }
    }

    public static func isRevealed(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) -> Bool {
        return UserDefaults.standard.object(forKey: self.revealKey(message, accountPeerId: accountPeerId)) != nil
    }

    /// Remembers the tap on a version's picture and logs it.
    public static func markRevealed(_ message: EngineRawMessage, accountPeerId: EnginePeer.Id) {
        if self.isRevealed(message, accountPeerId: accountPeerId) {
            return
        }
        let now = self.nowMilliseconds()
        UserDefaults.standard.set(NSNumber(value: now), forKey: self.revealKey(message, accountPeerId: accountPeerId))
        self.logEvent(type: "reveal", message: message, accountPeerId: accountPeerId, tag: self.tag(of: message), answerIndex: nil, at: now)
    }

    // MARK: Event log

    /// One JSON line per reveal, vote or retracted vote, with the same fields as Android's log.
    public static var eventsFileURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("kaven_ab_events.jsonl")
    }

    private static let logQueue = DispatchQueue(label: "org.kaven.abpolls.log")

    /// Logs a vote (or, with no answers, a retracted vote) on a poll with versions.
    public static func logVote(_ message: EngineRawMessage, opaqueIdentifiers: [Data], accountPeerId: EnginePeer.Id) {
        guard let tag = self.tag(of: message) else {
            return
        }
        let now = self.nowMilliseconds()
        if opaqueIdentifiers.isEmpty {
            self.logEvent(type: "unvote", message: message, accountPeerId: accountPeerId, tag: tag, answerIndex: nil, at: now)
            return
        }
        for identifier in opaqueIdentifiers {
            let answerTag = KavenAbTag.decode(identifier)
            self.logEvent(type: "vote", message: message, accountPeerId: accountPeerId, tag: tag, answerIndex: answerTag?.answerIndex, at: now)
        }
        self.markAnswered(message, accountPeerId: accountPeerId)
    }

    /// Android's dialog ID for a chat: the user ID, or minus the group or channel ID.
    private static func dialogId(_ peerId: EnginePeer.Id) -> Int64 {
        let value = peerId.id._internalGetInt64Value()
        if peerId.namespace == Namespaces.Peer.CloudChannel || peerId.namespace == Namespaces.Peer.CloudGroup {
            return -value
        }
        return value
    }

    private static func nowMilliseconds() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    private static func logEvent(type: String, message: EngineRawMessage, accountPeerId: EnginePeer.Id, tag: KavenAbTag?, answerIndex: Int?, at: Int64) {
        var event: [String: Any] = [
            "type": type,
            "at": NSNumber(value: at),
            "user": NSNumber(value: self.userId(accountPeerId)),
            "dialog": NSNumber(value: self.dialogId(message.id.peerId)),
            "message": NSNumber(value: message.id.id)
        ]
        if let tag {
            event["group"] = tag.groupId
            event["question"] = tag.questionIndex
            event["version"] = String(tag.version)
        }
        if let answerIndex {
            event["answer"] = answerIndex
        }
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else {
            return
        }
        let url = self.eventsFileURL
        self.logQueue.async {
            var line = data
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer {
                    try? handle.close()
                }
                let _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }
}

/// Decides when a looping clip has been played to the end. Players loop clips of up to 30 seconds instead of ending
/// them, so the end counts as reached when the position comes within a quarter second of the end, or jumps back to
/// the start from the clip's last fifth. Same rule as Android's `KavenAbPolls.onVideoProgress`.
public final class KavenAbVideoWatcher {
    private var lastPosition: Double?

    public init() {
    }

    /// Feed the player's position and the clip's duration, in seconds; true once the end has been reached.
    public func update(position: Double, duration: Double) -> Bool {
        guard duration > 0.0, position >= 0.0 else {
            return false
        }
        let last = self.lastPosition
        self.lastPosition = position
        if position >= duration - 0.25 {
            return true
        }
        if let last, last >= duration * 0.8, position < last - 0.5 {
            return true
        }
        return false
    }
}

/// The feature's words in English and Hebrew (RTL). No keys are added to Telegram's localization files.
public enum KavenAbStrings {
    private static let langLock = NSLock()
    private static var languageCodeStorage: String?

    public static func setLanguageCode(_ code: String) {
        self.langLock.lock()
        self.languageCodeStorage = code.lowercased()
        self.langLock.unlock()
    }

    public static var isHebrew: Bool {
        self.langLock.lock()
        let code = self.languageCodeStorage
        self.langLock.unlock()
        if let code, !code.isEmpty {
            if code == "he" || code == "iw" || code.hasPrefix("he-") || code.hasPrefix("he_") {
                return true
            }
            if code != "en" {
                return false
            }
        }
        if let first = Locale.preferredLanguages.first?.lowercased() {
            return first.hasPrefix("he") || first.hasPrefix("iw")
        }
        return false
    }

    private static func t(_ en: String, _ he: String) -> String {
        return self.isHebrew ? he : en
    }

    public static var pollWithVersions: String { self.t("A/B test", "מבחן A/B") }
    public static var versions: String { self.t("A/B Test", "מבחן A/B") }
    public static var versionsInfo: String { self.t("Split readers across versions", "חלק קוראים בין גרסאות") }
    public static var versionsHeader: String { self.t("A/B TEST", "מבחן A/B") }
    public static var versionsFooter: String { "" }
    public static var versionBPlaceholder: String { self.t("Version B (variant)", "גרסה B (וריאנט)") }
    public static var neutralPlaceholder: String { self.t("Neutral", "ניטרלית") }
    public static var versionBNeeded: String { self.t("Give version B its own wording, picture or video.", "תן לגרסה B ניסוח, תמונה או סרטון משלה.") }
    public static var versionsNoAnswerMedia: String { self.t("Answer media is not available in A/B tests.", "מדיה בתשובות לא זמינה במבחני A/B.") }
    public static var versionsTooManyAnswers: String { self.t("An A/B test poll can have up to 12 answers.", "בסקר מבחן A/B יכולות להיות עד 12 תשובות.") }
    public static var revealHint: String { self.t("Tap to reveal", "הקש לחשיפה") }
    public static var revealFirst: String { self.t("Reveal picture to vote", "חשוף תמונה כדי להצביע") }
    public static var watchHint: String { self.t("Watch to vote", "צפה כדי להצביע") }
    public static var watchFirst: String { self.t("Watch video to vote", "צפה בסרטון כדי להצביע") }
    public static var modeWording: String { self.t("Wording", "ניסוח") }
    public static var modePicture: String { self.t("Picture", "תמונה") }
    public static var modeVideo: String { self.t("Video", "וידאו") }
    public static var modeHintWording: String { "" }
    public static var modeHintPicture: String { "" }
    public static var modeHintVideo: String { "" }
    public static var questionHeaderWording: String { self.t("QUESTIONS", "שאלות") }
    public static var questionHeaderShared: String { self.t("QUESTION", "שאלה") }
    public static var versionAWordingPlaceholder: String { self.t("Version A (control)", "גרסה A (ביקורת)") }
    public static var versionBWordingPlaceholder: String { self.t("Version B (variant)", "גרסה B (וריאנט)") }
    public static var versionAPicture: String { self.t("Version A (control)", "גרסה A (ביקורת)") }
    public static var versionBPicture: String { self.t("Version B (variant)", "גרסה B (וריאנט)") }
    public static var neutralPicture: String { self.t("Neutral", "ניטרלית") }
    public static var versionAVideo: String { self.t("Version A (control)", "גרסה A (ביקורת)") }
    public static var versionBVideo: String { self.t("Version B (variant)", "גרסה B (וריאנט)") }
    public static var neutralVideo: String { self.t("Neutral", "ניטרלית") }
    public static var pickPicture: String { self.t("Add picture", "הוסף תמונה") }
    public static var pickPictureOptional: String { self.t("Optional", "אופציונלי") }
    public static var pickVideo: String { self.t("Add video", "הוסף סרטון") }
    public static var pickVideoOptional: String { self.t("Optional", "אופציונלי") }
    public static var pictureSelected: String { self.t("Picture selected", "תמונה נבחרה") }
    public static var videoSelected: String { self.t("Video selected", "סרטון נבחר") }
    public static var uploading: String { self.t("Uploading…", "מעלה…") }
    public static var versionsFooterWording: String { "" }
    public static var versionsFooterPicture: String { "" }
    public static var versionsFooterVideo: String { "" }
    public static var pickPictureError: String { self.t("Pick a picture for a picture test.", "בחר תמונה למבחן תמונה.") }
    public static var pickVideoError: String { self.t("Pick a video for a video test.", "בחר סרטון למבחן וידאו.") }
    public static var versionBWordingNeeded: String { self.t("Write wording for version B.", "כתוב ניסוח עבור גרסה B.") }
    public static var picturesNeeded: String { self.t("Pick a picture for both version A and version B.", "בחר תמונה גם לגרסה A וגם לגרסה B.") }
    public static var videosNeeded: String { self.t("Pick a video for both version A and version B.", "בחר סרטון גם לגרסה A וגם לגרסה B.") }
    public static var wordingNoMedia: String { self.t("Remove media or switch to Picture or Video.", "הסר מדיה או עבור לתמונה או לווידאו.") }
    public static var anonymousTitle: String { self.t("Anonymous voting", "הצבעה אנונימית") }
    public static var anonymousInfo: String { self.t("Channel polls don't show voters.", "סקרים בערוץ לא מציגים מצביעים.") }
    public static var addQuestion: String { self.t("Add question", "הוסף שאלה") }
    public static var extraQuestionsInfo: String { "" }
    public static var removeQuestion: String { self.t("Remove", "הסר") }
    public static var followUpPlaceholder: String { self.t("Question", "שאלה") }
    public static var compareVersions: String { self.t("A/B Results", "תוצאות A/B") }

    // Preview sheet
    public static var previewVersions: String { self.t("Preview", "תצוגה מקדימה") }
    public static var previewTitle: String { self.t("Preview", "תצוגה מקדימה") }
    public static var previewVersionA: String { self.t("Version A", "גרסה A") }
    public static var previewVersionB: String { self.t("Version B", "גרסה B") }
    public static var previewNeutral: String { self.t("Neutral", "ניטרלית") }
    public static var previewResultsHidden: String { self.t("Results hidden until close", "התוצאות מוסתרות עד הסגירה") }
    public static var previewWordingNote: String { "" }
    public static var previewPictureNote: String { "" }
    public static var previewVideoNote: String { "" }
    public static var previewFollowUpNote: String { "" }
    public static var previewWatched: String { self.t("Watched · Unlocked", "נצפה · פתוח") }

    // Results & export
    public static var tabCompare: String { self.t("Compare", "השוואה") }
    public static var resultsTooClose: String { self.t("Too close to call", "צמוד מדי להכרעה") }
    public static var resultsConfidenceNote: String { self.t("95% confidence interval", "רווח סמך 95%") }
    public static var resultsClearWinner: String { self.t("Clear winner", "מנצח מובהק") }
    public static var resultsInconclusiveBadge: String { self.t("Too close to call", "צמוד מדי להכרעה") }
    public static var resultsWinnerTag: String { self.t("★ Winner", "★ מנצח") }
    public static var resultsALeads: String { self.t("← A leads", "A מובילה ←") }
    public static var resultsBLeads: String { self.t("B leads →", "→ B מובילה") }
    public static var resultsModeAbsolute: String { self.t("pts", "נק׳") }
    public static var resultsModeRelative: String { self.t("%", "%") }
    public static var resultsSplitLabel: String { self.t("Split", "חלוקה") }
    public static var resultsRevealedShort: String { self.t("Revealed", "נחשפו") }
    public static var resultsWatchedShort: String { self.t("Watched", "נצפו") }
    public static var resultsMarginShort: String { self.t("95% margin", "טווח 95%") }
    public static var resultsScrubHint: String { self.t("Drag chart to inspect hourly votes", "גרור על הגרף לבדיקה לפי שעה") }
    public static var resultsAnswersTitle: String { self.t("Answers by version", "תשובות לפי גרסה") }
    public static var resultsAnswersSingle: String { self.t("Answers", "תשובות") }
    public static var resultsVersusNeutral: String { self.t("Against neutral", "מול גרסה ניטרלית") }
    public static var resultsOverTime: String { self.t("Votes over time", "הצבעות לאורך זמן") }
    public static var resultsByCountry: String { self.t("By country", "לפי מדינה") }
    public static var resultsByLanguage: String { self.t("By language", "לפי שפה") }
    public static var resultsTotalVotes: String { self.t("Total votes", "סה״כ הצבעות") }
    public static var resultsRevealedBeforeVote: String { self.t("Revealed before voting", "חשפו לפני ההצבעה") }
    public static var resultsWatchedBeforeVote: String { self.t("Watched before voting", "צפו לפני ההצבעה") }
    public static var resultsShareOfTotal: String { self.t("Share of total", "חלק מהסך") }
    public static var resultsExportButton: String { self.t("Export results", "ייצוא תוצאות") }
    public static var resultsExportShort: String { self.t("Export", "ייצוא") }
    public static var resultsExportTitle: String { self.t("Export poll results", "ייצוא תוצאות הסקר") }
    public static var resultsExportCsv: String { "CSV (.csv)" }
    public static var resultsExportExcel: String { "Excel (.xlsx)" }
    public static var resultsExportImage: String { self.t("Results image (.png)", "תמונת תוצאות (.png)") }
    public static var resultsExportFailed: String { self.t("Could not export results.", "ייצוא התוצאות נכשל.") }
    public static var resultsTestWording: String { self.t("Wording test", "מבחן ניסוח") }
    public static var resultsTestPicture: String { self.t("Picture test", "מבחן תמונה") }
    public static var resultsTestVideo: String { self.t("Video test", "מבחן וידאו") }
    public static var resultsFooter: String { self.t("Kaven · A/B Poll Results", "Kaven · תוצאות סקר A/B") }

    public static func resultsLeadsOn(winner: Character, answer: String) -> String {
        if self.isHebrew {
            return "גרסה \(winner) מובילה · '\(answer)'"
        }
        return "Version \(winner) leads · '\(answer)'"
    }

    public static func resultsRelativeLift(_ pct: String, answer: String) -> String {
        if self.isHebrew {
            return "שיפור \(pct) · '\(answer)'"
        }
        return "\(pct) lift · '\(answer)'"
    }

    public static func resultsCiRange(low: String, high: String) -> String {
        if self.isHebrew {
            return "רווח סמך 95% · \(low) עד \(high) נק׳"
        }
        return "95% CI · \(low) to \(high) pts"
    }

    public static func countryFlag(_ name: String) -> String {
        switch name {
        case "United States": return "🇺🇸"
        case "Germany": return "🇩🇪"
        case "Israel": return "🇮🇱"
        case "United Kingdom": return "🇬🇧"
        case "Brazil": return "🇧🇷"
        default: return ""
        }
    }

    public static func questionHeader(_ number: Int) -> String {
        return self.isHebrew ? "שאלה \(number)" : "QUESTION \(number)"
    }

    public static func extraOptionPlaceholder(_ number: Int) -> String {
        return self.isHebrew ? "אפשרות \(number)" : "Option \(number)"
    }

    public static func extraQuestionNeeded(_ number: Int) -> String {
        return self.isHebrew
            ? "מלא את שאלה \(number) ולפחות 2 תשובות, או הסר אותה."
            : "Fill in question \(number) and at least 2 answers, or remove it."
    }

    public static func questionOf(_ number: Int, total: Int) -> String {
        return self.isHebrew ? "שאלה \(number) מתוך \(total)" : "Question \(number) of \(total)"
    }

    public static func questionNum(_ number: Int) -> String {
        return self.isHebrew ? "שאלה \(number)" : "Question \(number)"
    }

    public static func previewPost(questionCount: Int, versionCount: Int) -> String {
        return self.isHebrew ? "פרסם" : "Post"
    }

    public static func versionDisplayName(_ version: Character) -> String {
        if version == KavenAbTag.versionA { return self.previewVersionA }
        if version == KavenAbTag.versionB { return self.previewVersionB }
        return self.previewNeutral
    }

    public static func resultsHeadline(winner: Character, points: Int, answer: String, loser: Character, low: Int, high: Int) -> String {
        if self.isHebrew {
            return "גרסה \(winner) קיבלה \(points) נקודות יותר ב'\(answer)' מגרסה \(loser), טווח \(low) עד \(high)."
        }
        return "Version \(winner) got \(points) points more '\(answer)' than \(loser), range \(low) to \(high)."
    }

    public static func resultsTooCloseSub(diff: String, answer: String, low: String, high: String) -> String {
        if self.isHebrew {
            return "\(diff) נק׳ · '\(answer)'"
        }
        return "\(diff) pts · '\(answer)'"
    }

    public static func resultsVersionsMeta(testLabel: String, versionCount: Int, votes: String) -> String {
        if self.isHebrew {
            return "\(testLabel) · \(versionCount) גרסאות · \(votes) הצבעות"
        }
        return "\(testLabel) · \(versionCount) versions · \(votes) votes"
    }

    public static func resultsVotesCount(_ formatted: String) -> String {
        return self.isHebrew ? "\(formatted) הצבעות" : "\(formatted) votes"
    }

    public static func resultsRange(_ low: String, _ high: String) -> String {
        return self.isHebrew ? "\(low) עד \(high)" : "\(low) to \(high)"
    }

    public static func resultsVsNeutralRow(_ version: Character) -> String {
        return self.isHebrew ? "גרסה \(version) מול ניטרלית" : "Version \(version) vs Neutral"
    }

    public static func resultsPointsRange(diff: String, low: String, high: String) -> String {
        return self.isHebrew ? "\(diff) נק׳ (טווח \(low) עד \(high))" : "\(diff) pts (range \(low) to \(high))"
    }

    public static func resultsNoDelta(low: String, high: String) -> String {
        return self.isHebrew ? "צמוד מדי (\(low) עד \(high))" : "Too close to call (\(low) to \(high))"
    }

    public static func segmentName(_ name: String) -> String {
        guard self.isHebrew else { return name }
        switch name {
        case "United States": return "ארצות הברית"
        case "Germany": return "גרמניה"
        case "Israel": return "ישראל"
        case "United Kingdom": return "בריטניה"
        case "Brazil": return "ברזיל"
        case "English": return "אנגלית"
        case "Hebrew": return "עברית"
        case "Russian": return "רוסית"
        case "Spanish": return "ספרדית"
        default: return name
        }
    }

    public static func posted(versionCount: Int, seenVersion: Character) -> String {
        if seenVersion == KavenAbTag.versionNeutral {
            return self.isHebrew
                ? "מבחן A/B פורסם · צופה בניטרלית"
                : "A/B test posted · Viewing Neutral"
        } else {
            return self.isHebrew
                ? "מבחן A/B פורסם · צופה ב-\(seenVersion)"
                : "A/B test posted · Viewing \(seenVersion)"
        }
    }

    public static func postedMulti(questionCount: Int, versionCount: Int, seenVersion: Character) -> String {
        if seenVersion == KavenAbTag.versionNeutral {
            return self.isHebrew
                ? "מבחן A/B פורסם (\(questionCount) שאלות) · צופה בניטרלית"
                : "A/B test posted (\(questionCount) questions) · Viewing Neutral"
        } else {
            return self.isHebrew
                ? "מבחן A/B פורסם (\(questionCount) שאלות) · צופה ב-\(seenVersion)"
                : "A/B test posted (\(questionCount) questions) · Viewing \(seenVersion)"
        }
    }
}
