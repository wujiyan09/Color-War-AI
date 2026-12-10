import SwiftUI
import Foundation

// 流畅模式（旧设备）：一个开关控制所有性能删减。
// 关闭时，所有画面和动画走原来的代码路径，跟之前完全一样。
// 打开时：棋子爆开和变化的动画保留（时长、节奏不变），
// 只去掉离屏渲染、毛玻璃、渐变、阴影和背景渐变动画。
final class PerformanceSettings: ObservableObject {
    static let shared = PerformanceSettings()

    private static let overrideKey = "CW_LowPerfMode_Override" // 用户手动选过才有值

    /// 自动判断：内存 ≤ 2GB 左右或只有 2 个核心（如 iPad mini 4 / A8）。
    static let isOldDevice: Bool = {
        let info = ProcessInfo.processInfo
        let memoryGB = Double(info.physicalMemory) / 1_073_741_824
        return memoryGB < 2.6 || info.processorCount <= 2
    }()

    @Published var lowPowerMode: Bool {
        didSet { UserDefaults.standard.set(lowPowerMode, forKey: Self.overrideKey) }
    }

    private static let fpsCapKey = "CW_FPSCap30"

    /// 30fps 限制器：手动开关，默认关，跟流畅模式互不影响。
    @Published var fpsCap30: Bool = UserDefaults.standard.bool(forKey: "CW_FPSCap30") {
        didSet { UserDefaults.standard.set(fpsCap30, forKey: Self.fpsCapKey) }
    }

    private init() {
        if UserDefaults.standard.object(forKey: Self.overrideKey) != nil {
            lowPowerMode = UserDefaults.standard.bool(forKey: Self.overrideKey)
        } else {
            lowPowerMode = Self.isOldDevice
        }
    }
}

/// 流畅模式下的棋子：纯色填充，不用渐变 / compositingGroup / drawingGroup / 阴影。
struct LitePieceView: View {
    let color: Color
    let emoji: String?
    let count: Int
    let size: CGFloat

    var body: some View {
        let hasEmoji = !(emoji ?? "").isEmpty
        ZStack {
            Circle().fill(hasEmoji ? color.opacity(0.25) : color.opacity(0.85))
            if let emojiStr = emoji, !emojiStr.isEmpty {
                Text(emojiStr).font(.system(size: size * 0.70))
            }
            LiteDotPattern(count: min(4, max(0, count)), diameter: size * 0.16, isEmoji: hasEmoji)
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Color.white, lineWidth: max(0.5, size * 0.04)))
        .accessibilityHidden(true)
    }
}

struct LiteDotPattern: View {
    let count: Int
    let diameter: CGFloat
    let isEmoji: Bool

    var body: some View {
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(.white)
                    .overlay(Circle().stroke(Color.black.opacity(isEmoji ? 0.65 : 0), lineWidth: max(0.8, diameter * 0.14)))
                    .frame(width: diameter, height: diameter)
                    .offset(offset(index))
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.20, dampingFraction: 0.60), value: count)
    }

    private func offset(_ index: Int) -> CGSize {
        let step = diameter * 1.25
        switch count {
        case 0, 1:
            return .zero
        case 2:
            return CGSize(width: index == 0 ? -step * 0.7 : step * 0.7, height: 0)
        case 3:
            let down = step * 0.15
            if index == 0 { return CGSize(width: 0, height: -step * 0.866 + down) }
            if index == 1 { return CGSize(width: -step * 0.75, height: step * 0.433 + down) }
            return CGSize(width: step * 0.75, height: step * 0.433 + down)
        default:
            let x = (index % 2 == 0) ? -step * 0.65 : step * 0.65
            let y = (index < 2) ? -step * 0.65 : step * 0.65
            return CGSize(width: x, height: y)
        }
    }
}

