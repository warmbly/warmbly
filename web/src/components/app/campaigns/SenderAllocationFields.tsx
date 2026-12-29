import { Label, NumberInput } from "@/components/ui/field";
import { OptionSelect } from "./preferences/components/CampaignPreferenceBoolBox";
import type { SenderAllocation } from "@/lib/api/models/app/campaigns/SenderCapacity";

export default function SenderAllocationFields({ value, onChange }: {
    value: SenderAllocation;
    onChange: (value: SenderAllocation) => void;
}) {
    const { priority, allocation_mode: mode, allocation_weight: weight, reserved_slots: slots } = value;
    return (
        <div className="space-y-4">
            <div>
                <Label>Campaign priority</Label>
                <OptionSelect<SenderAllocation["priority"]>
                    aria-label="Campaign priority"
                    cols={3}
                    options={[{ value: "low", label: "Low" }, { value: "normal", label: "Normal" }, { value: "high", label: "High" }]}
                    value={priority}
                    onChange={(priority) => onChange({ ...value, priority })}
                />
                <p className="mt-1.5 text-[11.5px] leading-relaxed text-slate-500">
                    Due follow-ups go first across campaigns. Higher priority breaks ties for new outreach and increases automatic weights.
                </p>
            </div>
            <div>
                <Label>How to share a sender</Label>
                <OptionSelect<SenderAllocation["allocation_mode"]>
                    aria-label="How to share a sender"
                    cols={3}
                    options={[
                        { value: "smart", label: "Smart", hint: "Share evenly with other Smart campaigns." },
                        { value: "weighted", label: "Weighted", hint: "Take a larger or smaller share." },
                        { value: "reserved", label: "Reserved", hint: "Set aside daily slots per sender." },
                    ]}
                    value={mode}
                    onChange={(allocation_mode) => onChange({
                        ...value, allocation_mode,
                        reserved_slots: allocation_mode === "reserved" ? slots || 1 : slots,
                    })}
                />
            </div>
            {mode === "weighted" && (
                <div>
                    <Label htmlFor="sender-allocation-weight">Relative weight</Label>
                    <NumberInput id="sender-allocation-weight" className="w-44" min={0} max={100} value={weight}
                        suffix={weight === 0 ? "Automatic" : undefined}
                        onChange={(allocation_weight) => onChange({ ...value, allocation_weight: Math.round(allocation_weight) })} />
                    <p className="mt-1.5 text-[11.5px] leading-relaxed text-slate-500">
                        Use 0 for automatic weights (low 5, normal 10, high 20), or enter 1 to 100. Smart has weight 10.
                        Two campaigns with weights 70 and 30 split available slots 70% and 30% if both need them.
                    </p>
                </div>
            )}
            {mode === "reserved" && (
                <div>
                    <Label htmlFor="sender-reserved-slots">Daily slots per sender</Label>
                    <NumberInput id="sender-reserved-slots" className="w-40" min={1} max={1000} value={slots}
                        onChange={(reserved_slots) => onChange({ ...value, reserved_slots: Math.round(reserved_slots) })} />
                    <p className="mt-1.5 text-[11.5px] leading-relaxed text-slate-500">
                        The sender sets these aside before splitting the rest. Follow-ups, sending limits and other reservations can reduce this amount.
                    </p>
                </div>
            )}
        </div>
    );
}
