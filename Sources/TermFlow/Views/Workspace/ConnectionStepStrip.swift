import SwiftUI

enum ConnectionStepState {
    case pending
    case active
    case done
    case failed
}

struct ConnectionStepItem: Identifiable {
    let id: Int
    let title: String
    let state: ConnectionStepState
}

/// 横向节点式连接步骤条：每个步骤一个节点，节点之间用连线表示推进进度。
struct ConnectionStepStrip: View {
    let steps: [ConnectionStepItem]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                stepColumn(index: index, step: step)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func stepColumn(index: Int, step: ConnectionStepItem) -> some View {
        let leftDone = index > 0 && steps[index - 1].state == .done
        let rightDone = step.state == .done
        return VStack(spacing: 5) {
            ZStack {
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(leftDone ? TermFlowPalette.statusOK.opacity(0.55) : TermFlowPalette.divider)
                        .frame(height: 1.5)
                        .opacity(index == 0 ? 0 : 1)
                    Rectangle()
                        .fill(rightDone ? TermFlowPalette.statusOK.opacity(0.55) : TermFlowPalette.divider)
                        .frame(height: 1.5)
                        .opacity(index == steps.count - 1 ? 0 : 1)
                }
                Circle()
                    .fill(TermFlowPalette.panelBackground)
                    .frame(width: 20, height: 20)
                nodeIcon(for: step.state)
            }
            .frame(height: 20)

            Text(step.title)
                .font(.system(size: 9, weight: step.state == .pending ? .regular : .medium))
                .foregroundStyle(labelColor(for: step.state))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func nodeIcon(for state: ConnectionStepState) -> some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TermFlowPalette.statusOK)
        case .active:
            ProgressView()
                .controlSize(.small)
                .tint(TermFlowPalette.accent)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TermFlowPalette.statusError)
        case .pending:
            Image(systemName: "circle.dotted")
                .font(.system(size: 14))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
    }

    private func labelColor(for state: ConnectionStepState) -> Color {
        switch state {
        case .pending:
            return TermFlowPalette.textSecondary
        case .active, .done:
            return TermFlowPalette.textPrimary
        case .failed:
            return TermFlowPalette.statusError
        }
    }
}
