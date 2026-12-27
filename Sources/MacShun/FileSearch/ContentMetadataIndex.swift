// SPDX-License-Identifier: MIT

import Foundation

/// 外接盘全量核对会按路径批量读取版本。大库里一行可能带很长的压缩正文，
/// 可选的覆盖索引只存行号、修改时间、大小和有无正文。缺少索引仍用原查询。
struct ContentMetadataIndex {
    private(set) var ready: Bool
    private var checked = 0
    private var attempted = false

    init(database: SQLiteDatabase? = nil) {
        ready = database?.int("""
            SELECT count(*) FROM sqlite_master WHERE type='index' AND tbl_name='docs' AND name='docs_metadata'
            """) == 1
    }

    /// 只为已经有大量正文、且实际核对了大量候选的库付出一次建索引成本。
    /// 不在启动打开库、普通目录变更或恢复磁盘缓存时创建。中断后本次打开期间不再尝试。
    mutating func noteScan(_ count: Int, searchable: Int, database: SQLiteDatabase,
                           available: @autoclosure () -> Int64?,
                           cancelled: @escaping () -> Bool) {
        guard !ready, !attempted, searchable >= 100_000 else { return }
        checked += count
        guard checked >= max(65_536, searchable / 8), !cancelled() else { return }
        attempted = true
        // 除了索引本身，还要为排序临时文件与 WAL 预留空间。
        // 未能提取正文的文件也有 docs 行。自增行号的最大值是保守上界，取末项无需读整张表。
        guard let free = available(), free >= 512 * 1024 * 1024,
              let largestID = Self.largestDocumentID(in: database), largestID > 0,
              free / 128 >= max(largestID, Int64(searchable)) else { return }
        ready = database.createOptionalIndex("""
            CREATE INDEX IF NOT EXISTS docs_metadata ON docs(id, mtime, size, text IS NOT NULL)
            """, cancelled: cancelled)
    }

    private static func largestDocumentID(in database: SQLiteDatabase) -> Int64? {
        guard let row = database.prepare("SELECT max(id) FROM docs"), row.step() else { return nil }
        return row.int(0)
    }

    mutating func lookup(_ count: Int, in database: SQLiteDatabase) -> SQLiteStatement? {
        let parameters = Array(repeating: "?", count: count).joined(separator: ",")
        func prepare(_ hint: String) -> SQLiteStatement? {
            database.prepare("""
                SELECT docs.id, mtime, size, text IS NOT NULL, key FROM doc_keys JOIN docs \(hint) ON docs.id = doc_keys.id
                WHERE key IN (\(parameters))
                """)
        }
        if ready {
            if let rows = prepare("INDEXED BY docs_metadata") { return rows }
            ready = false
        }
        return prepare("")
    }
}
