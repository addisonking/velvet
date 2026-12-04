import { Composition } from 'remotion';
import { Hype } from './Hype';
import { FPS, END } from './timing';
import { VelvetCut, CUT_FPS, CUT_FRAMES } from './Cut';

export const Root = () => (
  <>
    <Composition id="VelvetHype" component={Hype} durationInFrames={Math.round(END * FPS)} fps={FPS} width={1920} height={1080} />
    <Composition id="VelvetCut" component={VelvetCut} durationInFrames={CUT_FRAMES} fps={CUT_FPS} width={1920} height={1080} />
  </>
);
