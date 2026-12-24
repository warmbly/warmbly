import { createContext, useContext } from "react";

/** Whose sign-in is drawn: Warmbly's own page, or an agency's branded one, which takes its accent colour. */
export const AuthSurfaceContext = createContext<"main" | "agency">("main");

export const useAuthSurface = () => useContext(AuthSurfaceContext);
