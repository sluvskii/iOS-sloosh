import Foundation

@MainActor
private final class Candidate: ClipStartupCandidate {
    var position: Double?
    var reply: ((Bool) -> Void)?
    var discarded = false

    func prepare(at seconds: Double, completion: @escaping (Bool) -> Void) {
        precondition(position == nil && !discarded)
        position = seconds
        reply = completion
    }

    func discard() {
        precondition(!discarded)
        discarded = true
        // Intentionally retain the callback to simulate late AVFoundation events.
    }
}

@main
@MainActor
struct ClipStartupRaceTests {
    private static func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Startup test timed out")
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    static func main() async {
        typealias Race = ClipStartupRace<Candidate>
        let time = 655.615
        // A warm hit should not hit either resolver.
        do {
            let warm = Candidate()
            var wins = 0
            let race = Race(preferBackup: false, retry: 0, start: time) { _ in
                preconditionFailure("Warm hit resolved again")
            } completion: { slot, index in
                precondition(slot === warm && index == 0)
                wins += 1
            }
            race.begin(prepared: warm, delay: .zero)
            warm.reply?(true)
            warm.reply?(false)
            await Task.yield()
            precondition(wins == 1 && !warm.discarded && warm.position == time)
        }

        // Reopening an expired primary URL must still have a bounded fallback.
        do {
            let fresh = Candidate(), backup = Candidate()
            var attempts: [Race.Attempt] = []
            var wins = 0
            let race = Race(preferBackup: false, retry: 1, start: time, recoveringPrimary: true) { attempt in
                attempts.append(attempt)
                return attempt == .freshPrimary ? fresh : backup
            } completion: { slot, index in
                precondition(slot === backup && index == 2)
                wins += 1
            }
            race.begin(prepared: nil, delay: .milliseconds(10))
            await until { backup.reply != nil && fresh.reply != nil }
            precondition(attempts == [.freshPrimary, .backup])
            backup.reply?(true)
            fresh.reply?(true)
            precondition(wins == 1 && fresh.discarded && backup.position == time)
        }

        // Neither the URL nor a stalled seek may monopolize startup.
        for preferredBackup in [true, false] {
            for firstWins in [true, false] {
                let first = Candidate(), second = Candidate()
                var attempts: [Race.Attempt] = []
                var winners: [Int] = []
                let race = Race(preferBackup: preferredBackup, retry: 0, start: time) { attempt in
                    attempts.append(attempt)
                    return attempts.count == 1 ? first : second
                } completion: { slot, index in
                    precondition(slot === (firstWins ? first : second))
                    winners.append(index)
                }
                race.begin(prepared: nil, delay: .milliseconds(10))
                await until { second.reply != nil && first.reply != nil }
                precondition(attempts == (preferredBackup ? [.backup, .primary] : [.primary, .backup]))
                precondition(first.position == time && second.position == time)
                (firstWins ? first : second).reply?(true)
                (firstWins ? second : first).reply?(true)
                precondition(winners == [firstWins ? 0 : 1])
                precondition(first.discarded == !firstWins && second.discarded == firstWins)
            }
        }

        // A resolver that ignores cancellation finishes after the other source won.
        do {
            let late = Candidate(), alternate = Candidate()
            var suspended: CheckedContinuation<Void, Never>?
            var wins = 0
            let race = Race(preferBackup: false, retry: 0, start: time) { attempt in
                if attempt == .primary {
                    await withCheckedContinuation { suspended = $0 }
                    return late
                }
                return alternate
            } completion: { slot, index in
                precondition(slot === alternate && index == 1)
                wins += 1
            }
            race.begin(prepared: nil, delay: .milliseconds(10))
            await until { suspended != nil && alternate.reply != nil }
            alternate.reply?(true)
            suspended?.resume()
            await until { late.discarded }
            precondition(late.position == nil && wins == 1)
        }

        do {
            let upcoming = Candidate()
            let race = Race(preferBackup: false, retry: 0, start: time) { _ in
                preconditionFailure("Unexpected resolution")
            } completion: { _, _ in preconditionFailure("Stale swipe") }
            race.begin(prepared: upcoming)
            race.cancel()
            upcoming.reply?(true)
            precondition(upcoming.discarded)
        }

        // Both failure and timeout advance the finite plan. No infinite retries.
        for timeout in [true, false] {
            var attempts: [Race.Attempt] = []
            var made: [Candidate] = []
            var exhausted = false
            let race = Race(preferBackup: false, retry: 0, start: time, deadline: .milliseconds(30)) { attempt in
                attempts.append(attempt)
                if !timeout { return nil }
                let candidate = Candidate()
                made.append(candidate)
                return candidate
            } completion: { slot, index in
                precondition(slot == nil && index == 3 && !exhausted)
                exhausted = true
            }
            race.begin(prepared: nil, delay: .milliseconds(5))
            await until { exhausted }
            precondition(attempts == [.primary, .backup, .freshPrimary])
            precondition(made.allSatisfy(\.discarded))
        }
        print("Moment startup race, prewarm, late callbacks, timeout and cancellation passed.")
    }
}
