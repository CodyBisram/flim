import SwiftUI

struct EmailAuthView: View {
    @Environment(\.flimAccent) private var accent
    @Environment(AuthService.self) private var auth
    @State private var email = ""
    @State private var isSending = false
    @State private var error: String?
    @State private var showOTP = false
    /// App Review signs in with a password instead of a mailed code. See AuthService.
    @State private var showReviewerSignIn = false
    @ScaledMetric private var subtitleSize = 15

    // Invite-code redemption.
    //
    // The field is available from the START, not revealed by failure. It used to appear only
    // after the server rejected an email, so someone holding a perfectly good invite code was
    // told "this email isn't on the invite list yet, ask whoever invited you to add you" —
    // advice to go and get the thing they already had in their hand. Rejection before
    // opportunity, and the one screen where a new person forms their first impression.
    /// Whether the code field is showing. Opened by tapping the disclosure, or automatically when
    /// the server says this email needs an invite.
    /// Always open since the first-run redesign (2026-09-08). Almost everyone arriving here is
    /// holding a code from a friend's link or message, and the collapsed row made the one thing
    /// they came to do a tap away and easy to miss. Kept as state so the two places that used to
    /// open it (a link, a server rejection) still compile and still focus the field.
    @State private var inviteExpanded = true
    /// Set when the server has told us this email isn't allowlisted. Changes the invite section's
    /// wording from an offer into an instruction, without ever rendering a red rejection.
    @State private var needsInvite = false
    @State private var inviteCode = ""
    @State private var inviteError: String?
    @FocusState private var codeFocused: Bool
    /// Who the typed code belongs to, the moment six characters are in. Shown as "Maya invited
    /// you." and remembered (`PendingInviter`) so the new account follows them once it exists.
    /// `nil` while resolving, for a short code, and for a code the server will not accept.
    @State private var inviter: AuthService.InvitePreview?
    @State private var previewTask: Task<Void, Never>?
    /// The waitlist form, for someone who installed without a code. See `noCodeRow`.
    @State private var showWaitlist = false

