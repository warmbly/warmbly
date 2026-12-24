import React from "react";
import { ArrowRight, Loader2Icon } from "lucide-react";
import { cn } from "@/lib/utils";
import { useAuthSurface } from "./surface";

/** The one button of the auth pages: label on the left, icon on the right. */
export default function AuthButton({
    children,
    loading = false,
    variant = "primary",
    icon,
    badge,
    type = "submit",
    className,
    ...rest
}: Omit<React.ComponentProps<"button">, "children"> & {
    children: React.ReactNode;
    loading?: boolean;
    variant?: "primary" | "secondary";
    icon?: React.ReactNode;
    badge?: React.ReactNode;
}) {
    const agency = useAuthSurface() === "agency";
    const primary = variant === "primary";
    return (
        <button
            {...rest}
            type={type}
            disabled={loading || rest.disabled}
            aria-busy={loading}
            className={cn(
                "flex h-12 w-full cursor-pointer items-center gap-3 rounded-3xl px-5 text-left text-[14.5px] font-medium outline-none transition-[background-color,transform] duration-150",
                "focus-visible:ring-4 focus-visible:ring-sky-400/35 active:scale-[0.988] disabled:pointer-events-none",
                primary
                    ? agency
                        ? "theme-solid bg-sky-600 text-white hover:bg-sky-700"
                        : "theme-solid bg-[#0b1220] text-white hover:bg-[#1c2638]"
                    : "bg-slate-100 text-slate-900 hover:bg-slate-200/80",
                className,
            )}
        >
            <span className="min-w-0 flex-1 truncate">{children}</span>
            {badge && <span className={cn("shrink-0 text-[11.5px]", primary ? "text-white/70" : "text-slate-500")}>{badge}</span>}
            <span aria-hidden className="grid size-[18px] shrink-0 place-items-center [&_svg]:size-[17px]">
                {loading ? <Loader2Icon className="animate-spin" /> : (icon ?? <ArrowRight strokeWidth={1.75} />)}
            </span>
        </button>
    );
}
