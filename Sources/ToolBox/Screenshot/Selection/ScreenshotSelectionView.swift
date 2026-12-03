import AppKit

// MARK: - Magnifier Popup

final class MagnifierView: NSView {
    private let sourceImage: CGImage
    var magnifiedPoint: CGPoint
    private let displayFrame: CGRect
    private let magnification: CGFloat = 4
    private let radius: CGFloat = 50
    /// Pre-rendered pixel grid, stroked once and cached — avoids 100+ NSBezierPath strokes per frame.
    private let gridImage: CGImage

    init(sourceImage: CGImage, magnifiedPoint: CGPoint, displayFrame: CGRect) {
        self.sourceImage = sourceImage
        self.magnifiedPoint = magnifiedPoint
        self.displayFrame = displayFrame
        let size = radius * 2
        let gridSize = CGSize(width: size, height: size)
        self.gridImage = MagnifierView.renderGrid(size: gridSize, step: 4, color: NSColor.separatorColor.withAlphaComponent(0.3))
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Pre-render a pixel grid pattern into a cached CGImage.
    nonisolated private static func renderGrid(size: CGSize, step: CGFloat, color: NSColor) -> CGImage {
        let width = Int(size.width)
        let height = Int(size.height)
        let bytesPerRow = width * 4
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return NSImage(size: size, flipped: false) { _ in true }.cgImage(forProposedRect: nil, context: nil, hints: nil)! }

        context.clear(CGRect(origin: .zero, size: size))
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(0.5)

        var x: CGFloat = 0
        while x <= size.width {
            context.move(to: CGPoint(x: x, y: 0))
            context.addLine(to: CGPoint(x: x, y: size.height))
            x += step
        }
        var y: CGFloat = 0
        while y <= size.height {
            context.move(to: CGPoint(x: 0, y: y))
            context.addLine(to: CGPoint(x: size.width, y: y))
            y += step
        }
        context.strokePath()

        return context.makeImage() ?? NSImage(size: size, flipped: false) { _ in true }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let pixelRadius = radius / magnification
        // Convert global screen point to image pixel coordinates
        let xScale = CGFloat(sourceImage.width) / displayFrame.width
        let yScale = CGFloat(sourceImage.height) / displayFrame.height
        let pixelCenter = CGPoint(
            x: (magnifiedPoint.x - displayFrame.minX) * xScale,
            y: (displayFrame.maxY - magnifiedPoint.y) * yScale
        )
        // Source window in image pixels (top-left origin, as CGImage.cropping expects).
        let sourceRect = CGRect(
            x: pixelCenter.x - pixelRadius,
            y: pixelCenter.y - pixelRadius,
            width: pixelRadius * 2,
            height: pixelRadius * 2
        )
        // Clamp to image bounds to prevent nil from cropping() near edges;
        // cropping() also rounds outward to whole pixels.
        let cropRect = sourceRect
            .intersection(CGRect(origin: .zero, size: CGSize(width: sourceImage.width, height: sourceImage.height)))
            .integral

        NSColor.windowBackgroundColor.setFill()
        context.fill(bounds)

        // Draw magnified image. CGContext.draw renders a CGImage upright in this
        // unflipped view (as the overlay itself does), so no extra flip. Map the
        // crop to its share of the window instead of stretching it to fill, so
        // the area past a screen edge stays empty rather than distorted.
        if !cropRect.isEmpty, let crop = sourceImage.cropping(to: cropRect) {
            let scaleX = bounds.width / sourceRect.width
            let scaleY = bounds.height / sourceRect.height
            let destination = CGRect(
                x: (cropRect.minX - sourceRect.minX) * scaleX,
                y: bounds.height - (cropRect.maxY - sourceRect.minY) * scaleY,
                width: cropRect.width * scaleX,
                height: cropRect.height * scaleY
            )
            context.saveGState()
            context.clip(to: bounds)
            context.interpolationQuality = .none
            context.draw(crop, in: destination)
            context.restoreGState()
        }

        // Draw pre-rendered pixel grid (cached, no per-frame path stroking)
        context.draw(gridImage, in: bounds)

        // Draw crosshair at center
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let crosshairLen: CGFloat = 8
        NSColor.white.setStroke()
        NSBezierPath.defaultLineWidth = 1
        let hPath = NSBezierPath()
        hPath.move(to: CGPoint(x: center.x - crosshairLen, y: center.y))
        hPath.line(to: CGPoint(x: center.x + crosshairLen, y: center.y))
        hPath.stroke()
        let vPath = NSBezierPath()
        vPath.move(to: CGPoint(x: center.x, y: center.y - crosshairLen))
        vPath.line(to: CGPoint(x: center.x, y: center.y + crosshairLen))
        vPath.stroke()
    }
}

