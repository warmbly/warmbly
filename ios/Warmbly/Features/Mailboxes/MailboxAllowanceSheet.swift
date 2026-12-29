import SwiftUI

/// Read-only explanation of `GET /emails/allowance`; requests for more happen on the Limits page, never a plan or payment change here.
struct MailboxAllowanceSheet: View {
    let store: MailboxesStore

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var issue: String?
    @State private var loading = false

    private var allowance: MailboxAllowance? { store.allowance }

    var body: some View {
        NavigationStack {
            List {
                if let issue {
                    Section {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                        Button("Try again") { Task { await refresh() } }
                    }
                }
                if let allowance {
                    summary(allowance)
                    usage(allowance)
                    nextSteps(allowance)
                } else if issue == nil {
                    Section {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Mailbox allowance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .refreshable { await refresh() }
            .task { await refresh() }
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            try await store.refreshAllowance(env.api)
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            issue = (error as? APIError)?.httpStatusForMailbox == 403
                ? "The allowance takes the Manage mailboxes permission."
                : "Couldn't load the allowance. \(error.localizedDescription)"
        }
    }

    // MARK: Sections

    private func summary(_ a: MailboxAllowance) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(title(a))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(WTheme.ink)
                Text(explanation(a))
                    .font(.system(size: 14))
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func usage(_ a: MailboxAllowance) -> some View {
        let used = a.used ?? 0
        if let cap = a.allowance, !a.needsPlan {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Connected mailboxes") {
                        Text("\(used.formatted()) of \(cap.formatted())").monospacedDigit()
                    }
                    ProgressView(value: Double(min(used, cap)), total: Double(max(cap, 1)))
                        .tint(used >= cap ? WTheme.negative : (Double(used) >= Double(cap) * 0.8 ? WTheme.warning : WTheme.accent))
                    Text(basisLine(a))
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                .padding(.vertical, 2)
                if let remaining = a.remaining {
                    LabeledContent("Room for", value: remaining == 1 ? "1 more" : "\(remaining.formatted()) more")
                }
            }
        } else if a.allowance == nil {
            Section {
                LabeledContent("Connected mailboxes", value: used.formatted())
            }
        }
    }

    @ViewBuilder
    private func nextSteps(_ a: MailboxAllowance) -> some View {
        if let pending = a.pendingRequest {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Label(pendingTitle(pending), systemImage: "clock")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.ink)
                    Text("It is waiting for review. Once approved the new allowance applies here straight away, and a connect that was refused meanwhile goes through on a retry.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            } header: {
                Text("Open request")
            }
        }
        Section {
            if a.paid == true, a.allowance != nil {
                NavigationLink {
                    OrganizationLimitsView()
                } label: {
                    Label(a.pendingRequest == nil ? "Request a higher allowance" : "Limits and requests", systemImage: "arrow.up.circle")
                }
            } else {
                NavigationLink {
                    OrganizationLimitsView()
                } label: {
                    Label("Limits and requests", systemImage: "gauge.with.dots.needle.33percent")
                }
            }
        } footer: {
            Text(footer(a))
        }
    }

    // MARK: Copy

    private func title(_ a: MailboxAllowance) -> String {
        if a.needsPlan { return "Mailboxes start with a plan" }
        if a.allowance == nil { return "This workspace holds unlimited mailboxes" }
        if a.isFull { return "You've reached your mailbox allowance" }
        return "Your mailbox allowance"
    }

    private func planLabel(_ a: MailboxAllowance) -> String {
        let name = (a.planName ?? "").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "your plan" : name
    }

    private func perSend(_ n: Int) -> String {
        n <= 1 ? "one mailbox for every send a day" : "one mailbox for every \(n) sends a day"
    }

    private func explanation(_ a: MailboxAllowance) -> String {
        let cap = a.allowance.map { $0.formatted() } ?? ""
        switch a.basis {
        case "unlimited":
            return "There is no cap on mailboxes here. Connect as many as you need."
        case "free":
            return (a.allowance ?? 0) > 0
                ? "Without a paid plan this workspace holds up to \(cap) mailboxes, warming in the free pool. A paid plan holds more and warms them in the Regular pool."
                : "Connecting and warming mailboxes starts with a plan. Every plan warms its mailboxes in the Regular pool."
        case "override":
            return "This workspace's allowance was raised to \(cap) mailboxes by an approved request. Ask again when you need more."
        case "plan":
            return "\(planLabel(a).capitalizedFirst) holds \(cap) mailboxes."
        default:
            let sends = a.planDailySends.map { "\($0.formatted()) sends a day holds \(cap) mailboxes, far more than safe sending needs." } ?? ""
            return "Mailboxes are unlimited on \(planLabel(a)) under fair use: \(perSend(a.sendsPerMailbox ?? 1)) the plan includes. \(sends)"
        }
    }

    private func basisLine(_ a: MailboxAllowance) -> String {
        switch a.basis {
        case "fair_use":
            if let sends = a.planDailySends {
                return "\(sends.formatted()) sends a day on \(planLabel(a)), \(perSend(a.sendsPerMailbox ?? 1))"
            }
            return "Fair use on \(planLabel(a))"
        case "override": return "Raised for this workspace by an approved request"
        case "free": return "Free allowance"
        default: return "Set by \(planLabel(a))"
        }
    }

    private func pendingTitle(_ pending: MailboxAllowanceRequest) -> String {
        let count = pending.requested.map { "\($0.formatted()) mailboxes" } ?? "more mailboxes"
        if let at = pending.submittedAt {
            return "You asked for \(count) on \(at.formatted(date: .abbreviated, time: .omitted))"
        }
        return "You asked for \(count)"
    }

    private func footer(_ a: MailboxAllowance) -> String {
        if a.paid != true {
            return "A paid plan holds one mailbox for every send a day it includes. Plans aren't changed in the app; the Limits page shows usage and any request."
        }
        if a.allowance == nil {
            return "The Limits page shows usage for every workspace limit."
        }
        return "A request keeps your plan and asks for a higher allowance. A person reviews it, usually within a business day. Plans aren't changed in the app."
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
