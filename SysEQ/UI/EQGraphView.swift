import AppKit
import SwiftUI

struct EQGraphView: View {
    @ObservedObject var store: EQStore

    @State private var draggingBandID: UUID?
    @State private var dragStartBand: EQBand?
    @State private var hoveredBandID: UUID?
    @State private var cursorLocation: CGPoint?
    @State private var marqueeRect: CGRect?

    var body: some View {
        GeometryReader { geometry in
            let space = EQCoordinateSpace(size: geometry.size, scaleRange: store.scaleRange)
            let sampleRate = currentSampleRate

            ZStack(alignment: .topLeading) {
                // 1. Static Frequency / dB Grid Layer + single-click add / drag marquee / right-click deselect
                EQGridCanvas(scaleRange: store.scaleRange)
                    .allowsHitTesting(false)

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("eqGraph"))
                            .onChanged { value in
                                let distance = hypot(value.translation.width, value.translation.height)
                                if distance >= 4 || marqueeRect != nil {
                                    let rect = CGRect(
                                        x: min(value.startLocation.x, value.location.x),
                                        y: min(value.startLocation.y, value.location.y),
                                        width: abs(value.location.x - value.startLocation.x),
                                        height: abs(value.location.y - value.startLocation.y)
                                    )
                                    marqueeRect = rect
                                    updateMarqueeSelection(in: rect, space: space)
                                }
                            }
                            .onEnded { value in
                                if marqueeRect != nil {
                                    marqueeRect = nil
                                } else {
                                    handleEmptyGraphClick(at: value.startLocation, space: space)
                                }
                            }
                    )
                    .overlay(
                        RightClickReceiver {
                            store.clearSelection()
                        }
                    )

                // 2. Isolated Real-Time Spectrum Layer (45 FPS updates stay local to this subview)
                SpectrumAnalyzerLayer(
                    analyzer: store.audioEngine.spectrumAnalyzer,
                    isEnabled: store.analyzerEnabled,
                    isEngineRunning: store.audioEngine.status.isRunning,
                    sampleRate: sampleRate,
                    scaleRange: store.scaleRange
                )
                .allowsHitTesting(false)

                // 3. EQ Band & Combined Response Curves Layer
                EQCurvesLayer(
                    configuration: store.configuration,
                    selectedBandIDs: store.selectedBandIDs,
                    scaleRange: store.scaleRange,
                    sampleRate: sampleRate
                )
                .allowsHitTesting(false)

                // 4. Cursor Axis Readout (frequency at bottom axis, gain at left axis)
                if let cursorLocation, draggingBandID == nil, hoveredBandID == nil, marqueeRect == nil {
                    GraphCursorOverlay(location: cursorLocation, space: space)
                        .allowsHitTesting(false)
                }

                // 5. Interactive Band Nodes Overlay
                ForEach(Array(store.configuration.bands.enumerated()), id: \.element.id) { index, band in
                    EQBandNodeView(
                        band: band,
                        index: index,
                        isSelected: store.selectedBandIDs.contains(band.id),
                        isGlobalBypassed: store.isBypassed,
                        space: space,
                        onSelect: {
                            store.selectBand(band.id)
                        },
                        onDragChanged: { translation in
                            handleNodeDrag(band: band, translation: translation, space: space)
                        },
                        onDragEnded: {
                            draggingBandID = nil
                            dragStartBand = nil
                        },
                        onHoverChanged: { hovering in
                            if hovering {
                                hoveredBandID = band.id
                            } else if hoveredBandID == band.id {
                                hoveredBandID = nil
                            }
                        },
                        onHoverScrollAdjusted: { updated in
                            // Adjust hovered band directly without altering current selection.
                            store.updateBand(updated)
                        },
                        onToggleEnabled: {
                            store.selectedBandID = band.id
                            store.toggleBandEnabled(id: band.id)
                        },
                        onUpdateBand: { updated in
                            store.selectedBandID = band.id
                            store.updateBand(updated)
                        },
                        onDeleteBand: {
                            store.removeBand(id: band.id)
                        }
                    )
                }

                // 6. Marquee Selection Box
                if let marqueeRect {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(red: 1.0, green: 0.80, blue: 0.34).opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(Color(red: 1.0, green: 0.80, blue: 0.34).opacity(0.55), lineWidth: 1)
                        )
                        .frame(width: marqueeRect.width, height: marqueeRect.height)
                        .position(x: marqueeRect.midX, y: marqueeRect.midY)
                        .allowsHitTesting(false)
                }

