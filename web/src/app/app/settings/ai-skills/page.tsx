// AI skills (org playbooks): the settings surface for the reusable instructions
// the AI assistant, research, and reply drafts follow. A list of skills opens a
// right-side drawer with a name, one-line description, enable toggle, and a
// markdown body. Requires Manage settings.

import React from "react";
import { AnimatePresence, motion } from "framer-motion";
import toast from "react-hot-toast/headless";
import {
    SparklesIcon, SendIcon, ActivityIcon, FlameIcon, InboxIcon, PenLineIcon, ServerIcon,
    ChartNoAxesCombinedIcon, WorkflowIcon, ChevronRightIcon, RotateCcwIcon,
    PlusIcon,
    XIcon,
    Trash2Icon,
    Loader2Icon,
    CheckIcon,
} from "lucide-react";
import {
    useSkills,
    useToggleSkill,
    useCreateSkill,
    useUpdateSkill,
    useDeleteSkill,
} from "@/lib/api/hooks/app/skills/useSkills";
import type { BuiltinSkill } from "@/lib/api/client/app/skills/skills";
import useWorkspaceWritable from "@/hooks/useWorkspaceWritable";
import type { AppError } from "@/lib/api/client/normalizeError";
import buildError from "@/lib/helper/buildError";
import { usePermission } from "@/hooks/usePermission";
import { useConfirm } from "@/hooks/context/confirm";
import { SearchInput, TextInput } from "@/components/ui/field";
import { Textarea } from "@/components/ui/textarea";
import { Toggle } from "@/components/app/campaigns/preferences/components/CampaignPreferenceBoolBox";
import { SectionShell, Section } from "../_components/SectionShell";

type DraftSkill = BuiltinSkill & { id?: string; original?: BuiltinSkill };

const guides: Record<string, { label: string; Icon: typeof SparklesIcon }> = {
    "warmbly-outreach": { label: "Campaign outreach", Icon: SendIcon },
    "warmbly-deliverability": { label: "Deliverability", Icon: ActivityIcon },
    "warmbly-warmup": { label: "Mailbox warmup", Icon: FlameIcon },
    "warmbly-inbox": { label: "Inbox replies", Icon: InboxIcon },
    "warmbly-copywriting": { label: "Copywriting", Icon: PenLineIcon },
    "warmbly-infrastructure": { label: "Infrastructure", Icon: ServerIcon },
    "warmbly-optimization": { label: "Campaign optimization", Icon: ChartNoAxesCombinedIcon },
    "warmbly-graphkit": { label: "GraphKit", Icon: WorkflowIcon },
};

function skillKey(name: string) {
    return name.trim().toLowerCase();
}

