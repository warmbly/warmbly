import type { ReactNode } from "react";
import { ArrowUpRightIcon } from "lucide-react";
import { ConsentIdentity } from "@/components/consent/ConsentScreen";
import { Avatar, AvatarFallback, AvatarImage } from "@/components/ui/avatar";
import { DashboardImage } from "@/components/ui/dashboard-image";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";
import { brandImage } from "@/lib/brands";
import { cn } from "@/lib/utils";

interface IdentityProps {
    info: OAuthConsentInfo;
    graphKit: boolean;
    picker: ReactNode;
}

export default function AppIdentity({ info, graphKit, picker }: IdentityProps) {
    const mark = graphKit ? brandImage("graphkit") : null;
    return (
        <ConsentIdentity
            mark={
                <Avatar aria-hidden className={cn("mt-0.5 size-11 min-[42rem]:mt-0 min-[42rem]:size-[50px]", graphKit ? "rounded-none" : "rounded-xl")}>
                    <AvatarImage
                        src={graphKit ? undefined : info.logo_url || undefined}
                        alt=""
                        className="object-contain"
                    />
                    <AvatarFallback className={cn("rounded-xl text-lg font-semibold uppercase", mark ? "bg-transparent" : "bg-white text-slate-700")}>
                        {mark ? <DashboardImage src={mark} alt="" className="size-full dark:invert" /> : info.name.charAt(0)}
                    </AvatarFallback>
                </Avatar>
            }
            eyebrow={!info.verified && "Unverified app"}
            title={
                <>
                    <bdi>{info.name}</bdi> wants access to{" "}
                    {picker ? "your workspace" : <bdi className="inline-block max-w-full">{info.organization_name}</bdi>}
                </>
            }
            meta={info.website_url && (
                <a
                    href={info.website_url}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="mt-1.5 inline-flex max-w-full items-center gap-0.5 rounded text-[13px] leading-normal font-medium text-[#254750] underline-offset-2 hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 min-[42rem]:mt-3.5 min-[42rem]:text-sm dark:text-[#e0ecef]"
                >
                    <bdi className="min-w-0">{info.website_url.replace(/^https?:\/\//, "")}</bdi>
                    <ArrowUpRightIcon aria-hidden className="size-3.5 shrink-0" />
                </a>
            )}
            picker={picker}
        />
    );
}
