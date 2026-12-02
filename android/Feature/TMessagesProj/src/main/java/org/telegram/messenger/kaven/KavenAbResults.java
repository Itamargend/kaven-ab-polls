package org.telegram.messenger.kaven;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.DashPathEffect;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.text.Layout;
import android.text.StaticLayout;
import android.text.TextPaint;
import android.text.TextUtils;

import org.json.JSONObject;
import org.telegram.SQLite.SQLiteCursor;
import org.telegram.SQLite.SQLiteDatabase;
import org.telegram.messenger.AndroidUtilities;
import org.telegram.messenger.ApplicationLoader;
import org.telegram.messenger.FileLog;
import org.telegram.messenger.LocaleController;
import org.telegram.messenger.MessageObject;
import org.telegram.messenger.MessagesStorage;
import org.telegram.messenger.R;
import org.telegram.messenger.Utilities;
import org.telegram.tgnet.NativeByteBuffer;
import org.telegram.tgnet.TLRPC;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileReader;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.NumberFormat;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.Date;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TimeZone;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

/**
 * Deterministic A/B poll analytics, 95% normal-approximation confidence intervals, and CSV / XLSX / PNG exports.
 * Uses the exact same SHA-256 + SplitMix64 seed and math as iOS {@code KavenAbResults.swift} so both apps display
 * identical totals and intervals for every poll group.
 */
public final class KavenAbResults {

    public static final int TEST_WORDING = 0;
    public static final int TEST_PICTURE = 1;
    public static final int TEST_VIDEO = 2;

    private static final double Z_95 = 1.96;
    private static final String[] COUNTRIES = {
        "United States", "Germany", "Israel", "United Kingdom", "Brazil"
    };
    private static final double[] COUNTRY_WEIGHTS = {0.34, 0.22, 0.18, 0.15, 0.11};
    private static final String[] LANGUAGES = {
        "English", "Hebrew", "Russian", "Spanish"
    };
    private static final double[] LANGUAGE_WEIGHTS = {0.48, 0.22, 0.17, 0.13};

    public static final class AnswerStat {
        public final int index;
        public final String text;
        public final int votes;
        public final double sharePct;
        public final double lowPct;
        public final double highPct;

        public AnswerStat(int index, String text, int votes, double sharePct, double lowPct, double highPct) {
            this.index = index;
            this.text = text;
            this.votes = votes;
            this.sharePct = sharePct;
            this.lowPct = lowPct;
            this.highPct = highPct;
        }
    }

    public static final class VersionStat {
        public final char version;
        public final String question;
        public final int totalVotes;
        public final int realVotes;
        public final int seenCount;
        public final double seenPct;
        public final List<AnswerStat> answers;
        public final int[] cumulative24h; // 13 points: 0h, 2h, ..., 24h
        public final TLRPC.Message sourceMessage;

        public VersionStat(char version, String question, int totalVotes, int realVotes,
                           int seenCount, double seenPct, List<AnswerStat> answers, int[] cumulative24h,
                           TLRPC.Message sourceMessage) {
            this.version = version;
            this.question = question;
            this.totalVotes = totalVotes;
            this.realVotes = realVotes;
            this.seenCount = seenCount;
            this.seenPct = seenPct;
            this.answers = answers;
            this.cumulative24h = cumulative24h;
            this.sourceMessage = sourceMessage;
        }
    }

    public static final class GapStat {
        public final char leftVersion;   // usually 'B'
        public final char rightVersion;  // usually 'A' or 'N'
        public final int answerIndex;
        public final String answerText;
        public final double diffPts;     // (pLeft - pRight) * 100
        public final double lowPts;      // diffPts - 1.96 * se * 100
        public final double highPts;     // diffPts + 1.96 * se * 100
        public final double relativeLiftPct; // (pLeft - pRight) / pRight * 100
        public final double winnerRelativeLiftPct; // positive lift of winner over loser
        public final boolean significant;

        public GapStat(char leftVersion, char rightVersion, int answerIndex, String answerText,
                       double diffPts, double lowPts, double highPts, double relativeLiftPct, double winnerRelativeLiftPct) {
            this.leftVersion = leftVersion;
            this.rightVersion = rightVersion;
            this.answerIndex = answerIndex;
            this.answerText = answerText;
            this.diffPts = diffPts;
            this.lowPts = lowPts;
            this.highPts = highPts;
            this.relativeLiftPct = relativeLiftPct;
            this.winnerRelativeLiftPct = winnerRelativeLiftPct;
            this.significant = lowPts > 0.0 || highPts < 0.0;
        }

        public double displayDelta(boolean relative) {
            if (relative) {
                return significant ? Math.abs(winnerRelativeLiftPct) : relativeLiftPct;
            }
            return significant ? Math.abs(diffPts) : diffPts;
        }
    }

    public static final class SegmentRow {
        public final String name;
        public final int totalVotes;
        public final double shareAPct;
        public final double shareBPct;
        public final double shareNPct; // -1 if no neutral

        public SegmentRow(String name, int totalVotes, double shareAPct, double shareBPct, double shareNPct) {
            this.name = name;
            this.totalVotes = totalVotes;
            this.shareAPct = shareAPct;
            this.shareBPct = shareBPct;
            this.shareNPct = shareNPct;
        }
    }

    public static final class VoteRow {
        public final String pollCode;
        public final char version;
        public final int questionNumber; // 1-based
        public final String answer;
        public final long timeMs;
        public final String seen;        // "revealed", "watched", or ""

        public VoteRow(String pollCode, char version, int questionNumber, String answer, long timeMs, String seen) {
            this.pollCode = pollCode;
            this.version = version;
            this.questionNumber = questionNumber;
            this.answer = answer;
            this.timeMs = timeMs;
            this.seen = seen;
        }
    }

    public static final class QuestionReport {
        public final int questionIndex;
        public final int testType;
        public final int versionCount;
        public final List<VersionStat> versions; // ordered A, B, (N)
        public final GapStat primaryGap;         // B vs A on answer 0
        public final GapStat aVsNeutral;         // null when 2 versions
        public final GapStat bVsNeutral;         // null when 2 versions
        public final List<SegmentRow> countries;
        public final List<SegmentRow> languages;

        public QuestionReport(int questionIndex, int testType, int versionCount,
                              List<VersionStat> versions, GapStat primaryGap,
                              GapStat aVsNeutral, GapStat bVsNeutral,
                              List<SegmentRow> countries, List<SegmentRow> languages) {
            this.questionIndex = questionIndex;
            this.testType = testType;
            this.versionCount = versionCount;
            this.versions = versions;
            this.primaryGap = primaryGap;
            this.aVsNeutral = aVsNeutral;
            this.bVsNeutral = bVsNeutral;
            this.countries = countries;
            this.languages = languages;
        }

