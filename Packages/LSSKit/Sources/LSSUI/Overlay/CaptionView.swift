import LSSCore
import SwiftUI

/// One finished caption block on one or two lines, never provisional text (D-31).
/// Text is always rendered verbatim: no Markdown, links or data detectors (D-23, S6).
struct CaptionView: View {
    let model: CaptionModel

    var body: some View {
        VStack(spacing: 4) {
            if let n = model.countdown {
                // v0.5 WP11: the sound (and captions) start when this reaches zero.
                HStack(spacing: 12) {
                    Text(verbatim: "\(n)")
                        .font(.system(size: model.fontSize * 1.1, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                        .frame(width: model.fontSize * 1.6, height: model.fontSize * 1.6)
                        .background(Circle().stroke(.white.opacity(0.8), lineWidth: 3))
                    Text(verbatim: model.countdownLabel)
                        .font(.system(size: model.fontSize * 0.6, weight: .medium))
                }
                .foregroundStyle(.white)
                .animation(.easeInOut(duration: 0.3), value: n)
            } else if let note = model.pausedNote {
                Label(note, systemImage: "pause.fill")
                    .font(.system(size: model.fontSize * 0.6, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            } else if let status = model.status {
                Text(verbatim: status)
                    .font(.system(size: model.fontSize * 0.6, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                ForEach(Array(model.state.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.system(size: model.fontSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.black.opacity(isEmpty ? 0 : 0.65))
        )
        .shadow(color: .black.opacity(0.6), radius: 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.15), value: isEmpty)
    }

    private var isEmpty: Bool {
        model.status == nil && model.state.isEmpty && model.countdown == nil && model.pausedNote == nil
    }
}
