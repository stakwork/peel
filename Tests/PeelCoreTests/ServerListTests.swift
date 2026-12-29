import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Which private servers there are, and which one each app reaches.
struct ServerListTests {
    @Test func aPeelThatKnewOneServerHasThatOne() throws {
        let item = MemoryItem()
        #expect(try ServerList.read(item).servers.map(\.id) == [""])
        try item.write(Data("?".utf8))
        #expect(throws: DecodingError.self) { try ServerList.read(item) }
    }

    /// An app reaches one server at a time, and none by itself: not a new one
    /// after its own was removed.
    @Test func anAppReachesOneServer() throws {
        let item = MemoryItem()
        var list = ServerList()
        let first = list.add(), second = list.add()
        #expect(first == "" && !second.isEmpty)
        list.use("acme/node", on: first)
        list.note("acme/node", for: second)
        #expect(list.apps(of: first) == ["acme/node"] && list.apps(of: second) == [])
        list.use("acme/node", on: second)
        #expect(list.apps(of: first) == [] && list.server(of: "acme/node")?.id == second)
        try list.write(to: item)
        #expect(try ServerList.read(item) == list)

        list.remove(second)
        #expect(list.server(of: "acme/node") == nil && list.knows("acme/node") && list.apps(of: first) == [])
        // With none left it is as before the first.
        list.remove(first)
        #expect(!list.knows("acme/node") && list.add() == "")
        list.remove("")
        try list.write(to: item)
        #expect(item.value == nil)
    }

    /// Each server's items are its own; the first one's are where they were.
    @Test func eachServerKeepsItsOwnItems() throws {
        let temp = TempProfile(), profile = Profile(developmentAt: temp.url)
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        for (name, item) in [("server", profile.server), ("server-setup", profile.serverSetup), ("run-stores", profile.runStores)] {
            try item("").write(Data("first".utf8))
            try item("ab12").write(Data("second".utf8))
            #expect(try Data(contentsOf: temp.url.appendingPathComponent(name)) == Data("first".utf8))
            #expect(try item("ab12").read() == Data("second".utf8))
        }
        var list = ServerList.one
        let added = list.add()
        try profile.server(added).write(Data("third".utf8))
        try list.write(to: profile.servers)
        // Signing out removes every one of them, and the list.
        try profile.deleteServers()
        #expect(try profile.server("").read() == nil && profile.runStores("").read() == nil)
        #expect(try profile.server(added).read() == nil && profile.servers.read() == nil)
    }
}
