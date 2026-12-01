"""Source-contract checks, not UIKit rendering/gesture/timing tests.

The swipe engine needs UIKit and is compiled by the full iOS CI build. These
portable checks prevent the removed temporary blur from being wired back into
Home/Profile while retaining native edge styling and scroll restoration.
"""
from pathlib import Path
import unittest

SOURCES = Path(__file__).resolve().parents[1] / "sloosh/Sources/UI"


def read(path):
    return (SOURCES / path).read_text()


def section(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class GalleryNativeEdgesTests(unittest.TestCase):
    def test_home_and_profile_use_native_edges_without_overlay(self):
        for path, start, end in [
            ("Home/HomeView.swift", "struct HomeCategoryContentView:", "struct MovieDetailsNavigationLink"),
            ("Profile/ProfileView.swift", "struct ProfileCategoryContentView:", "private struct ProfileGalleryStageView:"),
        ]:
            with self.subTest(path=path):
                content = section(read(path), start, end)
                self.assertIn(".scrollEdgeEffectStyle(.soft, for: .all)", content)
                self.assertIn(".onScrollGeometryChange", content)
                self.assertIn("metrics.apply(newMetrics)", content)
                self.assertNotIn("HorizontalGalleryTopBlurOverlay", content)
                self.assertNotIn("VariableBlur", content)

    def test_no_temporary_blur_state_or_fade_timers(self):
        engine = read("Shared/HorizontalGallerySwipeAttachment.swift")
        for removed in ["VariableBlur", "HorizontalGalleryTopBlurOverlay", "incomingBlurX",
                        "handoverTopBlurOpacity", "isTopBlurHandoverMounted",
                        "handoverGeneration", "triggerTopBlurHandover", "clearTopBlurHandover",
                        "asyncAfter"]:
            with self.subTest(symbol=removed):
                self.assertNotIn(removed, engine)

    def test_category_scroll_position_restoration_is_retained(self):
        engine = read("Shared/HorizontalGallerySwipeAttachment.swift")
        for retained in ["metrics.savedScrollOffsets[outgoingCategory] = outgoingTop",
                         "let targetY = metrics.savedScrollOffsets[targetCategory] ?? 0",
                         "sv.setContentOffset(CGPoint(x: 0, y: desiredY), animated: false)",
                         "metrics.topOffset = targetY", "onCommitState()",
                         "isStillCurrent(targetCategory)", "!sv.isTracking", "!sv.isDragging",
                         "!sv.isDecelerating", "sv.layoutIfNeeded()", "func topBleed("]:
            with self.subTest(contract=retained):
                self.assertIn(retained, engine)

    def test_swipe_interrupt_cancel_and_spring_are_retained(self):
        engine = read("Shared/HorizontalGallerySwipeAttachment.swift")
        for retained in ["CADisplayLink", "func handlePanBegan(", "func handlePanEnded(",
                         "func cancelSwipe(", "func resetImmediately(", "springGeneration",
                         "panGestureRecognizer.isEnabled", "func gestureRecognizerShouldBegin("]:
            with self.subTest(contract=retained):
                self.assertIn(retained, engine)

    def test_header_content_transitions_without_fixed_layout(self):
        # Source contract only: device checks must cover theme/menu responsiveness.
        menu = section(read("Shared/ToolbarSectionMenu.swift"),
                       "struct ToolbarSectionMenu<", "struct ToolbarScreenTitle:")
        self.assertEqual(menu.count(".contentTransition(.numericText())"), 3)
        self.assertEqual(menu.count(".contentTransition(.symbolEffect(.replace))"), 2)
        self.assertNotIn(".fixedSize(", menu)
        self.assertNotIn(".id(", menu)
        self.assertNotIn(".animation(", menu)

    def test_native_pager_experiments_are_not_present(self):
        for name in ["NativeGalleryPager.swift", "NativeGalleryScrollOwner.swift",
                     "GalleryTopClearance.swift", "GalleryTopScrollEdge.swift",
                     "GalleryScrollEdgeVisibility.swift"]:
            with self.subTest(file=name):
                self.assertFalse((SOURCES / "Shared" / name).exists())
        for path in ["Home/HomeView.swift", "Profile/ProfileView.swift"]:
            source = read(path)
            for removed in ["NativeGalleryPager", "NativeGalleryScrollOwner",
                            ".galleryTopScrollEdge()", "topClearance"]:
                self.assertNotIn(removed, source)

    def test_other_blur_uses_are_not_removed(self):
        for path in ["Home/HomeView.swift", "Shared/UserProfileDetailView.swift",
                     "Player/PlayerContainerView.swift", "Clips/ClipsFeedView.swift"]:
            with self.subTest(path=path):
                self.assertIn("VariableBlurView(", read(path))
        self.assertTrue((SOURCES / "Shared/VariableBlurView.swift").is_file())


if __name__ == "__main__":
    unittest.main()
