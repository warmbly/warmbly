import Foundation

/// The social step matrix and the checks the server applies on save (models.SocialChannelSpecs, SocialStep.Validate).
enum CampaignSocialRules {
    struct Channel {
        let id: String
        let label: String
        let actions: [String]
        let consent: Bool
        let messageMax: Int
        let commentMax: Int
        let voiceSeconds: Int
        let inviteNoteMax: Int
        let voiceScriptMax: Int
        let inmailSubjectMax: Int
        let inmailBodyMax: Int
        let postAgeMax: Int
        let reactions: [String]
    }

    struct Action {
        let id: String
        let label: String
        let hint: String
        let detail: String
    }

    static let maxVariants = 4
    static let maxComments = 10
    static let variantIDMax = 16
    static let baseVariant = "a"
    /// Notes are checked as written against twice the limit, since variables usually render shorter.
    static let noteSlack = 2

    static let channels: [Channel] = [
        .init(id: "linkedin", label: "LinkedIn",
              actions: ["invite", "message", "inmail", "voice_note", "profile_visit", "follow", "like_post", "comment_post", "endorse", "withdraw_invite"],
              consent: false, messageMax: 8000, commentMax: 1250, voiceSeconds: 60, inviteNoteMax: 300, voiceScriptMax: 840,
              inmailSubjectMax: 200, inmailBodyMax: 1900, postAgeMax: 365,
              reactions: ["like", "celebrate", "support", "love", "insightful", "funny"]),
        .init(id: "instagram", label: "Instagram", actions: ["message", "voice_note", "follow", "like_post", "comment_post"],
              consent: false, messageMax: 1000, commentMax: 2200, voiceSeconds: 60, inviteNoteMax: 0, voiceScriptMax: 840,
              inmailSubjectMax: 0, inmailBodyMax: 0, postAgeMax: 365, reactions: ["like"]),
        .init(id: "whatsapp", label: "WhatsApp", actions: ["message", "voice_note"],
              consent: true, messageMax: 4096, commentMax: 0, voiceSeconds: 300, inviteNoteMax: 0, voiceScriptMax: 4200,
              inmailSubjectMax: 0, inmailBodyMax: 0, postAgeMax: 0, reactions: []),
        .init(id: "telegram", label: "Telegram", actions: ["message", "voice_note"],
              consent: true, messageMax: 4096, commentMax: 0, voiceSeconds: 300, inviteNoteMax: 0, voiceScriptMax: 4200,
              inmailSubjectMax: 0, inmailBodyMax: 0, postAgeMax: 0, reactions: []),
        .init(id: "facebook", label: "Facebook", actions: ["message", "follow", "like_post", "comment_post"],
              consent: true, messageMax: 2000, commentMax: 8000, voiceSeconds: 0, inviteNoteMax: 0, voiceScriptMax: 0,
              inmailSubjectMax: 0, inmailBodyMax: 0, postAgeMax: 365, reactions: ["like"])
    ]

    static let actions: [Action] = [
        .init(id: "invite", label: "Connection request", hint: "With an optional note",
              detail: "Ask to connect, with an optional note. Branch on whether they accept."),
        .init(id: "message", label: "Message", hint: "A direct message", detail: "Send a direct message."),
        .init(id: "inmail", label: "InMail", hint: "Sales Navigator, Recruiter",
              detail: "Message someone outside the account's network. Needs Premium, Sales Navigator or Recruiter, and uses one of the account's InMail credits unless they have an Open Profile."),
        .init(id: "voice_note", label: "Voice note", hint: "A recording, or a written script",
              detail: "Send a voice message: one recording for everyone, or a script each contact hears in the account's own voice."),
        .init(id: "profile_visit", label: "Profile visit", hint: "They may see the visit",
              detail: "View the contact's profile. Best a day or two before an invite."),
        .init(id: "follow", label: "Follow", hint: "Without connecting",
              detail: "Follow the contact, so they get a notification and the account sees their posts."),
        .init(id: "like_post", label: "Like a post", hint: "Their latest post",
              detail: "React to the contact's most recent post. A contact with no recent post is skipped."),
        .init(id: "comment_post", label: "Comment on a post", hint: "From comments you approve",
              detail: "Comment on the contact's latest post with one of the comments you wrote. A contact with no recent post is skipped."),
        .init(id: "endorse", label: "Endorse skills", hint: "Connections only",
              detail: "Endorse up to 3 of the contact's skills. Only 1st-degree connections can be endorsed; others are skipped."),
        .init(id: "withdraw_invite", label: "Withdraw invite", hint: "An unanswered invite",
              detail: "Withdraw a connection request this campaign sent that is still waiting. Anyone else skips this step.")
    ]

