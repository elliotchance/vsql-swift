import CVSQL
import Foundation

extension Connection {
    /// Registers a Swift function as the body of an SQL function of the
    /// connection (until it's closed). It's a `CREATE FUNCTION` statement whose
    /// body is `EXTERNAL`, which must have `LANGUAGE C` and `NO SQL`:
    ///
    /// ```sql
    /// CREATE FUNCTION <name> ( [ [ <parameter name> ] <data type> [ , ... ] ] )
    ///   RETURNS <data type>
    ///   LANGUAGE C NO SQL [ CALLED ON NULL INPUT | RETURNS NULL ON NULL INPUT ]
    ///   EXTERNAL [ NAME <external routine name> ]
    /// ```
    ///
    /// ```swift
    /// try db.createFunction(
    ///     """
    ///     CREATE FUNCTION no_pennies(amount DOUBLE PRECISION)
    ///     RETURNS DOUBLE PRECISION LANGUAGE C NO SQL EXTERNAL
    ///     """
    /// ) { args in
    ///     guard let amount: Double = try args.get(0) else {
    ///         return nil
    ///     }
    ///     if amount < 0 {
    ///         throw SQLError(sqlstate: "22003", message: "amount is negative")
    ///     }
    ///     return (amount * 20).rounded() / 20
    /// }
    ///
    /// let rows = try db.query(
    ///     "SELECT product_name, no_pennies(price) AS total FROM products")
    /// ```
    ///
    /// The function is called each time the SQL function is called (even when
    /// an argument is NULL, unless it's `RETURNS NULL ON NULL INPUT`), on the
    /// same thread, with the arguments as the
    /// types of the parameters (it's only found when the arguments are the
    /// same types as the parameters, but a `CLOB` parameter accepts any
    /// character string and a `BLOB` parameter any binary string). An
    /// `INTERVAL` argument is an ``SQLInterval``. It returns the result (`nil`
    /// is NULL), which is cast to the return type (an `INTERVAL` can be an
    /// ``SQLInterval``, or a string such as `"1-2"`, and a `Double` NaN or
    /// infinity is an error 22003). If it throws an ``SQLError``, the statement
    /// fails with its SQLSTATE and message (which can't be in class 00, 01 or
    /// 02). Any other error fails with SQLSTATE 38000 (external routine
    /// exception).
    ///
    /// The statement that calls the function is still running, so the function
    /// must not use the connection.
    ///
    /// A function with the same name and parameter types as one that already
    /// exists is an error 42723. A statement that isn't valid is an error
    /// 42601 (such as one without `LANGUAGE C` or `NO SQL`), and one that isn't
    /// supported is an error 0A000 (such as `DETERMINISTIC`).
    public func createFunction(
        _ createFunction: String,
        _ body: @escaping (FunctionArguments) throws -> (any SQLEncodable)?
    ) throws {
        let function = CustomFunction(resultType: resultType(createFunction), body: body)
        try VSQL.createFunction(
            handle(), createFunction,
            { call, count, userData in
                let function = Unmanaged<CustomFunction>.fromOpaque(userData!)
                    .takeUnretainedValue()
                return runRoutine(call) { try function.call(call, Int(count)) }
            }, Unmanaged.passUnretained(function).toOpaque())
        keep(function)
    }

    /// Registers a Swift function that provides the rows of a virtual table
    /// (until the connection is closed). It's a `CREATE VIRTUAL TABLE`
    /// statement, which only has the name of the table, and the name and type
    /// of each column.
    ///
    /// ```swift
    /// try db.createVirtualTable(
    ///     "CREATE VIRTUAL TABLE produce (name VARCHAR(50), price NUMERIC(5, 2), organic BOOLEAN, picked DATE)"
    /// ) { batch in
    ///     try batch.addRow("Apple", "0.42", true, SQLDate(year: 2026, month: 11, day: 20))
    ///     try batch.addRow("Banana", "0.28", false, SQLDate(year: 2026, month: 11, day: 25))
    ///     try batch.addRow("Avocado", "1.67", true, nil)  // picked is NULL
    ///     try batch.end()
    /// }
    ///
    /// let rows = try db.query(
    ///     "SELECT name, price, picked FROM produce WHERE organic ORDER BY price")
    /// ```
    ///
    /// Each time the table is read, the function is called (on the same
    /// thread) again and again, with a ``VirtualTableBatch`` that it adds rows
    /// to, until it calls ``VirtualTableBatch/end()``. Each value is cast to
    /// the type of its column. If the function throws, the statement that reads
    /// the table fails, in the same way as ``createFunction(_:_:)``.
    ///
    /// The statement that reads the table is still running, so the function
    /// must not use the connection.
    ///
    /// Anything else (such as a `CREATE TABLE`, or a constraint) is an error
    /// 42601, a table that already exists is an error 42P07, and a table in
    /// `INFORMATION_SCHEMA` is an error 42501.
    public func createVirtualTable(
        _ createTable: String, _ body: @escaping (VirtualTableBatch) throws -> Void
    ) throws {
        let table = VirtualTable(body: body)
        try VSQL.createVirtualTable(
            handle(), createTable,
            { handle, batch, userData in
                let table = Unmanaged<VirtualTable>.fromOpaque(userData!).takeUnretainedValue()
                return runRoutine(handle) {
                    try table.body(
                        VirtualTableBatch(
                            handle: handle, columnTypes: table.columnTypes, number: Int(batch)))
                }
            }, Unmanaged.passUnretained(table).toOpaque())
        keep(table)
        table.columnTypes = columnTypes(createTable)
    }

