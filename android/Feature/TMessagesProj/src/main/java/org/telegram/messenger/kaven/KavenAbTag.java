package org.telegram.messenger.kaven;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.util.Arrays;

/**
 * Kaven A/B polls: the tag each answer of a versioned poll carries in its option bytes (see KAVEN.md).
 *
 * <p>Layout, 8 printable ASCII bytes: answer number ('0' + index); 'K' when the poll has versions A and B, or 'L'
 * when it also has a neutral version; a 4-character group ID (base62); question number ('0' + index); version
 * letter (A, B, or N for neutral). Example: {@code 3K7fQ20A}. Telegram's servers accept option bytes up to 8 bytes
 * long, so the tag can't grow. The answer number comes first because the app's vote-in-progress spinner matches
 * answers by the first byte. Each tag says how many versions exist, so a reader's version can be picked from one
 * message, before the other versions have loaded.
 */
public final class KavenAbTag {

    public static final int LENGTH = 8;
    public static final int GROUP_ID_LENGTH = 4;
    public static final int MAX_ANSWERS = 12;
    public static final int MAX_QUESTIONS = 10;

    public static final char VERSION_A = 'A';
    public static final char VERSION_B = 'B';
    public static final char VERSION_NEUTRAL = 'N';

    private static final byte MARKER_TWO_VERSIONS = 'K';
    private static final byte MARKER_THREE_VERSIONS = 'L';
    private static final char[] TWO_VERSIONS = {VERSION_A, VERSION_B};
    private static final char[] THREE_VERSIONS = {VERSION_A, VERSION_B, VERSION_NEUTRAL};
    private static final String BASE62 = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    private static final SecureRandom random = new SecureRandom();

    public final int answerIndex;
    public final String groupId;
    public final int questionIndex;
    public final char version;
    public final int versionCount;

    private KavenAbTag(int answerIndex, String groupId, int questionIndex, char version, int versionCount) {
        this.answerIndex = answerIndex;
        this.groupId = groupId;
        this.questionIndex = questionIndex;
        this.version = version;
        this.versionCount = versionCount;
    }

    /** The versions of this poll: A and B, plus N when it has a neutral version. */
    public char[] versions() {
        return (versionCount == 3 ? THREE_VERSIONS : TWO_VERSIONS).clone();
    }

    /** A new random group ID that links the versions of one poll. */
    public static String newGroupId() {
        StringBuilder builder = new StringBuilder(GROUP_ID_LENGTH);
        for (int i = 0; i < GROUP_ID_LENGTH; i++) {
            builder.append(BASE62.charAt(random.nextInt(BASE62.length())));
        }
        return builder.toString();
    }

    /** @param versionCount 2 (versions A and B) or 3 (A, B and neutral). */
    public static byte[] encode(int answerIndex, String groupId, int questionIndex, char version, int versionCount) {
        if (answerIndex < 0 || answerIndex >= MAX_ANSWERS) {
            throw new IllegalArgumentException("answerIndex out of range: " + answerIndex);
        }
        if (questionIndex < 0 || questionIndex >= MAX_QUESTIONS) {
            throw new IllegalArgumentException("questionIndex out of range: " + questionIndex);
        }
        if (!isGroupId(groupId)) {
            throw new IllegalArgumentException("bad groupId: " + groupId);
        }
        if (versionCount != 2 && versionCount != 3) {
            throw new IllegalArgumentException("versionCount must be 2 or 3: " + versionCount);
        }
        if (!isVersion(version) || version == VERSION_NEUTRAL && versionCount != 3) {
            throw new IllegalArgumentException("bad version " + version + " for " + versionCount + " versions");
        }
        byte[] option = new byte[LENGTH];
        option[0] = (byte) ('0' + answerIndex);
        option[1] = versionCount == 3 ? MARKER_THREE_VERSIONS : MARKER_TWO_VERSIONS;
        for (int i = 0; i < GROUP_ID_LENGTH; i++) {
            option[2 + i] = (byte) groupId.charAt(i);
        }
        option[6] = (byte) ('0' + questionIndex);
        option[7] = (byte) version;
        return option;
    }

    /** The tag in these option bytes, or null when they belong to an ordinary poll answer. */
    public static KavenAbTag decode(byte[] option) {
        if (option == null || option.length != LENGTH) {
            return null;
        }
        final int versionCount;
        if (option[1] == MARKER_TWO_VERSIONS) {
            versionCount = 2;
        } else if (option[1] == MARKER_THREE_VERSIONS) {
            versionCount = 3;
        } else {
            return null;
        }
        int answerIndex = option[0] - '0';
        int questionIndex = option[6] - '0';
        char version = (char) option[7];
        if (answerIndex < 0 || answerIndex >= MAX_ANSWERS || questionIndex < 0 || questionIndex >= MAX_QUESTIONS) {
            return null;
        }
        if (!isVersion(version) || version == VERSION_NEUTRAL && versionCount != 3) {
            return null;
        }
        char[] group = new char[GROUP_ID_LENGTH];
        for (int i = 0; i < GROUP_ID_LENGTH; i++) {
            char c = (char) option[2 + i];
            if (BASE62.indexOf(c) < 0) {
                return null;
            }
            group[i] = c;
        }
        return new KavenAbTag(answerIndex, new String(group), questionIndex, version, versionCount);
    }

    /** The version this reader sees of the poll this tag belongs to. */
    public char versionFor(long userId) {
        return pickVersion(userId, groupId, versions());
    }

    /**
     * The version a reader sees: the first 4 bytes of SHA-256("userId:groupId"), as an unsigned number,
     * modulo the number of versions. The same reader always gets the same version of a poll, and each poll
     * splits readers afresh. Not CRC32 (the app's answer-shuffle recipe): CRC32 is linear, so changing the
     * group ID flips every reader's result the same way and the same people would land in A every time.
     * iOS computes the same value, so a reader gets the same version on both apps.
     */
    public static char pickVersion(long userId, String groupId, char[] versions) {
        if (versions == null || versions.length == 0) {
            throw new IllegalArgumentException("no versions");
        }
        char[] sorted = versions.clone();
        Arrays.sort(sorted);
        byte[] digest;
        try {
            digest = MessageDigest.getInstance("SHA-256").digest((userId + ":" + groupId).getBytes(StandardCharsets.UTF_8));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
        long value = ((digest[0] & 0xFFL) << 24) | ((digest[1] & 0xFFL) << 16) | ((digest[2] & 0xFFL) << 8) | (digest[3] & 0xFFL);
        return sorted[(int) (value % sorted.length)];
    }

    public static boolean isVersion(char c) {
        return c == VERSION_A || c == VERSION_B || c == VERSION_NEUTRAL;
    }

    private static boolean isGroupId(String groupId) {
        if (groupId == null || groupId.length() != GROUP_ID_LENGTH) {
            return false;
        }
        for (int i = 0; i < GROUP_ID_LENGTH; i++) {
            if (BASE62.indexOf(groupId.charAt(i)) < 0) {
                return false;
            }
        }
        return true;
    }
}
