package org.telegram.messenger.kaven;

import android.content.Context;
import android.content.SharedPreferences;
import android.text.TextUtils;

import org.json.JSONObject;
import org.telegram.SQLite.SQLiteCursor;
import org.telegram.SQLite.SQLiteDatabase;
import org.telegram.messenger.AndroidUtilities;
import org.telegram.messenger.ApplicationLoader;
import org.telegram.messenger.BuildVars;
import org.telegram.messenger.FileLog;
import org.telegram.messenger.MessageObject;
import org.telegram.messenger.MessagesController;
import org.telegram.messenger.MessagesStorage;
import org.telegram.messenger.NotificationCenter;
import org.telegram.messenger.UserConfig;
import org.telegram.messenger.Utilities;
import org.telegram.tgnet.NativeByteBuffer;
import org.telegram.tgnet.TLRPC;

import java.io.File;
import java.io.FileWriter;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.Locale;
import java.util.WeakHashMap;

/**
 * Kaven A/B polls on the reader's side (KAVEN.md, decision 7): each account sees one version of a versioned poll,
 * and the app hides the others. A version with a picture stays blurred until the reader taps it; a version with a
 * video has to be played to the end. Only then can they vote. The tap, the end of the clip and the vote are logged.
 */
public final class KavenAbPolls {

    private static final String PREFERENCES = "kaven_ab_polls";
    /** One JSON object per line, in the app's files folder: reveals and votes on versioned polls. */
    public static final String EVENTS_FILE = "kaven_ab_events.jsonl";
    /** Optional debug-only file ("A", "B", or "N") that switches this device into Reader view for testing/recording. */
    public static final String DEMO_READER_FILE = "kaven_demo_reader.txt";
    private static long demoReaderLastCheckMs;
    private static char demoReaderCachedVersion;

    /** Returns 'A', 'B', or 'N' only when the opt-in debug demo-reader file exists; 0 in normal operation. */
    public static char demoReaderVersion() {
        if (!BuildVars.DEBUG_VERSION || ApplicationLoader.applicationContext == null) {
            return 0;
        }
        long now = System.currentTimeMillis();
        if (now - demoReaderLastCheckMs < 500L) {
            return demoReaderCachedVersion;
        }
        demoReaderLastCheckMs = now;
        char result = 0;
        try {
            File file = new File(ApplicationLoader.getFilesDirFixed(), DEMO_READER_FILE);
            if (file.exists() && file.isFile()) {
                try (java.io.BufferedReader br = new java.io.BufferedReader(new java.io.FileReader(file))) {
                    String line = br.readLine();
                    if (line != null) {
                        String trimmed = line.trim().toUpperCase(Locale.US);
                        if ("A".equals(trimmed)) {
                            result = KavenAbTag.VERSION_A;
                        } else if ("B".equals(trimmed)) {
                            result = KavenAbTag.VERSION_B;
                        } else if ("N".equals(trimmed)) {
                            result = KavenAbTag.VERSION_NEUTRAL;
                        }
                    }
                }
            }
        } catch (Exception ignore) {
        }
        demoReaderCachedVersion = result;
        return result;
    }

    private KavenAbPolls() {
    }

    /** The tag of a versioned poll, or null for any other message. */
    public static KavenAbTag tagOf(MessageObject messageObject) {
        if (messageObject == null || messageObject.messageOwner == null) {
            return null;
        }
        return tagOf(messageObject.messageOwner.media);
    }

    /** The tag of a versioned poll, or null. Any answer may carry it: an answer with media has server-chosen bytes. */
    public static KavenAbTag tagOf(TLRPC.MessageMedia media) {
        if (!(media instanceof TLRPC.TL_messageMediaPoll)) {
            return null;
        }
        TLRPC.Poll poll = ((TLRPC.TL_messageMediaPoll) media).poll;
        if (poll == null || poll.answers == null) {
            return null;
        }
        for (int a = 0, N = poll.answers.size(); a < N; a++) {
            TLRPC.PollAnswer answer = poll.answers.get(a);
            KavenAbTag tag = answer != null ? KavenAbTag.decode(answer.option) : null;
            if (tag != null) {
                return tag;
            }
        }
        return null;
    }

    private static final HashMap<String, Integer> knownQuestionCounts = new HashMap<>();

    /**
     * Scans a batch of chat messages before hiding so we know how many questions each poll group has
     * ("Question 1 of 3") and which questions this account has already answered or seen closed.
     */
    public static void observeMessages(ArrayList<MessageObject> list, int account) {
        if (list == null || list.isEmpty()) {
            return;
        }
        for (int i = 0, N = list.size(); i < N; i++) {
            observeMessage(list.get(i), account);
        }
    }

