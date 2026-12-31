import Foundation
import Observation
import Supabase
import os

private let redirectURL = URL(string: "\(FlimEnvironment.current.urlScheme)://login-callback")!

/// Auth failures we surface to the user with a friendly message.
enum AuthError: LocalizedError {
    case notInvited
    case usernameTaken
    case rateLimited

    var errorDescription: String? {
        switch self {
        case .notInvited:
            // The sign-in screen no longer shows this: needing an invite is the expected state for
            // a new person, so it opens the code field and says what to do next instead. Kept as a
            // sane fallback for any other caller, and reworded, because the old text ("ask whoever
            // invited you to add you") sent people to fetch the code they were already holding.
            return "\(AppInfo.appName) is invite-only. Enter the invite code a friend sent you to join."
        case .usernameTaken:
            return "That username’s taken. Try another."
        case .rateLimited:
            return "Too many attempts right now. Try again in a bit."
        }
    }
}

@MainActor
@Observable
final class AuthService {
    var currentUser: AppUser?
    var isAuthenticated = false
    var isLoading = true
    /// True while we're fetching the profile right after sign-in, so the router shows the
    /// splash instead of briefly flashing the "pick a username" screen for existing users.
    var isResolvingProfile = false
    /// Set when the profile could not be FETCHED, as distinct from not existing.
    ///
    /// Collapsing those two into "currentUser is nil" is the whole bug: a signed-in user with no
    /// connection was routed to the SIGN-UP screen, and typing the name they already owned
    /// answered "That username's taken". There was no sign-out, no retry and no back, so
    /// force-quitting was the only way out.
    var profileUnavailable = false
    var error: String?

    private(set) var pendingEmail: String?

    /// True while what is on screen was not confirmed by the server this launch: the profile came
    /// from `ProfileCache`, or the stored session could not be refreshed because the network was
    /// down. `resyncIfNeeded()` clears it by finishing the launch once the network answers.
    @ObservationIgnored private var needsResync = false
    /// Single flight for `resyncIfNeeded()`: the reconnect, the foreground and a refreshed token
    /// can all ask at once, and one round trip answers all of them. Held as the running attempt,
    /// not a flag, so a second caller (a Retry tap, a reconnect) waits for that attempt to finish
    /// instead of returning at once with nothing done.
    @ObservationIgnored private var resyncTask: Task<Void, Never>?

    /// The session the caches and `currentUser` currently belong to.
    ///
    /// Compared rather than blindly bumped, so calling `noteSession` repeatedly for the same
    /// account is free. Over-bumping would be its own bug: it would invalidate the very fetch a
    /// sign-in just started and leave the user on the username screen.
    private var lastSessionUserId: UUID?

    // Whether a code was actually redeemed for the email currently signing up lives in
    // `PendingInviteRedeemed`, not here: see that type's own doc for why an in-memory flag isn't
    // enough (it doesn't survive the app being reclaimed while the person is away checking email
    // for the OTP `verifyOTP` below is waiting on).

    /// Records which account is live, bumping the epoch when it actually changes.
    private func noteSession(_ id: UUID?) {
        guard id != lastSessionUserId else { return }
        lastSessionUserId = id
        AccountEpoch.bump()
    }

    /// Fetches the profile and assigns it, discarding the result if the account changed while the
    /// request was in flight.
    ///
    /// The discard has to wrap the ASSIGNMENT, not just the fetch. Returning nil from a stale call
    /// and assigning it would clobber a profile the new sign-in had already set correctly, turning
    /// "shows the wrong account" into "shows no account", which is better but still wrong.
    private func refreshCurrentUser(id: UUID) async {
        let epoch = AccountEpoch.current
        do {
            let profile = try await fetchUserProfile(id: id)
            guard AccountEpoch.isCurrent(epoch) else { return }
            // No profile, while this account's own profile is already on screen: that profile
            // was read from the server (now or on an earlier launch), so a nil here is the server
            // answering badly (a 5xx, a gateway's HTML page, a body that would not decode), not an
            // account with no username. Keep it and ask again later rather than dropping to the
            // username screen, where the person's own name would read as taken.
            if profile == nil, currentUser?.id == id {
                profileUnavailable = false
                needsResync = true
                return
            }
            currentUser = profile
            profileUnavailable = false
            needsResync = false
            // Written only here, after the epoch check, so a read that finishes after a sign-out
            // can never put the departed account back on disk.
            if let profile { ProfileCache.save(profile) }
            reconcileAccent(with: profile)
        } catch {
            guard AccountEpoch.isCurrent(epoch) else { return }
            // Only unavailable if we have nothing to show. A cached profile from earlier in the
            // session is better than an error screen, and stays on screen.
            profileUnavailable = currentUser == nil
            // The read could not reach the server (`fetchUserProfile` only throws URLError), so
            // try again when the network comes back.
            needsResync = true
        }
    }

    /// Retries the profile fetch after a failure, for the error state the router shows.
    func retryProfileLoad() async {
        needsResync = true
        await resyncIfNeeded()
    }

    init() {
        Task { await bootstrap() }
    }

    // MARK: - Bootstrap

    /// Launch. Two ways in, and only the SOURCE of the profile differs between them: everything
    /// that runs once a profile is on `currentUser` (the account-change handling in ContentView,
    /// MainTabView and its loads) is exactly what it always was.
    ///
    /// 1. A session is stored on the phone and this account's profile is in `ProfileCache`: paint
    ///    it now, then refresh the token and re-read the profile behind it. No splash wait on a
    ///    round trip whose answer almost never changes, and no network needed at all to reach the
    ///    camera. The cache is refused for any other account (see `ProfileCache.load`).
    /// 2. Otherwise, the session and profile are read first, as before. When that read could not
    ///    reach the server but a session is stored, the person stays signed in on the retry state
    ///    instead of being shown sign-in, which is what used to drop a held notification tap and
    ///    left nothing to recover once the network came back.
    private func bootstrap() async {
        if let stored = supabase.auth.currentSession, let cached = ProfileCache.load(for: stored.user.id) {
            noteSession(stored.user.id)
            isAuthenticated = true
            currentUser = cached
            needsResync = true
            isLoading = false
            Task { await resyncIfNeeded() }
            await listenForAuthChanges()
            return
        }
        do {
            let session = try await supabase.auth.session
            noteSession(session.user.id)
            isAuthenticated = true
            // Held on the splash while this resolves, so a slow launch never flashes sign-up.
            isResolvingProfile = true
            await refreshCurrentUser(id: session.user.id)
            isResolvingProfile = false
        } catch {
            if case .unreachable(let userId) = Self.sessionOutcome(after: error, storedUserId: supabase.auth.currentSession?.user.id) {
                // Signed in as the stored session, unverified. With no cached profile there is
                // nothing to show but the retry state, which keeps the account and any held tap.
                noteSession(userId)
                isAuthenticated = true
                profileUnavailable = true
                needsResync = true
            }
            // Otherwise there is no session to keep: sign-in.
        }
        isLoading = false
        await listenForAuthChanges()
    }

