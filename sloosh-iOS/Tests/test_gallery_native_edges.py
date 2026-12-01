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
                                 "NativeGalleryScrollOwner(isActive: isActive, topClearance: $topClearance)",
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
                         "guard isActive else",
                         "controller.parent is UINavigationController",
                         "owner.contentScrollView(for: .top) === scrollView",
                         "owner.contentScrollView(for: .bottom) === scrollView",
                         "owner.setContentScrollView(nil, for: .top)",
                         "owner.setContentScrollView(nil, for: .bottom)",
                         "enclosingScroll.scrollsToTop = isActive",
                         "func dismantleUIView", "coordinator.releaseOwnership()"]:
            self.assertIn(contract, owner)
        for forbidden in ["setContentOffset", "UIGestureRecognizer", "UIBlurEffect",
                          "UINavigationBarAppearance", "asyncAfter", "Timer("]:
            self.assertNotIn(forbidden, owner)

    def test_top_clearance_is_measured_and_applied_after_reference_anchor(self):
        owner = read("Shared/NativeGalleryScrollOwner.swift")
        for contract in ["navigation.navigationBar.convert(", "anchor.convert(anchor.bounds, to: window)",
                         "GalleryTopClearance.required(", "enclosingScroll.contentOffset.y",
                         "enclosingScroll.adjustedContentInset.top", "DispatchQueue.main.async",
                         "self.measurementGeneration == generation", "invalidateMeasurements()"]:
            self.assertIn(contract, owner)
        self.assertLess(owner.index("reportClearance(GalleryTopClearance.required("),
                        owner.index("guard isActive else"))
        for manual_inset in [".contentInset.top =", ".contentInset =", "setContentOffset(",
                             "contentInsetAdjustmentBehavior ="]:
            self.assertNotIn(manual_inset, owner)
        for path, start, end, anchor in [
            ("Home/HomeView.swift", "private struct HomeGalleryScrollPage:",
             "struct MovieDetailsNavigationLink", "home-scroll-top"),
            ("Profile/ProfileView.swift", "private struct ProfileGalleryScrollPage:",
             "private struct ProfileFavoritePageView:", "profile-scroll-top"),
        ]:
            page = section(read(path), start, end)
            self.assertIn("VStack(spacing: 0)", page)
            self.assertIn("@State private var topClearance: CGFloat = 0", page)
            self.assertLess(page.index(f'.id("{anchor}")'),
                            page.index(".padding(.top, topClearance + 8)"))

    def test_no_custom_gesture_spring_or_temporary_blur(self):
        self.assertFalse((SOURCES / "Shared/HorizontalGallerySwipeAttachment.swift").exists())
        for path in ["Shared/NativeGalleryPager.swift", "Shared/NativeGalleryScrollOwner.swift"]:
            source = read(path)
            for removed in ["VariableBlur", "CADisplayLink", "UIPanGestureRecognizer",
                            "handoverTopBlurOpacity", "asyncAfter"]:
                self.assertNotIn(removed, source)

    def test_native_top_effect_is_gated_per_vertical_page_not_by_spacing(self):
        modifier = read("Shared/GalleryTopScrollEdge.swift")
        for contract in ["@State private var allowsTopEffect = false",
                         ".scrollEdgeEffectHidden(!allowsTopEffect, for: .top)",
                         ".onScrollGeometryChange(for: Bool.self)",
                         "GalleryScrollEdgeVisibility.allowsTopEffect(",
                         "geometry.contentOffset.y", "geometry.contentInsets.top"]:
            self.assertIn(contract, modifier)
        for forbidden in [".padding(", ".opacity(", ".animation(", "withAnimation(",
                          "VariableBlur", "Timer(", "DispatchQueue", "for: .all", "for: .bottom"]:
            self.assertNotIn(forbidden, modifier)
        for path, start, end in [
            ("Home/HomeView.swift", "private struct HomeGalleryScrollPage:", "struct MovieDetailsNavigationLink"),
            ("Profile/ProfileView.swift", "private struct ProfileGalleryScrollPage:", "private struct ProfileFavoritePageView:"),
        ]:
            page = section(read(path), start, end)
            self.assertEqual(page.count(".galleryTopScrollEdge()"), 1)
            self.assertIn(".padding(.top, topClearance + 8)", page)
        self.assertNotIn(".galleryTopScrollEdge()", read("Shared/NativeGalleryPager.swift"))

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
