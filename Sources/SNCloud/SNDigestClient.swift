// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// The protocol client for the digest API: the passages the tablet collects
/// from documents and notes, the groups they are kept in and the tags they
/// carry.
///
/// Digest requests use the summary endpoints on the app host.
///
/// Handwritten comments use separate file upload and download endpoints.
///
/// **Deletes differ.** A digest or a group is marked deleted and stops being
/// listed; deleting a group leaves its digests where they were. A tag is
/// removed outright.
public actor SNDigestClient {
    /// The login the calls are made under; it also supplies the device identity.
    let session: SNSession
    /// The transport every call goes through.
    let channel: SNChannel
    /// The clock that stamps creation and change times, replaceable so tests are deterministic.
    private let now: @Sendable () -> Date

    /// How many entries one page asks for.
    static let pageSize = 100
    /// A ceiling on pages, against a server whose page count never runs out.
    static let pageLimit = 10_000

    /// A client over `session`; `now` supplies the timestamps written into groups and digests.
    public init(session: SNSession, now: @escaping @Sendable () -> Date = Date.init) {
        self.session = session
        self.channel = session.channel
        self.now = now
    }

    // MARK: - Groups

    /// Every digest group of the account.
    public func groups() async throws -> [SNDigestGroup] {
        try await groups(generation: session.loginGeneration())
    }

    /// Make a group, and answer with its identifier.
    ///
    /// `uniqueIdentifier` is what digests will name it by; a taken one is
    /// `alreadyExists`. The fingerprint is the tablet's unless one is given —
    /// see `DigestFingerprint`.
    @discardableResult
    public func createGroup(
        named name: String,
        description: String? = nil,
        uniqueIdentifier: String = SNDigestClient.newIdentifier(),
        md5Hash: String? = nil
    ) async throws -> SNDigestID {
        let stamp = try now().milliseconds
        return try await call(
            SNPath.digestGroupAdd,
            body: NewGroup(
                uniqueIdentifier: uniqueIdentifier,
                name: name,
                description: description,
                md5Hash: md5Hash ?? DigestFingerprint.group(uniqueIdentifier: uniqueIdentifier, name: name),
                creationTime: stamp,
                lastModifiedTime: stamp
            ),
            changes: true,
            as: Made.self
        ).identifier()
    }

    /// Rename a group, and give it a description — or keep the one it has,
    /// with `nil`.
    ///
    /// The new fingerprint is made of the group's `uniqueIdentifier`, which the
    /// update does not carry, so the group is looked up first unless `md5Hash`
    /// is given; one that is not listed is `notFound`.
    public func updateGroup(_ id: SNDigestID, name: String, description: String? = nil, md5Hash: String? = nil)
        async throws
    {
        let generation = await session.loginGeneration()
        var fingerprint = md5Hash

        if fingerprint == nil {
            guard let current = try await groups(generation: generation).first(where: { $0.id == id }) else {
                throw SNError.notFound(code: "E0339")
            }

            fingerprint = DigestFingerprint.group(uniqueIdentifier: current.uniqueIdentifier, name: name)
        }

        try await call(
            SNPath.digestGroupUpdate,
            method: "PUT",
            body: GroupChange(
                id: id,
                name: name,
                description: description,
                md5Hash: fingerprint ?? "",
                lastModifiedTime: now().milliseconds
            ),
            changes: true,
            generation: generation
        )
    }

    /// Mark a group deleted. Its digests stay, still naming it.
    public func deleteGroup(_ id: SNDigestID) async throws {
        try await call(SNPath.digestGroupDelete, method: "DELETE", body: ByID(id: id), changes: true)
    }

    // MARK: - Digests

    /// The digests in the group named `group` — its `uniqueIdentifier` — or,
    /// with `nil`, every digest of the account.
    public func digests(in group: String? = nil) async throws -> [SNDigest] {
        try await pages(
            SNPath.digests, query: { Query(page: $0, size: Self.pageSize, parentUniqueIdentifier: group) },
            as: Marked<SNDigest>.self
        )
        .liveValues()
    }

    /// The digests with these identifiers; the deleted and the unknown ones are
    /// left out.
    public func digests(_ ids: [SNDigestID]) async throws -> [SNDigest] {
        guard !ids.isEmpty else { return [] }

        return try await digests(ids, generation: session.loginGeneration())
    }

    /// The fingerprints of the digests in `group`, or of all of them: what a
    /// sync compares before it asks for the text.
    public func fingerprints(in group: String? = nil) async throws -> [SNDigestFingerprint] {
        try await pages(
            SNPath.digestHashes,
            query: { Query(page: $0, size: Self.pageSize, parentUniqueIdentifier: group) },
            as: SNDigestFingerprint.self
        )
        .uniqued(by: \.id)
    }

    /// The `sourceType` a tablet gave a digest typed on it, rather than taken
    /// from a document (`1`); the service's other values are not on record.
    public static let typedSourceType = 4

    /// Make a digest, and answer with its identifier.
    ///
    /// Named as the tablet names its own: `uniqueIdentifier` goes into the
    /// metadata as `unique_identifier`, and the author as `author`, merged into
    /// whatever JSON object the draft's metadata holds; the columns of those
    /// names are left empty.
    @discardableResult
    public func create(
        _ draft: SNDigestDraft,
        uniqueIdentifier: String = SNDigestClient.newIdentifier()
    ) async throws -> SNDigestID {
        try Self.check(draft)
        var draft = draft
        // What the tablet sends for a digest typed on it: a source type of 4,
        // and empty strings where it has no source, group or comment.
        draft.sourceType = draft.sourceType ?? Self.typedSourceType
        draft.sourcePath = draft.sourcePath ?? ""
        draft.groupIdentifier = draft.groupIdentifier ?? ""
        draft.comment = draft.comment ?? ""
        draft.metadata = try DigestFingerprint.metadata(
            draft.metadata, uniqueIdentifier: uniqueIdentifier, author: draft.author)
        let fingerprint =
            draft.md5Hash
            ?? DigestFingerprint.digest(
                .init(
                    content: draft.content,
                    group: draft.groupIdentifier,
                    sourceType: draft.sourceType,
                    sourcePath: draft.sourcePath,
                    metadata: draft.metadata,
                    comment: draft.comment,
                    handwritingName: draft.handwriting?.name
                ))
        let stamp = try now().milliseconds
        return try await call(
            SNPath.digestAdd,
            body: DigestBody(draft: draft, id: nil, md5Hash: fingerprint, creationTime: stamp, lastModifiedTime: stamp),
            changes: true,
            as: Made.self
        ).identifier()
    }

    /// Change the fields of a digest that `draft` names; the rest stay.
    ///
    /// A change to a field the fingerprint is made of — the content, the
    /// group, the source type and path, the metadata, the comment — gets a new fingerprint unless
    /// `md5Hash` is given; the digest is read first for the fields the draft
    /// leaves as they are, and one that is not there is `notFound`. A new
    /// author is written into the metadata, as the tablet keeps it, and so
    /// changes the fingerprint too.
    ///
    /// Two writes to one digest from this session are not run side by side: a
    /// fingerprint worked out from the digest as one of them read it would not
    /// be the fingerprint of what both of them leave. The second is refused
    /// with `rejected(code: "SNCloud.busy")`. Another device writing at the
    /// same moment cannot be kept out — the service has no conditional write.
    public func update(_ id: SNDigestID, with draft: SNDigestDraft) async throws {
        try Self.check(draft)
        let generation = await session.loginGeneration()
        try await exclusively(id) { try await self.write(id, with: draft, generation: generation) }
    }

    /// Mark a digest deleted. Not while a write to it from this session runs.
    public func delete(_ id: SNDigestID) async throws {
        try await exclusively(id) {
            try await self.call(SNPath.digestDelete, method: "DELETE", body: ByID(id: id), changes: true)
        }
    }

    /// The code of the refusal a second write to one digest meets.
    public static let busy = "SNCloud.busy"

    // MARK: - Handwritten comments

    /// Put a handwritten comment's file in the cloud, and answer with what a
    /// digest names it by — to be set as its `SNDigestDraft.handwriting`.
    ///
    /// `name` is the name the tablet keeps it under, `<32 hex>.mark` unless
    /// given. The service answers the apply as it answers a file's — an S3
    /// object signed for one PUT on the official cloud, a form on a private one
    /// — and the bytes go the same way, with the stored name the service chose.
    public func uploadHandwriting(contentsOf file: URL, named name: String? = nil) async throws -> SNDigestHandwriting {
        let name = name ?? "\(Self.newIdentifier()).mark"
        let original = try Original.measure(file, name: name)
        // One login from the apply to the last byte, as for a file.
        let login = await session.loginGeneration()
        let slot = try await channel.call(
            SNPath.digestHandwritingApply,
            on: .app,
            body: HandwritingApply(fileName: name, equipmentNo: try await session.identity().equipmentNo),
            by: session,
            channel: true,
            changes: false,
            generation: login,
            as: UploadSlot.self
        )
        let signer = channel.s3Signer(session: session, fileServer: slot.fileServer, generation: login)
        let server = FormServer(
            host: channel.endpoints.appHost, token: try await session.accessToken(forGeneration: login))
        let stored = try await Transfers(channel: channel).send(
            original, to: slot, signer: signer, server: server, onProgress: { _, _ in })
        return SNDigestHandwriting(name: name, innerName: slot.innerName ?? stored, md5: original.md5)
    }

    /// The handwritten comment's file of `digest`, into a temporary file the
    /// caller then owns, checked against its MD5 — or `nil` for a digest that
    /// has none.
    public func handwriting(of digest: SNDigest, onProgress: @escaping TransferProgress = { _, _ in }) async throws
        -> URL?
    {
        guard digest.handwritingInnerName != nil else { return nil }

        let link = try await call(
            SNPath.digestHandwriting, body: ByID(id: digest.id), changes: false, as: HandwritingLink.self)

        guard let url = link.url.flatMap(URL.init(string:)) else {
            throw SNError.malformedResponse("download/summary named no link")
        }

        return try await Transfers(channel: channel).fetch(
            url.servedFrom(channel.endpoints.appHost),
            limit: Transfers.downloadLimit,
            md5: digest.handwritingMD5,
            onProgress: onProgress
        )
    }

    // MARK: - Tags

    /// Every tag of the account.
    public func tags() async throws -> [SNDigestTag] {
        try await call(SNPath.digestTags, method: "GET", body: NoBody(), changes: false, as: TagList.self)
            .summaryTagDOList ?? []
    }

    /// Make a tag. A name already taken is `alreadyExists`.
    @discardableResult
    public func createTag(named name: String) async throws -> SNDigestID {
        try await call(SNPath.digestTagAdd, body: TagName(name: name), changes: true, as: Made.self).identifier()
    }

    /// Rename a tag. A name already taken is `alreadyExists`; an unknown tag
    /// is `notFound`.
    public func renameTag(_ id: SNDigestID, to name: String) async throws {
        try await call(SNPath.digestTagUpdate, method: "PUT", body: TagChange(id: id, name: name), changes: true)
    }

    /// Delete a tag, for good. The digests that carry it keep its name.
    public func deleteTag(_ id: SNDigestID) async throws {
        try await call(SNPath.digestTagDelete, method: "DELETE", body: ByID(id: id), changes: true)
    }

    /// A new `uniqueIdentifier` in the tablet's form: 32 lowercase hex digits.
    public static func newIdentifier() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

// MARK: - Inside

/// Calls shared by the public methods, which let a caller pin one login across several of them.
extension SNDigestClient {
    /// Every group, read under an already taken login generation.
    private func groups(generation: Int) async throws -> [SNDigestGroup] {
        try await pages(
            SNPath.digestGroups, generation: generation, query: { Query(page: $0, size: Self.pageSize) },
            as: Marked<SNDigestGroup>.self
        ).liveValues()
    }

    /// The digests with these identifiers, read under an already taken login generation.
    private func digests(_ ids: [SNDigestID], generation: Int) async throws -> [SNDigest] {
        try await call(
            SNPath.digestsByID, body: ByIDs(ids: ids), changes: false, generation: generation, as: DigestList.self
        )
        .summaryDOList ?? []
    }

    /// Applies `draft` to the digest `id`, computing the fingerprint and the metadata the draft leaves out.
    private func write(_ id: SNDigestID, with draft: SNDigestDraft, generation: Int) async throws {
        var draft = draft
        var fingerprint = draft.md5Hash
        let hashed =
            draft.content != nil || draft.groupIdentifier != nil || draft.sourceType != nil
            || draft.sourcePath != nil || draft.metadata != nil || draft.comment != nil || draft.author != nil
            || draft.handwriting != nil

        if hashed, fingerprint == nil || draft.author != nil {
            guard let current = try await digests([id], generation: generation).first else {
                throw SNError.notFound(code: "E0340")
            }

            if let author = draft.author {
                draft.metadata = try DigestFingerprint.metadata(
                    draft.metadata ?? current.metadata, uniqueIdentifier: nil, author: author)
            }

            if fingerprint == nil {
                fingerprint = DigestFingerprint.digest(
                    .init(
                        content: draft.content ?? current.content,
                        group: draft.groupIdentifier ?? current.groupIdentifier,
                        sourceType: draft.sourceType ?? current.sourceType,
                        sourcePath: draft.sourcePath ?? current.sourcePath,
                        metadata: draft.metadata ?? current.metadata,
                        comment: draft.comment ?? current.comment,
                        handwritingName: draft.handwriting?.name ?? current.handwritingName
                    ))
            }
        }

        try await call(
            SNPath.digestUpdate,
            method: "PUT",
            body: DigestBody(
                draft: draft, id: id, md5Hash: fingerprint, creationTime: nil, lastModifiedTime: now().milliseconds),
            changes: true,
            generation: generation
        )
    }

    /// `body`, with the digest claimed on the session for its length.
    private func exclusively(_ id: SNDigestID, _ body: @Sendable () async throws -> Void) async throws {
        guard await session.claimDigestWrite(id.rawValue) else {
            throw SNError.rejected(code: Self.busy, message: "another write to digest \(id) is running on this session")
        }

        do {
            try await body()
            await session.releaseDigestWrite(id.rawValue)
        } catch {
            await session.releaseDigestWrite(id.rawValue)
            throw error
        }
    }

    /// A tag with a comma in it would come back as two: the service keeps a
    /// digest's tags as one comma-separated string.
    static func check(_ draft: SNDigestDraft) throws {
        if let tag = draft.tags?.first(where: { $0.contains(",") }) {
            throw SNError.malformedResponse("a digest tag cannot contain a comma: \(tag)")
        }
    }

    /// Every page of a paged query, from the first, until the service's page
    /// count is reached or a page comes back empty.
    private func pages<Item: Decodable & Sendable>(
        _ path: String,
        generation fixed: Int? = nil,
        query: (_ page: Int) -> Query,
        as item: Item.Type
    ) async throws -> [Item] {
        let generation = if let fixed { fixed } else { await session.loginGeneration() }
        var items: [Item] = []

        for page in 1...Self.pageLimit {
            let answer = try await call(
                path, body: query(page), changes: false, generation: generation, as: Page<Item>.self)
            let rows = answer.rows
            items += rows
            // Without a page count, a short page is the last one.
            let last = answer.totalPages.map { Int64(page) >= $0.value } ?? (rows.count < Self.pageSize)

            if rows.isEmpty || last { return items }
        }

        throw SNError.malformedResponse("the digest listing ran past \(Self.pageLimit) pages")
    }

    /// Posts a digest-API call and decodes the answer as `Payload`.
    private func call<Payload: Decodable & Sendable>(
        _ path: String,
        method: String = "POST",
        body: some Encodable & Sendable,
        changes: Bool,
        generation: Int? = nil,
        as payload: Payload.Type
    ) async throws -> Payload {
        // With `channel`, so that the change feed leaves this installation's
        // own changes out of what it announces to it.
        try await channel.call(
            path, on: .app, method: method, body: body, by: session, channel: true, changes: changes,
            generation: generation, as: Payload.self
        )
    }

    /// The same call for an answer with nothing in it.
    private func call(
        _ path: String,
        method: String = "POST",
        body: some Encodable & Sendable,
        changes: Bool,
        generation: Int? = nil
    ) async throws {
        _ = try await call(
            path, method: method, body: body, changes: changes, generation: generation, as: SNChannel.Nothing.self)
    }
}

// MARK: - Wire shapes

/// A paged query. `page` and `size` are always sent: the service unboxes both
/// and fails with a bare `500` on a missing one.
private struct Query: Encodable {
    /// The page to read, from 1.
    let page: Int
    /// How many rows a page holds.
    let size: Int
    /// Restricts a digest query to one group, by its `uniqueIdentifier`.
    var parentUniqueIdentifier: String?
}

/// A page of any of the three paged answers; the rows sit under a name of
/// their own in each.
private struct Page<Item: Decodable & Sendable>: Decodable, Sendable {
    /// The number of pages, when the service says.
    let totalPages: WireInt64?
    /// The rows of this page.
    let rows: [Item]

    /// Server keys of a page: the count and the two names the rows are listed under.
    private enum Keys: String, CodingKey { case totalPages, summaryDOList, summaryInfoVOList }

    /// Reads a page, taking the rows from whichever list name is present.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        totalPages = try? container.decodeIfPresent(WireInt64.self, forKey: .totalPages)
        rows =
            try container.decodeIfPresent([Item].self, forKey: .summaryDOList)
            ?? container.decodeIfPresent([Item].self, forKey: .summaryInfoVOList)
            ?? []
    }
}