                // 7. Instant Live Readout Badge while hovering or dragging a node
                if marqueeRect == nil,
                   let activeReadoutID = draggingBandID ?? hoveredBandID,
                   let band = store.configuration.bands.first(where: { $0.id == activeReadoutID }) {
                    NodeTooltipView(band: band, space: space)
                }
            }
            .coordinateSpace(name: "eqGraph")
            .onContinuousHover(coordinateSpace: .named("eqGraph")) { phase in
                switch phase {
                case .active(let location):
                    cursorLocation = location
                case .ended:
                    cursorLocation = nil
                }
            }
            .background(
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.09, blue: 0.12),
                        Color(red: 0.05, green: 0.06, blue: 0.08)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
        }
    }

    private var currentSampleRate: Double {
        if case .running(_, let sr) = store.audioEngine.status, sr > 1000 {
            return sr
        }
        return 48_000.0
    }

    // MARK: - Single-Click Add Band

    private func handleEmptyGraphClick(at location: CGPoint, space: EQCoordinateSpace) {
        let freq = space.frequency(forX: location.x)
        let gain = space.gainDb(forY: location.y)
        let defaultType = EQFilterType.defaultType(forFrequencyHz: freq)
        let usesButterworthQ = defaultType.isPassFilter || defaultType == .lowShelf || defaultType == .highShelf
        store.addBand(
            frequencyHz: freq,
            gainDb: defaultType.supportsGain ? gain : 0.0,
            type: defaultType,
            q: usesButterworthQ ? EQConstraints.defaultQ : 1.0
        )
    }

    private func updateMarqueeSelection(in rect: CGRect, space: EQCoordinateSpace) {
        var selected = Set<UUID>()
        for band in store.configuration.bands {
            let point = CGPoint(
                x: space.x(for: band.frequencyHz),
                y: Self.nodeY(for: band, space: space)
            )
            if rect.contains(point) {
                selected.insert(band.id)
            }
        }
        store.setSelectedBands(selected)
    }

    // MARK: - Node Drag & Tooltip Helpers

    private func handleNodeDrag(band: EQBand, translation: CGSize, space: EQCoordinateSpace) {
        if draggingBandID != band.id {
            draggingBandID = band.id
            dragStartBand = band
            store.selectedBandID = band.id
        }
        guard let originBand = dragStartBand else { return }

        let originX = space.x(for: originBand.frequencyHz)
        let newFreq = space.frequency(forX: originX + translation.width)

        var updated = band
        updated.frequencyHz = newFreq

        if updated.type == .tiltShelf {
            // Tilt Shelf curve spans ±gainDb/2; anchor node vertically on the high-side asymptote (+gainDb/2).
            let originY = space.y(forGainDb: originBand.gainDb * 0.5)
            let newHalfGain = space.gainDb(forY: originY + translation.height)
            updated.gainDb = (newHalfGain * 2.0).clamped(to: EQConstraints.minGainDb...EQConstraints.maxGainDb)
        } else if updated.type.supportsGain {
            let originY = space.y(forGainDb: originBand.gainDb)
            updated.gainDb = space.gainDb(forY: originY + translation.height)
        } else if updated.type.isPassFilter && updated.supportsQ {
            // Vertical drag on High Pass / Low Pass adjusts cutoff resonance Q (0 dB = flat Butterworth).
            let originResonanceDb = originBand.passResonanceDb
            let originY = space.y(forGainDb: originResonanceDb)
            let newResonanceDb = space.gainDb(forY: originY + translation.height)
            updated.q = EQBand.passQ(forResonanceDb: newResonanceDb, range: EQConstraints.minQ...EQConstraints.maxQ)
        }
        store.updateBand(updated)
    }

    static func nodeY(for band: EQBand, space: EQCoordinateSpace) -> CGFloat {
        if band.type == .tiltShelf {
            return space.y(forGainDb: band.gainDb * 0.5)
        }
        if band.type.supportsGain {
            return space.y(forGainDb: band.gainDb)
        }
        if band.type.isPassFilter && band.supportsQ {
            return space.y(forGainDb: band.passResonanceDb)
        }
        return space.y(forGainDb: 0.0)
    }
}

