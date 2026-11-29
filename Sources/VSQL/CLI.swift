// CLI.swift is the only code that calls libvsql (the SQL/CLI routines in
// Sources/CVSQL/include/libvsql.h). Each function is a thin wrapper around a
// libvsql routine, with an error from the first diagnostic record of the
// handle.

import CVSQL

// The constants of libvsql.h, with the types that the routines take (Swift
// imports a macro as the type of its literal).
enum CLI {
    static let success = SQLRETURN(SQL_SUCCESS)
    static let successWithInfo = SQLRETURN(SQL_SUCCESS_WITH_INFO)
    static let noData = SQLRETURN(SQL_NO_DATA)
    static let invalidHandle = SQLRETURN(SQL_INVALID_HANDLE)

    static let handleEnv = SQLSMALLINT(SQL_HANDLE_ENV)
    static let handleDbc = SQLSMALLINT(SQL_HANDLE_DBC)
    static let handleStmt = SQLSMALLINT(SQL_HANDLE_STMT)
    static let handleDesc = SQLSMALLINT(SQL_HANDLE_DESC)
    static let nullHandle = SQLINTEGER(SQL_NULL_HANDLE)

    static let nullData = SQLINTEGER(SQL_NULL_DATA)
    static let nts = SQLINTEGER(SQL_NTS)
}

/// The error for a return code (SQL_NO_DATA isn't one), from the diagnostics
/// of the handle.
private func check(_ rc: SQLRETURN, _ handleType: SQLSMALLINT, _ handle: SQLINTEGER) throws {
    switch rc {
    case CLI.success, CLI.successWithInfo, CLI.noData:
        return
    case CLI.invalidHandle:
        throw SQLError(sqlstate: "HY000", message: "invalid handle")
    default:
        throw diagnostics(handleType, handle)
    }
}

/// Reads a string that's truncated if it doesn't fit in the buffer: `read` is
/// given the buffer and its size, and returns the length of the whole string
/// (which is read again with a bigger buffer if it didn't fit), or nil.
private func readString(
    capacity: Int, _ read: (UnsafeMutablePointer<SQLCHAR>, SQLSMALLINT) -> Int?
) -> String? {
    var buffer: [SQLCHAR] = []
    var length = capacity - 1
    // The string was truncated (or hasn't been read yet).
    while length >= buffer.count {
        buffer = [SQLCHAR](repeating: 0, count: length + 1)
        guard
            let n = buffer.withUnsafeMutableBufferPointer({
                read($0.baseAddress!, SQLSMALLINT(clamping: $0.count))
            })
        else {
            return nil
        }
        length = max(n, 0)
    }

    return String(decoding: buffer[..<length], as: UTF8.self)
}

/// A string field of the first diagnostic record, which is nil if it's empty
/// (or can't be read).
func diagnosticField(
    _ handleType: SQLSMALLINT, _ handle: SQLINTEGER, _ field: Int32
) -> String? {
    let value = readString(capacity: 129) { buffer, size in
        var length: SQLSMALLINT = 0
        let rc = SQLGetDiagField(
            handleType, handle, 1, SQLSMALLINT(field), buffer, size, &length)
        guard rc == CLI.success || rc == CLI.successWithInfo else {
            return nil
        }
        return Int(length)
    }

    return value?.isEmpty == false ? value : nil
}

/// The first diagnostic record of the last routine called with a handle.
func diagnostics(_ handleType: SQLSMALLINT, _ handle: SQLINTEGER) -> SQLError {
    vsql_swift_prepare_thread()
    var sqlstate = [SQLCHAR](repeating: 0, count: 6)
    let message = readString(capacity: 512) { buffer, size in
        var length: SQLSMALLINT = 0
        let rc = SQLGetDiagRec(
            handleType, handle, 1, &sqlstate, nil, buffer, size, &length)
        guard rc == CLI.success || rc == CLI.successWithInfo else {
            return nil
        }
        return Int(length)
    }
    guard let message else {
        return SQLError(sqlstate: "HY000", message: "unknown error")
    }

    let field = { diagnosticField(handleType, handle, $0) }
    return SQLError(
        sqlstate: String(decoding: sqlstate[..<5], as: UTF8.self),
        message: message,
        diagnostics: Diagnostics(
            constraintCatalog: field(SQL_DIAG_CONSTRAINT_CATALOG),
            constraintSchema: field(SQL_DIAG_CONSTRAINT_SCHEMA),
            constraintName: field(SQL_DIAG_CONSTRAINT_NAME),
            catalogName: field(SQL_DIAG_CATALOG_NAME),
            schemaName: field(SQL_DIAG_SCHEMA_NAME),
            tableName: field(SQL_DIAG_TABLE_NAME),
            columnName: field(SQL_DIAG_COLUMN_NAME),
            cursorName: field(SQL_DIAG_CURSOR_NAME)))
}

