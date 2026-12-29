import DuckLocal
import Foundation

private final class StyleRows {
    var postings = [UInt64]()
}

/// Project just the columns needed by the new index, even on a Mac with a pre-existing
/// sound archive. The input hash, physical row number and monotone score order are checked.
func buildPopularity(_ archive: SoundArchive) throws {
    log("Indexing popularity by style")
    let reader = try Parquet()
    var groups = [String: [StyleRows]]()
    var styles = [String: StyleRows]()
    var bands = [PopularityIndex.Band]()
    var row = 0
    for part in archive.dataset.shards {
        let sql = """
            SELECT file_row_number, round(popularity*100)::INTEGER,
                coalesce(duration,0)::INTEGER, coalesce(release_year,0)::INTEGER, coalesce(artist_genres,'')
            FROM read_parquet('\(part.source)',file_row_number=true)
            """
        var statement: duckdb_prepared_statement?
        var result = duckdb_result()
        defer {
            duckdb_destroy_result(&result)
            duckdb_destroy_prepare(&statement)
        }
        guard row == part.firstRow, duckdb_prepare(reader.conn, sql, &statement) == DuckDBSuccess,
            duckdb_execute_prepared_streaming(statement, &result) == DuckDBSuccess
        else { throw Invalid("Cannot open popularity data") }
        while true {
            var chunk = duckdb_fetch_chunk(result)
            guard let batch = chunk else { break }
            defer { duckdb_destroy_data_chunk(&chunk) }
            let n = Int(duckdb_data_chunk_get_size(batch))
            let columns = (0...4).map { duckdb_data_chunk_get_vector(batch, idx_t($0))! }
            let ordinals = duckdb_vector_get_data(columns[0])!.assumingMemoryBound(to: Int64.self)
            let scores = duckdb_vector_get_data(columns[1])!.assumingMemoryBound(to: Int32.self)
            let valid = duckdb_vector_get_validity(columns[1])
            let durations = duckdb_vector_get_data(columns[2])!.assumingMemoryBound(to: Int32.self)
            let years = duckdb_vector_get_data(columns[3])!.assumingMemoryBound(to: Int32.self)
            let tags = duckdb_vector_get_data(columns[4])!.assumingMemoryBound(to: duckdb_string_t.self)
            for i in 0..<n {
                guard ordinals[i] == row - part.firstRow,
                    valid.map({ duckdb_validity_row_is_valid($0, idx_t(i)) }) ?? true
                else { throw Invalid("Missing popularity or track order mismatch at \(row)") }
                let score = Int(scores[i])
                if score != bands.last?.score {
                    guard score >= 0, score < (bands.last?.score ?? 101) else {
                        throw Invalid("Unexpected popularity ordering at \(row)")
                    }
                    bands.append(.init(start: row, score: score))
                }
                defer { row += 1 }
                var tag = tags[i]
                let length = Int(duckdb_string_t_length(tag))
                guard length > 0 else { continue }
                let key = String(decoding: UnsafeRawBufferPointer(start: duckdb_string_t_data(&tag), count: length), as: UTF8.self)
                let lists: [StyleRows]
                if let cached = groups[key] {
                    lists = cached
                } else {
                    let names = Set(key.lowercased().split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    }.filter { !$0.isEmpty })
                    lists = names.map { name in
                        let list = styles[name] ?? StyleRows()
                        styles[name] = list
                        return list
                    }
                    groups[key] = lists
                }
                let posting = PopularityIndex.posting(row: row, seconds: Int(durations[i]), year: Int(years[i]))
                for list in lists { list.postings.append(posting.littleEndian) }
            }
        }
        guard row == part.firstRow + part.rows, duckdb_result_error(&result) == nil else {
            throw Invalid("Incomplete popularity scan")
        }
        log("Indexed popularity for \(row) tracks")
    }
    guard row == archive.rows else { throw Invalid("Popularity index length mismatch") }
    let file = index.appending(path: PopularityIndex.filename)
    let temp = file.appendingPathExtension("tmp")
    try Data().write(to: temp)
    defer { try? fs.removeItem(at: temp) }
    let writer = try FileHandle(forWritingTo: temp)
    var ranges = [String: Range<Int>]()
    var offset = 0
    for name in styles.keys.sorted() {
        guard let list = styles[name] else { continue }
        try list.postings.withUnsafeBytes { try writer.write(contentsOf: $0) }
        let end = offset + list.postings.count
        ranges[name] = offset..<end
        offset = end
    }
    let directory = PopularityIndex.Directory(
        revision: archive.dataset.revision, trackHash: archive.track_ids.sha256, rows: row, bands: bands, styles: ranges)
    try PopularityIndex.finish(directory, writing: writer)
    try writer.close()
    _ = try PopularityIndex(at: temp, rows: archive.rows, trackHash: archive.track_ids.sha256)
    try publish(temp, to: file)
}
