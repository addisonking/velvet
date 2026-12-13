import { useEffect, useRef, useState } from "react";
import { run, useEscape, useStageVisible, type VelvetState } from "../hooks/useVelvet";
import { AmbientBackdrop } from "../components/AmbientBackdrop";
import { Artwork, IconButton, Scrubber, TrackTitle, Transport } from "../components/Controls";
import { LyricsView } from "../components/LyricsView";
import { Waveform } from "../components/Waveform";
import { AudioPopover } from "../components/AudioPopover";
import type { TrackPalette } from "../types";
import { rgba } from "../lib/util";

const timeFmt = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" });
const dateFmt = new Intl.DateTimeFormat(undefined, { weekday: "short", month: "short", day: "numeric" });

const SPRING = "cubic-bezier(0.22, 1, 0.36, 1)";
const PLAYER_W = 342;
const PLAYER_H = 145;

function useNow(): Date {
  const [now, setNow] = useState(() => new Date());
  useEffect(() => {
    let id: number;
    const schedule = () => {
      id = window.setTimeout(() => {
        setNow(new Date());
        schedule();
      }, 1000 - (Date.now() % 1000) + 5);
    };
    schedule();
    return () => window.clearTimeout(id);
  }, []);
  return now;
}

function useViewport(): { w: number; h: number } {
  const [size, setSize] = useState(() => ({ w: window.innerWidth, h: window.innerHeight }));
  useEffect(() => {
    const on = () => setSize({ w: window.innerWidth, h: window.innerHeight });
    window.addEventListener("resize", on);
    return () => window.removeEventListener("resize", on);
  }, []);
  return size;
}

/** "10:42" without AM/PM. */
function clockText(d: Date): string {
  return timeFmt
    .formatToParts(d)
    .filter((p) => p.type !== "dayPeriod")
    .map((p) => p.value)
    .join("")
    .trim();
}

const stop = (e: React.SyntheticEvent) => e.stopPropagation();

