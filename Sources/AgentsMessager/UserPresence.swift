import LocalAuthentication

/// The pairing confirm gate (PAIRING-V2.md section 7, D1): proof that the person at the Mac, not a script, pressed the button.
protocol UserPresence {
    /// true only when the user passed Touch ID or the Mac password. Every other outcome (cancel, no password set, unavailable) is false.
    func verify(reason: String) async -> Bool
}

/// Touch ID, else the Mac password. A fresh context per call and no reuse window: an earlier unlock never counts.
struct SystemUserPresence: UserPresence {
    func verify(reason: String) async -> Bool {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        do { return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) } catch { return false }  // fail closed, incl. passcodeNotSet
    }
}
