import SwiftUI

// The one sanctioned platform seam in LChatCore (the NetNewsWire RSImage
// trick, anticipated in docs/native-chat.md): a decoded image is NSImage on
// the Mac and UIImage everywhere else, so image-handling code stays shared
// without the core growing real AppKit/UIKit dependencies.
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
public typealias PlatformImage = NSImage
public typealias PlatformFont = NSFont
#else
import UIKit
public typealias PlatformImage = UIImage
public typealias PlatformFont = UIFont
#endif

public extension Image {
    init(platform image: PlatformImage) {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        self.init(nsImage: image)
        #else
        self.init(uiImage: image)
        #endif
    }
}
