// The product tour, opened from the start screen or the profile menu. The tour
// itself is its own chunk, so the dashboard pays nothing for it until it plays.

import { Suspense, lazy, useEffect } from "react";
import { AnimatePresence } from "framer-motion";
import { useAppStore } from "@/stores";
import { currentPortal } from "@/lib/portal";
import { billingPreview } from "./tourUi";

const ProductTour = lazy(() => import("./ProductTour"));

export default function ProductTourHost() {
    const open = useAppStore((s) => s.productTourOpen);
    const setOpen = useAppStore((s) => s.setProductTourOpen);
    // Waits for the workspace, so a preview never plays over the redirect to /select-org.
    const orgId = useAppStore((s) => s.currentOrganization?.id ?? "");

    // The tour introduces the service by name, which an agency's portal domain never shows.
    const onPortal = currentPortal().portal;

    useEffect(() => {
        if (!onPortal && orgId && billingPreview() !== null) setOpen(true);
    }, [orgId, setOpen, onPortal]);

    return (
        <Suspense fallback={null}>
            <AnimatePresence>{open && !onPortal && <ProductTour key="tour" />}</AnimatePresence>
        </Suspense>
    );
}
