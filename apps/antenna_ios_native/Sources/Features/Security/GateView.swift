// SPDX-License-Identifier: AGPL-3.0-only
// The phone's way in (D-170, lib/ui/gate/pin_gate.dart): a new node's PIN, typed twice; later the PIN pad opens the
// app, with Face ID first when it is on (one look unlocks and signs in, CONTROL §22.3). A node made with a password
// (an older install) opens with the password. The core counts wrong PINs and says how long to wait.

import SwiftUI

struct GateView: View {
    @Environment(CoreHost.self) private var host
    @State private var pin = ""
    @State private var first: String?
    @State private var error: String?
    @State private var triedFaceID = false
    /// A PIN node with a password added: the person chose to type the password ("Use your password").
    @State private var typingPassword = false
    @FocusState private var focused: Bool

    /// The node opens with a password: made with one (an older install), or the person chose the added one.
    private var usesPassword: Bool {
        guard let p = host.pin else { return false }
        return (!p.pin && p.password) || (typingPassword && p.password)
    }

    /// The core counts wrong PINs and makes the next one wait (D-170): the pad is off until the wait is over.
    private var waiting: Bool { !usesPassword && (host.pin?.retryAfterMs ?? 0) > 0 }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(usesPassword ? tr("gatePassword") : tr("pinField"), text: $pin)
                        .keyboardType(usesPassword ? .default : .numberPad)
                        .textContentType(usesPassword ? .password : .oneTimeCode)
                        .focused($focused)
                        .disabled(waiting)
                        // A new field when the PIN becomes the password: the keyboard changes with it
                        .id(usesPassword)
                        .accessibilityIdentifier("gate-pin")
                        .onSubmit { Task { await go() } }
                } header: {
                    Text(subtitle)
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red).accessibilityIdentifier("gate-error")
                    }
                }
                Section {
                    Button { Task { await go() } } label: {
                        Text(buttonTitle).frame(maxWidth: .infinity)
                    }
                    .disabled(!valid || host.busy || waiting)
                    .accessibilityIdentifier("gate-go")
                    if waiting {
                        // While the core's wait runs: ask it again whether the wait is over
                        Button { Task { await recheck() } } label: {
                            Text(tr("pinTryAgain")).frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("gate-recheck")
                    }
                    if host.phase != .uninitialized, host.faceIDUnlockReady || (host.phase == .loginRequired && host.faceIDOn) {
                        Button { Task { await faceID() } } label: {
                            Label(tr("faceIdUnlock"), systemImage: "faceid").frame(maxWidth: .infinity)
                        }
                        .disabled(host.busy)
                        .accessibilityIdentifier("gate-faceid")
                    }
                    if host.phase != .uninitialized, let p = host.pin, p.pin, p.password {
                        Button {
                            typingPassword.toggle()
                            pin = ""
                            error = nil
                            focused = false
                            Task {
                                try? await Task.sleep(for: .milliseconds(100))
                                focused = true
                            }
                        } label: {
                            Text(typingPassword ? tr("setupUsePin") : tr("pinUsePassword")).frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("gate-switch-secret")
                    }
                }
                if host.phase == .uninitialized, first == nil {
                    // Someone on a new phone looks for the way to bring the old one over (owner, 10.12.2026): until
                    // the move exists, the first screen says so plainly instead of only offering a new account
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(tr("gateMoveTitle"), systemImage: "iphone.and.arrow.forward")
                                .font(.subheadline.weight(.semibold))
                            Text(tr("gateMoveSoon")).font(.footnote).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("gate-move-soon")
                    }
                }
            }
            .navigationTitle(title)
            .overlay { if host.busy { ProgressView() } }
        }
        .task {
            StartTiming.mark("gate_shown")
            // A wait the core already counts (the app was closed during it): said before anything is typed
            if waiting { error = pinWaitText(host.pin?.retryAfterMs) }
            if host.phase != .uninitialized, host.faceIDUnlockReady, !triedFaceID {
                triedFaceID = true
                await faceID()
            }
            focused = true
        }
        .sensoryFeedback(.error, trigger: error)
    }

    private var title: String {
        switch host.phase {
        case .uninitialized: first == nil ? tr("pinCreateTitle") : tr("pinRepeatTitle")
        default: usesPassword ? tr("pwUnlockTitle") : tr("pinUnlockTitle")
        }
    }

    private var subtitle: String {
        switch host.phase {
        case .uninitialized: first == nil ? tr("pinCreateBody") : tr("pinRepeatBody")
        default: usesPassword ? tr("gatePassword") : tr("pinFieldHelper")
        }
    }

    private var buttonTitle: String {
        host.phase == .uninitialized ? tr("pinNext") : tr("pinOpen")
    }

    private var valid: Bool {
        usesPassword ? !pin.isEmpty : (4...6).contains(pin.count) && pin.allSatisfy(\.isASCIIDigit)
    }

    private func go() async {
        guard valid, !waiting else { return }
        error = nil
        if host.phase == .uninitialized {
            guard let f = first else {
                first = pin
                pin = ""
                return
            }
            guard f == pin else {
                first = nil
                pin = ""
                error = tr("pinMismatch")
                return
            }
            if let e = await host.createNode(pin: pin) { error = describe(e, wait: host.pin?.retryAfterMs) }
            pin = ""
            first = nil
            return
        }
        let secret = pin
        pin = ""
        if let e = await host.unlock(secret: secret) {
            error = describe(e, wait: host.pin?.retryAfterMs)
            focused = !waiting
        }
    }

    private func recheck() async {
        await host.refreshPin()
        error = waiting ? pinWaitText(host.pin?.retryAfterMs) : nil
        if !waiting { focused = true }
    }

    private func faceID() async {
        error = nil
        if let e = await host.unlockWithFaceID(reason: tr("touchIdReasonUnlock")) {
            if (e as? FaceIDError)?.code != "cancelled" { error = describe(e) }
        }
        focused = true
    }
}