    public static void observeMessage(MessageObject messageObject, int account) {
        final KavenAbTag tag = tagOf(messageObject);
        if (tag == null) {
            return;
        }
        final long dialogId = messageObject.getDialogId();
        final int candidateCount = tag.questionIndex + 1;
        final String countKey = questionCountKey(dialogId, tag.groupId);
        synchronized (knownQuestionCounts) {
            final Integer prev = knownQuestionCounts.get(countKey);
            final int stored = prev != null ? prev : preferences(account).getInt(countKey, 1);
            if (candidateCount > stored) {
                knownQuestionCounts.put(countKey, candidateCount);
                preferences(account).edit().putInt(countKey, candidateCount).apply();
            } else if (prev == null) {
                knownQuestionCounts.put(countKey, stored);
            }
        }
        if (!isWrongVersion(messageObject, account) && (messageObject.isVoted() || isClosed(messageObject))) {
            markAnsweredQuiet(dialogId, tag.groupId, tag.questionIndex, account);
        }
    }

    /** Total questions known for this poll's group (at least tag.questionIndex + 1). */
    public static int questionCount(MessageObject messageObject, int account) {
        final KavenAbTag tag = tagOf(messageObject);
        if (tag == null) {
            return 1;
        }
        final String countKey = questionCountKey(messageObject.getDialogId(), tag.groupId);
        final int minCount = tag.questionIndex + 1;
        synchronized (knownQuestionCounts) {
            Integer cached = knownQuestionCounts.get(countKey);
            if (cached == null) {
                cached = preferences(account).getInt(countKey, minCount);
                knownQuestionCounts.put(countKey, Math.max(cached, minCount));
            }
            return Math.max(cached, minCount);
        }
    }

    private static boolean isClosed(MessageObject messageObject) {
        if (messageObject == null || messageObject.messageOwner == null || !(messageObject.messageOwner.media instanceof TLRPC.TL_messageMediaPoll)) {
            return false;
        }
        TLRPC.Poll poll = ((TLRPC.TL_messageMediaPoll) messageObject.messageOwner.media).poll;
        return poll != null && poll.closed;
    }

    /** True when the message is a version of a poll that this account is not assigned to see. */
    public static boolean isWrongVersion(MessageObject messageObject, int account) {
        KavenAbTag tag = tagOf(messageObject);
        if (tag == null || messageObject.isSendError()) {
            return false;
        }
        char demo = demoReaderVersion();
        if (demo != 0) {
            char assigned = (demo == KavenAbTag.VERSION_NEUTRAL && tag.versionCount < 3) ? KavenAbTag.VERSION_B : demo;
            return assigned != tag.version;
        }
        return tag.versionFor(UserConfig.getInstance(account).getClientUserId()) != tag.version;
    }

    /** True when this is a follow-up question waiting for the reader to answer the question before it. */
    public static boolean isWaitingPreviousQuestion(MessageObject messageObject, int account) {
        KavenAbTag tag = tagOf(messageObject);
        if (tag == null || messageObject.isSendError() || tag.questionIndex <= 0) {
            return false;
        }
        if (messageObject.isVoted() || isClosed(messageObject)) {
            return false;
        }
        return !isAnswered(messageObject.getDialogId(), tag.groupId, tag.questionIndex - 1, account);
    }

    /**
     * True when the message should stay hidden from this account: either another version of the poll, or a follow-up
     * question waiting for the previous question to be answered. Failed sends stay visible so they can be retried.
     */
    public static boolean isHiddenVersion(MessageObject messageObject, int account) {
        return isWrongVersion(messageObject, account) || isWaitingPreviousQuestion(messageObject, account);
    }

    /** True only for channel owners/admins (or poll creator) on a sent versioned poll. Readers never see results. */
    public static boolean canCompareResults(MessageObject messageObject, int account) {
        if (demoReaderVersion() != 0) {
            return false;
        }
        if (messageObject == null || messageObject.messageOwner == null || messageObject.isForwarded() || !messageObject.isSent()) {
            return false;
        }
        if (tagOf(messageObject) == null) {
            return false;
        }
        if (messageObject.messageOwner.media instanceof TLRPC.TL_messageMediaPoll) {
            TLRPC.Poll poll = ((TLRPC.TL_messageMediaPoll) messageObject.messageOwner.media).poll;
            if (poll != null && poll.creator) {
                return true;
            }
        }
        long dialogId = messageObject.getDialogId();
        if (dialogId < 0) {
            TLRPC.Chat chat = MessagesController.getInstance(account).getChat(-dialogId);
            if (chat != null && (chat.creator || (chat.admin_rights != null && chat.admin_rights.post_messages))) {
                return true;
            }
        }
        return false;
    }

