import Foundation
import UIKit
import Display
import AsyncDisplayKit
import AccountContext
import TelegramCore
import TelegramPresentationData
import SwiftSignalKit
import PhotoResources
import UndoUI
import AppBundle
import KavenAbPolls

/// Kaven A/B polls (KAVEN.md): native modal sheet letting a channel owner preview every version
/// (A, B, optional Neutral) and every question as readers will see it — including picture blur reveal
/// and video play-to-end lock — before posting.
final class KavenPollPreviewController: ViewController {
    enum Mode: Int {
        case wording = 0
        case picture = 1
        case video = 2
    }

    private let context: AccountContext
    private let presentationData: PresentationData
    private let channelTitle: String
    private let mode: Mode
    private let poll: ComposedPoll
    private let onPost: () -> Void

    private var previewNode: KavenPollPreviewNode {
        return self.displayNode as! KavenPollPreviewNode
    }

    init(
        context: AccountContext,
        presentationData: PresentationData,
        channelTitle: String,
        mode: Mode,
        poll: ComposedPoll,
        onPost: @escaping () -> Void
    ) {
        self.context = context
        self.presentationData = presentationData
        self.channelTitle = channelTitle
        self.mode = mode
        self.poll = poll
        self.onPost = onPost

        super.init(navigationBarPresentationData: nil)
        self.statusBar.statusBarStyle = .Ignore
        self.blocksBackgroundWhenInOverlay = true
    }

    required init(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadDisplayNode() {
        self.displayNode = KavenPollPreviewNode(
            context: self.context,
            presentationData: self.presentationData,
            channelTitle: self.channelTitle,
            mode: self.mode,
            poll: self.poll,
            dismiss: { [weak self] in
                self?.animateOut(completion: nil)
            },
            post: { [weak self] in
                self?.animateOut(completion: {
                    self?.onPost()
                })
            },
            showHint: { [weak self] text in
                guard let self else { return }
                let toast = UndoOverlayController(
                    presentationData: self.presentationData,
                    content: .info(title: nil, text: text, timeout: nil, customUndoText: nil),
                    position: .bottom,
                    action: { _ in return false }
                )
                self.present(toast, in: .current)
            }
        )
        self.displayNodeDidLoad()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.previewNode.animateIn()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.previewNode.updateLayout(layout: layout, transition: transition)
    }

    private func animateOut(completion: (() -> Void)?) {
        self.previewNode.animateOut { [weak self] in
            self?.dismiss()
            completion?()
        }
    }
}

private final class KavenPollPreviewNode: ASDisplayNode {
    private let context: AccountContext
    private let presentationData: PresentationData
    private let channelTitle: String
    private let mode: KavenPollPreviewController.Mode
    private let allPolls: [ComposedPoll]
    private let questionCount: Int
    private let versionCount: Int
    private let dismissAction: () -> Void
    private let postAction: () -> Void
    private let showHint: (String) -> Void

    private var selectedVersion: Int = 0
    private var selectedQuestion: Int = 0
    private var mediaUnlocked: Bool = false
    private var selectedAnswers = Set<Int>()
    private var currentLayout: ContainerViewLayout?
    private var appliedMedia: AnyMediaReference?

    private let dimView = UIView()
    private let sheetView = UIView()
    private let headerLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let scrollView = UIScrollView()
    private let versionControl: UISegmentedControl
    private var questionButtons: [UIButton] = []
    private let chatSurface = UIView()
    private let bubbleView = UIView()
    private let channelLabel = UILabel()
    private let mediaContainer = UIView()
    private let mediaImageNode = TransformImageNode()
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let mediaDimView = UIView()
    private let mediaPill = UILabel()
    private let videoPlayWrap = UIView()
    private let videoPlayIcon = UIImageView()
    private let videoBadge = UILabel()
    private let questionLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let answersStack = UIStackView()
    private let cardFooterLabel = UILabel()
    private let infoNoteLabel = UILabel()
    private let postButton = UIButton(type: .system)