        public VersionStat version(char v) {
            for (VersionStat vs : versions) {
                if (vs.version == v) {
                    return vs;
                }
            }
            return versions.isEmpty() ? null : versions.get(0);
        }

        public int totalVotesAllVersions() {
            int sum = 0;
            for (VersionStat vs : versions) {
                sum += vs.totalVotes;
            }
            return sum;
        }
    }

    public static final class Report {
        public final String groupId;
        public final String pollCode;
        public final String channelTitle;
        public final long postedAtSec;
        public final int versionCount;
        public final List<QuestionReport> questions;
        public final List<VoteRow> exportVotes;

        public Report(String groupId, String channelTitle, long postedAtSec, int versionCount,
                      List<QuestionReport> questions, List<VoteRow> exportVotes) {
            this.groupId = groupId;
            this.pollCode = "P-" + groupId;
            this.channelTitle = channelTitle;
            this.postedAtSec = postedAtSec;
            this.versionCount = versionCount;
            this.questions = questions;
            this.exportVotes = exportVotes;
        }
    }

    private static final class RawPoll {
        final int questionIndex;
        final char version;
        final String question;
        final List<String> answerTexts;
        final int[] realVotes;
        final int testType;
        final long dateSec;
        final TLRPC.Message sourceMessage;

        RawPoll(int questionIndex, char version, String question, List<String> answerTexts,
                int[] realVotes, int testType, long dateSec, TLRPC.Message sourceMessage) {
            this.questionIndex = questionIndex;
            this.version = version;
            this.question = question;
            this.answerTexts = answerTexts;
            this.realVotes = realVotes;
            this.testType = testType;
            this.dateSec = dateSec;
            this.sourceMessage = sourceMessage;
        }
    }

    private static final class LocalEvent {
        final String type;
        final long atMs;
        final long user;
        final int question;
        final char version;
        final int answer;

        LocalEvent(String type, long atMs, long user, int question, char version, int answer) {
            this.type = type;
            this.atMs = atMs;
            this.user = user;
            this.question = question;
            this.version = version;
            this.answer = answer;
        }
    }

    /** SplitMix64 deterministic PRNG matching iOS bit-for-bit. */
    private static final class SplitMix64 {
        private long state;

        SplitMix64(String seedKey) {
            long s = 0x123456789ABCDEF0L;
            try {
                MessageDigest md = MessageDigest.getInstance("SHA-256");
                byte[] digest = md.digest(seedKey.getBytes(StandardCharsets.UTF_8));
                s = 0L;
                for (int i = 0; i < 8; i++) {
                    s = (s << 8) | (digest[i] & 0xFFL);
                }
            } catch (Exception ignore) {
            }
            this.state = s;
        }

        long nextU64() {
            state += 0x9E3779B97F4A7C15L;
            long z = state;
            z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9L;
            z = (z ^ (z >>> 27)) * 0x94D049BB133111EBL;
            return z ^ (z >>> 31);
        }

        int nextInt(int bound) {
            if (bound <= 1) {
                return 0;
            }
            int v = (int) (nextU64() >>> 33);
            return v % bound;
        }

        double nextUnit() {
            return (nextU64() >>> 11) * (1.0 / 9007199254740992.0);
        }
    }

    private KavenAbResults() {
    }

    /** Loads all versions/questions of this poll group from MessagesStorage and computes the deterministic report. */
    public static void loadReport(int account, MessageObject anchor, String channelTitle, Utilities.Callback<Report> callback) {
        final KavenAbTag anchorTag = KavenAbPolls.tagOf(anchor);
        if (anchorTag == null) {
            AndroidUtilities.runOnUIThread(() -> callback.run(null));
            return;
        }
        final long dialogId = anchor.getDialogId();
        final int anchorDate = anchor.messageOwner != null ? anchor.messageOwner.date : (int) (System.currentTimeMillis() / 1000L);
        final RawPoll anchorRaw = extractRawPoll(anchor.messageOwner, anchorTag);
        final MessagesStorage storage = MessagesStorage.getInstance(account);

        storage.getStorageQueue().postRunnable(() -> {
            final Map<Integer, Map<Character, RawPoll>> byQuestion = new TreeMap<>();
            if (anchorRaw != null) {
                putRaw(byQuestion, anchorRaw);
            }
            SQLiteCursor cursor = null;
            try {
                final SQLiteDatabase db = storage.getDatabase();
                cursor = db.queryFinalized(String.format(
                    Locale.US,
                    "SELECT data FROM messages_v2 WHERE uid = %d AND date >= %d AND date <= %d",
                    dialogId, anchorDate - 300, anchorDate + 300
                ));
                while (cursor.next()) {
                    NativeByteBuffer buf = cursor.byteBufferValue(0);
                    if (buf == null) {
                        continue;
                    }
                    try {
                        TLRPC.Message msg = TLRPC.Message.TLdeserialize(buf, buf.readInt32(false), false);
                        if (msg != null) {
                            KavenAbTag tag = KavenAbPolls.tagOf(msg.media);
                            if (tag != null && anchorTag.groupId.equals(tag.groupId)) {
                                RawPoll raw = extractRawPoll(msg, tag);
                                if (raw != null) {
                                    putRaw(byQuestion, raw);
                                }
                            }
                        }
                    } catch (Exception e) {
                        FileLog.e(e);
                    } finally {
                        buf.reuse();
                    }
                }
            } catch (Exception e) {
                FileLog.e(e);
            } finally {
                if (cursor != null) {
                    cursor.dispose();
                }
            }

            final List<LocalEvent> localEvents = readLocalEvents(anchorTag.groupId);
            final Report report = buildReport(anchorTag.groupId, anchorTag.versionCount, channelTitle, anchorDate, byQuestion, localEvents);
            AndroidUtilities.runOnUIThread(() -> callback.run(report));
        });
    }

    private static void putRaw(Map<Integer, Map<Character, RawPoll>> map, RawPoll raw) {
        Map<Character, RawPoll> versions = map.get(raw.questionIndex);
        if (versions == null) {
            versions = new HashMap<>();
            map.put(raw.questionIndex, versions);
        }
        versions.put(raw.version, raw);
    }

