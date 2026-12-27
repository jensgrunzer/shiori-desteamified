// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import ArtemisKit
import UIKit

/// Native `UITableView` overlay replacing discrete 3-slot backlog paging with true pixel-by-pixel
/// smooth scrolling, using only the game's own `bg` backdrop, `slider_bg` + `spin` scrollbar,
/// scroll arrows, `bt_ret`, voice/jump icons, and `ArtemisTextRenderer` typography (no custom UI boxes).
final class ArtemisBacklogOverlayView: UIView, UITableViewDataSource, UITableViewDelegate, UIScrollViewDelegate {
    private typealias RenderedText = (image: UIImage, size: CGSize)

    private let snapshot: ArtemisPlayer.BacklogSnapshot
    private weak var player: ArtemisPlayer?
    private let textScale: Double
    private let onClose: () -> Void
    private let onJump: (Int) -> Void

    private let stageContainer = UIView()
    private let tableContainer = UIView()
    private let tableFadeMask = CAGradientLayer()
    private let tableView = UITableView(frame: .zero, style: .plain)

    // Thematic game scrollbar + buttons
    private let sliderTrackView = UIImageView()
    private let sliderThumbView = UIImageView()
    private let sliderTouchView = UIView()
    private var scrollArrowButtons: [(button: IconButton, control: ArtemisPlayer.BacklogControl)] = []
    private let closeButton = IconButton()

    private var stageScale: CGFloat = 1
    private var pixelScale: CGFloat = 2
    private let voiceImage: UIImage?
    private let jumpImage: UIImage?

    private var nameCache: [Int: RenderedText] = [:]
    private var bodyCache: [Int: RenderedText] = [:]
    private var subCache: [Int: RenderedText] = [:]
    private var sizeCache: [Int: (nameH: CGFloat, bodyH: CGFloat, subH: CGFloat)] = [:]
    private var rowHeightCache: [Int: CGFloat] = [:]
    private var cachedStageScale: CGFloat = 0
    private static let maxCachedBitmaps = 64

    private var stageW: CGFloat { max(1, snapshot.stageSize.width) }
    private var stageH: CGFloat { max(1, snapshot.stageSize.height) }

    /// Right boundary before any right-hand scrollbar / close buttons (in stage px).
    private var rightGutterStage: CGFloat {
        var limit = stageW - 24
        if let s = snapshot.slider, s.rect.minX > 0 { limit = min(limit, s.rect.minX - 18) }
        if let c = snapshot.closeButton, c.rect.minX > 0 { limit = min(limit, c.rect.minX - 18) }
        for b in snapshot.scrollButtons where b.rect.minX > 0 { limit = min(limit, b.rect.minX - 18) }
        return max(snapshot.cardRect.maxX + 16, limit)
    }
    private var viewportTop: CGFloat { stageH * (128.0 / 1080.0) }
    private var viewportBottom: CGFloat { stageH * (1.0 - 128.0 / 1080.0) }
    private var bodyWidthStage: Double { max(200, snapshot.textFont.width) }
    private var nameWidthStage: Double { max(200, snapshot.nameFont.width) }

    private func scaledFont(_ raw: ArtemisMessages.Font, isName: Bool = false) -> ArtemisMessages.Font {
        let s = isName ? min(textScale, 1.25) : textScale
        guard abs(s - 1.0) > 0.005 else { return raw }
        var spec = raw
        spec.size *= s
        spec.rubySize *= s
        spec.outlineWidth *= s
        spec.shadowDistance *= s
        spec.kerning *= s
        spec.lineSpacing *= s
        spec.spaceTop *= s
        spec.spaceBottom *= s
        return spec
    }

    init(snapshot: ArtemisPlayer.BacklogSnapshot, player: ArtemisPlayer,
         textScale: Double = 1.0,
         onClose: @escaping () -> Void, onJump: @escaping (Int) -> Void) {
        self.snapshot = snapshot
        self.player = player
        self.textScale = max(0.75, min(2.20, textScale))
        self.onClose = onClose
        self.onJump = onJump
        self.voiceImage = snapshot.voiceIcon.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
        self.jumpImage = snapshot.jumpIcon.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
        super.init(frame: .zero)

        backgroundColor = .clear
        stageContainer.backgroundColor = .clear
        stageContainer.clipsToBounds = true
        addSubview(stageContainer)

        tableContainer.backgroundColor = .clear
        tableFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor,
        ]
        tableFadeMask.locations = [0.0, 0.032, 0.968, 1.0]
        tableContainer.layer.mask = tableFadeMask
        stageContainer.addSubview(tableContainer)

        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = (snapshot.slider == nil)
        tableView.indicatorStyle = .black
        tableView.bounces = true
        tableView.alwaysBounceVertical = true
        tableView.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.estimatedRowHeight = 0
        tableView.register(BacklogCell.self, forCellReuseIdentifier: BacklogCell.reuseID)
        tableContainer.addSubview(tableView)

