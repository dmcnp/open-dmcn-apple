import DMCNKit
import SwiftUI

/// Settings, in the web's five tabs. Mail state that should follow the account is written to the
/// personal store; theme and density belong to this device.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    let session: MailSession
    @State private var tab = Tab.profile

    enum Tab: String, CaseIterable, Identifiable {
        case profile = "Profile"
        case privacy = "Privacy & security"
        case appearance = "Appearance"
        case organise = "Labels & folders"
        case account = "Account"

        var id: Self { self }
        var icon: Icon {
            switch self {
            case .profile: .user
            case .privacy: .shield
            case .appearance: .sun
            case .organise: .tag
            case .account: .atSign
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Settings", onBack: { session.section = .mail })
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Tab.allCases) { item in
                        Button {
                            tab = item
                        } label: {
                            HStack(spacing: 6) {
                                item.icon.image(16)
                                Text(item.rawValue).dsFont(.md, .medium)
                            }
                            .foregroundStyle(tab == item ? Color.brandText : .textMuted)
                            .padding(.horizontal, Space.s3)
                            .frame(height: 44)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(tab == item ? Color.brand : .clear).frame(height: 2)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Space.s2)
            }
            .background(.surfaceCard)
            .overlay(alignment: .bottom) { Rectangle().fill(.borderDefault).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: Space.s4) {
                    switch tab {
                    case .profile: ProfileTab(session: session)
                    case .privacy: PrivacyTab(session: session)
                    case .appearance: AppearanceTab()
                    case .organise: OrganiseTab(session: session)
                    case .account: AccountTab(session: session)
                    }
                    Text("DMCN Mail \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")")
                        .dsFont(.xs)
                        .foregroundStyle(.textSubtle)
                        .padding(.top, Space.s2)
                }
                .padding(Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(.surfacePage)
        }
        .onAppear {
            // Something asked for the device list: a notice about a device waiting to join.
            if session.devices?.reviewRequested == true {
                session.devices?.reviewRequested = false
                tab = .privacy
            }
        }
    }
}

private struct ProfileTab: View {
    let session: MailSession
    @State private var signature = ""
    @State private var saved: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Signature").dsFont(.md, .semibold).foregroundStyle(.textStrong)
                Text("Appended to new messages you compose. Synced across your devices.")
                    .dsFont(.sm)
                    .foregroundStyle(.textMuted)
            }
            TextEditor(text: $signature)
                .font(.system(size: 16))
                .foregroundStyle(.textStrong)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 96)
                .padding(Space.s2)
                .background(.surfaceCard, in: .dsCard)
                .dsBorder(.borderDefault)
                .accessibilityLabel("Signature")
            HStack(spacing: Space.s3) {
                DSButton("Save profile") {
                    Task {
                        saved = await session.saveSignature(signature) ? "Saved." : "Couldn't save."
                    }
                }
                if let saved { Text(saved).dsFont(.sm).foregroundStyle(.textMuted) }
            }
        }
        .onAppear { signature = session.settings.signature ?? "" }
    }
}

private struct PrivacyTab: View {
    @Environment(AppModel.self) private var model
    let session: MailSession
    @State private var keyExport: KeyExport?
    @State private var note: String?

