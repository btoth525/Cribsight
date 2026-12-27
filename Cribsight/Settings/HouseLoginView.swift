import SwiftUI

/// Shown once, on a device that has never signed in: the cameras are already built in, so all that's
/// missing is the Frigate login.
struct HouseLoginView: View {
    @ObservedObject var config: AppConfig
    var onDone: () -> Void

    @State private var username = ""
    @State private var password = ""
    @State private var checking = false
    @State private var problem: String?

    private var ready: Bool { !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty && !checking }

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "moon.stars.fill")
                    .font(.system(size: 44)).foregroundStyle(Theme.accent)
                Text("Sign in once").font(.title.bold()).foregroundStyle(Theme.textPrimary)
                Text("Use your Frigate login. The cameras are already set up.")
                    .font(.subheadline).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                TextField("Username", text: $username)
                    .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                SecureField("Password", text: $password)
                    .textContentType(.password).textFieldStyle(.roundedBorder)
                    .onSubmit { if ready { signIn() } }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(Theme.warn).multilineTextAlignment(.center)
                }
                Button { signIn() } label: {
                    Text(checking ? "Signing in…" : "Show the cameras").frame(maxWidth: .infinity)
                }
                .glassButton(prominent: true)
                .disabled(!ready)
            }
            .padding(28)
            .frame(maxWidth: 440)
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear {
            username = config.settings.connection.username
            if config.settings.connection.hostTrimmed.isEmpty, let house = HouseSetup.current {
                config.settings.connection.host = house.host
            }
        }
    }

    private func signIn() {
        checking = true
        problem = nil
        let name = username.trimmingCharacters(in: .whitespaces)
        FrigateClient(apiBase: config.settings.connection.apiBase).login(username: name, password: password) { result in
            DispatchQueue.main.async {
                checking = false
                switch result {
                case .success:
                    config.settings.connection.username = name
                    config.frigatePassword = password
                    onDone()
                case .failure(let error):
                    problem = error.localizedDescription
                }
            }
        }
    }
}
