import Foundation
import Testing

@testable import VSQL

/// The message of the SQLError that body throws.
private func message<T>(_ body: () throws -> T) -> String? {
    do {
        _ = try body()
        return nil
    } catch let error as SQLError {
        return error.message
    } catch {
        return "not an SQLError: \(error)"
    }
}

/// A CREATE FUNCTION for a Swift function, with the name and parameters (such
/// as "f(n INTEGER)") and the return type.
private func external(_ function: String, _ returns: String) -> String {
    "CREATE FUNCTION \(function) RETURNS \(returns) LANGUAGE C NO SQL EXTERNAL"
}

struct FunctionTests {
    let db = try! Connection()

    @Test func noPennies() throws {
        // The example in the README.
        try db.createFunction(
            """
            CREATE FUNCTION no_pennies(amount DOUBLE PRECISION)
            RETURNS DOUBLE PRECISION LANGUAGE C NO SQL EXTERNAL
            """
        ) { args in
            guard let amount: Double = try args.get(0) else {
                return nil
            }
            if amount < 0 {
                throw SQLError(sqlstate: "22003", message: "amount is negative")
            }
            return (amount * 20).rounded() / 20
        }
        try db.execute("CREATE TABLE products (product_name VARCHAR(50), price DOUBLE PRECISION)")
        try db.execute("INSERT INTO products (product_name, price) VALUES (?, ?)", "Coffee", 3.42)
        try db.execute("INSERT INTO products (product_name, price) VALUES (?, ?)", "Tea", nil)

        let rows = try db.query(
            "SELECT product_name, no_pennies(price) AS total FROM products ORDER BY product_name")
        #expect(rows.map(\.values) == [["Coffee", 3.4], ["Tea", nil]])
        #expect(rows[0].columnNames == ["PRODUCT_NAME", "TOTAL"])
        #expect("\(try rows[0].get(1) as Double)" == "3.4")

        try db.execute("INSERT INTO products (product_name, price) VALUES (?, ?)", "Refund", -1)
        let sql = "SELECT no_pennies(price) FROM products"
        #expect(sqlstate { try db.query(sql) } == "22003")
        #expect(message { try db.query(sql) } == "amount is negative")
    }

    @Test func argumentTypes() throws {
        var got: [Value] = []
        try db.createFunction(
            """
            CREATE FUNCTION args(a SMALLINT, b INT, c BIGINT, d REAL, e DOUBLE PRECISION, f NUMERIC(10, 2),
                 g DECFLOAT, h VARCHAR(10), i VARBINARY(10), j BOOLEAN, k DATE,
                 l TIME(6) WITH TIME ZONE, m TIMESTAMP(6), "n" CHARACTER(3))
            RETURNS INTEGER LANGUAGE C NO SQL EXTERNAL
            """
        ) { args in
            got = Array(args)
            return args.count
        }

        let r = try row(
            db,
            """
            VALUES args(
                CAST(1 AS SMALLINT), 2, CAST(3 AS BIGINT), CAST(1.5 AS REAL),
                CAST(2.5 AS DOUBLE PRECISION), CAST(12.34 AS NUMERIC(10, 2)),
                CAST(1.5 AS DECFLOAT), CAST('hi' AS VARCHAR(10)),
                CAST(X'0102' AS VARBINARY(10)), TRUE, DATE '2026-11-28',
                CAST(TIME '10:20:30.5+05:30' AS TIME(6) WITH TIME ZONE),
                CAST(TIMESTAMP '2026-11-28 10:20:30' AS TIMESTAMP(6)), 'abc')
            """)
        #expect(r[0] == .integer(14))
        #expect(
            got == [
                .integer(1), .integer(2), .integer(3), .double(1.5), .double(2.5),
                .numeric("12.34"), .decFloat("1.5"), .text("hi"), .binary([1, 2]),
                .boolean(true), .date(SQLDate(year: 2026, month: 11, day: 28)),
                .time(
                    SQLTime(hour: 10, minute: 20, second: 30, microsecond: 500000, offset: 330)),
                .timestamp(
                    SQLTimestamp(
                        date: SQLDate(year: 2026, month: 11, day: 28),
                        time: SQLTime(hour: 10, minute: 20, second: 30))),
                .text("abc"),
            ])

