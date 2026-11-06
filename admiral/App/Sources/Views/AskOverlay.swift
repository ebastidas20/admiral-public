import SwiftUI
import AdmiralCore

/// Several questions at once (an AskUserQuestion or an ACP elicitation), answered one at a time
/// in a sheet-like card above the composer: a step indicator, Back/Next, Submit on the last,
/// and Cancel. Answers are kept while moving back and forth (`AskDraft`). The inline card stays
/// in the timeline as the record.
struct AskOverlay: View {
    let questions: [AskQuestion]
    let onSubmit: ([String]) -> Void
    let onCancel: () -> Void

    @State private var draft: AskDraft

    init(questions: [AskQuestion], onSubmit: @escaping ([String]) -> Void, onCancel: @escaping () -> Void) {
        self.questions = questions
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _draft = State(initialValue: AskDraft(questions: questions))
    }

    /// Probe-only: opens already advanced to `startDraft`, so a drawn step needs no clicking.
    init(questions: [AskQuestion], startDraft: AskDraft,
         onSubmit: @escaping ([String]) -> Void, onCancel: @escaping () -> Void) {
        self.questions = questions
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        _draft = State(initialValue: startDraft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(Theme.attention).frame(width: 6, height: 6)
                Text("Question \(draft.stepLabel)")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.attention)
                    .accessibilityIdentifier("ask-overlay-step")
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.link)
                    .help("Dismiss these questions without answering")
                    .accessibilityIdentifier("ask-overlay-cancel")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Theme.planCardHeader)
            ScrollView {
                AskQuestionView(draft: $draft, index: draft.step)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Back") { draft.back() }
                    .disabled(draft.isFirst)
                    .accessibilityIdentifier("ask-overlay-back")
                Spacer()
                if draft.isLast {
                    Button("Submit answers") { onSubmit(draft.answers) }
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                        .disabled(!draft.isComplete)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("ask-overlay-submit")
                } else {
                    Button("Next") { draft.next() }
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                        .disabled(!draft.canAdvance)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityIdentifier("ask-overlay-next")
                }
            }
            .padding(.horizontal, 14).padding(.bottom, 12).padding(.top, 4)
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.planCardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.bubbleBorder))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.18), radius: 12, y: -2)
        .frame(maxWidth: 760)
        .padding(.horizontal, 28).padding(.bottom, 8)
        .accessibilityIdentifier("ask-overlay")
    }
}
