import XCTest
@testable import Perch

final class InteractionPolicyTests: XCTestCase {
    func testPressFeedbackUsesANamedScaleInTheCheatSheetRange() {
        XCTAssertGreaterThanOrEqual(InteractionPolicy.pressedScale, 0.95)
        XCTAssertLessThanOrEqual(InteractionPolicy.pressedScale, 0.98)
        XCTAssertEqual(InteractionPolicy.pressDuration, 0.2)
        XCTAssertEqual(
            InteractionPolicy.pressScale(isPressed: true, reducesMotion: false),
            InteractionPolicy.pressedScale
        )
        XCTAssertEqual(
            InteractionPolicy.pressScale(isPressed: true, reducesMotion: true),
            1
        )
        XCTAssertEqual(
            InteractionPolicy.pressScale(isPressed: false, reducesMotion: false),
            1
        )
    }

    func testHitTargetsStayAtLeastTwentyFourPointsAndPreferDesktopSize() {
        XCTAssertEqual(InteractionPolicy.minimumHitTarget, 24)
        XCTAssertEqual(InteractionPolicy.preferredHitTarget, 40)
        XCTAssertGreaterThanOrEqual(
            InteractionPolicy.compactHitTarget,
            InteractionPolicy.minimumHitTarget
        )
        XCTAssertLessThanOrEqual(
            InteractionPolicy.compactHitTarget,
            InteractionPolicy.preferredHitTarget
        )
    }

    func testNestedRadiiStayConcentricWithTheirOuterContainer() {
        XCTAssertEqual(
            InteractionPolicy.concentricRadius(outer: 8, inset: 4),
            4
        )
        XCTAssertEqual(
            InteractionPolicy.concentricRadius(outer: 8, inset: 16),
            0
        )
        XCTAssertEqual(
            InteractionPolicy.concentricRadius(
                outer: DesignTokens.Radius.card,
                inset: DesignTokens.Spacing.compact
            ),
            4
        )
    }

    func testGroupSpacingIsAtLeastTwiceTheInnerSpacing() {
        XCTAssertEqual(InteractionPolicy.groupSpacing(innerSpacing: 8), 16)
        XCTAssertEqual(
            InteractionPolicy.groupSpacing(innerSpacing: DesignTokens.Spacing.control),
            DesignTokens.Spacing.container
        )
    }

    func testStagedEntranceStaggersByOneHundredMillisecondsAndCollapsesForReducedMotion() {
        XCTAssertEqual(InteractionPolicy.staggerInterval, 0.1)
        XCTAssertEqual(
            InteractionPolicy.entranceDelay(for: 2, reducesMotion: false),
            0.2
        )
        XCTAssertEqual(
            InteractionPolicy.entranceDelay(for: 2, reducesMotion: true),
            0
        )
        XCTAssertEqual(
            InteractionPolicy.entranceOffset(hasAppeared: false, reducesMotion: false),
            8
        )
        XCTAssertEqual(
            InteractionPolicy.entranceOffset(hasAppeared: false, reducesMotion: true),
            0
        )
        XCTAssertEqual(
            InteractionPolicy.entranceOpacity(hasAppeared: false, reducesMotion: false),
            0
        )
        XCTAssertEqual(
            InteractionPolicy.entranceOpacity(hasAppeared: true, reducesMotion: false),
            1
        )
    }

    func testHighFrequencyHoverAndThemeChangesDoNotAnimate() {
        XCTAssertFalse(InteractionPolicy.animationForListHoverColor())
        XCTAssertFalse(InteractionPolicy.animationForColorSchemeChange())
    }
}

final class EmptyStateCopyTests: XCTestCase {
    func testMissingPageChromeOffersOpenSettingsAsTheNextAction() {
        XCTAssertEqual(
            EmptyPageChromePresentation.missingPage.actionTitle,
            "Open Settings"
        )
        XCTAssertEqual(
            EmptyPageChromePresentation.missingPage.title,
            "No Notion page is open"
        )
        XCTAssertTrue(
            EmptyPageChromePresentation.missingPage.description.contains("your")
        )
    }
}
