// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import SNCloud
@testable import snctl
import Testing

private actor CommandTransport: SNTransporting {
    private(set) var paths: [String] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        paths.append(url.path)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let body = #"{"success":true,"entriesVO":{"id":1,"name":"..","tag":"file"}}"#
        return (Data(body.utf8), response)
    }
}

private struct CommandSecrets: SNSecretStoring {
    func secret(_ which: SNSecret) throws -> String? { "synthetic" }
    func keep(_ value: String, as which: SNSecret) throws {}
    func discard(_ which: SNSecret) throws {}
}

@Test("An unusable output name stops PNG export before it creates page files")
func invalidExportName() async throws {
    let transport = CommandTransport()
    let host = try #require(URL(string: "https://cloud.invalid"))
    let session = SNSession(endpoints: .privateCloud(host), transport: transport, secrets: CommandSecrets())
    let command = Commands(session: session, arguments: ["/note"])
    await #expect(throws: SNError.self) { try await command.run("png") }
    #expect(await transport.paths == ["/api/file/3/files/query/by/path_v3"])
}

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
