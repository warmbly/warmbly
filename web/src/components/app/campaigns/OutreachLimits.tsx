import { useId } from "react";
import { NumberInput } from "@/components/ui/field";
import { SettingRow, Toggle } from "./preferences/components/CampaignPreferenceBoolBox";

type Limits = { maxPerCompany: number; excludeContacted: boolean };

export default function OutreachLimits({ maxPerCompany, excludeContacted, onChange }: Limits & {
    onChange: (limits: Limits) => void;
}) {
    const id = useId();
    return (
        <div className="space-y-4">
            <SettingRow
                title="Skip leads contacted by other campaigns"
                description="Check this workspace’s email and social campaigns, including sends already queued. Follow-ups within this campaign can continue."
                control={
                    <Toggle
                        ariaLabel="Skip leads contacted by other campaigns"
                        value={excludeContacted}
                        onChange={(v) => onChange({ maxPerCompany, excludeContacted: v })}
                    />
                }
            />
            <SettingRow
                title="Maximum leads per company"
                description="Count distinct people reached across the workspace. Set 1 for one person per company or 0 for no limit. Warmbly uses a company ID, work domain or company name when available."
                control={
                    <>
                        <label htmlFor={id} className="sr-only">Maximum leads per company</label>
                        <NumberInput
                            id={id}
                            min={0}
                            max={10000}
                            value={maxPerCompany}
                            onChange={(v) => onChange({ maxPerCompany: Math.trunc(v), excludeContacted })}
                            suffix={maxPerCompany === 0 ? "off" : maxPerCompany === 1 ? "lead" : "leads"}
                            className="w-36"
                        />
                    </>
                }
            />
        </div>
    );
}
