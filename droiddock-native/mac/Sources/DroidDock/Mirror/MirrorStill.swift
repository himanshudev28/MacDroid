import AppKit
import CoreImage
import CoreVideo
import Foundation

/// One frame of the picture, taken at a moment the user chose (the still button, ⌘S, ⇧⌘C, or the start of a drag out of
/// the window). Upright and never mirrored, like a saved photo. Camera stills are JPEG (Camera.app-like), screen
/// captures PNG. Encoding is done once and shared by every use of the same still.
final class MirrorStill: @unchecked Sendable {
    private let pixelBuffer: CVPixelBuffer
    private let rotation: Int
    private let crop: Double
    let jpeg: Bool
    private let taken = Date()

    private let lock = NSLock()
    private var encoded: Data?
    private var encodeTried = false
    private var file: URL?

    /// What a drag-out carries, made off the main thread (`prepareDrag`). Its own lock: `lock` is held for the whole
    /// encode, and the mouse events that ask "ready yet?" must never wait on it.
    struct DragPayload {
        let url: URL
        let data: Data
        let preview: NSImage?
    }
    private let dragLock = NSLock()
    private var dragRequested = false
    private var dragPayloadReady: DragPayload?
    private var dragFileDiscarded = false

    init(pixelBuffer: CVPixelBuffer, rotation: Int, crop: Double, jpeg: Bool) {
        self.pixelBuffer = pixelBuffer
        self.rotation = rotation
        self.crop = crop
        self.jpeg = jpeg
    }

    var ext: String { jpeg ? "jpg" : "png" }
    var pasteboardType: NSPasteboard.PasteboardType { jpeg ? NSPasteboard.PasteboardType("public.jpeg") : .png }

    private func image() -> CIImage {
        var ci = CIImage(cvPixelBuffer: pixelBuffer)
        switch rotation { case 90: ci = ci.oriented(.right); case 180: ci = ci.oriented(.down); case 270: ci = ci.oriented(.left); default: break }
        if crop > 1.001 {
            let e = ci.extent, w = e.width / crop, h = e.height / crop
            ci = ci.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
        }
        return ci
    }

    /// The encoded picture. Blocks while another thread is encoding the same still (see `prepare`).
    func data() -> Data? {
        lock.lock(); defer { lock.unlock() }
        if encodeTried { return encoded }
        encodeTried = true
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ci = image()
        encoded = jpeg
            ? CIContext().jpegRepresentation(of: ci, colorSpace: cs, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
            : CIContext().pngRepresentation(of: ci, format: .RGBA8, colorSpace: cs)
        return encoded
    }

    /// Start encoding in the background, so a click that saves the still finds it ready.
    func prepare() {
        DispatchQueue.global(qos: .userInitiated).async { _ = self.data() }
    }

    /// Mouse-down on something that can be dragged out: encode, write the file and render the drag image in the
    /// background. A large frame takes long enough to encode that doing any of it in the mouse-dragged event froze
    /// the pointer. `ready` runs on the main thread once `dragPayload` is there (not at all if the encode failed).
    func prepareDrag(previewSide: CGFloat, scale: CGFloat, ready: (@MainActor @Sendable () -> Void)? = nil) {
        dragLock.lock()
        let again = dragRequested
        dragRequested = true
        dragLock.unlock()
        guard !again else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = self.data(), let url = self.fileURL() else { return }
            let image = self.preview(maxSide: previewSide, scale: scale)
            self.dragLock.lock()
            let dropped = self.dragFileDiscarded
            if !dropped { self.dragPayloadReady = DragPayload(url: url, data: data, preview: image) }
            self.dragLock.unlock()
            // The press ended (a click, or a drag let go early) while this was still encoding.
            if dropped { self.removeFile(); return }
            if let ready { DispatchQueue.main.async { MainActor.assumeIsolated { ready() } } }
        }
    }

    /// The prepared drag payload, or nil while `prepareDrag` is still working. Never blocks.
    var dragPayload: DragPayload? {
        dragLock.lock(); defer { dragLock.unlock() }
        return dragPayloadReady
    }

    /// The press did not become a drop: remove the temporary file `prepareDrag` wrote (or is about to write).
    func discardDragFile() {
        dragLock.lock()
        dragFileDiscarded = true
        let had = dragPayloadReady != nil
        dragPayloadReady = nil
        dragLock.unlock()
        if had { removeFile() }
    }

    private func removeFile() {
        lock.lock(); defer { lock.unlock() }
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
    }

    /// How long a dropped still's temporary file is kept (the same hour `sweep` allows): most receivers copy it at
    /// once, but an upload field keeps only the path until its form is sent.
    static let droppedFileLifetime: TimeInterval = 3600

    /// The drag ended in a drop: the file must outlive the drop (the receiver may read it a moment later), then goes.
    func expireDragFile() {
        guard let url = dragPayload?.url else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.droppedFileLifetime) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The still as a real file (apps that take files, Finder included, want a URL, not image data). Written once into a
    /// temporary folder of its own; older stills there are cleared on the way.
    func fileURL() -> URL? {
        guard let data = data() else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let file { return file }
        let dir = Self.folder
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            Self.sweep(dir)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let stem = "DroidDock \(f.string(from: taken))"
            var url = dir.appendingPathComponent("\(stem).\(ext)")
            var n = 2
            while fm.fileExists(atPath: url.path) { url = dir.appendingPathComponent("\(stem) (\(n)).\(ext)"); n += 1 }
            try data.write(to: url, options: .atomic)
            file = url
            return url
        } catch {
            dlog("mirror still: \(error.localizedDescription)")
            return nil
        }
    }

    /// Small picture for the drag image: at most `maxSide` points on its long edge.
    func preview(maxSide: CGFloat, scale: CGFloat) -> NSImage? {
        let ci = image()
        let e = ci.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let k = min(1, maxSide * scale / max(e.width, e.height))
        let small = ci.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = CIContext().createCGImage(small, from: small.extent) else { return nil }
        let size = NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
        let radius = min(size.width, size.height) * 0.08
        return NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
            NSGraphicsContext.current?.cgContext.draw(cg, in: rect)
            return true
        }
    }

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DroidDock-Stills", isDirectory: true)

    /// Dragged stills are throwaway copies (the receiving app keeps its own): drop the ones older than an hour.
    private static func sweep(_ dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for u in items {
            if let d = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < cutoff {
                try? fm.removeItem(at: u)
            }
        }
    }
}

