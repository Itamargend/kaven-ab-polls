import Foundation
import UIKit
import Display
import AsyncDisplayKit
import SwiftSignalKit
import Postbox
import TelegramCore
import TelegramPresentationData
import AccountContext
import PhotoResources
import AppBundle
import KavenAbPolls

/// Owner-only A/B poll results screen with creative face-off thumbnails, Statsig/Eppo-style
/// Forest Plot 95% confidence interval, Absolute/Relative lift toggle, 3-tile KPI strip,
/// filterable answer bars with overlaid 95% CI whiskers, interactive scrubbable 24h area-line chart,
/// country/language breakdowns with flags & tinted pills, and CSV / Excel (.xlsx) / PNG exports.
final class KavenResultsController: ViewController {
    private let context: AccountContext
    private let anchorMessage: EngineMessage
    private let anchorPoll: TelegramMediaPoll
    private var presentationData: PresentationData
    private var presentationDataDisposable: Disposable?
    private var loadDisposable: Disposable?
    private let fetchDisposables = DisposableSet()

    private var report: KavenAbResults.Report?
    private var selectedQuestionIndex: Int = 0
    private var selectedTabIndex: Int = 0
    private var showRelativeLift: Bool = false
    private var isolatedVersion: Character? = nil

    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let questionScroll = UIScrollView()
    private let questionRow = UIStackView()
    private let tabsControl = UISegmentedControl()
    private let bodyStack = UIStackView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    // Entry animation state
    private var animDisplayLink: CADisplayLink?
    private var animStartTime: CFTimeInterval = 0.0
    private let animDuration: CFTimeInterval = 0.62
    private var animatableViews: [KavenAnimatableChartView] = []
    private weak var heroDeltaLabel: UILabel?
    private var heroTargetDelta: Double = 0.0
    private var heroDeltaIsRelative: Bool = false
    private var hasAnimatedOnce: Bool = false

    private static let colorA = UIColor(red: 0.165, green: 0.671, blue: 0.933, alpha: 1.0)
    private static let colorB = UIColor(red: 0.180, green: 0.800, blue: 0.443, alpha: 1.0)
    private static let colorN = UIColor(red: 0.557, green: 0.600, blue: 0.643, alpha: 1.0)
    private static let colorGold = UIColor(red: 0.961, green: 0.651, blue: 0.137, alpha: 1.0)