    var body: some View {
        ZStack {
            DeskGround()

            VStack(alignment: .leading, spacing: 0) {
                Spacer()

                VStack(alignment: .leading, spacing: 8) {
                    if AppInfo.is17 {
                        // Blend 2, 7a: the wordmark in Caslon.
                        Text(AppInfo.appName)
                            .font(DeskType.serif(48, relativeTo: .largeTitle))
                            .foregroundStyle(FlimTheme.textPrimary)
                    } else {
                        Text(AppInfo.appName)
                            .flimFont(34, weight: .thin, relativeTo: .title3)
                            .tracking(12)
                            .foregroundStyle(FlimTheme.textPrimary)
                    }
                    // One line, not a pitch. The camera says the rest by being the next screen.
                    Text("Just your email to get started.")
                        .font(.system(size: subtitleSize))
                        .foregroundStyle(FlimTheme.textSecondary)
                }
                .padding(.bottom, 40)

                VStack(alignment: .leading, spacing: 6) {
                    Text("EMAIL")
                        .flimFont(11, weight: .medium, relativeTo: .caption)
                        .tracking(2)
                        .foregroundStyle(FlimTheme.textTertiary)

                    TextField("", text: $email, prompt: Text(verbatim: "you@example.com").foregroundStyle(FlimTheme.placeholder))
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .flimFont(17, relativeTo: .body)
                        .foregroundStyle(FlimTheme.textPrimary)
                        .tint(FlimTheme.textPrimary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                        .background((AppInfo.is17 ? FlimTheme.surface : Color(white: 0.1)), in: RoundedRectangle(cornerRadius: 12))
                }

                if let error {
                    Text(error)
                        .flimFont(13, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.error)
                        .padding(.top, 8)
                }

                inviteSection

                Spacer()

                PrimaryButton(title: "Send code", isLoading: isSending, disabled: !canSubmit) {
                    await send()
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 40)
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $showReviewerSignIn) {
            ReviewerSignInSheet(email: email)
        }
        .sheet(isPresented: $showWaitlist) {
            WaitlistSheet(prefilledEmail: email) { name, email in
                await auth.joinWaitlist(name: name, email: email)
            }
        }
        .navigationDestination(isPresented: $showOTP) {
            OTPView()
        }
        // A code that arrived by link fills itself in and opens the section, so the person only
        // has to type their email. Checked on appear as well as by notification because the link
        // can be handled while this view is still being built, before it could receive anything.
        .task { adoptPendingInvite() }
        .onReceive(NotificationCenter.default.publisher(for: .openPersonalInvite)) { _ in
            adoptPendingInvite()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openRollInvite)) { _ in
            adoptPendingInvite()
        }
        // A corrected typo deserves a clean slate: the previous email's verdict shouldn't keep
        // insisting this one needs an invite.
        .onChange(of: email) { _, _ in
            needsInvite = false
            inviteError = nil
            error = nil
        }
    }

    @ViewBuilder
    private var inviteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if inviteExpanded {
                Text(needsInvite ? "You'll need an invite code to join" : "Have an invite code?")
                    .flimFont(14, weight: .medium, relativeTo: .subheadline)
                    .foregroundStyle(FlimTheme.textPrimary)
                Text(needsInvite
                     ? "Enter the code a friend sent you and we'll get you straight in."
                     : "New here? Enter it now and you'll go straight in. Members can leave it blank.")
                    .flimFont(12, relativeTo: .caption)
                    .foregroundStyle(FlimTheme.textSecondary)

                // Its own placeholder, not the roll code field's "ABC123": the two codes are
                // different things, and the same example in both read as one code.
                TextField("", text: $inviteCode, prompt: Text("Invite code").foregroundStyle(FlimTheme.placeholder))
                    .flimFont(24, weight: .thin, design: .monospaced, relativeTo: .title2)
                    .tracking(6)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(FlimTheme.textPrimary)
                    .tint(FlimTheme.textPrimary)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
                    .focused($codeFocused)
                    .onChange(of: inviteCode) { _, new in
                        inviteCode = String(new.uppercased().prefix(6))
                        inviteError = nil
                        resolveInviter()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .background((AppInfo.is17 ? FlimTheme.surface : Color(white: 0.1)), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.top, 6)

                if let inviteError {
                    Text(inviteError)
                        .flimFont(13, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.error)
                        .padding(.top, 4)
                } else if let hint = InviteCopy.codeLengthHint(for: inviteCode) {
                    // Send Code stays off for a half-typed code (see `canSubmit`); this says why,
                    // the same way the join sheet does for a roll code.
                    Text(hint)
                        .flimFont(13, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.textTertiary)
                        .padding(.top, 4)
                }

                // The code resolving into a person is the first thing FLIM says to a newcomer
                // that is about them: who brought you. Quiet, no accent, and it names the one
                // consequence (you will follow them) rather than promising anything on the
                // inviter's behalf.
                if let inviter {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(FlimTheme.textPrimary.opacity(0.1))
                            .frame(width: 34, height: 34)
                            .overlay {
                                Text(String(inviter.shownName.trimmingCharacters(in: CharacterSet(charactersIn: "@")).prefix(1)).uppercased())
                                    .flimFont(15, weight: .light, relativeTo: .body)
                                    .foregroundStyle(FlimTheme.textPrimary)
                            }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(inviter.rollName.map { "\(inviter.shownName) invited you to \($0)." }
                                 ?? (inviter.isCampaign ? "You're in with \(inviter.shownName)'s code." : "\(inviter.shownName) invited you."))
                                .flimFont(15, weight: .medium, relativeTo: .subheadline)
                                .foregroundStyle(FlimTheme.textPrimary)
                            Text(inviter.rollName == nil
                                 ? "You will follow them once you are in."
                                 : "You will follow them, and the roll is waiting once you are in.")
                                .flimFont(12, relativeTo: .caption)
                                .foregroundStyle(FlimTheme.textSecondary)
                        }
                    }
                    .padding(.top, 12)
                    .transition(.opacity)
                } else {
                    noCodeRow
                        .transition(.opacity)
                }
            } else {
                // Collapsed by default so the screen still reads as "enter your email", with the
                // code one tap away for the people who arrived holding one.
                Button {
                    withAnimation(.snappy(duration: 0.2)) { inviteExpanded = true }
                    codeFocused = true
                } label: {
                    Text("Have an invite code?")
                        .flimFont(14, weight: .medium, relativeTo: .subheadline)
                        .foregroundStyle(FlimTheme.ink(accent))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 16)
        .animation(.snappy(duration: 0.2), value: inviteExpanded)
        .animation(.snappy(duration: 0.2), value: needsInvite)
    }

