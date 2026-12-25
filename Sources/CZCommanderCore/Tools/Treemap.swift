import Foundation

/// Rectangles whose areas are proportional to weights (squarified treemap, Bruls et al. 2000).
public enum Treemap {
    /// One rectangle per weight, in the same order; `weights` must be sorted, largest first.
    /// Weights of zero or less get an empty rectangle.
    public static func layout(_ weights: [Double], in bounds: CGRect) -> [CGRect] {
        var result = [CGRect](repeating: .zero, count: weights.count)
        let count = weights.firstIndex { $0 <= 0 } ?? weights.count
        let total = weights[..<count].reduce(0, +)
        guard total > 0, bounds.width > 0, bounds.height > 0 else { return result }
        let scale = Double(bounds.width * bounds.height) / total
        var free = bounds
        var start = 0
        while start < count {
            // Fill the shorter side with as many items as make their shapes better.
            let side = Double(min(free.width, free.height))
            var end = start, sum = 0.0, worst = Double.infinity
            while end < count {
                let next = sum + weights[end] * scale
                let ratio = max(side * side * weights[start] * scale / (next * next), next * next / (side * side * weights[end] * scale))
                if ratio > worst { break }
                worst = ratio
                sum = next
                end += 1
            }
            let thickness = end == count ? Double(max(free.width, free.height)) : sum / side
            var offset = 0.0
            for i in start..<end {
                let length = weights[i] * scale / sum * side
                if free.width >= free.height {
                    result[i] = CGRect(x: free.minX, y: free.minY + offset, width: thickness, height: length)
                } else {
                    result[i] = CGRect(x: free.minX + offset, y: free.minY, width: length, height: thickness)
                }
                offset += length
            }
            if free.width >= free.height {
                free = CGRect(x: free.minX + thickness, y: free.minY, width: max(0, free.width - thickness), height: free.height)
            } else {
                free = CGRect(x: free.minX, y: free.minY + thickness, width: free.width, height: max(0, free.height - thickness))
            }
            start = end
        }
        return result
    }
}
