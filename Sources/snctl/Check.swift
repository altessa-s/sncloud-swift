// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CryptoKit
import Foundation
import SNCloud

/// `snctl check`: the calls this package makes, against a real account, one
/// line each, carrying on past a failure so that one run shows everything.
///
/// Read-only unless `--write` is given. With it, everything written goes into a
/// folder of its own under `/INBOX`, named for the time, and is deleted at the
/// end — a failure in the middle can leave it behind, and the last lines say so.
struct Check {
    /// The commands, which hold the session and build the clients.
    let commands: Commands
    /// True when `--write` was given, enabling the steps that create and delete data.
    let write: Bool
    /// True when `--digests` was given, adding the digest steps to the write run.
    var digests = false

    /// The device API client.
    var device: SNDeviceClient { commands.device }
    /// The web API client.
    var web: SNClient { commands.web }
    /// The to-do client.
    var todo: SNTaskClient { commands.todo }
    /// The digest client.
    var digest: SNDigestClient { commands.digest }

    /// Runs every step in turn and exits with failure if any step failed. Exits at once when not logged in.
    func run() async throws {
        let report = Report()

        guard try await commands.session.isLoggedIn else {
            SNCtl.fail("not logged in: run `snctl login <account>` first")
        }

        let tree = await deviceChecks(report)
        await webChecks(report, tree: tree)
        await report.step("socket: the change feed connects") { try await socketCheck() }
        await todoChecks(report)
        await digestChecks(report)

        if write {
            await writeChecks(report)
            await writeOrganizerChecks(report)

            if digests { await writeDigestChecks(report) }
        } else {

            print("(read-only; `snctl check --write` also uploads, downloads and deletes in a folder of its own)")
        }

        print(report.failures == 0 ? "all passed" : "\(report.failures) failed")

        if report.failures > 0 { exit(2) }
    }

    /// The device API's reading steps: the space used, the whole tree, and the
    /// smallest file of 5 MB or less found by its path and downloaded. Returns
    /// the tree, which the web steps pick a note from; empty when listing it
    /// failed.
    private func deviceChecks(_ report: Report) async -> [SNDeviceEntry] {
        var tree: [SNDeviceEntry] = []
        await report.step("device: space usage") {
            let usage = try await device.spaceUsage()
            return "\(commands.bytes(usage.used)) used"
        }
        await report.step("device: list / recursively") {
            tree = try await device.list(path: "/", recursive: true)
            return "\(tree.count) entries, \(tree.filter(\.isFolder).count) folders"
        }
        let sample = tree.filter { !$0.isFolder && ($0.size ?? .max) <= 5_000_000 }.min {
            ($0.size ?? 0) < ($1.size ?? 0)
        }

        guard let sample else {
            print("SKIP  device: stat and download — no file of 5 MB or less in the account")
            return tree
        }

        await report.step("device: stat by path") {
            guard let found = try await device.entry(atPath: "/" + sample.path) else {
                throw CheckFailure("not found by its own path")
            }

            guard found.id == sample.id else { throw CheckFailure("found \(found.id), listed as \(sample.id)") }

            return "/\(found.path)"
        }
        await report.step("device: download and hash check") {
            try await withScratchFile(try await device.download(sample.id)) { _ in
                "\(commands.bytes(sample.size ?? 0)) of /\(sample.path)"
            }
        }
        return tree
    }

    /// The web API's reading steps: the user, the root and its folders, the
    /// recycle bin, and the smallest note of 5 MB or less in `tree` rendered
    /// as PNG pages.
    private func webChecks(_ report: Report, tree: [SNDeviceEntry]) async {
        await report.step("web: user") {
            let user = try await web.user()
            return user.email ?? user.name ?? "id \(user.id.map(String.init) ?? "?")"
        }
        await report.step("web: list the root (XSRF handshake)") {
            let entries = try await web.list(.root)
            return "\(entries.count) entries: \(entries.prefix(6).map(\.name).joined(separator: ", "))"
        }

        await report.step("web: folders only, at the top") {
            let folders = try await web.folders()
            return "\(folders.count): \(folders.prefix(8).map(\.name).joined(separator: ", "))"
        }
        await report.step("web: recycle bin") { "\(try await web.recycleBin().count) entries" }

        guard
            let note = tree.filter({
                !$0.isFolder && $0.name.lowercased().hasSuffix(".note") && ($0.size ?? .max) <= 5_000_000
            })
            .min(by: { ($0.size ?? 0) < ($1.size ?? 0) })
        else {
            print("SKIP  web: note as PNG pages — no note of 5 MB or less in the account")
            return
        }

        await report.step("web: note as PNG pages") {
            try await withScratchFiles(try await web.pngs(ofNote: note.id)) { pages in
                "\(pages.count) pages of /\(note.path)"
            }
        }
    }

