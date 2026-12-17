import AppKit
import DevBoxCore

final class DatabaseAccountSheet: NSWindowController, NSWindowDelegate {
    private let database: ManagedDB
    private let apply: (DatabaseAccountRequest, ManagedDB) -> OperationResult
    private let confirmChange: () -> Bool
    private var busy = false
    private var finished = false

    private let actionPopup = NSPopUpButton()
    private let adminField = NSTextField()
    private let adminPassword = NSSecureTextField()
    private let usernameField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let confirmField = NSSecureTextField()
    private let hostField = NSTextField()
    private let maintenanceField = NSTextField()
    private let statusField = NSTextField(wrappingLabelWithString: "")
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    init(database: ManagedDB,
         apply: @escaping (DatabaseAccountRequest, ManagedDB) -> OperationResult = DatabaseAccounts.apply,
         confirmChange: @escaping () -> Bool = DatabaseAccountSheet.confirmPasswordChange) {
        self.database = database
        self.apply = apply
        self.confirmChange = confirmChange
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Database account"
        super.init(window: window)
        window.delegate = self
        buildForm()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildForm() {
        guard let content = window?.contentView else { return }
        let width: CGFloat = 432
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            root.widthAnchor.constraint(equalToConstant: width),
        ])

        let title = NSTextField(labelWithString: "Database account")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString: "\(database.name) · \(database.kind.displayName)")
        subtitle.font = .systemFont(ofSize: 12.5)
        subtitle.textColor = .secondaryLabelColor
        subtitle.preferredMaxLayoutWidth = width
        root.addArrangedSubview(title)
        root.addArrangedSubview(subtitle)

        actionPopup.addItems(withTitles: ["Create account", "Change password"])
        actionPopup.setAccessibilityLabel("Account action")
        adminField.stringValue = database.kind == .postgresql ? NSUserName() : "root"
        hostField.stringValue = "localhost"
        maintenanceField.stringValue = "postgres"
        let fields: [(NSTextField, String)] = [
            (adminField, "Administrator username"),
            (adminPassword, "Administrator password"),
            (usernameField, "Database username"),
            (passwordField, "New password"),
            (confirmField, "Confirm new password"),
            (hostField, "MySQL account host"),
            (maintenanceField, "PostgreSQL maintenance database"),
        ]
        for (field, label) in fields {
            field.setAccessibilityLabel(label)
            field.font = .systemFont(ofSize: 13)
            field.widthAnchor.constraint(equalToConstant: 220).isActive = true
        }
        actionPopup.widthAnchor.constraint(equalToConstant: 220).isActive = true
        adminPassword.placeholderString = "Leave empty if none"
        hostField.toolTip = "For MySQL accounts, % can allow remote access if the server is reachable."
        maintenanceField.toolTip = "A database the administrator can connect to."

        var rows: [(String, NSView)] = [
            ("Action", actionPopup),
            ("Admin username", adminField),
            ("Admin password", adminPassword),
            ("Username", usernameField),
            ("New password", passwordField),
            ("Confirm password", confirmField),
        ]
        if database.kind == .postgresql {
            rows.insert(("Admin database", maintenanceField), at: 3)
        } else {
            rows.append(("Account host", hostField))
        }
        let box = FormBoxView(rows: rows)
        root.addArrangedSubview(box)
        box.widthAnchor.constraint(equalToConstant: width).isActive = true

        let explanation = database.kind == .postgresql
            ? "New accounts may need database privileges. PostgreSQL only requires a password if its pg_hba.conf rules say so."
            : "New accounts may need database privileges. A host such as % can permit remote connections."
        let note = NSTextField(wrappingLabelWithString: explanation +
            " DevBox does not save passwords. Existing connection strings may still use the default account.")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = width
        note.widthAnchor.constraint(equalToConstant: width).isActive = true
        root.addArrangedSubview(note)

        statusField.font = .systemFont(ofSize: 12)
        statusField.preferredMaxLayoutWidth = width
        statusField.widthAnchor.constraint(equalToConstant: width).isActive = true
        root.addArrangedSubview(statusField)

        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [spacer, cancelButton, saveButton])
        footer.orientation = .horizontal
        footer.spacing = 10
        footer.widthAnchor.constraint(equalToConstant: width).isActive = true
        root.addArrangedSubview(footer)

        content.layoutSubtreeIfNeeded()
        window?.setContentSize(NSSize(width: 480, height: content.fittingSize.height))
        window?.initialFirstResponder = adminField
    }

    @objc private func saveClicked() {
        guard !busy else { return }
        guard passwordField.stringValue == confirmField.stringValue else {
            setStatus("The new passwords do not match.", error: true)
            return
        }
        let action: DatabaseAccountAction = actionPopup.indexOfSelectedItem == 0 ? .create : .changePassword
        let request = DatabaseAccountRequest(
            action: action, administrator: adminField.stringValue,
            administratorPassword: adminPassword.stringValue, username: usernameField.stringValue,
            password: passwordField.stringValue, mysqlHost: hostField.stringValue,
            maintenanceDatabase: maintenanceField.stringValue
        )
        if let error = DatabaseAccounts.validationError(request, kind: database.kind) {
            setStatus(error, error: true)
            return
        }
        if action == .changePassword, !confirmChange() { return }
        setBusy(true)
        setStatus("Updating database account…", error: false)
        let operation = apply
        let db = database
        WebUIAction.run({ operation(request, db) }, onFinish: { [weak self] result in
            guard let self else { return }
            self.setBusy(false)
            self.setStatus(result.message, error: !result.ok)
            if result.ok {
                self.adminPassword.stringValue = ""
                self.passwordField.stringValue = ""
                self.confirmField.stringValue = ""
            }
        })
    }

    static func confirmPasswordChange() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Change this account’s password?"
        alert.informativeText = "Projects using this account may stop connecting until their settings are updated."
        alert.addButton(withTitle: "Change Password")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func setStatus(_ message: String, error: Bool) {
        statusField.stringValue = message
        statusField.textColor = error ? .systemRed : .secondaryLabelColor
        window?.contentView?.layoutSubtreeIfNeeded()
        if let content = window?.contentView {
            window?.setContentSize(NSSize(width: 480, height: content.fittingSize.height))
        }
    }

    private func setBusy(_ value: Bool) {
        busy = value
        for control in [actionPopup, adminField, adminPassword, usernameField, passwordField,
                        confirmField, hostField, maintenanceField, saveButton, cancelButton] as [NSControl] {
            control.isEnabled = !value
        }
    }

    @objc private func cancelClicked() {
        guard !busy else { return }
        closeSheet()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !busy }

    private func closeSheet() {
        guard !finished else { return }
        finished = true
        adminPassword.stringValue = ""
        passwordField.stringValue = ""
        confirmField.stringValue = ""
        if let window, let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window?.close()
        }
    }
}
