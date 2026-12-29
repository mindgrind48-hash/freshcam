import SwiftUI

public struct GalleryView: View {
    @EnvironmentObject private var app: FCAppState
    @EnvironmentObject private var library: FCPhotoLibraryEngine
    @Environment(\.dismiss) private var dismiss
    @State private var selectedItem: FCVaultItem? = nil

    private let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    public init() {}

    public var body: some View {
        NavigationStack {
            Group {
                if library.items.isEmpty {
                    ContentUnavailableView(
                        "No Captures Yet",
                        systemImage: "camera.aperture",
                        description: Text("Capture a Photo, HDR+, Night Sight, 4× Portrait, or Zero RAW to edit Skin, Texture, Bokeh, and export to iPhone Photos.")
                    )
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(library.items) { item in
                                galleryCard(item)
                                    .onTapGesture { selectedItem = item }
                            }
                        }
                        .padding(12)
                    }
                }
            }
            .navigationTitle("FreshCam Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                }
            }
            .sheet(item: $selectedItem) { item in
                PhotoEditorView(item: item)
                    .environmentObject(app)
                    .environmentObject(library)
            }
        }
    }

    private func galleryCard(_ item: FCVaultItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                if let data = try? Data(contentsOf: library.url(for: item.displayFileName)),
                   let ui = UIImage(data: data) {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 210)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 210)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.modeLabel.uppercased())
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.yellow, in: Capsule())

                    if item.hasStyles3 {
                        Text("STYLES 3")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.85), in: Capsule())
                    }
                }
                .padding(8)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Text(item.pipelineBadge)
                .font(.caption.bold())
                .lineLimit(1)

            HStack(spacing: 6) {
                Text(item.lensLabel)
                if item.hasHDRGainMap { Text("· XDR") }
                if item.hasPortraitDepth { Text("· Depth") }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}