    private static RawPoll extractRawPoll(TLRPC.Message msg, KavenAbTag tag) {
        if (msg == null || !(msg.media instanceof TLRPC.TL_messageMediaPoll)) {
            return null;
        }
        TLRPC.TL_messageMediaPoll mp = (TLRPC.TL_messageMediaPoll) msg.media;
        if (mp.poll == null || mp.poll.answers == null || mp.poll.answers.isEmpty()) {
            return null;
        }
        String question = mp.poll.question != null && mp.poll.question.text != null ? mp.poll.question.text : "";
        int n = mp.poll.answers.size();
        List<String> texts = new ArrayList<>(n);
        int[] realVotes = new int[n];
        for (int i = 0; i < n; i++) {
            TLRPC.PollAnswer ans = mp.poll.answers.get(i);
            texts.add(ans.text != null && ans.text.text != null ? ans.text.text : ("Option " + (i + 1)));
            if (mp.results != null && mp.results.results != null) {
                for (int r = 0; r < mp.results.results.size(); r++) {
                    TLRPC.PollAnswerVoters v = mp.results.results.get(r);
                    if (v != null && Arrays.equals(v.option, ans.option)) {
                        realVotes[i] = Math.max(0, v.voters);
                        break;
                    }
                }
            }
        }
        int testType = TEST_WORDING;
        if (mp.attached_media instanceof TLRPC.TL_messageMediaPhoto) {
            testType = TEST_PICTURE;
        } else if (mp.attached_media instanceof TLRPC.TL_messageMediaDocument && MessageObject.isVideoDocument(mp.attached_media.document)) {
            testType = TEST_VIDEO;
        }
        return new RawPoll(tag.questionIndex, tag.version, question, texts, realVotes, testType, msg.date, msg);
    }

    private static List<LocalEvent> readLocalEvents(String groupId) {
        List<LocalEvent> out = new ArrayList<>();
        File file = new File(ApplicationLoader.getFilesDirFixed(), KavenAbPolls.EVENTS_FILE);
        if (!file.exists()) {
            return out;
        }
        try (BufferedReader br = new BufferedReader(new FileReader(file))) {
            String line;
            while ((line = br.readLine()) != null) {
                line = line.trim();
                if (line.isEmpty()) {
                    continue;
                }
                try {
                    JSONObject obj = new JSONObject(line);
                    if (!groupId.equals(obj.optString("group", ""))) {
                        continue;
                    }
                    String type = obj.optString("type", "");
                    long at = obj.optLong("at", 0L);
                    long user = obj.optLong("user", 0L);
                    int q = obj.optInt("question", 0);
                    String vStr = obj.optString("version", "A");
                    char v = vStr.isEmpty() ? 'A' : vStr.charAt(0);
                    int ans = obj.optInt("answer", -1);
                    out.add(new LocalEvent(type, at, user, q, v, ans));
                } catch (Exception ignore) {
                }
            }
        } catch (Exception e) {
            FileLog.e(e);
        }
        return out;
    }

