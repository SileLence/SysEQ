import AppKit
import SwiftUI

struct EQGraphView: View {
    @ObservedObject var store: EQStore

    @State private var draggingBandID: UUID?
    @State private var dragStartBand: EQBand?
    @State private var hoveredBandID: UUID?
    @State private var lastEmptyTapTime: Date = .distantPast
    @State private var lastEmptyTapLocation: CGPoint = .zero

    var body: some View {
        GeometryReader { geometry in
            let space = EQCoordinateSpace(size: geometry.size, scaleRange: store.scaleRange)
            let sampleRate = currentSampleRate

            ZStack(alignment: .topLeading) {
                // 1. Static Frequency / dB Grid Layer (instant single-click deselect + double-click add)
                EQGridLayer(scaleRange: store.scaleRange)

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
                    selectedBandID: store.selectedBandID,
                    scaleRange: store.scaleRange,
                    sampleRate: sampleRate
                )
                .allowsHitTesting(false)

                // 4. Interactive Band Nodes Overlay
                ForEach(Array(store.configuration.bands.enumerated()), id: \.element.id) { index, band in
                    EQBandNodeView(
                        band: band,
                        index: index,
                        isSelected: band.id == store.selectedBandID,
                        isGlobalBypassed: store.isBypassed,
                        space: space,
                        onSelect: {
                            store.selectedBandID = band.id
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

                // 5. Instant Live Readout Badge while hovering or dragging a node
                if let activeReadoutID = draggingBandID ?? hoveredBandID,
                   let band = store.configuration.bands.first(where: { $0.id == activeReadoutID }) {
                    nodeTooltip(for: band, space: space)
                }
            }
            .coordinateSpace(name: "eqGraph")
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

    // MARK: - Grid Layer (Instant Single-Click Deselect + Double-Click Add)

    private func EQGridLayer(scaleRange: EQScaleRange) -> some View {
        GeometryReader { geo in
            let space = EQCoordinateSpace(size: geo.size, scaleRange: scaleRange)
            Canvas { context, size in
                let canvasSpace = EQCoordinateSpace(size: size, scaleRange: scaleRange)
                drawGrid(in: &context, space: canvasSpace)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 1) { location in
                handleEmptyGraphClick(at: location, space: space)
            }
        }
    }

    private func handleEmptyGraphClick(at location: CGPoint, space: EQCoordinateSpace) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastEmptyTapTime)
        let distance = hypot(location.x - lastEmptyTapLocation.x, location.y - lastEmptyTapLocation.y)

        if elapsed <= NSEvent.doubleClickInterval && distance < 14.0 {
            lastEmptyTapTime = .distantPast
            let freq = space.frequency(forX: location.x)
            let gain = space.gainDb(forY: location.y)
            let defaultType: EQFilterType = freq < 35 ? .lowCut : .bell
            store.addBand(
                frequencyHz: freq,
                gainDb: defaultType.supportsGain ? gain : 0.0,
                type: defaultType,
                q: defaultType.isPassFilter ? EQConstraints.defaultQ : 1.0
            )
        } else {
            lastEmptyTapTime = now
            lastEmptyTapLocation = location
            store.selectedBandID = nil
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

            if let label = item.label, x > 14, x < size.width - 18 {
                let text = Text(label)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundColor(.white.opacity(0.38))
                context.draw(text, at: CGPoint(x: x, y: size.height - 10), anchor: .center)
            }
        }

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

            let labelStr = db == 0 ? "0 dB" : String(format: "%+.0f", db)
            let text = Text(labelStr)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(isZero ? 0.50 : 0.35))
            context.draw(text, at: CGPoint(x: 8, y: y - 7), anchor: .leading)
        }
    }

    // MARK: - Node Drag & Tooltip Helpers

