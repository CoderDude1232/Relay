import Foundation

/// Apple DeviceCheck tokens for the relay's device bans (server README
/// "Bans"). The app supplies the tokens; this decides when a request carries
/// one in the `Relay-Device-Check` header: every sign-up and sign-in request,
/// and the first authenticated request of each launch (then every 12 hours,
/// or straight away after the relay says the account is suspended, so a
/// banned account's phone is marked the next time it asks).
///
/// The token is opaque to us and to the relay; only Apple can read it.
public actor RelayDeviceCheck {
    public static let shared = RelayDeviceCheck()
    public static let headerName = "Relay-Device-Check"

    /// Posted when the relay refuses a request because the account is
    /// suspended or this device is banned. `userInfo["reason"]` is the
    /// relay's error string ("account suspended" or "device not allowed");
    /// `userInfo["rule"]`, when the relay says, the rule broken (a report
    /// reason such as "spam").
    public static let restricted = Notification.Name("RelayDeviceCheck.restricted")
    public static let accountSuspended = "account suspended"
    public static let deviceNotAllowed = "device not allowed"

    init() {}

    private var provider: (@Sendable () async -> Data?)?
    private var cached: (token: String, at: Date)?
    private var lastAuthenticated: Date?

    /// Sign-up and sign-in routes the relay checks the device on.
    static let signInPaths: Set<String> = [
        "/v1/accounts", "/v1/accounts/oauth", "/v1/accounts/recover", "/v1/accounts/password-reset",
        "/v1/accounts/two-step", "/v1/accounts/recovery-key/signin", "/v1/email/code", "/v1/email/verify",
        "/v1/identity/apple", "/v1/identity/google", "/v1/phone/start", "/v1/phone/signin",
        "/v1/phone/signup", "/v1/passkeys/login", "/v1/passkeys/signup/options", "/v1/passkeys/signup",
        "/v1/provisioning-sessions",
    ]

    /// Sets where tokens come from (DCDevice.current.generateToken in the app).
    /// Without one, no request carries a token.
    public func setProvider(_ provider: @escaping @Sendable () async -> Data?) {
        self.provider = provider
    }

    /// The next authenticated request carries a token.
    public func sendNextTime() { lastAuthenticated = nil }

    func token(forPath path: String, authenticated: Bool) async -> String? {
        guard provider != nil else { return nil }
        if authenticated {
            if let last = lastAuthenticated, Date().timeIntervalSince(last) < 12 * 3600 { return nil }
            guard let token = await freshToken() else { return nil }
            lastAuthenticated = Date()
            return token
        }
        let appeal = path == "/v1/device-check/appeals"
            || (path.hasPrefix("/v1/device-check/appeals/") && path.hasSuffix("/redeem"))
        return Self.signInPaths.contains(path) || appeal ? await freshToken() : nil
    }

    /// A token reused for a few minutes, so one sign-in's several requests
    /// don't each ask Apple for a new one.
    private func freshToken() async -> String? {
        if let cached, Date().timeIntervalSince(cached.at) < 5 * 60 { return cached.token }
        guard let data = await provider?(), !data.isEmpty else { return nil }
        let token = data.base64EncodedString()
        cached = (token, Date())
        return token
    }

    /// Called with each refused request's error string.
    nonisolated static func noteRefusal(status: Int, message: String, rule: String? = nil) {
        guard status == 403, message == accountSuspended || message == deviceNotAllowed else { return }
        // The next request carries a token, so a pending ban or block can
        // mark this device with Apple.
        Task { await shared.sendNextTime() }
        var info: [String: String] = ["reason": message]
        if let rule { info["rule"] = rule }
        NotificationCenter.default.post(name: restricted, object: nil, userInfo: info)
    }
}
