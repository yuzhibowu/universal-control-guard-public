import Foundation
import CryptoKit
import Security

struct CompanionPair: Codable {
    let version: Int
    let id: UUID
    let secret: Data
    let hostName: String
    var serviceName: String { "UC-" + id.uuidString }
    var hostServiceName: String { "UC-host-" + id.uuidString }
    func validate() throws {
        guard version == 1, secret.count == 32, !hostName.isEmpty, hostName.count <= 128 else {
            throw UCError.message("配对文件无效，请在 mini 重新生成配套包。")
        }
    }
    static func create() throws -> Self {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw UCError.message("无法生成配对信息。")
        }
        return Self(version: 1, id: UUID(), secret: Data(bytes), hostName: Host.current().localizedName ?? "Mac mini")
    }
    static func read(_ url: URL) throws -> Self {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 4096 else {
            throw UCError.message("配对文件过大。")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 4096 else { throw UCError.message("配对文件过大。") }
        let pair = try JSONDecoder().decode(Self.self, from: data)
        try pair.validate(); return pair
    }
    func save(_ url: URL) throws {
        try validate()
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

struct CompanionMessage: Codable {
    let version: Int
    let id: UUID
    let kind: String
    let name: String
    let detail: String
    var payload: Data? = nil
    var incident: UUID? = nil
    var requestedEnd: Date? = nil
    init(id: UUID, kind: String, name: String = "", detail: String = "", payload: Data? = nil, incident: UUID? = nil, requestedEnd: Date? = nil) {
        version = 1; self.id = id; self.kind = kind; self.name = name; self.detail = detail
        self.payload = payload; self.incident = incident; self.requestedEnd = requestedEnd
    }
}

enum CompanionCodec {
    static let limit = 8192
    static func seal(_ message: CompanionMessage, pair: CompanionPair) throws -> Data {
        try pair.validate()
        let clear = try JSONEncoder().encode(message)
        let box = try AES.GCM.seal(clear, using: SymmetricKey(data: pair.secret),
                                   authenticating: Data(pair.id.uuidString.utf8))
        guard let bytes = box.combined, bytes.count <= limit else { throw UCError.message("配套消息过大。") }
        return bytes
    }
    static func open(_ bytes: Data, pair: CompanionPair) throws -> CompanionMessage {
        guard bytes.count <= limit else { throw UCError.message("配套消息过大。") }
        try pair.validate()
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: pair.secret),
                                    authenticating: Data(pair.id.uuidString.utf8))
        let message = try JSONDecoder().decode(CompanionMessage.self, from: clear)
        guard message.version == 1, message.name.count <= 128, message.detail.count <= 1024 else {
            throw UCError.message("配套消息版本或内容不符。")
        }
        return message
    }
    static func accepts(_ request: CompanionMessage, challenge: UUID) -> Bool {
        request.version == 1 && request.id == challenge && ["recover", "status", "diagnose", "requestRecovery"].contains(request.kind)
    }
}

struct RecoveryRequestReply: Codable {
    let accepted: Bool
    let detail: String
}

enum CompanionOutcome {
    case localOnly(String)
    case recovered(String)
    case observed(CompanionMessage)
    case unsupported
    var detail: String {
        switch self {
        case .localOnly(let reason): return reason
        case .recovered(let name): return "\(name) 已完成配套端服务恢复。"
        case .observed: return "已收到配套助手的只读状态。"
        case .unsupported: return "Air 助手需要更新才能进行在线检查与双端诊断；原恢复功能仍可用。"
        }
    }
}
