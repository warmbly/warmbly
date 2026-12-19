import React from "react";

// Flex layout limits the two Unibox editors to the space left by the conversation.
// Use the browser's intrinsic size there, measuring only on older browsers or for a row cap.
export function useFitTextarea(
    ref: React.RefObject<HTMLTextAreaElement | null>,
    value: string | undefined,
    maxRows?: number,
) {
    const mounted = value !== undefined;
    const intrinsic = !maxRows && globalThis.CSS?.supports?.("field-sizing", "content");
    const fit = React.useCallback(() => {
        const el = ref.current;
        if (!el || intrinsic) return;
        const top = el.scrollTop;
        el.style.height = "auto";
        const style = getComputedStyle(el);
        const line = parseFloat(style.lineHeight) || 18;
        const padding = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom);
        const border = el.offsetHeight - el.clientHeight;
        const max = maxRows ? line * maxRows + padding : Infinity;
        el.style.height = `${Math.min(el.scrollHeight, max) + border}px`;
        if (el.scrollTop !== top) el.scrollTop = top;
    }, [maxRows, ref, intrinsic]);
    React.useLayoutEffect(fit, [value, fit]);
    // A narrower field wraps onto more lines; refit on width changes only, since fitting sets the height.
    React.useEffect(() => {
        const el = ref.current;
        if (!mounted || !el || typeof ResizeObserver === "undefined" || intrinsic) return;
        let width = el.clientWidth;
        const observer = new ResizeObserver(() => {
            if (el.clientWidth === width) return;
            width = el.clientWidth;
            fit();
        });
        observer.observe(el);
        return () => observer.disconnect();
    }, [fit, ref, mounted, intrinsic]);
}
