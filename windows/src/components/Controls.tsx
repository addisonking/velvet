import { useEffect, useRef, useState } from "react";
import type { TrackState } from "../types";
import { run, usePlaybackPosition } from "../hooks/useVelvet";
import { Icon, type IconName } from "../icons";
import { clamp, formatTime } from "../lib/util";

export function IconButton({
  icon,
  label,
  onClick,
  active = false,
  size = 18,
  disabled = false,
  className = "",
}: {
  icon: IconName;
  label: string;
  onClick: () => void;
  active?: boolean;
  size?: number;
  disabled?: boolean;
  className?: string;
}) {
  return (
    <button
      type="button"
      title={label}
      aria-label={label}
      aria-pressed={active}
      disabled={disabled}
      onClick={(e) => {
        e.stopPropagation();
        onClick();
      }}
      className={[
        "grid h-8 w-8 place-items-center rounded-md transition-colors duration-150",
        "disabled:opacity-30",
        active
          ? "bg-white/[0.14] text-white"
          : "text-white/66 hover:bg-white/[0.08] hover:text-white active:bg-white/[0.05]",
        className,
      ].join(" ")}
    >
      <Icon name={icon} size={size} />
    </button>
  );
}

/** Draggable progress bar with elapsed / remaining time. Seeks on release. */
export function Scrubber({
  track,
  inline = false,
  className = "",
}: {
  track: TrackState;
  /** Times sit left and right of the bar (macOS lock screen card). */
  inline?: boolean;
  className?: string;
}) {
  const position = usePlaybackPosition(track);
  const bar = useRef<HTMLDivElement>(null);
  const [drag, setDrag] = useState<number | null>(null);
  const [pending, setPending] = useState<number | null>(null);

  // Hold the seeked value until the backend confirms with a fresh track state.
  useEffect(() => setPending(null), [track]);
  useEffect(() => {
    if (pending === null) return;
    const id = window.setTimeout(() => setPending(null), 1500);
    return () => window.clearTimeout(id);
  }, [pending]);

  const duration = track.duration;
  const seekable = track.hasTrack && duration > 0;
  const shown = drag ?? pending ?? position;
  const pct = seekable ? clamp(shown / duration, 0, 1) * 100 : 0;

  const at = (clientX: number) => {
    const r = bar.current!.getBoundingClientRect();
    return clamp((clientX - r.left) / r.width, 0, 1) * duration;
  };

  const elapsed = seekable ? formatTime(shown) : "0:00";
  const remaining = seekable ? `-${formatTime(duration - shown)}` : "0:00";

  return (
    <div
      className={`w-full ${inline ? "flex items-center gap-2.5" : ""} ${className}`}
      onClick={(e) => e.stopPropagation()}
    >
      {inline && <span className="tabular w-9 shrink-0 text-[11px] font-medium text-white/70">{elapsed}</span>}
      <div
        ref={bar}
        className={`group relative flex h-4 flex-1 items-center ${seekable ? "" : "pointer-events-none"}`}
        onPointerDown={(e) => {
          if (!seekable) return;
          e.currentTarget.setPointerCapture(e.pointerId);
          setDrag(at(e.clientX));
        }}
        onPointerMove={(e) => {
          if (drag !== null) setDrag(at(e.clientX));
        }}
        onPointerUp={(e) => {
          if (drag === null) return;
          const s = at(e.clientX);
          setDrag(null);
          setPending(s);
          run("media_seek", { seconds: s });
        }}
        onPointerCancel={() => setDrag(null)}
      >
        <div className="relative h-1 w-full overflow-hidden rounded-full bg-white/[0.18] transition-[height] duration-150 group-hover:h-1.5">
          <div className="absolute inset-y-0 left-0 rounded-full bg-white/90" style={{ width: `${pct}%` }} />
        </div>
        <div
          className={`absolute top-1/2 h-3 w-3 -translate-x-1/2 -translate-y-1/2 rounded-full bg-white shadow-[0_1px_3px_rgba(0,0,0,0.5)] transition-opacity duration-150 ${drag !== null ? "opacity-100" : "opacity-0 group-hover:opacity-100"}`}
          style={{ left: `${pct}%` }}
        />
      </div>
      {inline ? (
        <span className="tabular w-9 shrink-0 text-right text-[11px] font-medium text-white/70">{remaining}</span>
      ) : (
        <div className="tabular mt-1 flex justify-between text-[11px] font-medium text-white/42">
          <span>{elapsed}</span>
          <span>{remaining}</span>
        </div>
      )}
    </div>
  );
}

