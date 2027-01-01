let supported: boolean | null = null;

// MapLibre throws without WebGL2: graphics acceleration off, or a blocked driver.
export function hasWebGL2(): boolean {
    if (supported === null) {
        const gl = document.createElement("canvas").getContext("webgl2");
        supported = gl !== null;
        gl?.getExtension("WEBGL_lose_context")?.loseContext();
    }
    return supported;
}