        _ = try db.query(
            """
            VALUES args(
                CAST(NULL AS SMALLINT), CAST(NULL AS INTEGER), CAST(NULL AS BIGINT),
                CAST(NULL AS REAL), CAST(NULL AS DOUBLE PRECISION),
                CAST(NULL AS NUMERIC(10, 2)), CAST(NULL AS DECFLOAT),
                CAST(NULL AS VARCHAR(10)), CAST(NULL AS VARBINARY(10)), CAST(NULL AS BOOLEAN),
                CAST(NULL AS DATE), CAST(NULL AS TIME(6) WITH TIME ZONE),
                CAST(NULL AS TIMESTAMP(6)), CAST(NULL AS CHARACTER(3)))
            """)
        #expect(got == Array(repeating: .null, count: 14))
    }

    @Test func longArguments() throws {
        try db.createFunction(external("echo(s VARCHAR(1000))", "VARCHAR(1000)")) {
            try $0.get(0) as String
        }
        try db.createFunction(external("echob(b VARBINARY(1000))", "VARBINARY(1000)")) {
            try $0.get(0) as [UInt8]
        }

        let s = String(repeating: "é", count: 300)
        #expect(try db.queryValue("VALUES echo(CAST(? AS VARCHAR(1000)))", s) as String? == s)
        let b = [UInt8]((0..<300).map { UInt8($0 % 256) })
        #expect(try db.queryValue("VALUES echob(CAST(? AS VARBINARY(1000)))", b) as [UInt8]? == b)
        #expect(try db.queryValue("VALUES echo(CAST('' AS VARCHAR(1000)))") as String? == "")
        #expect(try db.queryValue("VALUES echob(CAST(X'' AS VARBINARY(1000)))") as [UInt8]? == [])
    }

    @Test func results() throws {
        func check(_ type: String, _ result: (any SQLEncodable)?, _ want: Value) throws {
            // A NUMERIC function without parameters panics (vsql#1938).
            try db.createFunction(external("r_\(type.prefix(4))(INTEGER)", type)) { _ in result }
            #expect(try row(db, "VALUES r_\(type.prefix(4))(0)")[0] == want, "\(type)")
        }

        try check("BIGINT", 12, .integer(12))
        try check("DOUBLE PRECISION", 1.5, .double(1.5))
        try check("NUMERIC(5, 2)", Decimal(string: "1.25"), .numeric("1.25"))
        try check("VARCHAR(10)", "hi", .text("hi"))
        try check("BOOLEAN", true, .boolean(true))
        try check(
            "DATE", SQLDate(year: 2026, month: 11, day: 28),
            .date(SQLDate(year: 2026, month: 11, day: 28)))
        try check("VARBINARY(10)", [UInt8]([1, 2]), .binary([1, 2]))
        try check("INTEGER", nil, .null)
    }

    @Test func intervals() throws {
        // The example in the README.
        try db.createFunction(
            """
            CREATE FUNCTION add_month(i INTERVAL YEAR TO MONTH)
            RETURNS INTERVAL YEAR TO MONTH LANGUAGE C NO SQL EXTERNAL
            """
        ) { args in
            guard var i: SQLInterval = try args.get(0) else {
                return nil
            }
            i.months += 1
            return i
        }
        let i: SQLInterval? = try db.queryValue("VALUES add_month(INTERVAL '1-11' YEAR TO MONTH)")
        #expect(i == SQLInterval(fields: .yearToMonth, months: 24))
        #expect("\(i!)" == "INTERVAL '2-00' YEAR(2) TO MONTH")
        #expect(try row(db, "VALUES add_month(CAST(NULL AS INTERVAL YEAR TO MONTH))")[0] == .null)

        // A qualifier with precisions, and a result that's a value without the
        // literal.
        var got: [Value] = []
        try db.createFunction(
            external("seconds(i INTERVAL DAY(3) TO SECOND(2))", "INTERVAL HOUR(4)")
        ) { args in
            got = Array(args)
            return "-49"
        }
        let r = try row(db, "VALUES seconds(INTERVAL '-100 04:05:06.5' DAY(3) TO SECOND(2))")
        #expect(
            got == [
                .interval(SQLInterval(fields: .dayToSecond, microseconds: -8_654_706_500_000))
            ])
        #expect(r[0] == .interval(SQLInterval(fields: .hour, microseconds: -176_400_000_000)))
    }

    @Test func largeObjects() throws {
        // A CLOB parameter accepts a character string, and a BLOB parameter a
        // binary string.
        try db.createFunction(external("clen(s CLOB)", "INTEGER")) {
            (try $0.get(0) as String).count
        }
        try db.createFunction(external("blen(b BLOB)", "INTEGER")) {
            (try $0.get(0) as [UInt8]).count
        }
        #expect(try db.queryValue("VALUES clen('abc')") as Int? == 3)
        #expect(try db.queryValue("VALUES clen(CAST('héllo' AS VARCHAR(10)))") as Int? == 5)
        #expect(try db.queryValue("VALUES blen(X'0102')") as Int? == 2)
        #expect(try db.queryValue("VALUES blen(CAST(X'01' AS VARBINARY(10)))") as Int? == 1)
    }

    @Test func nonFiniteResults() throws {
        // A result that isn't finite is out of range.
        try db.createFunction(external("inf(n INTEGER)", "DOUBLE PRECISION")) { args in
            try args.get(0) as Int == 0 ? Double.nan : Double.infinity
        }
        #expect(sqlstate { try db.query("VALUES inf(0)") } == "22003")
        #expect(sqlstate { try db.query("VALUES inf(1)") } == "22003")
    }

    @Test func errors() throws {
        try db.createFunction(external("fails(INTEGER)", "INTEGER")) { args in
            switch try args.get(0) as Int {
            case 1: throw CancellationError()
            case 2: return "nope"
            case 3: return Decimal.nan
            case 4: return Value.numeric("abc")
            case 5: throw SQLError(sqlstate: "00000", message: "not an error")
            default: return nil
            }
        }

        #expect(sqlstate { try db.query("VALUES fails(1)") } == "38000")
        #expect(message { try db.query("VALUES fails(1)") } == "CancellationError()")
        #expect(sqlstate { try db.query("VALUES fails(2)") } == "22018")
        #expect(
            message { try db.query("VALUES fails(3)") } == "the result: NaN isn't a finite number")
        #expect(
            message { try db.query("VALUES fails(4)") }
                == "the result: \"abc\" isn't a decimal number")
        #expect(sqlstate { try db.query("VALUES fails(5)") } == "HY024")
        #expect(try row(db, "VALUES fails(6)")[0] == .null)
        #expect(sqlstate { try db.query("VALUES fails(CAST(NULL AS INTEGER))") } == "38000")
        #expect(
            message { try db.query("VALUES fails(CAST(NULL AS INTEGER))") }
                == "argument 0: the value is NULL (read it as an Optional)")
        #expect(
            VSQLError.argumentConversionFailed(index: 0, reason: .unexpectedNull).description
                == "argument 0: the value is NULL (read it as an Optional)")
    }

    @Test func statements() throws {
        let f: (FunctionArguments) throws -> (any SQLEncodable)? = { _ in -1 }
        #expect(sqlstate { try db.createFunction("nope", f) } == "42601")
        #expect(sqlstate { try db.createFunction("nope() INTEGER", f) } == "42601")
        #expect(
            sqlstate {
                try db.createFunction("CREATE FUNCTION nope() RETURNS INTEGER NO SQL EXTERNAL", f)
            } == "42601")
        #expect(
            sqlstate {
                try db.createFunction(
                    "CREATE FUNCTION nope() RETURNS INTEGER LANGUAGE C NO SQL DETERMINISTIC EXTERNAL",
                    f)
            } == "0A000")
        try db.createFunction(external("f()", "INTEGER"), f)
        #expect(sqlstate { try db.createFunction(external("f()", "INTEGER"), f) } == "42723")

        // The Swift function isn't called for a NULL argument.
        try db.createFunction(
            """
            create function "Strict"(n integer) returns integer
            returns null on null input language c no sql external name 'strict'
            """, f)
        #expect(try row(db, "VALUES \"Strict\"(1)")[0] == .integer(-1))
        #expect(try row(db, "VALUES \"Strict\"(CAST(NULL AS INTEGER))")[0] == .null)
    }

    @Test func datetimeResults() throws {
        // 2026-11-28 02:10:30.5 at +05:30 is 2026-11-27 20:40:30.5 in UTC.
        let time = SQLTime(hour: 2, minute: 10, second: 30, microsecond: 500000, offset: 330)
        let timestamp = SQLTimestamp(date: SQLDate(year: 2026, month: 11, day: 28), time: time)
        let date = timestamp.foundationDate
        var n = 0
        func check(_ type: String, _ result: any SQLEncodable, _ want: String) throws {
            n += 1
            let name = "dt_\(n)"
            try db.createFunction(external("\(name)(INTEGER)", type)) { _ in result }
            #expect(try row(db, "VALUES \(name)(0)")[0].description == want, "\(type)")
        }

        try check("DATE", timestamp, "DATE '2026-11-28'")
        try check("DATE", SQLDate(year: 2026, month: 11, day: 28), "DATE '2026-11-28'")
        try check("TIME(6)", timestamp, "TIME '20:40:30.500000'")
        try check("TIME(6)", time, "TIME '20:40:30.500000'")
        try check("TIME(6) WITH TIME ZONE", timestamp, "TIME '02:10:30.500000+05:30'")
        try check("TIMESTAMP(6)", timestamp, "TIMESTAMP '2026-11-27 20:40:30.500000'")
        try check(
            "TIMESTAMP(6) WITH TIME ZONE", date, "TIMESTAMP '2026-11-27 20:40:30.500000+00:00'")
        let midday = SQLTime(hour: 12, minute: 0, second: 0)
        try check("TIME(0)", midday, "TIME '12:00:00.000000'")
    }

    @Test func datetimeColumns() throws {
        let timestamp = SQLTimestamp(
            date: SQLDate(year: 2026, month: 11, day: 28),
            time: SQLTime(hour: 2, minute: 10, second: 30, offset: 330))
        try db.createVirtualTable(
            "CREATE VIRTUAL TABLE \"times\" (d DATE, t TIME(0), tz TIME(0) WITH TIME ZONE, ts TIMESTAMP(0))"
        ) { batch in
            try batch.addRow(timestamp, timestamp, timestamp, timestamp)
            try batch.end()
        }

        let r = try row(db, "SELECT * FROM \"times\"")
        #expect(
            r.map(\.description) == [
                "DATE '2026-11-28'", "TIME '20:40:30.000000'", "TIME '02:10:30.000000+05:30'",
                "TIMESTAMP '2026-11-27 20:40:30.000000'",
            ])
    }

    @Test func undescribedTable() throws {
        // The name of the table isn't found, so the values aren't formatted.
        try db.createVirtualTable("/* fruit */ CREATE VIRTUAL TABLE produce (name VARCHAR(50))") {
            batch in
            try batch.addRow("Apple")
            try batch.end()
        }
        #expect(try db.queryValue("SELECT name FROM produce") as String? == "Apple")
    }

    @Test func closedConnection() throws {
        let other = try Connection()
        try other.createFunction(external("f()", "INTEGER")) { _ in 1 }
        try other.close()
        #expect(
            sqlstate { try other.createFunction(external("g()", "INTEGER")) { _ in 1 } } == "08003")
        #expect(
            sqlstate { try other.createVirtualTable("CREATE VIRTUAL TABLE t (x INTEGER)") { _ in } }
                == "08003")
    }

    @Test func produce() throws {
        // The example in the README.
        try db.createVirtualTable(
            "CREATE VIRTUAL TABLE produce (name VARCHAR(50), price NUMERIC(5, 2), organic BOOLEAN, picked DATE)"
        ) { batch in
            try batch.addRow("Apple", "0.42", true, SQLDate(year: 2026, month: 11, day: 20))
            try batch.addRow("Banana", "0.28", false, SQLDate(year: 2026, month: 11, day: 25))
            try batch.addRow("Avocado", "1.67", true, nil)
            try batch.end()
        }

        var lines: [String] = []
        for row in try db.query(
            "SELECT name, price, picked FROM produce WHERE organic ORDER BY price")
        {
            let picked: SQLDate? = try row.get(2)
            lines.append(
                "\(try row.get(0) as String) \(try row.get(1) as String) \(picked.map(\.description) ?? "NULL")"
            )
        }
        #expect(lines == ["Apple 0.42 2026-11-20", "Avocado 1.67 NULL"])
    }

    @Test func batches() throws {
        var batches: [Int] = []
        let sql = "CREATE VIRTUAL TABLE produce (name VARCHAR(50), price NUMERIC(5, 2))"
        try db.createVirtualTable(sql) { batch in
            batches.append(batch.number)
            if batch.number == 0 {
                try batch.addRow("Apple", "0.42")
                try batch.addRow("Banana")
                return
            }
            try batch.addRow("Avocado", nil)
            try batch.end()
            try batch.addRow(values: ["Cherry", "3.50"])
        }

        let rows = try db.query("SELECT name, price FROM produce")
        #expect(
            rows.map(\.values) == [
                ["Apple", .numeric("0.42")], ["Banana", nil], ["Avocado", nil],
                ["Cherry", .numeric("3.50")],
            ])
        #expect(batches == [0, 1])
        #expect(try db.queryValue("SELECT COUNT(*) FROM produce") as Int? == 4)
        #expect(batches == [0, 1, 0, 1])
        #expect(
            sqlstate {
                try db.createVirtualTable("CREATE VIRTUAL TABLE produce (x INTEGER)") { _ in }
            }
                == "42P07")
        #expect(sqlstate { try db.createVirtualTable("CREATE VIRTUAL TABLE") { _ in } } == "42601")
        #expect(
            sqlstate { try db.createVirtualTable("CREATE TABLE fruit (x INTEGER)") { _ in } }
                == "42601")
        #expect(
            sqlstate {
                try db.createVirtualTable("CREATE VIRTUAL TABLE fruit (x INTEGER NOT NULL)") { _ in
                }
            } == "42601")
    }

    @Test func virtualTableErrors() throws {
        try db.createVirtualTable("CREATE VIRTUAL TABLE bad (n INTEGER)") { batch in
            try batch.end()
            switch batch.number {
            default: try batch.addRow(1, 2)
            }
        }
        try db.createVirtualTable("CREATE VIRTUAL TABLE bad2 (n NUMERIC(5, 2))") { batch in
            try batch.end()
            try batch.addRow(Value.numeric("abc"))
        }
        try db.createVirtualTable("CREATE VIRTUAL TABLE bad3 (n INTEGER)") { _ in
            throw SQLError(sqlstate: "22012", message: "division by zero")
        }

        #expect(sqlstate { try db.query("SELECT * FROM bad") } == "07009")
        #expect(
            message { try db.query("SELECT * FROM bad2") }
                == "column 1: \"abc\" isn't a decimal number")
        #expect(sqlstate { try db.query("SELECT * FROM bad3") } == "22012")
    }
}