export default function SkillsSettingsPage() {
    const canManage = usePermission("MANAGE_SETTINGS");
    const { writable, reason } = useWorkspaceWritable();
    const skills = useSkills(canManage);
    const toggle = useToggleSkill();
    const [query, setQuery] = React.useState("");
    const [editing, setEditing] = React.useState<DraftSkill | null>(null);
    const opener = React.useRef<HTMLElement | null>(null);
    function openEditor(skill: DraftSkill) {
        opener.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
        setEditing(skill);
    }
    function closeEditor() {
        setEditing(null);
        opener.current?.focus({ preventScroll: true });
    }

    const rows = skills.data?.data ?? [];
    const originals = skills.data?.builtins ?? [];
    const overrides = new Map(rows.map((s) => [skillKey(s.name), s]));
    const names = new Set(originals.map((s) => s.name));
    const library: DraftSkill[] = originals.map((original) => ({ ...(overrides.get(original.name) ?? original), original }));
    const custom = rows.filter((s) => !names.has(skillKey(s.name)));
    const all = [...library, ...custom];
    const filter = skillKey(query);
    const matches = (s: DraftSkill) =>
        [s.name, s.description, s.original && guides[s.original.name]?.label].some((text) => text?.toLowerCase().includes(filter));
    const enabled = all.filter((s) => s.enabled).length;

    function list(items: DraftSkill[]) {
        return (
            <div className="divide-y divide-slate-100">
                {items.map((s) => (
                    <SkillRow
                        key={s.original?.name ?? s.id}
                        skill={s}
                        busy={toggle.isPending}
                        writable={writable}
                        onOpen={() => openEditor(s)}
                        onToggle={(value) => toggle.mutate({ ...s, enabled: value }, {
                            onError: (error: unknown) => toast.error(buildError(error as AppError)),
                        })}
                    />
                ))}
            </div>
        );
    }

    return (
        <SectionShell
            title="AI skills"
            description="Remie and connected agents discover enabled playbooks and load the instructions they need. Each action still follows workspace permissions."
            actions={
                canManage && (
                    <button
                        type="button"
                        title={reason}
                        disabled={!writable || toggle.isPending || !skills.data}
                        onClick={() => openEditor({ name: "", description: "", content: "", enabled: true })}
                        className="h-7 px-3 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
                    >
                        <PlusIcon className="w-3 h-3" />
                        New skill
                    </button>
                )
            }
        >
            {!canManage ? (
                <Section eyebrow="Manage settings permission required">Ask a workspace admin for access to skills.</Section>
            ) : skills.isPending ? (
                <Section eyebrow="Loading skills"><div className="h-16 rounded bg-slate-100 animate-pulse" /></Section>
            ) : skills.isError ? (
                <Section eyebrow="Could not load skills">
                    <button type="button" className="text-sky-700 text-[12.5px]" onClick={() => void skills.refetch()}>Try again</button>
                </Section>
            ) : (
                <>
                    <Section
                        eyebrow={enabled + " of " + all.length + " skills enabled"}
                        description={reason || "Open a built-in skill to adapt it for your team. You can restore the original at any time."}
                        actions={<SearchInput value={query} onChange={setQuery} placeholder="Find a skill" className="w-full sm:w-48" />}
                    >
                        {library.some(matches) && list(library.filter(matches))}
                        {!all.some(matches) && (
                            <p className="text-[12px] text-slate-500">{filter ? "No skills match this search." : "Create a skill to get started."}</p>
                        )}
                    </Section>
                    {custom.some(matches) && <Section eyebrow="Your playbooks">{list(custom.filter(matches))}</Section>}
                </>
            )}
            <SkillDrawer
                draft={canManage ? editing : null}
                writable={writable}
                catalog={all}
                onClose={closeEditor}
            />
        </SectionShell>
    );
}

function SkillRow({ skill, onOpen, onToggle, busy, writable }: {
    skill: DraftSkill; onOpen: () => void; onToggle: (value: boolean) => void; busy: boolean; writable: boolean;
}) {
    const guide = skill.original && guides[skill.original.name];
    const Icon = guide?.Icon ?? SparklesIcon;
    const label = guide?.label ?? skill.name;
    return (
        <div className="flex items-center gap-3">
            <button type="button" onClick={onOpen} disabled={busy}
                className="flex flex-1 min-w-0 items-center gap-3 text-left rounded-md px-1.5 py-3 hover:bg-slate-50 transition-colors">
                <span className={`size-8 rounded-md flex items-center justify-center shrink-0 ${skill.enabled ? "bg-sky-50 text-sky-700" : "bg-slate-100 text-slate-500"}`}>
                    <Icon className="size-4" />
                </span>
                <span className="flex-1 min-w-0">
                    <span className="flex flex-wrap gap-x-2 gap-y-1 items-baseline">
                        <span className="text-[12.5px] font-medium text-slate-900 truncate">{label}</span>
                        {skill.original && (
                            <span className="text-[10.5px] text-slate-500">{skill.id ? "Customized" : "Built-in"}</span>
                        )}
                    </span>
                    <span className="block text-[11.5px] leading-relaxed text-slate-500 break-words">{skill.description || skill.name}</span>
                </span>
                <ChevronRightIcon className="size-3.5 text-slate-400 shrink-0" />
            </button>
            <Toggle value={skill.enabled} onChange={onToggle} disabled={busy || !writable} ariaLabel={"Enable " + label} />
        </div>
    );
}