/// A length for libvsql, which is an error if it's too long.
private func length<T: FixedWidthInteger>(_ n: Int, _ what: String) throws -> T {
    guard let length = T(exactly: n) else {
        throw SQLError(sqlstate: "HY090", message: "the \(what) is too long")
    }
    return length
}

/// libvsql initializes itself (and its garbage collector) in the first routine
/// that's called, which isn't thread safe: another thread that calls a routine
/// at the same time can use it before it's initialized (and abort). So the
/// first routine is called once, before any other (a global is initialized
/// once, the first time it's used, even from many threads). Every connection
/// starts with allocEnv, so it's used there.
private let initialized: Bool = {
    vsql_swift_prepare_thread()
    var env: SQLHENV = 0
    if SQLAllocHandle(CLI.handleEnv, CLI.nullHandle, &env) == CLI.success {
        SQLFreeHandle(CLI.handleEnv, env)
    }
    return true
}()

func allocEnv() throws -> SQLHENV {
    vsql_swift_prepare_thread()
    _ = initialized
    var env: SQLHENV = 0
    try check(SQLAllocHandle(CLI.handleEnv, CLI.nullHandle, &env), CLI.handleEnv, env)
    return env
}

func allocDbc(_ env: SQLHENV) throws -> SQLHDBC {
    vsql_swift_prepare_thread()
    var dbc: SQLHDBC = 0
    try check(SQLAllocHandle(CLI.handleDbc, env, &dbc), CLI.handleEnv, env)
    return dbc
}

func allocStmt(_ dbc: SQLHDBC) throws -> SQLHSTMT {
    vsql_swift_prepare_thread()
    var stmt: SQLHSTMT = 0
    try check(SQLAllocHandle(CLI.handleStmt, dbc, &stmt), CLI.handleDbc, dbc)
    return stmt
}

func freeHandle(_ handleType: SQLSMALLINT, _ handle: SQLINTEGER) throws {
    vsql_swift_prepare_thread()
    try check(SQLFreeHandle(handleType, handle), handleType, handle)
}

/// Calls a routine with a string as SQLCHAR* and its length in octets.
private func withSQLString<T, Length: FixedWidthInteger>(
    _ s: String, _ what: String,
    _ body: (UnsafeMutablePointer<SQLCHAR>, Length) throws -> T
) throws -> T {
    var utf8 = Array(s.utf8)
    let n: Length = try length(utf8.count, what)
    if utf8.isEmpty {
        // A pointer to something, since libvsql needs one.
        utf8.append(0)
    }
    return try utf8.withUnsafeMutableBufferPointer { try body($0.baseAddress!, n) }
}

func connect(_ dbc: SQLHDBC, _ name: String) throws {
    vsql_swift_prepare_thread()
    try withSQLString(name, "database name") { (s, n: SQLSMALLINT) in
        try check(SQLConnect(dbc, s, n, nil, 0, nil, 0), CLI.handleDbc, dbc)
    }
}

func disconnect(_ dbc: SQLHDBC) throws {
    vsql_swift_prepare_thread()
    try check(SQLDisconnect(dbc), CLI.handleDbc, dbc)
}

// libvsql reads the value of SQL_ATTR_AUTOCOMMIT after SQLSetConnectAttr
// returns, so it can't be on the stack.
nonisolated(unsafe) private let autocommitOn: UnsafeMutablePointer<SQLINTEGER> = {
    let p = UnsafeMutablePointer<SQLINTEGER>.allocate(capacity: 1)
    p.initialize(to: SQLINTEGER(SQL_AUTOCOMMIT_ON))
    return p
}()

