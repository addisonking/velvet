import React from 'react';
import { AbsoluteFill, Audio, Easing, Img, Sequence, interpolate, spring, staticFile, useCurrentFrame, useVideoConfig } from 'remotion';
import { END, FPS, T, f } from './timing';

const FONT = '"SF Pro Display", -apple-system, system-ui, sans-serif';
const clamp = { extrapolateLeft: 'clamp', extrapolateRight: 'clamp' } as const;
const ease = Easing.bezier(0.22, 1, 0.36, 1);

// shared glow so every scene sits in the same light
const Glow: React.FC<{ strength?: number }> = ({ strength = 0.55 }) => (
  <AbsoluteFill style={{ background: '#000' }}>
    <Img
      src={staticFile('cover.jpg')}
      style={{ position: 'absolute', inset: '-20%', width: '140%', height: '140%', objectFit: 'cover', filter: 'blur(120px) saturate(1.5)', opacity: strength }}
    />
    <AbsoluteFill style={{ background: 'radial-gradient(ellipse at center, transparent 30%, rgba(0,0,0,0.7) 100%)' }} />
  </AbsoluteFill>
);

const GlassPill: React.FC<{ children: React.ReactNode; duration: number; delay?: number; size?: number }> = ({ children, duration, delay = 8, size = 30 }) => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const enter = spring({ frame: frame - delay, fps, config: { damping: 200, mass: 0.6 } });
  const exit = interpolate(frame, [duration - 10, duration], [1, 0], clamp);
  const o = Math.min(enter, exit);
  return (
    <div
      style={{
        position: 'absolute', left: '50%', bottom: 34,
        transform: `translate(-50%, ${(1 - enter) * 26}px) scale(${0.96 + enter * 0.04})`,
        opacity: o, filter: `blur(${(1 - enter) * 8}px)`,
        padding: `${size * 0.5}px ${size * 1.05}px`, borderRadius: 999,
        background: 'linear-gradient(180deg, rgba(255,255,255,0.20), rgba(255,255,255,0.06))',
        backdropFilter: 'blur(28px) saturate(1.8)', WebkitBackdropFilter: 'blur(28px) saturate(1.8)',
        border: '1px solid rgba(255,255,255,0.30)',
        boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.45), inset 0 -1px 0 rgba(255,255,255,0.08), 0 18px 50px rgba(0,0,0,0.45)',
        color: 'white', fontFamily: FONT, fontSize: size, fontWeight: 600, letterSpacing: -0.3, whiteSpace: 'nowrap',
      }}
    >
      {children}
    </div>
  );
};

type Cam = { s: number; x: number; y: number }; // scale + focus point (0..1 of the screen)

// a real Velvet render presented as a floating display, with a camera move over the whole shot
const Shot: React.FC<{ src: string; duration: number; from: Cam; to: Cam; punch?: boolean }> = ({ src, duration, from, to, punch }) => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const p = interpolate(frame, [0, duration], [0, 1], { ...clamp, easing: Easing.bezier(0.33, 0, 0.2, 1) });
  const s = from.s + (to.s - from.s) * p;
  const fx = from.x + (to.x - from.x) * p;
  const fy = from.y + (to.y - from.y) * p;
  const arrive = spring({ frame, fps, config: { damping: 22, mass: 0.7, stiffness: punch ? 220 : 120 } });
  const settle = punch ? 1 + (1 - arrive) * 0.14 : 1 + (1 - arrive) * 0.05;
  const W = 1440, H = Math.round(1440 * (1964 / 3024));
  // move the focus point toward frame center as we zoom
  const tx = (0.5 - fx) * W * (s - 1);
  const ty = (0.5 - fy) * H * (s - 1);
  return (
    <AbsoluteFill style={{ opacity: interpolate(frame, [0, 7], [0, 1], clamp) }}>
      <Glow />
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center' }}>
        <div
          style={{
            width: W, height: H, borderRadius: 26, overflow: 'hidden', position: 'relative',
            transform: `translate(${tx}px, ${ty}px) scale(${s * settle})`,
            filter: `blur(${(1 - arrive) * (punch ? 10 : 6)}px)`,
            boxShadow: '0 40px 120px rgba(0,0,0,0.65), 0 0 0 1px rgba(255,255,255,0.14)',
          }}
        >
          <Img src={staticFile(`shots/${src}`)} style={{ width: '100%', height: '100%', display: 'block' }} />
          {/* glass sheen across the display */}
          <div style={{ position: 'absolute', inset: 0, background: 'linear-gradient(115deg, rgba(255,255,255,0.10) 0%, rgba(255,255,255,0) 28%, rgba(255,255,255,0) 70%, rgba(255,255,255,0.05) 100%)' }} />
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

// slim → regular → artwork, morphing on "one, two, three"
const MINI = [
  { src: 'mini0-player.png', h: 138, r: 38 },
  { src: 'mini1-player.png', h: 324, r: 56 },
  { src: 'mini2-player.png', h: 998, r: 56 },
];
const MiniMorph: React.FC<{ steps: number[]; scale?: number }> = ({ steps, scale = 0.92 }) => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  let h = MINI[0].h, r = MINI[0].r;
  const springs = steps.map((st) => spring({ frame: frame - st, fps, config: { damping: 18, mass: 0.8, stiffness: 170 } }));
  for (let i = 1; i < MINI.length; i++) {
    h += (MINI[i].h - MINI[i - 1].h) * springs[i];
    r += (MINI[i].r - MINI[i - 1].r) * springs[i];
  }
  const appear = springs[0];
  return (
    <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center' }}>
      <div
        style={{
          width: 684, height: h, borderRadius: r, overflow: 'hidden', position: 'relative',
          transform: `scale(${scale * (0.85 + appear * 0.15)})`, opacity: appear,
          boxShadow: '0 30px 90px rgba(0,0,0,0.55), 0 0 0 1px rgba(255,255,255,0.16)',
        }}
      >
        {MINI.map((m, i) => {
          const on = i === 0 ? 1 - (springs[1] ?? 0) : i === MINI.length - 1 ? springs[i] : springs[i] * (1 - springs[i + 1]);
          return <Img key={m.src} src={staticFile(`shots/${m.src}`)} style={{ position: 'absolute', top: 0, left: 0, width: 684, height: m.h, opacity: Math.min(1, Math.max(0, on * 1.6 - 0.3)) }} />;
        })}
      </div>
    </AbsoluteFill>
  );
};

