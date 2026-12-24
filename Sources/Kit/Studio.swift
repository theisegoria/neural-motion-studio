public enum Studio {
    public static let name = "Neural Motion Studio"
    public static let identifier = "io.github.theisegoria.neuralmotionstudio"
    public static let cli = "neural-motion"
    /// The only typed version. A test compares it with project.yml, and release.sh with the built app.
    public static let version = "0.1.0"
    public static let projectExtension = "nmotionproject"
    public static let sample = "Switchback"
    public static let accent: UInt32 = 0xF59E0B
    public static let symbol = "figure.run"
    /// Shared by the initial view, Fit and the offscreen sample.
    public static let yaw = -0.47
    public static let pitch = 0.20
}
