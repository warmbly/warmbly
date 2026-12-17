import type { ReactNode } from "react";
import { ArrowUpRightIcon } from "lucide-react";
import BrandMark from "@/components/shared/BrandMark";
import { Avatar, AvatarFallback, AvatarImage } from "@/components/ui/avatar";
import { DashboardImage } from "@/components/ui/dashboard-image";
import type { OAuthConsentInfo } from "@/lib/api/models/app/oauth/OAuthApp";
import { brandImage } from "@/lib/brands";
import { cn } from "@/lib/utils";
import "./identity.css";

interface IdentityProps {
    info: OAuthConsentInfo;
    graphKit: boolean;
    picker: ReactNode;
}

export default function AppIdentity({ info, graphKit, picker }: IdentityProps) {
    const fallback = graphKit ? brandImage("graphkit") : null;
    return (
        <header className="oauth-identity min-w-0 px-5 pt-5 pb-6 sm:px-6 min-[42rem]:pt-7 min-[42rem]:pb-40 md:px-[30px] md:pt-8">
            <BrandMark tone="inherit" className="-ml-1.5 flex w-fit max-w-full items-center gap-1.5 rounded leading-tight focus-visible:outline-2 focus-visible:outline-offset-2 max-sm:[&_span]:text-base" />
            <div className="mt-5 grid grid-cols-[auto_minmax(0,1fr)] items-start gap-x-3 gap-y-1.5 min-[42rem]:mt-[52px] min-[42rem]:block">
                <Avatar aria-hidden className={cn("mt-0.5 size-11 min-[42rem]:mt-0 min-[42rem]:size-[50px]", graphKit ? "rounded-none" : "rounded-xl")}>
                    <AvatarImage
                        src={graphKit ? "https://graphkit.com/favicon.svg" : info.logo_url || undefined}
                        alt=""
                        className="object-contain"
                    />
                    <AvatarFallback className={cn("rounded-xl text-lg font-semibold uppercase", fallback ? "bg-transparent" : "bg-white text-slate-700")}>
                        {fallback ? <DashboardImage src={fallback} alt="" className="size-full" /> : info.name.charAt(0)}
                    </AvatarFallback>
                </Avatar>
                <div className="min-w-0 min-[42rem]:mt-[18px]">
                    {!info.verified && <p className="mb-1.5 text-[13px] font-semibold text-amber-800">Unverified app</p>}
                    <h1 className="text-[22px] leading-[1.15] font-semibold tracking-[-0.045em] text-balance min-[42rem]:text-[clamp(24px,3.8vw,32px)]">
                        <bdi>{info.name}</bdi> wants access to{" "}
                        {picker ? "your workspace" : <bdi className="inline-block max-w-full">{info.organization_name}</bdi>}
                    </h1>
                    {info.website_url && (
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
                </div>
            </div>
            {picker && <div className="mt-5">{picker}</div>}
        </header>
    );
}
