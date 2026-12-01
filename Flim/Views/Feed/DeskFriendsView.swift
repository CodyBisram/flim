import SwiftUI

/// 1.7's Friends (Blend 1, 4c): one count, "friends", and requests in a second tab. Friends are
/// mutual follows; someone who follows you and you don't follow back is asking (Add, Decline);
/// someone you follow who hasn't followed back is a request you sent (Cancel). Decline (1.7.11)
/// removes the request on the server without telling them; they can ask again. 1.7.0's "Not
/// now" only hid it on this phone, and anyone hidden that way stays hidden (`hidden`).
struct DeskFriendsView: View {
    enum Tab: Hashable { case friends, requests }

    @Environment(\.dismiss) private var dismiss
    @Environment(AuthService.self) private var auth
    @Environment(FeedService.self) private var feed

    @State private var tab: Tab = .friends
    @State private var followers: [UserProfile] = []
    @State private var following: [UserProfile] = []
    @State private var loaded = false
    @State private var hidden: Set<UUID> = []
    @State private var notice: String?
    @State private var showFind = false
    @State private var query = ""
    /// Pushed onto your page's stack (1.7, owner 2026-11-14) rather than a sheet: no stack or
    /// Done of its own, and Find and a person's page push on the same stack, full screen.
    var pushed = false
    @Environment(NetworkMonitor.self) private var network
    /// Offline with nothing loaded: say it failed rather than "No friends yet".
    private var failed: Bool { loaded && !network.isConnected && followers.isEmpty && following.isEmpty }

    private var friends: [UserProfile] {
        following.filter { feed.followsMe($0.id) && feed.isFollowing($0.id) }
    }
    private var incoming: [UserProfile] {
        followers.filter { !feed.isFollowing($0.id) && !hidden.contains($0.id) && !feed.isBlocked($0.id) }
    }
    private var outgoing: [UserProfile] {
        following.filter { feed.isFollowing($0.id) && !feed.followsMe($0.id) }
    }

    private var shownFriends: [UserProfile] { friends.filter { personMatches($0, query: query) } }
    private var shownIncoming: [UserProfile] { incoming.filter { personMatches($0, query: query) } }
    private var shownOutgoing: [UserProfile] { outgoing.filter { personMatches($0, query: query) } }

    var body: some View {
        if pushed {
            friendsContent
        } else {
            NavigationStack { friendsContent }.flimSheetSurface()
        }
    }

