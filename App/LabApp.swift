import SwiftUI

/// Iconiq Lab: a throwaway diagnostic app (branch `agent/speech-lab`, never
/// merged). It exists to answer one question on a real iPhone 14 Pro
/// (A16, 6 GB, iOS 26): which on-device FluidAudio speech model runs, and
/// how well? Bundle id differs from the real app so both install side by side.
@main
struct LabApp: App {
    var body: some Scene {
        WindowGroup {
            LabView()
        }
    }
}
