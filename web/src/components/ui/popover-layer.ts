import { createContext } from "react";

// Portals keep React context, so each nested picker sits above its menu and below confirmations (200).
export const PopoverLayer = createContext(150);
