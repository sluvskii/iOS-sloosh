import SwiftUI

/// System paging physics, with a permanently mounted vertical scroll root per category.
/// No UIPageViewController/TabView background and no synthetic vertical offset handover.
struct NativeGalleryPager<Category: Hashable, Page: View>: View {
    let categories: [Category]
    @Binding var selection: Category
    @Binding var requestedCategory: Category?
    @Binding var headerCategory: Category?
    let page: (Category, Bool, Int) -> Page

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: Category?
    @State private var phase: ScrollPhase = .idle
    @State private var topRequests: [Category: Int] = [:]

    init(
        categories: [Category],
        selection: Binding<Category>,
        requestedCategory: Binding<Category?>,
        headerCategory: Binding<Category?>,
        @ViewBuilder page: @escaping (Category, Bool, Int) -> Page
    ) {
        self.categories = categories
        self._selection = selection
        self._requestedCategory = requestedCategory
        self._headerCategory = headerCategory
        self.page = page
        self._position = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        ScrollView(.horizontal) {
            // Deliberately not lazy: page identity and each vertical scroll position survive
            // visits to distant categories. The movie grids INSIDE each page remain lazy.
            HStack(spacing: 0) {
                ForEach(categories, id: \.self) { category in
                    page(category, (position ?? selection) == category, topRequests[category, default: 0])
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(category)
                        .accessibilityHidden((position ?? selection) != category)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $position, anchor: .center)
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: .all)
        // Let the vertical pages draw into the navigation/tab bar sampling regions.
        // No opaque background or temporary custom blur is introduced here.
        .scrollClipDisabled()
        .onChange(of: position) { _, target in
            guard let target, categories.contains(target) else { return }
            updateHeader(target)
            if phase == .idle { settle(on: target) }
        }
        .onScrollPhaseChange { _, newPhase in
            phase = newPhase
            if newPhase == .idle, let target = position {
                settle(on: target)
            }
        }
        .onChange(of: requestedCategory) { _, target in
            guard let target else { return }
            requestedCategory = nil
            guard categories.contains(target) else { return }
            if target == selection, position == target, phase == .idle {
                topRequests[target, default: 0] += 1
            } else {
                updateHeader(target)
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                    position = target
                }
            }
        }
        .onChange(of: selection) { _, target in
            guard categories.contains(target), position != target, phase == .idle else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                position = target
            }
        }
    }

    private func updateHeader(_ target: Category) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)) {
            headerCategory = target == selection ? nil : target
        }
    }

    private func settle(on target: Category) {
        guard categories.contains(target) else { return }
        // Only commit a user drag after native deceleration/cancellation has settled.
        // Header preview may change earlier without changing the data selection.
        if selection != target { selection = target }
        headerCategory = nil
    }
}