    init(context: AccountContext, message: EngineMessage, poll: TelegramMediaPoll) {
        self.context = context
        self.anchorMessage = message
        self.anchorPoll = poll
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }

        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationData: self.presentationData))

        self.title = KavenAbStrings.compareVersions
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: KavenAbStrings.resultsExportShort,
            style: .plain,
            target: self,
            action: #selector(self.exportPressed)
        )
        self.statusBar.statusBarStyle = self.presentationData.theme.rootController.statusBarStyle.style

        self.presentationDataDisposable = (context.sharedContext.presentationData
        |> deliverOnMainQueue).start(next: { [weak self] data in
            guard let self else { return }
            self.presentationData = data
            self.title = KavenAbStrings.compareVersions
            self.navigationItem.rightBarButtonItem?.title = KavenAbStrings.resultsExportShort
            self.navigationBar?.updatePresentationData(NavigationBarPresentationData(presentationData: data), transition: .immediate)
            self.applyTheme()
            self.rebuildQuestionChips()
            self.rebuildTabs()
            self.rebuildBody(animate: false)
        })
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.stopEntryAnimation()
        self.presentationDataDisposable?.dispose()
        self.loadDisposable?.dispose()
        self.fetchDisposables.dispose()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.stopEntryAnimation()
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNodeDidLoad()

        self.scrollView.alwaysBounceVertical = true
        self.scrollView.isHidden = true
        self.displayNode.view.addSubview(self.scrollView)

        self.contentStack.axis = .vertical
        self.contentStack.spacing = 12.0
        self.contentStack.translatesAutoresizingMaskIntoConstraints = false
        self.scrollView.addSubview(self.contentStack)

        self.questionScroll.showsHorizontalScrollIndicator = false
        self.questionScroll.isHidden = true
        self.questionRow.axis = .horizontal
        self.questionRow.spacing = 8.0
        self.questionRow.translatesAutoresizingMaskIntoConstraints = false
        self.questionScroll.addSubview(self.questionRow)

        self.tabsControl.addTarget(self, action: #selector(self.tabChanged), for: .valueChanged)

        self.bodyStack.axis = .vertical
        self.bodyStack.spacing = 12.0

        self.contentStack.addArrangedSubview(self.questionScroll)
        self.contentStack.addArrangedSubview(self.tabsControl)
        self.contentStack.addArrangedSubview(self.bodyStack)

        NSLayoutConstraint.activate([
            self.contentStack.topAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.topAnchor, constant: 12.0),
            self.contentStack.leadingAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.leadingAnchor, constant: 14.0),
            self.contentStack.trailingAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.trailingAnchor, constant: -14.0),
            self.contentStack.bottomAnchor.constraint(equalTo: self.scrollView.contentLayoutGuide.bottomAnchor, constant: -24.0),
            self.contentStack.widthAnchor.constraint(equalTo: self.scrollView.frameLayoutGuide.widthAnchor, constant: -28.0),

            self.questionScroll.heightAnchor.constraint(equalToConstant: 36.0),
            self.questionRow.topAnchor.constraint(equalTo: self.questionScroll.contentLayoutGuide.topAnchor),
            self.questionRow.bottomAnchor.constraint(equalTo: self.questionScroll.contentLayoutGuide.bottomAnchor),
            self.questionRow.leadingAnchor.constraint(equalTo: self.questionScroll.contentLayoutGuide.leadingAnchor),
            self.questionRow.trailingAnchor.constraint(equalTo: self.questionScroll.contentLayoutGuide.trailingAnchor),
            self.questionRow.widthAnchor.constraint(greaterThanOrEqualTo: self.questionScroll.frameLayoutGuide.widthAnchor),
            self.questionRow.heightAnchor.constraint(equalTo: self.questionScroll.frameLayoutGuide.heightAnchor)
        ])

        self.spinner.translatesAutoresizingMaskIntoConstraints = false
        self.displayNode.view.addSubview(self.spinner)
        NSLayoutConstraint.activate([
            self.spinner.centerXAnchor.constraint(equalTo: self.displayNode.view.centerXAnchor),
            self.spinner.centerYAnchor.constraint(equalTo: self.displayNode.view.centerYAnchor)
        ])
        self.spinner.startAnimating()

        self.applyTheme()

        self.loadDisposable = (KavenAbResults.loadReport(engine: self.context.engine, anchorMessage: self.anchorMessage, poll: self.anchorPoll)
        |> deliverOnMainQueue).start(next: { [weak self] loaded in
            guard let self else { return }
            self.spinner.stopAnimating()
            self.spinner.isHidden = true
            guard let loaded, !loaded.questions.isEmpty else {
                self.navigationController?.popViewController(animated: true)
                return
            }
            self.report = loaded
            if let anchorTag = KavenAbPolls.tag(of: self.anchorPoll) {
                for (idx, q) in loaded.questions.enumerated() where q.questionIndex == anchorTag.questionIndex {
                    self.selectedQuestionIndex = idx
                    break
                }
            }
            self.scrollView.isHidden = false
            self.rebuildQuestionChips()
            self.rebuildTabs()
            self.rebuildBody(animate: true)
        })
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        let topInset = self.navigationLayout(layout: layout).navigationFrame.maxY
        self.scrollView.frame = CGRect(
            x: 0.0,
            y: topInset,
            width: layout.size.width,
            height: max(0.0, layout.size.height - topInset)
        )
        self.scrollView.contentInset = UIEdgeInsets(top: 0.0, left: 0.0, bottom: layout.intrinsicInsets.bottom, right: 0.0)
    }

    private var rtlSemantic: UISemanticContentAttribute {
        return KavenAbStrings.isHebrew ? .forceRightToLeft : .forceLeftToRight
    }

    private func applyTheme() {
        let theme = self.presentationData.theme
        let semantic = self.rtlSemantic
        self.displayNode.view.semanticContentAttribute = semantic
        self.scrollView.semanticContentAttribute = semantic
        self.contentStack.semanticContentAttribute = semantic
        self.questionScroll.semanticContentAttribute = semantic
        self.questionRow.semanticContentAttribute = semantic
        self.tabsControl.semanticContentAttribute = semantic
        self.bodyStack.semanticContentAttribute = semantic
        self.displayNode.backgroundColor = theme.list.blocksBackgroundColor
        self.scrollView.backgroundColor = theme.list.blocksBackgroundColor
        self.spinner.color = theme.list.itemSecondaryTextColor
    }

    @objc private func tabChanged() {
        UISelectionFeedbackGenerator().selectionChanged()
        self.selectedTabIndex = max(0, self.tabsControl.selectedSegmentIndex)
        self.isolatedVersion = nil
        self.rebuildBody(animate: true)
    }

    @objc private func questionChipTapped(_ sender: UIButton) {
        if self.selectedQuestionIndex != sender.tag {
            UISelectionFeedbackGenerator().selectionChanged()
            self.selectedQuestionIndex = sender.tag
            self.isolatedVersion = nil
            self.rebuildQuestionChips()
            self.rebuildTabs()
            self.rebuildBody(animate: true)
        }
    }

    @objc private func relativeModeTapped() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        self.showRelativeLift = !self.showRelativeLift
        self.rebuildBody(animate: true)
    }

    @objc private func legendChipTapped(_ sender: UIButton) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let v: Character
        if sender.tag == 0 {
            v = KavenAbTag.versionA
        } else if sender.tag == 1 {
            v = KavenAbTag.versionB
        } else {
            v = KavenAbTag.versionNeutral
        }
        self.isolatedVersion = (self.isolatedVersion == v) ? nil : v
        self.rebuildBody(animate: false)
    }

    // MARK: Entry animation

    private func stopEntryAnimation() {
        self.animDisplayLink?.invalidate()
        self.animDisplayLink = nil
    }

    private func startEntryAnimation() {
        self.stopEntryAnimation()
        self.animStartTime = CACurrentMediaTime()
        for view in self.animatableViews {
            view.setAnimProgress(0.0)
        }
        if let deltaLbl = self.heroDeltaLabel {
            deltaLbl.text = self.formatHeroDelta(0.0)
        }
        let link = CADisplayLink(target: self, selector: #selector(self.stepEntryAnimation))
        link.add(to: .main, forMode: .common)
        self.animDisplayLink = link
    }

    @objc private func stepEntryAnimation() {
        let elapsed = CACurrentMediaTime() - self.animStartTime
        let rawT = min(1.0, max(0.0, elapsed / self.animDuration))
        let eased = 1.0 - pow(1.0 - rawT, 3.0)
        for view in self.animatableViews {
            view.setAnimProgress(CGFloat(eased))
        }
        if let deltaLbl = self.heroDeltaLabel {
            deltaLbl.text = self.formatHeroDelta(self.heroTargetDelta * eased)
        }
        if rawT >= 1.0 {
            self.stopEntryAnimation()
        }
    }

    private func formatHeroDelta(_ value: Double) -> String {
        if self.heroDeltaIsRelative {
            return KavenAbResults.formatSignedPct(value)
        }
        return String(format: "%+.1f pts", value)
    }

    // MARK: Export

    private func presentSystemController(_ controller: UIViewController) {
        var presenter: UIViewController = self.view.window?.rootViewController ?? self
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        presenter.present(controller, animated: true, completion: nil)
    }

    @objc private func exportPressed() {
        guard self.report != nil else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let sheet = UIAlertController(title: KavenAbStrings.resultsExportTitle, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: KavenAbStrings.resultsExportCsv, style: .default, handler: { [weak self] _ in
            self?.runExport(format: 0)
        }))
        sheet.addAction(UIAlertAction(title: KavenAbStrings.resultsExportExcel, style: .default, handler: { [weak self] _ in
            self?.runExport(format: 1)
        }))
        sheet.addAction(UIAlertAction(title: KavenAbStrings.resultsExportImage, style: .default, handler: { [weak self] _ in
            self?.runExport(format: 2)
        }))
        sheet.addAction(UIAlertAction(title: self.presentationData.strings.Common_Cancel, style: .cancel, handler: nil))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = self.view
            pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.maxY - 60.0, width: 1.0, height: 1.0)
        }
        self.presentSystemController(sheet)
    }

    private func runExport(format: Int) {
        guard let report = self.report else { return }
        let qIdx = self.selectedQuestionIndex
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let url: URL
                if format == 0 {
                    url = try KavenAbResults.exportCsv(report)
                } else if format == 1 {
                    url = try KavenAbResults.exportXlsx(report)
                } else {
                    url = try KavenAbResults.exportImage(report, questionIndex: qIdx)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    if let pop = activity.popoverPresentationController {
                        pop.sourceView = self.view
                        pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.maxY - 60.0, width: 1.0, height: 1.0)
                    }
                    self.presentSystemController(activity)
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    let alert = UIAlertController(title: nil, message: KavenAbStrings.resultsExportFailed, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: self.presentationData.strings.Common_OK, style: .default, handler: nil))
                    self.presentSystemController(alert)
                }
            }
        }
    }

    // MARK: Tabs & Question Chips

    private func rebuildQuestionChips() {
        for v in self.questionRow.arrangedSubviews {
            self.questionRow.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let report = self.report, report.questions.count > 1 else {
            self.questionScroll.isHidden = true
            return
        }
        self.questionScroll.isHidden = false
        let theme = self.presentationData.theme
        for (idx, q) in report.questions.enumerated() {
            let active = idx == self.selectedQuestionIndex
            var config = UIButton.Configuration.filled()
            config.title = KavenAbStrings.questionNum(q.questionIndex + 1)
            config.baseBackgroundColor = active ? theme.list.itemAccentColor : theme.list.itemBlocksBackgroundColor
            config.baseForegroundColor = active ? .white : theme.list.itemPrimaryTextColor
            config.cornerStyle = .capsule
            config.contentInsets = NSDirectionalEdgeInsets(top: 6.0, leading: 14.0, bottom: 6.0, trailing: 14.0)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var attrs = incoming
                attrs.font = UIFont.systemFont(ofSize: 13.0, weight: .semibold)
                return attrs
            }
            let btn = UIButton(configuration: config)
            btn.tag = idx
            btn.addTarget(self, action: #selector(self.questionChipTapped(_:)), for: .touchUpInside)
            self.questionRow.addArrangedSubview(btn)
        }
        self.questionRow.addArrangedSubview(UIView())
    }

    private func rebuildTabs() {
        guard let report = self.report else { return }
        let qr = report.questions[self.selectedQuestionIndex]
        self.tabsControl.removeAllSegments()
        self.tabsControl.insertSegment(withTitle: KavenAbStrings.tabCompare, at: 0, animated: false)
        for (idx, vs) in qr.versions.enumerated() {
            self.tabsControl.insertSegment(withTitle: KavenAbStrings.versionDisplayName(vs.version), at: idx + 1, animated: false)
        }
        if self.selectedTabIndex >= self.tabsControl.numberOfSegments {
            self.selectedTabIndex = 0
        }
        self.tabsControl.selectedSegmentIndex = self.selectedTabIndex
    }

    private func rebuildBody(animate: Bool) {
        self.stopEntryAnimation()
        self.animatableViews.removeAll()
        self.heroDeltaLabel = nil

        for v in self.bodyStack.arrangedSubviews {
            self.bodyStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        guard let report = self.report else { return }
        let qr = report.questions[self.selectedQuestionIndex]
        if self.selectedTabIndex == 0 {
            self.buildCompareTab(qr, playSparkle: animate && !self.hasAnimatedOnce)
        } else {
            let vIdx = min(self.selectedTabIndex - 1, qr.versions.count - 1)
            self.buildVersionTab(qr, version: qr.versions[vIdx])
        }
        self.buildBottomExportButton()

        if animate {
            self.hasAnimatedOnce = true
            self.startEntryAnimation()
        } else {
            for view in self.animatableViews {
                view.setAnimProgress(1.0)
            }
        }
    }

    // MARK: Compare Tab

    private func buildCompareTab(_ qr: KavenAbResults.QuestionReport, playSparkle: Bool) {
        let theme = self.presentationData.theme
        let textColor = theme.list.itemPrimaryTextColor
        let subColor = theme.list.itemSecondaryTextColor
        let gap = qr.primaryGap
        let winnerChar: Character? = gap.significant ? (gap.diffPts > 0.0 ? gap.leftVersion : gap.rightVersion) : nil
        let accentColor = winnerChar.map { Self.versionColor($0) } ?? Self.colorN

        // 1. Hero Verdict & Creative Face-Off Card
        let (heroCard, heroStack) = self.makeCard()

        // Top row: Status pill + Absolute/Relative toggle
        let topRow = UIStackView()
        topRow.axis = .horizontal
        topRow.alignment = .center
        topRow.spacing = 8.0
        topRow.semanticContentAttribute = self.rtlSemantic

        let statusPill = UILabel()
        statusPill.text = gap.significant
            ? "  ✓  \(KavenAbStrings.resultsClearWinner)  "
            : "  ≈  \(KavenAbStrings.resultsInconclusiveBadge)  "
        statusPill.font = UIFont.systemFont(ofSize: 12.0, weight: .bold)
        statusPill.textColor = accentColor
        statusPill.backgroundColor = accentColor.withAlphaComponent(0.14)
        statusPill.layer.cornerRadius = 13.0
        statusPill.clipsToBounds = true
        statusPill.heightAnchor.constraint(equalToConstant: 26.0).isActive = true
        statusPill.setContentHuggingPriority(.required, for: .horizontal)
        statusPill.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        let modeBtn = UIButton(type: .system)
        var modeConfig = UIButton.Configuration.filled()
        modeConfig.title = self.showRelativeLift ? KavenAbStrings.resultsModeRelative : KavenAbStrings.resultsModeAbsolute
        modeConfig.baseBackgroundColor = subColor.withAlphaComponent(0.13)
        modeConfig.baseForegroundColor = subColor
        modeConfig.cornerStyle = .capsule
        modeConfig.contentInsets = NSDirectionalEdgeInsets(top: 5.0, leading: 11.0, bottom: 5.0, trailing: 11.0)
        modeConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attrs = incoming
            attrs.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
            return attrs
        }
        modeBtn.configuration = modeConfig
        modeBtn.setContentHuggingPriority(.required, for: .horizontal)
        modeBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        modeBtn.addTarget(self, action: #selector(self.relativeModeTapped), for: .touchUpInside)

        topRow.addArrangedSubview(statusPill)
        topRow.addArrangedSubview(UIView())
        topRow.addArrangedSubview(modeBtn)
        heroStack.addArrangedSubview(topRow)

        // Subtle one-shot winner sparkle burst overlay when significant
        if playSparkle && gap.significant {
            let sparkle = KavenWinnerSparkleView(accentColor: accentColor, goldColor: Self.colorGold)
            sparkle.translatesAutoresizingMaskIntoConstraints = false
            sparkle.isUserInteractionEnabled = false
            heroCard.addSubview(sparkle)
            NSLayoutConstraint.activate([
                sparkle.topAnchor.constraint(equalTo: heroCard.topAnchor),
                sparkle.leadingAnchor.constraint(equalTo: heroCard.leadingAnchor),
                sparkle.trailingAnchor.constraint(equalTo: heroCard.trailingAnchor),
                sparkle.heightAnchor.constraint(equalToConstant: 120.0)
            ])
            sparkle.play()
        }

        // Creative Face-Off (Picture / Video) OR Quote Cards (Wording)
        if qr.testType == .picture || qr.testType == .video {
            heroStack.addArrangedSubview(self.makeLabel(qr.versions[0].question, size: 16.0, weight: .semibold, color: textColor))
            heroStack.addArrangedSubview(self.buildCreativeFaceOffRow(qr, winnerChar: winnerChar, textColor: textColor, subColor: subColor))
        } else if qr.versions.count >= 2 && qr.versions[0].question != qr.versions[1].question {
            heroStack.addArrangedSubview(self.makeVersionQuoteCard(version: "A", text: qr.versions[0].question, isWinner: winnerChar == "A", textColor: textColor))
            heroStack.addArrangedSubview(self.makeVersionQuoteCard(version: "B", text: qr.versions[1].question, isWinner: winnerChar == "B", textColor: textColor))
        } else {
            heroStack.addArrangedSubview(self.makeLabel(qr.versions[0].question, size: 16.0, weight: .semibold, color: textColor))
        }

        // Big Hero Lift + Statsig/Eppo Forest Plot Callout
        let callout = UIView()
        callout.layer.cornerRadius = 14.0
        callout.backgroundColor = accentColor.withAlphaComponent(0.10)

        let calloutStack = UIStackView()
        calloutStack.axis = .vertical
        calloutStack.spacing = 4.0
        calloutStack.translatesAutoresizingMaskIntoConstraints = false
        callout.addSubview(calloutStack)
        NSLayoutConstraint.activate([
            calloutStack.topAnchor.constraint(equalTo: callout.topAnchor, constant: 14.0),
            calloutStack.leadingAnchor.constraint(equalTo: callout.leadingAnchor, constant: 14.0),
            calloutStack.trailingAnchor.constraint(equalTo: callout.trailingAnchor, constant: -14.0),
            calloutStack.bottomAnchor.constraint(equalTo: callout.bottomAnchor, constant: -12.0)
        ])

        let displayDelta = gap.displayDelta(relative: self.showRelativeLift)
        self.heroTargetDelta = displayDelta
        self.heroDeltaIsRelative = self.showRelativeLift

        let bigDelta = UILabel()
        bigDelta.text = self.formatHeroDelta(displayDelta)
        bigDelta.font = UIFont.monospacedDigitSystemFont(ofSize: 30.0, weight: .bold)
        bigDelta.textColor = accentColor
        bigDelta.textAlignment = KavenAbStrings.isHebrew ? .right : .left
        self.heroDeltaLabel = bigDelta
        calloutStack.addArrangedSubview(bigDelta)

        let leadSubtitle: String
        if self.showRelativeLift {
            leadSubtitle = KavenAbStrings.resultsRelativeLift(KavenAbResults.formatSignedPct(displayDelta), answer: gap.answerText)
        } else if let winner = winnerChar {
            leadSubtitle = KavenAbStrings.resultsLeadsOn(winner: winner, answer: gap.answerText)
        } else {
            leadSubtitle = KavenAbStrings.resultsTooCloseSub(
                diff: KavenAbResults.formatSignedPts(gap.diffPts),
                answer: gap.answerText,
                low: KavenAbResults.formatSignedPts(gap.lowPts),
                high: KavenAbResults.formatSignedPts(gap.highPts)
            )
        }
        let leadLabel = self.makeLabel(leadSubtitle, size: 14.0, weight: .semibold, color: textColor)
        calloutStack.addArrangedSubview(leadLabel)

        let gapView = KavenGapIntervalView(gap: gap, mutedColor: subColor)
        gapView.heightAnchor.constraint(equalToConstant: 64.0).isActive = true
        self.animatableViews.append(gapView)
        calloutStack.addArrangedSubview(gapView)
        calloutStack.setCustomSpacing(10.0, after: leadLabel)

        let ciNote = self.makeLabel(KavenAbResults.formatCiRange(gap), size: 11.5, weight: .regular, color: subColor)
        ciNote.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        ciNote.textAlignment = .center
        calloutStack.addArrangedSubview(ciNote)

        heroStack.addArrangedSubview(callout)
        self.bodyStack.addArrangedSubview(heroCard)

        // 2. Executive 3-Tile KPI Strip
        self.bodyStack.addArrangedSubview(self.buildKpiStrip(qr, textColor: textColor, subColor: subColor))

        // 3. Interactive Answers by Version Card
        let (ansCard, ansStack) = self.makeCard()
        ansStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsAnswersTitle))

        let legendRow = UIStackView()
        legendRow.axis = .horizontal
        legendRow.spacing = 8.0
        legendRow.alignment = .center
        legendRow.semanticContentAttribute = self.rtlSemantic
        for (idx, vs) in qr.versions.enumerated() {
            let active = self.isolatedVersion == nil || self.isolatedVersion == vs.version
            let selected = self.isolatedVersion == vs.version
            legendRow.addArrangedSubview(self.makeLegendChip(
                version: vs.version,
                tag: idx,
                color: Self.versionColor(vs.version),
                active: active,
                selected: selected,
                textColor: textColor,
                subColor: subColor
            ))
        }
        legendRow.addArrangedSubview(UIView())
        ansStack.addArrangedSubview(legendRow)

        let visibleVersions = qr.versions.filter { self.isolatedVersion == nil || $0.version == self.isolatedVersion }
        let answerCount = qr.versions[0].answers.count
        for a in 0 ..< answerCount {
            let ansTitle = self.makeLabel(qr.versions[0].answers[a].text, size: 14.5, weight: .semibold, color: textColor)
            ansStack.addArrangedSubview(ansTitle)
            if a > 0 {
                ansStack.setCustomSpacing(12.0, after: ansStack.arrangedSubviews[ansStack.arrangedSubviews.count - 2])
            }
            let maxShare = qr.versions.map { $0.answers[a].sharePct }.max() ?? 0.0
            for vs in visibleVersions {
                let asItem = vs.answers[a]
                let isTop = asItem.sharePct >= maxShare - 0.01 && qr.versions.count > 1
                ansStack.addArrangedSubview(self.makeAnswerBarRow(
                    tag: String(vs.version),
                    barColor: Self.versionColor(vs.version),
                    stat: asItem,
                    highlight: isTop,
                    textColor: textColor,
                    subColor: subColor
                ))
            }
        }

        let totalsText = qr.versions.map { vs -> String in
            let lbl = vs.version == "N" ? KavenAbStrings.previewNeutral : String(vs.version)
            return "\(lbl): \(KavenAbResults.formatInt(vs.totalVotes))"
        }.joined(separator: "  ·  ")
        ansStack.addArrangedSubview(self.makeLabel(totalsText, size: 12.0, weight: .regular, color: subColor))
        self.bodyStack.addArrangedSubview(ansCard)

        // 4. Visual "Against Neutral" Lift Card (3-version polls)
        if let aVsN = qr.aVsNeutral, let bVsN = qr.bVsNeutral {
            let (neutralCard, neutralStack) = self.makeCard()
            neutralStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsVersusNeutral))
            neutralStack.addArrangedSubview(self.makeVsNeutralBlock(version: "A", gap: aVsN, textColor: textColor, subColor: subColor))
            neutralStack.addArrangedSubview(self.makeVsNeutralBlock(version: "B", gap: bVsN, textColor: textColor, subColor: subColor))
            self.bodyStack.addArrangedSubview(neutralCard)
        }

        // 5. Interactive Scrubbable 24h Votes-Over-Time Area-Line Chart
        let (chartCard, chartStack) = self.makeCard()
        chartStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsOverTime))
        let hudLabel = self.makeLabel("", size: 12.5, weight: .semibold, color: textColor)
        hudLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        hudLabel.isHidden = true
        chartStack.addArrangedSubview(hudLabel)

        let chart = KavenOverTimeChartView(
            versions: visibleVersions,
            mutedColor: subColor,
            textColor: textColor,
            scrollView: self.scrollView,
            onScrub: { [weak hudLabel] stepIdx in
                guard let hudLabel else { return }
                if let idx = stepIdx {
                    let hour = idx * 2
                    let parts = visibleVersions.map { vs -> String in
                        let v = idx < vs.cumulative24h.count ? vs.cumulative24h[idx] : vs.totalVotes
                        return "\(vs.version) \(KavenAbResults.formatInt(v))"
                    }.joined(separator: "  ·  ")
                    hudLabel.isHidden = false
                    hudLabel.text = "\(hour)h  ·  \(parts)"
                    hudLabel.textColor = textColor
                    hudLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
                } else {
                    hudLabel.text = ""
                    hudLabel.isHidden = true
                }
            }
        )
        chart.heightAnchor.constraint(equalToConstant: 192.0).isActive = true
        self.animatableViews.append(chart)
        chartStack.addArrangedSubview(chart)
        self.bodyStack.addArrangedSubview(chartCard)

        // 6. By Country Card
        let (countryCard, countryStack) = self.makeCard()
        countryStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsByCountry))
        self.appendSegmentRows(to: countryStack, rows: qr.countries, isCountry: true, hasNeutral: qr.versionCount == 3, textColor: textColor, subColor: subColor)
        self.bodyStack.addArrangedSubview(countryCard)

        // 7. By Language Card
        let (langCard, langStack) = self.makeCard()
        langStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsByLanguage))
        self.appendSegmentRows(to: langStack, rows: qr.languages, isCountry: false, hasNeutral: qr.versionCount == 3, textColor: textColor, subColor: subColor)
        self.bodyStack.addArrangedSubview(langCard)
    }

    // MARK: Version Tab

    private func buildVersionTab(_ qr: KavenAbResults.QuestionReport, version vs: KavenAbResults.VersionStat) {
        let theme = self.presentationData.theme
        let textColor = theme.list.itemPrimaryTextColor
        let subColor = theme.list.itemSecondaryTextColor
        let vColor = Self.versionColor(vs.version)

        let (headerCard, headerStack) = self.makeCard()
        let badgeRow = UIStackView()
        badgeRow.axis = .horizontal
        badgeRow.alignment = .center
        badgeRow.spacing = 8.0
        badgeRow.semanticContentAttribute = self.rtlSemantic
        badgeRow.addArrangedSubview(self.makeMiniLetterBadge(String(vs.version), color: vColor))
        badgeRow.addArrangedSubview(self.makeLabel(KavenAbStrings.versionDisplayName(vs.version), size: 13.5, weight: .bold, color: vColor))
        badgeRow.addArrangedSubview(UIView())
        headerStack.addArrangedSubview(badgeRow)

        headerStack.addArrangedSubview(self.makeLabel(vs.question, size: 16.0, weight: .semibold, color: textColor))

        if (qr.testType == .picture || qr.testType == .video), let srcMsg = vs.sourceMessage {
            let thumb = KavenThumbContainerView(
                context: self.context,
                theme: theme,
                sourceMessage: srcMsg,
                isVideo: qr.testType == .video,
                cornerRadius: 12.0,
                fetchDisposables: self.fetchDisposables
            )
            thumb.heightAnchor.constraint(equalToConstant: 160.0).isActive = true
            headerStack.addArrangedSubview(thumb)
        }

        let kpiRow = UIStackView()
        kpiRow.axis = .horizontal
        kpiRow.spacing = 10.0
        kpiRow.distribution = .fillEqually
        kpiRow.semanticContentAttribute = self.rtlSemantic
        kpiRow.addArrangedSubview(self.makeKpiBox(
            label: KavenAbStrings.resultsTotalVotes,
            value: KavenAbResults.formatInt(vs.totalVotes),
            sub: nil,
            valueColor: textColor,
            subColor: subColor
        ))

        let secondTitle: String
        let secondValue: String
        let secondSub: String?
        if qr.testType == .picture {
            secondTitle = KavenAbStrings.resultsRevealedBeforeVote
            secondValue = KavenAbResults.formatInt(vs.seenCount)
            secondSub = KavenAbResults.formatPct(vs.seenPct)
        } else if qr.testType == .video {
            secondTitle = KavenAbStrings.resultsWatchedBeforeVote
            secondValue = KavenAbResults.formatInt(vs.seenCount)
            secondSub = KavenAbResults.formatPct(vs.seenPct)
        } else {
            let totalAll = max(1, qr.totalVotesAllVersions)
            secondTitle = KavenAbStrings.resultsShareOfTotal
            secondValue = KavenAbResults.formatPct(100.0 * Double(vs.totalVotes) / Double(totalAll))
            secondSub = nil
        }
        kpiRow.addArrangedSubview(self.makeKpiBox(
            label: secondTitle,
            value: secondValue,
            sub: secondSub,
            valueColor: textColor,
            subColor: subColor
        ))
        headerStack.addArrangedSubview(kpiRow)
        self.bodyStack.addArrangedSubview(headerCard)

        // Detailed answers
        let (ansCard, ansStack) = self.makeCard()
        ansStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsAnswersSingle))
        for asItem in vs.answers {
            let itemStack = UIStackView()
            itemStack.axis = .vertical
            itemStack.spacing = 5.0

            let top = UIStackView()
            top.axis = .horizontal
            top.alignment = .center
            top.semanticContentAttribute = self.rtlSemantic
            top.addArrangedSubview(self.makeLabel(asItem.text, size: 14.5, weight: .semibold, color: textColor))
            let pctLbl = UILabel()
            pctLbl.text = KavenAbResults.formatPct(asItem.sharePct)
            pctLbl.font = UIFont.monospacedDigitSystemFont(ofSize: 14.5, weight: .bold)
            pctLbl.textColor = vColor
            pctLbl.setContentHuggingPriority(.required, for: .horizontal)
            top.addArrangedSubview(pctLbl)
            itemStack.addArrangedSubview(top)

            let bar = KavenProgressBarView(
                fraction: CGFloat(asItem.sharePct / 100.0),
                lowFraction: CGFloat(asItem.lowPct / 100.0),
                highFraction: CGFloat(asItem.highPct / 100.0),
                color: vColor,
                mutedColor: subColor
            )
            bar.semanticContentAttribute = self.rtlSemantic
            bar.heightAnchor.constraint(equalToConstant: 12.0).isActive = true
            self.animatableViews.append(bar)
            itemStack.addArrangedSubview(bar)

            let meta = "\(KavenAbStrings.resultsVotesCount(KavenAbResults.formatInt(asItem.votes)))  ·  \(KavenAbStrings.resultsRange(KavenAbResults.formatPct(asItem.lowPct), KavenAbResults.formatPct(asItem.highPct)))"
            itemStack.addArrangedSubview(self.makeLabel(meta, size: 12.0, weight: .regular, color: subColor))
            ansStack.addArrangedSubview(itemStack)
        }
        self.bodyStack.addArrangedSubview(ansCard)

        // Interactive chart
        let (chartCard, chartStack) = self.makeCard()
        chartStack.addArrangedSubview(self.makeSectionHeader(KavenAbStrings.resultsOverTime))
        let hudLabel = self.makeLabel("", size: 12.5, weight: .semibold, color: textColor)
        hudLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        hudLabel.isHidden = true
        chartStack.addArrangedSubview(hudLabel)
        let chart = KavenOverTimeChartView(
            versions: [vs],
            mutedColor: subColor,
            textColor: textColor,
            scrollView: self.scrollView,
            onScrub: { [weak hudLabel] stepIdx in
                guard let hudLabel else { return }
                if let idx = stepIdx {
                    let v = idx < vs.cumulative24h.count ? vs.cumulative24h[idx] : vs.totalVotes
                    hudLabel.isHidden = false
                    hudLabel.text = "\(idx * 2)h  ·  \(vs.version) \(KavenAbResults.formatInt(v))"
                    hudLabel.textColor = textColor
                    hudLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
                } else {
                    hudLabel.text = ""
                    hudLabel.isHidden = true
                }
            }
        )
        chart.heightAnchor.constraint(equalToConstant: 175.0).isActive = true
        self.animatableViews.append(chart)
        chartStack.addArrangedSubview(chart)
        self.bodyStack.addArrangedSubview(chartCard)
    }

    // MARK: Creative Face-Off & Quote Cards

    private func buildCreativeFaceOffRow(_ qr: KavenAbResults.QuestionReport, winnerChar: Character?, textColor: UIColor, subColor: UIColor) -> UIView {
        let theme = self.presentationData.theme
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8.0
        row.distribution = .fillEqually
        row.semanticContentAttribute = self.rtlSemantic

        for vs in qr.versions {
            let isWinner = (winnerChar != nil && winnerChar == vs.version)
            let vColor = Self.versionColor(vs.version)

            let tile = UIView()
            tile.backgroundColor = isWinner ? vColor.withAlphaComponent(0.08) : subColor.withAlphaComponent(0.08)
            tile.layer.cornerRadius = 14.0
            tile.layer.borderWidth = isWinner ? 2.0 : 0.0
            tile.layer.borderColor = isWinner ? vColor.cgColor : nil
            tile.clipsToBounds = true

            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 6.0
            stack.translatesAutoresizingMaskIntoConstraints = false
            tile.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 6.0),
                stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 6.0),
                stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -6.0),
                stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -8.0)
            ])

            let thumbFrame = UIView()
            thumbFrame.layer.cornerRadius = 10.0
            thumbFrame.clipsToBounds = true
            thumbFrame.backgroundColor = subColor.withAlphaComponent(0.14)
            let thumbH: CGFloat = qr.versions.count >= 3 ? 104.0 : 126.0
            thumbFrame.heightAnchor.constraint(equalToConstant: thumbH).isActive = true

            if let srcMsg = vs.sourceMessage {
                let thumb = KavenThumbContainerView(
                    context: self.context,
                    theme: theme,
                    sourceMessage: srcMsg,
                    isVideo: qr.testType == .video,
                    cornerRadius: 10.0,
                    fetchDisposables: self.fetchDisposables
                )
                thumb.translatesAutoresizingMaskIntoConstraints = false
                thumbFrame.addSubview(thumb)
                NSLayoutConstraint.activate([
                    thumb.topAnchor.constraint(equalTo: thumbFrame.topAnchor),
                    thumb.leadingAnchor.constraint(equalTo: thumbFrame.leadingAnchor),
                    thumb.trailingAnchor.constraint(equalTo: thumbFrame.trailingAnchor),
                    thumb.bottomAnchor.constraint(equalTo: thumbFrame.bottomAnchor)
                ])
            }

            // Top gradient scrim for badge readability
            let scrim = KavenTopScrimView()
            scrim.translatesAutoresizingMaskIntoConstraints = false
            scrim.isUserInteractionEnabled = false
            thumbFrame.addSubview(scrim)
            NSLayoutConstraint.activate([
                scrim.topAnchor.constraint(equalTo: thumbFrame.topAnchor),
                scrim.leadingAnchor.constraint(equalTo: thumbFrame.leadingAnchor),
                scrim.trailingAnchor.constraint(equalTo: thumbFrame.trailingAnchor),
                scrim.heightAnchor.constraint(equalToConstant: 42.0)
            ])

            let overlayRow = UIStackView()
            overlayRow.axis = .horizontal
            overlayRow.alignment = .center
            overlayRow.spacing = 4.0
            overlayRow.semanticContentAttribute = self.rtlSemantic
            overlayRow.translatesAutoresizingMaskIntoConstraints = false

            let badge = self.makeMiniLetterBadge(String(vs.version), color: vColor)
            overlayRow.addArrangedSubview(badge)
            overlayRow.addArrangedSubview(UIView())

            if isWinner {
                let winPill = UILabel()
                winPill.text = " \(KavenAbStrings.resultsWinnerTag) "
                winPill.font = UIFont.systemFont(ofSize: 10.0, weight: .bold)
                winPill.textColor = .white
                winPill.backgroundColor = Self.colorB
                winPill.layer.cornerRadius = 9.0
                winPill.clipsToBounds = true
                winPill.heightAnchor.constraint(equalToConstant: 18.0).isActive = true
                winPill.setContentHuggingPriority(.required, for: .horizontal)
                winPill.setContentCompressionResistancePriority(.required, for: .horizontal)
                overlayRow.addArrangedSubview(winPill)
            }

            thumbFrame.addSubview(overlayRow)
            NSLayoutConstraint.activate([
                overlayRow.topAnchor.constraint(equalTo: thumbFrame.topAnchor, constant: 6.0),
                overlayRow.leadingAnchor.constraint(equalTo: thumbFrame.leadingAnchor, constant: 6.0),
                overlayRow.trailingAnchor.constraint(equalTo: thumbFrame.trailingAnchor, constant: -6.0)
            ])

            stack.addArrangedSubview(thumbFrame)

            let primaryShare = vs.answers.first?.sharePct ?? 0.0
            let pctLbl = UILabel()
            pctLbl.text = KavenAbResults.formatPct(primaryShare)
            pctLbl.font = UIFont.monospacedDigitSystemFont(ofSize: 18.0, weight: .bold)
            pctLbl.textColor = isWinner ? vColor : textColor
            pctLbl.textAlignment = .center
            stack.addArrangedSubview(pctLbl)

            let ansName = vs.answers.first?.text ?? ""
            let subLbl = UILabel()
            subLbl.text = "\(ansName) · \(KavenAbResults.formatInt(vs.totalVotes))"
            subLbl.font = UIFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
            subLbl.textColor = subColor
            subLbl.textAlignment = .center
            subLbl.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(subLbl)

            row.addArrangedSubview(tile)
        }
        return row
    }

    private func makeVersionQuoteCard(version: Character, text: String, isWinner: Bool, textColor: UIColor) -> UIView {
        let vColor = Self.versionColor(version)
        let card = UIView()
        card.backgroundColor = vColor.withAlphaComponent(isWinner ? 0.13 : 0.08)
        card.layer.cornerRadius = 12.0
        card.layer.borderWidth = isWinner ? 1.5 : 0.0
        card.layer.borderColor = isWinner ? vColor.cgColor : nil

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10.0
        row.semanticContentAttribute = self.rtlSemantic
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 10.0),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12.0),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12.0),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10.0)
        ])

        row.addArrangedSubview(self.makeMiniLetterBadge(String(version), color: vColor))
        let qLbl = self.makeLabel(text, size: 14.5, weight: .semibold, color: textColor)
        row.addArrangedSubview(qLbl)

        if isWinner {
            let winPill = UILabel()
            winPill.text = "  \(KavenAbStrings.resultsWinnerTag)  "
            winPill.font = UIFont.systemFont(ofSize: 11.0, weight: .bold)
            winPill.textColor = .white
            winPill.backgroundColor = Self.colorB
            winPill.layer.cornerRadius = 10.0
            winPill.clipsToBounds = true
            winPill.heightAnchor.constraint(equalToConstant: 20.0).isActive = true
            winPill.setContentHuggingPriority(.required, for: .horizontal)
            winPill.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(winPill)
        }
        return card
    }

    // MARK: 3-Tile Executive KPI Strip

    private func buildKpiStrip(_ qr: KavenAbResults.QuestionReport, textColor: UIColor, subColor: UIColor) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 8.0
        row.distribution = .fillEqually
        row.semanticContentAttribute = self.rtlSemantic

        let totalVotes = max(1, qr.totalVotesAllVersions)
        let idealPct = 100.0 / Double(max(1, qr.versions.count))
        var maxDeviation = 0.0
        var splitParts: [String] = []
        var sumPct = 0
        for (idx, vs) in qr.versions.enumerated() {
            let exactPct = 100.0 * Double(vs.totalVotes) / Double(totalVotes)
            maxDeviation = max(maxDeviation, abs(exactPct - idealPct))
            let shownPct: Int
            if idx == qr.versions.count - 1 {
                shownPct = max(0, 100 - sumPct)
            } else {
                shownPct = Int(round(exactPct))
                sumPct += shownPct
            }
            splitParts.append("\(shownPct)")
        }
        let splitVal = splitParts.joined(separator: "/") + "%"
        let balanced = maxDeviation <= 3.0

        row.addArrangedSubview(self.makeMiniKpiCard(
            title: KavenAbStrings.resultsTotalVotes,
            value: KavenAbResults.formatInt(qr.totalVotesAllVersions),
            dotColor: nil,
            valueColor: textColor,
            subColor: subColor
        ))
        row.addArrangedSubview(self.makeMiniKpiCard(
            title: KavenAbStrings.resultsSplitLabel,
            value: splitVal,
            dotColor: balanced ? Self.colorB : Self.colorGold,
            valueColor: textColor,
            subColor: subColor
        ))

        let thirdTitle: String
        let thirdVal: String
        let thirdColor: UIColor
        if qr.testType == .picture {
            let avgSeen = qr.versions.reduce(0.0) { $0 + $1.seenPct } / Double(max(1, qr.versions.count))
            thirdTitle = KavenAbStrings.resultsRevealedShort
            thirdVal = KavenAbResults.formatPct(avgSeen)
            thirdColor = Self.colorB
        } else if qr.testType == .video {
            let avgSeen = qr.versions.reduce(0.0) { $0 + $1.seenPct } / Double(max(1, qr.versions.count))
            thirdTitle = KavenAbStrings.resultsWatchedShort
            thirdVal = KavenAbResults.formatPct(avgSeen)
            thirdColor = Self.colorB
        } else {
            let margin = (qr.primaryGap.highPts - qr.primaryGap.lowPts) * 0.5
            thirdTitle = KavenAbStrings.resultsMarginShort
            thirdVal = String(format: "±%.1f", margin)
            thirdColor = Self.colorA
        }
        row.addArrangedSubview(self.makeMiniKpiCard(
            title: thirdTitle,
            value: thirdVal,
            dotColor: nil,
            valueColor: thirdColor,
            subColor: subColor
        ))
        return row
    }

    private func makeMiniKpiCard(title: String, value: String, dotColor: UIColor?, valueColor: UIColor, subColor: UIColor) -> UIView {
        let card = UIView()
        card.backgroundColor = self.presentationData.theme.list.itemBlocksBackgroundColor
        card.layer.cornerRadius = 14.0

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 11.0),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 11.0),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -11.0),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11.0)
        ])

        let titleRow = UIStackView()
        titleRow.axis = .horizontal
        titleRow.alignment = .center
        titleRow.spacing = 5.0
        titleRow.semanticContentAttribute = self.rtlSemantic
        if let dotColor {
            let dot = UIView()
            dot.backgroundColor = dotColor
            dot.layer.cornerRadius = 3.5
            dot.widthAnchor.constraint(equalToConstant: 7.0).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 7.0).isActive = true
            titleRow.addArrangedSubview(dot)
        }
        let titleLbl = self.makeLabel(title, size: 11.5, weight: .regular, color: subColor)
        titleLbl.numberOfLines = 1
        titleLbl.adjustsFontSizeToFitWidth = true
        titleLbl.minimumScaleFactor = 0.85
        titleRow.addArrangedSubview(titleLbl)
        stack.addArrangedSubview(titleRow)

        let valLbl = UILabel()
        valLbl.text = value
        valLbl.font = UIFont.monospacedDigitSystemFont(ofSize: 17.5, weight: .bold)
        valLbl.textColor = valueColor
        valLbl.textAlignment = KavenAbStrings.isHebrew ? .right : .left
        valLbl.numberOfLines = 1
        valLbl.adjustsFontSizeToFitWidth = true
        valLbl.minimumScaleFactor = 0.75
        stack.addArrangedSubview(valLbl)

        return card
    }

    // MARK: Bottom Export Button

    private func buildBottomExportButton() {
        let theme = self.presentationData.theme
        var config = UIButton.Configuration.filled()
        config.title = KavenAbStrings.resultsExportButton
        config.baseBackgroundColor = theme.list.itemAccentColor
        config.baseForegroundColor = .white
        config.cornerStyle = .large
        config.contentInsets = NSDirectionalEdgeInsets(top: 14.0, leading: 16.0, bottom: 14.0, trailing: 16.0)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attrs = incoming
            attrs.font = UIFont.systemFont(ofSize: 15.5, weight: .semibold)
            return attrs
        }
        let btn = UIButton(configuration: config)
        btn.addTarget(self, action: #selector(self.exportPressed), for: .touchUpInside)
        self.bodyStack.addArrangedSubview(btn)
    }

    // MARK: View Helpers

    private func makeCard() -> (UIView, UIStackView) {
        let card = UIView()
        card.backgroundColor = self.presentationData.theme.list.itemBlocksBackgroundColor
        card.layer.cornerRadius = 16.0
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14.0),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 15.0),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -15.0),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14.0)
        ])
        return (card, stack)
    }

    private func makeSectionHeader(_ title: String) -> UILabel {
        return self.makeLabel(title, size: 14.5, weight: .bold, color: self.presentationData.theme.list.itemAccentColor)
    }

    private func makeLabel(_ text: String, size: CGFloat, weight: UIFont.Weight, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = UIFont.systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.textAlignment = KavenAbStrings.isHebrew ? .right : .left
        label.numberOfLines = 0
        return label
    }

    private func makeMiniLetterBadge(_ letter: String, color: UIColor) -> UILabel {
        let badge = UILabel()
        badge.text = letter
        badge.font = UIFont.systemFont(ofSize: 11.5, weight: .bold)
        badge.textColor = .white
        badge.textAlignment = .center
        badge.backgroundColor = color
        badge.layer.cornerRadius = 6.0
        badge.clipsToBounds = true
        badge.widthAnchor.constraint(equalToConstant: 22.0).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 22.0).isActive = true
        return badge
    }

    private func makeLegendChip(version: Character, tag: Int, color: UIColor, active: Bool, selected: Bool, textColor: UIColor, subColor: UIColor) -> UIButton {
        var config = UIButton.Configuration.filled()
        let labelColor = selected ? color : (active ? textColor : subColor)
        let titleAttr = NSMutableAttributedString(
            string: "● ",
            attributes: [
                .font: UIFont.systemFont(ofSize: 10.5, weight: .bold),
                .foregroundColor: color
            ]
        )
        titleAttr.append(NSAttributedString(
            string: KavenAbStrings.versionDisplayName(version),
            attributes: [
                .font: UIFont.systemFont(ofSize: 12.0, weight: .semibold),
                .foregroundColor: labelColor
            ]
        ))
        config.attributedTitle = AttributedString(titleAttr)
        config.baseBackgroundColor = selected ? color.withAlphaComponent(0.18) : subColor.withAlphaComponent(0.11)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 5.0, leading: 10.0, bottom: 5.0, trailing: 10.0)
        let btn = UIButton(configuration: config)
        btn.alpha = active ? 1.0 : 0.45
        btn.tag = tag
        btn.layer.borderWidth = selected ? 1.0 : 0.0
        btn.layer.borderColor = selected ? color.cgColor : nil
        btn.layer.cornerRadius = 13.0
        btn.addTarget(self, action: #selector(self.legendChipTapped(_:)), for: .touchUpInside)
        return btn
    }

    private func makeAnswerBarRow(tag: String, barColor: UIColor, stat: KavenAbResults.AnswerStat, highlight: Bool, textColor: UIColor, subColor: UIColor) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 7.0
        row.semanticContentAttribute = self.rtlSemantic

        row.addArrangedSubview(self.makeMiniLetterBadge(tag, color: barColor))

        let bar = KavenProgressBarView(
            fraction: CGFloat(stat.sharePct / 100.0),
            lowFraction: CGFloat(stat.lowPct / 100.0),
            highFraction: CGFloat(stat.highPct / 100.0),
            color: barColor,
            mutedColor: subColor
        )
        bar.semanticContentAttribute = self.rtlSemantic
        bar.heightAnchor.constraint(equalToConstant: 12.0).isActive = true
        self.animatableViews.append(bar)
        row.addArrangedSubview(bar)

        let pct = UILabel()
        pct.text = String(format: "%.1f%%", stat.sharePct)
        pct.font = UIFont.monospacedDigitSystemFont(ofSize: 13.0, weight: .bold)
        pct.textColor = highlight ? barColor : textColor
        pct.setContentHuggingPriority(.required, for: .horizontal)
        pct.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(pct)

        let range = UILabel()
        range.text = String(format: "(%.1f–%.1f)", stat.lowPct, stat.highPct)
        range.font = UIFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
        range.textColor = subColor
        range.setContentHuggingPriority(.required, for: .horizontal)
        range.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(range)

        return row
    }

    private func makeVsNeutralBlock(version: Character, gap: KavenAbResults.GapStat, textColor: UIColor, subColor: UIColor) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 5.0

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8.0
        row.semanticContentAttribute = self.rtlSemantic
        row.addArrangedSubview(self.makeLabel(KavenAbStrings.resultsVsNeutralRow(version), size: 14.0, weight: .semibold, color: textColor))

        let valStr: String
        let valColor: UIColor
        if gap.significant {
            valStr = KavenAbStrings.resultsPointsRange(
                diff: KavenAbResults.formatSignedPts(gap.diffPts),
                low: KavenAbResults.formatSignedPts(gap.lowPts),
                high: KavenAbResults.formatSignedPts(gap.highPts)
            )
            valColor = Self.versionColor(version)
        } else {
            valStr = KavenAbStrings.resultsNoDelta(
                low: KavenAbResults.formatSignedPts(gap.lowPts),
                high: KavenAbResults.formatSignedPts(gap.highPts)
            )
            valColor = subColor
        }
        let right = UILabel()
        right.text = valStr
        right.font = UIFont.monospacedDigitSystemFont(ofSize: 13.0, weight: gap.significant ? .semibold : .regular)
        right.textColor = valColor
        right.textAlignment = KavenAbStrings.isHebrew ? .left : .right
        right.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(right)
        box.addArrangedSubview(row)

        let miniBar = KavenMiniLiftBarView(gap: gap, barColor: gap.significant ? Self.versionColor(version) : Self.colorN, mutedColor: subColor)
        miniBar.heightAnchor.constraint(equalToConstant: 20.0).isActive = true
        self.animatableViews.append(miniBar)
        box.addArrangedSubview(miniBar)

        return box
    }

    private func appendSegmentRows(to stack: UIStackView, rows: [KavenAbResults.SegmentRow], isCountry: Bool, hasNeutral: Bool, textColor: UIColor, subColor: UIColor) {
        for (idx, r) in rows.enumerated() {
            if idx > 0 {
                let sep = UIView()
                sep.backgroundColor = subColor.withAlphaComponent(0.14)
                sep.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
                stack.addArrangedSubview(sep)
            }
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .center
            row.spacing = 8.0
            row.semanticContentAttribute = self.rtlSemantic

            let left = UIStackView()
            left.axis = .vertical
            left.spacing = 2.0
            let flag = isCountry ? KavenAbStrings.countryFlag(r.name) : ""
            let displayName = flag.isEmpty ? KavenAbStrings.segmentName(r.name) : "\(flag)  \(KavenAbStrings.segmentName(r.name))"
            left.addArrangedSubview(self.makeLabel(displayName, size: 14.0, weight: .semibold, color: textColor))
            left.addArrangedSubview(self.makeLabel(KavenAbStrings.resultsVotesCount(KavenAbResults.formatInt(r.totalVotes)), size: 11.5, weight: .regular, color: subColor))
            row.addArrangedSubview(left)

            let pillsRow = UIStackView()
            pillsRow.axis = .horizontal
            pillsRow.spacing = 5.0
            pillsRow.alignment = .center
            pillsRow.semanticContentAttribute = self.rtlSemantic
            pillsRow.setContentHuggingPriority(.required, for: .horizontal)
            pillsRow.setContentCompressionResistancePriority(.required, for: .horizontal)

            let maxVal = max(r.shareAPct, max(r.shareBPct, r.shareNPct ?? -1.0))
            pillsRow.addArrangedSubview(self.makeSegmentPill(
                text: String(format: "A %.0f%%", r.shareAPct),
                color: Self.colorA,
                leader: r.shareAPct >= maxVal - 0.01,
                textColor: textColor,
                subColor: subColor
            ))
            pillsRow.addArrangedSubview(self.makeSegmentPill(
                text: String(format: "B %.0f%%", r.shareBPct),
                color: Self.colorB,
                leader: r.shareBPct >= maxVal - 0.01,
                textColor: textColor,
                subColor: subColor
            ))
            if hasNeutral, let sN = r.shareNPct {
                pillsRow.addArrangedSubview(self.makeSegmentPill(
                    text: String(format: "N %.0f%%", sN),
                    color: Self.colorN,
                    leader: sN >= maxVal - 0.01,
                    textColor: textColor,
                    subColor: subColor
                ))
            }
            row.addArrangedSubview(pillsRow)
            stack.addArrangedSubview(row)
        }
    }

    private func makeSegmentPill(text: String, color: UIColor, leader: Bool, textColor: UIColor, subColor: UIColor) -> UILabel {
        let pill = UILabel()
        pill.text = "  \(text)  "
        pill.font = UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: leader ? .bold : .medium)
        pill.textColor = leader ? color : textColor
        pill.backgroundColor = leader ? color.withAlphaComponent(0.16) : subColor.withAlphaComponent(0.09)
        pill.layer.cornerRadius = 11.0
        pill.clipsToBounds = true
        pill.heightAnchor.constraint(equalToConstant: 24.0).isActive = true
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)
        return pill
    }

    private func makeKpiBox(label: String, value: String, sub: String?, valueColor: UIColor, subColor: UIColor) -> UIView {
        let box = UIView()
        box.backgroundColor = subColor.withAlphaComponent(0.10)
        box.layer.cornerRadius = 12.0

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 3.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 10.0),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12.0),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12.0),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10.0)
        ])

        stack.addArrangedSubview(self.makeLabel(label, size: 11.5, weight: .regular, color: subColor))
        let valLbl = UILabel()
        valLbl.text = value
        valLbl.font = UIFont.monospacedDigitSystemFont(ofSize: 20.0, weight: .bold)
        valLbl.textColor = valueColor
        valLbl.textAlignment = KavenAbStrings.isHebrew ? .right : .left
        stack.addArrangedSubview(valLbl)
        if let sub {
            stack.addArrangedSubview(self.makeLabel(sub, size: 12.0, weight: .semibold, color: Self.colorB))
        }
        return box
    }

    fileprivate static func versionColor(_ version: Character) -> UIColor {
        if version == KavenAbTag.versionA { return Self.colorA }
        if version == KavenAbTag.versionB { return Self.colorB }
        return Self.colorN
    }
}

