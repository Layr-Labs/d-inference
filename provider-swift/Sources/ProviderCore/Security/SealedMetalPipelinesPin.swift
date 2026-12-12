extension SealedMetalPipelines {
    /// The SHA-256 of the release bundle's sealed pipeline manifest. The
    /// release lane builds the archives before the provider, then stamps this
    /// value (`.github/actions/provider-release-build`), so the code signature
    /// of the executable covers it. The manifest holds the SHA-256 of each
    /// archive and of the kernel pack. Empty in other builds: they load no
    /// archive in release network serving.
    public static let pinnedManifestSHA256 = ""
}