// MARK: - Dynamic Edge-Clamped Node Tooltip

private struct TooltipSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}

private struct NodeTooltipView: View {
    let band: EQBand
    let space: EQCoordinateSpace

    @State private var measuredSize: CGSize = .zero

    var body: some View {
        let nodeX = space.x(for: band.frequencyHz)
        let nodeY = EQGraphView.nodeY(for: band, space: space)
        let effectiveSize = measuredSize.width > 0 ? measuredSize : CGSize(width: 280, height: 26)
        let halfW = effectiveSize.width * 0.5
        let halfH = effectiveSize.height * 0.5
        let edgeMargin: CGFloat = 10

        let minX = min(halfW + edgeMargin, space.size.width * 0.5)
        let maxX = max(minX, space.size.width - halfW - edgeMargin)
        let clampedX = nodeX.clamped(to: minX...maxX)

        let preferredY = nodeY < (halfH + 34) ? (nodeY + halfH + 20) : (nodeY - halfH - 20)
        let minY = min(halfH + edgeMargin, space.size.height * 0.5)
        let maxY = max(minY, space.size.height - halfH - edgeMargin)
        let clampedY = preferredY.clamped(to: minY...maxY)

        HStack(spacing: 8) {
            Text(EQPalette.formatFrequency(band.frequencyHz))
            if band.type.supportsGain {
                Text("•")
                    .foregroundStyle(.secondary)
                Text(EQPalette.formatGain(band.gainDb))
            } else if band.type.isPassFilter && band.supportsQ {
                Text("•")
                    .foregroundStyle(.secondary)
                Text(EQPalette.formatGain(band.passResonanceDb))
            }
            if band.type.supportsSlope {
                Text("•")
                    .foregroundStyle(.secondary)
                Text(band.slope.displayName)
            }
            if band.supportsQ {
                Text("•")
                    .foregroundStyle(.secondary)
                Text("Q \(EQPalette.formatQ(band.q))")
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.8))
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TooltipSizePreferenceKey.self, value: proxy.size)
            }
        )
        .onPreferenceChange(TooltipSizePreferenceKey.self) { newSize in
            if abs(newSize.width - measuredSize.width) > 0.5 || abs(newSize.height - measuredSize.height) > 0.5 {
                measuredSize = newSize
            }
        }
        .position(x: clampedX, y: clampedY)
        .allowsHitTesting(false)
    }
}

// MARK: - Isolated Static Grid Canvas

private struct EQGridCanvas: View, Equatable {
    let scaleRange: EQScaleRange

    var body: some View {
        Canvas { context, size in
            let space = EQCoordinateSpace(size: size, scaleRange: scaleRange)
            drawGrid(in: &context, space: space)
        }
    }

    private func drawGrid(in context: inout GraphicsContext, space: EQCoordinateSpace) {
        let size = space.size

        for item in EQCoordinateSpace.gridFrequenciesHz {
            let x = space.x(for: item.hz)
            let isMajor = (item.label != nil)
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(
                path,
                with: .color(Color.white.opacity(isMajor ? 0.09 : 0.035)),
                lineWidth: isMajor ? 1.0 : 0.5
            )

            if let label = item.label, x > 8, x < size.width - 8 {
                let labelX = x.clamped(to: 14...max(14, size.width - 16))
                let text = Text(label)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundColor(.white.opacity(0.38))
                context.draw(text, at: CGPoint(x: labelX, y: size.height - 10), anchor: .center)
            }
        }

        let dbLabelX = space.x(for: EQConstraints.minFrequencyHz) + 6
        for db in space.scaleRange.gridStepsDb {
            let y = space.y(forGainDb: db)
            let isZero = (db == 0)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(
                path,
                with: .color(Color.white.opacity(isZero ? 0.22 : 0.06)),
                lineWidth: isZero ? 1.2 : 0.75
            )

            let labelStr = db == 0 ? " 0 dB" : String(format: "%+.0f", db)
            let text = Text(labelStr)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(isZero ? 0.50 : 0.35))
            context.draw(text, at: CGPoint(x: dbLabelX, y: y - 7), anchor: .leading)
        }
    }
}

