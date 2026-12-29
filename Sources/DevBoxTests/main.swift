import CryptoKit
import Foundation
import Darwin
@testable import DevBoxCore

// Lightweight test runner: the Command Line Tools ship without XCTest,
// so `swift test` cannot build. Run with: swift run DevBoxTests

// Always run against a private runtime: pool config tests must never overwrite
// an installed DevBox configuration. Store tests do not create real instances.
let testRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("devbox-tests-\(UUID().uuidString)/DevBox", isDirectory: true)
try! FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
setenv("DEVBOX_HOME", testRoot.path, 1)
let testBrewRoot = testRoot.appendingPathComponent("brew", isDirectory: true)
setenv("HOMEBREW_PREFIX", testBrewRoot.path, 1)

var checks = 0
var failures = 0

func expect(_ condition: Bool, _ message: String,
            file: StaticString = #filePath, line: UInt = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL \(file):\(line) — \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
    checks += 1
    if actual != expected {
        failures += 1
        let label = message.isEmpty ? "" : "\(message): "
        print("FAIL \(file):\(line) — \(label)expected \(expected), got \(actual)")
    }
}

// MARK: Validation

for name in ["myapp", "my-app", "my_app", "app2", "A"] {
    expectEqual(InstanceValidation.validate(
        name: name, port: 5432, existingNames: [], existingPorts: []
    ), nil, "valid name \(name)")
}

for name in ["", "-app", "_app", "my app", "app;rm", "../x", "app/name"] {
    expect(InstanceValidation.validate(
        name: name, port: 5432, existingNames: [], existingPorts: []
    ) != nil, "unsafe name \(name) rejected")
}

expect(InstanceValidation.validate(
    name: "taken", port: 5432, existingNames: ["taken"], existingPorts: []
) != nil, "duplicate name rejected")

expect(InstanceValidation.validate(
    name: "fresh", port: 5432, existingNames: [], existingPorts: [5432]
) != nil, "duplicate port rejected")

for port in [0, -1, 65536] {
    expect(InstanceValidation.validate(
        name: "app", port: port, existingNames: [], existingPorts: []
    ) != nil, "port \(port) rejected")
}

let privateInput = Data("fixture-input\n".utf8)
let privateCommand = Command.runWithInput("/bin/cat", [], input: privateInput, timeout: 3)
expect(privateCommand.ok && privateCommand.output == "fixture-input\n",
       "private command sends standard input without arguments")
let earlyExit = Command.runWithInput("/usr/bin/true", [], input: privateInput, timeout: 3)
expect(earlyExit.ok, "private command handles a child closing standard input")
let privateTimeout = Command.runWithInput("/bin/sleep", ["2"], input: privateInput, timeout: 0.1)
expectEqual(privateTimeout.exitCode, -2, "private command terminates its session on timeout")

let validAccount = DatabaseAccountRequest(action: .create, administrator: "fixture_admin",
                                          administratorPassword: "admin sample",
                                          username: "fixture-user", password: "new sample",
                                          mysqlHost: "localhost")
expect(DatabaseAccounts.validationError(validAccount, kind: .postgresql) == nil,
       "PostgreSQL accepts a valid account")
expect(DatabaseAccounts.validationError(validAccount, kind: .mysql) == nil,
       "MySQL accepts a valid account")
expect(DatabaseAccounts.validationError(validAccount, kind: .redis) != nil,
       "SQL account settings do not apply to Redis")
var invalidAccount = validAccount
invalidAccount.password = ""
expect(DatabaseAccounts.validationError(invalidAccount, kind: .postgresql) != nil,
       "empty database passwords are rejected")
invalidAccount = validAccount
invalidAccount.password = "line\nbreak"
expect(DatabaseAccounts.validationError(invalidAccount, kind: .mysql) != nil,
       "passwords cannot break the client prompt protocol")
invalidAccount = validAccount
invalidAccount.username = String(repeating: "a", count: 64)
expect(DatabaseAccounts.validationError(invalidAccount, kind: .postgresql) != nil,
       "PostgreSQL rejects account names longer than its identifier limit")
invalidAccount = validAccount
invalidAccount.mysqlHost = ""
expect(DatabaseAccounts.validationError(invalidAccount, kind: .mariadb) != nil,
       "MySQL-compatible accounts require a host")

// MARK: Liveness matching

let pgLine = "/Users/Shared/DBngin/postgresql/17.0/bin/postgres -D /tmp/pgdata -p 5432 -k /tmp"
expect(ProcessSnapshot.matches(pgLine, kind: .postgresql, port: 5432, dataDir: "/tmp/pgdata"),
       "postgres matches datadir")
expect(!ProcessSnapshot.matches(pgLine, kind: .postgresql, port: 5432, dataDir: "/tmp/other"),
       "postgres rejects other datadir")
expect(!ProcessSnapshot.matches(pgLine, kind: .postgresql, port: 5433, dataDir: "/tmp/pgdata"),
       "postgres rejects a different port")
expect(!ProcessSnapshot.matches("postgres -D /tmp/pgdata-old -p 5432 -k /tmp",
                               kind: .postgresql, port: 5432, dataDir: "/tmp/pgdata"),
       "postgres rejects a data-dir prefix collision")

let mysqlLine = "/opt/homebrew/opt/mysql/bin/mysqld --datadir=/opt/homebrew/var/mysql --port=3306"
expect(ProcessSnapshot.matches(mysqlLine, kind: .mysql, port: 3306, dataDir: "/opt/homebrew/var/mysql"),
       "mysql matches datadir")
expect(!ProcessSnapshot.matches(mysqlLine, kind: .mysql, port: 3306, dataDir: "/tmp/nope"),
       "mysql rejects other datadir")
expect(!ProcessSnapshot.matches(mysqlLine, kind: .mysql, port: 3307, dataDir: "/opt/homebrew/var/mysql"),
       "mysql rejects a different port")
expect(!ProcessSnapshot.matches(
    "/opt/homebrew/opt/mysql/bin/mysqld --datadir=/opt/homebrew/var/mysql-old --port=3306",
    kind: .mysql, port: 3306, dataDir: "/opt/homebrew/var/mysql"
), "mysql rejects a data-dir prefix collision")

let mariaLine = "/Users/Shared/DBngin/mariadb/11.4/bin/mariadbd --datadir=/tmp/mariadb --port=3306"
expect(ProcessSnapshot.matches(mariaLine, kind: .mariadb, port: 3306, dataDir: "/tmp/mariadb"),
       "mariadb matches mariadbd")
expect(ProcessSnapshot.containsArgument("mysqld --datadir=/tmp/a b --port=3306", "--datadir=/tmp/a b"),
       "process argument matching supports paths with spaces")
expect(!ProcessSnapshot.containsArgument("mysqld --datadir=/tmp/a b-old --port=3306", "--datadir=/tmp/a b"),
       "process argument matching rejects prefixes")

expect(ProcessSnapshot.containsPort("redis-server *:6379", port: 6379), "redis port at end")
expect(ProcessSnapshot.containsPort("redis-server 127.0.0.1:6379 ", port: 6379), "redis port with space")
expect(!ProcessSnapshot.containsPort("redis-server *:63790", port: 6379), "redis port prefix rejected")
expect(!ProcessSnapshot.containsPort("redis-server *:16379", port: 6379), "redis port suffix rejected")
expect(ProcessSnapshot.containsPathArgument(["nginx", "-c", "/tmp/Dev Box/nginx.conf"],
                                            path: "/tmp/Dev Box/nginx.conf"),
       "process matching accepts exact config path with spaces")
expect(ProcessSnapshot.containsPathArgument(["nginx: master process /tmp/nginx -c /tmp/nginx.conf"],
                                            path: "/tmp/nginx.conf"),
       "process matching accepts title-form config argument")
expect(!ProcessSnapshot.containsPathArgument(["nginx", "-c", "/tmp/nginx.conf.backup"],
                                             path: "/tmp/nginx.conf"),
       "process matching rejects config path prefixes")

let brewRedisLine = "/opt/homebrew/opt/redis/bin/redis-server 127.0.0.1:6379 "
expect(ProcessSnapshot.matches(
    brewRedisLine, kind: .redis, port: 6379, dataDir: "/opt/homebrew/var/db/redis",
    binDir: "/opt/homebrew/opt/redis/bin"
), "brew redis matches its own binary")
expect(!ProcessSnapshot.matches(
    brewRedisLine, kind: .redis, port: 6379, dataDir: "/Users/Shared/DBngin/redis/7.0.0",
    binDir: "/Users/Shared/DBngin/redis/7.0.0/bin"
), "brew redis does not match a DBngin binary on the same port")

// Homebrew's launchd jobs omit the port flag: postgres takes it from
// postgresql.conf and mysqld from my.cnf, so the data dir decides.
let brewPgLine = "/opt/homebrew/opt/postgresql@18/bin/postgres -D /opt/homebrew/var/postgresql@18"
expect(ProcessSnapshot.matches(
    brewPgLine, kind: .postgresql, port: 5432, dataDir: "/opt/homebrew/var/postgresql@18"
), "brew postgres without -p matches its data dir")
expect(!ProcessSnapshot.matches(
    brewPgLine, kind: .postgresql, port: 5432, dataDir: "/opt/homebrew/var/postgresql@17"
), "brew postgres rejects another data dir")
expect(!ProcessSnapshot.matches(
    brewPgLine + " -p 5433", kind: .postgresql, port: 5432, dataDir: "/opt/homebrew/var/postgresql@18"
), "an explicit -p that differs is still rejected")
let brewMysqlLine = "/opt/homebrew/opt/mysql/bin/mysqld --datadir=/opt/homebrew/var/mysql"
expect(ProcessSnapshot.matches(
    brewMysqlLine, kind: .mysql, port: 3306, dataDir: "/opt/homebrew/var/mysql"
), "brew mysqld without --port matches its data dir")
expect(!ProcessSnapshot.matches(
    brewMysqlLine, kind: .mysql, port: 3306, dataDir: "/tmp/other"
), "brew mysqld rejects another data dir")

expect(ProcessSnapshot.commandLineValue(of: "-p", in: "postgres -D /tmp/pg -p 5432") == "5432",
       "flag value parses the space form")
expect(ProcessSnapshot.commandLineValue(of: "--port", in: "mysqld --port=3306") == "3306",
       "flag value parses the = form")
expect(ProcessSnapshot.commandLineValue(of: "-p", in: "postgres -D /tmp/pg") == nil,
       "a missing flag has no value")
expect(ProcessSnapshot.commandLineValue(of: "-p", in: "postgres --port=3306") == nil,
       "a flag is not matched inside another flag")

// A matching port is not enough authority to stop a DB. This host has active
// Redis/MySQL listeners; fake per-engine clients leave a marker if invoked.
let stopProbe = FileManager.default.temporaryDirectory
    .appendingPathComponent("devbox-stop-probe-\(UUID().uuidString)", isDirectory: true)
let stopProbeBin = stopProbe.appendingPathComponent("bin", isDirectory: true)
let stopProbeData = stopProbe.appendingPathComponent("data", isDirectory: true)
let stopMarker = stopProbe.appendingPathComponent("client-invoked")
try! FileManager.default.createDirectory(at: stopProbeBin, withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: stopProbeData, withIntermediateDirectories: true)
let fakeRedisClient = stopProbeBin.appendingPathComponent("redis-cli")
try! "#!/bin/sh\ncase \"$*\" in *shutdown*) /usr/bin/touch '\(stopMarker.path)' ;; esac\n".write(to: fakeRedisClient, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeRedisClient.path)
let unrelatedStop = EngineProcess.stop(kind: .redis, binDir: stopProbeBin,
                                       dataDir: stopProbeData, port: 6379, name: "probe")
expect(unrelatedStop.ok, "unrelated Redis instance is treated as stopped")
expect(!FileManager.default.fileExists(atPath: stopMarker.path),
       "stop never contacts a different Redis process on the same port")
try? FileManager.default.removeItem(at: stopProbe)

// MARK: launchctl parsing

let tabbed = """
PID\tStatus\tLabel
123\t0\tcom.example.one
-\t0\thomebrew.mxcl.redis
"""
expectEqual(LaunchdSnapshot.parse(tabbed), ["com.example.one", "homebrew.mxcl.redis"],
            "tab-separated launchctl output")
expectEqual(LaunchdSnapshot.parseRunning(tabbed), ["com.example.one"],
            "only jobs with a PID count as running")
expectEqual(LaunchdSnapshot.brewLabels(for: "redis"), ["homebrew.mxcl.redis", "sh.brew.redis"],
            "both Homebrew launchd label styles")

let spaced = """
PID Status Label
123 0 com.example.one
"""
expectEqual(LaunchdSnapshot.parse(spaced), ["com.example.one"], "space-separated launchctl output")

// MARK: Stored engine resolution

let installed = [EngineVersion(kind: .redis, version: "7.0.0")]
expectEqual(Store.resolveEngine(id: "redis-7.0.0", installed: installed)?.version, "7.0.0",
            "installed engine resolves")
expectEqual(Store.resolveEngine(id: "mysql-9.5.0_arm64", installed: [])?.kind, .mysql,
            "missing engine keeps kind")
expectEqual(Store.resolveEngine(id: "mysql-9.5.0_arm64", installed: [])?.version, "9.5.0_arm64",
            "missing engine keeps version")
expect(Store.resolveEngine(id: "not-a-kind-1.0", installed: []) == nil, "corrupt engine id rejected")
expect(Store.resolveEngine(id: "redis", installed: []) == nil, "engine id without version rejected")

// Instance deletion removes the registry entry and its data in one safe
// direction; store state is isolated under DEVBOX_HOME for this test runner.
let deleteID = UUID()
let deleteData = Store.root.appendingPathComponent("Engines/redis-7.0.0/delete-test")
try! FileManager.default.createDirectory(at: deleteData, withIntermediateDirectories: true)
try! Data("keep until registry commits".utf8).write(to: deleteData.appendingPathComponent("sentinel"))
let deleteInstance = ServiceInstance(id: deleteID, name: "delete-test",
                                     engine: EngineVersion(kind: .redis, version: "7.0.0"),
                                     port: 49_999, dataDir: deleteData)
expect(Store.save([deleteInstance]), "persist isolated instance before delete")
do {
    try ServiceManager.deleteInstance(deleteInstance)
    expect(!FileManager.default.fileExists(atPath: deleteData.path), "deleted instance data after registry commit")
    expect(Store.loadStored().isEmpty, "deleted instance registry record")
} catch {
    expect(false, "transactional instance delete: \(error.localizedDescription)")
}

let externalData = FileManager.default.temporaryDirectory
    .appendingPathComponent("devbox-external-data-\(UUID().uuidString)", isDirectory: true)
let externalLink = Store.root.appendingPathComponent("Engines/redis-7.0.0/external-link")
try! FileManager.default.createDirectory(at: externalData, withIntermediateDirectories: true)
try! Data("must remain outside DevBox".utf8).write(to: externalData.appendingPathComponent("sentinel"))
try! FileManager.default.createSymbolicLink(at: externalLink, withDestinationURL: externalData)
let linkedInstance = ServiceInstance(id: UUID(), name: "linked-data-test",
                                     engine: EngineVersion(kind: .redis, version: "7.0.0"),
                                     port: 49_998, dataDir: externalLink)
do {
    try ServiceManager.deleteInstance(linkedInstance)
    expect(false, "deletion through symbolic link rejected")
} catch {
    expect(FileManager.default.fileExists(atPath: externalData.appendingPathComponent("sentinel").path),
           "external data survives refused linked deletion")
}
try? FileManager.default.removeItem(at: externalLink)
try? FileManager.default.removeItem(at: externalData)

// Concurrent app/CLI saves must merge records, while a corrupt registry must
// remain untouched instead of being interpreted as an empty one by writers.
let concurrentSaveLock = NSLock()
var concurrentSaveResults = [Bool](repeating: false, count: 12)
DispatchQueue.concurrentPerform(iterations: 12) { index in
    let concurrent = ServiceInstance(
        id: UUID(), name: "parallel-\(index)",
        engine: EngineVersion(kind: .redis, version: "7.0.0"),
        port: 50_000 + index, dataDir: Store.root.appendingPathComponent("parallel-\(index)")
    )
    let saved = Store.save([concurrent])
    concurrentSaveLock.lock()
    concurrentSaveResults[index] = saved
    concurrentSaveLock.unlock()
}
expect(concurrentSaveResults.allSatisfy { $0 }, "concurrent registry saves succeed")
expectEqual(Store.loadStored().count, 12, "concurrent saves preserve all records")
let duplicateName = ServiceInstance(
    id: UUID(), name: "parallel-0",
    engine: EngineVersion(kind: .redis, version: "7.0.0"),
    port: 50_200, dataDir: Store.root.appendingPathComponent("duplicate-name")
)
let duplicatePort = ServiceInstance(
    id: UUID(), name: "parallel-new",
    engine: EngineVersion(kind: .redis, version: "7.0.0"),
    port: 50_000, dataDir: Store.root.appendingPathComponent("duplicate-port")
)
expect(!Store.save([duplicateName]), "registry rejects duplicate instance names under lock")
expect(!Store.save([duplicatePort]), "registry rejects duplicate instance ports under lock")
let portFixture = Store.load().first { $0.port == 50_000 }!
expect(!Store.changePort(id: portFixture.id, from: 50_000, to: 50_001).ok, "cannot reuse a stopped database port")
expect(!Store.changePort(id: portFixture.id, from: 50_000, to: 65536).ok, "invalid database port rejected")
expect(Store.changePort(id: portFixture.id, from: 50_000, to: 49_110).ok, "change stopped database port")
expect(!Store.changePort(id: portFixture.id, from: 50_000, to: 49_111).ok, "stale port edit rejected")
let moved = Store.load().first { $0.id == portFixture.id }!
expect(moved.port == 49_110 && moved.name == portFixture.name && moved.dataDir == portFixture.dataDir,
       "port change preserves instance identity and data directory")
let registryBytes = Data("{invalid json".utf8)
try! registryBytes.write(to: Store.instancesURL(), options: .atomic)
let corruptCandidate = ServiceInstance(
    id: UUID(), name: "must-not-overwrite",
    engine: EngineVersion(kind: .redis, version: "7.0.0"),
    port: 50_100, dataDir: Store.root.appendingPathComponent("must-not-overwrite")
)
expect(!Store.save([corruptCandidate]), "save refuses to overwrite corrupt registry")
expect(!Store.remove(id: UUID()), "remove refuses to overwrite corrupt registry")
expectEqual(try! Data(contentsOf: Store.instancesURL()), registryBytes,
            "corrupt registry bytes are preserved")
try? FileManager.default.removeItem(at: Store.instancesURL())