func setAutocommitOn(_ dbc: SQLHDBC) throws {
    vsql_swift_prepare_thread()
    try check(
        SQLSetConnectAttr(dbc, SQLINTEGER(SQL_ATTR_AUTOCOMMIT), autocommitOn, 0),
        CLI.handleDbc, dbc)
}

/// Sets one of the SQL_ATTR_VSQL_* connection options, which is an SQLINTEGER
/// (that libvsql copies), before the connection is established.
func setConnectOption(_ dbc: SQLHDBC, _ attribute: Int32, _ value: Int) throws {
    vsql_swift_prepare_thread()
    guard var v = SQLINTEGER(exactly: value) else {
        throw SQLError(sqlstate: "HY024", message: "invalid attribute value")
    }
    try check(SQLSetConnectAttr(dbc, SQLINTEGER(attribute), &v, 0), CLI.handleDbc, dbc)
}

/// Reads a string from SQLGetInfo.
func getInfo(_ dbc: SQLHDBC, _ infoType: Int32) throws -> String {
    vsql_swift_prepare_thread()
    var error: Error?
    let value = readString(capacity: 64) { buffer, size in
        var length: SQLSMALLINT = 0
        do {
            try check(
                SQLGetInfo(dbc, SQLSMALLINT(infoType), buffer, size, &length),
                CLI.handleDbc, dbc)
        } catch let e {
            error = e
        }
        return Int(length)
    }
    if let error {
        throw error
    }
    return value!
}

func startTran(_ dbc: SQLHDBC, accessMode: Int, isolationLevel: Int) throws {
    vsql_swift_prepare_thread()
    try check(
        SQLStartTran(
            CLI.handleDbc, dbc, SQLINTEGER(accessMode), SQLINTEGER(isolationLevel)),
        CLI.handleDbc, dbc)
}

func endTran(_ dbc: SQLHDBC, commit: Bool) throws {
    vsql_swift_prepare_thread()
    let completion = SQLSMALLINT(commit ? SQL_COMMIT : SQL_ROLLBACK)
    try check(SQLEndTran(CLI.handleDbc, dbc, completion), CLI.handleDbc, dbc)
}

/// Rolls back to (or releases) a savepoint, which is named as it is in SQL (an
/// identifier that isn't quoted is upper case).
func endSavepoint(_ dbc: SQLHDBC, _ name: String, release: Bool) throws {
    vsql_swift_prepare_thread()
    // libvsql copies the name.
    try withSQLString(name, "savepoint name") { (s, n: SQLINTEGER) in
        try check(
            SQLSetConnectAttr(dbc, SQLINTEGER(SQL_ATTR_SAVEPOINT_NAME), s, n),
            CLI.handleDbc, dbc)
    }
    let completion = SQLSMALLINT(
        release ? SQL_SAVEPOINT_NAME_RELEASE : SQL_SAVEPOINT_NAME_ROLLBACK)
    try check(SQLEndTran(CLI.handleDbc, dbc, completion), CLI.handleDbc, dbc)
}

func execDirect(_ stmt: SQLHSTMT, _ sql: String) throws {
    vsql_swift_prepare_thread()
    try withSQLString(sql, "statement") { (s, n: SQLINTEGER) in
        try check(SQLExecDirect(stmt, s, n), CLI.handleStmt, stmt)
    }
}

func prepare(_ stmt: SQLHSTMT, _ sql: String) throws {
    vsql_swift_prepare_thread()
    try withSQLString(sql, "statement") { (s, n: SQLINTEGER) in
        try check(SQLPrepare(stmt, s, n), CLI.handleStmt, stmt)
    }
}

/// A parameter for `execute`.
struct Parameter {
    enum Data {
        case null
        case bigInt(Int64)
        case double(Double)
        case text(String)
        case binary([UInt8])
    }

    var valueType: Int32
    var parameterType: Int32
    var columnSize: Int = 0
    var decimalDigits: Int = 0
    var data: Data
}

