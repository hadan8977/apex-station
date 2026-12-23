import ApexKit
import SwiftUI

/// The inspector never writes on tab changes. A sheet keeps the trigger and
/// profile snapshot fixed while editing, including during a recording.
struct MacroEditor: View {
    @Environment(ControllerService.self) private var service
    let key: FlydigiKey
    let profile: Profile
    let onRemoved: () -> Void
    @ViewState private var editing = false
    @ViewState private var verified: Profile?

    var body: some View {
        let saved = profile.macros.first { $0.key == key }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Caption("Profile \(profile.slot + 1) · \(key.name)")
                Spacer()
                Text("\(profile.macros.count)/5 macros").font(Theme.monoFont)
            }
            if let saved {
                Text("\(saved.mode.title) · \(saved.steps.count) steps · \(saved.steps.last?.time ?? 0) ms")
                    .font(Theme.headingFont)
                Text(saved.steps.prefix(8).map { $0.key.shortName + ($0.press ? "↓" : "↑") }.joined(separator: "  "))
                    .font(Theme.monoFont).foregroundStyle(Theme.glow)
            }
            Button {
                editing = true
            } label: {
                Label(saved == nil ? "Create macro" : "Edit macro", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            if verified == profile {
                Label("Flash save and readback verified", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            Note("Use PC Wired to save. Close Input Test and turn off keyboard & mouse for playback. Steam or SDL takeover can bypass onboard macros.")
        }
        .sheet(isPresented: $editing) {
            TimelineEditor(key: key, profile: profile) { result in
                verified = result
                if result.macros.allSatisfy({ $0.key != key }) { onRemoved() }
            }
        }
    }
}

private extension Macro.Mode {
    var title: String {
        switch self {
        case .once: "Once"
        case .whileHeld: "While held"
        case .toggle: "Toggle loop"
        }
    }
}

private struct TimelineEditor: View {
    @Environment(ControllerService.self) private var service
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    let key: FlydigiKey
    let profile: Profile
    let saved: Macro?
    let completion: (Profile) -> Void
    let capacity: Int
    @ViewState private var draft: MacroDraft
    @ViewState private var output = FlydigiKey.a
    @ViewState private var issue: String?
    @ViewState private var naming = false
    @ViewState private var name = ""
    @ViewState private var removing = false
    @ViewState private var busy = false

    init(key: FlydigiKey, profile: Profile, completion: @escaping (Profile) -> Void) {
        self.key = key
        self.profile = profile
        self.completion = completion
        let existing = profile.macros.first { $0.key == key }
        saved = existing
        _draft = ViewState(initialValue: MacroDraft(existing))
        let others = profile.macros.filter { $0.key != key }
        capacity = others.count == Profile.maxMacros ? 0 : Profile.maxMacroSteps - others.reduce(0) { $0 + $1.steps.count }
    }

    private var recording: Bool { service.recordedSteps != nil }
    private var candidate: Macro? { try? draft.build(for: key) }

    private var warning: String? {
        do {
            _ = try profile.decodedMacros()
            if capacity < 2 { return "This profile is full. Remove a macro or free two steps." }
            let macro = try draft.build(for: key)
            _ = try profile.editingMacro(on: key, with: macro)
            if service.info?.connection != .wired { return "Use PC Wired to write onboard." }
            return nil
        } catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("\(key.name) macro").font(Theme.titleFont)
                Text("Profile \(profile.slot + 1)").foregroundStyle(Theme.secondary)
                Spacer()
                libraryMenu.disabled(recording)
                recordButton
            }
            HStack {
                Picker("Playback", selection: $draft.mode) {
                    ForEach(Macro.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).frame(width: 355)
                Spacer()
                if draft.mode != .once {
                    TextField("Repeat gap", text: $draft.gap).frame(width: 145)
                    Text("ms")
                }
            }.disabled(recording)
            if recording {
                VStack(spacing: 14) {
                    Label("Recording \(service.recordedSteps?.count ?? 0) / \(capacity)", systemImage: "record.circle")
                        .foregroundStyle(.red).font(Theme.titleFont)
                    Text("Stop to replace the timeline. Held buttons are released automatically.")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                timeline
                HStack {
                    outputPicker($output).frame(width: 115)
                    Button("+ Tap") { draft.append(output, press: true); draft.append(output, press: false) }
                        .disabled(draft.rows.count + 2 > capacity)
                    Button("+ Press") { draft.append(output, press: true) }
                    Button("+ Release") { draft.append(output, press: false) }
                    Spacer()
                    Text("\(draft.rows.count)/\(capacity) steps · \(candidate?.steps.last?.time ?? 0) ms").font(Theme.monoFont)
                }.disabled(draft.rows.count >= capacity)
            }
            Divider()
            Text(issue ?? (recording ? "Recording uses the raw controller stream." : warning ??
                "Save commits the entire active profile, including lighting. Keep USB connected."))
                .foregroundStyle(issue != nil || (!recording && warning != nil) ? Theme.warning : Theme.secondary)
                .font(Theme.detailFont).frame(height: 32, alignment: .leading)
            HStack {
                if saved != nil {
                    Button("Delete macro", role: .destructive) { removing = true }
                        .confirmationDialog("Remove the onboard macro from \(key.name)?", isPresented: $removing) {
                            Button("Remove and save", role: .destructive) { write(nil) }
                        }
                }
                Button("Revert") { draft = MacroDraft(saved); issue = nil }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "Verifying…" : "Write & verify") {
                    if let candidate { write(candidate) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(warning != nil || candidate == saved || service.saving)
            }.disabled(recording)
        }
        .disabled(busy)
        .onChange(of: draft) { issue = nil }
        .interactiveDismissDisabled(busy || recording)
        .onDisappear { if recording { Task { _ = await service.stopRecording() } } }
        .padding(24).frame(width: 660, height: 560).background(Theme.sheet)
    }

    private var timeline: some View {
        VStack(spacing: 6) {
            HStack {
                Text("STEP     OUTPUT               ACTION                     DELAY BEFORE")
                Spacer()
                Text("10 ms units")
            }.font(Theme.noteFont).foregroundStyle(Theme.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach($draft.rows) { $row in
                            let index = draft.rows.firstIndex(where: { $0.id == row.id }) ?? 0
                            HStack(spacing: 10) {
                                Text("\(index + 1)").font(Theme.monoFont).frame(width: 30)
                                outputPicker($row.key).frame(width: 110)
                                Picker("Action", selection: $row.press) {
                                    Text("Press").tag(true)
                                    Text("Release").tag(false)
                                }.labelsHidden().pickerStyle(.segmented).frame(width: 142)
                                TextField("Delay", text: $row.delay).multilineTextAlignment(.trailing)
                                    .monospacedDigit().frame(width: 78)
                                Text("ms").foregroundStyle(Theme.secondary)
                                Spacer()
                                Button { draft.move(row.id, by: -1) } label: { Image(systemName: "chevron.up") }
                                    .disabled(index == 0).help("Move up")
                                Button { draft.move(row.id, by: 1) } label: { Image(systemName: "chevron.down") }
                                    .disabled(index + 1 == draft.rows.count).help("Move down")
                                Button { let id = row.id; draft.rows.removeAll { $0.id == id } } label: {
                                    Image(systemName: "trash")
                                }.help("Delete step")
                            }
                            .padding(8).background(Theme.idle, in: RoundedRectangle(cornerRadius: 8))
                            .id(row.id)
                        }
                    }
                }
                .overlay {
                    if draft.rows.isEmpty {
                        ContentUnavailableView("Build a sequence", systemImage: "list.number",
                            description: Text("Choose a button below and add a tap, or record on the controller."))
                    }
                }
                .onChange(of: draft.rows.count) { old, new in
                    if new > old, let last = draft.rows.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private func outputPicker(_ selection: Binding<FlydigiKey>) -> some View {
        Picker("Button", selection: selection) {
            ForEach(FlydigiKey.macroTargets, id: \.self) { Text($0.shortName).tag($0) }
        }.labelsHidden()
    }

    private var libraryMenu: some View {
        Menu("Library") {
            Button("Save to library…") { name = ""; naming = true }.disabled(candidate == nil)
            Section("Load") {
                ForEach(library.macros) { item in
                    Button(item.name) { draft = MacroDraft(item.macro) }
                }
            }
            Menu("Delete") {
                ForEach(library.macros) { item in Button(item.name) { library.deleteMacro(item) } }
            }
        }
        .fixedSize()
        .alert("Save macro", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") { if let candidate { library.saveMacro(candidate, name: name) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var recordButton: some View {
        Button {
            if recording {
                busy = true
                Task {
                    let steps = await service.stopRecording()
                    if !steps.isEmpty {
                        draft.rows = MacroDraft(Macro(key: key, mode: draft.mode, steps: steps)).rows
                    } else { issue = "No input received. Check Full controller and close other input tools." }
                    busy = false
                }
            } else {
                service.startRecording(limit: capacity)
            }
        } label: {
            Label(recording ? "Stop" : "Record", systemImage: recording ? "stop.fill" : "record.circle")
        }.disabled(!recording && (!service.canRead || capacity < 2))
        .help("Recording needs Full controller. Stop to replace the sequence.")
    }

    private func write(_ macro: Macro?) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await service.writeMacro(macro, on: key, in: profile)
                if let result = service.editingProfile { completion(result) }
                dismiss()
            } catch {
                issue = error.localizedDescription + " Check the controller before retrying."
            }
        }
    }
}