    var body: some View {
        card {
            HStack(spacing: Space.s2) {
                Icon.key.image(16).foregroundStyle(.brand)
                Text("Your encryption key").dsFont(.md, .semibold).foregroundStyle(.textStrong)
                DSBadge(text: "Active", tone: .success)
            }
            // Five groups a line, so a group never splits while it's being read to someone.
            Text(fingerprintLines)
                .dsMono(.sm)
                .tracking(0.5)
                .foregroundStyle(.textBody)
                .textSelection(.enabled)
                .padding(Space.s3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.surfaceSunken)
            Text(
                "Private keys are kept on this device and never leave it. The server holds no copy of your keys, not even encrypted. All encryption and signing happens here."
            )
            .dsFont(.sm)
            .foregroundStyle(.textMuted)
        }

        if let devices = session.devices, devices.state != .unsupported {
            card { DevicesCard(devices: devices) }
        }

        card {
            HStack(spacing: Space.s2) {
                Icon.shieldCheck.image(16).foregroundStyle(.brand)
                Text("Backup & recovery").dsFont(.md, .semibold).foregroundStyle(.textStrong)
            }
            Text(
                "Because the server keeps no copy of your keys, losing every device without a backup means losing this identity. Export your key to an encrypted file and keep it somewhere safe."
            )
            .dsFont(.sm)
            .foregroundStyle(.textMuted)
            if let note { Callout(tone: .neutral, text: note) }
            DSButton("Export my key to an encrypted file", variant: .secondary, size: .sm) {
                do {
                    note = nil
                    keyExport = try model.exportKey()
                } catch {
                    note = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: Binding(get: { keyExport != nil }, set: { if !$0 { keyExport = nil } })) {
            if let keyExport {
                KeyExportSheet(export: keyExport) { note = "Your key was exported to \(keyExport.filename)." }
            }
        }

        card {
            HStack(alignment: .top, spacing: Space.s4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lock when I leave").dsFont(.md, .semibold).foregroundStyle(.textStrong)
                    Text(
                        "On (recommended): accounts lock when you close this app, and a couple of minutes after you leave it for something else. Off: accounts you unlock stay unlocked on this device, with no Face ID, passcode or passphrase asked, until you sign out of them."
                    )
                    .dsFont(.sm)
                    .foregroundStyle(.textMuted)
                }
                Spacer(minLength: 0)
                DSToggle(
                    title: "Lock when I leave",
                    isOn: Binding(get: { model.lockOnLeave }, set: { model.lockOnLeave = $0 }))
            }
        }

        card {
            HStack(alignment: .top, spacing: Space.s4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Load remote images from senders you trust").dsFont(.md, .semibold).foregroundStyle(
                        .textStrong)
                    Text(
                        "Off (recommended): images hosted on a sender's server are never fetched, so opening a message tells them nothing. On: they load for senders on your allowlist only. A remote image is how ordinary mail measures whether, when and where you opened it."
                    )
                    .dsFont(.sm)
                    .foregroundStyle(.textMuted)
                }
                Spacer(minLength: 0)
                DSToggle(
                    title: "Load remote images",
                    isOn: Binding(
                        get: { session.settings.remoteImagesForTrusted ?? false },
                        set: { value in Task { await session.setRemoteImages(value) } }))
            }
        }

        card {
            Text("Blocked senders").dsFont(.md, .semibold).foregroundStyle(.textStrong)
            if session.blockedSenders.isEmpty {
                Text("No one is blocked.").dsFont(.sm).foregroundStyle(.textMuted)
            }
            ForEach(session.blockedSenders, id: \.self) { sender in
                HStack(spacing: Space.s2) {
                    Text(sender).dsFont(.sm).foregroundStyle(.textBody).lineLimit(1)
                    Spacer(minLength: 0)
                    DSButton("Unblock", variant: .secondary, size: .sm) {
                        Task { await session.unblock(sender) }
                    }
                }
            }
        }
    }

    private var fingerprintLines: String {
        let groups = session.fingerprintGrouped.components(separatedBy: "·")
        return groups.prefix(5).joined(separator: "·") + "\n" + groups.dropFirst(5).joined(separator: "·")
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.s3) { content() }
            .padding(Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.surfaceCard)
            .dsBorder(.borderDefault)
    }
}

/// The devices that may open this mailbox. The web's is DeviceManager.
///
/// The owner can remove any device but the one in their hand. A removed device stays on the
/// list, marked, because a removal that wasn't theirs is something they need to be able to see.
private struct DevicesCard: View {
    let devices: DevicesModel
    @State private var removing: DevicesModel.Row?
    @State private var showingRemoved = false

