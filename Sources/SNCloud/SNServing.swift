// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// The account as everything above the protocol sees it: logged in or not, a
/// login to make, a code to confirm it, a way out.
///
/// The access token never appears here. It is the one thing that must not
/// travel past `SNCloud`, and a port that offered it would be an invitation to
/// carry one into a view model.
public protocol SNAccountServing: Sendable {
    /// Whether a token is held that has not run out.
    var isLoggedIn: Bool { get async throws }
    /// The account name the person logged in with, or `nil` when none is stored.
    var account: String? { get async throws }
    /// Logs in, returning whether the login is done or wants an emailed code.
    func logIn(account: String, password: String, countryCode: Int?) async throws -> SNLoginOutcome
    /// Asks the service to email the code a pending login needs.
    func sendVerificationCode() async throws
    /// Finishes a pending login with the code from the email.
    func verify(code: String) async throws
    /// Drops the token and ends the session.
    func logOut() async throws
}

/// Defaults for the port, so a caller can omit what it does not use.
extension SNAccountServing {
    /// Logs in without a country code, for an email account.
    public func logIn(account: String, password: String) async throws -> SNLoginOutcome {
        try await logIn(account: account, password: password, countryCode: nil)
    }
}

/// The session is the production account service.
extension SNSession: SNAccountServing {}

/// The cloud as a library talks to it. The production client is an actor with
/// a session and retries behind it; tests and a composition root pass this port
/// so the packages above do not have to name that actor.
public protocol SNFileServing: Sendable {
    /// Lists the entries of a folder in the given order.
    func list(_ folder: SNFileID, order: SNSortOrder, ascending: Bool) async throws -> [SNEntry]
    /// Searches the account's entries by name.
    func search(_ name: String, order: SNSortOrder, ascending: Bool) async throws -> [SNEntry]
    /// Finds the entry with this name directly in the folder, or `nil` when there is none.
    func entry(named name: String, in folder: SNFileID) async throws -> SNEntry?
    /// Creates a folder in the parent and returns it.
    func createFolder(named name: String, in parent: SNFileID) async throws -> SNEntry
    /// Deletes the entries from their parent folder.
    func delete(_ ids: [SNFileID], from parent: SNFileID) async throws
    /// Moves the entries from their parent to another folder.
    func move(_ ids: [SNFileID], from parent: SNFileID, to destination: SNFileID) async throws
    /// Copies the entries from their parent to another folder.
    func copy(_ ids: [SNFileID], from parent: SNFileID, to destination: SNFileID) async throws
    /// Gives one entry a new name.
    func rename(_ id: SNFileID, to name: String) async throws
    /// Reads the account's used and total storage.
    func capacity() async throws -> SNCapacity
    /// Reads the logged-in user's profile.
    func user() async throws -> SNUser
    /// Reads the path of an entry from the root down.
    func location(of id: SNFileID) async throws -> SNLocation
    /// Downloads a file to a local URL and reports progress; `size` is the size to check against when known.
    func download(_ id: SNFileID, expecting size: Int64?, onProgress: @escaping TransferProgress) async throws -> URL
    /// Converts the given pages of a note to a PDF and downloads it, reporting progress.
    func pdf(ofNote id: SNFileID, pages: [Int], onProgress: @escaping TransferProgress) async throws -> URL
    /// Uploads a local file into a folder, under `name` or its own name, and reports progress.
    func upload(
        contentsOf file: URL,
        named name: String?,
        to folder: SNFileID,
        onProgress: @escaping TransferProgress
    ) async throws
}

/// Defaults for the port: the root folder, name order and no progress.
extension SNFileServing {
    /// Lists a folder by name, ascending; the root by default.
    public func list(_ folder: SNFileID = .root) async throws -> [SNEntry] {
        try await list(folder, order: .name, ascending: true)
    }

    /// Downloads a file with no size check and no progress reporting.
    public func download(_ id: SNFileID) async throws -> URL {
        try await download(id, expecting: nil, onProgress: { _, _ in })
    }

    /// Uploads a file under its own name, with no progress reporting; the root by default.
    public func upload(contentsOf file: URL, to folder: SNFileID = .root) async throws {
        try await upload(contentsOf: file, named: nil, to: folder, onProgress: { _, _ in })
    }
}

/// The client is the production file service.
extension SNClient: SNFileServing {}

/// The cloud by path, as the device API serves it. A port of its own rather
/// than more of `SNFileServing`: the two APIs name the same tree differently,
/// and a caller that holds one kind of name should not be handed the other.
public protocol SNDeviceFileServing: Sendable {
    /// The device's serial as the device API names it.
    var equipmentNo: String { get async throws }
    /// Lists the entries under a path, optionally including everything below.
    func list(path: String, recursive: Bool) async throws -> [SNDeviceEntry]
    /// Lists the entries of a folder by identifier, optionally including everything below.
    func list(folder: SNFileID, recursive: Bool) async throws -> [SNDeviceEntry]
    /// Reads one entry by identifier, or `nil` when it does not exist.
    func entry(_ id: SNFileID) async throws -> SNDeviceEntry?
    /// Reads one entry by path, or `nil` when it does not exist.
    func entry(atPath path: String) async throws -> SNDeviceEntry?
    /// Reads the account's used and allowed storage.
    func spaceUsage() async throws -> SNSpaceUsage
    /// Creates a folder at a path; `autorename` picks a free name when it is taken.
    func createFolder(atPath path: String, autorename: Bool) async throws -> SNDeviceEntry
    /// Deletes an entry.
    func delete(_ id: SNFileID) async throws
    /// Moves an entry to a path and returns it, or `nil` when the service does not say.
    func move(_ id: SNFileID, toPath path: String, autorename: Bool) async throws -> SNDeviceEntry?
    /// Copies an entry to a path and returns the copy, or `nil` when the service does not say.
    func copy(_ id: SNFileID, toPath path: String, autorename: Bool) async throws -> SNDeviceEntry?
    /// Downloads a file, or a byte range of it, to a local URL and reports progress.
    func download(_ id: SNFileID, range: ClosedRange<Int64>?, onProgress: @escaping TransferProgress) async throws
        -> URL
    /// Uploads a local file to a path and returns the entry it became.
    func upload(contentsOf file: URL, toPath path: String, onProgress: @escaping TransferProgress) async throws
        -> SNDeviceEntry
    /// Runs `body` inside a sync the server has opened; it is told whether the server already holds data.
    func withSyncLock<T: Sendable>(_ body: @Sendable (_ serverHasData: Bool) async throws -> T) async throws -> T
}

/// The client is the production device service.
extension SNDeviceClient: SNDeviceFileServing {}
