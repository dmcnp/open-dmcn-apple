import DMCNKit
import SwiftUI

/// The main column in the mail section: the list for the chosen view, or the open message.
struct MailColumn: View {
    let session: MailSession
    /// Wide enough for the list and the open message side by side. Narrow, one replaces the other.
    var wide = false

    /// Off until the wide layout is finished: an iPhone stays upright (Info.plist), and an iPad
    /// shows one or the other, as a phone does. Turn it on together with landscape on iPhone.
    static let splitsWhenWide = false
    /// The width from which the two sit side by side: a phone on its side, and any tablet.
    static let splitWidth: CGFloat = 700
    private static let listWidth: CGFloat = 340

    var body: some View {
        Group {
            if wide {
                HStack(spacing: 0) {
                    ZStack(alignment: .bottomTrailing) {
                        list
                        if !session.isSelecting { composeButton }
                    }
                    .frame(width: Self.listWidth)
                    Rectangle().fill(.borderDefault).frame(width: 1)
                    if let open = session.openMessage {
                        MessageReader(session: session, reader: open, inPane: true).id(open.id)
                    } else {
                        EmptyState(icon: .mail, text: "Choose a message to read it here.")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.surfacePage)
                    }
                }
            } else {
                ZStack(alignment: .bottomTrailing) {
                    if let open = session.openMessage {
                        MessageReader(session: session, reader: open)
                            .id(open.id)
                            .transition(.move(edge: .trailing))
                    } else {
                        list
                    }
                    if session.openMessage == nil, !session.isSelecting { composeButton }
                }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let notice = session.undoNotice {
                UndoBanner(session: session, notice: notice)
                    // Clear of the compose button while the list shows.
                    .padding(.trailing, session.openMessage == nil || wide ? 88 : Space.s4)
                    .frame(maxWidth: wide ? Self.listWidth : nil, alignment: .leading)
                    .padding(.leading, Space.s4)
                    .padding(.bottom, Space.s5 + 4)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.normal, value: session.openMessage?.id)
        .animation(Motion.normal, value: session.undoNotice?.id)
        // Here rather than on the list: the open message files too. Hung on an empty view of its own
        // so its plain text colour doesn't reach anything else.
        .background { FilingQuestion(session: session).tint(.textStrong) }
    }

    @ViewBuilder private var list: some View {
        if session.folder == .drafts {
            DraftList(session: session)
        } else {
            MailList(session: session)
        }
    }

    private var composeButton: some View {
        Button {
            session.compose()
        } label: {
            Icon.pencil.image(22)
                .foregroundStyle(.textOnBrand)
                .frame(width: 56, height: 56)
                .background(.brand, in: .dsCard)
                .dsShadow()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Compose")
        .padding(Space.s5)
    }
}

struct MailList: View {
    let session: MailSession
    @State private var folderFor: MailSession.FilingTarget?
    @State private var labelFor: MailSession.FilingTarget?
    @State private var showingRequests = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s3) {
                if session.isSelecting {
                    DSButton("Cancel", variant: .ghost, size: .sm) { session.stopSelecting() }
                    Text(session.selectionTitle)
                        .dsFont(.md, .semibold)
                        .foregroundStyle(.textStrong)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                    DSButton(session.allSelected ? "Select none" : "Select all", variant: .ghost, size: .sm) {
                        session.toggleSelectAll()
                    }
                } else {
                    PageTitle(title: session.folderTitle, count: session.isLocked ? nil : session.rowCountText)
                    Spacer(minLength: 0)
                    // Words, not the double tick: that icon reads as "mark all read" here and in
                    // most mail apps, and the selection bar uses it for just that.
                    if session.canSelect {
                        DSButton("Select", variant: .ghost, size: .sm) { session.startSelecting() }
                    }
                    DSIconButton(.refresh, label: "Refresh", size: .sm) { Task { await session.refresh() } }
                }
            }
            .padding(.horizontal, Space.s4)
            .padding(.vertical, Space.s3)
            .background(.surfaceCard)
            .overlay(alignment: .bottom) { Rectangle().fill(.borderDefault).frame(height: 1) }

            if session.folder == .deleted {
                listNote(session.deletedNote)
            }
            if let progress = session.searchProgressNote {
                listNote(progress)
            }

            List {
                if session.needsApproval {
                    UnapprovedDeviceNotice(session: session).plainRow()
                }
                if let devices = session.devices {
                    if let opens = devices.recoveryOpensAt {
                        DeviceNotice(
                            title: "A device asked to join your account without approval",
                            text: "It can open your mail from \(opens.formatted(date: .long, time: .shortened)) "
                                + "unless you remove it.",
                            action: "Review devices"
                        ) {
                            devices.reviewRequested = true
                            session.section = .settings
                        }
                        .plainRow()
                    }
                    if !devices.pendingRequests.isEmpty {
                        DeviceNotice(
                            title: "Device requests",
                            text: devices.pendingRequests.count == 1
                                ? "A device is asking to use this account."
                                : "\(devices.pendingRequests.count) devices are asking to use this account.",
                            action: "Review"
                        ) {
                            showingRequests = true
                        }
                        .plainRow()
                    }
                }
                if let error = session.listError {
                    Text(error)
                        .dsFont(.sm)
                        .foregroundStyle(.danger)
                        .padding(Space.s3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.dangerSubtle, in: .dsCard)
                        .padding(Space.s4)
                        .plainRow()
                }
                if session.showsLoading {
                    // At the top of the list, where the pull-to-refresh spinner appears.
                    LoadingSpinner(label: "Loading mail")
                        .frame(maxWidth: .infinity, minHeight: 72)
                        .plainRow()
                } else if session.isSorting {
                    EmptyView()
                } else if session.rows.isEmpty {
                    if !session.isLocked {
                        EmptyState(icon: session.emptyIcon.designIcon, text: session.emptyText).plainRow()
                    }
                } else {
                    ForEach(session.rows) { row in
                        HStack(spacing: 0) {
                            if session.isSelecting {
                                SelectMark(selected: session.isSelected(row)).padding(.leading, Space.s4)
                            }
                            MailRowView(row: row, caution: session.filedByAddressOnly(row))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if session.isSelecting {
                                session.toggleSelected(row)
                            } else {
                                session.open(row)
                            }
                        }
                        .accessibilityAddTraits(session.isSelected(row) ? .isSelected : [])
                        .plainRow()
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if !session.isSelecting { sortButtons(row) }
                        }
                        // No full swipe in Deleted: from there, Delete is for good.
                        .swipeActions(edge: .trailing, allowsFullSwipe: !row.inDeleted) {
                            if !session.isSelecting { tidyButtons(row) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(.surfacePage)
            .refreshable { await session.refresh() }

            if session.isSelecting {
                SelectionBar(session: session)
            }
        }
        .modifier(FilingSheets(session: session, folderFor: $folderFor, labelFor: $labelFor))
        .sheet(isPresented: $showingRequests) {
            if let devices = session.devices {
                DeviceRequestsSheet(devices: devices)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    /// Swipe right: Folder, then Label. A full swipe takes the first, so it opens the folder list.
    @ViewBuilder private func sortButtons(_ row: MailRow) -> some View {
        if session.canFile(row) {
            swipeButton("Folder", icon: .folder, tint: .brand) { folderFor = .init(row) }
        }
        if session.canLabel(row) {
            swipeButton("Label", icon: .tag, tint: .info) { labelFor = .init(row) }
        }
    }

    /// Swipe left. The system puts the first button at the edge, and a full swipe takes it: Delete,
    /// or Archive for those who chose it. Deleted mail offers a permanent delete and Restore.
    @ViewBuilder private func tidyButtons(_ row: MailRow) -> some View {
        if row.inDeleted {
            swipeButton("Delete forever", icon: .trash, tint: .danger, role: .destructive) {
                session.deleteForever(row)
            }
            swipeButton("Restore", icon: .undo, tint: .textMuted) { session.restore(row) }
        } else if row.isSent {
            deleteButton(row)
        } else if session.swipeFiling.fullSwipeArchives {
            archiveButton(row)
            deleteButton(row)
        } else {
            deleteButton(row)
            archiveButton(row)
        }
    }

    private func deleteButton(_ row: MailRow) -> some View {
        swipeButton("Delete", icon: .trash, tint: .danger, role: .destructive) { session.trash(row) }
    }

    private func archiveButton(_ row: MailRow) -> some View {
        swipeButton(row.inArchive ? "Unarchive" : "Archive", icon: .archive, tint: .textMuted) {
            session.toggleArchive(row)
        }
    }

    private func swipeButton(
        _ title: String, icon: Icon, tint: Color, role: ButtonRole? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            Label {
                Text(title)
            } icon: {
                icon.image(20)
            }
        }
        .tint(tint)
    }

    private func listNote(_ text: String) -> some View {
        Text(text)
            .dsFont(.sm)
            .foregroundStyle(.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.s4)
            .padding(.vertical, Space.s2)
            .background(.surfaceCard)
            .overlay(alignment: .bottom) { Rectangle().fill(.borderSubtle).frame(height: 1) }
    }
}

/// The round mark beside each row while choosing messages.
private struct SelectMark: View {
    let selected: Bool

    var body: some View {
        ZStack {
            Circle().strokeBorder(selected ? Color.brand : Color.borderDefault, lineWidth: 1.5)
            if selected {
                Circle().fill(Color.brand)
                Icon.check.image(12).foregroundStyle(Color.textOnBrand)
            }
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// What can be done to the chosen messages at once. What it offers follows from what's chosen
/// (`MailSession.selectionCanFile` and the rest); the bar decides nothing itself.
private struct SelectionBar: View {
    let session: MailSession

    var body: some View {
        let none = session.selection.isEmpty
        HStack(spacing: Space.s2) {
            if session.selectionInDeleted {
                DSButton("Restore", icon: .undo, variant: .secondary, size: .sm) { session.restoreSelected() }
                Spacer(minLength: 0)
            } else {
                if session.selectionCanFile || none {
                    DSIconButton(
                        session.selectionHasUnread || none ? .checkCheck : .mail,
                        label: session.selectionHasUnread || none ? "Mark as read" : "Mark as unread"
                    ) { session.markSelected(read: session.selectionHasUnread) }
                    .disabled(none)
                    DSIconButton(
                        .archive, label: session.selectionAllArchived ? "Move out of Archive" : "Archive"
                    ) { session.archiveSelected() }
                    .disabled(none)
                    moveMenu.disabled(none)
                    labelMenu.disabled(none)
                }
                Spacer(minLength: 0)
                DSIconButton(.trash, label: "Delete", tint: .danger) { session.trashSelected() }
                    .disabled(!session.selectionCanTrash)
            }
        }
        .padding(.horizontal, Space.s4)
        .padding(.vertical, Space.s2)
        .background(.surfaceCard)
        .overlay(alignment: .top) { Rectangle().fill(.borderDefault).frame(height: 1) }
    }

    private var moveMenu: some View {
        Menu {
            if session.folder != .inbox {
                Button("Inbox") { session.fileSelected(in: nil) }
            }
            ForEach(session.folders, id: \.id) { folder in
                if session.folder != .folder(folder.id) {
                    Button(folder.name) { session.fileSelected(in: folder.id) }
                }
            }
        } label: {
            Icon.folder.image(18)
                .foregroundStyle(.textMuted)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Move to folder")
    }

    private var labelMenu: some View {
        Menu {
            if session.labels.isEmpty {
                Text("No labels yet")
            }
            ForEach(session.labels, id: \.id) { label in
                Button {
                    session.toggleLabelOnSelected(label.id)
                } label: {
                    if session.selectionHasLabel(label.id) {
                        Label(label.name, systemImage: "checkmark")
                    } else {
                        Text(label.name)
                    }
                }
            }
        } label: {
            Icon.tag.image(18)
                .foregroundStyle(.textMuted)
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Label")
    }
}

/// "Move mail from Ada to Projects?", or for several chosen messages, "Move mail from these 3
/// senders to Projects?" An alert, not a confirmation dialog: on a phone that shows as a popover,
/// which hides Cancel.
private struct FilingQuestion: View {
    let session: MailSession

    var body: some View {
        Color.clear.alert(
            session.filingOffer?.title ?? "",
            isPresented: Binding(
                get: { session.filingOffer != nil },
                set: { if !$0 { session.dismissFilingOffer() } }),
            presenting: session.filingOffer
        ) { offer in
            Button(offer.answer) {
                Task { await session.acceptFilingOffer(offer) }
            }
            Button(offer.onlyThese) { session.fileOnlyThis(offer) }
            Button("Cancel", role: .cancel) {}
        } message: { offer in
            Text(offer.summary)
        }
    }
}

/// "Moved to Deleted · Undo", for a few seconds after deleting or archiving.
private struct UndoBanner: View {
    let session: MailSession
    let notice: MailSession.UndoNotice

    var body: some View {
        HStack(spacing: Space.s3) {
            Text(notice.text)
                .dsFont(.md, .medium)
                .foregroundStyle(.surfaceCard)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button {
                session.undo(notice)
            } label: {
                Text("Undo")
                    .dsFont(.md, .semibold)
                    .foregroundStyle(.surfaceCard)
                    .padding(.horizontal, Space.s2)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, Space.s4)
        .padding(.trailing, Space.s2)
        .frame(minHeight: 48)
        .background(.textStrong, in: .dsCard)
        .dsShadow()
        .task(id: notice.id) {
            try? await Task.sleep(for: .seconds(6))
            session.dismissUndo(notice)
        }
    }
}

/// The folder and label pickers, for the list's swipe and the open message alike.
struct FilingSheets: ViewModifier {
    let session: MailSession
    @Binding var folderFor: MailSession.FilingTarget?
    @Binding var labelFor: MailSession.FilingTarget?
    /// What was chosen, acted on once the sheet is gone so the follow-up question can show.
    @State private var chosen: (target: MailSession.FilingTarget, choice: FolderPicker.Choice)?

    func body(content: Content) -> some View {
        content
            .sheet(
                item: $folderFor,
                onDismiss: {
                    guard let chosen else { return }
                    self.chosen = nil
                    switch chosen.choice {
                    case .folder(let id): session.file(chosen.target, in: id)
                    case .new(let name): Task { await session.createFolder(name: name, andFile: chosen.target) }
                    }
                }
            ) { target in
                let choices = session.filingChoices(for: target)
                FolderPicker(includeInbox: choices.includeInbox, folders: choices.folders) { choice in
                    chosen = (target, choice)
                    folderFor = nil
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $labelFor) { target in
                LabelPicker(session: session, target: target)
                    .presentationDetents([.medium, .large])
            }
    }
}

/// Every folder, and the Inbox to put something back, with a way to make a new folder on the spot.
struct FolderPicker: View {
    enum Choice {
        /// Nil is the Inbox.
        case folder(String?)
        case new(String)
    }

    let includeInbox: Bool
    let folders: [FolderDef]
    let pick: (Choice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            List {
                if naming {
                    Section {
                        HStack(spacing: Space.s3) {
                            Icon.folder.image(18).foregroundStyle(.textMuted)
                            TextField("New folder name", text: $name)
                                .focused($nameFocused)
                                .submitLabel(.done)
                                .onSubmit(create)
                                .onAppear(perform: focusName)
                            Button("Create", action: create)
                                .disabled(trimmed.isEmpty)
                        }
                    }
                }
                Section {
                    if includeInbox {
                        choice(icon: .inbox, name: "Inbox") { pick(.folder(nil)) }
                    }
                    ForEach(folders, id: \.id) { folder in
                        choice(icon: .folder, name: folder.name) { pick(.folder(folder.id)) }
                    }
                }
            }
            .navigationTitle("Move to folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        naming = true
                    } label: {
                        Label("New folder", systemImage: "folder.badge.plus")
                    }
                }
            }
        }
    }

    private func create() {
        guard !trimmed.isEmpty else { return }
        pick(.new(trimmed))
    }

    /// Once the field is on screen: focus asked for in the tap that adds it is dropped (#17).
    private func focusName() {
        Task { nameFocused = true }
    }

    private func choice(icon: Icon, name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.s3) {
                icon.image(18).foregroundStyle(.textMuted)
                Text(name).dsFont(.md).foregroundStyle(.textBody)
            }
        }
    }
}

/// Every label, ticked where the message has it. A tap puts it on or takes it off; the sheet stays
/// open for the next.
struct LabelPicker: View {
    let session: MailSession
    let target: MailSession.FilingTarget
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var name = ""
    @State private var color = LabelColor.choices[0]
    @FocusState private var nameFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        let applied = session.labelIDs(of: target)
        NavigationStack {
            List {
                if naming {
                    Section {
                        TextField("New label name", text: $name)
                            .focused($nameFocused)
                            .submitLabel(.done)
                            .onSubmit(create)
                            .onAppear(perform: focusName)
                        ColorSwatches(selected: $color)
                        Button("Create", action: create)
                            .disabled(trimmed.isEmpty)
                    }
                }
                Section {
                    if session.labels.isEmpty, !naming {
                        Text("No labels yet. Make one with the button above.")
                            .dsFont(.sm)
                            .foregroundStyle(.textMuted)
                    }
                    ForEach(session.labels, id: \.id) { label in
                        Button {
                            session.toggleLabel(label.id, on: target)
                        } label: {
                            HStack(spacing: Space.s3) {
                                Circle().fill(LabelColor.color(label.color)).frame(width: 12, height: 12)
                                Text(label.name).dsFont(.md).foregroundStyle(.textBody)
                                Spacer(minLength: 0)
                                if applied.contains(label.id) {
                                    Icon.check.image(16).foregroundStyle(.brand)
                                }
                            }
                        }
                        .accessibilityAddTraits(applied.contains(label.id) ? .isSelected : [])
                    }
                }
            }
            .navigationTitle("Labels")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        naming = true
                    } label: {
                        Label("New label", systemImage: "plus")
                    }
                }
            }
        }
    }

    private func create() {
        guard !trimmed.isEmpty else { return }
        let (name, color) = (trimmed, color)
        self.name = ""
        naming = false
        Task { await session.createLabel(name: name, color: color, andApply: target) }
    }

    /// Once the field is on screen: focus asked for in the tap that adds it is dropped (#17).
    private func focusName() {
        Task { nameFocused = true }
    }
}

extension View {
    /// A list row with no system chrome: the row draws its own surface and rule.
    fileprivate func plainRow() -> some View {
        listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
}

/// One message in a list. Two lines and a snippet, as the web's phone layout.
struct MailRowView: View {
    let row: MailRow
    /// Filed by an address nothing checked: see `MailSession.filedByAddressOnly`.
    var caution = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Space.s2) {
                if row.isUnread {
                    Circle().fill(.brand).frame(width: 8, height: 8).accessibilityLabel("Unread")
                }
                KindIcon(kind: row.kind, trusted: row.trustedSender).padding(.trailing, 2)
                Text(row.who)
                    .dsFont(.md, row.isUnread ? .bold : .medium)
                    .foregroundStyle(.textStrong)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let deliveredTo = row.deliveredTo {
                    Text("to \(deliveredTo)")
                        .dsMono(.xs)
                        .foregroundStyle(.textMuted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                if caution {
                    Text("UNCHECKED")
                        .dsFont(.xxs, .semibold)
                        .foregroundStyle(.danger)
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .background(.dangerSubtle, in: .dsCard)
                        .accessibilityLabel("Filed by address only. This sender wasn't checked.")
                } else if row.isNewSender {
                    SmallTag(text: "NEW", weight: .semibold)
                }
                if row.isStarred {
                    Icon.starFill.image(14).foregroundStyle(.warning).accessibilityLabel("Starred")
                }
                Text(row.when).dsFont(.xs).foregroundStyle(.textMuted)
            }
            HStack(spacing: Space.s2) {
                if let place = row.place { SmallTag(text: place, weight: .medium) }
                Text(row.subject)
                    .dsFont(.md)
                    .foregroundStyle(.textStrong)
                    .lineLimit(1)
            }
            if let snippet = row.snippet {
                Text(snippet).dsFont(.sm).foregroundStyle(.textMuted).lineLimit(1)
            }
        }
        .padding(.horizontal, Space.s4)
        .padding(.vertical, Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surfaceCard)
        .overlay(alignment: .bottom) { Rectangle().fill(.borderSubtle).frame(height: 1) }
    }
}

private struct SmallTag: View {
    let text: String
    let weight: Font.Weight

    var body: some View {
        Text(text)
            .dsFont(.xxs, weight)
            .foregroundStyle(.textMuted)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .background(.surfaceSunken, in: .dsCard)
            .dsBorder()
    }
}

/// Which network a person is on, in one glyph. A teal shield is a DMCN identity, a blue one a
/// contact whose key still holds, and a muted envelope legacy email, which has no encryption to
/// claim however trusted the sender. An unknown kind holds the space, so rows don't shift.
struct KindIcon: View {
    let kind: SenderKind
    var trusted = false
    var size: CGFloat = 14

    var body: some View {
        switch kind {
        case .dmcn:
            Icon.shieldCheck.image(size)
                .foregroundStyle(trusted ? Color.trustContact : .trustDMCN)
                .accessibilityHidden(false)
                .accessibilityLabel(trusted ? "Trusted contact" : "DMCN identity")
        case .legacy:
            Icon.mail.image(size)
                .foregroundStyle(.textMuted)
                .accessibilityHidden(false)
                .accessibilityLabel("Legacy email")
        case .unknown:
            Color.clear.frame(width: size, height: size)
        }
    }
}

/// The saved drafts. Drafts aren't mail, so their folder is a list of its own.
struct DraftList: View {
    let session: MailSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.s3) {
                PageTitle(
                    title: "Drafts",
                    count: session.drafts.count == 1 ? "1 draft" : "\(session.drafts.count) drafts")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.s4)
            .padding(.vertical, Space.s3)
            .background(.surfaceCard)
            .overlay(alignment: .bottom) { Rectangle().fill(.borderDefault).frame(height: 1) }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(session.drafts, id: \.id) { draft in
                        HStack(alignment: .top, spacing: Space.s3) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                                    Text(session.draftRecipients(draft))
                                        .dsFont(.md, .medium)
                                        .foregroundStyle(.textStrong)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(session.draftWhen(draft)).dsFont(.xs).foregroundStyle(.textMuted)
                                }
                                Text(draft.subject.isEmpty ? "(no subject)" : draft.subject)
                                    .dsFont(.md)
                                    .foregroundStyle(.textStrong)
                                    .lineLimit(1)
                                if !draft.snippet.isEmpty {
                                    Text(draft.snippet).dsFont(.sm).foregroundStyle(.textMuted).lineLimit(1)
                                }
                            }
                            ConfirmTrashButton(label: "Discard draft", size: .sm) { session.discardDraft(draft) }
                        }
                        .padding(.horizontal, Space.s4)
                        .padding(.vertical, Space.s3)
                        .background(.surfaceCard)
                        .overlay(alignment: .bottom) { Rectangle().fill(.borderSubtle).frame(height: 1) }
                        .contentShape(Rectangle())
                        .onTapGesture { session.openDraft(draft) }
                    }
                }
            }
            .background(.surfacePage)
        }
    }
}