/// Answer to a request for digests by identifier.
private struct DigestList: Decodable {
    /// The digests found.
    let summaryDOList: [SNDigest]?
}

/// Body of a request for a handwriting upload slot.
private struct HandwritingApply: Encodable {
    /// The name the handwritten comment's file will have.
    let fileName: String
    /// The installation name the upload is made under.
    let equipmentNo: String
}

/// Answer to a handwriting download request.
private struct HandwritingLink: Decodable {
    /// Where to fetch the handwritten comment's file.
    let url: String?
}

/// Answer to a request for the account's tags.
private struct TagList: Decodable {
    /// The tags found.
    let summaryTagDOList: [SNDigestTag]?
}

/// What every "add" answers: the new row's identifier.
private struct Made: Decodable {
    /// The identifier of the new row.
    let id: SNDigestID?

    /// The new row's identifier, or an error when the answer named none.
    func identifier() throws -> SNDigestID {
        guard let id else { throw SNError.malformedResponse("the digest API named no new identifier") }

        return id
    }
}

/// Body of the calls that act on one row by identifier.
private struct ByID: Encodable {
    /// The row the call acts on.
    let id: SNDigestID
}

/// Body of the calls that act on several rows.
private struct ByIDs: Encodable {
    /// The rows the call acts on.
    let ids: [SNDigestID]
}

