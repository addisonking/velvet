import { run, type VelvetState } from "../hooks/useVelvet";

export function PillView({ state }: { state: VelvetState }) {
  const { track } = state;
  const has = track.hasTrack;

  return (
    <button
      type="button"
      onClick={() => run("toggle_popover")}
      onContextMenu={(e) => {
        e.preventDefault();
        run("toggle_menu");
      }}
      title={has ? `${track.title} — ${track.artist}` : "Velvet"}
      className="flex h-full w-full items-center gap-2 overflow-hidden rounded-[8px] border border-white/[0.09] bg-[#202024] pl-1.5 pr-3 text-left transition-colors duration-150 hover:bg-[#2A2A30] active:bg-[#25252A]"
    >
      {has && track.artworkDataUrl ? (
        <img
          src={track.artworkDataUrl}
          alt=""
          draggable={false}
          className="h-5 w-5 shrink-0 rounded-[5px] object-cover ring-1 ring-white/10"
        />
      ) : (
        <span className="grid h-5 w-5 shrink-0 place-items-center rounded-[5px] bg-[#E5383B] text-[11px] font-bold leading-none text-white">
          V
        </span>
      )}
      <span className="flex min-w-0 flex-1 items-baseline gap-1.5 whitespace-nowrap">
        <span
          className={`truncate text-[12px] font-medium leading-4 ${has && !track.isPlaying ? "text-white/70" : "text-white"}`}
        >
          {has ? track.title || "Unknown title" : "Velvet"}
        </span>
        {has && track.artist && (
          <span className="min-w-0 shrink-[2] truncate text-[11px] leading-4 text-white/45">{track.artist}</span>
        )}
        {!has && <span className="truncate text-[11px] leading-4 text-white/45">Nothing playing</span>}
      </span>
      {has && (
        <span
          className={`h-1.5 w-1.5 shrink-0 rounded-full transition-colors ${track.isPlaying ? "bg-[#30D158]" : "bg-white/25"}`}
          aria-label={track.isPlaying ? "Playing" : "Paused"}
        />
      )}
    </button>
  );
}