// MARK: - Selection Handle

private enum HandlePosition: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, left, bottom, right

    var cursor: NSCursor {
        switch self {
        case .topLeft, .bottomRight: return .crosshair
        case .topRight, .bottomLeft: return .crosshair
        case .top, .bottom: return .resizeUpDown
        case .left, .right: return .resizeLeftRight
        }
    }
}

private struct SelectionHandle {
    let position: HandlePosition
    let rect: CGRect
}

// MARK: - ScreenshotSelectionView

final class ScreenshotSelectionView: NSView {
    let displayFrame: CGRect
    private let image: CGImage
    private var state: SelectionSessionState
    private let onAction: (SelectionAction) -> Void
    private let onHover: (CGPoint) -> Void
    private let onInteraction: () -> Void
    private let onCancel: () -> Void
    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?
    private var pendingClickCandidate: SelectionCandidate?
    private var mouseScreenPoint: CGPoint?
    private var magnifierWindow: NSWindow?
    private var draggingHandle: HandlePosition?
    /// Bounds captured when a handle drag begins. Every drag event recomputes the
    /// adjusted rect from this origin plus the total pointer displacement, so the
    /// result stays correct even though `state.captureBounds` updates mid-gesture.
    private var adjustOriginBounds: CGRect?
    /// Whether `.beginAdjustment` has been dispatched for the current gesture,
    /// so a whole handle drag records exactly one undo entry (lazily, on the
    /// first valid adjustment).
    private var adjustmentUndoRecorded = false
    private var shiftPressed = false
    private var hierarchyScrollAccumulator: CGFloat = 0

    private let handleSize: CGFloat = 8
    private let infoBarHeight: CGFloat = 36

    init(
        frame: CGRect,
        displayFrame: CGRect,
        image: CGImage,
        state: SelectionSessionState,
        onAction: @escaping (SelectionAction) -> Void,
        onHover: @escaping (CGPoint) -> Void,
        onInteraction: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.displayFrame = displayFrame
        self.image = image
        self.state = state
        self.onAction = onAction
        self.onHover = onHover
        self.onInteraction = onInteraction
        self.onCancel = onCancel
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    /// The coordinator pushes state on every hover resolution, to every
    /// display's view. Skip unchanged states and, when only the hovered
    /// candidate moved, repaint just the old and new highlight instead of the
    /// whole frozen display image.
    func update(state newState: SelectionSessionState) {
        guard newState != state else { return }
        let invalidation = Self.invalidation(
            from: state,
            to: newState,
            displayFrame: displayFrame,
            bounds: bounds
        )
        state = newState
        switch invalidation {
        case .full:
            needsDisplay = true
        case .rect(let rect):
            setNeedsDisplay(rect)
        case .none:
            break
        }
    }

    enum Invalidation: Equatable {
        case none
        case rect(CGRect)
        case full
    }

    /// Area of this display's view that must be repainted for a state change.
    static func invalidation(
        from old: SelectionSessionState,
        to new: SelectionSessionState,
        displayFrame: CGRect,
        bounds: CGRect
    ) -> Invalidation {
        var hoverOnly = old
        hoverOnly.hoveredCandidate = new.hoveredCandidate
        guard hoverOnly == new else { return .full }

        // The border is a 1 pt stroke inside the rect; pad for antialiasing.
        let dirty = [old.hoveredCandidate, new.hoveredCandidate]
            .compactMap { $0 }
            .map { candidate -> CGRect in
                CGRect(
                    x: candidate.globalRect.minX - displayFrame.minX,
                    y: candidate.globalRect.minY - displayFrame.minY,
                    width: candidate.globalRect.width,
                    height: candidate.globalRect.height
                ).insetBy(dx: -2, dy: -2)
            }
            .reduce(CGRect.null) { $0.union($1) }
            .intersection(bounds)
        return dirty.isNull || dirty.isEmpty ? .none : .rect(dirty)
    }

    func prepareForRemoval() {
        hideMagnifier()
        dragStart = nil
        dragCurrent = nil
        pendingClickCandidate = nil
        draggingHandle = nil
        adjustOriginBounds = nil
        adjustmentUndoRecorded = false
        mouseScreenPoint = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            prepareForRemoval()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Hover changes invalidate only the highlight rects; don't resample the
        // whole display image for them.
        context.clip(to: dirtyRect)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)

        let hasSelection = state.captureBounds != nil

        // Keep the frozen image intact and paint only outside the chosen regions.
        if hasSelection, let captureBounds = state.captureBounds {
            let highlightedRects = state.selectedRegions.isEmpty
                ? [captureBounds]
                : state.selectedRegions.map(\.globalRect)
            context.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
            context.fill(bounds)
            for globalRect in highlightedRects {
                let rect = localRect(for: globalRect).intersection(bounds)
                guard !rect.isNull else { continue }
                context.saveGState()
                context.clip(to: rect)
                context.draw(image, in: bounds)
                context.restoreGState()
            }
        }

        // Draw hovered candidate
        if let hovered = state.hoveredCandidate {
            drawSelectionBorder(globalRect: hovered.globalRect, color: .systemBlue, in: context)
        }

        // Draw selected regions
        for region in state.selectedRegions {
            drawSelectionBorder(globalRect: region.globalRect, color: .systemBlue, in: context)
            drawHandles(globalRect: region.globalRect, in: context)
        }

        // Draw drag rect
        if let start = dragStart, let current = dragCurrent {
            let rect = normalizedRect(from: start, to: current)
            drawSelectionBorder(globalRect: rect, color: .systemBlue, in: context)
            drawInfoBar(globalRect: rect, in: context)
        }

        // Draw info bar for existing selection
        if let bounds = state.captureBounds, hasSelection {
            drawInfoBar(globalRect: bounds, in: context)
        }

        // Draw capture controls
        drawCaptureControls(in: context)
    }

