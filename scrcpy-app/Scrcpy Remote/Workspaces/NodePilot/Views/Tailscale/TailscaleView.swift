import SwiftUI

/// Compatibility wrapper redirecting any NodePilot reference to the shared
/// OmniDesk Unified Tailscale Center.
struct TailscaleView: View {
    var body: some View {
        UnifiedTailscaleView()
    }
}
