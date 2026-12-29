import AppKit

/// 每张可见图仅用一个短时重绘时钟。柱子共用同一时间轴，零值、缺失值、选中列和热区不插值。
final class GLMPlotReveal {
    private weak var canvas: NSView?
    private var timer: Timer?
    private(set) var progress: CGFloat = 1
    private(set) var startedAt: TimeInterval?

    func start(in view: NSView, delay: TimeInterval = 0, continuing epoch: TimeInterval? = nil) {
        finish()
        guard GLMFlowMotion.allowed(view), !view.visibleRect.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let start = epoch ?? now + delay
        guard now - start < GLMFlowMotion.glint else { return }
        canvas = view
        startedAt = start
        progress = max(0, (now - start) / GLMFlowMotion.glint)
        view.needsDisplay = true
        let frames = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard let canvas = self.canvas, GLMFlowMotion.allowed(canvas), !canvas.visibleRect.isEmpty else {
                self.finish()
                return
            }
            let t = (ProcessInfo.processInfo.systemUptime - start) / GLMFlowMotion.glint
            if t >= 1 { self.finish() }
            else if t > 0 { self.progress = t; canvas.needsDisplay = true }
        }
        frames.fireDate = Date().addingTimeInterval(max(0, start - now))
        timer = frames
        RunLoop.main.add(frames, forMode: .common)
    }

    func fraction(column: Int, count: Int) -> CGFloat {
        let offset = CGFloat(column) / CGFloat(max(1, count - 1)) * 0.42
        let t = min(1, max(0, (progress - offset) / 0.58))
        return 1 - 0.87 * pow(1 - t, 3)
    }

    func finish() {
        timer?.invalidate()
        timer = nil
        startedAt = nil
        progress = 1
        canvas?.needsDisplay = true
        canvas = nil
    }

    deinit { timer?.invalidate() }
}
