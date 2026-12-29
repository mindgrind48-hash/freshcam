import SwiftUI
import CoreImage

public struct PhotoEditorView: View {
    @EnvironmentObject private var app: FCAppState
    @EnvironmentObject private var library: FCPhotoLibraryEngine
    @Environment(\.dismiss) private var dismiss

    public let item: FCVaultItem

    @State private var recipe: FCEditRecipe
    @State private var baseLinearImage: CIImage? = nil
    @State private var loadedFromSceneLinearRAW = false
    @State private var previewUIImage: UIImage? = nil
    @State private var isRendering = false
    @State private var isExporting = false
    @State private var statusBanner: String? = nil

    public init(item: FCVaultItem) {
        self.item = item
        _recipe = State(initialValue: item.recipe)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if let ui = previewUIImage {
                        Image(uiImage: ui).resizable().scaledToFit()
                    } else {
                        ProgressView().tint(.yellow)
                    }
                    if isRendering || isExporting {
                        ProgressView(isExporting ? "Exporting to iPhone Photos…" : "Rendering…")
                            .padding(12)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                .frame(maxHeight: 340)

                if let statusBanner {
                    Text(statusBanner)
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                        .padding(.vertical, 6)
                }

                Form {
                    Section("Skin & Texture (iPhone 18 Pro Max Inspired)") {
                        Toggle("Enable Face Smoothing", isOn: $recipe.faceSmoothingEnabled)
                        slider("Skin Smoothing", $recipe.skinSmoothing, 0...1)
                        slider("Micro-Texture (Pores)", $recipe.microTexture, 0...1)
                        slider("Redness Evening", $recipe.rednessEvening, 0...1)
                        slider("Soft Glow", $recipe.skinGlow, 0...1)
                        slider("Film Grain", $recipe.filmGrain, 0...1)
                    }

                    Section("Portrait Bokeh") {
                        Toggle("Portrait Blur", isOn: $recipe.portraitEnabled)
                        if recipe.portraitEnabled {
                            Picker("Optical Bokeh", selection: $recipe.bokehStyle) {
                                ForEach(FCBokehStyle.allCases) { s in Text(s.rawValue).tag(s) }
                            }
                            slider(String(format: "Aperture f/%.1f", recipe.apertureFStop), $recipe.apertureFStop, 1.4...16.0)
                        }
                    }

                    Section("DSLR Tone & Colour (AgX)") {
                        slider("Exposure (EV)", $recipe.exposureEV, -2.0...2.0)
                        slider("Highlights", $recipe.highlights, -1.0...1.0)
                        slider("Shadows", $recipe.shadows, -1.0...1.0)
                        slider("Contrast", $recipe.contrast, -0.5...0.5)
                        slider("Warmth", $recipe.warmth, -1.0...1.0)
                        slider("Vibrance", $recipe.vibrance, -0.5...0.5)
                        slider("Capture Sharpening", $recipe.captureSharpening, 0.0...1.0)
                    }

                    Section("Export to Main iPhone Gallery") {
                        Toggle("Embed Apple Adaptive HDR Gain Map", isOn: $recipe.embedAdaptiveHDRGainMap)
                        Toggle("Unlock iOS 27 Styles 3 (Soft Skin / Texture / Grain)", isOn: $recipe.unlockStyles3OnExport)
                        Button {
                            Task { await exportEditedToPhotos() }
                        } label: {
                            HStack {
                                Spacer()
                                Image(systemName: "square.and.arrow.down.fill")
                                Text("Export Edited Photo to iPhone Photos").bold()
                                Spacer()
                            }
                            .foregroundStyle(.black)
                            .padding(.vertical, 6)
                        }
                        .listRowBackground(Color.yellow)
                        .disabled(isExporting || baseLinearImage == nil)
                    }
                }
            }
            .navigationTitle("Edit & Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Preview") { Task { await refreshPreview() } }.disabled(isRendering)
                }
            }
            .task { await loadOriginal() }
        }
    }

    private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.subheadline)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range).tint(.yellow)
        }
    }

    private func loadOriginal() async {
        isRendering = true
        defer { isRendering = false }

        let preferSingleRAW = (item.modeLabel == "Zero RAW") || (item.pipelineBadge == "Single RAW")
        let rawURL = preferSingleRAW ? item.rawDNGFileName.map { library.url(for: $0) } : nil
        let origURL = library.url(for: item.originalFileName)
        let dispURL = library.url(for: item.displayFileName)
        let rawEng = app.rawEngine

        let decoded = await Task.detached(priority: .userInitiated) { () -> (box: FCSendableBox<CIImage>, isLinearRAW: Bool)? in
            if let rawURL, let dev = rawEng.developZeroProcess(url: rawURL) {
                return (FCSendableBox(dev), true)
            }
            if let data = try? Data(contentsOf: origURL),
               let ci = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
                return (FCSendableBox(ci), false)
            }
            if let data = try? Data(contentsOf: dispURL),
               let ci = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
                return (FCSendableBox(ci), false)
            }
            return nil
        }.value

        baseLinearImage = decoded?.box.value
        loadedFromSceneLinearRAW = decoded?.isLinearRAW ?? false
        await refreshPreview()
    }

    private func refreshPreview() async {
        guard let base = baseLinearImage else { return }
        isRendering = true
        defer { isRendering = false }

        let ext = base.extent
        let maxEdge = max(ext.width, ext.height)
        let scale = maxEdge > 1200 ? (1200.0 / maxEdge) : 1.0
        let scaled = scale < 1.0 ? base.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : base

        let currentRecipe = recipe
        let engine = app.editorEngine
        let isLinearRAW = loadedFromSceneLinearRAW
        let scaledBox = FCSendableBox(scaled)
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let pair = engine.renderPair(
                linearInput: scaledBox.value, recipe: currentRecipe,
                preferOpticalMetalBokeh: true, isSceneReferredLinear: isLinearRAW
            )
            guard let cg = engine.renderer.renderToCGImage(pair.sdrBaseImage) else { return nil }
            return UIImage(cgImage: cg)
        }.value

        previewUIImage = img
    }

    private func exportEditedToPhotos() async {
        guard let base = baseLinearImage else { return }
        isExporting = true
        statusBanner = nil
        defer { isExporting = false }

        let currentRecipe = recipe
        let engine = app.editorEngine
        let isLinearRAW = loadedFromSceneLinearRAW
        let baseBox = FCSendableBox(base)
        let origURL = library.url(for: item.originalFileName)
        let preserveDepth = item.hasPortraitDepth

        let exportedResult = await Task.detached(priority: .userInitiated) { () -> FCExportedHEIC? in
            let aux = FCStyles3Bridge.readPreservedPortraitAux(from: origURL, loadDepth: preserveDepth)
            let pair = engine.renderPair(
                linearInput: baseBox.value, recipe: currentRecipe, depthData: aux.depth,
                preferOpticalMetalBokeh: true, isSceneReferredLinear: isLinearRAW
            )
            return engine.stylesBridge.encodeHybridHEIC(
                sdrBaseImage: pair.sdrBaseImage,
                linearHDRImage: currentRecipe.embedAdaptiveHDRGainMap ? pair.linearHDRImage : nil,
                metadata: aux.metadata,
                depthData: aux.depth, portraitEffectsMatte: aux.portraitMatte,
                embedAdaptiveHDRGainMap: currentRecipe.embedAdaptiveHDRGainMap,
                unlockStyles3: currentRecipe.unlockStyles3OnExport
            )
        }.value

        guard let exported = exportedResult else {
            statusBanner = "Export encoding failed."
            FCHaptics.error()
            return
        }

        do {
            let savedToPhotos = try await library.updateAndExportToPhotos(item: item, exported: exported, newRecipe: currentRecipe)
            FCHaptics.success()
            statusBanner = savedToPhotos
                ? "Exported to iPhone Photos (\(exported.statusNote))"
                : "Saved in Vault (check Photos permission)"
            await refreshPreview()
        } catch {
            FCHaptics.error()
            statusBanner = "Export error: \(error.localizedDescription)"
        }
    }
}
