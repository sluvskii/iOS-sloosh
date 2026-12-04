import SwiftUI
import UIKit
import ImageIO
import Photos

/// Формат экспорта тир-листа в картинку для соцсетей.
enum TierExportFormat: String, CaseIterable, Identifiable {
    case square = "Квадрат"
    case stories = "Сторис"

    var id: String { rawValue }
}

/// Экспорт тир-листа в минималистичном стиле Apple:
/// - Плоский глубокий фон без градиентов и артефактов.
/// - Чистый логотип sloosh без капсульной подложки.
/// - Единая сетка отступов и дорогие тонированные чипы уровней с цветными буквами.
/// - Адаптивный подбор числа колонок и размера постеров под квадрат 1440×1440 или сторис 1080×1920.
enum TierListImageExporter {

    static func loadPosters(for list: TierList, progress: @escaping (Double) -> Void) async -> [String: UIImage] {
        let items = list.allItems
        var result: [String: UIImage] = [:]
        let unique = Dictionary(items.compactMap { item -> (String, String)? in
            guard let original = item.posterUrl, let resolved = item.resolvedPosterURL else { return nil }
            return (original, resolved)
        }, uniquingKeysWith: { first, _ in first })
        let entries = Array(unique)
        guard !entries.isEmpty else {
            progress(1)
            return result
        }
        var completed = 0
        for offset in stride(from: 0, to: entries.count, by: 6) {
            guard !Task.isCancelled else { break }
            let batch = Array(entries[offset..<min(offset + 6, entries.count)])
            await withTaskGroup(of: (String, UIImage?).self) { group in
                for (key, value) in batch {
                    group.addTask {
                        guard !Task.isCancelled,
                              let raw = URL(string: value),
                              let url = ImageCache.resolveEffectiveUrl(raw) else { return (key, nil) }
                        if let cached = ImageCache.shared.image(forKey: url.absoluteString) { return (key, cached) }
                        do {
                            let (data, response) = try await ImageCache.session.data(for: URLRequest(url: url, timeoutInterval: 15))
                            guard !Task.isCancelled, let http = response as? HTTPURLResponse, http.statusCode == 200 else { return (key, nil) }
                            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceThumbnailMaxPixelSize: 420,
                                    kCGImageSourceCreateThumbnailWithTransform: true
                                  ] as CFDictionary) else { return (key, nil) }
                            return (key, UIImage(cgImage: thumbnail))
                        } catch { return (key, nil) }
                    }
                }
                for await (key, image) in group {
                    completed += 1
                    if let image { result[key] = image }
                    progress(Double(completed) / Double(max(1, entries.count)))
                }
            }
        }
        progress(1)
        return result
    }

    // MARK: - Совместимые точки входа

    static func renderBoardImage(
        list: TierList,
        authorName: String?,
        posters: [String: UIImage],
        includeUnranked: Bool = false
    ) -> UIImage {
        renderImage(
            list: list,
            authorName: authorName,
            posters: posters,
            format: .square,
            includeUnranked: includeUnranked
        )
    }

    static func renderStoriesImage(
        list: TierList,
        authorName: String?,
        posters: [String: UIImage],
        includeUnranked: Bool = false
    ) -> UIImage {
        renderImage(
            list: list,
            authorName: authorName,
            posters: posters,
            format: .stories,
            includeUnranked: includeUnranked
        )
    }

    // MARK: - Единый минималистичный рендерер (Квадрат 1:1 / Сторис 9:16)

    static func renderImage(
        list: TierList,
        authorName: String?,
        posters: [String: UIImage],
        format: TierExportFormat,
        includeUnranked: Bool = false
    ) -> UIImage {
        var displayRows = list.rows
        if includeUnranked && !list.unranked.isEmpty {
            displayRows.append(
                TierRow(id: "__pool__", label: "?", colorHex: "8E8E93", items: list.unranked)
            )
        }

        let isStories = format == .stories
        let canvasWidth: CGFloat = isStories ? 1080 : 1440
        let baseCanvasHeight: CGFloat = isStories ? 1920 : 1440
        let horizontalMargin: CGFloat = isStories ? 44 : 56
        let topMargin: CGFloat = isStories ? 52 : 52
        let bottomMargin: CGFloat = isStories ? 44 : 44
        let footerHeight: CGFloat = 44
        let sectionGap: CGFloat = isStories ? 24 : 28

        let displayedCount = displayRows.reduce(0) { $0 + $1.items.count }
        let contentWidth = canvasWidth - horizontalMargin * 2
        let headerMetrics = measureHeader(
            list: list,
            authorName: authorName,
            displayedCount: displayedCount,
            width: contentWidth,
            isStories: isStories
        )

        let availableBoardHeight = max(
            420,
            baseCanvasHeight - topMargin - headerMetrics.totalHeight - sectionGap - sectionGap - footerHeight - bottomMargin
        )

        let solution = solveBoardLayout(
            rows: displayRows,
            boardWidth: contentWidth,
            availableHeight: availableBoardHeight,
            isStories: isStories
        )

        let canvasHeight: CGFloat = {
            if isStories {
                return baseCanvasHeight
            }
            let needed = topMargin + headerMetrics.totalHeight + sectionGap + solution.totalHeight + sectionGap + footerHeight + bottomMargin
            return max(baseCanvasHeight, ceil(needed))
        }()

        let rendererFormat = UIGraphicsImageRendererFormat()
        rendererFormat.scale = min(1, sqrt(24_000_000 / (canvasWidth * canvasHeight)))
        rendererFormat.opaque = true

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: canvasWidth, height: canvasHeight), format: rendererFormat)
        return renderer.image { context in
            let cg = context.cgContext

            // 1. Абсолютно чистый, ровный тёмный фон без градиентов, свечений и артефактов
            UIColor(red: 0.047, green: 0.047, blue: 0.055, alpha: 1.0).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))

            // 2. Шапка: заголовок, подзаголовок, автор + чистый белый логотип sloosh без капсулы
            drawHeader(
                cg: cg,
                origin: CGPoint(x: horizontalMargin, y: topMargin),
                width: contentWidth,
                metrics: headerMetrics,
                list: list,
                authorName: authorName,
                displayedCount: displayedCount,
                isStories: isStories
            )

            // 3. Доска, центрированная по вертикали между шапкой и подвалом
            let boardZoneTop = topMargin + headerMetrics.totalHeight + sectionGap
            let boardZoneBottom = canvasHeight - bottomMargin - footerHeight - sectionGap
            let boardZoneHeight = max(solution.totalHeight, boardZoneBottom - boardZoneTop)
            let boardStartY = boardZoneTop + max(0, (boardZoneHeight - solution.totalHeight) / 2)

            drawBoard(
                cg: cg,
                rows: displayRows,
                solution: solution,
                origin: CGPoint(x: horizontalMargin, y: boardStartY),
                width: contentWidth,
                posters: posters
            )

            // 4. Минималистичный подвал с едиными отступами
            let footerY = canvasHeight - bottomMargin - footerHeight
            drawFooter(
                cg: cg,
                origin: CGPoint(x: horizontalMargin, y: footerY),
                width: contentWidth,
                height: footerHeight,
                list: list
            )
        }
    }

    // MARK: - Адаптивный расчёт сетки постеров (ровные строки и полное заполнение ширины)

    private struct BoardLayoutSolution {
        let columns: Int
        let chipWidth: CGFloat
        let posterWidth: CGFloat
        let posterHeight: CGFloat
        let hSpacing: CGFloat
        let vSpacing: CGFloat
        let rowPadding: CGFloat
        let rowSpacing: CGFloat
        let chipSpacing: CGFloat
        let rowHeights: [CGFloat]
        let totalHeight: CGFloat
        let widthFillRatio: CGFloat
    }

    private static func solveBoardLayout(
        rows: [TierRow],
        boardWidth: CGFloat,
        availableHeight: CGFloat,
        isStories: Bool
    ) -> BoardLayoutSolution {
        let rowCount = max(1, rows.count)
        let rowSpacing: CGFloat = rowCount >= 7 ? 10 : 12
        let rowPadding: CGFloat = rowCount >= 7 ? 10 : 12
        let chipSpacing: CGFloat = 12
        let minCols = isStories ? 4 : 5
        let maxCols = isStories ? 10 : 15
        let maxComfortablePosterW: CGFloat = isStories ? 156 : 168
        let minReadablePosterW: CGFloat = 62
        let idealAspect: CGFloat = 1.48
        let minAspect: CGFloat = 1.38

        let totalItems = rows.reduce(0) { $0 + $1.items.count }
        let maxRowItems = rows.map { $0.items.count }.max() ?? 0
        let compactEmptyFactor: CGFloat = (totalItems <= 14 && rowCount <= 6) ? 1.0 : 0.66

        func evaluate(cols: Int, allowOverflow: Bool) -> BoardLayoutSolution {
            let vSpacing: CGFloat = cols >= 11 ? 7 : (cols >= 7 ? 9 : 11)
            var hSpacing: CGFloat = vSpacing
            var chipWidth: CGFloat = isStories ? (cols >= 8 ? 92 : 108) : (cols >= 11 ? 102 : 118)
            var gridWidth = max(120, boardWidth - rowPadding * 2 - chipWidth - chipSpacing)

            let exactWByWidth = (gridWidth - hSpacing * CGFloat(cols - 1)) / CGFloat(cols)

            var lineCounts: [Int] = []
            var emptyFlags: [Bool] = []
            var totalPosterUnits: CGFloat = 0
            var totalLineGaps: CGFloat = 0

            for row in rows {
                if row.items.isEmpty {
                    lineCounts.append(0)
                    emptyFlags.append(true)
                    totalPosterUnits += compactEmptyFactor
                } else {
                    let lines = Int(ceil(Double(row.items.count) / Double(cols)))
                    lineCounts.append(lines)
                    emptyFlags.append(false)
                    totalPosterUnits += CGFloat(lines)
                    totalLineGaps += CGFloat(max(0, lines - 1)) * vSpacing
                }
            }

            let totalChrome = CGFloat(rowCount) * rowPadding * 2 + CGFloat(max(0, rowCount - 1)) * rowSpacing + totalLineGaps
            let maxHByHeight = max(40, (availableHeight - totalChrome) / max(1, totalPosterUnits))

            var posterW: CGFloat
            var posterH: CGFloat

            if allowOverflow {
                let targetW = min(exactWByWidth, maxComfortablePosterW)
                posterW = max(minReadablePosterW, targetW)
                posterH = round(posterW * idealAspect)
            } else {
                // Пытаемся заполнить ровно 100% ширины сетки без правого зазора,
                // слегка адаптируя пропорцию постера в пределах 1.38...1.48, если высота чуть жмёт.
                let widthBoundW = min(exactWByWidth, maxComfortablePosterW)
                let heightAtWidthBound = widthBoundW * idealAspect
                if heightAtWidthBound <= maxHByHeight {
                    posterW = widthBoundW
                    posterH = floor(heightAtWidthBound)
                } else if maxHByHeight / max(1, widthBoundW) >= minAspect {
                    posterW = widthBoundW
                    posterH = floor(maxHByHeight)
                } else {
                    posterH = floor(maxHByHeight)
                    posterW = min(widthBoundW, posterH / idealAspect)
                }
            }

            // Если в какой-то строке есть полная линия (>= cols постеров) и остался остаток ширины,
            // распределяем его в горизонтальный зазор и ширину чипа, чтобы правый край постеров
            // идеально совпадал с правым внутренним отступом строки (не влияя на высоту).
            if maxRowItems >= cols, cols > 1 {
                let occupied = CGFloat(cols) * posterW + CGFloat(cols - 1) * hSpacing
                let leftover = gridWidth - occupied
                if leftover > 0.5 {
                    let maxSpacingGain = max(0, (18.0 - hSpacing) * CGFloat(cols - 1))
                    let spacingExtra = min(leftover * 0.72, maxSpacingGain)
                    hSpacing += spacingExtra / CGFloat(cols - 1)

                    let remaining = leftover - spacingExtra
                    if remaining > 0.5 {
                        let chipGain = min(remaining, 36)
                        chipWidth += chipGain
                        gridWidth -= chipGain
                    }
                    let finalOccupied = CGFloat(cols) * posterW + CGFloat(cols - 1) * hSpacing
                    let microDelta = gridWidth - finalOccupied
                    if abs(microDelta) <= CGFloat(cols) * 1.5 {
                        posterW += microDelta / CGFloat(cols)
                    }
                }
            }

            let emptyH = max(54, round(posterH * compactEmptyFactor))
            var heights: [CGFloat] = []
            var totalH: CGFloat = 0
            for i in rows.indices {
                let innerH: CGFloat
                if emptyFlags[i] {
                    innerH = emptyH
                } else {
                    let lines = lineCounts[i]
                    innerH = CGFloat(lines) * posterH + CGFloat(max(0, lines - 1)) * vSpacing
                }
                let rowH = innerH + rowPadding * 2
                heights.append(rowH)
                totalH += rowH
            }
            totalH += CGFloat(max(0, rowCount - 1)) * rowSpacing

            let usedCols = min(cols, max(1, maxRowItems))
            let usedWidth = CGFloat(usedCols) * posterW + CGFloat(max(0, usedCols - 1)) * hSpacing
            let fillRatio = min(1.0, usedWidth / max(1, gridWidth))

            return BoardLayoutSolution(
                columns: cols,
                chipWidth: chipWidth,
                posterWidth: posterW,
                posterHeight: posterH,
                hSpacing: hSpacing,
                vSpacing: vSpacing,
                rowPadding: rowPadding,
                rowSpacing: rowSpacing,
                chipSpacing: chipSpacing,
                rowHeights: heights,
                totalHeight: totalH,
                widthFillRatio: fillRatio
            )
        }

        // Выбираем конфигурацию с максимальной площадью постера и максимальным заполнением ширины
        var best: BoardLayoutSolution?
        for cols in minCols...maxCols {
            let candidate = evaluate(cols: cols, allowOverflow: false)
            guard candidate.totalHeight <= availableHeight + 2 else { continue }
            if let currentBest = best {
                let candScore = candidate.posterWidth * (0.78 + 0.22 * candidate.widthFillRatio)
                let bestScore = currentBest.posterWidth * (0.78 + 0.22 * currentBest.widthFillRatio)
                if candScore > bestScore + 0.5 {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        if let best, (best.posterWidth >= minReadablePosterW || isStories) {
            return best
        }

        return evaluate(cols: maxCols, allowOverflow: !isStories)
    }

    // MARK: - Шапка и метаданные

    private struct HeaderMetrics {
        let titleRect: CGRect
        let subtitleRect: CGRect?
        let metaY: CGFloat
        let totalHeight: CGFloat
        let titleFont: UIFont
        let subtitleFont: UIFont
        let metaFont: UIFont
        let logoReservedWidth: CGFloat
    }

    private static func measureHeader(
        list: TierList,
        authorName: String?,
        displayedCount: Int,
        width: CGFloat,
        isStories: Bool
    ) -> HeaderMetrics {
        let logoReservedWidth: CGFloat = isStories ? 136 : 156
        let textWidth = width - logoReservedWidth - 28

        let titleFont = UIFont.systemFont(ofSize: isStories ? 42 : 48, weight: .bold)
        let subtitleFont = UIFont.systemFont(ofSize: isStories ? 22 : 24, weight: .regular)
        let metaFont = UIFont.systemFont(ofSize: isStories ? 20 : 22, weight: .medium)

        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byWordWrapping
        titlePara.lineSpacing = 2
        let titleBounds = (list.title as NSString).boundingRect(
            with: CGSize(width: textWidth, height: titleFont.lineHeight * 2.15),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            attributes: [.font: titleFont, .paragraphStyle: titlePara],
            context: nil
        )
        let titleH = ceil(min(titleBounds.height, titleFont.lineHeight * 2.15))
        let titleRect = CGRect(x: 0, y: 0, width: textWidth, height: titleH)

        var cursorY = titleH
        var subtitleRect: CGRect?
        if let sub = list.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            let subPara = NSMutableParagraphStyle()
            subPara.lineBreakMode = .byWordWrapping
            subPara.lineSpacing = 2
            let subBounds = (sub as NSString).boundingRect(
                with: CGSize(width: textWidth, height: subtitleFont.lineHeight * 2.15),
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                attributes: [.font: subtitleFont, .paragraphStyle: subPara],
                context: nil
            )
            let subH = ceil(min(subBounds.height, subtitleFont.lineHeight * 2.15))
            cursorY += 8
            subtitleRect = CGRect(x: 0, y: cursorY, width: textWidth, height: subH)
            cursorY += subH
        }

        let metaY = cursorY + 10
        let totalHeight = max(56, metaY + ceil(metaFont.lineHeight))

        return HeaderMetrics(
            titleRect: titleRect,
            subtitleRect: subtitleRect,
            metaY: metaY,
            totalHeight: totalHeight,
            titleFont: titleFont,
            subtitleFont: subtitleFont,
            metaFont: metaFont,
            logoReservedWidth: logoReservedWidth
        )
    }

    private static func drawHeader(
        cg: CGContext,
        origin: CGPoint,
        width: CGFloat,
        metrics: HeaderMetrics,
        list: TierList,
        authorName: String?,
        displayedCount: Int,
        isStories: Bool
    ) {
        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byWordWrapping
        titlePara.lineSpacing = 2

        (list.title as NSString).draw(
            with: metrics.titleRect.offsetBy(dx: origin.x, dy: origin.y),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            attributes: [
                .font: metrics.titleFont,
                .foregroundColor: UIColor.white,
                .paragraphStyle: titlePara
            ],
            context: nil
        )

        if let sub = list.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sub.isEmpty,
           let subRect = metrics.subtitleRect {
            let subPara = NSMutableParagraphStyle()
            subPara.lineBreakMode = .byWordWrapping
            subPara.lineSpacing = 2
            (sub as NSString).draw(
                with: subRect.offsetBy(dx: origin.x, dy: origin.y),
                options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
                attributes: [
                    .font: metrics.subtitleFont,
                    .foregroundColor: UIColor.white.withAlphaComponent(0.58),
                    .paragraphStyle: subPara
                ],
                context: nil
            )
        }

        var metaParts: [String] = []
        if let tag = list.authorTag, !tag.isEmpty {
            metaParts.append(tag.hasPrefix("@") ? tag : "@\(tag)")
        } else if let author = authorName, !author.isEmpty {
            metaParts.append(author)
        }
        metaParts.append(TierTextFormatter.titlesCount(displayedCount))
        let metaLine = metaParts.joined(separator: " · ")

        (metaLine as NSString).draw(
            at: CGPoint(x: origin.x, y: origin.y + metrics.metaY),
            withAttributes: [
                .font: metrics.metaFont,
                .foregroundColor: UIColor.white.withAlphaComponent(0.42)
            ]
        )

        // Чистый минималистичный логотип sloosh без капсульной подложки, выровненный по правой границе сетки
        let logoHeight: CGFloat = isStories ? 22 : 25
        let logoTopY = origin.y + max(0, (metrics.titleFont.lineHeight - logoHeight) / 2)
        drawCleanWordmark(
            rightX: origin.x + width,
            topY: logoTopY,
            maxWidth: metrics.logoReservedWidth,
            targetHeight: logoHeight
        )
    }

    private static func drawCleanWordmark(rightX: CGFloat, topY: CGFloat, maxWidth: CGFloat, targetHeight: CGFloat) {
        if let logo = UIImage(named: "LogoText")?.withRenderingMode(.alwaysTemplate) {
            let scale = min(maxWidth / max(1, logo.size.width), targetHeight / max(1, logo.size.height))
            let drawSize = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
            let drawRect = CGRect(
                x: rightX - drawSize.width,
                y: topY,
                width: drawSize.width,
                height: drawSize.height
            )
            let tinted = logo.withTintColor(UIColor.white.withAlphaComponent(0.88), renderingMode: .alwaysOriginal)
            tinted.draw(in: drawRect)
        } else {
            let font = UIFont.systemFont(ofSize: targetHeight * 1.1, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white.withAlphaComponent(0.88)
            ]
            let text = "sloosh" as NSString
            let size = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: rightX - size.width, y: topY), withAttributes: attrs)
        }
    }

    // MARK: - Доска и тонированные чипы уровней (единый стиль без чёрно-белого разнобоя)

    private static func drawBoard(
        cg: CGContext,
        rows: [TierRow],
        solution: BoardLayoutSolution,
        origin: CGPoint,
        width: CGFloat,
        posters: [String: UIImage]
    ) {
        var y = origin.y
        for (index, row) in rows.enumerated() {
            let rowHeight = solution.rowHeights[index]
            let rowRect = CGRect(x: origin.x, y: y, width: width, height: rowHeight)

            // Чистая плоская поверхность строки (Apple elevated surface)
            let cardPath = UIBezierPath(roundedRect: rowRect, cornerRadius: 18)
            UIColor(red: 0.095, green: 0.095, blue: 0.106, alpha: 1.0).setFill()
            cardPath.fill()
            UIColor.white.withAlphaComponent(0.065).setStroke()
            cardPath.lineWidth = 1.0
            cardPath.stroke()

            // Тонированный стеклянный чип уровня с буквой цвета этого уровня
            let chipRect = CGRect(
                x: rowRect.minX + solution.rowPadding,
                y: rowRect.minY + solution.rowPadding,
                width: solution.chipWidth,
                height: rowRect.height - solution.rowPadding * 2
            )
            drawChip(cg: cg, rect: chipRect, row: row)

            // Сетка постеров
            let gridX = chipRect.maxX + solution.chipSpacing
            let gridY = rowRect.minY + solution.rowPadding
            drawPosterGrid(
                cg: cg,
                items: row.items,
                origin: CGPoint(x: gridX, y: gridY),
                solution: solution,
                posters: posters
            )

            y += rowHeight + solution.rowSpacing
        }
    }

    private static func drawChip(cg: CGContext, rect: CGRect, row: TierRow) {
        let resolvedHex = TierRowPalette.displayHex(for: row.colorHex)
        let accent = UIColor(hex: resolvedHex) ?? UIColor.systemGray
        let radius = min(14, rect.width * 0.14)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)

        // Глубокая матовая база + деликатный тинт цвета уровня (без градиентов и без чёрных букв)
        UIColor(red: 0.075, green: 0.075, blue: 0.085, alpha: 1.0).setFill()
        path.fill()
        accent.withAlphaComponent(0.22).setFill()
        path.fill()

        accent.withAlphaComponent(0.42).setStroke()
        path.lineWidth = 1.25
        path.stroke()

        // Контрастная буква цвета уровня — идеально читается на всех 12 цветах, включая жёлтый B
        let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let insetRect = rect.insetBy(dx: 10, dy: 8)
        let maxFontSize: CGFloat = label.count <= 2 ? min(48, rect.height * 0.50) : min(28, rect.height * 0.34)
        let minFontSize: CGFloat = 14

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping

        var chosenFont = UIFont.systemFont(ofSize: minFontSize, weight: .bold)
        var measuredHeight: CGFloat = minFontSize
        var sizeCandidate = maxFontSize
        while sizeCandidate >= minFontSize {
            let font = UIFont.systemFont(ofSize: sizeCandidate, weight: .bold)
            let bounds = (label as NSString).boundingRect(
                with: CGSize(width: insetRect.width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font, .paragraphStyle: para],
                context: nil
            )
            if bounds.width <= insetRect.width + 1 && bounds.height <= insetRect.height + 1 {
                chosenFont = font
                measuredHeight = ceil(bounds.height)
                break
            }
            sizeCandidate -= 2
        }

        let drawRect = CGRect(
            x: insetRect.minX,
            y: insetRect.midY - min(measuredHeight, insetRect.height) / 2,
            width: insetRect.width,
            height: min(measuredHeight, insetRect.height)
        )
        (label as NSString).draw(
            in: drawRect,
            withAttributes: [
                .font: chosenFont,
                .foregroundColor: accent,
                .paragraphStyle: para
            ]
        )
    }

    private static func drawPosterGrid(
        cg: CGContext,
        items: [TierListItem],
        origin: CGPoint,
        solution: BoardLayoutSolution,
        posters: [String: UIImage]
    ) {
        let cornerRadius = max(8, min(13, solution.posterWidth * 0.10))

        for (index, item) in items.enumerated() {
            let col = index % solution.columns
            let line = index / solution.columns
            let rect = CGRect(
                x: origin.x + CGFloat(col) * (solution.posterWidth + solution.hSpacing),
                y: origin.y + CGFloat(line) * (solution.posterHeight + solution.vSpacing),
                width: solution.posterWidth,
                height: solution.posterHeight
            )
            let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)

            if let image = posters[item.posterUrl ?? ""] {
                cg.saveGState()
                path.addClip()
                let imgSize = image.size
                let scale = max(rect.width / max(1, imgSize.width), rect.height / max(1, imgSize.height))
                let drawSize = CGSize(width: imgSize.width * scale, height: imgSize.height * scale)
                image.draw(
                    in: CGRect(
                        x: rect.midX - drawSize.width / 2,
                        y: rect.midY - drawSize.height / 2,
                        width: drawSize.width,
                        height: drawSize.height
                    )
                )
                cg.restoreGState()
            } else {
                UIColor.white.withAlphaComponent(0.06).setFill()
                path.fill()
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                para.lineBreakMode = .byTruncatingTail
                let font = UIFont.systemFont(ofSize: max(11, solution.posterWidth * 0.14), weight: .semibold)
                let textRect = rect.insetBy(dx: 6, dy: 8)
                (item.title as NSString).draw(
                    in: textRect,
                    withAttributes: [
                        .font: font,
                        .foregroundColor: UIColor.white.withAlphaComponent(0.5),
                        .paragraphStyle: para
                    ]
                )
            }

            UIColor.white.withAlphaComponent(0.08).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private static func drawFooter(
        cg: CGContext,
        origin: CGPoint,
        width: CGFloat,
        height: CGFloat,
        list: TierList
    ) {
        let separator = CGRect(x: origin.x, y: origin.y, width: width, height: 1)
        UIColor.white.withAlphaComponent(0.08).setFill()
        cg.fill(separator)

        let font = UIFont.systemFont(ofSize: 20, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white.withAlphaComponent(0.36)
        ]
        let textY = origin.y + (height - font.lineHeight) / 2 + 4

        ("Создано в sloosh" as NSString).draw(
            at: CGPoint(x: origin.x, y: textY),
            withAttributes: attrs
        )

        if list.createdAtMs > 0 {
            let dateStr = list.dateText as NSString
            let size = dateStr.size(withAttributes: attrs)
            dateStr.draw(at: CGPoint(x: origin.x + width - size.width, y: textY), withAttributes: attrs)
        }
    }
}

