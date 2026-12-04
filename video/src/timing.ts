// every cut lives here, in seconds of song time (OUT OF MY MIND starts at 0).
// the beat is a 1.846s bar (~130 bpm); downbeats measured from the track.
export const FPS = 60;
export const BAR = 1.8458;
export const downbeat = (n: number) => 3.004 + n * BAR;

export const T = {
  one: 0.87,
  two: 1.56,
  three: 2.29,
  lock: downbeat(0), //            3.00  "this can't be real"
  lyrics: downbeat(2), //          6.70  "i can't believe my eyes"
  desktop: downbeat(4), //        10.39  "this can't be real"
  desktopLyrics: downbeat(6), //  14.08  "i can't believe my eyes"
  mini: downbeat(8), //           17.77
  drop: 20.02, //                        "must be out of my mind"
  end: downbeat(11), //           23.31  "i ain't felt this way in a long time"
};
export const END = 27.7;
export const f = (s: number) => Math.round(s * FPS);
