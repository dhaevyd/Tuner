import SwiftUI
import TunerCore

struct EmptyStateView: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

struct CatalogLoadingView: View {
    let status: String
    var stages: [CatalogStage: CatalogStageState] = [:]

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Getting Tuner ready")
                    .font(.title3.weight(.semibold))
                Text(status.nilIfBlank ?? "Loading channels, movies, and series…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            VStack(spacing: 9) {
                ForEach(CatalogStage.allCases) { stage in
                    CatalogStageStatusRow(
                        stage: stage,
                        state: stages[stage] ?? .pending
                    )
                }
            }
            .padding(.horizontal, 4)

            IndeterminateActivityBar()
        }
        .padding(26)
        .frame(maxWidth: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.12))
        )
        .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

private struct CatalogStageStatusRow: View {
    let stage: CatalogStage
    let state: CatalogStageState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            indicator
                .frame(width: 16, height: 16)

            Text(stage.title)
                .font(.callout.weight(.medium))

            Spacer(minLength: 8)

            trailing
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var indicator: some View {
        switch state {
        case .pending:
            Image(systemName: "circle.dotted")
                .font(.system(size: 13))
                .foregroundStyle(.secondary.opacity(0.55))
        case .loading:
            if reduceMotion {
                Image(systemName: "circle.dotted")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.yellow)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch state {
        case .pending:
            Text("Waiting")
                .foregroundStyle(.secondary)
        case .loading:
            Text("Loading…")
                .foregroundStyle(.secondary)
        case .done(let count):
            Text(doneLabel(count))
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message.isEmpty ? "Failed" : message)
                .foregroundStyle(.yellow.opacity(0.9))
                .frame(maxWidth: 170, alignment: .trailing)
                .help(message)
        }
    }

    private func doneLabel(_ count: Int) -> String {
        switch stage {
        case .account:
            return count > 0 ? "Connected" : "Ready"
        case .channels:
            return "\(count.formatted()) channels"
        case .movies:
            return "\(count.formatted()) movies"
        case .series:
            return "\(count.formatted()) series"
        case .guide:
            return "\(count.formatted()) programmes"
        }
    }
}

/// A continuous sweeping bar that reads as motion but becomes a static
/// centered indicator when Reduce Motion is enabled.
private struct IndeterminateActivityBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let trackWidth = max(0, geometry.size.width)
            let barWidth = min(trackWidth, max(44, trackWidth * 0.38))

            if reduceMotion {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(Color.accentColor.opacity(0.75))
                        .frame(width: barWidth)
                        .offset(x: max(0, (trackWidth - barWidth) / 2))
                }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let period = 1.4
                    let remainder = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period)
                    let phase = remainder / period
                    let travel = trackWidth + barWidth
                    let offset = -barWidth + CGFloat(phase) * travel
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.08))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor.opacity(0.2),
                                        Color.accentColor.opacity(0.9),
                                        Color.accentColor.opacity(0.2)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: barWidth)
                            .offset(x: offset)
                    }
                }
            }
        }
        .frame(height: 4)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

struct ToastBannerView: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .yellow : .green)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isError ? Color.yellow.opacity(0.35) : Color.white.opacity(0.12))
        )
        .shadow(radius: 12, y: 4)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}
