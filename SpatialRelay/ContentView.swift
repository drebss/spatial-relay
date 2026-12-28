import SwiftUI

struct ContentView: View {
    @ObservedObject var viewModel: RelayViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let message = viewModel.message {
                messageBanner(message)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }

            if showsLiveSection {
                liveSection
                    .padding(.top, 14)
            }

            primaryButton
                .padding(.top, 16)
        }
        .padding(18)
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: viewModel.isRelaying)
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: viewModel.message)
        .onAppear { viewModel.refresh(preservingError: true) }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Spatialize All")
                    .font(.system(size: 15, weight: .semibold))

                Spacer(minLength: 8)

                moreMenu
            }

            HStack(spacing: 5) {
                Image(systemName: viewModel.outputSymbolName)
                    .font(.system(size: 10.5, weight: .medium))
                    .accessibilityHidden(true)

                Text(viewModel.outputDetail)
                    .font(.system(size: 11.5))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.secondary)
            .help(viewModel.outputDetail)
            .accessibilityElement(children: .combine)
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Quit Spatialize All", systemImage: "power") {
                viewModel.quitApplication()
            }
            .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 20, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More options")
        .accessibilityLabel("More options")
    }

    // MARK: - Live state

    private var showsLiveSection: Bool {
        viewModel.isRelaying && !viewModel.isBusy
    }

    private var liveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(.primary)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text("Relaying")
                    .font(.system(size: 12, weight: .semibold))

                Spacer(minLength: 8)

                Text(viewModel.latencyLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .help("Audio queued in the app. This excludes Bluetooth and device playback latency.")
            }
            .frame(minHeight: 16)

            meter

            if viewModel.droppedFrameCount > 0 {
                Text("\(viewModel.droppedFrameCount) frames dropped")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            hint
                .padding(.top, 2)
        }
    }

    private var meter: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))

                Capsule()
                    .fill(.primary)
                    .frame(
                        width: max(proxy.size.width * viewModel.meterLevel, viewModel.meterLevel > 0.001 ? 5 : 0)
                    )
                    .animation(.linear(duration: 0.12), value: viewModel.meterLevel)
            }
        }
        .frame(height: 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Relayed audio level")
        .accessibilityValue("\(Int(viewModel.meterLevel * 100)) percent")
    }

    private var hint: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "headphones")
                .font(.system(size: 11, weight: .medium))
                .accessibilityHidden(true)

            Text("Choose **Fixed** or **Head Tracked** in Control Center.")
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
    }

    // MARK: - Message

    private func messageBanner(_ message: RelayViewModel.Message) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: message.kind.symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message.text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Controls

    @ViewBuilder
    private var primaryButton: some View {
        if #available(macOS 26.0, *) {
            Button(action: viewModel.toggleRelay) {
                primaryButtonLabel
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(!viewModel.canToggleRelay)
            .keyboardShortcut(.return, modifiers: [])
        } else {
            Button(action: viewModel.toggleRelay) {
                primaryButtonLabel
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(!viewModel.canToggleRelay)
            .keyboardShortcut(.return, modifiers: [])
        }
    }

    private var primaryButtonLabel: some View {
        HStack(spacing: 7) {
            if viewModel.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .tint(.primary)
                Text(viewModel.operationLabel)
            } else {
                Image(systemName: viewModel.isRelaying ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(viewModel.isRelaying ? "Stop Spatial Audio" : "Start Spatial Audio")
            }
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, minHeight: 22)
        .contentShape(Rectangle())
    }

}

private extension RelayViewModel.Message.Kind {
    var symbolName: String {
        switch self {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.octagon"
        }
    }
}
