import SwiftUI
import Combine
import UIKit
import Foundation

// MARK: - 8. GameModel ViewModel

@MainActor
final class GameModel: ObservableObject {
    @Published var boardSize: Int {
        didSet {
            UserDefaults.standard.set(boardSize, forKey: "CW_Saved_BoardSize")
            if oldValue != boardSize && !isApplyingRoomConfiguration {
                syncRoomConfigToPeers()
            }
        }
    }
    @Published var isRandomFirstPlayer: Bool {
        didSet {
            UserDefaults.standard.set(isRandomFirstPlayer, forKey: "CW_Saved_IsRandomFirst")
            if oldValue != isRandomFirstPlayer && !isApplyingRoomConfiguration {
                syncRoomConfigToPeers()
            }
        }
    }
    /// Duel-mode Bot 3 strength slider (0...4; 0 = 入门 wrapper, 4 = full Drive hard).
    @Published var duelBotStrength: Int = {
        if UserDefaults.standard.bool(forKey: "CW_Duel_BotBeginner") { return DuelBeginnerBot.strength }
        let saved = UserDefaults.standard.integer(forKey: "CW_Duel_BotStrength")
        return (1...Nov15DuelSearch.maxStrength).contains(saved) ? saved : Nov15DuelSearch.maxStrength
    }() {
        didSet {
            // 0 在 UserDefaults 里等于“没存过”，入门单独用一个开关记住
            UserDefaults.standard.set(duelBotStrength == DuelBeginnerBot.strength, forKey: "CW_Duel_BotBeginner")
            if duelBotStrength != DuelBeginnerBot.strength {
                UserDefaults.standard.set(duelBotStrength, forKey: "CW_Duel_BotStrength")
            }
        }
    }
    @Published var aiDifficultyLevel: AIDifficultyLevel {
        didSet {
            UserDefaults.standard.set(aiDifficultyLevel.rawValue, forKey: "CW_Saved_AIDifficultyLevel")
            if oldValue != aiDifficultyLevel && !isApplyingRoomConfiguration {
                syncRoomConfigToPeers()
            }
        }
    }

    @Published var board: [[Cell]] = []

    @Published var playerNames: [String]
    @Published private(set) var localPlayerNames: [String]
    @Published var playerTypes: [PlayerControlType] {
        didSet {
            saveSetupPreferences()
            refreshActivePlayers()
        }
    }
    @Published var colors: [Color] {
        didSet { saveSetupPreferences() }
    }
    @Published var emojis: [String?] {
        didSet { saveSetupPreferences() }
    }
    @Published var currentPlayer: Int = 0 {
        didSet { updateCachedPlayableCells() }
    }
    @Published var myPlayerIndex: Int = 0
    /// 联机房间里每个座位的账号头像（服务器 roomRoster 带来；旧服务器没有这个字段时为空）
    @Published var playerAvatars: [String?] = []
    @Published var hasEntered: [Bool] = Array(repeating: false, count: PlayerPreset.maxPlayers)
    @Published var eliminated: [Bool] = Array(repeating: false, count: PlayerPreset.maxPlayers) {
        didSet { updateCachedPlayableCells() }
    }
    @Published var isProcessingCascade: Bool = false
    @Published var winnerIndex: Int? = nil
    @Published var showControlSheet: Bool = false
    @Published var showArchivePickerSheet: Bool = false
    @Published var flyingOrbs: [FlyingOrb] = []
    @Published var emphasizedCells: Set<Int> = [] {
        didSet { emphasisChangedAt = Date() }
    }
    /// 流畅模式 Canvas 棋盘用来算弹跳缩放的时间点（不触发刷新）。
    private(set) var emphasisChangedAt: Date = .distantPast
    @Published var showDisconnectedAlert: Bool = false
    /// Guest-side lock while the server reports the host as temporarily disconnected.
    @Published var isWaitingForHost: Bool = false
    @Published var disconnectedMessage: String = "房主已断开连接，对局已自动结束。"
    @Published var activeOnlineMode: ActiveOnlineMode = .none
    /// 唯一的“当前是哪种对局”来源。开始任何对局都要显式设置；
    /// WebSocket 连接状态只管网络（为重连保留的会话不代表在联机模式）。
    @Published private(set) var gameMode: GameMode = .duel

    var isLocalDuelMode: Bool { gameMode == .duel }

    /// 本地对弈 / 派对：如果还留着联机会话，先正式离开房间，保证本地棋步不会发到房间里。
    func enterLocalMode(_ mode: GameMode) {
        precondition(mode != .online, "use enterOnlineMode()")
        if gameMode == .online || activeOnlineMode != .none || WebSocketNetworkManager.shared.isConnected {
            leaveOnlineMode()
        }
        gameMode = mode
    }

    /// 创建 / 加入联机房间时调用。
    func enterOnlineMode() {
        lastLocalMode = gameMode == .online ? lastLocalMode : gameMode
        activeOnlineMode = .remoteWS
        gameMode = .online
    }

    /// 离开房间（断开网络、退出联机模式，回到之前的本地模式）。
    func leaveOnlineMode() {
        activeOnlineMode = .none
        WebSocketNetworkManager.shared.disconnect()
        if gameMode == .online { gameMode = lastLocalMode }
    }

    private var lastLocalMode: GameMode = .duel
    @Published private(set) var localDuelMoveCount = 0
    @Published private(set) var matchStartedAt: Date = Date()
    @Published private(set) var currentMoveStartedAt: Date = Date()

    @Published var customBackgroundImage: UIImage? = nil
    @Published var shouldNavigateToGame: Bool = false

    @Published private(set) var isGameInPlay: Bool = false
    @Published private(set) var activePlayerIndices: [Int] = []
    @Published private(set) var playableCells: Set<Int> = []
    @Published private(set) var cachedOrbCounts: [Int: Int] = [:]

    private var lastReceivedSeqID: UInt64 = 0
    private var isApplyingRoomConfiguration = false
    private var currentGameSessionID: UUID = UUID()
    private var actionQueue: [(Int, Int, Int)] = []
    private var pendingStateSnapshot: P2PPacket? = nil
    private var onlineSnapshotRetryWorkItem: DispatchWorkItem? = nil
    private var onlineSnapshotRetryCount = 0

    private var wsCancellable: AnyCancellable? = nil
    private var aiTask: Task<Void, Never>? = nil
    /// 预先思考（Ponder.swift）：后台任务 + 已经算好的 Bot 应手。
    private var ponderTask: Task<Void, Never>? = nil
    /// 对弈引擎（Nov15DuelSearch）的预先思考：单线程任务 + 本局共用的置换表/迭代结果。
    private var ponderJob: PonderJob? = nil
    private var duelSearchCache = Nov15DuelSearch.SearchCache()
    private var ponderCache: [PonderKey: (Int, Int)] = [:]
    private var ponderObservers: [NSObjectProtocol] = []
    private var ponderGeneration = 0
    private var saveWorkItem: DispatchWorkItem? = nil
    private var isRestoringArchive = false
    /// Set while re-applying the server's replayed startGame after a room resume, so the
    /// match recorder keeps the replay/record it already started for this match.
    private var suppressReplayRestart = false

    var validPlayerCount: Int {
        playerTypes.filter { $0.isEnabled }.count
    }

    var canStartGame: Bool {
        validPlayerCount >= 2
    }

    func beginGame() {
        if !isGameInPlay {
            matchStartedAt = Date()
            currentMoveStartedAt = matchStartedAt
        }
        isGameInPlay = true
        checkAndRunAITurn()
    }

    func endGame() {
        isGameInPlay = false
        cancelPondering()
    }

    private func refreshActivePlayers() {
        self.activePlayerIndices = playerTypes.enumerated().compactMap { $1 != .disabled ? $0 : nil }
    }