    private func handleNodeDrag(band: EQBand, translation: CGSize, space: EQCoordinateSpace) {
        if draggingBandID != band.id {
            draggingBandID = band.id
            dragStartBand = band
            store.selectedBandID = band.id
        }
        guard let originBand = dragStartBand else { return }

        let isFine = NSEvent.modifierFlags.contains(.shift)
        let scale = isFine ? 0.2 : 1.0

        let originX = space.x(for: originBand.frequencyHz)
        let newFreq = space.frequency(forX: originX + translation.width * scale)

        var updated = band
        updated.frequencyHz = newFreq

        if updated.type.supportsGain {
            let originY = space.y(forGainDb: originBand.gainDb)
            updated.gainDb = space.gainDb(forY: originY + translation.height * scale)
        } else if updated.type.isPassFilter && updated.supportsQ {
            // Vertical drag on High Pass / Low Pass adjusts cutoff resonance Q (0 dB = flat Butterworth).
            let originResonanceDb = originBand.passResonanceDb
            let originY = space.y(forGainDb: originResonanceDb)
            let newResonanceDb = space.gainDb(forY: originY + translation.height * scale)
            updated.q = EQBand.passQ(forResonanceDb: newResonanceDb, range: 0.1...18.0)
        }
        store.updateBand(updated)
    }

    static func nodeY(for band: EQBand, space: EQCoordinateSpace) -> CGFloat {
        if band.type.supportsGain {
            return space.y(forGainDb: band.gainDb)
        }
        if band.type.isPassFilter && band.supportsQ {
            return space.y(forGainDb: band.passResonanceDb)
        }
        return space.y(forGainDb: 0.0)
    }

    private func nodeTooltip(for band: EQBand, space: EQCoordinateSpace) -> some View {
        let nodeX = space.x(for: band.frequencyHz)
        let nodeY = Self.nodeY(for: band, space: space)
        let xOffset: CGFloat = nodeX > space.size.width * 0.72 ? -96 : 96
        let yOffset: CGFloat = nodeY < 48 ? 28 : -28

        return HStack(spacing: 8) {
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
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.8))
        .position(
            x: (nodeX + xOffset).clamped(to: 105...max(105, space.size.width - 105)),
            y: (nodeY + yOffset).clamped(to: 20...max(20, space.size.height - 20))
        )
        .allowsHitTesting(false)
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
                    .offset(x: 13, y: -13)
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
            let sensitivity = event.modifierFlags.contains(.shift) ? 0.01 : 0.035
            let factor = exp(Double(event.deltaY) * sensitivity)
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
    private let spectrumSampleCount = 360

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
            let referenceSpace = EQCoordinateSpace(size: CGSize(width: 1000, height: 500), scaleRange: scaleRange)
            let freqs = referenceSpace.logFrequencies(sampleCount: spectrumSampleCount)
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
        let freqs = space.logFrequencies(sampleCount: spectrumSampleCount)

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
    let selectedBandID: UUID?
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

        for (index, band) in configuration.bands.enumerated() where band.enabled {
            let isSelected = (band.id == selectedBandID)
            let color = EQPalette.color(forBandIndex: index)
            let mags = EQDSPProcessor.bandMagnitudeResponse(
                for: band,
                sampleRate: sampleRate,
                frequenciesHz: freqs
            )

            let strokePath = Self.buildCurvePath(freqs: freqs, magnitudesDb: mags, space: space)

            if isSelected {
                var fillPath = strokePath
                fillPath.addLine(to: CGPoint(x: space.size.width, y: zeroY))
                fillPath.addLine(to: CGPoint(x: 0, y: zeroY))
                fillPath.closeSubpath()
                context.fill(fillPath, with: .color(color.opacity(configuration.isBypassed ? 0.06 : 0.18)))
                context.stroke(strokePath, with: .color(color.opacity(configuration.isBypassed ? 0.35 : 0.85)), lineWidth: 1.5)
            } else {
                context.stroke(strokePath, with: .color(color.opacity(0.25)), lineWidth: 1.0)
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

        let mags = EQDSPProcessor.magnitudeResponse(
            for: unbypassedConfig,
            sampleRate: sampleRate,
            frequenciesHz: freqs
        )
        let curvePath = Self.buildCurvePath(freqs: freqs, magnitudesDb: mags, space: space)

        if configuration.isBypassed {
            context.stroke(
                curvePath,
                with: .color(Color.white.opacity(0.32)),
                style: StrokeStyle(lineWidth: 1.8, dash: [5, 4])
            )
        } else {
            context.stroke(
                curvePath,
                with: .color(Color(red: 1.0, green: 0.80, blue: 0.30).opacity(0.25)),
                style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                curvePath,
                with: .color(Color(red: 1.0, green: 0.85, blue: 0.42)),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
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
                y: space.y(forGainDb: magnitudesDb[i])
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
