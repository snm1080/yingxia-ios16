# libass for the local iOS edition

Recipe: `Scripts/build-ios-libass.sh`. Output: `build/LibASS/LibASS.xcframework`, linked by `Vendor/LibASS/LibASS.xcframework`. Only arm64 iOS, minimum 16.2, Xcode 16.1 / SDK 18.1. There are no simulator, macOS or tvOS slices. It uses CoreText system fonts and explicit Matroska/script font attachments, complex HarfBuzz shaping and FriBidi bidi processing.

The fixed dependencies, Git commits, source-tree archive SHA-256 values and license hashes are in `dependencies.json`. Git commit verification happens before every uncached build. The source URLs are public project repositories. FreeType uses its FTL license alternative. The complete selected licenses are beside this file and included in `App/Resources/LibASS-Licenses.txt` for the application bundle. FriBidi is LGPL-2.1-or-later; dependency source URLs and exact revisions are retained for corresponding-source/relinking review when distributing binaries.

The renderer/recipe was adapted from Yingxia upstream source snapshot `3c98e694974628e2bb620b259bbe9a336ad8d04b`, specifically `TVSubtitles.c` and `build-apple-libass.sh`. Changes include iOS16.2-only compilation, disabled HVF (SDK18.1 cannot link libhvf), bounded per-renderer caches, bounded input/attachment sizes and cropping the output to the visible frame.

Required system links: CoreText, CoreGraphics, CoreFoundation, libc++, libiconv. FreeType still compiles an internal `hvf_driver_class` stub when HVF is disabled; this does not reference or link Apple's unavailable libhvf API.