    /// The types of the columns of a table that was just created, from a query
    /// that's prepared (but not executed), or none if it can't be prepared.
    private func columnTypes(_ createTable: String) -> [SQLType] {
        // A table that can't be described (such as after a comment) has no
        // types, so its values aren't formatted.
        let pattern = #"(?is)^\s*CREATE\s+VIRTUAL\s+TABLE\s+((?:"[^"]*"|[^"(])+)\("#
        let match = (try? Regex(pattern)).flatMap { createTable.firstMatch(of: $0) }
        let statement = match?.output[1].substring.flatMap {
            try? Statement(self, sql: "SELECT * FROM \($0)")
        }
        let n = statement.flatMap { try? numResultCols($0.stmt) } ?? 0
        return (0..<n).compactMap { i in
            statement.flatMap { try? describeCol($0.stmt, i + 1) }.map {
                SQLType(code: $0.dataType)
            }
        }
    }

    /// The return type of a `CREATE FUNCTION`, or nil if it isn't found (so
    /// the result isn't formatted).
    private func resultType(_ createFunction: String) -> SQLType? {
        // The type is between RETURNS and the first characteristic.
        let pattern =
            #"(?is)\)\s*RETURNS\s+(.+?)\s+(?:LANGUAGE|NO|CALLED|RETURNS|NOT|DETERMINISTIC|PARAMETER|EXTERNAL|SPECIFIC|CONTAINS|READS|MODIFIES)\b"#
        let match = (try? Regex(pattern)).flatMap { createFunction.firstMatch(of: $0) }
        return match?.output[1].substring.flatMap { typeNamed(String($0)) }
    }
}

/// The arguments of a call of a custom function (see
/// ``Connection/createFunction(_:_:)``). It's a collection of their values,
/// which can also be read as a Swift type with ``get(_:as:)``.
public struct FunctionArguments: RandomAccessCollection, Hashable, Sendable {
    /// The values of the arguments.
    public let values: [Value]

    public var startIndex: Int { values.startIndex }
    public var endIndex: Int { values.endIndex }

    /// The value of an argument (starting at 0).
    public subscript(index: Int) -> Value {
        values[index]
    }

    /// The value of an argument (starting at 0) as `T` (see ``SQLDecodable``).
    /// A NULL can only be an `Optional`.
    public func get<T: SQLDecodable>(_ index: Int, as type: T.Type = T.self) throws -> T {
        do {
            return try T(sqlValue: values[index])
        } catch let error as ConversionError {
            throw VSQLError.argumentConversionFailed(index: index, reason: error)
        }
    }
}

/// A call of the function of a virtual table, which adds rows to the table
/// (see ``Connection/createVirtualTable(_:_:)``). It can only be used until the
/// function returns.
public struct VirtualTableBatch {
    let handle: VSQLHTABLE

    /// The type of each column, so that a datetime can be formatted for it.
    let columnTypes: [SQLType]

    /// The number of the call, from 0 each time the table is read, so the rows
    /// can be added in batches.
    public let number: Int

    /// Adds a row, with a value for each column (in order). A column without a
    /// value is NULL.
    public func addRow(_ values: (any SQLEncodable)?...) throws {
        try addRow(values: values)
    }

    /// Adds a row, with a value for each column (in order). A column without a
    /// value is NULL.
    public func addRow(values: [(any SQLEncodable)?]) throws {
        for (i, value) in values.enumerated() {
            let type = i < columnTypes.count ? columnTypes[i] : nil
            try setColumn(handle, i + 1, routineValue(value, type, "column \(i + 1)"))
        }
        try VSQL.addRow(handle)
    }

    /// Ends the read of the table, so the function isn't called again until
    /// the table is read again. Rows can still be added by this call.
    public func end() throws {
        try endTable(handle)
    }
}

/// A Swift function that's registered as an SQL function.
final class CustomFunction {
    /// The return type.
    let resultType: SQLType?
    let body: (FunctionArguments) throws -> (any SQLEncodable)?

    init(
        resultType: SQLType?, body: @escaping (FunctionArguments) throws -> (any SQLEncodable)?
    ) {
        self.resultType = resultType
        self.body = body
    }