/// What a device sees when it holds the account's keys and the mailbox doesn't have it on its
/// list: what's wrong, and the way to ask a device that is on the list to let it on. The web's
/// UnapprovedDeviceNotice is the other half.
private struct UnapprovedDeviceNotice: View {
    @Environment(AppModel.self) private var model
    let session: MailSession
    @State private var confirmingRecovery = false

    private var address: String { session.address }
    private var recovery: DevicesModel.Recovery { session.devices?.recovery ?? .idle }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            if case .waiting(let code, _) = model.pairing {
                Text("Type the last four digits on a device you already use")
                    .dsFont(.sm, .semibold)
                    .foregroundStyle(.textBody)
                Text(code)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.textBody)
                    .textSelection(.enabled)
                    .accessibilityLabel("Code \(code)")
                note(
                    "Open \(address) on a device where you're already signed in. "
                        + "It shows a request from this device and asks for these digits. "
                        + "This screen opens your mail once it's approved.")
                DSButton("Cancel", variant: .secondary, size: .sm) { model.stopPairing() }
            } else if case .waiting(let until) = recovery {
                waiting(until: until)
            } else {
                Text("This device isn't approved for \(address)")
                    .dsFont(.sm, .semibold)
                    .foregroundStyle(.textBody)
                note(
                    "It has the account's keys, but the mailbox only opens on devices you have approved. "
                        + "To use it, pair it: you'll see a code here and type its last four digits "
                        + "on a device that still has access.")
                switch recovery {
                case .cancelled:
                    note("Another device on this account cancelled this device's request to join.", strong: true)
                case .disabled:
                    note("This account does not let a device join without approval from another device.")
                case .failed:
                    note("The request to join could not be sent. Try again in a moment.")
                default:
                    EmptyView()
                }
                if case .failed(let why) = model.pairing {
                    Text(why).dsFont(.sm).foregroundStyle(.danger).fixedSize(horizontal: false, vertical: true)
                }
                pairButton(variant: .primary)
                if let devices = session.devices, recovery != .disabled, model.pairing != .asking {
                    if devices.isBusy {
                        ProgressView()
                    } else {
                        DSButton("I don't have another device", variant: .secondary, size: .sm) {
                            confirmingRecovery = true
                        }
                    }
                }
            }
        }
        .padding(Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.warningSubtle, in: .dsCard)
        .padding(Space.s4)
        .alert("Join without another device?", isPresented: $confirmingRecovery) {
            Button("Cancel", role: .cancel) {}
            Button("Ask to join") {
                Task {
                    await session.devices?.askToJoin()
                    // A mailbox that had no device takes this one at once, and then it opens.
                    await session.refresh()
                }
            }
        } message: {
            Text(
                "If every other device on this account is gone, this device can ask to join by itself. "
                    + "It has to wait before it can open your mail. Any device still on the account "
                    + "will see the request and can cancel it during that time. "
                    + "If you still have another device, pair from it instead. It is quicker.")
        }
    }

    /// This device asked to join by itself and is inside the wait, or just past it.
    @ViewBuilder private func waiting(until: Date?) -> some View {
        if let until, Date() >= until {
            Text("The wait is over").dsFont(.sm, .semibold).foregroundStyle(.textBody)
            DSButton("Open my mail", size: .sm) { Task { await session.refresh() } }
        } else {
            Text(
                until.map { "This device can open your mail from \($0.formatted(date: .long, time: .shortened))" }
                    ?? "This device has asked to join and is waiting"
            )
            .dsFont(.sm, .semibold)
            .foregroundStyle(.textBody)
            .fixedSize(horizontal: false, vertical: true)
            note("If you find another device before then, you can still pair from it.")
            if case .failed(let why) = model.pairing {
                Text(why).dsFont(.sm).foregroundStyle(.danger).fixedSize(horizontal: false, vertical: true)
            }
            pairButton(variant: .secondary)
        }
    }

    @ViewBuilder private func pairButton(variant: DSButtonStyle.Variant) -> some View {
        if model.pairing == .asking {
            ProgressView()
        } else {
            DSButton("Pair this device", variant: variant, size: .sm) { model.askToPair() }
        }
    }

    private func note(_ text: String, strong: Bool = false) -> some View {
        Text(text)
            .dsFont(.sm, strong ? .semibold : .regular)
            .foregroundStyle(.textBody)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A row at the top of the mail list about the account's devices, with the one thing to do.
private struct DeviceNotice: View {
    let title: String
    let text: String
    let action: String
    let onAction: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Space.s3) {
            Icon.monitor.image(16).foregroundStyle(.warning).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).dsFont(.sm, .semibold).foregroundStyle(.textBody)
                Text(text).dsFont(.sm).foregroundStyle(.textBody)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            DSButton(action, variant: .secondary, size: .sm, action: onAction)
        }
        .padding(Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.warningSubtle, in: .dsCard)
        .padding(.horizontal, Space.s4)
        .padding(.top, Space.s4)
    }
}