/// Executes the prepared statement with the parameters, which are bound for
/// this execution only: they're copied to memory that lives until SQLExecute
/// returns, and then unbound so that libvsql never reads them again.
func execute(_ stmt: SQLHSTMT, _ parameters: [Parameter]) throws {
    vsql_swift_prepare_thread()
    let indicators = UnsafeMutablePointer<SQLINTEGER>.allocate(
        capacity: max(parameters.count, 1))
    var buffers: [UnsafeMutableRawPointer] = []
    defer {
        if !parameters.isEmpty {
            SQLFreeStmt(stmt, SQLSMALLINT(SQL_RESET_PARAMS))
        }
        for buffer in buffers {
            buffer.deallocate()
        }
        indicators.deallocate()
    }

    /// A copy of the bytes, with a null terminator (so that it's never empty).
    func copy(_ bytes: [UInt8]) -> UnsafeMutableRawPointer {
        let p = UnsafeMutableRawPointer.allocate(byteCount: bytes.count + 1, alignment: 8)
        p.copyMemory(from: bytes + [0], byteCount: bytes.count + 1)
        buffers.append(p)
        return p
    }
    func copy<T>(_ value: T) -> UnsafeMutableRawPointer {
        let p = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        p.storeBytes(of: value, as: T.self)
        buffers.append(p)
        return p
    }

    for (i, parameter) in parameters.enumerated() {
        let number: SQLSMALLINT = try length(i + 1, "parameter list")
        let indicator = indicators + i
        indicator.pointee = 0
        var pointer: UnsafeMutableRawPointer? = nil
        var bufferLength: SQLINTEGER = 0
        switch parameter.data {
        case .null:
            indicator.pointee = CLI.nullData
        case .bigInt(let v):
            (pointer, bufferLength) = (copy(v), 8)
        case .double(let v):
            (pointer, bufferLength) = (copy(v), 8)
        case .text(let s):
            // libvsql needs the length of a string to be greater than zero, so
            // an empty string is a null terminated one instead.
            let utf8 = Array(s.utf8)
            pointer = copy(utf8)
            indicator.pointee = utf8.isEmpty ? CLI.nts : try length(utf8.count, "parameter")
            bufferLength = max(indicator.pointee, 0)
        case .binary(let b):
            // libvsql rejects a binary string with a length of 0, so an empty
            // one is null terminated (one NUL byte), like an empty string.
            pointer = copy(b)
            indicator.pointee = b.isEmpty ? CLI.nts : try length(b.count, "parameter")
            bufferLength = max(indicator.pointee, 0)
        }
        try check(
            SQLBindParameter(
                stmt, number, SQLSMALLINT(SQL_PARAM_MODE_IN),
                SQLSMALLINT(parameter.valueType), SQLSMALLINT(parameter.parameterType),
                try length(parameter.columnSize, "parameter"),
                try length(parameter.decimalDigits, "parameter"),
                pointer, bufferLength, indicator),
            CLI.handleStmt, stmt)
    }

    try check(SQLExecute(stmt), CLI.handleStmt, stmt)
}

func rowCount(_ stmt: SQLHSTMT) throws -> Int {
    vsql_swift_prepare_thread()
    var n: SQLINTEGER = 0
    try check(SQLRowCount(stmt, &n), CLI.handleStmt, stmt)
    return max(Int(n), 0)
}

/// The number of dynamic parameters of a prepared statement, which is the
/// number of records of its IPD.
func numParams(_ stmt: SQLHSTMT) throws -> Int {
    vsql_swift_prepare_thread()
    var ipd: SQLHDESC = 0
    try check(
        SQLGetStmtAttr(stmt, SQLINTEGER(SQL_ATTR_IMP_PARAM_DESC), &ipd, 0, nil),
        CLI.handleStmt, stmt)
    var n: SQLSMALLINT = 0
    try check(
        SQLGetDescField(ipd, 0, SQLSMALLINT(SQL_DESC_COUNT), &n, 0, nil),
        CLI.handleDesc, ipd)
    return max(Int(n), 0)
}

func numResultCols(_ stmt: SQLHSTMT) throws -> Int {
    vsql_swift_prepare_thread()
    var n: SQLSMALLINT = 0
    try check(SQLNumResultCols(stmt, &n), CLI.handleStmt, stmt)
    return max(Int(n), 0)
}

/// A column of a cursor, from SQLDescribeCol.
struct ColumnDescription {
    var name = ""
    var dataType: SQLSMALLINT = 0
    var columnSize: SQLINTEGER = 0
    var decimalDigits: SQLSMALLINT = 0
    var nullable: SQLSMALLINT = 0
}

