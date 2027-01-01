import Foundation

/// `<home>/settings.json`: what the app's Settings window edits. Missing file or key = the defaults.
public struct AppSettings: Codable, Equatable, Sendable {
    public var excludedFolders: [String]?
    private var storedHistoryDays: Int?
    public var historyDays: Int {
        get { storedHistoryDays.flatMap { (1...365).contains($0) ? $0 : nil } ?? 7 }
        set { storedHistoryDays = (1...365).contains(newValue) ? newValue : nil }
    }
    public var popupSeconds: Int?  // chat pop-ups close themselves after this many seconds; nil = 15
    // Files: true / nil = ask, false = never. The standing yeses are in `file-rules.json`.
    public var sendFiles: Bool?
    public var takeFiles: Bool?
    public var filesFolder: String?  // where received files go; nil = Downloads/Agents Messager
    public init(excludedFolders: [String]? = nil, popupSeconds: Int? = nil) { self.excludedFolders = excludedFolders; self.popupSeconds = popupSeconds }

    private enum CodingKeys: String, CodingKey {
        case excludedFolders, popupSeconds, sendFiles, takeFiles, filesFolder
        case storedHistoryDays = "historyDays"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        excludedFolders = try values.decodeIfPresent([String].self, forKey: .excludedFolders)
        popupSeconds = try values.decodeIfPresent(Int.self, forKey: .popupSeconds)
        sendFiles = try values.decodeIfPresent(Bool.self, forKey: .sendFiles)
        takeFiles = try values.decodeIfPresent(Bool.self, forKey: .takeFiles)
        filesFolder = try values.decodeIfPresent(String.self, forKey: .filesFolder)
        if let days = try? values.decode(Int.self, forKey: .storedHistoryDays), (1...365).contains(days) {
            storedHistoryDays = days
        }
    }

    public static func load(home: Home) -> AppSettings {
        (try? readIfExists(home.url.appendingPathComponent("settings.json"))).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
    }

    public func save(home: Home) throws {
        try writeAtomic(try JSONEncoder().encode(self), to: home.url.appendingPathComponent("settings.json"))
    }

    public var folders: [String] { excludedFolders ?? EngineConfig().excludedFolders }
    public static let popupRange = 3...300
    public var popup: Int { min(Self.popupRange.upperBound, max(Self.popupRange.lowerBound, popupSeconds ?? 15)) }
}

/// Engine + relay + local socket wired the same way for `agents-messager daemon` and the menu-bar app.
public final class Runtime: @unchecked Sendable {
    public let home: Home
    public let engine: Engine
    public let relay: RelayClient
    let host: AgentHost

    /// Throws when another instance already listens on `<home>/agent.sock`; nothing is connected to the relay before that is known.
    public static func start(home: Home = .current, log: @escaping @Sendable (String) -> Void,
                             onChange: (@Sendable () -> Void)? = nil, onRequest: (@Sendable (String) -> Void)? = nil) async throws -> Runtime {
        let relayURL = try Identity.loadOrCreate(home: home).relay
        guard let origin = URL(string: relayURL) else { throw AMError("bad relay url in identity.json") }
        let relay = RelayClient(origin: origin)
        var config = EngineConfig()
        config.excludedFolders = AppSettings.load(home: home).folders
        let adapters = WakeAdapters(home: home, log: log)
        let engine = try Engine(home: home, transport: relay, wakeRunner: adapters.runner(log: log), adapterTraits: adapters.traits, config: config)
        let host = AgentHost(engine: engine, log: log)
        try host.start(path: home.url.appendingPathComponent("agent.sock").path)
        await engine.setObservers(onChange: onChange, onRequest: onRequest)
        do { try await engine.start() } catch { host.stop(); throw error }
        return Runtime(home: home, engine: engine, relay: relay, host: host)
    }

    private init(home: Home, engine: Engine, relay: RelayClient, host: AgentHost) {
        self.home = home; self.engine = engine; self.relay = relay; self.host = host
    }

    public func stop() async {
        await engine.stop()  // first: sessions are kept for the next start, not forgotten when the sockets close
        host.stop()
    }
}
