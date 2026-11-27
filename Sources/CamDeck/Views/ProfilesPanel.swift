import CamDeckKit
import SwiftUI

struct ProfilesPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Preferences.Key.reapplyWhenInUse) private var reapplyWhenInUse = true
    @AppStorage(Preferences.Key.enforceWhileInUse) private var enforceWhileInUse = false
    @State private var showSave = false
    @State private var renaming: CameraProfile?
    @State private var newName = ""

    var body: some View {
        if let camera = model.selected {
            let profiles = model.profilesForSelected
            Form {
                Section {
                    if profiles.isEmpty {
                        Note("No profiles yet. Save your current zoom, resolution, hardware and image settings to switch between setups in one click.")
                    }
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        ProfileRow(profile: profile, index: index, isDefault: model.defaultProfileID(for: camera) == profile.id,
                                   apply: { model.applyProfile(profile) },
                                   update: { model.updateProfile(profile) },
                                   rename: { newName = profile.name; renaming = profile },
                                   makeDefault: { model.setDefaultProfile(model.defaultProfileID(for: camera) == profile.id ? nil : profile.id, for: camera) },
                                   export: { model.exportProfiles([profile]) },
                                   delete: { model.deleteProfile(profile) })
                    }
                    Button { showSave = true } label: { Label("Save Current Settings…", systemImage: "plus.circle") }
                } header: {
                    Text("Profiles")
                } footer: {
                    FormFooter("Apply the first nine from any app with ⌃⌥⌘1 – ⌃⌥⌘9.")
                }

                Section {
                    Picker("Action", selection: Binding(get: { model.connectAction(for: camera) },
                                                        set: { model.setConnectAction($0, for: camera) })) {
                        ForEach(ConnectAction.allCases) { Text($0.label).tag($0) }
                    }
                    if model.connectAction(for: camera) == .applyProfile {
                        Picker("Profile", selection: Binding(get: { model.defaultProfileID(for: camera) },
                                                             set: { model.setDefaultProfile($0, for: camera) })) {
                            Text("None").tag(UUID?.none)
                            ForEach(profiles) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                } header: {
                    Text("When \(camera.name) connects")
                } footer: {
                    FormFooter("Runs when CamDeck starts and whenever the camera is plugged in, so settings survive unplugging and restarts.")
                }

                Section {
                    Toggle("Re-apply when another app starts using the camera", isOn: $reapplyWhenInUse)
                    Toggle("Keep settings locked while in use", isOn: $enforceWhileInUse)
                } header: {
                    Text("Automation")
                } footer: {
                    FormFooter("Some cameras and call apps reset exposure or white balance when a call starts. Locking re-checks every few seconds and only rewrites values that drifted.")
                }

                Section {
                    HStack {
                        Button { model.importProfiles() } label: { Label("Import…", systemImage: "square.and.arrow.down") }
                        Spacer()
                        Button { model.exportProfiles(model.library.profiles) } label: { Label("Export All…", systemImage: "square.and.arrow.up") }
                            .disabled(model.library.profiles.isEmpty)
                    }
                } footer: {
                    FormFooter("Profiles are also available from the terminal: camdeckctl profile \"Name\".")
                }
            }
            .formStyle(.grouped)
            .sheet(isPresented: $showSave) { SaveProfileSheet(camera: camera) }
            .alert("Rename Profile", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") {
                    if let renaming { model.renameProfile(renaming, to: newName) }
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
        }
    }
}

private struct ProfileRow: View {
    let profile: CameraProfile
    let index: Int
    let isDefault: Bool
    let apply: () -> Void
    let update: () -> Void
    let rename: () -> Void
    let makeDefault: () -> Void
    let export: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(profile.name).fontWeight(.medium)
                    if isDefault { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow).help("Applied when this camera connects") }
                }
                Text([profile.contentsSummary, profile.cameraKey == nil ? "Any camera" : nil, index < 9 ? "⌃⌥⌘\(index + 1)" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Apply", action: apply).controlSize(.small)
            Menu {
                Button("Update with Current Settings", action: update)
                Button("Rename…", action: rename)
                Button(isDefault ? "Stop Applying on Connect" : "Apply When This Camera Connects", action: makeDefault)
                Button("Export…", action: export)
                Divider()
                Button("Delete", role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

private struct SaveProfileSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let camera: Camera
    @State private var name = ""
    @State private var includeHardware = true
    @State private var includeFormat = true
    @State private var includeImage = true
    @State private var thisCameraOnly = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save Profile").font(.title2.weight(.semibold))
            TextField("Name, e.g. “Meetings” or “Presenting”", text: $name)
                .textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Camera hardware settings", isOn: $includeHardware).disabled(camera.hardware == nil)
                Toggle("Capture resolution and frame rate", isOn: $includeFormat)
                Toggle("Zoom, framing and image adjustments", isOn: $includeImage)
                Divider()
                Toggle("Only for \(camera.name)", isOn: $thisCameraOnly)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.saveProfile(name: name, includeHardware: includeHardware && camera.hardware != nil,
                                      includeFormat: includeFormat, includeImage: includeImage, thisCameraOnly: thisCameraOnly)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!(includeHardware && camera.hardware != nil) && !includeFormat && !includeImage)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
