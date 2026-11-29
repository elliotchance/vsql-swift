import CVSQL

/// The options that a connection is opened with. An option that's nil has
/// vsql's default.
///
/// ```swift
/// let db = try Connection(
///     path: "test.vsql",
///     options: ConnectionOptions(lockTimeout: .seconds(1), cacheSize: 10000))
/// ```
///
/// A value that vsql doesn't accept (such as a negative timeout) is an error
/// HY024 when the connection is opened.
public struct ConnectionOptions: Hashable, Sendable {
    /// How long a SERIALIZABLE transaction waits for another connection before
    /// it fails with 40001 (to the millisecond). Zero doesn't wait. The default
    /// is 5 seconds.
    public var lockTimeout: Duration?

    /// How long `CREATE INDEX` waits for other connections before it fails
    /// with 55P03 (to the millisecond). The default is 60 seconds.
    public var createIndexTimeout: Duration?

    /// The isolation level of a statement outside of a transaction, and of a
    /// ``Connection/transaction(isolation:readOnly:_:)`` without one. vsql's
    /// default is SERIALIZABLE, but a transaction without an isolation level
    /// is READ COMMITTED unless this is set.
    ///
    /// READ UNCOMMITTED makes every statement read only, and can't connect to
    /// a new file or `:memory:` (08001, vsql#1947).
    public var isolationLevel: IsolationLevel?

    /// The number of pages of the file that are kept in memory. Zero keeps
    /// none. The default is 2000.
    public var cacheSize: Int?

    /// The size of a page, from 17 to 65535 octets, which is only used for a
    /// new file or `:memory:`. The default is 4096.
    public var pageSize: Int?

    /// Whether a file is synced with `F_FULLFSYNC` on macOS, which is slower,
    /// but survives a power loss. The default is false.
    public var fullFsync: Bool?

    public init(
        lockTimeout: Duration? = nil, createIndexTimeout: Duration? = nil,
        isolationLevel: IsolationLevel? = nil, cacheSize: Int? = nil, pageSize: Int? = nil,
        fullFsync: Bool? = nil
    ) {
        self.lockTimeout = lockTimeout
        self.createIndexTimeout = createIndexTimeout
        self.isolationLevel = isolationLevel
        self.cacheSize = cacheSize
        self.pageSize = pageSize
        self.fullFsync = fullFsync
    }

    /// Sets the options on a connection handle that isn't connected yet.
    func set(_ dbc: SQLHDBC) throws {
        let options: [(Int32, Int?)] = [
            (SQL_ATTR_VSQL_LOCK_TIMEOUT, lockTimeout.map(milliseconds)),
            (SQL_ATTR_VSQL_CREATE_INDEX_TIMEOUT, createIndexTimeout.map(milliseconds)),
            (SQL_ATTR_VSQL_ISOLATION_LEVEL, isolationLevel?.code),
            (SQL_ATTR_VSQL_CACHE_SIZE, cacheSize),
            (SQL_ATTR_VSQL_PAGE_SIZE, pageSize),
            (SQL_ATTR_VSQL_FULL_FSYNC, fullFsync.map { Int($0 ? SQL_TRUE : SQL_FALSE) }),
        ]
        for case (let attribute, let value?) in options {
            try setConnectOption(dbc, attribute, value)
        }
    }
}

/// The whole milliseconds of a duration, which is Int.min if it's out of
/// range (so that it's an invalid value).
private func milliseconds(_ d: Duration) -> Int {
    let (seconds, attoseconds) = d.components
    return Int(exactly: (Double(seconds) * 1000 + Double(attoseconds) / 1e15).rounded(.towardZero))
        ?? Int.min
}
