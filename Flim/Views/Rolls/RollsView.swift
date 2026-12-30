import SwiftUI

/// The Rolls tab, rebuilt around one idea (Rolls redesign, 2026-08-26): the screen should do
/// the thing its clocks are asking for. The roll closing soonest is a header with a primary
/// action (Shoot into this roll); the other open rolls are a picker, not a list; Ready to
/// reveal stays a loud transient band; developed rolls become an album grid. The visual
/// anatomy is the Darkroom's: band, meta line, film rack between dashed perforations.
///
/// One periodic redraw on the whole screen: a single TimelineView drives the active roll's
/// clock and every develop arc. Its tick is ADAPTIVE: 60s normally, 1s only when the closing
/// label is in its seconds form, because a seconds label on a minute tick is stale the moment
/// it draws. The archive is static; the Ready band is static (its arc is complete).
struct RollsView: View {
    @Environment(\.flimAccent) private var accent
    var scrollToTop: Int = 0
    /// A pending roll-photo push intent, owned by `MainTabView`, forwarded straight through to
    /// whichever `RollDetailView` the path pushes. See `RollPhotoIntent`'s own doc.
    var pendingPhotoIntent: Binding<RollPhotoIntent?> = .constant(nil)
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed
    @Environment(RollService.self) private var rolls
    @Environment(NotificationService.self) private var notifications
    @Environment(PhotoService.self) private var photos
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.deskLayout) private var deskLayout
    /// The roll in the right half on the Duo's open display (Blend 2, 6j); nil shows the default.
    @State private var dockedRollId: UUID?
    private var docksRoll: Bool { AppInfo.is17 && deskLayout == .open }
    @State private var showCreate = false
    @State private var showJoin = false
    @State private var invitedByNames: [UUID: String] = [:]
    @State private var inviteBusy: Set<UUID> = []
    @State private var inviteErrors: [UUID: String] = [:]
    /// Signed cover URLs keyed by STORAGE PATH, not by roll id.
    ///
    /// Keyed by roll id, changing a roll's cover left the old URL in place forever: the resolve
    /// below skips anything that already has an entry, and that roll did, pointing at the
    /// PREVIOUS cover. The new cover only appeared after a relaunch, when this started empty
    /// again. A signed URL belongs to a path, so keying it by path means a new cover is a new key
    /// and resolves on sight, while an unchanged one still costs nothing.
    @State private var coverURLs: [String: URL] = [:]
    @State private var loadError: String?
    @State private var rollToLeave: Roll?
    @State private var mutedRolls: Set<UUID> = []
    @State private var inviteShareRoll: Roll?
    /// Top-slot toast for a leave that failed server-side; a successful leave just needs the row
    /// gone, this is only for the failure the menu action can't otherwise report.
    @State private var toastMessage: String?
    @State private var toastDismiss: Task<Void, Never>?
    /// The roll in the header. Persisted per scene so returning from Camera does not reset the
    /// choice; `activeRoll` falls back to the soonest-closing roll when this develops, is left,
    /// or is deleted.
    @SceneStorage("rollsActiveRollId") private var activeRollIdRaw = ""
    /// Per-roll TOTAL shot counts for the racks and meta lines. Server-side counts, never a
    /// page length: `PhotoService`'s pagination doc and `RollDetailView.rollFullyPaged` both
    /// record undercounting bugs from exactly that.
    @State private var frameCounts: [UUID: Int] = [:]
    /// The signed-in member's own counts, for "you shot 4". Same server-side rule.
    @State private var myFrameCounts: [UUID: Int] = [:]
    /// The screen's width, measured once, for `DarkroomDayUnit.stripCapacity`.
    @State private var containerWidth: CGFloat = 0
    /// Bumped at the instant the active roll develops, purely to re-derive the bands; see
    /// the `.task(id:)` on the body.
    @State private var developTick = 0

    private func isCreator(_ roll: Roll) -> Bool { auth.currentUser?.id == roll.createdBy }

    // MARK: - The three bands

    /// Open rolls, soonest closing first. A developed roll is not shootable, so it is not
    /// a choice in the picker.
    private var openRolls: [Roll] {
        rolls.rolls.filter { !$0.isDeveloped }.sorted { $0.revealAt < $1.revealAt }
    }

    private var readyRolls: [Roll] {
        rolls.rolls.filter { isReadyToReveal($0) }
    }

    /// Developed and seen, newest reveal first.
    private var developedRolls: [Roll] {
        rolls.rolls.filter { $0.isDeveloped && !isReadyToReveal($0) }
            .sorted { $0.revealAt > $1.revealAt }
    }

    private var activeRoll: Roll? {
        openRolls.first { $0.id.uuidString == activeRollIdRaw } ?? openRolls.first
    }

    /// Side margin: 16 in 1.6, the desk's 24 in 1.7 (Blend 1, 3c), so rolls line up under the title.
    static var margin: CGFloat { AppInfo.is17 ? 24 : 16 }

    var body: some View {
        ZStack {
            DeskGround()

            if docksRoll, !rolls.rolls.isEmpty {
                // Board 6j: the list keeps the left half, the chosen roll stands right of the
                // fold, on the same margins as the Feed's docked comments (6g).
                GeometryReader { proxy in
                    let fold = max(0, (proxy.size.width - DeskTabBar.railSpace) / 2)
                    HStack(spacing: 0) {
                        listColumn
                            .frame(width: max(0, fold - 14))
                        // The roll screen keeps its own 20pt edge inside, so its content lands
                        // where the board's does (24pt inside a column 30pt past the list).
                        dockedRollPanel
                            .padding(.leading, 34)
                            .padding(.trailing, 24)
                    }
                }
            } else {
                listColumn
            }
        }
        // The bands (open / ready / developed) are derived in BODY, which TimelineView ticks
        // do not re-evaluate: without this, the moment the active roll develops the header
        // would sit on "0s left to shoot" with a dead verb until some other state changed.
        // Sleeping until the active roll's own reveal instant and bumping state re-derives
        // the bands right as the roll crosses over; `task(id:)` re-arms when the active roll
        // changes and cancels when the view goes away.
        .task(id: activeRoll?.revealAt) {
            guard let revealAt = activeRoll?.revealAt else { return }
            let wait = revealAt.timeIntervalSinceNow + 0.5
            guard wait > 0 else { return }
            try? await Task.sleep(for: .seconds(wait))
            developTick += 1
        }
        .overlay(alignment: .top) {
            if let toastMessage {
                FlimToast(toastMessage, kind: .error)
            }
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $showCreate) {
            CreateRollView()
        }
        .sheet(isPresented: $showJoin) {
            JoinRollView()
        }
        .sheet(item: $inviteShareRoll) { roll in
            ActivityView(items: [AppInfo.rollInviteMessage(rollName: roll.name, code: roll.inviteCode)],
                        onComplete: { Activation.log(.inviteSent) })
        }
        // The consequence sheet's copy is `RollConsequence.leave`, the same one every other
        // screen asks this question with.
        .sheet(item: $rollToLeave) { roll in
            ConsequenceSheet(consequence: .leave(name: roll.name, myShots: myFrameCounts[roll.id])) {
                guard let uid = auth.currentUser?.id else { return }
                Task {
                    do {
                        try await rolls.leaveRoll(rollId: roll.id, userId: uid)
                        // Same as the roll screen's own Leave: the local "your roll developed"
                        // reminder was scheduled at capture, and a roll you left must not fire it.
                        notifications.cancelRollDevelopNotification(rollId: roll.id)
                        await load()
                    } catch {
                        // The leave never landed server-side; the roll must stay put, not
                        // disappear as though it had.
                        Haptics.error()
                        withAnimation { toastMessage = "Couldn't leave the roll. Check your connection and try again." }
                        toastDismiss?.cancel()
                        toastDismiss = Task {
                            try? await Task.sleep(for: .seconds(2.4))
                            guard !Task.isCancelled else { return }
                            withAnimation { toastMessage = nil }
                        }
                    }
                }
            }
        }
        .onAppear { Task { await load() } }
        .onChange(of: rolls.coverPaths) {
            Task { await resolveCovers() }
        }
        // Rolls that failed to load (a launch with no signal) load themselves when the
        // connection comes back. Nothing happens when nothing failed.
        .onChange(of: network.isConnected) { _, on in
            if on, loadError != nil, rolls.rolls.isEmpty, !rolls.isLoading {
                Task { await load() }
            }
        }
        .navigationDestination(for: Roll.self) { roll in
            #if DEBUG
            RollDetailView(roll: roll, pendingPhotoIntent: pendingPhotoIntent,
                           demoFixture: rollsFixture?.roll.id == roll.id ? rollsFixture : nil)
            #else
            RollDetailView(roll: roll, pendingPhotoIntent: pendingPhotoIntent)
            #endif
        }
    }

    /// The list under its header: the whole screen on a phone, the left half on the Duo's open
    /// display.
    private var listColumn: some View {
        // The header rides `flimTopBar`, the same as Feed's: on iOS 26 the list scrolls
        // under it with the scroll edge effect, below 26 it stacks above as before.
        Group {
            if rolls.isLoading && rolls.rolls.isEmpty {
                ProgressView().tint(FlimTheme.textPrimary)
            } else if let error = loadError, rolls.rolls.isEmpty {
                if AppInfo.is17 {
                    DeskFailedState(title: "Couldn't load your rolls.", message: DeskFailedState.standardMessage) { await load() }
                } else {
                    ErrorState(message: error) { await load() }
                }
            } else if rolls.rolls.isEmpty {
                // An invitation to a follow-up roll must show even with no rolls of your
                // own (the old roll was deleted, or you left it after the follow-up began).
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rolls.followUpInvites) { invited in
                            invitedCard(invited)
                        }
                        emptyState
                    }
                }
            } else {
                rollsScroll
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .flimTopBar { header }
        // Measured on the column, so the docked layout's half sizes the racks.
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { containerWidth = $0 }
    }

    /// The roll on show in the docked half: the one tapped while it is still yours, otherwise
    /// the roll the header leads with, then the newest to reveal or developed.
    private var dockedRoll: Roll? {
        if let id = dockedRollId, let roll = rolls.rolls.first(where: { $0.id == id }) { return roll }
        return activeRoll ?? readyRolls.first ?? developedRolls.first
    }

    @ViewBuilder private var dockedRollPanel: some View {
        if let roll = dockedRoll {
            // Tapped, or only the roll the header leads with: the defaulted one shows but does not
            // auto-play its reveal or ask about notifications. Keyed on both, so tapping the
            // defaulted roll mounts it again as opened.
            let chosen = dockedRollId == roll.id
            #if DEBUG
            RollDetailView(roll: roll, docked: true, onClose: {
                dockedRollId = nil
                Task { await load() }
            }, chosen: chosen, demoFixture: rollsFixture?.roll.id == roll.id ? rollsFixture : nil)
            .id("\(roll.id)-\(chosen)")
            #else
            RollDetailView(roll: roll, docked: true, onClose: {
                dockedRollId = nil
                Task { await load() }
            }, chosen: chosen)
            .id("\(roll.id)-\(chosen)")
            #endif
        } else {
            Color.clear
        }
    }

    /// Opens a roll: pushed on a phone, into the right half on the Duo's open display.
    @ViewBuilder
    private func rollLink<Label: View>(_ roll: Roll, @ViewBuilder label: () -> Label) -> some View {
        if docksRoll {
            Button { dockedRollId = roll.id } label: { label() }
        } else {
            NavigationLink(value: roll, label: label)
        }
    }

    // MARK: - Header

    /// The compact bar every tab shares: the screen's own name at the far left, controls at
    /// the right, one row (Feed and Darkroom set the pattern). One glyph, two actions: the
    /// redesign collapses the old create/join pair, since both start a roll's life here.
    @ViewBuilder
    private var header: some View {
        if AppInfo.is17 { deskHeader } else { v1Header }
    }

    /// 1.7's header (Blend 1, 3c): the title in Caslon, Join and + on the right (1.6's Create
    /// and Join, as two plain controls).
    private var deskHeader: some View {
        HStack(spacing: 18) {
            Text("Rolls")
                .font(DeskType.serif(30, relativeTo: .largeTitle))
                .foregroundStyle(FlimTheme.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button("Join") { showJoin = true }
                .flimFont(15, weight: .semibold, relativeTo: .body)
                .foregroundStyle(FlimTheme.textPrimary)
                .frame(minHeight: 44)
                .accessibilityLabel("Join a roll with a code")
            Button { showCreate = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(FlimTheme.textPrimary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Start a roll")
        }
        .padding(.leading, 24)
        .padding(.trailing, 14)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var v1Header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Rolls")
                .flimFont(17, weight: .light, relativeTo: .body)
                .tracking(0.5)
                .foregroundStyle(FlimTheme.textSecondary)
            // The ledger, taken whole from Feed's and Darkroom's bars: the urgent fact in
            // accent with the glow (a sealed roll is exactly what that treatment is reserved
            // for), the calm fact in tertiary, and never a zero. `fetchRolls` is unpaginated
            // (every membership row in one query), so counting the loaded set IS the
            // server-side truth; no extra count query needed.
            if !readyRolls.isEmpty {
                Text("·")
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textTertiary)
                Text("\(readyRolls.count) ready")
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.ink(accent))
                    .shadow(color: accent.opacity(0.55), radius: 6)
            } else if !openRolls.isEmpty {
                Text("·")
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textTertiary)
                Text("\(openRolls.count) open")
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textTertiary)
            }
            Spacer(minLength: 8)
            Menu {
                Button { showCreate = true } label: { Label("Start a roll", systemImage: "plus") }
                Button { showJoin = true } label: { Label("Join with a code", systemImage: "ticket") }
            } label: {
                GlassIcon {
                    Image(systemName: "plus")
                        .foregroundStyle(FlimTheme.ink(accent))
                }
            }
            .accessibilityLabel("Start a roll or join with a code")
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 6)
    }

    // MARK: - The scroll

    private var rollsScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // The top anchor first, so re-tapping the tab scrolls back over the nudge and
                    // the first-visit line too (the line renders since 2026-09-26).
                    Color.clear.frame(height: 0).id("rollsTop")
                    // The same standing nudge the feed shows. A person who lives on Camera and
                    // Rolls never saw it, and a roll with no push token cannot tell them it
                    // developed (engineering audit, 2026-09-19). It gates and hides itself.
                    NotificationNudgeBanner()
                    // One sentence, once, for a brand-new account: see NewAccountIntro.
                    FirstVisitLine(surface: .rolls)

                    // Follow-up invites ("Start another with this group"), above everything: a
                    // friend started a roll and is waiting to see who is in. Join is one tap,
                    // "Not this time" is one tap, and either way the card leaves.
                    ForEach(rolls.followUpInvites) { invited in
                        invitedCard(invited)
                    }

                    if AppInfo.is17 {
                        deskSections
                    } else {
                    // The whole open-roll region shares ONE clock. The cadence is decided
                    // from the active roll: 1s only near the closing window's seconds form,
                    // 60s the rest of a roll's life, so the fast tick is reachable only in
                    // the last minutes and costs nothing in practice.
                    if let active = activeRoll {
                        TimelineView(.periodic(from: .now, by: clockCadence(for: active))) { tl in
                            VStack(spacing: 0) {
                                // A picker with one choice is an echo of the header right
                                // below it (owner's call, on device, 2026-08-27): it only
                                // appears once there is genuinely something to switch to.
                                // Long-press actions for a solo roll live on the header's
                                // own menu paths.
                                if openRolls.count > 1 {
                                    openRollPicker(now: tl.date)
                                }
                                activeRollBlock(active, now: tl.date)
                            }
                        }
                    } else {
                        nothingOpenBlock
                    }

                    DarkroomUnitSeparator()
                        .padding(.top, 9)   // the separator brings its own 11; the design wants 20 here

                    ForEach(readyRolls) { roll in
                        readyBand(roll)
                    }

                    if !developedRolls.isEmpty {
                        developedSection
                    }
                    }
                }
                .padding(.bottom, 24)
            }
            .refreshableToCompletion { await load() }
            .onChange(of: scrollToTop) {
                withAnimation(.snappy) { proxy.scrollTo("rollsTop", anchor: .top) }
            }
        }
    }

    // MARK: - 1.7 list (Blend 1, 3c)

    /// DEVELOPING: each open roll as a sealed card. OPENED: rolls that have developed, the ones
    /// you have not watched yet first, marked New.
    @ViewBuilder
    private var deskSections: some View {
        if openRolls.isEmpty {
            nothingOpenBlock
        } else {
            deskSectionLabel("DEVELOPING")
            // One clock for every card: 1s once the soonest is counting seconds, else 60s.
            TimelineView(.periodic(from: .now, by: openRolls.first.map { clockCadence(for: $0) } ?? 60)) { timeline in
                VStack(spacing: 10) {
                    ForEach(openRolls) { roll in
                        sealedCard(roll, now: timeline.date)
                    }
                }
                .padding(.horizontal, Self.margin)
            }
        }
        if !readyRolls.isEmpty || !developedRolls.isEmpty {
            deskSectionLabel("OPENED")
                .padding(.top, 14)
            VStack(spacing: 0) {
                ForEach(Array((readyRolls + developedRolls).enumerated()), id: \.element.id) { index, roll in
                    if index > 0 {
                        Rectangle().fill(FlimTheme.stroke).frame(height: 1)
                    }
                    openedRow(roll, isNew: readyRolls.contains { $0.id == roll.id })
                }
            }
            .padding(.horizontal, Self.margin)
        }
    }

    private func deskSectionLabel(_ text: String) -> some View {
        Text(text)
            .font(DeskType.data(11))
            .tracking(1.7)
            .foregroundStyle(FlimTheme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.margin)
            .padding(.top, 10)
            .padding(.bottom, 10)
    }

    /// An open roll: a sealed tile with its countdown, then the name, who and how many, and
    /// when it opens.
    private func sealedCard(_ roll: Roll, now: Date) -> some View {
        let people = rolls.memberCounts[roll.id].map { "\($0) \($0 == 1 ? "person" : "people")" }
        let shots = frameCounts[roll.id].map { "\($0) shot\($0 == 1 ? "" : "s") so far" }
        return rollLink(roll) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(DeskType.clock(roll.revealAt.timeIntervalSince(now)))
                        .font(DeskType.data(11))
                        .monospacedDigit()
                        .foregroundStyle(FlimTheme.ink(accent))
                    Spacer(minLength: 0)
                    Text("SEALED")
                        .font(DeskType.data(9))
                        .tracking(1.2)
                        .foregroundStyle(FlimTheme.textTertiary)
                }
                .padding(8)
                .frame(width: 76, height: 84, alignment: .leading)
                .background(FlimTheme.textPrimary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(roll.name)
                        .font(DeskType.serif(21, relativeTo: .title3))
                        .foregroundStyle(FlimTheme.textPrimary)
                        .lineLimit(2)
                    Text([people, shots].compactMap { $0 }.joined(separator: " · "))
                        .flimFont(14, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .lineLimit(2)
                    Text("opens \(RollDevelopAskSheet.whenLabel(for: roll.revealAt))")
                        .font(DeskType.serif(14, italic: true, relativeTo: .subheadline))
                        .tracking(0.2)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FlimTheme.well, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu { rollMenu(roll) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(roll.name), sealed until \(RollDevelopAskSheet.timeLabel(for: roll.revealAt)). Opens the roll.")
    }

    /// A developed roll: its cover, the name, who, how many and when it opened. New until you
    /// have watched it.
    private func openedRow(_ roll: Roll, isNew: Bool) -> some View {
        let people = rolls.memberCounts[roll.id].map { "\($0) \($0 == 1 ? "person" : "people")" }
        let shots = frameCounts[roll.id].map { "\($0) shot\($0 == 1 ? "" : "s")" }
        let opened = "opened \(roll.revealAt.formatted(.dateTime.day().month(.abbreviated)))"
        return rollLink(roll) {
            HStack(spacing: 16) {
                Color.clear
                    .frame(width: 58, height: 74)
                    .overlay {
                        if isNew {
                            // Not watched yet: the cover stays in the box until it plays.
                            Image(systemName: "lock.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(FlimTheme.textTertiary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(FlimTheme.well)
                        } else if let path = rolls.coverPaths[roll.id] {
                            CachedImage(url: coverURLs[path], maxPixel: 200, cacheKey: path) {
                                $0.resizable().scaledToFill()
                            } placeholder: { FlimTheme.well }
                        } else {
                            FlimTheme.well
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(FlimTheme.stroke, lineWidth: 1))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(roll.name)
                            .font(DeskType.serif(20, relativeTo: .title3))
                            .foregroundStyle(FlimTheme.textPrimary)
                            .lineLimit(2)
                        if isNew {
                            Text("New")
                                .flimFont(11, weight: .semibold, relativeTo: .caption2)
                                .foregroundStyle(FlimTheme.newRed)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .overlay(Capsule().strokeBorder(FlimTheme.newRed, lineWidth: 1))
                        }
                        if mutedRolls.contains(roll.id) {
                            Image(systemName: "bell.slash.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(FlimTheme.textTertiary)
                                .accessibilityLabel("Muted")
                        }
                    }
                    Text([people, shots, isNew ? "ready to open" : opened].compactMap { $0 }.joined(separator: " · "))
                        .flimFont(14, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .lineLimit(3)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FlimTheme.textTertiary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Developed, so no Share invite: invites end when a roll develops.
        .contextMenu {
            Button { toggleMute(roll) } label: {
                let muted = mutedRolls.contains(roll.id)
                Label(muted ? "Unmute notifications" : "Mute notifications",
                      systemImage: muted ? "bell.slash" : "bell")
            }
            if !isCreator(roll) {
                Button(role: .destructive) { rollToLeave = roll } label: {
                    Label("Leave roll", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(roll.name)\(isNew ? ", new" : ""), \([people, shots, isNew ? "ready to open" : opened].compactMap { $0 }.joined(separator: ", ")). Opens the roll.")
        .accessibilityAddTraits(.isButton)
    }

    /// 1s only while the closing label is (or is about to be) counting seconds; 60s otherwise.
    /// The 120s threshold catches the minutes-to-seconds transition on a coarse tick.
    private func clockCadence(for roll: Roll) -> TimeInterval {
        RollImminence.secondsRemaining(roll: roll, now: .now) < 120 ? 1 : 60
    }

    // MARK: - Picker

    private func openRollPicker(now: Date) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 18) {
                ForEach(openRolls) { roll in
                    pickerItem(roll, now: now)
                }
            }
            .padding(.horizontal, Self.margin)
        }
        // The trailing fade says "there is more" without a scroll indicator.
        .mask(
            HStack(spacing: 0) {
                Rectangle()
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 26)
            }
        )
    }

    private func pickerItem(_ roll: Roll, now: Date) -> some View {
        let selected = roll.id == activeRoll?.id
        return Button {
            Haptics.tap()
            activeRollIdRaw = roll.id.uuidString
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(roll.name)
                        .flimFont(13.5, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(selected ? FlimTheme.textPrimary : FlimTheme.textSecondary)
                    Text(pickerTime(roll, now: now))
                        .flimFont(11, relativeTo: .caption2)
                        .foregroundStyle(selected ? FlimTheme.ink(accent) : FlimTheme.textSecondary)
                }
                .lineLimit(1)
                // Selection is carried by the accent mark, never by contrast: unselected
                // items must stay readable (that regression has been caught three times).
                RoundedRectangle(cornerRadius: 1)
                    .fill(selected ? accent : .clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { rollMenu(roll) }
        .accessibilityLabel("\(roll.name), \(pickerTime(roll, now: now))\(selected ? ", selected" : "")")
    }

    private func pickerTime(_ roll: Roll, now: Date) -> String {
        if let closing = RollImminence.closingLabel(roll: roll, now: now) {
            // "24m left" / "40s left"; the picker only has room for the number.
            return closing.replacingOccurrences(of: " left", with: "")
        }
        return Self.longRemaining(RollImminence.secondsRemaining(roll: roll, now: now))
    }

    // MARK: - Active roll

    private func activeRollBlock(_ roll: Roll, now: Date) -> some View {
        let closing = RollImminence.closingLabel(roll: roll, now: now) != nil
        return VStack(alignment: .leading, spacing: 0) {
            rollLink(roll) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(roll.name)
                        .modifier(DeskTitleOr(size: 28) { $0.flimFont(26, weight: .light, relativeTo: .title3).tracking(0.3) })
                        .foregroundStyle(FlimTheme.textPrimary)
                        .padding(.bottom, 5)
                    clockLine(roll, now: now, closing: closing)
                    Text(activeMeta(roll))
                        .flimFont(12.5, relativeTo: .footnote)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Self.margin)

            rollLink(roll) {
                rack(frames: frameCounts[roll.id] ?? 0,
                     fraction: RollImminence.progress(roll: roll, now: now),
                     sealed: false)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Self.margin)
            .padding(.top, 10)
            .accessibilityLabel("\(frameCounts[roll.id] ?? 0) frames, developing. Opens the roll.")

            Button {
                Haptics.tap()
                // Persist the pick, do not just broadcast it: the camera is usually not
                // mounted when this is tapped, and a bare notification then reaches nobody,
                // leaving the camera on whatever roll it last had (nightly review, 2026-08-27).
                // `CameraRollSelection.select` is the one door, same as create and join.
                if let uid = auth.currentUser?.id { CameraRollSelection.select(roll, for: uid) }
                NotificationCenter.default.post(name: .openCamera, object: nil)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "camera.aperture").font(.system(size: 18))
                    Text(closing ? "Last frames. Shoot now" : "Shoot into this roll")
                        .flimFont(15, weight: .medium, relativeTo: .body)
                }
                .foregroundStyle(FlimTheme.ink(accent))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
                .overlay(Capsule().strokeBorder(FlimTheme.ink(accent), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Self.margin)
            .padding(.top, 14)
        }
        .padding(.top, 16)
    }

    private func clockLine(_ roll: Roll, now: Date, closing: Bool) -> some View {
        let closesAt = roll.revealAt.formatted(date: .omitted, time: .shortened)
        let remaining: String
        if let label = RollImminence.closingLabel(roll: roll, now: now) {
            remaining = label.replacingOccurrences(of: " left", with: "") + " left to shoot"
        } else {
            remaining = Self.longRemaining(RollImminence.secondsRemaining(roll: roll, now: now)) + " left to shoot"
        }
        // Inside the last hour the WHOLE line goes accent; the deadline is the message.
        return (
            Text("Closes \(closesAt) · ").foregroundStyle(closing ? FlimTheme.ink(accent) : FlimTheme.textSecondary)
            + Text(remaining).foregroundStyle(FlimTheme.ink(accent))
        )
        .flimFont(12.5, relativeTo: .footnote)
    }

    private func activeMeta(_ roll: Roll) -> String {
        let people = rolls.memberCounts[roll.id].map { "\($0) \($0 == 1 ? "person" : "people")" } ?? "Your roll"
        guard let frames = frameCounts[roll.id], frames > 0 else {
            return "\(people) · no frames yet"
        }
        let mine = myFrameCounts[roll.id] ?? 0
        let yours = mine > 0 ? "you shot \(mine)" : "none of them yours"
        return "\(people) · \(frames) frame\(frames == 1 ? "" : "s") · \(yours)"
    }

    // MARK: - Film rack

    /// One strip, never wrapped, and only as long as its film: existing frames render as
    /// wells (sealed wells for a Ready roll) and when the roll holds more than fit, the last
    /// slot becomes a `+N` overflow well. No pad slots and NOTHING at zero frames, per
    /// `DarkroomFrameSlot.empty`'s own rule ("a three-shot day is a short piece of film, not
    /// a strip nine-tenths empty"): the meta line already says "no frames yet", and a
    /// full-width blank strip read as a loading skeleton (the same reason 3c's was cut).
    @ViewBuilder
    private func rack(frames: Int, fraction: Double, sealed: Bool) -> some View {
        let capacity = DarkroomDayUnit.stripCapacity(availableWidth: max(0, containerWidth - Self.margin * 2))
        let overflow = frames > capacity ? frames - (capacity - 1) : 0
        let wells = overflow > 0 ? capacity - 1 : min(frames, capacity)
        let slotCount = wells + (overflow > 0 ? 1 : 0)
        if slotCount > 0 {
            VStack(alignment: .leading, spacing: 0) {
                perforation(slotCount: slotCount)
                HStack(spacing: DarkroomDayUnit.frameGap) {
                    ForEach(0..<wells, id: \.self) { _ in
                        rackWell(sealed: sealed) {
                            DarkroomDevelopArc(accent: accent, fraction: sealed ? 1 : fraction)
                                .frame(width: 16, height: 16)
                        }
                    }
                    if overflow > 0 {
                        rackWell(sealed: sealed) {
                            Text("+\(overflow)")
                                .flimFont(11, weight: .medium, relativeTo: .caption2)
                                .foregroundStyle(FlimTheme.ink(accent))
                        }
                    }
                }
                .padding(.vertical, 2)
                perforation(slotCount: slotCount)
            }
            .accessibilityHidden(true)
        }
    }

    /// The Darkroom's developing well, verbatim geometry; `sealed` is the Ready band's
    /// accent-tinted variant. Sealed frames are never real photographs: the reveal is the
    /// first time anyone sees them.
    private func rackWell(sealed: Bool, @ViewBuilder content: () -> some View) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(sealed ? accent.opacity(0.16) : (AppInfo.is17 ? FlimTheme.well : Color(white: 0.063)))
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(sealed ? accent.opacity(0.35) : FlimTheme.stroke, lineWidth: 1)
            )
            .overlay { content() }
            .frame(width: DarkroomDayUnit.framePitch - DarkroomDayUnit.frameGap, height: 59)
    }

    private func perforation(slotCount: Int) -> some View {
        DarkroomPerforationLine()
            .frame(width: DarkroomDayUnit.perforationWidth(slotCount: slotCount), height: 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Ready band

    private func readyBand(_ roll: Roll) -> some View {
        rollLink(roll) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(roll.name)
                        .modifier(DeskTitleOr(size: 19) { $0.flimFont(17, weight: .light, relativeTo: .body).tracking(0.4) })
                        .foregroundStyle(FlimTheme.textPrimary)
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles").font(.system(size: 10, weight: .bold))
                        Text(frameCounts[roll.id].map { "Reveal · \($0)" } ?? "Reveal")
                            .flimFont(11, weight: .medium, relativeTo: .caption2)
                    }
                    .foregroundStyle(FlimTheme.ink(accent))
                    .padding(.vertical, 4).padding(.horizontal, 9)
                    .background(accent.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(FlimTheme.ink(accent), lineWidth: 1))
                }
                .padding(.top, 10).padding(.leading, Self.margin).padding(.trailing, 12).padding(.bottom, 5)

                Text(readyMeta(roll))
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textTertiary)
                    .padding(.horizontal, Self.margin).padding(.bottom, 5)

                rack(frames: frameCounts[roll.id] ?? 0, fraction: 1, sealed: true)
                    .padding(.horizontal, Self.margin)
                    .padding(.top, 5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Developed, so no Share invite here: invites end when a roll develops.
        .contextMenu {
            Button { toggleMute(roll) } label: {
                let muted = mutedRolls.contains(roll.id)
                Label(muted ? "Unmute notifications" : "Mute notifications",
                      systemImage: muted ? "bell.slash" : "bell")
            }
            if !isCreator(roll) {
                Button(role: .destructive) { rollToLeave = roll } label: {
                    Label("Leave roll", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .accessibilityLabel("\(roll.name), ready to reveal, \(frameCounts[roll.id] ?? 0) sealed shots")
    }

    private func readyMeta(_ roll: Roll) -> String {
        let members = rolls.memberCounts[roll.id] ?? 1
        return members > 1
            ? "\(members) people · sealed until you open it"
            : "Just you · sealed until you open it"
    }

    // MARK: - Nothing open (3c)

    private func invitedCard(_ roll: Roll) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(roll.name)
                    .modifier(DeskTitleOr(size: 19) { $0.flimFont(17, weight: .light, relativeTo: .body).tracking(0.4) })
                    .foregroundStyle(FlimTheme.textPrimary)
                Spacer(minLength: 8)
                Text("Invited")
                    .flimFont(11, weight: .medium, relativeTo: .caption2)
                    .foregroundStyle(FlimTheme.ink(accent))
                    .padding(.vertical, 4).padding(.horizontal, 9)
                    .overlay(Capsule().strokeBorder(FlimTheme.ink(accent), lineWidth: 1))
            }
            Text("\(invitedByName(roll)) started another roll with your group. It develops \(RollDevelopAskSheet.whenLabel(for: roll.revealAt)).")
                .flimFont(12.5, relativeTo: .footnote)
                .foregroundStyle(FlimTheme.textTertiary)
                .lineSpacing(3)
            if let error = inviteErrors[roll.id] {
                Text(error)
                    .flimFont(12, relativeTo: .caption)
                    .foregroundStyle(FlimTheme.error)
            }
            HStack(spacing: 10) {
                Button {
                    Haptics.tap()
                    guard let uid = auth.currentUser?.id, !inviteBusy.contains(roll.id) else { return }
                    inviteBusy.insert(roll.id); inviteErrors[roll.id] = nil
                    Task {
                        defer { inviteBusy.remove(roll.id) }
                        do {
                            let joined = try await rolls.joinRoll(inviteCode: roll.inviteCode, userId: uid)
                            // The camera points at the roll you just joined, the same as joining
                            // with a code (`JoinRollView`); without it the next shot was Personal.
                            CameraRollSelection.select(joined, for: uid)
                            Haptics.success()
                            await load()
                        } catch {
                            Haptics.error()
                            inviteErrors[roll.id] = switch error as? RollError {
                            case .developed: "This roll already developed."
                            case .full: "This roll is full."
                            case .notFound: "This roll is gone."
                            default: "Couldn't join. Check your connection and try again."
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if inviteBusy.contains(roll.id) { ProgressView().tint(.black).controlSize(.mini) }
                        Text("Join")
                            .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                    }
                    .foregroundStyle(.black)
                    .padding(.vertical, 9).padding(.horizontal, 18)
                    .background(accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(inviteBusy.contains(roll.id))
                Button {
                    Haptics.tap()
                    guard let uid = auth.currentUser?.id, !inviteBusy.contains(roll.id) else { return }
                    inviteBusy.insert(roll.id); inviteErrors[roll.id] = nil
                    Task {
                        defer { inviteBusy.remove(roll.id) }
                        if await !rolls.dismissFollowUpInvite(roll, userId: uid) {
                            Haptics.error()
                            inviteErrors[roll.id] = "Couldn't dismiss that. Try again."
                        }
                    }
                } label: {
                    Text("Not this time")
                        .flimFont(14, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textSecondary)
                        .padding(.vertical, 9).padding(.horizontal, 14)
                }
                .buttonStyle(.plain)
                .disabled(inviteBusy.contains(roll.id))
                Spacer()
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, Self.margin).padding(.top, 12).padding(.bottom, 10)
    }

    private func invitedByName(_ roll: Roll) -> String {
        if let name = invitedByNames[roll.createdBy] { return "@\(name)" }
        return "A friend"
    }

    private var nothingOpenBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("No roll is open")
                .modifier(DeskTitleOr(size: 28) { $0.flimFont(26, weight: .light, relativeTo: .title3) })
                .foregroundStyle(FlimTheme.textPrimary)
                .padding(.horizontal, Self.margin)
            // The duration must come from the constant: a literal "12 hours" is false in
            // every DEBUG build, and `Roll`'s own doc records exactly that bug.
            Text("A roll closes \(Roll.developDelayPhrase) after it starts. Nobody sees a frame until then.")
                .flimFont(12.5, relativeTo: .footnote)
                .foregroundStyle(FlimTheme.textSecondary)
                .lineSpacing(4)
                .padding(.horizontal, Self.margin)
                .padding(.top, 6)

            // No rack here (cut in revision 3): a strip of empty slots carried no state and
            // read as a loading skeleton. The whitespace is correct; the photographs begin
            // one section down.
            HStack(spacing: 8) {
                Button { showCreate = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "plus").font(.system(size: 14))
                        Text("Start a roll").flimFont(15, weight: .medium, relativeTo: .body)
                    }
                    .foregroundStyle(FlimTheme.ink(accent))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 46)
                    .overlay(Capsule().strokeBorder(FlimTheme.ink(accent), lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                Button { showJoin = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "ticket").font(.system(size: 14))
                        Text("Join with a code").flimFont(15, weight: .medium, relativeTo: .body)
                    }
                    .foregroundStyle(FlimTheme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 46)
                    .overlay(Capsule().strokeBorder(FlimTheme.stroke, lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, Self.margin)
            .padding(.top, 14)
        }
        .padding(.top, 16)
    }

    // MARK: - Developed (the archive)

    private var developedSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("Developed · \(developedRolls.count)")
                    .flimFont(11, weight: .semibold, relativeTo: .caption2)
                    .tracking(1.4)
                    .textCase(.uppercase)
                    .foregroundStyle(FlimTheme.textSecondary)
                LinearGradient(colors: [FlimTheme.stroke, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 1)
            }
            .padding(.top, 18).padding(.horizontal, Self.margin).padding(.bottom, 12)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                      spacing: 10) {
                ForEach(developedRolls) { roll in
                    archiveTile(roll)
                }
            }
            .padding(.horizontal, Self.margin)
        }
    }

    private func archiveTile(_ roll: Roll) -> some View {
        rollLink(roll) {
            VStack(alignment: .leading, spacing: 5) {
                // The cover takes its size from the COLUMN (Color.clear + fit), never from
                // the image: a scaledToFill photo in a bare container inflates past its grid
                // cell and paints over the header, the gutters, and its own caption row.
                Color.clear
                    .aspectRatio(FlimTheme.frameAspect, contentMode: .fit)
                    .overlay {
                        ZStack {
                            LinearGradient(colors: Self.gradient(for: roll),
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                            // The URL is passed in OPTIONALLY, and the initial is the
                            // placeholder rather than a sibling branch. That distinction is the
                            // whole fix for the cover flashing a coloured letter on every launch.
                            //
                            // The bytes are almost always already on this device: `CachedImage`
                            // keys its disk cache on the STORAGE PATH, not the signed URL, and
                            // tries that cache before it looks at the URL at all. Gating the view's
                            // very existence on `coverURLs[path]` meant that fast path was never
                            // reached: the tile sat on a gradient through a roll fetch, a cover
                            // fetch and a sign round trip, then swapped to a photo it had all
                            // along. Handing `CachedImage` the path the moment it is known lets a
                            // warm cover paint immediately and a cold one fall through to the
                            // placeholder while the network catches up.
                            if let path = rolls.coverPaths[roll.id] {
                                CachedImage(url: coverURLs[path], maxPixel: 400, cacheKey: path) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Text(roll.name.prefix(1).uppercased())
                                        .flimFont(26, weight: .light, relativeTo: .title3)
                                        .foregroundStyle(.white.opacity(0.95))
                                }
                            } else {
                                Text(roll.name.prefix(1).uppercased())
                                    .flimFont(26, weight: .light, relativeTo: .title3)
                                    .foregroundStyle(.white.opacity(0.95))
                            }
                        }
                    }
                    // 12, the app's photograph radius (the feed hero, the reveal's print, the
                    // pager's box). These tiles had the rack well's 2, which they inherited
                    // rather than chose: a well is a small sealed film frame and 2 is right
                    // for it, while this is a ~180pt photograph with the roll's name underneath. The
                    // wells keep their 2, so the film language is intact where it belongs.
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(FlimTheme.stroke, lineWidth: 1))

                HStack(spacing: 5) {
                    Text(roll.name)
                        .modifier(DeskTitleOr(size: 15) { $0.flimFont(13.5, relativeTo: .subheadline) })
                        .foregroundStyle(AppInfo.is17 ? FlimTheme.textPrimary : FlimTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if mutedRolls.contains(roll.id) {
                        Image(systemName: "bell.slash.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(FlimTheme.textTertiary)
                            .accessibilityLabel("Muted")
                    }
                }
                Text(archiveMeta(roll))
                    .flimFont(12.5, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textTertiary)
                    .padding(.top, -3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // No Share invite on an archive tile: invites end when a roll develops, and
        // offering one here would resurrect a dead action.
        .contextMenu {
            Button { toggleMute(roll) } label: {
                let muted = mutedRolls.contains(roll.id)
                Label(muted ? "Unmute notifications" : "Mute notifications",
                      systemImage: muted ? "bell.slash" : "bell")
            }
            if !isCreator(roll) {
                Button(role: .destructive) { rollToLeave = roll } label: {
                    Label("Leave roll", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .accessibilityLabel("\(roll.name), developed \(roll.revealAt.formatted(date: .abbreviated, time: .omitted))")
    }

    private func archiveMeta(_ roll: Roll) -> String {
        let date = roll.revealAt.formatted(.dateTime.month(.abbreviated).day())
        if let members = rolls.memberCounts[roll.id], members > 1 {
            return "\(members) people · \(date)"
        }
        return date
    }

    // MARK: - Shared menu (open rolls only; developed surfaces build their own without invite)

    @ViewBuilder
    private func rollMenu(_ roll: Roll) -> some View {
        Button { inviteShareRoll = roll } label: { Label("Share invite", systemImage: "square.and.arrow.up") }
        Button { toggleMute(roll) } label: {
            let muted = mutedRolls.contains(roll.id)
            Label(muted ? "Unmute notifications" : "Mute notifications",
                  systemImage: muted ? "bell.slash" : "bell")
        }
        if !isCreator(roll) {
            Divider()
            Button(role: .destructive) { rollToLeave = roll } label: {
                Label("Leave roll", systemImage: "rectangle.portrait.and.arrow.right")
            }
        }
    }

    private func toggleMute(_ roll: Roll) {
        guard let uid = auth.currentUser?.id else { return }
        let muted = !mutedRolls.contains(roll.id)
        Haptics.tap()
        if muted { mutedRolls.insert(roll.id) } else { mutedRolls.remove(roll.id) }   // optimistic
        Task {
            guard await photos.setRollMuted(muted, rollId: roll.id, userId: uid) else {
                // Put the bell back. A bell that says muted on a roll that still notifies is
                // worse than one that plainly didn't change.
                if muted { mutedRolls.remove(roll.id) } else { mutedRolls.insert(roll.id) }
                Haptics.error()
                return
            }
        }
    }

    /// A developed roll the user hasn't opened the reveal for yet, the "your photos are ready"
    /// state. `rollRevealSeen.<id>` is set in RollDetailView when the reveal completes.
    private func isReadyToReveal(_ roll: Roll) -> Bool {
        roll.isDeveloped && !UserDefaults.standard.bool(forKey: "rollRevealSeen.\(roll.id.uuidString)")
    }

    // MARK: - Loading

    /// Fetches the user's rolls, surfacing a network error for the retry state.
    #if DEBUG
    /// `-rollsFixture`: one developing roll and its frames, no account and no network, so the
    /// list and the docked roll (6j) can be looked at on a simulator.
    @State private var rollsFixture: RollDetailDemoFixture? =
        ProcessInfo.processInfo.arguments.contains("-rollsFixture") ? RollDetailDemoFixture.make(developing: true) : nil
    #endif

    private func load() async {
        #if DEBUG
        if let rollsFixture {
            // Two developed rolls beside the developing one, so OPENED has rows: one already
            // watched, one waiting (New).
            let owner = rollsFixture.roll.createdBy
            let day: TimeInterval = 86_400
            let watched = Roll(id: UUID(uuidString: "00000000-0000-0000-0000-000000009211") ?? UUID(),
                               name: "Noor's 30th", inviteCode: "NOOR30", createdBy: owner,
                               createdAt: .now.addingTimeInterval(-9 * day), revealAt: .now.addingTimeInterval(-8 * day))
            let waiting = Roll(id: UUID(uuidString: "00000000-0000-0000-0000-000000009212") ?? UUID(),
                               name: "Lake weekend", inviteCode: "LAKE11", createdBy: owner,
                               createdAt: .now.addingTimeInterval(-2 * day), revealAt: .now.addingTimeInterval(-day))
            UserDefaults.standard.set(true, forKey: "rollRevealSeen.\(watched.id.uuidString)")
            UserDefaults.standard.removeObject(forKey: "rollRevealSeen.\(waiting.id.uuidString)")
            rolls.rolls = [rollsFixture.roll, watched, waiting]
            frameCounts[rollsFixture.roll.id] = rollsFixture.photos.count
            frameCounts[watched.id] = 5
            frameCounts[waiting.id] = 11
            rolls.memberCounts[rollsFixture.roll.id] = 5
            rolls.memberCounts[watched.id] = 9
            rolls.memberCounts[waiting.id] = 5
            return
        }
        #endif
        guard let userId = auth.currentUser?.id else { return }
        do {
            try await rolls.fetchRolls(for: userId)
            loadError = nil
            await rolls.fetchFollowUpInvites()
            let creators = Set(rolls.followUpInvites.map(\.createdBy)).subtracting(invitedByNames.keys)
            if !creators.isEmpty {
                let profiles = await feed.fetchProfiles(ids: Array(creators))
                for (id, profile) in profiles { invitedByNames[id] = profile.username ?? "friend" }
            }
            await resolveCovers()
            mutedRolls = await photos.fetchMutedRolls(userId: userId)
            await refreshFrameCounts(userId: userId)
            await refreshLiveActivities(userId: userId)
        } catch {
            // Never the raw description; a cancelled load (a pull released mid-flight) leaves
            // whatever was on screen alone.
            if let message = UserFacingError.messageIfNotCancelled(for: error) { loadError = message }
        }
    }

    /// Server-side counts for every roll the racks and meta lines describe: the open set and
    /// the Ready set. The archive shows no counts, so it costs nothing here.
    ///
    /// One round trip (or two, for a still-open roll) per roll, run concurrently rather than
    /// awaited one roll at a time: each `group.addTask` only fetches, the actual writes into
    /// `frameCounts`/`myFrameCounts` happen back here as results stream in, so they land on the
    /// main actor exactly like a sequential loop's would.
    private func refreshFrameCounts(userId: UUID) async {
        let candidates = openRolls + readyRolls
        await withTaskGroup(of: (id: UUID, total: Int, mine: Int?).self) { group in
            for roll in candidates {
                let rollId = roll.id
                let needsMine = !roll.isDeveloped
                group.addTask {
                    let total = await photos.rollTotalShotCount(rollId: rollId)
                    let mine = needsMine ? await photos.rollPhotoCount(rollId: rollId, userId: userId) : nil
                    return (id: rollId, total: total, mine: mine)
                }
            }
            for await result in group {
                frameCounts[result.id] = result.total
                if let mine = result.mine {
                    myFrameCounts[result.id] = mine
                }
            }
        }
    }

    /// Re-requests the lock-screen countdown for the rolls closest to revealing.
    ///
    /// This is the whole fix for the reach problem. The system ends a Live Activity after about
    /// 8 hours, and a roll takes 12 to develop, so the card that was started at creation is gone
    /// for the last third of the wait. Nothing server-side can restart it, so the app does, every
    /// time this list loads, which is the most-visited screen in the app.
    ///
    /// This runs for every candidate, including rolls whose card is already live: a running card
    /// never receives anything new otherwise (see the doc this preserved from the list era).
    private func refreshLiveActivities(userId: UUID) async {
        // End cards for rolls that are no longer ours first. A roll deleted by its creator, or
        // left on another device, leaves a card counting down to a reveal that is never coming,
        // and this screen is the one place that reliably knows the current set.
        RollLiveActivity.reconcile(activeRollIds: rolls.rolls.map(\.id))
        let candidates = RollLiveActivity.rollsNeedingActivity(rolls.rolls, revealAt: \.revealAt)
        // Only the shot-count fetch (when not already cached) runs inside the task, one per
        // candidate concurrently rather than one after another; `RollLiveActivity.sync` itself
        // is called back here as each result streams in, on the main actor, same as before.
        await withTaskGroup(of: (roll: Roll, shots: Int).self) { group in
            for roll in candidates {
                if let cached = frameCounts[roll.id] {
                    group.addTask { (roll, cached) }
                } else {
                    group.addTask {
                        let shots = await photos.rollTotalShotCount(rollId: roll.id)
                        return (roll, shots)
                    }
                }
            }
            for await (roll, shots) in group {
                RollLiveActivity.sync(rollId: roll.id, rollName: roll.name, revealAt: roll.revealAt,
                                      shotCount: shots, developFrom: roll.createdAt)
            }
        }
    }

    /// Signs every not-yet-resolved cover PATH in one batched call, so on a cold cache the
    /// covers appear together instead of one per round trip.
    private func resolveCovers() async {
        let pending = Set(rolls.coverPaths.values).filter { coverURLs[$0] == nil }
        guard !pending.isEmpty else { return }
        let urls = await photos.signedURLs(for: Array(pending))
        for (path, url) in urls { coverURLs[path] = url }
    }

    // MARK: - Formatting

    /// "3h 12m", "24m", "40s": the long-form remainder for the clock line and picker.
    static func longRemaining(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "\(total)s"
    }

    /// Deterministic hue from the roll's UUID bytes, stable across launches; the coverless
    /// tile's identity.
    static func gradient(for roll: Roll) -> [Color] {
        let bytes = withUnsafeBytes(of: roll.id.uuid) { Array($0) }
        let sum = bytes.reduce(0) { $0 + Int($1) }
        let h = Double(sum % 360) / 360.0
        return [
            Color(hue: h, saturation: 0.52, brightness: 0.5),
            Color(hue: (h + 0.07).truncatingRemainder(dividingBy: 1), saturation: 0.62, brightness: 0.26)
        ]
    }

    // MARK: - First run (3d, verbatim from the list era: it is already the product's voice)

    @ViewBuilder
    private var emptyState: some View {
        if AppInfo.is17 {
            // Blend 2, 8d: 1.6's copy, word for word, on the desk.
            VStack(spacing: 18) {
                Image(systemName: "film")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(FlimTheme.ink(accent))
                DeskEmptyState(title: "Better with friends.",
                               message: "Start a roll and share the code, or join one with a friend's code.") {
                    Button { showCreate = true } label: { DeskPill("Create", style: .box) }
                    Button { showJoin = true } label: { DeskPill("Join", style: .box) }
                }
            }
            .padding(.top, 120)
        } else {
            v1EmptyState
        }
    }

    private var v1EmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 40, weight: .ultraLight))
                .foregroundStyle(accent.opacity(0.8))
            Text("Better with friends.")
                .flimFont(17, weight: .light, relativeTo: .body)
                .foregroundStyle(FlimTheme.textSecondary)
            Text("Start a roll and share the code, or join one with a friend's code.")
                .flimFont(13.5, relativeTo: .subheadline)
                .foregroundStyle(FlimTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            HStack(spacing: 12) {
                Button("Create") { showCreate = true }
                    .buttonStyle(OutlineButtonStyle())
                Button("Join") { showJoin = true }
                    .buttonStyle(OutlineButtonStyle())
            }
            .padding(.top, 8)
        }
    }
}

struct OutlineButtonStyle: ButtonStyle {
    @Environment(\.flimAccent) private var accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .flimFont(14, weight: .semibold)
            .foregroundStyle(FlimTheme.ink(accent))
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .glassCapsule(interactive: true)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
