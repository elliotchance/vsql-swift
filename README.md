# vsql-swift

A Swift package for [vsql](https://github.com/elliotchance/vsql), a single file
or in-memory SQL database. libvsql (the vsql library) is compiled into the
package, so there's nothing else to install.

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/elliotchance/vsql-swift", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "VSQL", package: "vsql-swift")]),
]
```

```swift
import VSQL

let db = try Connection(path: "test.vsql")
try db.execute("CREATE TABLE foo (x INTEGER, y VARCHAR(10))")
try db.execute("INSERT INTO foo (x, y) VALUES (?, ?)", 1, "a")

for row in try db.query("SELECT x, y FROM foo") {
    let x: Int = try row.get(0)
    let y: String = try row.get("y")
    print(x, y)
}
```

`Connection(path:)` (or `Connection(url:)`) creates the file if it doesn't
exist, and `Connection()` is a database that only exists in memory for the
life of the connection. Each `?` is an argument, which is any `SQLEncodable`
(or `nil`).

See [Sources/Example/main.swift](Sources/Example/main.swift) for a complete
program:

```sh
swift run Example
```

## Queries

- `execute` runs a statement and returns the number of rows that it changed.
- `query` returns all of the rows, `queryRow` the first row (or `nil`), and
  `queryValue` the first column of the first row:

  ```swift
  let count: Int? = try db.queryValue("SELECT COUNT(*) FROM foo")
  ```

- `cursor` reads the rows one at a time:

  ```swift
  let rows = try db.cursor("SELECT x FROM foo WHERE x > ?", 1)
  while let row = try rows.next() {
      print(try row.get(0) as Int)
  }
  ```

- `prepare` returns a `Statement`, which can be executed many times (with the
  same methods).

A `Row` is a collection of `Value`s (`row[0]`, or `row["y"]` by name), and
`row.get` reads a column as a Swift type. Names that weren't quoted in SQL are
upper case, so they're matched ignoring ASCII case.

## Decodable

A row can be decoded as any `Decodable`, with a column for each property:

```swift
struct Product: Decodable {
    var id: Int
    var name: String
    var price: Decimal?
}

let products = try db.query(Product.self, "SELECT id, name, price FROM products")
let product = try db.queryRow("SELECT * FROM products")?.decode(Product.self)
```

An `Optional` property is `nil` for `NULL`. `RawRepresentable` enums work too,
and a type such as `Int` is decoded from the first column
(`try db.query(Int.self, "SELECT id FROM products")`).

## Transactions

Each statement is committed when it finishes (or when the cursor of a query
is closed), unless it's in a transaction, which is committed when the closure
returns, or rolled back if it throws:

```swift
try db.transaction { db in
    try db.execute("INSERT INTO foo (x) VALUES (?)", 2)
    try db.execute("INSERT INTO foo (x) VALUES (?)", 3)
}
```

Transactions are `SERIALIZABLE` (or the connection's `isolationLevel` option)
unless another isolation level (or a read only transaction) is given with
`db.transaction(isolation: .readCommitted, readOnly: true)`. vsql's transactions
are `READ COMMITTED` or `SERIALIZABLE`: `READ UNCOMMITTED` is `READ COMMITTED`
(and read only), and `REPEATABLE READ` is `SERIALIZABLE`.

With one connection, nothing ever waits. vsql allows one `READ WRITE`
`SERIALIZABLE` transaction on a file at a time, so another connection's waits
for it (up to `lockTimeout`, then fails with 40001). Separate threads or
processes take turns, but two connections used on the same thread time out
while one of them holds a write transaction. Apps that share a file and have
long transactions can use `.readCommitted`, which never waits, but its commit
fails with 40001 if a `SERIALIZABLE` writer is active. Either way, retry a
transaction that fails with 40001.

A savepoint can be rolled back to without rolling back the whole transaction.
It's released when its closure returns, or rolled back to if it throws:

```swift
try db.transaction { db in
    try db.execute("INSERT INTO foo (x) VALUES (?)", 3)
    try db.savepoint { savepoint in
        try db.execute("INSERT INTO foo (x) VALUES (?)", 4)
        try savepoint.rollback() // Undoes 4, the savepoint is still active.
        try db.execute("INSERT INTO foo (x) VALUES (?)", 5)
    }
} // 3 and 5.
```

Savepoints can be nested (and named, with `db.savepoint("name")`). A savepoint
outside of a transaction starts one, which is committed when it's released.

## Connection options

A connection can be opened with options, and an option that's `nil` has vsql's
default:

```swift
let db = try Connection(
    path: "test.vsql",
    options: ConnectionOptions(lockTimeout: .seconds(1), cacheSize: 10000))
