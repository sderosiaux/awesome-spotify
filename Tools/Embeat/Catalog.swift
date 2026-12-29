// Prepare the read-only local metadata store from the same three Parquet files as the embeddings.
// The bundled DuckDB library is used only by the offline preparer.
import DuckLocal
import Foundation
import SQLite3

let table = """
    CREATE TABLE recording (
        ordinal INTEGER PRIMARY KEY, title TEXT NOT NULL, artist TEXT NOT NULL, artistID TEXT,
        album TEXT, albumID TEXT, styles TEXT, isrc TEXT, seconds INTEGER, year INTEGER,
        bpm INTEGER, energy INTEGER, explicit INTEGER);
    CREATE TABLE provenance (sha256 TEXT, rows INTEGER);
    """
let selection = """
    SELECT file_row_number, track_id, track_name, artist_name, artist_id, album_name, album_id,
        artist_genres, nullif(upper(replace(replace(isrc,'-',''),' ','')), ''),
        duration::INTEGER, release_year::INTEGER, tempo::INTEGER, round(energy*1000)::INTEGER, explicit::INTEGER
    """

func buildCatalog() throws {
    let root = URL(fileURLWithPath: SoundArchive.indexFolder, isDirectory: true)
    let fs = FileManager.default
    let temp = root.appendingPathComponent("catalog.tmp")
    let final = root.appendingPathComponent("catalog.sqlite")
    let meta = try SoundArchive.open(URL(fileURLWithPath: "."))
    let ids = try Data(
        contentsOf: URL(fileURLWithPath: "sound/track_ids.npy"), options: .alwaysMapped)
    guard meta.rows > 0, meta.rows <= Int(UInt32.max), meta.track_ids.dataOffset == 128,
        ids.count == 128 + meta.rows * 22
    else { throw Invalid("Incorrect ID archive") }
    try fs.createDirectory(at: root, withIntermediateDirectories: true)
    for path in [temp.path, temp.path + "-journal"] where fs.fileExists(atPath: path) {
        try fs.removeItem(atPath: path)
    }
    let reader = try Parquet()
    defer { withExtendedLifetime(reader) {} }
    var dest: OpaquePointer?
    guard
        sqlite3_open_v2(temp.path, &dest, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
    else {
        throw Invalid("Cannot create staging catalog")
    }
    defer { if dest != nil { sqlite3_close_v2(dest) } }
    func error() -> Invalid { Invalid(String(cString: sqlite3_errmsg(dest))) }
    func run(_ sql: String) throws {
        guard sqlite3_exec(dest, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }
    try run(
        """
        PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF; PRAGMA cache_size=-65536;
        PRAGMA temp_store=FILE; PRAGMA locking_mode=EXCLUSIVE; BEGIN IMMEDIATE;
        \(table)
        """)
    var stmt: OpaquePointer?
    defer { if stmt != nil { sqlite3_finalize(stmt) } }
    let insert = "INSERT INTO recording VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)"
    guard sqlite3_prepare_v2(dest, insert, -1, &stmt, nil) == SQLITE_OK else { throw error() }
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    var at = 0
    var filters = [UInt32](repeating: 0, count: meta.rows)
    try ids.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        for (i, part) in meta.dataset.shards.enumerated() {
            let file = shardFilename(i)
            guard part.source == file, part.firstRow == at else {
                throw Invalid("Unexpected catalog part")
            }
            var prepared: duckdb_prepared_statement?
            var result = duckdb_result()
            defer {
                duckdb_destroy_result(&result)
                duckdb_destroy_prepare(&prepared)
            }
            let sql = selection + " FROM read_parquet('\(file)',file_row_number=true)"
            guard duckdb_prepare(reader.conn, sql, &prepared) == DuckDBSuccess,
                duckdb_execute_prepared_streaming(prepared, &result) == DuckDBSuccess
            else { throw Invalid("Parquet scan") }
            log("Reading \(file)")
            while true {
                var chunk = duckdb_fetch_chunk(result)
                guard let batch = chunk else { break }
                defer { duckdb_destroy_data_chunk(&chunk) }
                let n = Int(duckdb_data_chunk_get_size(batch))
                guard at + n <= meta.rows else { throw Invalid("Too many source rows") }
                let columns = (0..<14).map { duckdb_data_chunk_get_vector(batch, idx_t($0))! }
                let data = columns.map { duckdb_vector_get_data($0)! }
                let valid = columns.map { duckdb_vector_get_validity($0) }
                for r in 0..<n {
                    var id = data[1].assumingMemoryBound(to: duckdb_string_t.self)[r]
                    guard data[0].assumingMemoryBound(to: Int64.self)[r] == at - part.firstRow,
                        duckdb_string_t_length(id) == 22,
                        memcmp(duckdb_string_t_data(&id), raw.baseAddress! + 128 + at * 22, 22) == 0
                    else { throw Invalid("ID mismatch at \(at)") }
                    guard sqlite3_bind_int64(stmt, 1, Int64(at)) == SQLITE_OK else { throw error() }
                    for col in 2..<14 {
                        let rc: Int32
                        if let mask = valid[col], !duckdb_validity_row_is_valid(mask, idx_t(r)) {
                            rc = sqlite3_bind_null(stmt, Int32(col))
                        } else if col <= 8 {
                            var s = data[col].assumingMemoryBound(to: duckdb_string_t.self)[r]
                            let len = Int32(duckdb_string_t_length(s))
                            rc = sqlite3_bind_text(stmt, Int32(col), duckdb_string_t_data(&s), len, copy)
                        } else {
                            let x = data[col].assumingMemoryBound(to: Int32.self)[r]
                            if col == 9 { filters[at] = UInt32(clamping: x) & 0xfffff }
                            if col == 10 { filters[at] |= UInt32(clamping: x) << 20 }
                            rc = sqlite3_bind_int(stmt, Int32(col), x)
                        }
                        guard rc == SQLITE_OK else { throw error() }
                    }
                    guard sqlite3_step(stmt) == SQLITE_DONE, sqlite3_reset(stmt) == SQLITE_OK else {
                        throw error()
                    }
                    at += 1
                    if at % 5_000_000 == 0 { log("Stored \(at) metadata records") }
                }
            }
            guard at == part.firstRow + part.rows, duckdb_result_error(&result) == nil else {
                throw Invalid("Incomplete shard")
            }
        }
    }
    sqlite3_finalize(stmt)
    stmt = nil
    guard at == meta.rows else { throw Invalid("Catalog row count") }
    var provenance: OpaquePointer?
    guard
        sqlite3_prepare_v2(dest, "INSERT INTO provenance VALUES(?,?)", -1, &provenance, nil)
            == SQLITE_OK,
        sqlite3_bind_text(provenance, 1, meta.track_ids.sha256, -1, copy) == SQLITE_OK,
        sqlite3_bind_int64(provenance, 2, Int64(at)) == SQLITE_OK,
        sqlite3_step(provenance) == SQLITE_DONE
    else { throw error() }
    sqlite3_finalize(provenance)
    log("Indexing recording codes")
    try run("CREATE INDEX byRecording ON recording(isrc) WHERE isrc IS NOT NULL; COMMIT;")
    guard sqlite3_close(dest) == SQLITE_OK else { throw error() }
    dest = nil
    try writeFilters(filters, root: root)
    try publish(temp, to: final)
    log("Catalog complete, \(at) rows")
}

func writeFilters(_ filters: [UInt32], root: URL) throws {
    let at = filters.count
    let order = try Data(contentsOf: root.appendingPathComponent("rows.u32"), options: .alwaysMapped)
    guard order.count == 4 * at else { throw Invalid("Missing partition order") }
    var packed = [UInt32](repeating: 0, count: at)
    try order.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let ordinals = raw.bindMemory(to: UInt32.self)
        for i in ordinals.indices {
            let row = Int(ordinals[i])
            guard row < at else { throw Invalid("Bad ordinal") }
            packed[i] = filters[row]
        }
    }
    try packed.withUnsafeBytes {
        try Data($0).write(to: root.appendingPathComponent("filters.u32"), options: .atomic)
    }

}
