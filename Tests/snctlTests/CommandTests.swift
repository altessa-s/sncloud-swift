// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import SNCloud
import Testing

@testable import snctl

/// Transport that records the path of every request and answers each with a successful entry lookup.
private actor CommandTransport: SNTransporting {
    /// URL paths of the requests received, in order.
    private(set) var paths: [String] = []

    /// Records the request path and returns a fixed success body.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        paths.append(url.path)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let body = #"{"success":true,"entriesVO":{"id":1,"name":"..","tag":"file"}}"#
        return (Data(body.utf8), response)
    }
}

/// Secret store that returns a fixed token for every secret and ignores writes and discards.
private struct CommandSecrets: SNSecretStoring {
    /// Returns the fixed token for any secret.
    func secret(_ which: SNSecret) throws -> String? { "synthetic" }
    /// Ignores the write.
    func keep(_ value: String, as which: SNSecret) throws {}
    /// Ignores the discard.
    func discard(_ which: SNSecret) throws {}
}

/// Pins that PNG export with an unusable output name fails after the single path lookup and creates no page files.
@Test("An unusable output name stops PNG export before it creates page files")
func invalidExportName() async throws {
    let transport = CommandTransport()
    let host = try #require(URL(string: "https://cloud.invalid"))
    let session = SNSession(endpoints: .privateCloud(host), transport: transport, secrets: CommandSecrets())
    let command = Commands(session: session, arguments: ["/note"])
    await #expect(throws: SNError.self) { try await command.run("png") }
    #expect(await transport.paths == ["/api/file/3/files/query/by/path_v3"])
}

/// Pins that a recycle-bin command with a malformed identifier fails with that message before it sends any request.
@Test("A malformed recycle-bin argument stops the entire command", arguments: ["restore", "purge"])
func invalidRecycleArgument(_ operation: String) async throws {
    let transport = CommandTransport()
    let host = try #require(URL(string: "https://cloud.invalid"))
    let session = SNSession(endpoints: .privateCloud(host), transport: transport, secrets: CommandSecrets())
    let command = Commands(session: session, arguments: ["123", "invalid"])
    await #expect {
        try await command.run(operation)
    } throws: { error in
        String(describing: error) == "invalid file identifier: invalid"
    }
    #expect(await transport.paths.isEmpty)
}
