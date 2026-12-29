import Darwin
import DuckLocal
import Foundation

let total = SoundArchive.count
let progressFile = "sound/progress.json"
struct Progress: Codable {
    var committed = 0
    var shardRows = [Int]()
    var partial = 0
    var format = 1
}
func log(_ msg: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    print("\(stamp) \(msg)")
    fflush(nil)
}

final class NPY {
    let fd: Int32, stride: Int
    static func header(_ type: String, _ width: Int) -> Data {
        let shape = width == 256 ? "(\(total), 64)" : "(\(total),)"
        let h = "{'descr': '\(type)', 'fortran_order': False, 'shape': \(shape), }"
        var header = Data([0x93, 78, 85, 77, 80, 89, 1, 0, 118, 0])
        header.append(contentsOf: (h + String(repeating: " ", count: 117 - h.utf8.count) + "\n").utf8)
        precondition(header.count == 128)
        return header
    }

    static func canResume(_ file: String, _ type: String, _ width: Int, _ start: Int) -> Bool {
        let url = URL(fileURLWithPath: file)
        guard let size = SoundArchive.size(url), size >= 128 + width * start,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 128)) == header(type, width)
    }

    init(_ file: String, _ type: String, _ width: Int, _ start: Int) throws {
        stride = width
        fd = open(file, O_CREAT | O_RDWR, 0o600)
        try check(fd >= 0, "Open \(file)")
        let at = off_t(128 + start * width)
        if start == 0 {
            let handle = fd
            try Self.header(type, width).withUnsafeBytes { buf in
                try check(pwrite(handle, buf.baseAddress!, 128, 0) == 128, "Header write error")
            }
        }
        try check(ftruncate(fd, at) == 0 && lseek(fd, at, SEEK_SET) == at, "Resume offset")
    }
    deinit { Darwin.close(fd) }
    func append(_ p: UnsafeRawPointer, _ n: Int) throws {
        let size = n * stride
        var off = 0
        while off < size {
            let len = Darwin.write(fd, p.advanced(by: off), size - off)
            if len < 0 && errno == EINTR { continue }
            guard len > 0 else { throw Invalid("Write error \(errno)") }
            off += len
        }
    }
    func sync(_ n: Int) throws {
        try check(lseek(fd, 0, SEEK_CUR) == off_t(128 + stride * n) && fsync(fd) == 0, "Commit failed")
    }
}

func encode() throws {
    let lock = open("sound/.lock", O_CREAT | O_RDWR, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
        throw Invalid("Encoder already active")
    }
    defer { close(lock) }
    let fs = FileManager.default

    let url = URL(fileURLWithPath: progressFile)
    var progress = Progress()
    if let contents = try? Data(contentsOf: url),
        let saved = try? JSONDecoder().decode(Progress.self, from: contents),
        saved.format == 1, (0...total).contains(saved.committed),
        saved.shardRows.count <= SoundArchive.sourceParts.count,
        saved.shardRows == Array(SoundArchive.sourceParts.map(\.rows).prefix(saved.shardRows.count)),
        saved.partial >= 0,
        saved.partial <= (SoundArchive.sourceParts.dropFirst(saved.shardRows.count).first?.rows ?? 0),
        saved.shardRows.reduce(0, +) + saved.partial == saved.committed,
        NPY.canResume("sound/vectors.partial", "<f4", 256, saved.committed),
        NPY.canResume("sound/track_ids.partial", "|S22", 22, saved.committed)
    {
        progress = saved
    }
    try check(
        progress.format == 1 && progress.shardRows.reduce(0, +) + progress.partial == progress.committed
            && progress.committed <= total, "Bad checkpoint")
    if progress.shardRows.count == 3 && progress.committed == total {
        log("All rows complete")
        return
    }
    let db = try Parquet()
    let engine = try Engine()
    let ids = UnsafeMutablePointer<UInt8>.allocate(capacity: 22 * engine.capacity)
    defer { ids.deallocate() }
    let output = try NPY("sound/vectors.partial", "<f4", 256, progress.committed)
    let keys = try NPY("sound/track_ids.partial", "|S22", 22, progress.committed)
    let initial = progress.committed
    let start = DispatchTime.now().uptimeNanoseconds
    let last = SoundArchive.sourceParts.count - 1

    func checkpoint() throws {
        try output.sync(progress.committed)
        try keys.sync(progress.committed)
        try write(progress, progressFile)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let rate = Int(Double(progress.committed - initial) / max(elapsed, 0.001))
        log("Committed \(progress.committed) / \(total), \(rate) vectors/s")
    }
    var since = 0
    for i in 0...last where i >= progress.shardRows.count {
        let file = shardFilename(i)
        try check(fs.fileExists(atPath: file), "Input has not finished downloading")
        let size = try db.rows(file)
        try check(
            size == SoundArchive.sourceParts[i].rows && size >= progress.partial
                && size - progress.partial + progress.committed <= total, "Unexpected shard length")
        let saved = progress.partial
        log("Encoding shard \(i+1) from row \(saved) of \(size)")
        if saved < size {
            try db.stream(file, start: saved) { chunk, count in
                try check(count <= engine.capacity && progress.partial + count <= size, "Bad chunk")
                try compute(
                    chunk, count, progress.partial, engine, ids,
                    progress.partial == saved || since == 0 || progress.partial + count == size)
                try output.append(engine.output.f, count)
                try keys.append(ids, count)
                progress.partial += count
                progress.committed += count
                since += count
                if since >= 500_000 && progress.partial < size {
                    try checkpoint()
                    since = 0
                }
            }
        }
        try check(progress.partial == size, "Incomplete source stream")
        progress.shardRows.append(size)
        progress.partial = 0
        since = 0
        try checkpoint()
    }
    try check(progress.committed == total && progress.shardRows.count == 3, "Unexpected final size")
    log("Finished through shard \(last+1)")
}
