import CoreFoundation
import NetworkExtension

// The system launches this executable only after verifying and activating the
// signed system-extension bundle. Running the binary is not an activation API.
NEProvider.startSystemExtensionMode()
CFRunLoopRun()
