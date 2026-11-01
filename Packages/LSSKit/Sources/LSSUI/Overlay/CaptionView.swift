import LSSCore
import SwiftUI

/// Two caption lines: frozen text in white, the provisional tail dimmed (DISP-01/02).
/// Text is always rendered verbatim: no Markdown, links or data detectors (D-23, S6).
struct CaptionView: View {
    let model: CaptionModel

    var body: some View {
        VStack(spacing: 4) {
            if let status = model.status {
                Text(verbatim: status)
                    .font(.system(size: model.fontSize * 0.6, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                ForEach(Array(model.state.lines.enumerated()), id: \.offset) { _, line in
                    (Text(verbatim: line.committed)
                        + Text(verbatim: line.committed.isEmpty || line.provisional.isEmpty ? "" : " ")
                        + Text(verbatim: line.provisional).foregroundColor(.white.opacity(0.6)))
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
                .fill(.black.opacity(isEmpty ? 0 : 0.6))
        )
        .shadow(color: .black.opacity(0.6), radius: 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.15), value: isEmpty)
    }

    private var isEmpty: Bool { model.status == nil && model.state.isEmpty }
}