// MARK: - Live Cursor Axis Readout Overlay

private struct GraphCursorOverlay: View {
    let location: CGPoint
    let space: EQCoordinateSpace

    var body: some View {
        let clampedX = location.x.clamped(to: 0...max(0, space.size.width))
        let clampedY = location.y.clamped(to: 0...max(0, space.size.height))
        let freq = space.frequency(forX: clampedX)
        let gain = space.gainDb(forY: clampedY)

        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                var vPath = Path()
                vPath.move(to: CGPoint(x: clampedX, y: 0))
                vPath.addLine(to: CGPoint(x: clampedX, y: size.height))
                context.stroke(
                    vPath,
                    with: .color(Color.white.opacity(0.08)),
                    lineWidth: 0.75
                )

                var hPath = Path()
                hPath.move(to: CGPoint(x: 0, y: clampedY))
                hPath.addLine(to: CGPoint(x: size.width, y: clampedY))
                context.stroke(
                    hPath,
                    with: .color(Color.white.opacity(0.08)),
                    lineWidth: 0.75
                )
            }

            // Frequency readout along bottom axis
            axisBadge(EQPalette.formatFrequency(freq))
                .position(
                    x: clampedX.clamped(to: 42...max(42, space.size.width - 42)),
                    y: max(14, space.size.height - 13)
                )

            // Gain readout along left axis (aligned right of the 20 Hz grid line)
            let gainBadgeX = max(36, space.x(for: EQConstraints.minFrequencyHz) + 34)
            axisBadge(EQPalette.formatGain(gain))
                .position(
                    x: gainBadgeX,
                    y: clampedY.clamped(to: 14...max(14, space.size.height - 30))
                )
        }
    }

    private func axisBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.92))
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                Capsule()
                    .fill(Color(red: 0.11, green: 0.13, blue: 0.17).opacity(0.92))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
            )
    }
}

// MARK: - Passive Right-Click Receiver (Deselect on Empty Graph)

private final class RightClickNSView: NSView {
    var onRightClick: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard NSApp.currentEvent?.type == .rightMouseDown else {
            return nil
        }
        return super.hitTest(point)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }
}

private struct RightClickReceiver: NSViewRepresentable {
    let onRightClick: () -> Void

    func makeNSView(context: Context) -> RightClickNSView {
        let view = RightClickNSView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: RightClickNSView, context: Context) {
        nsView.onRightClick = onRightClick
    }
}

// MARK: - Isolated Band Node Subview

private struct EQBandNodeView: View {
    let band: EQBand
    let index: Int
    let isSelected: Bool
    let isGlobalBypassed: Bool
    let space: EQCoordinateSpace
    let onSelect: () -> Void
    let onDragChanged: (CGSize) -> Void
    let onDragEnded: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onHoverScrollAdjusted: (EQBand) -> Void
    let onToggleEnabled: () -> Void
    let onUpdateBand: (EQBand) -> Void
    let onDeleteBand: () -> Void

    @State private var isHovered = false
    @State private var slopeScrollAccumulator = DiscreteScrollAccumulator()