export function LockScreenView({ state }: { state: VelvetState }) {
  const { track, lyrics, audio, prefs } = state;
  const stageVisible = useStageVisible("velvet:lock-stage", true);
  const now = useNow();
  const { w, h } = useViewport();
  const [showLyrics, setShowLyrics] = useState(false);
  const [showAudio, setShowAudio] = useState(false);

  useEscape(() => {
    if (showAudio) setShowAudio(false);
    else run("dismiss_lock_screen");
  });

  const has = track.hasTrack;
  const lyricsOn = showLyrics && has;

  // macOS Velvet lock screen geometry, measured on a 1512x949 display.
  const s = Math.min(w / 1512, h / 949);
  const art = Math.max(Math.min(Math.round(w * 0.255), Math.round(h * 0.4)), PLAYER_W);
  // the card is 342pt on a laptop; scale it with the screen so it keeps its proportion on big monitors
  const k = Math.max(1, s);
  const leftH = art + 22 * s + PLAYER_H * k;
  const colGap = w * 0.055;
  const lyricsW = w * 0.43;
  const totalW = art + colGap + lyricsW;
  const leftX = (w - totalW) / 2 + art / 2;
  const lyricsX = (w - totalW) / 2 + art + colGap + lyricsW / 2;
  const midY = h * 0.47;
  const artY = midY - leftH / 2 + art / 2;
  const playerX = lyricsOn ? leftX : w / 2;
  const playerY = lyricsOn ? midY + leftH / 2 - (PLAYER_H * k) / 2 : h * (680 / 949) + (PLAYER_H * k) / 2;

  return (
    <div
      className="relative h-full w-full overflow-hidden bg-black transition-opacity duration-350 ease-out"
      style={{ opacity: stageVisible ? 1 : 0 }}
      onClick={() => run("dismiss_lock_screen")}
    >
      <AmbientBackdrop
        artwork={has ? track.artworkDataUrl : null}
        palette={track.palette}
        animated={prefs.animatedArtwork && track.isPlaying && lyricsOn}
      />

      {/* full-bleed mirrored artwork, faded out while lyrics are up */}
      <div
        className="absolute inset-0 transition-opacity duration-500 ease-out"
        style={{ opacity: has && !lyricsOn ? 1 : 0 }}
      >
        {has && <MirroredArtwork src={track.artworkDataUrl} w={w} h={h} />}
        <div
          className="pointer-events-none absolute inset-0"
          style={{
            background:
              "linear-gradient(to bottom, rgba(0,0,0,0.10), transparent 18%, transparent 82%, rgba(0,0,0,0.18))",
          }}
        />
      </div>

      {/* clock */}
      <header
        className="pointer-events-none absolute inset-x-0 text-center transition-opacity duration-500 ease-out"
        style={{ top: h * (40 / 949), opacity: lyricsOn ? 0 : 1 }}
      >
        <div
          className="font-display font-semibold text-white/85"
          style={{ fontSize: Math.round(26 * s), textShadow: "0 1px 10px rgba(0,0,0,0.25)" }}
        >
          {dateFmt.format(now)}
        </div>
        <div
          className="tabular font-display font-semibold leading-none tracking-[-0.03em]"
          style={{
            fontSize: Math.round(156 * s),
            marginTop: 4 * s,
            color: "rgba(255,255,255,0.80)",
            textShadow: "0 1px 1px rgba(255,255,255,0.25), 0 6px 28px rgba(0,0,0,0.22)",
          }}
        >
          {clockText(now)}
        </div>
      </header>

      {/* lyrics layout: artwork card + synced lyrics */}
      {has && (
        <>
          <div
            onClick={stop}
            className="absolute"
            style={{
              left: leftX - art / 2,
              top: artY - art / 2,
              width: art,
              height: art,
              opacity: lyricsOn ? 1 : 0,
              transform: lyricsOn ? "scale(1)" : "scale(0.94)",
              pointerEvents: lyricsOn ? "auto" : "none",
              transition: `opacity 450ms ease, transform 550ms ${SPRING}`,
            }}
          >
            <Artwork
              src={track.artworkDataUrl}
              rounded="rounded-[18px]"
              className="h-full w-full shadow-[0_16px_64px_rgba(0,0,0,0.4),0_3px_12px_rgba(0,0,0,0.2)]"
              style={{ borderRadius: art * 0.052 }}
            />
          </div>
          <div
            onClick={stop}
            className="absolute"
            style={{
              left: lyricsX - lyricsW / 2,
              top: midY - (h * 0.72) / 2,
              width: lyricsW,
              height: h * 0.72,
              opacity: lyricsOn ? 1 : 0,
              transform: lyricsOn ? "translateX(0)" : "translateX(24px)",
              pointerEvents: lyricsOn ? "auto" : "none",
              transition: `opacity 450ms ease, transform 550ms ${SPRING}`,
            }}
          >
            {lyricsOn && <LyricsView track={track} lyrics={lyrics} size="large" fontSize={Math.round(34 * s)} />}
          </div>
        </>
      )}

      {/* player card */}
      {has && (
        <div
          className="absolute"
          onClick={stop}
          style={{
            left: playerX - PLAYER_W / 2,
            top: playerY - PLAYER_H / 2,
            width: PLAYER_W,
            height: PLAYER_H,
            transform: `scale(${k})`,
            transition: `left 550ms ${SPRING}, top 550ms ${SPRING}`,
          }}
        >
          <PlayerCard
            palette={track.palette}
            lyricsOn={lyricsOn}
            onLyrics={() => setShowLyrics((v) => !v)}
            onAudio={() => setShowAudio(true)}
            showAudio={showAudio}
            state={state}
          />
          <div
            className={`absolute inset-x-0 bottom-0 h-[320px] overflow-hidden rounded-[28px] ${showAudio ? "" : "pointer-events-none"}`}
          >
            <AudioPopover open={showAudio} onClose={() => setShowAudio(false)} audio={audio} scrim={false} />
          </div>
        </div>
      )}

      <div
        className="pointer-events-none absolute inset-x-0 text-center font-semibold text-white/78"
        style={{ top: h * (885 / 949) - 8 * k, fontSize: Math.round(12 * k), textShadow: "0 1px 4px rgba(0,0,0,0.45)" }}
      >
        Press Esc or click to dismiss
      </div>
    </div>
  );
}