/** Previous / Play-Pause / Next. */
export function Transport({
  track,
  scale = 1,
  className = "",
}: {
  track: TrackState;
  scale?: number;
  className?: string;
}) {
  const disabled = !track.hasTrack;
  const side = Math.round(22 * scale);
  const main = Math.round(30 * scale);
  const btn = (s: number) => ({ width: s + 18, height: s + 18 });
  const stop = (fn: () => void) => (e: React.MouseEvent) => {
    e.stopPropagation();
    fn();
  };
  return (
    <div className={`flex items-center justify-center gap-5 ${className}`}>
      <button
        type="button"
        aria-label="Previous"
        title="Previous"
        disabled={disabled}
        onClick={stop(() => run("media_previous"))}
        className="grid place-items-center rounded-full text-white/90 transition-[background-color,transform] duration-150 hover:bg-white/[0.08] active:scale-95 disabled:opacity-30"
        style={btn(side)}
      >
        <Icon name="prev" size={side} />
      </button>
      <button
        type="button"
        aria-label={track.isPlaying ? "Pause" : "Play"}
        title={track.isPlaying ? "Pause" : "Play"}
        disabled={disabled}
        onClick={stop(() => run("media_play_pause"))}
        className="grid place-items-center rounded-full text-white transition-[background-color,transform] duration-150 hover:bg-white/[0.12] active:scale-95 disabled:opacity-30"
        style={btn(main)}
      >
        <Icon name={track.isPlaying ? "pause" : "play"} size={main} />
      </button>
      <button
        type="button"
        aria-label="Next"
        title="Next"
        disabled={disabled}
        onClick={stop(() => run("media_next"))}
        className="grid place-items-center rounded-full text-white/90 transition-[background-color,transform] duration-150 hover:bg-white/[0.08] active:scale-95 disabled:opacity-30"
        style={btn(side)}
      >
        <Icon name="next" size={side} />
      </button>
    </div>
  );
}

/** Title + optional explicit badge, artist below. */
export function TrackTitle({
  track,
  titleClass = "text-[15px]",
  artistClass = "text-[13px]",
  className = "",
}: {
  track: TrackState;
  titleClass?: string;
  artistClass?: string;
  className?: string;
}) {
  return (
    <div className={`min-w-0 ${className}`}>
      <div className="flex min-w-0 items-center gap-1.5">
        <span className={`truncate font-semibold leading-tight text-white ${titleClass}`}>
          {track.title || "Unknown title"}
        </span>
        {track.isExplicit && <Icon name="explicit" size={14} className="text-white/50" />}
      </div>
      <div className={`mt-0.5 truncate leading-tight text-white/60 ${artistClass}`}>
        {track.artist || track.album || " "}
      </div>
    </div>
  );
}

export function Artwork({
  src,
  className = "",
  style,
  rounded = "rounded-xl",
}: {
  src: string | null;
  className?: string;
  style?: React.CSSProperties;
  rounded?: string;
}) {
  const [prev, setPrev] = useState<string | null>(null);
  const [curr, setCurr] = useState<string | null>(src);
  const [shown, setShown] = useState(true);
  const currRef = useRef<string | null>(src);

  useEffect(() => {
    if (src === currRef.current) return;
    const old = currRef.current;
    currRef.current = src;
    setPrev(old);
    setCurr(src);
    setShown(false);
    const raf = requestAnimationFrame(() => {
      requestAnimationFrame(() => setShown(true));
    });
    const timer = window.setTimeout(() => setPrev(null), 520);
    return () => {
      cancelAnimationFrame(raf);
      window.clearTimeout(timer);
    };
  }, [src]);

  return (
    <div className={`relative overflow-hidden bg-[#26262B] ${rounded} ${className}`} style={style}>
      {!prev && !curr && (
        <div className="absolute inset-0 grid place-items-center text-white/30">
          <Icon name="music" size={40} />
        </div>
      )}
      {prev && (
        <img
          src={prev}
          alt=""
          className="absolute inset-0 h-full w-full object-cover"
          draggable={false}
        />
      )}
      {curr && (
        <img
          src={curr}
          alt=""
          className="absolute inset-0 h-full w-full object-cover transition-opacity duration-500 ease-out"
          style={{ opacity: shown ? 1 : 0 }}
          draggable={false}
        />
      )}
      <div className={`pointer-events-none absolute inset-0 ${rounded} ring-1 ring-inset ring-white/10`} />
    </div>
  );
}