// MARK: - Animatable Protocol

private protocol KavenAnimatableChartView: AnyObject {
    func setAnimProgress(_ progress: CGFloat)
}

// MARK: - Real Creative Thumbnail View

private final class KavenThumbContainerView: UIView {
    private let context: AccountContext
    private let theme: PresentationTheme
    private let cornerRadius: CGFloat
    private let imageNode = TransformImageNode()
    private var mediaDimensions: CGSize?
    private var playWrap: UIView?
    private var lastAppliedSize: CGSize = .zero

    init(
        context: AccountContext,
        theme: PresentationTheme,
        sourceMessage: EngineMessage,
        isVideo: Bool,
        cornerRadius: CGFloat,
        fetchDisposables: DisposableSet
    ) {
        self.context = context
        self.theme = theme
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)

        self.clipsToBounds = true
        self.layer.cornerRadius = cornerRadius
        self.imageNode.isUserInteractionEnabled = false
        self.imageNode.contentAnimations = [.subsequentUpdates]
        self.addSubview(self.imageNode.view)

        let rawMsg = sourceMessage._asMessage()
        if let poll = KavenAbPolls.poll(of: rawMsg), let media = poll.attachedMedia {
            let mediaRef = AnyMediaReference.message(message: MessageReference(rawMsg), media: media)
            if let image = media as? TelegramMediaImage, let photoRef = mediaRef.concrete(TelegramMediaImage.self) {
                if let largest = largestImageRepresentation(image.representations) {
                    self.mediaDimensions = largest.dimensions.cgSize
                    let d = messageMediaImageInteractiveFetched(
                        context: context,
                        message: rawMsg,
                        image: image,
                        resource: largest.resource,
                        storeToDownloadsPeerId: nil
                    ).startStandalone()
                    fetchDisposables.add(d)
                }
                self.imageNode.setSignal(chatMessagePhoto(postbox: context.account.postbox, userLocation: .peer(rawMsg.id.peerId), photoReference: photoRef))
            } else if let file = media as? TelegramMediaFile, let fileRef = mediaRef.concrete(TelegramMediaFile.self) {
                if let dims = file.dimensions {
                    self.mediaDimensions = dims.cgSize
                }
                self.imageNode.setSignal(mediaGridMessageVideo(postbox: context.account.postbox, userLocation: .peer(rawMsg.id.peerId), videoReference: fileRef, autoFetchFullSizeThumbnail: true))
            }
        }