extension View {
    /// 流畅模式下把棋盘换成不带毛玻璃的半透明底，并整体用 Metal 一次画完；关闭时原样走 cwGlass。
    @ViewBuilder
    func cwBoardSurface(lite: Bool, cornerRadius: CGFloat) -> some View {
        if lite {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            self
                .background(Color(red: 0.10, green: 0.13, blue: 0.22).opacity(0.72), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6))
        } else {
            self.cwGlass(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
        }
    }
}

// MARK: - 流畅模式棋盘：整个棋盘（格子、棋子、点、爆开飞出的棋子）用一个 Canvas 画

/// emoji 预先渲染成位图并缓存，Canvas 每帧只贴图，不再每帧排版文字。
enum LiteEmojiCache {
    private static var cache: [String: UIImage] = [:]
    static func image(_ emoji: String, pointSize: CGFloat) -> UIImage {
        let px = pointSize
        let key = "\(emoji)|\(px)"
        if let hit = cache[key] { return hit }
        if cache.count > 64 { cache.removeAll() }
        let font = UIFont.systemFont(ofSize: px)
        let str = NSAttributedString(string: emoji, attributes: [.font: font])
        let sz = str.size()
        let img = UIGraphicsImageRenderer(size: sz).image { _ in str.draw(at: .zero) }
        cache[key] = img
        return img
    }
}

struct LiteBoardCanvas: View {
    let board: [[Cell]]
    let boardSize: Int
    let colors: [Color]
    let emojis: [String?]
    let emphasized: Set<Int>
    let emphasisChangedAt: Date
    let orbs: [FlyingOrb]
    let animating: Bool
    let fps30: Bool
    let side: CGFloat
    let gap: CGFloat
    let padding: CGFloat

    var body: some View {
        TimelineView(.animation(minimumInterval: fps30 ? 1.0 / 30.0 : nil, paused: !animating)) { tl in
            Canvas(rendersAsynchronously: false) { ctx, _ in
                draw(&ctx, now: animating ? tl.date : .distantFuture)
            }
        }
    }

    private func center(_ r: CGFloat, _ c: CGFloat) -> CGPoint {
        CGPoint(x: padding + side / 2 + c * (side + gap), y: padding + side / 2 + r * (side + gap))
    }

    /// 近似原来的 spring(response 0.18, damping 0.65)：0.18 秒内到位，带一点回弹。
    private func popScale(_ on: Bool, now: Date) -> CGFloat {
        let t = min(1, max(0, now.timeIntervalSince(emphasisChangedAt) / 0.18))
        let eased = 1 - pow(1 - t, 3) + sin(t * .pi) * 0.12
        return on ? 1 + 0.09 * CGFloat(eased) : 1.09 - 0.09 * CGFloat(min(1, eased))
    }

    private func draw(_ ctx: inout GraphicsContext, now: Date) {
        let cellRadius = max(4, side * 0.17)
        let cellFill = GraphicsContext.Shading.color(Color.white.opacity(0.05))
        let cellStroke = GraphicsContext.Shading.color(Color.white.opacity(0.12))
        var cellsPath = Path()
        for r in 0..<boardSize {
            for c in 0..<boardSize {
                let o = CGPoint(x: padding + CGFloat(c) * (side + gap), y: padding + CGFloat(r) * (side + gap))
                cellsPath.addRoundedRect(in: CGRect(origin: o, size: CGSize(width: side, height: side)),
                                         cornerSize: CGSize(width: cellRadius, height: cellRadius), style: .continuous)
            }
        }
        ctx.fill(cellsPath, with: cellFill)
        ctx.stroke(cellsPath, with: cellStroke, lineWidth: 0.7)

        for r in 0..<min(boardSize, board.count) {
            for c in 0..<min(boardSize, board[r].count) {
                let cell = board[r][c]
                guard cell.count > 0, let owner = cell.owner else { continue }
                let index = r * boardSize + c
                let scale = emphasized.contains(index) ? popScale(true, now: now) : 1
                drawPiece(&ctx, owner: owner, count: cell.count, at: center(CGFloat(r), CGFloat(c)),
                          size: side * 0.76 * scale)
            }
        }

        for orb in orbs {
            var t: CGFloat = 0
            if orb.arrived {
                if let start = orb.arrivedAt {
                    let p = min(1, max(0, now.timeIntervalSince(start) / 0.16))
                    t = CGFloat(1 - (1 - p) * (1 - p))
                } else { t = 1 }
            }
            let r = CGFloat(orb.fromRow) + CGFloat(orb.toRow - orb.fromRow) * t
            let c = CGFloat(orb.fromColumn) + CGFloat(orb.toColumn - orb.fromColumn) * t
            drawPiece(&ctx, owner: orb.player, count: 1, at: center(r, c), size: max(8, side * 0.40))
        }
    }