/// Describes a column (starting at 1).
func describeCol(_ stmt: SQLHSTMT, _ n: Int) throws -> ColumnDescription {
    vsql_swift_prepare_thread()
    let number: SQLSMALLINT = try length(n, "column list")
    var d = ColumnDescription()
    var error: Error?
    let name = readString(capacity: 129) { buffer, size in
        var length: SQLSMALLINT = 0
        do {
            try check(
                SQLDescribeCol(
                    stmt, number, buffer, size, &length, &d.dataType, &d.columnSize,
                    &d.decimalDigits, &d.nullable),
                CLI.handleStmt, stmt)
        } catch let e {
            error = e
        }
        return Int(length)
    }
    if let error {
        throw error
    }
    d.name = name!
    return d
}

/// Moves to the next row, it's false after the last row.
func fetch(_ stmt: SQLHSTMT) throws -> Bool {
    vsql_swift_prepare_thread()
    let rc = SQLFetch(stmt)
    if rc == CLI.noData {
        return false
    }
    try check(rc, CLI.handleStmt, stmt)
    return true
}

func closeCursor(_ stmt: SQLHSTMT) throws {
    vsql_swift_prepare_thread()
    try check(SQLCloseCursor(stmt), CLI.handleStmt, stmt)
}

/// Reads a number column (starting at 1) of the fetched row as `T` (which is
/// targetType), it's nil for a NULL.
private func getNumber<T: Numeric>(
    _ stmt: SQLHSTMT, _ n: Int, _ targetType: Int32, _: T.Type
) throws -> T? {
    vsql_swift_prepare_thread()
    var value: T = 0
    var indicator: SQLINTEGER = 0
    let number: SQLSMALLINT = try length(n, "column list")
    let rc = withUnsafeMutableBytes(of: &value) {
        SQLGetData(
            stmt, number, SQLSMALLINT(targetType), $0.baseAddress,
            SQLINTEGER(MemoryLayout<T>.size), &indicator)
    }
    try check(rc, CLI.handleStmt, stmt)
    return indicator == CLI.nullData ? nil : value
}

func getInt64(_ stmt: SQLHSTMT, _ n: Int) throws -> Int64? {
    try getNumber(stmt, n, SQL_BIGINT, SQLBIGINT.self)
}

func getDouble(_ stmt: SQLHSTMT, _ n: Int) throws -> Double? {
    try getNumber(stmt, n, SQL_DOUBLE, SQLDOUBLE.self)
}

func getFloat(_ stmt: SQLHSTMT, _ n: Int) throws -> Float? {
    try getNumber(stmt, n, SQL_REAL, SQLREAL.self)
}

/// Reads a column (starting at 1) of the fetched row as SQL_CHAR, it's nil for
/// a NULL. A string that doesn't fit in the buffer is read in pieces.
func getString(_ stmt: SQLHSTMT, _ n: Int, _ buffer: inout [UInt8]) throws -> String? {
    vsql_swift_prepare_thread()
    let number: SQLSMALLINT = try length(n, "column list")
    if buffer.count < 256 {
        buffer = [UInt8](repeating: 0, count: 256)
    }
    var s: [UInt8] = []
    var rest = 0
    var rc = CLI.successWithInfo
    var size = 0
    // The rest of the string didn't fit (or hasn't been read yet), so the
    // buffer has a null terminated piece of it, and it grows to the size of
    // the rest.
    while rc == CLI.successWithInfo && rest >= size {
        if size > 0 {
            let piece = buffer[..<size].firstIndex(of: 0)!
            s.append(contentsOf: buffer[..<piece])
            buffer = [UInt8](repeating: 0, count: rest - piece + 1)
        }
        var indicator: SQLINTEGER = 0
        size = min(buffer.count, Int(SQLINTEGER.max))
        rc = buffer.withUnsafeMutableBytes {
            SQLGetData(
                stmt, number, SQLSMALLINT(SQL_CHAR), $0.baseAddress, SQLINTEGER(size),
                &indicator)
        }
        try check(rc, CLI.handleStmt, stmt)
        if indicator == CLI.nullData {
            return nil
        }
        rest = Int(indicator)
    }

    // vsql's strings are UTF-8.
    s.append(contentsOf: buffer[..<rest])
    return String(decoding: s, as: UTF8.self)
}