let corruptSettings = Data("{invalid settings".utf8)
try! corruptSettings.write(to: WebRuntime.settingsURL, options: .atomic)
expect(!WebSettings().save(), "settings save refuses to overwrite malformed JSON")
expectEqual(try! Data(contentsOf: WebRuntime.settingsURL), corruptSettings,
            "malformed web settings remain intact")
try? FileManager.default.removeItem(at: WebRuntime.settingsURL)

do {
    let original = WebSettings(defaultPHP: "8.3", phpPins: ["app": "8.2"], proxies: ["vite": 5173])
    expect(original.save(), "save isolated web settings")
    var applied: [WebSettings] = []
    func edit(_ http: Int, _ https: Int, fail: Bool = false) -> OperationResult {
        WebServer.configure(expected: original, http: http, https: https, defaultPHP: original.defaultPHP) { settings in
            applied.append(settings)
            return fail && settings != original ? .failure("nginx rejected config") : .success("ok")
        }
    }
    expect(!edit(8888, 8888).ok && !edit(5173, 443).ok && !edit(53, 443).ok && applied.isEmpty,
           "duplicate, proxy and DNS ports are rejected before reload")
    expect(!edit(49112, 49113, fail: true).ok && applied.count == 2 && applied.last == original
           && WebSettings.load() == original, "failed reload restores settings and reapplies previous config")
    expect(edit(49112, 49113).ok, "custom web ports save successfully")
    let saved = WebSettings.load()
    expect(saved.httpPort == 49112 && saved.httpsPort == 49113 && saved.phpPins == original.phpPins,
           "web port change preserves site pins")
    expect(!edit(80, 443).ok, "stale web editor cannot overwrite newer settings")
    try? FileManager.default.removeItem(at: WebRuntime.settingsURL)
}

do {
    let base = WebSettings(defaultPHP: "8.3")
    expect(base.save(), "save baseline settings")
    var first = base; first.proxies["first"] = 5173
    var second = base; second.proxies["second"] = 5174
    expect(first.save(replacing: base), "first concurrent writer wins")
    expect(!second.save(replacing: base), "stale writer is refused")
    expectEqual(WebSettings.load(), first, "the first writer's change survives")
    try? FileManager.default.removeItem(at: WebRuntime.settingsURL)
}
for tld in ["test", "my-dev1"] { expect(WebSettings.isValidDNSSettings(tld: tld, loopback: "127.0.0.1"), "tld \(tld) ok") }
for tld in ["1test", "Test", "a.b", "dev-", ""] {
    expect(!WebSettings.isValidDNSSettings(tld: tld, loopback: "127.0.0.1"), "tld \(tld) matches the helper's refusal")
}

expect(EngineInstaller.install(EngineVersion(kind: .redis, version: "99.99.99"))
       .contains("verified catalog"), "installer rejects versions outside its catalog")
expect(!TLSManager.issue(for: "../escape").ok, "certificate issuance rejects path-like host names")

let fakeNodeVersion = NodeManager.nodeRoot.appendingPathComponent("22.20.0", isDirectory: true)
let fakeNodeBin = fakeNodeVersion.appendingPathComponent("bin", isDirectory: true)
try! FileManager.default.createDirectory(at: fakeNodeBin, withIntermediateDirectories: true)
let fakeNode = fakeNodeBin.appendingPathComponent("node")
try! "#!/bin/sh\nexit 0\n".write(to: fakeNode, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNode.path)
let nodeUse = NodeManager.use("22.20.0")
expect(nodeUse.ok, "Node default version switches successfully")
expectEqual(NodeManager.defaultVersion(), "22.20.0", "Node shim points at selected version")
let protectedNPM = WebRuntime.binDir.appendingPathComponent("npm")
try! Data("user-owned executable".utf8).write(to: protectedNPM)
let refusedNodeUse = NodeManager.use("22.20.0")
expect(!refusedNodeUse.ok, "Node switch refuses to replace a regular user file")
expectEqual(try! Data(contentsOf: protectedNPM), Data("user-owned executable".utf8),
            "refused Node switch preserves user file")
let leftoverStaged = ((try? FileManager.default.contentsOfDirectory(atPath: WebRuntime.binDir.path)) ?? [])
    .filter { $0.hasPrefix(".") && !$0.hasSuffix(".lock") }
expectEqual(leftoverStaged, [], "refused Node switch leaves no staged links behind")
try? FileManager.default.removeItem(at: protectedNPM)

let runtimeNginx = URL(fileURLWithPath: NginxManager.runtimePath)
try! FileManager.default.createDirectory(at: runtimeNginx.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
try! Data("old nginx binary".utf8).write(to: runtimeNginx)
let failedAdoption = NginxManager.adopt(path: "/definitely/missing/nginx")
expect(!failedAdoption.ok, "nginx replacement reports a missing source")
expectEqual(try! Data(contentsOf: runtimeNginx), Data("old nginx binary".utf8),
            "failed nginx replacement preserves active binary")
let fakeNginxSource = testRoot.appendingPathComponent("fake-nginx")
try! "#!/bin/sh\n[ \"$1\" = -v ] && echo 'nginx version: nginx/1.27.4'\n".write(
    to: fakeNginxSource, atomically: true, encoding: .utf8
)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNginxSource.path)
expect(NginxManager.adopt(path: fakeNginxSource.path).ok, "nginx replacement installs a verified staged binary")
expectEqual(NginxManager.version(of: NginxManager.runtimePath), "1.27.4",
            "nginx runtime binary is atomically replaced")

let caResult = TLSManager.createCA()
expect(caResult.ok, "TLS can create an isolated DevBox CA")
if caResult.ok {
    let caAttributes = try? FileManager.default.attributesOfItem(atPath: TLSManager.caKeyPath)
    let caPermissions = (caAttributes?[.posixPermissions] as? NSNumber)?.intValue
    expect(caPermissions.map { $0 & 0o077 == 0 } == true, "CA private key is owner-only")
    let issued = TLSManager.issue(for: "audit.devbox.test")
    expect(issued.ok, "TLS can issue a host certificate")
    let hostKey = WebRuntime.certsDir.appendingPathComponent("audit.devbox.test.key").path
    let hostCert = WebRuntime.certsDir.appendingPathComponent("audit.devbox.test.crt").path
    let hostAttributes = try? FileManager.default.attributesOfItem(atPath: hostKey)
    let hostPermissions = (hostAttributes?[.posixPermissions] as? NSNumber)?.intValue
    expect(hostPermissions.map { $0 & 0o077 == 0 } == true, "host private key is owner-only")
    expect(TLSManager.issue(for: "audit.devbox.test").ok, "valid matching cert/key pair is reused")
    expect(FileManager.default.fileExists(atPath: hostCert), "issued certificate is installed")
}

// MARK: Client helpers

func database(kind: EngineKind, port: Int, binDir: URL? = nil) -> ManagedDB {
    ManagedDB(
        id: "test", name: "test", kind: kind, version: "1.0", port: port,
        source: .devbox, binDir: binDir, dataDir: URL(fileURLWithPath: "/tmp/test"),
        serviceName: nil
    )
}

expectEqual(DBInventory.clientCommand(database(kind: .redis, port: 6379)), "redis-cli -p 6379",
            "redis fallback client")
expectEqual(DBInventory.clientCommand(database(kind: .postgresql, port: 5432)),
            "psql -h 127.0.0.1 -p 5432 postgres", "postgres fallback client")
expectEqual(DBInventory.connectionString(database(kind: .redis, port: 6379)),
            "redis://127.0.0.1:6379", "redis connection string")
expectEqual(DBInventory.connectionString(database(kind: .mysql, port: 3306)),
            "mysql://root@127.0.0.1:3306", "mysql connection string")
expectEqual(DBInventory.shellQuote("/tmp/it's here"), "'/tmp/it'\\''s here'", "shell quote")

expectEqual(EngineKind.mariadb.binaryCandidates, ["mariadbd", "mysqld"], "mariadb binary fallback")
expectEqual(EngineProcess.bindArguments(for: .mysql), ["--bind-address=127.0.0.1"],
            "MySQL listens on loopback only")
expectEqual(EngineProcess.bindArguments(for: .mariadb), ["--bind-address=127.0.0.1"],
            "MariaDB listens on loopback only")
expectEqual(EngineProcess.optionalArguments(for: .mysql), ["--mysqlx=OFF", "--performance-schema=OFF"],
            "MySQL disables the unused shared X Protocol socket")
expectEqual(EngineProcess.optionalArguments(for: .mariadb), [],
            "MariaDB has no MySQL X Protocol option")
expectEqual(EngineProcess.bindArguments(for: .redis), [], "Redis uses its explicit loopback bind")
expectEqual(EngineProcess.bindArguments(for: .postgresql), [],
            "PostgreSQL receives loopback hosts in pg_ctl options")
expect(!database(kind: .redis, port: 6379).engineAvailable, "nil binDir means engine unavailable")

// MARK: Command

let echo = Command.run("/bin/echo", ["hello"])
expectEqual(echo.exitCode, 0, "echo exit code")
expectEqual(echo.trimmed, "hello", "echo output")

expectEqual(Command.run("/usr/bin/true").exitCode, 0, "true exit code")
expectEqual(Command.run("/usr/bin/false").exitCode, 1, "false exit code")

let missing = Command.run("/bin/ls", ["/definitely-not-here-devbox"])
expect(!missing.ok, "ls on a missing path fails")
expect(missing.output.contains("No such file"), "stderr is captured: \(missing.trimmed)")

let oversizedOutput = Command.run("/usr/bin/head", ["-c", "5242880", "/dev/zero"], timeout: 10)
expect(oversizedOutput.ok, "large-output command completes")
expect(oversizedOutput.output.contains("[command output truncated after"),
       "captured command output has a fixed memory bound")
expect(oversizedOutput.output.utf8.count <= 4 * 1024 * 1024 + 80,
       "command output buffer does not grow with child output")

let notAbsolute = Command.run("echo", ["hi"])
expect(!notAbsolute.ok, "relative path rejected")
expect(notAbsolute.output.contains("not an absolute path"), "relative path message")

let absent = Command.run("/bin/definitely-not-a-binary")
expect(!absent.ok, "missing binary fails")
expect(absent.output.contains("can't run"), "missing binary message: \(absent.trimmed)")

let started = Date()
let timedOut = Command.run("/bin/sleep", ["5"], timeout: 0.3)
let elapsed = Date().timeIntervalSince(started)
expectEqual(timedOut.exitCode, -2, "timeout exit code")
expect(timedOut.output.contains("timed out"), "timeout message")
expect(elapsed < 3, "timeout enforced (took \(String(format: "%.2f", elapsed))s)")

// Intel-only binaries must still surface the Rosetta hint (EBADARCH).
let intelOnly = "/Users/Shared/DBngin/mysql/5.7.23/bin/mysqld"
if FileManager.default.fileExists(atPath: intelOnly) {
    let result = Command.run(intelOnly, ["--version"], timeout: 10)
    expect(!result.ok, "Intel-only binary cannot spawn")
    expect(result.output.contains("Bad CPU type"), "Rosetta hint survives: \(result.trimmed)")
}

// MARK: Kernel process table

// KERN_PROCARGS2 layout: argc, executable path, null padding, then argv.
var procArgs: [UInt8] = [2, 0, 0, 0]
procArgs += Array("/opt/db/bin/postgres".utf8) + [0, 0, 0]
procArgs += Array("/opt/db/bin/postgres".utf8) + [0]
procArgs += Array("-D".utf8) + [0]
procArgs += Array("PATH=/usr/bin".utf8) + [0]
expectEqual(ProcessTable.decodeArgv(procArgs), ["/opt/db/bin/postgres", "-D"],
            "procargs2 argv decoded")

let truncated: [UInt8] = [3, 0, 0, 0] + Array("/bin/x".utf8) + [0, 0] + Array("only".utf8) + [0]
expectEqual(ProcessTable.decodeArgv(truncated)?.count, 1, "truncated argv returns what exists")
expectEqual(ProcessTable.decodeArgv([0, 0, 0, 0]), nil, "zero argc rejected")
expectEqual(ProcessTable.decodeArgv([1, 2]), nil, "short buffer rejected")
expect(ProcessTable.binaryNames.contains("redis-server"), "redis is a tracked binary")
expect(ProcessTable.databaseCommandLines() != nil,
       "libproc reads the process table on this machine")

// A zombie vanishing between listallpids and pidpath must not break the snapshot.
expect(ProcessTable.databaseCommandLines() != nil,
       "second call stays stable (races handled)")

// The combined scan must distinguish the running test binary from an absent
// executable while finding both names in a single pass.
let testExecutable = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent
let processNames = ProcessSnapshot.runningExecutables([testExecutable, "devbox-definitely-absent-binary"])
expect(processNames.contains(testExecutable), "combined scan finds the current process")
expect(!processNames.contains("devbox-definitely-absent-binary"), "combined scan excludes absent processes")

// Detached spawn (the MariaDB path) must start the child and log its output.
let detachedMarker = NSTemporaryDirectory() + "devbox-detached-marker.txt"
let detachedLog = URL(fileURLWithPath: NSTemporaryDirectory() + "devbox-detached.log")
try? FileManager.default.removeItem(atPath: detachedMarker)
try? FileManager.default.removeItem(at: detachedLog)
let detached = Command.spawnDetached("/bin/echo", ["logged-output"], logURL: detachedLog)
expect(detached.ok, "detached spawn succeeds")
var logged = ""
for _ in 0..<100 {
    logged = (try? String(contentsOf: detachedLog, encoding: .utf8)) ?? ""
    if logged.contains("logged-output") { break }
    usleep(20_000)
}
expect(logged.contains("logged-output"), "detached output goes to the log: \(logged)")
expect(!Command.spawnDetached("/bin/not-a-binary", [], logURL: detachedLog).ok,
       "detached spawn reports a missing binary")
expect(!Command.spawnDetached("relative", [], logURL: detachedLog).ok,
       "detached spawn rejects a relative path")

// A stubborn child that traps SIGTERM must still be killed and must not hang us.
let stubborn = Date()
let trapped = Command.run("/bin/sh", ["-c", "trap '' TERM; sleep 30"], timeout: 0.4)
expectEqual(trapped.exitCode, -2, "trapped-SIGTERM timeout exit code")
expect(Date().timeIntervalSince(stubborn) < 12,
       "trapped-SIGTERM child did not hang the caller")

// MARK: Web server config generation

// A site conf must name the PHP socket of its pinned version, and a static
// site must not reference a PHP handler at all.
let webSettings = WebSettings(tld: "test", loopback: "127.0.0.1", httpPort: 80,
                              httpsPort: 443, paths: [], linked: [:],
                              defaultPHP: "8.5", phpPins: [:], secured: [])
expect(WebSettings.isValidSettings(tld: "test", loopback: "127.0.0.1",
                                   httpPort: 80, httpsPort: 443),
       "valid web settings accepted")
expect(!WebSettings.isValidSettings(tld: "../bad", loopback: "127.0.0.1",
                                    httpPort: 80, httpsPort: 443),
       "unsafe TLD rejected")
expect(!WebSettings.isValidSettings(tld: "test", loopback: "0.0.0.0",
                                    httpPort: 80, httpsPort: 443),
       "non-loopback listener rejected")
expect(!WebSettings.isValidSettings(tld: "test", loopback: "127.0.0.1",
                                    httpPort: 80, httpsPort: 80),
       "duplicate web ports rejected")

let fakePHP85 = PHPVersion(version: "8.5", cliPath: "/x/php85", fpmPath: "/x/php85-fpm",
                           iniPath: nil, source: .herd)
let fakePHP84 = PHPVersion(version: "8.4", cliPath: "/x/php84", fpmPath: "/x/php84-fpm",
                           iniPath: nil, source: .herd)

let laravelSite = Site(name: "shop", path: "/srv/shop", docroot: "/srv/shop/public",
                       framework: .laravel, phpVersion: "8.4", secured: false, tld: "test")
let laravelConf = NginxConfig.renderSite(laravelSite, settings: webSettings,
                                         phpVersions: [fakePHP85, fakePHP84])
expect(laravelConf != nil, "laravel site renders a config")
expect(laravelConf?.contains("fastcgi_pass \"unix:/x/php84.sock\"") == false,
       "socket path comes from the PHPVersion, not a hardcoded default")
expect(laravelConf?.contains("php84.sock") == true, "pinned PHP 8.4 socket is used")
expect(laravelConf?.contains("server_name shop.test www.shop.test *.shop.test") == true,
       "wildcard host is served")
expect(laravelConf?.contains("root \"/srv/shop/public\"") == true, "docroot is the public dir")

let staticSite = Site(name: "docs", path: "/srv/docs", docroot: "/srv/docs",
                      framework: .staticSite, phpVersion: "8.5", secured: false, tld: "test")
let staticConf = NginxConfig.renderSite(staticSite, settings: webSettings,
                                        phpVersions: [fakePHP85])
expect(staticConf?.contains("fastcgi_pass") == false, "static site has no PHP handler")

// A secured site keeps serving HTTP and adds a TLS server (HTTPS is additive).
let securedSite = Site(name: "secure", path: "/srv/secure", docroot: "/srv/secure/public",
                       framework: .laravel, phpVersion: "8.5", secured: true, tld: "test")
let securedConf = NginxConfig.renderSite(securedSite, settings: webSettings,
                                         phpVersions: [fakePHP85]) ?? ""
expect(!securedConf.contains("return 301"), "http is not redirected to https")
expect(securedConf.contains("listen 127.0.0.1:80;"), "secured site still serves http")
expect(securedConf.components(separatedBy: "root \"/srv/secure/public\";").count - 1 == 2, "both servers serve the docroot")
expect(securedConf.contains("listen 127.0.0.1:443 ssl"), "tls server listens on 443")
expect(securedConf.contains("ssl_certificate"), "tls server has a certificate")

// No PHP installed means a PHP site cannot be rendered at all.
expect(NginxConfig.renderSite(laravelSite, settings: webSettings, phpVersions: []) == nil,
       "PHP site without any PHP version renders nothing")

// Paths with spaces must be quoted or nginx rejects the whole config.
let spacedSite = Site(name: "spaced", path: "/Users/x/My Sites/app",
                      docroot: "/Users/x/My Sites/app/public",
                      framework: .laravel, phpVersion: "8.5", secured: false, tld: "test")
let spacedConf = NginxConfig.renderSite(spacedSite, settings: webSettings,
                                        phpVersions: [fakePHP85]) ?? ""
expect(spacedConf.contains("root \"/Users/x/My Sites/app/public\""),
       "docroot with spaces is quoted")
let escapedPath = NginxConfig.escape("/tmp/a\\b\"c")
expect(escapedPath.contains("\\\\b"), "backslashes are escaped in nginx paths")
expect(escapedPath.contains("\\\"c"), "quotes are escaped in nginx paths")

