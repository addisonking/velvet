import React from 'react';
import { AbsoluteFill, Audio, Easing, Img, OffthreadVideo, Sequence, interpolate, spring, staticFile, useCurrentFrame, useVideoConfig } from 'remotion';

// ~8s on the hardest part of the song: the build into "I must be out of my mind".
// song-time beats measured from the track: 1.8458s bars, 0.4615s quarters.
export const CUT_FPS = 60;
const START = 77.76; // song time where the video begins
const Q = 0.4615;
const D = (n: number) => 3.004 + n * 1.8458; // downbeat n
const fr = (songT: number) => Math.round((songT - START) * CUT_FPS);

const DROP = 79.38;
const END_CARD = D(44); // 84.23
const END = D(45); //       86.07
export const CUT_FRAMES = fr(END);

const FONT = '"SF Pro Display", -apple-system, system-ui, sans-serif';
const clamp = { extrapolateLeft: 'clamp', extrapolateRight: 'clamp' } as const;

type Cam = { s: number; x: number; y: number };

// full-bleed shot with a snap-in zoom, motion blur and a slow drift
// real recordings of the app (Velvet --record), with the song time of each clip's first frame,
// so every clip can be offset to keep its lyrics in sync with the music
const CLIPS: Record<string, number> = {
  popover: 77.434, lock: 78.542, drop: 79.04, desktop: 80.3, desklyrics: 81.56, lyricslate: 82.992,
};

const Cut: React.FC<{ src: string; at: number; len: number; from: Cam; to: Cam; hard?: boolean; fit?: boolean }> = ({ src, at, len, from, to, hard, fit }) => {
  const f = useCurrentFrame();
  const { fps } = useVideoConfig();
  const snap = spring({ frame: f, fps, config: { damping: 26, mass: 0.5, stiffness: hard ? 320 : 240 } });
  const p = interpolate(f, [0, len], [0, 1], clamp);
  const s = (from.s + (to.s - from.s) * p) * (1 + (1 - snap) * (hard ? 0.22 : 0.12));
  const x = from.x + (to.x - from.x) * p, y = from.y + (to.y - from.y) * p;
  return (
    <AbsoluteFill style={{ background: '#000', overflow: 'hidden' }}>
      {fit && (
        <Img src={staticFile('cover.jpg')} style={{ position: 'absolute', inset: '-20%', width: '140%', height: '140%', objectFit: 'cover', filter: 'blur(110px) saturate(1.5) brightness(0.6)' }} />
      )}
      <OffthreadVideo
        muted
        src={staticFile(`clips/${src}.mov`)}
        startFrom={Math.round((at - CLIPS[src]) * CUT_FPS)}
        style={{
          ...(fit
            ? { position: 'absolute', top: 0, height: '100%', width: 'auto', left: '50%', transform: `translateX(-50%) scale(${s})` }
            : { position: 'absolute', inset: 0, width: '100%', height: '100%', objectFit: 'cover', transform: `scale(${s})` }),
          transformOrigin: `${x * 100}% ${y * 100}%`,
          filter: `blur(${(1 - snap) * (hard ? 14 : 8)}px)`,
          // panel shots carry their own backdrop; feather it into the glow so there's no seam
          ...(fit ? { WebkitMaskImage: 'radial-gradient(ellipse 50% 50% at 50% 50%, black 84%, transparent 100%)', maskImage: 'radial-gradient(ellipse 50% 50% at 50% 50%, black 84%, transparent 100%)' } : {}),
        }}
      />
    </AbsoluteFill>
  );
};

// one bold word per cut
const Word: React.FC<{ children: string }> = ({ children }) => {
  const f = useCurrentFrame();
  const { fps } = useVideoConfig();
  const k = spring({ frame: f - 2, fps, config: { damping: 18, mass: 0.5, stiffness: 300 } });
  return (
    <AbsoluteFill style={{ justifyContent: 'flex-end', alignItems: 'flex-start', padding: '0 0 70px 84px' }}>
      <div style={{ position: 'absolute', inset: 0, background: 'linear-gradient(0deg, rgba(0,0,0,0.55), transparent 45%)' }} />
      <div
        style={{
          fontFamily: FONT, fontSize: 96, fontWeight: 800, letterSpacing: -3.5, color: 'white', position: 'relative',
          opacity: k, transform: `translateY(${(1 - k) * 40}px) scale(${1.15 - k * 0.15})`, filter: `blur(${(1 - k) * 12}px)`,
          textShadow: '0 8px 40px rgba(0,0,0,0.45)',
        }}
      >
        {children}
      </div>
    </AbsoluteFill>
  );
};

const Flash: React.FC<{ strength?: number }> = ({ strength = 0.6 }) => {
  const f = useCurrentFrame();
  return <AbsoluteFill style={{ background: 'white', opacity: interpolate(f, [0, 2, 16], [0, strength, 0], clamp) }} />;
};

