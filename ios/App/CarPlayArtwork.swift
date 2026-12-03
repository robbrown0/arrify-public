import UIKit

/// CarPlay uses its own display scale, independent of the connected phone.
@MainActor enum CarPlayArtwork {
    /// Each attempt is fenced before and after suspension. A stale account or
    /// replaced page must neither publish a late image nor fetch its fallback.
    static func load(path: String?, fallback: String?,
                     valid: @MainActor () async -> Bool,
                     fetch: @MainActor (String) async -> UIImage?) async -> UIImage? {
        var seen=Set<String>()
        for candidate in [path,fallback].compactMap({ $0 }) where !candidate.isEmpty {
            guard seen.insert(candidate).inserted else { continue }
            guard !Task.isCancelled, await valid(), !Task.isCancelled else { return nil }
            let image=await fetch(candidate)
            guard !Task.isCancelled, await valid(), !Task.isCancelled else { return nil }
            if let image { return image }
        }
        return nil
    }
    static func pixels(maximum: CGSize, scale: CGFloat) -> Int {
        guard maximum.width.isFinite, maximum.height.isFinite, scale.isFinite,
              maximum.width>0, maximum.height>0, scale>0 else { return 384 }
        return Int(min(768,max(64,ceil(max(maximum.width,maximum.height)*scale))))
    }
    static func fitted(_ image: UIImage, maximum: CGSize, scale: CGFloat) -> UIImage {
        guard image.size.width.isFinite, image.size.height.isFinite, image.size.width>0, image.size.height>0,
              maximum.width.isFinite, maximum.height.isFinite,
              maximum.width>0, maximum.height>0 else { return image }
        let displayScale=min(3,max(1,scale.isFinite ? scale:2))
        let limit=768/displayScale
        let ratio=min(min(maximum.width,limit)/image.size.width,min(maximum.height,limit)/image.size.height,1)
        let size=CGSize(width:image.size.width*ratio,height:image.size.height*ratio)
        let format=UIGraphicsImageRendererFormat(); format.scale=displayScale; format.opaque=false
        return UIGraphicsImageRenderer(size:size,format:format).image { _ in image.draw(in:CGRect(origin:.zero,size:size)) }.withRenderingMode(.alwaysOriginal)
    }
    static func placeholder(symbol: String, maximum: CGSize, scale: CGFloat) -> UIImage {
        let dimension=min(maximum.width,maximum.height)
        let side=dimension.isFinite ? min(128,max(32,dimension)):128
        let size=CGSize(width:side,height:side)
        let format=UIGraphicsImageRendererFormat(); format.scale=min(3,max(1,scale.isFinite ? scale:2)); format.opaque=true
        return UIGraphicsImageRenderer(size:size,format:format).image { context in
            UIColor(white:0.14,alpha:1).setFill(); context.fill(CGRect(origin:.zero,size:size))
            let configuration=UIImage.SymbolConfiguration(pointSize:side*0.38,weight:.medium)
            if let icon=UIImage(systemName:symbol,withConfiguration:configuration)?.withTintColor(.white,renderingMode:.alwaysOriginal) {
                icon.draw(in:CGRect(x:(side-icon.size.width)/2,y:(side-icon.size.height)/2,width:icon.size.width,height:icon.size.height))
            }
        }.withRenderingMode(.alwaysOriginal)
    }
}
