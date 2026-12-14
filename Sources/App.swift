import SwiftUI
import PhotosUI
import Photos

@main struct VideoToolApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("input." + file.file.pathExtension)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: file.file, to: copy)
            return Movie(url: copy)
        }
    }
}

struct ContentView: View {
    @State private var item: PhotosPickerItem?
    @State private var fps = 0
    @State private var hdr = true
    @State private var status = "اختر فيديو"
    @State private var busy = false
    @State private var result: URL?

    @State private var glow = false
    let red = Color(red: 0.93, green: 0.08, blue: 0.14)

    var body: some View {
        ZStack {
            LinearGradient(colors: [.black, Color(red: 0.22, green: 0, blue: 0.03)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 24) {
                (Text("Kinzw").foregroundColor(.white) + Text("Tool").foregroundColor(red))
                    .font(.system(size: 42, weight: .heavy, design: .rounded))
                    .shadow(color: red.opacity(0.7), radius: 12)
                Spacer()
                VStack(spacing: 20) {
                    Picker("FPS", selection: $fps) {
                        Text("same").tag(0); Text("30").tag(30); Text("60").tag(60); Text("120").tag(120)
                    }.pickerStyle(.segmented)
                    Toggle("احتفظ بـ HDR", isOn: $hdr).tint(red).foregroundColor(.white).disabled(busy)
                    PhotosPicker(selection: $item, matching: .videos, preferredItemEncoding: .current) {
                        Label("اختر الفيديو وابدأ", systemImage: "film")
                            .font(.headline).foregroundColor(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                            .background(red, in: RoundedRectangle(cornerRadius: 16))
                    }.disabled(busy).opacity(busy ? 0.5 : 1)
                    if busy { ProgressView().tint(red) }
                    Text(status).foregroundColor(.white).multilineTextAlignment(.center)
                    if let result { ShareLink("حفظ / مشاركة الملف", item: result).tint(red) }
                }
                .padding(20)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 24))
                Spacer()
                Link(destination: URL(string: "https://instagram.com/up_6")!) {
                    HStack(spacing: 12) {
                        if let logo = UIImage(named: "insta") {
                            Image(uiImage: logo).resizable().scaledToFit().frame(width: 32, height: 32)
                        } else {
                            Image(systemName: "person.crop.circle.fill").font(.title)
                        }
                        Text("@up_6").font(.title3.bold())
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 28).padding(.vertical, 14)
                    .background(red.opacity(0.25), in: Capsule())
                    .overlay(Capsule().stroke(red, lineWidth: 2))
                    .shadow(color: red, radius: glow ? 20 : 4)
                }
            }
            .padding()
        }
        .preferredColorScheme(.dark)
        .onAppear {
            withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { glow = true }
        }
        .onChange(of: item) { picked in
            guard let picked else { return }
            Task { await run(picked) }
        }
    }

    @MainActor func run(_ picked: PhotosPickerItem) async {
        busy = true; result = nil; status = "جاري المعالجة... خل التطبيق مفتوح"
        defer { busy = false; item = nil }
        do {
            guard let movie = try await picked.loadTransferable(type: Movie.self) else {
                throw ToolError("ما قدرت أقرأ الفيديو")
            }
            let rate = fps
            let keepHDR = hdr
            let (out, gotHDR) = try await Task.detached { () throws -> (URL, Bool) in
                let tmp = FileManager.default.temporaryDirectory
                let mid = tmp.appendingPathComponent("encoded.mp4")
                let out = tmp.appendingPathComponent("video_ready.mp4")
                let isHDR = try Encoder.encode(movie.url, to: mid, fps: rate, hdr: keepHDR)
                try Patcher.patch(mid, to: out)
                return (out, isHDR)
            }.value
            result = out
            let kind = gotHDR ? "HDR" : "SDR"
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: out, options: nil)
                }
                status = "تم وانحفظ في الصور (\(kind))"
            } catch { status = "تم (\(kind))، بس ما انحفظ في الصور. استخدم زر المشاركة" }
        } catch { status = "فشلت المعالجة: \(error.localizedDescription)" }
    }
}

struct ToolError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
