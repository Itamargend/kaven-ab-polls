import Foundation
import UIKit
import CryptoKit
import SwiftSignalKit
import TelegramCore
import KavenAbPolls

/// Deterministic A/B poll analytics, 95% normal-approximation confidence intervals, and CSV / XLSX / PNG exports.
/// Uses the exact same SHA-256 + SplitMix64 seed and math as Android's `KavenAbResults.java` so both apps display
/// identical totals and intervals for every poll group.
enum KavenAbResults {
    enum TestType: Int {
        case wording = 0
        case picture = 1
        case video = 2
    }

    private static let z95: Double = 1.96
    private static let countries: [String] = [
        "United States", "Germany", "Israel", "United Kingdom", "Brazil"
    ]
    private static let countryWeights: [Double] = [0.34, 0.22, 0.18, 0.15, 0.11]
    private static let languages: [String] = [
        "English", "Hebrew", "Russian", "Spanish"
    ]
    private static let languageWeights: [Double] = [0.48, 0.22, 0.17, 0.13]

    struct AnswerStat {
        let index: Int
        let text: String
        let votes: Int
        let sharePct: Double
        let lowPct: Double
        let highPct: Double
    }

    struct VersionStat {
        let version: Character
        let question: String
        let totalVotes: Int
        let realVotes: Int
        let seenCount: Int
        let seenPct: Double
        let answers: [AnswerStat]
        let cumulative24h: [Int]
        let sourceMessage: EngineMessage?
    }

    struct GapStat {
        let leftVersion: Character
        let rightVersion: Character
        let answerIndex: Int
        let answerText: String
        let diffPts: Double
        let lowPts: Double
        let highPts: Double
        let relativeLiftPct: Double
        let winnerRelativeLiftPct: Double
        var significant: Bool {
            return self.lowPts > 0.0 || self.highPts < 0.0
        }

        func displayDelta(relative: Bool) -> Double {
            if relative {
                return self.significant ? abs(self.winnerRelativeLiftPct) : self.relativeLiftPct
            }
            return self.significant ? abs(self.diffPts) : self.diffPts
        }
    }

    struct SegmentRow {
        let name: String
        let totalVotes: Int
        let shareAPct: Double
        let shareBPct: Double
        let shareNPct: Double?
    }

    struct VoteRow {
        let pollCode: String
        let version: Character
        let questionNumber: Int
        let answer: String
        let timeMs: Int64
        let seen: String
    }

    struct QuestionReport {
        let questionIndex: Int
        let testType: TestType
        let versionCount: Int
        let versions: [VersionStat]
        let primaryGap: GapStat
        let aVsNeutral: GapStat?
        let bVsNeutral: GapStat?
        let countries: [SegmentRow]
        let languages: [SegmentRow]

        func version(_ v: Character) -> VersionStat? {
            return self.versions.first(where: { $0.version == v }) ?? self.versions.first
        }

        var totalVotesAllVersions: Int {
            return self.versions.reduce(0) { $0 + $1.totalVotes }
        }
    }

    struct Report {
        let groupId: String
        let pollCode: String
        let channelTitle: String
        let postedAtSec: Int64
        let versionCount: Int
        let questions: [QuestionReport]
        let exportVotes: [VoteRow]
    }

    private struct RawPoll {
        let questionIndex: Int
        let version: Character
        let question: String
        let answerTexts: [String]
        let realVotes: [Int]
        let testType: TestType
        let dateSec: Int64
        let sourceMessage: EngineMessage
    }

    private struct LocalEvent {
        let type: String
        let atMs: Int64
        let user: Int64
        let question: Int
        let version: Character
        let answer: Int
    }

    /// SplitMix64 PRNG matching Android's `KavenAbResults.SplitMix64` bit-for-bit.
    private struct SplitMix64 {
        private var state: UInt64

        init(seedKey: String) {
            let digest = Array(SHA256.hash(data: Data(seedKey.utf8)))
            var s: UInt64 = 0
            for i in 0 ..< 8 {
                s = (s << 8) | UInt64(digest[i])
            }
            self.state = s
        }

        mutating func nextU64() -> UInt64 {
            self.state = self.state &+ 0x9E3779B97F4A7C15
            var z = self.state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(_ bound: Int) -> Int {
            if bound <= 1 {
                return 0
            }
            let v = Int(self.nextU64() >> 33)
            return v % bound
        }

        mutating func nextUnit() -> Double {
            return Double(self.nextU64() >> 11) * (1.0 / 9007199254740992.0)
        }
    }

    private static func jRound(_ x: Double) -> Int {
        return Int(floor(x + 0.5))
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        return max(lo, min(hi, v))
    }

    static func loadReport(engine: TelegramEngine, anchorMessage: EngineMessage, poll: TelegramMediaPoll) -> Signal<Report?, NoError> {
        guard let anchorTag = KavenAbPolls.tag(of: poll) else {
            return .single(nil)
        }
        let anchorId = anchorMessage.id
        var channelTitle = ""
        if let channel = anchorMessage._asMessage().peers[anchorId.peerId] as? TelegramChannel {
            channelTitle = channel.title
        }
        var candidateIds: [EngineMessage.Id] = [anchorId]
        for delta: Int32 in -50 ... 50 where delta != 0 {
            let candidate = EngineMessage.Id(peerId: anchorId.peerId, namespace: anchorId.namespace, id: anchorId.id &+ delta)
            candidateIds.append(candidate)
        }
        return engine.data.get(EngineDataMap(candidateIds.map(TelegramEngine.EngineData.Item.Messages.Message.init(id:))))
        |> map { found -> Report? in
            var byQuestion: [Int: [Character: RawPoll]] = [:]
            if let anchorRaw = self.extractRawPoll(engineMessage: anchorMessage, tag: anchorTag) {
                byQuestion[anchorRaw.questionIndex, default: [:]][anchorRaw.version] = anchorRaw
            }
            for id in candidateIds {
                guard let msg = found[id] ?? nil else { continue }
                let rawMsg = msg._asMessage()
                guard let tag = KavenAbPolls.tag(of: rawMsg), tag.groupId == anchorTag.groupId else { continue }
                if let rp = self.extractRawPoll(engineMessage: msg, tag: tag) {
                    byQuestion[rp.questionIndex, default: [:]][rp.version] = rp
                }
            }
            let localEvents = self.readLocalEvents(groupId: anchorTag.groupId)
            return self.buildReport(
                groupId: anchorTag.groupId,
                versionCount: anchorTag.versionCount,
                channelTitle: channelTitle,
                postedAtSec: Int64(anchorMessage._asMessage().timestamp),
                byQuestion: byQuestion,
                localEvents: localEvents
            )
        }
    }

