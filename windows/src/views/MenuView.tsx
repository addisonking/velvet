import { run, useEscape, useWindowShown, type VelvetState } from "../hooks/useVelvet";
import { Icon, type IconName } from "../icons";
import type { Prefs } from "../types";

type ToggleKey = "lockScreen" | "desktop" | "taskbarPill";

const tiles: { key: ToggleKey; label: string; icon: IconName }[] = [
  { key: "lockScreen", label: "Lock Screen", icon: "lock" },
  { key: "desktop", label: "Desktop", icon: "desktop" },
  { key: "taskbarPill", label: "Taskbar", icon: "taskbar" },
];

export function MenuView({ state }: { state: VelvetState }) {
  const { prefs, track, update } = state;
  const showSeq = useWindowShown("menu");
  useEscape(() => run("hide_popups"));

  const toggle = (key: ToggleKey) => {
    const patch: Partial<Prefs> = { [key]: !prefs[key] };
    run("prefs_update", { patch });
  };

  return (
    <div key={showSeq} className="popup-in flex h-full w-full flex-col bg-[#1C1C1F] px-1.5 pb-1.5 pt-3">
      <div className="grid grid-cols-3 px-1.5">
        {tiles.map((t) => {
          const on = prefs[t.key];
          return (
            <button
              key={t.key}
              type="button"
              aria-pressed={on}
              onClick={() => toggle(t.key)}
              className="group flex flex-col items-center gap-1.5 rounded-lg py-1.5"
            >
              <span
                className={[
                  "grid h-11 w-11 place-items-center rounded-full transition-colors duration-150",
                  on
                    ? "bg-[#0A84FF] text-white group-hover:bg-[#2A93FF] group-active:bg-[#0A78E8]"
                    : "bg-white/[0.10] text-white/80 group-hover:bg-white/[0.15] group-active:bg-white/[0.08]",
                ].join(" ")}
              >
                <Icon name={t.icon} size={20} />
              </span>
              <span className={`text-[12px] leading-4 ${on ? "text-white" : "text-white/70"}`}>{t.label}</span>
            </button>
          );
        })}
      </div>

      <Divider />

      <MenuRow
        label="Preview Lock Screen"
        hint="Ctrl+Alt+L"
        disabled={!track.hasTrack}
        onClick={() => run("preview_lock_screen")}
      />
      <MenuRow label="Settings…" onClick={() => run("open_settings")} />
      {update.availableVersion && (
        <MenuRow
          label={update.isUpdating ? `Updating to v${update.availableVersion}…` : `Install Velvet v${update.availableVersion}`}
          disabled={update.isUpdating}
          onClick={() => run("update_install")}
        />
      )}

      <Divider />

      <MenuRow label="Quit Velvet" onClick={() => run("quit_app")} />
    </div>
  );
}

function Divider() {
  return <div className="mx-1.5 my-1 h-px shrink-0 bg-white/[0.08]" />;
}

function MenuRow({
  label,
  hint,
  disabled = false,
  onClick,
}: {
  label: string;
  hint?: string;
  disabled?: boolean;
  onClick: () => void;
}) {
  return (
    <button
      type="button"
      disabled={disabled}
      onClick={onClick}
      className="flex h-8 w-full shrink-0 items-center justify-between rounded-md px-3 text-left text-[13px] text-white transition-colors duration-100 hover:bg-white/[0.07] active:bg-white/[0.04] disabled:text-white/35 disabled:hover:bg-transparent"
    >
      <span>{label}</span>
      {hint && <span className="text-[12px] text-white/42">{hint}</span>}
    </button>
  );
}