/// The devices asking to be let onto this account. The web's is DeviceRequests.
///
/// Each shows the first two groups of its code. The last is only on the new device's screen, so
/// typing it here is proof the person read it there and didn't wave the request through.
private struct DeviceRequestsSheet: View {
    let devices: DevicesModel
    @Environment(\.dismiss) private var dismiss
    @State private var typed: [String: String] = [:]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text(
                        "Read the code on the new device and type its last four digits here. "
                            + "Approving sends your keys to that device, encrypted so only it can open them."
                    )
                    .dsFont(.sm)
                    .foregroundStyle(.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    if let name = devices.approved {
                        Callout(tone: .neutral, text: "\(name) can now open this mailbox.")
                    }
                    if let error = devices.error {
                        Callout(tone: .danger, text: error)
                    }
                    if devices.pendingRequests.isEmpty {
                        EmptyState(icon: .monitor, text: "No devices are asking to use this account.")
                    }
                    ForEach(devices.pendingRequests) { request in
                        card(request)
                    }
                }
                .padding(Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(.surfacePage)
            .navigationTitle("Device requests")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func card(_ request: IncomingPairingRequest) -> some View {
        let digits = typed[request.id] ?? ""
        let matches = request.isConfirmed(by: digits)
        return VStack(alignment: .leading, spacing: Space.s3) {
            HStack(spacing: Space.s2) {
                Icon.monitor.image(16).foregroundStyle(.textMuted)
                Text(request.name.isEmpty ? "New device" : request.name)
                    .dsFont(.md, .semibold)
                    .foregroundStyle(.textStrong)
                DSBadge(text: "Waiting", tone: .warning)
            }
            HStack(spacing: 6) {
                Text(request.shownCode + "-")
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.textStrong)
                TextField(
                    "0000",
                    text: Binding(
                        get: { digits },
                        set: { typed[request.id] = String($0.filter(\.isWholeNumber).prefix(4)) })
                )
                .font(.system(.title2, design: .monospaced).weight(.semibold))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .frame(width: 88)
                .padding(.vertical, 4)
                .dsBorder(digits.count == 4 && !matches ? .danger : .borderDefault)
                .accessibilityLabel("Last four digits of the code shown on the new device")
            }
            Text(
                matches
                    ? "Code matches."
                    : digits.count == 4
                        ? "That's not the code on the new device."
                        : "Type the last four digits shown on the new device."
            )
            .dsFont(.sm)
            .foregroundStyle(matches ? Color.success : digits.count == 4 ? .danger : .textMuted)
            HStack(spacing: Space.s2) {
                DSButton(devices.isBusy ? "Approving…" : "Approve", size: .sm) {
                    Task { await devices.approve(request, typed: digits) }
                }
                .disabled(!matches || devices.isBusy)
                DSButton("Dismiss", variant: .secondary, size: .sm) {
                    Task { await devices.dismiss(request) }
                }
                .disabled(devices.isBusy)
            }
        }
        .padding(Space.s4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.surfaceCard)
        .dsBorder(.borderDefault)
    }
}
