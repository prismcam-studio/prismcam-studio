import Foundation
import CoreMediaIO

#if canImport(PrismCamVirtualCam)
import PrismCamVirtualCam
#endif

// CoreMediaIO System Extension Entry Point for PrismCam Studio Virtual Camera
let providerSource = PrismCamProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)

withExtendedLifetime(providerSource) {
    CFRunLoopRun()
}
