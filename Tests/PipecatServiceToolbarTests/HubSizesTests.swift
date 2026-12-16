import Foundation
import Testing

@testable import PipecatToolbarCore

/// The download-size estimate follows `ServiceCatalog.snapshots(for:)`, which
/// `python_tests/test_macos_catalog_drift.py` keeps equal to the Python `prefetch_specs`.
@Suite struct HubSizesTests {
    /// `fnmatch` without FNM_PATHNAME, like `snapshot_download(allow_patterns=)`.
    @Test func patternsMatchLikeHuggingFace() {
        let mlx = HubSnapshot.Files.mlxAudioDefault
        #expect(mlx.includes("config.json"))
        #expect(mlx.includes("speech_tokenizer/model.safetensors"))  // `*` crosses `/`
        #expect(!mlx.includes("model.gguf"))
        #expect(!mlx.includes("README.md"))
        let voices = HubSnapshot.Files.patterns(["embeddings/*.safetensors"])
        #expect(voices.includes("embeddings/alba.safetensors"))
        #expect(!voices.includes("model.safetensors"))
    }

    @Test func allButDocsIsTheHelperFilter() {
        let files = HubSnapshot.Files.allButDocs
        #expect(files.includes("weights.npz"))
        #expect(files.includes("sub/.hidden"))  // only a top-level dot path is skipped
        #expect(!files.includes(".gitattributes"))
        #expect(!files.includes("README.MD"))
        #expect(!files.includes(".cache/x"))
    }

    @Test func sizeSumsOnlyIncludedFilesPreferringLFS() throws {
        let tree: [[String: Any]] = [
            ["type": "file", "path": "model.safetensors", "size": 134, "lfs": ["size": 1_000]],
            ["type": "file", "path": "config.json", "size": 20],
            ["type": "file", "path": "model.gguf", "size": 5_000],
            ["type": "directory", "path": "sub", "size": 0],
        ]
        let data = try JSONSerialization.data(withJSONObject: tree)
        #expect(HubSizes.size(fromTreeJSON: data, files: .mlxAudioDefault) == 1_020)
        #expect(HubSizes.size(fromTreeJSON: data, files: .allButDocs) == 6_020)
    }

    /// A Phonon repo with no `phononRevisions` entry would be sized at `main`, not the server's pin.
    @Test func everyPhononRepoHasAPinnedRevision() {
        let phonon = Service.phonon.variants
        #expect(phonon.count > 1)
        for service in phonon {
            let revision = ServiceCatalog.snapshots(for: service).first?.revision
            #expect(revision?.count == 40, "\(service) is sized at main")
        }
    }

    /// The pinned revision is what gets sized, not `main`.
    @Test func treeURLUsesThePin() {
        let phonon = ServiceCatalog.snapshots(for: .phononQ8)
        #expect(phonon.count == 1)
        // The table is the one place the pin lives; the server-side value is checked by
        // python_tests/test_macos_catalog_drift.py, so this test does not restate it.
        let pin = ServiceCatalog.phononRevisions["gradium/phonon-31m-en"]
        #expect(pin?.count == 40 && phonon[0].revision == pin)
        #expect(pin.map { HubSizes.treeURL(phonon[0])?.absoluteString.contains("/tree/\($0)?") == true } == true)
        // Each gated small Phonon is sized at its own repo and pin, not the 31M's.
        let small: [(Service, String)] = [
            (.phonon6_8M, "gradium/phonon-6.8m-en"),
            (.phonon13_3M, "gradium/phonon-13.3m-en"),
            (.phonon4_5M, "gradium/phonon-4.5m-en-9voices"),
        ]
        for (service, repo) in small {
            let snapshots = ServiceCatalog.snapshots(for: service)
            let pin = ServiceCatalog.phononRevisions[repo]
            #expect(snapshots.map(\.repo) == [repo] && snapshots.first?.revision == pin, "\(service)")
            #expect(pin != nil && pin != phonon[0].revision, "\(service) shares the 31M's pin")
        }
        let kokoro = ServiceCatalog.snapshots(for: .kokoro)
        #expect(HubSizes.treeURL(kokoro[0])?.absoluteString.hasSuffix("/tree/main?recursive=true") == true)
        // STT runs the upstream `prefetch`, which pins its default models: those are sized at
        // the pin, any other STT model at `main`.
        for service in Service.allCases where service.kind == .stt {
            guard let repo = service.info.hubRepo else { continue }
            let tree = "/tree/\(ServiceCatalog.sttPinnedRevisions[repo] ?? "main")?recursive=true"
            #expect(HubSizes.treeURL(ServiceCatalog.snapshots(for: service)[0])?.absoluteString.hasSuffix(tree) == true, "\(service)")
        }
        #expect(
            HubSizes.treeURL(ServiceCatalog.snapshots(for: .whisper)[0])?.absoluteString.contains(
                "/tree/a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb?") == true)
    }

    @Test func everyServiceSizesItsModelRepoFirst() {
        for service in Service.allCases {
            let snapshots = ServiceCatalog.snapshots(for: service)
            guard let repo = service.info.hubRepo else {
                #expect(snapshots.isEmpty, "\(service)")
                continue
            }
            #expect(snapshots.first?.repo == repo, "\(service)")
            #expect(snapshots.first?.kind == .model, "\(service)")
        }
        #expect(ServiceCatalog.snapshots(for: .dia).map(\.kind) == [.model, .codec])
        #expect(ServiceCatalog.snapshots(for: .pocketTTS).last?.required == false)
        #expect(ServiceCatalog.snapshots(for: .whisperSmall).first?.files == .allButDocs)
    }
}
