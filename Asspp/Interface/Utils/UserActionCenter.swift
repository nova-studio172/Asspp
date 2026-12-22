//
//  UserActionCenter.swift
//  Asspp
//
//  Global presenter for flows that silently run in the background
//  (Keychain session restore / token rotation after reinstall,
//  session expiry mid-download, license terms) but suddenly need
//  the user. Before this existed, a silent re-login that hit a
//  two-factor challenge only left a red "code required" banner on
//  Home with nowhere to type the code. Anything that needs user
//  action mid-flight goes through here and is presented from the
//  root view, so Home / Accounts / Downloads are all covered.
//

import Foundation
import Observation
import SwiftUI

extension Notification.Name {
    /// Posted after a silent re-login (possibly via the 2FA sheet)
    /// restored a store session, so surfaces showing stale errors
    /// or empty lists can reload.
    static let storeSessionRestored = Notification.Name("AssppStoreSessionRestored")
}

@Observable
@MainActor
final class UserActionCenter {
    static let shared = UserActionCenter()

    struct TwoFactorRequest: Identifiable {
        let id = UUID()
        let email: String
        /// Shown above the code field when re-prompting after a
        /// rejected code.
        let errorMessage: String?
    }

    struct TermsRequest: Identifiable {
        let id = UUID()
    }

    /// The 2FA sheet currently presented, if any.
    private(set) var pendingTwoFactor: TwoFactorRequest?
    /// The App Store terms alert currently presented, if any.
    private(set) var pendingTerms: TermsRequest?

    private struct Waiter {
        let email: String
        let continuation: CheckedContinuation<String?, Never>
    }

    /// Callers waiting for a code, in arrival order. Concurrent
    /// restores for the same account share one sheet and one code;
    /// a different account queues behind it.
    private var waiters: [Waiter] = []

    private init() {}

    /// Presents the 2FA sheet and waits for the entered code.
    /// Returns nil when the user cancels.
    func requestTwoFactorCode(email: String, errorMessage: String? = nil) async -> String? {
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(email: email, continuation: continuation))
            if pendingTwoFactor == nil {
                pendingTwoFactor = TwoFactorRequest(email: email, errorMessage: errorMessage)
            }
        }
    }

    func submitTwoFactor(code: String) {
        resolveTwoFactor(with: code)
    }

    func cancelTwoFactor() {
        resolveTwoFactor(with: nil)
    }

    private func resolveTwoFactor(with code: String?) {
        guard let request = pendingTwoFactor else { return }
        pendingTwoFactor = nil
        let matching = waiters.filter { $0.email == request.email }
        waiters.removeAll { $0.email == request.email }
        for waiter in matching {
            waiter.continuation.resume(returning: code)
        }
        // A queued request for another account presents next.
        if let next = waiters.first {
            pendingTwoFactor = TwoFactorRequest(email: next.email, errorMessage: nil)
        }
    }

    /// Surfaces the "accept updated App Store terms" action instead
    /// of leaving it as inert error text. Deduplicated while shown.
    func presentTermsRequired() {
        guard pendingTerms == nil else { return }
        pendingTerms = TermsRequest()
    }

    func dismissTerms() {
        pendingTerms = nil
    }
}

// MARK: - Root presentation

private struct UserActionPresenter: ViewModifier {
    @State private var center = UserActionCenter.shared
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { center.pendingTwoFactor },
                set: { newValue in
                    // Swipe-to-dismiss counts as cancel; submit /
                    // cancel buttons clear the request themselves.
                    if newValue == nil, center.pendingTwoFactor != nil {
                        center.cancelTwoFactor()
                    }
                }
            )) { request in
                TwoFactorSheet(request: request)
            }
            .alert(
                "App Store Terms",
                isPresented: Binding(
                    get: { center.pendingTerms != nil },
                    set: { if !$0 { center.dismissTerms() } }
                )
            ) {
                Button("Open App Store") {
                    center.dismissTerms()
                    if let url = URL(string: "itms-apps://") {
                        openURL(url)
                    }
                }
                Button("Cancel", role: .cancel) {
                    center.dismissTerms()
                }
            } message: {
                Text("Apple requires accepting the updated App Store terms for this account. Accept them in the App Store, then try again.")
            }
    }
}

extension View {
    /// Presents global user-action UI (2FA sheet, terms alert).
    /// Apply once at the root view.
    func userActionPresenter() -> some View {
        modifier(UserActionPresenter())
    }
}

// MARK: - 2FA sheet

private struct TwoFactorSheet: View {
    let request: UserActionCenter.TwoFactorRequest

    @State private var code = ""
    @FocusState private var codeFocused: Bool

    private var isValidCode: Bool {
        code.count == 6 && code.allSatisfy(\.isNumber)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Verification Code", text: $code)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .disableAutocorrection(true)
                        .autocapitalization(.none)
                        #endif
                        .focused($codeFocused)
                        .font(.title3.monospaced())
                        .onChange(of: code) { _, newValue in
                            let digits = newValue.filter(\.isNumber)
                            code = String(digits.prefix(6))
                            if isValidCode {
                                submit()
                            }
                        }
                } header: {
                    Text("Two-Factor Authentication")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if let errorMessage = request.errorMessage {
                            Text(errorMessage)
                                .foregroundStyle(.red)
                        }
                        if AppStore.this.demoMode {
                            Text("Enter the 6-digit code sent to your trusted devices.")
                        } else {
                            Text("Enter the 6-digit code sent to your trusted devices for \(request.email).")
                        }
                    }
                }
                Section {
                    Button("Submit") { submit() }
                        .disabled(!isValidCode)
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("Two-Factor Authentication")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        UserActionCenter.shared.cancelTwoFactor()
                    }
                }
            }
            .onAppear { codeFocused = true }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }

    private func submit() {
        guard isValidCode else { return }
        UserActionCenter.shared.submitTwoFactor(code: code)
    }
}
