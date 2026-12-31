// Link-only check for generic iOS. Has no input, media or UI entry points.
import SecureMedia

@main enum Consumer {
    static func main() async throws {
        let owner = try ProtectedAudioCall()
        guard owner.publicKey.count == 1974, await owner.close() else { throw Invalid.owner }
    }
    enum Invalid: Error { case owner }
}