        if isVideo {
            let wrap = UIView()
            wrap.backgroundColor = UIColor(white: 0.0, alpha: 0.55)
            wrap.layer.cornerRadius = 17.0
            wrap.isUserInteractionEnabled = false
            let icon = UIImageView(image: UIImage(bundleImageName: "Media Gallery/PlayButton")?.withRenderingMode(.alwaysTemplate))
            icon.tintColor = .white
            icon.contentMode = .scaleAspectFit
            icon.frame = CGRect(x: 9.0, y: 8.0, width: 18.0, height: 18.0)
            wrap.addSubview(icon)
            self.playWrap = wrap
            self.addSubview(wrap)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        guard size.width > 0.0, size.height > 0.0 else { return }
        self.imageNode.frame = self.bounds
        if let wrap = self.playWrap {
            wrap.frame = CGRect(x: floor((size.width - 34.0) * 0.5), y: floor((size.height - 34.0) * 0.5), width: 34.0, height: 34.0)
        }
        if abs(size.width - self.lastAppliedSize.width) > 0.5 || abs(size.height - self.lastAppliedSize.height) > 0.5 {
            self.lastAppliedSize = size
            let imgSize = (self.mediaDimensions ?? size).aspectFilled(size)
            let makeLayout = self.imageNode.asyncLayout()
            let emptyColor = self.theme.list.mediaPlaceholderColor
            let radius = self.cornerRadius
            Queue.concurrentDefaultQueue().async {
                let apply = makeLayout(TransformImageArguments(
                    corners: ImageCorners(radius: radius),
                    imageSize: imgSize,
                    boundingSize: size,
                    intrinsicInsets: UIEdgeInsets(),
                    emptyColor: emptyColor
                ))
                Queue.mainQueue().async {
                    apply()
                }
            }
        }
    }
}