// MARK: - Унифицированная шторка предпросмотра и сохранения картинки тир-листа

struct TierListExportSheet: View {
    let list: TierList
    let authorName: String?

    @Environment(\.dismiss) private var dismiss
    @State private var format: TierExportFormat = .square
    @State private var includeUnranked: Bool = false
    @State private var posters: [String: UIImage] = [:]
    @State private var previewImage: UIImage?
    @State private var loadProgress: Double = 0
    @State private var isLoadingPosters = true
    @State private var isSaving = false
    @State private var shareImage: UIImage?
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("Формат", selection: $format) {
                    ForEach(TierExportFormat.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground))

                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                            )
                            .padding(14)
                            .transition(.opacity.combined(with: .scale(scale: 0.985)))
                    } else {
                        VStack(spacing: 12) {
                            ProgressView(value: loadProgress)
                                .frame(width: 180)
                                .tint(.primary)
                            Text("Загружаем постеры…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
                .animation(.easeInOut(duration: 0.2), value: format)

                if !list.unranked.isEmpty {
                    Toggle("Показать нераспределённые (\(list.unranked.count))", isOn: $includeUnranked)
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                }

                HStack(spacing: 12) {
                    Button {
                        Task { await saveToPhotos() }
                    } label: {
                        HStack(spacing: 7) {
                            if isSaving {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            Text("В Фото")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .glassForeground()
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .contentShape(.capsule)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.glassPress)
                    .disabled(previewImage == nil || isSaving)

                    Button {
                        if let img = previewImage {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            shareImage = img
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Поделиться")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(Color(UIColor.systemBackground))
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(previewImage == nil || isSaving)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .navigationTitle("Сохранить картинку")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { dismiss() }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .tint(.primary)
                }
            }
            .task {
                await preparePostersAndRender()
            }
            .onChange(of: format) { _, _ in
                rerender()
            }
            .onChange(of: includeUnranked) { _, _ in
                rerender()
            }
            .sheet(isPresented: Binding(get: { shareImage != nil }, set: { if !$0 { shareImage = nil } })) {
                if let image = shareImage {
                    ShareSheet(items: [image])
                }
            }
            .alert("Не удалось сохранить", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
        .tint(.primary)
    }

    private func preparePostersAndRender() async {
        isLoadingPosters = true
        let loaded = await TierListImageExporter.loadPosters(for: list) { fraction in
            Task { @MainActor in
                loadProgress = fraction
            }
        }
        guard !Task.isCancelled else { return }
        posters = loaded
        isLoadingPosters = false
        rerender()
    }

    private func rerender() {
        guard !isLoadingPosters else { return }
        let rendered = TierListImageExporter.renderImage(
            list: list,
            authorName: authorName,
            posters: posters,
            format: format,
            includeUnranked: includeUnranked
        )
        withAnimation(.easeInOut(duration: 0.18)) {
            previewImage = rendered
        }
    }

    private func saveToPhotos() async {
        guard let image = previewImage, !isSaving else { return }
        isSaving = true
        defer { isSaving = false }

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            saveError = "Нет доступа к медиатеке — разрешите его в Настройках"
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            ToastManager.shared.show(
                title: "Картинка сохранена в Фото",
                icon: "checkmark.circle.fill",
                iconColor: .primary,
                duration: 2.2
            )
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