    var body: some View {
        HStack(spacing: Space.s2) {
            Icon.monitor.image(16).foregroundStyle(.brand)
            Text("Your devices").dsFont(.md, .semibold).foregroundStyle(.textStrong)
        }
        muted(
            "Your mailbox opens only on these devices. Your keys by themselves are not enough, so a copy of them somewhere else cannot read your mail. Add a device by pairing it from one of these."
        )
        .task { await devices.load() }

        switch devices.state {
        case .loading:
            muted("Loading your devices…")
        case .unapproved:
            muted("This device isn't approved for this account yet. Pair it from your inbox.")
        case .failed:
            HStack(spacing: Space.s3) {
                Text("Your devices couldn't be loaded.").dsFont(.sm).foregroundStyle(.danger)
                DSButton("Try again", variant: .secondary, size: .sm) { Task { await devices.load() } }
            }
        case .rows(let rows) where rows.isEmpty:
            muted("No devices yet. This device joins the list the next time the app opens.")
        case .rows, .unsupported:
            EmptyView()
        }
        if let error = devices.error { Callout(tone: .danger, text: error) }

        ForEach(devices.current) { row in
            DeviceRowView(row: row, onRemove: devices.isOnMailbox && !row.mine ? { removing = row } : nil)
        }
        if !devices.removed.isEmpty {
            Button {
                showingRemoved.toggle()
            } label: {
                HStack(spacing: 6) {
                    (showingRemoved ? Icon.chevronDown : .chevronRight).image(14)
                    Text("\(showingRemoved ? "Hide" : "Show") removed devices (\(devices.removed.count))")
                        .dsFont(.sm)
                }
                .foregroundStyle(.brandText)
            }
            .buttonStyle(.plain)
            if showingRemoved {
                ForEach(devices.removed) { DeviceRowView(row: $0, onRemove: nil) }
            }
        }
        if !devices.current.isEmpty, !devices.isOnMailbox {
            muted("This device is not on the list yet, so it cannot remove devices.")
        }
        // An empty view to hang the question on: the card's own content is a list of siblings.
        Color.clear.frame(height: 0).alert(
            "Remove \(removing.map { $0.name.isEmpty ? "this device" : $0.name } ?? "this device")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { row in
            Button("Cancel", role: .cancel) {}
            Button("Remove device", role: .destructive) { Task { await devices.remove(row) } }
        } message: { row in
            Text(
                row.standing == .waiting
                    ? "Its request to join is cancelled, and it will not be able to open this mailbox."
                    : "It will stop being able to open this mailbox straight away. To use it again later, pair it from a device that still has access. It keeps the copy of your keys it already has, so if it may be in someone else's hands, change your account key as well."
            )
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).dsFont(.sm).foregroundStyle(.textMuted).fixedSize(horizontal: false, vertical: true)
    }
}

private struct DeviceRowView: View {
    let row: DevicesModel.Row
    let onRemove: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: Space.s3) {
            Icon.monitor.image(16).foregroundStyle(.textSubtle).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Space.s2) {
                    Text(row.name.isEmpty ? "Unnamed device" : row.name)
                        .dsFont(.md, .semibold)
                        .foregroundStyle(.textStrong)
                        .lineLimit(2)
                    if row.mine, row.standing != .removed { DSBadge(text: "This device", tone: .brand) }
                    if row.standing == .waiting { DSBadge(text: "Not approved", tone: .warning) }
                    if row.standing == .removed { DSBadge(text: "Removed", tone: .neutral) }
                }
                Text(detail).dsFont(.sm).foregroundStyle(.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let onRemove { DSButton("Remove", variant: .secondary, size: .sm, action: onRemove) }
        }
        .padding(Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsBorder(.borderSubtle)
        .opacity(row.standing == .removed ? 0.7 : 1)
    }

    private var detail: String {
        let added = "Added \(row.enrolledAt.formatted(date: .abbreviated, time: .omitted))"
        switch row.standing {
        case .waiting:
            guard let opens = row.eligibleAt else { return added }
            return "Asked to join without approval from any of your devices. It can open your mail from "
                + "\(opens.formatted(date: .long, time: .shortened)). If this was not you, remove it."
        case .removed:
            guard let gone = row.retiredAt else { return added }
            return "\(added), removed \(gone.formatted(date: .abbreviated, time: .omitted))"
        case .active:
            return added
        }
    }
}

private struct AppearanceTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsCard {
            SettingsRow(title: "Theme", detail: "Light, dark, or follow your system setting.", stacked: true) {
                Segmented(
                    options: [("Light", ThemePreference.light), ("Dark", .dark), ("System", .system)],
                    selected: Binding(get: { model.theme }, set: { model.theme = $0 }))
            }
        }
    }
}

