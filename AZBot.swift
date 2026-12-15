import Foundation
import CoreML

// MARK: - Bot -1：神经网络（AlphaZero 第 90 轮，128×6）+ MCTS，只用于 6×6 双人对弈
//
// 推理用 CoreML（ColorWarAZ90.mlmodel）。
// 规则和训练时一致：第一次落子 +3，之后 +1；满 4 爆开，按格子编号顺序逐波结算；邻居顺序 右、左、下、上。

/// Bot -1 的 CoreML 模型（AlphaZero 第 90 轮，128×6，neuralnetwork 格式，权重 fp16，iOS 13+ 能用）。
/// 输入 board [1,10,6,6]，输出 policy（36 个 logits）、value（tanh，当前走子方视角）。
/// 模型放在 .app 根目录：优先用 CI 编译好的 ColorWarAZ90.mlmodelc，没有就在设备上把 .mlmodel 编译一次并缓存。
final class AZModel: @unchecked Sendable {
    static let shared: AZModel? = AZModel.load()
    static var isAvailable: Bool { shared != nil }

    let model: MLModel
    private let lock = NSLock()

    private init(model: MLModel) { self.model = model }

    private static func findResource(_ name: String, _ ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) { return url }
        let direct = Bundle.main.bundleURL.appendingPathComponent("\(name).\(ext)")
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        // SwiftPM 资源包（不用 Bundle.module：资源包不在时它会直接闪退）
        let items = (try? FileManager.default.contentsOfDirectory(at: Bundle.main.bundleURL, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.pathExtension == "bundle" {
            let u = item.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private static func compiledURL() -> URL? {
        if let url = findResource("ColorWarAZ90", "mlmodelc") { return url }
        guard let raw = findResource("ColorWarAZ90", "mlmodel") else { return nil }
        let fm = FileManager.default
        guard let support = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let cached = support.appendingPathComponent("ColorWarAZ90-v1.mlmodelc")
        if fm.fileExists(atPath: cached.path) { return cached }
        guard let tmp = try? MLModel.compileModel(at: raw) else { return nil }
        try? fm.removeItem(at: cached)
        if (try? fm.moveItem(at: tmp, to: cached)) != nil { return cached }
        return tmp
    }

    private static func load() -> AZModel? {
        guard let url = compiledURL() else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all   // 有 ANE 用 ANE，A8 这类没有的就自动走 GPU/CPU
        guard let m = try? MLModel(contentsOf: url, configuration: config) else { return nil }
        let net = AZModel(model: m)
        // 试跑一次，确认真的能推理
        guard net.evaluate([Float](repeating: 0, count: 360)) != nil else { return nil }
        return net
    }

    /// x: 10×36 输入平面。失败返回 nil。
    func evaluate(_ x: [Float]) -> (logits: [Float], value: Float)? {
        guard x.count == 360,
              let input = try? MLMultiArray(shape: [1, 10, 6, 6], dataType: .float32) else { return nil }
        let p = input.dataPointer.bindMemory(to: Float.self, capacity: 360)
        for i in 0..<360 { p[i] = x[i] }
        lock.lock(); defer { lock.unlock() }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["board": MLFeatureValue(multiArray: input)]),
              let out = try? model.prediction(from: provider),
              let pol = out.featureValue(for: "policy")?.multiArrayValue,
              let val = out.featureValue(for: "value")?.multiArrayValue,
              pol.count >= 36, val.count >= 1 else { return nil }
        var logits = [Float](repeating: 0, count: 36)
        for i in 0..<36 { logits[i] = pol[i].floatValue }
        let v = val[0].floatValue
        guard v.isFinite, logits.allSatisfy({ $0.isFinite }) else { return nil }
        return (logits, v)
    }
}

/// 6×6 双人局面（座位已映射成 0/1）。
struct AZState {
    var own: [Int8]      // -1 空，0/1
    var cnt: [Int8]
    var ent: [Int8]      // 2 个
    var player: Int      // 轮到谁

    static let neighbors: [[Int]] = (0..<36).map { (i: Int) -> [Int] in
        let r = i / 6, c = i % 6
        var out: [Int] = []
        if c + 1 < 6 { out.append(i + 1) }
        if c > 0 { out.append(i - 1) }
        if r + 1 < 6 { out.append(i + 6) }
        if r > 0 { out.append(i - 6) }
        return out
    }

    func isLegal(_ m: Int) -> Bool {
        ent[player] != 0 ? Int(own[m]) == player : own[m] < 0
    }

    func legalMoves() -> [Int] { (0..<36).filter { isLegal($0) } }

    /// 走一步（含连锁爆炸），然后换人。
    mutating func play(_ m: Int) {
        let p = player
        cnt[m] += ent[p] != 0 ? 1 : 3
        own[m] = Int8(p)
        ent[p] = 1
        var wave = [Int]()
        wave.reserveCapacity(36)
        for _ in 0..<(36 * 8) {
            wave.removeAll(keepingCapacity: true)
            for i in 0..<36 where cnt[i] >= 4 { wave.append(i) }
            if wave.isEmpty { break }
            for i in wave {
                if cnt[i] < 4 { continue }
                let o = own[i]
                cnt[i] -= 4
                if cnt[i] == 0 { own[i] = -1 }
                for nb in AZState.neighbors[i] {
                    cnt[nb] += 1
                    own[nb] = o
                }
            }
        }
        player = 1 - p
    }

    /// 赢家（0/1），没分出胜负返回 -1。
    func winner() -> Int {
        if ent[0] == 0 || ent[1] == 0 { return -1 }
        var a = 0, b = 0
        for i in 0..<36 {
            if own[i] == 0 { a += 1 } else if own[i] == 1 { b += 1 }
        }
        if a == 0 && b > 0 { return 1 }
        if b == 0 && a > 0 { return 0 }
        return -1
    }

    /// 网络输入：以当前走子方为“我”。
    func planes() -> [Float] {
        var x = [Float](repeating: 0, count: 10 * 36)
        let p = player, q = 1 - player
        for i in 0..<36 {
            let o = Int(own[i])
            let k = min(max(Int(cnt[i]), 1), 3) - 1
            if o == p { x[k * 36 + i] = 1 }
            else if o == q { x[(3 + k) * 36 + i] = 1 }
            else { x[6 * 36 + i] = 1 }
            x[7 * 36 + i] = Float(ent[p])
            x[8 * 36 + i] = Float(ent[q])
            x[9 * 36 + i] = 1
        }
        return x
    }
}

enum AZBot {
    static let displayName = "Bot -1"
    static let boardSize = 6

    /// 各难度的设置。0 入门 … 4 困难+，和 Bot 0 同一个滑块。
    /// 对着 Bot 0 同档实测调过，让同一档两边强度差不多（详见提交说明）。
    struct Level {
        let sims: Int            // MCTS 模拟次数，0 = 只看策略网络
        let temperature: Double  // 0 = 选最好，>0 按概率抽
        let randomRate: Double   // 这个概率直接随机走一步合法棋
    }

    static let levels: [Level] = [
        Level(sims: 0, temperature: 1.0, randomRate: 0.35),  // 入门：对 Bot 0 入门 5/10
        Level(sims: 0, temperature: 0.7, randomRate: 0.0),   // 简单：对 Bot 0 简单 5/10
        Level(sims: 100, temperature: 0.0, randomRate: 0.0), // 中等
        Level(sims: 150, temperature: 0.0, randomRate: 0.0), // 困难：对 Bot 0 困难 4/8
        Level(sims: 300, temperature: 0.0, randomRate: 0.0)  // 困难+：对 Bot 0 困难+ 10/20
    ]

    /// 每步思考上限（秒），慢的设备也不会卡太久。
    static let maxSeconds: Double = 3.0
    static let cpuct = 1.5

    /// 这台设备之前被判定为太慢（或推理失败）后记下来，之后 Bot -1 一直变灰。
    static var markedUnusable: Bool { UserDefaults.standard.bool(forKey: "CW_AZ_Unusable") }
    static func markUnusable() { UserDefaults.standard.set(true, forKey: "CW_AZ_Unusable") }
    /// Bot -1 能不能选：权重加载成功，而且没被判定为不能用。
    static var isUsable: Bool { !markedUnusable && AZModel.isAvailable }

    static func level(_ strength: Int) -> Level { levels[max(0, min(levels.count - 1, strength))] }

    static func aiKey(_ strength: Int) -> String { "botnn-s\(max(0, min(4, strength)))" }

    static func detail(_ strength: Int) -> String {
        let l = level(strength)
        if l.sims == 0 { return l.temperature == 0 && l.randomRate == 0 ? "神经网络 · 直觉" : "神经网络 · 随性" }
        return "神经网络 · 每步 \(l.sims) 次搜索"
    }

    /// 选一步。board 是 App 的棋盘，activePlayers 两个座位。只支持 6×6。
    static func pick(board: [[Cell]], activePlayers: [Int], currentPlayer: Int, hasEntered: [Bool],
                     strength: Int, botMovesPlayed: Int) -> (row: Int, column: Int, tooSlow: Bool)? {
        guard board.count == 6, board.allSatisfy({ $0.count == 6 }), activePlayers.count == 2,
              let evaluator = AZModel.shared else { return nil }
        let seatA = activePlayers[0], seatB = activePlayers[1]
        guard currentPlayer == seatA || currentPlayer == seatB else { return nil }
        var own = [Int8](repeating: -1, count: 36)
        var cnt = [Int8](repeating: 0, count: 36)
        for r in 0..<6 {
            for c in 0..<6 {
                let cell = board[r][c]
                cnt[r * 6 + c] = Int8(clamping: cell.count)
                if let o = cell.owner, cell.count > 0 {
                    own[r * 6 + c] = o == seatA ? 0 : (o == seatB ? 1 : -1)
                }
            }
        }
        let entA: Int8 = (hasEntered.indices.contains(seatA) && hasEntered[seatA]) ? 1 : 0
        let entB: Int8 = (hasEntered.indices.contains(seatB) && hasEntered[seatB]) ? 1 : 0
        let root = AZState(own: own, cnt: cnt, ent: [entA, entB], player: currentPlayer == seatA ? 0 : 1)
        let legal = root.legalMoves()
        guard !legal.isEmpty else { return nil }
        if legal.count == 1 { return (legal[0] / 6, legal[0] % 6, false) }

        var lv = level(strength)
        // 开局前 3 步稍微放一点随机，避免每局一模一样、被人背棋谱
        if botMovesPlayed < 3 && lv.temperature < 0.3 {
            lv = Level(sims: lv.sims, temperature: 0.3, randomRate: lv.randomRate)
        }
        var rng = SystemRandomNumberGenerator()
        if lv.randomRate > 0 && Double.random(in: 0..<1, using: &rng) < lv.randomRate {
            let m = legal.randomElement(using: &rng)!
            return (m / 6, m % 6, false)
        }

        var scores = [Double](repeating: 0, count: 36)
        var tooSlow = false
        if lv.sims == 0 {
            guard let (logits, _) = evaluator.evaluate(root.planes()) else { return nil }
            var mx = -Double.infinity
            for m in legal { mx = max(mx, Double(logits[m])) }
            for m in legal { scores[m] = exp(Double(logits[m]) - mx) }
        } else {
            let search = AZSearch(root: root, evaluator: evaluator, sims: lv.sims)
            guard let visits = search.run(maxSeconds: maxSeconds) else { return nil }
            scores = visits
            // 时间上限内连一半的搜索都没跑完 = 这台设备太慢
            tooSlow = search.completedSims * 2 < lv.sims
        }
        guard scores.allSatisfy({ $0.isFinite }) else { return nil }
        let m = choose(scores: scores, legal: legal, temperature: lv.temperature, rng: &rng)
        return (m / 6, m % 6, tooSlow)
    }

    static func choose(scores: [Double], legal: [Int], temperature: Double, rng: inout SystemRandomNumberGenerator) -> Int {
        if temperature <= 0 {
            var best = legal[0]
            for m in legal where scores[m] > scores[best] { best = m }
            return best
        }
        let mx = legal.map { scores[$0] }.max() ?? 0
        guard mx > 0 else { return legal.randomElement(using: &rng)! }
        var weights = [Double]()
        var total = 0.0
        for m in legal {
            let wv = pow(scores[m] / mx, 1.0 / temperature)
            weights.append(wv)
            total += wv
        }
        var x = Double.random(in: 0..<total, using: &rng)
        for (i, m) in legal.enumerated() {
            x -= weights[i]
            if x <= 0 { return m }
        }
        return legal.last!
    }
}

/// 单局 MCTS（PUCT），和训练用的 mcts_nb.run_search 一样，只是不加 Dirichlet 噪声。
final class AZSearch {
    private let evaluator: AZModel
    private let sims: Int
    private var visits: [Int32]
    private var valueSum: [Double]
    private var prior: [Double]
    private var firstChild: [Int32]
    private var childCount: [Int16]
    private var expanded: [Bool]
    private var action: [Int8]
    private var stateIndex: [Int32]
    private var states: [AZState]
    private var nodeCount = 0
    private(set) var completedSims = 0

    init(root: AZState, evaluator: AZModel, sims: Int) {
        self.evaluator = evaluator
        self.sims = sims
        let maxNodes = 1 + (sims + 1) * 36
        visits = [Int32](repeating: 0, count: maxNodes)
        valueSum = [Double](repeating: 0, count: maxNodes)
        prior = [Double](repeating: 0, count: maxNodes)
        firstChild = [Int32](repeating: 0, count: maxNodes)
        childCount = [Int16](repeating: 0, count: maxNodes)
        expanded = [Bool](repeating: false, count: maxNodes)
        action = [Int8](repeating: 0, count: maxNodes)
        stateIndex = [Int32](repeating: -1, count: maxNodes)
        states = [root]
        states.reserveCapacity(sims + 2)
        stateIndex[0] = 0
        prior[0] = 1
        nodeCount = 1
    }

    private func expand(_ node: Int, logits: [Float]) {
        let s = states[Int(stateIndex[node])]
        let legal = s.legalMoves()
        var mx = -Double.infinity
        for a in legal { mx = max(mx, Double(logits[a])) }
        var e = [Double](repeating: 0, count: legal.count)
        var tot = 0.0
        for (k, a) in legal.enumerated() { e[k] = exp(Double(logits[a]) - mx); tot += e[k] }
        firstChild[node] = Int32(nodeCount)
        for (k, a) in legal.enumerated() {
            let c = nodeCount + k
            visits[c] = 0; valueSum[c] = 0; prior[c] = e[k] / tot
            childCount[c] = 0; expanded[c] = false; action[c] = Int8(a); stateIndex[c] = -1
        }
        childCount[node] = Int16(legal.count)
        expanded[node] = true
        nodeCount += legal.count
    }

    private func backup(_ path: [Int], _ value: Double) {
        var v = value
        for nd in path.reversed() {
            visits[nd] += 1
            valueSum[nd] += v
            v = -v
        }
    }

    /// 返回根节点每个动作的访问次数（长度 36）。
    func run(maxSeconds: Double) -> [Double]? {
        let start = Date()
        guard let (rootLogits, _) = evaluator.evaluate(states[0].planes()) else { return nil }
        expand(0, logits: rootLogits)
        var path = [Int]()
        path.reserveCapacity(400)
        for i in 0..<sims {
            if i >= 16 && i % 8 == 0 && Date().timeIntervalSince(start) > maxSeconds { break }
            var node = 0
            path.removeAll(keepingCapacity: true)
            path.append(0)
            while expanded[node] && childCount[node] > 0 {
                let sq = (Double(visits[node]) + 1).squareRoot()
                var best = -Double.infinity
                var bc = -1
                let f = Int(firstChild[node])
                for c in f..<(f + Int(childCount[node])) {
                    let n = Double(visits[c])
                    let q = visits[c] > 0 ? -valueSum[c] / n : 0
                    let u = q + AZBot.cpuct * prior[c] * sq / (1 + n)
                    if u > best { best = u; bc = c }
                }
                if stateIndex[bc] < 0 {
                    var ns = states[Int(stateIndex[node])]
                    ns.play(Int(action[bc]))
                    states.append(ns)
                    stateIndex[bc] = Int32(states.count - 1)
                }
                node = bc
                path.append(node)
            }
            let s = states[Int(stateIndex[node])]
            let w = s.winner()
            if w >= 0 {
                backup(path, w == s.player ? 1.0 : -1.0)
            } else if visits[node] > 0 && expanded[node] {
                backup(path, valueSum[node] / Double(visits[node]))
            } else {
                guard let (logits, value) = evaluator.evaluate(s.planes()) else { return nil }
                expand(node, logits: logits)
                backup(path, Double(value))
            }
            completedSims = i + 1
        }
        var out = [Double](repeating: 0, count: 36)
        let f = Int(firstChild[0])
        for c in f..<(f + Int(childCount[0])) { out[Int(action[c])] = Double(visits[c]) }
        return out
    }
}
