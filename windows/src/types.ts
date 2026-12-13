export interface TrackPalette {
  tint: string;
  deep: string;
  light: string;
  accent: string;
}

export interface TrackState {
  hasTrack: boolean;
  title: string;
  artist: string;
  album: string;
  appName: string;
  isPlaying: boolean;
  isExplicit: boolean;
  position: number;
  duration: number;
  rate: number;
  timestampMs: number;
  artworkDataUrl: string | null;
  palette: TrackPalette;
  trackKey: string;
}

export interface LyricWord {
  text: string;
  start: number;
  end: number;
}

export interface LyricLine {
  text: string;
  start: number;
  end: number;
  words: LyricWord[];
}

export interface LyricsState {
  status: "idle" | "loading" | "ready" | "unavailable";
  trackKey: string;
  lines: LyricLine[];
}

export interface AudioDevice {
  id: string;
  name: string;
  icon: "headphones" | "speaker" | "tv" | "laptop" | "airpods";
  isDefault: boolean;
}

export interface AudioState {
  volume: number;
  muted: boolean;
  devices: AudioDevice[];
  levels: number[];
  signalPresent: boolean;
}

export interface LevelsPayload {
  levels: number[];
  signalPresent: boolean;
}

export interface DisplayInfo {
  id: string;
  name: string;
  isPrimary: boolean;
  width: number;
  height: number;
}

export interface Prefs {
  lockScreen: boolean;
  lockDisplay: "all" | "main";
  desktop: boolean;
  desktopLyrics: boolean;
  desktopDisplay: string;
  taskbarPill: boolean;
  animatedArtwork: boolean;
  musicOnly: boolean;
  launchAtLogin: boolean;
  lingerMinutes: number;
}

export interface UpdateState {
  currentVersion: string;
  availableVersion: string | null;
  isChecking: boolean;
  isUpdating: boolean;
  statusMessage: string | null;
}

export interface AppSnapshot {
  track: TrackState;
  lyrics: LyricsState;
  audio: AudioState;
  prefs: Prefs;
  displays: DisplayInfo[];
  update: UpdateState;
}