// MARK: Site discovery helpers

expectEqual(SiteManager.docroot(for: "/nonexistent/path"), "/nonexistent/path",
            "missing public/ falls back to the site root")
expectEqual(SiteManager.framework(at: "/nonexistent", docroot: "/nonexistent"), .staticSite,
            "an empty directory is a static site")

let projectFixtures = testRoot.appendingPathComponent("project-fixtures", isDirectory: true)
let nextFixture = projectFixtures.appendingPathComponent("next-app", isDirectory: true)
let viteFixture = projectFixtures.appendingPathComponent("vite-app", isDirectory: true)
let nodeFixture = projectFixtures.appendingPathComponent("node-app", isDirectory: true)
let phpFixture = projectFixtures.appendingPathComponent("php-app", isDirectory: true)
for directory in [nextFixture, viteFixture, nodeFixture, phpFixture] {
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}
try! """
{"scripts":{"dev":"next dev"},"dependencies":{"next":"15.0.0"}}
""".write(to: nextFixture.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
try! """
{"scripts":{"dev":"vite"},"devDependencies":{"vite":"6.0.0"}}
""".write(to: viteFixture.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
try! """
{"scripts":{"start":"node server.js"}}
""".write(to: nodeFixture.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
try! """
{"scripts":{"dev":"vite"},"devDependencies":{"vite":"6.0.0"}}
""".write(to: phpFixture.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
try! "<?php echo 'test';".write(to: phpFixture.appendingPathComponent("index.php"), atomically: true, encoding: .utf8)
expectEqual(SiteManager.framework(at: nextFixture.path, docroot: nextFixture.path), .next,
            "Next.js projects are not treated as static directories")
expectEqual(SiteManager.framework(at: viteFixture.path, docroot: viteFixture.path), .vite,
            "Vite projects are detected")
expectEqual(SiteManager.framework(at: nodeFixture.path, docroot: nodeFixture.path), .node,
            "Node.js start scripts are detected")
expectEqual(SiteManager.framework(at: phpFixture.path, docroot: phpFixture.path), .plain,
            "PHP projects retain their PHP handler when they use Vite")
expectEqual(NodeProject.detect(at: nextFixture.path)?.arguments(port: 43210),
            ["run", "dev", "--", "--hostname", "127.0.0.1", "--port", "43210"],
            "Next.js listens on the assigned loopback port")
expectEqual(NodeProject.detect(at: viteFixture.path)?.arguments(port: 43210),
            ["run", "dev", "--", "--host", "127.0.0.1", "--port", "43210", "--strictPort"],
            "Vite uses the assigned port instead of silently selecting another")

var projectSettings = WebSettings(httpPort: 18080, httpsPort: 18443)
expect(SiteManager.park(projectFixtures.path, settings: &projectSettings).ok,
       "a folder containing projects can be parked")
expect(SiteManager.all(projectSettings).contains(where: { $0.name == "next-app" && $0.framework == .next }),
       "a parked Next.js project is discovered")
let nextSite = SiteManager.all(projectSettings).first { $0.name == "next-app" }!
let stoppedNodeConf = NginxConfig.renderSite(nextSite, settings: projectSettings, phpVersions: []) ?? ""
expect(stoppedNodeConf.contains("return 503") && !stoppedNodeConf.contains("autoindex on")
       && !stoppedNodeConf.contains("root "),
       "a stopped Node project never exposes its source directory")
projectSettings.nodeProjects["next-app"] = NodeProjectRoute(path: nextFixture.path, port: 43210, instance: UUID().uuidString)
let runningNodeConf = NginxConfig.renderSite(nextSite, settings: projectSettings, phpVersions: []) ?? ""
expect(runningNodeConf.contains("proxy_pass http://127.0.0.1:43210;")
       && runningNodeConf.contains("proxy_set_header Upgrade $http_upgrade;"),
       "a running Node project is proxied with websocket support")
expect(runningNodeConf.contains("location ~ /(?:_next|__nextjs)")
       && runningNodeConf.contains("proxy_set_header Origin $devbox_next_origin;")
       && runningNodeConf.contains("proxy_set_header X-Forwarded-Host $devbox_forwarded_host;"),
       "Next.js dev endpoints receive the checked tunnel origin")
let tunnelOriginConfig = NginxConfig.render(projectSettings, sites: [nextSite], phpVersions: [])
expect(tunnelOriginConfig.contains("$http_x_forwarded_host|$http_origin")
       && tunnelOriginConfig.contains(#"trycloudflare[.]com)\|https://\1$"#)
       && tunnelOriginConfig.contains(#"~*^1\|same-origin\|"#)
       && tunnelOriginConfig.contains(#"~*^1\|\|websocket$"#),
       "tunnel origin rewriting requires the matching public host and browser request context")
let viteSite = SiteManager.all(projectSettings).first { $0.name == "vite-app" }!
projectSettings.nodeProjects["vite-app"] = NodeProjectRoute(path: viteFixture.path, port: 43211, instance: UUID().uuidString)
let viteNodeConf = NginxConfig.renderSite(viteSite, settings: projectSettings, phpVersions: []) ?? ""
expect(viteNodeConf.contains("proxy_set_header Host 127.0.0.1:43211;")
       && viteNodeConf.contains("proxy_set_header X-Forwarded-Host $host;"),
       "Vite receives an allowed local host while retaining the requested host")
let otherPathSite = Site(name: nextSite.name, path: "/tmp/other-project", docroot: "/tmp/other-project",
                         framework: .next, phpVersion: "", secured: false, tld: "test")
let replacedNodeConf = NginxConfig.renderSite(otherPathSite, settings: projectSettings, phpVersions: []) ?? ""
expect(replacedNodeConf.contains("return 503") && !replacedNodeConf.contains("proxy_pass"),
       "a route for another project path is never reused")
expect(SiteManager.unpark(projectFixtures.path, settings: &projectSettings).ok
       && SiteManager.all(projectSettings).isEmpty,
       "unparking removes the folder's sites")
expect(FileManager.default.fileExists(atPath: nextFixture.appendingPathComponent("package.json").path),
       "unparking preserves project files")
expect(SiteManager.link(name: "only-next", path: nextFixture.path, settings: &projectSettings).ok
       && SiteManager.all(projectSettings).map(\.name) == ["only-next"],
       "one project can be linked without parking its siblings")

try! """
const http = require('http');
http.createServer((request, response) => {
  response.writeHead(200, {'Content-Type': 'text/plain'});
  response.end('DevBox Node fixture');
}).listen(Number(process.env.PORT), '127.0.0.1');
""".write(to: nodeFixture.appendingPathComponent("server.js"), atomically: true, encoding: .utf8)
let priorWebSettings = try? Data(contentsOf: WebRuntime.settingsURL)
var nodeRunSettings = WebSettings(httpPort: 18080, httpsPort: 18443, dnsEnabled: false)
expect(SiteManager.link(name: "node-fixture", path: nodeFixture.path, settings: &nodeRunSettings).ok,
       "Node fixture can be linked")
expect(nodeRunSettings.save(), "Node fixture settings can be saved")
let runnableNode = SiteManager.all(nodeRunSettings).first { $0.name == "node-fixture" }!
let nodeTestHome = testRoot.appendingPathComponent("node-lifecycle-home", isDirectory: true)
try! FileManager.default.createDirectory(at: nodeTestHome, withIntermediateDirectories: true)
setenv("DEVBOX_HOME", nodeTestHome.path, 1)
expect(nodeRunSettings.save(), "Node lifecycle uses isolated settings")
var staleNodeSettings = nodeRunSettings
staleNodeSettings.nodeProjects["node-fixture"] =
    NodeProjectRoute(path: nodeFixture.path, port: 43212, instance: UUID().uuidString)
expect(staleNodeSettings.save(), "old Node route can be saved")
let staleCleanup = NodeProjectRunner.shared.discardUnmanagedRoutes()
expect(staleCleanup.ok, "routes left by a previous session are cleared: \(staleCleanup.message)")
expect(WebSettings.load().nodeProjects.isEmpty, "stale Node routes are not reused")
let nodeStart = NodeProjectRunner.shared.start(runnableNode)
let nodeLog = (try? String(contentsOf: WebRuntime.logDir.appendingPathComponent("node-node-fixture.log"), encoding: .utf8)) ?? ""
expect(nodeStart.ok, "Node project starts: \(nodeStart.message) \(nodeStart.ok ? "" : nodeLog)")
if nodeStart.ok, let route = WebSettings.load().nodeProjects[runnableNode.name] {
    expect(NodeProjectRunner.shared.isRunning(runnableNode), "runner tracks the project")
    expect(Doctor.tcpAccepting(host: "127.0.0.1", port: route.port), "Node project accepts connections")
    expect(!NodeProjectRunner.ownsListener(port: route.port, processGroup: getpgrp()),
           "a listener in another process group is not accepted as the project")
    expect(NodeProjectRunner.shared.discardUnmanagedRoutes().ok
           && WebSettings.load().nodeProjects[runnableNode.name] == route,
           "route cleanup preserves projects managed by this session")
    let response = Command.run("/usr/bin/curl", ["-fsS", "http://127.0.0.1:\(route.port)/"], timeout: 5)
    expectEqual(response.trimmed, "DevBox Node fixture", "Node project returns its application response")
    let nodeStop = NodeProjectRunner.shared.stop(runnableNode)
    expect(nodeStop.ok, "Node project stops: \(nodeStop.message)")
    expect(!Doctor.tcpAccepting(host: "127.0.0.1", port: route.port), "Node listener closes after stop")
    expect(WebSettings.load().nodeProjects[runnableNode.name] == nil, "stopped Node route is removed")
    let restarted = NodeProjectRunner.shared.start(runnableNode)
    expect(restarted.ok, "Node project can restart: \(restarted.message)")
    if restarted.ok, let restartedRoute = WebSettings.load().nodeProjects[runnableNode.name] {
        let listeners = Command.run("/usr/sbin/lsof",
                                    ["-nP", "-a", "-iTCP:\(restartedRoute.port)", "-sTCP:LISTEN", "-t"])
        if let listener = listeners.output.split(whereSeparator: \.isNewline).first.flatMap({ pid_t($0) }) {
            expect(Darwin.kill(listener, SIGTERM) == 0, "terminate the fixture's Node listener")
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline && (NodeProjectRunner.shared.isRunning(runnableNode)
                                        || WebSettings.load().nodeProjects[runnableNode.name] != nil) {
                usleep(100_000)
            }
            expect(!NodeProjectRunner.shared.isRunning(runnableNode), "exited project is no longer marked running")
            expect(WebSettings.load().nodeProjects[runnableNode.name] == nil, "exited project's route is removed")
        } else {
            expect(false, "find the restarted fixture's listener")
        }
    }
    _ = NodeProjectRunner.shared.stopAll()
} else {
    _ = NodeProjectRunner.shared.stopAll()
}
setenv("DEVBOX_HOME", testRoot.path, 1)
if let priorWebSettings {
    try! priorWebSettings.write(to: WebRuntime.settingsURL, options: .atomic)
} else {
    try? FileManager.default.removeItem(at: WebRuntime.settingsURL)
}

// MARK: dnsmasq config

let dnsConf = DNSConfig.render(webSettings)
expect(dnsConf.contains("address=/.test/127.0.0.1"), "dnsmasq answers *.test")
expect(dnsConf.contains("listen-address=127.0.0.1"), "dnsmasq binds loopback only")
expectEqual(DNSConfig.resolverPath(tld: "test"), "/etc/resolver/test", "resolver path")

// MARK: PHP version parsing

expectEqual(PHPManager.brewPHPVersion(opt: "/opt/homebrew/opt/php@8.3", formula: "php@8.3"),
            "8.3", "versioned brew formula")
expectEqual(fakePHP85.compact, "85", "compact version for socket names")
expectEqual(fakePHP85.socketPath.hasSuffix("php85.sock"), true, "socket name uses compact version")
let stalePHPSocket = FileManager.default.temporaryDirectory
    .appendingPathComponent("devbox-stale-php-socket-\(UUID().uuidString)")
try! Data("stale socket placeholder".utf8).write(to: stalePHPSocket)
expect(PHPManager.clearStaleSocket(at: stalePHPSocket.path).ok,
       "stale PHP socket file can be removed before start")
expect(!FileManager.default.fileExists(atPath: stalePHPSocket.path),
       "PHP startup does not mistake a stale socket path for readiness")

// MARK: Proxies

let proxyConf = NginxConfig.renderProxy("vite", port: 5173, settings: webSettings)
expect(proxyConf.contains("server_name vite.test www.vite.test"), "proxy server_name")
expect(proxyConf.contains("proxy_pass http://127.0.0.1:5173;"), "proxy upstream port")
expect(proxyConf.contains("proxy_set_header Upgrade $http_upgrade;"), "websocket upgrade enabled")
expect(proxyConf.contains("proxy_set_header Connection \"upgrade\";"), "websocket connection header")
expect(!proxyConf.contains("listen 127.0.0.1:443 ssl"), "unsecured proxy has no TLS block")

let securedProxySettings = WebSettings(tld: "test", loopback: "127.0.0.1", httpPort: 80,
                                       httpsPort: 443, paths: [], linked: [:],
                                       defaultPHP: "8.5", phpPins: [:], secured: ["vite"])
let securedProxyConf = NginxConfig.renderProxy("vite", port: 5173, settings: securedProxySettings)
expect(securedProxyConf.contains("listen 127.0.0.1:443 ssl"), "secured proxy gets a TLS server")
expect(!securedProxyConf.contains("return 301"), "secured proxy does not redirect http")
let proxyServers = securedProxyConf.components(separatedBy: "server {\n").dropFirst()
expect(proxyServers.count == 2 && proxyServers.allSatisfy {
    $0.contains("proxy_pass http://127.0.0.1:5173;")
}, "both proxy servers forward to the app")
var invalidStoredProxySettings = webSettings
invalidStoredProxySettings.proxies["bad\nname"] = 3000
expect(!NginxConfig.write(invalidStoredProxySettings, sites: [], phpVersions: [fakePHP85]).ok,
       "invalid persisted proxy names rejected before config generation")

var proxySettings = WebSettings()
expect(!ProxyManager.add(name: "bad name!", port: 3000, settings: &proxySettings).ok,
       "invalid proxy name rejected")
expect(!ProxyManager.add(name: "vite", port: 0, settings: &proxySettings).ok,
       "proxy port 0 rejected")
expect(!ProxyManager.add(name: "vite", port: 70000, settings: &proxySettings).ok,
       "proxy port 70000 rejected")
expect(ProxyManager.add(name: "vite", port: 5173, settings: &proxySettings).ok,
       "valid proxy added")
expectEqual(proxySettings.proxies["vite"], 5173, "proxy port stored")
expect(!ProxyManager.add(name: "vite", port: 3000, settings: &proxySettings).ok,
       "duplicate proxy rejected")
expect(ProxyManager.remove(name: "vite", settings: &proxySettings).ok, "proxy removed")
expect(!ProxyManager.remove(name: "vite", settings: &proxySettings).ok,
       "removing a missing proxy fails")

// MARK: Aliases and isolate

var aliasSettings = WebSettings(defaultPHP: "8.5")
aliasSettings.linked["blog"] = "/tmp/devbox-test-blog"
expect(!SiteManager.alias(site: "missing", name: "x", settings: &aliasSettings).ok,
       "alias to a missing site rejected")
expect(!SiteManager.alias(site: "blog", name: "bad name!", settings: &aliasSettings).ok,
       "invalid alias name rejected")
expect(!SiteManager.alias(site: "blog", name: "blog", settings: &aliasSettings).ok,
       "alias identical to the site rejected")
expect(SiteManager.alias(site: "blog", name: "blog-84", settings: &aliasSettings).ok,
       "valid alias added")

let resolved = SiteManager.all(aliasSettings)
let aliasSite = resolved.first { $0.name == "blog-84" }
expect(aliasSite != nil, "alias appears as a site")
expectEqual(aliasSite?.path, "/tmp/devbox-test-blog", "alias shares the target path")
expectEqual(aliasSite?.framework, SiteManager.all(aliasSettings).first { $0.name == "blog" }?.framework,
            "alias shares the target framework")

aliasSettings.phpPins["blog-84"] = "8.4"
let pinnedAlias = SiteManager.all(aliasSettings).first { $0.name == "blog-84" }
expectEqual(pinnedAlias?.phpVersion, "8.4", "alias carries its own PHP pin")

// A dangling alias must not render a broken site.
aliasSettings.aliases["ghost"] = "not-a-site"
expect(!SiteManager.all(aliasSettings).contains { $0.name == "ghost" },
       "dangling alias is skipped")

expect(SiteManager.isolate(site: "blog", php: "8.4", settings: &aliasSettings).ok,
       "isolate creates the version alias")
expectEqual(aliasSettings.aliases["blog-84"], "blog", "isolate alias target")
expectEqual(aliasSettings.aliases["blog-84"], "blog", "isolate alias unchanged after isolate")
expectEqual(aliasSettings.phpPins["blog-84"], "8.4", "isolate pins the alias")
expect(!SiteManager.all(aliasSettings).contains { $0.name == "ghost" },
       "dangling alias still skipped")

expect(SiteManager.unalias(name: "blog-84", settings: &aliasSettings).ok, "unalias works")
expect(aliasSettings.phpPins["blog-84"] == nil, "unalias drops the pin")
expect(!SiteManager.unalias(name: "blog-84", settings: &aliasSettings).ok,
       "unalias of a missing alias fails")

// Unlinking a site must clean up aliases pointing at it.
expect(SiteManager.alias(site: "blog", name: "blog-alias", settings: &aliasSettings).ok,
       "alias for unlink test")
_ = SiteManager.unlink(name: "blog", settings: &aliasSettings)
expect(aliasSettings.aliases["blog-alias"] == nil, "unlink removes dependent aliases")

// pin() must reject orphan pins for names that serve nothing.
expect(!SiteManager.pin(name: "ghost", php: "8.5", settings: &aliasSettings).ok,
       "pinning an unknown name rejected")

// secure() must reject names that are neither a site nor a proxy.
expect(!SiteManager.secure(name: "no-such-thing", on: true, settings: &aliasSettings).ok,
       "securing an unknown name rejected")

// MARK: Settings backward compatibility

// A webserver.json written before proxies/aliases existed must still decode.
let legacyJSON = """
{"defaultPHP":"8.5","dnsEnabled":true,"httpPort":8080,"httpsPort":8443,"linked":{},
"loopback":"127.0.0.1","paths":["/tmp/x"],"phpPins":{},"secured":["x"],"tld":"test"}
"""
let legacy = try! JSONDecoder().decode(WebSettings.self, from: Data(legacyJSON.utf8))
expectEqual(legacy.proxies, [:], "legacy settings decode with empty proxies")
expectEqual(legacy.aliases, [:], "legacy settings decode with empty aliases")
expectEqual(legacy.nodeProjects, [:], "legacy settings decode without Node routes")
expectEqual(legacy.httpPort, 8080, "legacy settings keep their ports")

var roundtrip = WebSettings()
roundtrip.proxies["vite"] = 5173
roundtrip.aliases["blog-84"] = "blog"
let reencoded = try! JSONEncoder().encode(roundtrip)
let decoded = try! JSONDecoder().decode(WebSettings.self, from: reencoded)
expectEqual(decoded.proxies, ["vite": 5173], "proxies survive a roundtrip")
expectEqual(decoded.aliases, ["blog-84": "blog"], "aliases survive a roundtrip")

// MARK: PHP installer parsing

expectEqual(PHPInstaller.normalize("8.3"), "8.3", "dotted version passes through")
expectEqual(PHPInstaller.normalize("83"), "8.3", "compact version normalized")
expectEqual(PHPInstaller.normalize("8"), nil, "single number rejected")
expectEqual(PHPInstaller.normalize("x.y"), nil, "non-numeric rejected")
expectEqual(PHPInstaller.normalize(""), nil, "empty rejected")

// MARK: Node version parsing

expect(NodeManager.isVersion("22.20.0"), "full node version accepted")
expect(!NodeManager.isVersion("22"), "short node version rejected")
expect(!NodeManager.isVersion("22.x.0"), "non-numeric node version rejected")
expect(NodeManager.downloadURL(version: "22.20.0")
    .hasSuffix("/node-v22.20.0-darwin-\(NodeManager.currentArch).tar.gz"),
       "download URL matches the official dist layout")
expect(!NodeManager.currentArch.isEmpty, "architecture is resolved")

// MARK: Log tailing

let logPath = NSTemporaryDirectory() + "devbox-test.log"
let hundredLines = (1...100).map { "line \($0)" }.joined(separator: "\n") + "\n"
try! hundredLines.write(toFile: logPath, atomically: true, encoding: .utf8)
let tailed = LogTail.tail(path: logPath, lines: 10) ?? ""
expectEqual(tailed.split(separator: "\n").count, 10, "tail returns exactly N lines")
expect(tailed.hasSuffix("line 100"), "tail returns the last lines")
expectEqual(LogTail.tail(path: logPath, lines: 1), "line 100", "tail of one line")
expect(LogTail.tail(path: "/definitely/missing-devbox.log", lines: 10) == nil,
       "missing log returns nil")
try? FileManager.default.removeItem(atPath: logPath)

// MARK: Child environment building

// The builder copies the inherited environment and applies overrides without
// touching this process's own environment.
var env = Command.childEnvironment(with: ["PHPRC": "/tmp/devbox/php.ini"])
let entries = env.compactMap { $0.map { String(validatingUTF8: UnsafePointer($0)) } ?? nil }
expect(entries.contains("PHPRC=/tmp/devbox/php.ini"), "override is present")
expect(entries.contains { $0.hasPrefix("PATH=") }, "inherited PATH survives")
expect(entries.contains { $0.hasPrefix("HOME=") }, "inherited HOME survives")
env.forEach { if let pointer = $0 { free(pointer) } }
expect(ProcessInfo.processInfo.environment["PHPRC"] == nil,
       "this process's environment is untouched")

env = Command.childEnvironment(with: ["HOME": "/Users/someone"])
let overridden = env.compactMap { $0.map { String(validatingUTF8: UnsafePointer($0)) } ?? nil }
    .filter { $0.hasPrefix("HOME=") }
expectEqual(overridden.count, 1, "override replaces the inherited value, not appends")
env.forEach { if let pointer = $0 { free(pointer) } }

// MARK: DevBox-owned PHP ini paths

expectEqual(PHPManager.phpIniPath(version: "8.5")
    .contains("/DevBox/config/php/8.5/php.ini"), true, "per-version ini lives in DevBox config")
expectEqual(PHPManager.phpCACertPath.contains("/DevBox/config/php/cacert.pem"), true,
            "CA bundle lives in DevBox config")

// A copied PHP build must receive a fully isolated ini environment. Herd's
// binaries otherwise re-add ~/Library/Application Support/Herd/config/php/XX
// after PHPRC is resolved, so removing Herd breaks an already-running pool.
let isolatedPHPProbe = testRoot.appendingPathComponent("fake-php85-fpm")
let isolatedPHP = PHPVersion(version: "8.5", cliPath: "/unused/php85",
                             fpmPath: isolatedPHPProbe.path,
                             iniPath: PHPManager.phpIniPath(version: "8.5"),
                             source: .devbox)
try! """
#!/bin/sh
printf 'PHPRC=%s\\n' "${PHPRC-<unset>}"
printf 'PHP_INI_SCAN_DIR=%s\\n' "${PHP_INI_SCAN_DIR-<unset>}"
printf 'HERD_PHP_85_INI_SCAN_DIR=%s\\n' "${HERD_PHP_85_INI_SCAN_DIR-<unset>}"
""".write(to: isolatedPHPProbe, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755],
                                       ofItemAtPath: isolatedPHPProbe.path)
expect(PHPManager.writeDefaultIni(isolatedPHP).ok, "standalone PHP ini fixture writes")
try? FileManager.default.removeItem(atPath: isolatedPHP.logPath)
_ = PHPManager.startDetached(isolatedPHP)
let isolatedLaunchLog = (try? String(contentsOfFile: isolatedPHP.logPath, encoding: .utf8)) ?? ""
expect(isolatedLaunchLog.contains("PHPRC=\(PHPManager.phpIniPath(version: "8.5"))\n"),
       "copied PHP loads DevBox's ini")
expect(isolatedLaunchLog.contains("PHP_INI_SCAN_DIR=\n"),
       "copied PHP disables the standard additional ini scan")
expect(isolatedLaunchLog.contains("HERD_PHP_85_INI_SCAN_DIR=\n"),
       "copied PHP disables Herd's version-specific ini scan")

// MARK: Hardening regressions

// nginx workers and php-fpm share a uid, so other staff users need no access.
let poolError = PHPManager.writePoolConfig(fakePHP85, user: "muhamad")
expect(poolError == nil, "pool config renders: \(poolError ?? "ok")")
if let pool = try? String(contentsOfFile: fakePHP85.poolConfPath, encoding: .utf8) {
    expect(pool.contains("listen.mode = 0600"), "php pool socket is owner-only")
    expect(!pool.contains("0777"), "php pool is no longer world-writable")
    expect(pool.contains("pm = ondemand"), "php pool spawns workers on demand")
    expect(pool.contains("pm.process_idle_timeout = 10s"), "idle php workers exit after 10s")
    expect(pool.contains("pm.max_requests = 500"), "php workers recycle after 500 requests")
    expect(pool.contains("request_terminate_timeout_track_finished = yes"),
           "the request limit also covers work after fastcgi_finish_request")
    expect(!pool.contains("pm.start_servers"), "ondemand pool has no spare-server settings")
} else {
    expect(false, "pool conf readable after write")
}

let renderedMain = NginxConfig.render(webSettings, sites: [], phpVersions: [fakePHP85])
expect(renderedMain.contains("open_file_cache_valid 2s;"), "open_file_cache revalidates every 2s")
expect(renderedMain.contains("fastcgi_buffer_size 32k;"), "fastcgi header buffer is 32k")
expect(renderedMain.contains("fastcgi_buffers 16 16k;"), "fastcgi buffers are 16x16k")
expect(renderedMain.contains("gzip_comp_level 1;"), "gzip uses the cheapest level")
expect(!renderedMain.contains("ssl_session_cache"), "ssl_session_cache is not duplicated in http")
let tls = NginxConfig.tlsBlock("demo.test")
expect(tls.contains("ssl_session_cache shared:SSL:2m;") && tls.contains("ssl_session_timeout 1h;"),
       "tls servers cache sessions")
let fwdProxy = NginxConfig.renderProxy("vite", port: 5173, settings: webSettings)
expect(fwdProxy.contains("proxy_set_header X-Forwarded-Host $devbox_forwarded_host;")
       && fwdProxy.contains("proxy_set_header X-Forwarded-Port $devbox_forwarded_port;")
       && tunnelOriginConfig.contains("default $host;")
       && tunnelOriginConfig.contains("default $server_port;"),
       "proxies preserve local host and port unless the tunnel origin is verified")

// Static site confs enable directory listing (Herd parity); PHP sites never do.
let listingConf = NginxConfig.renderSite(staticSite, settings: webSettings,
                                         phpVersions: [fakePHP85]) ?? ""
expect(listingConf.contains("autoindex on;"), "static sites list directories like Herd")
expect(!laravelConf!.contains("autoindex on;"), "php sites never list directories")
expect(NginxConfig.render(webSettings, sites: [], phpVersions: [fakePHP85])
    .contains("open_file_cache"), "nginx open_file_cache is enabled")

let configWrite = NginxConfig.write(webSettings, sites: [staticSite], phpVersions: [fakePHP85])
expect(configWrite.ok, "complete nginx config tree writes successfully: \(configWrite.message)")

// HTTPS always listens: unsecured names redirect back to HTTP via a fallback cert.
let fallbackHost = TLSManager.fallbackHost(tld: "test")
expect(TLSManager.hasCertificate(for: fallbackHost), "fallback certificate is created on config write")
let defaultConfPath = WebRuntime.nginxSitesDir.appendingPathComponent(NginxConfig.defaultConfName).path
let defaultConf = (try? String(contentsOfFile: defaultConfPath, encoding: .utf8)) ?? ""
expect(defaultConf.contains("listen 127.0.0.1:443 ssl default_server;"), "default https server exists")
expect(defaultConf.contains("return 301 http://$host$request_uri;"), "default https server redirects to http")
let redirectConf = NginxConfig.renderSite(laravelSite, settings: webSettings, phpVersions: [fakePHP85]) ?? ""
expect(redirectConf.contains("listen 127.0.0.1:443 ssl;"), "unsecured site still listens on https")
expect(redirectConf.contains("return 301 http://$host$request_uri;"), "unsecured https redirects to http")
expect(redirectConf.contains("\(fallbackHost).crt"), "redirect uses the fallback certificate")
expect(!redirectConf.contains("Strict-Transport-Security"), "no HSTS is ever sent")
expect(redirectConf.components(separatedBy: "fastcgi_pass").count - 1 == 1, "redirect server does not run PHP")
let redirectProxy = NginxConfig.renderProxy("vite", port: 5173, settings: webSettings)
expect(redirectProxy.contains("return 301 http://$host$request_uri;"), "unsecured proxy https redirects")
let alternatePorts = WebSettings(httpPort: 8080, httpsPort: 8443)
let alternateProxy = NginxConfig.renderProxy("vite", port: 5173, settings: alternatePorts)
expect(alternateProxy.contains("return 301 http://$host:8080$request_uri;"), "redirect uses custom HTTP port")
let securedAfter = NginxConfig.renderSite(securedSite, settings: webSettings, phpVersions: [fakePHP85]) ?? ""
expect(!securedAfter.contains("return 301"), "secured site serves https, not a redirect")
if case .success(let staged) = NginxConfigSanitizer.sanitize(redirectConf, isMain: false, context: NginxStagingContext(
    userConfigDir: WebRuntime.configDir.path, rootConfigDir: "/tmp/devbox-root-config",
    rootLogDir: "/tmp/devbox-root-log", rootRunDir: "/tmp/devbox-root-run", runAsUser: "nobody",
    http2Directive: false)) {
    expect(staged.contains("return 301"), "daemon sanitizer accepts redirect servers")
} else { expect(false, "daemon sanitizer accepts redirect servers") }

// Vite: certificate links in the Valet layout + config snippet.
let valetHome = testRoot.appendingPathComponent("valet", isDirectory: true)
setenv("DEVBOX_VALET_HOME", valetHome.path, 1)
expect(TLSManager.issue(for: "vitesite.test").ok, "issue site certificate for vite test")
expect(ViteSupport.publish(host: "vitesite.test", tld: "test").ok, "vite certificate published")
let valetCrt = valetHome.appendingPathComponent("Certificates/vitesite.test.crt").path
expect(ViteSupport.isOurLink(valetCrt), "valet cert is a DevBox symlink")
expect(FileManager.default.fileExists(atPath: valetHome.appendingPathComponent("config.json").path),
       "valet config.json with tld exists for detectTls")
let foreignKey = valetHome.appendingPathComponent("Certificates/other.test.key").path
try! Data("foreign".utf8).write(to: URL(fileURLWithPath: foreignKey))
ViteSupport.unpublish(host: "other.test")
expect(FileManager.default.fileExists(atPath: foreignKey), "non-DevBox valet files are never removed")
ViteSupport.unpublish(host: "vitesite.test")
expect(!FileManager.default.fileExists(atPath: valetCrt), "unsecure removes DevBox vite links")
let snippet = ViteSupport.snippet(host: "vitesite.test", secured: true)
expect(snippet.contains("https://vitesite.test") && snippet.contains("vitesite.test.key")
       && snippet.contains("hmr: { host: 'vitesite.test' }"), "vite snippet has https, cors and hmr")
let blockedSiteDir = WebRuntime.nginxSitesDir
try? FileManager.default.removeItem(at: blockedSiteDir)
try! Data("not a directory".utf8).write(to: blockedSiteDir)
let failedConfigWrite = NginxConfig.write(webSettings, sites: [staticSite], phpVersions: [fakePHP85])
expect(!failedConfigWrite.ok, "nginx config write failures are surfaced")
try? FileManager.default.removeItem(at: blockedSiteDir)
try! FileManager.default.createDirectory(at: blockedSiteDir, withIntermediateDirectories: true)

let cachedDNS = DNSConfig.render(webSettings)
expect(cachedDNS.contains("cache-size=1000"), "dnsmasq caches constant answers")
expect(cachedDNS.contains("local-ttl=60"), "dnsmasq answers keep a local TTL")

// Unparkable directory names must be skipped before they can break nginx -t.
expect(SiteManager.isServeableName("my-app"), "normal site name serveable")
expect(!SiteManager.isServeableName("my site"), "space in name rejected")
expect(!SiteManager.isServeableName("-leading-dash"), "leading dash rejected")
expect(!SiteManager.isServeableName(""), "empty name rejected")
expect(SiteManager.isServeableName("a.b-c_d"), "dots, dashes, underscores allowed")

// MARK: FastCGI protocol encoding

let beginRecord = FastCGIStatus.record(type: 1, content: Data([1, 0, 0, 0, 0, 0, 0, 0]))
expect(beginRecord[0] == 1, "fcgi version byte")
expect(beginRecord[1] == 1, "fcgi type byte")
expect(beginRecord[2] == 0 && beginRecord[3] == 1, "request id 1 big-endian")
expect(beginRecord[4] == 0 && beginRecord[5] == 8, "content length 8 big-endian")

let shortPair = FastCGIStatus.nameValue("GET", "x")
expect(shortPair.count == 2 + 1 + 1 + 2, "short name-value uses 1-byte lengths")
expectEqual([UInt8](shortPair.prefix(2)), [3, 1], "short lengths raw")

let longName = String(repeating: "k", count: 200)
let longPair = FastCGIStatus.nameValue(longName, "v")
expect(longPair[0] & 0x80 != 0, "long length uses the 4-byte high-bit form")
expectEqual(Int(longPair[1]) << 16 | Int(longPair[2]) << 8 | Int(longPair[3]), 200,
           "long length value survives encoding")

let statusJSON = """
{"pool":"devbox","process manager":"dynamic","idle processes":1,
"active processes":2,"total processes":3,"max children reached":0,
"listen queue":4,"listen queue len":511,"accepted conn":100,"slow requests":7}
"""
if let metrics = FastCGIStatus.parse(Data(statusJSON.utf8)) {
    expectEqual(metrics.pool, "devbox", "pool parsed")
    expectEqual(metrics.idleProcesses, 1, "idle parsed")
    expectEqual(metrics.activeProcesses, 2, "active parsed")
    expectEqual(metrics.listenQueue, 4, "listen queue parsed")
    expectEqual(metrics.listenQueueMax, 511, "queue len parsed")
    expectEqual(metrics.acceptedConnections, 100, "accepted parsed")
    expectEqual(metrics.slowRequests, 7, "slow parsed")
    expect(!metrics.maxChildrenReached, "max children flag parsed")
    expect(!metrics.listenQueueFull, "queue not full")
} else {
    expect(false, "fpm status JSON parses")
}

let hitLimit = FastCGIStatus.parse(Data(
    #"{"pool":"p","active processes":5,"max children reached":1,"listen queue":511,"listen queue len":511}"#.utf8))
expect(hitLimit?.maxChildrenReached == true, "max-children-reached parsed")
expect(hitLimit?.listenQueueFull == true, "full queue detected")

expect(FastCGIStatus.parse(Data("{\"nope\":1}".utf8)) != nil, "missing keys parse defensively")
expect(FastCGIStatus.parse(Data("not json".utf8)) == nil, "garbage body rejected")

// MARK: Doctor probes

// TCP probe: a real listening socket must pass, a dead port must fail.
var probeServer = socket(AF_INET, SOCK_STREAM, 0)
expect(probeServer >= 0, "probe socket created")
var probeAddr = sockaddr_in()
probeAddr.sin_family = sa_family_t(AF_INET)
probeAddr.sin_port = in_port_t(59_731).bigEndian
probeAddr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
var reuse: Int32 = 1
setsockopt(probeServer, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
let bound = withUnsafePointer(to: &probeAddr) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(probeServer, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
listen(probeServer, 8)
expect(bound == 0, "probe listener bound")
expect(Doctor.tcpAccepting(host: "127.0.0.1", port: 59_731), "tcp probe sees a live listener")
expect(!Doctor.tcpAccepting(host: "127.0.0.1", port: 59_732), "tcp probe rejects a dead port")
close(probeServer)

// DNS probe: real answers pass, garbage names fail fast.
expect(DNSConfig.resolves(host: "localhost", timeout: 1), "macOS resolver finds localhost")
let failedLookupStart = Date()
expect(!DNSConfig.resolves(host: "definitely-not-a-real-host.invalid", timeout: 0.4),
       "macOS resolver rejects a reserved invalid host")
expect(Date().timeIntervalSince(failedLookupStart) < 1.5,
       "failed DNS lookups stay within the caller's time budget")

// MARK: nginx binary management

expect(NginxManager.isNewer("1.27.4", than: "1.25.5"), "newer patch+minor detected")
expect(NginxManager.isNewer("1.26.0", than: "1.25.5"), "newer minor detected")
expect(!NginxManager.isNewer("1.25.5", than: "1.25.5"), "same version not newer")
expect(!NginxManager.isNewer("1.24.0", than: "1.25.5"), "older rejected")
expect(NginxManager.isNewer("2.0", than: "1.99.99"), "short version compares numerically")
expectEqual(NginxManager.version(of: "/definitely/missing/nginx"), "unknown",
            "missing binary reports unknown version")

// MARK: Live fpm probe

// Exercises the real client against the local pool socket when one exists —
// this is the same code path `devboxctl php status` uses.
let fpmSocket = WebRuntime.runDir.appendingPathComponent("php85.sock").path
if FileManager.default.fileExists(atPath: fpmSocket) {
    expect(FastCGIStatus.ping(socketPath: fpmSocket), "ping live fpm pool")
    let liveMetrics = FastCGIStatus.query(socketPath: fpmSocket)
    expect(liveMetrics != nil, "query live fpm status")
    if let liveMetrics {
        expect(liveMetrics.totalProcesses > 0, "live fpm reports workers")
    }
}

// Exercise the real Redis lifecycle using an isolated port and data directory.
// This catches loss of a value across DevBox stop/start, not just config text.
if let redis = SharedRoot.discover().first(where: { $0.kind == .redis }),
   FileManager.default.isExecutableFile(atPath: redis.binDir.appendingPathComponent("redis-cli").path) {
    let reserve = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    let result = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(reserve, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(reserve, $0, &addrLen) }
    }
    let port = Int(UInt16(bigEndian: addr.sin_port))
    close(reserve)
    expect(result == 0 && named == 0 && port > 0, "reserve isolated Redis port")
    if result == 0 && named == 0 && port > 0 {
        let dir = testRoot.appendingPathComponent("redis-data")
        let started = EngineProcess.start(kind: .redis, binDir: redis.binDir, dataDir: dir, port: port, name: "test")
        expect(started.ok, "start isolated Redis: \(started.message)")
        if started.ok {
            let cli = redis.binDir.appendingPathComponent("redis-cli").path
            let prefix = ["-h", "127.0.0.1", "-p", "\(port)"]
            var ready = false
            for _ in 0..<50 {
                if Command.run(cli, prefix + ["ping"], timeout: 1).trimmed == "PONG" { ready = true; break }
                usleep(100_000)
            }
            expect(ready, "isolated Redis is ready")
            // A different server could claim the ephemeral port between bind
            // and startup. Never write to or stop it unless its data dir is ours.
            let redisDir = ready
                ? Command.run(cli, prefix + ["--raw", "config", "get", "dir"], timeout: 2).trimmed
                : ""
            func canonicalPath(_ path: String) -> String? {
                guard let resolved = realpath(path, nil) else { return nil }
                defer { free(resolved) }
                return String(cString: resolved)
            }
            let actualDir = redisDir.split(separator: "\n").last.map(String.init) ?? ""
            let expectedDir = canonicalPath(dir.path)
            let ownsServer = expectedDir != nil && canonicalPath(actualDir) == expectedDir
            expect(!ready || ownsServer, "Redis listener belongs to the isolated test directory (got \(redisDir), expected \(dir.resolvingSymlinksInPath().path))")
            if ready && ownsServer {
                expect(Command.run(cli, prefix + ["set", "devbox-persistence", "preserved"], timeout: 2).ok,
                       "write isolated Redis value")
                let stopped = EngineProcess.stop(kind: .redis, binDir: redis.binDir, dataDir: dir, port: port, name: "test")
                expect(stopped.ok, "stop isolated Redis: \(stopped.message)")
                let restarted = EngineProcess.start(kind: .redis, binDir: redis.binDir, dataDir: dir, port: port, name: "test")
                expect(restarted.ok, "restart isolated Redis: \(restarted.message)")
                if restarted.ok {
                    var value = ""
                    for _ in 0..<50 {
                        let get = Command.run(cli, prefix + ["get", "devbox-persistence"], timeout: 1)
                        if get.ok { value = get.trimmed; break }
                        usleep(100_000)
                    }
                    expectEqual(value, "preserved", "Redis retains data across DevBox restart")
                    _ = EngineProcess.stop(kind: .redis, binDir: redis.binDir, dataDir: dir, port: port, name: "test")
                }
            }
        }
    }
} else {
    print("SKIP Redis persistence: no local Redis engine")
}

// A command that closes both output streams must still obey its deadline.
let quietStart = Date()
let quietChild = Command.run("/bin/sh", ["-c", "exec 1>&- 2>&-; sleep 3"], timeout: 0.2)
expectEqual(quietChild.exitCode, -2, "closed output still times out")
expect(Date().timeIntervalSince(quietStart) < 2, "closed output cannot bypass timeout")

// MARK: Startup preferences, package installs, and quit ordering

expect(!ServicePreferences.load().startOnOpen, "service startup defaults to opt-out")
expect(ServiceOrchestrator.startDefaults(ServicePreferences()).ok,
       "disabled startup does not start or require a web service")
var startupPreferences = ServicePreferences()
startupPreferences.startOnOpen = true
startupPreferences.phpVersions = ["8.4"]
startupPreferences.databaseIDs = ["devbox-test-id"]
expect(startupPreferences.save().ok, "persist explicit startup selections")
expectEqual(ServicePreferences.load(), startupPreferences, "startup selections round trip")
let preferencesURL = Store.root.appendingPathComponent("services.json")
let goodPreferences = try! Data(contentsOf: preferencesURL)
try! Data("bad JSON".utf8).write(to: preferencesURL)
expect(!startupPreferences.save().ok, "corrupt startup preferences cannot be overwritten")
try! goodPreferences.write(to: preferencesURL)

try! Data(#"{"startOnOpen":true,"nginx":true,"dns":false,"phpVersions":["8.4"],"databaseIDs":[],"brewPHPVersions":[]}"#.utf8)
    .write(to: preferencesURL)
let olderPreferences = ServicePreferences.load()
expect(olderPreferences.startOnOpen && olderPreferences.nginx && olderPreferences.phpVersions == ["8.4"]
       && olderPreferences.localServiceIDs.isEmpty, "preferences saved before local services existed are kept")
expect(olderPreferences.save().ok, "older preferences can be saved again")
try! goodPreferences.write(to: preferencesURL)

// MARK: Service catalog

expectEqual(Set(ServiceCatalog.offers.map(\.id)).count, ServiceCatalog.offers.count, "catalog ids are unique")
for case .database(let kind) in ServiceCatalog.offers.map(\.kind) {
    for version in ServiceCatalog.offer(kind.rawValue)!.versions {
        expect(EngineInstaller.catalog.contains(EngineVersion(kind: kind, version: version)),
               "\(kind.rawValue) \(version) can be downloaded")
    }
}
expect(!ServiceCatalog.engineVersions(.mysql, appleSilicon: false).contains { $0.hasSuffix("_arm64") },
       "Intel Macs are not offered an Apple silicon build")
expectEqual(ServiceCatalog.displayVersion("9.5.0_arm64"), "9.5.0", "archive suffix is hidden")
expectEqual(ServiceCatalog.availableName("mysql", taken: []), "mysql", "first instance uses the plain name")
expectEqual(ServiceCatalog.availableName("mysql", taken: ["MySQL", "mysql-2"]), "mysql-3", "taken names are skipped")
expectEqual(ServiceCatalog.availablePort(from: 3306, reserved: [3306, 3308], inUse: { $0 == 3307 }), 3309,
            "reserved and busy ports are skipped")
expect(ServiceCatalog.availablePort(from: 3306, reserved: [], inUse: { _ in true }) == nil, "no free port is reported")
expect(LocalServices.all.allSatisfy { service in service.ports.allSatisfy { service.endpoint.contains("\($0)") } },
       "every local service shows all of its ports")
expect(!ServiceCatalog.install(ServiceCatalog.offer("php")!, version: "8.4;rm").ok, "unlisted versions are refused")
let catalogState = ServiceCatalog.State(installed: ["php": ["8.4"], "mysql": ["8.4.2"], "mailpit": []], homebrew: true)
expect(catalogState.isInstalled(ServiceCatalog.offer("php")!, version: "8.4"), "an installed PHP version is marked")
expect(!catalogState.isInstalled(ServiceCatalog.offer("php")!, version: "8.3"), "another PHP version can be added")
expect(!catalogState.isInstalled(ServiceCatalog.offer("mysql")!, version: "8.4.2"), "a second MySQL can be added")
expect(catalogState.isInstalled(ServiceCatalog.offer("mailpit")!, version: nil), "an added service is marked")
expectEqual(NodeManager.parseReleases(Data(#"[{"version":"v27.0.0-alpha.0","lts":false},{"version":"v26.15.1","lts":"Kr"}]"#.utf8)),
            [AvailableVersion("26.15.1", note: "LTS Kr")], "releases are read, pre-releases skipped, LTS marked")
expect(NodeManager.parseReleases(Data("<html>".utf8)).isEmpty, "a bad release list is refused")
for service in LocalServices.all {
    let arguments = service.arguments(service.markerPath, service.dataDir.path)
    expect(arguments.contains(service.markerPath), "\(service.id) can be recognised by its data path")
    expect(!arguments.contains { $0.contains("0.0.0.0") } && arguments.contains { $0.contains("127.0.0.1") },
           "\(service.id) listens on loopback only")
}
expect(LocalServices.added().isEmpty, "nothing is added by default")

for invalid in ["8..4", ".8.4", "8.4.", "8.4/../../", "8.4;touch", "８.４"] {
    expect(PHPInstaller.normalize(invalid) == nil, "reject malformed PHP version \(invalid)")
}
for name in ["php@8.4", "postgresql@17", "mysql@8.4", "mariadb", "redis", "nginx"] {
    expect(RuntimeInstaller.isAllowedPackage(name), "allow runtime package \(name)")
}
for name in ["--force", "evil/tap/php", "mysql;rm", "../nginx", "php@8..4"] {
    expect(!RuntimeInstaller.isAllowedPackage(name), "reject package argument \(name)")
}

let fakeBrewBin = testBrewRoot.appendingPathComponent("bin")
let fakeBrewPHP = testBrewRoot.appendingPathComponent("opt/php@8.4")
let fakeOwnPHP = WebRuntime.runtimeDir.appendingPathComponent("php")
for directory in [fakeBrewBin, fakeBrewPHP.appendingPathComponent("bin"),
                  fakeBrewPHP.appendingPathComponent("sbin"), fakeOwnPHP] {
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}
for executable in [fakeBrewPHP.appendingPathComponent("bin/php"),
                   fakeBrewPHP.appendingPathComponent("sbin/php-fpm"),
                   fakeOwnPHP.appendingPathComponent("php84"), fakeOwnPHP.appendingPathComponent("php84-fpm")] {
    try! "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
}
let fakeBrew = fakeBrewBin.appendingPathComponent("brew")
let brewFixture = """
#!/bin/sh
if [ "$1" = search ]; then
    echo 'php@8.4 mysql@8.4 postgresql@17 redis nginx --bad evil/tap/php'
    exit 0
fi
case "$2" in
    php@8.4) echo "$1 $2" >> "$DEVBOX_HOME/brew-invocations"; exit 0 ;;
    *) echo 'simulated download failure' >&2; exit 1 ;;
esac

"""
try! brewFixture.write(to: fakeBrew, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBrew.path)
expectEqual(PHPManager.installed().first { $0.version == "8.4" }?.source, .devbox,
            "migrated PHP remains selected until explicitly installed or updated")
let phpInstalled = PHPInstaller.install("8.4")
expect(phpInstalled.ok, "install PHP alongside migrated copy: \(phpInstalled.message)")
expectEqual(PHPManager.installed().first { $0.version == "8.4" }?.source, .brew,
            "newly installed PHP is selected over migrated copy")
expect(PHPInstaller.update("8.4").ok, "PHP update resolves installed versioned formula")
let brewInvocations = (try? String(contentsOf: Store.root.appendingPathComponent("brew-invocations"))) ?? ""
expect(brewInvocations.contains("install php@8.4") && brewInvocations.contains("upgrade php@8.4"),
       "install and update use the correct PHP formula")
expect(!PHPInstaller.install("8.9").ok, "PHP install propagates a package manager failure")
let listedPackages = RuntimeInstaller.availablePackages()
expectEqual(Set(listedPackages.packages), Set(["php@8.4", "mysql@8.4", "postgresql@17", "redis", "nginx"]),
            "version discovery filters untrusted output into supported packages")

// MARK: Runtimes

do {
    let fm = FileManager.default
    func script(_ path: String, _ body: String) {
        try! fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }
    let log = testRoot.path + "/mise-calls", mise = testRoot.path + "/fake-mise"
    func calls() -> [String] {
        defer { try? fm.removeItem(atPath: log) }
        return ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    script(mise, """
    shift 2
    echo "${MISE_OFFLINE:-0} $*" >> "\(log)"
    case "$1" in
      ls) echo 'mise WARN  a newer version is available'
          echo '{'
          echo '"node":[{"version":"24.24.0","install_path":"/m/24","installed":true,"active":false},'
          echo '{"version":"26.15.1","requested_version":"latest","source":{"path":"/c"},"installed":true,"active":true}],'
          echo '"go":[{"version":"1.24.13","requested_version":"1.24.13","source":{"path":"/c"},"installed":true,"active":true}],'
          echo '"python":[{"version":"3.12","requested_version":"3.12","source":{"path":"/c"},"installed":false,"active":false}]}' ;;
      ls-remote) printf '3.12.1\\n3.13.0\\npypy3.10-7.3\\n' ;;
      install) echo 'mise ERROR no such version' >&2; exit 1 ;;
    esac
    """)
    let realCandidates = MiseManager.candidates
    defer { MiseManager.candidates = realCandidates }

    MiseManager.candidates = { [] }
    expectEqual(RuntimeManager.offers().first?.manager, .node, "without mise, Node.js comes from DevBox")
    MiseManager.candidates = { [mise] }
    expectEqual(RuntimeManager.offers().first?.manager, .mise, "with mise, Node.js goes through mise")

    let tools = RuntimeManager.inventory().filter { $0.manager == .mise }
    expect(calls().first?.hasPrefix("1 ls --json") == true, "listing works offline")
    expectEqual(tools.map(\.name), ["Go", "Node.js", "Python"], "tools are read past mise's warnings")
    let node = tools[1], go = tools[0], python = tools[2]
    expectEqual(node.versions.map(\.id), ["26.15.1", "24.24.0"], "versions are newest first")
    expectEqual(node.current?.id, "26.15.1", "the global version is the default")
    expect(node.canUpdate && !go.canUpdate, "a pinned version is not offered an update")
    expect(python.versions.isEmpty && !python.canSwitch, "a configured but missing version is not shown as installed")

    expect(RuntimeManager.use(node, version: "24.24.0").ok, "switches a mise default")
    expectEqual(calls().last, "1 use -g -y -q node@24.24.0", "switching is global and offline")
    expect(!RuntimeManager.remove(node, version: "26.15.1").ok, "the default stays while another version is installed")
    expect(!calls().contains { $0.contains("uninstall") }, "a refused removal never reaches mise")
    expect(RuntimeManager.remove(node, version: "24.24.0").ok, "removes another version")
    expect(calls().contains("1 uninstall -y -q node@24.24.0"), "removes exactly one version")
    expect(RuntimeManager.remove(go, version: "1.24.13").ok, "removes the only version")
    expectEqual(Array(calls().suffix(2)), ["1 unuse -g -y -q --no-prune go", "1 uninstall -y -q go@1.24.13"],
                "the only version also leaves mise's config")
    script(mise + "-ok", "shift 2; echo \"${MISE_OFFLINE:-0} $*\" >> '\(log)'")
    MiseManager.candidates = { [mise + "-ok"] }
    expect(RuntimeManager.install(node, version: "22.20.0", makeDefault: true).ok, "installs and selects a version")
    expectEqual(calls(), ["0 install -y -q node@22.20.0", "1 use -g -y -q node@22.20.0"],
                "only the download itself goes online")
    MiseManager.candidates = { [mise] }
    let failed = RuntimeManager.install(node, version: "99.0.0", makeDefault: false)
    expect(!failed.ok && failed.message.contains("no such version"), "mise's reason is reported")
    expect(!RuntimeManager.install(node, version: "--force", makeDefault: true).ok, "a version cannot be an option")
    expect(!RuntimeManager.install(node, version: "1 2", makeDefault: true).ok, "a version cannot hold spaces")
    _ = calls()
    expectEqual(try? RuntimeManager.available(python).get().map(\.version), ["3.13.0", "3.12.1", "pypy3.10-7.3"],
                "releases come before alternative builds")

    script(mise, "printf 'mise ERROR sh failed\\nmise ERROR Failed to install core:node@latest: sh exited with non-zero status: exit code 1\\n' >&2; exit 1")
    let postinstall = MiseManager.update("node")
    expect(!postinstall.ok && postinstall.message.contains("postinstall") && postinstall.message.contains("corepack"),
           "a failing postinstall command is explained")
    script(mise, "echo 'mise ERROR error parsing config file' >&2; exit 1")
    expect(RuntimeManager.inventory().contains { $0.name == "mise" && $0.source.contains("error parsing config file") },
           "an unreadable mise config is reported, not hidden")

    let installs = testRoot.path + "/mise-installs"
    script(installs + "/node/24.24.0/bin/node", "exit 0")
    try! fm.createSymbolicLink(atPath: installs + "/node/24", withDestinationPath: "24.24.0")
    expectEqual(MiseManager.nodeBuilds(root: installs).map(\.version), ["24.24.0"], "projects can use mise's Node builds")

    // Homebrew languages and services
    let brew = testBrewRoot.path
    for (formula, requested) in [("openjdk@17", true), ("python@3.13", false)] {
        try! fm.createDirectory(atPath: "\(brew)/Cellar/\(formula)/17.0.1", withIntermediateDirectories: true)
        try! fm.createDirectory(atPath: "\(brew)/opt/\(formula)", withIntermediateDirectories: true)
        try! "{\"installed_on_request\":\(requested)}".write(toFile: "\(brew)/opt/\(formula)/INSTALL_RECEIPT.json",
                                                             atomically: true, encoding: .utf8)
    }
    let formulas = RuntimeManager.inventory().filter { if case .formula = $0.manager { return true }; return false }
    expectEqual(formulas.map(\.key), ["openjdk@17"], "a dependency is not listed as the user's own")

    for formula in ["devbox-test-service", "nginx", "postgresql@17", "devbox-test-tool"] {
        try! fm.createDirectory(atPath: "\(brew)/Cellar/\(formula)/1.0", withIntermediateDirectories: true)
        try! fm.createDirectory(atPath: "\(brew)/opt/\(formula)", withIntermediateDirectories: true)
        if formula != "devbox-test-tool" {
            fm.createFile(atPath: "\(brew)/opt/\(formula)/homebrew.mxcl.\(formula).plist", contents: nil)
        }
    }
    expectEqual(BrewServices.formulas(), ["devbox-test-service"], "only services without their own page are listed")
    expect(!BrewServices.set("../evil", running: true).ok, "unknown services are refused")
    try! fm.removeItem(atPath: "\(brew)/Cellar/nginx")
    try! fm.removeItem(atPath: "\(brew)/Cellar/postgresql@17")

    // Updates
    expect(UpdateChecker.isNewer("1.31.11", than: "1.31.9"), "versions compare by number")
    expect(UpdateChecker.isNewer("3.2.6_2", than: "3.2.6_1") && UpdateChecker.isNewer("3.2.6_1", than: "3.2.6"),
           "a Homebrew rebuild counts as newer")
    expect(!UpdateChecker.isNewer("1.31.9", than: "1.31.9_1") && !UpdateChecker.isNewer("3.5.10", than: "3.6.3"),
           "an older version is never an update")
    expect(!UpdateChecker.isNewer("temurin-22", than: "temurin-21"), "versions without an order are not announced")
    expectEqual(UpdateChecker.parseFormula(#"{"versions":{"stable":"1.2.3"},"revision":2}"#), "1.2.3_2", "reads a formula")
    expectEqual(UpdateChecker.parseFormula("<html>"), nil, "ignores an error page")
    expectEqual(UpdateChecker.parsePHPFormula("class PhpAT85\n  url \"https://www.php.net/distributions/php-8.5.14.tar.xz\"\n  revision 1\n"),
                "8.5.14_1", "reads the PHP tap")
    expectEqual(UpdateChecker.split("{\n}\nM 200\n\nM 404\nx\nM 200\n", marker: "M", count: 4), ["{\n}", nil, "x", nil],
                "a failed address does not shift the others")
    expect(UpdateChecker.isUpdatableEngine("postgresql@17") && UpdateChecker.isUpdatableEngine("redis")
           && !UpdateChecker.isUpdatableEngine("mysql"), "an engine update never crosses a major version")

    try! fm.createDirectory(atPath: "\(brew)/Cellar/go/1.24.0", withIntermediateDirectories: true)
    try! #"{"installed_on_request":true,"source":{"tap":"homebrew/core"}}"#
        .write(toFile: "\(brew)/Cellar/go/1.24.0/INSTALL_RECEIPT.json", atomically: true, encoding: .utf8)
    try! fm.createSymbolicLink(atPath: "\(brew)/opt/go", withDestinationPath: "../Cellar/go/1.24.0")
    script(mise, """
    shift 2
    echo "${MISE_OFFLINE:-0} $*" >> "\(log)"
    case "$1" in
      ls) echo '{"node":[{"version":"22.1.0","requested_version":"22","source":{"path":"/c"},"installed":true,"active":true}],'
          echo '"bun":[{"version":"1.3.8","requested_version":"1.3.8","source":{"path":"/c"},"installed":true,"active":true}]}' ;;
      latest) echo 22.9.0 ;;
    esac
    """)
    let realFetch = UpdateChecker.fetch, realReleases = NodeManager.releases
    NodeManager.releases = { [] }
    defer { UpdateChecker.fetch = realFetch; NodeManager.releases = realReleases; UpdateChecker.forget(); try? fm.removeItem(at: UpdateChecker.file) }
    UpdateChecker.forget()
    var asked: [String] = []
    UpdateChecker.fetch = { urls in
        asked = urls
        return urls.map { $0.hasSuffix("/go.json") ? #"{"versions":{"stable":"1.25.0"},"revision":0}"# : nil }
    }
    func brewGo() -> RuntimeTool { RuntimeManager.inventory().first { $0.id == "brew:go" }! }
    func miseTool(_ key: String) -> RuntimeTool { RuntimeManager.inventory().first { $0.id == "mise:\(key)" }! }
    expect(UpdateChecker.isDue, "a first check is due")
    expect(UpdateChecker.updates(for: RuntimeManager.inventory()).isEmpty, "nothing is announced before a check")
    _ = calls()
    expect(UpdateChecker.check().ok, "checks for updates")
    expect(asked.contains("https://formulae.brew.sh/api/formula/go.json"), "asks Homebrew about installed formulas")
    expect(!asked.contains { $0.contains("openjdk") }, "a formula from an unknown tap is not asked about")
    expect(calls().filter { $0.contains("latest") } == ["0 latest -q node@22"], "a pinned mise version is not looked up")
    expectEqual(UpdateChecker.update(for: brewGo()), "1.25.0", "a newer formula is announced")
    expectEqual(UpdateChecker.update(for: miseTool("node")), "22.9.0", "a newer version in mise's range is announced")
    expectEqual(UpdateChecker.update(for: miseTool("bun")), nil, "a pinned version has no update")
    expect(!UpdateChecker.isDue, "the next check waits a day")
    UpdateChecker.forget()
    expect(!UpdateChecker.isDue, "a restart does not check again")
    expectEqual(UpdateChecker.update(for: brewGo()), "1.25.0", "answers survive a restart")

    UpdateChecker.fetch = { $0.map { _ in nil } }
    script(mise, "shift 2; [ \"$1\" = ls ] && echo '{}' || exit 1")
    expect(!UpdateChecker.check().ok, "a check without a connection fails")
    expectEqual(UpdateChecker.update(for: brewGo()), "1.25.0", "and keeps the last answers")
    try! fm.removeItem(atPath: "\(brew)/opt/go")
    try! fm.createDirectory(atPath: "\(brew)/Cellar/go/1.25.0", withIntermediateDirectories: true)
    try! fm.copyItem(atPath: "\(brew)/Cellar/go/1.24.0/INSTALL_RECEIPT.json", toPath: "\(brew)/Cellar/go/1.25.0/INSTALL_RECEIPT.json")
    try! fm.createSymbolicLink(atPath: "\(brew)/opt/go", withDestinationPath: "../Cellar/go/1.25.0")
    expectEqual(UpdateChecker.update(for: brewGo()), nil, "an installed update is no longer announced")
    try! "not json".write(to: UpdateChecker.file, atomically: true, encoding: .utf8)
    UpdateChecker.forget()
    expect(UpdateChecker.isDue && UpdateChecker.update(for: brewGo()) == nil, "a damaged file only causes a new check")

    NodeManager.releases = { [.init("24.1.0"), .init("22.9.0", note: "LTS Jod"), .init("22.8.0", note: "LTS Jod")] }
    expectEqual(NodeManager.newest(inMajorOf: "22.1.0"), "22.9.0", "Node.js updates stay in their major version")

    let nginxStub = testRoot.path + "/nginx-stub"
    script(nginxStub, "echo x >> '\(log)'; echo 'nginx version: nginx/1.2.3' >&2")
    _ = calls()
    expect(NginxManager.version(of: nginxStub) == "1.2.3" && NginxManager.version(of: nginxStub) == "1.2.3" && calls().count == 1,
           "an unchanged nginx is asked for its version once")
    script(nginxStub, "echo 'nginx version: nginx/1.2.40' >&2")
    expectEqual(NginxManager.version(of: nginxStub), "1.2.40", "a replaced nginx is asked again")

    // Engines in use stay
    let engineRoot = SharedRoot.ownURL.appendingPathComponent("redis/6.6.6")
    script(engineRoot.path + "/bin/redis-server", "exit 0")
    let instance = ServiceInstance(id: UUID(), name: "keeps-engine", engine: EngineVersion(kind: .redis, version: "6.6.6"),
                                   port: 6399, dataDir: testRoot.appendingPathComponent("keeps-engine"))
    expect(Store.save([instance]), "save an instance that uses the engine")
    let redis = RuntimeManager.inventory().first { $0.manager == .engine(.redis) }
    expect(redis.flatMap { RuntimeManager.removalBlocker($0, version: "6.6.6") }?.contains("keeps-engine") == true,
           "an engine used by a database cannot be removed")
    expect(Store.remove(id: instance.id), "remove the instance again")
    expect(redis.map { RuntimeManager.removalBlocker($0, version: "6.6.6") } == .some(nil), "an unused engine can be removed")
    try! fm.removeItem(at: engineRoot)
}

let fakeMySQLBin = testBrewRoot.appendingPathComponent("opt/mysql@8.4/bin")
let fakeMySQLCellar = testBrewRoot.appendingPathComponent("Cellar/mysql@8.4/8.4.10")
for directory in [fakeMySQLBin, fakeMySQLCellar] {
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}
let fakeMysqld = fakeMySQLBin.appendingPathComponent("mysqld")
try! "#!/bin/sh\nexit 0\n".write(to: fakeMysqld, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeMysqld.path)
let discoveredBrewEngine = SharedRoot.discover().first { $0.kind == .mysql && $0.version == "8.4.10" }
expect(discoveredBrewEngine != nil, "installed SQL versions appear in engine discovery")
expectEqual(discoveredBrewEngine?.binDir.path, fakeMySQLBin.path, "SQL version selection resolves the correct binary directory")
let brewCountBefore = BrewReader.read().count
let fakeRedisCellar = testBrewRoot.appendingPathComponent("Cellar/redis/7.2.0")
try? FileManager.default.createDirectory(at: fakeRedisCellar, withIntermediateDirectories: true)
expectEqual(BrewReader.read().count, brewCountBefore + 1, "brew cache drops when the Cellar changes")
expectEqual(BrewReader.read().count, brewCountBefore + 1, "cached brew read is stable")
try? FileManager.default.removeItem(at: testBrewRoot.appendingPathComponent("Cellar/redis"))
expectEqual(BrewReader.read().count, brewCountBefore, "brew cache drops when a formula is removed")
expect(BrewReader.mtimeFingerprint(["/nonexistent"]) == "-", "missing dir fingerprint is stable")
let portConf = testRoot.appendingPathComponent("port-test.conf").path
let portPattern = #"^\s*port\s+(\d+)"#
try? "port 6380\n".write(toFile: portConf, atomically: true, encoding: .utf8)
expectEqual(BrewReader.readPort(from: portConf, pattern: portPattern), 6380, "valid config port is read")
try? "port 999999\n".write(toFile: portConf, atomically: true, encoding: .utf8)
expect(BrewReader.readPort(from: portConf, pattern: portPattern) == nil, "out-of-range config port is rejected")
try? "port 99999999999999999999999\n".write(toFile: portConf, atomically: true, encoding: .utf8)
expect(BrewReader.readPort(from: portConf, pattern: portPattern) == nil, "overflowing config port is rejected")
try? "port 0\n".write(toFile: portConf, atomically: true, encoding: .utf8)
expect(BrewReader.readPort(from: portConf, pattern: portPattern) == nil, "port 0 is rejected")

let ownRedisBin = SharedRoot.ownURL.appendingPathComponent("redis/9.9.9/bin")
expect(!SharedRoot.discover().contains(EngineVersion(kind: .redis, version: "9.9.9")), "fake engine absent before install")
try? FileManager.default.createDirectory(at: ownRedisBin, withIntermediateDirectories: true)
FileManager.default.createFile(atPath: ownRedisBin.appendingPathComponent("redis-server").path,
                               contents: Data(), attributes: [.posixPermissions: 0o755])
// The binary lands inside an existing version dir: bump <kind>/ like a real rename-install does.
_ = utimes(SharedRoot.ownURL.appendingPathComponent("redis").path, nil)
expect(SharedRoot.discover().contains(EngineVersion(kind: .redis, version: "9.9.9")), "discover cache drops after an engine install")
expect(SharedRoot.discover().contains(EngineVersion(kind: .redis, version: "9.9.9")), "cached discover is stable")
try? FileManager.default.removeItem(at: SharedRoot.ownURL.appendingPathComponent("redis/9.9.9"))
expect(!SharedRoot.discover().contains(EngineVersion(kind: .redis, version: "9.9.9")), "discover cache drops after an engine removal")

let operationGate = DispatchSemaphore(value: 0)
let shutdownComplete = DispatchSemaphore(value: 0)
let operationLogLock = NSLock()
var operationLog: [String] = []
expect(ServiceOperations.enqueue {
    operationGate.wait()
    operationLogLock.lock(); operationLog.append("start finished"); operationLogLock.unlock()
}, "service operation accepted before quit")
ServiceOperations.shutdown {
    operationLogLock.lock(); operationLog.append("stop all"); operationLogLock.unlock()
    shutdownComplete.signal()
}
expect(!ServiceOperations.enqueue { }, "quit rejects new service starts")
operationGate.signal()
expect(shutdownComplete.wait(timeout: .now() + 5) == .success, "quit drains in-flight operations")
operationLogLock.lock()
expectEqual(operationLog, ["start finished", "stop all"], "shutdown runs after the last queued operation")
operationLogLock.unlock()
ServiceOperations.resume()

runSocketChecks { expect($0, $1) }

// MARK: Backoff

expectEqual(Backoff.nextInterval(0.02, max: 0.25), 0.04, "backoff doubles")
expectEqual(Backoff.nextInterval(0.2, max: 0.25), 0.25, "backoff is capped")
var backoffCalls = 0
expect(Backoff.wait(timeout: 1) { backoffCalls += 1; return backoffCalls >= 3 }, "backoff returns true once condition holds")
let backoffStart = Date()
expect(!Backoff.wait(timeout: 0.3) { false }, "backoff times out")
expect(Date().timeIntervalSince(backoffStart) >= 0.29, "backoff honors full timeout")

// MARK: Daemon hardening (root config staging, validation)

expect(DaemonValidation.isValidTLD("test"), "tld test ok")
expect(DaemonValidation.isValidTLD("my-dev1"), "tld with dash/digit ok")
expect(!DaemonValidation.isValidTLD("1test"), "tld leading digit rejected")
expect(!DaemonValidation.isValidTLD("Test"), "tld uppercase rejected")
expect(!DaemonValidation.isValidTLD("te/st"), "tld slash rejected")
expect(!DaemonValidation.isValidTLD("test\n"), "tld newline rejected")
expect(!DaemonValidation.isValidTLD(""), "empty tld rejected")
expect(!DaemonValidation.isValidTLD(String(repeating: "a", count: 64)), "64-char tld rejected")
expect(DaemonValidation.isLoopbackIPv4("127.0.0.1"), "loopback ok")
expect(!DaemonValidation.isLoopbackIPv4("10.0.0.1"), "non-loopback rejected")
expect(!DaemonValidation.isLoopbackIPv4("127.0.0.256"), "octet > 255 rejected")
expect(!DaemonValidation.isLoopbackIPv4("127.0.0.01"), "leading zero rejected")
expect(!DaemonValidation.isLoopbackIPv4("127.0.0.1\nconf-file=/x"), "injected newline rejected")
expect(DaemonValidation.renderDNSMasq(tld: "bad tld", loopback: "127.0.0.1", logPath: "/l") == nil,
       "dnsmasq render refuses invalid tld")
let dnsRendered = DaemonValidation.renderDNSMasq(tld: "test", loopback: "127.0.0.1", logPath: "/var/l.log") ?? ""
expect(dnsRendered.contains("address=/.test/127.0.0.1"), "dnsmasq render has address")
expect(dnsRendered.contains("user=nobody") && !dnsRendered.contains("conf-file"), "dnsmasq drops privileges, no conf-file")

expect(SiteManager.isServeableName("blog-84"), "alias name serveable")
expect(!SiteManager.isServeableName("evil;}"), "alias with nginx metachars rejected")
var badAliasSettings = WebSettings(defaultPHP: "8.5")
badAliasSettings.linked["blog"] = "/tmp/devbox-test-blog"
badAliasSettings.aliases["x;} server {"] = "blog"
expect(!SiteManager.all(badAliasSettings).contains { $0.name.contains(";") }, "invalid alias never becomes a site")

let stageCtx = NginxStagingContext(userConfigDir: "/u/config", rootConfigDir: "/r/root-config",
                                   rootLogDir: "/r/log", rootRunDir: "/r/run", runAsUser: "alice")
func sanitized(_ text: String, main: Bool = false, ctx: NginxStagingContext = stageCtx) -> String? {
    if case .success(let out) = NginxConfigSanitizer.sanitize(text, isMain: main, context: ctx) { return out }
    return nil
}
expect(sanitized("load_module /tmp/evil.so;", main: true) == nil, "load_module rejected")
expect(sanitized("server { content_by_lua_block { os.execute('x') } }") == nil, "lua rejected")
expect(sanitized("perl_modules /tmp;", main: true) == nil, "perl rejected")
expect(sanitized("user root;") == nil, "user outside main rejected")
expect(sanitized("ssl_engine /tmp/evil;", main: true) == nil, "ssl_engine rejected")
expect(sanitized("server { ssl_certificate_key engine:/tmp/evil:x; }") == nil, "engine key rejected")
expect(sanitized("proxy_ssl_key_log /etc/x;") == nil, "key log rejected")
let cacheOut = sanitized("proxy_cache_path /etc keys_zone=a:1m;") ?? ""
expect(cacheOut.contains("/r/run/proxy_cache-") && !cacheOut.contains("/etc"), "cache path confined to the run dir")
expect(sanitized("include fastcgi_params;")?.contains("/r/root-config/fastcgi_params") == true,
       "relative include resolves inside the root copy")
expect(sanitized("include ../../etc/x;") == nil, "relative include traversal rejected")
do {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: realpath(testRoot.path, nil).map { p in defer { free(p) }; return String(cString: p) }!)
        .appendingPathComponent("staging", isDirectory: true)
    let user = base.appendingPathComponent("user").path, brew = base.appendingPathComponent("brew").path
    try! fm.createDirectory(atPath: user, withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: brew + "/servers", withIntermediateDirectories: true)
    func write(_ text: String, _ path: String) { try! text.write(toFile: path, atomically: true, encoding: .utf8) }
    let ctx = NginxStagingContext(userConfigDir: user, rootConfigDir: base.path + "/root", rootLogDir: "/r/log",
                                  rootRunDir: "/r/run", runAsUser: "alice", allowedIncludeDirs: [brew])
    write("http { include \(brew)/mime.types; include \(brew)/servers/*; }", user + "/nginx.conf")
    write("types { text/html html; }", brew + "/mime.types")
    write("include \(brew)/nested.conf;", brew + "/servers/a.conf")
    write("gzip on;", brew + "/nested.conf")
    expectEqual(NginxConfigSanitizer.stage(context: ctx), nil, "external includes are staged")
    let staged = base.path + "/root/external" + brew
    let main = (try? String(contentsOfFile: base.path + "/root/nginx.conf", encoding: .utf8)) ?? ""
    expect(main.contains("\"\(staged)/mime.types\"") && main.contains("\"\(staged)/servers/*\""),
           "external includes point at the root-owned copy")
    expect(fm.fileExists(atPath: staged + "/nested.conf"), "nested external include is copied")
    write("load_module /tmp/evil.so;", brew + "/nested.conf")
    expect(NginxConfigSanitizer.stage(context: ctx)?.contains("load_module") == true,
           "load_module in a nested external include is rejected")
    expect(fm.fileExists(atPath: staged + "/nested.conf"), "a rejected tree keeps the previous copy")
    try! fm.removeItem(atPath: brew + "/nested.conf")
    expect(NginxConfigSanitizer.stage(context: ctx) != nil, "missing external include is reported")
    try! fm.createSymbolicLink(atPath: brew + "/nested.conf", withDestinationPath: "/etc/hosts")
    expect(NginxConfigSanitizer.stage(context: ctx) != nil, "symlinked external include is rejected")
}
expect(sanitized("include /etc/sudoers;") == nil, "include outside tree rejected")
expect(sanitized("include /u/config/../../etc/x;") == nil, "include traversal rejected")
let mainOut = sanitized("user root wheel;\nworker_processes 1;\nevents { worker_connections 64; }\nhttp { include /u/config/nginx/*.conf; error_log /u/config/Log/x.log; }", main: true)
expect(mainOut != nil, "normal main config accepted")
expect(mainOut?.hasPrefix("user alice staff;") == true, "daemon forces its own user line")
expect(mainOut?.contains("root wheel") == false, "user's user directive dropped")
expect(mainOut?.contains("/r/root-config/nginx/*.conf") == true, "include remapped into root copy")
expect(mainOut?.contains("/r/log/x.log") == true, "logs redirected to root log dir")
expect(sanitized("server { listen 443 ssl; http2 on; ssl_certificate /u/certs/a.crt; root /u/Sites/a; }") != nil,
       "normal server block accepted")

expectEqual(NginxVersion.parse("nginx version: nginx/1.25.3") ?? [], [1, 25, 3], "nginx version parsed")
expect(NginxVersion.supportsHTTP2Directive([1, 25, 1]), "1.25.1 supports http2 on")
expect(!NginxVersion.supportsHTTP2Directive([1, 24, 0]), "1.24 needs listen http2")
var oldCtx = stageCtx; oldCtx.http2Directive = false
let oldOut = sanitized("server { listen 443 ssl; http2 on; }", ctx: oldCtx) ?? ""
expect(!oldOut.contains("http2 on") && oldOut.contains("listen 443 ssl http2;"), "old nginx gets listen ... ssl http2")
let newOut = sanitized("server { listen 443 ssl; http2 on; }") ?? ""
expect(newOut.contains("http2 on;") && !newOut.contains("ssl http2"), "new nginx keeps http2 on")

let gate = PendingGate(limit: 4)
expect((0..<4).allSatisfy { _ in gate.enter() }, "gate admits 4")
expect(!gate.enter(), "5th pending mutation is busy")
gate.leave()
expect(gate.enter(), "slot frees after leave")

expect(BinaryTrust.untrustedReason("/bin/ls") == nil, "system binary trusted")
expect(BinaryTrust.untrustedReason(NSTemporaryDirectory()) != nil, "user-writable path untrusted")

let nginxCandidates = RuntimeBinaries.daemonCandidates("nginx")
expectEqual(nginxCandidates.first, RootRuntime.binDir.appendingPathComponent("nginx").path,
            "root binDir copy is the first daemon candidate")
expect(nginxCandidates.contains("/opt/homebrew/bin/nginx"), "homebrew is a later candidate")
expectEqual(Set(nginxCandidates).count, nginxCandidates.count, "daemon candidates are unique")

let trustDir = testRoot.appendingPathComponent("trust", isDirectory: true)
try? FileManager.default.createDirectory(at: trustDir, withIntermediateDirectories: true)
let userExe = trustDir.appendingPathComponent("fake-nginx").path
FileManager.default.createFile(atPath: userExe, contents: Data("#!/bin/sh\n".utf8),
                               attributes: [.posixPermissions: 0o755])
let picked = BinaryTrust.firstTrusted(["/nonexistent/nginx", userExe, "/bin/ls"], name: "nginx")
expectEqual(picked.path, "/bin/ls", "firstTrusted skips an existing untrusted binary for a trusted one")
let refused = BinaryTrust.firstTrusted([userExe], name: "nginx")
expect(refused.path == nil && refused.error?.contains("refusing") == true, "only untrusted candidates are refused")
expect(BinaryTrust.firstTrusted(["/nonexistent/x"], name: "x").error == "x binary not found", "missing binary reported")
let cachedA = BinaryTrust.firstTrustedCached(["/bin/ls"], name: "ls")
let cachedB = BinaryTrust.firstTrustedCached(["/bin/ls"], name: "ls")
expect(cachedA.path == "/bin/ls" && cachedB.path == "/bin/ls", "cached trust lookup matches uncached")

let rotLog = trustDir.appendingPathComponent("r.log").path
expect(!LogRotation.rotateIfNeeded(rotLog, maxBytes: 10), "rotating an absent log is a no-op")
FileManager.default.createFile(atPath: rotLog, contents: Data("0123456789abcdef".utf8))
expect(!LogRotation.rotateIfNeeded(rotLog, maxBytes: 100), "small log not rotated")
expect(LogRotation.rotateIfNeeded(rotLog, maxBytes: 6), "large log rotated")
expectEqual((try? Data(contentsOf: URL(fileURLWithPath: rotLog)))?.count, 0, "rotated log truncated in place")
expectEqual(try? String(contentsOfFile: rotLog + ".1", encoding: .utf8), "abcdef", "backup keeps the tail")
let rotLink = trustDir.appendingPathComponent("link.log").path
try? FileManager.default.createSymbolicLink(atPath: rotLink, withDestinationPath: rotLog + ".1")
expect(!LogRotation.rotateIfNeeded(rotLink, maxBytes: 1), "symlinked log is never rotated")
expectEqual(try? String(contentsOfFile: rotLog + ".1", encoding: .utf8), "abcdef", "symlink target untouched")
expect(!LogRotation.isNewer(userExe, than: "/nonexistent"), "isNewer false when installed copy missing")
expect(LogRotation.isNewer(userExe, than: "/bin/ls"), "fresh source is newer than system binary")

let followLog = trustDir.appendingPathComponent("follow.log").path
FileManager.default.createFile(atPath: followLog, contents: Data("hello world\n".utf8))
if let followHandle = FileHandle(forReadingAtPath: followLog) {
    _ = try? followHandle.seekToEnd()
    expectEqual(LogTail.followAction(handle: followHandle, path: followLog), .keep, "follower at EOF keeps waiting")
    _ = truncate(followLog, 0)
    expectEqual(LogTail.followAction(handle: followHandle, path: followLog), .rewind, "truncated log rewinds follower")
    try? FileManager.default.removeItem(atPath: followLog)
    FileManager.default.createFile(atPath: followLog, contents: Data("new\n".utf8))
    expectEqual(LogTail.followAction(handle: followHandle, path: followLog), .reopen, "rotated log reopens follower")
    try? followHandle.close()
} else {
    expect(false, "follow test log opens")
}

// MARK: PHP terminal shims

do {
    let fm = FileManager.default
    let phpRoot = WebRuntime.runtimeDir.appendingPathComponent("php", isDirectory: true)
    try? fm.createDirectory(at: phpRoot, withIntermediateDirectories: true)
    for suffix in ["83", "84"] {
        for name in ["php\(suffix)", "php\(suffix)-fpm"] {
            let path = phpRoot.appendingPathComponent(name).path
            try? "#!/bin/sh\necho \"cli-\(suffix) $*\"\n".write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
        }
    }
    let available = ["8.4", "8.3"].map { v -> PHPVersion in let s = v.replacingOccurrences(of: ".", with: ""); return PHPVersion(version: v, cliPath: phpRoot.appendingPathComponent("php\(s)").path, fpmPath: phpRoot.appendingPathComponent("php\(s)-fpm").path, iniPath: nil, source: .devbox) }
    expectEqual(Set(available.map(\.version)), Set(["8.3", "8.4"]), "fake PHP builds discovered")

    let siteDir = testRoot.appendingPathComponent("cli-sites/pinned", isDirectory: true)
    let fileDir = testRoot.appendingPathComponent("cli-sites/versionfile/sub", isDirectory: true)
    let plainDir = testRoot.appendingPathComponent("cli-sites/plain", isDirectory: true)
    for dir in [siteDir.appendingPathComponent("nested"), fileDir, plainDir] {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try? "8.3.12\n".write(to: fileDir.deletingLastPathComponent().appendingPathComponent(".php-version"),
                          atomically: true, encoding: .utf8)
    var cliSettings = WebSettings(linked: ["pinned": siteDir.path], defaultPHP: "8.4", phpPins: ["pinned": "8.3"])

    let map = PHPManager.cliMap(settings: cliSettings, available: available)
    let resolvedSite = realpath(siteDir.path, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? siteDir.path
    let cli83 = available.first { $0.version == "8.3" }?.cliPath ?? ""
    let cli84 = available.first { $0.version == "8.4" }?.cliPath ?? ""
    expect(map.contains("\(resolvedSite)\t\(cli83)\n"), "map pins site dir to 8.3")
    expect(map.contains("v:8.4\t\(cli84)\n"), "map lists versions")
    expect(map.hasSuffix("default\t\(cli84)\n"), "map default line last")

    let synced = PHPManager.syncCLILinks(settings: cliSettings, available: available)
    expect(synced.ok, "sync PHP links: \(synced.message)")
    let bin = WebRuntime.binDir
    expectEqual(try? fm.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("php8.3").path), cli83, "versioned link")
    let shim = bin.appendingPathComponent("php").path
    expect(fm.isExecutableFile(atPath: shim), "php wrapper executable")

    func runShim(in dir: URL) -> String {
        Command.run("/bin/sh", ["-c", "cd \(PHPManager.shellQuote(dir.path)) && \(PHPManager.shellQuote(shim)) -v"]).trimmed
    }
    expectEqual(runShim(in: siteDir.appendingPathComponent("nested")), "cli-83 -v", "wrapper honours site pin")
    expectEqual(runShim(in: fileDir), "cli-83 -v", "wrapper honours .php-version")
    expectEqual(runShim(in: plainDir), "cli-84 -v", "wrapper falls back to default")

    cliSettings.defaultPHP = "8.3"
    expect(PHPManager.syncCLILinks(settings: cliSettings, available: available).ok, "re-sync updates links")
    expectEqual(runShim(in: plainDir), "cli-83 -v", "default change reaches wrapper")

    let mapText = { (try? String(contentsOf: PHPManager.cliMapURL, encoding: .utf8)) ?? "" }
    expect(mapText().contains("\(resolvedSite)\t\(cli83)\n"), "map file has pin")
    expect(SiteManager.pin(name: "pinned", php: "8.4", settings: &cliSettings).ok, "repin site")
    expect(PHPManager.syncCLILinks(settings: cliSettings, available: available).ok, "sync after repin")
    expect(mapText().contains("\(resolvedSite)\t\(cli84)\n"), "pin change updates php-cli.map")
    expect(SiteManager.pin(name: "pinned", php: nil, settings: &cliSettings).ok, "unpin site")
    expect(PHPManager.syncCLILinks(settings: cliSettings, available: available).ok, "sync after unpin")
    expect(!mapText().contains(resolvedSite), "unpin removes map entry")

    try? fm.removeItem(atPath: shim)
    try? "#!/bin/sh\necho mine\n".write(toFile: shim, atomically: true, encoding: .utf8)
    let refused = PHPManager.syncCLILinks(settings: cliSettings, available: available)
    expect(!refused.ok && refused.message.contains("refusing"), "foreign php file not overwritten")
    expectEqual(try? String(contentsOfFile: shim, encoding: .utf8), "#!/bin/sh\necho mine\n", "foreign file intact")
    expectEqual(try? fm.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("php8.3").path), cli83, "links untouched after refusal")
    try? fm.removeItem(atPath: shim)
    try? fm.removeItem(at: phpRoot)

    // Shell profile block
    let home = testRoot.appendingPathComponent("home", isDirectory: true).path
    try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    let zshrc = (home as NSString).appendingPathComponent(".zshrc")
    try? "alias ll='ls -l'".write(toFile: zshrc, atomically: true, encoding: .utf8)
    chmod(zshrc, 0o600)
    expect(ShellSetup.ensurePath(home: home).ok, "shell install")
    expect(ShellSetup.ensurePath(home: home).message.contains("already"), "shell install idempotent")
    let zText = (try? String(contentsOfFile: zshrc, encoding: .utf8)) ?? ""
    expectEqual(zText.components(separatedBy: ShellSetup.beginMarker).count, 2, "block inserted once")
    expect(zText.hasPrefix("alias ll='ls -l'\n"), "existing content preserved")
    let mode = (try? fm.attributesOfItem(atPath: zshrc)[.posixPermissions]) as? NSNumber
    expectEqual(mode?.intValue, 0o600, "profile mode preserved")
    expect(ShellSetup.status(home: home).allSatisfy(\.installed), "status reports installed")
    expect(!ShellSetup.profiles(home: home).contains { $0.hasSuffix(".bash_profile") }, "bash_profile only if present")
    expect(ShellSetup.remove(home: home).ok, "shell remove")
    expectEqual(try? String(contentsOfFile: zshrc, encoding: .utf8), "alias ll='ls -l'\n", "remove restores content")
    expect(ShellSetup.status(home: home).allSatisfy { !$0.installed }, "status reports removed")
}

// MARK: Instance rename

do {
    let fm = FileManager.default
    let previous = try? Data(contentsOf: Store.instancesURL())
    let idA = UUID(), idB = UUID()
    let dataA = testRoot.appendingPathComponent("Engines/redis-7.0/alpha").path
    // Legacy-format records (no extra fields) must still decode.
    let legacy = """
    [{"id":"\(idA.uuidString)","name":"alpha","engine":"redis-7.0","port":16379,"dataDir":"\(dataA)"},
     {"id":"\(idB.uuidString)","name":"beta","engine":"redis-7.0","port":16380,"dataDir":"/tmp/beta"}]
    """
    try! fm.createDirectory(at: Store.root, withIntermediateDirectories: true)
    try! legacy.write(to: Store.instancesURL(), atomically: true, encoding: .utf8)
    expectEqual(Store.loadStored().map(\.name), ["alpha", "beta"], "legacy instances.json decodes")

    let renamed = Store.rename(id: idA, to: "  dbngin-mysql82  ")
    expect(renamed.ok, "rename succeeds: \(renamed.message)")
    let afterA = Store.loadStored().first { $0.id == idA.uuidString }
    expectEqual(afterA?.name, "dbngin-mysql82", "rename trimmed and persisted")
    expectEqual(afterA?.dataDir, dataA, "rename keeps data dir")
    expectEqual(afterA?.port, 16379, "rename keeps port")
    expectEqual(afterA?.engine, "redis-7.0", "rename keeps engine")

    expect(!Store.rename(id: idA, to: "   ").ok, "empty rename rejected")
    expect(!Store.rename(id: idA, to: "BETA").ok, "case-insensitive duplicate rejected")
    expect(!Store.rename(id: idA, to: "bad name").ok, "unsafe rename rejected")
    expect(!Store.rename(id: idA, to: String(repeating: "a", count: 65)).ok, "overlong rename rejected")
    expect(!Store.rename(id: idA, to: "brewdb", reservedNames: ["BrewDB"]).ok, "external name rejected")
    expect(Store.rename(id: idA, to: "DBNGIN-mysql82").ok, "case-only change of own name allowed")
    expect(!Store.rename(id: UUID(), to: "ghost").ok, "unknown id rejected")
    expectEqual(Store.loadStored().first { $0.id == idB.uuidString }?.name, "beta", "other record untouched")

    if let previous { try? previous.write(to: Store.instancesURL()) } else { try? fm.removeItem(at: Store.instancesURL()) }
}

// MARK: Daemon stop escalation

do {
    let dns = StopPlan.steps(gentle: SIGTERM, timeout: 3)
    expectEqual(dns.map(\.signal), [SIGTERM, SIGKILL], "dnsmasq: TERM then KILL")
    expectEqual(dns.first?.wait, 3, "gentle wait honors timeout")
    let web = StopPlan.steps(gentle: SIGQUIT, timeout: 5)
    expectEqual(web.map(\.signal), [SIGQUIT, SIGKILL], "nginx: QUIT then KILL")
    expectEqual(StopPlan.steps(gentle: SIGKILL, timeout: 1).count, 1, "no double KILL")
    expectEqual(StopPlan.steps(gentle: SIGTERM, timeout: -1).first?.wait, 0, "negative timeout clamps")
}

// MARK: Root-safe install planning

do {
    let home = "/Users/alice"
    let devboxCopy = "/Users/alice/Library/Application Support/DevBox/runtime/dnsmasq"
    expectEqual(DaemonBinaryPlan.sourceCandidates("dnsmasq", home: home).first, devboxCopy,
                "user runtime copy is preferred")
    expect(!DaemonBinaryPlan.sourceCandidates("nginx", home: home).contains { $0.hasPrefix("/var/root") },
           "candidates never point at root's home")
    expectEqual(DaemonBinaryPlan.resolveSource("dnsmasq", home: home,
                                               isExecutable: { $0 == devboxCopy || $0 == "/opt/homebrew/bin/dnsmasq" }),
                devboxCopy, "resolves user copy before Homebrew")
    expectEqual(DaemonBinaryPlan.missing(home: home, isExecutable: { $0 == "/opt/homebrew/bin/nginx" }),
                ["dnsmasq"], "reports missing dnsmasq")
    expect(DaemonBinaryPlan.missingMessage(["dnsmasq"]).contains("brew install dnsmasq"), "actionable message")
    let now = Date()
    expect(DaemonBinaryPlan.needsRefresh(installed: nil, source: (10, now)), "missing root copy refreshes")
    expect(DaemonBinaryPlan.needsRefresh(installed: (10, now), source: (11, now)), "size mismatch refreshes")
    expect(!DaemonBinaryPlan.needsRefresh(installed: (10, now), source: (10, now)), "identical copy kept")
    expectEqual(UserHome.home(fromDevBoxRoot: "/Users/alice/Library/Application Support/DevBox/"), "/Users/alice")
    expectEqual(UserHome.home(fromDevBoxRoot: "/tmp/x"), nil)
    expect(!HelperGate.shouldAutostartWeb(helperAvailable: false, helperOutdated: false), "no helper: defer")
    expect(!HelperGate.shouldAutostartWeb(helperAvailable: true, helperOutdated: true), "outdated: defer")
    expect(HelperGate.shouldAutostartWeb(helperAvailable: true, helperOutdated: false), "current: start")
}

// MARK: Summary

try? FileManager.default.removeItem(at: testRoot.deletingLastPathComponent())

// Helper identity: content hash, not mtime.
expectEqual(HelperIdentity.digest(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 abc")
expectEqual(HelperIdentity.digest(of: Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "sha256 empty")
expect(!HelperIdentity.isOutdated(bundled: "x", installed: "x"), "same hash → up to date")
expect(HelperIdentity.isOutdated(bundled: "x", installed: "y"), "different hash → outdated")
expect(HelperIdentity.isOutdated(bundled: "x", installed: nil), "missing installed → outdated")
expect(!HelperIdentity.isOutdated(bundled: nil, installed: "y"), "dev run → not outdated")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("helperid-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
    try? Data("helper".utf8).write(to: a); try? Data("helper".utf8).write(to: b)
    try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: b.path)
    expect(!HelperIdentity.isOutdated(bundled: HelperIdentity.digest(atPath: a.path),
                                      installed: HelperIdentity.digest(atPath: b.path)),
           "identical copy with older mtime is up to date (no reinstall loop)")
    try? FileManager.default.removeItem(at: dir)
}
// Install gate: single-shot.
do {
    var gate = InstallGate()
    expect(gate.shouldAutoPresent(helperReady: false), "first auto-present allowed")
    expect(!gate.shouldAutoPresent(helperReady: false), "second auto-present blocked")
    var ready = InstallGate()
    expect(!ready.shouldAutoPresent(helperReady: true), "ready helper never auto-presents")
    expect(!gate.beginInstall(userInitiated: false), "automatic install never allowed")
    expect(gate.beginInstall(userInitiated: true), "click starts install")
    expect(!gate.beginInstall(userInitiated: true), "no concurrent install")
    gate.finish(ok: false, message: "boom")
    expectEqual(gate.lastFailure, "boom", "failure kept for display")
    expect(!gate.inFlight, "failure stops; nothing in flight")
    expect(gate.beginInstall(userInitiated: true), "explicit retry after failure allowed")
}

// MARK: Composer

do {
    let fm = FileManager.default
    let fakeBrew = testRoot.appendingPathComponent("composer-brew/bin/composer")
    ComposerManager.externalCandidates = { [fakeBrew.path] }
    try? fm.removeItem(at: ComposerManager.dir)
    expect(ComposerManager.status(runVersion: false).source == .none, "status none")
    expect(PHPManager.composerPhar() == nil, "no composer -> no shim target")

    let good = Data("<?php echo 'composer';".utf8)
    let goodSha = SHA256Hex(good)
    func fetcher(phar: Data, sha: String) -> ComposerManager.Fetcher {
        { url, dest in
            let body = url.lastPathComponent.hasSuffix(".sha256") ? Data("\(sha)  composer.phar\n".utf8) : phar
            return ((try? body.write(to: dest)) != nil) ? nil : "write failed"
        }
    }
    ComposerManager.fetcher = fetcher(phar: good, sha: goodSha)
    let ok = ComposerManager.install()
    expect(ok.ok, "composer install: \(ok.message)")
    expectEqual(fm.contents(atPath: ComposerManager.pharPath.path), good, "phar installed")
    let leftovers = ((try? fm.contentsOfDirectory(atPath: ComposerManager.dir.path)) ?? []).filter { $0.hasSuffix(".tmp") }
    expect(leftovers.isEmpty, "no temp files left after install")
    expect(ComposerManager.status(runVersion: false).source == .devbox, "status devbox")
    expectEqual(PHPManager.composerPhar(), ComposerManager.pharPath.path, "shim falls back to phar")

    ComposerManager.fetcher = fetcher(phar: Data("tampered".utf8), sha: goodSha)
    let bad = ComposerManager.update()
    expect(!bad.ok && bad.message.contains("mismatch"), "checksum mismatch rejected")
    expectEqual(fm.contents(atPath: ComposerManager.pharPath.path), good, "existing phar untouched on mismatch")
    let leftovers2 = ((try? fm.contentsOfDirectory(atPath: ComposerManager.dir.path)) ?? []).filter { $0.hasSuffix(".tmp") }
    expect(leftovers2.isEmpty, "no temp files left after mismatch")

    ComposerManager.fetcher = { _, _ in "offline" }
    expect(ComposerManager.ensureInstalled().ok, "ensureInstalled no-op when phar present")

    try? fm.createDirectory(at: fakeBrew.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? "#!/bin/sh\n".write(to: fakeBrew, atomically: true, encoding: .utf8)
    let st = ComposerManager.status(runVersion: false)
    expect(st.source == .homebrew, "status homebrew")
    expectEqual(PHPManager.composerPhar(), fakeBrew.resolvingSymlinksInPath().path, "shim prefers Homebrew composer")
    expect(PHPManager.wrapperScript(mapPath: "/m", prefixArgs: [st.path ?? ""]).contains("'\(st.path ?? "")' \"$@\""), "shim runs php <composer> $@")
    ComposerManager.fetcher = { _, _ in "network disabled in tests" }
}

func SHA256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

let tunnelSettings = WebSettings(httpPort: 8080)
let tunnelSite = Site(name: "demo", path: "/tmp/demo", docroot: "/tmp/demo", framework: .staticSite, phpVersion: "", secured: false, tld: tunnelSettings.tld)
expectEqual(QuickTunnel.arguments(site: tunnelSite, settings: tunnelSettings), ["tunnel", "--url", "http://127.0.0.1:8080", "--http-host-header", tunnelSite.host], "tunnel targets the selected nginx virtual host")
let secureTunnelSettings = WebSettings(httpPort: 8080, httpsPort: 8443)
let secureTunnelSite = Site(name: "secure-demo", path: "/tmp/demo", docroot: "/tmp/demo", framework: .staticSite, phpVersion: "", secured: true, tld: secureTunnelSettings.tld)
expectEqual(QuickTunnel.arguments(site: secureTunnelSite, settings: secureTunnelSettings,
                                  caCertificate: "/tmp/devbox-test-ca.pem"),
            ["tunnel", "--url", "https://127.0.0.1:8443",
             "--http-host-header", secureTunnelSite.host,
             "--origin-server-name", secureTunnelSite.host,
             "--origin-ca-pool", "/tmp/devbox-test-ca.pem"],
            "secure sites keep HTTPS between cloudflared and nginx")
var tunnelProxySettings = WebSettings(httpPort: 8080, httpsPort: 8443,
                                      secured: ["next"], proxies: ["vite": 5173, "next": 3000,
                                                                  "bad\nname": 4000, "demo": 5000])
let tunnelTargets = QuickTunnel.targets(sites: [tunnelSite], settings: tunnelProxySettings)
expectEqual(tunnelTargets.map(\.id), ["site:demo", "proxy:next", "proxy:vite"],
            "tunnel choices include valid proxies but not duplicate or invalid names")
expectEqual(tunnelTargets.first { $0.name == "next" }?.title, "next (proxy :3000)",
            "proxy tunnel choice identifies its local port")
let nextTarget = tunnelTargets.first { $0.name == "next" }!
expectEqual(QuickTunnel.arguments(target: nextTarget, settings: tunnelProxySettings,
                                  caCertificate: "/tmp/devbox-test-ca.pem"),
            ["tunnel", "--url", "https://127.0.0.1:8443",
             "--http-host-header", "next.test", "--origin-server-name", "next.test",
             "--origin-ca-pool", "/tmp/devbox-test-ca.pem"],
            "secure Node proxy tunnels through its HTTPS nginx origin")
let viteTarget = tunnelTargets.first { $0.name == "vite" }!
expectEqual(QuickTunnel.arguments(target: viteTarget, settings: tunnelProxySettings),
            ["tunnel", "--url", "http://127.0.0.1:8080", "--http-host-header", "vite.test"],
            "unsecured Node proxy tunnels through its HTTP nginx origin")
let linkedTunnelSettings = WebSettings(paths: [], linked: ["outside-project": "/tmp/outside-project"],
                                       proxies: ["next-app": 3000])
expectEqual(QuickTunnel.targets(sites: SiteManager.all(linkedTunnelSettings),
                               settings: linkedTunnelSettings).map(\.id),
            ["proxy:next-app", "site:outside-project"],
            "linked projects outside parked folders remain available for tunnels")
expectEqual(QuickTunnel.publicURL(in: "2026 INF | https://blue-forest.trycloudflare.com |"), "https://blue-forest.trycloudflare.com", "extract public tunnel URL from logs")
expect(QuickTunnel.publicURL(in: "https://evil.trycloudflare.com.example.org") == nil, "reject unrelated domains")
expect(!QuickTunnel.isPublicResponseReady(statusCode: nil), "DNS or connection failure is not ready")
expect(!QuickTunnel.isPublicResponseReady(statusCode: 100), "informational responses are not ready")
expect(!QuickTunnel.isPublicResponseReady(statusCode: 530), "Cloudflare tunnel connection errors are not ready")
expect(!QuickTunnel.isPublicResponseReady(statusCode: 502), "unavailable tunnel origins are not ready")
expect(QuickTunnel.isPublicResponseReady(statusCode: 200), "successful public response is ready")
expect(QuickTunnel.isPublicResponseReady(statusCode: 302), "site redirect still proves the public tunnel is reachable")
expect(QuickTunnel.isPublicResponseReady(statusCode: 401), "authenticated site still proves the tunnel is reachable")
expectEqual(QuickTunnel.failureSummary(exitCode: 1,
                                       output: "2026 INF Starting tunnel\n2026 ERR Unable to establish connection: DNS query failed"),
            "Tunnel stopped (exit 1): ERR Unable to establish connection: DNS query failed",
            "tunnel failure shows the actual cloudflared error")
let tunnelFailureWithURL = QuickTunnel.failureSummary(exitCode: 1,
                                                       output: "ERR failed at https://secret.trycloudflare.com")
expectEqual(tunnelFailureWithURL, "Tunnel stopped (exit 1): ERR failed at <temporary public URL>",
            "tunnel error summary does not expose the temporary public URL")
expectEqual(QuickTunnel.failureSummary(
    exitCode: 1, output: "quick tunnel provisioning failed with status 429: [10000] Tunnelstore request failed"),
    "Cloudflare refused the Quick Tunnel (HTTP 429 Too Many Requests). Wait before retrying; Quick Tunnels can be rate-limited.",
    "rate-limited quick tunnel explains how to proceed")

// MARK: Project service associations

do {
    let file = testRoot.appendingPathComponent("project-test/connections.json")
    let store = ProjectConnectionsStore(file: file)
    let site = Site(name: "shop", path: "/projects/shop", docroot: "/projects/shop/public",
                    framework: .laravel, phpVersion: "8.4", secured: true, tld: "test")
    let other = Site(name: "api", path: "/projects/api", docroot: "/projects/api/public",
                     framework: .laravel, phpVersion: "8.4", secured: false, tld: "test")
    let replacement = Site(name: "shop", path: "/other/shop", docroot: "/other/shop/public",
                           framework: .laravel, phpVersion: "8.4", secured: true, tld: "test")
    let links = ProjectConnections(databaseID: "db-1", redisID: "redis-1")
    expectEqual(try store.load(site: site), ProjectConnections(), "new site has no selected services")
    try store.save(site: site, connections: links)
    try store.save(site: other, connections: ProjectConnections(databaseID: "db-2"))
    expectEqual(try store.load(site: site), links, "service selections survive save and another site's update")
    expectEqual(try store.load(site: replacement), ProjectConnections(),
                "a new folder reusing a site name does not inherit old connections")
    let saved = try Data(contentsOf: file)
    expect(!String(decoding: saved, as: UTF8.self).localizedCaseInsensitiveContains("password"),
           "saved associations contain no password")
    try Data("{broken".utf8).write(to: file)
    do {
        try store.save(site: site, connections: ProjectConnections())
        expect(false, "corrupt project settings must not be overwritten")
    } catch {
        expectEqual(try Data(contentsOf: file), Data("{broken".utf8),
                    "corrupt project settings are preserved")
    }

    let pg = ManagedDB(id: "db-1", name: "postgres", kind: .postgresql, version: "16",
                       port: 5433, source: .devbox, binDir: nil,
                       dataDir: URL(fileURLWithPath: "/unused"), serviceName: nil)
    let redis = ManagedDB(id: "redis-1", name: "cache", kind: .redis, version: "7",
                          port: 6380, source: .devbox, binDir: nil,
                          dataDir: URL(fileURLWithPath: "/unused"), serviceName: nil)
    let env = try LaravelEnvironment.render(site: site, connections: links, inventory: [pg, redis])
    expectEqual(env, """
    APP_URL=https://shop.test

    DB_CONNECTION=pgsql
    DB_HOST=127.0.0.1
    DB_PORT=5433
    # Set DB_DATABASE, DB_USERNAME and DB_PASSWORD for your database.

    REDIS_HOST=127.0.0.1
    REDIS_PORT=6380
    # Set REDIS_PASSWORD if your Redis server requires it.
    """, "Laravel configuration uses selected engines without guessing credentials")
    let mysql = ManagedDB(id: "db-1", name: "mysql", kind: .mariadb, version: "11",
                          port: 3307, source: .devbox, binDir: nil,
                          dataDir: URL(fileURLWithPath: "/unused"), serviceName: nil)
    let mariaEnv = try LaravelEnvironment.render(site: site, connections: links, inventory: [mysql, redis])
    expect(mariaEnv.contains("DB_CONNECTION=mysql\nDB_HOST=127.0.0.1\nDB_PORT=3307"),
           "MariaDB uses the Laravel MySQL driver and the selected port")
    let customPorts = WebSettings(httpPort: 8080, httpsPort: 8443)
    let customEnv = try LaravelEnvironment.render(site: site, connections: links,
                                                  inventory: [pg, redis], settings: customPorts)
    expect(customEnv.hasPrefix("APP_URL=https://shop.test:8443\n"),
           "Laravel APP_URL includes the site's nonstandard HTTPS port")
    expectEqual(LaravelEnvironment.siteURL(site: other, settings: customPorts),
                "http://api.test:8080", "project URL includes nonstandard HTTP port")
    do {
        _ = try LaravelEnvironment.render(site: site, connections: links, inventory: [pg])
        expect(false, "missing selected Redis must not generate incomplete configuration")
    } catch {
        expect(true, "missing service is reported")
    }
    do {
        _ = try LaravelEnvironment.render(site: site,
            connections: ProjectConnections(databaseID: "redis-1"), inventory: [redis])
        expect(false, "Redis cannot be used as a SQL database")
    } catch {
        expect(true, "wrong service kind is rejected")
    }
} catch {
    expect(false, "project association test failed: \(error)")
}

// MARK: Project logs

do {
    let directory = testRoot.appendingPathComponent("log-project", isDirectory: true)
    let logs = directory.appendingPathComponent("storage/logs", isDirectory: true)
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    let site = Site(name: "logs", path: directory.path, docroot: directory.path,
                    framework: .laravel, phpVersion: "8.4", secured: false, tld: "test")
    let current = logs.appendingPathComponent("laravel.log")
    let rotated = logs.appendingPathComponent("laravel-2026-01-01.log")
    try "INFO ready\nERROR payment failed\nINFO finished\n".write(to: current, atomically: true, encoding: .utf8)
    try "previous day\n".write(to: rotated, atomically: true, encoding: .utf8)
    let sources = SiteLogs.sources(site: site)
    expect(sources.contains { $0.path == current.path }, "project log is available")
    expect(sources.contains { $0.path == rotated.path }, "daily Laravel log is available")
    expect(sources.contains { $0.path.hasSuffix("php-fpm-8.4.log") && $0.shared },
           "selected PHP's shared log is identified as shared")
    expect(sources.contains { $0.path == RootRuntime.nginxErrorLog.path && $0.shared },
           "privileged nginx log is identified as shared")
    expectEqual(SiteLogs.read(path: current.path, matching: "error"),
                .content("ERROR payment failed"), "search is case-insensitive")
    expectEqual(SiteLogs.read(path: current.path, matching: "unknown"),
                .content(""), "a search with no matches is empty")
    expectEqual(SiteLogs.read(path: logs.appendingPathComponent("missing.log").path),
                .missing, "missing log is distinct from an empty file")
    let empty = logs.appendingPathComponent("empty.log")
    try Data().write(to: empty)
    expectEqual(SiteLogs.read(path: empty.path), .empty, "empty log has an empty state")
    let link = logs.appendingPathComponent("linked.log")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: current)
    expectEqual(SiteLogs.read(path: link.path), .unreadable,
                "log reader does not follow a symlink to another file")
    let longLine = logs.appendingPathComponent("long-line.log")
    try (String(repeating: "x", count: 1_100_000) + "END").write(to: longLine, atomically: true, encoding: .utf8)
    if case .content(let tail) = SiteLogs.read(path: longLine.path) {
        expect(tail.hasSuffix("END") && !tail.isEmpty && tail.utf8.count <= 1_048_576,
               "a giant line is bounded without losing its tail")
    } else {
        expect(false, "a giant line is readable")
    }
} catch {
    expect(false, "project log test failed: \(error)")
}

// MARK: Site-specific diagnosis

do {
    let path = testRoot.appendingPathComponent("doctor-site")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try "APP_URL=http://doctor.test\n".write(to: path.appendingPathComponent(".env"),
                                             atomically: true, encoding: .utf8)
    let site = Site(name: "doctor", path: path.path, docroot: path.appendingPathComponent("public").path,
                    framework: .laravel, phpVersion: "8.4", secured: true, tld: "test")
    let settings = WebSettings(dnsEnabled: true)
    let status = WebServerStatus(nginxRunning: true, dnsmasqRunning: true, phpRunning: ["8.4": false],
                                 daemonInstalled: true, tld: "test", httpPort: 80, httpsPort: 443,
                                 siteCount: 1, resolverInstalled: true, caSource: "", daemonProtocolVersion: 2)
    let checks = Doctor.siteChecks(site, settings: settings, status: status)
    expect(checks.contains { $0.name == "Document root" && !$0.ok },
           "site doctor reports a missing document root")
    expect(checks.contains { $0.name == "PHP 8.4" && !$0.ok },
           "site doctor reports the selected PHP pool is stopped")
    expect(checks.contains { $0.name == "app_url doctor" && !$0.ok },
           "site doctor reports this project's scheme mismatch")
    let staticSite = Site(name: "static", path: path.path, docroot: path.path,
                          framework: .staticSite, phpVersion: "", secured: false, tld: "test")
    let staticChecks = Doctor.siteChecks(staticSite, settings: settings, status: status)
    expect(!staticChecks.contains { $0.name.hasPrefix("PHP") },
           "a static site does not require PHP")
} catch {
    expect(false, "site doctor test failed: \(error)")
}

if failures == 0 {
    print("PASS — \(checks) checks")
    exit(0)
} else {
    print("FAIL — \(failures)/\(checks) checks failed")
    exit(1)
}
