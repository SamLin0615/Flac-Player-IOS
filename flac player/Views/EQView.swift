import SwiftUI
#if os(macOS)
import AppKit
#endif

struct EQView: View {
    @Environment(FLACPlayer.self) private var player
    var close: (() -> Void)?

    var body: some View {
        EQEditorView(player: player, close: close)
    }
}

private struct EQEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @EnvironmentObject private var presets: EQPresetManager
    @State private var model: EQEditorModel
    @State private var saving = false
    @State private var presetName = ""
    @State private var renaming: EQPreset?
    @State private var editingPresetID: UUID?
    #if os(macOS)
    @FocusState private var hasKeyboardFocus: Bool
    #endif
    let player: FLACPlayer
    let close: (() -> Void)?

    init(player: FLACPlayer, close: (() -> Void)?) {
        self.player = player
        self.close = close
        _editingPresetID = State(initialValue: player.currentEQPresetID)
        _model = State(initialValue: EQEditorModel(bands: player.eqEditorBands, preampDB: player.preampGainDB,
                                                  isBypassed: player.isEQBypassed, automaticHeadroom: player.autoPreamp,
                                                  haptics: PlatformEQHapticsSink()))
    }

    private struct AudioValues: Equatable {
        let bands: [EQEditorBand]
        let preamp: Double
        let automatic: Bool
    }

    private var audioValues: AudioValues {
        AudioValues(bands: model.bands, preamp: model.preampDB, automatic: model.automaticHeadroom)
    }

    private var activePreset: EQPreset? { presets.presets.first { $0.id == player.currentEQPresetID } }
    private var selected: Int { model.selectedBand ?? 0 }
    private var readOnly: Bool { player.headphoneEQSelection != nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let selection = player.headphoneEQSelection {
                VStack(spacing: 12) {
                    Text(selection.label).font(.headline)
                    Text("Read-only · \(selection.bands.count) bands").foregroundStyle(.secondary)
                    Button("Use Player EQ on This Output") { player.usePlayerEQForOutput() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                editorLayout
            }
            Divider()
            bottomBar
        }
        .background {
            #if os(iOS)
            Color(uiColor: .systemBackground).ignoresSafeArea()
            #else
            Color(nsColor: .windowBackgroundColor)
            #endif
        }
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .focused($hasKeyboardFocus)
        .onKeyPress(phases: [.down, .repeat], action: handleKey)
        .defaultFocus($hasKeyboardFocus, true)
        #endif
        .onChange(of: audioValues) { _, _ in publish() }
        .onChange(of: player.isEQBypassed) { _, bypassed in model.setBypass(bypassed) }
        .alert(renaming == nil ? "Save as Preset" : "Rename Preset", isPresented: $saving) {
            TextField("Preset name", text: $presetName)
            Button("Save") {
                let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let renaming { presets.renamePreset(renaming, name: name) }
                else {
                    publish()
                    let preset = presets.savePreset(name: name, from: player)
                    editingPresetID = preset.id
                    publish(presetID: preset.id)
                }
            }.disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        HStack {
            Text("Equalizer").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
            Spacer()
            Menu {
                if !presets.userPresets.isEmpty {
                    Section("Your Presets") {
                        ForEach(presets.userPresets) { preset in
                            Menu(preset.name) {
                                Button("Apply") { apply(preset) }
                                Button("Rename") {
                                    renaming = preset; presetName = preset.name; saving = true
                                }
                                Button("Delete", role: .destructive) { presets.deletePreset(preset) }
                            }
                        }
                    }
                }
                Section("Built-in Presets") {
                    ForEach(presets.builtInPresets) { preset in Button(preset.name) { apply(preset) } }
                }
            } label: {
                if textSize.isAccessibilitySize {
                    Image(systemName: "line.3.horizontal.decrease").font(.system(size: 18))
                        .frame(minWidth: 44, minHeight: 44).accessibilityLabel("Presets")
                } else {
                    Label(activePreset?.name ?? "Custom", systemImage: "chevron.up.chevron.down").lineLimit(1)
                }
            }
            .disabled(readOnly)
            .accessibilityIdentifier("eq.presets")
            Button {
                if let close { close() } else { dismiss() }
            } label: {
                Image(systemName: "xmark").font(.system(size: 16)).frame(minWidth: 44, minHeight: 32)
            }
            .accessibilityLabel("Close")
            .accessibilityIdentifier("eq.close")
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var editorLayout: some View {
        #if os(macOS)
        VSplitView {
            graph.padding(12).frame(minHeight: 130, idealHeight: 260, maxHeight: .infinity)
            controls.frame(minHeight: 195, idealHeight: 345)
        }
        #else
        GeometryReader { geometry in
            if verticalSizeClass == .compact {
                HStack(spacing: 0) {
                    graph.padding(10).frame(width: geometry.size.width * 0.48)
                    Divider()
                    controls
                }
            } else {
                VStack(spacing: 0) {
                    graph.padding(10).frame(height: geometry.size.height * 0.45)
                    Divider()
                    controls
                }
            }
        }
        #endif
    }

    private var graph: some View {
        let graph = EQEditorGraph(model: model, sampleRate: player.eqSampleRate)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestEQFixture") {
            return graph.accessibilityValue(testSnapshot)
        }
        #endif
        return graph.accessibilityValue(model.isBypassed ? "Bypassed" : "On")
    }

    #if DEBUG
    private var testSnapshot: String {
        let bands = player.eqEditorBands.map { band in
            [String(band.frequency), String(band.gainDB), String(band.q), band.kind.rawValue, String(band.isEnabled)]
                .joined(separator: "|")
        }
        return ([String(player.isEQBypassed), String(player.preampGainDB)] + bands).joined(separator: ";")
    }
    #endif

    private var controls: some View {
        ScrollView {
            VStack(spacing: 8) {
                bandChips
                Picker("Filter type", selection: Binding(get: { model.bands[selected].kind },
                                                         set: { model.editBand(selected, kind: $0) })) {
                    Text("Peak").tag(EQEditorBand.Kind.peak)
                    Text("Low shelf").tag(EQEditorBand.Kind.lowShelf)
                    Text("High shelf").tag(EQEditorBand.Kind.highShelf)
                }.pickerStyle(.segmented)
                ForEach(EQEditorParameter.allCases) { parameter in
                    EQValueRow(parameter: parameter, index: selected, model: model).id(parameter)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if textSize.isAccessibilitySize { preampTitle }
                    HStack {
                        if !textSize.isAccessibilitySize { preampTitle }
                        Spacer(minLength: 0)
                        TextField("Preamp", value: Binding(get: { model.automaticHeadroom ? player.effectivePreampDB : model.preampDB },
                                                           set: { model.setPreamp($0) }),
                                  format: .number.precision(.fractionLength(1...3)))
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit().frame(width: textSize.isAccessibilitySize ? 104 : 74)
                            #if os(iOS)
                            .keyboardType(.numbersAndPunctuation)
                            #endif
                            .accessibilityIdentifier("eq.preamp.value")
                        Text("dB").foregroundStyle(.secondary)
                        Button("Auto") { model.setPreamp(model.autoPreamp(sampleRate: player.eqSampleRate)) }
                            .accessibilityLabel("Auto preamp").accessibilityIdentifier("eq.preamp.auto")
                    }
                }
                DisclosureGroup("ReplayGain") {
                    Picker("Mode", selection: Binding(get: { player.replayGainMode }, set: { player.replayGainMode = $0 })) {
                        ForEach(ReplayGainMode.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    Text(String(format: "ReplayGain preamp: %+.1f dB", player.replayGainPreampDB))
                    Slider(value: Binding(get: { player.replayGainPreampDB }, set: { player.replayGainPreampDB = $0 }),
                           in: -12...6, step: 0.5).accessibilityLabel("ReplayGain preamp")
                }.font(.footnote)
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var preampTitle: some View {
        Text("Preamp").font(.subheadline.weight(.semibold))
    }

    private var bandChips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(model.bands.indices, id: \.self) { index in
                        let band = model.bands[index]
                        Button { selectBand(index) } label: {
                            Text(EQEditorModel.frequencyLabel(band.frequency))
                                .font(.caption.monospacedDigit())
                                .padding(.horizontal, 10)
                                .frame(minHeight: 36)
                                .background(index == selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12), in: Capsule())
                                .opacity(band.isEnabled ? 1 : 0.5)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(LongPressGesture().onEnded { _ in
                            model.editBand(index, isEnabled: !band.isEnabled)
                        })
                        .accessibilityLabel(model.voiceOverLabel(for: index) ?? "")
                        .accessibilityAddTraits(index == selected ? .isSelected : [])
                        .accessibilityAction(named: band.isEnabled ? "Disable band" : "Enable band") {
                            model.editBand(index, isEnabled: !band.isEnabled)
                        }
                        .accessibilityIdentifier("eq.band.\(index + 1)")
                        .id(index)
                    }
                }
            }.scrollIndicators(.hidden)
            .onChange(of: selected) { _, index in proxy.scrollTo(index) }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            Button {
                model.setBypass(!model.isBypassed)
                player.setEQBypass(model.isBypassed)
            } label: {
                if textSize.isAccessibilitySize {
                    Image(systemName: model.isBypassed ? "power.circle" : "power.circle.fill")
                } else {
                    Text(model.isBypassed ? "B · Off" : "A · On").lineLimit(1)
                }
            }
            .accessibilityLabel("A/B")
            .accessibilityValue(model.isBypassed ? "Bypassed" : "On")
            .accessibilityIdentifier("eq.ab")
            Spacer(minLength: 0)
            Button("Undo", systemImage: "arrow.uturn.backward") { model.undo() }
                .labelStyle(.iconOnly).disabled(readOnly || !model.canUndo).accessibilityIdentifier("eq.undo")
            Button("Redo", systemImage: "arrow.uturn.forward") { model.redo() }
                .labelStyle(.iconOnly).disabled(readOnly || !model.canRedo).accessibilityIdentifier("eq.redo")
            Button {
                if let flat = presets.builtInPresets.first { apply(flat) }
            } label: {
                if textSize.isAccessibilitySize { Image(systemName: "arrow.counterclockwise").accessibilityLabel("Reset") }
                else { Text("Reset") }
            }.disabled(readOnly).accessibilityIdentifier("eq.reset")
            Menu {
                if let preset = presets.userPresets.first(where: { $0.id == editingPresetID }) {
                    Button("Save") {
                        publish()
                        presets.updatePreset(preset, from: player)
                        publish(presetID: preset.id)
                    }
                }
                Button("Save As…") { renaming = nil; presetName = ""; saving = true }
                    .accessibilityIdentifier("eq.saveAs")
            } label: {
                if textSize.isAccessibilitySize { Image(systemName: "square.and.arrow.down").accessibilityLabel("Save") }
                else { Text("Save") }
            }
            .fixedSize()
            .disabled(readOnly).accessibilityIdentifier("eq.save")
        }
        .buttonStyle(.bordered)
        .font(textSize.isAccessibilitySize ? .system(size: 17) : nil)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func publish(presetID: UUID? = nil) {
        guard model.bands != player.eqEditorBands || model.preampDB != player.preampGainDB ||
                model.automaticHeadroom != player.autoPreamp ||
                (presetID != nil && presetID != player.currentEQPresetID) else { return }
        player.applyEQEditor(bands: model.bands, preamp: model.preampDB,
                             automaticHeadroom: model.automaticHeadroom, presetID: presetID)
    }

    private func apply(_ preset: EQPreset) {
        guard model.draggedBand == nil, let bands = preset.bands else { return }
        model.loadPreset(bands: bands, preampDB: preset.preampGainDB, automaticHeadroom: model.automaticHeadroom)
        editingPresetID = preset.id
        publish(presetID: preset.id)
    }

    private func selectBand(_ index: Int) {
        model.selectBand(index)
        #if os(macOS)
        hasKeyboardFocus = true
        #endif
    }

    #if os(macOS)
    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard !readOnly, press.modifiers.isSubset(of: .shift) else { return .ignored }
        let shifted = press.modifiers.contains(.shift)
        switch press.key {
        case .upArrow: EQEditorParameter.gain.nudge(model, index: selected, steps: shifted ? 10 : 1)
        case .downArrow: EQEditorParameter.gain.nudge(model, index: selected, steps: shifted ? -10 : -1)
        case .leftArrow: EQEditorParameter.frequency.nudge(model, index: selected, steps: shifted ? -16 : -2)
        case .rightArrow: EQEditorParameter.frequency.nudge(model, index: selected, steps: shifted ? 16 : 2)
        case "[": EQEditorParameter.q.nudge(model, index: selected, steps: -1)
        case "]": EQEditorParameter.q.nudge(model, index: selected, steps: 1)
        default:
            guard let digit = Int(press.characters), (0...9).contains(digit) else { return .ignored }
            selectBand(digit == 0 ? 9 : digit - 1)
        }
        return .handled
    }
    #endif
}

private enum EQEditorParameter: String, CaseIterable, Identifiable {
    case frequency = "freq", gain, q

    var id: String { rawValue }
    var title: String {
        switch self {
        case .frequency: "Frequency"
        case .gain: "Gain"
        case .q: "Q"
        }
    }

    func value(in band: EQEditorBand) -> Double {
        switch self {
        case .frequency: band.frequency
        case .gain: band.gainDB
        case .q: band.q
        }
    }

    @MainActor func label(for band: EQEditorBand) -> String {
        switch self {
        case .frequency: EQEditorModel.frequencyLabel(band.frequency)
        case .gain: String(format: "%+.1f dB", band.gainDB)
        case .q: String(format: "%.2f", band.q)
        }
    }

    @MainActor func set(_ value: Double, in model: EQEditorModel, index: Int, exact: Bool = false) {
        switch self {
        case .frequency: model.editBand(index, frequency: value, exact: exact)
        case .gain: model.editBand(index, gainDB: value, exact: exact)
        case .q: model.editBand(index, q: value, exact: exact)
        }
    }

    func stepped(from value: Double, by steps: Double) -> Double {
        switch self {
        case .frequency: return value * pow(2, steps / 48)
        case .gain: return value + steps / 10
        case .q: return value + steps * (value < 2 || (value == 2 && steps < 0) ? 0.01 : 0.05)
        }
    }

    @MainActor func nudge(_ model: EQEditorModel, index: Int, steps: Int) {
        set(stepped(from: value(in: model.bands[index]), by: Double(steps)), in: model, index: index,
            exact: self == .frequency)
    }

    @MainActor func reset(_ model: EQEditorModel, index: Int) {
        switch self {
        case .frequency: set(EQEngine.defaultFrequencies[index], in: model, index: index, exact: true)
        case .gain: set(0, in: model, index: index, exact: true)
        case .q: set(0.707, in: model, index: index, exact: true)
        }
    }
}

private struct EQValueRow: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let parameter: EQEditorParameter
    let index: Int
    let model: EQEditorModel
    @State private var typing = false
    @State private var input = ""
    @FocusState private var fieldFocused: Bool
    @State private var dragStart: Double?
    @GestureState private var stripDragging = false

    private var band: EQEditorBand { model.bands[index] }
    private var identifier: String { "eq.\(parameter.id)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if textSize.isAccessibilitySize { Text(parameter.title).font(.subheadline) }
            row
        }
        .onChange(of: stripDragging) { _, active in if !active { endStrip() } }
        .onChange(of: index) { old, _ in if typing { commit(index: old) } }
        #if os(macOS)
        .background {
            EQScrollMonitor { _, delta in
                guard !typing else { return false }
                parameter.nudge(model, index: index, steps: delta > 0 ? 1 : -1)
                return true
            }
        }
        #endif
    }

    private var row: some View {
        HStack(spacing: 6) {
            if !textSize.isAccessibilitySize {
                Text(parameter.title).font(.subheadline).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: 76, alignment: .leading)
            }
            EQStepButton(symbol: "minus", identifier: identifier + ".minus", label: "Decrease \(parameter.title)") {
                parameter.nudge(model, index: index, steps: -$0)
            }
            if typing {
                TextField(parameter.title, text: $input, prompt: Text(parameter.label(for: band)))
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                    #endif
                    .submitLabel(.done)
                    .onSubmit(commit)
                    .onChange(of: fieldFocused) { _, focused in if !focused { commit() } }
                    .task { fieldFocused = true }
                    .frame(width: textSize.isAccessibilitySize ? 130 : 91)
                    .accessibilityIdentifier(identifier + ".value")
            } else {
                valueButton
            }
            EQStepButton(symbol: "plus", identifier: identifier + ".plus", label: "Increase \(parameter.title)") {
                parameter.nudge(model, index: index, steps: $0)
            }
            if typing {
                Button(action: commit) {
                    Image(systemName: "checkmark").frame(minWidth: 24, minHeight: 24)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Done")
                .accessibilityIdentifier(identifier + ".done")
            } else {
                fineStrip
            }
        }
    }

    private var fineStrip: some View {
        Image(systemName: "line.3.horizontal")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3).updating($stripDragging) { _, active, _ in active = true }
                    .onChanged { gesture in
                        if dragStart == nil {
                            dragStart = parameter.value(in: band)
                            model.beginAdjustment()
                        }
                        guard let dragStart else { return }
                        parameter.set(parameter.stepped(from: dragStart, by: gesture.translation.width / 8), in: model, index: index)
                    }
                    .onEnded { _ in endStrip() })
                .accessibilityLabel("Fine adjust \(parameter.title)")
                .accessibilityIdentifier(identifier + ".fine")
    }

    private var valueButton: some View {
        let value = parameter.label(for: band)
        return Button(action: startTyping) {
            Text(value).font(Font.system(.body, design: .monospaced).weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.65)
                .frame(width: textSize.isAccessibilitySize ? 130 : 85).frame(minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .highPriorityGesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { tap in
            switch tap {
            case .first: parameter.reset(model, index: index)
            case .second: startTyping()
            }
        })
        .accessibilityLabel(parameter.title)
        .accessibilityValue(value)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: parameter.nudge(model, index: index, steps: 1)
            case .decrement: parameter.nudge(model, index: index, steps: -1)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Reset \(parameter.title)") { parameter.reset(model, index: index) }
        .accessibilityIdentifier(identifier + ".value")
    }

    private func startTyping() {
        input = ""
        typing = true
    }

    private func commit() { commit(index: index) }

    private func commit(index: Int) {
        guard typing else { return }
        if let value = Double(input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")) {
            parameter.set(value, in: model, index: index, exact: true)
        }
        typing = false
    }

    private func endStrip() {
        guard dragStart != nil else { return }
        dragStart = nil
        model.endAdjustment()
    }
}

