/// Two spoken beats per line pair. Preserve the authored pause on larger screens.
enum AuthPhraseCopy {
    static let phrases = [
        "Осталось десять минут.\nНичего не ясно",
        "Включили для фона.\nСтоим и смотрим",
        "Не только смотри,\nно и sloosh-ай",
        "Одну серию и спать.\nУже светает",
        "На секунду отвлёкся.\nКто все эти люди?",
        "Смотри глазами.\nsloosh-ай сердцем",
        "Пока выбирали фильм,\nпицца остыла",
        "Ты где уснул?\nЕщё на заставке",
        "Не ставь на паузу.\nЯ отсюда слышу",
        "В детстве был за сына.\nТеперь за отца",
        "Титры уже идут.\nНикто не встаёт",
        "Я этот фильм знаю\nпо первым нотам",
        "Как его зовут?\nОн ещё там играл",
        "Только без спойлеров.\nСобака выживет?",
        "Досмотрели молча.\nГоворили до утра",
        "Ты смотришь фильм.\nЯ жду твоей реакции",
        "Сделай погромче.\nНет, уже тише",
        "Пересмотрел через год.\nСовсем другой фильм",
        "Знаю все реплики.\nВсё равно смешно",
        "Вышел за водой.\nПропустил убийство"
    ]
}

/// Keep the current round through redraws and foreground transitions.
struct AuthPhraseRotation {
    private var order = AuthPhraseCopy.phrases.indices.shuffled()
    private var position = 0

    var current: Int { order[position] }

    mutating func advance() {
        if position + 1 < order.count {
            position += 1
            return
        }
        let previous = current
        order.shuffle()
        if order.count > 1, order[0] == previous {
            let alternative = Int.random(in: 1..<order.count)
            order.swapAt(0, alternative)
        }
        position = 0
    }
}