/// A row of joined options: `SegOption` on the web.
struct Segmented<Value: Hashable>: View {
    let options: [(String, Value)]
    @Binding var selected: Value

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.1) { title, value in
                Button {
                    selected = value
                } label: {
                    Text(title)
                        .dsFont(.sm, .medium)
                        .foregroundStyle(selected == value ? Color.brandText : .textBody)
                        .padding(.horizontal, Space.s3)
                        .frame(height: 30)
                        .background(selected == value ? Color.brandSubtle : .surfaceCard)
                        .dsBorder(selected == value ? .brand : .borderDefault)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct OrganiseTab: View {
    let session: MailSession
    @State private var newLabel = ""
    @State private var color = LabelColor.choices[0]
    @State private var newFolder = ""

    var body: some View {
        SectionHeading(title: "Labels")
        Text("Press and hold a label or folder to drag it into a new order. The order is saved with your account.")
            .dsFont(.sm)
            .foregroundStyle(.textMuted)
        SettingsCard {
            ReorderableRows(
                ids: session.labels.map(\.id), onReorder: session.reorderLabels
            ) { id in
                if let label = session.labels.first(where: { $0.id == id }) {
                    HStack(spacing: Space.s3) {
                        Circle().fill(LabelColor.color(label.color)).frame(width: 12, height: 12)
                        Text(label.name).dsFont(.md).foregroundStyle(.textBody)
                        Spacer(minLength: 0)
                        ConfirmTrashButton(label: "Delete label \(label.name)", size: .sm) {
                            Task { await session.deleteLabel(label.id) }
                        }
                    }
                    .padding(.vertical, Space.s2)
                    .padding(.horizontal, Space.s4)
                }
            }
            VStack(alignment: .leading, spacing: Space.s2) {
                DSTextField(placeholder: "New label name", text: $newLabel)
                ColorSwatches(selected: $color)
                DSButton("Add label", icon: .plus, variant: .secondary, size: .sm) {
                    let name = newLabel.trimmingCharacters(in: .whitespaces)
                    newLabel = ""
                    Task { await session.createLabel(name: name, color: color) }
                }
                .disabled(newLabel.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(Space.s4)
        }
        SectionHeading(title: "Folders")
        SettingsCard {
            ReorderableRows(
                ids: session.folders.map(\.id), onReorder: session.reorderFolders
            ) { id in
                if let folder = session.folders.first(where: { $0.id == id }) {
                    HStack(spacing: Space.s3) {
                        Icon.folder.image(16).foregroundStyle(.textMuted)
                        Text(folder.name).dsFont(.md).foregroundStyle(.textBody)
                        Spacer(minLength: 0)
                        ConfirmTrashButton(label: "Delete folder \(folder.name)", size: .sm) {
                            Task { await session.deleteFolder(folder.id) }
                        }
                    }
                    .padding(.vertical, Space.s2)
                    .padding(.horizontal, Space.s4)
                }
            }
            VStack(alignment: .leading, spacing: Space.s2) {
                DSTextField(placeholder: "New folder name", text: $newFolder)
                DSButton("Add folder", icon: .plus, variant: .secondary, size: .sm) {
                    let name = newFolder.trimmingCharacters(in: .whitespaces)
                    newFolder = ""
                    Task { await session.createFolder(name: name) }
                }
                .disabled(newFolder.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(Space.s4)
        }
        if !session.folders.isEmpty {
            SettingsCard {
                SettingsRow(
                    title: "Open on start",
                    detail: "Where this account opens on this device. Another device keeps its own choice.",
                    stacked: true
                ) {
                    Picker(
                        "Open on start",
                        selection: Binding(get: { session.startFolderID }, set: { session.setStartFolder($0) })
                    ) {
                        Text("Inbox").tag(String?.none)
                        ForEach(session.folders, id: \.id) { folder in
                            Text(folder.name).tag(String?.some(folder.id))
                        }
                    }
                    .tint(.textBody)
                }
            }
        }
        FilingSection(session: session)
    }
}

/// How filing and swiping behave, and the senders whose new mail is filed for you. Synced across
/// your devices.
private struct FilingSection: View {
    let session: MailSession
    @State private var showingRules = false

    var body: some View {
        let filing = session.swipeFiling
        SectionHeading(title: "Filing and swiping")
        SettingsCard {
            SettingsRow(
                title: "Ask about the sender's other mail",
                detail:
                    "After you move mail to a folder, one message or several, ask whether the same senders' other mail and new mail should go there too."
            ) {
                DSToggle(
                    title: "Ask about the sender's other mail",
                    isOn: Binding(
                        get: { filing.asksAboutSender },
                        set: { on in Task { await session.setAsksAboutSender(on) } }))
            }
            SettingsRow(
                title: "Full swipe left archives",
                detail: "Swiping a message all the way left archives it instead of deleting it."
            ) {
                DSToggle(
                    title: "Full swipe left archives",
                    isOn: Binding(
                        get: { filing.fullSwipeArchives },
                        set: { on in Task { await session.setFullSwipeArchives(on) } }))
            }
            SettingsRow(title: "Sender rules", detail: rulesDetail(filing.rules.count), stacked: true) {
                DSButton("Manage sender rules", variant: .secondary, size: .sm) { showingRules = true }
            }
        }
        .sheet(isPresented: $showingRules) {
            NavigationStack { SenderRulesView(session: session) }
        }
    }

    private func rulesDetail(_ count: Int) -> String {
        switch count {
        case 0: "None yet. When you move a message and choose to always move that sender's mail, it shows here."
        case 1: "1 sender's new mail goes straight to a folder."
        default: "\(count) senders' new mail goes straight to a folder."
        }
    }
}

/// The rules under their folders: tap a folder to see its senders, each with a way to stop.
private struct SenderRulesView: View {
    let session: MailSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let groups = session.swipeFiling.rulesByFolder(session.folders)
        List {
            if groups.isEmpty {
                Text("No sender rules yet.").dsFont(.sm).foregroundStyle(.textMuted)
            }
            ForEach(groups, id: \.folder?.id) { group in
                NavigationLink {
                    FolderRulesView(session: session, folderID: group.folder?.id)
                } label: {
                    HStack(spacing: Space.s3) {
                        Icon.folder.image(16).foregroundStyle(.textMuted)
                        Text(group.folder?.name ?? "Deleted folders").dsFont(.md).foregroundStyle(.textBody)
                        Spacer(minLength: 0)
                        Text("\(group.rules.count)").dsFont(.sm).foregroundStyle(.textMuted)
                    }
                }
            }
        }
        .navigationTitle("Sender rules")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

/// One folder's senders. Removing one stops filing their new mail; nothing already filed moves.
private struct FolderRulesView: View {
    let session: MailSession
    /// Nil is the rules whose folder was deleted.
    let folderID: String?

    var body: some View {
        let rules = session.filingRules(in: folderID)
        List {
            Section {
                if rules.isEmpty {
                    Text("No senders are filed here now.").dsFont(.sm).foregroundStyle(.textMuted)
                }
                ForEach(rules, id: \.sender) { rule in
                    HStack(spacing: Space.s3) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.name(for: rule.sender)).dsFont(.md).foregroundStyle(.textBody).lineLimit(1)
                            if session.name(for: rule.sender) != rule.sender {
                                Text(rule.sender).dsFont(.sm).foregroundStyle(.textMuted).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        ConfirmTrashButton(label: "Stop filing mail from \(rule.sender)", size: .sm) {
                            Task { await session.removeFilingRule(rule.sender) }
                        }
                    }
                }
            } footer: {
                Text(
                    folderID == nil
                        ? "These folders were deleted, so nothing is filed for these senders. Removing them tidies up."
                        : "Removing a sender stops filing their new mail here. Mail already here stays."
                )
            }
        }
        .navigationTitle(session.filingRulesTitle(folderID))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AccountTab: View {
    @Environment(AppModel.self) private var model
    let session: MailSession
    @State private var showingAcknowledgements = false

    var body: some View {
        Text("Manage your identity and session on this device.").dsFont(.md).foregroundStyle(.textMuted)
        if let usage = session.storageUsage {
            SectionHeading(title: "Storage")
            SettingsCard {
                SettingsRow(
                    title: "\(MailView.formatBytes(usage.usedBytes)) used",
                    detail: usage.quotaBytes > 0
                        ? "Of \(MailView.formatBytes(usage.quotaBytes))." : "No limit on this server."
                ) { EmptyView() }
            }
        }
        SectionHeading(title: "Mailbox")
        SettingsCard {
            SettingsRow(title: "Signed in as", detail: "This identity signs and decrypts your mail.", stacked: true) {
                HStack(spacing: Space.s2) {
                    Text(session.address).dsMono(.sm).foregroundStyle(.textBody).lineLimit(1).textSelection(.enabled)
                    DSIconButton(.copy, label: "Copy your address", size: .sm) {
                        UIPasteboard.general.string = session.address
                    }
                }
            }
            SettingsRow(
                title: "Keep deleted mail",
                detail:
                    "Deleted messages wait in Deleted for this long, where you can restore them, and are then deleted for good. Synced across your devices.",
                stacked: true
            ) {
                Picker(
                    "Keep deleted mail for",
                    selection: Binding(
                        get: { session.trashDays },
                        set: { days in Task { await session.setTrashDays(days) } })
                ) {
                    ForEach(1...7, id: \.self) { days in
                        Text(days == 1 ? "1 day" : "\(days) days").tag(days)
                    }
                }
                .tint(.textBody)
            }
            SettingsRow(
                title: "Sign out",
                detail: "Locks this account on this device and ends the session. It stays available to unlock again.",
                stacked: true
            ) {
                DSButton("Sign out", icon: .logOut, variant: .danger, size: .sm) {
                    Task { await model.signOut() }
                }
            }
            SettingsRow(title: "Acknowledgements", detail: "Open-source software in this app.", stacked: true) {
                DSButton("View", variant: .secondary, size: .sm) { showingAcknowledgements = true }
            }
        }
        .sheet(isPresented: $showingAcknowledgements) {
            NavigationStack { AcknowledgementsView() }
        }
    }
}

/// Exporting the account's key, as the web's KeyExport does it: the passcode and Export, then
/// the saved file with the passcode still up. Nothing unlocks first, because an open account's
/// keys are already unlocked here.
private struct KeyExportSheet: View {
    let export: KeyExport
    let onStored: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var saved = false
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s4) {
                    Group {
                        if saved {
                            Text("Saved as \(export.filename). This is the last time the passcode is shown.")
                        } else {
                            Text(
                                "Your key will be saved to a file, encrypted with this passcode. To bring your key back on another device you need both the file and the passcode."
                            )
                        }
                    }
                    .dsFont(.sm)
                    .foregroundStyle(.textMuted)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: Space.s2) {
                        Text(export.passcode)
                            .dsMono(.md)
                            .tracking(0.5)
                            .foregroundStyle(.textStrong)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("Passcode")
                            .accessibilityValue(export.passcode)
                        DSButton(
                            copied ? "Copied" : "Copy", icon: copied ? Icon.check : Icon.copy, variant: .secondary,
                            size: .sm
                        ) {
                            UIPasteboard.general.string = export.passcode
                            copied = true
                        }
                    }
                    .padding(Space.s3)
                    .background(.surfaceSunken, in: .dsCard)
                    .dsBorder(.borderDefault)

                    Callout(
                        tone: .warning,
                        text:
                            "Important: save this passcode somewhere safe, preferably not together with your key file. It is the only way to open the file, and nobody can recover it for you."
                    )
                    if let error { Callout(tone: .danger, text: error) }

                    if saved {
                        DSButton("I've stored the passcode somewhere safe", size: .lg, fullWidth: true) {
                            onStored()
                            dismiss()
                        }
                    } else {
                        DSButton("Export", size: .lg, fullWidth: true) {
                            error = nil
                            saving = true
                        }
                    }
                }
                .padding(Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(.surfacePage)
            .navigationTitle(saved ? "Key exported" : "Export your key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Before the file is saved, closing just closes. After, the only way out is saying
                // the passcode is stored: this is the last place it exists.
                if !saved {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
            }
        }
        .interactiveDismissDisabled(saved)
        .fileExporter(
            isPresented: $saving, document: FileDocumentData(data: export.data, filename: export.filename),
            contentType: .json, defaultFilename: export.filename
        ) { result in
            switch result {
            case .success: saved = true
            case .failure(let failure): error = "The file couldn't be saved: \(failure.localizedDescription)"
            }
        }
    }
}
