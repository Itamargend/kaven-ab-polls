package org.telegram.ui.Components.poll;

import static org.telegram.messenger.AndroidUtilities.dp;
import static org.telegram.messenger.LocaleController.formatString;
import static org.telegram.messenger.LocaleController.getString;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RenderEffect;
import android.graphics.Shader;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewOutlineProvider;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.annotation.NonNull;

import org.telegram.messenger.AndroidUtilities;
import org.telegram.messenger.ImageLocation;
import org.telegram.messenger.LocaleController;
import org.telegram.messenger.MediaController;
import org.telegram.messenger.R;
import org.telegram.ui.ActionBar.BottomSheet;
import org.telegram.ui.ActionBar.Theme;
import org.telegram.ui.Components.BackupImageView;
import org.telegram.ui.Components.LayoutHelper;
import org.telegram.ui.Components.poll.attached.PollAttachedMediaGallery;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.Locale;

/**
 * Kaven A/B polls (KAVEN.md): native bottom sheet that lets a channel owner preview every version
 * (A, B, optional Neutral) and every question as readers will see it — including picture blur reveal
 * and video play-to-end lock — before posting.
 */
public class KavenPollPreviewSheet extends BottomSheet {

    public static final int MODE_WORDING = 0;
    public static final int MODE_PICTURE = 1;
    public static final int MODE_VIDEO = 2;

    public static final class PreviewQuestion {
        public final CharSequence questionA;
        public final CharSequence questionB;
        public final CharSequence questionN;
        public final ArrayList<CharSequence> answers;
        public final PollAttachedMedia mediaA;
        public final PollAttachedMedia mediaB;
        public final PollAttachedMedia mediaN;

        public PreviewQuestion(CharSequence questionA, CharSequence questionB, CharSequence questionN,
                               ArrayList<CharSequence> answers,
                               PollAttachedMedia mediaA, PollAttachedMedia mediaB, PollAttachedMedia mediaN) {
            this.questionA = questionA;
            this.questionB = questionB;
            this.questionN = questionN;
            this.answers = answers;
            this.mediaA = mediaA;
            this.mediaB = mediaB;
            this.mediaN = mediaN;
        }
    }

    public static final class PreviewData {
        public final CharSequence channelTitle;
        public final int mode;
        public final boolean hasNeutral;
        public final boolean multipleChoice;
        public final boolean hideResults;
        public final String durationLabel;
        public final ArrayList<PreviewQuestion> questions;

        public PreviewData(CharSequence channelTitle, int mode, boolean hasNeutral, boolean multipleChoice,
                           boolean hideResults, String durationLabel, ArrayList<PreviewQuestion> questions) {
            this.channelTitle = channelTitle;
            this.mode = mode;
            this.hasNeutral = hasNeutral;
            this.multipleChoice = multipleChoice;
            this.hideResults = hideResults;
            this.durationLabel = durationLabel;
            this.questions = questions;
        }
    }

    private final PreviewData data;
    private final Runnable onPost;
    private int selectedVersion = 0; // 0 = A, 1 = B, 2 = N
    private int selectedQuestion = 0;
    private boolean mediaUnlocked = false;
    private final HashSet<Integer> selectedAnswers = new HashSet<>();

    private final ArrayList<TextView> versionTabs = new ArrayList<>();
    private final ArrayList<TextView> questionChips = new ArrayList<>();
    private FrameLayout mediaContainer;
    private BackupImageView mediaImageView;
    private View mediaScrim;
    private TextView mediaPill;
    private View videoPlayIcon;
    private TextView videoBadge;
    private TextView questionTextView;
    private TextView subtitleTextView;
    private LinearLayout answersContainer;
    private TextView cardFooterView;
    private TextView infoNoteView;