    var body: some View {
        let color = EQPalette.color(forBandIndex: index)
        let nodeY = EQGraphView.nodeY(for: band, space: space)
        let nodePos = CGPoint(x: space.x(for: band.frequencyHz), y: nodeY)

        ZStack {
            if isSelected {
                Circle()
                    .fill(color.opacity(0.28))
                    .frame(width: 32, height: 32)
            }

            Circle()
                .fill(band.enabled ? color : Color.gray.opacity(0.55))
                .frame(width: isSelected || isHovered ? 20 : 16, height: isSelected || isHovered ? 20 : 16)
                .overlay(
                    Circle()
                        .strokeBorder(Color.black.opacity(0.75), lineWidth: 1.6)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)

            Text("\(index + 1)")
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(.black.opacity(0.9))

            if band.channelMode != .stereo {
                Text(band.channelMode == .left ? "L" : "R")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(color)
                    .offset(
                        x: nodePos.x > space.size.width - 28 ? -13 : 13,
                        y: nodePos.y < 24 ? 13 : -13
                    )
            }
        }
        .frame(width: 34, height: 34)
        .contentShape(Circle())
        .opacity(isGlobalBypassed ? 0.55 : 1.0)
        .onHoverScroll(onHoverChange: { hovering in
            isHovered = hovering
            onHoverChanged(hovering)
            if !hovering {
                slopeScrollAccumulator.reset()
            }
        }) { event in
            handleHoverScroll(event)
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                onHoverChanged(false)
            }
        }
        .onTapGesture {
            onSelect()
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("eqGraph"))
                .onChanged { value in
                    onDragChanged(value.translation)
                }
                .onEnded { _ in
                    onDragEnded()
                }
        )
        .contextMenu {
            contextMenuContent
        }
        .position(nodePos)
    }

    private func handleHoverScroll(_ event: ScrollWheelEvent) {
        if band.type.isPassFilter {
            let steps = slopeScrollAccumulator.consume(event, preciseThreshold: 18.0)
            guard steps != 0 else { return }
            let nextSlope = band.slope.stepped(by: steps)
            guard nextSlope != band.slope else { return }
            var updated = band
            updated.slope = nextSlope
            onHoverScrollAdjusted(updated)
        } else {
            let factor = exp(Double(event.deltaY) * 0.035)
            var updated = band
            updated.q = (band.q * factor).clamped(to: EQConstraints.minQ...EQConstraints.maxQ)
            onHoverScrollAdjusted(updated)
        }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button(band.enabled ? "Disable Band" : "Enable Band") {
            onToggleEnabled()
        }

        Divider()

        Menu("Filter Type: \(band.type.displayName)") {
            Picker("", selection: Binding(
                get: { band.type },
                set: { newType in
                    onUpdateBand(band.withFilterType(newType))
                }
            )) {
                ForEach(EQFilterType.allCases) { type in
                    Text(type.displayName).tag(type)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        if band.type.supportsSlope {
            Menu("Slope: \(band.slope.displayName)") {
                Picker("", selection: Binding(
                    get: { band.slope },
                    set: { newSlope in
                        var updated = band
                        updated.slope = newSlope
                        onUpdateBand(updated)
                    }
                )) {
                    ForEach(EQSlope.allCases) { slope in
                        Text(slope.displayName).tag(slope)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }

        Menu("Channel: \(band.channelMode.displayName)") {
            Picker("", selection: Binding(
                get: { band.channelMode },
                set: { newMode in
                    var updated = band
                    updated.channelMode = newMode
                    onUpdateBand(updated)
                }
            )) {
                ForEach(EQChannelMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        Divider()

        Button("Delete Band", role: .destructive) {
            onDeleteBand()
        }
    }
}

// MARK: - Isolated Real-Time Spectrum Subview

private struct SpectrumAnalyzerLayer: View {
    private struct TaskKey: Equatable {
        let shouldRun: Bool
        let sampleRate: Double
    }

    let analyzer: SpectrumAnalyzer
    let isEnabled: Bool
    let isEngineRunning: Bool
    let sampleRate: Double
    let scaleRange: EQScaleRange

    @State private var spectrumFrame: SpectrumFrame = .empty
    private static let spectrumSampleCount = 360
    private static let spectrumFrequencies: [Double] = EQCoordinateSpace(
        size: CGSize(width: 1000, height: 500),
        scaleRange: .db12
    ).logFrequencies(sampleCount: spectrumSampleCount)

    private var shouldRun: Bool {
        isEnabled && isEngineRunning
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Canvas { context, size in
                guard isEnabled, spectrumFrame.hasSignal else { return }
                let space = EQCoordinateSpace(size: size, scaleRange: scaleRange)
                drawSpectra(in: &context, space: space)
            }

            if isEnabled {
                rtaLegend
                    .padding(.top, 10)
                    .padding(.trailing, 12)
            }
        }
        .task(id: TaskKey(shouldRun: shouldRun, sampleRate: sampleRate)) {
            guard shouldRun else {
                spectrumFrame = .empty
                return
            }
            let freqs = Self.spectrumFrequencies
            while !Task.isCancelled {
                spectrumFrame = analyzer.sampleAndCompute(
                    sampleRate: sampleRate,
                    frequenciesHz: freqs
                )
                try? await Task.sleep(for: .milliseconds(22))
            }
        }
    }

    private func drawSpectra(in context: inout GraphicsContext, space: EQCoordinateSpace) {
        let freqs = Self.spectrumFrequencies

        if spectrumFrame.preDb.count == freqs.count {
            drawSingleSpectrum(
                in: &context,
                freqs: freqs,
                magnitudesDb: spectrumFrame.preDb,
                space: space,
                strokeColor: Color.white.opacity(0.32),
                strokeStyle: StrokeStyle(lineWidth: 1.1, dash: [4, 3]),
                fillGradient: Gradient(colors: [
                    Color.white.opacity(0.05),
                    Color.white.opacity(0.0)
                ])
            )
        }

        if spectrumFrame.postDb.count == freqs.count {
            drawSingleSpectrum(
                in: &context,
                freqs: freqs,
                magnitudesDb: spectrumFrame.postDb,
                space: space,
                strokeColor: Color(red: 0.42, green: 0.82, blue: 1.0).opacity(0.70),
                strokeStyle: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round),
                fillGradient: Gradient(colors: [
                    Color(red: 0.30, green: 0.72, blue: 0.96).opacity(0.24),
                    Color(red: 0.22, green: 0.56, blue: 0.86).opacity(0.02)
                ])
            )
        }
    }

    private func drawSingleSpectrum(
        in context: inout GraphicsContext,
        freqs: [Double],
        magnitudesDb: [Double],
        space: EQCoordinateSpace,
        strokeColor: Color,
        strokeStyle: StrokeStyle,
        fillGradient: Gradient
    ) {
        var strokePath = Path()
        for i in freqs.indices {
            let pt = CGPoint(
                x: space.x(for: freqs[i]),
                y: space.y(forSpectrumDb: magnitudesDb[i])
            )
            if i == 0 {
                strokePath.move(to: pt)
            } else {
                strokePath.addLine(to: pt)
            }
        }

        var fillPath = strokePath
        fillPath.addLine(to: CGPoint(x: space.size.width, y: space.size.height))
        fillPath.addLine(to: CGPoint(x: 0, y: space.size.height))
        fillPath.closeSubpath()

        context.fill(
            fillPath,
            with: .linearGradient(
                fillGradient,
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: space.size.height)
            )
        )
        context.stroke(strokePath, with: .color(strokeColor), style: strokeStyle)
    }

    private var rtaLegend: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Rectangle()
                    .stroke(Color.white.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2]))
                    .frame(width: 14, height: 1)
                Text("Pre")
            }
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color(red: 0.42, green: 0.82, blue: 1.0).opacity(0.85))
                    .frame(width: 12, height: 2)
                Text("Post")
            }
        }
        .font(.system(size: 10, weight: .medium, design: .rounded))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.35), in: Capsule())
    }
}