```

| Option               | Sets                                                               | Default        |
|----------------------|--------------------------------------------------------------------|----------------|
| `lockTimeout`        | how long a `SERIALIZABLE` transaction waits for another connection before 40001 (0 doesn't wait) | 5 seconds |
| `createIndexTimeout` | how long `CREATE INDEX` waits before 55P03                         | 60 seconds     |
| `isolationLevel`     | the isolation level of statements outside a transaction, and of a transaction without one | `SERIALIZABLE` |
| `cacheSize`          | the number of pages of the file kept in memory (0 for none)        | 2000           |
| `pageSize`           | the size of a page (17 to 65535 octets) of a new file or memory    | 4096           |
| `fullFsync`          | whether a file is synced with `F_FULLFSYNC` on macOS               | `false`        |

A value that vsql doesn't accept, such as a negative timeout, is an error
`HY024` when the connection is opened. `READ UNCOMMITTED` makes every
statement read only, and can't connect to a new file or memory yet
([vsql#1947](https://github.com/elliotchance/vsql/issues/1947)).

## Custom functions

A Swift function can be the body of an SQL function of a connection. It's
registered with a `CREATE FUNCTION` whose body is `EXTERNAL`, which must have
`LANGUAGE C` and `NO SQL`:

```swift
try db.createFunction(
    """
    CREATE FUNCTION no_pennies(amount DOUBLE PRECISION)
    RETURNS DOUBLE PRECISION LANGUAGE C NO SQL EXTERNAL
    """
) { args in
    guard let amount: Double = try args.get(0) else {
        return nil // NULL
    }
    if amount < 0 {
        throw SQLError(sqlstate: "22003", message: "amount is negative")
    }
    return (amount * 20).rounded() / 20
}

try db.execute("CREATE TABLE products (product_name VARCHAR(50), price DOUBLE PRECISION)")
try db.execute("INSERT INTO products (product_name, price) VALUES (?, ?)", "Coffee", 3.42)

for row in try db.query("SELECT product_name, no_pennies(price) AS total FROM products") {
    print(try row.get(0) as String, try row.get(1) as Double) // Coffee 3.4
}
```

The arguments are the types of the parameters, and the result is cast to the
return type. A function is only found when its arguments are the same types as
its parameters (an `INTEGER` doesn't match a `SMALLINT` parameter), so a
literal such as `1.23` (a `NUMERIC`) has to be cast:
`no_pennies(CAST(1.23 AS DOUBLE PRECISION))`, and so does a `?` argument
(but a `CLOB` parameter accepts any character string, and a `BLOB` parameter
any binary string).
A datetime result is formatted for the return type, so a `Date` can be
returned for a `DATE`, for example. A thrown `SQLError` fails the
statement with its SQLSTATE, and any other error with `38000` (external
routine exception). With `RETURNS NULL ON NULL INPUT`, the function isn't
called when an argument is NULL, and the result is NULL.

An `INTERVAL` argument is an `SQLInterval`, and an `INTERVAL` result can be an
`SQLInterval` or a `String` (such as `"1-2"` or `"INTERVAL '1-2' YEAR TO MONTH"`):

```swift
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
print(i!) // INTERVAL '2-00' YEAR(2) TO MONTH
```

A `Double` result (or parameter) that's NaN or infinity is an error `22003`.

A custom function is called while the statement that uses it is running, so it
must not use the connection. It's kept until the connection is closed.

## Virtual tables

A Swift function can provide the rows of a table. It's registered with a
`CREATE VIRTUAL TABLE`, which only has the name of the table, and the name and
type of each column:

```swift
try db.createVirtualTable(
    "CREATE VIRTUAL TABLE produce (name VARCHAR(50), price NUMERIC(5, 2), organic BOOLEAN, picked DATE)"
) { batch in
    try batch.addRow("Apple", "0.42", true, SQLDate(year: 2026, month: 11, day: 20))
    try batch.addRow("Banana", "0.28", false, SQLDate(year: 2026, month: 11, day: 25))
    try batch.addRow("Avocado", "1.67", true, nil) // picked is NULL
    try batch.end()
}