function PlayerCard({
  palette,
  lyricsOn,
  onLyrics,
  onAudio,
  showAudio,
  state,
}: {
  palette: TrackPalette;
  lyricsOn: boolean;
  onLyrics: () => void;
  onAudio: () => void;
  showAudio: boolean;
  state: VelvetState;
}) {
  const { track, audio } = state;
  return (
    <div
      className="relative h-full w-full overflow-hidden rounded-[28px]"
      style={{
        background: `linear-gradient(180deg, rgba(255,255,255,0.10), rgba(255,255,255,0.02) 40%), ${rgba(palette.deep, 0.34)}`,
        backdropFilter: "blur(22px) saturate(1.6)",
        boxShadow: `inset 0 0 0 1px ${rgba(palette.light, 0.45)}, inset 0 1px 0 rgba(255,255,255,0.22), 0 18px 48px rgba(0,0,0,0.28)`,
      }}
    >
      <div className="absolute" style={{ left: 56, top: 22, width: 230 }}>
        <TrackTitle track={track} className="text-center [&>div]:justify-center" />
      </div>
      <div className="absolute" style={{ left: 295, top: 20 }}>
        <Waveform playing={track.isPlaying} height={16} />
      </div>
      <div className="absolute" style={{ left: 24.5, top: 64, width: 294 }}>
        <Scrubber track={track} inline />
      </div>
      <div
        className="absolute grid items-center"
        style={{ left: 1, top: 87, width: 340, height: 44, gridTemplateColumns: "68px 1fr 68px" }}
      >
        <IconButton
          icon={lyricsOn ? "lyricsFill" : "lyrics"}
          label={lyricsOn ? "Hide lyrics" : "Show lyrics"}
          active={lyricsOn}
          onClick={onLyrics}
          className="justify-self-center"
        />
        <Transport track={track} />
        <IconButton
          icon={audio.muted ? "speakerMute" : "volumeHigh"}
          label="Sound output"
          active={showAudio}
          onClick={onAudio}
          className="justify-self-center"
        />
      </div>
    </div>
  );
}

/**
 * The macOS lock screen composition: cover fit to 104% of the screen height in the middle,
 * mirrored copies on both sides, and a blur that ramps in over 18% of the width toward the
 * mirror seams. CSS can't vary blur per pixel, so it stacks a half and a full blur layer behind
 * horizontal masks.
 */
function MirroredArtwork({ src, w, h }: { src: string | null; w: number; h: number }) {
  const [layers, setLayers] = useState<{ src: string; id: number }[]>(() => (src ? [{ src, id: 0 }] : []));
  const idRef = useRef(0);

  useEffect(() => {
    if (!src || layers[layers.length - 1]?.src === src) return;
    const id = ++idRef.current;
    setLayers((l) => [...l.slice(-1), { src, id }]);
    const t = window.setTimeout(() => setLayers((l) => l.filter((x) => x.id === id)), 700);
    return () => window.clearTimeout(t);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [src]);

  const radius = h * 0.016;
  const pad = Math.ceil(radius * 3);
  const side = Math.round(h * 1.04);
  const wing = Math.max(0, (w - side) / 2);
  const edge = wing / w;
  const inner = edge + 0.18;

  const ramp = (x: number) => {
    const f = Math.min(x, 1 - x);
    const t = Math.min(Math.max((inner - f) / Math.max(inner - edge, 0.001), 0), 1);
    return Math.pow(t * t * t * (t * (t * 6 - 15) + 10), 1.7);
  };
  const mask = (pick: (m: number) => number) => {
    const stops: string[] = [];
    const N = 48;
    for (let i = 0; i <= N; i++) {
      const x = i / N;
      const a = pick(ramp(x)).toFixed(3);
      stops.push(`rgba(0,0,0,${a}) ${(pad + x * w).toFixed(1)}px`);
    }
    return `linear-gradient(90deg, ${stops.join(", ")})`;
  };
  const halfMask = mask((m) => Math.min(1, m * 2));
  const fullMask = mask((m) => Math.max(0, m * 2 - 1));

  const strip = (img: string, blur: number, maskImage?: string) => (
    <div
      className="absolute"
      style={{
        left: -pad,
        top: -pad,
        width: w + pad * 2,
        height: h + pad * 2,
        filter: blur > 0 ? `blur(${blur.toFixed(1)}px)` : undefined,
        maskImage,
        WebkitMaskImage: maskImage,
      }}
    >
      {[-1, 0, 1].map((k) => (
        <img
          key={k}
          src={img}
          alt=""
          draggable={false}
          className="absolute max-w-none object-cover"
          style={{
            width: side,
            height: side,
            left: pad + (w - side) / 2 + k * side,
            top: pad + (h - side) / 2,
            transform: k === 0 ? undefined : "scaleX(-1)",
          }}
        />
      ))}
    </div>
  );

  return (
    <div className="absolute inset-0 overflow-hidden">
      {layers.map((l, i) => (
        <div
          key={l.id}
          className="absolute inset-0 animate-[fade-in_450ms_ease-out_both]"
          style={{ animationName: i === 0 && layers.length === 1 && l.id === 0 ? "none" : undefined }}
        >
          {strip(l.src, 0)}
          {strip(l.src, radius * 0.5, halfMask)}
          {strip(l.src, radius, fullMask)}
          <div className="absolute inset-0 bg-black/[0.06]" />
        </div>
      ))}
    </div>
  );
}
