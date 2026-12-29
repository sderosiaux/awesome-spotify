import DuckLocal
import Foundation

let sourceColumns = [
    "key", "mode", "time_signature", "tempo", "danceability", "energy", "valence", "acousticness",
    "liveness", "speechiness", "instrumentalness",
]
func shardFilename(_ i: Int) -> String { SoundArchive.sourceParts[i].source }
final class Parquet {
    var db: duckdb_database?
    var conn: duckdb_connection?
    init() throws {
        try check(duckdb_open(nil, &db) == DuckDBSuccess, "DuckDB init")
        try check(duckdb_connect(db, &conn) == DuckDBSuccess, "DuckDB connection")
        var temporary = duckdb_result()
        defer { duckdb_destroy_result(&temporary) }
        let setup = """
            SET threads=1; SET memory_limit='512MB'; SET preserve_insertion_order=true;
            SET autoinstall_known_extensions=false; SET autoload_known_extensions=false;
            """
        try check(duckdb_query(conn, setup, &temporary) == DuckDBSuccess, "DuckDB configuration")
    }
    deinit {
        duckdb_disconnect(&conn)
        duckdb_close(&db)
    }
    func rows(_ file: String) throws -> Int {
        var r = duckdb_result()
        defer { duckdb_destroy_result(&r) }
        let query = "SELECT count(*) FROM read_parquet('\(file)')"
        try check(duckdb_query(conn, query, &r) == DuckDBSuccess, "Cannot read shard size")
        let n = Int(duckdb_value_int64(&r, 0, 0))
        try check(n > 0, "Empty shard")
        return n
    }
    func stream(_ file: String, start: Int, consume: (duckdb_data_chunk, Int) throws -> Void) throws {
        let columns = sourceColumns.enumerated().map { j, name -> String in
            let def = j < 2 ? "-1" : j < 4 ? "0" : "0.5"
            let type = j < 4 ? "INTEGER" : "FLOAT"
            return "COALESCE(\"\(name)\"::\(type), \(def)::\(type))"
        }.joined(separator: ",")
        let sql =
            "SELECT file_row_number::BIGINT,track_id,\(columns) FROM read_parquet('\(file)',file_row_number=true) WHERE file_row_number>=\(start)"
        var prepared: duckdb_prepared_statement?
        defer { duckdb_destroy_prepare(&prepared) }
        guard duckdb_prepare(conn, sql, &prepared) == DuckDBSuccess else {
            throw Invalid(
                duckdb_prepare_error(prepared).map { String(cString: $0) } ?? "Preparing local scan")
        }
        var r = duckdb_result()
        defer { duckdb_destroy_result(&r) }
        try check(
            duckdb_execute_prepared_streaming(prepared, &r) == DuckDBSuccess, "Local Parquet read failed")
        let types =
            [DUCKDB_TYPE_BIGINT, DUCKDB_TYPE_VARCHAR] + Array(repeating: DUCKDB_TYPE_INTEGER, count: 4)
            + Array(repeating: DUCKDB_TYPE_FLOAT, count: 7)
        for (i, t) in types.enumerated() {
            try check(duckdb_column_type(&r, idx_t(i)) == t, "Unexpected physical column type")
        }
        while true {
            var batch = duckdb_fetch_chunk(r)
            guard let chunk = batch else { break }
            defer { duckdb_destroy_data_chunk(&batch) }
            let n = Int(duckdb_data_chunk_get_size(chunk))
            if n > 0 { try consume(chunk, n) }
        }
        if let p = duckdb_result_error(&r) { throw Invalid(String(cString: p)) }
    }
}

func compute(
    _ chunk: duckdb_data_chunk, _ n: Int, _ expected: Int, _ model: Engine,
    _ ids: UnsafeMutablePointer<UInt8>, _ compare: Bool
) throws {
    func column<T>(_ i: Int, _ type: T.Type) throws -> UnsafePointer<T> {
        guard let col = duckdb_data_chunk_get_vector(chunk, idx_t(i)),
            let ptr = duckdb_vector_get_data(col)
        else { throw Invalid("No column data") }
        if let valid = duckdb_vector_get_validity(col) {
            for r in 0..<n where !duckdb_validity_row_is_valid(valid, idx_t(r)) {
                throw Invalid("Null row or track ID at \(expected+r)")
            }
        }
        return UnsafePointer(ptr.assumingMemoryBound(to: type))
    }
    let ordinal = try column(0, Int64.self)
    let names = try column(1, duckdb_string_t.self)
    for i in 0..<n {
        guard ordinal[i] == Int64(expected + i) else {
            throw Invalid("Physical row order changed at \(expected+i)")
        }
        var key = names[i]
        guard duckdb_string_t_length(key) == 22, let s = duckdb_string_t_data(&key) else {
            throw Invalid("Missing or malformed ID at \(expected+i)")
        }
        memcpy(ids.advanced(by: i * 22), s, 22)
    }
    let discrete = try (2..<6).map { try column($0, Int32.self) }
    let dense = try (6..<13).map { try column($0, Float.self) }
    try model.encode(discrete, dense, n)
    if compare {
        for j in [0, n / 2, n - 1] {
            let all = discrete.map { Double($0[j]) } + dense.map { Double($0[j]) }
            let single = try model.mlp.encode(Dictionary(uniqueKeysWithValues: zip(sourceColumns, all)))
            let batched = Array(
                UnsafeBufferPointer(start: model.output.f.advanced(by: j * 64), count: 64))
            try check(dot(single, batched) > 0.99999, "Batched inference drift at \(expected+j)")
        }
    }
}