const Flash: React.FC<{ at: number; strength?: number }> = ({ at, strength = 0.55 }) => {
  const frame = useCurrentFrame();
  const o = interpolate(frame, [at, at + 2, at + 14], [0, strength, 0], clamp);
  return <AbsoluteFill style={{ background: 'white', opacity: o, pointerEvents: 'none' }} />;
};

// glass tile with velvet's waveform bars bouncing to the beat
const GlassTile: React.FC<{ frame: number; style?: React.CSSProperties }> = ({ frame, style }) => {
  const beat = (frame / FPS) / 0.4615;
  const bars = [0.55, 0.8, 1, 0.7, 0.45].map((b, i) => {
    const pulse = Math.pow(Math.max(0, Math.cos((beat + i * 0.13) * Math.PI)), 6);
    return 0.35 + b * (0.4 + 0.6 * pulse);
  });
  return (
    <div
      style={{
        width: 200, height: 200, borderRadius: 50, display: 'flex', alignItems: 'center', justifyContent: 'center', gap: 13,
        background: 'linear-gradient(160deg, rgba(255,255,255,0.28), rgba(255,255,255,0.05) 55%, rgba(255,255,255,0.12))',
        backdropFilter: 'blur(30px) saturate(1.8)', border: '1px solid rgba(255,255,255,0.35)',
        boxShadow: 'inset 0 2px 0 rgba(255,255,255,0.5), inset 0 -2px 6px rgba(255,255,255,0.08), 0 30px 80px rgba(0,0,0,0.5)',
        ...style,
      }}
    >
      {bars.map((h, i) => (
        <div key={i} style={{ width: 16, height: 110 * h, borderRadius: 8, background: 'white', boxShadow: '0 0 18px rgba(255,255,255,0.35)' }} />
      ))}
    </div>
  );
};

