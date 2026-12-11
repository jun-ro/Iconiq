import Foundation

/// One downloadable model. Feature modules provide these, and `ModelManager` in Core combines them into
/// `ModelManaging`, so no feature module needs to know about another.
public protocol ModelInstalling: Sendable {
    var model: ModelID { get }
    var approximateBytes: Int64? { get }
    /// A reason this device cannot use the model, or `nil` if it can.
    func unavailableReason() async -> String?
    func isInstalled() async -> Bool
    /// Returns when the model is verified and ready to load. Honours task cancellation and leaves no
    /// half-installed model behind. `progress` is 0...1.
    func install(allowCellular: Bool, progress: @escaping @Sendable (Double) -> Void) async throws
    func remove() async throws
}