    public KavenPollPreviewSheet(Context context, Theme.ResourcesProvider resourcesProvider, PreviewData data, Runnable onPost) {
        super(context, false, resourcesProvider);
        this.data = data;
        this.onPost = onPost;
        setApplyBottomPadding(false);
        setApplyTopPadding(false);
        fixNavigationBar(getThemedColor(Theme.key_dialogBackground));

        LinearLayout root = new LinearLayout(context);
        root.setOrientation(LinearLayout.VERTICAL);

        // Header bar: Preview title + close button
        FrameLayout header = new FrameLayout(context);
        header.setPadding(dp(20), dp(16), dp(12), dp(8));

        TextView titleView = new TextView(context);
        titleView.setText(getString(R.string.KavenPollPreviewTitle));
        titleView.setTypeface(AndroidUtilities.bold());
        titleView.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 20);
        titleView.setTextColor(getThemedColor(Theme.key_dialogTextBlack));
        header.addView(titleView, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
            (LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT) | Gravity.CENTER_VERTICAL));

        ImageView closeBtn = new ImageView(context);
        closeBtn.setScaleType(ImageView.ScaleType.CENTER);
        closeBtn.setImageResource(R.drawable.msg_close);
        closeBtn.setColorFilter(getThemedColor(Theme.key_dialogTextGray3));
        closeBtn.setBackground(Theme.createSelectorDrawable(getThemedColor(Theme.key_listSelector), 1));
        closeBtn.setOnClickListener(v -> dismiss());
        header.addView(closeBtn, LayoutHelper.createFrame(36, 36,
            (LocaleController.isRTL ? Gravity.LEFT : Gravity.RIGHT) | Gravity.CENTER_VERTICAL));

        root.addView(header, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        // Scrollable preview content
        ScrollView scrollView = new ScrollView(context);
        scrollView.setVerticalScrollBarEnabled(false);

        LinearLayout content = new LinearLayout(context);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(16), dp(4), dp(16), dp(12));

        // Version segmented picker (Version A | Version B [| Neutral])
        LinearLayout versionTrack = new LinearLayout(context);
        versionTrack.setOrientation(LinearLayout.HORIZONTAL);
        versionTrack.setPadding(dp(3), dp(3), dp(3), dp(3));
        versionTrack.setBackground(Theme.createRoundRectDrawable(dp(10), Theme.multAlpha(getThemedColor(Theme.key_dialogTextBlack), 0.06f)));

        final int versionCount = data.hasNeutral ? 3 : 2;
        final String[] versionLabels = new String[] {
            getString(R.string.KavenPollPreviewVersionA),
            getString(R.string.KavenPollPreviewVersionB),
            getString(R.string.KavenPollPreviewNeutral)
        };
        for (int i = 0; i < versionCount; i++) {
            final int vIdx = i;
            TextView tab = new TextView(context);
            tab.setText(versionLabels[i]);
            tab.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 14);
            tab.setGravity(Gravity.CENTER);
            tab.setSingleLine(true);
            tab.setEllipsize(TextUtils.TruncateAt.END);
            tab.setOnClickListener(v -> {
                if (selectedVersion != vIdx) {
                    selectedVersion = vIdx;
                    mediaUnlocked = false;
                    selectedAnswers.clear();
                    updateUI();
                }
            });
            versionTabs.add(tab);
        }
        for (int k = 0; k < versionCount; k++) {
            int idx = LocaleController.isRTL ? (versionCount - 1 - k) : k;
            versionTrack.addView(versionTabs.get(idx), LayoutHelper.createLinear(0, 34, 1f));
        }
        content.addView(versionTrack, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 40, 0, 0, 0, 10));

        // Question switcher chips when multi-question
        if (data.questions.size() > 1) {
            LinearLayout qRow = new LinearLayout(context);
            qRow.setOrientation(LinearLayout.HORIZONTAL);
            qRow.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
            final int qCount = data.questions.size();
            for (int q = 0; q < qCount; q++) {
                final int qIdx = q;
                TextView chip = new TextView(context);
                chip.setText(formatString(R.string.KavenPollQuestionNum, q + 1));
                chip.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 13);
                chip.setPadding(dp(12), dp(6), dp(12), dp(6));
                chip.setOnClickListener(v -> {
                    if (selectedQuestion != qIdx) {
                        selectedQuestion = qIdx;
                        mediaUnlocked = false;
                        selectedAnswers.clear();
                        updateUI();
                    }
                });
                questionChips.add(chip);
            }
            for (int k = 0; k < qCount; k++) {
                int idx = LocaleController.isRTL ? (qCount - 1 - k) : k;
                qRow.addView(questionChips.get(idx), LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
                    LocaleController.isRTL ? (k == 0 ? 0 : 8) : 0, 0, LocaleController.isRTL ? 0 : (k == qCount - 1 ? 0 : 8), 0));
            }
            content.addView(qRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));
        }

        // Chat-like tinted container holding the preview poll bubble
        FrameLayout chatSurface = new FrameLayout(context);
        chatSurface.setPadding(dp(12), dp(14), dp(12), dp(14));
        final boolean dark = Theme.isCurrentThemeDark();
        chatSurface.setBackground(Theme.createRoundRectDrawable(dp(16), dark ? 0xFF151E27 : 0xFFE3EFDA));

        LinearLayout bubble = new LinearLayout(context);
        bubble.setOrientation(LinearLayout.VERTICAL);
        bubble.setPadding(dp(14), dp(12), dp(14), dp(12));
        bubble.setBackground(Theme.createRoundRectDrawable(dp(14), getThemedColor(Theme.key_windowBackgroundWhite)));

        // Channel title
        TextView channelView = new TextView(context);
        channelView.setText(TextUtils.isEmpty(data.channelTitle) ? "Kaven" : data.channelTitle);
        channelView.setTypeface(AndroidUtilities.bold());
        channelView.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 14);
        channelView.setTextColor(getThemedColor(Theme.key_featuredStickers_addButton));
        channelView.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
        bubble.addView(channelView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 8));

        // Media preview frame (shown for Q1 in Picture or Video mode)
        mediaContainer = new FrameLayout(context);
        mediaContainer.setClipToOutline(true);
        mediaContainer.setOutlineProvider(new ViewOutlineProvider() {
            @Override
            public void getOutline(View view, android.graphics.Outline outline) {
                outline.setRoundRect(0, 0, view.getWidth(), view.getHeight(), dp(10));
            }
        });
        mediaContainer.setBackgroundColor(dark ? 0xFF222E3A : 0xFFE8ECEF);

        mediaImageView = new BackupImageView(context);
        mediaImageView.setRoundRadius(dp(10));
        mediaContainer.addView(mediaImageView, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.MATCH_PARENT));

        mediaScrim = new View(context);
        mediaScrim.setBackgroundColor(0x55000000);
        mediaContainer.addView(mediaScrim, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.MATCH_PARENT));

        videoPlayIcon = new View(context) {
            private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
            private final Path triangle = new Path();
            @Override
            protected void onDraw(@NonNull Canvas canvas) {
                float cx = getWidth() / 2f;
                float cy = getHeight() / 2f;
                paint.setColor(0x88000000);
                canvas.drawCircle(cx, cy, Math.min(cx, cy), paint);
                paint.setColor(Color.WHITE);
                triangle.reset();
                triangle.moveTo(cx - dp(6), cy - dp(9));
                triangle.lineTo(cx + dp(10), cy);
                triangle.lineTo(cx - dp(6), cy + dp(9));
                triangle.close();
                canvas.drawPath(triangle, paint);
            }
        };
        mediaContainer.addView(videoPlayIcon, LayoutHelper.createFrame(52, 52, Gravity.CENTER));

        videoBadge = new TextView(context);
        videoBadge.setTextColor(Color.WHITE);
        videoBadge.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 12);
        videoBadge.setTypeface(AndroidUtilities.bold());
        videoBadge.setPadding(dp(10), dp(4), dp(10), dp(4));
        videoBadge.setBackground(Theme.createRoundRectDrawable(dp(10), 0xAA000000));
        mediaContainer.addView(videoBadge, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
            (LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT) | Gravity.TOP, 10, 10, 10, 0));

        mediaPill = new TextView(context);
        mediaPill.setTextColor(Color.WHITE);
        mediaPill.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 14);
        mediaPill.setTypeface(AndroidUtilities.bold());
        mediaPill.setPadding(dp(16), dp(8), dp(16), dp(8));
        mediaPill.setBackground(Theme.createRoundRectDrawable(dp(18), 0xB3000000));
        mediaContainer.addView(mediaPill, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, Gravity.CENTER));

        mediaContainer.setOnClickListener(v -> {
            mediaUnlocked = !mediaUnlocked;
            updateMediaState();
            updateAnswersUI();
        });
        bubble.addView(mediaContainer, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 196, 0, 0, 0, 10));

        // Question text
        questionTextView = new TextView(context);
        questionTextView.setTypeface(AndroidUtilities.bold());
        questionTextView.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 16);
        questionTextView.setTextColor(getThemedColor(Theme.key_windowBackgroundWhiteBlackText));
        questionTextView.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
        bubble.addView(questionTextView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 2));

        // Subtitle ("Poll with versions" or "Poll with versions · Question 1 of 2")
        subtitleTextView = new TextView(context);
        subtitleTextView.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 13);
        subtitleTextView.setTextColor(getThemedColor(Theme.key_windowBackgroundWhiteGrayText2));
        subtitleTextView.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
        bubble.addView(subtitleTextView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));

        // Answers container
        answersContainer = new LinearLayout(context);
        answersContainer.setOrientation(LinearLayout.VERTICAL);
        bubble.addView(answersContainer, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        // Poll card footer
        cardFooterView = new TextView(context);
        cardFooterView.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 12);
        cardFooterView.setTextColor(getThemedColor(Theme.key_windowBackgroundWhiteGrayText2));
        cardFooterView.setGravity(Gravity.CENTER);
        cardFooterView.setPadding(0, dp(10), 0, dp(2));
        bubble.addView(cardFooterView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        chatSurface.addView(bubble, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        content.addView(chatSurface, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));

        scrollView.addView(content, LayoutHelper.createScroll(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, Gravity.TOP));
        root.addView(scrollView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 0, 1f));

        // Bottom Post CTA button
        FrameLayout buttonWrap = new FrameLayout(context);
        buttonWrap.setPadding(dp(16), dp(8), dp(16), dp(16));

        TextView postButton = new TextView(context);
        postButton.setText(getString(R.string.KavenPollPreviewPost));
        postButton.setTypeface(AndroidUtilities.bold());
        postButton.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 15);
        postButton.setTextColor(getThemedColor(Theme.key_featuredStickers_buttonText));
        postButton.setGravity(Gravity.CENTER);
        postButton.setBackground(Theme.createSimpleSelectorRoundRectDrawable(dp(12),
            getThemedColor(Theme.key_featuredStickers_addButton),
            getThemedColor(Theme.key_featuredStickers_addButtonPressed)));
        postButton.setOnClickListener(v -> {
            dismiss();
            if (onPost != null) {
                onPost.run();
            }
        });
        buttonWrap.addView(postButton, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, 48));
        root.addView(buttonWrap, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        setCustomView(root);
        updateUI();
    }

    private boolean isMediaLockedNow() {
        return selectedQuestion == 0 && data.mode != MODE_WORDING && !mediaUnlocked;
    }

    private PollAttachedMedia currentMedia() {
        if (selectedQuestion != 0 || data.mode == MODE_WORDING) {
            return null;
        }
        final PreviewQuestion q = data.questions.get(0);
        if (selectedVersion == 1) {
            return q.mediaB;
        } else if (selectedVersion == 2) {
            return q.mediaN;
        }
        return q.mediaA;
    }

    private void updateUI() {
        final int activeBg = getThemedColor(Theme.key_featuredStickers_addButton);
        final int activeText = getThemedColor(Theme.key_featuredStickers_buttonText);
        final int inactiveText = getThemedColor(Theme.key_dialogTextGray3);
        for (int i = 0; i < versionTabs.size(); i++) {
            final boolean sel = i == selectedVersion;
            TextView tab = versionTabs.get(i);
            tab.setBackground(sel ? Theme.createRoundRectDrawable(dp(8), activeBg) : null);
            tab.setTextColor(sel ? activeText : inactiveText);
            tab.setTypeface(sel ? AndroidUtilities.bold() : Typeface.DEFAULT);
        }
        for (int i = 0; i < questionChips.size(); i++) {
            final boolean sel = i == selectedQuestion;
            TextView chip = questionChips.get(i);
            chip.setBackground(Theme.createRoundRectDrawable(dp(14),
                sel ? activeBg : Theme.multAlpha(getThemedColor(Theme.key_dialogTextBlack), 0.08f)));
            chip.setTextColor(sel ? activeText : getThemedColor(Theme.key_dialogTextBlack));
            chip.setTypeface(sel ? AndroidUtilities.bold() : Typeface.DEFAULT);
        }

        final PreviewQuestion q = data.questions.get(selectedQuestion);
        final CharSequence qText;
        if (selectedQuestion == 0 && data.mode == MODE_WORDING) {
            qText = selectedVersion == 1 ? q.questionB : (selectedVersion == 2 ? q.questionN : q.questionA);
        } else {
            qText = q.questionA;
        }
        questionTextView.setText(qText);

        String sub = getString(R.string.KavenPollWithVersions);
        if (data.questions.size() > 1) {
            sub = sub + " · " + formatString(R.string.KavenPollQuestionOf, selectedQuestion + 1, data.questions.size());
        }
        subtitleTextView.setText(sub);

        updateMediaState();
        updateAnswersUI();

        StringBuilder footer = new StringBuilder();
        if (data.hideResults) {
            footer.append(getString(R.string.KavenPollPreviewResultsHidden));
        }
        if (!TextUtils.isEmpty(data.durationLabel)) {
            if (footer.length() > 0) footer.append(" · ");
            footer.append(data.durationLabel);
        }
        if (footer.length() > 0) footer.append(" · ");
        footer.append(getString(R.string.KavenPollAnonymousTitle));
        cardFooterView.setText(footer.toString());
    }

    private void updateMediaState() {
        final PollAttachedMedia media = currentMedia();
        if (media == null) {
            mediaContainer.setVisibility(View.GONE);
            return;
        }
        mediaContainer.setVisibility(View.VISIBLE);

        // Bind image or video thumbnail
        ImageLocation location = null;
        int durationSec = 0;
        if (media instanceof PollAttachedMediaGallery) {
            MediaController.PhotoEntry entry = ((PollAttachedMediaGallery) media).photoEntry;
            if (entry != null) {
                durationSec = entry.duration;
                if (entry.coverPath != null) {
                    location = ImageLocation.getForPath(entry.coverPath);
                } else if (entry.thumbPath != null) {
                    location = ImageLocation.getForPath(entry.thumbPath);
                } else if (entry.path != null) {
                    if (entry.isVideo && !entry.isLivePhoto()) {
                        location = ImageLocation.getForPath("vthumb://" + entry.imageId + ":" + entry.path);
                    } else {
                        location = ImageLocation.getForPath("thumb://" + entry.imageId + ":" + entry.path);
                    }
                }
            }
        }
        if (location != null) {
            mediaImageView.setImage(location, "400_300", (Drawable) null, null);
        } else {
            mediaImageView.setImageDrawable(null);
        }

        if (data.mode == MODE_PICTURE) {
            videoPlayIcon.setVisibility(View.GONE);
            videoBadge.setVisibility(View.GONE);
            if (!mediaUnlocked) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    mediaImageView.setRenderEffect(RenderEffect.createBlurEffect(36f, 36f, Shader.TileMode.CLAMP));
                }
                mediaScrim.setVisibility(View.VISIBLE);
                mediaScrim.setBackgroundColor(Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ? 0x44000000 : 0xCC222222);
                mediaPill.setVisibility(View.VISIBLE);
                mediaPill.setText(getString(R.string.KavenPollRevealHint));
            } else {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    mediaImageView.setRenderEffect(null);
                }
                mediaScrim.setVisibility(View.GONE);
                mediaPill.setVisibility(View.GONE);
            }
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                mediaImageView.setRenderEffect(null);
            }
            mediaPill.setVisibility(View.GONE);
            mediaScrim.setVisibility(mediaUnlocked ? View.GONE : View.VISIBLE);
            mediaScrim.setBackgroundColor(0x33000000);
            videoPlayIcon.setVisibility(View.VISIBLE);
            videoBadge.setVisibility(View.VISIBLE);
            if (!mediaUnlocked) {
                final String hint = getString(R.string.KavenPollWatchHint);
                if (durationSec > 0) {
                    final String dur = String.format(Locale.US, "%d:%02d", durationSec / 60, durationSec % 60);
                    videoBadge.setText(dur + " · " + hint);
                } else {
                    videoBadge.setText(hint);
                }
                videoBadge.setBackground(Theme.createRoundRectDrawable(dp(10), 0xAA000000));
            } else {
                videoBadge.setText(getString(R.string.KavenPollPreviewWatched));
                videoBadge.setBackground(Theme.createRoundRectDrawable(dp(10), 0xCC1E8E3E));
            }
        }
    }

    private void updateAnswersUI() {
        answersContainer.removeAllViews();
        final Context context = getContext();
        final PreviewQuestion q = data.questions.get(selectedQuestion);
        final boolean locked = isMediaLockedNow();
        final int textColor = getThemedColor(Theme.key_windowBackgroundWhiteBlackText);
        final int accentColor = getThemedColor(Theme.key_featuredStickers_addButton);
        final int borderColor = getThemedColor(Theme.key_windowBackgroundWhiteGrayText4);

        for (int i = 0; i < q.answers.size(); i++) {
            final int ansIdx = i;
            final boolean checked = selectedAnswers.contains(ansIdx);
            LinearLayout row = new LinearLayout(context);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(dp(2), dp(10), dp(2), dp(10));
            row.setAlpha(locked ? 0.55f : 1.0f);

            View circle = new View(context) {
                private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
                @Override
                protected void onDraw(@NonNull Canvas canvas) {
                    float cx = getWidth() / 2f;
                    float cy = getHeight() / 2f;
                    float r = dp(9);
                    if (checked) {
                        paint.setStyle(Paint.Style.FILL);
                        paint.setColor(accentColor);
                        if (data.multipleChoice) {
                            canvas.drawRoundRect(cx - r, cy - r, cx + r, cy + r, dp(5), dp(5), paint);
                        } else {
                            canvas.drawCircle(cx, cy, r, paint);
                        }
                        paint.setStyle(Paint.Style.STROKE);
                        paint.setColor(Color.WHITE);
                        paint.setStrokeWidth(dp(2));
                        paint.setStrokeCap(Paint.Cap.ROUND);
                        paint.setStrokeJoin(Paint.Join.ROUND);
                        canvas.drawLine(cx - dp(4), cy, cx - dp(1), cy + dp(3), paint);
                        canvas.drawLine(cx - dp(1), cy + dp(3), cx + dp(4.5f), cy - dp(3), paint);
                    } else {
                        paint.setStyle(Paint.Style.STROKE);
                        paint.setStrokeWidth(dp(1.6f));
                        paint.setColor(borderColor);
                        if (data.multipleChoice) {
                            canvas.drawRoundRect(cx - r, cy - r, cx + r, cy + r, dp(5), dp(5), paint);
                        } else {
                            canvas.drawCircle(cx, cy, r, paint);
                        }
                    }
                }
            };

            TextView label = new TextView(context);
            label.setText(q.answers.get(i));
            label.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 15);
            label.setTextColor(textColor);
            label.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);

            if (LocaleController.isRTL) {
                row.addView(label, LayoutHelper.createLinear(0, LayoutHelper.WRAP_CONTENT, 1f, 0, 0, 12, 0));
                row.addView(circle, LayoutHelper.createLinear(22, 22));
            } else {
                row.addView(circle, LayoutHelper.createLinear(22, 22, 0, 0, 12, 0));
                row.addView(label, LayoutHelper.createLinear(0, LayoutHelper.WRAP_CONTENT, 1f));
            }

            row.setOnClickListener(v -> {
                if (isMediaLockedNow()) {
                    Toast.makeText(context, getString(data.mode == MODE_PICTURE ? R.string.KavenPollRevealFirst : R.string.KavenPollWatchFirst), Toast.LENGTH_SHORT).show();
                    return;
                }
                if (data.multipleChoice) {
                    if (selectedAnswers.contains(ansIdx)) {
                        selectedAnswers.remove(ansIdx);
                    } else {
                        selectedAnswers.add(ansIdx);
                    }
                } else {
                    selectedAnswers.clear();
                    selectedAnswers.add(ansIdx);
                }
                updateAnswersUI();
            });
            answersContainer.addView(row, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        }
    }
}
