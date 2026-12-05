import SwiftUI
import Testing
@testable import MCUI

/// The brand mark: a monochrome cyber-octopus that replaces the "scope" symbol beside the
/// app's name (sidebar, connection screen, Settings).
@MainActor
@Suite(.snapshots(record: .missing))
struct BrandMarkTests {
    let square = CGRect(x: 0, y: 0, width: 100, height: 100)

    @Test func theHeadSitsInTheTopHalfWithTwoEyeHoles() {
        let head = BrandMark.Head().path(in: square)
        let bounds = head.boundingRect
        #expect(bounds.minY >= 0 && bounds.maxY <= 60)
        #expect(bounds.minX >= 10 && bounds.maxX <= 90)
        // The eyes are holes: the even-odd fill leaves them empty.
        #expect(!head.contains(BrandMark.Head.eyes[0], eoFill: true))
        #expect(!head.contains(BrandMark.Head.eyes[1], eoFill: true))
        #expect(head.contains(CGPoint(x: 50, y: 20), eoFill: true))
    }

    @Test func theTracesHangBelowTheHeadWithinTheFrame() {
        let traces = BrandMark.Traces().path(in: square)
        let bounds = traces.boundingRect
        #expect(bounds.minY >= 45)
        #expect(bounds.maxY <= 100 && bounds.minX >= 0 && bounds.maxX <= 100)
        #expect(traces.contains(CGPoint(x: 41, y: 80)))
    }

    @Test func theMarkInBothAppearances() {
        let view = HStack(spacing: 16) {
            BrandMark().frame(width: 15, height: 15)
            BrandMark().frame(width: 32, height: 32)
            BrandMark().frame(width: 64, height: 64)
        }
        .foregroundStyle(Palette.accent)
        .padding(12)
        .background(Palette.canvas)
        assertAppearances(of: view, size: CGSize(width: 180, height: 90), named: "brand-mark")
    }
}