private final class KavenTopScrimView: UIView {
    override class var layerClass: AnyClass {
        return CAGradientLayer.self
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        if let grad = self.layer as? CAGradientLayer {
            grad.colors = [UIColor(white: 0.0, alpha: 0.50).cgColor, UIColor(white: 0.0, alpha: 0.0).cgColor]
            grad.startPoint = CGPoint(x: 0.5, y: 0.0)
            grad.endPoint = CGPoint(x: 0.5, y: 1.0)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Subtle One-Shot Winner Sparkle

private final class KavenWinnerSparkleView: UIView {
    private struct Particle {
        let angle: CGFloat
        let speed: CGFloat
        let size: CGFloat
        let color: UIColor
    }

    private let particles: [Particle]
    private var progress: CGFloat = 0.0
    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = 0.0

    init(accentColor: UIColor, goldColor: UIColor) {
        let palette = [accentColor, goldColor, UIColor(red: 0.180, green: 0.800, blue: 0.443, alpha: 1.0), UIColor(red: 0.165, green: 0.671, blue: 0.933, alpha: 1.0)]
        var list: [Particle] = []
        for i in 0 ..< 16 {
            let angle = (CGFloat(i) / 16.0) * .pi * 2.0 + CGFloat(i % 3) * 0.14
            let speed: CGFloat = 28.0 + CGFloat((i * 19) % 42)
            let size: CGFloat = 2.5 + CGFloat(i % 3) * 1.1
            list.append(Particle(angle: angle, speed: speed, size: size, color: palette[i % palette.count]))
        }
        self.particles = list
        super.init(frame: .zero)
        self.backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.displayLink?.invalidate()
    }

    func play() {
        self.startTime = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(self.tick))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    @objc private func tick() {
        let t = CGFloat(min(1.0, max(0.0, (CACurrentMediaTime() - self.startTime) / 0.85)))
        self.progress = t
        self.setNeedsDisplay()
        if t >= 1.0 {
            self.displayLink?.invalidate()
            self.displayLink = nil
            self.removeFromSuperview()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext(), self.progress > 0.0, self.progress < 1.0 else { return }
        let originX = KavenAbStrings.isHebrew ? rect.width - 96.0 : 96.0
        let originY: CGFloat = 28.0
        let ease = 1.0 - pow(1.0 - self.progress, 2.5)
        let alpha = max(0.0, 1.0 - self.progress * 1.15)
        for p in self.particles {
            let x = originX + cos(p.angle) * p.speed * ease
            let y = originY + sin(p.angle) * p.speed * ease + self.progress * self.progress * 14.0
            p.color.withAlphaComponent(alpha).setFill()
            let r = p.size * (1.0 - 0.35 * self.progress)
            cg.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2.0, height: r * 2.0))
        }
    }
}

// MARK: - Animated Progress Bar with Overlaid 95% CI Whiskers

private final class KavenProgressBarView: UIView, KavenAnimatableChartView {
    private let fraction: CGFloat
    private let lowFraction: CGFloat
    private let highFraction: CGFloat
    private let fillColor: UIColor
    private let trackColor: UIColor
    private var animProgress: CGFloat = 1.0

    init(fraction: CGFloat, lowFraction: CGFloat, highFraction: CGFloat, color: UIColor, mutedColor: UIColor) {
        self.fraction = max(0.0, min(1.0, fraction))
        self.lowFraction = max(0.0, min(1.0, lowFraction))
        self.highFraction = max(0.0, min(1.0, highFraction))
        self.fillColor = color
        self.trackColor = mutedColor.withAlphaComponent(0.15)
        super.init(frame: .zero)
        self.backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAnimProgress(_ progress: CGFloat) {
        self.animProgress = progress
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext(), rect.width > 0.0 else { return }
        let barH: CGFloat = min(rect.height, 9.0)
        let top = (rect.height - barH) * 0.5
        let r = barH * 0.5
        let isRtl = self.effectiveUserInterfaceLayoutDirection == .rightToLeft

        self.trackColor.setFill()
        UIBezierPath(roundedRect: CGRect(x: 0.0, y: top, width: rect.width, height: barH), cornerRadius: r).fill()

        let animatedFrac = self.fraction * self.animProgress
        let fw = max(barH, rect.width * animatedFrac)
        let fillRect = CGRect(x: isRtl ? rect.width - fw : 0.0, y: top, width: fw, height: barH)
        self.fillColor.setFill()
        UIBezierPath(roundedRect: fillRect, cornerRadius: r).fill()

        // Overlaid 95% CI whisker ticks
        if self.animProgress > 0.45 && self.highFraction > self.lowFraction {
            let whiskerAlpha = min(1.0, (self.animProgress - 0.45) / 0.55)
            let loX = isRtl ? rect.width * (1.0 - self.highFraction) : rect.width * self.lowFraction
            let hiX = isRtl ? rect.width * (1.0 - self.lowFraction) : rect.width * self.highFraction
            let midY = rect.height * 0.5

            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.88 * whiskerAlpha).cgColor)
            cg.setLineWidth(1.6)
            cg.setLineCap(.round)
            cg.move(to: CGPoint(x: loX, y: midY))
            cg.addLine(to: CGPoint(x: hiX, y: midY))
            cg.move(to: CGPoint(x: loX, y: midY - 3.5))
            cg.addLine(to: CGPoint(x: loX, y: midY + 3.5))
            cg.move(to: CGPoint(x: hiX, y: midY - 3.5))
            cg.addLine(to: CGPoint(x: hiX, y: midY + 3.5))
            cg.strokePath()
        }
    }
}

// MARK: - Statsig/Eppo-Style Forest Plot (95% CI)

private final class KavenGapIntervalView: UIView, KavenAnimatableChartView {
    private let gap: KavenAbResults.GapStat
    private let mutedColor: UIColor
    private var animProgress: CGFloat = 1.0