    static let reactionLabels = ["like": "Like", "celebrate": "Celebrate", "support": "Support", "love": "Love",
                                 "insightful": "Insightful", "funny": "Funny"]

    /// Keys this editor manages; anything else in a stored step is carried along.
    static let knownKeys: Set<String> = [
        "channel", "action", "note", "fallback_note", "body", "fallback_body", "subject", "fallback_subject",
        "reaction", "post_age_days", "comments", "voice", "max_skills", "variants", "winner", "if_missing"
    ]

    static func channel(_ id: String) -> Channel? { channels.first { $0.id == id } }
    static func action(_ id: String) -> Action? { actions.first { $0.id == id } }
    static func actionLabel(_ id: String) -> String { action(id)?.label ?? id.workspaceLabel }
    static func channelLabel(_ id: String) -> String { channel(id)?.label ?? (id.isEmpty ? "No channel" : id) }
    static func hasVariants(_ action: String) -> Bool { ["invite", "message", "inmail"].contains(action) }
    /// Go counts runes, which are Unicode scalars.
    static func runes(_ text: String) -> Int { text.unicodeScalars.count }

    /// Channels that offer an action, for explaining why another network does not.
    static func offering(_ action: String) -> [String] {
        channels.filter { $0.actions.contains(action) }.map(\.label)
    }

    static func defaults(channel: String, action: String) -> WorkspaceDocument {
        var config: WorkspaceDocument = ["channel": .string(channel), "action": .string(action), "if_missing": .string("skip")]
        switch action {
        case "invite": config["note"] = .string("")
        case "message": config["body"] = .string("")
        case "inmail": config["subject"] = .string(""); config["body"] = .string("")
        case "voice_note": config["voice"] = .object(["mode": .string("recording")])
        case "like_post":
            if let first = Self.channel(channel)?.reactions.first, channel == "linkedin" { config["reaction"] = .string(first) }
            config["post_age_days"] = .integer(30)
        case "comment_post": config["comments"] = .strings([]); config["post_age_days"] = .integer(30)
        case "endorse": config["max_skills"] = .integer(1)
        default: break
        }
        return config
    }

    /// The step moved to another channel or action: what still applies stays, unknown keys stay.
    static func switched(_ config: WorkspaceDocument, channel: String, action: String) -> WorkspaceDocument {
        let extras = config.filter { !knownKeys.contains($0.key) }
        var next: WorkspaceDocument
        if action == config.text("action") {
            next = config
            next["channel"] = .string(channel)
            if let reaction = config["reaction"], !(Self.channel(channel)?.reactions ?? []).contains(reaction.text) { next["reaction"] = nil }
            let ageMax = Self.channel(channel)?.postAgeMax ?? 0
            if config.int("post_age_days") > ageMax { next["post_age_days"] = .integer(ageMax) }
        } else {
            next = defaults(channel: channel, action: action)
            let wrote = ["message", "inmail"]
            if wrote.contains(action) && wrote.contains(config.text("action")) {
                for key in ["body", "fallback_body", "variants", "winner"] where config[key] != nil { next[key] = config[key] }
            }
        }
        if let missing = config["if_missing"] { next["if_missing"] = missing }
        return next.merging(extras) { current, _ in current }
    }

