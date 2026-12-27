// Right-side AI assistant workspace. Persistent across routes, opened from the
// header spark button or Cmd+I. A real multi-conversation surface: several
// chats run as tabs (each streams its own tool-using agent over SSE), a history
// rail lists past sessions, the panel expands to a full-width workspace, and
// minimizing docks it into a bottom-right status bar while runs keep going.
//
// Tab state (including the unsent composer draft) lives in the store
// (agentSlice) so tabs survive the panel closing and a background run keeps
// streaming into its tab while you read another. Reopening a past conversation
// rehydrates its transcript from the server. Draft artifacts open the real editors.

import React from "react";
import { motion } from "framer-motion";
import { useLocation, useNavigate } from "@tanstack/react-router";
import {
    XIcon,
    ArrowUpIcon,
    ArrowDownIcon,
    SquareIcon,
    PlusIcon,
    AlertTriangleIcon,
    Maximize2Icon,
    Minimize2Icon,
    MinusIcon,
    ChevronUpIcon,
    ClockIcon,
    PanelLeftIcon,
    PanelRightIcon,
    PictureInPicture2Icon,
    SearchIcon,
    Trash2Icon,
} from "lucide-react";
import { useQueryClient } from "@tanstack/react-query";
import { useConfirm } from "@/hooks/context/confirm";
import { usePermission } from "@/hooks/usePermission";
import { capturePointerDrag, useResizablePane } from "@/hooks/useResizablePane";
import { dispatchPanelShortcut } from "@/hooks/useKeyboardShortcuts";
import useAiMetered from "@/hooks/useAiMetered";
import { openInsufficientBalance } from "@/lib/insufficientBalance";
import { fmtUsd } from "@/lib/money";
import { cn } from "@/lib/utils";
import { hrefTarget, parseSearch } from "@/lib/routerSearch";
import { useAppStore } from "@/stores";
import {
    AGENT_FLOAT_MIN_W,
    AGENT_FLOAT_MAX_W,
    AGENT_FLOAT_MIN_H,
    AGENT_MIN_WIDTH,
    AGENT_DEFAULT_WIDTH,
    agentDockedMaxWidth,
    type AgentFloatRect,
    type AgentTab,
    type AgentTurn,
    type AgentToolStep,
    type AgentBlock,
} from "@/stores/slices/agentSlice";
import createAgentSession from "@/lib/api/client/app/agent/createAgentSession";
import deleteAgentSession from "@/lib/api/client/app/agent/deleteAgentSession";
import clearAgentSessions from "@/lib/api/client/app/agent/clearAgentSessions";
import getAgentMessages from "@/lib/api/client/app/agent/getAgentMessages";
import streamAgentRun from "@/lib/api/client/app/agent/streamAgentRun";
import useAgentSessions from "@/lib/api/hooks/app/agent/useAgentSessions";
import Markdown from "./Markdown";
import AgentMark from "./AgentMark";
import { ActivityTrace, ApprovalCard, Elapsed, WorkingStatus } from "./AgentActivity";
import { pulseAgent } from "./agentPulse";
import RemieSuggestions from "./RemieSuggestions";
import { Kbd } from "@/components/ui/shortcut-tooltip";
import type {
    AgentStreamEvent,
    AgentSession,
    AgentHydratedTurn,
} from "@/lib/api/models/app/agent/Agent";

// Per-run abort controllers, keyed by tab. Kept module-level (not serializable)
// so the store stays clean; a page reload drops them along with the run.
const aborts = new Map<string, AbortController>();
// When each tab's current run began, for the elapsed timer. Same lifetime as aborts.
const runStarts = new Map<string, number>();
// Tabs playing the dev demo, whose approvals continue the script instead of
// calling the server.
const demoTabs = new Set<string>();
const demoStarting = new Set<string>();

let mid = 0;
const nextId = () => `m${++mid}`;

function deriveTitle(text: string): string {
    const t = text.trim().replace(/\s+/g, " ");
    return t.length > 40 ? t.slice(0, 40).trimEnd() + "…" : t || "New chat";
}

// Keep the floating window fully on screen and inside its size bounds.
function clampFloatRect(r: AgentFloatRect): AgentFloatRect {
    const vw = document.documentElement.clientWidth;
    const vh = window.innerHeight;
    const w = Math.min(Math.max(r.w, AGENT_FLOAT_MIN_W), Math.min(AGENT_FLOAT_MAX_W, vw - 16));
    const h = Math.min(Math.max(r.h, AGENT_FLOAT_MIN_H), vh - 16);
    return {
        w,
        h,
        x: Math.min(Math.max(r.x, 8), vw - w - 8),
        y: Math.min(Math.max(r.y, 8), vh - h - 8),
    };
}

function defaultFloatRect(): AgentFloatRect {
    const vw = document.documentElement.clientWidth;
    const vh = window.innerHeight;
    const w = 460;
    const h = Math.min(640, vh - 48);
    return clampFloatRect({ x: vw - w - 24, y: vh - h - 24, w, h });
}

type ResizeDir = "n" | "s" | "e" | "w" | "ne" | "nw" | "se" | "sw";