    /// The to-do API's reading steps: the lists and the tasks.
    private func todoChecks(_ report: Report) async {
        await report.step("to-do: lists") {
            let lists = try await todo.lists()
            return "\(lists.count): \(lists.prefix(6).map(\.title).joined(separator: ", "))"
        }
        await report.step("to-do: tasks") {
            let tasks = try await todo.tasks()
            return "\(tasks.count), \(tasks.filter(\.isCompleted).count) completed"
        }
    }

    /// The digest API's reading steps: groups, digests, the first handwritten
    /// comment downloaded with its MD5 checked, fingerprints and tags.
    private func digestChecks(_ report: Report) async {
        await report.step("digest: groups") { "\(try await digest.groups().count)" }
        var withHandwriting: SNDigest?
        await report.step("digest: digests") {
            let all = try await digest.digests()
            withHandwriting = all.first { $0.handwritingInnerName != nil }
            return "\(all.count)"
        }

        if let withHandwriting {
            await report.step("digest: a handwritten comment downloads, MD5 checked") {
                guard let file = try await digest.handwriting(of: withHandwriting) else {
                    throw CheckFailure("no file")
                }

                return try await withScratchFile(file) { file in
                    let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                    return "\(size) bytes of \(withHandwriting.handwritingName ?? "?")"
                }
            }
        }

        await report.step("digest: fingerprints") { "\(try await digest.fingerprints().count)" }
        await report.step("digest: tags") { "\(try await digest.tags().count)" }
    }

    /// The writing half.
    private func writeChecks(_ report: Report) async {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = "/INBOX/snctl-check-\(stamp)"
        var made: [SNFileID] = []
        let before = report.failures
        func counting(_ name: String, _ body: () async throws -> String) async {
            await report.step(name, body)
        }

        var folderID: SNFileID?
        await counting("device: make \(folder)") {
            let entry = try await device.createFolder(atPath: folder)
            folderID = entry.id
            return "id \(entry.id)"
        }

        for (name, size) in [("small.bin", 1024), ("large.bin", 9 * 1024 * 1024 + 123)] {
            let path = "\(folder)/\(name)"
            let bytes = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
            let md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            await counting("device: upload \(name) (\(size > 8 * 1024 * 1024 ? "multipart" : "one PUT"))") {
                let entry = try await device.upload(bytes, toPath: path)
                made.append(entry.id)

                guard entry.contentHash == nil || entry.contentHash == md5 else {
                    throw CheckFailure("the service answered hash \(entry.contentHash ?? "-"), the file's is \(md5)")
                }

                return "id \(entry.id)"
            }
            await counting("device: download \(name) and compare") {
                guard let entry = try await device.entry(atPath: path) else {
                    throw CheckFailure("not found after upload")
                }

                return try await withScratchFile(try await device.download(entry.id)) { file in
                    guard try Data(contentsOf: file) == bytes else {
                        throw CheckFailure("the bytes came back different")
                    }

                    return "\(commands.bytes(Int64(size))) identical"
                }
            }
        }

        if let folderID { await recycleChecks(report, folder: folder, folderID: folderID) }

        for id in made {
            await counting("device: delete file \(id)") {
                try await device.delete(id)
                return ""
            }
        }

        if let folderID {
            await counting("device: delete \(folder)") {
                try await device.delete(folderID)
                return ""
            }
        }

        if report.failures > before {
            print("(check \(folder) on the account: something there may have been left behind)")
        }
    }
}

/// Runs `body` with `file`, a scratch file the caller has just been handed,
/// and removes the file once `body` has finished, however it finished.
///
/// The one place the check's downloads are cleaned up, so that a step cannot
/// return or throw past a file it was given.
func withScratchFile<T>(_ file: URL, _ body: (URL) async throws -> T) async rethrows -> T {
    try await withScratchFiles([file]) { _ in try await body(file) }
}

/// Runs `body` with `files`, scratch files the caller has just been handed,
/// and removes every one of them once `body` has finished, however it
/// finished.
func withScratchFiles<T>(_ files: [URL], _ body: ([URL]) async throws -> T) async rethrows -> T {
    defer { for file in files { try? FileManager.default.removeItem(at: file) } }

    return try await body(files)
}

/// The run's tally, one line per step.
final class Report {
    private(set) var failures = 0

    /// Runs one step, prints PASS or FAIL with its detail or error, and counts failures.
    func step(_ name: String, _ body: () async throws -> String) async {
        do {
            let detail = try await body()
            print("PASS  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        } catch {
            failures += 1
            print("FAIL  \(name) — \(SNCtl.describe(error))")
        }
    }
}

/// The error a step throws when its own check does not hold.
struct CheckFailure: Error, CustomStringConvertible {
    /// The message printed after FAIL.
    let description: String
    /// Creates a failure with the given message.
    init(_ description: String) { self.description = description }
}
