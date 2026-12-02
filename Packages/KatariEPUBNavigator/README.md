# Katari EPUB navigator

This package builds Katari’s iOS EPUB renderer from Readium Swift Toolkit 3.11.1, revision `9a8c094b72245fd27043c9d298005e5c78b32a01`. The EPUB navigator, its shared navigation helpers, compiled reader scripts, stylesheets, fonts and localized resources come from that revision. The support target contains the Readium helper extensions used by the navigator. The app resolves ReadiumShared and ReadiumStreamer from the same upstream release. [Upstream source](https://github.com/readium/swift-toolkit/tree/9a8c094b72245fd27043c9d298005e5c78b32a01)

When updating Readium, compare this target with the EPUB and shared navigator sources under `Sources/Navigator` and its utilities under `Sources/Internal/Extensions`. Keep the root license and the individual font notices with their sources. [Readium license](LICENSE)