    init(
        context: AccountContext,
        presentationData: PresentationData,
        channelTitle: String,
        mode: KavenPollPreviewController.Mode,
        poll: ComposedPoll,
        dismiss: @escaping () -> Void,
        post: @escaping () -> Void,
        showHint: @escaping (String) -> Void
    ) {
        self.context = context
        self.presentationData = presentationData
        self.channelTitle = channelTitle
        self.mode = mode
        self.allPolls = [poll] + poll.kavenVersions
        self.questionCount = max(1, poll.kavenQuestionCount)
        self.versionCount = max(2, poll.kavenVersionCount)
        self.dismissAction = dismiss
        self.postAction = post
        self.showHint = showHint

        var titles = [KavenAbStrings.previewVersionA, KavenAbStrings.previewVersionB]
        if self.versionCount >= 3 {
            titles.append(KavenAbStrings.previewNeutral)
        }
        self.versionControl = UISegmentedControl(items: titles)

        super.init()
        self.backgroundColor = .clear

        let theme = presentationData.theme
        let isDark = theme.overallDarkAppearance
        let isRtl = KavenAbStrings.isHebrew
        let semantic: UISemanticContentAttribute = isRtl ? .forceRightToLeft : .forceLeftToRight

        self.dimView.backgroundColor = UIColor(white: 0.0, alpha: 0.45)
        self.dimView.alpha = 0.0
        let dimTap = UITapGestureRecognizer(target: self, action: #selector(self.dimTapped))
        self.dimView.addGestureRecognizer(dimTap)
        self.view.addSubview(self.dimView)

        self.sheetView.semanticContentAttribute = semantic
        self.sheetView.backgroundColor = theme.list.blocksBackgroundColor
        self.sheetView.layer.cornerRadius = 22.0
        self.sheetView.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        self.sheetView.clipsToBounds = true
        self.view.addSubview(self.sheetView)

        self.headerLabel.text = KavenAbStrings.previewTitle
        self.headerLabel.font = Font.semibold(19.0)
        self.headerLabel.textColor = theme.list.itemPrimaryTextColor
        self.headerLabel.textAlignment = isRtl ? .right : .left
        self.sheetView.addSubview(self.headerLabel)

        self.closeButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        self.closeButton.tintColor = theme.list.itemSecondaryTextColor
        self.closeButton.accessibilityLabel = presentationData.strings.Common_Close
        self.closeButton.addTarget(self, action: #selector(self.closePressed), for: .touchUpInside)
        self.sheetView.addSubview(self.closeButton)

        self.scrollView.semanticContentAttribute = semantic
        self.scrollView.showsVerticalScrollIndicator = false
        self.sheetView.addSubview(self.scrollView)

        self.versionControl.semanticContentAttribute = semantic
        self.versionControl.selectedSegmentIndex = 0
        self.versionControl.addTarget(self, action: #selector(self.versionChanged), for: .valueChanged)
        self.scrollView.addSubview(self.versionControl)

        if self.questionCount > 1 {
            for q in 0 ..< self.questionCount {
                let btn = UIButton(type: .system)
                btn.tag = q
                var config = UIButton.Configuration.plain()
                config.contentInsets = NSDirectionalEdgeInsets(top: 6.0, leading: 12.0, bottom: 6.0, trailing: 12.0)
                config.title = KavenAbStrings.questionNum(q + 1)
                btn.configuration = config
                btn.titleLabel?.font = Font.medium(13.0)
                btn.layer.cornerRadius = 14.0
                btn.clipsToBounds = true
                btn.addTarget(self, action: #selector(self.questionTapped(_:)), for: .touchUpInside)
                self.questionButtons.append(btn)
                self.scrollView.addSubview(btn)
            }
        }

        self.chatSurface.backgroundColor = isDark ? UIColor(rgb: 0x151E27) : UIColor(rgb: 0xE3EFDA)
        self.chatSurface.layer.cornerRadius = 16.0
        self.scrollView.addSubview(self.chatSurface)

        self.bubbleView.semanticContentAttribute = semantic
        self.bubbleView.backgroundColor = theme.list.itemBlocksBackgroundColor
        self.bubbleView.layer.cornerRadius = 14.0
        self.chatSurface.addSubview(self.bubbleView)

        self.channelLabel.text = channelTitle.isEmpty ? "Kaven" : channelTitle
        self.channelLabel.font = Font.semibold(14.0)
        self.channelLabel.textColor = theme.list.itemAccentColor
        self.channelLabel.textAlignment = isRtl ? .right : .left
        self.bubbleView.addSubview(self.channelLabel)

        self.mediaContainer.backgroundColor = isDark ? UIColor(rgb: 0x222E3A) : UIColor(rgb: 0xE8ECEF)
        self.mediaContainer.layer.cornerRadius = 10.0
        self.mediaContainer.clipsToBounds = true
        let mediaTap = UITapGestureRecognizer(target: self, action: #selector(self.mediaTapped))
        self.mediaContainer.addGestureRecognizer(mediaTap)
        self.mediaContainer.isUserInteractionEnabled = true
        self.bubbleView.addSubview(self.mediaContainer)

        self.mediaImageNode.isUserInteractionEnabled = false
        self.mediaContainer.addSubview(self.mediaImageNode.view)

        self.blurView.isUserInteractionEnabled = false
        self.mediaContainer.addSubview(self.blurView)

        self.mediaDimView.backgroundColor = UIColor(white: 0.0, alpha: 0.25)
        self.mediaDimView.isUserInteractionEnabled = false
        self.mediaContainer.addSubview(self.mediaDimView)

        self.videoPlayWrap.backgroundColor = UIColor(white: 0.0, alpha: 0.55)
        self.videoPlayWrap.layer.cornerRadius = 26.0
        self.videoPlayWrap.isUserInteractionEnabled = false
        self.mediaContainer.addSubview(self.videoPlayWrap)

        self.videoPlayIcon.image = UIImage(bundleImageName: "Media Gallery/PlayButton")?.withRenderingMode(.alwaysTemplate)
        self.videoPlayIcon.tintColor = .white
        self.videoPlayIcon.contentMode = .scaleAspectFit
        self.videoPlayWrap.addSubview(self.videoPlayIcon)

        self.videoBadge.font = Font.semibold(12.0)
        self.videoBadge.textColor = .white
        self.videoBadge.textAlignment = .center
        self.videoBadge.layer.cornerRadius = 10.0
        self.videoBadge.clipsToBounds = true
        self.mediaContainer.addSubview(self.videoBadge)

        self.mediaPill.font = Font.semibold(14.0)
        self.mediaPill.textColor = .white
        self.mediaPill.textAlignment = .center
        self.mediaPill.backgroundColor = UIColor(white: 0.0, alpha: 0.65)
        self.mediaPill.layer.cornerRadius = 17.0
        self.mediaPill.clipsToBounds = true
        self.mediaContainer.addSubview(self.mediaPill)

        self.questionLabel.font = Font.semibold(16.0)
        self.questionLabel.textColor = theme.list.itemPrimaryTextColor
        self.questionLabel.numberOfLines = 0
        self.questionLabel.textAlignment = isRtl ? .right : .left
        self.bubbleView.addSubview(self.questionLabel)

        self.subtitleLabel.font = Font.regular(13.0)
        self.subtitleLabel.textColor = theme.list.itemSecondaryTextColor
        self.subtitleLabel.numberOfLines = 1
        self.subtitleLabel.textAlignment = isRtl ? .right : .left
        self.bubbleView.addSubview(self.subtitleLabel)

        self.answersStack.semanticContentAttribute = semantic
        self.answersStack.axis = .vertical
        self.answersStack.spacing = 2.0
        self.bubbleView.addSubview(self.answersStack)

        self.cardFooterLabel.font = Font.regular(12.0)
        self.cardFooterLabel.textColor = theme.list.itemSecondaryTextColor
        self.cardFooterLabel.textAlignment = .center
        self.cardFooterLabel.numberOfLines = 0
        self.bubbleView.addSubview(self.cardFooterLabel)

        let postTitle = KavenAbStrings.previewPost(questionCount: self.questionCount, versionCount: self.versionCount)
        self.postButton.setTitle(postTitle, for: .normal)
        self.postButton.titleLabel?.font = Font.semibold(16.0)
        self.postButton.setTitleColor(theme.list.itemCheckColors.foregroundColor, for: .normal)
        self.postButton.backgroundColor = theme.list.itemCheckColors.fillColor
        self.postButton.layer.cornerRadius = 13.0
        self.postButton.addTarget(self, action: #selector(self.postPressed), for: .touchUpInside)
        self.sheetView.addSubview(self.postButton)

        self.refreshContent()
    }

    private func currentPoll() -> ComposedPoll {
        let index = self.selectedQuestion * self.versionCount + self.selectedVersion
        if index >= 0 && index < self.allPolls.count {
            return self.allPolls[index]
        }
        return self.allPolls[0]
    }

    private func isMediaLockedNow() -> Bool {
        return self.selectedQuestion == 0 && self.mode != .wording && !self.mediaUnlocked
    }

    @objc private func dimTapped() {
        self.dismissAction()
    }

    @objc private func closePressed() {
        self.dismissAction()
    }

    @objc private func postPressed() {
        self.postAction()
    }

    @objc private func versionChanged() {
        self.selectedVersion = self.versionControl.selectedSegmentIndex
        self.mediaUnlocked = false
        self.selectedAnswers.removeAll()
        self.refreshContent()
        if let layout = self.currentLayout {
            self.updateLayout(layout: layout, transition: .immediate)
        }
    }

    @objc private func questionTapped(_ sender: UIButton) {
        self.selectedQuestion = sender.tag
        self.mediaUnlocked = false
        self.selectedAnswers.removeAll()
        self.refreshContent()
        if let layout = self.currentLayout {
            self.updateLayout(layout: layout, transition: .immediate)
        }
    }

    @objc private func mediaTapped() {
        self.mediaUnlocked = !self.mediaUnlocked
        UIView.animate(withDuration: 0.22) {
            self.updateMediaOverlayState()
        }
        self.rebuildAnswers()
    }

    private func refreshContent() {
        let theme = self.presentationData.theme
        let activePoll = self.currentPoll()

        for btn in self.questionButtons {
            let sel = btn.tag == self.selectedQuestion
            btn.backgroundColor = sel ? theme.list.itemCheckColors.fillColor : theme.list.itemPrimaryTextColor.withAlphaComponent(0.08)
            var config = btn.configuration ?? UIButton.Configuration.plain()
            config.baseForegroundColor = sel ? theme.list.itemCheckColors.foregroundColor : theme.list.itemPrimaryTextColor
            btn.configuration = config
        }

        self.questionLabel.text = activePoll.text.string
        if self.questionCount > 1 {
            self.subtitleLabel.text = "\(KavenAbStrings.pollWithVersions) · \(KavenAbStrings.questionOf(self.selectedQuestion + 1, total: self.questionCount))"
        } else {
            self.subtitleLabel.text = KavenAbStrings.pollWithVersions
        }

        var footerParts: [String] = []
        if activePoll.hideResultsUntilClose {
            footerParts.append(KavenAbStrings.previewResultsHidden)
        }
        if let timeout = activePoll.deadlineTimeout, timeout > 0 {
            let hours = Int(timeout) / 3600
            footerParts.append(hours >= 24 ? "\(hours / 24)d" : "\(hours)h")
        }
        footerParts.append(KavenAbStrings.anonymousTitle)
        self.cardFooterLabel.text = footerParts.joined(separator: " · ")

        self.updateMediaContent(media: self.selectedQuestion == 0 ? activePoll.media : nil)
        self.updateMediaOverlayState()
        self.rebuildAnswers()
    }

    private func updateMediaContent(media: AnyMediaReference?) {
        guard let media, self.mode != .wording else {
            self.mediaContainer.isHidden = true
            self.appliedMedia = nil
            return
        }
        self.mediaContainer.isHidden = false
        let mediaChanged = self.appliedMedia != media
        self.appliedMedia = media

        if mediaChanged {
            if let photoReference = media.concrete(TelegramMediaImage.self) {
                self.mediaImageNode.setSignal(chatMessagePhoto(postbox: self.context.account.postbox, userLocation: .other, photoReference: photoReference))
            } else if let fileReference = media.concrete(TelegramMediaFile.self) {
                self.mediaImageNode.setSignal(chatMessageVideo(postbox: self.context.account.postbox, userLocation: .other, videoReference: fileReference))
            }
        }
    }

    private func updateMediaOverlayState() {
        guard !self.mediaContainer.isHidden else { return }
        switch self.mode {
        case .wording:
            break
        case .picture:
            self.videoPlayWrap.isHidden = true
            self.videoBadge.isHidden = true
            self.blurView.isHidden = false
            self.blurView.alpha = self.mediaUnlocked ? 0.0 : 1.0
            self.mediaDimView.alpha = self.mediaUnlocked ? 0.0 : 0.25
            self.mediaPill.isHidden = false
            self.mediaPill.text = KavenAbStrings.revealHint
            self.mediaPill.alpha = self.mediaUnlocked ? 0.0 : 1.0
        case .video:
            self.blurView.isHidden = true
            self.mediaPill.isHidden = true
            self.mediaDimView.alpha = self.mediaUnlocked ? 0.0 : 0.25
            self.videoPlayWrap.isHidden = false
            self.videoBadge.isHidden = false
            if self.mediaUnlocked {
                self.videoBadge.text = KavenAbStrings.previewWatched
                self.videoBadge.backgroundColor = UIColor(rgb: 0x1E8E3E, alpha: 0.9)
            } else {
                var badgeText = KavenAbStrings.watchHint
                if let file = self.appliedMedia?.media as? TelegramMediaFile, let duration = file.duration, duration > 0 {
                    let secs = Int(duration)
                    badgeText = String(format: "%d:%02d · %@", secs / 60, secs % 60, KavenAbStrings.watchHint)
                }
                self.videoBadge.text = badgeText
                self.videoBadge.backgroundColor = UIColor(white: 0.0, alpha: 0.68)
            }
        }
    }

    private func rebuildAnswers() {
        for sub in self.answersStack.arrangedSubviews {
            self.answersStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        let theme = self.presentationData.theme
        let activePoll = self.currentPoll()
        let locked = self.isMediaLockedNow()
        let isMultiple: Bool
        if case let .poll(multiple) = activePoll.kind {
            isMultiple = multiple
        } else {
            isMultiple = false
        }

        for (idx, opt) in activePoll.options.enumerated() {
            let checked = self.selectedAnswers.contains(idx)
            let row = UIButton(type: .custom)
            row.tag = idx
            row.alpha = locked ? 0.55 : 1.0
            row.semanticContentAttribute = KavenAbStrings.isHebrew ? .forceRightToLeft : .forceLeftToRight
            row.contentHorizontalAlignment = .leading
            row.addTarget(self, action: #selector(self.answerTapped(_:)), for: .touchUpInside)

            let iconName: String
            if isMultiple {
                iconName = checked ? "checkmark.square.fill" : "square"
            } else {
                iconName = checked ? "checkmark.circle.fill" : "circle"
            }
            var config = UIButton.Configuration.plain()
            config.contentInsets = NSDirectionalEdgeInsets(top: 8.0, leading: 2.0, bottom: 8.0, trailing: 2.0)
            config.imagePadding = 10.0
            config.image = UIImage(systemName: iconName)?.withTintColor(checked ? theme.list.itemCheckColors.fillColor : theme.list.itemSecondaryTextColor, renderingMode: .alwaysOriginal)
            var titleAttr = AttributedString(opt.text)
            titleAttr.font = Font.regular(15.0)
            titleAttr.foregroundColor = theme.list.itemPrimaryTextColor
            config.attributedTitle = titleAttr
            row.configuration = config
            self.answersStack.addArrangedSubview(row)
        }
    }

    @objc private func answerTapped(_ sender: UIButton) {
        if self.isMediaLockedNow() {
            self.showHint(self.mode == .picture ? KavenAbStrings.revealFirst : KavenAbStrings.watchFirst)
            return
        }
        let idx = sender.tag
        let activePoll = self.currentPoll()
        let isMultiple: Bool
        if case let .poll(multiple) = activePoll.kind {
            isMultiple = multiple
        } else {
            isMultiple = false
        }
        if isMultiple {
            if self.selectedAnswers.contains(idx) {
                self.selectedAnswers.remove(idx)
            } else {
                self.selectedAnswers.insert(idx)
            }
        } else {
            self.selectedAnswers = [idx]
        }
        self.rebuildAnswers()
    }

    func updateLayout(layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        self.currentLayout = layout
        let size = layout.size
        self.dimView.frame = CGRect(origin: .zero, size: size)

        let sheetWidth = min(size.width, 460.0)
        let maxSheetHeight = size.height - layout.safeInsets.top - 36.0
        let contentWidth = sheetWidth - 32.0
        let bubbleInnerWidth = contentWidth - 24.0 - 28.0

        // Measure inner content height
        var y: CGFloat = 8.0
        self.versionControl.frame = CGRect(x: 16.0, y: y, width: contentWidth, height: 34.0)
        y += 34.0 + 12.0

        let isRtl = KavenAbStrings.isHebrew
        if !self.questionButtons.isEmpty {
            let qHeight: CGFloat = 30.0
            if isRtl {
                var qx: CGFloat = sheetWidth - 16.0
                for btn in self.questionButtons {
                    let w = btn.sizeThatFits(CGSize(width: contentWidth, height: qHeight)).width
                    qx -= w
                    btn.frame = CGRect(x: qx, y: y, width: w, height: qHeight)
                    qx -= 8.0
                }
            } else {
                var qx: CGFloat = 16.0
                for btn in self.questionButtons {
                    let w = btn.sizeThatFits(CGSize(width: contentWidth, height: qHeight)).width
                    btn.frame = CGRect(x: qx, y: y, width: w, height: qHeight)
                    qx += w + 8.0
                }
            }
            y += qHeight + 12.0
        }

        // Layout inside bubble
        var by: CGFloat = 12.0
        let channelSize = self.channelLabel.sizeThatFits(CGSize(width: bubbleInnerWidth, height: 40.0))
        self.channelLabel.frame = CGRect(x: 14.0, y: by, width: bubbleInnerWidth, height: channelSize.height)
        by += channelSize.height + 8.0

        if !self.mediaContainer.isHidden {
            let mediaHeight: CGFloat = 190.0
            let mediaSize = CGSize(width: bubbleInnerWidth, height: mediaHeight)
            self.mediaContainer.frame = CGRect(x: 14.0, y: by, width: mediaSize.width, height: mediaSize.height)
            self.mediaImageNode.frame = CGRect(origin: .zero, size: mediaSize)
            self.blurView.frame = CGRect(origin: .zero, size: mediaSize)
            self.mediaDimView.frame = CGRect(origin: .zero, size: mediaSize)

            var imgSize = mediaSize
            if let image = self.appliedMedia?.media as? TelegramMediaImage, let largest = largestImageRepresentation(image.representations) {
                imgSize = largest.dimensions.cgSize.aspectFilled(mediaSize)
            } else if let file = self.appliedMedia?.media as? TelegramMediaFile, let dims = file.dimensions {
                imgSize = dims.cgSize.aspectFilled(mediaSize)
            }
            let makeLayout = self.mediaImageNode.asyncLayout()
            let emptyColor = self.presentationData.theme.list.mediaPlaceholderColor
            Queue.concurrentDefaultQueue().async {
                let apply = makeLayout(TransformImageArguments(corners: ImageCorners(radius: 10.0), imageSize: imgSize, boundingSize: mediaSize, intrinsicInsets: UIEdgeInsets(), emptyColor: emptyColor))
                Queue.mainQueue().async {
                    apply()
                }
            }

            let pillSize = self.mediaPill.sizeThatFits(CGSize(width: mediaSize.width - 24.0, height: 40.0))
            let pillW = min(mediaSize.width - 24.0, pillSize.width + 28.0)
            self.mediaPill.frame = CGRect(x: floor((mediaSize.width - pillW) * 0.5), y: floor((mediaSize.height - 34.0) * 0.5), width: pillW, height: 34.0)

            self.videoPlayWrap.frame = CGRect(x: floor((mediaSize.width - 52.0) * 0.5), y: floor((mediaSize.height - 52.0) * 0.5), width: 52.0, height: 52.0)
            self.videoPlayIcon.frame = CGRect(x: 14.0, y: 14.0, width: 24.0, height: 24.0)

            let badgeSize = self.videoBadge.sizeThatFits(CGSize(width: mediaSize.width - 20.0, height: 24.0))
            let badgeW = min(mediaSize.width - 20.0, badgeSize.width + 18.0)
            self.videoBadge.frame = CGRect(x: isRtl ? (mediaSize.width - badgeW - 10.0) : 10.0, y: 10.0, width: badgeW, height: 24.0)

            by += mediaHeight + 10.0
        }

        let qSize = self.questionLabel.sizeThatFits(CGSize(width: bubbleInnerWidth, height: 400.0))
        self.questionLabel.frame = CGRect(x: 14.0, y: by, width: bubbleInnerWidth, height: qSize.height)
        by += qSize.height + 3.0

        let subSize = self.subtitleLabel.sizeThatFits(CGSize(width: bubbleInnerWidth, height: 30.0))
        self.subtitleLabel.frame = CGRect(x: 14.0, y: by, width: bubbleInnerWidth, height: subSize.height)
        by += subSize.height + 8.0

        let answersSize = self.answersStack.systemLayoutSizeFitting(CGSize(width: bubbleInnerWidth, height: UIView.layoutFittingCompressedSize.height), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        self.answersStack.frame = CGRect(x: 14.0, y: by, width: bubbleInnerWidth, height: answersSize.height)
        by += answersSize.height + 8.0

        let footerSize = self.cardFooterLabel.sizeThatFits(CGSize(width: bubbleInnerWidth, height: 60.0))
        self.cardFooterLabel.frame = CGRect(x: 14.0, y: by, width: bubbleInnerWidth, height: footerSize.height)
        by += footerSize.height + 12.0

        let bubbleWidth = contentWidth - 24.0
        self.bubbleView.frame = CGRect(x: 12.0, y: 14.0, width: bubbleWidth, height: by)
        self.chatSurface.frame = CGRect(x: 16.0, y: y, width: contentWidth, height: by + 28.0)
        y += by + 28.0 + 16.0

        self.scrollView.contentSize = CGSize(width: sheetWidth, height: y)

        let headerHeight: CGFloat = 56.0
        let bottomPadding = max(layout.intrinsicInsets.bottom, 16.0)
        let buttonAreaHeight: CGFloat = 50.0 + 12.0 + bottomPadding
        let desiredHeight = headerHeight + y + buttonAreaHeight
        let sheetHeight = min(maxSheetHeight, desiredHeight)
        let sheetX = floor((size.width - sheetWidth) * 0.5)

        let targetFrame = CGRect(x: sheetX, y: size.height - sheetHeight, width: sheetWidth, height: sheetHeight)
        transition.updateFrame(view: self.sheetView, frame: targetFrame)

        if isRtl {
            self.headerLabel.frame = CGRect(x: 56.0, y: 16.0, width: sheetWidth - 76.0, height: 26.0)
            self.closeButton.frame = CGRect(x: 14.0, y: 13.0, width: 32.0, height: 32.0)
        } else {
            self.headerLabel.frame = CGRect(x: 20.0, y: 16.0, width: sheetWidth - 76.0, height: 26.0)
            self.closeButton.frame = CGRect(x: sheetWidth - 46.0, y: 13.0, width: 32.0, height: 32.0)
        }
        self.scrollView.frame = CGRect(x: 0.0, y: headerHeight, width: sheetWidth, height: sheetHeight - headerHeight - buttonAreaHeight)
        self.postButton.frame = CGRect(x: 16.0, y: sheetHeight - bottomPadding - 50.0, width: contentWidth, height: 50.0)
    }

    func animateIn() {
        self.sheetView.transform = CGAffineTransform(translationX: 0.0, y: self.sheetView.bounds.height)
        UIView.animate(withDuration: 0.32, delay: 0.0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0.0, options: [.curveEaseOut]) {
            self.dimView.alpha = 1.0
            self.sheetView.transform = .identity
        }
    }

    func animateOut(completion: @escaping () -> Void) {
        UIView.animate(withDuration: 0.22, animations: {
            self.dimView.alpha = 0.0
            self.sheetView.transform = CGAffineTransform(translationX: 0.0, y: self.sheetView.bounds.height)
        }, completion: { _ in
            completion()
        })
    }
}
