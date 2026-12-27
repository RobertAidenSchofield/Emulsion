import SwiftUI

/// Elevated Camera Settings Sheet matching the redesigned Emulsion interface.
/// Exposes viewfinder guides, capture format/grain/metering, hardware haptics, and diagnostics.
struct CameraSettingsSheet: View {
    @Bindable var model: CameraModel
    @Binding var showingDebug: Bool
    var onOpenTab: ((EmTab) -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Em.space6) {
                    // Header
                    HStack {
                        Text("Camera Settings")
                            .font(Em.title)
                            .foregroundStyle(Em.ink)
                        Spacer()
                        Button("Done") { dismiss() }
                            .font(Em.label)
                            .foregroundStyle(Em.onAmber)
                            .padding(.horizontal, Em.space4)
                            .frame(minHeight: 36)
                            .background(Em.amber, in: .capsule)
                            .buttonStyle(TactileScaleStyle())
                    }
                    .padding(.top, Em.space2)

                    // Section 1: Viewfinder
                    settingsSection("VIEWFINDER") {
                        toggleRow(
                            title: "Rule of Thirds Grid",
                            subtitle: "Hairline optical framing guides",
                            isOn: $model.showGrid
                        )
                        divider
                        toggleRow(
                            title: "Horizon Level",
                            subtitle: "Tilt indicator inside viewfinder",
                            isOn: $model.showLevel
                        )
                        if model.subjectViewAvailable {
                            divider
                            toggleRow(
                                title: "Subject View",
                                subtitle: "Mirror live film feed to outer display",
                                isOn: $model.subjectView
                            )
                        }
                    }

                    // Section 2: Capture & Film
                    settingsSection("CAPTURE & FILM") {
                        if !model.isFront && model.availableKinds.count > 1 {
                            VStack(alignment: .leading, spacing: Em.space2) {
                                Text("File Format")
                                    .font(Em.label)
                                    .foregroundStyle(Em.ink)
                                HStack(spacing: Em.space1) {
                                    ForEach(model.availableKinds, id: \.self) { kind in
                                        let on = model.rawKind == kind
                                        Button {
                                            withAnimation(.easeOut(duration: 0.12)) { model.rawKind = kind }
                                        } label: {
                                            Text(kind == .proRAW ? "ProRAW" : "Bayer RAW")
                                                .font(Em.edge)
                                                .foregroundStyle(on ? Em.onAmber : Em.ink)
                                                .frame(maxWidth: .infinity, minHeight: 34)
                                                .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityAddTraits(on ? .isSelected : [])
                                    }
                                }
                            }
                            .padding(Em.space3)
                            divider
                        }

                        VStack(alignment: .leading, spacing: Em.space2) {
                            Text("Film Grain Simulation")
                                .font(Em.label)
                                .foregroundStyle(Em.ink)
                            HStack(spacing: Em.space1) {
                                ForEach(CameraModel.GrainPreset.allCases, id: \.self) { preset in
                                    let on = model.grainPreset == preset
                                    Button {
                                        withAnimation(.easeOut(duration: 0.12)) { model.grainPreset = preset }
                                    } label: {
                                        Text(preset.rawValue)
                                            .font(Em.labelSm.weight(.semibold))
                                            .foregroundStyle(on ? Em.onAmber : Em.ink)
                                            .frame(maxWidth: .infinity, minHeight: 34)
                                            .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(on ? .isSelected : [])
                                }
                            }
                        }
                        .padding(Em.space3)

                        divider

                        VStack(alignment: .leading, spacing: Em.space2) {
                            Text("Self-Timer")
                                .font(Em.label)
                                .foregroundStyle(Em.ink)
                            HStack(spacing: Em.space1) {
                                ForEach([(0, "Off"), (3, "3s"), (10, "10s")], id: \.0) { seconds, label in
                                    let on = model.selfTimer == seconds
                                    Button {
                                        withAnimation(.easeOut(duration: 0.12)) { model.selfTimer = seconds }
                                    } label: {
                                        Text(label)
                                            .font(Em.edge)
                                            .foregroundStyle(on ? Em.onAmber : Em.ink)
                                            .frame(maxWidth: .infinity, minHeight: 34)
                                            .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(on ? .isSelected : [])
                                }
                            }
                        }
                        .padding(Em.space3)

                        divider

                        VStack(alignment: .leading, spacing: Em.space2) {
                            Text("Picture Shape")
                                .font(Em.label)
                                .foregroundStyle(Em.ink)
                            HStack(spacing: Em.space1) {
                                ForEach(CaptureAspect.allCases, id: \.self) { shape in
                                    let on = model.effectiveAspect == shape
                                    Button {
                                        withAnimation(.easeOut(duration: 0.12)) { model.aspect = shape }
                                    } label: {
                                        Text(shape.rawValue)
                                            .font(Em.edge)
                                            .foregroundStyle(on ? Em.onAmber : Em.ink)
                                            .frame(maxWidth: .infinity, minHeight: 34)
                                            .background(on ? Em.amber : Em.surfaceRaised, in: .capsule)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityAddTraits(on ? .isSelected : [])
                                }
                            }
                        }
                        .padding(Em.space3)
                        .disabled(model.waistLevel)
                        .opacity(model.waistLevel ? 0.5 : 1)

                        divider

                        toggleRow(
                            title: "Lab Auto-Exposure",
                            subtitle: "Center-weighted film metering during develop",
                            isOn: $model.autoExposure
                        )
                        .disabled(model.isManual)
                        .opacity(model.isManual ? 0.5 : 1)
                    }

                    // Section 3: Hardware & Haptics
                    settingsSection("HARDWARE & HAPTICS") {
                        toggleRow(
                            title: "Shutter Haptics",
                            subtitle: "Tactile leaf-shutter click",
                            isOn: $model.shutterHaptics
                        )
                        divider
                        toggleRow(
                            title: "Volume Button Shutter",
                            subtitle: "Capture with hardware volume & Camera Control",
                            isOn: $model.volumeShutter
                        )
                        divider
                        toggleRow(
                            title: "Camera Diagnostics",
                            subtitle: "Show live Metal FPS and sensor telemetry",
                            isOn: $showingDebug
                        )
                    }

                    // Optional Apple Intelligence scene suggestion action
                    if FilmIntelligence.isAvailable {
                        Button {
                            dismiss()
                            Task { await model.suggestFilms() }
                        } label: {
                            HStack(spacing: Em.space2) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(Em.amber)
                                Text("Suggest films for this scene")
                                    .font(Em.label)
                                    .foregroundStyle(Em.ink)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Em.inkMuted)
                            }
                            .padding(Em.space4)
                            .background(Em.surface, in: .rect(cornerRadius: Em.radiusLg))
                            .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isSuggesting)
                    }

                    // Quick navigation shortcuts for wide/Duo layouts where tab bar may be tucked away
                    if let onOpenTab {
                        settingsSection("SECTIONS") {
                            HStack(spacing: Em.space2) {
                                ForEach([EmTab.shelf, .roll, .library], id: \.self) { destination in
                                    Button {
                                        dismiss()
                                        onOpenTab(destination)
                                    } label: {
                                        Text(destination.rawValue)
                                            .font(Em.label)
                                            .foregroundStyle(Em.ink)
                                            .frame(maxWidth: .infinity, minHeight: 38)
                                            .background(Em.surfaceRaised, in: .capsule)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(Em.space3)
                        }
                    }
                }
                .padding(.horizontal, Em.space4)
                .padding(.bottom, Em.space6)
            }
            .background(Em.bg.ignoresSafeArea())
            .foregroundStyle(Em.ink)
            .toolbar(.hidden, for: .navigationBar)
        }
        .environment(\.colorScheme, .dark)
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(Em.radiusXl)
        .presentationBackground(Em.bg)
    }

    private func settingsSection<Content: View>(_ heading: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Em.space2) {
            Text(heading)
                .emEdge(Em.inkMuted)
                .padding(.horizontal, Em.space1)
            VStack(spacing: 0) {
                content()
            }
            .background(Em.surface, in: .rect(cornerRadius: Em.radiusLg))
            .overlay(RoundedRectangle(cornerRadius: Em.radiusLg).strokeBorder(Em.line, lineWidth: 1))
        }
    }

    private func toggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Em.label)
                    .foregroundStyle(Em.ink)
                Text(subtitle)
                    .font(Em.labelSm)
                    .foregroundStyle(Em.inkMuted)
            }
        }
        .tint(Em.amber)
        .padding(Em.space3)
    }

    private var divider: some View {
        Em.line.opacity(0.6).frame(height: 1)
    }
}
