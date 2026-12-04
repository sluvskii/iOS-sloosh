import Foundation

/// Форматирует ошибки для показа пользователю строго на русском языке,
/// скрывая сырые англоязычные системные описания `URLError` / `NSError`.
enum UserFacingError {
    static func message(for error: Error, fallback: String = "Не удалось выполнить операцию. Попробуйте позже.") -> String {
        if error is CancellationError {
            return fallback
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "Нет подключения к интернету."
            case .timedOut:
                return "Превышено время ожидания. Попробуйте снова."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "Сервер временно недоступен. Попробуйте позже."
            case .userAuthenticationRequired:
                return "Требуется вход в аккаунт."
            default:
                return fallback
            }
        }
        let nsError = error as NSError
        let description = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty && containsCyrillic(description) {
            return description
        }
        return fallback
    }

    private static func containsCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x0400...0x04FF).contains(scalar.value)
        }
    }
}
