import { useEffect, useMemo, useRef, useState } from "react";
import type { LyricLine, LyricsState, TrackState } from "../types";
import { run, usePlaybackPosition } from "../hooks/useVelvet";
import { clamp } from "../lib/util";

interface Props {
  track: TrackState;
  lyrics: LyricsState;
  size?: "compact" | "large";
  /** Overrides the large size's 34px, e.g. scaled to the screen on the lock screen. */
  fontSize?: number;
  className?: string;
}

const LEAD = 0.12;
const FADE =
  "linear-gradient(to bottom, transparent 0%, #000 12%, #000 82%, transparent 100%)";

function activeIndex(lines: LyricLine[], t: number): number {
  let lo = 0;
  let hi = lines.length - 1;
  let idx = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (lines[mid].start <= t) {
      idx = mid;
      lo = mid + 1;
    } else hi = mid - 1;
  }
  return idx;
}

function smoothstep(x: number): number {
  return x * x * (3 - 2 * x);
}

/** Quintic ease-out matching macOS Velvet's 650ms spring-like lyric scroll. */
function easeOutQuint(t: number): number {
  return 1 - Math.pow(1 - t, 5);
}

export function LyricsView({ track, lyrics, size = "compact", fontSize, className = "" }: Props) {
  const position = usePlaybackPosition(track, 60);
  const scroller = useRef<HTMLDivElement>(null);
  const lineRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const scrollAnimRef = useRef<number>(0);
  const firstScrollRef = useRef<boolean>(true);
  const lastTrackKeyRef = useRef<string>("");
  const [boxH, setBoxH] = useState(0);
  const [hoveredIdx, setHoveredIdx] = useState<number | null>(null);

  const matches = lyrics.trackKey === track.trackKey || !lyrics.trackKey;
  const lines = matches && lyrics.status === "ready" ? lyrics.lines : [];
  const hasLines = track.hasTrack && lines.length > 0;

  useEffect(() => {
    if (track.trackKey !== lastTrackKeyRef.current) {
      lastTrackKeyRef.current = track.trackKey;
      firstScrollRef.current = true;
    }
  }, [track.trackKey]);

  useEffect(() => {
    const box = scroller.current;
    if (!box) return;
    setBoxH(box.clientHeight);
    const ro = new ResizeObserver(() => setBoxH(box.clientHeight));
    ro.observe(box);
    return () => ro.disconnect();
  }, [hasLines]);

  const t = position + LEAD;
  const active = useMemo(() => activeIndex(lines, t), [lines, t]);

  // Smooth 620ms quintic ease-out scroll anchoring the active line at ~32% from top.
  useEffect(() => {
    const box = scroller.current;
    const el = lineRefs.current[Math.max(0, active)];
    if (!box || !el || boxH <= 0) return;

    const target = Math.max(0, el.offsetTop - boxH * 0.32);
    if (scrollAnimRef.current) {
      cancelAnimationFrame(scrollAnimRef.current);
      scrollAnimRef.current = 0;
    }

    if (firstScrollRef.current) {
      firstScrollRef.current = false;
      box.scrollTop = target;
      return;
    }

    const from = box.scrollTop;
    const delta = target - from;
    if (Math.abs(delta) < 0.5) return;

    const duration = 620;
    const startTime = performance.now();
    const step = (now: number) => {
      const p = clamp((now - startTime) / duration, 0, 1);
      box.scrollTop = from + delta * easeOutQuint(p);
      if (p < 1) {
        scrollAnimRef.current = requestAnimationFrame(step);
      } else {
        scrollAnimRef.current = 0;
      }
    };
    scrollAnimRef.current = requestAnimationFrame(step);
    return () => {
      if (scrollAnimRef.current) {
        cancelAnimationFrame(scrollAnimRef.current);
        scrollAnimRef.current = 0;
      }
    };
  }, [active, lines, boxH]);

  const large = size === "large";
  const stateText = large ? "text-[21px]" : "text-[15px]";

  if (!track.hasTrack) {
    return <Message className={`${className} ${stateText}`}>Nothing playing</Message>;
  }
  if (!matches || lyrics.status === "loading" || lyrics.status === "idle") {
    return (
      <Message className={`${className} ${stateText}`}>
        <span className="animate-pulse">Loading lyrics…</span>
      </Message>
    );
  }
  if (lines.length === 0) {
    return <Message className={`${className} ${stateText}`}>No synced lyrics available</Message>;
  }

  return (
    <div
      ref={scroller}
      className={`no-scrollbar relative h-full overflow-y-auto ${className}`}
      style={{ maskImage: FADE, WebkitMaskImage: FADE }}
    >
      <div
        className={large ? "flex flex-col gap-6 px-1" : "flex flex-col gap-3 px-5"}
        style={{
          paddingTop: Math.max(120, boxH * 0.32),
          paddingBottom: Math.max(240, boxH * 0.68),
          ...(fontSize ? { fontSize, rowGap: Math.round(fontSize * 0.7) } : {}),
        }}
      >
        {lines.map((line, i) => {
          const distance = i - active;
          const isActive = distance === 0;
          const isHovered = hoveredIdx === i;
          const blank = !line.text.trim();
          const blurPx = isActive || isHovered ? 0 : Math.min(Math.abs(distance), 5) * (large ? 0.95 : 0.45);
          const opacity = isActive ? 1 : isHovered ? 0.78 : distance < 0 ? 0.28 : 0.36;
          const delayMs = isActive || isHovered ? 0 : Math.max(0, Math.min(distance, 6)) * 28;

          return (
            <button
              key={i}
              ref={(el) => {
                lineRefs.current[i] = el;
              }}
              type="button"
              onMouseEnter={() => setHoveredIdx(i)}
              onMouseLeave={() => setHoveredIdx((prev) => (prev === i ? null : prev))}
              onClick={() => run("media_seek", { seconds: line.start })}
              className={[
                "font-lyrics block w-full cursor-pointer text-left font-bold tracking-[-0.02em] origin-left",
                fontSize ? "leading-[1.16]" : large ? "text-[34px] leading-[1.16]" : "text-[18px] leading-[1.24]",
              ].join(" ")}
              style={{
                opacity,
                transform: isActive ? "scale(1)" : "scale(0.97)",
                filter:
                  blurPx > 0.01
                    ? `blur(${blurPx.toFixed(2)}px)`
                    : large
                      ? "drop-shadow(0 2px 12px rgba(0,0,0,0.32))"
                      : "none",
                transition: `opacity 520ms ease ${delayMs}ms, transform 580ms cubic-bezier(0.22, 1, 0.36, 1) ${delayMs}ms, filter 520ms ease ${delayMs}ms`,
              }}
            >
              {blank ? (
                <span className="tracking-[0.3em] opacity-70">• • •</span>
              ) : isActive ? (
                <ActiveLine line={line} t={t} large={large} />
              ) : (
                line.text
              )}
            </button>
          );
        })}
      </div>
    </div>
  );
}

