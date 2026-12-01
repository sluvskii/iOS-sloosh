"""Portable source contracts, NOT UIKit rendering, gesture or timing tests.

Full compilation runs in iOS CI. Device checks in README.md remain required for
nested scroll edge routing, cancellation, retained offsets and theme changes.
"""
from pathlib import Path
import unittest

SOURCES = Path(__file__).resolve().parents[1] / "sloosh/Sources/UI"


def read(path):
    return (SOURCES / path).read_text()


def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class GalleryNativeEdgesTests(unittest.TestCase):
    def test_home_and_profile_own_independent_vertical_pages(self):
        for path, start, end in [
            ("Home/HomeView.swift", "struct HomeCategoryContentView:", "struct MovieDetailsNavigationLink"),
            ("Profile/ProfileView.swift", "struct ProfileCategoryContentView:", "private struct ProfileFavoritePageView:"),
        ]:
            with self.subTest(path=path):
                content = section(read(path), start, end)
                for contract in ["NativeGalleryPager(", "ScrollView(.vertical)",
                                 ".scrollEdgeEffectStyle(.soft, for: .all)",
                                 "NativeGalleryScrollOwner(isActive: isActive)",
                                 ".refreshable", ".onChange(of: topRequest)",
                                 "@Namespace private var navigationTransition"]:
                    self.assertIn(contract, content)
                for removed in ["HorizontalGallery", "VariableBlur", "savedScrollOffsets",
                                "setContentOffset", "toolbarBackground", ".equatable()"]:
                    self.assertNotIn(removed, content)

    def test_system_paging_and_stable_page_identity(self):
        pager = read("Shared/NativeGalleryPager.swift")
        for contract in ["ScrollView(.horizontal)", "HStack(spacing: 0)",
                         "ForEach(categories, id: \\.self)", ".id(category)",
                         ".containerRelativeFrame([.horizontal, .vertical])",
                         ".scrollTargetLayout()", ".scrollTargetBehavior(.paging)",
                         ".scrollPosition(id: $position, anchor: .center)",
                         ".scrollClipDisabled()"]:
            self.assertIn(contract, pager)
        self.assertNotIn("LazyHStack(", pager)  # Retain each vertical root, not each poster.
        self.assertNotIn("TabView(", pager)
        self.assertNotIn(".background(", pager)
        self.assertNotIn(".offset(", pager)

    def test_settle_preview_and_repeat_selection_contracts(self):
        pager = read("Shared/NativeGalleryPager.swift")
        for contract in [".onScrollPhaseChange", "if newPhase == .idle",
                         "if phase == .idle { settle(on: target) }",
                         "if selection != target { selection = target }",
                         "headerCategory = target == selection ? nil : target",
                         "requestedCategory = nil", "categories.contains(target)",
                         "topRequests[target, default: 0] += 1",
                         "(position ?? selection) == category",
                         "accessibilityReduceMotion", "reduceMotion ? nil"]:
            self.assertIn(contract, pager)

    def test_public_native_scroll_edge_ownership_and_cleanup(self):
        owner = read("Shared/NativeGalleryScrollOwner.swift")
        for contract in ["setContentScrollView(enclosingScroll, for: .top)",
                         "setContentScrollView(enclosingScroll, for: .bottom)",
                         "guard isActive, anchor.window != nil",
                         "controller.parent is UINavigationController",
                         "owner.contentScrollView(for: .top) === scrollView",
                         "owner.contentScrollView(for: .bottom) === scrollView",
                         "owner.setContentScrollView(nil, for: .top)",
                         "owner.setContentScrollView(nil, for: .bottom)",
                         "enclosingScroll.scrollsToTop = isActive",
                         "func dismantleUIView", "coordinator.releaseOwnership()"]:
            self.assertIn(contract, owner)
        for forbidden in ["setContentOffset", "UIGestureRecognizer", "UIBlurEffect",
                          "UINavigationBarAppearance", "DispatchQueue", "Timer("]:
            self.assertNotIn(forbidden, owner)

    def test_every_vertical_page_uses_system_safe_area_insets(self):
        # Structural regression check only, not a measured layout assertion.
        owner = read("Shared/NativeGalleryScrollOwner.swift")
        self.assertIn("originalInsetAdjustment = enclosingScroll.contentInsetAdjustmentBehavior", owner)
        self.assertIn("enclosingScroll.contentInsetAdjustmentBehavior = .always", owner)
        self.assertIn("scrollView.contentInsetAdjustmentBehavior = originalInsetAdjustment", owner)
        self.assertLess(owner.index("enclosingScroll.contentInsetAdjustmentBehavior = .always"),
                        owner.index("guard isActive, anchor.window != nil"))
        for manual_inset in [".contentInset.top =", ".contentInset =", "setContentOffset("]:
            self.assertNotIn(manual_inset, owner)

    def test_no_custom_gesture_spring_or_temporary_blur(self):
        self.assertFalse((SOURCES / "Shared/HorizontalGallerySwipeAttachment.swift").exists())
        for path in ["Shared/NativeGalleryPager.swift", "Shared/NativeGalleryScrollOwner.swift"]:
            source = read(path)
            for removed in ["VariableBlur", "CADisplayLink", "UIPanGestureRecognizer",
                            "handoverTopBlurOpacity", "asyncAfter"]:
                self.assertNotIn(removed, source)

    def test_home_pagination_and_filter_reset_remain_page_scoped(self):
        page = section(read("Home/HomeView.swift"), "private struct HomeGalleryScrollPage:",
                       "struct MovieDetailsNavigationLink")
        for contract in ["guard isActive,", "viewModel.cachedItems[cacheKey]",
                         "viewModel.loadData(for: category)", "if active && isNearBottom",
                         "viewModel.refresh(category: category)",
                         ".onChange(of: viewModel.selectedFilter)",
                         ".onChange(of: viewModel.searchFilters)"]:
            self.assertIn(contract, page)

    def test_header_content_transitions_without_fixed_layout(self):
        menu = section(read("Shared/ToolbarSectionMenu.swift"),
                       "struct ToolbarSectionMenu<", "struct ToolbarScreenTitle:")
        self.assertEqual(menu.count(".contentTransition(.numericText())"), 3)
        self.assertEqual(menu.count(".contentTransition(.symbolEffect(.replace))"), 2)
        self.assertNotIn(".fixedSize(", menu)
        self.assertNotIn(".id(", menu)
        self.assertNotIn(".animation(", menu)

    def test_other_blur_uses_are_not_removed(self):
        for path in ["Home/HomeView.swift", "Shared/UserProfileDetailView.swift",
                     "Player/PlayerContainerView.swift", "Clips/ClipsFeedView.swift"]:
            self.assertIn("VariableBlurView(", read(path))
        self.assertTrue((SOURCES / "Shared/VariableBlurView.swift").is_file())


if __name__ == "__main__":
    unittest.main()