    /// Calls the function with the arguments of the call (each as the type of
    /// its parameter), and sets its result.
    func call(_ call: VSQLHFUNC, _ count: Int) throws {
        var values: [Value] = []
        for i in 0..<count {
            let n = i + 1
            let d = try describeArgument(call, n)
            let type = SQLType(code: d.dataType)
            let value: Value?
            switch Value.Kind(type) {
            case .integer: value = try getArgumentInt64(call, n).map(Value.integer)
            case .double: value = try getArgumentDouble(call, n).map(Value.double)
            case .real: value = try getArgumentFloat(call, n).map { .double(Double($0)) }
            case .binary: value = try getArgumentBinary(call, n).map(Value.binary)
            case .text:
                let column = Column(
                    name: "", type: type, isNullable: true, size: Int(d.columnSize),
                    digits: Int(d.decimalDigits))
                value = try getArgumentString(call, n).map {
                    try Value.parse($0, column: column, index: i)
                }
            }
            values.append(value ?? .null)
        }

        let result = try body(FunctionArguments(values: values))
        try setResult(call, routineValue(result, resultType, "the result"))
    }
}

/// A Swift function that provides the rows of a virtual table.
final class VirtualTable {
    let body: (VirtualTableBatch) throws -> Void
    /// The type of each column (which are only known after it's registered).
    var columnTypes: [SQLType] = []

    init(body: @escaping (VirtualTableBatch) throws -> Void) {
        self.body = body
    }
}

/// Runs the body of a custom function or virtual table, and returns
/// SQL_SUCCESS, or SQL_ERROR with the exception condition of the error that it
/// threw.
private func runRoutine(_ handle: SQLINTEGER, _ body: () throws -> Void) -> SQLRETURN {
    do {
        try body()
        return CLI.success
    } catch is RoutineFailed {
        // The exception condition is already set.
    } catch let error as SQLError {
        setError(handle, error.sqlstate, error.message)
    } catch {
        setError(handle, "38000", "\(error)")
    }
    return SQLRETURN(SQL_ERROR)
}

/// The value that a custom function or virtual table returns, as a parameter
/// that's formatted for the type it's cast to. `what` is what the value is for
/// an error.
private func routineValue(
    _ value: (any SQLEncodable)?, _ type: SQLType?, _ what: String
) throws -> Parameter {
    do {
        return try (value?.sqlValue() ?? .null).formatted(for: type).parameter(0)
    } catch let error as ConversionError {
        throw SQLError(sqlstate: "38000", message: "\(what): \(error)")
    } catch VSQLError.invalidParameter(_, let reason) {
        throw SQLError(sqlstate: "38000", message: "\(what): \(reason)")
    }
}

// MARK: - Types

/// The type with a name, such as "NUMERIC(5,2)" or "TIME(6) WITH TIME ZONE",
/// or nil if it isn't a type.
private func typeNamed(_ name: String) -> SQLType? {
    var name = name.uppercased()
    if let open = name.firstIndex(of: "("), let close = name.firstIndex(of: ")") {
        name = String(name[..<open] + name[name.index(after: close)...])
    }

    switch name {
    case "SMALLINT": return .smallInt
    case "INT", "INTEGER": return .integer
    case "BIGINT": return .bigInt
    case "REAL": return .real
    case "DOUBLE PRECISION", "FLOAT": return .doublePrecision
    case "DECIMAL": return .decimal
    case "NUMERIC": return .numeric
    case "DECFLOAT": return .decFloat
    case "CHARACTER", "CHAR": return .character
    case "CHARACTER VARYING", "CHAR VARYING", "VARCHAR": return .characterVarying
    case "CHARACTER LARGE OBJECT", "CHAR LARGE OBJECT", "CLOB": return .characterLargeObject
    case "BINARY": return .binary
    case "BINARY VARYING", "VARBINARY": return .binaryVarying
    case "BINARY LARGE OBJECT", "BLOB": return .binaryLargeObject
    case "BOOLEAN": return .boolean
    case "DATE": return .date
    case "TIME", "TIME WITHOUT TIME ZONE": return .time
    case "TIME WITH TIME ZONE": return .timeWithTimeZone
    case "TIMESTAMP", "TIMESTAMP WITHOUT TIME ZONE": return .timestamp
    case "TIMESTAMP WITH TIME ZONE": return .timestampWithTimeZone
    default: return nil
    }
}

// MARK: - Datetimes

extension Value {
    /// The value formatted for the type that it's cast to. A string is cast to
    /// a datetime type directly, so it has to be in the type's own format: a
    /// DATE, TIME or TIME WITH TIME ZONE can't be cast from a TIMESTAMP, and a
    /// TIME or TIMESTAMP can't have an offset (so it's converted to UTC).
    func formatted(for type: SQLType?) -> Value {
        switch (self, type) {
        case (.timestamp(let t), .date):
            return .date(t.date)
        case (.timestamp(let t), .time):
            return .time(SQLTimestamp(t.foundationDate, offset: nil).time)
        case (.timestamp(let t), .timeWithTimeZone):
            return .time(t.time)
        case (.timestamp(let t), .timestamp) where t.time.offset != nil:
            return .timestamp(SQLTimestamp(t.foundationDate, offset: nil))
        case (.time(var t), .time) where t.offset != nil:
            let minutes = ((t.hour * 60 + t.minute - t.offset!) % 1440 + 1440) % 1440
            (t.hour, t.minute, t.offset) = (minutes / 60, minutes % 60, nil)
            return .time(t)
        default:
            return self
        }
    }
}
