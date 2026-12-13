import { useLevels } from "../hooks/useVelvet";

interface Props {
  playing: boolean;
  height?: number;
  className?: string;
}

const BARS = 5;
const SHAPE = [0.55, 0.8, 1, 0.8, 0.55];

export function Waveform({ playing, height = 16, className = "" }: Props) {
  const levels = useLevels();
  const live = playing && levels.signalPresent;
  const bar = 3;
  const gap = 2;
  return (
    <div
      className={`flex shrink-0 items-center transition-opacity duration-300 ${live ? "opacity-90" : "opacity-40"} ${className}`}
      style={{ height, gap, width: BARS * bar + (BARS - 1) * gap }}
      aria-hidden="true"
    >
      {SHAPE.map((shape, i) => {
        const n = levels.levels.length;
        const raw = n ? levels.levels[Math.floor((i * n) / BARS)] ?? 0 : 0;
        const v = live ? Math.max(0.18, Math.min(1, raw) * shape) : 0;
        const h = Math.max(bar, Math.round(v * height));
        return (
          <span
            key={i}
            className="block rounded-full bg-white"
            style={{ width: bar, height: h, transition: "height 120ms ease-out" }}
          />
        );
      })}
    </div>
  );
}