    /// What a failed session read means for the launch.
    enum SessionOutcome: Equatable {
        /// The server could not be asked, and this account's session is stored on the phone: stay
        /// signed in as it and ask again when the network returns.
        case unreachable(UUID)
        /// There is no session to keep: none is stored, or the server answered and refused it.
        case signedOut
    }

    /// Tells "could not reach the server" apart from "there is no session".
    ///
    /// Only a definite refusal signs out: the server answered 400, 401 or 403 (the refresh token
    /// revoked or already used), the client reports the session missing (it deletes a session
    /// the server refused), or no session is stored at all. Everything else keeps the stored
    /// session and asks again later: no network, a timeout, a server error, a 429 on the token
    /// endpoint, a captive portal answering with an HTML page that will not decode, a cancelled
    /// read. Signing someone out over any of those loses their account for a bad connection.
    nonisolated static func sessionOutcome(after error: Error, storedUserId: UUID?) -> SessionOutcome {
        guard let storedUserId, !isDefiniteRefusal(error) else { return .signedOut }
        return .unreachable(storedUserId)
    }

    /// Whether `error` means the server answered and refused this session.
    nonisolated static func isDefiniteRefusal(_ error: Error) -> Bool {
        if case Auth.AuthError.sessionMissing = error { return true }
        if case let Auth.AuthError.api(_, _, _, response) = error {
            return [400, 401, 403].contains(response.statusCode)
        }
        return false
    }

    /// Finishes a launch the network interrupted: refreshes the stored session and re-reads the
    /// profile. Called on reconnect, on every return to the foreground, when the client refreshes
    /// the token on its own, and by the retry state's button. Does nothing unless something on
    /// screen still waits on the server, so calling it often is free.
    func resyncIfNeeded() async {
        if let running = resyncTask {
            await running.value
            return
        }
        guard isAuthenticated, needsResync || profileUnavailable else { return }
        // Created and stored in one synchronous step on the main actor, so no second caller can
        // slip in between; the task clears itself when it ends.
        let task = Task { [weak self] in
            await self?.resync()
            self?.resyncTask = nil
        }
        resyncTask = task
        await task.value
    }

    /// One resync attempt. Only ever run through `resyncIfNeeded()`'s single flight.
    private func resync() async {
        let epoch = AccountEpoch.current
        let session: Session
        do {
            session = try await supabase.auth.session
        } catch {
            guard AccountEpoch.isCurrent(epoch) else { return }
            // Still unreachable: stay as we are and wait for the next chance. A refusal means the
            // session this phone kept is no longer honoured, so leave the account.
            if Self.sessionOutcome(after: error, storedUserId: supabase.auth.currentSession?.user.id) == .signedOut {
                sessionLost()
            }
            return
        }
        guard AccountEpoch.isCurrent(epoch) else { return }
        let userId = session.user.id
        // A refresh cannot change who the session belongs to, but if it ever did, the profile on
        // screen is someone else's and must go before anything else reads it.
        if let shown = currentUser, shown.id != userId { currentUser = nil }
        noteSession(userId)
        let resolvingEpoch = AccountEpoch.current
        let hadProfile = currentUser != nil
        // With nothing on screen but the retry state, hold on the splash while this resolves, the
        // same as launch does, so it never flashes the username screen.
        if !hadProfile { isResolvingProfile = true }
        await refreshCurrentUser(id: userId)
        if !hadProfile, AccountEpoch.isCurrent(resolvingEpoch) { isResolvingProfile = false }
    }

    // MARK: - App Review sign-in
    //
    // FLIM is invite-only and signs in with an emailed code, so App Review cannot get in on its
    // own: a reviewer reaches the email screen and stops. Apple reviews EVERY update, not just the
    // first, and an app a reviewer can't enter is rejected. 1.0 shipped a hardcoded code branch to
    // solve this, which was stripped after approval, leaving nothing for 1.2.
    //
    // This replaces that with one address that signs in by PASSWORD instead of a mailed code.
    //
    // What is in the binary: the address. An email address is not a credential, and it has to be
    // here anyway because it is what the gate compares against.
    //
    // What is NOT in the binary: the password. It lives in Supabase Auth and in App Review
    // Information. `strings` on the shipped app yields an address and nothing usable, unlike 1.0
    // where the code itself was extractable. Revoking access is changing that password.
    //
    // The gate is the security-relevant part. Password sign-in is offered for this ONE address and
    // no other, so it never becomes a way to guess passwords against real accounts; every other
    // email keeps the invite check plus emailed code, untouched.

    /// The single address permitted to sign in with a password.
    ///
    /// `nonisolated` because `isReviewerEmail` below is, and reads this. The class is `@MainActor`,
    /// so without this the read crosses isolation: a warning in Swift 5 and an ERROR in Swift 6.
    /// An immutable string constant is safe to read from anywhere, which is what makes the
    /// annotation honest rather than a silencer.
    nonisolated static let reviewerEmail = "review@flim-app.com"

    /// Whether `email` is the App Review address. `nonisolated` so it is callable from anywhere,
    /// including tests, without hopping to the main actor for a string comparison.
    nonisolated static func isReviewerEmail(_ email: String) -> Bool {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == reviewerEmail
    }

