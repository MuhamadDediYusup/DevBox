import Foundation
@testable import DevBoxCore

guard (5...6).contains(CommandLine.arguments.count),
      let kind = EngineKind(rawValue: CommandLine.arguments[1]),
      let port = Int(CommandLine.arguments[4]) else {
    fputs("usage: account-tests <kind> <binary-dir> <data-dir> <port>\n", stderr)
    exit(1)
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("PASS: \(message)")
}

let bin = URL(fileURLWithPath: CommandLine.arguments[2])
let data = URL(fileURLWithPath: CommandLine.arguments[3])
let admin = kind == .postgresql ? "fixture_admin" : "root"
let adminPassword = kind == .postgresql ? "temporary-admin-pass" : ""
let account = "fixture_\"'\\name"
let firstPassword = "temporary_'\\pass:one"
let secondPassword = "temporary_'\\pass:two"
let trustedHost = CommandLine.arguments.count == 6 && CommandLine.arguments[5] == "trust"
let client = bin.appendingPathComponent(kind == .postgresql ? "psql" :
    kind == .mariadb && FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("mariadb").path)
    ? "mariadb" : "mysql").path

func database(_ source: ExternalSource, dataDir: URL? = nil) -> ManagedDB {
    ManagedDB(id: "fixture-\(source.rawValue)", name: "Fixture", kind: kind, version: "test",
              port: port, source: source, binDir: bin, dataDir: dataDir ?? data,
              serviceName: nil, running: true)
}

func login(_ password: String) -> Bool {
    let arguments: [String]
    if kind == .postgresql {
        arguments = ["-X", "-W", "-h", "127.0.0.1", "-p", "\(port)", "-U", account,
                     "-d", "postgres", "-c", "SELECT 1"]
    } else {
        arguments = ["--no-defaults", "--password", "--protocol=TCP", "--host=127.0.0.1",
                     "--port=\(port)", "--user=\(account)", "--skip-reconnect",
                     "--batch", "--execute", "SELECT 1"]
    }
    return Command.runWithInput(client, arguments, input: Data((password + "\n").utf8), timeout: 10).ok
}

var request = DatabaseAccountRequest(action: .create, administrator: admin,
                                     administratorPassword: adminPassword,
                                     username: account, password: firstPassword)
let create = DatabaseAccounts.apply(request, to: database(.devbox))
if !create.ok { fputs("Create failed: \(create.message)\n", stderr) }
expect(create.ok, "\(kind.rawValue): create account through the real client")
expect(login(firstPassword), "\(kind.rawValue): correct password can connect")
if trustedHost {
    expect(login("incorrect-fixture-password") && create.message.contains("pg_hba.conf"),
           "postgresql: trust authentication remains unchanged and is explained")
} else {
    expect(!login("incorrect-fixture-password"), "\(kind.rawValue): incorrect password is rejected")
}

request.action = .changePassword
request.password = secondPassword
let change = DatabaseAccounts.apply(request, to: database(.brew))
if !change.ok { fputs("Change failed: \(change.message)\n", stderr) }
expect(change.ok, "\(kind.rawValue): change password for an existing account")
if trustedHost {
    expect(login(secondPassword) && change.message.contains("pg_hba.conf"),
           "postgresql: password change warns that trust authentication is unchanged")
} else {
    expect(!login(firstPassword) && login(secondPassword),
           "\(kind.rawValue): old password stops working and new password works")
}

if !trustedHost {
    request.administratorPassword = "incorrect-admin-password"
    request.password = "unused-fixture-password"
    let denied = DatabaseAccounts.apply(request, to: database(.dbngin))
    expect(!denied.ok, "\(kind.rawValue): incorrect administrator password is rejected")
    expect(login(secondPassword) && !login(request.password),
           "\(kind.rawValue): a denied change leaves the password unchanged")
    expect(!denied.message.contains(request.administratorPassword),
           "\(kind.rawValue): errors do not expose administrator credentials")
}

request.administratorPassword = adminPassword
let mismatch = DatabaseAccounts.apply(request, to: database(.devbox, dataDir: data.appendingPathComponent("other")))
expect(!mismatch.ok && login(secondPassword),
       "\(kind.rawValue): a mismatched database identity is not changed")

expect(!create.message.contains(firstPassword) && !change.message.contains(secondPassword),
       "\(kind.rawValue): results do not expose new passwords")