    init(gap: KavenAbResults.GapStat, mutedColor: UIColor) {
        self.gap = gap
        self.mutedColor = mutedColor
        super.init(frame: .zero)
        self.backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAnimProgress(_ progress: CGFloat) {
        self.animProgress = progress
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext() else { return }
        let left: CGFloat = 12.0
        let right = rect.width - 12.0
        if right <= left { return }
        let y: CGFloat = 24.0
        let mid = (left + right) * 0.5
        let half = (right - left) * 0.5
        let maxAbs = max(15.0, ceil(max(abs(self.gap.lowPts), abs(self.gap.highPts)) / 5.0) * 5.0)

        // Base track
        cg.setLineCap(.round)
        cg.setStrokeColor(self.mutedColor.withAlphaComponent(0.20).cgColor)
        cg.setLineWidth(4.0)
        cg.setLineDash(phase: 0.0, lengths: [])
        cg.move(to: CGPoint(x: left, y: y))
        cg.addLine(to: CGPoint(x: right, y: y))
        cg.strokePath()

        // Prominent dashed zero reference line
        cg.setStrokeColor(self.mutedColor.withAlphaComponent(0.65).cgColor)
        cg.setLineWidth(1.6)
        cg.setLineDash(phase: 0.0, lengths: [3.5, 3.0])
        cg.move(to: CGPoint(x: mid, y: y - 13.0))
        cg.addLine(to: CGPoint(x: mid, y: y + 13.0))
        cg.strokePath()
        cg.setLineDash(phase: 0.0, lengths: [])

        let p = self.animProgress
        let loX = mid + CGFloat(self.gap.lowPts / maxAbs) * half * p
        let hiX = mid + CGFloat(self.gap.highPts / maxAbs) * half * p
        let ptX = mid + CGFloat(self.gap.diffPts / maxAbs) * half * p

        let ciColor: UIColor
        if self.gap.significant {
            ciColor = self.gap.diffPts > 0.0 ? KavenResultsController.versionColor("B") : KavenResultsController.versionColor("A")
        } else {
            ciColor = KavenResultsController.versionColor("N")
        }

        // Translucent CI band
        ciColor.withAlphaComponent(0.24).setFill()
        let bandRect = CGRect(x: min(loX, hiX), y: y - 7.0, width: max(4.0, abs(hiX - loX)), height: 14.0)
        UIBezierPath(roundedRect: bandRect, cornerRadius: 7.0).fill()

        // Whisker line + end caps [───●───]
        cg.setStrokeColor(ciColor.cgColor)
        cg.setLineWidth(2.6)
        cg.move(to: CGPoint(x: loX, y: y))
        cg.addLine(to: CGPoint(x: hiX, y: y))
        cg.move(to: CGPoint(x: loX, y: y - 8.0))
        cg.addLine(to: CGPoint(x: loX, y: y + 8.0))
        cg.move(to: CGPoint(x: hiX, y: y - 8.0))
        cg.addLine(to: CGPoint(x: hiX, y: y + 8.0))
        cg.strokePath()

        // Glowing halo + point estimate dot
        ciColor.withAlphaComponent(0.25).setFill()
        cg.fillEllipse(in: CGRect(x: ptX - 11.0, y: y - 11.0, width: 22.0, height: 22.0))
        ciColor.setFill()
        cg.fillEllipse(in: CGRect(x: ptX - 6.0, y: y - 6.0, width: 12.0, height: 12.0))

        // Axis labels: ← A leads | 0 | B leads →
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 11.0, weight: .medium),
            .foregroundColor: self.mutedColor
        ]
        let leftLbl = KavenAbStrings.resultsALeads as NSString
        let zeroLbl = "0" as NSString
        let rightLbl = KavenAbStrings.resultsBLeads as NSString
        let ty: CGFloat = 44.0
        leftLbl.draw(at: CGPoint(x: left, y: ty), withAttributes: attrs)
        let zw = zeroLbl.size(withAttributes: attrs).width
        zeroLbl.draw(at: CGPoint(x: mid - zw * 0.5, y: ty), withAttributes: attrs)
        let rw = rightLbl.size(withAttributes: attrs).width
        rightLbl.draw(at: CGPoint(x: right - rw, y: ty), withAttributes: attrs)
    }
}

