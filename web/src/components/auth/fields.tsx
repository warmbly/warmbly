import React, { useEffect, useId, useRef, useState } from "react";
import { AnimatePresence, motion } from "motion/react";

import { InputOTP, InputOTPGroup, InputOTPSlot } from "@/components/ui/input-otp";
import { usePasswordStrength } from "@/hooks/usePasswordStrength";
import { cn } from "@/lib/utils";
import { AUTH_INPUT, AUTH_LABEL } from "./styles";
import { useAuthSurface } from "./surface";

export function AuthHeading({ title, children }: { title: React.ReactNode; children?: React.ReactNode }) {
    const agency = useAuthSurface() === "agency";
    return (
        <div>
            <h1
                className={cn(
                    "text-balance font-medium tracking-[-0.035em] text-slate-900 [overflow-wrap:anywhere]",
                    agency ? "text-[26px] leading-8" : "text-[30px] leading-9 min-[900px]:text-[34px] min-[900px]:leading-10",
                )}
            >
                {title}
            </h1>
            {children && <p className="mt-2 text-pretty text-[15.5px] leading-[23px] text-slate-500">{children}</p>}
        </div>
    );
}

export function FieldError({ message, id }: { message?: string; id?: string }) {
    return (
        <AnimatePresence>
            {message && (
                <motion.p
                    id={id}
                    role="alert"
                    initial={{ opacity: 0, y: -4 }}
                    animate={{ opacity: 1, y: 0 }}
                    exit={{ opacity: 0, y: -4 }}
                    transition={{ duration: 0.2 }}
                    className="mt-2 text-[13.5px] leading-5 text-rose-600 [overflow-wrap:anywhere]"
                >
                    {message}
                </motion.p>
            )}
        </AnimatePresence>
    );
}

/** A labelled input with its own error line; `aside` sits on the label's row. */
export function AuthField({
    label,
    error,
    aside,
    children,
    className,
    ...input
}: React.ComponentProps<"input"> & { label: string; error?: string; aside?: React.ReactNode }) {
    const id = useId();
    return (
        <div>
            <div className="flex items-baseline justify-between gap-3">
                <label htmlFor={id} className={AUTH_LABEL}>{label}</label>
                {aside}
            </div>
            <input id={id} aria-invalid={!!error} aria-describedby={error ? `${id}-error` : undefined} className={cn(AUTH_INPUT, className)} {...input} />
            <FieldError id={`${id}-error`} message={error} />
            {children}
        </div>
    );
}

/** Six boxes for a one-time code, with their error line. `error` clears them so the next try starts clean. */
export function CodeField({
    label,
    value,
    onChange,
    onComplete,
    disabled,
    error,
}: {
    label: string;
    value: string;
    onChange: (value: string) => void;
    onComplete?: (value: string) => void;
    disabled?: boolean;
    error?: string;
}) {
    const id = useId();
    const box = useRef<HTMLDivElement>(null);
    useEffect(() => {
        if (disabled || !error) return;
        onChange("");
        box.current?.querySelector("input")?.focus();
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [error, disabled]);

    return (
        <div ref={box}>
            <InputOTP
                aria-label={label}
                aria-invalid={!!error}
                aria-describedby={error ? id : undefined}
                maxLength={6}
                value={value}
                autoFocus
                disabled={disabled}
                pushPasswordManagerStrategy="none"
                onChange={(next) => {
                    onChange(next);
                    if (next.length === 6 && next !== value) onComplete?.(next);
                }}
                containerClassName="w-full"
            >
                <InputOTPGroup className="grid w-full grid-cols-6 gap-2">
                    {[0, 1, 2, 3, 4, 5].map((i) => (
                        <InputOTPSlot
                            key={i}
                            index={i}
                            className="h-[58px] w-full rounded-xl border border-slate-300 bg-white text-[23px] font-medium text-slate-900 shadow-none first:rounded-xl last:rounded-xl data-[active=true]:border-sky-400 data-[active=true]:ring-4 data-[active=true]:ring-sky-400/20"
                        />
                    ))}
                </InputOTPGroup>
            </InputOTP>
            <FieldError id={id} message={error} />
        </div>
    );
}

const STRENGTH = [
    { label: "Weak", color: "bg-red-400", width: "25%" },
    { label: "Weak", color: "bg-red-400", width: "25%" },
    { label: "Fair", color: "bg-amber-400", width: "50%" },
    { label: "Good", color: "bg-sky-400", width: "75%" },
    { label: "Strong", color: "bg-emerald-400", width: "100%" },
] as const;

export function PasswordStrength({ password }: { password: string }) {
    const { evaluate } = usePasswordStrength();
    const [strength, setStrength] = useState<{ score: 0 | 1 | 2 | 3 | 4; warning: string }>({ score: 0, warning: "" });

    useEffect(() => {
        if (!password) return;
        let cancelled = false;
        evaluate(password).then((r) => { if (!cancelled) setStrength({ score: r.score, warning: r.warning }); });
        return () => { cancelled = true; };
    }, [password, evaluate]);

    if (!password) return null;
    const level = STRENGTH[strength.score];
    return (
        <div className="mt-2.5 space-y-1.5">
            <div className="h-1 w-full overflow-hidden rounded-full bg-slate-100">
                <motion.div
                    className={`h-full rounded-full ${level.color}`}
                    initial={{ width: 0 }}
                    animate={{ width: level.width }}
                    transition={{ duration: 0.35, ease: "easeOut" }}
                />
            </div>
            <p className="text-[12.5px] text-slate-500">{level.label} password</p>
            {strength.warning && <p className="text-[12.5px] text-rose-600">{strength.warning}</p>}
        </div>
    );
}