// MARK: - Isolated EQ Curves Subview

private struct EQCurvesLayer: View, Equatable {
    let configuration: EQConfiguration
    let selectedBandIDs: Set<UUID>
    let scaleRange: EQScaleRange
    let sampleRate: Double

    var body: some View {
        Canvas { context, size in
            let space = EQCoordinateSpace(size: size, scaleRange: scaleRange)
            let freqs = space.adaptiveCurveFrequencies(bands: configuration.bands)
            drawBandCurves(in: &context, space: space, freqs: freqs)
            drawCombinedCurve(in: &context, space: space, freqs: freqs)
        }
    }

    private func drawBandCurves(
        in context: inout GraphicsContext,
        space: EQCoordinateSpace,
        freqs: [Double]
    ) {
        let zeroY = space.y(forGainDb: 0.0)
        let endX = freqs.last.map { space.x(for: $0) } ?? space.size.width

        for (index, band) in configuration.bands.enumerated() {
            let isSelected = selectedBandIDs.contains(band.id)
            let color = EQPalette.color(forBandIndex: index)
            var previewBand = band
            previewBand.enabled = true

            let mags = EQDSPProcessor.bandMagnitudeResponse(
                for: previewBand,
                sampleRate: sampleRate,
                frequenciesHz: freqs
            )

            let strokePath = Self.buildCurvePath(freqs: freqs, magnitudesDb: mags, space: space)

            if !band.enabled {
                if isSelected {
                    var fillPath = strokePath
                    fillPath.addLine(to: CGPoint(x: endX, y: zeroY))
                    fillPath.addLine(to: CGPoint(x: 0, y: zeroY))
                    fillPath.closeSubpath()
                    context.fill(fillPath, with: .color(Color.white.opacity(0.05)))
                }
                context.stroke(
                    strokePath,
                    with: .color(Color.white.opacity(isSelected ? 0.38 : 0.20)),
                    style: StrokeStyle(lineWidth: isSelected ? 1.15 : 0.85, dash: [4, 3])
                )
            } else if isSelected {
                var fillPath = strokePath
                fillPath.addLine(to: CGPoint(x: endX, y: zeroY))
                fillPath.addLine(to: CGPoint(x: 0, y: zeroY))
                fillPath.closeSubpath()
                context.fill(fillPath, with: .color(color.opacity(configuration.isBypassed ? 0.06 : 0.16)))
                context.stroke(strokePath, with: .color(color.opacity(configuration.isBypassed ? 0.35 : 0.85)), lineWidth: 1.25)
            } else {
                context.stroke(strokePath, with: .color(color.opacity(0.28)), lineWidth: 0.9)
            }
        }
    }