/// Drags a still out of the mirror (to Finder, a chat, a document). The pasteboard carries the file and the picture
/// itself, so apps that take files and apps that take images both accept it.
final class MirrorStillDrag: NSObject, NSDraggingSource {
    /// The drag in flight. Our own picture refuses it as a file drop (a still of the phone is not sent back to the phone).
    nonisolated(unsafe) private(set) static var active: MirrorStillDrag?

    static let previewSide: CGFloat = 150

    #if DEBUG || DD_BENCH
    /// Self-test: do everything a drag-out does except hand the mouse to the system's drag session.
    nonisolated(unsafe) static var dryRun = false
    nonisolated(unsafe) private(set) static var dryRuns: [String] = []
    nonisolated(unsafe) static var debugTrace: [String] = []
    #endif

    /// Call with a mouse-dragged event, once the pointer has travelled far enough to mean a drag. False while the
    /// still is not ready yet (`MirrorStill.prepareDrag` is still encoding): nothing here waits, so call again on the
    /// next drag event (`MirrorStillPress` does).
    @MainActor @discardableResult
    static func begin(from view: NSView, event: NSEvent, still: MirrorStill) -> Bool {
        guard let ready = still.dragPayload else { return false }
        let url = ready.url
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setData(ready.data, forType: still.pasteboardType)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let image = ready.preview ?? NSWorkspace.shared.icon(forFile: url.path)
        let p = view.convert(event.locationInWindow, from: nil)
        drag.setDraggingFrame(NSRect(x: p.x - image.size.width / 2, y: p.y - image.size.height / 2,
                                     width: image.size.width, height: image.size.height), contents: image)
        #if DEBUG || DD_BENCH
        if dryRun {
            dryRuns.append("\(type(of: view)) event=\(event.type.rawValue) types=\(item.types.map(\.rawValue)) image=\(image.size) file=\(url.lastPathComponent)")
            still.discardDragFile()   // no session, so no `endedAt` to clean up after it
            return true
        }
        #endif
        let source = MirrorStillDrag(still: still)
        active = source
        let session = view.beginDraggingSession(with: [drag], event: event, source: source)
        session.animatesToStartingPositionsOnCancelOrFail = !Motion.systemReduceMotion
        return true
    }

    private let still: MirrorStill
    private init(still: MirrorStill) { self.still = still; super.init() }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if Self.active === self { Self.active = nil }
        // Let go over nothing (or Esc): nobody has the file, so it goes now instead of waiting for the hourly sweep,
        // which only runs when another still is dragged. Dropped: the receiver keeps it for a while (`droppedFileLifetime`).
        if operation.isEmpty { still.discardDragFile() } else { still.expireDragFile() }
    }
}

/// A press that may turn into a drag-out of a still: on the picture (⌥-drag) or on the capsule's still button. The
/// still is prepared in the background from mouse-down; the drag session starts on the first drag event past the
/// threshold that finds it ready, or the moment it becomes ready if the pointer is already past and still down.
@MainActor
final class MirrorStillPress {
    let start: NSPoint
    let still: MirrorStill
    private weak var view: NSView?
    /// The latest drag event past the threshold, kept while the still is not ready.
    private var pending: NSEvent?
    /// The system's drag session has the mouse: no mouse-up will arrive for this press.
    private(set) var began = false
    private var over = false

    init(view: NSView, event: NSEvent, still: MirrorStill) {
        self.view = view
        self.start = event.locationInWindow
        self.still = still
        still.prepareDrag(previewSide: MirrorStillDrag.previewSide, scale: view.window?.backingScaleFactor ?? 2) { [weak self] in
            // A real button, still held: synthetic self-test events never report one, and start on their next drag event.
            guard let self, NSEvent.pressedMouseButtons & 1 != 0 else { return }
            self.tryBegin()
        }
    }

    /// A mouse-dragged event. True once the pointer has left the click threshold (the press is no longer a click).
    @discardableResult
    func dragged(_ e: NSEvent) -> Bool {
        guard !began, !over else { return true }
        guard MirrorDragThreshold.passed(from: start, to: e.locationInWindow) else { return false }
        pending = e
        tryBegin()
        return true
    }

    /// Mouse-up reached us, so no drag session took the press: drop the file prepared for one.
    func ended() {
        over = true
        pending = nil
        if !began { still.discardDragFile() }
    }

    private func tryBegin() {
        guard !began, !over, let e = pending, let view, view.window != nil,
              MirrorStillDrag.begin(from: view, event: e, still: still) else { return }
        began = true
        pending = nil
    }
}

/// How far the pointer travels with the button down before it is a drag, not a click.
enum MirrorDragThreshold {
    static let distance: CGFloat = 4
    static func passed(from a: NSPoint, to b: NSPoint) -> Bool { hypot(b.x - a.x, b.y - a.y) > distance }
}