        if let slider = snapshot.slider {
            sliderTrackView.image = slider.asset.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
            sliderTrackView.contentMode = .scaleToFill
            stageContainer.addSubview(sliderTrackView)

            sliderThumbView.image = slider.thumbAsset.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
            sliderThumbView.contentMode = .scaleAspectFit
            stageContainer.addSubview(sliderThumbView)

            sliderTouchView.backgroundColor = .clear
            let scrubPan = UIPanGestureRecognizer(target: self, action: #selector(scrubbed(_:)))
            let scrubTap = UITapGestureRecognizer(target: self, action: #selector(scrubTapped(_:)))
            sliderTouchView.addGestureRecognizer(scrubPan)
            sliderTouchView.addGestureRecognizer(scrubTap)
            stageContainer.addSubview(sliderTouchView)
        }

        for ctrl in snapshot.scrollButtons {
            let btn = IconButton()
            btn.iconView.image = ctrl.asset.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
            btn.tag = ctrl.delta
            btn.addTarget(self, action: #selector(scrollButtonTapped(_:)), for: .touchUpInside)
            stageContainer.addSubview(btn)
            scrollArrowButtons.append((btn, ctrl))
        }

        if let closeCG = snapshot.closeButton?.asset.flatMap({ player.stageImage($0) }) {
            closeButton.iconView.image = UIImage(cgImage: closeCG)
        } else {
            closeButton.iconView.image = UIImage(systemName: "xmark.circle.fill")
            closeButton.iconView.tintColor = .darkGray
        }
        closeButton.accessibilityLabel = "Close Backlog"
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        stageContainer.addSubview(closeButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateLayout(stageFrame: CGRect, stageScale: CGFloat, displayScale: CGFloat) {
        self.stageScale = max(0.01, stageScale)
        self.pixelScale = max(1, displayScale)
        if abs(self.stageScale - cachedStageScale) > 0.005 {
            cachedStageScale = self.stageScale
            rowHeightCache.removeAll()
        }
        let s = self.stageScale
        stageContainer.frame = stageFrame

        tableContainer.frame = CGRect(
            x: 0,
            y: viewportTop * s,
            width: rightGutterStage * s,
            height: (viewportBottom - viewportTop) * s
        )
        tableFadeMask.frame = tableContainer.bounds
        tableView.frame = tableContainer.bounds

        if let slider = snapshot.slider {
            sliderTrackView.frame = CGRect(
                x: slider.rect.minX * s, y: slider.rect.minY * s,
                width: slider.rect.width * s, height: slider.rect.height * s
            )
            let hitW = max(44, slider.rect.width * s)
            sliderTouchView.frame = CGRect(
                x: sliderTrackView.frame.midX - hitW / 2,
                y: sliderTrackView.frame.minY - 8,
                width: hitW,
                height: sliderTrackView.frame.height + 16
            )
            updateSliderThumb()
        }

        for (btn, ctrl) in scrollArrowButtons {
            let iconW = max(14, ctrl.rect.width * s)
            let iconH = max(14, ctrl.rect.height * s)
            let hitW = max(40, iconW + 14)
            let hitH = max(36, iconH + 10)
            btn.frame = CGRect(x: ctrl.rect.midX * s - hitW / 2, y: ctrl.rect.midY * s - hitH / 2, width: hitW, height: hitH)
            btn.iconSize = CGSize(width: iconW, height: iconH)
        }

        let closeRect = (snapshot.closeButton?.rect.width ?? 0) > 0
            ? snapshot.closeButton!.rect
            : CGRect(x: 1865, y: 1029, width: 35, height: 33)
        let hit = max(44, 48 * s)
        let cx = closeRect.midX * s, cy = closeRect.midY * s
        let clampedX = min(stageContainer.bounds.width - hit / 2 - 4, max(hit / 2 + 4, cx))
        let clampedY = min(stageContainer.bounds.height - hit / 2 - 4, max(hit / 2 + 4, cy))
        closeButton.frame = CGRect(x: clampedX - hit / 2, y: clampedY - hit / 2, width: hit, height: hit)
        closeButton.iconSize = CGSize(width: max(18, closeRect.width * s), height: max(18, closeRect.height * s))
    }

    func scrollToBottom(animated: Bool) {
        layoutIfNeeded()
        tableView.reloadData()
        tableView.layoutIfNeeded()
        let last = snapshot.entries.count - 1
        guard last >= 0 else { return }
        tableView.scrollToRow(at: IndexPath(row: last, section: 0), at: .bottom, animated: animated)
        updateSliderThumb()
    }

    func scrollBy(fraction: CGFloat) {
        let delta = tableView.bounds.height * fraction
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let next = min(maxY, max(minY, tableView.contentOffset.y + delta))
        tableView.setContentOffset(CGPoint(x: 0, y: next), animated: true)
    }

    private func updateSliderThumb() {
        guard let slider = snapshot.slider else { return }
        let s = stageScale
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let range = maxY - minY
        let progress: CGFloat = range > 0.5 ? min(1, max(0, (tableView.contentOffset.y - minY) / range)) : 1
        let thumbW = max(10, slider.thumbSize.width * s)
        let thumbH = max(10, slider.thumbSize.height * s)
        let x = slider.rect.midX * s - thumbW / 2
        let y = (slider.rect.minY + progress * CGFloat(slider.travel)) * s
        sliderThumbView.frame = CGRect(x: x, y: y, width: thumbW, height: thumbH)
    }

    private func scrubToPoint(_ yInTrack: CGFloat) {
        guard let slider = snapshot.slider else { return }
        let thumbH = max(10, slider.thumbSize.height * stageScale)
        let travelPt = max(1, CGFloat(slider.travel) * stageScale)
        let progress = min(1, max(0, (yInTrack - sliderTrackView.frame.minY - thumbH / 2) / travelPt))
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let targetY = minY + progress * max(0, maxY - minY)
        tableView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateSliderThumb()
    }

    @objc private func scrubbed(_ recognizer: UIPanGestureRecognizer) {
        scrubToPoint(recognizer.location(in: stageContainer).y)
    }

    @objc private func scrubTapped(_ recognizer: UITapGestureRecognizer) {
        scrubToPoint(recognizer.location(in: stageContainer).y)
    }

    @objc private func scrollButtonTapped(_ sender: UIButton) {
        let delta = sender.tag
        let frac: CGFloat = abs(delta) >= 3 ? 0.8 : 0.25
        scrollBy(fraction: delta < 0 ? -frac : frac)
    }

    @objc private func closeTapped() { onClose() }

    // MARK: Rendering cache

    private var renderScale: Double { Double(stageScale * pixelScale) }
    private func trimCache(_ cache: inout [Int: RenderedText]) {
        if cache.count >= Self.maxCachedBitmaps { cache.removeAll(keepingCapacity: true) }
    }

    private func renderedName(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard let speaker = entry.speaker, !speaker.isEmpty, let player else { return nil }
        if let hit = nameCache[entry.index] { return hit }
        trimCache(&nameCache)
        let effNameFont = scaledFont(snapshot.nameFont, isName: true)
        guard let drawn = player.renderBacklogText(speaker, font: effNameFont, maxWidth: nameWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        nameCache[entry.index] = result
        return result
    }

    private func renderedBody(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard !entry.text.isEmpty, let player else { return nil }
        if let hit = bodyCache[entry.index] { return hit }
        trimCache(&bodyCache)
        let effBodyFont = scaledFont(snapshot.textFont)
        guard let drawn = player.renderBacklogText(entry.text, font: effBodyFont, maxWidth: bodyWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        bodyCache[entry.index] = result
        return result
    }

    private func renderedSub(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard let sub = entry.subText, !sub.isEmpty, let subFont = snapshot.subFont, let player else { return nil }
        if let hit = subCache[entry.index] { return hit }
        trimCache(&subCache)
        guard let drawn = player.renderBacklogText(sub, font: scaledFont(subFont), maxWidth: bodyWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        subCache[entry.index] = result
        return result
    }

    private func metrics(for entry: ArtemisPlayer.BacklogEntry) -> (nameH: CGFloat, bodyH: CGFloat, subH: CGFloat, bodyTop: CGFloat, totalH: CGFloat) {
        let sizes: (nameH: CGFloat, bodyH: CGFloat, subH: CGFloat)
        if let cached = sizeCache[entry.index] {
            sizes = cached
        } else if let player {
            let nameFont = scaledFont(snapshot.nameFont, isName: true)
            let bodyFont = scaledFont(snapshot.textFont)
            let nameH = entry.speaker.map { player.measureBacklogText($0, font: nameFont, maxWidth: nameWidthStage).height } ?? 0
            let bodyH = !entry.text.isEmpty ? player.measureBacklogText(entry.text, font: bodyFont, maxWidth: bodyWidthStage).height : 0
            let subH = (entry.subText != nil && snapshot.subFont != nil)
                ? player.measureBacklogText(entry.subText!, font: scaledFont(snapshot.subFont!), maxWidth: bodyWidthStage).height
                : 0
            sizes = (nameH, bodyH, subH)
            sizeCache[entry.index] = sizes
        } else {
            sizes = (0, 0, 0)
        }
        let topPad: CGFloat = 14
        let headerH: CGFloat = entry.speaker != nil ? max(40, sizes.nameH + 4) : 0
        let bodyTop = topPad + (headerH > 0 ? headerH + 4 : 0)
        let contentH = max(44, sizes.bodyH + (sizes.subH > 0 ? (6 + sizes.subH) : 0))
        let totalH = bodyTop + contentH + 22
        return (sizes.nameH, sizes.bodyH, sizes.subH, bodyTop, totalH)
    }

    // MARK: UITableViewDataSource / UITableViewDelegate

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        snapshot.entries.count
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        let row = indexPath.row
        if let cached = rowHeightCache[row] { return cached }
        let h = metrics(for: snapshot.entries[row]).totalH * stageScale
        rowHeightCache[row] = h
        return h
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: BacklogCell.reuseID, for: indexPath) as! BacklogCell
        let entry = snapshot.entries[indexPath.row]
        let m = metrics(for: entry)
        cell.configure(
            scale: stageScale,
            snapshot: snapshot,
            name: renderedName(for: entry),
            body: renderedBody(for: entry),
            sub: renderedSub(for: entry),
            voiceImage: voiceImage,
            jumpImage: jumpImage,
            hasVoice: entry.hasVoice,
            canJump: entry.canJump,
            bodyTopStage: m.bodyTop,
            onVoice: { [weak self] in self?.player?.playBacklogVoice(index: entry.index) },
            onJump: { [weak self] in self?.onJump(entry.index) }
        )
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let entry = snapshot.entries[indexPath.row]
        guard entry.hasVoice else { return }
        player?.playBacklogVoice(index: entry.index)
        if let cell = tableView.cellForRow(at: indexPath) as? BacklogCell {
            cell.flashVoiceFeedback()
        }
    }
}

private final class IconButton: UIButton {
    let iconView = UIImageView()
    var iconSize: CGSize = .zero { didSet { setNeedsLayout() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconView.frame = CGRect(
            x: (bounds.width - iconSize.width) / 2,
            y: (bounds.height - iconSize.height) / 2,
            width: iconSize.width,
            height: iconSize.height
        )
    }
}

private final class BacklogCell: UITableViewCell {
    static let reuseID = "BacklogCell"

    private let flashView = UIView()
    private let nameView = UIImageView()
    private let bodyView = UIImageView()
    private let subView = UIImageView()
    private let voiceButton = IconButton()
    private let jumpButton = IconButton()

    private var stageScale: CGFloat = 1
    private var cardRect = CGRect(x: 208, y: 223, width: 1544, height: 218)
    private var voiceOffset = CGPoint(x: -80, y: -40)
    private var voiceSize = CGSize(width: 33, height: 31)
    private var jumpOffset = CGPoint(x: -35, y: -42)
    private var jumpSize = CGSize(width: 36, height: 34)
    private var textLeftStage: CGFloat = 230
    private var nameLeftStage: CGFloat = 230
    private var bodyTopStage: CGFloat = 58
    private var nameSize: CGSize = .zero
    private var bodySize: CGSize = .zero
    private var subSize: CGSize = .zero
    private var onVoice: (() -> Void)?
    private var onJump: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        flashView.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        flashView.alpha = 0
        flashView.isUserInteractionEnabled = false
        contentView.addSubview(flashView)

        nameView.contentMode = .left
        contentView.addSubview(nameView)

        bodyView.contentMode = .left
        contentView.addSubview(bodyView)

        subView.contentMode = .left
        contentView.addSubview(subView)

        voiceButton.accessibilityLabel = "Play Voice"
        voiceButton.addTarget(self, action: #selector(voiceTapped), for: .touchUpInside)
        contentView.addSubview(voiceButton)

        jumpButton.accessibilityLabel = "Jump Here"
        jumpButton.addTarget(self, action: #selector(jumpTapped), for: .touchUpInside)
        contentView.addSubview(jumpButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        scale: CGFloat,
        snapshot: ArtemisPlayer.BacklogSnapshot,
        name: (image: UIImage, size: CGSize)?,
        body: (image: UIImage, size: CGSize)?,
        sub: (image: UIImage, size: CGSize)?,
        voiceImage: UIImage?,
        jumpImage: UIImage?,
        hasVoice: Bool,
        canJump: Bool,
        bodyTopStage: CGFloat,
        onVoice: @escaping () -> Void,
        onJump: @escaping () -> Void
    ) {
        self.stageScale = scale
        self.cardRect = snapshot.cardRect
        self.voiceOffset = snapshot.voiceOffset
        self.voiceSize = snapshot.voiceSize
        self.jumpOffset = snapshot.jumpOffset
        self.jumpSize = snapshot.jumpSize
        self.textLeftStage = CGFloat(snapshot.textFont.left > 0 ? snapshot.textFont.left : 230)
        self.nameLeftStage = CGFloat(snapshot.nameFont.left > 0 ? snapshot.nameFont.left : 230)
        self.bodyTopStage = bodyTopStage
        self.nameSize = name?.size ?? .zero
        self.bodySize = body?.size ?? .zero
        self.subSize = sub?.size ?? .zero
        self.onVoice = onVoice
        self.onJump = onJump

        nameView.image = name?.image
        nameView.isHidden = name == nil
        bodyView.image = body?.image
        bodyView.isHidden = body == nil
        subView.image = sub?.image
        subView.isHidden = sub == nil

        voiceButton.iconView.image = voiceImage ?? UIImage(systemName: "speaker.wave.2.fill")
        voiceButton.isEnabled = hasVoice
        voiceButton.alpha = hasVoice ? 1.0 : 0.22

        jumpButton.iconView.image = jumpImage ?? UIImage(systemName: "arrow.uturn.left.circle.fill")
        jumpButton.isEnabled = canJump
        jumpButton.alpha = canJump ? 1.0 : 0.22

        setNeedsLayout()
    }

    func flashVoiceFeedback() {
        UIView.animate(withDuration: 0.08, animations: {
            self.flashView.alpha = 1.0
        }) { _ in
            UIView.animate(withDuration: 0.2) {
                self.flashView.alpha = 0
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = stageScale
        flashView.frame = contentView.bounds

        let bodyX = textLeftStage * s
        let bodyY = bodyTopStage * s
        let bw = bodySize.width * s
        let bh = bodySize.height * s
        bodyView.frame = CGRect(x: bodyX, y: bodyY, width: bw, height: bh)
        if !subView.isHidden {
            subView.frame = CGRect(x: bodyX, y: bodyY + bh + 6 * s, width: subSize.width * s, height: subSize.height * s)
        }

        let iconCenterY: CGFloat
        if !nameView.isHidden {
            let nw = nameSize.width * s
            let nh = nameSize.height * s
            let nameY = max(8 * s, bodyY - nh - 4 * s)
            nameView.frame = CGRect(x: nameLeftStage * s, y: nameY, width: nw, height: nh)
            iconCenterY = nameY + nh / 2
        } else {
            iconCenterY = bodyY + min(26 * s, max(16 * s, bh / 2))
        }

        let hit = max(40, 44 * s)
        let vIconW = max(18, voiceSize.width * s), vIconH = max(18, voiceSize.height * s)
        let jIconW = max(18, jumpSize.width * s), jIconH = max(18, jumpSize.height * s)

        let voiceCenterX = (cardRect.minX + voiceOffset.x + voiceSize.width / 2) * s
        voiceButton.frame = CGRect(x: voiceCenterX - hit / 2, y: iconCenterY - hit / 2, width: hit, height: hit)
        voiceButton.iconSize = CGSize(width: vIconW, height: vIconH)

        let jumpCenterX = (cardRect.minX + jumpOffset.x + jumpSize.width / 2) * s
        jumpButton.frame = CGRect(x: jumpCenterX - hit / 2, y: iconCenterY - hit / 2, width: hit, height: hit)
        jumpButton.iconSize = CGSize(width: jIconW, height: jIconH)
    }

    @objc private func voiceTapped() {
        flashVoiceFeedback()
        onVoice?()
    }

    @objc private func jumpTapped() {
        onJump?()
    }
}
#endif
