import Domain
import Spotify
import SwiftUI

struct PlaybackProgress: View {
    let player: Player
    let id: TrackID
    let duration: Int
    @State private var preview: Double?

    var body: some View {
        TimelineView(.periodic(from: player.observedAt, by: player.state.isPlaying ? 1 : 86_400)) { moment in
            let elapsed = player.state.isPlaying ? max(0, moment.date.timeIntervalSince(player.observedAt)) : 0
            let position = min(Double(duration), (Double(player.state.progressMS ?? 0) + elapsed * 1_000))
            HStack(spacing: 7) {
                Text(clock(preview ?? position))
                Slider(
                    value: Binding(get: { preview ?? position }, set: { preview = $0 }),
                    in: 0...Double(duration),
                    onEditingChanged: { editing in
                        guard !editing, let preview else { return }
                        player.seek(toMS: Int(preview), in: id)
                        self.preview = nil
                    }
                )
                .controlSize(.mini)
                .accessibilityLabel("Position")
                .accessibilityValue(clock(preview ?? position))
                .disabled(!player.adapter.capabilities.canSeek || player.busy)
                .help("Seek in the current track")
                Text(clock(Double(duration)))
            }
            .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func clock(_ milliseconds: Double) -> String {
        let seconds = max(0, Int(milliseconds / 1_000))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