    private func drawCombinedCurve(
        in context: inout GraphicsContext,
        space: EQCoordinateSpace,
        freqs: [Double]
    ) {
        var unbypassedConfig = configuration
        unbypassedConfig.isBypassed = false
        let endX = freqs.last.map { space.x(for: $0) } ?? space.size.width
        let hasSplitChannels = unbypassedConfig.bands.contains { $0.enabled && $0.channelMode != .stereo }

        if hasSplitChannels {
            let leftMags = EQDSPProcessor.magnitudeResponse(
                for: unbypassedConfig,
                channel: .left,
                sampleRate: sampleRate,
                frequenciesHz: freqs
            )
            let rightMags = EQDSPProcessor.magnitudeResponse(
                for: unbypassedConfig,
                channel: .right,
                sampleRate: sampleRate,
                frequenciesHz: freqs
            )
            let leftPath = Self.buildCurvePath(freqs: freqs, magnitudesDb: leftMags, space: space)
            let rightPath = Self.buildCurvePath(freqs: freqs, magnitudesDb: rightMags, space: space)

            if configuration.isBypassed {
                context.stroke(leftPath, with: .color(Color.white.opacity(0.28)), style: StrokeStyle(lineWidth: 1.35, dash: [5, 4]))
                context.stroke(rightPath, with: .color(Color.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1.35, dash: [3, 4]))
            } else {
                context.stroke(
                    leftPath,
                    with: .color(Color(red: 0.35, green: 0.85, blue: 1.0)),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
                context.stroke(
                    rightPath,
                    with: .color(Color(red: 1.0, green: 0.56, blue: 0.42)),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
            }
            return
        }

        let mags = EQDSPProcessor.magnitudeResponse(
            for: unbypassedConfig,
            channel: .stereo,
            sampleRate: sampleRate,
            frequenciesHz: freqs
        )
        let curvePath = Self.buildCurvePath(freqs: freqs, magnitudesDb: mags, space: space)

        if configuration.isBypassed {
            context.stroke(
                curvePath,
                with: .color(Color.white.opacity(0.32)),
                style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
            )
        } else {
            let zeroY = space.y(forGainDb: 0.0)
            var fillPath = curvePath
            fillPath.addLine(to: CGPoint(x: endX, y: zeroY))
            fillPath.addLine(to: CGPoint(x: 0, y: zeroY))
            fillPath.closeSubpath()
            context.fill(
                fillPath,
                with: .color(Color(red: 1.0, green: 0.72, blue: 0.22).opacity(0.07))
            )

            context.stroke(
                curvePath,
                with: .color(Color(red: 1.0, green: 0.78, blue: 0.26).opacity(0.14)),
                style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                curvePath,
                with: .color(Color(red: 1.0, green: 0.82, blue: 0.34)),
                style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private static func buildCurvePath(
        freqs: [Double],
        magnitudesDb: [Double],
        space: EQCoordinateSpace
    ) -> Path {
        var path = Path()
        guard freqs.count == magnitudesDb.count, !freqs.isEmpty else { return path }

        for i in freqs.indices {
            let pt = CGPoint(
                x: space.x(for: freqs[i]),
                y: space.unclampedY(forGainDb: magnitudesDb[i])
            )
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }
}
