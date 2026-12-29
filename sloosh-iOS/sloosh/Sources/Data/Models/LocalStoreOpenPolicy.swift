// This policy intentionally has no filesystem/migration API. SwiftData/SQLite owns the
// primary file and its WAL/SHM sidecars as one store; an open failure is not proof of corruption.
enum LocalStoreOpenPolicy {
    struct Opened<Value> {
        let value: Value
        let isPersistent: Bool
    }

    static func open<Value>(
        persistent: () throws -> Value,
        recoveryOnly: () throws -> Value,
        onFailure: (Error) -> Void
    ) throws -> Opened<Value> {
        do { return Opened(value: try persistent(), isPersistent: true) }
        catch { onFailure(error) }

        // Retry the same configuration in place, without touching or pruning any files.
        do { return Opened(value: try persistent(), isPersistent: true) }
        catch { onFailure(error) }

        return Opened(value: try recoveryOnly(), isPersistent: false)
    }
}