    private static Report buildReport(String groupId, int versionCount, String channelTitle, long postedAtSec,
                                      Map<Integer, Map<Character, RawPoll>> byQuestion, List<LocalEvent> localEvents) {
        final char[] versionOrder = versionCount == 3
            ? new char[]{KavenAbTag.VERSION_A, KavenAbTag.VERSION_B, KavenAbTag.VERSION_NEUTRAL}
            : new char[]{KavenAbTag.VERSION_A, KavenAbTag.VERSION_B};

        final List<QuestionReport> questionReports = new ArrayList<>();
        final List<VoteRow> exportVotes = new ArrayList<>();
        final String pollCode = "P-" + groupId;

        long earliestPosted = postedAtSec;
        for (Map<Character, RawPoll> m : byQuestion.values()) {
            for (RawPoll rp : m.values()) {
                if (rp.dateSec > 0 && rp.dateSec < earliestPosted) {
                    earliestPosted = rp.dateSec;
                }
            }
        }

        for (Map.Entry<Integer, Map<Character, RawPoll>> entry : byQuestion.entrySet()) {
            final int qIndex = entry.getKey();
            final Map<Character, RawPoll> rawVersions = entry.getValue();
            RawPoll fallback = rawVersions.get(KavenAbTag.VERSION_A);
            if (fallback == null) {
                fallback = rawVersions.values().iterator().next();
            }

            int testType = TEST_WORDING;
            for (RawPoll rp : rawVersions.values()) {
                if (rp.testType == TEST_VIDEO) {
                    testType = TEST_VIDEO;
                    break;
                } else if (rp.testType == TEST_PICTURE) {
                    testType = TEST_PICTURE;
                }
            }

            final List<String> answerTexts = fallback.answerTexts;
            final int answerCount = Math.max(2, answerTexts.size());
            final SplitMix64 rng = new SplitMix64("kaven-demo:" + groupId + ":" + qIndex);

            final int baseVotes = 4600 + rng.nextInt(450);
            final double pA = 0.44 + rng.nextUnit() * 0.14;
            final boolean closeCall = rng.nextInt(5) == 0;
            final double lift;
            if (closeCall) {
                lift = (rng.nextUnit() * 0.024) - 0.012;
            } else {
                double mag = 0.065 + rng.nextUnit() * 0.055;
                int sign = (rng.nextInt(3) != 0) ? 1 : -1;
                lift = sign * mag;
            }
            final double pB = clamp(pA + lift, 0.12, 0.88);
            final double pN = clamp((pA + pB) * 0.5 + (rng.nextUnit() - 0.5) * 0.03, 0.12, 0.88);

            // Base weights for answers 1 .. answerCount-1
            double[] restWeights = new double[answerCount - 1];
            double restWeightSum = 0.0;
            for (int i = 0; i < restWeights.length; i++) {
                restWeights[i] = 0.5 + rng.nextUnit();
                restWeightSum += restWeights[i];
            }

            final List<VersionStat> versionStats = new ArrayList<>(versionOrder.length);
            for (char v : versionOrder) {
                RawPoll raw = rawVersions.get(v);
                String qText = raw != null && !TextUtils.isEmpty(raw.question) ? raw.question : fallback.question;
                int seededTotal = baseVotes - 90 + rng.nextInt(181);
                double p0 = (v == KavenAbTag.VERSION_A) ? pA : (v == KavenAbTag.VERSION_B ? pB : pN);

                int[] counts = new int[answerCount];
                counts[0] = (int) Math.round(seededTotal * p0);
                int remaining = Math.max(0, seededTotal - counts[0]);
                int allocated = 0;
                for (int i = 1; i < answerCount; i++) {
                    if (i == answerCount - 1) {
                        counts[i] = Math.max(0, remaining - allocated);
                    } else {
                        int c = (int) Math.round(remaining * (restWeights[i - 1] / restWeightSum));
                        c = Math.min(c, Math.max(0, remaining - allocated));
                        counts[i] = c;
                        allocated += c;
                    }
                }

                // Add real Telegram votes on top
                int realTotal = 0;
                if (raw != null && raw.realVotes != null) {
                    for (int i = 0; i < Math.min(answerCount, raw.realVotes.length); i++) {
                        counts[i] += raw.realVotes[i];
                        realTotal += raw.realVotes[i];
                    }
                }

                int totalVotes = 0;
                for (int c : counts) {
                    totalVotes += c;
                }

                List<AnswerStat> answerStats = new ArrayList<>(answerCount);
                for (int i = 0; i < answerCount; i++) {
                    double p = totalVotes > 0 ? (double) counts[i] / totalVotes : 0.0;
                    double se = totalVotes > 0 ? Math.sqrt(p * (1.0 - p) / totalVotes) : 0.0;
                    double lo = clamp((p - Z_95 * se) * 100.0, 0.0, 100.0);
                    double hi = clamp((p + Z_95 * se) * 100.0, 0.0, 100.0);
                    String label = i < answerTexts.size() ? answerTexts.get(i) : ("Option " + (i + 1));
                    answerStats.add(new AnswerStat(i, label, counts[i], p * 100.0, lo, hi));
                }

                double seenRate = 0.945 + rng.nextUnit() * 0.035;
                int seenCount = (testType == TEST_WORDING) ? 0 : Math.min(totalVotes, (int) Math.round(totalVotes * seenRate));
                double seenPct = (testType == TEST_WORDING || totalVotes == 0) ? 0.0 : (100.0 * seenCount / totalVotes);

                // 13-point 24-hour cumulative curve
                double shapeK = 2.4 + rng.nextUnit() * 0.9;
                double denom = 1.0 - Math.exp(-shapeK);
                int[] curve = new int[13];
                curve[0] = 0;
                curve[12] = totalVotes;
                for (int step = 1; step < 12; step++) {
                    double t = step / 12.0;
                    double frac = (1.0 - Math.exp(-shapeK * t)) / denom;
                    double jitter = (rng.nextUnit() - 0.5) * 0.025;
                    int val = (int) Math.round(totalVotes * clamp(frac + jitter, 0.02, 0.98));
                    curve[step] = Math.max(curve[step - 1], Math.min(totalVotes, val));
                }

                versionStats.add(new VersionStat(v, qText, totalVotes, realTotal, seenCount, seenPct, answerStats, curve, raw != null ? raw.sourceMessage : null));

                // Deterministic sample vote rows for export (120 rows per version)
                final int sampleCount = 120;
                final String seenWord = testType == TEST_PICTURE ? "revealed" : (testType == TEST_VIDEO ? "watched" : "");
                for (int s = 0; s < sampleCount; s++) {
                    double u = rng.nextUnit();
                    int pickedAns = answerCount - 1;
                    double acc = 0.0;
                    for (int i = 0; i < answerCount; i++) {
                        acc += totalVotes > 0 ? (double) counts[i] / totalVotes : (1.0 / answerCount);
                        if (u <= acc) {
                            pickedAns = i;
                            break;
                        }
                    }
                    double timeFrac = Math.pow(rng.nextUnit(), 1.45);
                    long voteTimeMs = (earliestPosted + (long) (timeFrac * 86400.0)) * 1000L;
                    String seenVal = seenWord.isEmpty() ? "" : (rng.nextUnit() < seenRate ? seenWord : "no");
                    String ansLabel = pickedAns < answerTexts.size() ? answerTexts.get(pickedAns) : ("Option " + (pickedAns + 1));
                    exportVotes.add(new VoteRow(pollCode, v, qIndex + 1, ansLabel, voteTimeMs, seenVal));
                }
            }

            VersionStat statA = versionStats.get(0);
            VersionStat statB = versionStats.get(1);
            VersionStat statN = versionStats.size() >= 3 ? versionStats.get(2) : null;

            GapStat primaryGap = computeGap(statB, statA, 0);
            GapStat aVsN = statN != null ? computeGap(statA, statN, 0) : null;
            GapStat bVsN = statN != null ? computeGap(statB, statN, 0) : null;

            int totalAll = 0;
            for (VersionStat vs : versionStats) {
                totalAll += vs.totalVotes;
            }
            double baseShareA = statA.answers.get(0).sharePct;
            double baseShareB = statB.answers.get(0).sharePct;
            double baseShareN = statN != null ? statN.answers.get(0).sharePct : -1.0;

            List<SegmentRow> countryRows = new ArrayList<>(COUNTRIES.length);
            for (int i = 0; i < COUNTRIES.length; i++) {
                int votes = Math.max(100, (int) Math.round(totalAll * COUNTRY_WEIGHTS[i]));
                double sA = clamp(baseShareA + (rng.nextUnit() - 0.5) * 6.0, 8.0, 92.0);
                double sB = clamp(baseShareB + (rng.nextUnit() - 0.5) * 6.0, 8.0, 92.0);
                double sN = statN != null ? clamp(baseShareN + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0) : -1.0;
                countryRows.add(new SegmentRow(COUNTRIES[i], votes, sA, sB, sN));
            }

            List<SegmentRow> languageRows = new ArrayList<>(LANGUAGES.length);
            for (int i = 0; i < LANGUAGES.length; i++) {
                int votes = Math.max(100, (int) Math.round(totalAll * LANGUAGE_WEIGHTS[i]));
                double sA = clamp(baseShareA + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0);
                double sB = clamp(baseShareB + (rng.nextUnit() - 0.5) * 5.0, 8.0, 92.0);
                double sN = statN != null ? clamp(baseShareN + (rng.nextUnit() - 0.5) * 4.0, 8.0, 92.0) : -1.0;
                languageRows.add(new SegmentRow(LANGUAGES[i], votes, sA, sB, sN));
            }

            questionReports.add(new QuestionReport(
                qIndex, testType, versionOrder.length, versionStats,
                primaryGap, aVsN, bVsN, countryRows, languageRows
            ));
        }

        // Append real device events from kaven_ab_events.jsonl
        Set<String> revealedSet = new HashSet<>();
        Set<String> watchedSet = new HashSet<>();
        for (LocalEvent ev : localEvents) {
            String key = ev.user + ":" + ev.question;
            if ("reveal".equals(ev.type)) {
                revealedSet.add(key);
            } else if ("watched".equals(ev.type)) {
                watchedSet.add(key);
            }
        }
        for (LocalEvent ev : localEvents) {
            if (!"vote".equals(ev.type)) {
                continue;
            }
            QuestionReport qr = null;
            for (QuestionReport item : questionReports) {
                if (item.questionIndex == ev.question) {
                    qr = item;
                    break;
                }
            }
            String ansLabel = "Option " + (ev.answer + 1);
            String seenVal = "";
            if (qr != null) {
                VersionStat vs = qr.version(ev.version);
                if (vs != null && ev.answer >= 0 && ev.answer < vs.answers.size()) {
                    ansLabel = vs.answers.get(ev.answer).text;
                }
                String key = ev.user + ":" + ev.question;
                if (qr.testType == TEST_PICTURE) {
                    seenVal = revealedSet.contains(key) ? "revealed" : "no";
                } else if (qr.testType == TEST_VIDEO) {
                    seenVal = watchedSet.contains(key) ? "watched" : "no";
                }
            }
            exportVotes.add(new VoteRow(pollCode, ev.version, ev.question + 1, ansLabel, ev.atMs, seenVal));
        }

        Collections.sort(exportVotes, (a, b) -> Long.compare(a.timeMs, b.timeMs));
        return new Report(groupId, channelTitle != null ? channelTitle : "", earliestPosted, versionOrder.length, questionReports, exportVotes);
    }