    /// Signs the App Review account in with a password.
    ///
    /// Re-checks the address rather than trusting the caller. The UI only offers this path for the
    /// reviewer address, but a guard that exists in one place is a guard that moves when the UI is
    /// refactored, and the whole safety argument rests on this being unreachable for real accounts.
    func signInWithPassword(email: String, password: String) async throws {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.isReviewerEmail(normalized) else { throw AuthError.notInvited }
        try await supabase.auth.signIn(email: normalized, password: password)
        let session = try await supabase.auth.session
        noteSession(session.user.id)
        PendingRollInvite.settle(for: normalized)
        // Captured AFTER noteSession, which is the call that bumps. Capturing before it means
        // this sign-in's own bump immediately invalidates its own generation, so the guard below
        // can never pass and the flag is never lowered.
        let epoch = AccountEpoch.current
        isResolvingProfile = true
        isAuthenticated = true
        await refreshCurrentUser(id: session.user.id)
        // Only the sign-in that is still current may lower this flag. Otherwise a superseded
        // sign-in clears it while a NEWER one is still resolving, and the router briefly shows the
        // username screen, which is the exact flash the flag exists to prevent.
        guard AccountEpoch.isCurrent(epoch) else { return }
        isResolvingProfile = false
    }

    // MARK: - Email OTP

    func sendOTP(email: String) async throws {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Invite gate: only allow-listed emails may request a code. Checked server-side
        // via the `is_email_allowed` RPC (reachable by the anon role before sign-in).
        guard try await isEmailAllowed(normalized) else {
            throw AuthError.notInvited
        }
        try await supabase.auth.signInWithOTP(email: normalized, redirectTo: redirectURL)
        pendingEmail = normalized
    }

    /// Returns whether `email` is on the invite allowlist.
    private func isEmailAllowed(_ email: String) async throws -> Bool {
        try await supabase
            .rpc("is_email_allowed", params: ["p_email": email])
            .execute()
            .value
    }

    /// How many invites the signed-in account has left.
    ///
    /// Three states, and the difference between the last two matters to the UI: a real count, an
    /// account deliberately granted unlimited (the server stores NULL for that), and "we do not
    /// know", which is what a network failure or a server that has not run the quota migration
    /// yet both look like.
    enum InviteQuota: Equatable {
        case remaining(Int)
        case unlimited
        /// Never render a number for this. Not zero: showing "0 invites left" to someone whose
        /// request merely failed would tell them they are out when they are not.
        case unknown

        /// What a fresh read for the SAME account leaves standing: a failed read (`.unknown`)
        /// never replaces an answer already known, or one failed refresh turns a known
        /// `.remaining(0)` back into a "maybe" and brings back an invite button whose code is dead.
        func updated(with fresh: InviteQuota) -> InviteQuota { fresh == .unknown ? self : fresh }
    }

    /// One invite the caller has already spent, and who it went to.
    ///
    /// `handle` is nil when the person was allowlisted but has not created an account yet. The
    /// server NEVER returns the email an invite was sent to: `allowed_emails` is otherwise
    /// unreadable by clients and this read path must not become the hole that exposes it.
    struct SentInvite: Decodable, Identifiable, Equatable {
        let handle: String?
        let sentAt: Date
        /// Whether they have taken a photo, which is what earns the inviter one back.
        let activated: Bool

        /// `sentAt` is the stable identity here, not the handle: a pending invite has no handle,
        /// and two of them would collide into one row.
        var id: Date { sentAt }

        enum CodingKeys: String, CodingKey {
            case handle
            case sentAt = "sent_at"
            case activated
        }
    }

    /// The people this account has invited, oldest first.
    ///
    /// FAILS SOFT to an empty list for the same reason `ownInviteQuota` does: the server must run
    /// the migration that adds `get_own_invites_sent()` before this can succeed, and a client that
    /// shipped first would otherwise throw. An empty list is also a perfectly ordinary answer, so
    /// the screen already has to render it well.
    func ownInvitesSent() async -> [SentInvite] {
        (try? await supabase.rpc("get_own_invites_sent").execute().value) ?? []
    }

    /// Reads the caller's OWN remaining invites.
    ///
    /// An RPC rather than a column read on purpose: `invite_uses_remaining` is not in the
    /// `GRANT SELECT` column list on `users`, so it is unreadable by direct select even for the
    /// row's own owner. `get_own_invite_quota()` is pinned to `auth.uid()` inside its body and
    /// takes no parameters, so there is nothing to point at another account.
    ///
    /// FAILS SOFT, deliberately. The server must run the quota migration before this function
    /// exists, and a client that shipped first would otherwise throw on a missing function. Any
    /// failure returns `.unknown` and the invite screen simply says nothing about counts, which
    /// makes the deploy order between this build and that migration a non-issue.
    func ownInviteQuota() async -> InviteQuota {
        do {
            let remaining: Int? = try await supabase.rpc("get_own_invite_quota").execute().value
            guard let remaining else { return .unlimited }
            return .remaining(max(0, remaining))
        } catch {
            return .unknown
        }
    }

    /// Redeems an invite code for `email`, allowlisting it server-side. Returns `true` if the
    /// code was valid (also `true`, idempotently, if the email was already allowlisted).
    /// `false` means the code doesn't exist. The caller is responsible for proceeding via
    /// `sendOTP(email:)` on success, `is_email_allowed` stays the single source of truth there.
    /// Who a personal invite code belongs to, for the sign-in screen to say so before any email
    /// is sent. `nil` for a code the server will not currently accept, whichever reason: the RPC
    /// answers identically for a spent code and a made-up one (see `invite_preview`).
    struct InvitePreview: Decodable, Equatable {
        /// Optional because the preview is read signed out and the server is withdrawing this id
        /// from signed-out callers: a NULL, or no key at all, must never fail the whole preview.
        /// After sign-in the inviter comes from `ownInviter(pending:)` instead.
        let inviterId: UUID?
        let username: String
        let displayName: String?
        /// Set when the code is a roll's: the roll it opens, whose creator is the inviter.
        var rollName: String? = nil
        /// "personal", "campaign" or "roll" (server, 2026-09-15). nil from a server that predates
        /// it, which reads as personal: the only wrong guess that costs nothing.
        var kind: String? = nil
        enum CodingKeys: String, CodingKey {
            case inviterId = "inviter_id", username, displayName = "display_name", rollName = "roll_name", kind
        }
        /// A cohort code: the person it names made the code, but did not invite THIS person, so
        /// the first visit must not pretend they know each other.
        var isCampaign: Bool { kind == "campaign" }
        /// What the screen calls them: the display name when there is one, else the handle.
        var shownName: String {
            if let displayName, !displayName.trimmingCharacters(in: .whitespaces).isEmpty { return displayName }
            return "@\(username)"
        }
    }