    /// Single-colour hairline border. Stroked on the pixel grid so it stays crisp
    /// at 1pt instead of blurring across two rows of pixels.
    private func drawSelectionBorder(
        globalRect: CGRect,
        color: NSColor,
        width: CGFloat = 1,
        in context: CGContext
    ) {
        let rect = localRect(for: globalRect).intersection(bounds)
        guard !rect.isNull else { return }
        color.setStroke()
        let path = NSBezierPath(rect: rect.insetBy(dx: width / 2, dy: width / 2))
        path.lineWidth = width
        path.stroke()
    }

    private func drawHandles(globalRect: CGRect, in context: CGContext) {
        let handles = handlesFor(globalRect: globalRect)
        for handle in handles {
            let path = NSBezierPath(roundedRect: handle.rect, xRadius: 2, yRadius: 2)
            NSColor.white.setFill()
            path.fill()
            NSColor.systemBlue.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func drawInfoBar(globalRect: CGRect, in context: CGContext) {
        let rect = localRect(for: globalRect)
        let label = "\(Int(rect.width)) × \(Int(rect.height))"
        let attr: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (label as NSString).size(withAttributes: attr)
        let barWidth = size.width + 24
        let barHeight: CGFloat = 28
        let barX = rect.midX - barWidth / 2
        let barY = rect.minY - barHeight - 6

        let barRect = CGRect(x: barX, y: barY, width: barWidth, height: barHeight)
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: 6, yRadius: 6)
        NSColor.black.withAlphaComponent(0.75).setFill()
        barPath.fill()

        let textPoint = CGPoint(
            x: barRect.midX - size.width / 2,
            y: barRect.midY - size.height / 2
        )
        (label as NSString).draw(at: textPoint, withAttributes: attr)
    }

    private func drawCaptureControls(in context: CGContext) {
        let buttons: [(CGRect, String, String, SelectionCaptureMode)] = [
            (staticCaptureButtonRect, "camera", L10n.string("截图"), .staticCapture),
            (scrollCaptureButtonRect, "rectangle.and.arrow.up.right.and.arrow.down.left", L10n.string("滚动截图"), .scrollCapture),
        ]
        for (rect, symbol, help, mode) in buttons {
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            let selected = state.captureMode == mode
            (selected ? NSColor.controlAccentColor : NSColor.windowBackgroundColor)
                .withAlphaComponent(selected ? 0.95 : 0.92)
                .setFill()
            path.fill()
            (selected ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
            path.lineWidth = 1
            path.stroke()
            if let image = Self.symbolImage(symbol, help: help) {
                image.draw(in: rect.insetBy(dx: 10, dy: 7))
            }
        }
    }

    private static var symbolImages: [String: NSImage] = [:]

    private static func symbolImage(_ symbol: String, help: String) -> NSImage? {
        if let cached = symbolImages[symbol] { return cached }
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help) else { return nil }
        image.isTemplate = true
        symbolImages[symbol] = image
        return image
    }

    // MARK: - Handle Detection

    private func handlesFor(globalRect: CGRect) -> [SelectionHandle] {
        let rect = localRect(for: globalRect)
        let half = handleSize / 2
        let positions: [(HandlePosition, CGRect)] = [
            (.topLeft, CGRect(x: rect.minX - half, y: rect.minY - half, width: handleSize, height: handleSize)),
            (.topRight, CGRect(x: rect.maxX - half, y: rect.minY - half, width: handleSize, height: handleSize)),
            (.bottomLeft, CGRect(x: rect.minX - half, y: rect.maxY - half, width: handleSize, height: handleSize)),
            (.bottomRight, CGRect(x: rect.maxX - half, y: rect.maxY - half, width: handleSize, height: handleSize)),
            (.top, CGRect(x: rect.midX - half, y: rect.minY - half, width: handleSize, height: handleSize)),
            (.bottom, CGRect(x: rect.midX - half, y: rect.maxY - half, width: handleSize, height: handleSize)),
            (.left, CGRect(x: rect.minX - half, y: rect.midY - half, width: handleSize, height: handleSize)),
            (.right, CGRect(x: rect.maxX - half, y: rect.midY - half, width: handleSize, height: handleSize)),
        ]
        return positions.map { SelectionHandle(position: $0.0, rect: $0.1) }
    }

    private func handleAt(localPoint: CGPoint) -> HandlePosition? {
        for region in state.selectedRegions {
            let handles = handlesFor(globalRect: region.globalRect)
            for handle in handles {
                if handle.rect.insetBy(dx: -4, dy: -4).contains(localPoint) {
                    return handle.position
                }
            }
        }
        return nil
    }

    // MARK: - Magnifier

    private func showMagnifier(at screenPoint: CGPoint) {
        guard magnifierWindow == nil else {
            updateMagnifierPosition(at: screenPoint)
            return
        }
        let magnifier = MagnifierView(sourceImage: image, magnifiedPoint: screenPoint, displayFrame: displayFrame)
        let magnifierSize = magnifier.bounds.size
        let window = NSWindow(
            contentRect: NSRect(x: screenPoint.x + 20, y: screenPoint.y - magnifierSize.height,
                                width: magnifierSize.width, height: magnifierSize.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver + 1
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.contentView = magnifier
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        magnifierWindow = window
        updateMagnifierPosition(at: screenPoint)
        window.orderFront(nil)
    }

    private func updateMagnifierPosition(at screenPoint: CGPoint) {
        guard let window = magnifierWindow else { return }
        let size = window.frame.size
        var x = screenPoint.x + 20
        var y = screenPoint.y - size.height
        // Keep within the bounds of the display this overlay covers.
        if let screen = self.window?.screen ?? NSScreen.main {
            let screenFrame = screen.visibleFrame
            if x + size.width > screenFrame.maxX { x = screenPoint.x - size.width - 20 }
            if y < screenFrame.minY { y = screenPoint.y + 20 }
        }
        window.setFrameOrigin(NSPoint(x: x, y: y))
        (window.contentView as? MagnifierView)?.magnifiedPoint = screenPoint
        window.contentView?.needsDisplay = true
    }

    private func hideMagnifier() {
        magnifierWindow?.close()
        magnifierWindow = nil
    }

    // MARK: - Mouse Events

    override func mouseMoved(with event: NSEvent) {
        let point = globalPoint(for: event)
        mouseScreenPoint = point
        hierarchyScrollAccumulator = 0
        onHover(point)

        // Show magnifier
        if let localPoint = localPoint(for: event) {
            let handle = handleAt(localPoint: localPoint)
            if handle == nil {
                showMagnifier(at: point)
            } else {
                hideMagnifier()
            }
        }
        // No redraw here: this view's pixels depend only on `state` and the
        // drag points, not on the pointer position (the magnifier is its own
        // window). Hover results arrive through update(state:).
    }

    override func mouseEntered(with event: NSEvent) {
        mouseScreenPoint = globalPoint(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        hideMagnifier()
        mouseScreenPoint = nil
    }

    override func mouseDown(with event: NSEvent) {
        onInteraction()
        hideMagnifier()
        let local = convert(event.locationInWindow, from: nil)

        // Check buttons
        if staticCaptureButtonRect.contains(local) {
            onAction(.setCaptureMode(.staticCapture))
            return
        }
        if scrollCaptureButtonRect.contains(local) {
            onAction(.setCaptureMode(.scrollCapture))
            return
        }

        let point = globalPoint(for: event)
        let shiftDown = event.modifierFlags.contains(.shift)
        if shiftDown { shiftPressed = true }

        if state.captureMode == .staticCapture, shiftDown {
            if let candidate = state.hoveredCandidate, candidate.globalRect.contains(point) {
                onAction(.click(candidate, additive: true))
            }
            return
        }

        // Check if clicking on a handle
        if let handle = handleAt(localPoint: local) {
            draggingHandle = handle
            dragStart = point
            dragCurrent = point
            adjustOriginBounds = state.captureBounds
            adjustmentUndoRecorded = false
            return
        }

        // Double-click to confirm
        if event.clickCount == 2, state.captureBounds != nil {
            onAction(.confirm)
            return
        }

        // Click on candidate
        if let candidate = state.hoveredCandidate, candidate.globalRect.contains(point) {
            pendingClickCandidate = candidate
            dragStart = point
            dragCurrent = point
            return
        }

        // Start drag
        dragStart = point
        dragCurrent = point
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let current = globalPoint(for: event)
        dragCurrent = current

        if let handle = draggingHandle,
           let originBounds = adjustOriginBounds ?? state.captureBounds {
            // Adjust selection via handle drag. Each event derives the new rect
            // from the gesture-start bounds plus the total displacement; applying
            // the cumulative delta to the already-updated bounds would accelerate.
            var newRect = originBounds
            let dx = current.x - start.x
            let dy = current.y - start.y
            switch handle {
            case .topLeft: newRect = CGRect(x: originBounds.minX + dx, y: originBounds.minY + dy, width: originBounds.width - dx, height: originBounds.height - dy)
            case .topRight: newRect = CGRect(x: originBounds.minX, y: originBounds.minY + dy, width: originBounds.width + dx, height: originBounds.height - dy)
            case .bottomLeft: newRect = CGRect(x: originBounds.minX + dx, y: originBounds.minY, width: originBounds.width - dx, height: originBounds.height + dy)
            case .bottomRight: newRect = CGRect(x: originBounds.minX, y: originBounds.minY, width: originBounds.width + dx, height: originBounds.height + dy)
            case .top: newRect = CGRect(x: originBounds.minX, y: originBounds.minY + dy, width: originBounds.width, height: originBounds.height - dy)
            case .bottom: newRect = CGRect(x: originBounds.minX, y: originBounds.minY, width: originBounds.width, height: originBounds.height + dy)
            case .left: newRect = CGRect(x: originBounds.minX + dx, y: originBounds.minY, width: originBounds.width - dx, height: originBounds.height)
            case .right: newRect = CGRect(x: originBounds.minX, y: originBounds.minY, width: originBounds.width + dx, height: originBounds.height)
            }
            let standardized = newRect.standardized
            if standardized.width >= 4, standardized.height >= 4 {
                if !adjustmentUndoRecorded {
                    onAction(.beginAdjustment)
                    adjustmentUndoRecorded = true
                }
                onAction(.adjustRegion(standardized))
            }
        }

        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        hideMagnifier()
        defer {
            adjustOriginBounds = nil
            adjustmentUndoRecorded = false
        }
        guard let start = dragStart, draggingHandle == nil else {
            dragStart = nil
            dragCurrent = nil
            draggingHandle = nil
            needsDisplay = true
            return
        }
        let rect = normalizedRect(from: start, to: globalPoint(for: event))
        let pendingCandidate = pendingClickCandidate
        dragStart = nil
        dragCurrent = nil
        draggingHandle = nil
        pendingClickCandidate = nil
        needsDisplay = true
        // Commit as a drag only when both dimensions are non-zero: the reducer
        // rejects zero-area rects, and dispatching one would surface a selection
        // error instead of falling through to the click path.
        if (rect.width >= 3 || rect.height >= 3), rect.width > 0, rect.height > 0 {
            onAction(.manualDrag(rect))
        } else if let pendingCandidate {
            onAction(.click(pendingCandidate, additive: false))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard dragStart == nil, draggingHandle == nil else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }
        if event.hasPreciseScrollingDeltas {
            hierarchyScrollAccumulator += delta
            guard abs(hierarchyScrollAccumulator) >= 10 else { return }
            hierarchyScrollAccumulator = 0
        } else {
            hierarchyScrollAccumulator = 0
        }
        onAction(.cycleCandidate(delta < 0 ? 1 : -1))
    }

    // MARK: - Keyboard Events

    /// AppKit routes ESC here as the standard cancel action. Handling it in addition
    /// to `keyDown` means cancellation still works when ESC arrives through the
    /// responder chain rather than as a raw key event.
    override func cancelOperation(_ sender: Any?) {
        hideMagnifier()
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            hideMagnifier()
            onCancel()
        case 51, 117:
            onAction(.deleteLast)
        case 6 where event.modifierFlags.contains(.command):
            // Z key
            onAction(.undo)
        case 36, 76:
            // Enter/Return
            hideMagnifier()
            onAction(.confirm)
        case 123: // Left arrow
            handleArrowKey(dx: -1, dy: 0, event: event)
        case 124: // Right arrow
            handleArrowKey(dx: 1, dy: 0, event: event)
        case 125: // Down arrow
            handleArrowKey(dx: 0, dy: -1, event: event)
        case 126: // Up arrow
            handleArrowKey(dx: 0, dy: 1, event: event)
        default:
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let isShiftDown = event.modifierFlags.contains(.shift)
        if shiftPressed,
           !isShiftDown,
           state.captureMode == .staticCapture,
           state.captureBounds != nil {
            hideMagnifier()
            onAction(.confirm)
        }
        shiftPressed = isShiftDown
        needsDisplay = true
    }

    private func handleArrowKey(dx: CGFloat, dy: CGFloat, event: NSEvent) {
        guard let bounds = state.captureBounds else { return }
        let shift = event.modifierFlags.contains(.shift)
        let ctrl = event.modifierFlags.contains(.control)

        if shift {
            return
        } else if ctrl {
            // Expand: move the opposite edge outward. Right/Up grow the rect in
            // AppKit's coordinate system (y increases upward).
            var newRect = bounds
            if dx < 0 { newRect = CGRect(x: bounds.minX + dx, y: bounds.minY, width: bounds.width - dx, height: bounds.height) }
            if dx > 0 { newRect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width + dx, height: bounds.height) }
            if dy < 0 { newRect = CGRect(x: bounds.minX, y: bounds.minY + dy, width: bounds.width, height: bounds.height - dy) }
            if dy > 0 { newRect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height + dy) }
            let std = newRect.standardized
            if std.width >= 4, std.height >= 4 {
                onAction(.beginAdjustment)
                onAction(.adjustRegion(std))
            }
        } else {
            // Move whole selection
            let newRect = bounds.offsetBy(dx: dx, dy: dy)
            onAction(.adjustRegion(newRect))
        }
    }

    // MARK: - Utilities

    private func globalPoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: displayFrame.minX + local.x, y: displayFrame.minY + local.y)
    }

    private func localPoint(for event: NSEvent) -> CGPoint? {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return nil }
        return local
    }

    private func localRect(for globalRect: CGRect) -> CGRect {
        CGRect(
            x: globalRect.minX - displayFrame.minX,
            y: globalRect.minY - displayFrame.minY,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    private func normalizedRect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
    }

    private var staticCaptureButtonRect: CGRect {
        CGRect(x: bounds.midX - 43, y: 18, width: 40, height: 34)
    }

    private var scrollCaptureButtonRect: CGRect {
        CGRect(x: bounds.midX + 3, y: 18, width: 40, height: 34)
    }
}
