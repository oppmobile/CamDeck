import AppKit
import CamDeckKit
import SwiftUI

struct InfoPanel: View {
    @Environment(AppModel.self) private var model
    @State private var extensionDump: [(UVCExtensionUnit, [UVCDevice.ExtensionControlDump])] = []
    @State private var inspecting = false

    var body: some View {
        if let camera = model.selected {
            let device = camera.device
            Form {
                Section("Camera") {
                    LabeledContent("Name", value: camera.name)
                    LabeledContent("Type", value: camera.kind.label)
                    LabeledContent("Manufacturer", value: device.manufacturer.isEmpty ? "—" : device.manufacturer)
                    LabeledContent("Model ID", value: device.modelID)
                    LabeledContent("Unique ID") { Text(device.uniqueID).textSelection(.enabled).font(.caption.monospaced()) }
                    LabeledContent("In use by another app", value: camera.isInUseByOtherApp ? "Yes" : "No")
                    LabeledContent("Formats", value: "\(camera.formats.count) (\(camera.resolutions.count) resolutions, up to \(camera.resolutions.first?.resolutionLabel ?? "—"))")
                }

                if let usb = camera.usb {
                    Section("USB Video Class") {
                        LabeledContent("Vendor", value: usb.vendorName.isEmpty ? "—" : usb.vendorName)
                        LabeledContent("Product", value: usb.productName.isEmpty ? "—" : usb.productName)
                        LabeledContent("USB ID") { Text(usb.usbID).monospaced() }
                        LabeledContent("Serial number", value: usb.serialNumber.isEmpty ? "—" : usb.serialNumber)
                        LabeledContent("Firmware", value: usb.firmwareString)
                        LabeledContent("Location") { Text("0x" + String(usb.locationID, radix: 16)).monospaced() }
                        LabeledContent("UVC version", value: usb.uvcVersionString)
                        LabeledContent("Camera terminal") {
                            Text(usb.cameraTerminalID == 0 ? "—" : "ID \(usb.cameraTerminalID) · 0x\(String(usb.cameraControlBitmap, radix: 16))").monospaced()
                        }
                        LabeledContent("Processing unit") {
                            Text(usb.processingUnitID == 0 ? "—" : "ID \(usb.processingUnitID) · 0x\(String(usb.processingControlBitmap, radix: 16))").monospaced()
                        }
                        LabeledContent("Hardware controls", value: "\(usb.supportedControls.count)")
                    }

                    let unsupported = UVCControlCatalog.all.filter { !usb.supports($0) }.map(\.name)
                    if !unsupported.isEmpty {
                        Section("Not supported by this camera") {
                            Text(unsupported.joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
                        }
                    }

                    if !usb.extensionUnits.isEmpty {
                        Section {
                            ForEach(usb.extensionUnits, id: \.unitID) { unit in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Unit \(unit.unitID) · \(unit.controlCount) controls")
                                    Text(unit.guid).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                            }
                            if extensionDump.isEmpty {
                                Button {
                                    inspecting = true
                                    camera.hardware?.inspectExtensionUnits { result in
                                        extensionDump = result
                                        inspecting = false
                                    }
                                } label: {
                                    Label(inspecting ? "Reading…" : "Inspect (read-only)", systemImage: "magnifyingglass")
                                }
                                .disabled(inspecting)
                            }
                            ForEach(extensionDump, id: \.0.unitID) { unit, controls in
                                ForEach(controls, id: \.selector) { control in
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Unit \(unit.unitID) selector \(control.selector) · \(control.length.map { "\($0) bytes" } ?? "length ?")")
                                            .font(.caption)
                                        Text(control.current.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "unreadable")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        } header: {
                            Text("Vendor extension units")
                        } footer: {
                            FormFooter("Vendor-specific controls (often HDR, face tracking or firmware access) are undocumented, so CamDeck only reads them and never writes.")
                        }
                    }
                }

                Section {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.diagnostics(for: camera), forType: .string)
                        model.showToast("Diagnostics copied", symbol: "doc.on.clipboard")
                    } label: {
                        Label("Copy Diagnostics", systemImage: "doc.on.clipboard")
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: camera.id) { _, _ in extensionDump = [] }
        }
    }
}