    private var friendsContent: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text("Friends")
                    .font(DeskType.serif(30, relativeTo: .largeTitle))
                    .foregroundStyle(FlimTheme.textPrimary)
                    .padding(.horizontal, 24)
                    .accessibilityAddTraits(.isHeader)
                tabs
                    .padding(.top, 10)
                Rectangle().fill(FlimTheme.stroke).frame(height: 1)
                list
                    // The field rides over the list's top edge, so rows scroll under it with the
                    // system's soft edge rather than being cut off at its bottom (owner, 2026-11-18).
                    .flimTopBar {
                        // 16 above, under the rule; 8 below, plus each row's own 8.
                        PeopleSearchField(query: $query, prompt: "Search by name or username",
                                          topPadding: 16, bottomPadding: 8)
                    }
            }
            .background(DeskGround())
            .toolbar {
                if !pushed {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }.foregroundStyle(FlimTheme.textPrimary)
                    }
                }
            }
            .overlay(alignment: .top) {
                if let notice { FlimToast(notice, kind: .error).padding(.top, 8) }
            }
            .task { await load() }
            // Its own capsule: a sheet draws over the app's, so taking back a friend here
            // otherwise showed no Undo and no failure line (nightly review, 2026-11-12).
            .undoCapsuleHost(bottomPadding: 24, active: !pushed)
            .deskPlainBack(pushed)
            .sheet(isPresented: Binding(get: { showFind && !pushed }, set: { showFind = $0 }),
                   onDismiss: { Task { await load() } }) { DiscoverPeopleView() }
            .navigationDestination(isPresented: Binding(get: { showFind && pushed }, set: { showFind = $0 })) {
                DiscoverPeopleView(pushed: true)
            }
    }

    @ViewBuilder
    private var list: some View {
        if !loaded {
            VStack {
                Spacer()
                ProgressView().tint(FlimTheme.textPrimary).frame(maxWidth: .infinity)
                Spacer()
            }
        } else if failed {
            VStack {
                Spacer()
                DeskFailedState(title: "Couldn't load your friends.", message: DeskFailedState.standardMessage) { await load() }
                Spacer(); Spacer()
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if tab == .friends { friendsList } else { requestsList }
                }
                .padding(.bottom, 24)
            }
            .refreshableToCompletion { await load() }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var tabs: some View {
        HStack(spacing: 24) {
            // No number until it's known (cached or read): never a 0 that turns into 87.
            tabButton(.friends, loaded ? "Friends \(friends.count)" : "Friends")
            // Both directions, the same rows the tab lists, so the count never reads 0 over
            // requests you sent (nightly review, 2026-11-10).
            tabButton(.requests, loaded ? "Requests \(incoming.count + outgoing.count)" : "Requests")
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private func tabButton(_ value: Tab, _ title: String) -> some View {
        let active = tab == value
        return Button { withAnimation(.snappy(duration: 0.2)) { tab = value } } label: {
            Text(title)
                .flimFont(15, weight: .semibold, relativeTo: .subheadline)
                .foregroundStyle(active ? FlimTheme.textPrimary : FlimTheme.textTertiary)
                .padding(.bottom, 8)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(active ? FlimTheme.textPrimary : .clear).frame(height: 1.5)
                }
                .frame(minHeight: 44, alignment: .bottom)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder
    private var friendsList: some View {
        if friends.isEmpty {
            DeskEmptyState(title: "No friends yet.",
                           message: "Add someone and they're your friend once they add you back.") {
                Button { showFind = true } label: { DeskPill("Find friends", style: .solid) }
            }
            .padding(.top, 80)
        } else if shownFriends.isEmpty {
            noSearchResults
        } else {
            ForEach(shownFriends) { person in
                row(person, detail: person.name) {
                    FollowButton(userId: person.id) { showNotice($0) }
                }
            }
        }
    }

    @ViewBuilder
    private var requestsList: some View {
        if incoming.isEmpty && outgoing.isEmpty {
            DeskEmptyState(title: "No requests.",
                           message: "When someone asks to be friends, it waits here.")
                .padding(.top, 80)
        } else if shownIncoming.isEmpty && shownOutgoing.isEmpty {
            noSearchResults
        } else {
            if !shownIncoming.isEmpty {
                label("WANT TO BE FRIENDS")
                ForEach(shownIncoming) { person in
                    row(person, detail: person.name) {
                        HStack(spacing: 6) {
                            Button("Decline") { decline(person) }
                                .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.textSecondary)
                                .frame(minHeight: 44)
                                .padding(.horizontal, 6)
                            Button { add(person) } label: { DeskPill("Add", style: .solid, small: true) }
                        }
                    }
                }
            }
            if !shownOutgoing.isEmpty {
                label("YOU ASKED")
                ForEach(shownOutgoing) { person in
                    row(person, detail: "Requested") {
                        Button("Cancel") { cancel(person) }
                            .flimFont(14, weight: .semibold, relativeTo: .subheadline)
                            .foregroundStyle(FlimTheme.textPrimary)
                            .frame(minHeight: 44)
                    }
                }
            }
            if !shownIncoming.isEmpty {
                Text("Decline removes the request without telling them. They can still ask again later.")
                    .flimFont(14, relativeTo: .footnote)
                    .foregroundStyle(FlimTheme.textSecondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FlimTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(DeskType.data(10.5))
            .tracking(1.7)
            .foregroundStyle(FlimTheme.textTertiary)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 4)
    }

    private var noSearchResults: some View {
        DeskEmptyState(title: "No matches.", message: "Try a different name or username.") {
            Button { query = "" } label: { DeskPill("Clear search", style: .outline) }
        }
        .padding(.top, 32)
    }

    private func row<Trailing: View>(_ person: UserProfile, detail: String?, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            // A view link, not a `ProfileRoute` value: pushed onto your page's stack, a value
            // destination declared here clashed with the root's own and with this screen's
            // `isPresented` push, re-pushing Friends and then a broken page (owner, 2026-11-15).
            NavigationLink { UserPageView(userId: person.id) } label: {
                HStack(spacing: 12) {
                    AvatarView(path: person.avatarPath, name: person.username, size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.handle)
                            .flimFont(15, weight: .semibold, relativeTo: .body)
                            .foregroundStyle(FlimTheme.textPrimary)
                        if let detail, !detail.isEmpty {
                            Text(detail)
                                .flimFont(13, relativeTo: .footnote)
                                .foregroundStyle(FlimTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }

    // MARK: - Actions

    private static func hiddenKey(_ userId: UUID) -> String { "friendRequestsHidden.\(userId.uuidString)" }

    private func load() async {
        guard let uid = auth.currentUser?.id else { loaded = true; return }
        hidden = Set((UserDefaults.standard.stringArray(forKey: Self.hiddenKey(uid)) ?? []).compactMap(UUID.init))
        // The last lists this phone saw go on screen first, counts and all, and the reads below
        // quietly correct them (owner, 2026-11-18: "Friends 0" and a spinner every time).
        if !loaded, followers.isEmpty, following.isEmpty, let cached = feed.friendsLists {
            followers = cached.followers
            following = cached.following
            loaded = true
        }
        await feed.loadFollowing(userId: uid)
        await feed.loadFollowers(userId: uid)
        await feed.loadBlocked(userId: uid)
        async let a = feed.fetchFollowersIfRead(of: uid)
        async let b = feed.fetchFollowingProfilesIfRead(of: uid)
        let fetchedFollowers = await a
        let fetchedFollowing = await b
        // Each half replaces what is on screen only when its read landed, so a failure keeps the
        // list and a genuine nobody clears it. Both read as empty on failure before, so the old
        // guard could not clear a request taken back once the lists had anyone in them, and a
        // half that failed alone emptied its list (review, 2026-11-19).
        if let fetchedFollowers { followers = fetchedFollowers }
        if let fetchedFollowing { following = fetchedFollowing }
        loaded = true
        feed.cacheFriendsLists(userId: uid, followers: followers, following: following,
                               confirmed: fetchedFollowers != nil && fetchedFollowing != nil)
    }

    private func decline(_ person: UserProfile) {
        Haptics.tap()
        Task {
            switch await feed.declineRequest(from: person.id) {
            case .declined:
                withAnimation { followers.removeAll { $0.id == person.id } }
            case .unchanged:
                // Already gone, or friends now (added back on another phone): the lists say which.
                await load()
            case .failed:
                showNotice("That didn't go through. Check your connection and try again.")
            }
        }
    }

    private func add(_ person: UserProfile) {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        Task {
            if await feed.follow(person.id, from: uid) {
                if !following.contains(where: { $0.id == person.id }) { following.append(person) }
            } else {
                showNotice("That didn't go through. Check your connection and try again.")
            }
        }
    }

    private func cancel(_ person: UserProfile) {
        guard let uid = auth.currentUser?.id else { return }
        Haptics.tap()
        Task {
            if !(await feed.unfollow(person.id, from: uid)) {
                showNotice("That didn't go through. Check your connection and try again.")
            }
        }
    }

    private func showNotice(_ text: String) {
        withAnimation { notice = text }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation { notice = nil }
        }
    }
}