    func previewInvite(code: String) async -> InvitePreview? {
        let normalized = Self.normalizeInviteCode(code)
        guard normalized.count == 6 else { return nil }
        let rows: [InvitePreview]? = try? await supabase
            .rpc("invite_preview", params: ["p_code": normalized])
            .execute().value
        return rows?.first
    }

    /// Puts someone with no invite code on the waitlist. Read signed out like `previewInvite`:
    /// `join_waitlist` is callable by anon and answers with one word, which `Waitlist.Outcome`
    /// reads. Any thrown error (no network, the server down) is `unreachable`, never a throw, so
    /// the sheet has exactly four cases to draw.
    func joinWaitlist(name: String, email: String) async -> Waitlist.Outcome {
        do {
            let response = try await supabase
                .rpc("join_waitlist", params: ["p_name": name, "p_email": email])
                .execute()
            return Waitlist.Outcome.parse(response.data)
        } catch {
            return .unreachable
        }
    }

    /// One row of `get_own_inviter()`: who invited the signed-in account, and how.
    struct OwnInviterRow: Decodable, Equatable {
        let inviterId: UUID
        /// "personal", "campaign" or "roll"; nil on a legacy row, which reads as personal unless
        /// the preview said otherwise.
        let via: String?
        enum CodingKeys: String, CodingKey { case inviterId = "inviter_id", via }
    }

    /// Who invited the signed-in account, for the one-way follow a new account makes. Asked of the
    /// server (`get_own_inviter`, pinned to the caller), because the signed-out preview no longer
    /// carries the id. What the sign-in screen noted is the fallback, see `resolveInviter`.
    ///
    /// `answered` says whether the server replied at all, so the caller can keep what the sign-in
    /// screen noted when it did not (the fallback is then only the preview's id, if any).
    func ownInviter(pending: PendingInviter.Entry) async -> (inviter: NewAccountIntro.Inviter?, answered: Bool) {
        do {
            let rows: [OwnInviterRow] = try await supabase.rpc("get_own_inviter").execute().value
            return (Self.resolveInviter(rows: rows, pending: pending), true)
        } catch {
            return (Self.resolveInviter(rows: nil, pending: pending), false)
        }
    }

    /// The server's answer wins. With a row: its id, and `via == "campaign"` for the cohort flag,
    /// falling back to the preview's kind when `via` is null. With no row (none, or a server
    /// without the function yet): the preview's id when it had one, else no inviter.
    ///
    /// The name is the sign-in screen's, and it only travels with an id it can belong to: if the
    /// preview named a different person than the server (an email already allowlisted by an
    /// earlier code), it is dropped rather than put on the wrong person. A preview with no id
    /// cannot show that it matches, so its name is dropped under a server row too.
    nonisolated static func resolveInviter(rows: [OwnInviterRow]?, pending: PendingInviter.Entry) -> NewAccountIntro.Inviter? {
        if let row = rows?.first {
            let isCampaign = row.via.map { $0 == "campaign" } ?? pending.isCampaign
            let name = pending.id == row.inviterId ? pending.name : ""
            return NewAccountIntro.Inviter(id: row.inviterId, name: name, isCampaign: isCampaign)
        }
        guard let id = pending.id else { return nil }
        return NewAccountIntro.Inviter(id: id, name: pending.name, isCampaign: pending.isCampaign)
    }

    func redeemInvite(code: String, email: String) async throws -> Bool {
        let normalizedCode = Self.normalizeInviteCode(code)
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        do {
            let redeemed: Bool = try await supabase
                .rpc("redeem_invite", params: ["p_code": normalizedCode, "p_email": normalizedEmail])
                .execute()
                .value
            // Consumed by the `verifyOTP` that completes this same sign-up, once a session
            // actually exists for the activation RPC to attribute the event to. Persisted (see
            // `PendingInviteRedeemed`), not just held in memory, so it survives the app being
            // reclaimed while the person is off reading the code out of their email.
            if redeemed { PendingInviteRedeemed.markRedeemed(for: normalizedEmail) }
            return redeemed
        } catch let error as PostgrestError where Self.isRateLimited(code: error.code, message: error.message) {
            throw AuthError.rateLimited
        }
    }

    func verifyOTP(token: String) async throws {
        guard let email = pendingEmail else { return }
        try await supabase.auth.verifyOTP(email: email, token: token, type: .email)
        let session = try await supabase.auth.session
        noteSession(session.user.id)
        // Whatever is left in `PendingInvite` at this point either was already consumed into
        // this sign-in's invite field or never applied to it (a code typed by hand takes
        // priority, see `adoptPendingInvite`). Either way it must not survive to prefill the
        // NEXT account that signs into this device.
        _ = PendingInvite.take()
        PendingRollInvite.settle(for: email)
        // Keyed by `email`, not a bare flag: only a redemption that actually belongs to THIS
        // email can complete here, so a code redeemed for one address and abandoned can never
        // attach itself to a later, unrelated sign-in. See `PendingInviteRedeemed`.
        if PendingInviteRedeemed.take(for: email) {
            Activation.log(.inviteRedeemed)
        }
        let epoch = AccountEpoch.current   // after the bump, see signInWithPassword
        isResolvingProfile = true
        isAuthenticated = true
        await refreshCurrentUser(id: session.user.id)
        // Only the sign-in that is still current may lower this flag. Otherwise a superseded
        // sign-in clears it while a NEWER one is still resolving, and the router briefly shows the
        // username screen, which is the exact flash the flag exists to prevent.
        guard AccountEpoch.isCurrent(epoch) else { return }
        isResolvingProfile = false
        pendingEmail = nil
    }

    // Handles magic link tap on real device
    func handle(url: URL) async {
        let epoch = AccountEpoch.current
        do {
            try await supabase.auth.session(from: url)
            let session = try await supabase.auth.session
            noteSession(session.user.id)
            await refreshCurrentUser(id: session.user.id)
        } catch {
            guard AccountEpoch.isCurrent(epoch) else { return }
            self.error = "Sign-in link expired. Please request a new one."
        }
    }

    // MARK: - Username Setup