    /// Why the server refuses the step on save, empty when it accepts it.
    static func issues(_ config: WorkspaceDocument) -> [String] {
        let action = config.text("action")
        guard let spec = channel(config.text("channel")) else { return [String(localized: "Choose a network.")] }
        var out: [String] = []
        if !spec.actions.contains(action) {
            out.append(String(localized: "\(spec.label) does not offer \(actionLabel(action).lowercased()). Choose another action."))
        }
        let missing = config.text("if_missing")
        if !["", "skip", "stop"].contains(missing) { out.append(String(localized: "Choose what happens to a contact who can't be reached.")) }
        let noteMax = spec.inviteNoteMax * noteSlack
        let bodyMax = action == "inmail" ? spec.inmailBodyMax : spec.messageMax
        func over(_ text: String, _ max: Int) -> Bool { max > 0 && runes(text) > max }
        if over(config.text("note"), noteMax) || over(config.text("fallback_note"), noteMax) {
            out.append(String(localized: "Shorten the invitation note to \(spec.inviteNoteMax) characters."))
        }
        if over(config.text("body"), bodyMax) || over(config.text("fallback_body"), bodyMax) {
            out.append(String(localized: "Shorten the message to \(bodyMax) characters, \(spec.label)'s limit."))
        }
        if over(config.text("subject"), spec.inmailSubjectMax) || over(config.text("fallback_subject"), spec.inmailSubjectMax) {
            out.append(String(localized: "Shorten the subject to \(spec.inmailSubjectMax) characters."))
        }
        let reaction = config.text("reaction")
        if !reaction.isEmpty, action != "like_post" || !spec.reactions.contains(reaction) {
            out.append(String(localized: "\(spec.label) does not offer that reaction."))
        }
        let age = config.int("post_age_days")
        if age < 0 || age > spec.postAgeMax {
            out.append(String(localized: "Post age is between 0 and \(spec.postAgeMax) days on \(spec.label)."))
        }
        let comments = config["comments"]?.items.map(\.text) ?? []
        if comments.count > maxComments { out.append(String(localized: "A comment step takes at most \(maxComments) comments.")) }
        if comments.contains(where: { over($0, spec.commentMax) }) {
            out.append(String(localized: "Shorten each comment to \(spec.commentMax) characters, \(spec.label)'s limit."))
        }
        let skills = config.int("max_skills")
        if skills != 0, action != "endorse" || !(1...3).contains(skills) { out.append(String(localized: "Endorse between 1 and 3 skills.")) }
        if let voice = config["voice"], case .object(let v) = voice {
            if action != "voice_note" { out.append(String(localized: "Only a voice note step takes a voice note.")) }
            if !["recording", "written"].contains(v.text("mode")) { out.append(String(localized: "Choose a recording or a written script.")) }
            let seconds = v.int("duration_seconds")
            if seconds < 0 || seconds > spec.voiceSeconds {
                out.append(String(localized: "A \(spec.label) voice note is at most \(spec.voiceSeconds) seconds."))
            }
            if v.text("audio_id").utf8.count > 100 || over(v.text("script"), spec.voiceScriptMax) || over(v.text("fallback_script"), spec.voiceScriptMax) {
                out.append(String(localized: "Shorten the voice script to \(spec.voiceScriptMax) characters."))
            }
        }
        let variants = config.rows("variants")
        if !variants.isEmpty && !hasVariants(action) { out.append(String(localized: "Only invitations, messages and InMails take versions.")) }
        if variants.count > maxVariants { out.append(String(localized: "A step takes at most \(maxVariants) extra versions.")) }
        var seen: Set<String> = [baseVariant]
        for variant in variants {
            if let issue = variantIssue(variant, spec: spec, action: action, taken: seen) { out.append(issue) }
            seen.insert(variant.text("id").trimmedField)
        }
        let winner = config.text("winner")
        if !winner.isEmpty && !seen.contains(winner) { out.append(String(localized: "The winning version no longer exists. Choose another, or split by share.")) }
        return out
    }

    static func variantIssue(_ variant: WorkspaceDocument, spec: Channel, action: String, taken: Set<String>) -> String? {
        let id = variant.text("id").trimmedField
        if id.isEmpty || id.utf8.count > variantIDMax || taken.contains(id) {
            return String(localized: "Give each version its own short name (up to \(variantIDMax) characters, not “\(baseVariant)”).")
        }
        let weight = variant.int("weight")
        if weight < 0 || weight > 100 { return String(localized: "Version \(id): the share is between 0 and 100%.") }
        let bodyMax = action == "inmail" ? spec.inmailBodyMax : spec.messageMax
        func over(_ text: String, _ max: Int) -> Bool { max > 0 && runes(text) > max }
        if over(variant.text("note"), spec.inviteNoteMax * noteSlack) || over(variant.text("body"), bodyMax)
            || over(variant.text("subject"), spec.inmailSubjectMax) {
            return String(localized: "Version \(id) is longer than \(spec.label) allows.")
        }
        return nil
    }

    /// Why a saved step would not run yet (SocialStep.Incomplete); the server still saves it as a draft.
    static func incomplete(_ config: WorkspaceDocument) -> String? {
        switch config.text("action") {
        case "message", "inmail":
            return config.text("body").trimmedField.isEmpty ? String(localized: "Write the message before launch; until then contacts reaching this step can't get it.") : nil
        case "comment_post":
            let any = (config["comments"]?.items ?? []).contains { !$0.text.trimmedField.isEmpty }
            return any ? nil : String(localized: "Write at least one comment before launch.")
        case "voice_note":
            let voice = config.object("voice")
            if voice.isEmpty { return String(localized: "Add a recording or a script before launch.") }
            if voice.text("mode") == "recording" && voice.text("audio_id").isEmpty { return String(localized: "Upload a recording before launch.") }
            if voice.text("mode") == "written" && voice.text("script").trimmedField.isEmpty { return String(localized: "Write the script before launch.") }
            return nil
        default:
            return nil
        }
    }
}
