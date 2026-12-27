// Shared visual tokens for the auth surfaces.

export const AUTH_INPUT =
    "h-12 w-full rounded-xl border border-slate-300 bg-white px-[15px] text-[16px] text-slate-900 placeholder:text-slate-400 outline-none transition-[border-color,box-shadow] duration-150 focus:border-sky-400 focus:ring-4 focus:ring-sky-400/20";

export const AUTH_LABEL = "mb-2 block text-[13.5px] font-medium text-slate-900";

const FOCUS = "outline-none rounded-sm focus-visible:ring-4 focus-visible:ring-sky-400/35";

/** A secondary action under a form. */
export const AUTH_QUIET = `cursor-pointer text-[13.5px] text-slate-500 transition-colors hover:text-slate-900 disabled:cursor-default disabled:text-slate-400 ${FOCUS}`;

/** A link inside a sentence. */
export const AUTH_LINK = `cursor-pointer font-medium text-slate-900 underline-offset-4 hover:underline ${FOCUS}`;