/// Reads a binary string column (starting at 1) of the fetched row, it's nil
/// for a NULL. A value that doesn't fit in the buffer is read in pieces.
func getBinary(_ stmt: SQLHSTMT, _ n: Int) throws -> [UInt8]? {
    vsql_swift_prepare_thread()
    let number: SQLSMALLINT = try length(n, "column list")
    var value: [UInt8] = []
    var size = 256
    var start = 0
    var rest = size + 1
    var rc = CLI.successWithInfo
    // The rest of the value didn't fit (or hasn't been read yet), so the
    // buffer is full (there isn't a null terminator), and the next piece is
    // the rest of it.
    while rc == CLI.successWithInfo && rest > size {
        if !value.isEmpty {
            size = rest - size
        }
        start = value.count
        value.append(contentsOf: repeatElement(0, count: size))
        var indicator: SQLINTEGER = 0
        rc = value.withUnsafeMutableBytes {
            SQLGetData(
                stmt, number, SQLSMALLINT(SQL_VARBINARY), $0.baseAddress! + start,
                SQLINTEGER(size), &indicator)
        }
        try check(rc, CLI.handleStmt, stmt)
        if indicator == CLI.nullData {
            return nil
        }
        rest = Int(indicator)
    }

    value.removeLast(value.count - (start + rest))
    return value
}

// MARK: - Custom functions and virtual tables

/// A VSQL routine that was called from a custom function or virtual table
/// failed. It has already set the exception condition of the call, so the C
/// function only has to return SQL_ERROR.
struct RoutineFailed: Error {}

private func checkRoutine(_ rc: SQLRETURN) throws {
    guard rc == CLI.success || rc == CLI.successWithInfo else {
        throw RoutineFailed()
    }
}

func createFunction(
    _ dbc: SQLHDBC, _ createFunction: String, _ function: VSQLFUNCTION,
    _ userData: UnsafeMutableRawPointer
) throws {
    vsql_swift_prepare_thread()
    try withSQLString(createFunction, "CREATE FUNCTION") { (s, n: SQLSMALLINT) in
        try check(VSQLCreateFunction(dbc, s, n, function, userData), CLI.handleDbc, dbc)
    }
}

func createVirtualTable(
    _ dbc: SQLHDBC, _ createTable: String, _ function: VSQLTABLEFUNCTION,
    _ userData: UnsafeMutableRawPointer
) throws {
    vsql_swift_prepare_thread()
    try withSQLString(createTable, "CREATE VIRTUAL TABLE") { (s, n: SQLSMALLINT) in
        try check(VSQLCreateVirtualTable(dbc, s, n, function, userData), CLI.handleDbc, dbc)
    }
}

/// Gets a number argument (starting at 1) of a call as `T` (which is
/// targetType), it's nil for a NULL.
/// Describes the type of a parameter (starting at 1) of a call, in the same
/// way as a column.
func describeArgument(_ call: VSQLHFUNC, _ n: Int) throws -> ColumnDescription {
    var d = ColumnDescription()
    try checkRoutine(
        VSQLDescribeArgument(call, SQLSMALLINT(n), &d.dataType, &d.columnSize, &d.decimalDigits))
    return d
}

private func getArgumentNumber<T: Numeric>(
    _ call: VSQLHFUNC, _ n: Int, _ targetType: Int32, _: T.Type
) throws -> T? {
    var value: T = 0
    var indicator: SQLINTEGER = 0
    let rc = withUnsafeMutableBytes(of: &value) {
        VSQLGetArgument(
            call, SQLSMALLINT(n), SQLSMALLINT(targetType), $0.baseAddress,
            SQLINTEGER(MemoryLayout<T>.size), &indicator)
    }
    try checkRoutine(rc)
    return indicator == CLI.nullData ? nil : value
}

func getArgumentInt64(_ call: VSQLHFUNC, _ n: Int) throws -> Int64? {
    try getArgumentNumber(call, n, SQL_BIGINT, SQLBIGINT.self)
}

func getArgumentDouble(_ call: VSQLHFUNC, _ n: Int) throws -> Double? {
    try getArgumentNumber(call, n, SQL_DOUBLE, SQLDOUBLE.self)
}

