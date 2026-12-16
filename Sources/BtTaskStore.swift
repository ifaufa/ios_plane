import Foundation

struct BtFileRecord: Codable, Equatable {
    var index: Int
    var path: String
    var size: Int64
    var offset: Int64
}

struct BtTaskRecord: Codable, Identifiable, Equatable {
    var id: String
    var magnet: String
    var name: String = ""
    var files: [BtFileRecord] = []
    var pieceLength: Int64 = 0
    var selected: [Int] = []
    var completed: Bool = false
    var hasMetadata: Bool = false
    var addedAt: Date = Date()
    var lastPlayedAt: Date?
    /// 是否由用户手动暂停（可选以兼容旧 tasks.json）
    var paused: Bool? = nil
}

/// 任务记录持久化（Documents/BtCache/tasks.json）
final class BtTaskStore {
    static let shared = BtTaskStore()

    private(set) var records: [BtTaskRecord] = []

    private init() { load() }

    static var fileURL: URL {
        BtLayoutStore.cacheRoot().appendingPathComponent("tasks.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.fileURL) else { return }
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([BtTaskRecord].self, from: data) {
            records = list
        }
    }

    func persist() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(records) else { return }
        try? FileManager.default.createDirectory(at: BtLayoutStore.cacheRoot(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    func record(id: String) -> BtTaskRecord? {
        records.first { $0.id == id }
    }

    func upsert(_ record: BtTaskRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.insert(record, at: 0)
        }
        persist()
    }

    func update(id: String, _ body: (inout BtTaskRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        body(&records[index])
        persist()
    }

    func remove(id: String) {
        records.removeAll { $0.id == id }
        persist()
    }
}
