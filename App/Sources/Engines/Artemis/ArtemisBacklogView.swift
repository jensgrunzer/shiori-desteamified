// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import ArtemisKit
import UIKit

/// Native `UITableView` overlay replacing discrete 3-slot backlog paging with true pixel-by-pixel
/// smooth scrolling (momentum, rubber-banding, trackpad/mouse-wheel scrolling), while reusing the
/// game's own artwork and `ArtemisTextRenderer` for exact fonts, colors, outlines, and ligatures.
final class ArtemisBacklogOverlayView: UIView, UITableViewDataSource, UITableViewDelegate {
    private typealias RenderedText = (image: UIImage, size: CGSize)

    private let snapshot: ArtemisPlayer.BacklogSnapshot
    private weak var player: ArtemisPlayer?
    private let onClose: () -> Void
    private let onJump: (Int) -> Void

    private let stageContainer = UIView()
    private let backgroundView = UIImageView()
    private let tableContainer = UIView()
    private let tableFadeMask = CAGradientLayer()
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let closeButton = IconButton()

    private var stageScale: CGFloat = 1
    private var pixelScale: CGFloat = 2
    private let cardImage: UIImage?
    private let voiceImage: UIImage?
    private let jumpImage: UIImage?

    private var nameCache: [Int: RenderedText] = [:]
    private var bodyCache: [Int: RenderedText] = [:]
    private var subCache: [Int: RenderedText] = [:]
    private var rowHeightCache: [Int: CGFloat] = [:]
    private var cachedStageScale: CGFloat = 0

    // Stage-pixel layout matching Sakura no Uta's `ui_backlog` geometry (1920x1080 reference).
    private var stageW: CGFloat { max(1, snapshot.stageSize.width) }
    private var stageH: CGFloat { max(1, snapshot.stageSize.height) }
    private var viewportTop: CGFloat { stageH * (128.0 / 1080.0) }
    private var viewportBottom: CGFloat { stageH * (1068.0 / 1080.0) }
    private var viewportRight: CGFloat { stageW * (1852.0 / 1920.0) }
    private var bodyWidthStage: Double { max(200, snapshot.textFont.width) }
    private var nameWidthStage: Double { max(200, snapshot.nameFont.width) }

    init(snapshot: ArtemisPlayer.BacklogSnapshot, player: ArtemisPlayer,
         onClose: @escaping () -> Void, onJump: @escaping (Int) -> Void) {
        self.snapshot = snapshot
        self.player = player
        self.onClose = onClose
        self.onJump = onJump
        self.cardImage = snapshot.card
            .flatMap { player.stageImage($0) }
            .map { UIImage(cgImage: $0).resizableImage(withCapInsets: UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10), resizingMode: .stretch) }
        self.voiceImage = snapshot.voiceIcon.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
        self.jumpImage = snapshot.jumpIcon.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
        super.init(frame: .zero)

        backgroundColor = .clear
        stageContainer.clipsToBounds = true
        addSubview(stageContainer)

        backgroundView.image = snapshot.background.flatMap { player.stageImage($0) }.map { UIImage(cgImage: $0) }
        backgroundView.contentMode = .scaleToFill
        stageContainer.addSubview(backgroundView)