    /// Two ways forward for someone who installed without a code, who used to find only "Invite
    /// only" here and leave. Quiet on purpose: most people on this screen are holding a code, so
    /// it sits under the field in the secondary style and steps aside once a code names its
    /// inviter.
    private var noCodeRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Waitlist.Copy.noCode)
                .flimFont(13, relativeTo: .subheadline)
                .foregroundStyle(FlimTheme.textSecondary)
            // Side by side when they fit, stacked at large type sizes rather than truncated.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { noCodeActions }
                VStack(alignment: .leading, spacing: 0) { noCodeActions }
            }
        }
        .padding(.top, 14)
    }

    @ViewBuilder
    private var noCodeActions: some View {
        ShareLink(item: Waitlist.Copy.shareMessage) {
            noCodeActionLabel(Waitlist.Copy.askFriend)
        }
        .simultaneousGesture(TapGesture().onEnded { Haptics.tap() })
        .accessibilityLabel(Waitlist.Copy.askFriend)
        .accessibilityHint(Waitlist.Copy.askFriendHint)

        Button {
            Haptics.tap()
            codeFocused = false
            showWaitlist = true
        } label: {
            noCodeActionLabel(Waitlist.Copy.joinWaitlist)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Waitlist.Copy.joinWaitlistHint)
    }

    private func noCodeActionLabel(_ title: String) -> some View {
        Text(title)
            .flimFont(14, weight: .medium, relativeTo: .subheadline)
            .foregroundStyle(FlimTheme.ink(accent))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    /// Fills in an invite code that arrived by link.
    ///
    /// Never overwrites something already typed: someone mid-way through entering a code by hand
    /// should not have it swapped underneath them by a stale link.
    private func adoptPendingInvite() {
        // A roll link works here too (1.5.3): the roll's code admits its holder, with the
        // creator as inviter. Peeked, not taken, so the Rolls tab can still open the join sheet
        // once they are in.
        guard inviteCode.isEmpty, let code = PendingInvite.take() ?? PendingRollInvite.peek() else { return }
        inviteCode = code
        withAnimation(.snappy(duration: 0.2)) { inviteExpanded = true }
        Haptics.tap()
        resolveInviter()
    }

    /// Asks the server who the code belongs to once six characters are in, and forgets the
    /// answer the moment the code changes. Cancels an in-flight lookup on every keystroke so a
    /// slow answer for an old code can never label a new one.
    private func resolveInviter() {
        previewTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) { inviter = nil }
        guard inviteCode.count == 6 else { return }
        let code = inviteCode
        previewTask = Task {
            let preview = await auth.previewInvite(code: code)
            guard !Task.isCancelled, inviteCode == code else { return }
            withAnimation(.snappy(duration: 0.2)) { inviter = preview }
        }
    }

    private var isValidEmail: Bool {
        email.contains("@") && email.contains(".")
    }

    /// A half-typed code would fail redemption for no reason, so it blocks submission the same
    /// way a half-typed email does.
    private var canSubmit: Bool {
        guard isValidEmail, !isSending else { return false }
        return inviteCode.isEmpty || inviteCode.count == 6
    }

    private func send() async {
        guard !isSending else { return }
        isSending = true
        error = nil
        inviteError = nil
        defer { isSending = false }

        // The App Review account signs in with a password rather than an emailed code: a reviewer
        // has no inbox for this address and no invite, so the normal flow dead-ends for them.
        // Checked before anything else so the invite gate is never even consulted.
        if AuthService.isReviewerEmail(email) {
            showReviewerSignIn = true
            return
        }

        do {
            // A code entered up front is redeemed as part of the SAME tap. This is the path that
            // removes the old two-round-trip dance: previously you were rejected, then shown the
            // field, then had to redeem, then send again.
            // Skip a redemption that already succeeded for THIS email.
            //
            // redeem_invite is idempotent server-side, so a repeat costs the inviter nothing.
            // What is not free is the shape underneath: redemption succeeds, the sendOTP right
            // after it fails on a network blip, and the person retries. Re-asking is pointless
            // work on the app's own front door, and it puts a second call through a globally
            // rate-gated RPC for a person who is already allowlisted. `redeemedEmails` is the
            // record the sign-up flow already keeps for exactly this address.
            if !inviteCode.isEmpty, !PendingInviteRedeemed.isRedeemed(for: email) {
                // Remembered before the redeem, keyed by this email: whichever sign-in this code
                // ends up admitting, the new account follows the person whose code it was.
                let code = inviteCode
                let preview = inviter
                if let preview { PendingInviter.remember(inviterId: preview.inviterId, name: preview.shownName, isCampaign: preview.isCampaign, for: email) }
                guard try await auth.redeemInvite(code: code, email: email) else {
                    Haptics.error()
                    // Says BOTH things that can be true, because the server cannot tell you
                    // which, and must not.
                    //
                    // Since invites became finite (2026-08-29) a `false` here means one of two
                    // things: the code does not exist, or it exists and its owner has spent all
                    // theirs. `redeem_invite` deliberately returns the same answer for both, so a
                    // stranger cannot probe which codes are real. That is the right call and is
                    // not changing.
                    //
                    // What WAS wrong is the copy. "Check it and try again" asserts a typo, which
                    // is only one of the two cases: someone handed a genuinely correct code by a
                    // real friend, typed correctly, was told to go re-check a code that is not
                    // wrong, and re-typing it would never work. With three invites a head, that
                    // case is not an edge, it is what scarcity is FOR. This wording accuses
                    // nobody, leaks nothing (it is one string either way), and gives a next step
                    // that can actually succeed.
                    inviteError = InviteCopy.redeemFailed
                    return
                }
                // A roll's code typed by hand is held like one from a link, so the roll is waiting
                // once they are in, as this screen says. Asked again only if the first preview
                // never answered.
                var opened = preview
                if opened == nil { opened = await auth.previewInvite(code: code) }
                PendingRollInvite.holdIfRoll(code, preview: opened, for: email)
                Haptics.success()
            }
            try await auth.sendOTP(email: email)
            showOTP = true
        } catch AuthError.notInvited {
            // Deliberately NOT surfaced as an error. Needing an invite is the expected state for
            // every new person, not a mistake they made, so it opens the field and says what to
            // do next instead of colouring the screen red.
            withAnimation(.snappy(duration: 0.2)) {
                needsInvite = true
                inviteExpanded = true
            }
            codeFocused = true
        } catch AuthError.rateLimited where !inviteCode.isEmpty {
            // Shown against the CODE field, not the email field. The person was acting on the
            // code; putting the reason next to an input they did not touch reads as the email
            // being at fault. The global gate is 30/hour across everyone, so this is rare, and
            // rarer still is the person who sees it understanding why without being told.
            Haptics.error()
            inviteError = InviteCopy.redeemRateLimited
        } catch {
            // Our own errors already read as sentences; anything else is the server's or the
            // network's prose, which people cannot act on. A cancelled send shows nothing.
            self.error = (error as? AuthError)?.errorDescription ?? UserFacingError.messageIfNotCancelled(for: error)
        }
    }

}
