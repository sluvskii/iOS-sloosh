import SwiftUI
import UIKit
import ImageIO
import Photos

/// Формат экспорта тир-листа в картинку для соцсетей.
enum TierExportFormat: String, CaseIterable, Identifiable {
    case square = "Квадрат"
    case stories = "Сторис"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .square: return "1:1 для постов и чатов"
        case .stories: return "9:16 для историй"
        }
    }
}

/// Экспорт тир-листа картинкой для соцсетей с умной адаптивной сеткой:
/// автоматически подбирает число колонок (до 12) и размер постеров так,
/// чтобы весь тир-лист целиком и без обрезания помещался в аккуратный квадрат 1440×1440
/// или вертикальный формат сторис 1080×1920.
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

    // MARK: - Единый адаптивный рендерер (Квадрат 1:1 / Сторис 9:16)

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
                TierRow(id: "__pool__", label: "?", colorHex: "636366", items: list.unranked)
            )
        }

        let isStories = format == .stories
        let canvasWidth: CGFloat = isStories ? 1080 : 1440
        let baseCanvasHeight: CGFloat = isStories ? 1920 : 1440
        let horizontalMargin: CGFloat = isStories ? 48 : 56
        let topMargin: CGFloat = isStories ? 148 : 54
        let bottomMargin: CGFloat = isStories ? 132 : 44
        let footerHeight: CGFloat = 56
        let sectionGap: CGFloat = isStories ? 32 : 28

        let contentWidth = canvasWidth - horizontalMargin * 2
        let headerMetrics = measureHeader(list: list, authorName: authorName, width: contentWidth, isStories: isStories)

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

        // Для экстремально огромных списков (80+ фильмов) мягко расширяем высоту квадрата, чтобы постеры оставались узнаваемыми.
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

            // 1. Кинематографичный фон с тонким радиальным отблеском
            drawBackground(cg: cg, width: canvasWidth, height: canvasHeight)

            // 2. Шапка: заголовок, подзаголовок, автор + фирменная плашка sloosh
            drawHeader(
                cg: cg,
                origin: CGPoint(x: horizontalMargin, y: topMargin),
                width: contentWidth,
                metrics: headerMetrics,
                list: list,
                authorName: authorName,
                isStories: isStories
            )

            // 3. Центрируем доску по вертикали внутри доступной зоны между шапкой и подвалом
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

            // 4. Аккуратный минималистичный подвал
            let footerY = canvasHeight - bottomMargin - footerHeight
            drawFooter(
                cg: cg,
                origin: CGPoint(x: horizontalMargin, y: footerY),
                width: contentWidth,
                height: footerHeight,
                list: list,
                includeUnranked: includeUnranked
            )
        }
    }

    // MARK: - Адаптивный расчёт оптимальной сетки постеров

    private struct BoardLayoutSolution {
        let columns: Int
        let chipWidth: CGFloat
        let posterWidth: CGFloat
        let posterHeight: CGFloat
        let itemSpacing: CGFloat
        let rowPadding: CGFloat
        let rowSpacing: CGFloat
        let chipSpacing: CGFloat
        let rowHeights: [CGFloat]
        let totalHeight: CGFloat
    }

    private static func solveBoardLayout(
        rows: [TierRow],
        boardWidth: CGFloat,
        availableHeight: CGFloat,
        isStories: Bool
    ) -> BoardLayoutSolution {
        let rowCount = max(1, rows.count)
        let rowSpacing: CGFloat = rowCount >= 7 ? 10 : 14
        let rowPadding: CGFloat = rowCount >= 7 ? 10 : 14
        let chipSpacing: CGFloat = 14
        let minCols = isStories ? 4 : 5
        let maxCols = isStories ? 9 : 14
        let maxComfortablePosterW: CGFloat = isStories ? 148 : 162
        let minReadablePosterW: CGFloat = isStories ? 68 : 66
        let aspect: CGFloat = 1.48

        func evaluate(cols: Int, allowOverflow: Bool) -> BoardLayoutSolution {
            let itemSpacing: CGFloat = cols >= 10 ? 7 : (cols >= 7 ? 9 : 11)
            let chipWidth: CGFloat = isStories ? (cols >= 7 ? 104 : 118) : (cols >= 10 ? 112 : 132)
            let gridWidth = max(120, boardWidth - rowPadding * 2 - chipWidth - chipSpacing)

            let maxWByWidth = floor((gridWidth - itemSpacing * CGFloat(cols - 1)) / CGFloat(cols))

            var lineCounts: [Int] = []
            var emptyFlags: [Bool] = []
            var totalPosterUnits: CGFloat = 0
            var totalLineGaps: CGFloat = 0

            for row in rows {
                if row.items.isEmpty {
                    lineCounts.append(0)
                    emptyFlags.append(true)
                    totalPosterUnits += 0.68
                } else {
                    let lines = Int(ceil(Double(row.items.count) / Double(cols)))
                    lineCounts.append(lines)
                    emptyFlags.append(false)
                    totalPosterUnits += CGFloat(lines)
                    totalLineGaps += CGFloat(max(0, lines - 1)) * itemSpacing
                }
            }

            let totalChrome = CGFloat(rowCount) * rowPadding * 2 + CGFloat(max(0, rowCount - 1)) * rowSpacing + totalLineGaps
            let maxHByHeight = max(40, (availableHeight - totalChrome) / max(1, totalPosterUnits))
            let maxWByHeight = floor(maxHByHeight / aspect)

            let chosenW: CGFloat
            if allowOverflow {
                chosenW = min(maxWByWidth, max(minReadablePosterW, min(maxComfortablePosterW, maxWByHeight)))
            } else {
                chosenW = min(maxComfortablePosterW, min(maxWByWidth, maxWByHeight))
            }
            let posterW = max(36, chosenW)
            let posterH = round(posterW * aspect)
            let emptyH = max(56, round(posterH * 0.68))

            var heights: [CGFloat] = []
            var totalH: CGFloat = 0
            for i in rows.indices {
                let innerH: CGFloat
                if emptyFlags[i] {
                    innerH = emptyH
                } else {
                    let lines = lineCounts[i]
                    innerH = CGFloat(lines) * posterH + CGFloat(max(0, lines - 1)) * itemSpacing
                }
                let rowH = innerH + rowPadding * 2
                heights.append(rowH)
                totalH += rowH
            }
            totalH += CGFloat(max(0, rowCount - 1)) * rowSpacing

            return BoardLayoutSolution(
                columns: cols,
                chipWidth: chipWidth,
                posterWidth: posterW,
                posterHeight: posterH,
                itemSpacing: itemSpacing,
                rowPadding: rowPadding,
                rowSpacing: rowSpacing,
                chipSpacing: chipSpacing,
                rowHeights: heights,
                totalHeight: totalH
            )
        }

        // 1. Ищем число колонок с максимальной шириной постера, полностью помещающееся в целевой холст
        var best: BoardLayoutSolution?
        for cols in minCols...maxCols {
            let candidate = evaluate(cols: cols, allowOverflow: false)
            guard candidate.totalHeight <= availableHeight + 2 else { continue }
            if let currentBest = best {
                if candidate.posterWidth > currentBest.posterWidth + 1 {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        if let best, (best.posterWidth >= minReadablePosterW || isStories) {
            return best
        }

        // 2. Если список экстремально большой для квадрата — берём плотную сетку с читаемыми постерами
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
        let brandWidth: CGFloat
    }

    private static func measureHeader(list: TierList, authorName: String?, width: CGFloat, isStories: Bool) -> HeaderMetrics {
        let brandWidth: CGFloat = isStories ? 148 : 168
        let textWidth = width - brandWidth - 28

        let titleFont = UIFont.systemFont(ofSize: isStories ? 44 : 50, weight: .bold)
        let subtitleFont = UIFont.systemFont(ofSize: isStories ? 22 : 24, weight: .regular)
        let metaFont = UIFont.systemFont(ofSize: isStories ? 22 : 24, weight: .semibold)

        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        titlePara.lineSpacing = 2
        let titleBounds = (list.title as NSString).boundingRect(
            with: CGSize(width: textWidth, height: titleFont.lineHeight * 2.2),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: titleFont, .paragraphStyle: titlePara],
            context: nil
        )
        let titleH = ceil(min(titleBounds.height, titleFont.lineHeight * 2.15))
        let titleRect = CGRect(x: 0, y: 0, width: textWidth, height: titleH)

        var cursorY = titleH
        var subtitleRect: CGRect?
        if let sub = list.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            let subBounds = (sub as NSString).boundingRect(
                with: CGSize(width: textWidth, height: subtitleFont.lineHeight * 2.1),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: subtitleFont],
                context: nil
            )
            let subH = ceil(min(subBounds.height, subtitleFont.lineHeight * 2.1))
            cursorY += 8
            subtitleRect = CGRect(x: 0, y: cursorY, width: textWidth, height: subH)
            cursorY += subH
        }

        let metaY = cursorY + 10
        let totalHeight = max(72, metaY + ceil(metaFont.lineHeight))

        return HeaderMetrics(
            titleRect: titleRect,
            subtitleRect: subtitleRect,
            metaY: metaY,
            totalHeight: totalHeight,
            titleFont: titleFont,
            subtitleFont: subtitleFont,
            metaFont: metaFont,
            brandWidth: brandWidth
        )
    }

    // MARK: - Отрисовка примитивов

    private static func drawBackground(cg: CGContext, width: CGFloat, height: CGFloat) {
        let baseColors = [
            UIColor(red: 0.055, green: 0.060, blue: 0.075, alpha: 1).cgColor,
            UIColor(red: 0.075, green: 0.082, blue: 0.102, alpha: 1).cgColor,
            UIColor(red: 0.048, green: 0.052, blue: 0.065, alpha: 1).cgColor
        ]
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: baseColors as CFArray,
            locations: [0, 0.55, 1]
        ) {
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width * 0.25, y: height), options: [])
        } else {
            UIColor(red: 0.06, green: 0.065, blue: 0.08, alpha: 1).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        // Тонкое верхнее фирменное свечение
        let glowColors = [
            UIColor.slooshAccent.withAlphaComponent(0.08).cgColor,
            UIColor.clear.cgColor
        ]
        if let glow = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: glowColors as CFArray,
            locations: [0, 1]
        ) {
            cg.drawRadialGradient(
                glow,
                startCenter: CGPoint(x: width * 0.85, y: height * 0.06),
                startRadius: 20,
                endCenter: CGPoint(x: width * 0.85, y: height * 0.06),
                endRadius: width * 0.65,
                options: []
            )
        }
    }

    private static func drawHeader(
        cg: CGContext,
        origin: CGPoint,
        width: CGFloat,
        metrics: HeaderMetrics,
        list: TierList,
        authorName: String?,
        isStories: Bool
    ) {
        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        titlePara.lineSpacing = 2

        (list.title as NSString).draw(
            in: metrics.titleRect.offsetBy(dx: origin.x, dy: origin.y),
            withAttributes: [
                .font: metrics.titleFont,
                .foregroundColor: UIColor.white,
                .paragraphStyle: titlePara
            ]
        )

        if let sub = list.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sub.isEmpty,
           let subRect = metrics.subtitleRect {
            let subPara = NSMutableParagraphStyle()
            subPara.lineBreakMode = .byTruncatingTail
            (sub as NSString).draw(
                in: subRect.offsetBy(dx: origin.x, dy: origin.y),
                withAttributes: [
                    .font: metrics.subtitleFont,
                    .foregroundColor: UIColor.white.withAlphaComponent(0.62),
                    .paragraphStyle: subPara
                ]
            )
        }

        var metaParts: [String] = []
        if let tag = list.authorTag, !tag.isEmpty {
            metaParts.append(tag.hasPrefix("@") ? tag : "@\(tag)")
        } else if let author = authorName, !author.isEmpty {
            metaParts.append(author)
        }
        let rankedCount = list.rows.reduce(0) { $0 + $1.items.count }
        metaParts.append(TierTextFormatter.titlesCount(rankedCount > 0 ? rankedCount : list.itemsCount))
        let metaLine = metaParts.joined(separator: "  ·  ")

        (metaLine as NSString).draw(
            at: CGPoint(x: origin.x, y: origin.y + metrics.metaY),
            withAttributes: [
                .font: metrics.metaFont,
                .foregroundColor: UIColor.white.withAlphaComponent(0.48)
            ]
        )

        // Фирменная капсула sloosh в правом верхнем углу шапки
        let pillHeight: CGFloat = isStories ? 52 : 56
        let pillRect = CGRect(
            x: origin.x + width - metrics.brandWidth,
            y: origin.y + 4,
            width: metrics.brandWidth,
            height: pillHeight
        )
        drawBrandBadge(cg: cg, rect: pillRect)
    }

    private static func drawBrandBadge(cg: CGContext, rect: CGRect) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2)
        cg.saveGState()
        path.addClip()

        let accent = UIColor.slooshAccent
        let colors = [
            UIColor.white.cgColor,
            accent.cgColor
        ]
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: [0.0, 0.78]
        ) {
            cg.drawRadialGradient(
                gradient,
                startCenter: CGPoint(x: rect.midX, y: rect.midY),
                startRadius: 2,
                endCenter: CGPoint(x: rect.midX, y: rect.midY),
                endRadius: rect.width * 0.62,
                options: [.drawsAfterEndLocation]
            )
        } else {
            accent.setFill()
            path.fill()
        }
        cg.restoreGState()

        if let logo = UIImage(named: "LogoText")?.withRenderingMode(.alwaysTemplate) {
            let maxH = rect.height * 0.44
            let maxW = rect.width * 0.72
            let scale = min(maxW / max(1, logo.size.width), maxH / max(1, logo.size.height))
            let drawSize = CGSize(width: logo.size.width * scale, height: logo.size.height * scale)
            let drawRect = CGRect(
                x: rect.midX - drawSize.width / 2,
                y: rect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            let tinted = logo.withTintColor(.black, renderingMode: .alwaysOriginal)
            tinted.draw(in: drawRect)
        } else {
            let font = UIFont.systemFont(ofSize: rect.height * 0.46, weight: .black)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.black
            ]
            let text = "SLOOSH" as NSString
            let size = text.size(withAttributes: attrs)
            text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
        }
    }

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

            // Карточка строки уровня
            let cardPath = UIBezierPath(roundedRect: rowRect, cornerRadius: 20)
            UIColor.white.withAlphaComponent(0.045).setFill()
            cardPath.fill()
            UIColor.white.withAlphaComponent(0.085).setStroke()
            cardPath.lineWidth = 1.2
            cardPath.stroke()

            // Чип уровня слева (растягивается на всю внутреннюю высоту строки)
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
        let baseColor = UIColor(hex: row.colorHex) ?? .systemGray
        let radius = min(16, rect.width * 0.16)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)

        cg.saveGState()
        path.addClip()
        let colors = [
            baseColor.cgColor,
            baseColor.withAlphaComponent(0.84).cgColor
        ]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.minY),
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                options: []
            )
        } else {
            baseColor.setFill()
            path.fill()
        }
        cg.restoreGState()

        UIColor.white.withAlphaComponent(row.isLightColor ? 0.28 : 0.16).setStroke()
        path.lineWidth = 1
        path.stroke()

        // Адаптивный размер шрифта под длину названия уровня (и «S», и «Шедевры» всегда влезают чисто)
        let textColor: UIColor = row.isLightColor ? UIColor.black.withAlphaComponent(0.84) : .white
        let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let insetRect = rect.insetBy(dx: 10, dy: 8)
        let maxFontSize: CGFloat = label.count <= 2 ? min(52, rect.height * 0.52) : min(30, rect.height * 0.34)
        let minFontSize: CGFloat = 15

        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping

        var chosenFont = UIFont.systemFont(ofSize: minFontSize, weight: .heavy)
        var measuredHeight: CGFloat = minFontSize
        var sizeCandidate = maxFontSize
        while sizeCandidate >= minFontSize {
            let font = UIFont.systemFont(ofSize: sizeCandidate, weight: .heavy)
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
                .foregroundColor: textColor,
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
        let cornerRadius = max(8, min(14, solution.posterWidth * 0.11))

        for (index, item) in items.enumerated() {
            let col = index % solution.columns
            let line = index / solution.columns
            let rect = CGRect(
                x: origin.x + CGFloat(col) * (solution.posterWidth + solution.itemSpacing),
                y: origin.y + CGFloat(line) * (solution.posterHeight + solution.itemSpacing),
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
                UIColor.white.withAlphaComponent(0.08).setFill()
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
                        .foregroundColor: UIColor.white.withAlphaComponent(0.55),
                        .paragraphStyle: para
                    ]
                )
            }

            UIColor.white.withAlphaComponent(0.12).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private static func drawFooter(
        cg: CGContext,
        origin: CGPoint,
        width: CGFloat,
        height: CGFloat,
        list: TierList,
        includeUnranked: Bool
    ) {
        let separator = CGRect(x: origin.x, y: origin.y, width: width, height: 1)
        UIColor.white.withAlphaComponent(0.08).setFill()
        cg.fill(separator)

        let leftFont = UIFont.systemFont(ofSize: 22, weight: .medium)
        let leftAttrs: [NSAttributedString.Key: Any] = [
            .font: leftFont,
            .foregroundColor: UIColor.white.withAlphaComponent(0.42)
        ]
        ("Создано в sloosh" as NSString).draw(
            at: CGPoint(x: origin.x, y: origin.y + (height - leftFont.lineHeight) / 2 + 4),
            withAttributes: leftAttrs
        )

        let total = includeUnranked ? list.itemsCount : list.rows.reduce(0) { $0 + $1.items.count }
        let rightText = "\(list.rows.count) ур. · \(TierTextFormatter.titlesCount(total))" as NSString
        let rightSize = rightText.size(withAttributes: leftAttrs)
        rightText.draw(
            at: CGPoint(x: origin.x + width - rightSize.width, y: origin.y + (height - leftFont.lineHeight) / 2 + 4),
            withAttributes: leftAttrs
        )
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

                // Живое превью готовой картинки
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(UIColor.secondarySystemGroupedBackground))

                    if let previewImage {
                        Image(uiImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
                            .padding(12)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    } else {
                        VStack(spacing: 12) {
                            ProgressView(value: loadProgress)
                                .frame(width: 180)
                                .tint(Color.slooshAccent)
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
                        .tint(Color.slooshAccent)
                        .padding(.horizontal, 20)
                }

                // Кнопки действий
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
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(Color.slooshAccent, in: Capsule())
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
        let currentList = list
        let currentAuthor = authorName
        let currentPosters = posters
        let currentFormat = format
        let currentUnranked = includeUnranked
        let rendered = TierListImageExporter.renderImage(
            list: currentList,
            authorName: currentAuthor,
            posters: currentPosters,
            format: currentFormat,
            includeUnranked: currentUnranked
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
                iconColor: Color.slooshAccent,
                duration: 2.2
            )
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
