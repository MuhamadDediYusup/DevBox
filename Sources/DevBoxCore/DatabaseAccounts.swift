import Foundation

public enum DatabaseAccountAction {
    case create
    case changePassword
}

public struct DatabaseAccountRequest {
    public var action: DatabaseAccountAction
    public var administrator: String
    public var administratorPassword: String
    public var username: String
    public var password: String
    public var mysqlHost: String
    public var maintenanceDatabase: String

    public init(action: DatabaseAccountAction, administrator: String, administratorPassword: String,
                username: String, password: String, mysqlHost: String = "localhost",
                maintenanceDatabase: String = "postgres") {
        self.action = action
        self.administrator = administrator
        self.administratorPassword = administratorPassword
        self.username = username
        self.password = password
        self.mysqlHost = mysqlHost
        self.maintenanceDatabase = maintenanceDatabase
    }
}

public enum DatabaseAccounts {
    public static func validationError(_ request: DatabaseAccountRequest, kind: EngineKind) -> String? {
        guard kind != .redis else { return "Redis accounts are not supported here." }
        func invalidLine(_ text: String) -> Bool {
            text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        guard !request.administrator.isEmpty, !invalidLine(request.administrator) else {
            return "Enter an administrator username without control characters."
        }
        guard !request.username.isEmpty, !invalidLine(request.username) else {
            return "Enter a database username without control characters."
        }
        if kind == .postgresql {
            guard request.username.utf8.count <= 63, request.administrator.utf8.count <= 63 else {
                return "PostgreSQL usernames must be at most 63 UTF-8 bytes."
            }
            guard !request.maintenanceDatabase.isEmpty, !invalidLine(request.maintenanceDatabase),
                  request.maintenanceDatabase.utf8.count <= 63 else {
                return "Enter a valid PostgreSQL maintenance database."
            }
        } else {
            let limit = kind == .mariadb ? 128 : 32
            guard request.username.unicodeScalars.count <= limit,
                  request.administrator.unicodeScalars.count <= limit else {
                return "\(kind.displayName) usernames must be at most \(limit) characters."
            }
            guard !request.mysqlHost.isEmpty, !invalidLine(request.mysqlHost),
                  request.mysqlHost.utf8.count <= 255 else {
                return "Enter the account host."
            }
        }
        guard !request.password.isEmpty else { return "Enter a new password." }
        guard request.password.utf8.count <= 512, request.administratorPassword.utf8.count <= 512,
              !invalidLine(request.password), !invalidLine(request.administratorPassword) else {
            return "Passwords must be at most 512 bytes and cannot contain control characters."
        }
        return nil
    }

    public static func apply(_ request: DatabaseAccountRequest, to db: ManagedDB) -> OperationResult {
        if let error = validationError(request, kind: db.kind) { return .failure(error) }
        guard let directory = db.binDir else { return .failure("Database client binaries are unavailable.") }
        let names = db.kind == .postgresql ? ["psql"] :
            db.kind == .mariadb ? ["mariadb", "mysql"] : ["mysql"]
        guard let client = names.map({ directory.appendingPathComponent($0).path })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return .failure("The \(db.kind.displayName) command-line client is unavailable.")
        }
        ProcessSnapshot.refresh()
        guard ProcessSnapshot.isAlive(kind: db.kind, port: db.port, dataDir: db.dataDir.path,
                                      binDir: directory.path) else {
            return .failure("Start the selected database and refresh the list before changing its accounts.")
        }

        let probe = invocation(db: db, request: request, directory: nil)
        let identity = Command.runWithInput(client, probe.arguments, input: probe.input, timeout: 15)
        guard identity.ok else { return failure(identity) }
        guard let reported = reportedDirectory(identity.output),
              canonical(reported) == canonical(db.dataDir.path) else {
            return .failure("The server on this port does not match the selected database. No account was changed.")
        }
        let update = invocation(db: db, request: request, directory: reported)
        let result = Command.runWithInput(client, update.arguments, input: update.input, timeout: 20)
        guard result.ok else { return failure(result) }

        let action = request.action == .create ? "Account created." : "Password updated."
        let access = request.action == .create ? " New accounts may need database privileges." :
            " Update any projects that use this account."
        let postgres = db.kind == .postgresql
            ? " PostgreSQL requires a password-based pg_hba.conf rule to enforce passwords." : ""
        return .success(action + access + postgres)
    }

