import Foundation

/// Uses the package manager's live formula list, so versions aren't frozen in the UI.
public enum RuntimeInstaller {
    public static func availablePackages() -> (packages: [String], result: OperationResult) {
        let brew = "\(BrewReader.prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else {
            return ([], .failure("Homebrew is required to install additional runtimes"))
        }
        let response = Command.run(brew, ["search", "--formula", "/^(php|mysql|mariadb|postgresql|redis|nginx)(@[0-9.]+)?$/"], timeout: 90)
        guard response.ok else { return ([], .failure(response.trimmed)) }
        let packages = Set(response.output.split(whereSeparator: \.isWhitespace)
            .map(String.init).filter(isAllowedPackage)).sorted {
                $0.compare($1, options: .numeric) == .orderedAscending
            }
        return (packages, .success("Available runtime versions refreshed"))
    }

    public static func isAllowedPackage(_ name: String) -> Bool {
        name.range(of: #"^(php|mysql|mariadb|postgresql|redis|nginx)(@[0-9]+(\.[0-9]+)*)?$"#,
                   options: .regularExpression) != nil
    }

    /// Every install, upgrade and uninstall goes through here. Without the
    /// setting Homebrew also removes other packages it considers unused.
    static func brewRun(_ arguments: [String], timeout: TimeInterval = 1800) -> CommandResult {
        Command.run("/usr/bin/env", ["HOMEBREW_NO_AUTOREMOVE=1", "\(BrewReader.prefix)/bin/brew"] + arguments, timeout: timeout)
    }

    /// `formula` must come from DevBox's own catalog, never from user input.
    static func brewInstall(_ formula: String) -> OperationResult {
        let brew = "\(BrewReader.prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else {
            return .failure("Homebrew is required. Install it from https://brew.sh, then try again.")
        }
        let response = brewRun(["install", "--formula", formula])
        BrewReader.invalidateCache()
        return response.ok ? .success("Installed \(formula)")
            : .failure("brew install \(formula) failed: \(response.trimmed.suffix(600))")
    }

    static func brewUpgrade(_ formula: String) -> OperationResult {
        brewChange("upgrade", formula, success: "\(formula) is up to date")
    }

    /// Homebrew itself refuses while another installed formula needs this one.
    static func brewUninstall(_ formula: String) -> OperationResult {
        brewChange("uninstall", formula, success: "Removed \(formula)")
    }

    private static func brewChange(_ action: String, _ formula: String, success: String) -> OperationResult {
        let brew = "\(BrewReader.prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else { return .failure("Homebrew is required") }
        let response = brewRun([action, "--formula", formula])
        BrewReader.invalidateCache()
        return response.ok ? .success(success)
            : .failure("brew \(action) \(formula) failed: \(response.trimmed.suffix(600))")
    }

    public static func install(_ package: String, update: Bool = false) -> OperationResult {
        guard isAllowedPackage(package) else { return .failure("Unsupported runtime package") }
        if package.hasPrefix("php@") {
            let version = String(package.dropFirst(4))
            return update ? PHPInstaller.update(version) : PHPInstaller.install(version)
        }
        let brew = "\(BrewReader.prefix)/bin/brew"
        guard FileManager.default.isExecutableFile(atPath: brew) else { return .failure("Homebrew is required") }
        let action = update ? "upgrade" : "install"
        let response = brewRun([action, package])
        guard response.ok else { return .failure("brew \(action) failed: \(response.trimmed)") }
        if package == "php" {
            let version = PHPManager.brewPHPVersion(opt: "\(BrewReader.prefix)/opt/php", formula: "php")
            return PHPInstaller.install(version)
        }
        return .success("\(package) \(update ? "updated" : "installed"). Select it when creating an instance or choosing a runtime.")
    }
}
