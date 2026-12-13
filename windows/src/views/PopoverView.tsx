import { useState } from "react";
import { run, useEscape, useWindowShown, type VelvetState } from "../hooks/useVelvet";
import { Icon } from "../icons";
import { rgba } from "../lib/util";
import { Artwork, IconButton, Scrubber, TrackTitle, Transport } from "../components/Controls";
import { LyricsView } from "../components/LyricsView";
import { Waveform } from "../components/Waveform";
import { AudioPopover } from "../components/AudioPopover";

export function PopoverView({ state }: { state: VelvetState }) {
  const { track, lyrics, audio } = state;
  const showSeq = useWindowShown("popover");
  const [showLyrics, setShowLyrics] = useState(false);
  const [showAudio, setShowAudio] = useState(false);

  useEscape(() => {
    if (showAudio) setShowAudio(false);
    else run("hide_popups");
  });

  const lyricsOn = showLyrics && track.hasTrack;

  return (
    <div
      key={showSeq}
      className="popup-in relative flex h-full w-full flex-col overflow-hidden px-6 pb-3 pt-5"
      style={{
        background: track.hasTrack
          ? `linear-gradient(180deg, ${rgba(track.palette.tint, 0.28)} 0%, #161618 58%)`
          : "#161618",
        transition: "background 400ms ease",
      }}
    >
      {/* hero: artwork / lyrics */}
      <div
        className="relative shrink-0 self-center"
        style={{ height: "min(292px, calc(100vh - 218px))", aspectRatio: "1 / 1" }}
      >
        {track.hasTrack ? (
          <>
            <div
              className={`absolute inset-0 transition-opacity duration-300 ${lyricsOn ? "opacity-0" : "opacity-100"}`}
            >
              <Artwork src={track.artworkDataUrl} className="h-full w-full shadow-[0_10px_30px_rgba(0,0,0,0.45)]" />
            </div>
            <div
              className={`absolute inset-0 overflow-hidden rounded-xl transition-opacity duration-300 ${lyricsOn ? "opacity-100" : "pointer-events-none opacity-0"}`}
            >
              {track.artworkDataUrl && (
                <img
                  src={track.artworkDataUrl}
                  alt=""
                  className="absolute inset-[-20%] h-[140%] w-[140%] max-w-none object-cover"
                  style={{ filter: "blur(36px) saturate(1.3) brightness(0.38)" }}
                />
              )}
              <div className="absolute inset-0 bg-black/25" />
              <div className="pointer-events-none absolute inset-0 rounded-xl ring-1 ring-inset ring-white/10" />
              {lyricsOn && <LyricsView track={track} lyrics={lyrics} size="compact" className="relative" />}
            </div>
          </>
        ) : (
          <div className="absolute inset-0 flex flex-col items-center justify-center rounded-xl bg-[#1F1F23] px-8 text-center ring-1 ring-inset ring-white/[0.07]">
            <div className="grid h-14 w-14 place-items-center rounded-2xl bg-white/[0.06] text-white/50">
              <Icon name="music" size={28} />
            </div>
            <div className="mt-4 text-[15px] font-semibold text-white">Nothing playing</div>
            <div className="mt-1 text-[12px] leading-snug text-white/50">
              Play music in Spotify, Apple Music, or YouTube Music
            </div>
          </div>
        )}
      </div>

      {/* title + waveform */}
      <div className="mt-4 flex h-[38px] shrink-0 items-center gap-3">
        {track.hasTrack ? (
          <>
            <TrackTitle track={track} className="flex-1" />
            <Waveform playing={track.isPlaying} />
          </>
        ) : (
          <div className="flex-1 text-[13px] text-white/42">Not playing</div>
        )}
      </div>

      <Scrubber track={track} className="mt-2.5 shrink-0" />

      <Transport track={track} className="mt-0.5 shrink-0" />

      {/* utility row */}
      <div className="mt-auto grid shrink-0 grid-cols-[72px_1fr_72px] items-center pt-1">
        <div className="flex items-center gap-1">
          <IconButton
            icon={lyricsOn ? "lyricsFill" : "lyrics"}
            label={lyricsOn ? "Hide lyrics" : "Show lyrics"}
            active={lyricsOn}
            disabled={!track.hasTrack}
            onClick={() => setShowLyrics((v) => !v)}
          />
          <IconButton
            icon={audio.muted ? "speakerMute" : "volumeHigh"}
            label="Sound output"
            active={showAudio}
            onClick={() => setShowAudio(true)}
          />
        </div>
        <div className="flex min-w-0 justify-center">
          {track.appName && (
            <span className="max-w-full truncate rounded-full bg-white/[0.07] px-2.5 py-[3px] text-[11px] font-medium text-white/60">
              {track.appName}
            </span>
          )}
        </div>
        <div className="flex justify-end">
          <IconButton icon="settings" label="Settings" onClick={() => run("open_settings")} />
        </div>
      </div>

      <AudioPopover open={showAudio} onClose={() => setShowAudio(false)} audio={audio} />
    </div>
  );
}