/// Body of a tag creation.
private struct TagName: Encodable {
    /// The text of the new tag.
    let name: String
}

/// Body of a tag rename.
private struct TagChange: Encodable {
    /// The tag to rename.
    let id: SNDigestID
    /// The new text.
    let name: String
}

/// Body of a group creation.
private struct NewGroup: Encodable {
    /// The name digests use to say they belong to this group.
    let uniqueIdentifier: String
    /// The group's display name.
    let name: String
    /// The group's description, if any.
    let description: String?
    /// The fingerprint stored with the group.
    let md5Hash: String
    /// The creation time in milliseconds.
    let creationTime: Int64
    /// The time of the last change in milliseconds.
    let lastModifiedTime: Int64
}

/// Body of a group rename or description change.
private struct GroupChange: Encodable {
    /// The group to change.
    let id: SNDigestID
    /// The group's new name.
    let name: String
    /// The group's new description, if any.
    let description: String?
    /// The fingerprint stored with the group.
    let md5Hash: String
    /// The time of the change in milliseconds.
    let lastModifiedTime: Int64
}

/// A digest's fields under the service's names, those the draft leaves `nil`
/// left out — which is what makes an update touch only the rest.
private struct DigestBody: Encodable {
    /// The fields to send.
    let draft: SNDigestDraft
    /// The digest's identifier; `nil` on creation.
    let id: SNDigestID?
    /// The fingerprint stored with the digest.
    let md5Hash: String?
    /// The creation time in milliseconds; `nil` on an update.
    let creationTime: Int64?
    /// The time of the change in milliseconds.
    let lastModifiedTime: Int64

