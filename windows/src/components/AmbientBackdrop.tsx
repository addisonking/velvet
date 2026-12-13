import { useEffect, useRef, useState } from "react";
import type { TrackPalette } from "../types";
import { rgba } from "../lib/util";

interface Props {
  artwork: string | null;
  palette: TrackPalette;
  animated?: boolean;
  /** Extra darkening over everything, 0..1. */
  dim?: number;
  className?: string;
}

const NOISE_SVG =
  "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='160' height='160'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='0.85' numOctaves='3' stitchTiles='stitch'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)' opacity='1'/%3E%3C/svg%3E";

/**
 * Pre-blurs the album artwork once onto a tiny offscreen canvas so animating
 * the full-screen 1440p/4K backdrop uses GPU bilinear scaling (~1% GPU) instead
 * of re-running a 92px Gaussian blur every frame.
 */
function usePreblurredArtwork(artwork: string | null): string | null {
  const [blurred, setBlurred] = useState<string | null>(null);

  useEffect(() => {
    if (!artwork) {
      setBlurred(null);
      return;
    }
    let cancelled = false;
    const img = new Image();
    img.onload = () => {
      if (cancelled) return;
      try {
        const w = 160;
        const h = 160;
        const pad = 28;
        const canvas = document.createElement("canvas");
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext("2d");
        if (!ctx) return;
        ctx.filter = "blur(18px) saturate(1.85) brightness(0.58) contrast(1.06)";
        ctx.drawImage(img, -pad, -pad, w + pad * 2, h + pad * 2);
        ctx.filter = "none";
        const url = canvas.toDataURL("image/jpeg", 0.88);
        if (!cancelled) setBlurred(url);
      } catch {
        if (!cancelled) setBlurred(null);
      }
    };
    img.src = artwork;
    return () => {
      cancelled = true;
    };
  }, [artwork]);

  return blurred;
}

export function AmbientBackdrop({ artwork, palette, animated = true, dim = 0, className = "" }: Props) {
  const preblurred = usePreblurredArtwork(artwork);

  // Smooth 900ms crossfade whenever artwork changes (prev stays underneath while curr fades 0 -> 1).
  const [prevUrl, setPrevUrl] = useState<string | null>(null);
  const [currUrl, setCurrUrl] = useState<string | null>(null);
  const [currShown, setCurrShown] = useState(true);
  const currRef = useRef<string | null>(null);

  useEffect(() => {
    if (preblurred === currRef.current) return;
    const old = currRef.current;
    currRef.current = preblurred;
    setPrevUrl(old);
    setCurrUrl(preblurred);
    setCurrShown(false);
    const raf = requestAnimationFrame(() => {
      requestAnimationFrame(() => setCurrShown(true));
    });
    const timer = window.setTimeout(() => setPrevUrl(null), 950);
    return () => {
      cancelAnimationFrame(raf);
      window.clearTimeout(timer);
    };
  }, [preblurred]);

  // Keep `.drift-*` classes permanently attached and ONLY toggle animationPlayState.
  // Removing the class snaps transforms back to identity and causes a visible jolt on pause/play!
  const playState: React.CSSProperties["animationPlayState"] = animated ? "running" : "paused";

  return (
    <div
      className={`pointer-events-none absolute inset-0 overflow-hidden transition-[background-color] duration-900 ease-out ${className}`}
      style={{
        backgroundColor: artwork ? palette.deep || "#0B0C10" : "#0B0C10",
        backgroundImage: artwork
          ? undefined
          : "radial-gradient(120% 90% at 50% 0%, #1B1D24 0%, #101116 55%, #0B0C10 100%)",
      }}
    >
      {/* Pre-blurred full-bleed artwork crossfade layer, drifting continuously with pause-in-place */}
      <div
        className="drift-c absolute -inset-[16%] h-[132%] w-[132%]"
        style={{ animationPlayState: playState, willChange: "transform" }}
      >
        {prevUrl && (
          <img
            src={prevUrl}
            alt=""
            className="absolute inset-0 h-full w-full max-w-none object-cover"
          />
        )}
        {currUrl && (
          <img
            src={currUrl}
            alt=""
            className="absolute inset-0 h-full w-full max-w-none object-cover transition-opacity duration-900 ease-out"
            style={{ opacity: currShown ? 1 : 0 }}
          />
        )}
      </div>

      {/* Smooth radial color clouds — pause-in-place via animationPlayState (zero jolt!) */}
      <div
        className="drift-a absolute -left-[25%] -top-[30%] h-[110%] w-[100%] rounded-full transition-opacity duration-700"
        style={{
          opacity: artwork ? 1 : 0,
          background: `radial-gradient(closest-side, ${rgba(palette.light, 0.24)} 0%, ${rgba(palette.tint, 0.18)} 38%, ${rgba(palette.tint, 0.05)} 70%, transparent 100%)`,
          animationPlayState: playState,
          willChange: "transform",
        }}
      />
      <div
        className="drift-b absolute -bottom-[35%] -right-[22%] h-[115%] w-[98%] rounded-full transition-opacity duration-700"
        style={{
          opacity: artwork ? 1 : 0,
          background: `radial-gradient(closest-side, ${rgba(palette.accent, 0.34)} 0%, ${rgba(palette.tint, 0.14)} 42%, ${rgba(palette.tint, 0.04)} 74%, transparent 100%)`,
          animationPlayState: playState,
          willChange: "transform",
        }}
      />
      <div
        className="drift-a absolute left-[14%] top-[20%] h-[90%] w-[80%] rounded-full transition-opacity duration-700"
        style={{
          opacity: artwork ? 1 : 0,
          background: `radial-gradient(closest-side, ${rgba(palette.deep, 0.44)} 0%, ${rgba(palette.deep, 0.16)} 52%, transparent 100%)`,
          animationDelay: "-14s",
          animationPlayState: playState,
          willChange: "transform",
        }}
      />

      {/* Soft top-left sheen for velvety depth */}
      <div
        className="absolute inset-0"
        style={{
          background:
            "radial-gradient(95% 65% at 30% 10%, rgba(255,255,255,0.08) 0%, rgba(255,255,255,0.02) 45%, transparent 72%)",
        }}
      />

      {/* Gentle edge vignette keeping foreground crisp */}
      <div
        className="absolute inset-0"
        style={{
          background:
            "radial-gradient(125% 105% at 50% 48%, rgba(0,0,0,0) 38%, rgba(0,0,0,0.26) 76%, rgba(0,0,0,0.50) 100%)",
        }}
      />

      {/* Fine film grain prevents 8-bit gradient banding */}
      <div
        className="absolute inset-0 opacity-[0.025]"
        style={{ backgroundImage: `url("${NOISE_SVG}")`, backgroundRepeat: "repeat" }}
      />

      {dim > 0 && <div className="absolute inset-0" style={{ background: `rgba(0,0,0,${dim})` }} />}
    </div>
  );
}
