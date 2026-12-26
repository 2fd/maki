// swift-tools-version: 6.2
import PackageDescription

// Keep in sync with scripts/modules.txt (`scripts/dev.sh check-package`).
let modules: [(name: String, dependencies: [String])] = [
    ("DBCore", []),
    ("DBLanguage", ["DBCore"]),
    ("DBPolicy", ["DBCore", "DBLanguage", "CMakiSQL"]),
    ("DBNet", ["DBCore"]),
    ("DBPostgres", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBMySQL", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBRedis", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBMemcached", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBMongo", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBSQLite", ["DBCore", "DBLanguage", "CSQLiteShim"]),
    ("DBRemoteSQLite", ["DBCore", "DBLanguage", "DBNet", "DBSQLite"]),
    ("DBBigQuery", ["DBCore", "DBLanguage", "DBNet"]),
    ("DBDrivers", ["DBCore", "DBNet", "DBPostgres", "DBMySQL", "DBRedis", "DBMemcached", "DBMongo", "DBSQLite", "DBRemoteSQLite", "DBBigQuery"]),
    ("DBDump", ["DBCore", "DBLanguage", "DBNet", "DBPostgres", "DBMySQL", "DBRedis", "DBMongo", "DBSQLite", "DBRemoteSQLite", "DBDrivers"]),
    ("DBStore", ["DBCore"]),
    ("DBAgent", ["DBCore", "DBLanguage", "DBPolicy"]),
    ("DBUpdate", ["DBCore"]),
    ("DBDemo", ["DBCore", "DBLanguage"]),
    ("DBDesign", ["DBCore", "DBLanguage"]),
    ("DBConnectionsUI", ["DBCore", "DBStore", "DBDesign"]),
    ("DBWorkspaceUI", ["DBCore", "DBLanguage", "DBPolicy", "DBStore", "DBDesign"]),
    ("DBApprovalUI", ["DBCore", "DBLanguage", "DBPolicy", "DBStore", "DBAgent", "DBDesign"]),
    ("DBApp", ["DBCore", "DBDrivers", "DBDump", "DBStore", "DBAgent", "DBUpdate", "DBDesign", "DBConnectionsUI", "DBWorkspaceUI", "DBApprovalUI"]),
]

/// In C: only what Swift cannot call. Their headers and module map are in `include`.
let shims = ["CSQLiteShim"]

/// In Rust, with a header for Swift. SwiftPM cannot build it: run `scripts/rust.sh` before.
let rustLibrary = Target.target(name: "CMakiSQL", linkerSettings: [.unsafeFlags(["-L\(Context.packageDirectory)/.build/rust"]), .linkedLibrary("maki_sql")])

let executables: [(name: String, dependencies: [String])] = [
    ("Maki", ["DBApp"]),
    ("makisql", ["DBCore", "DBAgent"]),
    ("uisnap", ["DBCore", "DBLanguage", "DBPolicy", "DBStore", "DBAgent", "DBDemo", "DBDesign",
                "DBConnectionsUI", "DBWorkspaceUI", "DBApprovalUI"]),
]

// MAKISQL_CHANNEL=nightly builds the nightly app (see AppIdentity). Only DBCore depends on the channel.
let channel = Context.environment["MAKISQL_CHANNEL"] ?? "prod"
precondition(["prod", "nightly"].contains(channel), "MAKISQL_CHANNEL must be prod or nightly")
let channelSettings: [SwiftSetting] = channel == "nightly" ? [.define("NIGHTLY")] : []

func dependencies(_ names: [String]) -> [Target.Dependency] { names.map { .byName(name: $0) } }

let package = Package(
    name: "Maki",
    platforms: [.macOS(.v26)],
    products: executables.map { .executable(name: $0.name, targets: [$0.name]) },
    targets: [rustLibrary] + shims.map { .target(name: $0) }
        + modules.map { .target(name: $0.name, dependencies: dependencies($0.dependencies),
                                swiftSettings: $0.name == "DBCore" ? channelSettings : []) }
        + executables.map { .executableTarget(name: $0.name, dependencies: dependencies($0.dependencies)) }
        + modules.map { .testTarget(name: "\($0.name)Tests", dependencies: dependencies([$0.name])) }
)
