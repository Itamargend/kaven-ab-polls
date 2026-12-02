package org.telegram.ui.Components.poll;

import static org.telegram.messenger.AndroidUtilities.dp;

import android.animation.ValueAnimator;
import android.content.Context;
import android.content.Intent;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.DashPathEffect;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.Shader;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewOutlineProvider;
import android.view.animation.DecelerateInterpolator;
import android.widget.FrameLayout;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import androidx.core.content.FileProvider;

import org.telegram.messenger.AndroidUtilities;
import org.telegram.messenger.ApplicationLoader;
import org.telegram.messenger.FileLoader;
import org.telegram.messenger.FileLog;
import org.telegram.messenger.ImageLocation;
import org.telegram.messenger.LocaleController;
import org.telegram.messenger.MessageObject;
import org.telegram.messenger.R;
import org.telegram.messenger.Utilities;
import org.telegram.messenger.kaven.KavenAbPolls;
import org.telegram.messenger.kaven.KavenAbResults;
import org.telegram.messenger.kaven.KavenAbTag;
import org.telegram.tgnet.TLRPC;
import org.telegram.ui.ActionBar.ActionBar;
import org.telegram.ui.ActionBar.ActionBarMenu;
import org.telegram.ui.ActionBar.BaseFragment;
import org.telegram.ui.ActionBar.BottomSheet;
import org.telegram.ui.ActionBar.Theme;
import org.telegram.ui.Components.BackupImageView;
import org.telegram.ui.Components.LayoutHelper;

import java.io.File;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Owner-only A/B poll results screen (KAVEN-PLAN.md step 3.3 + visual redesign):
 * side-by-side creative face-off, animated big-delta verdict with Absolute/Relative lift toggle,
 * Statsig/GrowthBook-style Forest Plot 95% confidence interval, 3-tile KPI strip, tappable legend
 * filtering, interactive Telegram-style 24h scrubbable area-line chart, country/language pills,
 * and CSV / Excel (.xlsx) / PNG exports.
 */
public class KavenResultsActivity extends BaseFragment {

    private static final int MENU_EXPORT = 1;

    private static final int COLOR_A = 0xFF3390EC;
    private static final int COLOR_B = 0xFF2ECC71;
    private static final int COLOR_N = 0xFF8E99A4;
    private static final int COLOR_GOLD = 0xFFF59E0B;

    private final MessageObject anchorMessage;
    private final String channelTitle;

    private KavenAbResults.Report report;
    private int selectedQuestionIndex = 0;
    private int selectedTabIndex = 0; // 0 = Compare, 1.. = Version A / B / Neutral
    private boolean showRelativeLift = false;
    private char focusedVersion = 0; // 0 = all visible; 'A'/'B'/'N' = highlight/isolate that version

    private FrameLayout rootLayout;
    private ProgressBar loadingSpinner;
    private ScrollView scrollView;
    private LinearLayout contentContainer;
    private HorizontalScrollView questionBarScroll;
    private LinearLayout questionChipsRow;
    private LinearLayout tabsRow;
    private LinearLayout bodyContainer;

    private ValueAnimator entryAnimator;
    private final List<AnimatableStatView> animatableViews = new ArrayList<>();
    private TextView heroDeltaView;
    private double heroTargetDelta = 0.0;
    private boolean heroDeltaIsRelative = false;

    public KavenResultsActivity(MessageObject anchorMessage, String channelTitle) {
        this.anchorMessage = anchorMessage;
        this.channelTitle = channelTitle != null ? channelTitle : "";
    }

    @Override
    public View createView(Context context) {
        actionBar.setBackButtonImage(R.drawable.ic_ab_back);
        actionBar.setAllowOverlayTitle(true);
        actionBar.setTitle(LocaleController.getString(R.string.KavenPollCompareVersions));
        actionBar.setActionBarMenuOnItemClick(new ActionBar.ActionBarMenuOnItemClick() {
            @Override
            public void onItemClick(int id) {
                if (id == -1) {
                    finishFragment();
                } else if (id == MENU_EXPORT) {
                    showExportSheet();
                }
            }
        });

        ActionBarMenu menu = actionBar.createMenu();
        menu.addItem(MENU_EXPORT, R.drawable.msg_share);

        rootLayout = new FrameLayout(context);
        rootLayout.setBackgroundColor(getThemedColor(Theme.key_windowBackgroundGray));

        scrollView = new ScrollView(context);
        scrollView.setFillViewport(true);
        scrollView.setVisibility(View.GONE);
        rootLayout.addView(scrollView, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.MATCH_PARENT));

        contentContainer = new LinearLayout(context);
        contentContainer.setOrientation(LinearLayout.VERTICAL);
        contentContainer.setPadding(dp(12), dp(10), dp(12), dp(28));
        scrollView.addView(contentContainer, LayoutHelper.createScroll(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, Gravity.TOP));

        // Optional multi-question switcher
        questionBarScroll = new HorizontalScrollView(context);
        questionBarScroll.setFillViewport(true);
        questionBarScroll.setHorizontalScrollBarEnabled(false);
        questionBarScroll.setVisibility(View.GONE);
        questionChipsRow = new LinearLayout(context);
        questionChipsRow.setOrientation(LinearLayout.HORIZONTAL);
        questionChipsRow.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
        questionBarScroll.addView(questionChipsRow, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        contentContainer.addView(questionBarScroll, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));

