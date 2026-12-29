import Foundation
import SwiftData

@MainActor
public final class AppDatabase {
    public static let shared = AppDatabase()
    
    public let container: ModelContainer
    public let isPersistent: Bool
    
    private init() {
        let schema = Schema([
            ProgressRecordModel.self,
            PlaybackMetadataModel.self,
            LastPlayedVoiceoverModel.self,
            LastPlayedEpisodeModel.self,
            FavoriteModel.self
        ])
        
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        
        do {
            let opened = try LocalStoreOpenPolicy.open(
                persistent: { try ModelContainer(for: schema, configurations: [modelConfiguration]) },
                recoveryOnly: {
                    let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                    return try ModelContainer(for: schema, configurations: [memory])
                },
                onFailure: { error in
                    let reason = error as NSError
                    AppDiagnostics.shared.log("AppDatabase: open failed (\(reason.domain):\(reason.code)); preserving files")
                })
            container = opened.value
            isPersistent = opened.isPersistent
        } catch {
            // The final in-memory initialization can also fail (e.g. invalid model schema).
            // Preserve disk even on that path.
            fatalError("AppDatabase: unable to initialize a model container; files retained.")
        }
    }
}
