import Foundation

/// Builds unsigned JWT-shaped tokens for expiry-decision tests. The SDK only decodes
/// the payload expiry; it never validates a signature locally.
enum TestJWT {
    static func unsigned(payload: [String: Any]) -> String {
        let headerData = Data(#"{"alg":"none","typ":"JWT"}"#.utf8)
        let payloadData = try! JSONSerialization.data(withJSONObject: payload)
        return "\(base64url(headerData)).\(base64url(payloadData)).test-signature"
    }

    static func expiring(at date: Date) -> String {
        unsigned(payload: ["exp": date.timeIntervalSince1970])
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}
