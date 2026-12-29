import Foundation
import SwiftUI

struct DeepLinkMovie: Identifiable, Hashable {
    let id: String
}

@MainActor
final class DeepLinkManager: ObservableObject {
    static let shared = DeepLinkManager()
    
    @Published var targetMovieId: String? = nil
    @Published var targetClipId: String? = nil
    @Published var targetTierId: String? = nil
    @Published var targetChatPeer: SlooshUser? = nil
    @Published var targetChannel: ChannelModel? = nil

    func openChat(_ peer: SlooshUser) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            self.targetChannel = nil
            self.targetChatPeer = peer
        }
    }

    func openChannel(_ channel: ChannelModel) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            self.targetChatPeer = nil
            self.targetChannel = channel
        }
    }

    func clearChatTarget() {
        targetChatPeer = nil
    }

    func clearChannelTarget() {
        targetChannel = nil
    }
    
    private init() {}
    
    /// Безопасное построение deep link URL для тир-листа без force-unwrap.
    static func makeTierURL(id: String) -> URL? {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "sloosh"
        components.host = "tier"
        components.queryItems = [URLQueryItem(name: "id", value: cleanId)]
        return components.url
    }

    /// Handles incoming deep links such as `https://sluvskii.github.io/iOS-sloosh/details?id=301`, `?clipId=abc`, or `sloosh://...`.
    func handleURL(_ url: URL) {
        AppDiagnostics.shared.log("DeepLinkManager: route=unknown result=received")
        
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            AppDiagnostics.shared.log("DeepLinkManager: route=unknown result=invalid")
            return
        }

        let pathComponents = components.path.components(separatedBy: "/").filter { !$0.isEmpty }

        // 1. Check clip parameters/paths/host first
        if let queryItems = components.queryItems,
           let clipId = queryItems.first(where: { $0.name == "clipId" || $0.name == "clip" || (components.host == "clip" && $0.name == "id") })?.value,
           !clipId.isEmpty {
            guard MomentsFeature.isEnabled else {
                AppDiagnostics.shared.log("DeepLinkManager: route=clip result=disabled")
                MomentsFeature.showUnavailable()
                return
            }
            let cleanClipId = clipId.trimmingCharacters(in: .whitespacesAndNewlines)
            AppDiagnostics.shared.log("DeepLinkManager: route=clip result=accepted")
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                self.targetClipId = cleanClipId
            }
            return
        }

        // 1b. Тир-листы: query `tier`/`tierId`, host `sloosh://tier?id=...` или путь `/tier/{id}`
        if components.host == "tier" {
            let candidate = components.queryItems?.first(where: { $0.name == "id" || $0.name == "tier" || $0.name == "tierId" })?.value
                ?? pathComponents.first
            if let tierId = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !tierId.isEmpty {
                AppDiagnostics.shared.log("DeepLinkManager: route=tier source=host result=accepted")
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    self.targetTierId = tierId
                }
                return
            }
        }

        if let queryItems = components.queryItems,
           let tierId = queryItems.first(where: { $0.name == "tier" || $0.name == "tierId" })?.value,
           !tierId.isEmpty {
            let cleanTierId = tierId.trimmingCharacters(in: .whitespacesAndNewlines)
            AppDiagnostics.shared.log("DeepLinkManager: route=tier source=query result=accepted")
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                self.targetTierId = cleanTierId
            }
            return
        }

        if let tierIdx = pathComponents.firstIndex(of: "tier"), tierIdx + 1 < pathComponents.count {
            let tierId = pathComponents[tierIdx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tierId.isEmpty {
                AppDiagnostics.shared.log("DeepLinkManager: route=tier source=path result=accepted")
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    self.targetTierId = tierId
                }
                return
            }
        }
        
        var rawId: String? = nil
        
        // 2. Check query parameter `id`
        if let queryItems = components.queryItems, let id = queryItems.first(where: { $0.name == "id" })?.value {
            rawId = id
        }
        
        // 3. If no query item, check path components
        if rawId == nil || rawId?.isEmpty == true {
            if let last = pathComponents.last, last != "sloosh" && last != "iOS-sloosh" && last != "details" && last != "index.html" && last != "clip" {
                rawId = last
            } else if let host = components.host, host != "details" && host != "movie" && host != "tv" && host != "clip" && host != "tier" && host != "sluvskii.github.io" && host != "sloosh.vercel.app" {
                rawId = host
            }
        }
        
        if let rawId, !rawId.isEmpty {
            let cleanId = rawId.replacingOccurrences(of: "kp_", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            AppDiagnostics.shared.log("DeepLinkManager: route=movie result=accepted")
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                self.targetMovieId = cleanId
            }
        } else {
            AppDiagnostics.shared.log("DeepLinkManager: route=unknown result=unmatched")
        }
    }
    
    /// Creates a 100% clickable HTTPS share URL (`https://sluvskii.github.io/iOS-sloosh/?id={id}`)
    func createShareURL(for movieId: String) -> URL {
        let cleanId = movieId.replacingOccurrences(of: "kp_", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: "https://sluvskii.github.io/iOS-sloosh/")
        components?.queryItems = [URLQueryItem(name: "id", value: cleanId)]
        return components?.url ?? URL(string: "https://sluvskii.github.io/iOS-sloosh/")!
    }
    
    /// Formats a share text for a given title and movie ID
    func createShareMessage(title: String, movieId: String) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = movieId.replacingOccurrences(of: "kp_", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let link = "https://sluvskii.github.io/iOS-sloosh/?id=\(cleanId)"
        if cleanTitle.isEmpty {
            return "Смотри в sloosh! 🍿\n\(link)"
        }
        return "Смотри «\(cleanTitle)» в sloosh! 🍿\n\(link)"
    }

    /// Creates a 100% clickable HTTPS share URL for a movie moment (`https://sluvskii.github.io/iOS-sloosh/?clipId={id}`)
    func createClipShareURL(for clipId: String) -> URL {
        let cleanId = clipId.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: "https://sluvskii.github.io/iOS-sloosh/")
        components?.queryItems = [URLQueryItem(name: "clipId", value: cleanId)]
        return components?.url ?? URL(string: "https://sluvskii.github.io/iOS-sloosh/")!
    }

    /// Formats a share text for a given clip
    func createClipShareMessage(title: String, clipId: String, caption: String? = nil) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = clipId.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = "https://sluvskii.github.io/iOS-sloosh/?clipId=\(cleanId)"
        var text = cleanTitle.isEmpty ? "Смотри момент в sloosh! 🎬" : "Смотри момент из «\(cleanTitle)» в sloosh! 🎬"
        if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
            text += "\n\(caption)"
        }
        text += "\n\(link)"
        return text
    }
    
    /// Creates a 100% clickable HTTPS share URL for a tier list (`https://sluvskii.github.io/iOS-sloosh/?tier={id}`)
    func createTierShareURL(for listId: String) -> URL {
        let cleanId = listId.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: "https://sluvskii.github.io/iOS-sloosh/")
        components?.queryItems = [URLQueryItem(name: "tier", value: cleanId)]
        return components?.url ?? URL(string: "https://sluvskii.github.io/iOS-sloosh/")!
    }

    /// Formats a share text for a tier list
    func createTierShareMessage(title: String, listId: String) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = "https://sluvskii.github.io/iOS-sloosh/?tier=\(listId)"
        if cleanTitle.isEmpty {
            return "Смотри мой тир-лист в sloosh! 🏆\n\(link)"
        }
        return "Мой тир-лист «\(cleanTitle)» — смотри в sloosh! 🏆\n\(link)"
    }

    /// Clears the pending targetMovieId and dismisses deep link details presentation
    func clear() {
        targetMovieId = nil
        targetClipId = nil
        targetTierId = nil
    }

    /// Очищает только цель тир-листа (после навигации в профиль).
    func clearTierTarget() {
        targetTierId = nil
    }
}