    /// Writes the fields of the draft under the service's names, leaving out those the draft leaves `nil`.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: SummaryKeys.self)
        try container.encodeIfPresent(id, forKey: .id)

        if id == nil { try container.encodeIfPresent(draft.fileID?.rawValue, forKey: .fileId) }

        try container.encodeIfPresent(draft.groupIdentifier, forKey: .parentUniqueIdentifier)
        try container.encodeIfPresent(draft.content, forKey: .content)
        try container.encodeIfPresent(draft.sourcePath, forKey: .sourcePath)
        try container.encodeIfPresent(draft.dataSource, forKey: .dataSource)
        try container.encodeIfPresent(draft.sourceType, forKey: .sourceType)
        try container.encodeIfPresent(draft.tags?.joined(separator: ","), forKey: .tags)
        try container.encodeIfPresent(draft.metadata, forKey: .metadata)
        try container.encodeIfPresent(draft.comment, forKey: .commentStr)

        if let handwriting = draft.handwriting {
            try container.encode(handwriting.name, forKey: .commentHandwriteName)
            try container.encode(handwriting.innerName, forKey: .handwriteInnerName)
            try container.encode(handwriting.md5, forKey: .handwriteMD5)
        } else if id == nil {
            // A new digest without one, which the tablet sends as "".
            try container.encode("", forKey: .commentHandwriteName)
        }

