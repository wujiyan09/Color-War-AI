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