        // Segmented tab bar (Compare | Version A | Version B [| Neutral])
        tabsRow = new LinearLayout(context);
        tabsRow.setOrientation(LinearLayout.HORIZONTAL);
        tabsRow.setPadding(dp(3), dp(3), dp(3), dp(3));
        GradientDrawable tabsBg = new GradientDrawable();
        tabsBg.setColor(getThemedColor(Theme.key_windowBackgroundWhite));
        tabsBg.setCornerRadius(dp(12));
        tabsRow.setBackground(tabsBg);
        contentContainer.addView(tabsRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));

        bodyContainer = new LinearLayout(context);
        bodyContainer.setOrientation(LinearLayout.VERTICAL);
        contentContainer.addView(bodyContainer, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        loadingSpinner = new ProgressBar(context);
        rootLayout.addView(loadingSpinner, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, Gravity.CENTER));

        KavenAbResults.loadReport(currentAccount, anchorMessage, channelTitle, loaded -> {
            if (getParentActivity() == null) {
                return;
            }
            loadingSpinner.setVisibility(View.GONE);
            if (loaded == null || loaded.questions.isEmpty()) {
                finishFragment();
                return;
            }
            report = loaded;
            KavenAbTag anchorTag = KavenAbPolls.tagOf(anchorMessage);
            if (anchorTag != null) {
                for (int i = 0; i < report.questions.size(); i++) {
                    if (report.questions.get(i).questionIndex == anchorTag.questionIndex) {
                        selectedQuestionIndex = i;
                        break;
                    }
                }
            }
            scrollView.setVisibility(View.VISIBLE);
            rebuildQuestionChips();
            rebuildTabs();
            rebuildBody(true);
        });

        fragmentView = rootLayout;
        return fragmentView;
    }

    @Override
    public void onFragmentDestroy() {
        if (entryAnimator != null) {
            entryAnimator.cancel();
            entryAnimator = null;
        }
        super.onFragmentDestroy();
    }

    private void rebuildQuestionChips() {
        Context ctx = getParentActivity();
        if (ctx == null || report == null) {
            return;
        }
        if (report.questions.size() <= 1) {
            questionBarScroll.setVisibility(View.GONE);
            return;
        }
        questionBarScroll.setVisibility(View.VISIBLE);
        questionChipsRow.removeAllViews();
        int accent = getThemedColor(Theme.key_featuredStickers_addButton);
        int cardBg = getThemedColor(Theme.key_windowBackgroundWhite);
        int textColor = getThemedColor(Theme.key_windowBackgroundWhiteBlackText);

        final int qCount = report.questions.size();
        for (int k = 0; k < qCount; k++) {
            final int idx = LocaleController.isRTL ? (qCount - 1 - k) : k;
            boolean active = idx == selectedQuestionIndex;
            TextView chip = new TextView(ctx);
            chip.setText(LocaleController.formatString(R.string.KavenPollQuestionNum, report.questions.get(idx).questionIndex + 1));
            chip.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 13);
            chip.setTypeface(AndroidUtilities.bold());
            chip.setPadding(dp(14), dp(7), dp(14), dp(7));
            chip.setTextColor(active ? 0xFFFFFFFF : textColor);
            GradientDrawable bg = new GradientDrawable();
            bg.setColor(active ? accent : cardBg);
            bg.setCornerRadius(dp(16));
            chip.setBackground(bg);
            chip.setOnClickListener(v -> {
                if (selectedQuestionIndex != idx) {
                    v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
                    selectedQuestionIndex = idx;
                    focusedVersion = 0;
                    rebuildQuestionChips();
                    rebuildTabs();
                    rebuildBody(true);
                }
            });
            LinearLayout.LayoutParams lp = LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
                LocaleController.isRTL ? (k == 0 ? 0 : 8) : 0, 0, LocaleController.isRTL ? 0 : (k == qCount - 1 ? 0 : 8), 0);
            questionChipsRow.addView(chip, lp);
        }
    }

    private void rebuildTabs() {
        Context ctx = getParentActivity();
        if (ctx == null || report == null) {
            return;
        }
        KavenAbResults.QuestionReport qr = report.questions.get(selectedQuestionIndex);
        int tabCount = 1 + qr.versions.size();
        if (selectedTabIndex >= tabCount) {
            selectedTabIndex = 0;
        }
        tabsRow.removeAllViews();
        int accent = getThemedColor(Theme.key_featuredStickers_addButton);
        int muted = getThemedColor(Theme.key_windowBackgroundWhiteGrayText);

        for (int k = 0; k < tabCount; k++) {
            final int idx = LocaleController.isRTL ? (tabCount - 1 - k) : k;
            boolean active = idx == selectedTabIndex;
            String title = idx == 0
                ? LocaleController.getString(R.string.KavenPollTabCompare)
                : versionDisplayName(qr.versions.get(idx - 1).version);
            TextView tab = new TextView(ctx);
            tab.setText(title);
            tab.setGravity(Gravity.CENTER);
            tab.setSingleLine(true);
            tab.setEllipsize(TextUtils.TruncateAt.END);
            tab.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 13);
            tab.setTypeface(AndroidUtilities.bold());
            tab.setPadding(dp(6), dp(9), dp(6), dp(9));
            tab.setTextColor(active ? 0xFFFFFFFF : muted);
            if (active) {
                GradientDrawable bg = new GradientDrawable();
                bg.setColor(accent);
                bg.setCornerRadius(dp(9));
                tab.setBackground(bg);
            }
            tab.setOnClickListener(v -> {
                if (selectedTabIndex != idx) {
                    v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
                    selectedTabIndex = idx;
                    rebuildTabs();
                    rebuildBody(true);
                }
            });
            tabsRow.addView(tab, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
        }
    }

    private void rebuildBody(boolean animate) {
        Context ctx = getParentActivity();
        if (ctx == null || report == null) {
            return;
        }
        if (entryAnimator != null) {
            entryAnimator.cancel();
            entryAnimator = null;
        }
        animatableViews.clear();
        heroDeltaView = null;
        bodyContainer.removeAllViews();

        KavenAbResults.QuestionReport qr = report.questions.get(selectedQuestionIndex);
        if (selectedTabIndex == 0) {
            buildCompareTab(ctx, qr, animate);
        } else {
            int vIdx = Math.min(selectedTabIndex - 1, qr.versions.size() - 1);
            buildVersionTab(ctx, qr, qr.versions.get(vIdx));
        }
        buildBottomExportButton(ctx);

        if (animate) {
            startEntryAnimation();
        } else {
            for (AnimatableStatView v : animatableViews) {
                v.setAnimProgress(1f);
            }
        }
    }

    private void startEntryAnimation() {
        entryAnimator = ValueAnimator.ofFloat(0f, 1f);
        entryAnimator.setDuration(560L);
        entryAnimator.setInterpolator(new DecelerateInterpolator(2.1f));
        entryAnimator.addUpdateListener(anim -> {
            float p = (float) anim.getAnimatedValue();
            for (int i = 0; i < animatableViews.size(); i++) {
                animatableViews.get(i).setAnimProgress(p);
            }
            if (heroDeltaView != null) {
                double val = heroTargetDelta * p;
                heroDeltaView.setText(heroDeltaIsRelative
                    ? KavenAbResults.formatSignedPct(val)
                    : String.format(Locale.US, "%+.1f pts", val));
            }
        });
        entryAnimator.start();
    }

    private void buildCompareTab(Context ctx, KavenAbResults.QuestionReport qr, boolean playSparkle) {
        int textColor = getThemedColor(Theme.key_windowBackgroundWhiteBlackText);
        int subColor = getThemedColor(Theme.key_windowBackgroundWhiteGrayText);

        final KavenAbResults.GapStat gap = qr.primaryGap;
        final char winnerChar = gap.significant ? (gap.diffPts > 0 ? gap.leftVersion : gap.rightVersion) : 0;
        final int accentColor = gap.significant ? versionColor(winnerChar) : COLOR_N;

        // 1. Hero Verdict & Creative Face-Off Card
        FrameLayout heroWrap = new FrameLayout(ctx);
        LinearLayout heroCard = createCard(ctx);
        heroWrap.addView(heroCard, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        // Top row: Status pill + Absolute/Relative lift toggle
        LinearLayout topStatusRow = new LinearLayout(ctx);
        topStatusRow.setOrientation(LinearLayout.HORIZONTAL);
        topStatusRow.setGravity(Gravity.CENTER_VERTICAL);

        TextView statusPill = new TextView(ctx);
        statusPill.setText(gap.significant
            ? ("✓  " + LocaleController.getString(R.string.KavenPollResultsClearWinner))
            : ("≈  " + LocaleController.getString(R.string.KavenPollResultsInconclusiveBadge)));
        statusPill.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 12);
        statusPill.setTypeface(AndroidUtilities.bold());
        statusPill.setTextColor(accentColor);
        statusPill.setPadding(dp(10), dp(5), dp(10), dp(5));
        GradientDrawable pillBg = new GradientDrawable();
        pillBg.setColor((accentColor & 0x00FFFFFF) | 0x20000000);
        pillBg.setCornerRadius(dp(14));
        statusPill.setBackground(pillBg);

        TextView liftToggle = new TextView(ctx);
        liftToggle.setText(showRelativeLift
            ? LocaleController.getString(R.string.KavenPollResultsModeRelative)
            : LocaleController.getString(R.string.KavenPollResultsModeAbsolute));
        liftToggle.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 11.5f);
        liftToggle.setTypeface(AndroidUtilities.bold());
        liftToggle.setTextColor(subColor);
        liftToggle.setPadding(dp(10), dp(5), dp(10), dp(5));
        GradientDrawable toggleBg = new GradientDrawable();
        toggleBg.setColor((subColor & 0x00FFFFFF) | 0x1E000000);
        toggleBg.setCornerRadius(dp(12));
        liftToggle.setBackground(toggleBg);
        liftToggle.setOnClickListener(v -> {
            v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
            showRelativeLift = !showRelativeLift;
            rebuildBody(false);
        });

        View flexSpacer = new View(ctx);
        if (LocaleController.isRTL) {
            topStatusRow.addView(liftToggle, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
            topStatusRow.addView(flexSpacer, new LinearLayout.LayoutParams(0, 1, 1f));
            topStatusRow.addView(statusPill, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
        } else {
            topStatusRow.addView(statusPill, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
            topStatusRow.addView(flexSpacer, new LinearLayout.LayoutParams(0, 1, 1f));
            topStatusRow.addView(liftToggle, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
        }
        heroCard.addView(topStatusRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));

        // Visual Creative Face-Off (for Picture / Video polls) OR Wording quote cards
        if (qr.testType == KavenAbResults.TEST_PICTURE || qr.testType == KavenAbResults.TEST_VIDEO) {
            TextView qTv = makeLabel(ctx, qr.versions.get(0).question, 16, textColor, true);
            heroCard.addView(qTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));
            heroCard.addView(buildCreativeFaceOffRow(ctx, qr, winnerChar, textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));
        } else if (qr.versions.size() >= 2 && !TextUtils.equals(qr.versions.get(0).question, qr.versions.get(1).question)) {
            heroCard.addView(makeVersionQuoteCard(ctx, 'A', qr.versions.get(0).question, winnerChar == 'A', textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));
            heroCard.addView(makeVersionQuoteCard(ctx, 'B', qr.versions.get(1).question, winnerChar == 'B', textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));
        } else {
            TextView qTv = makeLabel(ctx, qr.versions.get(0).question, 16, textColor, true);
            heroCard.addView(qTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));
        }

        // Big Hero Lift + Forest Plot callout box
        LinearLayout callout = new LinearLayout(ctx);
        callout.setOrientation(LinearLayout.VERTICAL);
        callout.setPadding(dp(14), dp(14), dp(14), dp(12));
        GradientDrawable calloutBg = new GradientDrawable();
        calloutBg.setColor((accentColor & 0x00FFFFFF) | 0x16000000);
        calloutBg.setCornerRadius(dp(14));
        callout.setBackground(calloutBg);

        double displayDelta = gap.displayDelta(showRelativeLift);
        heroTargetDelta = displayDelta;
        heroDeltaIsRelative = showRelativeLift;

        TextView bigDeltaTv = makeLabel(ctx,
            showRelativeLift ? KavenAbResults.formatSignedPct(displayDelta) : String.format(Locale.US, "%+.1f pts", displayDelta),
            30, accentColor, true);
        bigDeltaTv.setFontFeatureSettings("tnum");
        heroDeltaView = bigDeltaTv;
        callout.addView(bigDeltaTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 2));

        String leadSubtitle;
        if (showRelativeLift) {
            leadSubtitle = LocaleController.formatString(
                R.string.KavenPollResultsRelativeLift,
                KavenAbResults.formatSignedPct(displayDelta),
                gap.answerText
            );
        } else if (gap.significant) {
            leadSubtitle = LocaleController.formatString(
                R.string.KavenPollResultsLeadsOn,
                String.valueOf(winnerChar),
                gap.answerText
            );
        } else {
            leadSubtitle = LocaleController.formatString(
                R.string.KavenPollResultsTooCloseSub,
                KavenAbResults.formatSignedPts(gap.diffPts),
                gap.answerText,
                KavenAbResults.formatSignedPts(gap.lowPts),
                KavenAbResults.formatSignedPts(gap.highPts)
            );
        }
        TextView leadTv = makeLabel(ctx, leadSubtitle, 14f, textColor, true);
        callout.addView(leadTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));

        GapIntervalView gapView = new GapIntervalView(ctx, gap, subColor);
        animatableViews.add(gapView);
        callout.addView(gapView, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 64, 0, 0, 0, 0));

        TextView ciCaption = makeLabel(ctx, KavenAbResults.formatCiRange(gap), 11.5f, subColor, false);
        ciCaption.setFontFeatureSettings("tnum");
        ciCaption.setGravity(Gravity.CENTER_HORIZONTAL);
        callout.addView(ciCaption, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 2, 0, 0));

        heroCard.addView(callout, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        // Subtle celebratory sparkle overlay for a statistically significant winner
        if (gap.significant && playSparkle) {
            WinnerSparkleView sparkle = new WinnerSparkleView(ctx, accentColor);
            heroWrap.addView(sparkle, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, 96, Gravity.TOP));
            sparkle.play();
        }
        bodyContainer.addView(heroWrap, cardLayoutParams());

        // 2. 3-Tile Executive KPI Strip
        bodyContainer.addView(buildKpiStrip(ctx, qr, textColor, subColor), cardLayoutParams());

        // 3. Interactive Answers Comparison Card (with tappable legend pills + 95% CI whiskers on bars!)
        LinearLayout answersCard = createCard(ctx);
        answersCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsAnswersTitle)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));

        LinearLayout legendRow = new LinearLayout(ctx);
        legendRow.setOrientation(LinearLayout.HORIZONTAL);
        legendRow.setGravity((LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT) | Gravity.CENTER_VERTICAL);
        final int vCount = qr.versions.size();
        for (int k = 0; k < vCount; k++) {
            KavenAbResults.VersionStat vs = qr.versions.get(LocaleController.isRTL ? (vCount - 1 - k) : k);
            legendRow.addView(makeInteractiveLegendChip(ctx, vs.version, versionColor(vs.version), textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
                    LocaleController.isRTL ? (k == 0 ? 0 : 8) : 0, 0, LocaleController.isRTL ? 0 : (k == vCount - 1 ? 0 : 8), 0));
        }
        answersCard.addView(legendRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));

        int answerCount = qr.versions.get(0).answers.size();
        for (int a = 0; a < answerCount; a++) {
            String ansTitle = qr.versions.get(0).answers.get(a).text;
            TextView ansTv = makeLabel(ctx, ansTitle, 14.5f, textColor, true);
            answersCard.addView(ansTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, a == 0 ? 0 : 14, 0, 6));

            double bestShare = -1.0;
            for (KavenAbResults.VersionStat vs : qr.versions) {
                bestShare = Math.max(bestShare, vs.answers.get(a).sharePct);
            }
            for (KavenAbResults.VersionStat vs : qr.versions) {
                KavenAbResults.AnswerStat as = vs.answers.get(a);
                boolean dimmed = focusedVersion != 0 && focusedVersion != vs.version;
                boolean isLeader = Math.abs(as.sharePct - bestShare) < 0.05 && !dimmed;
                LinearLayout barRow = buildAnswerBarRow(ctx, vs.version, versionColor(vs.version), as, isLeader, textColor, subColor);
                barRow.setAlpha(dimmed ? 0.28f : 1.0f);
                answersCard.addView(barRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));
            }
        }

        StringBuilder totalsSb = new StringBuilder();
        for (int i = 0; i < qr.versions.size(); i++) {
            KavenAbResults.VersionStat vs = qr.versions.get(i);
            if (i > 0) totalsSb.append("  ·  ");
            totalsSb.append(vs.version == 'N' ? LocaleController.getString(R.string.KavenPollPreviewNeutral) : String.valueOf(vs.version))
                .append(": ").append(KavenAbResults.formatInt(vs.totalVotes));
        }
        TextView totalsTv = makeLabel(ctx, totalsSb.toString(), 12, subColor, false);
        totalsTv.setFontFeatureSettings("tnum");
        answersCard.addView(totalsTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 8, 0, 0));
        bodyContainer.addView(answersCard, cardLayoutParams());

        // 4. Visual "Against Neutral" Card (3-version polls only)
        if (qr.aVsNeutral != null && qr.bVsNeutral != null) {
            LinearLayout neutralCard = createCard(ctx);
            neutralCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsVersusNeutral)),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));
            neutralCard.addView(buildVsNeutralBlock(ctx, 'A', qr.aVsNeutral, textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));
            neutralCard.addView(buildVsNeutralBlock(ctx, 'B', qr.bVsNeutral, textColor, subColor),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
            bodyContainer.addView(neutralCard, cardLayoutParams());
        }

        // 5. Interactive Telegram-Style 24h Votes-Over-Time Area-Line Chart with Scrubbing
        LinearLayout chartCard = createCard(ctx);
        chartCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsOverTime)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));

        TextView scrubHud = makeLabel(ctx, "", 12, textColor, true);
        scrubHud.setFontFeatureSettings("tnum");
        scrubHud.setVisibility(View.GONE);
        chartCard.addView(scrubHud, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 4));

        List<KavenAbResults.VersionStat> chartSeries = new ArrayList<>();
        for (KavenAbResults.VersionStat vs : qr.versions) {
            if (focusedVersion == 0 || focusedVersion == vs.version) {
                chartSeries.add(vs);
            }
        }
        if (chartSeries.isEmpty()) {
            chartSeries.addAll(qr.versions);
        }
        OverTimeChartView chart = new OverTimeChartView(ctx, chartSeries, subColor, textColor, scrubHud);
        animatableViews.add(chart);
        chartCard.addView(chart, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 190));
        bodyContainer.addView(chartCard, cardLayoutParams());

        // 6. By country card (with flags + colored leader pills)
        LinearLayout countryCard = createCard(ctx);
        countryCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsByCountry)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 8));
        buildSegmentTable(ctx, countryCard, qr.countries, qr.versionCount == 3, true, textColor, subColor);
        bodyContainer.addView(countryCard, cardLayoutParams());

        // 7. By language card
        LinearLayout langCard = createCard(ctx);
        langCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsByLanguage)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 8));
        buildSegmentTable(ctx, langCard, qr.languages, qr.versionCount == 3, false, textColor, subColor);
        bodyContainer.addView(langCard, cardLayoutParams());
    }

    private LinearLayout buildCreativeFaceOffRow(Context ctx, KavenAbResults.QuestionReport qr, char winnerChar, int textColor, int subColor) {
        LinearLayout row = new LinearLayout(ctx);
        row.setOrientation(LinearLayout.HORIZONTAL);
        final int count = qr.versions.size();
        for (int k = 0; k < count; k++) {
            int idx = LocaleController.isRTL ? (count - 1 - k) : k;
            KavenAbResults.VersionStat vs = qr.versions.get(idx);
            boolean isWinner = winnerChar != 0 && vs.version == winnerChar;
            View tile = buildCreativeTile(ctx, vs, isWinner, textColor, subColor);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f);
            if (k > 0) {
                lp.leftMargin = dp(8);
            }
            row.addView(tile, lp);
        }
        return row;
    }

    private View buildCreativeTile(Context ctx, KavenAbResults.VersionStat vs, boolean isWinner, int textColor, int subColor) {
        int vColor = versionColor(vs.version);
        LinearLayout card = new LinearLayout(ctx);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(6), dp(6), dp(6), dp(8));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor((subColor & 0x00FFFFFF) | 0x12000000);
        bg.setCornerRadius(dp(12));
        if (isWinner) {
            bg.setStroke(dp(2), vColor);
        }
        card.setBackground(bg);

        FrameLayout thumbWrap = new FrameLayout(ctx);
        thumbWrap.setClipToOutline(true);
        thumbWrap.setOutlineProvider(new ViewOutlineProvider() {
            @Override
            public void getOutline(View view, android.graphics.Outline outline) {
                outline.setRoundRect(0, 0, view.getWidth(), view.getHeight(), dp(9));
            }
        });
        thumbWrap.setBackgroundColor(Theme.isCurrentThemeDark() ? 0xFF222E3A : 0xFFE5EAF0);

        BackupImageView img = new BackupImageView(ctx);
        img.setRoundRadius(dp(9));
        bindVersionMediaThumb(img, vs.sourceMessage);
        thumbWrap.addView(img, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.MATCH_PARENT));

        // Subtle dark gradient scrim at top for legible badges
        View topScrim = new View(ctx);
        GradientDrawable scrimBg = new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, new int[]{0x77000000, 0x00000000});
        topScrim.setBackground(scrimBg);
        thumbWrap.addView(topScrim, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, 42, Gravity.TOP));

        // Version pill badge (A / B / N)
        TextView vPill = new TextView(ctx);
        vPill.setText(String.valueOf(vs.version));
        vPill.setTextColor(0xFFFFFFFF);
        vPill.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 11);
        vPill.setTypeface(AndroidUtilities.bold());
        vPill.setGravity(Gravity.CENTER);
        vPill.setPadding(dp(7), dp(2), dp(7), dp(2));
        vPill.setBackground(Theme.createRoundRectDrawable(dp(7), vColor));
        thumbWrap.addView(vPill, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
            (LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT) | Gravity.TOP, 6, 6, 6, 0));

        if (isWinner) {
            TextView winTag = new TextView(ctx);
            winTag.setText(LocaleController.getString(R.string.KavenPollResultsWinnerTag));
            winTag.setTextColor(0xFFFFFFFF);
            winTag.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 10.5f);
            winTag.setTypeface(AndroidUtilities.bold());
            winTag.setPadding(dp(6), dp(2), dp(6), dp(2));
            winTag.setBackground(Theme.createRoundRectDrawable(dp(7), 0xDD1E8E3E));
            thumbWrap.addView(winTag, LayoutHelper.createFrame(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT,
                (LocaleController.isRTL ? Gravity.LEFT : Gravity.RIGHT) | Gravity.TOP, 6, 6, 6, 0));
        }

        card.addView(thumbWrap, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 108, 0, 0, 0, 7));

        double primaryPct = vs.answers.isEmpty() ? 0.0 : vs.answers.get(0).sharePct;
        String primaryName = vs.answers.isEmpty() ? "" : vs.answers.get(0).text;
        TextView pctTv = makeLabel(ctx, String.format(Locale.US, "%.1f%%", primaryPct), 17, isWinner ? vColor : textColor, true);
        pctTv.setFontFeatureSettings("tnum");
        pctTv.setGravity(Gravity.CENTER_HORIZONTAL);
        card.addView(pctTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        TextView subTv = makeLabel(ctx, primaryName + " · " + KavenAbResults.formatInt(vs.totalVotes), 11, subColor, false);
        subTv.setFontFeatureSettings("tnum");
        subTv.setSingleLine(true);
        subTv.setEllipsize(TextUtils.TruncateAt.END);
        subTv.setGravity(Gravity.CENTER_HORIZONTAL);
        card.addView(subTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 1, 0, 0));
        return card;
    }

    private void bindVersionMediaThumb(BackupImageView img, TLRPC.Message msg) {
        if (msg == null || !(msg.media instanceof TLRPC.TL_messageMediaPoll)) {
            return;
        }
        TLRPC.MessageMedia attached = ((TLRPC.TL_messageMediaPoll) msg.media).attached_media;
        MessageObject parentObj = new MessageObject(currentAccount, msg, false, false);
        if (attached instanceof TLRPC.TL_messageMediaPhoto && attached.photo != null) {
            TLRPC.PhotoSize size = FileLoader.getClosestPhotoSizeWithSize(attached.photo.sizes, 320);
            if (size != null) {
                img.setImage(ImageLocation.getForPhoto(size, attached.photo), "240_240", (Drawable) null, parentObj);
            }
        } else if (attached instanceof TLRPC.TL_messageMediaDocument && attached.document != null) {
            TLRPC.PhotoSize thumb = FileLoader.getClosestPhotoSizeWithSize(attached.document.thumbs, 320);
            if (thumb != null) {
                img.setImage(ImageLocation.getForDocument(thumb, attached.document), "240_240", (Drawable) null, parentObj);
            }
        }
    }

    private LinearLayout makeVersionQuoteCard(Context ctx, char version, String text, boolean isWinner, int textColor, int subColor) {
        int vColor = versionColor(version);
        LinearLayout row = new LinearLayout(ctx);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(10), dp(9), dp(10), dp(9));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor((vColor & 0x00FFFFFF) | (isWinner ? 0x1A000000 : 0x0E000000));
        bg.setCornerRadius(dp(10));
        if (isWinner) {
            bg.setStroke(dp(1.5f), (vColor & 0x00FFFFFF) | 0x88000000);
        }
        row.setBackground(bg);

        TextView tag = new TextView(ctx);
        tag.setText(String.valueOf(version));
        tag.setTextColor(0xFFFFFFFF);
        tag.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 12);
        tag.setTypeface(AndroidUtilities.bold());
        tag.setGravity(Gravity.CENTER);
        tag.setBackground(Theme.createRoundRectDrawable(dp(7), vColor));

        TextView tv = makeLabel(ctx, text, 14, textColor, true);

        if (LocaleController.isRTL) {
            row.addView(tv, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            row.addView(tag, LayoutHelper.createLinear(24, 24, 10, 0, 0, 0));
        } else {
            row.addView(tag, LayoutHelper.createLinear(24, 24, 0, 0, 10, 0));
            row.addView(tv, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
        }
        return row;
    }

    private LinearLayout buildKpiStrip(Context ctx, KavenAbResults.QuestionReport qr, int textColor, int subColor) {
        LinearLayout strip = new LinearLayout(ctx);
        strip.setOrientation(LinearLayout.HORIZONTAL);

        int totalAll = Math.max(1, qr.totalVotesAllVersions());
        String splitText;
        if (qr.versions.size() >= 3) {
            int pA = (int) Math.round(100.0 * qr.versions.get(0).totalVotes / totalAll);
            int pB = (int) Math.round(100.0 * qr.versions.get(1).totalVotes / totalAll);
            int pN = Math.max(0, 100 - pA - pB);
            splitText = pA + "/" + pB + "/" + pN + "%";
        } else {
            int pA = (int) Math.round(100.0 * qr.versions.get(0).totalVotes / totalAll);
            splitText = pA + "/" + (100 - pA) + "%";
        }

        String thirdTitle;
        String thirdValue;
        int thirdAccent;
        if (qr.testType == KavenAbResults.TEST_PICTURE || qr.testType == KavenAbResults.TEST_VIDEO) {
            int seenSum = 0;
            for (KavenAbResults.VersionStat vs : qr.versions) {
                seenSum += vs.seenCount;
            }
            double pct = 100.0 * seenSum / totalAll;
            thirdTitle = LocaleController.getString(qr.testType == KavenAbResults.TEST_PICTURE
                ? R.string.KavenPollResultsRevealedShort : R.string.KavenPollResultsWatchedShort);
            thirdValue = String.format(Locale.US, "%.1f%%", pct);
            thirdAccent = COLOR_B;
        } else {
            double halfWidth = Math.abs(qr.primaryGap.highPts - qr.primaryGap.lowPts) / 2.0;
            thirdTitle = LocaleController.getString(R.string.KavenPollResultsMarginShort);
            thirdValue = String.format(Locale.US, "±%.1f", halfWidth);
            thirdAccent = COLOR_A;
        }

        View tile1 = makeCompactKpiTile(ctx, LocaleController.getString(R.string.KavenPollResultsTotalVotes),
            KavenAbResults.formatInt(totalAll), textColor, subColor, false);
        View tile2 = makeCompactKpiTile(ctx, LocaleController.getString(R.string.KavenPollResultsSplitLabel),
            splitText, textColor, subColor, true);
        View tile3 = makeCompactKpiTile(ctx, thirdTitle, thirdValue, thirdAccent, subColor, false);

        View[] ordered = LocaleController.isRTL ? new View[]{tile3, tile2, tile1} : new View[]{tile1, tile2, tile3};
        for (int i = 0; i < ordered.length; i++) {
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f);
            if (i > 0) lp.leftMargin = dp(8);
            strip.addView(ordered[i], lp);
        }
        return strip;
    }

    private View makeCompactKpiTile(Context ctx, String label, String value, int valueColor, int subColor, boolean showHealthyDot) {
        LinearLayout tile = new LinearLayout(ctx);
        tile.setOrientation(LinearLayout.VERTICAL);
        tile.setPadding(dp(12), dp(11), dp(12), dp(11));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(getThemedColor(Theme.key_windowBackgroundWhite));
        bg.setCornerRadius(dp(14));
        tile.setBackground(bg);

        LinearLayout hdr = new LinearLayout(ctx);
        hdr.setOrientation(LinearLayout.HORIZONTAL);
        hdr.setGravity((LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT) | Gravity.CENTER_VERTICAL);
        TextView lblTv = makeLabel(ctx, label, 11.5f, subColor, false);
        lblTv.setSingleLine(true);
        lblTv.setEllipsize(TextUtils.TruncateAt.END);
        if (showHealthyDot) {
            View dot = new View(ctx);
            GradientDrawable d = new GradientDrawable();
            d.setShape(GradientDrawable.OVAL);
            d.setColor(COLOR_B);
            dot.setBackground(d);
            if (LocaleController.isRTL) {
                hdr.addView(lblTv);
                hdr.addView(dot, LayoutHelper.createLinear(6, 6, 5, 0, 0, 0));
            } else {
                hdr.addView(dot, LayoutHelper.createLinear(6, 6, 0, 0, 5, 0));
                hdr.addView(lblTv);
            }
        } else {
            hdr.addView(lblTv);
        }
        tile.addView(hdr, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

        TextView valTv = makeLabel(ctx, value, 17, valueColor, true);
        valTv.setFontFeatureSettings("tnum");
        valTv.setSingleLine(true);
        tile.addView(valTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 3, 0, 0));
        return tile;
    }

    private void buildVersionTab(Context ctx, KavenAbResults.QuestionReport qr, KavenAbResults.VersionStat vs) {
        int textColor = getThemedColor(Theme.key_windowBackgroundWhiteBlackText);
        int subColor = getThemedColor(Theme.key_windowBackgroundWhiteGrayText);
        int vColor = versionColor(vs.version);

        // 1. Version summary card
        LinearLayout headerCard = createCard(ctx);
        TextView badge = makeLabel(ctx, versionDisplayName(vs.version), 12.5f, vColor, true);
        headerCard.addView(badge, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 4));

        TextView qTv = makeLabel(ctx, vs.question, 16, textColor, true);
        headerCard.addView(qTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12));

        if ((qr.testType == KavenAbResults.TEST_PICTURE || qr.testType == KavenAbResults.TEST_VIDEO) && vs.sourceMessage != null) {
            FrameLayout thumbFrame = new FrameLayout(ctx);
            thumbFrame.setClipToOutline(true);
            thumbFrame.setOutlineProvider(new ViewOutlineProvider() {
                @Override
                public void getOutline(View view, android.graphics.Outline outline) {
                    outline.setRoundRect(0, 0, view.getWidth(), view.getHeight(), dp(12));
                }
            });
            BackupImageView img = new BackupImageView(ctx);
            img.setRoundRadius(dp(12));
            bindVersionMediaThumb(img, vs.sourceMessage);
            thumbFrame.addView(img, LayoutHelper.createFrame(LayoutHelper.MATCH_PARENT, LayoutHelper.MATCH_PARENT));
            headerCard.addView(thumbFrame, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 148, 0, 0, 0, 12));
        }

        LinearLayout kpiRow = new LinearLayout(ctx);
        kpiRow.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout firstTile = makeKpiBox(ctx, LocaleController.getString(R.string.KavenPollResultsTotalVotes),
            KavenAbResults.formatInt(vs.totalVotes), null, textColor, subColor);

        String secondTitle;
        String secondVal;
        String secondSub;
        if (qr.testType == KavenAbResults.TEST_PICTURE) {
            secondTitle = LocaleController.getString(R.string.KavenPollResultsRevealedBeforeVote);
            secondVal = KavenAbResults.formatInt(vs.seenCount);
            secondSub = KavenAbResults.formatPct(vs.seenPct);
        } else if (qr.testType == KavenAbResults.TEST_VIDEO) {
            secondTitle = LocaleController.getString(R.string.KavenPollResultsWatchedBeforeVote);
            secondVal = KavenAbResults.formatInt(vs.seenCount);
            secondSub = KavenAbResults.formatPct(vs.seenPct);
        } else {
            int totalAll = Math.max(1, qr.totalVotesAllVersions());
            secondTitle = LocaleController.getString(R.string.KavenPollResultsShareOfTotal);
            secondVal = KavenAbResults.formatPct(100.0 * vs.totalVotes / totalAll);
            secondSub = null;
        }
        LinearLayout secondTile = makeKpiBox(ctx, secondTitle, secondVal, secondSub, textColor, subColor);
        if (LocaleController.isRTL) {
            kpiRow.addView(secondTile, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            kpiRow.addView(new View(ctx), LayoutHelper.createLinear(10, 1));
            kpiRow.addView(firstTile, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
        } else {
            kpiRow.addView(firstTile, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            kpiRow.addView(new View(ctx), LayoutHelper.createLinear(10, 1));
            kpiRow.addView(secondTile, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
        }
        headerCard.addView(kpiRow, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        bodyContainer.addView(headerCard, cardLayoutParams());

        // 2. Answers detail card
        LinearLayout ansCard = createCard(ctx);
        ansCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsAnswersSingle)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 10));

        for (int i = 0; i < vs.answers.size(); i++) {
            KavenAbResults.AnswerStat as = vs.answers.get(i);
            LinearLayout row = new LinearLayout(ctx);
            row.setOrientation(LinearLayout.VERTICAL);

            LinearLayout top = new LinearLayout(ctx);
            top.setOrientation(LinearLayout.HORIZONTAL);
            top.setGravity(Gravity.CENTER_VERTICAL);
            TextView name = makeLabel(ctx, as.text, 14.5f, textColor, true);
            TextView pct = makeLabel(ctx, KavenAbResults.formatPct(as.sharePct), 14.5f, vColor, true);
            pct.setFontFeatureSettings("tnum");
            if (LocaleController.isRTL) {
                top.addView(pct, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 0, 0, 8, 0));
                top.addView(name, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            } else {
                top.addView(name, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
                top.addView(pct, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 8, 0, 0, 0));
            }
            row.addView(top, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));

            ProgressBarView bar = new ProgressBarView(ctx, (float) (as.sharePct / 100.0), (float) (as.lowPct / 100.0), (float) (as.highPct / 100.0), vColor, subColor);
            animatableViews.add(bar);
            row.addView(bar, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 10, 0, 0, 0, 5));

            String meta = LocaleController.formatString(R.string.KavenPollResultsVotesCount, KavenAbResults.formatInt(as.votes))
                + "  ·  "
                + LocaleController.formatString(R.string.KavenPollResultsRange, KavenAbResults.formatPct(as.lowPct), KavenAbResults.formatPct(as.highPct));
            TextView sub = makeLabel(ctx, meta, 12, subColor, false);
            sub.setFontFeatureSettings("tnum");
            row.addView(sub, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

            ansCard.addView(row, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, i == 0 ? 0 : 14, 0, 0));
        }
        bodyContainer.addView(ansCard, cardLayoutParams());

        // 3. Single-version curve card
        LinearLayout chartCard = createCard(ctx);
        chartCard.addView(makeSectionTitle(ctx, LocaleController.getString(R.string.KavenPollResultsOverTime)),
            LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 6));
        TextView scrubHud = makeLabel(ctx, "", 12, textColor, true);
        scrubHud.setFontFeatureSettings("tnum");
        scrubHud.setVisibility(View.GONE);
        chartCard.addView(scrubHud, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 4));
        OverTimeChartView chart = new OverTimeChartView(ctx, Collections.singletonList(vs), subColor, textColor, scrubHud);
        animatableViews.add(chart);
        chartCard.addView(chart, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 175));
        bodyContainer.addView(chartCard, cardLayoutParams());
    }

    private void buildBottomExportButton(Context ctx) {
        TextView btn = new TextView(ctx);
        btn.setText(LocaleController.getString(R.string.KavenPollResultsExport));
        btn.setTextColor(0xFFFFFFFF);
        btn.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 15);
        btn.setTypeface(AndroidUtilities.bold());
        btn.setGravity(Gravity.CENTER);
        btn.setPadding(dp(16), dp(14), dp(16), dp(14));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(getThemedColor(Theme.key_featuredStickers_addButton));
        bg.setCornerRadius(dp(14));
        btn.setBackground(bg);
        btn.setOnClickListener(v -> {
            v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
            showExportSheet();
        });
        bodyContainer.addView(btn, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 4, 0, 8));
    }

    private void showExportSheet() {
        Context ctx = getParentActivity();
        if (ctx == null || report == null) {
            return;
        }
        BottomSheet.Builder builder = new BottomSheet.Builder(ctx, false, getResourceProvider());
        builder.setTitle(LocaleController.getString(R.string.KavenPollResultsExportTitle), true);
        CharSequence[] items = new CharSequence[]{
            LocaleController.getString(R.string.KavenPollResultsExportCsv),
            LocaleController.getString(R.string.KavenPollResultsExportExcel),
            LocaleController.getString(R.string.KavenPollResultsExportImage)
        };
        int[] icons = new int[]{
            R.drawable.msg_download,
            R.drawable.msg_stats,
            R.drawable.msg_gallery
        };
        builder.setItems(items, icons, (dialog, which) -> runExport(which));
        showDialog(builder.create());
    }

    private void runExport(int format) {
        if (report == null) {
            return;
        }
        final KavenAbResults.Report currentReport = report;
        final int qIdx = selectedQuestionIndex;
        Utilities.globalQueue.postRunnable(() -> {
            try {
                final File out;
                final String mime;
                if (format == 0) {
                    out = KavenAbResults.exportCsv(currentReport);
                    mime = "text/csv";
                } else if (format == 1) {
                    out = KavenAbResults.exportXlsx(currentReport);
                    mime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
                } else {
                    out = KavenAbResults.exportImage(currentReport, qIdx);
                    mime = "image/png";
                }
                AndroidUtilities.runOnUIThread(() -> shareFile(out, mime));
            } catch (Exception e) {
                FileLog.e(e);
                AndroidUtilities.runOnUIThread(() -> {
                    Context ctx = getParentActivity();
                    if (ctx != null) {
                        Toast.makeText(ctx, LocaleController.getString(R.string.KavenPollResultsExportFailed), Toast.LENGTH_SHORT).show();
                    }
                });
            }
        });
    }

    private void shareFile(File file, String mime) {
        Context ctx = getParentActivity();
        if (ctx == null || file == null || !file.exists()) {
            return;
        }
        try {
            Uri uri = FileProvider.getUriForFile(ctx, ApplicationLoader.getApplicationId() + ".provider", file);
            Intent intent = new Intent(Intent.ACTION_SEND);
            intent.setType(mime);
            intent.putExtra(Intent.EXTRA_STREAM, uri);
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            ctx.startActivity(Intent.createChooser(intent, LocaleController.getString(R.string.KavenPollResultsExportTitle)));
        } catch (Exception e) {
            FileLog.e(e);
            Toast.makeText(ctx, LocaleController.getString(R.string.KavenPollResultsExportFailed), Toast.LENGTH_SHORT).show();
        }
    }

    // --- UI helpers ---

    private LinearLayout createCard(Context ctx) {
        LinearLayout card = new LinearLayout(ctx);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(16), dp(14), dp(16), dp(14));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(getThemedColor(Theme.key_windowBackgroundWhite));
        bg.setCornerRadius(dp(16));
        card.setBackground(bg);
        return card;
    }

    private LinearLayout.LayoutParams cardLayoutParams() {
        return LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 12);
    }

    private TextView makeSectionTitle(Context ctx, String text) {
        return makeLabel(ctx, text, 14.5f, getThemedColor(Theme.key_windowBackgroundWhiteBlueHeader), true);
    }

    private TextView makeLabel(Context ctx, String text, float sp, int color, boolean bold) {
        TextView tv = new TextView(ctx);
        tv.setText(text);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_DIP, sp);
        tv.setTextColor(color);
        if (bold) {
            tv.setTypeface(AndroidUtilities.bold());
        }
        tv.setGravity(LocaleController.isRTL ? Gravity.RIGHT : Gravity.LEFT);
        return tv;
    }

    private LinearLayout makeInteractiveLegendChip(Context ctx, char version, int color, int textColor, int subColor) {
        boolean active = focusedVersion == 0 || focusedVersion == version;
        boolean isolated = focusedVersion == version;
        LinearLayout chip = new LinearLayout(ctx);
        chip.setOrientation(LinearLayout.HORIZONTAL);
        chip.setGravity(Gravity.CENTER_VERTICAL);
        chip.setPadding(dp(9), dp(5), dp(10), dp(5));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(isolated ? ((color & 0x00FFFFFF) | 0x26000000) : ((subColor & 0x00FFFFFF) | 0x16000000));
        bg.setCornerRadius(dp(14));
        if (isolated) {
            bg.setStroke(dp(1), color);
        }
        chip.setBackground(bg);
        chip.setAlpha(active ? 1f : 0.42f);

        View dot = new View(ctx);
        GradientDrawable d = new GradientDrawable();
        d.setShape(GradientDrawable.OVAL);
        d.setColor(color);
        dot.setBackground(d);
        TextView lbl = makeLabel(ctx, versionDisplayName(version), 12, isolated ? color : textColor, true);
        if (LocaleController.isRTL) {
            chip.addView(lbl);
            chip.addView(dot, LayoutHelper.createLinear(8, 8, 6, 0, 0, 0));
        } else {
            chip.addView(dot, LayoutHelper.createLinear(8, 8, 0, 0, 6, 0));
            chip.addView(lbl);
        }
        chip.setOnClickListener(v -> {
            v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
            focusedVersion = (focusedVersion == version) ? 0 : version;
            rebuildBody(false);
        });
        return chip;
    }

    private LinearLayout buildAnswerBarRow(Context ctx, char version, int barColor, KavenAbResults.AnswerStat as,
                                           boolean isLeader, int textColor, int subColor) {
        LinearLayout row = new LinearLayout(ctx);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);

        TextView badge = new TextView(ctx);
        badge.setText(String.valueOf(version));
        badge.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 11);
        badge.setTypeface(AndroidUtilities.bold());
        badge.setTextColor(0xFFFFFFFF);
        badge.setGravity(Gravity.CENTER);
        badge.setBackground(Theme.createRoundRectDrawable(dp(6), barColor));

        ProgressBarView bar = new ProgressBarView(ctx, (float) (as.sharePct / 100.0), (float) (as.lowPct / 100.0), (float) (as.highPct / 100.0), barColor, subColor);
        animatableViews.add(bar);

        String stat = String.format(Locale.US, "%.1f%%", as.sharePct);
        TextView pctTv = makeLabel(ctx, stat, 12.5f, isLeader ? barColor : textColor, true);
        pctTv.setFontFeatureSettings("tnum");

        String range = String.format(Locale.US, "(%.1f–%.1f)", as.lowPct, as.highPct);
        TextView rangeTv = makeLabel(ctx, range, 11, subColor, false);
        rangeTv.setFontFeatureSettings("tnum");

        if (LocaleController.isRTL) {
            rangeTv.setPadding(0, 0, dp(4), 0);
            pctTv.setPadding(0, 0, dp(8), 0);
            row.addView(rangeTv, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
            row.addView(pctTv, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
            row.addView(bar, new LinearLayout.LayoutParams(0, dp(10), 1f));
            row.addView(badge, LayoutHelper.createLinear(20, 20, 7, 0, 0, 0));
        } else {
            pctTv.setPadding(dp(8), 0, dp(4), 0);
            row.addView(badge, LayoutHelper.createLinear(20, 20, 0, 0, 7, 0));
            row.addView(bar, new LinearLayout.LayoutParams(0, dp(10), 1f));
            row.addView(pctTv, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
            row.addView(rangeTv, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT));
        }
        return row;
    }

    private LinearLayout buildVsNeutralBlock(Context ctx, char version, KavenAbResults.GapStat gap, int textColor, int subColor) {
        LinearLayout block = new LinearLayout(ctx);
        block.setOrientation(LinearLayout.VERTICAL);

        LinearLayout row = new LinearLayout(ctx);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);

        TextView left = makeLabel(ctx, LocaleController.formatString(R.string.KavenPollResultsVsNeutralRow, String.valueOf(version)),
            14, textColor, true);

        String valueText;
        int valColor;
        if (gap.significant) {
            valueText = LocaleController.formatString(
                R.string.KavenPollResultsPointsRange,
                KavenAbResults.formatSignedPts(gap.diffPts),
                KavenAbResults.formatSignedPts(gap.lowPts),
                KavenAbResults.formatSignedPts(gap.highPts)
            );
            valColor = versionColor(version);
        } else {
            valueText = LocaleController.formatString(
                R.string.KavenPollResultsNoDelta,
                KavenAbResults.formatSignedPts(gap.lowPts),
                KavenAbResults.formatSignedPts(gap.highPts)
            );
            valColor = subColor;
        }
        TextView right = makeLabel(ctx, valueText, 12.5f, valColor, gap.significant);
        right.setFontFeatureSettings("tnum");
        if (LocaleController.isRTL) {
            right.setGravity(Gravity.LEFT);
            row.addView(right, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 0, 0, 10, 0));
            row.addView(left, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
        } else {
            right.setGravity(Gravity.RIGHT);
            row.addView(left, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            row.addView(right, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 10, 0, 0, 0));
        }
        block.addView(row, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 0, 0, 5));

        MiniLiftBarView miniBar = new MiniLiftBarView(ctx, gap, versionColor(version), subColor);
        animatableViews.add(miniBar);
        block.addView(miniBar, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 22));
        return block;
    }

    private void buildSegmentTable(Context ctx, LinearLayout container, List<KavenAbResults.SegmentRow> rows,
                                   boolean hasNeutral, boolean withFlags, int textColor, int subColor) {
        int dividerColor = (subColor & 0x00FFFFFF) | 0x22000000;
        for (int i = 0; i < rows.size(); i++) {
            if (i > 0) {
                View div = new View(ctx);
                div.setBackgroundColor(dividerColor);
                container.addView(div, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, 1, 0, 2, 0, 2));
            }
            KavenAbResults.SegmentRow r = rows.get(i);
            LinearLayout row = new LinearLayout(ctx);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(0, dp(6), 0, dp(6));

            String label = localizedSegmentName(r.name);
            if (withFlags) {
                String flag = countryFlag(r.name);
                if (!flag.isEmpty()) {
                    label = flag + "  " + label;
                }
            }
            LinearLayout leftCol = new LinearLayout(ctx);
            leftCol.setOrientation(LinearLayout.VERTICAL);
            leftCol.addView(makeLabel(ctx, label, 14, textColor, true),
                LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
            TextView votesTv = makeLabel(ctx, LocaleController.formatString(R.string.KavenPollResultsVotesCount, KavenAbResults.formatInt(r.totalVotes)), 11.5f, subColor, false);
            votesTv.setFontFeatureSettings("tnum");
            leftCol.addView(votesTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));

            LinearLayout pillsRow = new LinearLayout(ctx);
            pillsRow.setOrientation(LinearLayout.HORIZONTAL);
            pillsRow.setGravity(Gravity.CENTER_VERTICAL);
            boolean bWins = r.shareBPct > r.shareAPct + 0.5;
            boolean aWins = r.shareAPct > r.shareBPct + 0.5;
            pillsRow.addView(makeSegmentPill(ctx, String.format(Locale.US, "A %.0f%%", r.shareAPct), COLOR_A, aWins, textColor));
            pillsRow.addView(makeSegmentPill(ctx, String.format(Locale.US, "B %.0f%%", r.shareBPct), COLOR_B, bWins, textColor),
                LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 5, 0, 0, 0));
            if (hasNeutral && r.shareNPct >= 0) {
                pillsRow.addView(makeSegmentPill(ctx, String.format(Locale.US, "N %.0f%%", r.shareNPct), COLOR_N, false, textColor),
                    LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 5, 0, 0, 0));
            }

            if (LocaleController.isRTL) {
                row.addView(pillsRow, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 0, 0, 10, 0));
                row.addView(leftCol, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
            } else {
                row.addView(leftCol, new LinearLayout.LayoutParams(0, LayoutHelper.WRAP_CONTENT, 1f));
                row.addView(pillsRow, LayoutHelper.createLinear(LayoutHelper.WRAP_CONTENT, LayoutHelper.WRAP_CONTENT, 10, 0, 0, 0));
            }
            container.addView(row, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        }
    }

    private TextView makeSegmentPill(Context ctx, String text, int color, boolean highlight, int fallbackText) {
        TextView tv = new TextView(ctx);
        tv.setText(text);
        tv.setFontFeatureSettings("tnum");
        tv.setTextSize(TypedValue.COMPLEX_UNIT_DIP, 11.5f);
        tv.setTypeface(AndroidUtilities.bold());
        tv.setTextColor(highlight ? color : fallbackText);
        tv.setPadding(dp(7), dp(4), dp(7), dp(4));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor((color & 0x00FFFFFF) | (highlight ? 0x26000000 : 0x12000000));
        bg.setCornerRadius(dp(8));
        tv.setBackground(bg);
        return tv;
    }

    private LinearLayout makeKpiBox(Context ctx, String label, String value, String sub, int textColor, int subColor) {
        LinearLayout box = new LinearLayout(ctx);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(12), dp(10), dp(12), dp(10));
        GradientDrawable bg = new GradientDrawable();
        bg.setColor((subColor & 0x00FFFFFF) | 0x16000000);
        bg.setCornerRadius(dp(12));
        box.setBackground(bg);

        box.addView(makeLabel(ctx, label, 11.5f, subColor, false), LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT));
        TextView valTv = makeLabel(ctx, value, 20, textColor, true);
        valTv.setFontFeatureSettings("tnum");
        box.addView(valTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 3, 0, 0));
        if (!TextUtils.isEmpty(sub)) {
            TextView subTv = makeLabel(ctx, sub, 12, COLOR_B, true);
            subTv.setFontFeatureSettings("tnum");
            box.addView(subTv, LayoutHelper.createLinear(LayoutHelper.MATCH_PARENT, LayoutHelper.WRAP_CONTENT, 0, 1, 0, 0));
        }
        return box;
    }

    private static String countryFlag(String name) {
        switch (name) {
            case "United States": return "🇺🇸";
            case "Germany": return "🇩🇪";
            case "Israel": return "🇮🇱";
            case "United Kingdom": return "🇬🇧";
            case "Brazil": return "🇧🇷";
            default: return "";
        }
    }

    private static String localizedSegmentName(String name) {
        if (!LocaleController.isRTL) {
            return name;
        }
        switch (name) {
            case "United States": return "ארצות הברית";
            case "Germany": return "גרמניה";
            case "Israel": return "ישראל";
            case "United Kingdom": return "בריטניה";
            case "Brazil": return "ברזיל";
            case "English": return "אנגלית";
            case "Hebrew": return "עברית";
            case "Russian": return "רוסית";
            case "Spanish": return "ספרדית";
            default: return name;
        }
    }

    private String versionDisplayName(char version) {
        if (version == KavenAbTag.VERSION_A) {
            return LocaleController.getString(R.string.KavenPollPreviewVersionA);
        } else if (version == KavenAbTag.VERSION_B) {
            return LocaleController.getString(R.string.KavenPollPreviewVersionB);
        }
        return LocaleController.getString(R.string.KavenPollPreviewNeutral);
    }

    private static int versionColor(char version) {
        if (version == KavenAbTag.VERSION_A) return COLOR_A;
        if (version == KavenAbTag.VERSION_B) return COLOR_B;
        return COLOR_N;
    }

    private interface AnimatableStatView {
        void setAnimProgress(float progress);
    }

    /** Animated horizontal progress bar with 95% CI error-bar whisker overlay. */
    private static final class ProgressBarView extends View implements AnimatableStatView {
        private final float fraction;
        private final float lowFraction;
        private final float highFraction;
        private final Paint trackPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint whiskerPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF rect = new RectF();
        private float progress = 1f;

        ProgressBarView(Context ctx, float fraction, float lowFrac, float highFrac, int color, int mutedColor) {
            super(ctx);
            this.fraction = Math.max(0f, Math.min(1f, fraction));
            this.lowFraction = Math.max(0f, Math.min(1f, lowFrac));
            this.highFraction = Math.max(0f, Math.min(1f, highFrac));
            trackPaint.setColor((mutedColor & 0x00FFFFFF) | 0x22000000);
            fillPaint.setColor(color);
            whiskerPaint.setColor(0xCCFFFFFF);
            whiskerPaint.setStrokeWidth(dp(1.4f));
            whiskerPaint.setStrokeCap(Paint.Cap.ROUND);
        }

        @Override
        public void setAnimProgress(float p) {
            progress = p;
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            float w = getWidth();
            float h = getHeight();
            float r = h / 2f;
            rect.set(0, 0, w, h);
            canvas.drawRoundRect(rect, r, r, trackPaint);

            float animatedFrac = fraction * progress;
            float fw = Math.max(h * 0.8f, w * animatedFrac);
            if (LocaleController.isRTL) {
                rect.set(w - fw, 0, w, h);
            } else {
                rect.set(0, 0, fw, h);
            }
            canvas.drawRoundRect(rect, r, r, fillPaint);

            // Subtle 95% CI whisker tick overlaid near the tip of the bar
            if (progress > 0.7f && highFraction > lowFraction) {
                int alpha = (int) (210 * Math.min(1f, (progress - 0.7f) / 0.3f));
                whiskerPaint.setAlpha(alpha);
                float cy = h / 2f;
                float x1 = LocaleController.isRTL ? w - w * highFraction : w * lowFraction;
                float x2 = LocaleController.isRTL ? w - w * lowFraction : w * highFraction;
                canvas.drawLine(x1, cy, x2, cy, whiskerPaint);
                canvas.drawLine(x1, cy - dp(2.5f), x1, cy + dp(2.5f), whiskerPaint);
                canvas.drawLine(x2, cy - dp(2.5f), x2, cy + dp(2.5f), whiskerPaint);
            }
        }
    }

    /** Statsig/Eppo-style Forest Plot for the 95% confidence interval relative to zero. */
    private static final class GapIntervalView extends View implements AnimatableStatView {
        private final KavenAbResults.GapStat gap;
        private final Paint trackPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint zeroPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint bandPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint haloPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint ciPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint textPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF bandRect = new RectF();
        private float progress = 1f;

        GapIntervalView(Context ctx, KavenAbResults.GapStat gap, int mutedColor) {
            super(ctx);
            this.gap = gap;
            trackPaint.setColor((mutedColor & 0x00FFFFFF) | 0x32000000);
            trackPaint.setStrokeWidth(dp(4));
            trackPaint.setStrokeCap(Paint.Cap.ROUND);

            zeroPaint.setColor((mutedColor & 0x00FFFFFF) | 0xB0000000);
            zeroPaint.setStrokeWidth(dp(1.5f));
            zeroPaint.setPathEffect(new DashPathEffect(new float[]{dp(3), dp(2.5f)}, 0));

            int col = gap.significant ? (gap.diffPts > 0 ? COLOR_B : COLOR_A) : COLOR_N;
            bandPaint.setColor((col & 0x00FFFFFF) | 0x38000000);
            haloPaint.setColor((col & 0x00FFFFFF) | 0x44000000);
            ciPaint.setColor(col);
            ciPaint.setStrokeWidth(dp(2.6f));
            ciPaint.setStrokeCap(Paint.Cap.ROUND);

            textPaint.setColor(mutedColor);
            textPaint.setTextSize(dp(10.5f));
            textPaint.setTypeface(AndroidUtilities.bold());
        }

        @Override
        public void setAnimProgress(float p) {
            progress = p;
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            float left = dp(10);
            float right = getWidth() - dp(10);
            if (right <= left) return;
            float y = dp(24);
            float mid = (left + right) / 2f;
            float half = (right - left) / 2f;
            double maxAbs = Math.max(15.0, Math.ceil(Math.max(Math.abs(gap.lowPts), Math.abs(gap.highPts)) / 5.0) * 5.0);

            canvas.drawLine(left, y, right, y, trackPaint);
            canvas.drawLine(mid, y - dp(12), mid, y + dp(12), zeroPaint);

            float loX = (float) (mid + (gap.lowPts * progress / maxAbs) * half);
            float hiX = (float) (mid + (gap.highPts * progress / maxAbs) * half);
            float ptX = (float) (mid + (gap.diffPts * progress / maxAbs) * half);

            bandRect.set(Math.min(loX, hiX), y - dp(6), Math.max(loX, hiX), y + dp(6));
            canvas.drawRoundRect(bandRect, dp(6), dp(6), bandPaint);
            canvas.drawLine(loX, y, hiX, y, ciPaint);
            canvas.drawLine(loX, y - dp(6.5f), loX, y + dp(6.5f), ciPaint);
            canvas.drawLine(hiX, y - dp(6.5f), hiX, y + dp(6.5f), ciPaint);

            canvas.drawCircle(ptX, y, dp(9.5f), haloPaint);
            canvas.drawCircle(ptX, y, dp(5.5f), ciPaint);

            float textY = dp(52);
            textPaint.setTextAlign(Paint.Align.LEFT);
            canvas.drawText(LocaleController.getString(R.string.KavenPollResultsALeads), left, textY, textPaint);
            textPaint.setTextAlign(Paint.Align.CENTER);
            canvas.drawText("0", mid, textY, textPaint);
            textPaint.setTextAlign(Paint.Align.RIGHT);
            canvas.drawText(LocaleController.getString(R.string.KavenPollResultsBLeads), right, textY, textPaint);
        }
    }

    /** Compact inline forest-plot lift bar for "Against Neutral" rows. */
    private static final class MiniLiftBarView extends View implements AnimatableStatView {
        private final KavenAbResults.GapStat gap;
        private final Paint trackPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint zeroPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint ciPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private float progress = 1f;

        MiniLiftBarView(Context ctx, KavenAbResults.GapStat gap, int color, int mutedColor) {
            super(ctx);
            this.gap = gap;
            trackPaint.setColor((mutedColor & 0x00FFFFFF) | 0x26000000);
            trackPaint.setStrokeWidth(dp(3));
            trackPaint.setStrokeCap(Paint.Cap.ROUND);
            zeroPaint.setColor((mutedColor & 0x00FFFFFF) | 0x88000000);
            zeroPaint.setStrokeWidth(dp(1.2f));
            ciPaint.setColor(gap.significant ? color : COLOR_N);
            ciPaint.setStrokeWidth(dp(4.5f));
            ciPaint.setStrokeCap(Paint.Cap.ROUND);
        }

        @Override
        public void setAnimProgress(float p) {
            progress = p;
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            float left = dp(6);
            float right = getWidth() - dp(6);
            if (right <= left) return;
            float y = getHeight() / 2f;
            float mid = (left + right) / 2f;
            float half = (right - left) / 2f;
            double maxAbs = Math.max(12.0, Math.ceil(Math.max(Math.abs(gap.lowPts), Math.abs(gap.highPts)) / 4.0) * 4.0);
            canvas.drawLine(left, y, right, y, trackPaint);
            canvas.drawLine(mid, y - dp(6), mid, y + dp(6), zeroPaint);
            float loX = (float) (mid + (gap.lowPts * progress / maxAbs) * half);
            float hiX = (float) (mid + (gap.highPts * progress / maxAbs) * half);
            float ptX = (float) (mid + (gap.diffPts * progress / maxAbs) * half);
            canvas.drawLine(loX, y, hiX, y, ciPaint);
            canvas.drawCircle(ptX, y, dp(4.5f), ciPaint);
        }
    }

    /** Subtle one-shot particle sparkle celebrating a statistically significant winner. */
    private static final class WinnerSparkleView extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final int accentColor;
        private float t = 1f;

        WinnerSparkleView(Context ctx, int accentColor) {
            super(ctx);
            this.accentColor = accentColor;
        }

        void play() {
            ValueAnimator a = ValueAnimator.ofFloat(0f, 1f);
            a.setDuration(820L);
            a.setInterpolator(new DecelerateInterpolator(1.8f));
            a.addUpdateListener(v -> {
                t = (float) v.getAnimatedValue();
                invalidate();
                if (t >= 0.99f) {
                    setVisibility(View.GONE);
                }
            });
            a.start();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            if (t >= 0.99f) return;
            float cx = LocaleController.isRTL ? getWidth() - dp(84) : dp(84);
            float cy = dp(28);
            int[] colors = {accentColor, COLOR_GOLD, COLOR_A, COLOR_B};
            float alpha = 1f - t;
            for (int i = 0; i < 12; i++) {
                double angle = (i * (Math.PI * 2.0 / 12.0)) - 0.3;
                float dist = dp(12) + dp(46) * t * (0.7f + (i % 3) * 0.22f);
                float x = cx + (float) (Math.cos(angle) * dist);
                float y = cy + (float) (Math.sin(angle) * dist * 0.55) + dp(10) * t * t;
                paint.setColor(colors[i % colors.length]);
                paint.setAlpha((int) (220 * alpha));
                canvas.drawCircle(x, y, dp(2.4f + (i % 2) * 0.9f) * (1f - 0.4f * t), paint);
            }
        }
    }

    /** Interactive Telegram-style 24h area-line chart with touch scrubbing and haptic ticks. */
    private static final class OverTimeChartView extends View implements AnimatableStatView {
        private final List<KavenAbResults.VersionStat> versions;
        private final TextView hudLabel;
        private final Paint gridPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint axisPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint linePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint dotPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint ringPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint scrubLinePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path path = new Path();
        private final Path areaPath = new Path();
        private final int defaultHudColor;
        private final int activeHudColor;
        private float progress = 1f;
        private int scrubIndex = -1;

        OverTimeChartView(Context ctx, List<KavenAbResults.VersionStat> versions, int mutedColor, int textColor, TextView hudLabel) {
            super(ctx);
            this.versions = versions;
            this.hudLabel = hudLabel;
            this.defaultHudColor = mutedColor;
            this.activeHudColor = textColor;

            gridPaint.setColor((mutedColor & 0x00FFFFFF) | 0x2A000000);
            gridPaint.setStrokeWidth(dp(1));
            gridPaint.setPathEffect(new DashPathEffect(new float[]{dp(3), dp(3)}, 0));

            axisPaint.setColor(mutedColor);
            axisPaint.setTextSize(dp(10.5f));

            linePaint.setStyle(Paint.Style.STROKE);
            linePaint.setStrokeWidth(dp(2.6f));
            linePaint.setStrokeCap(Paint.Cap.ROUND);
            linePaint.setStrokeJoin(Paint.Join.ROUND);

            ringPaint.setStyle(Paint.Style.STROKE);
            ringPaint.setStrokeWidth(dp(2));
            ringPaint.setColor(Color.WHITE);

            scrubLinePaint.setColor((mutedColor & 0x00FFFFFF) | 0x99000000);
            scrubLinePaint.setStrokeWidth(dp(1.2f));
        }

        @Override
        public void setAnimProgress(float p) {
            progress = p;
            invalidate();
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            int action = event.getActionMasked();
            if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_MOVE) {
                if (getParent() != null) {
                    getParent().requestDisallowInterceptTouchEvent(true);
                }
                float padLeft = dp(38);
                float padRight = dp(12);
                float chartW = Math.max(1f, getWidth() - padLeft - padRight);
                float frac = Math.max(0f, Math.min(1f, (event.getX() - padLeft) / chartW));
                int idx = Math.round(frac * 12f);
                if (idx != scrubIndex) {
                    scrubIndex = idx;
                    performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK);
                    updateHudText();
                    invalidate();
                }
                return true;
            } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
                if (getParent() != null) {
                    getParent().requestDisallowInterceptTouchEvent(false);
                }
                scrubIndex = -1;
                updateHudText();
                invalidate();
                return true;
            }
            return super.onTouchEvent(event);
        }

        private void updateHudText() {
            if (hudLabel == null) return;
            if (scrubIndex < 0) {
                hudLabel.setText("");
                hudLabel.setVisibility(View.GONE);
                return;
            }
            StringBuilder sb = new StringBuilder();
            sb.append(scrubIndex * 2).append("h");
            for (KavenAbResults.VersionStat vs : versions) {
                int val = vs.cumulative24h[Math.min(scrubIndex, vs.cumulative24h.length - 1)];
                sb.append("  ·  ").append(vs.version).append(" ").append(KavenAbResults.formatInt(val));
            }
            hudLabel.setVisibility(View.VISIBLE);
            hudLabel.setText(sb.toString());
            hudLabel.setTextColor(activeHudColor);
            hudLabel.setTypeface(AndroidUtilities.bold());
        }

        @Override
        protected void onDraw(Canvas canvas) {
            int w = getWidth();
            int h = getHeight();
            if (w <= 0 || h <= 0 || versions.isEmpty()) return;

            float padLeft = dp(38);
            float padRight = dp(12);
            float padTop = dp(12);
            float padBottom = dp(24);
            float chartW = w - padLeft - padRight;
            float chartH = h - padTop - padBottom;
            if (chartW <= 0 || chartH <= 0) return;

            int maxV = 1;
            KavenAbResults.VersionStat leadSeries = versions.get(0);
            for (KavenAbResults.VersionStat vs : versions) {
                if (vs.totalVotes > maxV) {
                    maxV = vs.totalVotes;
                    leadSeries = vs;
                }
            }

            // Dotted horizontal gridlines
            axisPaint.setTextAlign(Paint.Align.RIGHT);
            for (int g = 0; g <= 2; g++) {
                float gy = padTop + chartH * (1f - g / 2f);
                canvas.drawLine(padLeft, gy, w - padRight, gy, gridPaint);
                String lbl = g == 0 ? "0" : (g == 2
                    ? String.format(Locale.US, "%.1fK", maxV / 1000.0)
                    : String.format(Locale.US, "%.1fK", maxV / 2000.0));
                canvas.drawText(lbl, padLeft - dp(6), gy + dp(4), axisPaint);
            }

            // Clip horizontally during entrance reveal
            canvas.save();
            canvas.clipRect(0, 0, padLeft + chartW * progress + dp(10), h);

            // Soft gradient area fill under leading series
            int leadCol = versionColor(leadSeries.version);
            fillPaint.setShader(new LinearGradient(0, padTop, 0, padTop + chartH,
                (leadCol & 0x00FFFFFF) | 0x36000000, (leadCol & 0x00FFFFFF) | 0x00000000, Shader.TileMode.CLAMP));
            areaPath.reset();
            int lPts = leadSeries.cumulative24h.length;
            for (int i = 0; i < lPts; i++) {
                float px = padLeft + chartW * (i / (float) (lPts - 1));
                float py = padTop + chartH * (1f - (float) leadSeries.cumulative24h[i] / maxV);
                if (i == 0) areaPath.moveTo(px, py); else areaPath.lineTo(px, py);
            }
            areaPath.lineTo(padLeft + chartW, padTop + chartH);
            areaPath.lineTo(padLeft, padTop + chartH);
            areaPath.close();
            canvas.drawPath(areaPath, fillPaint);

            // Curves + 24h terminal dots
            for (KavenAbResults.VersionStat vs : versions) {
                int col = versionColor(vs.version);
                linePaint.setColor(col);
                linePaint.setPathEffect(vs.version == KavenAbTag.VERSION_NEUTRAL
                    ? new DashPathEffect(new float[]{dp(6), dp(4)}, 0) : null);
                path.reset();
                int pts = vs.cumulative24h.length;
                float lastX = padLeft, lastY = padTop + chartH;
                for (int i = 0; i < pts; i++) {
                    float px = padLeft + chartW * (i / (float) (pts - 1));
                    float py = padTop + chartH * (1f - (float) vs.cumulative24h[i] / maxV);
                    if (i == 0) path.moveTo(px, py); else path.lineTo(px, py);
                    lastX = px;
                    lastY = py;
                }
                canvas.drawPath(path, linePaint);
                dotPaint.setColor(col);
                canvas.drawCircle(lastX, lastY, dp(3.5f), dotPaint);
            }
            canvas.restore();

            // Active scrubbing crosshair + highlighted data dots
            if (scrubIndex >= 0 && scrubIndex <= 12) {
                float sx = padLeft + chartW * (scrubIndex / 12f);
                canvas.drawLine(sx, padTop, sx, padTop + chartH, scrubLinePaint);
                for (KavenAbResults.VersionStat vs : versions) {
                    int val = vs.cumulative24h[Math.min(scrubIndex, vs.cumulative24h.length - 1)];
                    float sy = padTop + chartH * (1f - (float) val / maxV);
                    dotPaint.setColor(versionColor(vs.version));
                    canvas.drawCircle(sx, sy, dp(5.5f), dotPaint);
                    canvas.drawCircle(sx, sy, dp(5.5f), ringPaint);
                }
            }

            // X labels
            String[] xLabels = {"0h", "6h", "12h", "18h", "24h"};
            for (int i = 0; i < xLabels.length; i++) {
                float lx = padLeft + chartW * (i / 4f);
                axisPaint.setTextAlign(i == 0 ? Paint.Align.LEFT : (i == 4 ? Paint.Align.RIGHT : Paint.Align.CENTER));
                canvas.drawText(xLabels[i], lx, h - dp(4), axisPaint);
            }
        }
    }
}
