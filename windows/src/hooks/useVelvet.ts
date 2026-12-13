import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import type {
  AppSnapshot,
  AudioState,
  DisplayInfo,
  LevelsPayload,
  LyricsState,
  Prefs,
  TrackState,
  UpdateState,
} from "../types";
import { clamp } from "../lib/util";

export const inTauri = typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;

// ---------- idle defaults ----------

export const idleTrack: TrackState = {
  hasTrack: false,
  title: "",
  artist: "",
  album: "",
  appName: "",
  isPlaying: false,
  isExplicit: false,
  position: 0,
  duration: 0,
  rate: 0,
  timestampMs: 0,
  artworkDataUrl: null,
  palette: { tint: "#262830", deep: "#111216", light: "#7a8299", accent: "#5e6a85" },
  trackKey: "",
};

const idleLyrics: LyricsState = { status: "idle", trackKey: "", lines: [] };

const idleAudio: AudioState = { volume: 1, muted: false, devices: [], levels: [], signalPresent: false };

const idleUpdate: UpdateState = {
  currentVersion: "",
  availableVersion: null,
  isChecking: false,
  isUpdating: false,
  statusMessage: null,
};

const defaultPrefs: Prefs = {
  lockScreen: true,
  lockDisplay: "all",
  desktop: true,
  desktopLyrics: false,
  desktopDisplay: "",
  taskbarPill: true,
  animatedArtwork: true,
  musicOnly: true,
  launchAtLogin: false,
  lingerMinutes: 0,
};

// ---------- browser mock (only used outside Tauri, e.g. `bun run dev` in a browser) ----------

type Listener = (payload: unknown) => void;
const mockListeners = new Map<string, Set<Listener>>();

function mockEmit(event: string, payload: unknown) {
  mockListeners.get(event)?.forEach((cb) => cb(payload));
}