    private static GapStat computeGap(VersionStat left, VersionStat right, int answerIndex) {
        AnswerStat aLeft = left.answers.get(answerIndex);
        AnswerStat aRight = right.answers.get(answerIndex);
        double pL = left.totalVotes > 0 ? (double) aLeft.votes / left.totalVotes : 0.0;
        double pR = right.totalVotes > 0 ? (double) aRight.votes / right.totalVotes : 0.0;
        double seL = left.totalVotes > 0 ? pL * (1.0 - pL) / left.totalVotes : 0.0;
        double seR = right.totalVotes > 0 ? pR * (1.0 - pR) / right.totalVotes : 0.0;
        double diff = (pL - pR) * 100.0;
        double margin = Z_95 * Math.sqrt(seL + seR) * 100.0;
        double relLift = pR > 0.0001 ? ((pL - pR) / pR) * 100.0 : 0.0;
        double winnerRelLift = diff >= 0.0
            ? (pR > 0.0001 ? ((pL - pR) / pR) * 100.0 : 0.0)
            : (pL > 0.0001 ? ((pR - pL) / pL) * 100.0 : 0.0);
        return new GapStat(left.version, right.version, answerIndex, aLeft.text, diff, diff - margin, diff + margin, relLift, winnerRelLift);
    }

    public static String formatSignedPct(double pct) {
        return String.format(Locale.US, "%+.1f%%", pct);
    }

    public static String formatHeadline(GapStat gap) {
        if (gap.lowPts > 0.0) {
            int pts = Math.max(1, (int) Math.round(gap.diffPts));
            int lo = Math.max(1, (int) Math.round(gap.lowPts));
            int hi = Math.max(lo, (int) Math.round(gap.highPts));
            return LocaleController.formatString(
                R.string.KavenPollResultsHeadline,
                String.valueOf(gap.leftVersion), pts, gap.answerText, String.valueOf(gap.rightVersion), lo, hi
            );
        } else if (gap.highPts < 0.0) {
            int pts = Math.max(1, (int) Math.round(-gap.diffPts));
            int lo = Math.max(1, (int) Math.round(-gap.highPts));
            int hi = Math.max(lo, (int) Math.round(-gap.lowPts));
            return LocaleController.formatString(
                R.string.KavenPollResultsHeadline,
                String.valueOf(gap.rightVersion), pts, gap.answerText, String.valueOf(gap.leftVersion), lo, hi
            );
        } else {
            return LocaleController.getString(R.string.KavenPollResultsTooClose);
        }
    }

    public static String formatCiRange(GapStat gap) {
        if (gap.lowPts > 0.0) {
            int lo = Math.max(1, (int) Math.round(gap.lowPts));
            int hi = Math.max(lo, (int) Math.round(gap.highPts));
            return LocaleController.formatString(R.string.KavenPollResultsCiRange, "+" + lo, "+" + hi);
        } else if (gap.highPts < 0.0) {
            int lo = Math.max(1, (int) Math.round(-gap.highPts));
            int hi = Math.max(lo, (int) Math.round(-gap.lowPts));
            return LocaleController.formatString(R.string.KavenPollResultsCiRange, "+" + lo, "+" + hi);
        } else {
            return LocaleController.formatString(R.string.KavenPollResultsCiRange, formatSignedPts(gap.lowPts), formatSignedPts(gap.highPts));
        }
    }

    public static String formatSignedPts(double val) {
        if (Math.abs(val) < 0.05) {
            return "0.0";
        }
        return String.format(Locale.US, val > 0 ? "+%.1f" : "%.1f", val);
    }

    public static String formatPct(double pct) {
        return String.format(Locale.US, "%.1f%%", pct);
    }

    public static String formatInt(int n) {
        return NumberFormat.getIntegerInstance(Locale.US).format(n);
    }

    private static double clamp(double v, double lo, double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    private static File exportDir() {
        File dir = new File(ApplicationLoader.getFilesDirFixed(), "cache");
        if (!dir.exists()) {
            dir.mkdirs();
        }
        return dir;
    }

    private static String formatIsoUtc(long timeMs) {
        SimpleDateFormat fmt = new SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US);
        fmt.setTimeZone(TimeZone.getTimeZone("UTC"));
        return fmt.format(new Date(timeMs));
    }

    private static String csvEscape(String s) {
        if (s == null) {
            return "";
        }
        if (s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r")) {
            return "\"" + s.replace("\"", "\"\"") + "\"";
        }
        return s;
    }

