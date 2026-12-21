import type {
    AISkill,
    CreateAISkill,
    UpdateAISkill,
} from "@/lib/api/models/app/skills/Skill";
import Request from "../../Request";

export type BuiltinSkill = Pick<AISkill, "name" | "description" | "content" | "enabled">;
export type SkillCatalog = { data: AISkill[]; builtins?: BuiltinSkill[] };

export async function listSkills(signal?: AbortSignal): Promise<SkillCatalog> {
    return await Request<SkillCatalog>({
        method: "GET",
        url: "/ai/skills",
        params: { include_builtins: true },
        signal,
        authorization: true,
    });
}

export async function createSkill(data: CreateAISkill): Promise<AISkill> {
    return await Request<AISkill>({
        method: "POST",
        url: `/ai/skills`,
        data,
        authorization: true,
    });
}

export async function updateSkill(id: string, data: UpdateAISkill): Promise<AISkill> {
    return await Request<AISkill>({
        method: "PATCH",
        url: `/ai/skills/${id}`,
        data,
        authorization: true,
    });
}

export async function deleteSkill(id: string): Promise<{ deleted: boolean }> {
    return await Request<{ deleted: boolean }>({
        method: "DELETE",
        url: `/ai/skills/${id}`,
        authorization: true,
    });
}