const EndCard: React.FC<{ duration: number }> = ({ duration }) => {
  const frame = useCurrentFrame();
  const { fps } = useVideoConfig();
  const icon = spring({ frame, fps, config: { damping: 14, mass: 0.7, stiffness: 140 } });
  const word = spring({ frame: frame - 8, fps, config: { damping: 200 } });
  const line = spring({ frame: frame - 22, fps, config: { damping: 200 } });
  const fade = interpolate(frame, [duration - 24, duration], [1, 0], clamp);
  return (
    <AbsoluteFill style={{ opacity: Math.min(interpolate(frame, [0, 8], [0, 1], clamp), fade) }}>
      <Glow strength={0.7} />
      <AbsoluteFill style={{ alignItems: 'center', justifyContent: 'center', flexDirection: 'column', gap: 30, fontFamily: FONT, color: 'white' }}>
        <GlassTile frame={frame} style={{ transform: `scale(${0.6 + icon * 0.4})`, opacity: icon }} />
        <div style={{ fontSize: 132, fontWeight: 700, letterSpacing: -4, opacity: word, transform: `translateY(${(1 - word) * 30}px)`, filter: `blur(${(1 - word) * 10}px)` }}>Velvet</div>
        <div style={{ fontSize: 38, fontWeight: 500, letterSpacing: -0.5, color: 'rgba(255,255,255,0.72)', opacity: line, transform: `translateY(${(1 - line) * 20}px)` }}>
          Now playing, everywhere on your Mac.
        </div>
        <div style={{ marginTop: 16, opacity: line }}>
          <div
            style={{
              padding: '16px 34px', borderRadius: 999, fontSize: 26, fontWeight: 600, letterSpacing: -0.2,
              background: 'linear-gradient(180deg, rgba(255,255,255,0.20), rgba(255,255,255,0.06))',
              backdropFilter: 'blur(28px) saturate(1.8)', border: '1px solid rgba(255,255,255,0.30)',
              boxShadow: 'inset 0 1px 0 rgba(255,255,255,0.45), 0 18px 50px rgba(0,0,0,0.4)',
            }}
          >
            Lock Screen · Desktop · Mini Player · Lyrics
          </div>
        </div>
      </AbsoluteFill>
    </AbsoluteFill>
  );
};

const IntroGlow: React.FC<{ at: number }> = ({ at }) => {
  const frame = useCurrentFrame();
  return (
    <AbsoluteFill style={{ opacity: interpolate(frame, [at - 10, at + 6], [0, 1], clamp) }}>
      <Glow strength={0.45} />
    </AbsoluteFill>
  );
};

const seg = (a: number, b: number) => ({ from: f(a), durationInFrames: f(b) - f(a) });

export const Hype: React.FC = () => {
  const total = f(END);
  return (
    <AbsoluteFill style={{ background: '#000' }}>
      <Audio src={staticFile('song.mp3')} volume={(fr) => interpolate(fr, [total - f(0.9), total], [1, 0], clamp)} />

      {/* one, two, three */}
      <Sequence {...seg(0, T.lock)}>
        <IntroGlow at={f(T.one)} />
        <MiniMorph steps={[f(T.one), f(T.two), f(T.three)]} />
      </Sequence>

      <Sequence {...seg(T.lock, T.lyrics)}>
        <Shot src="lock.png" duration={f(T.lyrics - T.lock)} from={{ s: 0.98, x: 0.5, y: 0.5 }} to={{ s: 1.06, x: 0.5, y: 0.46 }} />
        <GlassPill duration={f(T.lyrics - T.lock)}>Your Lock Screen, but it’s the album.</GlassPill>
      </Sequence>

      <Sequence {...seg(T.lyrics, T.desktop)}>
        <Shot src="lyrics-eyes.png" duration={f(T.desktop - T.lyrics)} from={{ s: 1.5, x: 0.6, y: 0.37 }} to={{ s: 1.18, x: 0.56, y: 0.4 }} />
        <GlassPill duration={f(T.desktop - T.lyrics)}>Time-synced lyrics</GlassPill>
      </Sequence>

      <Sequence {...seg(T.desktop, T.desktopLyrics)}>
        <Shot src="desktop.png" duration={f(T.desktopLyrics - T.desktop)} from={{ s: 1.0, x: 0.5, y: 0.5 }} to={{ s: 1.12, x: 0.5, y: 0.5 }} />
        <GlassPill duration={f(T.desktopLyrics - T.desktop)}>Your desktop, too</GlassPill>
      </Sequence>

      <Sequence {...seg(T.desktopLyrics, T.mini)}>
        <Shot src="desktop-lyrics.png" duration={f(T.mini - T.desktopLyrics)} from={{ s: 1.08, x: 0.5, y: 0.5 }} to={{ s: 1.42, x: 0.62, y: 0.43 }} />
        <GlassPill duration={f(T.mini - T.desktopLyrics)}>Sing along anywhere</GlassPill>
      </Sequence>

      <Sequence {...seg(T.mini, T.drop)}>
        <Glow strength={0.5} />
        <MiniMorph steps={[0, f(0.92), f(1.62)]} scale={0.88} />
        <GlassPill duration={f(T.drop - T.mini)} delay={2}>Real Liquid Glass</GlassPill>
      </Sequence>

      <Sequence {...seg(T.drop, T.end)}>
        <Shot src="lyrics-mind.png" punch duration={f(T.end - T.drop)} from={{ s: 1.45, x: 0.62, y: 0.37 }} to={{ s: 1.2, x: 0.58, y: 0.4 }} />
        <Flash at={0} />
      </Sequence>

      <Sequence {...seg(T.end, END)}>
        <EndCard duration={f(END - T.end)} />
      </Sequence>
    </AbsoluteFill>
  );
};
