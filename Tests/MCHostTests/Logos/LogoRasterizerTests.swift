import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct LogoRasterizerTests {
    func rasterize(_ data: Data) -> Result<RasterizedLogo, LogoError> {
        LogoRasterizer.rasterize(data)
    }

    // MARK: Accepted

    @Test func aSmallPNGIsKeptAtItsSizeAndNamedByItsHash() throws {
        let logo = try rasterize(LogoFixtures.png(width: 32, height: 16)).get()
        #expect(logo.width == 32 && logo.height == 16)
        #expect(LogoRasterizer.kind(of: logo.png) == .png)
        #expect(logo.hash == LogoRasterizer.hash(of: logo.png))
        #expect(logo.hash.count == 64)
        // The same picture gives the same logo, and another picture another.
        #expect(try rasterize(LogoFixtures.png(width: 32, height: 16)).get() == logo)
        #expect(try rasterize(LogoFixtures.png(width: 32, height: 16, seed: 2)).get().hash != logo.hash)
    }

    @Test func aLargePictureIsScaledDownTo256() throws {
        let logo = try rasterize(LogoFixtures.png(width: 1_024, height: 512)).get()
        #expect(logo.width == 256 && logo.height == 128)
        #expect(logo.png.count <= ProjectLogoLimits.maxPNGBytes)
    }

    @Test func aJPEGBecomesAPNG() throws {
        let logo = try rasterize(LogoFixtures.jpeg()).get()
        #expect(logo.width == 48 && logo.height == 24)
        #expect(LogoRasterizer.kind(of: logo.png) == .png)
    }

    @Test func anIconFileGivesItsLargestImage() throws {
        let icns = LogoFixtures.icns()
        #expect(LogoRasterizer.kind(of: icns) == .icns)
        let logo = try rasterize(icns).get()
        #expect(logo.width == 256 && logo.height == 256)
    }

    @Test func anSVGIsDrawnWithItsLongestSideAt256() throws {
        let logo = try rasterize(LogoFixtures.svg(width: 64, height: 32)).get()
        #expect(logo.width == 256 && logo.height == 128)
        let thumbnail = try LogoRasterizer.rasterize(LogoFixtures.svg(), maxPixels: 96, maxBytes: 48 << 10).get()
        #expect(thumbnail.width == 96 && thumbnail.height == 48)
    }

    @Test func anSVGIsToldByItsFirstElement() {
        let declared = Data("\u{FEFF}  <?xml version=\"1.0\"?>\n<!-- a logo -->\n<SVG xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)
        #expect(LogoRasterizer.kind(of: declared) == .svg)
        #expect(LogoRasterizer.kind(of: LogoFixtures.svg()) == .svg)
        #expect(LogoRasterizer.kind(of: Data("<html><svg/></html>".utf8)) == nil)
        #expect(LogoRasterizer.kind(of: Data("<?xml version=\"1.0\"".utf8)) == nil)
        #expect(LogoRasterizer.kind(of: Data("<!-- never closed <svg/>".utf8)) == nil)
        #expect(LogoRasterizer.kind(of: Data([0xFF, 0xFE, 0x00, 0x3C])) == nil)
    }

    @Test func referencesInsideTheFileAreAllowed() throws {
        let body = #"<defs><linearGradient id="g"><stop offset="0" stop-color="red"/></linearGradient></defs>"#
            + ##"<rect width="8" height="8" fill="url(#g)"/><use href="#g"/><use xlink:href='#g'/>"##
        #expect(LogoRasterizer.isSafe(svg: LogoFixtures.svg(body: body)))
        _ = try rasterize(LogoFixtures.svg(body: body)).get()
    }

    // MARK: Refused

    @Test func emptyOversizedAndNonImagesAreRefused() {
        #expect(rasterize(Data()) == .failure(.empty))
        #expect(rasterize(LogoFixtures.oversized()) == .failure(.tooLarge))
        #expect(rasterize(Data("just text, named logo.png".utf8)) == .failure(.notAnImage))
        #expect(rasterize(Data("GIF89a".utf8) + Data(count: 64)) == .failure(.notAnImage))
        #expect(rasterize(Data("%PDF-1.7\n".utf8)) == .failure(.notAnImage))
        #expect(rasterize(Data([0x00, 0x00, 0x01, 0x00, 0x01, 0x00])) == .failure(.notAnImage))
    }

    @Test func picturesThatDoNotDecodeAreRefused() {
        let png = LogoFixtures.png()
        #expect(rasterize(png.prefix(20)) == .failure(.undecodable))
        // PNG's first bytes on something else.
        #expect(rasterize(png.prefix(8) + Data(count: 200)) == .failure(.undecodable))
        #expect(rasterize(Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(count: 32)) == .failure(.undecodable))
        #expect(rasterize(Data("icns".utf8) + Data(count: 32)) == .failure(.undecodable))
        #expect(rasterize(Data("<svg xmlns='http://www.w3.org/2000/svg'><broken".utf8)) == .failure(.undecodable))
        // Sizes no logo has.
        #expect(rasterize(LogoFixtures.svg(width: 100_000, height: 10)) == .failure(.undecodable))
        #expect(rasterize(LogoFixtures.png(width: 9_000, height: 2)) == .failure(.undecodable))
    }

    @Test(arguments: [
        "<script>alert(1)</script>",
        "<foreignObject><p>hi</p></foreignObject>",
        #"<image href="data:image/png;base64,AAAA"/>"#,
        #"<use href="https://evil.example/x.svg#a"/>"#,
        #"<use xlink:href = 'file:///etc/passwd'/>"#,
        #"<rect fill="url(https://evil.example/p.svg#g)"/>"#,
        #"<rect style="fill:url( 'other.svg#g' )"/>"#,
        "<style>@import url(x.css);</style>",
        "<iframe/>",
    ])
    func anSVGThatReachesOutsideItselfIsRefused(body: String) {
        #expect(!LogoRasterizer.isSafe(svg: LogoFixtures.svg(body: body)))
        #expect(rasterize(LogoFixtures.svg(body: body)) == .failure(.unsafeSVG))
    }

    @Test func entitiesAndDoctypesAreRefused() {
        let bomb = Data("""
        <?xml version="1.0"?><!DOCTYPE svg [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;">]>
        <svg xmlns="http://www.w3.org/2000/svg"><text>&b;</text></svg>
        """.utf8)
        #expect(LogoRasterizer.kind(of: Data("<svg/>".utf8)) == .svg)
        let typed = Data(#"<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd"><svg/>"#.utf8)
        #expect(rasterize(typed) == .failure(.unsafeSVG))
        #expect(LogoRasterizer.kind(of: Data("<!DOCTYPE svg".utf8)) == nil)
        // Its entity declarations come before any element, so it is not even told as an SVG;
        // the screen refuses it too.
        #expect(rasterize(bomb) == .failure(.notAnImage))
        #expect(!LogoRasterizer.isSafe(svg: bomb))
    }

    @Test func aResultOverTheCallersBoundIsRefused() {
        #expect(LogoRasterizer.rasterize(LogoFixtures.png(), maxPixels: 256, maxBytes: 10) == .failure(.tooLarge))
    }

    @Test func everyRefusalSaysWhy() {
        let all: [LogoError] = [.empty, .tooLarge, .notAnImage, .unsafeSVG, .undecodable]
        #expect(Set(all.map(\.message)).count == all.count)
        #expect(all.allSatisfy { !$0.message.isEmpty })
    }

    // MARK: Stored logos

    @Test func aStoredLogoIsCheckedBeforeItIsShown() throws {
        let logo = try rasterize(LogoFixtures.png(width: 400, height: 200)).get()
        let image = try #require(LogoRasterizer.decodeStored(logo.png, maxPixels: 256, maxBytes: ProjectLogoLimits.maxPNGBytes))
        #expect(image.width == 256 && image.height == 128)
        // Larger than asked: scaled down, never shown in full.
        #expect(LogoRasterizer.decodeStored(logo.png, maxPixels: 96, maxBytes: ProjectLogoLimits.maxPNGBytes)?.width == 96)
        #expect(LogoRasterizer.decodeStored(logo.png, maxPixels: 256, maxBytes: 10) == nil)
        #expect(LogoRasterizer.decodeStored(LogoFixtures.jpeg(), maxPixels: 256, maxBytes: 1 << 20) == nil)
        #expect(LogoRasterizer.decodeStored(logo.png.prefix(30), maxPixels: 256, maxBytes: 1 << 20) == nil)
    }
}
