import SwiftUI

private struct DownloadArtworkView: View {
    let localUrl: URL?
    let remoteUrl: String?

    @State private var localImage: UIImage? = nil

    private var cachedLocalImage: UIImage? {
        if let localImage { return localImage }
        guard let local = localUrl else { return nil }
        return ImageCache.shared.image(forKey: "local_poster:\(local.path)")
    }

    var body: some View {
        Group {
            if let image = cachedLocalImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let remote = remoteUrl, let normalized = normalizeImageUrl(path: remote), let url = URL(string: normalized) {
                AsyncCachedImage(url: url) {
                    Rectangle()
                        .fill(Color.gray.opacity(0.18))
                        .overlay {
                            Rectangle()
                                .fill(Color.gray.opacity(0.12))
                                .shimmer()
                        }
                } content: { image in
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } fallback: {
                    DownloadArtworkPlaceholder()
                }
            } else {
                DownloadArtworkPlaceholder()
            }
        }
        .background(Color(UIColor.secondarySystemFill))
        .task(id: localUrl?.path) {
            guard let path = localUrl?.path else { return }
            let cacheKey = "local_poster:\(path)"
            if let cached = ImageCache.shared.image(forKey: cacheKey) {
                localImage = cached
                return
            }
            let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = UIImage(contentsOfFile: path) else { return nil }
                return await raw.byPreparingForDisplay() ?? raw
            }.value
            guard !Task.isCancelled, let decoded else { return }
            ImageCache.shared.insertImage(decoded, forKey: cacheKey)
            localImage = decoded
        }
    }
}

private struct DownloadArtworkPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(UIColor.secondarySystemFill),
                    Color(UIColor.tertiarySystemFill)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Image(systemName: "film")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }
}

private struct PreparedDownloadPlayback: Identifiable {
    let id: String
    let item: DownloadItem
    let url: URL
}

struct DownloadsView: View {
    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var selectedCategory: MediaCollectionCategory = .all
    @State private var preparedPlayback: PreparedDownloadPlayback? = nil
    @State private var isExporting: Bool = false
    @State private var exportingTitle: String = ""
    @Environment(\.dismiss) private var dismiss

    private var listItems: [DownloadItem] {
        selectedCategory
            .filter(downloadManager.downloads, mediaType: { $0.mediaType }, title: { $0.title })
            .sorted(by: { $0.addedAt > $1.addedAt })
    }

    private var categoryCounts: [MediaCollectionCategory: Int] {
        MediaCollectionCategory.counts(for: downloadManager.downloads, mediaType: { $0.mediaType }, title: { $0.title })
    }