    private func drawPiece(_ ctx: inout GraphicsContext, owner: Int, count: Int, at p: CGPoint, size: CGFloat) {
        let color = colors.indices.contains(owner) ? colors[owner] : .gray
        let emoji = emojis.indices.contains(owner) ? (emojis[owner] ?? "") : ""
        let rect = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
        let circle = Path(ellipseIn: rect)
        let hasEmoji = !emoji.isEmpty
        ctx.fill(circle, with: .color(hasEmoji ? color.opacity(0.25) : color.opacity(0.85)))
        if hasEmoji {
            let target = size * 0.70
            let bucket = max(8, (target / 4).rounded(.up) * 4)   // 按 4pt 一档缓存，弹跳缩放时不重复渲染
            let img = LiteEmojiCache.image(emoji, pointSize: bucket)
            let k = target / bucket
            let w = img.size.width * k, h = img.size.height * k
            ctx.draw(Image(uiImage: img), in: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h))
        }
        ctx.stroke(circle, with: .color(.white), lineWidth: max(0.5, size * 0.04))

        let n = min(4, max(0, count))
        guard n > 0 else { return }
        let d = size * 0.16, step = d * 1.25
        var offsets: [CGSize]
        switch n {
        case 1: offsets = [.zero]
        case 2: offsets = [CGSize(width: -step * 0.7, height: 0), CGSize(width: step * 0.7, height: 0)]
        case 3:
            let down = step * 0.15
            offsets = [CGSize(width: 0, height: -step * 0.866 + down),
                       CGSize(width: -step * 0.75, height: step * 0.433 + down),
                       CGSize(width: step * 0.75, height: step * 0.433 + down)]
        default:
            let k = step * 0.65
            offsets = [CGSize(width: -k, height: -k), CGSize(width: k, height: -k),
                       CGSize(width: -k, height: k), CGSize(width: k, height: k)]
        }
        var dots = Path()
        for o in offsets {
            dots.addEllipse(in: CGRect(x: p.x + o.width - d / 2, y: p.y + o.height - d / 2, width: d, height: d))
        }
        ctx.fill(dots, with: .color(.white))
        if hasEmoji {
            ctx.stroke(dots, with: .color(Color.black.opacity(0.65)), lineWidth: max(0.8, d * 0.14))
        }
    }
}

extension View {
    /// 玩家圈：关闭流畅模式时原样（毛玻璃 + 发光阴影）；打开时用实色底和描边代替，不做模糊和阴影。
    @ViewBuilder
    func cwOrbSurface(lite: Bool, glowColor: Color) -> some View {
        if lite {
            self
                .background(Color(red: 0.10, green: 0.13, blue: 0.22).opacity(0.72), in: Circle())
                .overlay(Circle().strokeBorder(glowColor == .clear ? Color.white.opacity(0.22) : glowColor, lineWidth: glowColor == .clear ? 0.6 : 2))
        } else {
            self.cwGlass(.regular.interactive(), in: .circle)
        }
    }

    @ViewBuilder
    func cwOrbGlow(lite: Bool, color: Color) -> some View {
        if lite { self } else { self.shadow(color: color, radius: 10, x: 0, y: 0) }
    }
}
