import { useStageVisible, type VelvetState } from "../hooks/useVelvet";
import { AmbientBackdrop } from "../components/AmbientBackdrop";

export function DesktopBackdropView({ state }: { state: VelvetState }) {
  const { track, prefs } = state;
  const stageVisible = useStageVisible("velvet:desktop-stage", true);

  return (
    <div
      className="pointer-events-none fixed inset-0 select-none transition-opacity duration-500 ease-out"
      style={{ opacity: stageVisible ? 1 : 0 }}
    >
      <AmbientBackdrop
        artwork={track.hasTrack ? track.artworkDataUrl : null}
        palette={track.palette}
        animated={prefs.animatedArtwork && track.isPlaying}
      />
    </div>
  );
}
