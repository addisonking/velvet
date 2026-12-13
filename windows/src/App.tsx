import { useEffect, useState } from "react";
import { useVelvet } from "./hooks/useVelvet";
import { PopoverView } from "./views/PopoverView";
import { MenuView } from "./views/MenuView";
import { SettingsView } from "./views/SettingsView";
import { PillView } from "./views/PillView";
import { DesktopBackdropView } from "./views/DesktopBackdropView";
import { DesktopArtworkView } from "./views/DesktopArtworkView";
import { LockScreenView } from "./views/LockScreenView";

function currentRoute(): string {
  return window.location.hash.replace(/^#\/?/, "").split("?")[0] || "popover";
}

export function App() {
  const [route, setRoute] = useState(currentRoute);
  const state = useVelvet();

  useEffect(() => {
    const onHash = () => setRoute(currentRoute());
    window.addEventListener("hashchange", onHash);
    return () => window.removeEventListener("hashchange", onHash);
  }, []);

  // Transparent windows must not get Chromium's dark canvas behind the page.
  useEffect(() => {
    const transparent = route === "pill" || route.startsWith("desktop-");
    document.documentElement.style.colorScheme = transparent ? "normal" : "dark";
  }, [route]);

  switch (route) {
    case "menu":
      return <MenuView state={state} />;
    case "settings":
      return <SettingsView state={state} />;
    case "pill":
      return <PillView state={state} />;
    case "desktop-backdrop":
      return <DesktopBackdropView state={state} />;
    case "desktop-artwork":
      return <DesktopArtworkView state={state} />;
    case "lock":
      return <LockScreenView state={state} />;
    case "popover":
    default:
      return <PopoverView state={state} />;
  }
}