function SkillDrawer({ draft, onClose, catalog, writable }: {
    draft: DraftSkill | null; onClose: () => void; catalog: DraftSkill[]; writable: boolean;
}) {
    const create = useCreateSkill();
    const update = useUpdateSkill();
    const del = useDeleteSkill();
    const confirm = useConfirm();

    const [name, setName] = React.useState("");
    const [description, setDescription] = React.useState("");
    const [content, setContent] = React.useState("");
    const [enabled, setEnabled] = React.useState(true);

    React.useEffect(() => {
        if (!draft) return;
        setName(draft.name);
        setDescription(draft.description);
        setContent(draft.content);
        setEnabled(draft.enabled);
    }, [draft]);

    const saving = create.isPending || update.isPending || del.isPending;
    const dirty = draft && (draft.name !== name || draft.description !== description ||
        draft.content !== content || draft.enabled !== enabled);
    const bytes = new TextEncoder().encode(content).length;
    const tooLong = bytes > 32 * 1024;

    function requestClose() {
        if (saving || document.querySelector('[role="alertdialog"], [data-floating]')) return;
        if (dirty) confirm.show("Discard the changes to this skill?", onClose, undefined, { confirmLabel: "Discard changes" });
        else onClose();
    }

    function handleKey(event: React.KeyboardEvent<HTMLElement>) {
        const alert = document.querySelector<HTMLElement>('[role="alertdialog"]');
        if (event.key === "Escape" && !alert) {
            event.stopPropagation();
            requestClose();
        }
        if (event.key !== "Tab") return;
        const panel = alert ?? event.currentTarget;
        const controls = panel.querySelectorAll<HTMLElement>("button:enabled, input:enabled, textarea:enabled, summary");
        const first = controls[0];
        const last = controls[controls.length - 1];
        if (!first || !last) return;
        if (!panel.contains(document.activeElement) || document.activeElement === (event.shiftKey ? first : last)) {
            event.preventDefault();
            (event.shiftKey ? last : first).focus();
        }
    }

    async function save() {
        if (!writable || saving || tooLong || !dirty) return;
        if (catalog.some((s) => skillKey(s.name) === skillKey(name) && (!draft?.id || s.id !== draft.id)) && !draft?.original) {
            toast.error("That name is already in use. Open the existing skill to edit it.");
            return;
        }
        if (!name.trim()) {
            toast.error("A name is required");
            return;
        }
        try {
            if (draft?.id) {
                await update.mutateAsync({ id: draft.id, data: { name, description, content, enabled } });
            } else {
                await create.mutateAsync({ name, description, content, enabled });
            }
            toast.success("Skill saved");
            onClose();
        } catch (e) {
            toast.error(buildError(e as AppError));
        }
    }

    function remove() {
        if (!draft?.id || !writable || saving) return;
        const id = draft.id;
        const reset = !!draft.original;
        const message = reset
            ? "Restore the built-in playbook and turn it on? Your workspace edits will be removed."
            : "Delete this skill? Agents will stop seeing it in the workspace catalog.";
        confirm.show(message, async () => {
            try {
                await del.mutateAsync(id);
                toast.success(reset ? "Built-in skill restored" : "Skill deleted");
                onClose();
            } catch (e) {
                toast.error(buildError(e as AppError));
            }
        }, undefined, reset ? { title: "Restore built-in skill", confirmLabel: "Restore", tone: "primary" } : undefined);
    }

    return (
        <AnimatePresence>
            {draft && (
                <>
                    <motion.div
                        initial={{ opacity: 0 }}
                        animate={{ opacity: 1 }}
                        exit={{ opacity: 0 }}
                        onClick={requestClose}
                        className="fixed inset-0 z-40 bg-slate-900/30"
                    />
                    <motion.aside
                        role="dialog" aria-modal="true" aria-label="Skill editor"
                        onKeyDown={handleKey}
                        initial={{ x: "100%" }}
                        animate={{ x: 0 }}
                        exit={{ x: "100%" }}
                        transition={{ type: "spring", stiffness: 380, damping: 40 }}
                        className="fixed right-0 top-0 z-50 h-full w-full sm:w-[520px] bg-white border-l border-slate-200 shadow-[0_0_60px_-12px_rgba(15,23,42,0.3)] flex flex-col"
                    >
                        <div className="shrink-0 px-5 h-14 flex items-center gap-3 border-b border-slate-200">
                            <div className="size-7 rounded-md bg-sky-50 border border-sky-100 text-sky-600 flex items-center justify-center">
                                <SparklesIcon className="w-4 h-4" />
                            </div>
                            <div className="text-[13px] font-semibold text-slate-900 flex-1">
                                {!writable ? "View skill" : draft.original ? "Customize built-in skill" : draft.id ? "Edit skill" : "New skill"}
                            </div>
                            <button type="button" aria-label="Close skill editor" autoFocus={!writable} disabled={saving} onClick={requestClose} className="size-7 rounded-md text-slate-500 hover:text-slate-900 hover:bg-slate-100 inline-flex items-center justify-center transition-colors">
                                <XIcon className="w-4 h-4" />
                            </button>
                        </div>

                        <div className="flex-1 min-h-0 overflow-y-auto px-5 py-4 space-y-4">
                            <Field label="Name" hint={draft.original ? "Agents load this playbook by its built-in name." : "Choose a short name agents can recognize."}>
                                <TextInput aria-label="Name" autoFocus={!draft.original} disabled={!!draft.original || saving || !writable} value={name} onChange={setName} placeholder="Objection handling" className="w-full" />
                            </Field>
                            <Field label="Description" hint="One line so the AI knows when to use it.">
                                <TextInput aria-label="Description" disabled={saving || !writable} autoFocus={!!draft.original} value={description} onChange={setDescription} placeholder="How to respond to common pushback" className="w-full" />
                            </Field>
                            <Field label="Enabled" hint="Only enabled skills are shown to the AI.">
                                <Toggle value={enabled} onChange={setEnabled} disabled={saving || !writable} ariaLabel="Enable this skill" />
                            </Field>
                            <Field label="Playbook" hint="Markdown. Plain instructions the AI should follow.">
                                <Textarea
                                    aria-label="Playbook" readOnly={!writable} disabled={saving}
                                    value={content}
                                    onChange={(e) => setContent(e.target.value)}
                                    rows={14}
                                    placeholder={"When a prospect says it's too expensive:\n- acknowledge the concern\n- ask what they are comparing to\n- ..."}
                                    className="w-full font-mono text-[12px]"
                                />
                                <p className={tooLong ? "text-red-600 text-[11.5px]" : "text-slate-500 text-[11.5px]"}>
                                    {bytes.toLocaleString()} of 32,768 bytes
                                </p>
                                {draft.original && draft.id && (
                                    <details className="mt-3 text-[12px] text-slate-600">
                                        <summary className="cursor-pointer font-medium text-sky-700">View original instructions</summary>
                                        <p className="mt-2 whitespace-pre-wrap break-words leading-relaxed">{draft.original.content}</p>
                                    </details>
                                )}
                            </Field>
                        </div>

                        <div className="shrink-0 h-14 px-5 flex items-center gap-2 border-t border-slate-200 bg-slate-50/60">
                            <button
                                type="button"
                                onClick={save}
                                disabled={saving || !writable || tooLong || !dirty}
                                className="h-7 px-3 rounded-md bg-slate-900 hover:bg-slate-800 text-white text-[12px] font-medium inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
                            >
                                {saving ? <Loader2Icon className="w-3 h-3 animate-spin" /> : <CheckIcon className="w-3 h-3" />}
                                Save
                            </button>
                            {draft.id && (
                                <button
                                    type="button"
                                    onClick={remove}
                                    disabled={saving || !writable}
                                    className="h-7 px-2.5 rounded-md text-[12px] text-red-600 hover:text-white hover:bg-red-600 font-medium inline-flex items-center gap-1.5 transition-colors ml-auto"
                                >
                                    {draft.original ? <RotateCcwIcon className="size-3" /> : <Trash2Icon className="size-3" />}
                                    {draft.original ? "Restore default" : "Delete"}
                                </button>
                            )}
                        </div>
                    </motion.aside>
                </>
            )}
        </AnimatePresence>
    );
}

function Field({ label, hint, children }: { label: string; hint?: string; children: React.ReactNode }) {
    return (
        <div>
            <div className="text-[12.5px] font-medium text-slate-900">{label}</div>
            {hint && <div className="text-[11px] text-slate-500 mb-1.5">{hint}</div>}
            {children}
        </div>
    );
}