for row in try db.query("SELECT name, price, picked FROM produce WHERE organic ORDER BY price") {
    let picked: SQLDate? = try row.get(2)
    print(try row.get(0) as String, try row.get(1) as String, picked.map(\.description) ?? "NULL")
}
// Apple 0.42 2026-11-20
// Avocado 1.67 NULL
```

Each value is cast to the type of its column (a datetime is formatted for it).
Each time the table is read, the function is called again and again (with
`batch.number` from 0) until it calls `batch.end()`, so the rows can be added
in batches.

A virtual table's function is called while the statement that reads the table
is running, so it must not use the connection. It's kept until the connection
is closed.

## Types

| SQL                              | Swift                                       |
|----------------------------------|---------------------------------------------|
| `SMALLINT`, `INTEGER`, `BIGINT`  | any integer type (if it's in range)         |
| `REAL`, `DOUBLE PRECISION`       | `Double`, `Float`                           |
| `DECIMAL`, `NUMERIC`, `DECFLOAT` | `String` (exact), `Decimal`, `Double`       |
| `CHARACTER`, `VARCHAR`, `CLOB`   | `String`                                    |
| `BINARY`, `VARBINARY`, `BLOB`    | `[UInt8]`, `Data`                           |
| `BOOLEAN`                        | `Bool`                                      |
| `DATE`                           | `SQLDate`                                   |
| `TIME (WITH TIME ZONE)`          | `SQLTime`                                   |
| `TIMESTAMP (WITH TIME ZONE)`     | `SQLTimestamp`, `Date`                      |
| `INTERVAL ...`                   | `SQLInterval`                               |
| `JSON`                           | `String` (the JSON text)                    |

A `NULL` is only an `Optional`, and any column can be read as a `Value`.
Arguments are sent as the SQL type of their `Value` (such as `BIGINT` for an
`Int`, or `TIMESTAMP(6) WITH TIME ZONE` in UTC for a `Date`), which is cast to
the type that they're used as. A `DECFLOAT` argument is a
`Value.decFloat("1.5E+20")`.

A `JSON` value is read as its JSON text, such as `{"a":[1,2]}` (the JSON null is
`"null"`, not `nil`). A string can't be stored in a `JSON` column, it's parsed
with `JSON('...')` in SQL.

A `Date` is an instant, so a `TIMESTAMP` without a time zone is read as UTC.
`SQLTimestamp(date, offset: minutes)` is a `Date` in another time zone (or
without one, with `offset: nil`).

An `SQLInterval` is a number of months (`YEAR`, `MONTH` or `YEAR TO MONTH`) or
microseconds (the other fields):

```swift
let i: SQLInterval? = try db.queryValue("VALUES INTERVAL '1 2' DAY TO HOUR")
print(i!.microseconds) // 93600000000
print(i!)              // INTERVAL '1 02' DAY(2) TO HOUR
```

Your own types can be arguments and columns by conforming to `SQLEncodable`
and `SQLDecodable`.

## Errors

An error from vsql is an `SQLError`, with its SQLSTATE:

```swift
do {
    try db.execute("SELECT * FROM nope")
} catch let error as SQLError where error.sqlstate == "42P01" {
    print("no such table")
}
```

`error.diagnostics` has the constraint, table or column that the error is
about (such as `diagnostics.constraintName`). Other errors, such as a column
that can't be read as a Swift type, are a `VSQLError`.

## Version

`VSQLLibrary.version` is the version of vsql that's compiled into the package
(such as `"1.8.2"`), and `VSQLLibrary.buildInfo` has how it was built.

## Threads

Each connection has its own libvsql environment, so different connections can
be used from different threads (or tasks) at the same time. A `Connection`
(and its statements and rows) must only be used by one thread at a time, so it
isn't `Sendable`: open a connection for each thread or task. Connections to
the same file share a lock.

## Requirements

Swift 6.0 or later, on macOS 13 or later (ARM64 and x86-64), iOS 16 or later,
Linux (ARM64 and x86-64) or Windows (x86-64). The other Apple platforms
(tvOS, watchOS and visionOS) aren't supported yet.

On iOS, a database file has to be in the app's container, such as:

```swift
let folder = try FileManager.default.url(
    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
let db = try Connection(url: folder.appendingPathComponent("app.vsql"))
```

A path can't be longer than 128 bytes, which is enough on a device, but not in
the iOS Simulator, where the app's container is in a much longer folder.

The first build compiles libvsql, which takes about 15 seconds
(or a couple of minutes with optimizations).

## Testing

```sh
swift test
```

The tests cover every line of `Sources/VSQL`, which CI checks with:

```sh
swift test --enable-code-coverage
swift scripts/check-coverage.swift "$(swift test --show-codecov-path)"
```

It lists the lines that aren't covered. Code that a test can't reach should be
restructured (or removed) rather than left out.

## Updating vsql

`Sources/CVSQL` has the libvsql C from a vsql release
(`vsql-VERSION-amalgamation.zip`). To update it to the latest release:

```sh
scripts/update-amalgamation.sh
swift test
```

Or give a version (`scripts/update-amalgamation.sh v1.2.3`), or a zip that has
already been downloaded. The script checks that `Package.swift` links the same
libraries as the amalgamation.

## Releasing

Swift packages aren't uploaded anywhere: Swift Package Manager clones the git
repository, and a version is a git tag. To release, publish a GitHub release
with a semantic version tag (such as `v1.0.1`) on a commit of `main` that
passed CI. Users get it with `from: "1.0.0"` (up to the next major version).

The package can be added to the [Swift Package Index](https://swiftpackageindex.com)
(once), which finds new tags itself and builds the documentation
(`.spi.yml`).