export default function AgentPanel() {
    const open = useAppStore((s) => s.aiAssistantOpen);
    const setOpen = useAppStore((s) => s.setAIAssistantOpen);
    const expanded = useAppStore((s) => s.agentExpanded);
    const setExpanded = useAppStore((s) => s.setAgentExpanded);
    const minimized = useAppStore((s) => s.agentMinimized);
    const setMinimized = useAppStore((s) => s.setAgentMinimized);
    const side = useAppStore((s) => s.agentSide);
    const setSide = useAppStore((s) => s.setAgentSide);
    const width = useAppStore((s) => s.agentWidth);
    const floating = useAppStore((s) => s.agentFloating);
    const setFloating = useAppStore((s) => s.setAgentFloating);
    const floatRect = useAppStore((s) => s.agentFloatRect);
    const tabs = useAppStore((s) => s.agentTabs);
    const activeKey = useAppStore((s) => s.agentActiveKey);
    const lastRunOk = useAppStore((s) => s.agentLastRunOk);
    const visible = open && !minimized;

    // Floating is desktop-only; below sm the panel stays a full-width sheet.
    const [smUp, setSmUp] = React.useState(
        () => typeof window !== "undefined" && window.matchMedia("(min-width: 640px)").matches,
    );
    React.useEffect(() => {
        const m = window.matchMedia("(min-width: 640px)");
        const fn = () => setSmUp(m.matches);
        m.addEventListener("change", fn);
        return () => m.removeEventListener("change", fn);
    }, []);
    // The docked width is capped by the viewport as well as by its own bounds,
    // so the cap has to follow a window resize.
    const [viewportW, setViewportW] = React.useState(() => window.innerWidth);
    React.useEffect(() => {
        const fn = () => setViewportW(window.innerWidth);
        window.addEventListener("resize", fn);
        return () => window.removeEventListener("resize", fn);
    }, []);

    const isFloat = floating && !expanded && smUp;
    const rect = React.useMemo(
        () => (isFloat ? clampFloatRect(floatRect ?? defaultFloatRect()) : null),
        [isFloat, floatRect],
    );

    const navigate = useNavigate();
    const location = useLocation();
    const panelRef = React.useRef<HTMLElement>(null);
    const scrollRef = React.useRef<HTMLDivElement>(null);
    const inputRef = React.useRef<HTMLTextAreaElement>(null);
    const hydrating = React.useRef<Set<string>>(new Set());
    // Stick-to-bottom: autoscroll only while the user is pinned near the end,
    // so streaming never yanks them away from scrollback they are reading.
    const [pinned, setPinned] = React.useState(true);

    // Members without the use-AI permission have no assistant at all (the
    // header button and Cmd+I are gated too; the backend enforces it anyway).
    const canAI = usePermission("USE_AI");
    const metered = useAiMetered();

    const activeTab = tabs.find((t) => t.key === activeKey) ?? null;
    const draft = activeTab?.draft ?? "";
    const composerLocked = !activeTab?.hydrated || !!activeTab?.pending;

    // Resource string mirrors the presence shape so the agent knows what the
    // user is looking at ("this campaign", "here").
    const resource = React.useMemo(
        () => resourceFromPath(location.pathname),
        [location.pathname],
    );

    const openUrl = React.useCallback(
        (u: string) => navigate(hrefTarget(stripOrigin(u))),
        [navigate],
    );

    function scrollToBottom(behavior: ScrollBehavior = "auto") {
        const el = scrollRef.current;
        if (el) el.scrollTo({ top: el.scrollHeight, behavior });
    }

    const resizeInput = React.useCallback(() => {
        const el = inputRef.current;
        if (!el) return;
        el.style.height = "0px";
        el.style.height = Math.min(el.scrollHeight, 128) + "px";
    }, []);

    // ?agent_session=<id> (the "Open in Warmbly" link from Slack) opens that
    // conversation, then leaves the URL as it was without the parameter.
    React.useEffect(() => {
        const params = new URLSearchParams(location.searchStr);
        const sid = params.get("agent_session");
        if (sid === null) return;
        if (canAI && /^[0-9a-f-]{36}$/i.test(sid)) {
            useAppStore.getState().agentOpenSession(sid, "Conversation");
            setMinimized(false);
            setOpen(true);
        }
        params.delete("agent_session");
        const rest = params.toString();
        navigate({ to: location.pathname, search: parseSearch(rest), hash: location.hash || undefined, replace: true });
    }, [location.searchStr, location.pathname, location.hash, canAI, navigate, setOpen, setMinimized]);

    // Opening (or restoring from the dock) with no tabs starts a fresh
    // conversation; focus lands in the composer once the slide-in starts.
    React.useEffect(() => {
        if (!visible) return;
        useAppStore.getState().agentEnsureTab();
        const t = window.setTimeout(() => inputRef.current?.focus(), 80);
        return () => window.clearTimeout(t);
    }, [visible]);

    // Viewing a tab (panel open, not minimized) marks its finished runs seen.
    React.useEffect(() => {
        if (visible && activeTab?.unseen) {
            useAppStore.getState().agentPatchTab(activeTab.key, { unseen: false });
        }
    }, [visible, activeTab?.key, activeTab?.unseen]);

    // Switching tabs jumps to that conversation's latest message and refocuses
    // the composer.
    React.useEffect(() => {
        setPinned(true);
        requestAnimationFrame(() => scrollToBottom());
        if (visible) inputRef.current?.focus();
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [activeKey]);

    React.useEffect(() => {
        resizeInput();
    }, [draft, activeKey, resizeInput]);

    // Lazily rehydrate a tab opened from history (sessionId set, transcript not
    // yet loaded). Guarded so we fetch each session once; the composer stays
    // locked until the transcript is in, so a send can never race the fetch.
    React.useEffect(() => {
        if (!activeTab || !activeTab.sessionId || activeTab.hydrated) return;
        if (hydrating.current.has(activeTab.key)) return;
        const key = activeTab.key;
        const sid = activeTab.sessionId;
        hydrating.current.add(key);
        getAgentMessages(sid)
            .then((tr) => {
                useAppStore.getState().agentUpdateTab(key, (t) => ({
                    ...t,
                    turns: fromHydrated(tr.turns),
                    pending: tr.pending
                        ? {
                              toolCallId: tr.pending.tool_call_id,
                              tool: tr.pending.tool_name,
                              risk: tr.pending.risk,
                              argsSummary: tr.pending.args_summary,
                              arguments: tr.pending.arguments,
                              argumentsTruncated: tr.pending.arguments_truncated,
                              preview: tr.pending.preview,
                              alwaysAllowOffered: tr.pending.always_allow_offered,
                          }
                        : null,
                    title: tr.title || t.title,
                    freeModel: tr.free_model ?? t.freeModel,
                    hydrated: true,
                }));
            })
            .catch(() => {
                useAppStore.getState().agentUpdateTab(key, (t) => ({
                    ...t,
                    hydrated: true,
                    turns: foldEvent(t.turns, {
                        type: "error",
                        message: "Could not load this conversation.",
                    }),
                }));
            })
            .finally(() => hydrating.current.delete(key));
    }, [activeTab]);

    // A question handed over from elsewhere (askRemie) goes out as soon as the
    // panel is showing a tab that can take it.
    const queued = useAppStore((s) => s.agentQueuedPrompt);
    React.useEffect(() => {
        if (!queued || !visible || !activeTab) return;
        if (!activeTab.hydrated || activeTab.running || activeTab.pending) return;
        useAppStore.getState().agentQueuePrompt(null);
        void send(queued);
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [queued, visible, activeTab?.key, activeTab?.hydrated, activeTab?.running, activeTab?.pending]);

    // Follow new content only while pinned to the bottom.
    React.useEffect(() => {
        if (pinned) scrollToBottom();
    }, [activeTab?.turns, activeTab?.pending, pinned]);

    function onScroll() {
        const el = scrollRef.current;
        if (!el) return;
        setPinned(el.scrollHeight - el.scrollTop - el.clientHeight < 48);
    }

    // handleEvent applies one stream event to a tab. Live SSE runs and the
    // dev demo both feed it, so the demo exercises the real rendering path.
    function handleEvent(tabKey: string, ev: AgentStreamEvent) {
        const s = useAppStore.getState();
        if (ev.type === "iteration") {
            s.agentPatchTab(tabKey, {
                ...(typeof ev.balance_usd === "number"
                    ? { balanceUsd: ev.balance_usd }
                    : {}),
                ...(typeof ev.budget === "number" ? { budget: ev.budget } : {}),
                ...(typeof ev.iteration === "number"
                    ? { iteration: ev.iteration }
                    : {}),
                ...(ev.free_model ? { freeModel: true } : {}),
            });
            return;
        }
        if (ev.type === "approval_required") {
            s.agentPatchTab(tabKey, {
                pending: {
                    toolCallId: ev.tool_call_id || "",
                    tool: ev.tool || "",
                    risk: ev.risk || "write",
                    argsSummary: ev.args_summary,
                    arguments: ev.arguments,
                    argumentsTruncated: ev.arguments_truncated,
                    preview: ev.preview,
                    alwaysAllowOffered: ev.always_allow_offered,
                },
            });
            return;
        }
        if (ev.type === "done") {
            if (typeof ev.balance_usd === "number") {
                s.agentPatchTab(tabKey, { balanceUsd: ev.balance_usd });
            }
            return;
        }
        s.agentUpdateTab(tabKey, (t) => ({
            ...t,
            turns: foldEvent(t.turns, ev),
        }));
        if (ev.type === "error" && typeof ev.balance_usd === "number") {
            s.agentPatchTab(tabKey, { balanceUsd: ev.balance_usd });
        }
        if (ev.type === "error" && ev.code === "insufficient_credits") openInsufficientBalance();
    }

    function beginRun(tabKey: string): AbortController {
        if (!runStarts.has(tabKey)) runStarts.set(tabKey, Date.now());
        useAppStore
            .getState()
            .agentPatchTab(tabKey, { running: true, pending: null, iteration: 0 });
        const ac = new AbortController();
        aborts.set(tabKey, ac);
        return ac;
    }

    function finishRun(tabKey: string, aborted: boolean) {
        aborts.delete(tabKey);
        runStarts.delete(tabKey);
        const st = useAppStore.getState();
        // Stopped or ended on an error: the marks must not celebrate it.
        const tab = st.agentTabs.find((t) => t.key === tabKey);
        const last = tab?.turns[tab.turns.length - 1];
        const failed = last?.blocks[last.blocks.length - 1]?.kind === "error";
        st.setAgentLastRunOk(!aborted && !failed);
        st.agentPatchTab(tabKey, { running: false });
        // Finished while the user wasn't looking at this tab: flag it so the
        // tab dot, dock, and header icon can say a response is ready.
        if (!st.aiAssistantOpen || st.agentMinimized || st.agentActiveKey !== tabKey) {
            st.agentPatchTab(tabKey, { unseen: true });
        }
    }

    async function runStream(
        tabKey: string,
        path: string,
        body: Record<string, unknown>,
    ) {
        const ac = beginRun(tabKey);
        try {
            await streamAgentRun(path, body, (ev) => handleEvent(tabKey, ev), ac.signal);
        } finally {
            finishRun(tabKey, ac.signal.aborted);
        }
    }

    // Dev only: play a scripted run through handleEvent (see agentDemo.ts).
    async function playDemo(part: "open" | "approve" | "deny", tabKey = activeKey) {
        if (!import.meta.env.DEV || !tabKey || demoStarting.has(tabKey)) return;
        const tab = useAppStore.getState().agentTabs.find((t) => t.key === tabKey);
        if (!tab || tab.running) return;
        // Held across the import below, so a double click starts one demo.
        demoStarting.add(tab.key);
        const { DEMO_PROMPT, demoRun } = await import("./agentDemo").finally(() =>
            demoStarting.delete(tab.key),
        );
        if (part === "open") {
            demoTabs.add(tab.key);
            useAppStore.getState().agentUpdateTab(tab.key, (t) => ({
                ...t,
                draft: "",
                title: t.title === "New chat" ? "Demo run" : t.title,
                turns: [
                    ...t.turns,
                    { id: nextId(), role: "user", blocks: [{ kind: "text", text: DEMO_PROMPT }] },
                ],
            }));
        }
        runStarts.set(tab.key, Date.now());
        const ac = beginRun(tab.key);
        try {
            for (const step of demoRun(part)) {
                await new Promise((r) => window.setTimeout(r, step.wait));
                if (ac.signal.aborted) break;
                handleEvent(tab.key, step.ev);
            }
        } finally {
            // The script ends after its approval is answered; real runs follow.
            if (part !== "open") demoTabs.delete(tab.key);
            finishRun(tab.key, ac.signal.aborted);
        }
    }

    // send posts the composer draft, or `override` when a question was handed
    // over from elsewhere (askRemie).
    async function send(override?: string) {
        const tab = activeTab;
        if (!tab || tab.running || tab.pending || !tab.hydrated) return;
        const text = (override ?? draft).trim();
        if (!text) return;
        if (import.meta.env.DEV && text === "/demo") {
            void playDemo("open");
            return;
        }
        const store = useAppStore.getState();
        // A real question ends any demo script playing in this tab.
        demoTabs.delete(tab.key);
        runStarts.set(tab.key, Date.now());
        // running flips on synchronously so a double Enter can't double-send.
        store.agentUpdateTab(tab.key, (t) => ({
            ...t,
            running: true,
            draft: "",
            title:
                t.sessionId || t.title !== "New chat" ? t.title : deriveTitle(text),
            turns: [
                ...t.turns,
                { id: nextId(), role: "user", blocks: [{ kind: "text", text }] },
            ],
        }));

        let sid = tab.sessionId;
        if (!sid) {
            try {
                const sess = await createAgentSession({
                    page: location.pathname,
                    resource,
                });
                sid = sess.id;
                store.agentPatchTab(tab.key, { sessionId: sid });
            } catch {
                runStarts.delete(tab.key);
                store.agentUpdateTab(tab.key, (t) => ({
                    ...t,
                    running: false,
                    turns: foldEvent(t.turns, {
                        type: "error",
                        message: "Could not start a session.",
                    }),
                }));
                return;
            }
        }
        await runStream(tab.key, `/ai/sessions/${sid}/messages`, {
            message_id: nextId() + ":" + Date.now(),
            text,
            page: location.pathname,
            resource,
        });
    }

    async function decide(
        tabKey: string,
        decision: "approve" | "deny" | "always_allow",
    ) {
        const tab = useAppStore.getState().agentTabs.find((t) => t.key === tabKey);
        if (import.meta.env.DEV && tab?.pending && demoTabs.has(tabKey)) {
            useAppStore.getState().agentPatchTab(tabKey, { pending: null });
            await playDemo(decision === "deny" ? "deny" : "approve", tabKey);
            return;
        }
        if (!tab || !tab.sessionId || !tab.pending) return;
        const toolCallId = tab.pending.toolCallId;
        useAppStore.getState().agentPatchTab(tabKey, { pending: null });
        await runStream(tabKey, `/ai/sessions/${tab.sessionId}/approve`, {
            decision,
            tool_call_id: toolCallId,
        });
    }

    function stop(tabKey: string) {
        aborts.get(tabKey)?.abort();
        useAppStore.getState().agentPatchTab(tabKey, { running: false });
    }

    function closeTab(key: string) {
        aborts.get(key)?.abort();
        aborts.delete(key);
        useAppStore.getState().agentCloseTab(key);
    }

    function openSession(s: AgentSession) {
        useAppStore.getState().agentOpenSession(s.id, s.title || "Conversation");
    }

    function setDraft(value: string) {
        if (activeTab) {
            useAppStore.getState().agentPatchTab(activeTab.key, { draft: value });
        }
    }

    function closePanel() {
        setOpen(false);
        setMinimized(false);
    }

    function cycleTab(dir: number) {
        const idx = tabs.findIndex((t) => t.key === activeKey);
        if (idx === -1 || tabs.length < 2) return;
        const next = tabs[(idx + dir + tabs.length) % tabs.length];
        useAppStore.getState().agentSetActive(next.key);
    }

    // Panel-scoped shortcuts: they fire only while focus is inside the panel,
    // but they are declared alongside every other shortcut in the product
    // (useKeyboardShortcuts) so the `?` modal cannot drift from what runs.
    function onPanelKeyDown(e: React.KeyboardEvent) {
        dispatchPanelShortcut(e, {
            close: closePanel,
            cycleTab,
            newTab: () => useAppStore.getState().agentNewTab(),
            closeTab: () => {
                if (activeTab) closeTab(activeTab.key);
            },
            minimize: () => setMinimized(true),
            togglePopOut: () => setFloating(!floating),
            canPopOut: smUp && !expanded,
        });
    }

    // Drag the panel's inner edge to resize. Shared with the unibox splitter:
    // pointer capture (the drag crosses page content, which on the inbox route
    // is one iframe per message), one store write per gesture rather than per
    // frame, and the keyboard map a separator owes assistive tech.
    const setAgentWidth = useAppStore((s) => s.setAgentWidth);
    const dockedMax = agentDockedMaxWidth(viewportW);
    const { width: dockedWidth, separatorProps } = useResizablePane({
        value: width,
        onChange: setAgentWidth,
        min: AGENT_MIN_WIDTH,
        max: dockedMax,
        defaultValue: AGENT_DEFAULT_WIDTH,
        measureMax: () => agentDockedMaxWidth(window.innerWidth),
        paneRef: panelRef,
        cssVar: "--agent-w",
        // The handle sits on the panel's inner edge, so on the right it widens
        // as the pointer moves left.
        direction: side === "right" ? -1 : 1,
        label: "Resize Remie's panel",
        controls: "agent-panel",
        valueText: (w) => `Remie panel ${w} pixels`,
    });

    // Keep the floating window inside the viewport when the browser resizes.
    React.useEffect(() => {
        if (!isFloat) return;
        const fn = () => {
            const r = useAppStore.getState().agentFloatRect;
            if (r) useAppStore.getState().setAgentFloatRect(clampFloatRect(r));
        };
        window.addEventListener("resize", fn);
        return () => window.removeEventListener("resize", fn);
    }, [isFloat]);

    // Grab the header to move the window. From docked mode the same gesture
    // tears the panel off into a floating window once it travels far enough.
    function startHeaderDrag(e: React.PointerEvent) {
        if (expanded || !smUp || e.button !== 0) return;
        if ((e.target as HTMLElement).closest("button, input, textarea, a")) return;
        const startX = e.clientX;
        const startY = e.clientY;

        let r = isFloat && rect ? rect : null;
        // Pointer offset into the window; for a tear-off the pointer lands
        // near the top center of the new window.
        let offX = r ? startX - r.x : 0;
        let offY = r ? startY - r.y : 0;
        let torn = isFloat;

        capturePointerDrag(e, {
            onMove: (ev) => {
                if (!torn) {
                    if (Math.abs(ev.clientX - startX) + Math.abs(ev.clientY - startY) < 16) return;
                    const base = defaultFloatRect();
                    r = { ...base, w: Math.min(base.w, useAppStore.getState().agentWidth) };
                    offX = Math.min(r.w / 2, 200);
                    offY = 24;
                    torn = true;
                    useAppStore.getState().setAgentFloating(true);
                }
                if (!r) return;
                ev.preventDefault();
                useAppStore
                    .getState()
                    .setAgentFloatRect(clampFloatRect({ ...r, x: ev.clientX - offX, y: ev.clientY - offY }));
            },
            cursor: "grabbing",
        });
    }

    // Resize the floating window from any edge or corner.
    function startFloatResize(e: React.PointerEvent, dir: ResizeDir) {
        if (!isFloat || !rect || e.button !== 0) return;
        // stopPropagation keeps the corner from also starting a header drag; no
        // preventDefault, which would suppress the mousedown that closes
        // popovers. The body lock below is what stops the drag selecting text.
        e.stopPropagation();
        const start = { ...rect };
        const sx = e.clientX;
        const sy = e.clientY;
        capturePointerDrag(e, {
            onMove: (ev) => {
                ev.preventDefault();
                const dx = ev.clientX - sx;
                const dy = ev.clientY - sy;
                let { x, y, w, h } = start;
                if (dir.includes("e")) w = start.w + dx;
                if (dir.includes("s")) h = start.h + dy;
                if (dir.includes("w")) {
                    w = start.w - dx;
                    x = start.x + Math.min(dx, start.w - AGENT_FLOAT_MIN_W);
                }
                if (dir.includes("n")) {
                    h = start.h - dy;
                    y = start.y + Math.min(dy, start.h - AGENT_FLOAT_MIN_H);
                }
                useAppStore.getState().setAgentFloatRect(clampFloatRect({ x, y, w, h }));
            },
            cursor: window.getComputedStyle(e.currentTarget).cursor,
        });
    }

    if (!canAI) return null;

    return (
        <>
            {/* Mobile backdrop. */}
            {visible && (
                <div
                    onClick={closePanel}
                    className="fixed inset-0 z-40 bg-slate-900/20 md:hidden"
                />
            )}
            {/* Minimized dock: compact status bar; runs keep streaming into it. */}
            {open && minimized && (
                <DockBar
                    tabs={tabs}
                    activeKey={activeKey}
                    side={side}
                    onRestore={(key) => {
                        if (key) useAppStore.getState().agentSetActive(key);
                        setMinimized(false);
                    }}
                    onClose={closePanel}
                />
            )}
            <motion.aside
                ref={panelRef}
                id="agent-panel"
                initial={false}
                animate={
                    isFloat
                        ? { x: 0, opacity: visible ? 1 : 0, scale: visible ? 1 : 0.97 }
                        : {
                              x: visible ? 0 : side === "right" ? "101%" : "-101%",
                              opacity: 1,
                              scale: 1,
                          }
                }
                transition={{ type: "spring", stiffness: 380, damping: 40 }}
                // inert keeps the off-screen panel out of the tab order.
                inert={!visible}
                onKeyDown={onPanelKeyDown}
                style={
                    isFloat && rect
                        ? ({
                              "--agent-w": `${dockedWidth}px`,
                              left: rect.x,
                              top: rect.y,
                              width: rect.w,
                              height: rect.h,
                          } as React.CSSProperties)
                        : ({ "--agent-w": `${dockedWidth}px` } as React.CSSProperties)
                }
                className={cn(
                    "fixed z-50 bg-white flex",
                    isFloat
                        ? "rounded-xl border border-slate-200 shadow-2xl overflow-hidden"
                        : cn(
                              "top-0 h-full transition-shadow duration-300",
                              // Closed, it waits just off-screen, where a shadow would still show along the edge.
                              visible && "shadow-[0_0_60px_-12px_rgba(15,23,42,0.3)]",
                              side === "right"
                                  ? "right-0 border-l border-slate-200"
                                  : "left-0 border-r border-slate-200",
                              expanded
                                  ? "w-full sm:w-[min(1080px,94vw)]"
                                  : "w-full sm:w-[min(var(--agent-w),94vw)]",
                          ),
                )}
                aria-hidden={!visible}
            >
                {/* Floating: resize from any edge or corner. */}
                {isFloat && (
                    <>
                        {(
                            [
                                ["n", "top-0 left-3 right-3 h-1.5 cursor-ns-resize"],
                                ["s", "bottom-0 left-3 right-3 h-1.5 cursor-ns-resize"],
                                ["e", "right-0 top-3 bottom-3 w-1.5 cursor-ew-resize"],
                                ["w", "left-0 top-3 bottom-3 w-1.5 cursor-ew-resize"],
                                ["nw", "top-0 left-0 size-3 cursor-nwse-resize"],
                                ["se", "bottom-0 right-0 size-3 cursor-nwse-resize"],
                                ["ne", "top-0 right-0 size-3 cursor-nesw-resize"],
                                ["sw", "bottom-0 left-0 size-3 cursor-nesw-resize"],
                            ] as [ResizeDir, string][]
                        ).map(([dir, pos]) => (
                            <div
                                key={dir}
                                onPointerDown={(e) => startFloatResize(e, dir)}
                                className={cn("absolute z-20 touch-none", pos)}
                            />
                        ))}
                    </>
                )}
                {/* Drag handle on the inner edge (desktop, docked mode). */}
                {!expanded && !isFloat && (
                    <div
                        {...separatorProps}
                        className={cn(
                            "hidden sm:block absolute top-0 h-full w-1.5 cursor-col-resize z-10 outline-none",
                            "hover:bg-sky-400/40 active:bg-sky-500/50 focus-visible:bg-sky-500/50 transition-colors",
                            side === "right" ? "left-0" : "right-0",
                        )}
                    />
                )}
                {/* History rail (expanded only). */}
                {expanded && (
                    <SessionSidebar
                        activeSessionId={activeTab?.sessionId ?? null}
                        onOpen={openSession}
                        onNew={() => useAppStore.getState().agentNewTab()}
                    />
                )}

                {/* Main column. */}
                <div className="flex-1 min-w-0 flex flex-col">
                    {/* Header. Grabbing it moves the floating window; from a
                        docked panel the same drag tears it off into one. */}
                    <div
                        onPointerDown={startHeaderDrag}
                        className={cn(
                            "shrink-0 px-3 h-12 flex items-center gap-2 border-b border-slate-200",
                            !expanded && smUp && "touch-none select-none",
                            isFloat
                                ? "cursor-grab active:cursor-grabbing"
                                : !expanded && smUp && "sm:cursor-grab",
                        )}
                    >
                        <AgentMark
                            size={20}
                            listen
                            celebrate={lastRunOk}
                            state={
                                activeTab?.pending
                                    ? "attention"
                                    : activeTab?.running
                                      ? "thinking"
                                      : "idle"
                            }
                        />
                        <div className="text-[13px] font-semibold text-slate-900">
                            Remie
                        </div>
                        <div className="ml-auto flex items-center gap-1">
                            {!isFloat && (
                                <button
                                    onClick={() =>
                                        setSide(side === "right" ? "left" : "right")
                                    }
                                    title={
                                        side === "right"
                                            ? "Move to the left edge"
                                            : "Move to the right edge"
                                    }
                                    aria-label="Switch panel side"
                                    className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 hidden sm:inline-flex items-center justify-center transition-colors"
                                >
                                    {side === "right" ? (
                                        <PanelLeftIcon className="w-4 h-4" />
                                    ) : (
                                        <PanelRightIcon className="w-4 h-4" />
                                    )}
                                </button>
                            )}
                            {!expanded && (
                                <button
                                    onClick={() => setFloating(!floating)}
                                    title={
                                        isFloat
                                            ? `Dock to the ${side} edge (⌥P)`
                                            : "Pop out into a window (⌥P)"
                                    }
                                    aria-label={
                                        isFloat ? "Dock panel" : "Pop out into a floating window"
                                    }
                                    className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 hidden sm:inline-flex items-center justify-center transition-colors"
                                >
                                    {isFloat ? (
                                        side === "right" ? (
                                            <PanelRightIcon className="w-4 h-4" />
                                        ) : (
                                            <PanelLeftIcon className="w-4 h-4" />
                                        )
                                    ) : (
                                        <PictureInPicture2Icon className="w-4 h-4" />
                                    )}
                                </button>
                            )}
                            <button
                                onClick={() => setMinimized(true)}
                                title="Minimize to dock (⌥M)"
                                aria-label="Minimize to dock"
                                className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors"
                            >
                                <MinusIcon className="w-4 h-4" />
                            </button>
                            <button
                                onClick={() => setExpanded(!expanded)}
                                title={expanded ? "Collapse" : "Expand to workspace"}
                                aria-label={
                                    expanded ? "Collapse" : "Expand to workspace"
                                }
                                className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 hidden sm:inline-flex items-center justify-center transition-colors"
                            >
                                {expanded ? (
                                    <Minimize2Icon className="w-4 h-4" />
                                ) : (
                                    <Maximize2Icon className="w-4 h-4" />
                                )}
                            </button>
                            <button
                                onClick={closePanel}
                                title="Close"
                                aria-label="Close Remie"
                                className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors"
                            >
                                <XIcon className="w-4 h-4" />
                            </button>
                        </div>
                    </div>

                    {/* Tab bar */}
                    <TabBar
                        tabs={tabs}
                        activeKey={activeKey}
                        onSelect={(k) => useAppStore.getState().agentSetActive(k)}
                        onClose={closeTab}
                        onNew={() => useAppStore.getState().agentNewTab()}
                    />

                    {/* Transcript */}
                    <div className="relative flex-1 min-h-0">
                        <div
                            ref={scrollRef}
                            onScroll={onScroll}
                            className="h-full overflow-y-auto"
                        >
                            <div
                                className={cn(
                                    "min-h-full flex flex-col px-4 py-4 space-y-4",
                                    expanded && "mx-auto w-full max-w-[760px]",
                                )}
                            >
                                {activeTab && !activeTab.hydrated && (
                                    <div role="status" aria-label="Loading conversation" className="space-y-4">
                                        <div className="ml-auto h-8 w-2/5 rounded-2xl rounded-br-sm skeleton-shimmer" />
                                        <div className="space-y-2">
                                            <div className="h-3 w-11/12 rounded skeleton-shimmer" />
                                            <div className="h-3 w-4/5 rounded skeleton-shimmer" />
                                            <div className="h-3 w-3/5 rounded skeleton-shimmer" />
                                        </div>
                                    </div>
                                )}
                                {activeTab &&
                                    activeTab.hydrated &&
                                    activeTab.turns.length === 0 &&
                                    !activeTab.running && (
                                        <EmptyState
                                            onDemo={() => void playDemo("open")}
                                            onAsk={(q) => void send(q)}
                                        />
                                    )}
                                {activeTab?.turns.map((t, i) => (
                                    <TurnView
                                        key={t.id}
                                        turn={t}
                                        onOpen={openUrl}
                                        streaming={
                                            !!activeTab.running &&
                                            !activeTab.pending &&
                                            i === activeTab.turns.length - 1
                                        }
                                    />
                                ))}
                                {activeTab?.pending && (
                                    <ApprovalCard
                                        pending={activeTab.pending}
                                        onDecide={(d) => decide(activeTab.key, d)}
                                    />
                                )}
                                {activeTab?.running && !activeTab.pending && (
                                    <WorkingStatus
                                        label={runPhase(activeTab.turns)}
                                        since={runStarts.get(activeTab.key)}
                                        step={activeTab.iteration}
                                        budget={activeTab.budget}
                                    />
                                )}
                            </div>
                        </div>
                        {!pinned && activeTab?.running && (
                            <button
                                onClick={() => {
                                    setPinned(true);
                                    scrollToBottom("smooth");
                                }}
                                className="absolute bottom-3 left-1/2 -translate-x-1/2 h-7 px-3 rounded-full bg-white border border-slate-200 shadow-sm text-[11.5px] text-slate-600 hover:text-slate-900 inline-flex items-center gap-1.5 transition-colors"
                            >
                                <ArrowDownIcon className="w-3 h-3" />
                                Latest
                            </button>
                        )}
                    </div>

                    {/* Composer */}
                    <div className="shrink-0 border-t border-slate-200 p-3">
                        <div className={cn(expanded && "mx-auto w-full max-w-[760px]")}>
                            {/* py-1 + leading-5 make a single line exactly the
                                size-7 button height, so text centers against it;
                                items-end keeps the button pinned when it grows. */}
                            <div className="flex items-end gap-2 rounded-lg border border-slate-200 focus-within:border-sky-400 focus-within:ring-2 focus-within:ring-sky-100 px-2.5 py-1.5 transition-colors">
                                <textarea
                                    ref={inputRef}
                                    value={draft}
                                    onChange={(e) => {
                                        if (e.target.value.length > draft.length) pulseAgent();
                                        setDraft(e.target.value);
                                    }}
                                    onKeyDown={(e) => {
                                        if (
                                            e.key === "Enter" &&
                                            !e.shiftKey &&
                                            !e.nativeEvent.isComposing
                                        ) {
                                            e.preventDefault();
                                            send();
                                        }
                                    }}
                                    rows={1}
                                    placeholder={
                                        activeTab?.pending
                                            ? "Respond to the approval above first"
                                            : "Ask Remie about contacts, campaigns, your inbox…"
                                    }
                                    disabled={composerLocked}
                                    className="flex-1 resize-none bg-transparent py-1 text-[13px] leading-5 text-slate-900 placeholder:text-slate-400 outline-none max-h-32 disabled:opacity-60"
                                />
                                {activeTab?.running ? (
                                    <button
                                        onClick={() => stop(activeTab.key)}
                                        title="Stop"
                                        aria-label="Stop run"
                                        className="size-7 rounded-md bg-slate-900 hover:bg-slate-700 text-white inline-flex items-center justify-center transition-colors"
                                    >
                                        <SquareIcon
                                            className="w-3 h-3"
                                            fill="currentColor"
                                        />
                                    </button>
                                ) : (
                                    <button
                                        onClick={() => void send()}
                                        disabled={!draft.trim() || composerLocked}
                                        title="Send"
                                        aria-label="Send message"
                                        className="size-7 rounded-md bg-sky-600 hover:bg-sky-700 text-white inline-flex items-center justify-center transition-colors disabled:opacity-40"
                                    >
                                        <ArrowUpIcon className="w-4 h-4" />
                                    </button>
                                )}
                            </div>
                            {activeTab?.freeModel && (
                                <div className="mt-2 flex items-center gap-1.5 text-[10.5px] text-amber-600">
                                    <AlertTriangleIcon className="w-3 h-3 shrink-0" />
                                    <span>
                                        Free local model. Responses may be lower quality,
                                        and nothing is charged.
                                    </span>
                                </div>
                            )}
                            <div className="mt-2 flex items-center justify-between text-[10.5px] text-slate-400">
                                <span>
                                    Read actions run automatically. Writes ask first.
                                </span>
                                {!activeTab?.freeModel &&
                                    metered &&
                                    activeTab?.balanceUsd != null && (
                                        <span className="font-mono tabular-nums">
                                            {fmtUsd(activeTab.balanceUsd)} balance
                                        </span>
                                    )}
                            </div>
                        </div>
                    </div>
                </div>
            </motion.aside>
        </>
    );
}

// ── Tab bar ─────────────────────────────────────────────────────────
function TabBar({
    tabs,
    activeKey,
    onSelect,
    onClose,
    onNew,
}: {
    tabs: AgentTab[];
    activeKey: string | null;
    onSelect: (k: string) => void;
    onClose: (k: string) => void;
    onNew: () => void;
}) {
    const ref = React.useRef<HTMLDivElement>(null);

    // Keep the active tab visible when the bar overflows.
    React.useEffect(() => {
        ref.current
            ?.querySelector('[data-active="true"]')
            ?.scrollIntoView({ block: "nearest", inline: "nearest" });
    }, [activeKey, tabs.length]);

    if (tabs.length === 0) return null;
    return (
        <div
            ref={ref}
            role="tablist"
            aria-label="Conversations"
            className="shrink-0 flex items-stretch gap-1 px-2 h-9 border-b border-slate-200 overflow-x-auto no-scrollbar"
        >
            {tabs.map((t) => {
                const active = t.key === activeKey;
                return (
                    <div
                        key={t.key}
                        role="tab"
                        aria-selected={active}
                        tabIndex={0}
                        data-active={active || undefined}
                        title={t.title}
                        onClick={() => onSelect(t.key)}
                        onKeyDown={(e) => {
                            if (e.key === "Enter" || e.key === " ") {
                                e.preventDefault();
                                onSelect(t.key);
                            }
                        }}
                        // Middle-click closes, like editor tabs.
                        onMouseDown={(e) => {
                            if (e.button === 1) e.preventDefault();
                        }}
                        onAuxClick={(e) => {
                            if (e.button === 1) onClose(t.key);
                        }}
                        className={cn(
                            "group shrink-0 max-w-[160px] h-7 my-1 pl-2.5 pr-1.5 rounded-md inline-flex items-center gap-1.5 cursor-pointer text-[12px] transition-colors",
                            active
                                ? "bg-slate-100 text-slate-900"
                                : "text-slate-500 hover:bg-slate-50 hover:text-slate-700",
                        )}
                    >
                        {t.running ? (
                            <AgentMark variant="bare" size={12} state="thinking" />
                        ) : (
                            <span
                                className={cn(
                                    "size-1.5 shrink-0 rounded-full",
                                    t.pending
                                        ? "bg-amber-500"
                                        : t.unseen
                                          ? "bg-sky-500"
                                          : "bg-slate-300",
                                )}
                            />
                        )}
                        <span className="truncate">{t.title}</span>
                        <button
                            onClick={(e) => {
                                e.stopPropagation();
                                onClose(t.key);
                            }}
                            tabIndex={-1}
                            className="size-4 shrink-0 rounded inline-flex items-center justify-center text-slate-400 hover:text-slate-900 hover:bg-slate-200 opacity-100 md:opacity-0 md:group-hover:opacity-100 md:group-focus-within:opacity-100 transition-opacity"
                            aria-label={`Close ${t.title}`}
                        >
                            <XIcon className="w-3 h-3" />
                        </button>
                    </div>
                );
            })}
            <button
                onClick={onNew}
                title="New chat"
                aria-label="New chat"
                className="shrink-0 size-7 my-1 rounded-md text-slate-400 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors"
            >
                <PlusIcon className="w-4 h-4" />
            </button>
        </div>
    );
}

// ── Minimized dock ──────────────────────────────────────────────────
// Compact bottom-right status bar shown while the panel is minimized. It
// mirrors the most urgent tab (running > approval > unread > active) live;
// clicking it restores the panel on that tab.
function DockBar({
    tabs,
    activeKey,
    side,
    onRestore,
    onClose,
}: {
    tabs: AgentTab[];
    activeKey: string | null;
    side: "left" | "right";
    onRestore: (key: string | null) => void;
    onClose: () => void;
}) {
    const lastRunOk = useAppStore((s) => s.agentLastRunOk);
    const focus =
        tabs.find((t) => t.running) ??
        tabs.find((t) => t.pending) ??
        tabs.find((t) => t.unseen) ??
        tabs.find((t) => t.key === activeKey) ??
        tabs[0] ??
        null;

    let status: React.ReactNode;
    if (focus?.running) {
        status = (
            <span className="inline-flex items-center gap-1.5">
                <span className="ai-shimmer-text font-medium">Working</span>
                {runStarts.has(focus.key) && (
                    <Elapsed since={runStarts.get(focus.key)!} className="text-[11px]" />
                )}
            </span>
        );
    } else if (focus?.pending) {
        status = (
            <span className="inline-flex items-center gap-1.5 text-amber-700">
                <span className="size-1.5 rounded-full bg-amber-500" />
                Needs approval
            </span>
        );
    } else if (focus?.unseen) {
        status = (
            <span className="inline-flex items-center gap-1.5 text-sky-700">
                <span className="relative flex size-1.5">
                    <span className="absolute inline-flex h-full w-full animate-ping rounded-full bg-sky-400 opacity-60" />
                    <span className="relative inline-flex size-1.5 rounded-full bg-sky-500" />
                </span>
                Response ready
            </span>
        );
    } else {
        status = (
            <span className="inline-flex items-center gap-1.5 text-slate-400">
                <span className="size-1.5 rounded-full bg-slate-300" />
                Idle
            </span>
        );
    }

    return (
        <motion.div
            initial={{ y: 16, opacity: 0 }}
            animate={{ y: 0, opacity: 1 }}
            transition={{ type: "spring", stiffness: 420, damping: 34 }}
            className={cn(
                "fixed bottom-4 z-50",
                side === "right" ? "right-4" : "left-4",
            )}
        >
            <div
                role="button"
                tabIndex={0}
                onClick={() => onRestore(focus?.key ?? null)}
                onKeyDown={(e) => {
                    if (e.key === "Enter" || e.key === " ") {
                        e.preventDefault();
                        onRestore(focus?.key ?? null);
                    }
                }}
                className="group h-10 pl-2.5 pr-1 rounded-lg border border-slate-200 bg-white shadow-lg shadow-slate-900/10 flex items-center gap-2 cursor-pointer hover:border-slate-300 transition-colors"
            >
                <AgentMark
                    size={20}
                    celebrate={lastRunOk}
                    state={focus?.pending ? "attention" : focus?.running ? "thinking" : "idle"}
                />
                <span className="max-w-[160px] truncate text-[12.5px] font-medium text-slate-800">
                    {focus?.title ?? "Remie"}
                </span>
                <span className="text-[11.5px]">{status}</span>
                <span className="flex items-center gap-0.5 pl-1">
                    <button
                        onClick={(e) => {
                            e.stopPropagation();
                            onRestore(focus?.key ?? null);
                        }}
                        title="Restore"
                        aria-label="Restore Remie"
                        className="size-6 rounded inline-flex items-center justify-center text-slate-400 hover:text-slate-900 hover:bg-slate-100 transition-colors"
                    >
                        <ChevronUpIcon className="w-3.5 h-3.5" />
                    </button>
                    <button
                        onClick={(e) => {
                            e.stopPropagation();
                            onClose();
                        }}
                        title="Close"
                        aria-label="Close Remie"
                        className="size-6 rounded inline-flex items-center justify-center text-slate-400 hover:text-slate-900 hover:bg-slate-100 transition-colors"
                    >
                        <XIcon className="w-3.5 h-3.5" />
                    </button>
                </span>
            </div>
        </motion.div>
    );
}

// ── History rail ────────────────────────────────────────────────────
// historyBucket labels a session's recency group for the sidebar sections.
function historyBucket(iso: string | Date): string {
    const t = new Date(iso).getTime();
    const now = new Date();
    const today = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
    if (t >= today) return "Today";
    if (t >= today - 24 * 60 * 60 * 1000) return "Yesterday";
    if (t >= today - 6 * 24 * 60 * 60 * 1000) return "This week";
    return "Earlier";
}

function SessionSidebar({
    activeSessionId,
    onOpen,
    onNew,
}: {
    activeSessionId: string | null;
    onOpen: (s: AgentSession) => void;
    onNew: () => void;
}) {
    const q = useAgentSessions(20);
    const qc = useQueryClient();
    const confirm = useConfirm();
    const [search, setSearch] = React.useState("");
    const sessions = React.useMemo(
        () => (q.data?.pages ?? []).flatMap((p) => p.data),
        [q.data],
    );

    const filtered = React.useMemo(() => {
        const needle = search.trim().toLowerCase();
        if (!needle) return sessions;
        return sessions.filter((s) =>
            (s.title || "Conversation").toLowerCase().includes(needle),
        );
    }, [search, sessions]);

    // Consecutive-run grouping: the list is newest-first, so one pass keeps
    // both order and section adjacency.
    const grouped = React.useMemo(() => {
        const groups: { label: string; rows: AgentSession[] }[] = [];
        for (const s of filtered) {
            const label = historyBucket(s.updated_at || s.created_at);
            const tail = groups[groups.length - 1];
            if (tail && tail.label === label) tail.rows.push(s);
            else groups.push({ label, rows: [s] });
        }
        return groups;
    }, [filtered]);

    const remove = (s: AgentSession) => {
        confirm.show(
            `Delete "${s.title || "this conversation"}"? Its transcript is removed for good.`,
            async () => {
                await deleteAgentSession(s.id);
                // If the conversation is open as a tab, close it too.
                const tab = useAppStore
                    .getState()
                    .agentTabs.find((t) => t.sessionId === s.id);
                if (tab) useAppStore.getState().agentCloseTab(tab.key);
                await qc.invalidateQueries({ queryKey: ["ai", "sessions"] });
            },
        );
    };

    return (
        <div className="hidden sm:flex w-64 shrink-0 flex-col border-r border-slate-200 bg-slate-50/50">
            <div className="shrink-0 px-3 pt-3 pb-2 space-y-2 border-b border-slate-200">
                <button
                    onClick={onNew}
                    className="w-full h-8 rounded-md bg-sky-600 hover:bg-sky-700 text-white text-[12.5px] font-medium inline-flex items-center justify-center gap-1.5 transition-colors"
                >
                    <PlusIcon className="w-3.5 h-3.5" />
                    New chat
                    <Kbd combo="alt+n" variant="dark" />
                </button>
                <div className="flex items-center gap-1.5 px-2 h-7 rounded-md border border-slate-200 bg-white focus-within:border-sky-300 focus-within:ring-1 focus-within:ring-sky-100 transition-colors">
                    <SearchIcon className="w-3 h-3 text-slate-400 shrink-0" />
                    <input
                        value={search}
                        onChange={(e) => setSearch(e.target.value)}
                        placeholder="Search history…"
                        className="flex-1 min-w-0 bg-transparent text-[11.5px] text-slate-900 placeholder:text-slate-400 outline-none"
                    />
                    {search && (
                        <button
                            onClick={() => setSearch("")}
                            aria-label="Clear search"
                            className="size-4 shrink-0 inline-flex items-center justify-center rounded text-slate-400 hover:text-slate-600"
                        >
                            <XIcon className="w-3 h-3" />
                        </button>
                    )}
                </div>
            </div>
            <div className="flex-1 min-h-0 overflow-y-auto px-2 py-2">
                {filtered.length === 0 && !q.isLoading && (
                    <p className="px-1.5 py-3 text-[11.5px] text-slate-400 leading-relaxed">
                        {search
                            ? "No conversations match."
                            : "Your past conversations show up here."}
                    </p>
                )}
                {grouped.map((g) => (
                    <div key={g.label} className="mb-2">
                        <div className="px-1.5 pb-1 text-[10px] uppercase tracking-[0.14em] text-slate-400 font-semibold">
                            {g.label}
                        </div>
                        <div className="space-y-0.5">
                            {g.rows.map((s) => (
                                <div
                                    key={s.id}
                                    role="button"
                                    tabIndex={0}
                                    onClick={() => onOpen(s)}
                                    onKeyDown={(e) => {
                                        if (e.key === "Enter") onOpen(s);
                                    }}
                                    className={cn(
                                        "group w-full text-left px-2 py-1.5 rounded-md flex items-start gap-2 cursor-pointer transition-colors",
                                        s.id === activeSessionId
                                            ? "bg-white ring-1 ring-slate-200"
                                            : "hover:bg-white",
                                    )}
                                >
                                    <ClockIcon className="w-3 h-3 mt-0.5 shrink-0 text-slate-400" />
                                    <span className="min-w-0 flex-1">
                                        <span className="block truncate text-[12px] text-slate-700">
                                            {s.title || "Conversation"}
                                        </span>
                                        <span className="block truncate text-[10.5px] text-slate-400">
                                            {relativeTime(s.updated_at || s.created_at)}
                                            {/* Owner attribution, present only in
                                                shared-history workspaces. */}
                                            {s.user_name && ` · ${s.user_name}`}
                                        </span>
                                    </span>
                                    <button
                                        onClick={(e) => {
                                            e.stopPropagation();
                                            remove(s);
                                        }}
                                        title="Delete conversation"
                                        aria-label={`Delete ${s.title || "conversation"}`}
                                        className="size-5 mt-0.5 shrink-0 inline-flex items-center justify-center rounded text-slate-400 hover:text-rose-600 hover:bg-rose-50 transition-colors opacity-100 md:opacity-0 md:group-hover:opacity-100"
                                    >
                                        <Trash2Icon className="w-3 h-3" />
                                    </button>
                                </div>
                            ))}
                        </div>
                    </div>
                ))}
                {q.hasNextPage && (
                    <button
                        onClick={() => q.fetchNextPage()}
                        disabled={q.isFetchingNextPage}
                        className="mt-1 w-full h-7 rounded-md text-[11.5px] text-slate-500 hover:text-slate-800 hover:bg-white transition-colors"
                    >
                        {q.isFetchingNextPage ? "Loading…" : "Load more"}
                    </button>
                )}
            </div>
            {sessions.length > 0 && (
                <div className="shrink-0 px-2 py-2 border-t border-slate-200">
                    <button
                        onClick={() =>
                            confirm.show(
                                "Clear all your conversations with Remie in this workspace? Every conversation and transcript is removed for good.",
                                async () => {
                                    await clearAgentSessions();
                                    // Close every tab tied to a stored session;
                                    // unsaved fresh tabs stay.
                                    const st = useAppStore.getState();
                                    for (const t of st.agentTabs.filter((t) => t.sessionId)) {
                                        st.agentCloseTab(t.key);
                                    }
                                    await qc.invalidateQueries({ queryKey: ["ai", "sessions"] });
                                },
                            )
                        }
                        className="w-full h-7 rounded-md inline-flex items-center justify-center gap-1.5 text-[11.5px] text-slate-500 hover:text-rose-600 hover:bg-rose-50 transition-colors"
                    >
                        <Trash2Icon className="w-3 h-3" />
                        Clear history
                    </button>
                </div>
            )}
        </div>
    );
}

// foldEvent folds one stream event into a copy of the turns array, appending to
// (or creating) the trailing assistant turn — mirrors the server-side hydration.
function foldEvent(turns: AgentTurn[], ev: AgentStreamEvent): AgentTurn[] {
    const next = turns.slice();
    let cur = next[next.length - 1];
    if (!cur || cur.role !== "assistant") {
        cur = { id: nextId(), role: "assistant", blocks: [] };
        next.push(cur);
    } else {
        cur = { ...cur, blocks: [...cur.blocks] };
        next[next.length - 1] = cur;
    }
    applyEvent(cur, ev);
    return next;
}

function applyEvent(turn: AgentTurn, ev: AgentStreamEvent) {
    switch (ev.type) {
        // Partial chunk of the block currently being generated.
        case "text_delta": {
            const last = turn.blocks[turn.blocks.length - 1];
            if (last && last.kind === "text" && last.live) {
                turn.blocks[turn.blocks.length - 1] = {
                    kind: "text",
                    text: last.text + (ev.text || ""),
                    live: true,
                };
            } else {
                turn.blocks.push({ kind: "text", text: ev.text || "", live: true });
            }
            break;
        }
        // Authoritative full block: replaces the streamed-in live block (its
        // deltas were cosmetic), or appends for providers without deltas.
        case "text": {
            const last = turn.blocks[turn.blocks.length - 1];
            if (last && last.kind === "text" && last.live) {
                turn.blocks[turn.blocks.length - 1] = {
                    kind: "text",
                    text: ev.text || "",
                };
            } else if (last && last.kind === "text") {
                turn.blocks[turn.blocks.length - 1] = {
                    kind: "text",
                    text: last.text + (ev.text || ""),
                };
            } else {
                turn.blocks.push({ kind: "text", text: ev.text || "" });
            }
            break;
        }
        case "tool_start": {
            turn.blocks.push({
                kind: "tool",
                step: {
                    id: nextId(),
                    tool: ev.tool || "",
                    argsSummary: ev.args_summary,
                    done: false,
                },
            });
            break;
        }
        // Secrets attach to the running step; they live only in this tab.
        case "tool_secret": {
            for (let i = turn.blocks.length - 1; i >= 0; i--) {
                const b = turn.blocks[i];
                if (b.kind === "tool" && b.step.tool === ev.tool && !b.step.done) {
                    turn.blocks[i] = { kind: "tool", step: { ...b.step, secrets: ev.secrets } };
                    break;
                }
            }
            break;
        }
        case "tool_result": {
            for (let i = turn.blocks.length - 1; i >= 0; i--) {
                const b = turn.blocks[i];
                if (b.kind === "tool" && b.step.tool === ev.tool && !b.step.done) {
                    turn.blocks[i] = {
                        kind: "tool",
                        step: {
                            ...b.step,
                            done: true,
                            result: ev.result,
                            entityType: ev.entity_type,
                            entityId: ev.entity_id,
                            openURL: ev.open_url,
                        },
                    };
                    break;
                }
            }
            break;
        }
        case "error": {
            turn.blocks.push({
                kind: "error",
                code: ev.code,
                message: ev.message || "Something went wrong.",
            });
            break;
        }
    }
}

// fromHydrated maps a server transcript into the client turn/block model.
function fromHydrated(turns: AgentHydratedTurn[]): AgentTurn[] {
    return turns.map((t) => ({
        id: nextId(),
        role: t.role,
        blocks: t.blocks.map((b) =>
            b.kind === "tool"
                ? {
                      kind: "tool" as const,
                      step: {
                          id: nextId(),
                          tool: b.tool ?? "",
                          argsSummary: b.args_summary,
                          result: b.result,
                          done: b.done,
                          entityType: b.entity_type,
                          entityId: b.entity_id,
                          openURL: b.open_url,
                      },
                  }
                : { kind: "text" as const, text: b.text ?? "" },
        ),
    }));
}

// Memoized so streaming into the trailing turn doesn't re-render the whole
// transcript on every token (fold copies only the turn it touches).
const TurnView = React.memo(function TurnView({
    turn,
    onOpen,
    streaming = false,
}: {
    turn: AgentTurn;
    onOpen: (url: string) => void;
    // True for the trailing assistant turn while its run is live; puts a
    // blinking caret at the end of the text still being generated.
    streaming?: boolean;
}) {
    if (turn.role === "user") {
        const text = turn.blocks
            .map((b) => (b.kind === "text" ? b.text : ""))
            .join("");
        return (
            <motion.div
                initial={{ opacity: 0, y: 6, scale: 0.98 }}
                animate={{ opacity: 1, y: 0, scale: 1 }}
                transition={{ type: "spring", stiffness: 500, damping: 36 }}
                className="flex justify-end"
            >
                <div className="max-w-[85%] rounded-2xl rounded-br-sm bg-sky-600 text-white px-3 py-2 text-[13px] whitespace-pre-wrap break-words">
                    {text}
                </div>
            </motion.div>
        );
    }
    const lastIdx = turn.blocks.length - 1;
    const segments = segmentBlocks(turn.blocks);
    return (
        <div className="space-y-2">
            {segments.map((seg, si) => {
                if (seg.kind === "tools") {
                    return (
                        <ActivityTrace
                            key={seg.key}
                            steps={seg.steps}
                            live={streaming && si === segments.length - 1}
                            onOpen={onOpen}
                        />
                    );
                }
                const { block: b, index: i } = seg;
                if (b.kind === "text") {
                    if (!b.text) return null;
                    // The trailing block of a live run types itself out; the
                    // rest of the transcript renders statically.
                    return streaming && i === lastIdx ? (
                        <SmoothText key={i} text={b.text} onOpen={onOpen} />
                    ) : (
                        <Markdown key={i} text={b.text} onOpen={onOpen} />
                    );
                }
                if (b.kind === "tool") return null;
                return (
                    <div
                        key={i}
                        className="flex items-start gap-2 rounded-md bg-red-50 border border-red-100 px-2.5 py-2 text-[12px] text-red-700"
                    >
                        <AlertTriangleIcon className="w-3.5 h-3.5 mt-0.5 shrink-0" />
                        <span>{b.message}</span>
                    </div>
                );
            })}
        </div>
    );
});

// SmoothText renders streamed text as a fast typewriter: each frame reveals a
// twelfth of whatever is still hidden, so bursts of deltas (or one whole block
// from a non-streaming provider) type out at a steady pace and the reveal
// converges within ~200ms of the stream ending. Rendering through Markdown on
// a prefix is safe; the parser tolerates a mid-token cut for a frame.
function SmoothText({
    text,
    onOpen,
}: {
    text: string;
    onOpen: (url: string) => void;
}) {
    const [shown, setShown] = React.useState(0);
    React.useEffect(() => {
        if (shown >= text.length) return;
        const raf = requestAnimationFrame(() => {
            setShown((s) =>
                s >= text.length
                    ? s
                    : Math.min(text.length, s + Math.max(1, Math.ceil((text.length - s) / 12))),
            );
        });
        return () => cancelAnimationFrame(raf);
    }, [shown, text]);
    return (
        <Markdown
            text={text.slice(0, Math.min(shown, text.length))}
            onOpen={onOpen}
            caret
            typing={shown < text.length}
        />
    );
}

type Segment =
    | { kind: "tools"; key: string; steps: AgentToolStep[] }
    | { kind: "block"; block: AgentBlock; index: number };

// segmentBlocks folds consecutive tool calls into one trace segment, keyed by
// its first step so a trace keeps its open/closed state as steps stream in.
function segmentBlocks(blocks: AgentBlock[]): Segment[] {
    const out: Segment[] = [];
    blocks.forEach((b, index) => {
        if (b.kind !== "tool") {
            out.push({ kind: "block", block: b, index });
            return;
        }
        const tail = out[out.length - 1];
        if (tail && tail.kind === "tools") tail.steps.push(b.step);
        else out.push({ kind: "tools", key: b.step.id, steps: [b.step] });
    });
    return out;
}

// runPhase names what a live run is doing from the tail of its transcript.
function runPhase(turns: AgentTurn[]): string {
    const last = turns[turns.length - 1];
    if (!last || last.role !== "assistant") return "Remie is thinking";
    const b = last.blocks[last.blocks.length - 1];
    if (b?.kind === "tool" && !b.step.done) return "Remie is working";
    if (b?.kind === "text" && b.live) return "Remie is writing";
    return "Remie is thinking";
}

// Dev builds only; the constant false in production drops the chunk.
const AgentDevTools = import.meta.env.DEV ? React.lazy(() => import("./AgentDevTools")) : null;

function EmptyState({ onDemo, onAsk }: { onDemo: () => void; onAsk: (q: string) => void }) {
    return (
        <div className="flex-1 flex flex-col items-center justify-center text-center px-6 py-10">
            <span className="group mb-3 inline-flex p-2">
                <AgentMark size={44} listen />
            </span>
            <div className="text-[14px] font-semibold text-slate-900">Hi, I'm Remie</div>
            <p className="mt-1 max-w-[260px] text-[12px] leading-relaxed text-slate-500">
                I can look into your outreach and fix things for you. I always ask before changing
                anything.
            </p>
            <RemieSuggestions onPick={onAsk} />
            <div className="mt-6 flex items-center gap-1.5 text-[10.5px] text-slate-400">
                <Kbd combo="mod+i" variant="light" /> to open or close
                <span aria-hidden>·</span>
                <button
                    onClick={() => useAppStore.getState().setShortcutsModalOpen(true)}
                    className="hover:text-slate-600 transition-colors"
                >
                    shortcuts
                </button>
            </div>
            {AgentDevTools && (
                <React.Suspense fallback={null}>
                    <AgentDevTools onDemo={onDemo} />
                </React.Suspense>
            )}
        </div>
    );
}

function resourceFromPath(path: string): string {
    const m = path.match(
        /\/app\/(campaigns|contacts|automations)\/([0-9a-f-]{8,})/i,
    );
    if (!m) return "";
    const kind =
        m[1] === "campaigns"
            ? "campaign"
            : m[1] === "contacts"
              ? "contact"
              : "automation";
    return `${kind}:${m[2]}`;
}

// stripOrigin turns an absolute open_url into a router-relative path.
function stripOrigin(url: string): string {
    try {
        const u = new URL(url, window.location.origin);
        return u.pathname + u.search;
    } catch {
        return url;
    }
}

function relativeTime(value: string | Date): string {
    const date = typeof value === "string" ? new Date(value) : value;
    const diff = Date.now() - date.getTime();
    const sec = Math.round(diff / 1000);
    if (sec < 60) return "just now";
    const min = Math.floor(sec / 60);
    if (min < 60) return `${min}m ago`;
    const hr = Math.floor(min / 60);
    if (hr < 24) return `${hr}h ago`;
    const day = Math.floor(hr / 24);
    if (day < 7) return `${day}d ago`;
    return date.toLocaleDateString("en-US", { month: "short", day: "numeric" });
}