// MARK: - Inline Mini Lift Bar (Against Neutral)

private final class KavenMiniLiftBarView: UIView, KavenAnimatableChartView {
    private let gap: KavenAbResults.GapStat
    private let barColor: UIColor
    private let mutedColor: UIColor
    private var animProgress: CGFloat = 1.0

    init(gap: KavenAbResults.GapStat, barColor: UIColor, mutedColor: UIColor) {
        self.gap = gap
        self.barColor = barColor
        self.mutedColor = mutedColor
        super.init(frame: .zero)
        self.backgroundColor = .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAnimProgress(_ progress: CGFloat) {
        self.animProgress = progress
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext(), rect.width > 16.0 else { return }
        let left: CGFloat = 4.0
        let right = rect.width - 4.0
        let y = rect.height * 0.5
        let mid = (left + right) * 0.5
        let half = (right - left) * 0.5
        let maxAbs = max(12.0, ceil(max(abs(self.gap.lowPts), abs(self.gap.highPts)) / 4.0) * 4.0)

        cg.setLineCap(.round)
        cg.setStrokeColor(self.mutedColor.withAlphaComponent(0.18).cgColor)
        cg.setLineWidth(3.0)
        cg.move(to: CGPoint(x: left, y: y))
        cg.addLine(to: CGPoint(x: right, y: y))
        cg.strokePath()

        cg.setStrokeColor(self.mutedColor.withAlphaComponent(0.55).cgColor)
        cg.setLineWidth(1.5)
        cg.move(to: CGPoint(x: mid, y: y - 6.0))
        cg.addLine(to: CGPoint(x: mid, y: y + 6.0))
        cg.strokePath()

        let loX = mid + CGFloat(self.gap.lowPts / maxAbs) * half * self.animProgress
        let hiX = mid + CGFloat(self.gap.highPts / maxAbs) * half * self.animProgress
        let ptX = mid + CGFloat(self.gap.diffPts / maxAbs) * half * self.animProgress

        cg.setStrokeColor(self.barColor.cgColor)
        cg.setLineWidth(5.0)
        cg.move(to: CGPoint(x: loX, y: y))
        cg.addLine(to: CGPoint(x: hiX, y: y))
        cg.strokePath()

        self.barColor.setFill()
        cg.fillEllipse(in: CGRect(x: ptX - 4.5, y: y - 4.5, width: 9.0, height: 9.0))
    }
}

// MARK: - Interactive Scrubbable 24h Area-Line Chart

private final class KavenOverTimeChartView: UIView, KavenAnimatableChartView {
    private let versions: [KavenAbResults.VersionStat]
    private let mutedColor: UIColor
    private let textColor: UIColor
    private weak var hostScrollView: UIScrollView?
    private let onScrub: (Int?) -> Void