func getArgumentFloat(_ call: VSQLHFUNC, _ n: Int) throws -> Float? {
    try getArgumentNumber(call, n, SQL_REAL, SQLREAL.self)
}

/// Gets an argument (starting at 1) of a call as a null terminated SQL_CHAR or
/// an SQL_VARBINARY, it's nil for a NULL. A value that doesn't fit is got
/// again with a buffer that's big enough, since its whole length is set.
private func getArgumentBytes(_ call: VSQLHFUNC, _ n: Int, binary: Bool) throws -> [UInt8]? {
    let terminator = binary ? 0 : 1
    var buffer: [UInt8] = []
    var length = 256 - terminator
    // The value didn't fit in the buffer (or hasn't been got yet).
    while length + terminator > buffer.count {
        buffer = [UInt8](repeating: 0, count: length + terminator)
        var indicator: SQLINTEGER = 0
        let rc = buffer.withUnsafeMutableBytes {
            VSQLGetArgument(
                call, SQLSMALLINT(n), SQLSMALLINT(binary ? SQL_VARBINARY : SQL_CHAR),
                $0.baseAddress, SQLINTEGER($0.count), &indicator)
        }
        try checkRoutine(rc)
        if indicator == CLI.nullData {
            return nil
        }
        length = Int(indicator)
    }

    return Array(buffer[..<length])
}

func getArgumentString(_ call: VSQLHFUNC, _ n: Int) throws -> String? {
    try getArgumentBytes(call, n, binary: false).map { String(decoding: $0, as: UTF8.self) }
}

func getArgumentBinary(_ call: VSQLHFUNC, _ n: Int) throws -> [UInt8]? {
    try getArgumentBytes(call, n, binary: true)
}

/// Calls a routine with the ValueType, Value and StrLen_or_Ind of a
/// parameter's data (see `execute`), which are only valid until it returns.
private func withValue(
    _ p: Parameter, _ body: (SQLSMALLINT, UnsafeMutableRawPointer?, SQLINTEGER) -> SQLRETURN
) throws -> SQLRETURN {
    let valueType = SQLSMALLINT(p.valueType)
    switch p.data {
    case .null:
        return body(valueType, nil, CLI.nullData)
    case .bigInt(var v):
        return withUnsafeMutableBytes(of: &v) { body(valueType, $0.baseAddress, 0) }
    case .double(var v):
        return withUnsafeMutableBytes(of: &v) { body(valueType, $0.baseAddress, 0) }
    case .text(let s):
        // An empty string is a null terminated one, like a parameter.
        var bytes = Array(s.utf8)
        let n: SQLINTEGER = bytes.isEmpty ? CLI.nts : try length(bytes.count, "value")
        bytes.append(0)
        return bytes.withUnsafeMutableBytes { body(valueType, $0.baseAddress, n) }
    case .binary(var b):
        // An empty binary string is null terminated, like a parameter.
        let n: SQLINTEGER = b.isEmpty ? CLI.nts : try length(b.count, "value")
        b.append(0)
        return b.withUnsafeMutableBytes { body(valueType, $0.baseAddress, n) }
    }
}

func setResult(_ call: VSQLHFUNC, _ value: Parameter) throws {
    try checkRoutine(withValue(value) { VSQLSetResult(call, $0, $1, $2) })
}

func setColumn(_ table: VSQLHTABLE, _ n: Int, _ value: Parameter) throws {
    let number: SQLSMALLINT = try length(n, "row")
    try checkRoutine(withValue(value) { VSQLSetColumn(table, number, $0, $1, $2) })
}

func addRow(_ table: VSQLHTABLE) throws {
    try checkRoutine(VSQLAddRow(table))
}

func endTable(_ table: VSQLHTABLE) throws {
    try checkRoutine(VSQLEndTable(table))
}

/// Sets the exception condition of a call or table read. A message that's too
/// long is cut short.
func setError(_ handle: SQLINTEGER, _ sqlstate: String, _ message: String) {
    // The SQLSTATE is null terminated.
    var state = Array(sqlstate.utf8) + [0]
    let message = String(message.unicodeScalars.prefix(1000))
    _ = try? withSQLString(message, "message") { (text, n: SQLSMALLINT) in
        VSQLSetError(handle, &state, text, n)
    }
}