    /// Why a username is rejected, or nil if it is fine.
    ///
    /// Exists because the sign-up screen only disabled the Continue button, so typing something
    /// like "apple-review" left a person staring at a dead button with no idea which of the rules
    /// they had broken. The static hint above the field was also wrong: it said "letters and
    /// numbers only" while underscores have always been allowed.
    ///
    /// Empty returns nil deliberately. Nagging someone before they have typed anything is noise,
    /// not help.
    ///
    /// Character problems are reported BEFORE length problems: a too-short name fixes itself as
    /// you keep typing, whereas an illegal character never will, so it is the more useful thing to
    /// say first when a name is both.
    nonisolated static func usernameRejection(_ username: String) -> String? {
        guard !username.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "_"))
        guard username.unicodeScalars.allSatisfy(allowed.contains) else {
            return "Letters, numbers and underscores only."
        }
        if username.count < 3 { return "A little longer: at least 3 characters." }
        if username.count > 20 { return "A little shorter: 20 characters at most." }
        return nil
    }

    /// Valid usernames: 3–20 chars, letters/numbers/underscore only.
    nonisolated static func isValidUsername(_ username: String) -> Bool {
        let chars = CharacterSet.alphanumerics.union(.init(charactersIn: "_"))
        return (3...20).contains(username.count)
            && username.unicodeScalars.allSatisfy(chars.contains)
    }

    func setUsername(_ username: String, displayName: String? = nil) async throws {
        let session = try await supabase.auth.session
        let userId = session.user.id
        let email = session.user.email ?? ""
        let name = displayName.map(Self.fitDisplayName)
        let trimmedName = (name?.isEmpty ?? true) ? nil : name

        struct InsertUser: Encodable {
            let id: UUID
            let email: String
            let username: String
            let inviteCode: String
            let displayName: String?
            enum CodingKeys: String, CodingKey {
                case id, email, username
                case inviteCode = "invite_code"
                case displayName = "display_name"
            }
        }
        struct UpdateUsername: Encodable {
            let username: String
            let displayName: String?
            enum CodingKeys: String, CodingKey {
                case username
                case displayName = "display_name"
            }
        }

        // Table-level SELECT on `users` is revoked (column-scoped grants only), which the
        // ON CONFLICT machinery behind `.upsert()` needs even with `return=minimal`, it 403s.
        // So: insert first (this is the first-ever write for a new account). If the row
        // already exists (id PK conflict, e.g. re-running onboarding), fall back to a plain
        // update. Both use `return=minimal` and never chain `.select()`, that too needs
        // table-level SELECT and 403s.
        do {
            _ = try await supabase
                .from("users")
                .insert(InsertUser(id: userId, email: email, username: username,
                                   inviteCode: Self.randomCode(), displayName: trimmedName),
                        returning: .minimal)
                .execute()
        } catch let error as PostgrestError where error.code == "23505" {
            if Self.isPrimaryKeyConflict(error) {
                do {
                    _ = try await supabase
                        .from("users")
                        .update(UpdateUsername(username: username, displayName: trimmedName),
                                returning: .minimal)
                        .eq("id", value: userId.uuidString)
                        .execute()
                } catch let updateError as PostgrestError where updateError.code == "23505" {
                    // The username unique constraint, this time on the update path.
                    throw AuthError.usernameTaken
                }
            } else {
                // Postgres unique_violation on the username unique constraint.
                throw AuthError.usernameTaken
            }
        }
        // Refetch via the RPC, plain selects can't read email/invite_code (column grants).
        await refreshCurrentUser(id: userId)
    }

    /// Distinguishes a 23505 on the `users` PK (`id`, meaning the row already exists) from one
    /// on the `username` unique constraint, using the constraint name Postgres reports.
    static func isPrimaryKeyConflict(_ error: PostgrestError) -> Bool {
        let text = "\(error.detail ?? "") \(error.message)".lowercased()
        return text.contains("users_pkey") || text.contains("(id)")
    }

    /// The display name's ceiling, counted the way the phone counts characters. Signup took any
    /// length and the profile's Name sheet cut at 40 on save without saying so (found
    /// 2026-09-22): a name written long at signup lost its tail the first time that sheet was
    /// opened and saved, even unchanged. One number now, kept by both fields as they are typed
    /// (with a count in view) and by the column (`users_display_name_length_check`), so nothing
    /// is ever thrown away at save time.
    nonisolated static let displayNameMaxLength = 40

    /// A name as it is stored: surrounding whitespace dropped, never past `displayNameMaxLength`.
    /// Both fields already stop at the limit; this is the writer's own guarantee of the same.
    nonisolated static func fitDisplayName(_ name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(displayNameMaxLength))
    }

    /// Updates the optional display name and refreshes `currentUser`.
    func setDisplayName(_ name: String) async throws {
        let session = try await supabase.auth.session
        struct Update: Encodable { let display_name: String }
        _ = try await supabase
            .from("users")
            .update(Update(display_name: Self.fitDisplayName(name)),
                    returning: .minimal)
            .eq("id", value: session.user.id.uuidString)
            .execute()
        await refreshCurrentUser(id: session.user.id)
    }

    /// Updates the profile bio and refreshes `currentUser`.
    /// Sends the phone's accent pick up to the row. Fire-and-forget from the pickers; the local
    /// value is already applied, so a failed round trip costs nothing visible and the next
    /// profile load sends it again (see `AccentSync`).
    func setAccent(_ name: String) async throws {
        guard FlimAccentPalette.names.contains(name) else { return }
        // Epoch-bound like every other write here: the session read and the update are both
        // suspensions an account switch can land in, and the row written is whoever the SESSION
        // is by then. Bound to the account this call started under, so a switch mid-flight
        // writes nothing and never repaints the new account's `currentUser` with the old pick
        // (nightly review, 2026-09-10).
        let epoch = AccountEpoch.current
        let startedAs = currentUser?.id
        let session = try await supabase.auth.session
        // `startedAs` is nil during sign-up (the row is being made); nothing to protect then.
        guard AccountEpoch.isCurrent(epoch), startedAs == nil || session.user.id == startedAs else { return }
        struct Update: Encodable { let accent_color: String }
        _ = try await supabase
            .from("users")
            .update(Update(accent_color: name), returning: .minimal)
            .eq("id", value: session.user.id.uuidString)
            .execute()
        guard AccountEpoch.isCurrent(epoch) else { return }
        currentUser?.accentColor = name
    }

    /// Runs on every profile load. Server wins when it has a name; otherwise the phone's pick
    /// goes up once. Writing UserDefaults directly is what FlimApp's `@AppStorage` observes, so
    /// the environment accent follows without a restart.
    private func reconcileAccent(with profile: AppUser?) {
        guard let profile else { return }
        let local = UserDefaults.standard.string(forKey: AccentSync.key)
        switch AccentSync.decision(local: local, server: profile.accentColor) {
        case .applyServer(let name):
            UserDefaults.standard.set(name, forKey: AccentSync.key)
        case .uploadLocal(let name):
            Task { try? await setAccent(name) }
        case .nothing:
            break
        }
    }

    func setBio(_ bio: String) async throws {
        let session = try await supabase.auth.session
        struct Update: Encodable { let bio: String }
        _ = try await supabase
            .from("users")
            .update(Update(bio: bio.trimmingCharacters(in: .whitespacesAndNewlines)),
                    returning: .minimal)
            .eq("id", value: session.user.id.uuidString)
            .execute()
        await refreshCurrentUser(id: session.user.id)
    }

    /// Sets (or clears) the signed-in account's chosen badge selection, via the zero-trust
    /// `set_displayed_badges` RPC (own row only, no user-id argument exists). Passing `nil`
    /// reverts to the server's rarest-four default; passing `[]` stores the deliberate
    /// "show none" state; passing a non-empty ordered list stores that exact order.
    ///
    /// The RPC itself enforces the cap, rejects duplicates and unearned ids, so a rejection here
    /// is always a real refusal, not this client's own bug — the caller (`BadgePickerSheet`)
    /// surfaces the thrown error and leaves the sheet open so the pick is retryable, mirroring
    /// `setBio`/`setDisplayName`'s dismiss-only-on-success shape.
    func setDisplayedBadges(_ badgeIds: [String]?) async throws {
        let session = try await supabase.auth.session
        // NOT a plain `struct Params: Encodable { let p_badge_ids: [String]? }`: Codable
        // synthesis encodes an Optional property with `encodeIfPresent`, which DROPS the key
        // entirely when the value is nil rather than writing JSON `null`. The RPC has no default
        // for `p_badge_ids` (see the migration), so a dropped key is a missing argument, not
        // "pass null" — Postgrest would 404 with "function ... does not exist" instead of
        // reaching the SQL function's own `IF p_badge_ids IS NULL` branch. This writes the key
        // unconditionally, `null` or the array, so "revert to automatic" actually reaches SQL.
        struct Params: Encodable {
            let p_badge_ids: [String]?
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if let p_badge_ids {
                    try container.encode(p_badge_ids, forKey: .p_badge_ids)
                } else {
                    try container.encodeNil(forKey: .p_badge_ids)
                }
            }
            enum CodingKeys: String, CodingKey { case p_badge_ids }
        }
        _ = try await supabase.rpc("set_displayed_badges", params: Params(p_badge_ids: badgeIds)).execute()
        await refreshCurrentUser(id: session.user.id)
    }

    /// Sets the profile avatar from one of the user's photos. Copies the image into its own
    /// Storage object so the avatar survives the source photo being deleted.
    /// Returns whether it landed, like its `fromImageData` sibling. Returning Void here meant a
    /// failure was swallowed at the source, so even the caller that wanted to report it could not.
    @discardableResult
    func setAvatar(fromPhotoPath sourcePath: String) async -> Bool {
        guard let raw = await imageData(atPath: sourcePath) else { return false }
        return await setAvatar(fromImageData: raw)
    }

    /// Downloads a stored image so a caller can work with the bytes before setting them, which is
    /// what the profile cropper needs: it has to show the photo before it can crop it. Kept on the
    /// service rather than reached for from a view, so nothing outside a service talks to Storage.
    func imageData(atPath path: String) async -> Data? {
        try? await supabase.storage.from("photos").download(path: path)
    }

    /// Sets the profile avatar from raw image data the user picked out of their photo library.
    ///
    /// Deliberately does NOT run the FLIM look over it. The grade is fitted against our own
    /// capture pipeline, so a camera-roll photo that some other app already processed would be
    /// graded twice and come out wrong. It also keeps "a FLIM photo" meaning something specific
    /// rather than a filter anything can be pushed through.
    ///
    /// Downscaled to the same 256pt an avatar copied from a Darkroom shot gets, so an imported
    /// picture can't quietly become the largest object in the bucket.
    /// Returns false when the upload or the row update failed, so the caller can say so. It used
    /// to return Void, which made a failed avatar indistinguishable from the user imagining it.
    @discardableResult
    func setAvatar(fromImageData raw: Data) async -> Bool {
        guard let session = try? await supabase.auth.session,
              let dest = await uploadOwnedImage(raw, prefix: "avatar", userId: session.user.id, longEdge: 512)
        else { return false }
        let old = currentUser?.avatarPath
        struct Update: Encodable { let avatar_path: String }
        guard (try? await supabase
            .from("users").update(Update(avatar_path: dest), returning: .minimal)
            .eq("id", value: session.user.id.uuidString).execute()) != nil
        else { return false }
        await refreshCurrentUser(id: session.user.id)
        cleanupOldCopy(old, keeping: dest, prefix: "avatar")
        return true
    }

    /// Sets the profile cover/header from one of the user's photos (its own Storage copy).
    @discardableResult
    func setCover(fromPhotoPath sourcePath: String) async -> Bool {
        guard let raw = try? await supabase.storage.from("photos").download(path: sourcePath) else { return false }
        return await setCover(fromImageData: raw)
    }

    /// Sets the cover from a picked library photo. Same reasoning as `setAvatar(fromImageData:)`:
    /// no FLIM grade on an imported picture, and downscaled to the cover's own 640pt cap.
    /// Returns false when the upload or the row update failed, so the caller can say so. It used
    /// to return Void, which made a failed cover indistinguishable from the user imagining it.
    @discardableResult
    func setCover(fromImageData raw: Data) async -> Bool {
        guard let session = try? await supabase.auth.session,
              let dest = await uploadOwnedImage(raw, prefix: "cover", userId: session.user.id, longEdge: 1280)
        else { return false }
        let old = currentUser?.coverPath
        struct Update: Encodable { let cover_path: String }
        guard (try? await supabase
            .from("users").update(Update(cover_path: dest), returning: .minimal)
            .eq("id", value: session.user.id.uuidString).execute()) != nil
        else { return false }
        await refreshCurrentUser(id: session.user.id)
        cleanupOldCopy(old, keeping: dest, prefix: "cover")
        return true
    }

    /// Writes image data into a fresh object in the user's own folder, returning its path.
    ///
    /// Shared by both sources: a Darkroom shot (downloaded first, so the avatar survives the
    /// source photo being deleted) and a photo picked from the library. Neither is graded, and
    /// both land at the same size cap, so where a profile picture came from makes no difference
    /// to what gets stored.
    /// `longEdge` is in PIXELS. It used to be a point size that `thumbnail` silently doubled, so
    /// the call sites passed 256 and 640 and stored 512 and 1280. The doubling is gone; the
    /// numbers below are the same stored sizes, written out.
    private func uploadOwnedImage(_ raw: Data, prefix: String, userId: UUID, longEdge: CGFloat) async -> String? {
        // Downscale, an avatar/cover never needs the full image (saves storage + egress).
        //
        // Refuses rather than falling back to the raw bytes, which is what it used to do. A
        // profile picture comes from the photo library, so unlike everything else in the bucket
        // its bytes are the user's file in the user's format: a PNG screenshot, an HEIC from the
        // camera, whatever they picked. ImageIO reads all of those and re-encodes, which is why
        // the INPUT format has never mattered.
        //
        // When that conversion fails, `?? raw` uploaded the ORIGINAL instead — undownscaled, and
        // labelled `image/jpeg` under a `.jpg` name whatever it actually was. That is the only
        // path in the app that can put a multi-megabyte file in the bucket, and it stores a lie
        // about its own type. Failing is better: the caller already returns false and the UI
        // already says so.
        //
        // `thumbnail` always encodes JPEG (`thumbEncoding`, HEIC was measured and rejected), but
        // the content type and path suffix below are still derived from whatever it actually
        // produced rather than assumed, so a future change to that encoding can't silently
        // mislabel the object it just uploaded.
        guard let encoded = InstantFilmProcessor.thumbnail(from: raw, longEdge: longEdge) else { return nil }
        let dest = "\(userId.uuidString.lowercased())/\(prefix)-\(UUID().uuidString.lowercased()).\(encoded.format.pathExtension)"
        // A fresh UUID per upload and no upsert, so the object at `dest` never changes: the same
        // year-long cache lifetime as the photos (`PhotoService.immutableCacheControl`).
        do {
            try await supabase.storage.from("photos")
                .upload(dest, data: encoded.data,
                        options: FileOptions(cacheControl: PhotoService.immutableCacheControl,
                                             contentType: encoded.format.contentType))
            return dest
        } catch { return nil }
    }

    /// Whether a redeem failure was the server refusing for rate limiting, rather than a bad code.
    ///
    /// Two shapes because the RPC signals it two ways depending on how it raises: a SQLSTATE
    /// (`P0003`) and a message. Extracted so the rule can be tested at all: inside a `catch where`
    /// clause it was reachable only by provoking a real 429 from the live server, and getting it
    /// wrong turns "slow down for a minute" into "your invite code is invalid", which sends
    /// someone off to ask for a new code that will fail exactly the same way.
    nonisolated static func isRateLimited(code: String?, message: String?) -> Bool {
        code == "P0003" || message == "rate_limited"
    }

    /// Whether an old avatar/cover copy is safe to delete.
    ///
    /// This is the only delete in the app that runs without asking, so it is the one worth
    /// pinning. It must be true ONLY for a resized copy this code made (those paths carry an
    /// `avatar-` or `cover-` segment). A real capture never does, and deleting one would destroy
    /// a photograph to save a few kilobytes.
    nonisolated static func shouldCleanUpOldCopy(_ old: String?, keeping newPath: String, prefix: String) -> Bool {
        guard let old, !old.isEmpty, old != newPath else { return false }
        return old.contains("/\(prefix)-")
    }

    /// Best-effort delete of a previous avatar/cover copy (only our own copies, never a real photo).
    private func cleanupOldCopy(_ old: String?, keeping newPath: String, prefix: String) {
        guard let old, Self.shouldCleanUpOldCopy(old, keeping: newPath, prefix: prefix) else { return }
        Task { _ = try? await supabase.storage.from("photos").remove(paths: [old]) }
    }

    func signOut() async throws {
        // Local state is cleared in a `defer`, so it happens even if the network call throws.
        //
        // It used to come after, and the only caller uses `try?`: a sign-out that failed on a
        // flaky connection therefore left the app fully signed in with the error swallowed, and
        // left a session behind that a later sign-in had to displace. Signing out is a local
        // intention first and a server round trip second; the round trip failing must not mean
        // the user stays signed in.
        defer {
            currentUser = nil
            isAuthenticated = false
            pendingEmail = nil
            needsResync = false
            noteSession(nil)
            ProfileCache.clearAll()
            NotificationCenter.default.post(name: .flimAccountDidChange, object: nil)
        }
        // A staged undoable action (a Darkroom delete inside its window) belongs to this
        // account and commits with this session. It must land before the session goes:
        // the account-change flush in ContentView runs after the sign-out, when the epoch
        // has moved and no credential is left, so a commit from there cannot reach the server.
        await UndoCenter.shared.flushAndWait()
        // Before the session goes, not after: the device_tokens row is only deletable
        // by the account that owns it, so once signOut() lands there is no longer any
        // way to detach this device. Leaving it attached meant the next digest for
        // this account was delivered to whoever signed in here afterwards, carrying
        // this account's follow list with it.
        await RemotePush.unregisterCurrentDevice()
        try await supabase.auth.signOut()
    }

    /// What the account-deletion page shows before the held confirm: server-side counts of
    /// the caller's photos, created rolls, and posts (the `account_inventory` RPC, pinned to
    /// auth.uid()). Server counts on purpose: the client's photo list is paginated and any
    /// local count would understate exactly when the number matters most. `nil` on any
    /// failure; the page then says it couldn't load the numbers rather than showing zeros.
    struct AccountInventory: Codable {
        let photos: Int
        let rollsCreated: Int
        let posts: Int
        enum CodingKeys: String, CodingKey {
            case photos
            case rollsCreated = "rolls_created"
            case posts
        }
    }

    func accountInventory() async -> AccountInventory? {
        try? await supabase.rpc("account_inventory").single().execute().value
    }

    /// Permanently deletes the account + all associated data (App Store Guideline 5.1.1(v)).
    ///
    /// ONE server call. `delete_account` removes the auth user, and the delete cascades
    /// auth.users to public.users to every dependent row (photos, rolls, memberships, posts,
    /// reports) inside a single transaction: it either all happens or none of it does. The
    /// stored bytes are not touched here at all. Once the photo rows are gone every object under
    /// the user's prefix is an orphan, and the daily `sweep-orphaned-storage` run removes it,
    /// every rendition and the avatar and cover included, so nothing depends on a hand-kept list
    /// of paths that could drift.
    ///
    /// The client used to do this in three steps: delete the photo rows, remove the storage
    /// folder page by page, then call the RPC. When the RPC failed after the first two had
    /// succeeded (a timeout, a dropped connection, a transient 5xx), the account survived with
    /// every row and byte already gone while the page said "Nothing was deleted." With the whole
    /// thing in one transaction that sentence is true for every failure, and a retry starts from
    /// exactly where the person left it. Nothing needs remembering across launches.
    func deleteAccount() async throws {
        // Same reason as signOut(): a pending undoable action commits while the account and
        // its session still exist, instead of failing against a deleted account and showing
        // its failure line on the sign-in screen.
        await UndoCenter.shared.flushAndWait()
        try await supabase.rpc("delete_account").execute()
        try? await supabase.auth.signOut()
        currentUser = nil
        isAuthenticated = false
        needsResync = false
        ProfileCache.clearAll()
        // The deleted account's tiles must not keep showing on the home screen: there is no
        // account left to own them, and a reinstall on the same device would otherwise start
        // from stale widgets rather than a clean slate.
        WidgetSync.clear()
        // Same reason signOut bumps: clearing the account without advancing the generation leaves
        // an in-flight profile fetch from the departing session able to repopulate currentUser.
        noteSession(nil)
    }

    // MARK: - Helpers

    /// The signed-in user's FULL row, email + invite_code are hidden from plain table selects
    /// by column-level grants, so the own row comes through the locked-down get_own_profile RPC.
    /// The signed-in user's profile, verified to actually BE the signed-in user's.
    ///
    /// `get_own_profile()` is `SELECT * FROM users WHERE id = auth.uid()`, so it is correct by
    /// construction on the server. What it cannot defend against is being asked with the wrong
    /// token: if a request goes out carrying a previous session's JWT, the server answers
    /// truthfully for THAT user and the app displays the wrong account with no error anywhere.
    ///
    /// This is not theoretical. Signing in as the App Review account produced a session for that
    /// account, confirmed by its `last_sign_in_at`, while the app showed the previous user's
    /// profile. Whatever the exact cause on the client, the guard below turns a wrong-account
    /// display into no account at all, which routes to the username screen instead of silently
    /// presenting someone else's identity.
    ///
    /// The `id` parameter used to be ignored entirely, which is what made the mismatch invisible:
    /// the function took the thing it needed to check and then didn't check it.
    private func fetchUserProfile(id: UUID) async throws -> AppUser? {
        let profile: AppUser
        do {
            profile = try await supabase.rpc("get_own_profile").single().execute().value
        } catch let error as URLError {
            // Could not reach the server at all. Deliberately rethrown rather than folded into
            // nil: nil means "this account has no profile yet", which routes a person to sign-up,
            // and doing that to someone who simply has no signal is how they get locked out.
            throw error
        } catch {
            // The server answered and had nothing for us. That is the genuine new-user path, and
            // it must keep working, which is why only URLError is treated as unavailable rather
            // than every error.
            return nil
        }

        guard profile.id == id else {
            // Loud, because it means the client and the server disagree about who is signed in.
            Logger(subsystem: "com.flim.app", category: "auth")
                .fault("profile identity mismatch: session \(id, privacy: .public) got profile \(profile.id, privacy: .public)")
            assertionFailure("get_own_profile returned a different user than the session")
            return nil
        }
        return profile
    }

    private func listenForAuthChanges() async {
        for await (event, _) in supabase.auth.authStateChanges {
            switch event {
            case .signedIn:
                if let session = try? await supabase.auth.session {
                    noteSession(session.user.id)
                    let epoch = AccountEpoch.current
                    isResolvingProfile = true
                    isAuthenticated = true
                    await refreshCurrentUser(id: session.user.id)
                    guard AccountEpoch.isCurrent(epoch) else { continue }
                    isResolvingProfile = false
                }
            case .signedOut:
                sessionLost()
            case .tokenRefreshed:
                // The client refreshed the token on its own, so the server is reachable again,
                // possibly before the path monitor says so (a captive portal clearing).
                if needsResync { Task { await resyncIfNeeded() } }
            default:
                break
            }
        }
    }

    /// Leaves the account after the session was lost rather than signed out of here.
    private func sessionLost() {
        // Fires for causes the app did not initiate too, an expired or revoked session,
        // so it cannot rely on signOut()'s own bump.
        noteSession(nil)
        currentUser = nil
        isAuthenticated = false
        profileUnavailable = false
        needsResync = false
        ProfileCache.clearAll()
        // The same departure broadcast signOut() posts, so a revoked or expired session
        // gets the same teardown as a tapped Sign Out: caches reset, reminders and Live
        // Activities ended, and `WidgetSync.clear()`, which only this notification's
        // observer in ContentView calls. Before this, the home-screen widget kept showing
        // the departed account under the sign-in screen. After a user-initiated sign-out
        // this is the second post; every step in that observer is idempotent.
        NotificationCenter.default.post(name: .flimAccountDidChange, object: nil)
        // No session is left to delete the device_tokens row with, so this goes through
        // the session-less detach. Best effort, and a no-op after a user-initiated
        // sign-out, which already detached while its session was alive.
        RemotePush.detachAfterSessionLoss()
    }

    static func randomCode(length: Int = 6) -> String {
        let chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        return String((0..<length).map { _ in chars.randomElement()! })
    }

    /// Trims and uppercases an invite code before sending it to `redeem_invite`. The server
    /// normalizes too, this is purely for consistent client-side UX (e.g. matching what the
    /// user sees echoed back on a failure).
    static func normalizeInviteCode(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
