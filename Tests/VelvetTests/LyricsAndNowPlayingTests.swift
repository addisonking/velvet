import AppKit
import Foundation
import Testing
@testable import Velvet

struct LRCParserTests {
    @Test func stripsEndTagsAndDropsEmptyEndLines() {
        let lrc = """
        [02:34.78](Now I'm with you, with you now)
        [02:37.07][end:02:39.046] (I can't forget you, get you now)
        [02:39.10][end:02:40.289]
        """

        let lines = LRC.parse(lrc)
        #expect(lines.count == 2)
        #expect(lines[0].text == "(Now I'm with you, with you now)")
        #expect(lines[1].text == "(I can't forget you, get you now)")
        #expect(abs(lines[1].start - 157.07) < 0.001)
        #expect(abs(lines[1].end - 159.046) < 0.001)
    }
}

@MainActor
struct NowPlayingHeldTrackTests {
    @Test func clearsHeldTrackPastDuration() {
        let np = NowPlaying()
        let prevMusicOnly = Prefs.shared.musicOnly
        Prefs.shared.musicOnly = true
        defer { Prefs.shared.musicOnly = prevMusicOnly }

        // settled playing music track near the end
        let now = Date().timeIntervalSince1970
        np.apply(BridgeMessage(
            info: [
                "type": "info",
                "Title": "Luxury",
                "Artist": "Azealia Banks",
                "Album": "Broke with Expensive Taste",
                "Duration": 169.0,
                "ElapsedTime": 160.0,
                "Timestamp": now,
                "PlaybackRate": 1.0,
                "playing": true,
            ],
            artwork: nil, artworkLength: 0, artworkHash: 0
        ))
        #expect(np.title == "Luxury")
        #expect(np.isSettled)

        // filtered video steals MediaRemote while Luxury is still within duration -> held
        let videoMsg = BridgeMessage(
            info: [
                "type": "info",
                "Title": "random clip on x",
                "Artist": "someone",
                "MediaType": "video",
                "playing": true,
            ],
            artwork: nil, artworkLength: 0, artworkHash: 0
        )
        np.apply(videoMsg)
        #expect(np.title == "Luxury")

        // once Luxury's clock is past duration + grace, filtered video no longer keeps it pinned
        np.timestamp = Date(timeIntervalSinceNow: -20)
        np.apply(videoMsg)
        #expect(!np.hasTrack)
    }

    private func makeDecoded(width: Int) -> DecodedArtwork {
        let ctx = CGContext(
            data: nil, width: width, height: width, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return DecodedArtwork(cgImage: ctx.makeImage()!)
    }

    @Test func replacesStaleCoverWhenNewAlbumInitiallyReportsArtworkSame() {
        let np = NowPlaying()
        let oldArt = makeDecoded(width: 800)
        let newArt = makeDecoded(width: 544)

        // track 1 with 800px artwork
        np.apply(BridgeMessage(
            info: [
                "type": "info",
                "Title": "Now or Never",
                "Artist": "Big L",
                "Album": "The Big Picture",
                "ArtworkDataWidth": 800.0,
                "ArtworkDataHeight": 800.0,
                "playing": true,
            ],
            artwork: oldArt, artworkLength: 1000, artworkHash: 111
        ))
        #expect(np.sourceArtwork === oldArt.image)

        // track 2 from a different album arrives before browser swaps artwork bytes (ArtworkSame: true)
        np.apply(BridgeMessage(
            info: [
                "type": "info",
                "Title": "Mind Playin' Tricks",
                "Artist": "Geto Boys & Scarface",
                "Album": "Best of Geto Boys & Scarface",
                "ArtworkSame": true,
                "playing": true,
            ],
            artwork: nil, artworkLength: 0, artworkHash: 0
        ))

        // an intermediate tick before new cover finishes downloading also reports ArtworkSame: true
        np.apply(BridgeMessage(
            info: [
                "type": "info",
                "Title": "Mind Playin' Tricks",
                "Artist": "Geto Boys & Scarface",
                "Album": "Best of Geto Boys & Scarface",
                "ArtworkSame": true,
                "ElapsedTime": 1.0,
                "playing": true,
            ],
            artwork: nil, artworkLength: 0, artworkHash: 0
        ))

        // track 2's actual (smaller, 544px) cover arrives -> must replace old 800px cover
        np.apply(BridgeMessage(
            info: [
                "type": "info",
                "Title": "Mind Playin' Tricks",
                "Artist": "Geto Boys & Scarface",
                "Album": "Best of Geto Boys & Scarface",
                "ArtworkDataWidth": 544.0,
                "ArtworkDataHeight": 544.0,
                "playing": true,
            ],
            artwork: newArt, artworkLength: 500, artworkHash: 222
        ))
        #expect(np.sourceArtwork === newArt.image)
    }
}