    public static boolean isAnswered(long dialogId, String groupId, int questionIndex, int account) {
        return preferences(account).contains(answeredKey(dialogId, groupId, questionIndex));
    }

    private static void markAnsweredQuiet(long dialogId, String groupId, int questionIndex, int account) {
        final String key = answeredKey(dialogId, groupId, questionIndex);
        if (!preferences(account).contains(key)) {
            preferences(account).edit().putLong(key, System.currentTimeMillis()).apply();
        }
    }

    public static void markAnswered(MessageObject messageObject, int account) {
        final KavenAbTag tag = tagOf(messageObject);
        if (tag == null) {
            return;
        }
        final long dialogId = messageObject.getDialogId();
        markAnsweredQuiet(dialogId, tag.groupId, tag.questionIndex, account);
        AndroidUtilities.runOnUIThread(() ->
            NotificationCenter.getInstance(account).postNotificationName(
                NotificationCenter.kavenAbPollsDidChange, dialogId, tag.groupId, tag.questionIndex
            )
        );
    }

    /** True while deleteOtherVersions deletes; those deletions don't look for further versions. UI thread only. */
    private static boolean deletingOtherVersions;

    /**
     * Deleting one version of a poll deletes every version: otherwise the others stay in the chat for the readers
     * assigned to them. Called by MessagesController.deleteMessages with the messages it is about to delete. The other
     * versions come from the local database (same chat, poll group and question, posted within five minutes of each
     * other) and are deleted the same way, for everyone or only here.
     */
    public static void deleteOtherVersions(int account, long dialogId, ArrayList<Integer> messageIds, boolean forAll, int topicId) {
        if (deletingOtherVersions || dialogId == 0 || messageIds == null || messageIds.isEmpty()) {
            return;
        }
        final ArrayList<Integer> ids = new ArrayList<>(messageIds);
        final MessagesStorage storage = MessagesStorage.getInstance(account);
        // Queued ahead of the deletion itself, so the messages being deleted are still in the database.
        storage.getStorageQueue().postRunnable(() -> {
            final ArrayList<Integer> others = new ArrayList<>();
            SQLiteCursor cursor = null;
            try {
                final SQLiteDatabase database = storage.getDatabase();
                final ArrayList<KavenAbTag> tags = new ArrayList<>();
                final ArrayList<Integer> dates = new ArrayList<>();
                cursor = database.queryFinalized(String.format(Locale.US, "SELECT data, date FROM messages_v2 WHERE uid = %d AND mid IN (%s)", dialogId, TextUtils.join(",", ids)));
                while (cursor.next()) {
                    final KavenAbTag tag = tagOf(cursor.byteBufferValue(0));
                    if (tag != null) {
                        tags.add(tag);
                        dates.add(cursor.intValue(1));
                    }
                }
                cursor.dispose();
                cursor = null;
                for (int a = 0; a < tags.size(); a++) {
                    final KavenAbTag tag = tags.get(a);
                    final int date = dates.get(a);
                    cursor = database.queryFinalized(String.format(Locale.US, "SELECT mid, data FROM messages_v2 WHERE uid = %d AND date >= %d AND date <= %d", dialogId, date - 300, date + 300));
                    while (cursor.next()) {
                        final int mid = cursor.intValue(0);
                        if (ids.contains(mid) || others.contains(mid)) {
                            continue;
                        }
                        final KavenAbTag other = tagOf(cursor.byteBufferValue(1));
                        if (other != null && other.groupId.equals(tag.groupId)) {
                            others.add(mid);
                        }
                    }
                    cursor.dispose();
                    cursor = null;
                }
            } catch (Exception e) {
                FileLog.e(e);
            } finally {
                if (cursor != null) {
                    cursor.dispose();
                }
            }
            if (others.isEmpty()) {
                return;
            }
            AndroidUtilities.runOnUIThread(() -> {
                FileLog.d("kaven: deleting the other versions " + others + " in " + dialogId);
                deletingOtherVersions = true;
                try {
                    MessagesController.getInstance(account).deleteMessages(others, null, null, dialogId, topicId, forAll, 0);
                } finally {
                    deletingOtherVersions = false;
                }
            });
        });
    }

