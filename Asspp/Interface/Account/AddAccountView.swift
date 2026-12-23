//
//  AddAccountView.swift
//  Asspp
//
//  Created by 秋星桥 on 2024/7/11.
//

import ApplePackage
import ButtonKit
import SwiftUI

struct AddAccountView: View {
    @State private var vm = AppStore.this
    @Environment(\.dismiss) private var dismiss

    @State private var email: String = ""
    @State private var password: String = ""
    @State private var isPasswordHidden = true

    @State private var codeRequired: Bool = false
    @State private var code: String = ""

    @State private var isAuthenticating = false
    @State private var error: Error?

    var body: some View {
        Form {
            Section {
                TextField("Email (Apple ID)", text: $email)
                #if os(iOS)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                #endif
                if isPasswordHidden {
                    SecureField("Password", text: $password)
                    #if os(iOS)
                        .textContentType(.password)
                    #endif
                } else {
                    TextField(text: $password) {
                        Text("Password")
                            .font(.body)
                    }
                    #if os(iOS)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .textContentType(.password)
                    #endif
                    .font(.body.monospaced())
                }
            } header: {
                HStack {
                    Text("Apple ID")
                    Spacer()
                    Button(isPasswordHidden ? "Show Password" : "Hide Password") {
                        isPasswordHidden.toggle()
                    }
                    .disabled(password.isEmpty)
                }
            } footer: {
                Text("Sign-in uses the modern store pipeline. First sign-in downloads Apple signing components (about 35 MB). Your account is saved in your Keychain.")
            }
            if codeRequired {
                Section {
                    TextField("2FA Code (Optional)", text: $code)
                    #if os(iOS)
                        .disableAutocorrection(true)
                        .autocapitalization(.none)
                        .keyboardType(.numberPad)
                    #endif
                } header: {
                    Text("2FA Code")
                } footer: {
                    Text("Although the 2FA code is marked as optional, it's because we don't know if you have it enabled or just entered an incorrect password. Provide it if you have 2FA enabled.\n\nhttps://support.apple.com/102606")
                }
                .transition(.opacity)
            }
            Section {
                AsyncButton {
                    isAuthenticating = true
                    defer { isAuthenticating = false }
                    logger.info("starting authentication for user")
                    do {
                        if !AnisetteStore.isOnDeviceEnabled() {
                            // Remote-Anisette fallback, fully isolated:
                            // GrandSlam via the selected remote server,
                            // credentials in separate storage, the
                            // on-device session is never touched.
                            _ = try await RemoteStoreAuth.login(
                                email: email, password: password,
                                authCode: code.isEmpty ? nil : code)
                            logger.info("remote authentication successful for user")
                            dismiss()
                            return
                        }
                        #if os(iOS) && !targetEnvironment(simulator)
                        let core = StoreCoreService.shared
                        let info = try await core.login(
                            email: email,
                            password: password,
                            authCode: code.isEmpty ? nil : code
                        )
                        // Bridge into the existing account registry so the
                        // rest of the app (Home, Downloads) sees the account.
                        let session = try await core.storeSession(accountID: info.id)
                        let appleAccount = ApplePackage.Account(
                            email: session.email,
                            password: password,
                            appleId: session.email,
                            store: StoreFrontID.normalized(session.storeFront),
                            firstName: session.name,
                            lastName: "",
                            passwordToken: session.passwordToken,
                            directoryServicesIdentifier: session.directoryServicesID,
                            cookie: StoreSessionCookies.parse(session.cookiesJSON),
                            pod: session.pod
                        )
                        _ = try vm.save(email: session.email, account: appleAccount)
                        #else
                        throw StoreCoreError.unavailableOnThisPlatform
                        #endif
                        logger.info("authentication successful for user")
                        dismiss()
                    } catch {
                        logger.error("authentication failed: \(error.localizedDescription)")
                        self.error = error
                        if case StoreCoreError.twoFactorRequired = error {
                            codeRequired = true
                        }
                        throw error
                    }
                } label: {
                    Text("Authenticate")
                }
                .disabledWhenLoading()
                .disabled(email.isEmpty || password.isEmpty)
            } footer: {
                if let error {
                    Text(error.localizedDescription)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .transition(.opacity)
                }
            }
        }
        .disabled(isAuthenticating)
        .formStyle(.grouped)
        .animation(.spring, value: codeRequired)
        .onChange(of: email) { resetAuthentication() }
        .onChange(of: password) { resetAuthentication() }
        #if os(iOS)
            .listStyle(.insetGrouped)
            .navigationBarTitleDisplayMode(.inline)
        #endif
            .navigationTitle("Add Account")
    }

    private func resetAuthentication() {
        codeRequired = false
        code = ""
        error = nil
    }
}