        // The author goes in the metadata, as the tablet keeps it.
        try container.encodeIfPresent(md5Hash, forKey: .md5Hash)
        try container.encodeIfPresent(creationTime, forKey: .creationTime)
        try container.encode(lastModifiedTime, forKey: .lastModifiedTime)
    }
}

/// Client-computed fingerprints for groups and digests.
///
/// - a group: `md5(uniqueIdentifier + name)` — the tablet gives a group no
///   description, so none is summed;
/// - a digest: `md5(content + parentUniqueIdentifier + sourceType + sourcePath
///   + metadata + commentStr + commentHandwriteName)`, the metadata as the
///   JSON text stored.
///
/// Missing fields contribute an empty string. The service stores the supplied hash.
enum DigestFingerprint {
    /// The fingerprint of a group, from its identifier and name.
    static func group(uniqueIdentifier: String, name: String) -> String {
        Digests.md5(Data((uniqueIdentifier + name).utf8))
    }

    /// The fields a digest's fingerprint is summed from, in the order summed.
    struct Fields {
        /// The passage text.
        var content: String?
        /// The `uniqueIdentifier` of the group it is in.
        var group: String?
        /// The service's number for the source.
        var sourceType: Int?
        /// The path of the source file.
        var sourcePath: String?
        /// The metadata JSON text, with the identifier merged in.
        var metadata: String?
        /// The typed comment.
        var comment: String?
        /// The name of the handwritten comment's file.
        var handwritingName: String?
    }

    /// The fingerprint of a digest, from the fields in the order the tablet sums them.
    static func digest(_ fields: Fields) -> String {
        let parts = [
            fields.content, fields.group, fields.sourceType.map(String.init), fields.sourcePath, fields.metadata,
            fields.comment, fields.handwritingName,
        ]
        return Digests.md5(Data(parts.map { $0 ?? "" }.joined().utf8))
    }

    /// `metadata` with `unique_identifier` in it — added to the JSON object it
    /// holds, unless that object names one already — and with `author` set
    /// when one is given. Metadata that is not a JSON object is refused: there
    /// is nowhere in it to put either.
    static func metadata(_ metadata: String?, uniqueIdentifier: String?, author: String?) throws -> String {
        var object: [String: Any] = [:]

        if let metadata, !metadata.isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any] else {
                throw SNError.malformedResponse("a digest's metadata must be a JSON object")
            }

            object = parsed
        }

        if let uniqueIdentifier, object[key] == nil { object[key] = uniqueIdentifier }

        if let author { object[authorKey] = author }

        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// The metadata key under which the tablet stores a digest's own identifier.
    static let key = "unique_identifier"
    /// The metadata key under which the author is stored.
    static let authorKey = "author"
}
