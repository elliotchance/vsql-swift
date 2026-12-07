import Foundation
import Testing

@testable import VSQL

struct OptionsTests {
    @Test func everyOption() throws {
        // 0 is a value of its own for the timeouts and the cache size.
        let options = ConnectionOptions(
            lockTimeout: .zero, createIndexTimeout: .milliseconds(1500),
            isolationLevel: .serializable, cacheSize: 0, pageSize: 1024, fullFsync: true)
        let db = try Connection(options: options)
        try db.execute("CREATE TABLE foo (x INTEGER)")
        try db.execute("INSERT INTO foo (x) VALUES (?)", 1)
        try db.transaction { db in
            try db.execute("INSERT INTO foo (x) VALUES (?)", 2)
        }
        #expect(try db.queryValue("SELECT COUNT(*) FROM foo") as Int? == 2)

        let path = TempPath()
        let file = try Connection(
            url: URL(fileURLWithPath: path.path), options: ConnectionOptions(fullFsync: false))
        try file.execute("CREATE TABLE foo (x INTEGER)")
    }

    @Test func invalidValues() throws {
        let invalid: [ConnectionOptions] = [
            ConnectionOptions(lockTimeout: .milliseconds(-1)),
            ConnectionOptions(lockTimeout: .seconds(Int64.max)),
            ConnectionOptions(lockTimeout: .seconds(3_000_000)),
            ConnectionOptions(createIndexTimeout: .milliseconds(-1)),
            ConnectionOptions(cacheSize: -1),
            ConnectionOptions(cacheSize: Int.max),
            ConnectionOptions(pageSize: 16),
            ConnectionOptions(pageSize: 65536),
        ]
        for options in invalid {
            #expect(sqlstate { try Connection(options: options) } == "HY024", "\(options)")
        }
    }

    @Test func lockTimeout() throws {
        let path = TempPath()
        let a = try Connection(path: path.path)
        try a.execute("CREATE TABLE foo (x INTEGER)")
        let b = try Connection(
            path: path.path, options: ConnectionOptions(lockTimeout: .milliseconds(100)))

        try a.transaction(isolation: .serializable) { a in
            try a.execute("INSERT INTO foo (x) VALUES (1)")

            // b fails after 100ms, rather than the 5 seconds by default.
            let start = Date()
            #expect(
                sqlstate {
                    try b.transaction(isolation: .serializable) { b in
                        try b.execute("INSERT INTO foo (x) VALUES (2)")
                    }
                } == "40001")
            #expect(Date().timeIntervalSince(start) < 2)
        }
    }

    @Test func readUncommitted() throws {
        // A new file. Statements, and transactions without an isolation level,
        // are READ UNCOMMITTED, so they're read only.
        let path = TempPath()
        let db = try Connection(
            path: path.path, options: ConnectionOptions(isolationLevel: .readUncommitted))
        #expect(sqlstate { try db.execute("CREATE TABLE foo (x INTEGER)") } == "25006")
        try db.transaction(isolation: .readCommitted) { db in
            try db.execute("CREATE TABLE foo (x INTEGER)")
        }
        #expect(sqlstate { try db.execute("INSERT INTO foo (x) VALUES (1)") } == "25006")
        #expect(
            sqlstate {
                try db.transaction { db in try db.execute("INSERT INTO foo (x) VALUES (1)") }
            } == "25006")
        try db.transaction(isolation: .readCommitted) { db in
            try db.execute("INSERT INTO foo (x) VALUES (1)")
        }
        #expect(try db.queryValue("SELECT COUNT(*) FROM foo") as Int? == 1)
    }

    @Test func readUncommittedMemory() throws {
        let db = try Connection(options: ConnectionOptions(isolationLevel: .readUncommitted))
        #expect(try db.queryValue("VALUES 1") as Int? == 1)
        #expect(sqlstate { try db.execute("CREATE TABLE foo (x INTEGER)") } == "25006")
    }
}