function ActiveLine({ line, t, large }: { line: LyricLine; t: number; large: boolean }) {
  if (!line.words.length) return <span className="text-white">{line.text}</span>;
  const liftMax = large ? 1.8 : 0.9;

  return (
    <>
      {line.words.map((w, i) => {
        const span = Math.max(0.06, w.end - w.start);
        const p = clamp((t - w.start) / span, 0, 1);
        const lift = liftMax * smoothstep(p);
        const glow = p > 0 && p < 1 ? 0.38 * 4 * p * (1 - p) : 0;
        const suffix = i < line.words.length - 1 && !/\s$/.test(w.text) ? " " : "";

        // Soft 26% feathered sweep matching macOS Velvet's soft gradient mask (no harsh razor cutoff).
        const feather = 26;
        const edge = p * (100 + feather) - feather;
        const p0 = clamp(edge, 0, 100).toFixed(1);
        const p1 = clamp(edge + feather, 0, 100).toFixed(1);

        return (
          <span
            key={i}
            className="inline-block whitespace-pre-wrap"
            style={{
              transform: lift > 0.02 ? `translate3d(0, ${(-lift).toFixed(2)}px, 0)` : undefined,
              backgroundImage:
                p <= 0
                  ? undefined
                  : p >= 1
                    ? undefined
                    : `linear-gradient(90deg, #ffffff ${p0}%, rgba(255,255,255,0.36) ${p1}%)`,
              WebkitBackgroundClip: p > 0 && p < 1 ? "text" : undefined,
              backgroundClip: p > 0 && p < 1 ? "text" : undefined,
              color: p <= 0 ? "rgba(255,255,255,0.36)" : p >= 1 ? "#ffffff" : "transparent",
              filter: glow > 0.02 ? `drop-shadow(0 0 8px rgba(255,255,255,${glow.toFixed(2)}))` : undefined,
            }}
          >
            {w.text}
            {suffix}
          </span>
        );
      })}
    </>
  );
}

function Message({ children, className = "" }: { children: React.ReactNode; className?: string }) {
  return (
    <div
      className={`font-lyrics flex h-full items-center justify-center px-6 text-center font-bold tracking-[-0.015em] text-white/45 ${className}`}
    >
      {children}
    </div>
  );
}