const GlassTile: React.FC<{ scale: number; opacity: number }> = ({ scale, opacity }) => {
  const f = useCurrentFrame();
  const beat = f / CUT_FPS / Q;
  const bars = [0.55, 0.8, 1, 0.7, 0.45].map((b, i) => 0.35 + b * (0.4 + 0.6 * Math.pow(Math.max(0, Math.cos((beat + i * 0.13) * Math.PI)), 6)));
  return (
    <div
      style={{
        width: 190, height: 190, borderRadius: 48, display: 'flex', alignItems: 'center', justifyContent: 'center', gap: 12,
        background: 'linear-gradient(160deg, rgba(255,255,255,0.28), rgba(255,255,255,0.05) 55%, rgba(255,255,255,0.12))',
        backdropFilter: 'blur(30px) saturate(1.8)', border: '1px solid rgba(255,255,255,0.35)',
        boxShadow: 'inset 0 2px 0 rgba(255,255,255,0.5), 0 30px 80px rgba(0,0,0,0.5)',
        transform: `scale(${scale})`, opacity,
      }}
    >
      {bars.map((h, i) => <div key={i} style={{ width: 15, height: 104 * h, borderRadius: 8, background: 'white', boxShadow: '0 0 18px rgba(255,255,255,0.35)' }} />)}
    </div>
  );
};

const EndCard: React.FC<{ len: number }> = ({ len }) => {
  const f = useCurrentFrame();
  const { fps } = useVideoConfig();
  const a = spring({ frame: f, fps, config: { damping: 13, mass: 0.6, stiffness: 180 } });
  const b = spring({ frame: f - 6, fps, config: { damping: 200, stiffness: 260 } });
  const fade = interpolate(f, [len - 14, len], [1, 0], clamp);
  return (
    <AbsoluteFill style={{ opacity: fade }}>
      <AbsoluteFill style={{ background: '#000' }}>
        <Img src={staticFile('cover.jpg')} style={{ position: 'absolute', inset: '-20%', width: '140%', height: '140%', objectFit: 'cover', filter: 'blur(120px) saturate(1.5)', opacity: 0.7 }} />
      </AbsoluteFill>
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', flexDirection: 'column', gap: 26, fontFamily: FONT, color: 'white' }}>
        <GlassTile scale={0.5 + a * 0.5} opacity={a} />
        <div style={{ fontSize: 140, fontWeight: 800, letterSpacing: -5, opacity: b, transform: `translateY(${(1 - b) * 26}px)`, filter: `blur(${(1 - b) * 10}px)` }}>Velvet</div>
        <div style={{ fontSize: 34, fontWeight: 500, color: 'rgba(255,255,255,0.72)', opacity: b }}>Now playing, everywhere on your Mac.</div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

// [song time, shot, camera from, camera to, word, options]
type Beat = { t: number; src: keyof typeof CLIPS; from: Cam; to: Cam; word?: string; hard?: boolean; fit?: boolean };
const BEATS: Beat[] = [
  { t: START, src: 'popover', from: { s: 1.0, x: 0.5, y: 0.45 }, to: { s: 1.08, x: 0.5, y: 0.45 }, fit: true },
  { t: D(41), src: 'lock', from: { s: 1.0, x: 0.5, y: 0.5 }, to: { s: 1.08, x: 0.5, y: 0.4 }, word: 'Lock Screen.' }, //    78.69
  { t: DROP, src: 'drop', from: { s: 1.55, x: 0.62, y: 0.37 }, to: { s: 1.35, x: 0.6, y: 0.38 }, hard: true }, //       the drop
  { t: D(42), src: 'desktop', from: { s: 1.0, x: 0.5, y: 0.5 }, to: { s: 1.12, x: 0.5, y: 0.5 }, word: 'Desktop.' }, //  80.53
  { t: D(42) + Q, src: 'desktop', from: { s: 1.6, x: 0.5, y: 0.5 }, to: { s: 1.75, x: 0.5, y: 0.5 } },
  { t: D(42) + 2 * Q, src: 'popover', from: { s: 1.0, x: 0.5, y: 0.45 }, to: { s: 1.08, x: 0.5, y: 0.5 }, word: 'Menu bar.', fit: true },
  { t: D(42) + 3 * Q, src: 'popover', from: { s: 1.9, x: 0.5, y: 0.3 }, to: { s: 2.05, x: 0.5, y: 0.32 }, fit: true },
  { t: D(43), src: 'desklyrics', from: { s: 1.0, x: 0.5, y: 0.5 }, to: { s: 1.18, x: 0.56, y: 0.48 }, word: 'Lyrics.' }, // 82.38, panel opens on the line
  { t: D(43) + 2 * Q, src: 'lyricslate', from: { s: 1.5, x: 0.62, y: 0.4 }, to: { s: 1.35, x: 0.6, y: 0.4 } },
];

export const VelvetCut: React.FC = () => (
  <AbsoluteFill style={{ background: '#000' }}>
    <Audio src={staticFile('song.mp3')} startFrom={Math.round(START * CUT_FPS)} volume={(f) => interpolate(f, [CUT_FRAMES - 20, CUT_FRAMES], [1, 0], clamp)} />
    {BEATS.map((b, i) => {
      const next = i + 1 < BEATS.length ? BEATS[i + 1].t : END_CARD;
      const from = fr(b.t), len = fr(next) - from;
      return (
        <Sequence key={i} from={from} durationInFrames={len}>
          <Cut src={b.src} at={b.t} len={len} from={b.from} to={b.to} hard={b.hard} fit={b.fit} />
          {b.word && <Word>{b.word}</Word>}
          {b.hard && <Flash />}
        </Sequence>
      );
    })}
    <Sequence from={fr(END_CARD)} durationInFrames={fr(END) - fr(END_CARD)}>
      <EndCard len={fr(END) - fr(END_CARD)} />
      <Flash strength={0.35} />
    </Sequence>
  </AbsoluteFill>
);