    var body: some View {
        ZStack {
            Group {
                if downloadManager.downloads.isEmpty {
                    emptyView
                } else if listItems.isEmpty {
                    categoryEmptyView
                } else {
                    List {
                        ForEach(listItems) { item in
                            DownloadRowView(
                                item: item,
                                isAssembling: downloadManager.assemblingItemIds.contains(item.id),
                                onPlay: {
                                    if item.status == .completed {
                                        playDownloadedItem(item)
                                    }
                                },
                                onShare: { shareItem in
                                    shareDownloadedItem(shareItem)
                                },
                                onSaveToPhotos: { photoItem in
                                    saveToPhotosAction(photoItem)
                                }
                            )
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        }
                    }
                    .listStyle(.plain)
                    .scrollIndicators(.hidden)
                    .scrollEdgeEffectStyle(.soft, for: .all)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: selectedCategory)
            
            if isExporting {
                ZStack {
                    Color.black.opacity(0.4)
                        .ignoresSafeArea()
                    
                    VStack(spacing: 16) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                        
                        VStack(spacing: 4) {
                            Text("Подготовка видео...")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                            
                            if !exportingTitle.isEmpty {
                                Text(exportingTitle)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .glassEffect(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.3), radius: 20, x: 0, y: 10)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isExporting)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if !downloadManager.downloads.isEmpty || selectedCategory != .all {
                    ToolbarSectionMenu(
                        options: MediaCollectionCategory.allCases,
                        selection: selectedCategory,
                        counts: categoryCounts,
                        style: .titled("Загрузки"),
                        accessibilityLabelText: "Загрузки, раздел: \(selectedCategory.menuTitle)"
                    ) { category in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedCategory = category
                        }
                    }
                } else {
                    ToolbarScreenTitle("Загрузки")
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .sensoryFeedback(.selection, trigger: selectedCategory)
        .background(Color(UIColor.systemBackground))
        .onChange(of: downloadManager.downloads.isEmpty) { _, isEmpty in
            if isEmpty && selectedCategory != .all {
                selectedCategory = .all
            }
        }
        .onAppear {
            downloadManager.recalculateDiskSizesInBackground()
            HlsProxyServer.shared.start(headers: [:], voices: [], subtitles: [], mediaId: "local")
        }
        .fullWidthSwipeBack()
        .fullScreenCover(item: $preparedPlayback, onDismiss: {
            preparedPlayback = nil
            AppDelegate.lockToPortrait()
        }) { target in
            PlayerView(
                fallbackTitle: target.item.title,
                kpId: target.item.kpId > 0 ? target.item.kpId : nil,
                season: target.item.season,
                episode: target.item.episode,
                selectedVoiceover: target.item.translationName,
                directStreamUrl: target.url.absoluteString,
                mediaKey: target.item.kpId > 0 ? "kp_\(target.item.kpId)" : target.item.id,
                posterUrl: target.item.posterUrl
            )
            .preferredColorScheme(.dark)
            .environment(\.colorScheme, .dark)
        }
    }

    private func playDownloadedItem(_ item: DownloadItem) {
        guard item.status == .completed else { return }

        Task {
            let spinnerTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                isExporting = true
                exportingTitle = "Подготовка видео..."
            }

            do {
                let playableUrl = try await DownloadManager.shared.prepareForPlayback(item: item)
                spinnerTask.cancel()
                await MainActor.run {
                    self.isExporting = false
                    self.preparedPlayback = PreparedDownloadPlayback(
                        id: "\(item.id)_\(Date().timeIntervalSince1970)",
                        item: item,
                        url: playableUrl
                    )
                }
            } catch {
                spinnerTask.cancel()
                await MainActor.run {
                    self.isExporting = false
                    ToastManager.shared.show(
                        title: UserFacingError.message(for: error, fallback: "Не удалось открыть загруженное видео."),
                        icon: "exclamationmark.triangle.fill"
                    )
                    AppDiagnostics.shared.log("Failed to prepare download playback: \(error.localizedDescription)")
                }
            }
        }
    }
    
    private func shareDownloadedItem(_ item: DownloadItem) {
        guard item.status == .completed else { return }
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()
        
        isExporting = true
        exportingTitle = item.title
        
        Task {
            do {
                let mp4Url = try await DownloadManager.shared.exportAsMP4(item: item)
                await MainActor.run {
                    self.isExporting = false
                    SharePresenter.presentShare(items: [mp4Url])
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    ToastManager.shared.show(
                        title: UserFacingError.message(for: error, fallback: "Не удалось экспортировать видео."),
                        icon: "exclamationmark.triangle.fill"
                    )
                    AppDiagnostics.shared.log("Failed to export download item: \(error.localizedDescription)")
                }
            }
        }
    }
    
    private func saveToPhotosAction(_ item: DownloadItem) {
        guard item.status == .completed else { return }
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        generator.impactOccurred()
        
        isExporting = true
        exportingTitle = "Сохранение в Фото..."
        
        Task {
            do {
                try await DownloadManager.shared.saveToPhotos(item: item)
                await MainActor.run {
                    self.isExporting = false
                    ToastManager.shared.show(title: "Видео сохранено в Фото", icon: "checkmark.circle.fill")
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    ToastManager.shared.show(
                        title: UserFacingError.message(for: error, fallback: "Не удалось сохранить видео в Фото."),
                        icon: "exclamationmark.triangle.fill"
                    )
                    AppDiagnostics.shared.log("Failed to save to Photos: \(error.localizedDescription)")
                }
            }
        }
    }
    
    @ViewBuilder
    private var emptyView: some View {
        AppEmptyStateView(
            icon: "arrow.down.circle",
            title: "Нет загрузок",
            description: "Скачивайте фильмы и сериалы для просмотра без интернета."
        )
    }

    @ViewBuilder
    private var categoryEmptyView: some View {
        AppEmptyStateView(
            icon: selectedCategory.menuIcon,
            title: "В разделе «\(selectedCategory.menuTitle)» пусто",
            description: "Загрузки из этой категории появятся здесь.",
            action: .init(label: "Показать все", style: .glass) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selectedCategory = .all
                }
            }
        )
    }
}

private struct DownloadRowView: View {
    let item: DownloadItem
    var isAssembling: Bool = false
    var onPlay: () -> Void = {}
    var onShare: (DownloadItem) -> Void = { _ in }
    var onSaveToPhotos: (DownloadItem) -> Void = { _ in }
    