function demoArtwork(): string {
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="600" height="600" viewBox="0 0 600 600">
<defs>
<radialGradient id="a" cx="30%" cy="28%" r="80%"><stop offset="0" stop-color="#f2a65a"/><stop offset=".45" stop-color="#c0392b"/><stop offset="1" stop-color="#2c0f1e"/></radialGradient>
<radialGradient id="b" cx="78%" cy="80%" r="55%"><stop offset="0" stop-color="#3a7bd5" stop-opacity=".85"/><stop offset="1" stop-color="#3a7bd5" stop-opacity="0"/></radialGradient>
</defs>
<rect width="600" height="600" fill="url(#a)"/><rect width="600" height="600" fill="url(#b)"/>
<circle cx="300" cy="300" r="130" fill="none" stroke="#fff" stroke-opacity=".22" stroke-width="2"/>
<circle cx="300" cy="300" r="70" fill="#fff" fill-opacity=".1"/>
</svg>`;
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
}

function demoLyrics(): LyricsState {
  const text = [
    "City lights are bleeding through the glass",
    "Every signal fading out too fast",
    "I keep the radio low",
    "So I can hear you when you go",
    "",
    "Hold on to the static in the dark",
    "Every little echo leaves a mark",
    "We were never meant to stay",
    "But I would do it all the same",
    "Hold on, hold on",
  ];
  let t = 6;
  const lines = text.map((line) => {
    const start = t;
    const len = line ? 3.6 : 2.4;
    t += len;
    const parts = line ? line.split(" ") : [];
    const step = (len - 0.4) / Math.max(1, parts.length);
    const words = parts.map((w, i) => ({
      text: w,
      start: start + i * step,
      end: start + (i + 1) * step,
    }));
    return { text: line, start, end: start + len, words };
  });
  return { status: "ready", trackKey: "demo", lines };
}

const mockIdle = typeof location !== "undefined" && location.search.includes("idle");

const mock: AppSnapshot = {
  track: mockIdle
    ? idleTrack
    : {
        hasTrack: true,
        title: "Static in the Dark",
        artist: "Harbor Lights",
        album: "Night Transit",
        appName: "Spotify",
        isPlaying: true,
        isExplicit: true,
        position: 4,
        duration: 214,
        rate: 1,
        timestampMs: Date.now(),
        artworkDataUrl: demoArtwork(),
        palette: { tint: "#b8432f", deep: "#2c0f1e", light: "#f2a65a", accent: "#3a7bd5" },
        trackKey: "demo",
      },
  lyrics: mockIdle ? idleLyrics : demoLyrics(),
  audio: {
    volume: 0.62,
    muted: false,
    devices: [
      { id: "spk", name: "Speakers (Realtek Audio)", icon: "speaker", isDefault: true },
      { id: "hp", name: "WH-1000XM5", icon: "headphones", isDefault: false },
      { id: "tv", name: "LG TV (NVIDIA High Definition Audio)", icon: "tv", isDefault: false },
    ],
    levels: [0.3, 0.5, 0.8, 0.5, 0.3],
    signalPresent: !mockIdle,
  },
  prefs: { ...defaultPrefs, desktop: true },
  displays: [
    { id: "d1", name: "Display 1", isPrimary: true, width: 2560, height: 1440 },
    { id: "d2", name: "Display 2", isPrimary: false, width: 1920, height: 1080 },
  ],
  update: { ...idleUpdate, currentVersion: "0.0.0" },
};

let mockLevelsTimer: number | undefined;
function ensureMockLevels() {
  if (mockLevelsTimer !== undefined || typeof window === "undefined") return;
  mockLevelsTimer = window.setInterval(() => {
    const playing = mock.track.isPlaying && mock.track.hasTrack;
    const t = performance.now() / 1000;
    const levels = [0, 1, 2, 3, 4].map((i) =>
      playing ? clamp(0.35 + 0.45 * Math.abs(Math.sin(t * (1.6 + i * 0.37) + i)), 0, 1) : 0,
    );
    mockEmit("velvet:levels", { levels, signalPresent: playing } satisfies LevelsPayload);
  }, 120);
}

function mockPosition(): number {
  const t = mock.track;
  if (!t.isPlaying) return t.position;
  return clamp(t.position + ((Date.now() - t.timestampMs) / 1000) * t.rate, 0, t.duration);
}

function mockTrack(patch: Partial<TrackState>) {
  mock.track = { ...mock.track, position: mockPosition(), timestampMs: Date.now(), ...patch };
  mockEmit("velvet:track", mock.track);
}

async function mockCall(cmd: string, args?: Record<string, unknown>): Promise<unknown> {
  switch (cmd) {
    case "get_snapshot":
      ensureMockLevels();
      return structuredClone(mock);
    case "media_play_pause":
      if (mock.track.hasTrack) mockTrack({ isPlaying: !mock.track.isPlaying });
      return;
    case "media_next":
    case "media_previous":
      if (mock.track.hasTrack) mockTrack({ position: 0 });
      return;
    case "media_seek":
      if (mock.track.hasTrack) mockTrack({ position: Number(args?.seconds ?? 0) });
      return;
    case "audio_set_volume":
      mock.audio = { ...mock.audio, volume: Number(args?.volume ?? 0), muted: false };
      mockEmit("velvet:audio", mock.audio);
      return;
    case "audio_select_device":
      mock.audio = {
        ...mock.audio,
        devices: mock.audio.devices.map((d) => ({ ...d, isDefault: d.id === args?.id })),
      };
      mockEmit("velvet:audio", mock.audio);
      return;
    case "audio_refresh":
      return mock.audio;
    case "prefs_update":
      mock.prefs = { ...mock.prefs, ...(args?.patch as Partial<Prefs>) };
      mockEmit("velvet:prefs", mock.prefs);
      return mock.prefs;
    default:
      console.debug("[velvet mock]", cmd, args ?? "");
      return;
  }
}

// ---------- IPC ----------

export function call<T = void>(cmd: string, args?: Record<string, unknown>): Promise<T> {
  const p = inTauri ? invoke<T>(cmd, args) : (mockCall(cmd, args) as Promise<T>);
  return p.catch((err) => {
    console.error(`[velvet] ${cmd} failed`, err);
    throw err;
  });
}

/** Fire-and-forget command; errors are logged by `call`. */
export function run(cmd: string, args?: Record<string, unknown>) {
  call(cmd, args).catch(() => {});
}

function subscribe<T>(event: string, cb: (payload: T) => void): () => void {
  if (!inTauri) {
    let set = mockListeners.get(event);
    if (!set) mockListeners.set(event, (set = new Set()));
    const l = cb as Listener;
    set.add(l);
    return () => set.delete(l);
  }
  let disposed = false;
  let unlisten: (() => void) | undefined;
  listen<T>(event, (e) => cb(e.payload)).then((fn) => {
    if (disposed) fn();
    else unlisten = fn;
  });
  return () => {
    disposed = true;
    unlisten?.();
  };
}

// ---------- hooks ----------

export interface VelvetState {
  ready: boolean;
  track: TrackState;
  lyrics: LyricsState;
  audio: AudioState;
  prefs: Prefs;
  displays: DisplayInfo[];
  update: UpdateState;
}

export function useVelvet(): VelvetState {
  const [ready, setReady] = useState(false);
  const [track, setTrack] = useState<TrackState>(idleTrack);
  const [lyrics, setLyrics] = useState<LyricsState>(idleLyrics);
  const [audio, setAudio] = useState<AudioState>(idleAudio);
  const [prefs, setPrefs] = useState<Prefs>(defaultPrefs);
  const [displays, setDisplays] = useState<DisplayInfo[]>([]);
  const [update, setUpdate] = useState<UpdateState>(idleUpdate);

  useEffect(() => {
    // Events that arrive before the snapshot resolves are newer than it; don't clobber them.
    const seen = new Set<string>();
    const offs = [
      subscribe<TrackState>("velvet:track", (t) => {
        seen.add("track");
        setTrack(t);
      }),
      subscribe<LyricsState>("velvet:lyrics", (l) => {
        seen.add("lyrics");
        setLyrics(l);
      }),
      subscribe<AudioState>("velvet:audio", (a) => {
        seen.add("audio");
        setAudio(a);
      }),
      subscribe<Prefs>("velvet:prefs", (p) => {
        seen.add("prefs");
        setPrefs(p);
      }),
      subscribe<UpdateState>("velvet:update", (u) => {
        seen.add("update");
        setUpdate(u);
      }),
    ];

    let alive = true;
    call<AppSnapshot>("get_snapshot")
      .then((s) => {
        if (!alive) return;
        if (!seen.has("track")) setTrack(s.track);
        if (!seen.has("lyrics")) setLyrics(s.lyrics);
        if (!seen.has("audio")) setAudio(s.audio);
        if (!seen.has("prefs")) setPrefs(s.prefs);
        if (!seen.has("update")) setUpdate(s.update);
        setDisplays(s.displays);
      })
      .catch(() => {})
      .finally(() => alive && setReady(true));

    return () => {
      alive = false;
      offs.forEach((off) => off());
    };
  }, []);

  return { ready, track, lyrics, audio, prefs, displays, update };
}

/** Audio levels, kept out of `useVelvet` so ~30 Hz updates only re-render the waveform. */
export function useLevels(): LevelsPayload {
  const [levels, setLevels] = useState<LevelsPayload>({ levels: [], signalPresent: false });
  useEffect(() => {
    const offs = [
      subscribe<LevelsPayload>("velvet:levels", setLevels),
      subscribe<AudioState>("velvet:audio", (a) =>
        setLevels({ levels: a.levels, signalPresent: a.signalPresent }),
      ),
    ];
    return () => offs.forEach((off) => off());
  }, []);
  return levels;
}

/** Wall-clock anchor for a track update: trust `timestampMs` when it is sane, else "now". */
function anchorMs(track: TrackState): number {
  const now = Date.now();
  const ts = track.timestampMs;
  return ts > 0 && ts <= now + 1000 && now - ts < 10 * 60 * 1000 ? ts : now;
}

/**
 * Smoothly interpolated playback position in seconds. Snaps whenever a new
 * track state arrives (track change, seek, play/pause) and ticks while playing.
 */
export function usePlaybackPosition(track: TrackState, fps = 60): number {
  const compute = (anchor: number) => {
    const max = track.duration > 0 ? track.duration : Number.POSITIVE_INFINITY;
    const moving = track.hasTrack && track.isPlaying && track.rate > 0;
    const elapsed = moving ? ((Date.now() - anchor) / 1000) * track.rate : 0;
    return clamp(track.position + elapsed, 0, max);
  };

  const [pos, setPos] = useState(() => compute(anchorMs(track)));
  const last = useRef(pos);

  useEffect(() => {
    const anchor = anchorMs(track);
    const tick = () => {
      const p = compute(anchor);
      if (!(Math.abs(p - last.current) <= 0.001)) {
        last.current = p;
        setPos(p);
      }
    };
    last.current = Number.NaN;
    tick();
    if (!(track.hasTrack && track.isPlaying && track.rate > 0)) return;

    if (fps >= 30) {
      let raf = requestAnimationFrame(function loop() {
        tick();
        raf = requestAnimationFrame(loop);
      });
      return () => cancelAnimationFrame(raf);
    }
    const id = window.setInterval(tick, Math.max(100, Math.round(1000 / Math.max(1, fps))));
    return () => window.clearInterval(id);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [track, fps]);

  return pos;
}

/** Calls `cb` on Escape. */
export function useEscape(cb: () => void) {
  const ref = useRef(cb);
  ref.current = cb;
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") ref.current();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
}

/** Increments each time Rust shows the named window, so CSS entrance transitions replay cleanly. */
export function useWindowShown(label: string): number {
  const [seq, setSeq] = useState(0);
  useEffect(() => {
    return subscribe<string>("velvet:window-shown", (shownLabel) => {
      if (shownLabel === label) setSeq((n) => n + 1);
    });
  }, [label]);
  return seq;
}

/** Tracks smooth fade-in / fade-out stage for desktop or lock windows controlled by Rust. */
export function useStageVisible(event: string, initial = true): boolean {
  const [visible, setVisible] = useState(false);
  useEffect(() => {
    let raf = 0;
    if (initial) {
      raf = requestAnimationFrame(() => setVisible(true));
    }
    const off = subscribe<{ visible: boolean }>(event, (p) => {
      setVisible(Boolean(p?.visible));
    });
    return () => {
      if (raf) cancelAnimationFrame(raf);
      off();
    };
  }, [event, initial]);
  return visible;
}