    func prepareLobbyForHosting() {
        self.playerTypes = [.human, .disabled, .disabled, .disabled, .disabled, .disabled, .disabled, .disabled]
        self.playerNames[0] = PlayerProfile.shared.myNickname
        self.myPlayerIndex = 0
        self.refreshActivePlayers()
    }

    func updateLocalPlayerName(at index: Int, to name: String) {
        guard (0..<PlayerPreset.maxPlayers).contains(index) else { return }
        var names = localPlayerNames
        names[index] = name
        localPlayerNames = names
        UserDefaults.standard.set(names, forKey: "CW_Saved_PlayerNames")
        if !isOnlineMultiplayer && activeOnlineMode == .none {
            playerNames[index] = name
        }
    }

    func prepareLocalPlayerNamesForGame() {
        guard !isOnlineMultiplayer else { return }
        playerNames = localPlayerNames
    }

    /// 是否在联机对局 / 房间里：只看 gameMode，不看连接状态（重连期间仍算联机）。
    var isOnlineMultiplayer: Bool { gameMode == .online }

    /// 真正能收发房间消息：联机模式且连接着。
    var isOnlineLinked: Bool { gameMode == .online && WebSocketNetworkManager.shared.isConnected }

    func validSelectableTypes(forPlayerIndex idx: Int, isInLobby: Bool = false) -> [PlayerControlType] {
        guard idx >= 0 && idx < playerTypes.count else { return [] }
        let isOnline = isOnlineMultiplayer
        // Online seats are assigned by the room; no participant may change a seat's role.
        if isOnline { return [] }

        if !isOnline && !isInLobby && !isGameInPlay {
            // Bot 3 is offered in local party setup too (paranoid search for
            // 3+ seats, Nov15 duel search when two remain). Not online.
            return [.human, .mathNightmare, .enhancedNightmare, .driveBot, .disabled]
        }

        let isSeat0 = (idx == 0)
        let isMySeat = isOnline && (idx == myPlayerIndex)
        return PlayerControlType.allCases.filter { type in
            if (isSeat0 || isMySeat) && type == .disabled { return false }
            if isGameInPlay { return type == playerTypes[idx] || type.isAI || type == .human }
            if type == .p2pNetwork { return isOnline || isInLobby }
            return true
        }
    }

    private func updateCachedPlayableCells() {
        guard boardSize > 0, board.count == boardSize, board.first?.count == boardSize else {
            self.playableCells = []
            return
        }

        guard currentPlayer >= 0 && currentPlayer < PlayerPreset.maxPlayers,
              currentPlayer < eliminated.count,
              !eliminated[currentPlayer] else {
            self.playableCells = []
            return
        }

        let ownsAny = board.contains { $0.contains { $0.owner == currentPlayer } }
        var indices = Set<Int>()
        for r in 0..<boardSize {
            for c in 0..<boardSize {
                let cell = board[r][c]
                let idx = r * boardSize + c
                if ownsAny ? (cell.owner == currentPlayer) : (cell.owner == nil) {
                    indices.insert(idx)
                }
            }
        }
        self.playableCells = indices
    }

    private func recalculateOrbCounts() {
        var counts = [Int: Int]()
        for row in board {
            for cell in row {
                if let o = cell.owner {
                    counts[o, default: 0] += cell.count
                }
            }
        }
        if self.cachedOrbCounts != counts {
            self.cachedOrbCounts = counts
        }
    }

    private func adjustOrbCount(for player: Int?, delta: Int) {
        guard let p = player else { return }
        let current = cachedOrbCounts[p, default: 0]
        let newValue = current + delta
        cachedOrbCounts[p] = max(0, newValue)
    }

    init() {
        let savedSize = UserDefaults.standard.integer(forKey: "CW_Saved_BoardSize")
        self.boardSize = (savedSize >= 5 && savedSize <= 12) ? savedSize : 8
        self.isRandomFirstPlayer = UserDefaults.standard.object(forKey: "CW_Saved_IsRandomFirst") as? Bool ?? true

        let savedAILevel = UserDefaults.standard.integer(forKey: "CW_Saved_AIDifficultyLevel")
        self.aiDifficultyLevel = AIDifficultyLevel(rawValue: savedAILevel) ?? .balanced

        if let data = UserDefaults.standard.data(forKey: "CW_Saved_PlayerTypes"),
           let decoded = try? JSONDecoder().decode([PlayerControlType].self, from: data),
           decoded.count == PlayerPreset.maxPlayers {
            self.playerTypes = decoded.map { type in
                (type.rawValue.contains("NPU")) ? .enhancedNightmare : type
            }
        } else {
            self.playerTypes = [
                .human, .mathNightmare, .disabled, .disabled,
                .disabled, .disabled, .disabled, .disabled
            ]
        }

        let savedPlayerNames: [String]
        if let namesArray = UserDefaults.standard.stringArray(forKey: "CW_Saved_PlayerNames"),
           namesArray.count == PlayerPreset.maxPlayers {
            savedPlayerNames = namesArray
        } else {
            savedPlayerNames = PlayerPreset.defaultNames
        }
        self.localPlayerNames = savedPlayerNames
        self.playerNames = savedPlayerNames

        if let hexArray = UserDefaults.standard.stringArray(forKey: "CW_Saved_PlayerColors"),
           hexArray.count == PlayerPreset.maxPlayers {
            self.colors = hexArray.map { Color(hex: $0) }
        } else {
            self.colors = PlayerPreset.defaultColors
        }

        if let savedEmojis = UserDefaults.standard.stringArray(forKey: "CW_Saved_PlayerEmojis"),
           savedEmojis.count == PlayerPreset.maxPlayers {
            self.emojis = savedEmojis.map { $0.isEmpty ? nil : $0 }
        } else {
            self.emojis = Array(repeating: nil, count: PlayerPreset.maxPlayers)
        }

        let backgroundURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CW_CustomBackground.jpg")
        if let imgData = try? Data(contentsOf: backgroundURL), let img = UIImage(data: imgData) {
            self.customBackgroundImage = img
        } else if let legacyData = UserDefaults.standard.data(forKey: "CW_Saved_CustomBackground"),
                  let img = UIImage(data: legacyData) {
            self.customBackgroundImage = img
        } else {
            self.customBackgroundImage = nil
        }

        self.activePlayerIndices = self.playerTypes.enumerated().compactMap { $1 != .disabled ? $0 : nil }
        self.playableCells = []

        setupWebSocketListener()
        resetGame()
    }

    func saveCustomBackground(_ image: UIImage?) {
        self.customBackgroundImage = image
        let backgroundURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CW_CustomBackground.jpg")
        if let image, let data = image.jpegData(compressionQuality: 0.72) {
            if (try? data.write(to: backgroundURL, options: .atomic)) != nil {
                UserDefaults.standard.removeObject(forKey: "CW_Saved_CustomBackground")
            }
        } else {
            UserDefaults.standard.removeObject(forKey: "CW_Saved_CustomBackground")
            try? FileManager.default.removeItem(at: backgroundURL)
        }
    }