    var body: some View {
        HStack(spacing: 16) {
            Button {
                onPlay()
            } label: {
                HStack(spacing: 16) {
                    DownloadArtworkView(localUrl: item.localPosterUrl, remoteUrl: item.posterUrl)
                        .frame(width: 100, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: .black.opacity(0.1), radius: 4, x: 0, y: 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        
                        if let subtitle = subtitleText {
                            Text(subtitle)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Spacer(minLength: 0)

                        if item.status == .downloading {
                            DownloadProgressBar(progress: item.progress)
                                .padding(.top, 4)
                            HStack {
                                Text("Скачивание...")
                                Spacer()
                                Text("\(Int(item.progress * 100))%")
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        } else if item.status == .pending {
                            Text("В очереди...")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        } else if item.status == .failed {
                            Text(item.errorMessage ?? "Ошибка загрузки")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.red)
                        } else if isAssembling {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Сборка MP4...")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        } else if item.status == .completed {
                            Text(item.sizeString)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.cardPress(scale: 0.96))

            HStack(spacing: 12) {
                if item.status == .completed {
                    Button {
                        onShare(item)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .glassForeground()
                            .frame(width: 32, height: 32)
                            .glassEffect(in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                
                statusBadge
            }
        }
        .frame(height: 150)
        .contentShape(Rectangle())
        .padding(.vertical, 4)
        .contextMenu {
            if item.status == .completed {
                Button {
                    onSaveToPhotos(item)
                } label: {
                    Label("Сохранить в Фото (Галерея)", systemImage: "photo.on.rectangle")
                }
                
                Button {
                    onShare(item)
                } label: {
                    Label("Поделиться / Сохранить в Файлы", systemImage: "square.and.arrow.up")
                }
                
                Divider()
            }
            
            Button(role: .destructive) {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.prepare()
                generator.impactOccurred()
                withAnimation {
                    DownloadManager.shared.deleteDownload(id: item.id)
                }
            } label: {
                Label("Удалить", systemImage: "trash.fill")
            }
        }
        .swipeActions(edge: .leading) {
            if item.status == .completed {
                Button {
                    onShare(item)
                } label: {
                    Label("Поделиться", systemImage: "square.and.arrow.up")
                }
                .tint(Color.slooshAccent)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.prepare()
                generator.impactOccurred()
                withAnimation {
                    DownloadManager.shared.deleteDownload(id: item.id)
                }
            } label: {
                Label("Удалить", systemImage: "trash.fill")
            }
            .tint(.red)
        }
    }

    private var subtitleText: String? {
        var parts: [String] = []
        if let season = item.season, let episode = item.episode {
            parts.append("\(season) сезон, \(episode) серия")
        }
        if let voice = item.translationName, !voice.isEmpty {
            parts.append(voice)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private var radialState: RadialDownloadState {
        switch item.status {
        case .completed:
            return .downloaded
        case .downloading:
            return .downloading(progress: item.progress)
        case .paused:
            return .paused(progress: item.progress)
        case .pending:
            return .downloading(progress: 0.0)
        default:
            return .idle
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        RadialDownloadIndicator(state: radialState) {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.prepare()
            generator.impactOccurred()
            
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                if item.status == .downloading || item.status == .pending {
                    DownloadManager.shared.pauseDownload(id: item.id)
                } else if item.status == .paused || item.status == .failed {
                    DownloadManager.shared.resumeDownload(id: item.id)
                } else if item.status == .completed {
                    DownloadManager.shared.deleteDownload(id: item.id)
                } else {
                    // if idle, usually start download (but here it's already in the list)
                }
            }
        }
        .frame(width: 32, height: 32)
    }
}

private struct DownloadProgressBar: View {
    let progress: Double
    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Color.slooshAccent)
                        .frame(width: max(0, geo.size.width * progress))
                }
        }
        .frame(height: 4)
    }
}