    private var animProgress: CGFloat = 1.0
    private var scrubIndex: Int? = nil
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private let padLeft: CGFloat = 40.0
    private let padRight: CGFloat = 12.0
    private let padTop: CGFloat = 12.0
    private let padBottom: CGFloat = 24.0

    init(
        versions: [KavenAbResults.VersionStat],
        mutedColor: UIColor,
        textColor: UIColor,
        scrollView: UIScrollView?,
        onScrub: @escaping (Int?) -> Void
    ) {
        self.versions = versions
        self.mutedColor = mutedColor
        self.textColor = textColor
        self.hostScrollView = scrollView
        self.onScrub = onScrub
        super.init(frame: .zero)
        self.backgroundColor = .clear
        self.isMultipleTouchEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAnimProgress(_ progress: CGFloat) {
        self.animProgress = progress
        self.setNeedsDisplay()
    }

    private func updateScrub(at point: CGPoint) {
        let chartW = self.bounds.width - self.padLeft - self.padRight
        guard chartW > 0.0 else { return }
        let frac = max(0.0, min(1.0, (point.x - self.padLeft) / chartW))
        let pts = max(2, self.versions.first?.cumulative24h.count ?? 13)
        let idx = max(0, min(pts - 1, Int(round(frac * CGFloat(pts - 1)))))
        if idx != self.scrubIndex {
            self.scrubIndex = idx
            self.haptic.impactOccurred()
            self.onScrub(idx)
            self.setNeedsDisplay()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        self.haptic.prepare()
        self.hostScrollView?.isScrollEnabled = false
        self.updateScrub(at: touch.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        self.updateScrub(at: touch.location(in: self))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        self.hostScrollView?.isScrollEnabled = true
        self.scrubIndex = nil
        self.onScrub(nil)
        self.setNeedsDisplay()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        self.hostScrollView?.isScrollEnabled = true
        self.scrubIndex = nil
        self.onScrub(nil)
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let cg = UIGraphicsGetCurrentContext(), !self.versions.isEmpty else { return }
        let chartW = rect.width - self.padLeft - self.padRight
        let chartH = rect.height - self.padTop - self.padBottom
        if chartW <= 0.0 || chartH <= 0.0 { return }

        let maxV = max(1, self.versions.map { $0.totalVotes }.max() ?? 1)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: self.mutedColor
        ]

        // Dotted horizontal gridlines
        for g in 0 ... 2 {
            let gy = self.padTop + chartH * (1.0 - CGFloat(g) / 2.0)
            cg.setStrokeColor(self.mutedColor.withAlphaComponent(0.18).cgColor)
            cg.setLineWidth(1.0)
            cg.setLineDash(phase: 0.0, lengths: [3.0, 3.0])
            cg.move(to: CGPoint(x: self.padLeft, y: gy))
            cg.addLine(to: CGPoint(x: rect.width - self.padRight, y: gy))
            cg.strokePath()

            let lbl = (g == 0 ? "0" : (g == 2 ? String(format: "%.1fK", Double(maxV) / 1000.0) : String(format: "%.1fK", Double(maxV) / 2000.0))) as NSString
            let sz = lbl.size(withAttributes: attrs)
            lbl.draw(at: CGPoint(x: self.padLeft - sz.width - 6.0, y: gy - sz.height * 0.5), withAttributes: attrs)
        }
        cg.setLineDash(phase: 0.0, lengths: [])

        // Clipped left-to-right animated area + curves
        cg.saveGState()
        cg.clip(to: CGRect(x: self.padLeft - 4.0, y: 0.0, width: chartW * self.animProgress + 12.0, height: rect.height))

        // Soft vertical gradient fill under leading curve
        if let leader = self.versions.max(by: { $0.totalVotes < $1.totalVotes }) {
            let areaPath = CGMutablePath()
            let pts = leader.cumulative24h.count
            for (i, v) in leader.cumulative24h.enumerated() {
                let px = self.padLeft + chartW * (CGFloat(i) / CGFloat(max(1, pts - 1)))
                let py = self.padTop + chartH * (1.0 - CGFloat(v) / CGFloat(maxV))
                if i == 0 {
                    areaPath.move(to: CGPoint(x: px, y: self.padTop + chartH))
                    areaPath.addLine(to: CGPoint(x: px, y: py))
                } else {
                    areaPath.addLine(to: CGPoint(x: px, y: py))
                }
            }
            areaPath.addLine(to: CGPoint(x: self.padLeft + chartW, y: self.padTop + chartH))
            areaPath.closeSubpath()

            cg.saveGState()
            cg.addPath(areaPath)
            cg.clip()
            let leadColor = KavenResultsController.versionColor(leader.version)
            let colors = [leadColor.withAlphaComponent(0.18).cgColor, leadColor.withAlphaComponent(0.0).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
                cg.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0.0, y: self.padTop),
                    end: CGPoint(x: 0.0, y: self.padTop + chartH),
                    options: []
                )
            }
            cg.restoreGState()
        }

        // Version curves + 24h endpoint dots
        for vs in self.versions {
            let col = KavenResultsController.versionColor(vs.version)
            cg.setStrokeColor(col.cgColor)
            cg.setLineWidth(2.6)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            if vs.version == KavenAbTag.versionNeutral {
                cg.setLineDash(phase: 0.0, lengths: [6.0, 4.0])
            } else {
                cg.setLineDash(phase: 0.0, lengths: [])
            }
            let pts = vs.cumulative24h.count
            var lastPt = CGPoint.zero
            for (i, v) in vs.cumulative24h.enumerated() {
                let px = self.padLeft + chartW * (CGFloat(i) / CGFloat(max(1, pts - 1)))
                let py = self.padTop + chartH * (1.0 - CGFloat(v) / CGFloat(maxV))
                lastPt = CGPoint(x: px, y: py)
                if i == 0 {
                    cg.move(to: lastPt)
                } else {
                    cg.addLine(to: lastPt)
                }
            }
            cg.strokePath()
            cg.setLineDash(phase: 0.0, lengths: [])

            if self.animProgress > 0.92 && self.scrubIndex == nil {
                col.setFill()
                cg.fillEllipse(in: CGRect(x: lastPt.x - 4.0, y: lastPt.y - 4.0, width: 8.0, height: 8.0))
            }
        }
        cg.restoreGState()

        // Interactive scrub crosshair + glowing point markers
        if let idx = self.scrubIndex {
            let pts = max(2, self.versions.first?.cumulative24h.count ?? 13)
            let sx = self.padLeft + chartW * (CGFloat(idx) / CGFloat(pts - 1))
            cg.setStrokeColor(self.textColor.withAlphaComponent(0.35).cgColor)
            cg.setLineWidth(1.2)
            cg.setLineDash(phase: 0.0, lengths: [3.0, 3.0])
            cg.move(to: CGPoint(x: sx, y: self.padTop))
            cg.addLine(to: CGPoint(x: sx, y: self.padTop + chartH))
            cg.strokePath()
            cg.setLineDash(phase: 0.0, lengths: [])

            for vs in self.versions {
                let v = idx < vs.cumulative24h.count ? vs.cumulative24h[idx] : vs.totalVotes
                let sy = self.padTop + chartH * (1.0 - CGFloat(v) / CGFloat(maxV))
                let col = KavenResultsController.versionColor(vs.version)
                col.withAlphaComponent(0.28).setFill()
                cg.fillEllipse(in: CGRect(x: sx - 8.0, y: sy - 8.0, width: 16.0, height: 16.0))
                col.setFill()
                cg.fillEllipse(in: CGRect(x: sx - 4.2, y: sy - 4.2, width: 8.4, height: 8.4))
            }
        }

        // X axis labels
        let xLabels = ["0h", "6h", "12h", "18h", "24h"]
        for (i, label) in xLabels.enumerated() {
            let ns = label as NSString
            let sz = ns.size(withAttributes: attrs)
            let lx = self.padLeft + chartW * (CGFloat(i) / 4.0)
            let x: CGFloat
            if i == 0 {
                x = lx
            } else if i == xLabels.count - 1 {
                x = lx - sz.width
            } else {
                x = lx - sz.width * 0.5
            }
            ns.draw(at: CGPoint(x: x, y: rect.height - sz.height - 2.0), withAttributes: attrs)
        }
    }
}