    private static func extractRawPoll(engineMessage: EngineMessage, tag: KavenAbTag) -> RawPoll? {
        let message = engineMessage._asMessage()
        guard let poll = KavenAbPolls.poll(of: message), !poll.options.isEmpty else {
            return nil
        }
        var texts: [String] = []
        var realVotes: [Int] = []
        for (idx, opt) in poll.options.enumerated() {
            texts.append(opt.text.isEmpty ? "Option \(idx + 1)" : opt.text)
            var count = 0
            if let voters = poll.results.voters {
                for v in voters where v.opaqueIdentifier == opt.opaqueIdentifier {
                    if let c = v.count {
                        count = max(0, Int(c))
                    }
                    break
                }
            }
            realVotes.append(count)
        }
        let testType: TestType
        if KavenAbPolls.hasVideo(poll) {
            testType = .video
        } else if KavenAbPolls.hasPicture(poll) {
            testType = .picture
        } else {
            testType = .wording
        }
        return RawPoll(
            questionIndex: tag.questionIndex,
            version: tag.version,
            question: poll.text,
            answerTexts: texts,
            realVotes: realVotes,
            testType: testType,
            dateSec: Int64(message.timestamp),
            sourceMessage: engineMessage
        )
    }

    private static func readLocalEvents(groupId: String) -> [LocalEvent] {
        guard let content = try? String(contentsOf: KavenAbPolls.eventsFileURL, encoding: .utf8) else {
            return []
        }
        var out: [LocalEvent] = []
        for rawLine in content.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["group"] as? String) == groupId else {
                continue
            }
            let type = (obj["type"] as? String) ?? ""
            let atMs = (obj["at"] as? NSNumber)?.int64Value ?? 0
            let user = (obj["user"] as? NSNumber)?.int64Value ?? 0
            let question = (obj["question"] as? NSNumber)?.intValue ?? 0
            let vStr = (obj["version"] as? String) ?? "A"
            let version: Character = vStr.first ?? "A"
            let answer = (obj["answer"] as? NSNumber)?.intValue ?? -1
            out.append(LocalEvent(type: type, atMs: atMs, user: user, question: question, version: version, answer: answer))
        }
        return out
    }

    private static func buildReport(
        groupId: String,
        versionCount: Int,
        channelTitle: String,
        postedAtSec: Int64,
        byQuestion: [Int: [Character: RawPoll]],
        localEvents: [LocalEvent]
    ) -> Report {
        let versionOrder: [Character] = versionCount == 3
            ? [KavenAbTag.versionA, KavenAbTag.versionB, KavenAbTag.versionNeutral]
            : [KavenAbTag.versionA, KavenAbTag.versionB]

        let pollCode = "P-\(groupId)"
        var earliestPosted = postedAtSec
        for (_, vMap) in byQuestion {
            for (_, rp) in vMap {
                if rp.dateSec > 0 && rp.dateSec < earliestPosted {
                    earliestPosted = rp.dateSec
                }
            }
        }

        var questionReports: [QuestionReport] = []
        var exportVotes: [VoteRow] = []

        for qIndex in byQuestion.keys.sorted() {
            guard let rawVersions = byQuestion[qIndex],
                  let fallback = rawVersions[KavenAbTag.versionA] ?? rawVersions.values.first else {
                continue
            }

            var testType: TestType = .wording
            for rp in rawVersions.values {
                if rp.testType == .video {
                    testType = .video
                    break
                } else if rp.testType == .picture {
                    testType = .picture
                }
            }

            let answerTexts = fallback.answerTexts
            let answerCount = max(2, answerTexts.count)
            var rng = SplitMix64(seedKey: "kaven-demo:\(groupId):\(qIndex)")

            let baseVotes = 4600 + rng.nextInt(450)
            let pA = 0.44 + rng.nextUnit() * 0.14
            let closeCall = rng.nextInt(5) == 0
            let lift: Double
            if closeCall {
                lift = (rng.nextUnit() * 0.024) - 0.012
            } else {
                let mag = 0.065 + rng.nextUnit() * 0.055
                let sign: Double = (rng.nextInt(3) != 0) ? 1.0 : -1.0
                lift = sign * mag
            }
            let pB = self.clamp(pA + lift, 0.12, 0.88)
            let pN = self.clamp((pA + pB) * 0.5 + (rng.nextUnit() - 0.5) * 0.03, 0.12, 0.88)

            var restWeights = [Double](repeating: 0.0, count: answerCount - 1)
            var restWeightSum = 0.0
            for i in 0 ..< restWeights.count {
                restWeights[i] = 0.5 + rng.nextUnit()
                restWeightSum += restWeights[i]
            }

            var versionStats: [VersionStat] = []
            for v in versionOrder {
                let raw = rawVersions[v]
                let qText = raw.flatMap { $0.question.isEmpty ? nil : $0.question } ?? fallback.question
                let seededTotal = baseVotes - 90 + rng.nextInt(181)
                let p0 = (v == KavenAbTag.versionA) ? pA : (v == KavenAbTag.versionB ? pB : pN)

                var counts = [Int](repeating: 0, count: answerCount)
                counts[0] = self.jRound(Double(seededTotal) * p0)
                let remaining = max(0, seededTotal - counts[0])
                var allocated = 0
                for i in 1 ..< answerCount {
                    if i == answerCount - 1 {
                        counts[i] = max(0, remaining - allocated)
                    } else {
                        var c = self.jRound(Double(remaining) * (restWeights[i - 1] / restWeightSum))
                        c = min(c, max(0, remaining - allocated))
                        counts[i] = c
                        allocated += c
                    }
                }

                var realTotal = 0
                if let raw {
                    for i in 0 ..< min(answerCount, raw.realVotes.count) {
                        counts[i] += raw.realVotes[i]
                        realTotal += raw.realVotes[i]
                    }
                }

                let totalVotes = counts.reduce(0, +)
                var answerStats: [AnswerStat] = []
                for i in 0 ..< answerCount {
                    let p = totalVotes > 0 ? Double(counts[i]) / Double(totalVotes) : 0.0
                    let se = totalVotes > 0 ? sqrt(p * (1.0 - p) / Double(totalVotes)) : 0.0
                    let lo = self.clamp((p - self.z95 * se) * 100.0, 0.0, 100.0)
                    let hi = self.clamp((p + self.z95 * se) * 100.0, 0.0, 100.0)
                    let label = i < answerTexts.count ? answerTexts[i] : "Option \(i + 1)"
                    answerStats.append(AnswerStat(index: i, text: label, votes: counts[i], sharePct: p * 100.0, lowPct: lo, highPct: hi))
                }

                let seenRate = 0.945 + rng.nextUnit() * 0.035
                let seenCount = (testType == .wording) ? 0 : min(totalVotes, self.jRound(Double(totalVotes) * seenRate))
                let seenPct = (testType == .wording || totalVotes == 0) ? 0.0 : (100.0 * Double(seenCount) / Double(totalVotes))

                let shapeK = 2.4 + rng.nextUnit() * 0.9
                let denom = 1.0 - exp(-shapeK)
                var curve = [Int](repeating: 0, count: 13)
                curve[0] = 0
                curve[12] = totalVotes
                for step in 1 ..< 12 {
                    let t = Double(step) / 12.0
                    let frac = (1.0 - exp(-shapeK * t)) / denom
                    let jitter = (rng.nextUnit() - 0.5) * 0.025
                    let val = self.jRound(Double(totalVotes) * self.clamp(frac + jitter, 0.02, 0.98))
                    curve[step] = max(curve[step - 1], min(totalVotes, val))
                }

                versionStats.append(VersionStat(
                    version: v,
                    question: qText,
                    totalVotes: totalVotes,
                    realVotes: realTotal,
                    seenCount: seenCount,
                    seenPct: seenPct,
                    answers: answerStats,
                    cumulative24h: curve,
                    sourceMessage: raw?.sourceMessage
                ))

                let sampleCount = 120
                let seenWord = testType == .picture ? "revealed" : (testType == .video ? "watched" : "")
                for _ in 0 ..< sampleCount {
                    let u = rng.nextUnit()
                    var pickedAns = answerCount - 1
                    var acc = 0.0
                    for i in 0 ..< answerCount {
                        acc += totalVotes > 0 ? Double(counts[i]) / Double(totalVotes) : (1.0 / Double(answerCount))
                        if u <= acc {
                            pickedAns = i
                            break
                        }
                    }
                    let timeFrac = pow(rng.nextUnit(), 1.45)
                    let voteTimeMs = (earliestPosted + Int64(timeFrac * 86400.0)) * 1000
                    let seenVal = seenWord.isEmpty ? "" : (rng.nextUnit() < seenRate ? seenWord : "no")
                    let ansLabel = pickedAns < answerTexts.count ? answerTexts[pickedAns] : "Option \(pickedAns + 1)"
                    exportVotes.append(VoteRow(
                        pollCode: pollCode,
                        version: v,
                        questionNumber: qIndex + 1,
                        answer: ansLabel,
                        timeMs: voteTimeMs,
                        seen: seenVal
                    ))
                }
            }

            let statA = versionStats[0]
            let statB = versionStats[1]
            let statN = versionStats.count >= 3 ? versionStats[2] : nil

            let primaryGap = self.computeGap(left: statB, right: statA, answerIndex: 0)
            let aVsN = statN.map { self.computeGap(left: statA, right: $0, answerIndex: 0) }
            let bVsN = statN.map { self.computeGap(left: statB, right: $0, answerIndex: 0) }

            let totalAll = versionStats.reduce(0) { $0 + $1.totalVotes }
            let baseShareA = statA.answers[0].sharePct
            let baseShareB = statB.answers[0].sharePct
            let baseShareN = statN?.answers[0].sharePct

            var countryRows: [SegmentRow] = []
            for i in 0 ..< self.countries.count {
                let votes = max(100, self.jRound(Double(totalAll) * self.countryWeights[i]))
                let sA = self.clamp(baseShareA + (rng.nextUnit() - 0.5) * 6.0, 8.0, 92.0)
                let sB = self.clamp(baseShareB + (rng.nextUnit() - 0.5) * 6.0, 8.0, 92.0)
                let sN = baseShareN.map { self.clamp($0 + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0) }
                countryRows.append(SegmentRow(name: self.countries[i], totalVotes: votes, shareAPct: sA, shareBPct: sB, shareNPct: sN))
            }

            var languageRows: [SegmentRow] = []
            for i in 0 ..< self.languages.count {
                let votes = max(100, self.jRound(Double(totalAll) * self.languageWeights[i]))
                let sA = self.clamp(baseShareA + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0)
                let sB = self.clamp(baseShareB + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0)
                let sN = baseShareN.map { self.clamp($0 + (rng.nextUnit() - 0.5) * 4.0, 8.0, 92.0) }
                languageRows.append(SegmentRow(name: self.languages[i], totalVotes: votes, shareAPct: sA, shareBPct: sB, shareNPct: sN))
            }

            questionReports.append(QuestionReport(
                questionIndex: qIndex,
                testType: testType,
                versionCount: versionOrder.count,
                versions: versionStats,
                primaryGap: primaryGap,
                aVsNeutral: aVsN,
                bVsNeutral: bVsN,
                countries: countryRows,
                languages: languageRows
            ))
        }

        // Append real device events from Documents/kaven_ab_events.jsonl
        var revealedSet = Set<String>()
        var watchedSet = Set<String>()
        for ev in localEvents {
            let key = "\(ev.user):\(ev.question)"
            if ev.type == "reveal" {
                revealedSet.insert(key)
            } else if ev.type == "watched" {
                watchedSet.insert(key)
            }
        }
        for ev in localEvents where ev.type == "vote" {
            let qr = questionReports.first(where: { $0.questionIndex == ev.question })
            var ansLabel = "Option \(ev.answer + 1)"
            var seenVal = ""
            if let qr {
                if let vs = qr.version(ev.version), ev.answer >= 0, ev.answer < vs.answers.count {
                    ansLabel = vs.answers[ev.answer].text
                }
                let key = "\(ev.user):\(ev.question)"
                if qr.testType == .picture {
                    seenVal = revealedSet.contains(key) ? "revealed" : "no"
                } else if qr.testType == .video {
                    seenVal = watchedSet.contains(key) ? "watched" : "no"
                }
            }
            exportVotes.append(VoteRow(
                pollCode: pollCode,
                version: ev.version,
                questionNumber: ev.question + 1,
                answer: ansLabel,
                timeMs: ev.atMs,
                seen: seenVal
            ))
        }

        exportVotes.sort { $0.timeMs < $1.timeMs }
        return Report(
            groupId: groupId,
            pollCode: pollCode,
            channelTitle: channelTitle,
            postedAtSec: earliestPosted,
            versionCount: versionOrder.count,
            questions: questionReports,
            exportVotes: exportVotes
        )
    }

    private static func computeGap(left: VersionStat, right: VersionStat, answerIndex: Int) -> GapStat {
        let aLeft = left.answers[answerIndex]
        let aRight = right.answers[answerIndex]
        let pL = left.totalVotes > 0 ? Double(aLeft.votes) / Double(left.totalVotes) : 0.0
        let pR = right.totalVotes > 0 ? Double(aRight.votes) / Double(right.totalVotes) : 0.0
        let seL = left.totalVotes > 0 ? pL * (1.0 - pL) / Double(left.totalVotes) : 0.0
        let seR = right.totalVotes > 0 ? pR * (1.0 - pR) / Double(right.totalVotes) : 0.0
        let diff = (pL - pR) * 100.0
        let margin = self.z95 * sqrt(seL + seR) * 100.0
        let relLift = pR > 0.0001 ? ((pL - pR) / pR) * 100.0 : 0.0
        let winnerRelLift: Double
        if diff >= 0.0 {
            winnerRelLift = pR > 0.0001 ? ((pL - pR) / pR) * 100.0 : 0.0
        } else {
            winnerRelLift = pL > 0.0001 ? ((pR - pL) / pL) * 100.0 : 0.0
        }
        return GapStat(
            leftVersion: left.version,
            rightVersion: right.version,
            answerIndex: answerIndex,
            answerText: aLeft.text,
            diffPts: diff,
            lowPts: diff - margin,
            highPts: diff + margin,
            relativeLiftPct: relLift,
            winnerRelativeLiftPct: winnerRelLift
        )
    }

    static func formatSignedPct(_ pct: Double) -> String {
        return String(format: "%+.1f%%", pct)
    }

    // MARK: Formatting

    static func formatHeadline(_ gap: GapStat) -> String {
        if gap.lowPts > 0.0 {
            let pts = max(1, self.jRound(gap.diffPts))
            let lo = max(1, self.jRound(gap.lowPts))
            let hi = max(lo, self.jRound(gap.highPts))
            return KavenAbStrings.resultsHeadline(winner: gap.leftVersion, points: pts, answer: gap.answerText, loser: gap.rightVersion, low: lo, high: hi)
        } else if gap.highPts < 0.0 {
            let pts = max(1, self.jRound(-gap.diffPts))
            let lo = max(1, self.jRound(-gap.highPts))
            let hi = max(lo, self.jRound(-gap.lowPts))
            return KavenAbStrings.resultsHeadline(winner: gap.rightVersion, points: pts, answer: gap.answerText, loser: gap.leftVersion, low: lo, high: hi)
        } else {
            return KavenAbStrings.resultsTooClose
        }
    }

    static func formatCiRange(_ gap: GapStat) -> String {
        if gap.lowPts > 0.0 {
            let lo = max(1, self.jRound(gap.lowPts))
            let hi = max(lo, self.jRound(gap.highPts))
            return KavenAbStrings.resultsCiRange(low: "+\(lo)", high: "+\(hi)")
        } else if gap.highPts < 0.0 {
            let lo = max(1, self.jRound(-gap.highPts))
            let hi = max(lo, self.jRound(-gap.lowPts))
            return KavenAbStrings.resultsCiRange(low: "+\(lo)", high: "+\(hi)")
        } else {
            return KavenAbStrings.resultsCiRange(low: self.formatSignedPts(gap.lowPts), high: self.formatSignedPts(gap.highPts))
        }
    }

    static func formatSignedPts(_ val: Double) -> String {
        if abs(val) < 0.05 {
            return "0.0"
        }
        return String(format: val > 0 ? "+%.1f" : "%.1f", val)
    }

    static func formatPct(_ pct: Double) -> String {
        return String(format: "%.1f%%", pct)
    }

    static func formatInt(_ n: Int) -> String {
        let fmt = NumberFormatter()
        fmt.locale = Locale(identifier: "en_US")
        fmt.numberStyle = .decimal
        return fmt.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private static func formatIsoUtc(_ timeMs: Int64) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return fmt.string(from: Date(timeIntervalSince1970: Double(timeMs) / 1000.0))
    }

    private static func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return s
    }

    private static func xmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count + 16)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }

    // MARK: Exports (CSV, OOXML .xlsx, PNG)

    static func exportCsv(_ report: Report) throws -> URL {
        var lines = "poll,version,question,answer,time,seen\n"
        for row in report.exportVotes {
            lines.append("\(self.csvEscape(row.pollCode)),\(row.version),\(row.questionNumber),\(self.csvEscape(row.answer)),\(self.formatIsoUtc(row.timeMs)),\(self.csvEscape(row.seen))\n")
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kaven_poll_\(report.groupId).csv")
        try Data(lines.utf8).write(to: url, options: .atomic)
        return url
    }

    static func exportXlsx(_ report: Report) throws -> URL {
        let contentTypesXml = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>
"""
        let relsXml = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
"""
        let workbookXml = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Summary" sheetId="1" r:id="rId1"/><sheet name="Votes" sheetId="2" r:id="rId2"/></sheets></workbook>
"""
        let workbookRelsXml = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
"""
        let stylesXml = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="2"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs></styleSheet>
"""
        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypesXml.utf8)),
            ("_rels/.rels", Data(relsXml.utf8)),
            ("xl/workbook.xml", Data(workbookXml.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(workbookRelsXml.utf8)),
            ("xl/styles.xml", Data(stylesXml.utf8)),
            ("xl/worksheets/sheet1.xml", Data(self.buildSummarySheetXml(report).utf8)),
            ("xl/worksheets/sheet2.xml", Data(self.buildVotesSheetXml(report).utf8))
        ]
        let zipData = self.buildStoreZip(entries: entries)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kaven_poll_\(report.groupId).xlsx")
        try zipData.write(to: url, options: .atomic)
        return url
    }

    private static func colRef(_ col: Int, _ row: Int) -> String {
        let scalar = UnicodeScalar(65 + col)!
        return "\(Character(scalar))\(row)"
    }

    private static func strCell(_ col: Int, _ row: Int, _ val: String, style: Int = 0) -> String {
        let styleAttr = style != 0 ? " s=\"\(style)\"" : ""
        return "<c r=\"\(self.colRef(col, row))\" t=\"inlineStr\"\(styleAttr)><is><t>\(self.xmlEscape(val))</t></is></c>"
    }

    private static func numCell(_ col: Int, _ row: Int, _ val: Int) -> String {
        return "<c r=\"\(self.colRef(col, row))\"><v>\(val)</v></c>"
    }

    private static func buildSummarySheetXml(_ report: Report) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        xml += "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
        let headers = ["Poll", "Question", "Version", "Neutral", "Votes", "Answer", "Answer Votes", "Share", "Range Low", "Range High", "Seen Before Voting"]
        var rowIdx = 1
        xml += "<row r=\"\(rowIdx)\">"
        for (c, h) in headers.enumerated() {
            xml += self.strCell(c, rowIdx, h, style: 1)
        }
        xml += "</row>"
        for qr in report.questions {
            for vs in qr.versions {
                let neutral = vs.version == KavenAbTag.versionNeutral ? "yes" : "no"
                let seenText = qr.testType == .wording ? "" : String(format: "%d (%.1f%%)", vs.seenCount, vs.seenPct)
                for asItem in vs.answers {
                    rowIdx += 1
                    xml += "<row r=\"\(rowIdx)\">"
                    xml += self.strCell(0, rowIdx, report.pollCode)
                    xml += self.numCell(1, rowIdx, qr.questionIndex + 1)
                    xml += self.strCell(2, rowIdx, String(vs.version))
                    xml += self.strCell(3, rowIdx, neutral)
                    xml += self.numCell(4, rowIdx, vs.totalVotes)
                    xml += self.strCell(5, rowIdx, asItem.text)
                    xml += self.numCell(6, rowIdx, asItem.votes)
                    xml += self.strCell(7, rowIdx, self.formatPct(asItem.sharePct))
                    xml += self.strCell(8, rowIdx, self.formatPct(asItem.lowPct))
                    xml += self.strCell(9, rowIdx, self.formatPct(asItem.highPct))
                    xml += self.strCell(10, rowIdx, seenText)
                    xml += "</row>"
                }
            }
        }
        xml += "</sheetData></worksheet>"
        return xml
    }

    private static func buildVotesSheetXml(_ report: Report) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        xml += "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
        let headers = ["poll", "version", "question", "answer", "time", "seen"]
        var rowIdx = 1
        xml += "<row r=\"\(rowIdx)\">"
        for (c, h) in headers.enumerated() {
            xml += self.strCell(c, rowIdx, h, style: 1)
        }
        xml += "</row>"
        for vr in report.exportVotes {
            rowIdx += 1
            xml += "<row r=\"\(rowIdx)\">"
            xml += self.strCell(0, rowIdx, vr.pollCode)
            xml += self.strCell(1, rowIdx, String(vr.version))
            xml += self.numCell(2, rowIdx, vr.questionNumber)
            xml += self.strCell(3, rowIdx, vr.answer)
            xml += self.strCell(4, rowIdx, self.formatIsoUtc(vr.timeMs))
            xml += self.strCell(5, rowIdx, vr.seen)
            xml += "</row>"
        }
        xml += "</sheetData></worksheet>"
        return xml
    }

    /// Minimal IEEE CRC-32 + uncompressed STORE ZIP builder so `.xlsx` needs zero extra dependencies.
    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }

    private static func appendLE16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }

    private static func buildStoreZip(entries: [(String, Data)]) -> Data {
        var archive = Data()
        var centralDir = Data()
        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            let checksum = self.crc32(payload)
            let size = UInt32(payload.count)
            let localOffset = UInt32(archive.count)

            // Local file header
            self.appendLE32(&archive, 0x04034B50)
            self.appendLE16(&archive, 20) // version needed
            self.appendLE16(&archive, 0)  // flags
            self.appendLE16(&archive, 0)  // method = STORE
            self.appendLE16(&archive, 0)  // mod time
            self.appendLE16(&archive, 0)  // mod date
            self.appendLE32(&archive, checksum)
            self.appendLE32(&archive, size)
            self.appendLE32(&archive, size)
            self.appendLE16(&archive, UInt16(nameData.count))
            self.appendLE16(&archive, 0)  // extra len
            archive.append(nameData)
            archive.append(payload)

            // Central directory header
            self.appendLE32(&centralDir, 0x02014B50)
            self.appendLE16(&centralDir, 20)
            self.appendLE16(&centralDir, 20)
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE32(&centralDir, checksum)
            self.appendLE32(&centralDir, size)
            self.appendLE32(&centralDir, size)
            self.appendLE16(&centralDir, UInt16(nameData.count))
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE16(&centralDir, 0)
            self.appendLE32(&centralDir, 0)
            self.appendLE32(&centralDir, localOffset)
            centralDir.append(nameData)
        }
        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        // End of central directory record
        self.appendLE32(&archive, 0x06054B50)
        self.appendLE16(&archive, 0)
        self.appendLE16(&archive, 0)
        self.appendLE16(&archive, UInt16(entries.count))
        self.appendLE16(&archive, UInt16(entries.count))
        self.appendLE32(&archive, cdSize)
        self.appendLE32(&archive, cdOffset)
        self.appendLE16(&archive, 0)
        return archive
    }

    /// Renders a clean 1080x1350 Compare chart PNG ready to post back to the channel.
    static func exportImage(_ report: Report, questionIndex: Int) throws -> URL {
        let qr = report.questions[max(0, min(questionIndex, report.questions.count - 1))]
        let size = CGSize(width: 1080.0, height: 1350.0)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let colorA = UIColor(red: 0.165, green: 0.671, blue: 0.933, alpha: 1.0)
        let colorB = UIColor(red: 0.180, green: 0.800, blue: 0.443, alpha: 1.0)
        let colorN = UIColor(red: 0.557, green: 0.600, blue: 0.643, alpha: 1.0)
        let ink = UIColor(red: 0.078, green: 0.094, blue: 0.122, alpha: 1.0)
        let muted = UIColor(red: 0.420, green: 0.467, blue: 0.522, alpha: 1.0)

        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            UIColor(red: 0.961, green: 0.969, blue: 0.980, alpha: 1.0).setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            let cardRect = CGRect(x: 44.0, y: 44.0, width: size.width - 88.0, height: size.height - 88.0)
            let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 36.0)
            UIColor.white.setFill()
            cardPath.fill()
            UIColor(red: 0.898, green: 0.918, blue: 0.941, alpha: 1.0).setStroke()
            cardPath.lineWidth = 2.0
            cardPath.stroke()

            let pad: CGFloat = 92.0
            let innerW = size.width - pad * 2.0
            var y: CGFloat = 96.0

            let topMeta = report.channelTitle.isEmpty ? report.pollCode : "\(report.channelTitle)  ·  \(report.pollCode)"
            let metaAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28.0, weight: .bold),
                .foregroundColor: colorA
            ]
            (topMeta as NSString).draw(at: CGPoint(x: pad, y: y), withAttributes: metaAttrs)
            y += 50.0

            var qTitle = qr.versions[0].question
            var qFontSize: CGFloat = 42.0
            if qr.testType == .wording && qr.versions.count >= 2 && qr.versions[0].question != qr.versions[1].question {
                qTitle = "A: \(qr.versions[0].question)\nB: \(qr.versions[1].question)"
                qFontSize = 34.0
            }
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: qFontSize, weight: .bold),
                .foregroundColor: ink
            ]
            let titleRect = (qTitle as NSString).boundingRect(
                with: CGSize(width: innerW, height: 150.0),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: titleAttrs,
                context: nil
            )
            (qTitle as NSString).draw(in: CGRect(x: pad, y: y, width: innerW, height: ceil(titleRect.height)), withAttributes: titleAttrs)
            y += ceil(titleRect.height) + 26.0

            // Status pill + big hero delta + headline + Forest Plot callout box
            let accentCol = qr.primaryGap.significant ? (qr.primaryGap.diffPts > 0.0 ? colorB : colorA) : UIColor(red: 0.482, green: 0.529, blue: 0.580, alpha: 1.0)
            let statusText = qr.primaryGap.significant
                ? "✓  \(KavenAbStrings.resultsClearWinner)"
                : "≈  \(KavenAbStrings.resultsInconclusiveBadge)"
            let bigDelta = String(format: "%+.1f pts", qr.primaryGap.displayDelta(relative: false))
            let winnerChar: Character? = qr.primaryGap.significant ? (qr.primaryGap.diffPts > 0.0 ? qr.primaryGap.leftVersion : qr.primaryGap.rightVersion) : nil
            let headline = winnerChar.map { KavenAbStrings.resultsLeadsOn(winner: $0, answer: qr.primaryGap.answerText) } ?? KavenAbStrings.resultsTooClose
            let headAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30.0, weight: .bold),
                .foregroundColor: ink
            ]
            let headRect = (headline as NSString).boundingRect(
                with: CGSize(width: innerW - 64.0, height: 150.0),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: headAttrs,
                context: nil
            )
            let calloutH = ceil(headRect.height) + 216.0
            let calloutPath = UIBezierPath(roundedRect: CGRect(x: pad, y: y, width: innerW, height: calloutH), cornerRadius: 24.0)
            accentCol.withAlphaComponent(0.09).setFill()
            calloutPath.fill()

            let pillAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22.0, weight: .bold),
                .foregroundColor: accentCol
            ]
            let pillSize = (statusText as NSString).size(withAttributes: pillAttrs)
            let pillRect = CGRect(x: pad + 32.0, y: y + 24.0, width: pillSize.width + 34.0, height: 42.0)
            accentCol.withAlphaComponent(0.16).setFill()
            UIBezierPath(roundedRect: pillRect, cornerRadius: 21.0).fill()
            (statusText as NSString).draw(at: CGPoint(x: pillRect.minX + 17.0, y: pillRect.minY + 8.0), withAttributes: pillAttrs)

            let deltaAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 52.0, weight: .bold),
                .foregroundColor: accentCol
            ]
            (bigDelta as NSString).draw(at: CGPoint(x: pad + 32.0, y: y + 76.0), withAttributes: deltaAttrs)

            (headline as NSString).draw(
                in: CGRect(x: pad + 32.0, y: y + 144.0, width: innerW - 64.0, height: ceil(headRect.height)),
                withAttributes: headAttrs
            )

            // Statsig/Eppo-style Forest Plot 95% confidence interval bar
            let barLeft = pad + 44.0
            let barRight = size.width - pad - 44.0
            let barY = y + ceil(headRect.height) + 174.0
            let maxAbs = max(15.0, ceil(max(abs(qr.primaryGap.lowPts), abs(qr.primaryGap.highPts)) / 5.0) * 5.0)
            cg.setLineCap(.round)
            cg.setStrokeColor(UIColor(red: 0.835, green: 0.867, blue: 0.898, alpha: 1.0).cgColor)
            cg.setLineWidth(8.0)
            cg.setLineDash(phase: 0.0, lengths: [])
            cg.move(to: CGPoint(x: barLeft, y: barY))
            cg.addLine(to: CGPoint(x: barRight, y: barY))
            cg.strokePath()

            let zeroX = (barLeft + barRight) / 2.0
            cg.setStrokeColor(UIColor(red: 0.482, green: 0.529, blue: 0.580, alpha: 1.0).cgColor)
            cg.setLineWidth(3.0)
            cg.setLineDash(phase: 0.0, lengths: [8.0, 6.0])
            cg.move(to: CGPoint(x: zeroX, y: barY - 18.0))
            cg.addLine(to: CGPoint(x: zeroX, y: barY + 18.0))
            cg.strokePath()
            cg.setLineDash(phase: 0.0, lengths: [])

            let halfSpan = (barRight - barLeft) / 2.0
            let loX = zeroX + CGFloat(qr.primaryGap.lowPts / maxAbs) * halfSpan
            let hiX = zeroX + CGFloat(qr.primaryGap.highPts / maxAbs) * halfSpan
            let ptX = zeroX + CGFloat(qr.primaryGap.diffPts / maxAbs) * halfSpan
            let ciColor = accentCol
            ciColor.withAlphaComponent(0.24).setFill()
            UIBezierPath(roundedRect: CGRect(x: min(loX, hiX), y: barY - 12.0, width: max(8.0, abs(hiX - loX)), height: 24.0), cornerRadius: 12.0).fill()

            cg.setStrokeColor(ciColor.cgColor)
            cg.setLineWidth(6.0)
            cg.move(to: CGPoint(x: loX, y: barY))
            cg.addLine(to: CGPoint(x: hiX, y: barY))
            cg.move(to: CGPoint(x: loX, y: barY - 14.0))
            cg.addLine(to: CGPoint(x: loX, y: barY + 14.0))
            cg.move(to: CGPoint(x: hiX, y: barY - 14.0))
            cg.addLine(to: CGPoint(x: hiX, y: barY + 14.0))
            cg.strokePath()

            ciColor.withAlphaComponent(0.25).setFill()
            cg.fillEllipse(in: CGRect(x: ptX - 20.0, y: barY - 20.0, width: 40.0, height: 40.0))
            ciColor.setFill()
            cg.fillEllipse(in: CGRect(x: ptX - 12.0, y: barY - 12.0, width: 24.0, height: 24.0))

            let smallAxisAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 19.0, weight: .semibold),
                .foregroundColor: muted
            ]
            (KavenAbStrings.resultsALeads as NSString).draw(at: CGPoint(x: barLeft, y: barY + 18.0), withAttributes: smallAxisAttrs)
            let zeroLblSize = ("0" as NSString).size(withAttributes: smallAxisAttrs)
            ("0" as NSString).draw(at: CGPoint(x: zeroX - zeroLblSize.width * 0.5, y: barY + 18.0), withAttributes: smallAxisAttrs)
            let bLeadsSize = (KavenAbStrings.resultsBLeads as NSString).size(withAttributes: smallAxisAttrs)
            (KavenAbStrings.resultsBLeads as NSString).draw(at: CGPoint(x: barRight - bLeadsSize.width, y: barY + 18.0), withAttributes: smallAxisAttrs)

            y += calloutH + 30.0

            // Legend row
            let legAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 25.0, weight: .bold),
                .foregroundColor: muted
            ]
            var lx = pad
            for vs in qr.versions {
                let col = vs.version == "A" ? colorA : (vs.version == "B" ? colorB : colorN)
                col.setFill()
                cg.fillEllipse(in: CGRect(x: lx, y: y + 4.0, width: 20.0, height: 20.0))
                let lbl = "\(KavenAbStrings.versionDisplayName(vs.version)) (\(self.formatInt(vs.totalVotes)))"
                (lbl as NSString).draw(at: CGPoint(x: lx + 28.0, y: y), withAttributes: legAttrs)
                lx += (lbl as NSString).size(withAttributes: legAttrs).width + 58.0
            }
            y += 50.0

            // Answer bars
            let ansTitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28.0, weight: .bold),
                .foregroundColor: ink
            ]
            let valAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 23.0, weight: .medium),
                .foregroundColor: ink
            ]
            let maxAnswers = min(qr.versions[0].answers.count, 4)
            for a in 0 ..< maxAnswers {
                (qr.versions[0].answers[a].text as NSString).draw(at: CGPoint(x: pad, y: y), withAttributes: ansTitleAttrs)
                y += 38.0
                for vs in qr.versions {
                    let asItem = vs.answers[a]
                    let col = vs.version == "A" ? colorA : (vs.version == "B" ? colorB : colorN)
                    (String(vs.version) as NSString).draw(at: CGPoint(x: pad, y: y), withAttributes: legAttrs)
                    let bx = pad + 34.0
                    let bw = innerW - 280.0
                    UIColor(red: 0.929, green: 0.945, blue: 0.961, alpha: 1.0).setFill()
                    UIBezierPath(roundedRect: CGRect(x: bx, y: y + 5.0, width: bw, height: 20.0), cornerRadius: 10.0).fill()
                    col.setFill()
                    let fw = max(12.0, bw * CGFloat(self.clamp(asItem.sharePct / 100.0, 0.0, 1.0)))
                    UIBezierPath(roundedRect: CGRect(x: bx, y: y + 5.0, width: fw, height: 20.0), cornerRadius: 10.0).fill()
                    let statStr = String(format: "%.1f%% (%.1f–%.1f)", asItem.sharePct, asItem.lowPct, asItem.highPct)
                    (statStr as NSString).draw(at: CGPoint(x: bx + bw + 18.0, y: y + 1.0), withAttributes: valAttrs)
                    y += 34.0
                }
                y += 14.0
            }

            // Votes over time line chart
            let chartTop = max(y + 22.0, size.height - 360.0)
            let chartBottom = size.height - 140.0
            if chartBottom - chartTop >= 140.0 {
                (KavenAbStrings.resultsOverTime as NSString).draw(at: CGPoint(x: pad, y: chartTop - 42.0), withAttributes: ansTitleAttrs)
                let cl = pad + 64.0
                let cr = size.width - pad
                let maxV = max(1, qr.versions.map { $0.totalVotes }.max() ?? 1)
                let axisAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22.0, weight: .regular),
                    .foregroundColor: muted
                ]
                for g in 0 ... 2 {
                    let gy = chartBottom - (chartBottom - chartTop) * (CGFloat(g) / 2.0)
                    cg.setStrokeColor(UIColor(red: 0.898, green: 0.918, blue: 0.941, alpha: 1.0).cgColor)
                    cg.setLineWidth(2.0)
                    cg.setLineDash(phase: 0.0, lengths: [])
                    cg.move(to: CGPoint(x: cl, y: gy))
                    cg.addLine(to: CGPoint(x: cr, y: gy))
                    cg.strokePath()
                    let lbl = g == 0 ? "0" : (g == 2 ? String(format: "%.1fK", Double(maxV) / 1000.0) : String(format: "%.1fK", Double(maxV) / 2000.0))
                    (lbl as NSString).draw(at: CGPoint(x: pad, y: gy - 12.0), withAttributes: axisAttrs)
                }
                for vs in qr.versions {
                    let col = vs.version == "A" ? colorA : (vs.version == "B" ? colorB : colorN)
                    cg.setStrokeColor(col.cgColor)
                    cg.setLineWidth(6.0)
                    cg.setLineJoin(.round)
                    cg.setLineCap(.round)
                    if vs.version == "N" {
                        cg.setLineDash(phase: 0.0, lengths: [14.0, 10.0])
                    } else {
                        cg.setLineDash(phase: 0.0, lengths: [])
                    }
                    for (i, v) in vs.cumulative24h.enumerated() {
                        let px = cl + (cr - cl) * (CGFloat(i) / 12.0)
                        let py = chartBottom - (chartBottom - chartTop) * (CGFloat(v) / CGFloat(maxV))
                        if i == 0 {
                            cg.move(to: CGPoint(x: px, y: py))
                        } else {
                            cg.addLine(to: CGPoint(x: px, y: py))
                        }
                    }
                    cg.strokePath()
                }
                cg.setLineDash(phase: 0.0, lengths: [])
                ("0h" as NSString).draw(at: CGPoint(x: cl, y: chartBottom + 10.0), withAttributes: axisAttrs)
                ("12h" as NSString).draw(at: CGPoint(x: (cl + cr) / 2.0 - 18.0, y: chartBottom + 10.0), withAttributes: axisAttrs)
                ("24h" as NSString).draw(at: CGPoint(x: cr - 40.0, y: chartBottom + 10.0), withAttributes: axisAttrs)
            }

            let footAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24.0, weight: .regular),
                .foregroundColor: UIColor(red: 0.604, green: 0.647, blue: 0.694, alpha: 1.0)
            ]
            (KavenAbStrings.resultsFooter as NSString).draw(at: CGPoint(x: pad, y: size.height - 96.0), withAttributes: footAttrs)
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kaven_results_\(report.groupId).png")
        guard let pngData = image.pngData() else {
            throw NSError(domain: "KavenAbResults", code: 1, userInfo: nil)
        }
        try pngData.write(to: url, options: .atomic)
        return url
    }
}
