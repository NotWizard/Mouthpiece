import Foundation

// A non-2xx upstream body can be a large HTML error page or a JSON blob
// that echoes parts of the request (hotword lists, prompt fragments) plus
// internal request IDs. Surfacing it verbatim in the UI is scary, leaks
// vocabulary back to a bystander, and clutters the capsule with markup.
// Only stable categories are displayed. Raw error messages can contain the
// user's transcript even after credential redaction and are never returned.
enum ProviderErrorSanitizer {
    /// Maximum characters returned in a user-visible provider error.
    static let maximumLength = 300

    /// Turn a non-2xx HTTP response body into a bounded, user-safe string.
    static func message(from body: Data, statusCode: Int) -> String {
        var code = ""
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let error = object["error"] as? [String: Any] ?? object
            code = (error["code"] as? String ?? error["type"] as? String ?? "").lowercased()
        }
        let known: [String: String] = [
            "invalid_api_key": "Authentication failed. Check the API key.",
            "authentication_error": "Authentication failed. Check the API key.",
            "rate_limit_exceeded": "Rate limit reached. Retry later.",
            "insufficient_quota": "Account quota exhausted. Check provider billing.",
            "context_length_exceeded": "Input exceeds the model context limit.",
            "model_not_found": "Model unavailable. Check the model name and access.",
            "invalid_request_error": "The provider rejected the request parameters.",
        ]
        let category: String?
        if let recognized = known[code] { category = recognized }
        else {
            category = switch statusCode {
            case 401, 403: "Authentication failed. Check the API key and access."
            case 429: "Rate limit or quota reached. Check the provider account."
            case 413: "Audio or input exceeds the provider size limit."
            default: nil
            }
        }
        let status = statusCode >= 400 ? "HTTP \(statusCode)" : "Provider request failed"
        return category.map { "\(status): \($0)" } ?? status
    }
}
