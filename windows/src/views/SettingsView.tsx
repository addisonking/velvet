import type { ReactNode } from "react";
import { run, type VelvetState } from "../hooks/useVelvet";
import { Icon, type IconName } from "../icons";
import type { Prefs } from "../types";

const lingerOptions = [
  { value: 0, label: "Off" },
  { value: 2, label: "2 minutes" },
  { value: 5, label: "5 minutes" },
  { value: 15, label: "15 minutes" },
  { value: -1, label: "While playing" },
];

function update(patch: Partial<Prefs>) {
  run("prefs_update", { patch });
}

export function SettingsView({ state }: { state: VelvetState }) {
  const { prefs, displays, track, update: updater } = state;
  const multi = displays.length > 1;
  const primary = displays.find((d) => d.isPrimary) ?? displays[0];
  const desktopDisplay =
    displays.find((d) => d.id === prefs.desktopDisplay)?.id ?? primary?.id ?? "";

  return (
    <div className="thin-scroll h-full w-full overflow-y-auto bg-[#141416]">
      <header className="sticky top-0 z-10 bg-[#141416]/85 px-6 pb-3 pt-5 backdrop-blur-xl">
        <h1 className="m-0 text-[20px] font-semibold leading-7 text-white">Settings</h1>
      </header>

      <main className="px-6 pb-6">
        <SectionTitle>Show Velvet on</SectionTitle>
        <Card>
          <Row
            icon="lock"
            title="Lock Screen"
            description="Syncs album art to the Windows lock screen (Win+L) and full overlay (Ctrl+Alt+L)"
            control={
              <div className="flex items-center gap-3">
                <Button disabled={!track.hasTrack} onClick={() => run("preview_lock_screen")}>
                  Preview
                </Button>
                <Toggle checked={prefs.lockScreen} onChange={(v) => update({ lockScreen: v })} label="Lock Screen" />
              </div>
            }
          />
          {prefs.lockScreen && (
            <>
              <SubRow title="Keep screen awake">
                <Select
                  value={String(prefs.lingerMinutes)}
                  onChange={(v) => update({ lingerMinutes: Number(v) })}
                  options={lingerOptions.map((o) => ({ value: String(o.value), label: o.label }))}
                />
              </SubRow>
              {multi && (
                <SubRow title="Displays">
                  <Select
                    value={prefs.lockDisplay}
                    onChange={(v) => update({ lockDisplay: v as Prefs["lockDisplay"] })}
                    options={[
                      { value: "all", label: "All displays" },
                      { value: "main", label: "Main display" },
                    ]}
                  />
                </SubRow>
              )}
              <SubRow title="Animated backdrop">
                <Toggle
                  checked={prefs.animatedArtwork}
                  onChange={(v) => update({ animatedArtwork: v })}
                  label="Animated backdrop"
                />
              </SubRow>
            </>
          )}
        </Card>

        <Card>
          <Row
            icon="desktop"
            title="Desktop"
            description="Album art on your wallpaper while music plays"
            control={<Toggle checked={prefs.desktop} onChange={(v) => update({ desktop: v })} label="Desktop" />}
          />
          {prefs.desktop && (
            <>
              {multi && (
                <SubRow title="Desktop display">
                  <Select
                    value={desktopDisplay}
                    onChange={(v) => update({ desktopDisplay: v })}
                    options={displays.map((d) => ({
                      value: d.id,
                      label: d.isPrimary ? `${d.name} (main)` : d.name,
                    }))}
                  />
                </SubRow>
              )}
              <SubRow title="Show lyrics">
                <Toggle
                  checked={prefs.desktopLyrics}
                  onChange={(v) => update({ desktopLyrics: v })}
                  label="Show lyrics"
                />
              </SubRow>
            </>
          )}
        </Card>

        <Card>
          <Row
            icon="taskbar"
            title="Taskbar song pill"
            description="Show the current song next to the system tray"
            control={
              <Toggle
                checked={prefs.taskbarPill}
                onChange={(v) => update({ taskbarPill: v })}
                label="Taskbar song pill"
              />
            }
          />
        </Card>

        <SectionTitle>General</SectionTitle>
        <Card>
          <Row
            title="Launch at login"
            description="Start Velvet when you sign in to Windows"
            control={
              <Toggle
                checked={prefs.launchAtLogin}
                onChange={(v) => update({ launchAtLogin: v })}
                label="Launch at login"
              />
            }
          />
          <Row
            title="Music only"
            description="Ignore browser videos and podcasts; keep music players and web music tabs"
            control={
              <Toggle checked={prefs.musicOnly} onChange={(v) => update({ musicOnly: v })} label="Music only" />
            }
          />
          <Row
            title={`Version ${updater.currentVersion}`}
            description={updater.statusMessage ?? undefined}
            control={
              updater.availableVersion ? (
                <Button disabled={updater.isUpdating} onClick={() => run("update_install")}>
                  {updater.isUpdating ? "Installing…" : `Install v${updater.availableVersion}`}
                </Button>
              ) : (
                <Button disabled={updater.isChecking} onClick={() => run("update_check", { userInitiated: true })}>
                  {updater.isChecking ? "Checking…" : "Check for Updates"}
                </Button>
              )
            }
          />
        </Card>

        <footer className="mt-6 text-center text-[12px] leading-5 text-white/42">
          <div>Press Ctrl+Alt+L anytime to preview the lock screen.</div>
          <div>Lyrics from LRCLIB</div>
        </footer>
      </main>
    </div>
  );
}

