import AppKit
import SwiftUI

struct AudioRoutingPanel: View {
    @ObservedObject var service: AudioRoutingService
    @State private var expandedRanges: [String: Int] = [:]

    private let iconPointSize: CGFloat = 24

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: MenuPanelLayout.audioRowSpacing + 4) {
                ForEach(service.menuRows) { row in
                    audioRow(row)
                }
            }
        }
        .padding(.trailing, 2)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onChange(of: service.menuRows.map(\.bundleID)) { _, bundleIDs in
            expandedRanges = expandedRanges.filter { bundleIDs.contains($0.key) }
        }
    }

    private func audioRow(_ row: AudioRoutingRow) -> some View {
        if service.isLiteMode {
            return AnyView(liteAudioRow(row))
        }
        return AnyView(fullAudioRow(row))
    }

    @ViewBuilder
    private func fullAudioRow(_ row: AudioRoutingRow) -> some View {
        let maxPercent = max(
            expandedRanges[row.bundleID] ?? 100,
            AudioVolumeScale.initialMaximum(for: row.volumePercent)
        )
        VStack(spacing: 5) {
            ScrollWheelSlider(
                value: Binding(
                    get: { Double(row.volumePercent) },
                    set: { value in
                        let percent = Int(value.rounded())
                        service.setVolume(bundleID: row.bundleID, percent: percent)
                        updateRange(for: row.bundleID, volume: percent, currentMaximum: maxPercent)
                    }
                ),
                in: 0...Double(maxPercent),
                step: 1,
                isVertical: true,
                onRequestRangeExpansion: {
                    guard let next = AudioVolumeScale.nextMaximum(after: maxPercent) else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        expandedRanges[row.bundleID] = next
                    }
                }
            )
            .controlSize(.small)
            .frame(width: 22, height: 100)
            .help(String(format: L10n.string("音量 %d%%（0–300%%）"), row.volumePercent))

            Text("\(row.volumePercent)%")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48)
                .accessibilityLabel(String(format: L10n.string("音量 %d%%"), row.volumePercent))

            Button {
                service.setVolume(bundleID: row.bundleID, percent: 100)
            } label: {
                appIcon(for: row)
            }
            .buttonStyle(.plain)
            .disabled(row.volumePercent == 100)
            .help(iconHelp(for: row))
            .accessibilityLabel(String(format: L10n.string("%@，恢复 100%%"), row.name))
            .accessibilityHint(statusDescription(for: row.state))
        }
        .padding(.vertical, 2)
        .frame(width: 58, height: 152)
        .onChange(of: row.volumePercent) { _, volume in
            updateRange(for: row.bundleID, volume: volume, currentMaximum: maxPercent)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: L10n.string("%@，音量 %d%%，%@"), row.name, row.volumePercent, statusDescription(for: row.state)))
    }

    private func updateRange(for bundleID: String, volume: Int, currentMaximum: Int) {
        let nextMaximum = AudioVolumeScale.initialMaximum(for: volume)
        guard nextMaximum != currentMaximum else { return }
        withAnimation(.easeOut(duration: 0.22)) {
            expandedRanges[bundleID] = nextMaximum
        }
    }

    private func liteAudioRow(_ row: AudioRoutingRow) -> some View {
        ZStack {
            // Invisible slider under the icon tile: its local event monitor
            // receives vertical wheels across the tile and keeps the tile
            // keyboard-focusable without making the hidden slider jump the
            // value; the reset button keeps its own click action.
            ScrollWheelSlider(
                value: Binding(
                    get: { Double(row.volumePercent) },
                    set: { service.setVolume(bundleID: row.bundleID, percent: Int($0.rounded())) }
                ),
                in: 0...300,
                step: 1,
                focusOnlyOnClick: true
            )
            .frame(width: 58, height: 78)
            .opacity(0)
            .contentShape(Rectangle())
            .help("悬停滚轮或方向键调节音量，点击图标恢复 100%")

            VStack(spacing: 5) {
                Button {
                    service.setVolume(bundleID: row.bundleID, percent: 100)
                } label: {
                    appIcon(for: row)
                }
                .buttonStyle(.plain)
                .disabled(row.volumePercent == 100)

                Text("\(row.volumePercent)%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 48)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 58, height: 78)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: L10n.string("%@，音量 %d%%"), row.name, row.volumePercent))
        .accessibilityHint("\(iconHelp(for: row))")
    }

    @ViewBuilder
    private func appIcon(for row: AudioRoutingRow) -> some View {
        let size = iconPointSize
        ZStack(alignment: .bottomTrailing) {
            Image(nsImage: AppIconResolver.icon(for: row.bundleID, pointSize: size))
                .resizable()
                .interpolation(.high)
                .antialiased(true)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                .opacity(row.isRunning || isActive(row.state) ? 1 : 0.55)
                .contentShape(Rectangle())

            if let badge = statusBadgeColor(for: row.state) {
                Circle()
                    .fill(badge)
                    .frame(width: 7, height: 7)
                    .overlay(
                        Circle()
                            .strokeBorder(Color(nsColor: .windowBackgroundColor).opacity(0.9), lineWidth: 1)
                    )
                    .offset(x: 1.5, y: 1.5)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size, height: size)
    }

    private func iconHelp(for row: AudioRoutingRow) -> String {
        let status = statusDescription(for: row.state)
        if row.volumePercent == 100 {
            return "\(row.name)\n\(status)"
        }
        return String(format: L10n.string("%@\n点击恢复 100%%\n%@"), row.name, status)
    }

    private func isActive(_ state: AudioRouteState) -> Bool {
        if case .active = state { return true }
        return false
    }

    private func statusBadgeColor(for state: AudioRouteState) -> Color? {
        switch state {
        case .active: nil
        case .starting, .awaitingAudio: .orange
        case .degraded: .orange
        case .failed: .red
        case .waitingForProcess, .inactive: nil
        }
    }

    private func statusDescription(for state: AudioRouteState) -> String {
        switch state {
        case .inactive: L10n.string("使用原生输出")
        case .waitingForProcess: L10n.string("等待应用播放音频")
        case .starting: L10n.string("正在启动音频路由")
        case let .awaitingAudio(message), let .degraded(message), let .failed(message): message
        case .active: L10n.string("分应用音频路由已生效")
        }
    }
}

enum AudioVolumeScale {
    static func initialMaximum(for volume: Int) -> Int {
        volume <= 100 ? 100 : volume <= 200 ? 200 : 300
    }

    static func nextMaximum(after maximum: Int) -> Int? {
        switch maximum {
        case 100: 200
        case 200: 300
        default: nil
        }
    }

}

enum AppIconResolver {
    private static let renderedIcons = NSCache<NSString, NSImage>()

    /// Returns a retina-ready icon drawn at the requested point size from the
    /// highest-resolution representation available.
    static func icon(for bundleID: String, pointSize: CGFloat = 24) -> NSImage {
        let source = sourceIcon(for: bundleID)
        let scale = max(NSScreen.main?.backingScaleFactor ?? 2, 2)
        let cacheKey = NSString(
            format: "%@|%.4f|%.4f",
            bundleID,
            Double(pointSize),
            Double(scale)
        )
        if let cached = renderedIcons.object(forKey: cacheKey) {
            return cached
        }
        let pixelSize = max(1, Int((pointSize * scale).rounded()))
        let pixelSide = CGFloat(pixelSize)
        let targetRect = NSRect(x: 0, y: 0, width: pixelSide, height: pixelSide)

        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let bitmap else {
            return source
        }

        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            context.shouldAntialias = true
            NSColor.clear.setFill()
            targetRect.fill()

            if let rep = source.bestRepresentation(for: targetRect, context: context, hints: nil) {
                rep.draw(in: targetRect)
            } else {
                source.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let output = NSImage(size: NSSize(width: pointSize, height: pointSize))
        output.cacheMode = .never
        output.addRepresentation(bitmap)
        renderedIcons.setObject(output, forKey: cacheKey)
        return output
    }

    private static func sourceIcon(for bundleID: String) -> NSImage {
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let icon = app.icon {
            return icon
        }

        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }

        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let url = app.bundleURL {
            return NSWorkspace.shared.icon(forFile: url.path)
        }

        return fallbackSymbol(pointSize: 24)
    }

    private static func fallbackSymbol(pointSize: CGFloat) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize * 0.72, weight: .medium)
        if let symbol = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            return symbol
        }
        return NSImage(size: NSSize(width: pointSize, height: pointSize))
    }
}
