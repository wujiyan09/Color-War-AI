import Foundation
import SwiftUI
import UIKit

// MARK: - 预先思考（Pondering）
// 打开后：真人思考的时候，Bot 在后台先把“真人可能下的每一步”之后自己要走的棋算好，
// 轮到 Bot 时如果局面完全一样，就直接用算好的那一步，不用再等。
// - 不改搜索算法、评估、规则：每一步都是用同一个 AISolver、同样的参数算出来的；
// - 只缓存“完整算完”的结果：被取消的半截搜索一律丢掉；
// - 关闭时（默认）完全不跑，对局跟以前一模一样；
// - 只在本机负责走棋的 Bot 上用（本地对弈 / 派对，联机只有房主）；分析器不用。

final class PonderSettings: ObservableObject {
    static let shared = PonderSettings()
    static let changedNotification = Notification.Name("CWPonderSettingChanged")
    private static let key = "CW_BotPonder"

    @Published var isOn: Bool = UserDefaults.standard.bool(forKey: "CW_BotPonder") {
        didSet {
            UserDefaults.standard.set(isOn, forKey: Self.key)
            NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        }
    }

    private static let capKey = "CW_BotPonderCap"
    /// 每次真人回合最多预先思考多少秒；0 = 不限。默认 10 秒。
    static let capChoices: [Int] = [5, 10, 20, 30, 0]

    @Published var capSeconds: Int = {
        let d = UserDefaults.standard
        return d.object(forKey: "CW_BotPonderCap") == nil ? 10 : d.integer(forKey: "CW_BotPonderCap")
    }() {
        didSet { UserDefaults.standard.set(capSeconds, forKey: Self.capKey) }
    }

    private static let cpuKey = "CW_BotPonderCPU"
    /// CPU 占用：0 低（约 25%）/ 1 中（约 50%）/ 2 高（不节流）。默认低。
    static let cpuNames = ["低", "中", "高"]
    @Published var cpuLevel: Int = UserDefaults.standard.integer(forKey: "CW_BotPonderCPU") {
        didSet { UserDefaults.standard.set(cpuLevel, forKey: Self.cpuKey) }
    }
    var duty: Double { [0.25, 0.5, 1.0][max(0, min(2, cpuLevel))] }

    /// 低电量模式或电量低于 20% 时不预先思考。
    static var batteryBlocksPondering: Bool {
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel // 模拟器 / 未知时是 -1
        let charging = device.batteryState == .charging || device.batteryState == .full
        return level >= 0 && level < 0.20 && !charging
    }

    private init() {}
}

/// 能决定 Bot 走哪一步的全部输入。两边（预先思考 / 真正轮到 Bot）用同一个 key，
/// 只要有一项不一样就不会命中。
struct PonderKey: Hashable {
    let session: UUID
    let player: Int
    let playerType: String
    let aiLevel: Int
    let duelStrength: Int
    let isWS: Bool
    let isLocalDuelMode: Bool
    let movesPlayed: Int
    let activePlayers: [Int]
    let playerTypes: [String]
    let hasEntered: [Bool]
    let eliminated: [Bool]
    let cells: [Int]

    init(session: UUID, player: Int, playerType: PlayerControlType, aiLevel: AIDifficultyLevel,
         duelStrength: Int, isWS: Bool, isLocalDuelMode: Bool, movesPlayed: Int,
         activePlayers: [Int], playerTypes: [PlayerControlType],
         hasEntered: [Bool], eliminated: [Bool], board: [[Cell]]) {
        self.session = session
        self.player = player
        self.playerType = playerType.rawValue
        self.aiLevel = aiLevel.rawValue
        self.duelStrength = duelStrength
        self.isWS = isWS
        self.isLocalDuelMode = isLocalDuelMode
        self.movesPlayed = movesPlayed
        self.activePlayers = activePlayers
        self.playerTypes = playerTypes.map(\.rawValue)
        self.hasEntered = hasEntered
        self.eliminated = eliminated
        self.cells = board.flatMap { $0.map { (($0.owner ?? -1) + 1) * 1000 + $0.count } }
    }
}

/// 一步棋落下后的局面，规则跟 GameModel.resolveMove / updateEliminationStatus /
/// checkGameOver / advanceToNextTurn 完全一样（减 4 留余数，首次进场 +3）。
struct PonderPosition: Sendable {
    var board: [[Cell]]
    var hasEntered: [Bool]
    var eliminated: [Bool]
    var currentPlayer: Int
    var movesPlayed: Int
    var isGameOver: Bool