    struct Invocation {
        let arguments: [String]
        let input: Data
    }

    static func invocation(db: ManagedDB, request: DatabaseAccountRequest, directory: String?) -> Invocation {
        if db.kind == .postgresql {
            var arguments = ["-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1", "-W",
                             "-h", "127.0.0.1", "-p", "\(db.port)", "-U", request.administrator,
                             "-d", request.maintenanceDatabase]
            var input = request.administratorPassword + "\n"
            if let directory {
                let guardSQL = """
                DO $devbox$ BEGIN \
                IF current_setting('data_directory') <> convert_from(decode('\(hex(directory))','hex'),'UTF8') \
                THEN RAISE EXCEPTION 'DevBox instance changed'; END IF; END $devbox$;
                """
                arguments += ["-c", "BEGIN", "-c", guardSQL]
                let name = identifier(request.username)
                if request.action == .create { arguments += ["-c", "CREATE ROLE \(name) LOGIN"] }
                arguments += ["-c", "\\password \(name)", "-c", "COMMIT"]
                input += request.password + "\n" + request.password + "\n"
            } else {
                arguments += ["-c", "SELECT 'DEVBOX_DIR:' || encode(convert_to(current_setting('data_directory'),'UTF8'),'hex')"]
            }
            return Invocation(arguments: arguments, input: Data(input.utf8))
        }

        var arguments = ["--no-defaults", "--password", "--protocol=TCP", "--host=127.0.0.1",
                         "--port=\(db.port)", "--user=\(request.administrator)", "--skip-reconnect",
                         "--connect-timeout=5", "--default-character-set=utf8mb4", "--batch", "--skip-column-names"]
        var input = request.administratorPassword + "\n"
        if let directory {
            let verb = request.action == .create ? "CREATE USER " : "ALTER USER "
            input += """
            SET SESSION sql_log_off=1;
            SET SESSION sql_mode='';
            SET @devbox_user=CONVERT(0x\(hex(request.username)) USING utf8mb4);
            SET @devbox_host=CONVERT(0x\(hex(request.mysqlHost)) USING utf8mb4);
            SET @devbox_password=CONVERT(0x\(hex(request.password)) USING utf8mb4);
            SET @devbox_directory=CONVERT(0x\(hex(directory)) USING utf8mb4);
            SET @devbox_sql=IF(BINARY @@datadir=BINARY @devbox_directory, \
            CONCAT('\(verb)',QUOTE(@devbox_user),'@',QUOTE(@devbox_host),' IDENTIFIED BY ',QUOTE(@devbox_password)), \
            'DEVBOX_INSTANCE_CHANGED');
            PREPARE devbox_account FROM @devbox_sql;
            EXECUTE devbox_account;
            DEALLOCATE PREPARE devbox_account;

            """
        } else {
            arguments += ["--execute", "SELECT CONCAT('DEVBOX_DIR:',HEX(@@datadir))"]
        }
        return Invocation(arguments: arguments, input: Data(input.utf8))
    }

    private static func reportedDirectory(_ output: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: "DEVBOX_DIR:([0-9a-fA-F]+)"),
              let match = expression.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output) else { return nil }
        let digits = String(output[range])
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func identifier(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func hex(_ value: String) -> String {
        value.utf8.map { String(format: "%02x", $0) }.joined()
    }

    private static func failure(_ result: CommandResult) -> OperationResult {
        if result.exitCode == -2 {
            return .failure("The database did not respond in time. Check the account before retrying.")
        }
        let message = result.output.lowercased()
        if message.contains("password authentication failed") || message.contains("error 1045")
            || message.contains("authentication failed") {
            return .failure("Administrator login failed. Check the username and password.")
        }
        if message.contains("permission denied") || message.contains("error 1227")
            || message.contains("insufficient privilege") {
            return .failure("The administrator lacks permission to manage accounts or inspect the data directory.")
        }
        if message.contains("devbox instance changed") || message.contains("devbox_instance_changed") {
            return .failure("The selected database changed. No account was changed.")
        }
        return .failure("Could not change the account. Check the action, username, host and administrator privileges.")
    }
}
