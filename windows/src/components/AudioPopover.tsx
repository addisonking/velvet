import { useEffect, useState } from "react";
import type { AudioDevice, AudioState } from "../types";
import { call, run } from "../hooks/useVelvet";
import { Icon, type IconName } from "../icons";

interface Props {
  open: boolean;
  onClose: () => void;
  audio: AudioState;
  /** Dim the area behind the sheet. Clicking outside the sheet closes it either way. */
  scrim?: boolean;
  className?: string;
}

const deviceIcon: Record<AudioDevice["icon"], IconName> = {
  headphones: "headphones",
  speaker: "speaker",
  tv: "tv",
  laptop: "laptop",
  airpods: "airpods",
};

/**
 * Bottom sheet that slides up inside its (relative) parent. Always stays within the
 * parent's bounds; the device list scrolls if it doesn't fit.
 */
export function AudioPopover({ open, onClose, audio, scrim = true, className = "" }: Props) {
  const [local, setLocal] = useState<AudioState | null>(null);
  const [volume, setVolume] = useState<number | null>(null);

  useEffect(() => {
    if (!open) return;
    let alive = true;
    call<AudioState>("audio_refresh")
      .then((a) => alive && a && setLocal(a))
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, [open]);

  // Live events win over the refresh result once they arrive.
  useEffect(() => setLocal(null), [audio]);

  const state = local ?? audio;
  const vol = volume ?? (state.muted ? 0 : state.volume);
  const muted = state.muted || vol <= 0.001;
  const icon: IconName = muted ? "speakerMute" : vol < 0.5 ? "volumeLow" : "volumeHigh";

  return (
    <div
      className={`absolute inset-0 z-30 ${open ? "" : "pointer-events-none"} ${className}`}
      aria-hidden={!open}
      onClick={(e) => e.stopPropagation()}
    >
      <div
        className={`absolute inset-0 ${scrim ? "bg-black/45" : ""} transition-opacity duration-200 ${open ? "opacity-100" : "opacity-0"}`}
        onClick={onClose}
      />
      <div
        role="dialog"
        aria-label="Sound output"
        className={[
          "absolute inset-x-0 bottom-0 flex max-h-[85%] flex-col rounded-t-xl border-t border-white/[0.09] bg-[#202024] shadow-[0_-12px_32px_rgba(0,0,0,0.45)]",
          "transition-transform duration-[260ms] ease-[cubic-bezier(0.2,0.8,0.2,1)]",
          open ? "translate-y-0" : "translate-y-full",
        ].join(" ")}
      >
        <div className="flex items-center justify-between px-4 pb-1 pt-3">
          <span className="text-[13px] font-semibold text-white">Sound</span>
          <button
            type="button"
            aria-label="Close"
            onClick={onClose}
            className="grid h-7 w-7 place-items-center rounded-md text-white/60 transition-colors hover:bg-white/[0.08] hover:text-white"
          >
            <Icon name="close" size={14} />
          </button>
        </div>

        <div className="flex items-center gap-3 px-4 py-2.5">
          <Icon name={icon} size={18} className="text-white/80" />
          <input
            type="range"
            className="range"
            min={0}
            max={1}
            step={0.01}
            value={vol}
            aria-label="Volume"
            style={{ "--fill": `${vol * 100}%` } as React.CSSProperties}
            onChange={(e) => {
              const v = Number(e.target.value);
              setVolume(v);
              run("audio_set_volume", { volume: v });
            }}
            onPointerUp={() => setVolume(null)}
            onKeyUp={() => setVolume(null)}
          />
          <span className="tabular w-8 text-right text-[12px] text-white/50">{Math.round(vol * 100)}</span>
        </div>

        <div className="mx-4 h-px bg-white/[0.08]" />

        <div className="px-4 pb-1 pt-2.5 text-[12px] font-medium text-white/50">Output device</div>
        <div className="no-scrollbar min-h-0 overflow-y-auto px-2 pb-2">
          {state.devices.length === 0 && (
            <div className="px-2 py-3 text-[13px] text-white/42">No output devices found</div>
          )}
          {state.devices.map((d) => (
            <button
              key={d.id}
              type="button"
              onClick={() => run("audio_select_device", { id: d.id })}
              className="flex w-full items-center gap-3 rounded-lg px-2 py-2 text-left transition-colors hover:bg-white/[0.06] active:bg-white/[0.04]"
            >
              <span
                className={`grid h-7 w-7 shrink-0 place-items-center rounded-full ${d.isDefault ? "bg-[#0A84FF] text-white" : "bg-white/[0.10] text-white/80"}`}
              >
                <Icon name={deviceIcon[d.icon] ?? "speaker"} size={15} />
              </span>
              <span className={`min-w-0 flex-1 truncate text-[13px] ${d.isDefault ? "text-white" : "text-white/80"}`}>
                {d.name}
              </span>
              {d.isDefault && <Icon name="check" size={16} className="text-white" />}
            </button>
          ))}
        </div>
      </div>
    </div>
  );
}