        tableContainer.backgroundColor = .clear
        tableFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor,
        ]
        tableFadeMask.locations = [0.0, 0.032, 0.985, 1.0]
        tableContainer.layer.mask = tableFadeMask
        stageContainer.addSubview(tableContainer)

        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = true
        tableView.indicatorStyle = .black
        tableView.bounces = true
        tableView.alwaysBounceVertical = true
        tableView.contentInset = UIEdgeInsets(top: 12, left: 0, bottom: 16, right: 0)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.estimatedRowHeight = 160
        tableView.register(BacklogCell.self, forCellReuseIdentifier: BacklogCell.reuseID)
        tableContainer.addSubview(tableView)

        if let closeCG = snapshot.closeIcon.flatMap({ player.stageImage($0) }) {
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
        stageContainer.frame = stageFrame
        backgroundView.frame = stageContainer.bounds

        let tvFrame = CGRect(
            x: 0,
            y: viewportTop * self.stageScale,
            width: viewportRight * self.stageScale,
            height: (viewportBottom - viewportTop) * self.stageScale
        )
        tableContainer.frame = tvFrame
        tableFadeMask.frame = tableContainer.bounds
        tableView.frame = tableContainer.bounds

        // Exact `bt_ret` spot (1865, 1029) with a comfortable touch target.
        let hit = max(44, 48 * self.stageScale)
        let cx = (1865 + 17.5) * self.stageScale
        let cy = (1029 + 16.5) * self.stageScale
        let clampedX = min(stageContainer.bounds.width - hit / 2 - 4, max(hit / 2 + 4, cx))
        let clampedY = min(stageContainer.bounds.height - hit / 2 - 4, max(hit / 2 + 4, cy))
        closeButton.frame = CGRect(x: clampedX - hit / 2, y: clampedY - hit / 2, width: hit, height: hit)
        closeButton.iconSize = CGSize(width: max(18, 35 * self.stageScale), height: max(18, 33 * self.stageScale))
    }

    func scrollToBottom(animated: Bool) {
        layoutIfNeeded()
        tableView.reloadData()
        tableView.layoutIfNeeded()
        let last = snapshot.entries.count - 1
        guard last >= 0 else { return }
        tableView.scrollToRow(at: IndexPath(row: last, section: 0), at: .bottom, animated: animated)
    }

    func scrollBy(fraction: CGFloat) {
        let delta = tableView.bounds.height * fraction
        let minY = -tableView.adjustedContentInset.top
        let maxY = max(minY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let next = min(maxY, max(minY, tableView.contentOffset.y + delta))
        tableView.setContentOffset(CGPoint(x: 0, y: next), animated: true)
    }

    @objc private func closeTapped() { onClose() }

    // MARK: Rendering cache

    private var renderScale: Double { Double(stageScale * pixelScale) }

    private func renderedName(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard let speaker = entry.speaker, !speaker.isEmpty, let player else { return nil }
        if let hit = nameCache[entry.index] { return hit }
        guard let drawn = player.renderBacklogText(speaker, font: snapshot.nameFont, maxWidth: nameWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        nameCache[entry.index] = result
        return result
    }

    private func renderedBody(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard !entry.text.isEmpty, let player else { return nil }
        if let hit = bodyCache[entry.index] { return hit }
        guard let drawn = player.renderBacklogText(entry.text, font: snapshot.textFont, maxWidth: bodyWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        bodyCache[entry.index] = result
        return result
    }

    private func renderedSub(for entry: ArtemisPlayer.BacklogEntry) -> RenderedText? {
        guard let sub = entry.subText, !sub.isEmpty, let subFont = snapshot.subFont, let player else { return nil }
        if let hit = subCache[entry.index] { return hit }
        guard let drawn = player.renderBacklogText(sub, font: subFont, maxWidth: bodyWidthStage, scale: renderScale) else {
            return nil
        }
        let result: RenderedText = (UIImage(cgImage: drawn.image, scale: pixelScale, orientation: .up), drawn.size)
        subCache[entry.index] = result
        return result
    }

    private func metrics(for entry: ArtemisPlayer.BacklogEntry) -> (nameH: CGFloat, bodyH: CGFloat, subH: CGFloat, cardTop: CGFloat, cardH: CGFloat, totalH: CGFloat) {
        let nameH = renderedName(for: entry)?.size.height ?? 0
        let bodyH = renderedBody(for: entry)?.size.height ?? 0
        let subH = renderedSub(for: entry)?.size.height ?? 0
        let headerH = max(entry.speaker != nil ? 48 : 28, nameH + 6)
        let topPad: CGFloat = 16
        let contentH = bodyH + (subH > 0 ? (8 + subH) : 0)
        let cardH = max(92, contentH + 34)
        let totalH = topPad + headerH + 6 + cardH + 18
        return (nameH, bodyH, subH, topPad + headerH + 6, cardH, totalH)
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
            name: renderedName(for: entry),
            body: renderedBody(for: entry),
            sub: renderedSub(for: entry),
            cardImage: cardImage,
            voiceImage: voiceImage,
            jumpImage: jumpImage,
            hasVoice: entry.hasVoice,
            canJump: entry.canJump,
            cardTopStage: m.cardTop,
            cardHeightStage: m.cardH,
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

    private let cardBg = UIImageView()
    private let nameView = UIImageView()
    private let bodyView = UIImageView()
    private let subView = UIImageView()
    private let voiceButton = IconButton()
    private let jumpButton = IconButton()

    private var stageScale: CGFloat = 1
    private var cardTopStage: CGFloat = 68
    private var cardHeightStage: CGFloat = 120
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

        cardBg.contentMode = .scaleToFill
        cardBg.layer.cornerRadius = 6
        cardBg.clipsToBounds = true
        contentView.addSubview(cardBg)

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
        name: (image: UIImage, size: CGSize)?,
        body: (image: UIImage, size: CGSize)?,
        sub: (image: UIImage, size: CGSize)?,
        cardImage: UIImage?,
        voiceImage: UIImage?,
        jumpImage: UIImage?,
        hasVoice: Bool,
        canJump: Bool,
        cardTopStage: CGFloat,
        cardHeightStage: CGFloat,
        onVoice: @escaping () -> Void,
        onJump: @escaping () -> Void
    ) {
        self.stageScale = scale
        self.cardTopStage = cardTopStage
        self.cardHeightStage = cardHeightStage
        self.nameSize = name?.size ?? .zero
        self.bodySize = body?.size ?? .zero
        self.subSize = sub?.size ?? .zero
        self.onVoice = onVoice
        self.onJump = onJump

        if let cardImage {
            cardBg.image = cardImage
            cardBg.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        } else {
            cardBg.image = nil
            cardBg.backgroundColor = UIColor.white.withAlphaComponent(0.42)
        }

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
            self.cardBg.alpha = 0.6
        }) { _ in
            UIView.animate(withDuration: 0.18) {
                self.cardBg.alpha = 1.0
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = stageScale
        let cardTop = cardTopStage * s
        let cardH = cardHeightStage * s
        cardBg.frame = CGRect(x: 208 * s, y: cardTop, width: 1544 * s, height: cardH)

        let iconY = cardTop - 24 * s
        let hit = max(40, 44 * s)

        voiceButton.frame = CGRect(x: (136 + 16.5) * s - hit / 2, y: iconY - hit / 2, width: hit, height: hit)
        voiceButton.iconSize = CGSize(width: max(18, 33 * s), height: max(18, 31 * s))

        jumpButton.frame = CGRect(x: (181 + 18) * s - hit / 2, y: iconY - hit / 2, width: hit, height: hit)
        jumpButton.iconSize = CGSize(width: max(18, 36 * s), height: max(18, 34 * s))

        if !nameView.isHidden {
            let nw = nameSize.width * s
            let nh = nameSize.height * s
            nameView.frame = CGRect(x: 230 * s, y: cardTop - nh - 6 * s, width: nw, height: nh)
        }
        let bodyX = 230 * s
        let bodyY = cardTop + 17 * s
        let bw = bodySize.width * s
        let bh = bodySize.height * s
        bodyView.frame = CGRect(x: bodyX, y: bodyY, width: bw, height: bh)
        if !subView.isHidden {
            subView.frame = CGRect(x: bodyX, y: bodyY + bh + 8 * s, width: subSize.width * s, height: subSize.height * s)
        }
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