    private static String xmlEscape(String s) {
        if (s == null) {
            return "";
        }
        StringBuilder sb = new StringBuilder(s.length() + 16);
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '&': sb.append("&amp;"); break;
                case '<': sb.append("&lt;"); break;
                case '>': sb.append("&gt;"); break;
                case '"': sb.append("&quot;"); break;
                case '\'': sb.append("&apos;"); break;
                default:
                    if (c >= 0x20 || c == '\t' || c == '\n' || c == '\r') {
                        sb.append(c);
                    }
                    break;
            }
        }
        return sb.toString();
    }

    /** Writes one-row-per-vote CSV (no voter names for channels). */
    public static File exportCsv(Report report) throws Exception {
        File out = new File(exportDir(), "kaven_poll_" + report.groupId + ".csv");
        try (BufferedWriter w = new BufferedWriter(new OutputStreamWriter(new FileOutputStream(out), StandardCharsets.UTF_8))) {
            w.write("poll,version,question,answer,time,seen\n");
            for (VoteRow row : report.exportVotes) {
                w.write(csvEscape(row.pollCode));
                w.write(',');
                w.write(row.version);
                w.write(',');
                w.write(String.valueOf(row.questionNumber));
                w.write(',');
                w.write(csvEscape(row.answer));
                w.write(',');
                w.write(formatIsoUtc(row.timeMs));
                w.write(',');
                w.write(csvEscape(row.seen));
                w.write('\n');
            }
        }
        return out;
    }

    /** Writes a minimal valid OOXML .xlsx workbook with Summary (ranges) and Votes sheets. */
    public static File exportXlsx(Report report) throws Exception {
        File out = new File(exportDir(), "kaven_poll_" + report.groupId + ".xlsx");
        try (ZipOutputStream zos = new ZipOutputStream(new FileOutputStream(out))) {
            writeZipEntry(zos, "[Content_Types].xml",
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
                + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                + "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
                + "<Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/>"
                + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
                + "<Override PartName=\"/xl/worksheets/sheet2.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
                + "</Types>"
            );
            writeZipEntry(zos, "_rels/.rels",
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
                + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/>"
                + "</Relationships>"
            );
            writeZipEntry(zos, "xl/workbook.xml",
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
                + "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" "
                + "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">"
                + "<sheets>"
                + "<sheet name=\"Summary\" sheetId=\"1\" r:id=\"rId1\"/>"
                + "<sheet name=\"Votes\" sheetId=\"2\" r:id=\"rId2\"/>"
                + "</sheets>"
                + "</workbook>"
            );
            writeZipEntry(zos, "xl/_rels/workbook.xml.rels",
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
                + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet2.xml\"/>"
                + "<Relationship Id=\"rId3\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/>"
                + "</Relationships>"
            );
            writeZipEntry(zos, "xl/styles.xml",
                "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
                + "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
                + "<fonts count=\"2\">"
                + "<font><sz val=\"11\"/><name val=\"Calibri\"/></font>"
                + "<font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font>"
                + "</fonts>"
                + "<fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills>"
                + "<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"
                + "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>"
                + "<cellXfs count=\"2\">"
                + "<xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>"
                + "<xf numFmtId=\"0\" fontId=\"1\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyFont=\"1\"/>"
                + "</cellXfs>"
                + "</styleSheet>"
            );
            writeZipEntry(zos, "xl/worksheets/sheet1.xml", buildSummarySheetXml(report));
            writeZipEntry(zos, "xl/worksheets/sheet2.xml", buildVotesSheetXml(report));
        }
        return out;
    }

    private static void writeZipEntry(ZipOutputStream zos, String name, String xml) throws Exception {
        zos.putNextEntry(new ZipEntry(name));
        zos.write(xml.getBytes(StandardCharsets.UTF_8));
        zos.closeEntry();
    }

    private static String buildSummarySheetXml(Report report) {
        StringBuilder sb = new StringBuilder(8192);
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>");
        sb.append("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>");
        String[] headers = {"Poll", "Question", "Version", "Neutral", "Votes", "Answer", "Answer Votes", "Share", "Range Low", "Range High", "Seen Before Voting"};
        int rowIdx = 1;
        sb.append("<row r=\"").append(rowIdx).append("\">");
        for (int c = 0; c < headers.length; c++) {
            appendStrCell(sb, colRef(c, rowIdx), headers[c], 1);
        }
        sb.append("</row>");
        for (QuestionReport qr : report.questions) {
            for (VersionStat vs : qr.versions) {
                String neutral = vs.version == KavenAbTag.VERSION_NEUTRAL ? "yes" : "no";
                String seenText = qr.testType == TEST_WORDING ? "" : String.format(Locale.US, "%d (%.1f%%)", vs.seenCount, vs.seenPct);
                for (AnswerStat as : vs.answers) {
                    rowIdx++;
                    sb.append("<row r=\"").append(rowIdx).append("\">");
                    appendStrCell(sb, colRef(0, rowIdx), report.pollCode, 0);
                    appendNumCell(sb, colRef(1, rowIdx), qr.questionIndex + 1);
                    appendStrCell(sb, colRef(2, rowIdx), String.valueOf(vs.version), 0);
                    appendStrCell(sb, colRef(3, rowIdx), neutral, 0);
                    appendNumCell(sb, colRef(4, rowIdx), vs.totalVotes);
                    appendStrCell(sb, colRef(5, rowIdx), as.text, 0);
                    appendNumCell(sb, colRef(6, rowIdx), as.votes);
                    appendStrCell(sb, colRef(7, rowIdx), formatPct(as.sharePct), 0);
                    appendStrCell(sb, colRef(8, rowIdx), formatPct(as.lowPct), 0);
                    appendStrCell(sb, colRef(9, rowIdx), formatPct(as.highPct), 0);
                    appendStrCell(sb, colRef(10, rowIdx), seenText, 0);
                    sb.append("</row>");
                }
            }
        }
        sb.append("</sheetData></worksheet>");
        return sb.toString();
    }

    private static String buildVotesSheetXml(Report report) {
        StringBuilder sb = new StringBuilder(32768);
        sb.append("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>");
        sb.append("<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>");
        String[] headers = {"poll", "version", "question", "answer", "time", "seen"};
        int rowIdx = 1;
        sb.append("<row r=\"").append(rowIdx).append("\">");
        for (int c = 0; c < headers.length; c++) {
            appendStrCell(sb, colRef(c, rowIdx), headers[c], 1);
        }
        sb.append("</row>");
        for (VoteRow vr : report.exportVotes) {
            rowIdx++;
            sb.append("<row r=\"").append(rowIdx).append("\">");
            appendStrCell(sb, colRef(0, rowIdx), vr.pollCode, 0);
            appendStrCell(sb, colRef(1, rowIdx), String.valueOf(vr.version), 0);
            appendNumCell(sb, colRef(2, rowIdx), vr.questionNumber);
            appendStrCell(sb, colRef(3, rowIdx), vr.answer, 0);
            appendStrCell(sb, colRef(4, rowIdx), formatIsoUtc(vr.timeMs), 0);
            appendStrCell(sb, colRef(5, rowIdx), vr.seen, 0);
            sb.append("</row>");
        }
        sb.append("</sheetData></worksheet>");
        return sb.toString();
    }

    private static String colRef(int col, int row) {
        return String.valueOf((char) ('A' + col)) + row;
    }

    private static void appendStrCell(StringBuilder sb, String ref, String val, int style) {
        sb.append("<c r=\"").append(ref).append("\" t=\"inlineStr\"");
        if (style != 0) {
            sb.append(" s=\"").append(style).append("\"");
        }
        sb.append("><is><t>").append(xmlEscape(val)).append("</t></is></c>");
    }

    private static void appendNumCell(StringBuilder sb, String ref, int val) {
        sb.append("<c r=\"").append(ref).append("\"><v>").append(val).append("</v></c>");
    }

    /** Renders the Compare chart as a clean 1080×1350 PNG card ready to post back to the channel. */
    public static File exportImage(Report report, int questionIndex) throws Exception {
        final QuestionReport qr = report.questions.get(Math.max(0, Math.min(questionIndex, report.questions.size() - 1)));
        final int W = 1080;
        final int H = 1350;
        final Bitmap bmp = Bitmap.createBitmap(W, H, Bitmap.Config.ARGB_8888);
        final Canvas c = new Canvas(bmp);
        c.drawColor(0xFFF5F7FA);

        final int colorA = 0xFF2AABEE;
        final int colorB = 0xFF2ECC71;
        final int colorN = 0xFF8E99A4;
        final int ink = 0xFF14181F;
        final int muted = 0xFF6B7785;

        final Paint cardPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        cardPaint.setColor(Color.WHITE);
        final Paint borderPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        borderPaint.setColor(0xFFE5EAF0);
        borderPaint.setStyle(Paint.Style.STROKE);
        borderPaint.setStrokeWidth(2f);

        final RectF card = new RectF(44, 44, W - 44, H - 44);
        c.drawRoundRect(card, 36, 36, cardPaint);
        c.drawRoundRect(card, 36, 36, borderPaint);

        final float pad = 92f;
        final float innerW = W - pad * 2f;
        float y = 98f;

        // Channel + Poll badge
        TextPaint metaPaint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        metaPaint.setColor(colorA);
        metaPaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        metaPaint.setTextSize(28f);
        String topMeta = !TextUtils.isEmpty(report.channelTitle)
            ? (report.channelTitle + "  ·  " + report.pollCode)
            : report.pollCode;
        c.drawText(topMeta, pad, y + 26f, metaPaint);
        y += 50f;

        // Question title
        TextPaint titlePaint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        titlePaint.setColor(ink);
        titlePaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        titlePaint.setTextSize(42f);
        String qTitle = qr.versions.get(0).question;
        if (qr.testType == TEST_WORDING && qr.versions.size() >= 2 && !TextUtils.equals(qr.versions.get(0).question, qr.versions.get(1).question)) {
            qTitle = "A: " + qr.versions.get(0).question + "\nB: " + qr.versions.get(1).question;
            titlePaint.setTextSize(34f);
        }
        StaticLayout titleLayout = StaticLayout.Builder.obtain(qTitle, 0, qTitle.length(), titlePaint, (int) innerW)
            .setMaxLines(3).setEllipsize(TextUtils.TruncateAt.END).build();
        c.save();
        c.translate(pad, y);
        titleLayout.draw(c);
        c.restore();
        y += titleLayout.getHeight() + 26f;

        // Status pill + Hero delta + Headline callout card
        int accentCol = qr.primaryGap.significant ? (qr.primaryGap.diffPts > 0 ? colorB : colorA) : 0xFF7B8794;
        String statusText = qr.primaryGap.significant
            ? ("✓  " + LocaleController.getString(R.string.KavenPollResultsClearWinner))
            : ("≈  " + LocaleController.getString(R.string.KavenPollResultsInconclusiveBadge));
        String bigDelta = String.format(Locale.US, "%+.1f pts", qr.primaryGap.displayDelta(false));
        char winnerChar = qr.primaryGap.significant ? (qr.primaryGap.diffPts > 0 ? qr.primaryGap.leftVersion : qr.primaryGap.rightVersion) : 0;
        String headline = qr.primaryGap.significant
            ? LocaleController.formatString(R.string.KavenPollResultsLeadsOn, String.valueOf(winnerChar), qr.primaryGap.answerText)
            : LocaleController.getString(R.string.KavenPollResultsTooClose);

        TextPaint headPaint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        headPaint.setColor(ink);
        headPaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        headPaint.setTextSize(30f);
        StaticLayout headLayout = StaticLayout.Builder.obtain(headline, 0, headline.length(), headPaint, (int) (innerW - 64))
            .setMaxLines(3).build();

        float calloutH = headLayout.getHeight() + 210f;
        Paint calloutBg = new Paint(Paint.ANTI_ALIAS_FLAG);
        calloutBg.setColor((accentCol & 0x00FFFFFF) | 0x16000000);
        RectF calloutRect = new RectF(pad, y, W - pad, y + calloutH);
        c.drawRoundRect(calloutRect, 24, 24, calloutBg);

        // Status pill
        TextPaint pillPaint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        pillPaint.setColor(accentCol);
        pillPaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        pillPaint.setTextSize(22f);
        float pillW = pillPaint.measureText(statusText) + 34f;
        Paint pillBg = new Paint(Paint.ANTI_ALIAS_FLAG);
        pillBg.setColor((accentCol & 0x00FFFFFF) | 0x22000000);
        c.drawRoundRect(new RectF(pad + 32f, y + 22f, pad + 32f + pillW, y + 60f), 19, 19, pillBg);
        c.drawText(statusText, pad + 49f, y + 48f, pillPaint);

        // Big delta number
        TextPaint deltaPaint = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        deltaPaint.setColor(accentCol);
        deltaPaint.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        deltaPaint.setTextSize(54f);
        c.drawText(bigDelta, pad + 32f, y + 124f, deltaPaint);

        c.save();
        c.translate(pad + 32f, y + 140f);
        headLayout.draw(c);
        c.restore();

        // Upgraded Forest Plot 95% confidence interval bar inside callout
        float barLeft = pad + 44f;
        float barRight = W - pad - 44f;
        float barY = y + 148f + headLayout.getHeight() + 26f;
        double maxAbs = Math.max(15.0, Math.ceil(Math.max(Math.abs(qr.primaryGap.lowPts), Math.abs(qr.primaryGap.highPts)) / 5.0) * 5.0);
        Paint trackP = new Paint(Paint.ANTI_ALIAS_FLAG);
        trackP.setColor(0xFFD5DDE5);
        trackP.setStrokeWidth(7f);
        trackP.setStrokeCap(Paint.Cap.ROUND);
        c.drawLine(barLeft, barY, barRight, barY, trackP);
        float zeroX = (barLeft + barRight) / 2f;
        Paint zeroP = new Paint(Paint.ANTI_ALIAS_FLAG);
        zeroP.setColor(0xFF7B8794);
        zeroP.setStrokeWidth(3f);
        zeroP.setPathEffect(new DashPathEffect(new float[]{6f, 5f}, 0));
        c.drawLine(zeroX, barY - 18f, zeroX, barY + 18f, zeroP);
        float loX = (float) (zeroX + (qr.primaryGap.lowPts / maxAbs) * ((barRight - barLeft) / 2f));
        float hiX = (float) (zeroX + (qr.primaryGap.highPts / maxAbs) * ((barRight - barLeft) / 2f));
        float ptX = (float) (zeroX + (qr.primaryGap.diffPts / maxAbs) * ((barRight - barLeft) / 2f));
        Paint ciBandP = new Paint(Paint.ANTI_ALIAS_FLAG);
        ciBandP.setColor((accentCol & 0x00FFFFFF) | 0x44000000);
        c.drawRoundRect(new RectF(loX, barY - 10f, hiX, barY + 10f), 10f, 10f, ciBandP);
        Paint ciP = new Paint(Paint.ANTI_ALIAS_FLAG);
        ciP.setColor(accentCol);
        ciP.setStrokeWidth(6f);
        ciP.setStrokeCap(Paint.Cap.ROUND);
        c.drawLine(loX, barY, hiX, barY, ciP);
        c.drawLine(loX, barY - 11f, loX, barY + 11f, ciP);
        c.drawLine(hiX, barY - 11f, hiX, barY + 11f, ciP);
        c.drawCircle(ptX, barY, 12f, ciP);
        y += calloutH + 28f;

        // Legend row
        Paint dotP = new Paint(Paint.ANTI_ALIAS_FLAG);
        TextPaint legP = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        legP.setColor(muted);
        legP.setTextSize(26f);
        legP.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        float lx = pad;
        for (VersionStat vs : qr.versions) {
            int col = vs.version == 'A' ? colorA : (vs.version == 'B' ? colorB : colorN);
            dotP.setColor(col);
            c.drawCircle(lx + 10f, y + 12f, 10f, dotP);
            String label = (vs.version == 'N' ? "Neutral" : "Version " + vs.version) + " (" + formatInt(vs.totalVotes) + ")";
            c.drawText(label, lx + 28f, y + 21f, legP);
            lx += legP.measureText(label) + 64f;
        }
        y += 50f;

        // Answer bars (show up to 4 answers cleanly)
        TextPaint ansTitleP = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        ansTitleP.setColor(ink);
        ansTitleP.setTypeface(Typeface.create(Typeface.DEFAULT, Typeface.BOLD));
        ansTitleP.setTextSize(28f);
        TextPaint valP = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        valP.setColor(ink);
        valP.setTextSize(24f);
        Paint barBg = new Paint(Paint.ANTI_ALIAS_FLAG);
        barBg.setColor(0xFFEDF1F5);
        Paint barFill = new Paint(Paint.ANTI_ALIAS_FLAG);

        int maxAnswersToShow = Math.min(qr.versions.get(0).answers.size(), 4);
        for (int a = 0; a < maxAnswersToShow; a++) {
            String ansText = qr.versions.get(0).answers.get(a).text;
            c.drawText(ansText, pad, y + 24f, ansTitleP);
            y += 38f;
            for (VersionStat vs : qr.versions) {
                AnswerStat as = vs.answers.get(a);
                int col = vs.version == 'A' ? colorA : (vs.version == 'B' ? colorB : colorN);
                barFill.setColor(col);
                c.drawText(String.valueOf(vs.version), pad, y + 22f, legP);
                float bx = pad + 34f;
                float bw = innerW - 280f;
                c.drawRoundRect(new RectF(bx, y + 4f, bx + bw, y + 24f), 10, 10, barBg);
                float fw = Math.max(12f, (float) (bw * clamp(as.sharePct / 100.0, 0.0, 1.0)));
                c.drawRoundRect(new RectF(bx, y + 4f, bx + fw, y + 24f), 10, 10, barFill);
                String statStr = String.format(Locale.US, "%.1f%% (%.1f–%.1f)", as.sharePct, as.lowPct, as.highPct);
                c.drawText(statStr, bx + bw + 18f, y + 22f, valP);
                y += 34f;
            }
            y += 14f;
        }

        // Votes over time line chart
        float chartTop = Math.max(y + 18f, H - 360f);
        float chartBottom = H - 140f;
        if (chartBottom - chartTop >= 140f) {
            c.drawText(LocaleController.getString(R.string.KavenPollResultsOverTime), pad, chartTop - 16f, ansTitleP);
            float cl = pad + 64f;
            float cr = W - pad;
            int maxV = 1;
            for (VersionStat vs : qr.versions) {
                maxV = Math.max(maxV, vs.totalVotes);
            }
            Paint gridP = new Paint(Paint.ANTI_ALIAS_FLAG);
            gridP.setColor(0xFFE5EAF0);
            gridP.setStrokeWidth(2f);
            TextPaint axisP = new TextPaint(Paint.ANTI_ALIAS_FLAG);
            axisP.setColor(muted);
            axisP.setTextSize(22f);
            for (int g = 0; g <= 2; g++) {
                float gy = chartBottom - (chartBottom - chartTop) * (g / 2f);
                c.drawLine(cl, gy, cr, gy, gridP);
                String lbl = g == 0 ? "0" : (g == 2 ? String.format(Locale.US, "%.1fK", maxV / 1000.0) : String.format(Locale.US, "%.1fK", maxV / 2000.0));
                c.drawText(lbl, pad, gy + 8f, axisP);
            }
            for (VersionStat vs : qr.versions) {
                Paint lineP = new Paint(Paint.ANTI_ALIAS_FLAG);
                lineP.setStyle(Paint.Style.STROKE);
                lineP.setStrokeWidth(6f);
                lineP.setStrokeCap(Paint.Cap.ROUND);
                lineP.setStrokeJoin(Paint.Join.ROUND);
                lineP.setColor(vs.version == 'A' ? colorA : (vs.version == 'B' ? colorB : colorN));
                if (vs.version == 'N') {
                    lineP.setPathEffect(new DashPathEffect(new float[]{14, 10}, 0));
                }
                Path path = new Path();
                for (int i = 0; i < vs.cumulative24h.length; i++) {
                    float px = cl + (cr - cl) * (i / 12f);
                    float py = chartBottom - (chartBottom - chartTop) * ((float) vs.cumulative24h[i] / maxV);
                    if (i == 0) path.moveTo(px, py); else path.lineTo(px, py);
                }
                c.drawPath(path, lineP);
            }
            c.drawText("0h", cl, chartBottom + 30f, axisP);
            c.drawText("12h", (cl + cr) / 2f - 16f, chartBottom + 30f, axisP);
            c.drawText("24h", cr - 40f, chartBottom + 30f, axisP);
        }

        // Footer
        TextPaint footP = new TextPaint(Paint.ANTI_ALIAS_FLAG);
        footP.setColor(0xFF9AA5B1);
        footP.setTextSize(24f);
        String foot = LocaleController.getString(R.string.KavenPollResultsFooter);
        c.drawText(foot, pad, H - 72f, footP);

        File out = new File(exportDir(), "kaven_results_" + report.groupId + ".png");
        try (FileOutputStream fos = new FileOutputStream(out)) {
            bmp.compress(Bitmap.CompressFormat.PNG, 95, fos);
        } finally {
            bmp.recycle();
        }
        return out;
    }
}