    static func legalMoves(board: [[Cell]], player: Int, eliminated: [Bool]) -> [(Int, Int)] {
        guard player >= 0, player < eliminated.count, !eliminated[player] else { return [] }
        let ownsAny = board.contains { $0.contains { $0.owner == player } }
        var moves: [(Int, Int)] = []
        for r in board.indices {
            for c in board[r].indices {
                let cell = board[r][c]
                if ownsAny ? (cell.owner == player) : (cell.owner == nil) { moves.append((r, c)) }
            }
        }
        return moves
    }

    /// 返回 nil 表示这一步连锁太长（防止死循环），这种情况就不预先思考。
    func after(row: Int, column: Int, activePlayers: [Int], playerTypes: [PlayerControlType]) -> PonderPosition? {
        let size = board.count
        let player = currentPlayer
        guard player >= 0, player < hasEntered.count,
              row >= 0, row < size, column >= 0, column < board[row].count else { return nil }
        var b = board
        var entered = hasEntered
        let isFirst = !entered[player]
        entered[player] = true
        b[row][column].owner = player
        b[row][column].count += isFirst ? 3 : 1

        var wave: [(Int, Int)] = b[row][column].count >= 4 ? [(row, column)] : []
        let dirs = [(-1, 0), (1, 0), (0, -1), (0, 1)]
        var guardCount = 0
        while !wave.isEmpty {
            guardCount += 1
            if guardCount > 10_000 { return nil }
            var targets: [(Int, Int)] = []
            for (r, c) in wave {
                for (dr, dc) in dirs {
                    let nr = r + dr, nc = c + dc
                    if (0..<size).contains(nr) && (0..<size).contains(nc) { targets.append((nr, nc)) }
                }
            }
            for (r, c) in wave {
                b[r][c].count -= 4
                b[r][c].owner = b[r][c].count == 0 ? nil : player
            }
            var changed = Set<Int>()
            for (r, c) in targets {
                b[r][c].owner = player
                b[r][c].count += 1
                changed.insert(r * size + c)
            }
            wave = changed.compactMap { b[$0 / size][$0 % size].count >= 4 ? ($0 / size, $0 % size) : nil }
        }

        // updateEliminationStatus
        var elim = eliminated
        var appears = [Bool](repeating: false, count: PlayerPreset.maxPlayers)
        for rowCells in b { for cell in rowCells { if let o = cell.owner, o >= 0, o < appears.count { appears[o] = true } } }
        for p in activePlayers where p < entered.count && p < elim.count {
            if entered[p] && !appears[p] { elim[p] = true }
        }

        var next = PonderPosition(board: b, hasEntered: entered, eliminated: elim,
                                  currentPlayer: player, movesPlayed: movesPlayed + 1, isGameOver: false)

        // checkGameOver
        let alive = activePlayers.filter { $0 < elim.count && !elim[$0] }
        let allIn = activePlayers.allSatisfy { $0 < entered.count && $0 < elim.count && (entered[$0] || elim[$0]) }
        if allIn && alive.count <= 1 {
            next.isGameOver = true
            return next
        }

        // advanceToNextTurn
        guard !activePlayers.isEmpty, let idx = activePlayers.firstIndex(of: player) else { return nil }
        var nextIdx = (idx + 1) % activePlayers.count
        var loopCount = 0
        while loopCount < activePlayers.count {
            let p = activePlayers[nextIdx]
            if p < elim.count && p < playerTypes.count {
                if !elim[p] && playerTypes[p] != .disabled { break }
            }
            nextIdx = (nextIdx + 1) % activePlayers.count
            loopCount += 1
        }
        next.currentPlayer = activePlayers[nextIdx]
        return next
    }
}


/// 一次预先思考：一个低优先级线程 + 节流/停止开关。正式搜索前先 cancel 再等它停下。
final class PonderJob: @unchecked Sendable {
    let pacer: PonderPacer
    private let group = DispatchGroup()
    init(pacer: PonderPacer) { self.pacer = pacer; group.enter() }
    /// 只用一个线程（最多占一个核），QoS .utility。
    func start(_ work: @escaping @Sendable () -> Void) {
        let thread = Thread { [group] in
            work()
            group.leave()
        }
        thread.qualityOfService = .utility
        thread.stackSize = 4 << 20
        thread.name = "cw.ponder"
        thread.start()
    }
    func cancel() { pacer.cancel() }
    func waitUntilFinished() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            group.notify(queue: .global(qos: .userInitiated)) { c.resume() }
        }
    }
}
