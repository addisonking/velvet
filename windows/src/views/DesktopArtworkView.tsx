import { useState } from "react";
import { run, useStageVisible, type VelvetState } from "../hooks/useVelvet";
import { Artwork, IconButton, Scrubber, TrackTitle, Transport } from "../components/Controls";
import { LyricsView } from "../components/LyricsView";
import { AudioPopover } from "../components/AudioPopover";
import { Waveform } from "../components/Waveform";

// macOS Velvet: art = min(screen width * 0.338, 600pt), lyrics column 0.92x art, gap 0.095x art.
const ART = "min(76vh, 600px)";
const RADIUS = `calc(${ART} * 0.049)`;
const GAP = `calc(${ART} * 0.095)`;
const LYRICS_W = `calc(${ART} * 0.92)`;

export function DesktopArtworkView({ state }: { state: VelvetState }) {
  const { track, lyrics, audio, prefs } = state;
  const stageVisible = useStageVisible("velvet:desktop-stage", true);
  const [hover, setHover] = useState(false);
  const [showAudio, setShowAudio] = useState(false);

  if (!track.hasTrack) return null;

  const lyricsOn = prefs.desktopLyrics;
  const controls = hover || showAudio;

  return (
    <div
      className="flex h-full w-full items-center justify-center bg-transparent px-8 transition-[opacity,transform] duration-500 ease-[cubic-bezier(0.22,1,0.36,1)]"
      style={{
        opacity: stageVisible ? 1 : 0,
        transform: stageVisible ? "scale(1)" : "scale(0.96)",
      }}
    >
      <div
        className="relative shrink-0 transition-transform duration-300 ease-out"
        style={{
          width: ART,
          height: ART,
          transform: controls ? "scale(1.012)" : "scale(1)",
        }}
        onMouseEnter={() => setHover(true)}
        onMouseLeave={() => setHover(false)}
      >
        <div
          className="absolute inset-0 overflow-hidden shadow-[0_38px_90px_rgba(0,0,0,0.62),0_10px_28px_rgba(0,0,0,0.36)]"
          style={{ borderRadius: RADIUS }}
        >
          <Artwork src={track.artworkDataUrl} rounded="" className="h-full w-full" />

          {/* subtle top-lit glass rim */}
          <div
            className="pointer-events-none absolute inset-0"
            style={{
              borderRadius: RADIUS,
              boxShadow: "inset 0 1px 0 rgba(255,255,255,0.22), inset 0 0 0 1px rgba(255,255,255,0.09)",
            }}
          />

          {/* soft bottom scrim behind floating player pill on hover */}
          <div
            className={`pointer-events-none absolute inset-x-0 bottom-0 h-52 transition-opacity duration-250 ${controls ? "opacity-100" : "opacity-0"}`}
            style={{
              background:
                "linear-gradient(to top, rgba(0,0,0,0.42) 0%, rgba(0,0,0,0.16) 55%, transparent 100%)",
            }}
          />

          {/* frosted floating player card */}
          <div
            className={`absolute inset-x-4 bottom-4 rounded-2xl border border-white/[0.14] bg-[#101014]/78 px-4 py-3.5 shadow-[0_14px_36px_rgba(0,0,0,0.48)] backdrop-blur-2xl transition-all duration-250 ease-out ${
              controls
                ? "translate-y-0 opacity-100"
                : "pointer-events-none translate-y-2 opacity-0"
            }`}
          >
            <div className="flex items-center justify-between gap-3">
              <TrackTitle track={track} />
              <Waveform playing={track.isPlaying} />
            </div>
            <Scrubber track={track} className="mt-2.5" />
            <div className="mt-1 grid grid-cols-[40px_1fr_40px] items-center">
              <IconButton
                icon={lyricsOn ? "lyricsFill" : "lyrics"}
                label={lyricsOn ? "Hide lyrics" : "Show lyrics"}
                active={lyricsOn}
                onClick={() => run("prefs_update", { patch: { desktopLyrics: !lyricsOn } })}
              />
              <Transport track={track} />
              <IconButton
                icon={audio.muted ? "speakerMute" : "volumeHigh"}
                label="Sound output"
                active={showAudio}
                onClick={() => setShowAudio(true)}
                className="justify-self-end"
              />
            </div>
          </div>

          <AudioPopover open={showAudio} onClose={() => setShowAudio(false)} audio={audio} />
        </div>
      </div>

      {/* synced lyrics column */}
      <div
        className="shrink-0 overflow-hidden transition-[width,margin,opacity] duration-500 ease-[cubic-bezier(0.2,0.8,0.2,1)]"
        style={{
          width: lyricsOn ? LYRICS_W : 0,
          marginLeft: lyricsOn ? GAP : 0,
          opacity: lyricsOn ? 1 : 0,
          height: ART,
        }}
      >
        <div className="h-full" style={{ width: LYRICS_W }}>
          {lyricsOn && <LyricsView track={track} lyrics={lyrics} size="large" />}
        </div>
      </div>
    </div>
  );
}