    func saveCurrentGameArchive() {
        let archive = GameSaveArchive(
            id: UUID(),
            date: Date(),
            boardSize: boardSize,
            currentPlayer: currentPlayer,
            playerNames: playerNames,
            playerTypes: playerTypes,
            colorsHex: colors.map { $0.toHex() },
            emojis: emojis,
            board: board,
            hasEntered: hasEntered,
            eliminated: eliminated,
            localDuelMoveCount: localDuelMoveCount
        )
        var list = loadAllArchives()
        list.insert(archive, at: 0)
        if let encoded = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(encoded, forKey: "CW_Saved_Game_Archives")
        }
    }

    func loadAllArchives() -> [GameSaveArchive] {
        guard let data = UserDefaults.standard.data(forKey: "CW_Saved_Game_Archives"),
              let list = try? JSONDecoder().decode([GameSaveArchive].self, from: data) else {
            return []
        }
        return list
    }

    func restoreArchive(_ archive: GameSaveArchive) {
        isRestoringArchive = true
        defer { isRestoringArchive = false }
        self.boardSize = archive.boardSize
        self.currentPlayer = archive.currentPlayer
        self.playerNames = archive.playerNames
        self.playerTypes = archive.playerTypes
        self.colors = archive.colorsHex.map { Color(hex: $0) }
        self.emojis = archive.emojis
        self.board = archive.board
        self.hasEntered = archive.hasEntered
        self.eliminated = archive.eliminated
        self.localDuelMoveCount = archive.localDuelMoveCount ?? 0
        self.recalculateOrbCounts()
        self.refreshActivePlayers()
        self.updateCachedPlayableCells()
        MatchRecorder.shared.beginRestored(self)
        self.beginGame()
    }

    func deleteArchive(at indexSet: IndexSet) {
        var list = loadAllArchives()
        list.remove(atOffsets: indexSet)
        if let encoded = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(encoded, forKey: "CW_Saved_Game_Archives")
        }
    }

    private func setupWebSocketListener() {
        wsCancellable?.cancel()
        wsCancellable = WebSocketNetworkManager.shared.packetSubject
            .receive(on: DispatchQueue.main)
            .sink { [weak self] packet in
                self?.handleIncomingPacket(packet)
            }
    }

    private func handleIncomingPacket(_ packet: P2PPacket) {
        // 不在联机模式（比如已经开了本地对局）时，房间消息一律不碰本地棋盘。
        guard gameMode == .online else { return }
        if packet.action == .roomJoined {
            // A new room has a new sequence stream; reset before applying its first packet.
            lastReceivedSeqID = 0
        }
        if packet.action != .ping && packet.action != .ack && packet.action != .roomClosed {
            guard packet.sequenceID > self.lastReceivedSeqID else { return }
            self.lastReceivedSeqID = packet.sequenceID
        }

        switch packet.action {
        case .roomJoined:
            guard let seat = packet.playerIndex else { return }
            self.myPlayerIndex = seat
            if WebSocketNetworkManager.shared.isHost {
                if seat > 0 { self.playerTypes[seat] = .p2pNetwork }
            } else {
                self.playerTypes[seat] = .human
            }
            if let names = packet.playerNames { self.playerNames = names }
            self.sendMyAvatarToRoom()
            if let types = packet.playerTypes {
                for i in 0..<min(types.count, self.playerTypes.count) where i != seat {
                    if WebSocketNetworkManager.shared.isHost, types[i] == .p2pNetwork { self.playerTypes[i] = .p2pNetwork }
                }
            }
            self.refreshActivePlayers()
            if WebSocketNetworkManager.shared.isHost { self.syncRoomConfigToPeers() }
            if WebSocketNetworkManager.shared.isHost {
                self.isWaitingForHost = false
                // After a host resume, continue any AI turn that was interrupted by the suspension.
                if self.isGameInPlay && !self.isProcessingCascade { self.checkAndRunAITurn() }
            }

        case .hostDisconnected:
            // A temporarily suspended host is recoverable; keep the guest's match on screen.
            self.disconnectedMessage = packet.message ?? "房主暂时断线，棋局等待恢复。"
            self.isWaitingForHost = true

        case .hostReconnected:
            self.disconnectedMessage = packet.message ?? "房主已恢复连接，正在同步棋局。"
            self.isWaitingForHost = false

        case .roomRoster:
            if let avatars = packet.playerAvatars { self.playerAvatars = avatars }
            if let names = packet.playerNames {
                for i in 0..<min(names.count, self.playerNames.count) where !names[i].isEmpty { self.playerNames[i] = names[i] }
            }
            if let types = packet.playerTypes {
                for i in 0..<min(types.count, self.playerTypes.count) {
                    if WebSocketNetworkManager.shared.isHost {
                        if types[i] == .p2pNetwork { self.playerTypes[i] = .p2pNetwork }
                    } else if i == self.myPlayerIndex {
                        self.playerTypes[i] = .human
                    }
                }
            }
            self.refreshActivePlayers()
            if WebSocketNetworkManager.shared.isHost { self.syncRoomConfigToPeers() }

        case .renamePlayer:
            if let seat = packet.playerIndex, seat >= 0, seat < self.playerNames.count,
               let nickname = packet.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nickname.isEmpty {
                self.playerNames[seat] = String(nickname.prefix(32))
            }

        case .playerLeft:
            if let seat = packet.playerIndex, seat >= 0, seat < self.playerTypes.count, WebSocketNetworkManager.shared.isHost {
                self.playerTypes[seat] = self.isGameInPlay ? .mathNightmare : .disabled
                self.playerNames[seat] = self.isGameInPlay ? "AI 玩家\(seat + 1)" : PlayerPreset.defaultNames[seat]
                self.refreshActivePlayers()
                self.syncRoomConfigToPeers()
                if self.currentPlayer == seat && !self.isProcessingCascade { self.checkAndRunAITurn() }
            }

        case .roomClosed:
            self.isWaitingForHost = false
            self.disconnectedMessage = packet.message ?? "房主已断开连接，对局已自动结束。"
            self.showDisconnectedAlert = true
            self.exitToMenu()

        case .roomError:
            break

        case .playerMove:
            if let r = packet.row, let c = packet.col, let pIdx = packet.playerIndex,
               pIdx == self.currentPlayer,
               r >= 0, r < self.boardSize, c >= 0, c < self.boardSize,
               self.playableCells.contains(r * self.boardSize + c) {
                if isOnlineLinked && !WebSocketNetworkManager.shared.isHost {
                    self.beginOnlineSnapshotRecovery()
                }
                self.enqueueNetworkMove(row: r, column: c, player: pIdx)
            } else if WebSocketNetworkManager.shared.isHost {
                self.broadcastFullStateSnapshot()
            }

        case .syncRequest:
            if (WebSocketNetworkManager.shared.isHost) && !self.isProcessingCascade {
                self.broadcastFullStateSnapshot()
            }

        case .hostConfig:
            // The server echoes its canonical config to every client, including the host.
            // Applying that echo must not send another hostConfig and create a feedback loop.
            isApplyingRoomConfiguration = true
            if let names = packet.playerNames { self.playerNames = names }
            if let types = packet.playerTypes { self.playerTypes = types }
            if isOnlineLinked && !WebSocketNetworkManager.shared.isHost,
               self.myPlayerIndex >= 0, self.myPlayerIndex < self.playerTypes.count {
                self.playerTypes[self.myPlayerIndex] = .human
            }
            if let hexes = packet.colorsHex { self.colors = hexes.map { Color(hex: $0) } }
            if let ems = packet.emojis { self.emojis = ems }
            // WebSocket hosts own their pending lobby selection. The server echoes each
            // canonical hostConfig to everyone, including the host; a delayed older echo
            // must not roll the host's slider back while guests still consume that config.
            if !(isOnlineLinked && WebSocketNetworkManager.shared.isHost),
               let sz = packet.boardSize, (5...12).contains(sz) {
                self.boardSize = sz
            }
            if let rnd = packet.isRandomFirstPlayer { self.isRandomFirstPlayer = rnd }
            if let aiLvl = packet.aiLevelRaw, let level = AIDifficultyLevel(rawValue: aiLvl) { self.aiDifficultyLevel = level }
            isApplyingRoomConfiguration = false
            self.refreshActivePlayers()

        case .startGame:
            if let size = packet.boardSize, (5...12).contains(size) {
                self.boardSize = size
            }
            if let names = packet.playerNames {
                self.playerNames = names
            }
            if let types = packet.playerTypes {
                self.playerTypes = types
            }
            // The server roster describes connected remote seats as network players;
            // locally, this device must control its own seat as a human.
            if isOnlineLinked,
               !WebSocketNetworkManager.shared.isHost,
               self.myPlayerIndex >= 0, self.myPlayerIndex < self.playerTypes.count {
                self.playerTypes[self.myPlayerIndex] = .human
            }
            self.refreshActivePlayers()
            if let firstP = packet.firstPlayerIndex {
                // After a room resume the server replays the original startGame packet before the
                // board snapshot. Keep the running match clock instead of restarting it at 0:00.
                let isResumeReplay = self.isGameInPlay
                    && (WebSocketNetworkManager.shared.lastResumeStartedAt.map { Date().timeIntervalSince($0) < 30 } ?? false)
                let keptMatchStart = self.matchStartedAt
                let keptMoveStart = self.currentMoveStartedAt
                self.suppressReplayRestart = isResumeReplay
                self.resetGame(chosenFirstPlayer: firstP)
                self.suppressReplayRestart = false
                self.beginGame()
                WebSocketNetworkManager.shared.lastResumeStartedAt = nil
                if isResumeReplay {
                    self.matchStartedAt = keptMatchStart
                    self.currentMoveStartedAt = keptMoveStart
                }
                self.shouldNavigateToGame = true
            }

        case .stateSnapshot:
            if packet.compactBoardSnapshot != nil && packet.currentTurnIndex != nil {
                stopOnlineSnapshotRecovery()
            }
            if isProcessingCascade {
                pendingStateSnapshot = packet
            } else {
                applyAuthoritativeSnapshot(packet)
            }

        default:
            break
        }
    }

    func renameMyPlayer(to proposedName: String) {
        let name = String(proposedName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard !name.isEmpty else { return }
        PlayerProfile.shared.myNickname = name
        let seat = isOnlineLinked
            ? WebSocketNetworkManager.shared.playerIndex
            : myPlayerIndex
        guard seat >= 0 && seat < playerNames.count else { return }
        myPlayerIndex = seat
        if isOnlineMultiplayer {
            playerNames[seat] = name
        } else {
            updateLocalPlayerName(at: seat, to: name)
        }

        if isOnlineLinked {
            let sequence = WebSocketNetworkManager.shared.getNextSequenceID()
            var packet = P2PPacket(sequenceID: sequence, action: .renamePlayer, senderID: name)
            packet.playerIndex = seat
            packet.nickname = name
            WebSocketNetworkManager.shared.sendPacket(packet)
        }
    }

    /// 把自己的账号头像告诉房间（只发照片或表情头像；没登录就发空，清掉旧的）
    func sendMyAvatarToRoom() {
        let avatar = AccountStore.shared.user?.avatar ?? ""
        var packet = P2PPacket(sequenceID: WebSocketNetworkManager.shared.getNextSequenceID(), action: .setAvatar, senderID: PlayerProfile.shared.myNickname)
        packet.avatar = (avatar.hasPrefix("data:image") || avatar.hasPrefix("emoji:")) && avatar.count <= 48_000 ? avatar : ""
        WebSocketNetworkManager.shared.sendPacket(packet)
    }

    private func beginOnlineSnapshotRecovery() {
        guard isOnlineLinked, !WebSocketNetworkManager.shared.isHost else { return }
        onlineSnapshotRetryWorkItem?.cancel()
        onlineSnapshotRetryCount = 0
        scheduleOnlineSnapshotRetry()
    }

    private func scheduleOnlineSnapshotRetry() {
        guard isOnlineLinked, !WebSocketNetworkManager.shared.isHost,
              onlineSnapshotRetryCount < 6 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, isOnlineLinked,
                  !WebSocketNetworkManager.shared.isHost else { return }
            self.onlineSnapshotRetryCount += 1
            var packet = P2PPacket(
                sequenceID: WebSocketNetworkManager.shared.getNextSequenceID(),
                action: .syncRequest,
                senderID: PlayerProfile.shared.myNickname
            )
            packet.roomCode = WebSocketNetworkManager.shared.currentRoomCode
            WebSocketNetworkManager.shared.sendPacket(packet)
            self.scheduleOnlineSnapshotRetry()
        }
        onlineSnapshotRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func stopOnlineSnapshotRecovery() {
        onlineSnapshotRetryWorkItem?.cancel()
        onlineSnapshotRetryWorkItem = nil
        onlineSnapshotRetryCount = 0
    }

    private func applyAuthoritativeSnapshot(_ packet: P2PPacket) {
        guard let compactSnap = packet.compactBoardSnapshot, let turnP = packet.currentTurnIndex,
              (0..<PlayerPreset.maxPlayers).contains(turnP) else { return }
        stopOnlineSnapshotRecovery()
        if let size = packet.boardSize, (5...12).contains(size), size != boardSize {
            boardSize = size
            updateCachedPlayableCells()
        }
        if let names = packet.playerNames { self.playerNames = names }
        if let types = packet.playerTypes { self.playerTypes = types }
        if isOnlineLinked && !WebSocketNetworkManager.shared.isHost,
           self.myPlayerIndex >= 0, self.myPlayerIndex < self.playerTypes.count {
            self.playerTypes[self.myPlayerIndex] = .human
        }
        var grid = [[Cell]](repeating: [Cell](repeating: Cell(owner: nil, count: 0), count: self.boardSize), count: self.boardSize)
        for item in compactSnap {
            let r = Int(item.r)
            let c = Int(item.c)
            if r >= 0 && r < self.boardSize && c >= 0 && c < self.boardSize {
                grid[r][c] = Cell(owner: item.owner < 0 ? nil : Int(item.owner), count: Int(item.count))
            }
        }
        self.board = grid
        if let entered = packet.hasEnteredSnapshot { self.hasEntered = entered }
        if let elim = packet.eliminatedSnapshot { self.eliminated = elim }
        self.refreshActivePlayers()
        self.recalculateOrbCounts()
        self.currentPlayer = turnP
        if WebSocketNetworkManager.shared.isHost {
            self.checkAndRunAITurn()
        }
    }

    func syncRoomConfigToPeers() {
        let isHost = WebSocketNetworkManager.shared.isHost
        let isConn = isOnlineLinked
        guard isHost && isConn else { return }

        let seq = UInt64.random(in: 1...999999)
        var packet = P2PPacket(sequenceID: seq, action: .hostConfig, senderID: PlayerProfile.shared.myNickname)
        packet.boardSize = boardSize
        packet.isRandomFirstPlayer = isRandomFirstPlayer
        packet.playerNames = playerNames
        packet.playerTypes = playerTypes
        packet.colorsHex = colors.map { $0.toHex() }
        packet.emojis = emojis
        packet.aiLevelRaw = aiDifficultyLevel.rawValue

        if isOnlineLinked {
            WebSocketNetworkManager.shared.sendPacket(packet)
        }
    }

    private func broadcastFullStateSnapshot() {
        let isHost = WebSocketNetworkManager.shared.isHost
        let isConn = isOnlineLinked
        guard isHost && isConn else { return }

        var compactList = [CompactCellSnapshot]()
        for r in 0..<boardSize {
            for c in 0..<boardSize {
                let cell = board[r][c]
                if cell.count > 0 {
                    compactList.append(CompactCellSnapshot(r: r, c: c, owner: cell.owner, count: cell.count))
                }
            }
        }

        let seq = UInt64.random(in: 1...999999)
        var packet = P2PPacket(sequenceID: seq, action: .stateSnapshot, senderID: PlayerProfile.shared.myNickname)
        packet.playerNames = playerNames
        packet.playerTypes = playerTypes
        packet.compactBoardSnapshot = compactList
        packet.currentTurnIndex = currentPlayer
        packet.hasEnteredSnapshot = hasEntered
        packet.eliminatedSnapshot = eliminated

        if isOnlineLinked {
            WebSocketNetworkManager.shared.sendPacket(packet)
        }
    }

    func flushSetupPreferences() { saveSetupPreferences() }

    private func saveSetupPreferences() {
        guard !isRestoringArchive else { return }
        if !isLocalDuelMode, let encoded = try? JSONEncoder().encode(playerTypes) {
            UserDefaults.standard.set(encoded, forKey: "CW_Saved_PlayerTypes")
        }
        UserDefaults.standard.set(colors.map { $0.toHex() }, forKey: "CW_Saved_PlayerColors")
        UserDefaults.standard.set(emojis.map { $0 ?? "" }, forKey: "CW_Saved_PlayerEmojis")
    }

    private func debounceSave() { saveSetupPreferences() }

    func tryUpdatePlayerEmoji(at index: Int, newEmoji: String?) -> Bool {
        guard index >= 0 && index < PlayerPreset.maxPlayers, index < emojis.count else { return false }
        if let rawEmoji = newEmoji, !rawEmoji.isEmpty {
            let normalized = rawEmoji.precomposedStringWithCanonicalMapping
            for i in 0..<PlayerPreset.maxPlayers where i != index {
                if let existing = emojis[safe: i], let existingStr = existing, existingStr.precomposedStringWithCanonicalMapping == normalized {
                    return false
                }
            }
            emojis[index] = normalized
        } else {
            emojis[index] = nil
        }
        syncRoomConfigToPeers()
        return true
    }

    func updatePlayerColor(at index: Int, newColor: Color) {
        guard index >= 0 && index < colors.count else { return }
        colors[index] = newColor
        for otherIdx in 0..<PlayerPreset.maxPlayers where otherIdx != index {
            if colors[safe: otherIdx]?.isSimilar(to: newColor) == true {
                if let alternative = PlayerPreset.palettePool.first(where: { poolColor in
                    !colors.contains(where: { $0.isSimilar(to: poolColor) })
                }) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                        colors[otherIdx] = alternative
                    }
                }
            }
        }
        syncRoomConfigToPeers()
    }

    func resetGame(chosenFirstPlayer: Int? = nil) {
        defer { if !suppressReplayRestart { MatchRecorder.shared.begin(self) } }
        currentGameSessionID = UUID()
        stopOnlineSnapshotRecovery()
        pendingStateSnapshot = nil
        aiTask?.cancel()
        aiTask = nil
        cancelPondering()
        ponderCache.removeAll()
        duelSearchCache = Nov15DuelSearch.SearchCache()
        actionQueue.removeAll()
        flyingOrbs.removeAll()
        emphasizedCells.removeAll()
        board = [[Cell]](repeating: [Cell](repeating: Cell(owner: nil, count: 0), count: boardSize), count: boardSize)
        hasEntered = Array(repeating: false, count: PlayerPreset.maxPlayers)
        eliminated = Array(repeating: false, count: PlayerPreset.maxPlayers)
        winnerIndex = nil
        isProcessingCascade = false
        localDuelMoveCount = 0
        matchStartedAt = Date()
        currentMoveStartedAt = matchStartedAt

        let active = activePlayerIndices
        guard !active.isEmpty else { return }
        let isLocalTwoPlayerDuel = gameMode == .duel && active.count == 2
        if isLocalTwoPlayerDuel {
            let first = active[0]
            let second = active[1]
            board[0][0] = Cell(owner: first, count: 1)
            board[boardSize - 1][boardSize - 1] = Cell(owner: second, count: 1)
            hasEntered[first] = true
            hasEntered[second] = true
            currentPlayer = first
        } else if let chosen = chosenFirstPlayer, active.contains(chosen) {
            currentPlayer = chosen
        } else if isRandomFirstPlayer {
            currentPlayer = active.randomElement() ?? active[0]
        } else {
            currentPlayer = active[0]
        }
        recalculateOrbCounts()

        let isHost = WebSocketNetworkManager.shared.isHost
        let isConn = isOnlineLinked
        if isHost && isConn {
            let seq = UInt64.random(in: 1...999999)
            var startPacket = P2PPacket(sequenceID: seq, action: .startGame, senderID: PlayerProfile.shared.myNickname)
            startPacket.firstPlayerIndex = currentPlayer
            startPacket.boardSize = boardSize
            if isOnlineLinked {
                WebSocketNetworkManager.shared.sendPacket(startPacket)
            }
        }

        updateCachedPlayableCells()
        checkAndRunAITurn()
    }

    func restartCurrentGame() {
        resetGame()
        beginGame()
    }

    func returnToMenuPreservingOnlineSession() {
        shouldNavigateToGame = false
        guard !(isOnlineMultiplayer && activeOnlineMode != .none) else { return }
        exitToMenu()
    }

    private var isRemoteSessionSuspended: Bool {
        guard activeOnlineMode == .remoteWS else { return false }
        return WebSocketNetworkManager.shared.isAwaitingReconnect
            || (isWaitingForHost && !WebSocketNetworkManager.shared.isHost)
    }

    func resumeRemoteRoomIfNeeded() {
        guard activeOnlineMode == .remoteWS, isGameInPlay else { return }
        WebSocketNetworkManager.shared.reconnectAfterForegroundIfNeeded()
    }

    func exitToMenu() {
        playerAvatars = []
        isWaitingForHost = false
        currentGameSessionID = UUID()
        stopOnlineSnapshotRecovery()
        pendingStateSnapshot = nil
        aiTask?.cancel()
        aiTask = nil
        cancelPondering()
        ponderCache.removeAll()
        duelSearchCache = Nov15DuelSearch.SearchCache()
        actionQueue.removeAll()
        flyingOrbs.removeAll()
        emphasizedCells.removeAll()
        isProcessingCascade = false
        endGame()
        shouldNavigateToGame = false
        winnerIndex = nil
        leaveOnlineMode()
    }

    @discardableResult
    func addAIToRemoteLobby() -> Bool {
        guard activeOnlineMode == .remoteWS,
              isOnlineLinked,
              WebSocketNetworkManager.shared.isHost,
              !isGameInPlay,
              let seat = playerTypes.firstIndex(of: .disabled) else { return false }

        return addAIToRemoteLobby(type: .mathNightmare)
    }

    @discardableResult
    func addAIToRemoteLobby(type: PlayerControlType) -> Bool {
        guard type.isAI,
              activeOnlineMode == .remoteWS,
              isOnlineLinked,
              WebSocketNetworkManager.shared.isHost,
              !isGameInPlay,
              let seat = playerTypes.firstIndex(of: .disabled) else { return false }
        playerNames[seat] = "\(type.displayName) \(seat + 1)"
        playerTypes[seat] = type
        syncRoomConfigToPeers()
        return true
    }

    /// 联机大厅：房主在开局前删掉一个 Bot 座位。和网页一样，发 hostConfig 把该座位设为未加入，服务器再把名单同步给所有人。
    @discardableResult
    func removeAIFromRemoteLobby(at seat: Int) -> Bool {
        guard seat > 0, seat < playerTypes.count,
              playerTypes[seat].isAI,
              activeOnlineMode == .remoteWS,
              isOnlineLinked,
              WebSocketNetworkManager.shared.isHost,
              !isGameInPlay else { return false }
        playerTypes[seat] = .disabled
        playerNames[seat] = PlayerPreset.defaultNames[seat]
        refreshActivePlayers()
        syncRoomConfigToPeers()
        return true
    }

    func updatePlayerType(at index: Int, to newType: PlayerControlType, forceInternal: Bool = false) {
        guard index >= 0 && index < PlayerPreset.maxPlayers else { return }
        // Protect the model as well as the UI. Internal disconnect/recovery handling may still update a seat.
        if !forceInternal && isOnlineMultiplayer { return }

        if !forceInternal {
            guard newType != .driveBot || !isOnlineMultiplayer else { return }
            let valids = validSelectableTypes(forPlayerIndex: index, isInLobby: !isGameInPlay)
            guard valids.contains(newType) else { return }
        }

        if index == currentPlayer {
            aiTask?.cancel()
            aiTask = nil
        }
        cancelPondering()

        playerTypes[index] = newType
        syncRoomConfigToPeers()

        if index == currentPlayer && newType.isAI && !isProcessingCascade {
            checkAndRunAITurn()
        }
    }

    func play(row: Int, column: Int, isAIMove: Bool = false) {
        let flatIdx = row * boardSize + column
        guard !isProcessingCascade,
              winnerIndex == nil,
              playableCells.contains(flatIdx),
              playerTypes.indices.contains(currentPlayer) else { return }

        let player = currentPlayer
        // Board taps are human input; they must never impersonate the AI during its turn.
        guard playerTypes[player].isAI == isAIMove else { return }
        // No moves while the remote session is reconnecting or the host is away.
        guard !isRemoteSessionSuspended else { return }
        let isConn = isOnlineLinked
        let isHost = WebSocketNetworkManager.shared.isHost

        if isConn {
            let isMyTurnToControl = (playerTypes[player] == .human && myPlayerIndex == player) || (isHost && playerTypes[player].isAI)
            guard isMyTurnToControl else { return }

            let seq = UInt64.random(in: 1...999999)
            var packet = P2PPacket(sequenceID: seq, action: .playerMove, senderID: PlayerProfile.shared.myNickname)
            packet.row = row
            packet.col = column
            packet.playerIndex = player

            if isOnlineLinked {
                WebSocketNetworkManager.shared.sendPacket(packet)
                if !WebSocketNetworkManager.shared.isHost { beginOnlineSnapshotRecovery() }
            }
        } else {
            guard playerTypes[player] == .human || playerTypes[player].isAI else { return }
        }

        enqueueNetworkMove(row: row, column: column, player: player)
    }

    private func enqueueNetworkMove(row: Int, column: Int, player: Int) {
        actionQueue.append((row, column, player))
        processActionQueue()
    }

    private func processActionQueue() {
        guard !isProcessingCascade && winnerIndex == nil else { return }

        Task { @MainActor in
            while !actionQueue.isEmpty && !isProcessingCascade && winnerIndex == nil {
                let (r, c, p) = actionQueue.removeFirst()
                Haptics.shared.lightImpact()
                await resolveMove(row: r, column: c, player: p)
                if !isProcessingCascade, let snapshot = pendingStateSnapshot {
                    pendingStateSnapshot = nil
                    applyAuthoritativeSnapshot(snapshot)
                }
            }
        }
    }

    private func resolveMove(row: Int, column: Int, player: Int) async {
        isProcessingCascade = true
        // 有人落子：停掉预先思考，把 CPU 让给真正的搜索（已算好的结果保留）
        cancelPondering()

        guard player >= 0 && player < hasEntered.count else {
            isProcessingCascade = false
            return
        }

        let boardBackup = self.board
        let hasEnteredBackup = self.hasEntered
        let isFirst = !hasEntered[player]
        hasEntered[player] = true

        do {
            let addCount = isFirst ? 3 : 1
            withAnimation(.spring(response: 0.22, dampingFraction: 0.62)) {
                if row < board.count && column < board[row].count {
                    let oldOwner = board[row][column].owner
                    if oldOwner != player {
                        adjustOrbCount(for: oldOwner, delta: -board[row][column].count)
                        adjustOrbCount(for: player, delta: board[row][column].count + addCount)
                    } else {
                        adjustOrbCount(for: player, delta: addCount)
                    }

                    board[row][column].owner = player
                    board[row][column].count += addCount
                    emphasizedCells = [row * boardSize + column]
                }
            }

            try await Task.sleep(nanoseconds: 210_000_000)

            var wave: [(Int, Int)] = (row < board.count && column < board[row].count && board[row][column].count >= 4) ? [(row, column)] : []
            let dirs = [(-1,0), (1,0), (0,-1), (0,1)]

            while !wave.isEmpty {
                try Task.checkCancellation()
                let exploding = wave
                emphasizedCells = Set(exploding.map { $0.0 * boardSize + $0.1 })
                try await Task.sleep(nanoseconds: 85_000_000)

                var transfers: [FlyingOrb] = []
                for (r, c) in exploding {
                    for (dr, dc) in dirs {
                        let nr = r + dr, nc = c + dc
                        if (0..<boardSize).contains(nr) && (0..<boardSize).contains(nc) {
                            transfers.append(FlyingOrb(
                                player: player,
                                fromRow: r, fromColumn: c,
                                toRow: nr, toColumn: nc
                            ))
                        }
                    }
                }

                withAnimation(.easeIn(duration: 0.07)) {
                    for (r, c) in exploding {
                        if r < board.count && c < board[r].count {
                            board[r][c].count -= 4
                            let newOwner = board[r][c].count == 0 ? nil : player
                            board[r][c].owner = newOwner
                            adjustOrbCount(for: player, delta: -4)
                        }
                    }
                    flyingOrbs = transfers
                }
                try await Task.sleep(nanoseconds: 30_000_000)

                withAnimation(.easeOut(duration: 0.16)) {
                    for i in flyingOrbs.indices {
                        flyingOrbs[i].arrived = true
                        flyingOrbs[i].arrivedAt = Date()
                    }
                }
                try await Task.sleep(nanoseconds: 165_000_000)

                var changed = Set<Int>()
                withAnimation(.spring(response: 0.18, dampingFraction: 0.68)) {
                    for orb in flyingOrbs {
                        if orb.toRow < board.count && orb.toColumn < board[orb.toRow].count {
                            let oldOwner = board[orb.toRow][orb.toColumn].owner
                            let oldCount = board[orb.toRow][orb.toColumn].count

                            if oldOwner != player {
                                adjustOrbCount(for: oldOwner, delta: -oldCount)
                                adjustOrbCount(for: player, delta: oldCount + 1)
                            } else {
                                adjustOrbCount(for: player, delta: 1)
                            }

                            board[orb.toRow][orb.toColumn].owner = player
                            board[orb.toRow][orb.toColumn].count += 1
                            changed.insert(orb.toRow * boardSize + orb.toColumn)
                        }
                    }
                    flyingOrbs = []
                    emphasizedCells = changed
                }
                try await Task.sleep(nanoseconds: 120_000_000)

                wave = changed.compactMap {
                    let r = $0 / boardSize
                    let c = $0 % boardSize
                    if r < board.count && c < board[r].count {
                        return board[r][c].count >= 4 ? (r, c) : nil
                    }
                    return nil
                }
            }

            emphasizedCells = []
            updateEliminationStatus()
            recalculateOrbCounts()

            isProcessingCascade = false
            localDuelMoveCount += 1
            currentMoveStartedAt = Date()
            MatchRecorder.shared.recordMove(self, row: row, column: column, player: player)

            if checkGameOver() {
                endGame()
                MatchRecorder.shared.finish(self)
            } else {
                advanceToNextTurn()
            }
            if WebSocketNetworkManager.shared.isHost && isOnlineLinked {
                broadcastFullStateSnapshot()
            }
        } catch {
            self.board = boardBackup
            self.hasEntered = hasEnteredBackup
            emphasizedCells = []
            flyingOrbs = []
            recalculateOrbCounts()
            isProcessingCascade = false
        }
    }

    private func updateEliminationStatus() {
        var appears = [Bool](repeating: false, count: PlayerPreset.maxPlayers)
        for row in board {
            for cell in row {
                if let o = cell.owner, o >= 0, o < PlayerPreset.maxPlayers { appears[o] = true }
            }
        }
        for p in activePlayerIndices {
            if p < hasEntered.count && p < eliminated.count {
                if hasEntered[p] && !appears[p] {
                    eliminated[p] = true
                }
            }
        }
    }

    private func checkGameOver() -> Bool {
        let alive = activePlayerIndices.filter { $0 < eliminated.count && !eliminated[$0] }
        let allEnteredOrEliminated = activePlayerIndices.allSatisfy { $0 < hasEntered.count && $0 < eliminated.count && (hasEntered[$0] || eliminated[$0]) }

        if allEnteredOrEliminated && alive.count <= 1 {
            winnerIndex = alive.first
            Haptics.shared.heavyImpact()
            return true
        }
        return false
    }

    private func advanceToNextTurn() {
        let active = activePlayerIndices
        guard !active.isEmpty, let idx = active.firstIndex(of: currentPlayer) else { return }

        var nextIdx = (idx + 1) % active.count
        var loopCount = 0

        while loopCount < active.count {
            let p = active[nextIdx]
            if p < eliminated.count && p < playerTypes.count {
                if !eliminated[p] && playerTypes[p] != .disabled {
                    break
                }
            }
            nextIdx = (nextIdx + 1) % active.count
            loopCount += 1
        }

        currentPlayer = active[nextIdx]
        checkAndRunAITurn()
    }

    private func checkAndRunAITurn() {
        aiTask?.cancel()
        cancelPondering()

        guard isGameInPlay else { return }
        guard !isRemoteSessionSuspended else { return }

        let isWS = isOnlineLinked
        if isWS && !WebSocketNetworkManager.shared.isHost {
            return
        }

        guard winnerIndex == nil else { return }
        guard currentPlayer < playerTypes.count else { return }
        let currentType = playerTypes[currentPlayer]
        guard currentType.isAI else {
            startPonderingIfEnabled()
            return
        }

        let sessionID = self.currentGameSessionID
        let targetPlayer = self.currentPlayer

        aiTask = Task(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if Task.isCancelled { return }

            let isCurrentTurnValid = await MainActor.run {
                return self.currentGameSessionID == sessionID &&
                       self.currentPlayer == targetPlayer &&
                       self.isGameInPlay &&
                       !self.isProcessingCascade
            }
            guard isCurrentTurnValid else { return }

            // 双人「入门」：包在 Bot 3 规则外的弱化外壳，不经过引擎搜索
            if currentType == .driveBot && self.isLocalDuelMode && !isWS && activePlayerIndices.count == 2
                && self.duelBotStrength == DuelBeginnerBot.strength {
                let snapshot = (board: board, players: activePlayerIndices, entered: hasEntered)
                let move = await Task.detached(priority: .userInitiated) {
                    DuelBeginnerBot.pick(board: snapshot.board, activePlayers: snapshot.players,
                                         currentPlayer: targetPlayer, hasEntered: snapshot.entered)
                }.value
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let move, !Task.isCancelled {
                    await MainActor.run {
                        if self.currentGameSessionID == sessionID && self.currentPlayer == targetPlayer && self.isGameInPlay {
                            self.play(row: move.0, column: move.1, isAIMove: true)
                        }
                    }
                }
                return
            }

            // 预先思考命中：局面和所有参数完全一样，直接用后台已经算好的这一步
            if PonderSettings.shared.isOn, let pondered = self.ponderCache[self.ponderKey(player: targetPlayer, type: currentType, isWS: isWS)] {
                if !Task.isCancelled {
                    if self.currentGameSessionID == sessionID && self.currentPlayer == targetPlayer && self.isGameInPlay {
                        self.play(row: pondered.0, column: pondered.1, isAIMove: true)
                    }
                }
                return
            }

            // 预先思考开着：先等后台线程停下，再把本局共用的缓存交给对弈引擎（从已算好的最深一层继续）。
            var duelCache: Nov15DuelSearch.SearchCache? = nil
            if PonderSettings.shared.isOn,
               GameModel.usesDuelEngine(type: currentType, activePlayers: activePlayerIndices,
                                        isLocalDuelMode: self.isLocalDuelMode, isWS: isWS, duelStrength: self.duelBotStrength) {
                if let job = self.ponderJob {
                    job.cancel()
                    await job.waitUntilFinished()
                    if self.ponderJob === job { self.ponderJob = nil }
                }
                if Task.isCancelled { return }
                duelCache = self.duelSearchCache
            }

            let solver = GameModel.makeBotSolver(
                boardSize: boardSize,
                activePlayers: activePlayerIndices,
                currentPlayer: targetPlayer,
                playerType: currentType,
                aiLevel: aiDifficultyLevel,
                board: board,
                hasEntered: hasEntered,
                eliminated: eliminated,
                isLocalDuelMode: self.isLocalDuelMode,
                isWS: isWS,
                movesPlayed: self.localDuelMoveCount,
                duelStrength: self.duelBotStrength,
                sessionID: self.currentGameSessionID,
                playerTypes: self.playerTypes,
                duelCache: duelCache
            )

            // AISolver 是 Sendable struct，calculateBestMove 是 nonisolated async，
            // 已经在后台线程跑（不占主线程）；这里保持不变，取消也能正常传进搜索。
            if let bestMove = await solver.calculateBestMove() {
                if !Task.isCancelled {
                    await MainActor.run {
                        if self.currentGameSessionID == sessionID && self.currentPlayer == targetPlayer && self.isGameInPlay {
                            self.play(row: bestMove.0, column: bestMove.1, isAIMove: true)
                        }
                    }
                }
            }
        }
    }

    // MARK: 预先思考（Pondering）

    /// 和原来 checkAndRunAITurn 里的 AISolver 参数一模一样，预先思考也用它，保证同一局面算的是同一个 Bot。
    nonisolated static func makeBotSolver(boardSize: Int, activePlayers: [Int], currentPlayer: Int,
                                          playerType: PlayerControlType, aiLevel: AIDifficultyLevel,
                                          board: [[Cell]], hasEntered: [Bool], eliminated: [Bool],
                                          isLocalDuelMode: Bool, isWS: Bool, movesPlayed: Int,
                                          duelStrength: Int, sessionID: UUID,
                                          playerTypes: [PlayerControlType],
                                          duelCache: Nov15DuelSearch.SearchCache? = nil) -> AISolver {
        AISolver(
            boardSize: boardSize,
            activePlayers: activePlayers,
            currentPlayer: currentPlayer,
            playerType: playerType,
            aiLevel: aiLevel,
            board: board,
            hasEntered: hasEntered,
            eliminated: eliminated,
            isLocalDuelMode: isLocalDuelMode && !isWS && activePlayers.count == 2,
            localDuelMovesPlayed: movesPlayed,
            duelStrength: duelStrength,
            openingSeed: "local-\(sessionID.uuidString)",
            // Anti-memorisation: local vs-AI games only (2 seats, exactly 1 human). Same as web.
            varySeed: !isWS && activePlayers.count == 2
                && activePlayers.filter({ playerTypes[safe: $0] == .human }).count == 1
                ? "local-\(sessionID.uuidString)" : nil,
            duelCache: duelCache
        )
    }

    private func ponderKey(player: Int, type: PlayerControlType, isWS: Bool) -> PonderKey {
        PonderKey(session: currentGameSessionID, player: player, playerType: type, aiLevel: aiDifficultyLevel,
                  duelStrength: duelBotStrength, isWS: isWS, isLocalDuelMode: isLocalDuelMode,
                  movesPlayed: localDuelMoveCount, activePlayers: activePlayerIndices, playerTypes: playerTypes,
                  hasEntered: hasEntered, eliminated: eliminated, board: board)
    }

    func cancelPondering() {
        ponderTask?.cancel()
        ponderTask = nil
        ponderJob?.cancel()
    }

    /// 这个 Bot 走棋是否走 Nov15DuelSearch 的对弈分支（和 AISolver.calculateBestMove 的条件一样）。
    nonisolated static func usesDuelEngine(type: PlayerControlType, activePlayers: [Int], isLocalDuelMode: Bool,
                                           isWS: Bool, duelStrength: Int) -> Bool {
        guard type == .driveBot, activePlayers.count == 2 else { return false }
        if isLocalDuelMode && !isWS && duelStrength == DuelBeginnerBot.strength { return false }
        return true
    }

    private func installPonderObserversIfNeeded() {
        guard ponderObservers.isEmpty else { return }
        let center = NotificationCenter.default
        ponderObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.cancelPondering() }
        })
        ponderObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isProcessingCascade else { return }
                if self.playerTypes[safe: self.currentPlayer]?.isAI == false { self.startPonderingIfEnabled() }
            }
        })
        ponderObservers.append(center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if PonderSettings.batteryBlocksPondering { self?.cancelPondering() } }
        })
        ponderObservers.append(center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in if PonderSettings.batteryBlocksPondering { self?.cancelPondering() } }
        })
        ponderObservers.append(center.addObserver(forName: PonderSettings.changedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if PonderSettings.shared.isOn {
                    if !self.isProcessingCascade, self.playerTypes[safe: self.currentPlayer]?.isAI == false { self.startPonderingIfEnabled() }
                } else {
                    self.cancelPondering()
                    self.ponderCache.removeAll()
                    self.duelSearchCache = Nov15DuelSearch.SearchCache()
                }
            }
        })
    }

    /// 轮到真人（本机或远端）时调用：后台把真人每个可能落点之后 Bot 的应手先算好。
    private func startPonderingIfEnabled() {
        installPonderObserversIfNeeded()
        cancelPondering()
        guard PonderSettings.shared.isOn, isGameInPlay, winnerIndex == nil, !isProcessingCascade else { return }
        guard gameMode == .duel || gameMode == .party || gameMode == .online else { return }
        let isWS = isOnlineLinked
        if isWS && !WebSocketNetworkManager.shared.isHost { return }
        guard !isRemoteSessionSuspended else { return }
        guard playerTypes.contains(where: { $0.isAI }) else { return }
        if UIApplication.shared.applicationState == .background { return }
        if PonderSettings.batteryBlocksPondering { return }
        let capSeconds = PonderSettings.shared.capSeconds

        ponderCache.removeAll()
        ponderGeneration &+= 1
        let generation = ponderGeneration
        let session = currentGameSessionID
        let types = playerTypes
        let active = activePlayerIndices
        let size = boardSize
        let aiLevel = aiDifficultyLevel
        let strength = duelBotStrength
        let localDuel = isLocalDuelMode
        let root = PonderPosition(board: board, hasEntered: hasEntered, eliminated: eliminated,
                                  currentPlayer: currentPlayer, movesPlayed: localDuelMoveCount, isGameOver: false)

        // 对弈引擎：广度优先预先思考（先把真人每一步之后的局面都浅搜，再按可能性加深），
        // 结果进本局共用的置换表；轮到 Bot 时从已完成的最深一层继续。单线程、按 CPU 占用节流、到上限就停。
        if let bot = active.first(where: { $0 != currentPlayer }), active.count == 2, let botType = types[safe: bot],
           GameModel.usesDuelEngine(type: botType, activePlayers: active, isLocalDuelMode: localDuel,
                                    isWS: isWS, duelStrength: strength) {
            let soloLocalDuel = localDuel && !isWS
            let job = PonderJob(pacer: PonderPacer(duty: PonderSettings.shared.duty,
                                                   maxSeconds: capSeconds > 0 ? TimeInterval(capSeconds) : nil))
            let cache = duelSearchCache
            let human = currentPlayer
            let entered = hasEntered
            let moves = localDuelMoveCount
            let simBoard = AISolver.Board(cells: board.flatMap { $0.map { AISolver.SimCell(owner: $0.owner, count: $0.count) } }, size: size)
            let seed = soloLocalDuel ? "local-\(session.uuidString)" : nil
            let duelStrength = soloLocalDuel ? strength : Nov15DuelSearch.maxStrength
            ponderJob = job
            job.start {
                Nov15DuelSearch.ponderReplies(board: simBoard, activePlayers: active, humanPlayer: human,
                                              hasEntered: entered, movesPlayed: moves, strength: duelStrength,
                                              openingSeed: seed, cache: cache, pacer: job.pacer)
            }
            return
        }

        // 思考上限：到时间就停，已经算好的保留
        if capSeconds > 0 {
            let capSession = session
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(capSeconds) * 1_000_000_000)
                guard let self, self.currentGameSessionID == capSession, self.ponderGeneration == generation else { return }
                self.cancelPondering()
            }
        }
        ponderTask = Task.detached(priority: .background) { [weak self] in
            let moves = PonderPosition.legalMoves(board: root.board, player: root.currentPlayer, eliminated: root.eliminated)
            guard !moves.isEmpty else { return }

            // 先猜真人最可能下的一步（用下一个 Bot 自己的引擎替真人想），先算这一步之后的应手，再算其余的。
            var order = moves
            if let firstReply = moves.first.flatMap({ m in root.after(row: m.0, column: m.1, activePlayers: active, playerTypes: types) }),
               !firstReply.isGameOver, let botType = types[safe: firstReply.currentPlayer], botType.isAI {
                let guesser = GameModel.makeBotSolver(boardSize: size, activePlayers: active, currentPlayer: root.currentPlayer,
                                                      playerType: botType, aiLevel: aiLevel, board: root.board,
                                                      hasEntered: root.hasEntered, eliminated: root.eliminated,
                                                      isLocalDuelMode: localDuel, isWS: isWS, movesPlayed: root.movesPlayed,
                                                      duelStrength: strength, sessionID: session, playerTypes: types)
                if let guess = await guesser.calculateBestMove(), !Task.isCancelled,
                   let i = order.firstIndex(where: { $0 == guess }) {
                    order.insert(order.remove(at: i), at: 0)
                }
            }

            for move in order {
                if Task.isCancelled { return }
                guard PonderSettings.shared.isOn else { return }
                if await MainActor.run(body: { PonderSettings.batteryBlocksPondering }) { return }
                guard let next = root.after(row: move.0, column: move.1, activePlayers: active, playerTypes: types),
                      !next.isGameOver,
                      let botType = types[safe: next.currentPlayer], botType.isAI else { continue }
                // 双人「入门」本来就是瞬间出棋，不用预先思考
                if botType == .driveBot && localDuel && !isWS && active.count == 2 && strength == DuelBeginnerBot.strength { continue }

                let solver = GameModel.makeBotSolver(boardSize: size, activePlayers: active, currentPlayer: next.currentPlayer,
                                                     playerType: botType, aiLevel: aiLevel, board: next.board,
                                                     hasEntered: next.hasEntered, eliminated: next.eliminated,
                                                     isLocalDuelMode: localDuel, isWS: isWS, movesPlayed: next.movesPlayed,
                                                     duelStrength: strength, sessionID: session, playerTypes: types)
                let started = ProcessInfo.processInfo.systemUptime
                let reply = await solver.calculateBestMove()
                // 被取消的半截搜索不算数
                if Task.isCancelled { return }
                // CPU 占用：算完一步按比例休息
                let duty = PonderSettings.shared.duty
                if duty < 1 {
                    let busy = ProcessInfo.processInfo.systemUptime - started
                    try? await Task.sleep(nanoseconds: UInt64(busy * (1 - duty) / duty * 1_000_000_000))
                    if Task.isCancelled { return }
                }
                guard let reply else { continue }
                let key = PonderKey(session: session, player: next.currentPlayer, playerType: botType, aiLevel: aiLevel,
                                    duelStrength: strength, isWS: isWS, isLocalDuelMode: localDuel,
                                    movesPlayed: next.movesPlayed, activePlayers: active, playerTypes: types,
                                    hasEntered: next.hasEntered, eliminated: next.eliminated, board: next.board)
                await MainActor.run {
                    guard let self, self.currentGameSessionID == session else { return }
                    self.ponderCache[key] = reply
                }
            }
        }
    }

    func playerOrbPercentage(for playerIndex: Int) -> Double {
        let playerOrbs = cachedOrbCounts[playerIndex, default: 0]
        let totalOrbs = cachedOrbCounts.values.reduce(0, +)
        guard totalOrbs > 0 else { return 0.0 }
        return Double(playerOrbs) / Double(totalOrbs)
    }
}