function SectionTitle({ children }: { children: ReactNode }) {
  return <h2 className="mb-2 mt-5 text-[14px] font-semibold leading-5 text-white first:mt-1">{children}</h2>;
}

function Card({ children }: { children: ReactNode }) {
  return (
    <section className="mb-1 overflow-hidden rounded-xl border border-white/[0.07] bg-[#1E1E22] [&>*+*]:border-t [&>*+*]:border-white/[0.06]">
      {children}
    </section>
  );
}

function Row({
  icon,
  title,
  description,
  control,
}: {
  icon?: IconName;
  title: string;
  description?: string;
  control: ReactNode;
}) {
  return (
    <div className="flex min-h-[64px] items-center gap-4 px-4 py-3">
      {icon && <Icon name={icon} size={20} className="text-white/80" />}
      <div className="min-w-0 flex-1">
        <div className="text-[14px] leading-5 text-white">{title}</div>
        {description && <div className="mt-0.5 text-[12px] leading-4 text-white/55">{description}</div>}
      </div>
      <div className="shrink-0">{control}</div>
    </div>
  );
}

function SubRow({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className="flex min-h-[52px] items-center gap-4 bg-black/[0.08] py-2 pl-[52px] pr-4">
      <div className="min-w-0 flex-1 text-[13px] leading-5 text-white/85">{title}</div>
      <div className="shrink-0">{children}</div>
    </div>
  );
}

function Button({
  disabled = false,
  onClick,
  children,
}: {
  disabled?: boolean;
  onClick: () => void;
  children: ReactNode;
}) {
  return (
    <button
      type="button"
      disabled={disabled}
      onClick={onClick}
      className="h-7 rounded-md border border-white/[0.08] bg-white/[0.06] px-3 text-[12px] font-medium text-white transition-colors hover:bg-white/[0.10] active:bg-white/[0.04] disabled:opacity-40 disabled:hover:bg-white/[0.06]"
    >
      {children}
    </button>
  );
}

function Toggle({
  checked,
  onChange,
  label,
}: {
  checked: boolean;
  onChange: (v: boolean) => void;
  label: string;
}) {
  return (
    <div className="flex items-center gap-3">
      <span className="w-6 text-right text-[13px] text-white/66">{checked ? "On" : "Off"}</span>
      <button
        type="button"
        role="switch"
        aria-checked={checked}
        aria-label={label}
        onClick={() => onChange(!checked)}
        className={[
          "group relative h-5 w-10 rounded-full border transition-colors duration-200",
          checked
            ? "border-[#0A84FF] bg-[#0A84FF] hover:border-[#2A93FF] hover:bg-[#2A93FF]"
            : "border-white/60 bg-white/[0.04] hover:bg-white/[0.08]",
        ].join(" ")}
      >
        <span
          className={[
            "absolute left-[3px] top-[3px] h-3 w-3 rounded-full transition-[translate,background-color] duration-200 ease-[cubic-bezier(0.2,0.8,0.2,1)]",
            checked ? "translate-x-5 bg-white" : "translate-x-0 bg-white/80",
          ].join(" ")}
        />
      </button>
    </div>
  );
}

function Select({
  value,
  onChange,
  options,
}: {
  value: string;
  onChange: (v: string) => void;
  options: { value: string; label: string }[];
}) {
  return (
    <div className="relative">
      <select
        value={value}
        onChange={(e) => onChange(e.target.value)}
        className="h-8 min-w-[150px] cursor-default appearance-none rounded-md border border-white/[0.08] bg-white/[0.06] pl-3 pr-8 text-[13px] text-white outline-none transition-colors hover:bg-white/[0.09] [&>option]:bg-[#2B2B30] [&>option]:text-white"
      >
        {options.map((o) => (
          <option key={o.value} value={o.value}>
            {o.label}
          </option>
        ))}
      </select>
      <Icon
        name="chevronDown"
        size={12}
        className="pointer-events-none absolute right-2.5 top-1/2 -translate-y-1/2 text-white/60"
      />
    </div>
  );
}