/// The core's wait after wrong PINs (D-170) in words: whole minutes up to an hour, then whole hours, rounded up
/// (lib/state/messages.dart `pinWaitText`).
func pinWaitText(_ ms: Int64?) -> String {
    let minutes = max(1, Int((Double(ms ?? 60_000) / 60_000).rounded(.up)))
    return minutes < 60
        ? tr("pinWaitMinutes", ["count": minutes])
        : tr("pinWaitHours", ["count": Int((Double(minutes) / 60).rounded(.up))])
}

/// A gate or security error in the person's words; [wait] is the core's `retry_after_ms` after it (`pin_status`).
func describe(_ e: Error, wait: Int64? = nil) -> String {
    if let c = e as? CoreError {
        switch c.code {
        case "wrong_pin":
            if let wait, wait > 0 { return tr("pinWrong") + " " + pinWaitText(wait) }
            return tr("pinWrong")
        case "wrong_password": return tr("errWrongPassword")
        case "pin_wait": return pinWaitText(wait)
        case "pin_unavailable": return tr("pinUnavailable")
        default: return c.message
        }
    }
    if let f = e as? FaceIDError {
        switch f.code {
        case "unavailable": return tr("faceIdUnavailableNow")
        case "key_invalidated": return tr("faceIdChanged")
        default: return f.message
        }
    }
    return e.localizedDescription
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

/// The core is starting, or did not start (lib/ui/phone/start_failed.dart): the reason in the core's words, selectable
/// and copyable, so a person can say what they see; "Try again" starts it once more.
struct StartView: View {
    @Environment(CoreHost.self) private var host
    @State private var copied = false

    /// "Couldn't start Antenna": the string continues a sentence on the computer, here it starts the screen.
    private var failedTitle: String {
        let t = tr("hostSpawnFailed", ["detail": "Antenna"])
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    var body: some View {
        switch host.phase {
        case .failed(let why):
            ContentUnavailableView {
                Label(failedTitle, systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("start-failed")
            } description: {
                Text(why).textSelection(.enabled).accessibilityIdentifier("start-failed-reason")
            } actions: {
                Button(tr("gateTryAgain")) { Task { await host.start() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(host.busy)
                    .accessibilityIdentifier("start-try-again")
                Button {
                    UIPasteboard.general.string = why
                    copied.toggle()
                } label: {
                    Label(tr("commonCopy"), systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("start-copy")
            }
            .sensoryFeedback(.success, trigger: copied)
        default:
            ProgressView().accessibilityIdentifier("core-starting")
        }
    }
}