    /** The tag of a stored message (a row's data column), or null. Releases the buffer. */
    private static KavenAbTag tagOf(NativeByteBuffer data) {
        if (data == null) {
            return null;
        }
        try {
            final TLRPC.Message message = TLRPC.Message.TLdeserialize(data, data.readInt32(false), false);
            return message != null ? tagOf(message.media) : null;
        } catch (Exception e) {
            FileLog.e(e);
            return null;
        } finally {
            data.reuse();
        }
    }

    /** Nothing stands between the reader and the vote. */
    public static final int LOCK_NONE = 0;
    /** The version's picture hasn't been tapped yet. */
    public static final int LOCK_PICTURE = 1;
    /** The version's video hasn't been played to the end yet. */
    public static final int LOCK_VIDEO = 2;

    private static TLRPC.MessageMedia attachedMedia(MessageObject messageObject) {
        if (messageObject == null || messageObject.messageOwner == null || !(messageObject.messageOwner.media instanceof TLRPC.TL_messageMediaPoll)) {
            return null;
        }
        return ((TLRPC.TL_messageMediaPoll) messageObject.messageOwner.media).attached_media;
    }

    /** True when the poll's question carries a picture. */
    public static boolean hasPicture(MessageObject messageObject) {
        return attachedMedia(messageObject) instanceof TLRPC.TL_messageMediaPhoto;
    }

    /** True when the poll's question carries a video. */
    public static boolean hasVideo(MessageObject messageObject) {
        TLRPC.MessageMedia attached = attachedMedia(messageObject);
        return attached instanceof TLRPC.TL_messageMediaDocument && MessageObject.isVideoDocument(attached.document);
    }

    public static boolean isRevealed(MessageObject messageObject, int account) {
        return preferences(account).contains(revealKey(messageObject));
    }

    public static boolean isWatched(MessageObject messageObject, int account) {
        return preferences(account).contains(watchedKey(messageObject));
    }

    /**
     * What still stands between this reader and the vote on a versioned poll: its picture not tapped yet, or its video
     * not played to the end yet. A poll already voted on, or closed, is never locked.
     */
    public static int lockReason(MessageObject messageObject, int account) {
        if (tagOf(messageObject) == null || messageObject.isVoted()) {
            return LOCK_NONE;
        }
        TLRPC.Poll poll = ((TLRPC.TL_messageMediaPoll) messageObject.messageOwner.media).poll;
        if (poll != null && poll.closed) {
            return LOCK_NONE;
        }
        if (hasPicture(messageObject)) {
            return isRevealed(messageObject, account) ? LOCK_NONE : LOCK_PICTURE;
        }
        if (hasVideo(messageObject)) {
            return isWatched(messageObject, account) ? LOCK_NONE : LOCK_VIDEO;
        }
        return LOCK_NONE;
    }

    public static boolean isVoteLocked(MessageObject messageObject, int account) {
        return lockReason(messageObject, account) != LOCK_NONE;
    }

    /** The reader tapped the blurred picture: remember it, so it stays revealed, and log it. */
    public static void markRevealed(MessageObject messageObject, int account) {
        if (isRevealed(messageObject, account)) {
            return;
        }
        final long now = System.currentTimeMillis();
        preferences(account).edit().putLong(revealKey(messageObject), now).apply();
        logEvent(account, "reveal", messageObject, tagOf(messageObject), -1, now);
    }

    /** The reader played the version's video to the end: remember it, so the vote stays unlocked, and log it. */
    public static void markWatched(MessageObject messageObject, int account) {
        if (isWatched(messageObject, account)) {
            return;
        }
        final long now = System.currentTimeMillis();
        preferences(account).edit().putLong(watchedKey(messageObject), now).apply();
        logEvent(account, "watched", messageObject, tagOf(messageObject), -1, now);
    }

    /**
     * The full-screen viewer plays a copy of the poll message that carries the video as its media, so the copy is
     * linked here to the poll it came from. Only on the UI thread.
     */
    private static final WeakHashMap<MessageObject, MessageObject> viewerSources = new WeakHashMap<>();
    private static final WeakHashMap<MessageObject, Long> viewerPositions = new WeakHashMap<>();

    public static void trackVideo(MessageObject viewerMessage, MessageObject pollMessage) {
        if (viewerMessage != null && tagOf(pollMessage) != null && hasVideo(pollMessage)) {
            viewerSources.put(viewerMessage, pollMessage);
        }
    }