private struct EQStepButton: View {
    let symbol: String
    let identifier: String
    let label: String
    let step: (Int) -> Void
    @State private var previous = 0.0
    @State private var repeated = 0

    var body: some View {
        Button {
            let now = ProcessInfo.processInfo.systemUptime
            repeated = now - previous < 0.26 ? repeated + 1 : 0
            previous = now
            step(repeated >= 14 ? 4 : repeated >= 6 ? 2 : 1)
        } label: {
            Image(systemName: symbol).font(.system(size: 16)).frame(minWidth: 22, minHeight: 24)
        }
        .buttonStyle(.bordered)
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private struct EQEditorGraph: View {
    let model: EQEditorModel
    let sampleRate: Double
    @State private var finger: CGPoint?
    @State private var fineTimer: Task<Void, Never>?
    @GestureState private var dragging = false
    @GestureState private var magnifying = false
    @State private var pinchStart: (index: Int, q: Double)?

    var body: some View {
        let bands = model.bands
        let selected = model.selectedBand ?? 0
        let bypassed = model.isBypassed
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                Canvas { context, size in draw(context, in: size, bands: bands, selected: selected, bypassed: bypassed) }
                ForEach(model.bands.indices, id: \.self) { index in
                    if let node = model.nodePosition(for: index, in: size) {
                        Text("\(index + 1)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .frame(width: 22, height: 22)
                            .background(index == (model.selectedBand ?? 0) ? Color.accentColor : Color.secondary, in: Circle())
                            .foregroundStyle(.white)
                            .opacity(model.bands[index].isEnabled ? 1 : 0.38)
                            .position(x: min(max(11, node.x), max(11, size.width - 11)),
                                      y: min(max(11, node.y), max(11, size.height - 11)))
                            .accessibilityHidden(true)
                    }
                }
                if let finger, let index = model.draggedBand {
                    let band = model.bands[index]
                    Text("\(EQEditorModel.frequencyLabel(band.frequency))  ·  \(String(format: "%+.1f dB", band.gainDB))")
                        .font(.caption.monospacedDigit()).padding(6)
                        .background(.regularMaterial, in: Capsule())
                        .position(x: min(max(72, finger.x), max(72, size.width - 72)), y: finger.y - 28)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).updating($dragging) { _, state, _ in state = true }
                .onChanged { value in drag(value, size: size) }
                .onEnded { _ in finishDrag() })
            .simultaneousGesture(MagnifyGesture().updating($magnifying) { _, state, _ in state = true }
                .onChanged { value in
                    if pinchStart == nil {
                        model.cancelDrag()
                        clearFinger()
                        let index = model.selectedBand ?? 0
                        pinchStart = (index, model.bands[index].q)
                        model.beginAdjustment()
                    }
                    if let pinchStart { model.editBand(pinchStart.index, q: pinchStart.q * value.magnification) }
                }
                .onEnded { _ in finishPinch() })
            #if os(macOS)
            .background {
                EQScrollMonitor { point, delta in
                    guard let index = model.hitTest(at: point, in: size) else { return false }
                    model.selectBand(index)
                    EQEditorParameter.gain.nudge(model, index: index, steps: delta > 0 ? 1 : -1)
                    return true
                }
            }
            #endif
        }
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Equalizer response graph")
        .accessibilityIdentifier("eq.graph")
        .onChange(of: dragging) { _, active in if !active { finishDrag() } }
        .onChange(of: magnifying) { _, active in if !active { finishPinch() } }
        .onDisappear { finishDrag(); finishPinch() }
    }

    private func drag(_ value: DragGesture.Value, size: CGSize) {
        guard pinchStart == nil else { return }
        let time = ProcessInfo.processInfo.systemUptime
        if finger == nil {
            guard model.beginDrag(at: value.startLocation, in: size, time: time) else { return }
        }
        let moved = finger != value.location
        finger = value.location
        model.updateDrag(to: value.location, time: time)
        guard moved, model.dragAxis != nil, !model.isInFineMode else { return }
        fineTimer?.cancel()
        fineTimer = Task {
            try? await Task.sleep(for: .milliseconds(401))
            guard !Task.isCancelled else { return }
            model.advanceDragTime(to: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func clearFinger() {
        fineTimer?.cancel()
        fineTimer = nil
        finger = nil
    }

    private func finishDrag() {
        model.endDrag()
        clearFinger()
    }

    private func finishPinch() {
        guard pinchStart != nil else { return }
        pinchStart = nil
        model.endAdjustment()
    }

    private func draw(_ context: GraphicsContext, in size: CGSize, bands: [EQEditorBand], selected: Int, bypassed: Bool) {
        func x(_ frequency: Double) -> CGFloat { size.width * log10(frequency / 20) / 3 }
        func y(_ gain: Double) -> CGFloat { size.height * (12 - min(12, max(-12, gain))) / 24 }
        for gain in [-12.0, -6, 0, 6, 12] {
            let line = Path { path in
                path.move(to: CGPoint(x: 0, y: y(gain)))
                path.addLine(to: CGPoint(x: size.width, y: y(gain)))
            }
            context.stroke(line, with: .color(.secondary.opacity(gain == 0 ? 0.48 : 0.26)), style: StrokeStyle(dash: [3]))
            let label = gain == 0 ? "0 dB" : String(format: "%+.0f dB", gain)
            context.draw(Text(label).font(.system(size: 10)).foregroundStyle(.secondary),
                         at: CGPoint(x: 4, y: min(max(2, y(gain) + 2), max(2, size.height - 16))), anchor: .topLeading)
        }
        for (frequency, label) in [(100.0, "100"), (1000.0, "1k"), (10000.0, "10k")] {
            let line = Path { path in
                path.move(to: CGPoint(x: x(frequency), y: 0))
                path.addLine(to: CGPoint(x: x(frequency), y: size.height))
            }
            context.stroke(line, with: .color(.secondary.opacity(0.26)), style: StrokeStyle(dash: [3]))
            context.draw(Text(label).font(.system(size: 10)).foregroundStyle(.secondary),
                         at: CGPoint(x: x(frequency) + 3, y: size.height - 2), anchor: .bottomLeading)
        }
        func coefficients(_ band: EQEditorBand) -> BiquadCoefficients {
            EQEngine.coefficients(type: band.kind.filterType, frequency: band.frequency,
                                  sampleRate: sampleRate, gainDB: band.gainDB, q: band.q)
        }
        func curve(_ filters: [BiquadCoefficients]) -> Path {
            Path { path in
                for index in 0...240 {
                    let fraction = Double(index) / 240
                    let frequency = min(20 * pow(1000, fraction), sampleRate * 0.499)
                    let gain = EQEngine.magnitudeResponseDB(at: frequency, sampleRate: sampleRate, coefficients: filters)
                    let point = CGPoint(x: fraction * size.width, y: y(gain))
                    if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
            }
        }
        if bands.indices.contains(selected) {
            context.stroke(curve([coefficients(bands[selected])]), with: .color(.accentColor.opacity(0.32)),
                           style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        let active = bypassed ? [] : bands.filter(\.isEnabled).map(coefficients)
        context.stroke(curve(active), with: .color(.accentColor), style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
    }
}

#if os(macOS)
private struct EQScrollMonitor: NSViewRepresentable {
    var adjust: (CGPoint, CGFloat) -> Bool

    func makeNSView(context: Context) -> ScrollViewMonitor { ScrollViewMonitor() }

    func updateNSView(_ view: ScrollViewMonitor, context: Context) { view.adjust = adjust }

    final class ScrollViewMonitor: NSView {
        var adjust: ((CGPoint, CGFloat) -> Bool)?
        private var monitor: Any?
        private var remainder: CGFloat = 0
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === window, !isHiddenOrHasHiddenAncestor,
                      event.momentumPhase.isEmpty, abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return event }
                let point = convert(event.locationInWindow, from: nil)
                guard visibleRect.contains(point) else { return event }
                if event.phase == .began || remainder.sign != event.scrollingDeltaY.sign { remainder = 0 }
                remainder += event.scrollingDeltaY
                if event.hasPreciseScrollingDeltas, abs(remainder) < 6 { return event }
                let delta = remainder
                remainder = 0
                return adjust?(point, delta) == true ? nil : event
            }
        }
    }
}
#endif
