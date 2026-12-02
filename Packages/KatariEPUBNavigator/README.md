# Katari EPUB navigator

This package builds Katari’s iOS EPUB renderer from Readium Swift Toolkit 3.11.1, revision `9a8c094b72245fd27043c9d298005e5c78b32a01`. The EPUB navigator, its shared navigation helpers, compiled reader scripts, stylesheets, fonts and localized resources come from that revision. The support target contains the Readium helper extensions used by the navigator. The app resolves ReadiumShared and ReadiumStreamer from the same upstream release. [Upstream source](https://github.com/readium/swift-toolkit/tree/9a8c094b72245fd27043c9d298005e5c78b32a01)

Katari keeps one detached reflowable web view per open publication so a distant chapter can load in an existing WebContent process. The navigator releases its spare when the app resigns active, the scripting delegate changes, or UIKit reports memory pressure. Fixed-layout spreads use their original rendering path.

When updating Readium, compare this target with the EPUB and shared navigator sources under `Sources/Navigator` and its utilities under `Sources/Internal/Extensions`. Keep the root license and the individual font notices with their sources. [Readium license](LICENSE)