    /**
     * Called as the viewer plays. Clips of up to 30 seconds loop instead of ending, so the end counts as reached when
     * the position comes within a quarter second of the end, or jumps back to the start from the clip's last fifth.
     */
    public static void onVideoProgress(MessageObject viewerMessage, long positionMs, long durationMs) {
        final MessageObject pollMessage = viewerMessage != null ? viewerSources.get(viewerMessage) : null;
        if (pollMessage == null || durationMs <= 0 || positionMs < 0) {
            return;
        }
        final Long last = viewerPositions.put(viewerMessage, positionMs);
        final boolean reachedEnd = positionMs >= durationMs - 250;
        final boolean wrapped = last != null && last >= durationMs * 4 / 5 && positionMs < last - 500;
        if (reachedEnd || wrapped) {
            markWatched(pollMessage, pollMessage.currentAccount);
        }
    }

    /** Called when the viewer's player ends a clip that doesn't loop. */
    public static void onVideoEnded(MessageObject viewerMessage) {
        final MessageObject pollMessage = viewerMessage != null ? viewerSources.get(viewerMessage) : null;
        if (pollMessage != null) {
            markWatched(pollMessage, pollMessage.currentAccount);
        }
    }

    /** Logs a vote (or, with no answers, a retracted vote) on a versioned poll. */
    public static void logVote(MessageObject messageObject, ArrayList<TLRPC.PollAnswer> answers, int account) {
        final KavenAbTag tag = tagOf(messageObject);
        if (tag == null) {
            return;
        }
        final long now = System.currentTimeMillis();
        if (answers == null || answers.isEmpty()) {
            logEvent(account, "unvote", messageObject, tag, -1, now);
            return;
        }
        for (int a = 0; a < answers.size(); a++) {
            KavenAbTag answerTag = answers.get(a) != null ? KavenAbTag.decode(answers.get(a).option) : null;
            logEvent(account, "vote", messageObject, tag, answerTag != null ? answerTag.answerIndex : -1, now);
        }
        markAnswered(messageObject, account);
    }

    private static void logEvent(int account, String type, MessageObject messageObject, KavenAbTag tag, int answerIndex, long at) {
        final String line;
        try {
            JSONObject event = new JSONObject();
            event.put("type", type);
            event.put("at", at);
            event.put("user", UserConfig.getInstance(account).getClientUserId());
            event.put("dialog", messageObject.getDialogId());
            event.put("message", messageObject.getId());
            if (tag != null) {
                event.put("group", tag.groupId);
                event.put("question", tag.questionIndex);
                event.put("version", String.valueOf(tag.version));
            }
            if (answerIndex >= 0) {
                event.put("answer", answerIndex);
            }
            line = event.toString();
        } catch (Exception e) {
            FileLog.e(e);
            return;
        }
        Utilities.globalQueue.postRunnable(() -> {
            try (FileWriter writer = new FileWriter(new File(ApplicationLoader.getFilesDirFixed(), EVENTS_FILE), true)) {
                writer.write(line);
                writer.write('\n');
            } catch (Exception e) {
                FileLog.e(e);
            }
        });
    }

    private static SharedPreferences preferences(int account) {
        return ApplicationLoader.applicationContext.getSharedPreferences(PREFERENCES + account, Context.MODE_PRIVATE);
    }

    /**
     * Keyed by the poll's group and question, not the message ID: a poll that was just posted has a temporary ID
     * until the server confirms it, and a tap made in that moment must still count afterwards.
     */
    private static String revealKey(MessageObject messageObject) {
        KavenAbTag tag = tagOf(messageObject);
        if (tag != null) {
            return "revealed_" + messageObject.getDialogId() + "_" + tag.groupId + "_" + tag.questionIndex;
        }
        return "revealed_" + messageObject.getDialogId() + "_" + messageObject.getId();
    }

    private static String watchedKey(MessageObject messageObject) {
        KavenAbTag tag = tagOf(messageObject);
        if (tag != null) {
            return "watched_" + messageObject.getDialogId() + "_" + tag.groupId + "_" + tag.questionIndex;
        }
        return "watched_" + messageObject.getDialogId() + "_" + messageObject.getId();
    }

    private static String answeredKey(long dialogId, String groupId, int questionIndex) {
        return "answered_" + dialogId + "_" + groupId + "_" + questionIndex;
    }

    private static String questionCountKey(long dialogId, String groupId) {
        return "qcount_" + dialogId + "_" + groupId;
    }
}
