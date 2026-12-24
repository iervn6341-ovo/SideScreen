import Foundation
import CoreVideo

/// One retained result per encoder. A capture revision is required: IOSurface
/// addresses alone are not content identities because capture pools reuse them.
/// Access is serialized by VideoEncoder.sessionLock.
final class ProcessedFrameCache {
    private var revision: UUID?
    private var source: CVPixelBuffer?
    private var amount: Double = 0
    private var output: CVPixelBuffer?

    func process(_ source: CVPixelBuffer, revision: UUID?, amount: Double,
                 transform: (CVPixelBuffer) -> CVPixelBuffer?) -> CVPixelBuffer? {
        if let revision, self.revision == revision, self.source === source,
           self.amount == amount, let output {
            return output
        }
        clear()
        guard let result = transform(source) else { return nil }
        if let revision {
            self.revision = revision
            self.source = source
            self.amount = amount
            output = result
        }
        return result
    }

    func clear() {
        revision = nil
        source = nil
        output = nil
    }
}
