import AgentAppCore
import SwiftUI

struct HermesLogoMark: View {
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(hex: 0x20222A), Color(hex: 0x121318)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )

            HStack(spacing: size * 0.22) {
                Capsule()
                    .fill(Color.white)
                    .frame(width: size * 0.11, height: size * 0.48)
                Capsule()
                    .fill(Color.white)
                    .frame(width: size * 0.11, height: size * 0.48)
            }

            Capsule()
                .fill(Color(hex: 0x679EFE))
                .frame(width: size * 0.56, height: size * 0.10)
                .rotationEffect(.degrees(-16))
        }
        .frame(width: size, height: size)
    }
}
