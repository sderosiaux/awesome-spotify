import CryptoKit
import Foundation

struct CatalogFile: Sendable {
    let path: String
    let url: URL
    let bytes: Int
    let sha256: String
    let gated: Bool

    static let sources: [Self] = {
        let sizes = [3_154_673_373, 3_177_598_300, 3_152_781_999]
        let dataset = CatalogHub.dataset.appending(path: "resolve/\(SoundArchive.revision)/data")
        var files = SoundArchive.sourceParts.enumerated().map { i, shard in
            Self(
                path: shard.source, url: dataset.appending(path: URL(filePath: shard.source).lastPathComponent),
                bytes: sizes[i], sha256: shard.sourceSHA256, gated: true)
        }
        let model = URL(string: "https://huggingface.co/GD-Studio/embeat-track2vec")!
        files.append(Self(
            path: SoundArchive.weights,
            url: model.appending(path: "resolve/\(SoundArchive.modelRevision)/\(SoundArchive.weights)"),
            bytes: 1_583_444, sha256: SoundArchive.weightHash, gated: false))
        return files
    }()

    static let total = sources.reduce(0) { $0 + $1.bytes }

    func downloaded(in root: URL) -> Int {
        let file = root.appending(path: path)
        if SoundArchive.size(file) == bytes { return bytes }
        let size = SoundArchive.size(file.appendingPathExtension("part")) ?? 0
        return size <= bytes ? size : 0
    }
}

/// A partial file is the resume cursor. Only a pinned digest can promote it to helper input.
struct CatalogTransfer: Sendable {
    typealias Fetch = @Sendable (URLRequest) async throws -> (URL, HTTPURLResponse)
    let root: URL
    var files = CatalogFile.sources
    var chunk = 16 * 1024 * 1024
    var fetch: Fetch = CatalogHub.download

    func run(token: String, progress: @Sendable (Int, Bool) async -> Void) async throws {
        let fs = FileManager.default
        var total = files.reduce(0) { $0 + $1.downloaded(in: root) }
        for file in files {
            try Task.checkCancellation()
            let dest = root.appending(path: file.path)
            let part = dest.appendingPathExtension("part")
            try CatalogLocation.checkPath(file.path, under: root)
            try CatalogLocation.checkPath(file.path + ".part", under: root)
            guard fs.fileExists(atPath: root.path) else { throw CatalogProblem.unavailable }
            try fs.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            total -= file.downloaded(in: root)
            if fs.fileExists(atPath: dest.path) {
                await progress(total + file.bytes, true)
                if try verified(dest, as: file) {
                    total += file.bytes
                    continue
                }
                try fs.removeItem(at: dest)
            }
            if (SoundArchive.size(part) ?? 0) > file.bytes { try fs.removeItem(at: part) }
            if !fs.fileExists(atPath: part.path) { try Data().write(to: part, options: .withoutOverwriting) }
            let output = try FileHandle(forWritingTo: part)
            defer { try? output.close() }
            var offset = Int(try output.seekToEnd())
            await progress(total + offset, false)
            while offset < file.bytes {
                try Task.checkCancellation()
                let end = min(offset + chunk, file.bytes) - 1
                var request = URLRequest(url: file.url)
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if file.gated { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
                let (tmp, response) = try await fetch(request)
                defer { try? fs.removeItem(at: tmp) }
                try Task.checkCancellation()
                let range = "bytes \(offset)-\(end)/\(file.bytes)"
                guard (response.statusCode == 206 && response.value(forHTTPHeaderField: "Content-Range") == range)
                    || (response.statusCode == 200 && offset == 0 && end == file.bytes - 1),
                    SoundArchive.size(tmp) == end - offset + 1 else { throw CatalogHub.failure(response) }
                try output.write(contentsOf: Data(contentsOf: tmp, options: .mappedIfSafe))
                offset = end + 1
                await progress(total + offset, false)
            }
            try output.synchronize()
            total += file.bytes
            await progress(total, true)
            guard try verified(part, as: file) else {
                try fs.removeItem(at: part)
                await progress(total - file.bytes, false)
                throw CatalogProblem("The file didn’t pass verification. Resume to download that file again.")
            }
            try Task.checkCancellation()
            try fs.moveItem(at: part, to: dest)
        }
    }

    private func verified(_ url: URL, as file: CatalogFile) throws -> Bool {
        guard SoundArchive.size(url) == file.bytes else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }
}
