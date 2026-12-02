import Foundation
import CryptoKit

/// Kaven A/B polls: the tag each answer of a poll with versions carries in its option bytes (see KAVEN.md).
///
/// Layout, 8 printable ASCII bytes: answer number ("0" + index); "K" when the poll has versions A and B, or "L"
/// when it also has a neutral version; a 4-character group ID (base62); question number ("0" + index); version
/// letter (A, B, or N for neutral). Example: `3K7fQ20A`. Telegram's servers accept option bytes up to 8 bytes long,
/// so the tag can't grow. Each tag says how many versions exist, so a reader's version can be picked from one
/// message, before the other versions have loaded. Same format as Android's `KavenAbTag.java`.
public struct KavenAbTag: Equatable {
    public static let length = 8
    public static let groupIdLength = 4
    public static let maxAnswers = 12
    public static let maxQuestions = 10

    public static let versionA: Character = "A"
    public static let versionB: Character = "B"
    public static let versionNeutral: Character = "N"

    private static let markerTwoVersions: UInt8 = 0x4B // "K"
    private static let markerThreeVersions: UInt8 = 0x4C // "L"
    private static let digitZero: UInt8 = 0x30 // "0"
    private static let base62 = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)

    public let answerIndex: Int
    public let groupId: String
    public let questionIndex: Int
    public let version: Character
    public let versionCount: Int

    /// The versions of this poll: A and B, plus N when it has a neutral version.
    public var versions: [Character] {
        return KavenAbTag.versions(count: self.versionCount)
    }

    public static func versions(count: Int) -> [Character] {
        if count == 3 {
            return [versionA, versionB, versionNeutral]
        } else {
            return [versionA, versionB]
        }
    }

    /// A new random group ID that links the versions of one poll.
    public static func newGroupId() -> String {
        var bytes: [UInt8] = []
        for _ in 0 ..< groupIdLength {
            bytes.append(base62.randomElement()!)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The option bytes for one answer, or nil when an argument is out of range.
    /// `versionCount`: 2 (versions A and B) or 3 (A, B and neutral).
    public static func encode(answerIndex: Int, groupId: String, questionIndex: Int, version: Character, versionCount: Int) -> Data? {
        guard answerIndex >= 0, answerIndex < maxAnswers, questionIndex >= 0, questionIndex < maxQuestions else {
            return nil
        }
        guard isGroupId(groupId), versionCount == 2 || versionCount == 3 else {
            return nil
        }
        guard isVersion(version), !(version == versionNeutral && versionCount != 3), let versionByte = version.asciiValue else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: length)
        bytes[0] = digitZero + UInt8(answerIndex)
        bytes[1] = versionCount == 3 ? markerThreeVersions : markerTwoVersions
        let group = Array(groupId.utf8)
        for i in 0 ..< groupIdLength {
            bytes[2 + i] = group[i]
        }
        bytes[6] = digitZero + UInt8(questionIndex)
        bytes[7] = versionByte
        return Data(bytes)
    }

    /// The tag in these option bytes, or nil when they belong to an ordinary poll answer.
    public static func decode(_ option: Data) -> KavenAbTag? {
        guard option.count == length else {
            return nil
        }
        let bytes = [UInt8](option)
        let versionCount: Int
        if bytes[1] == markerTwoVersions {
            versionCount = 2
        } else if bytes[1] == markerThreeVersions {
            versionCount = 3
        } else {
            return nil
        }
        let answerIndex = Int(bytes[0]) - Int(digitZero)
        let questionIndex = Int(bytes[6]) - Int(digitZero)
        guard answerIndex >= 0, answerIndex < maxAnswers, questionIndex >= 0, questionIndex < maxQuestions else {
            return nil
        }
        let version = Character(Unicode.Scalar(bytes[7]))
        guard isVersion(version), !(version == versionNeutral && versionCount != 3) else {
            return nil
        }
        let group = Array(bytes[2 ..< 2 + groupIdLength])
        guard group.allSatisfy({ base62.contains($0) }) else {
            return nil
        }
        return KavenAbTag(answerIndex: answerIndex, groupId: String(decoding: group, as: UTF8.self), questionIndex: questionIndex, version: version, versionCount: versionCount)
    }

    /// The version this reader sees of the poll this tag belongs to.
    public func version(forUserId userId: Int64) -> Character {
        return KavenAbTag.pickVersion(userId: userId, groupId: self.groupId, versions: self.versions)
    }

    /// The version a reader sees: the first 4 bytes of SHA-256("userId:groupId"), as an unsigned number, modulo the
    /// number of versions (sorted). The same reader always gets the same version of a poll, and each poll splits
    /// readers afresh. Android computes the same value, so a reader gets the same version on both apps.
    public static func pickVersion(userId: Int64, groupId: String, versions: [Character]) -> Character {
        precondition(!versions.isEmpty, "no versions")
        let sorted = versions.sorted()
        let digest = Array(SHA256.hash(data: Data("\(userId):\(groupId)".utf8)))
        let value = (UInt32(digest[0]) << 24) | (UInt32(digest[1]) << 16) | (UInt32(digest[2]) << 8) | UInt32(digest[3])
        return sorted[Int(value % UInt32(sorted.count))]
    }

    public static func isVersion(_ c: Character) -> Bool {
        return c == versionA || c == versionB || c == versionNeutral
    }

    private static func isGroupId(_ groupId: String) -> Bool {
        let bytes = Array(groupId.utf8)
        return bytes.count == groupIdLength && bytes.allSatisfy({ base62.contains($0) })
    }
}
