import Foundation

struct LocalModelDescriptor: Identifiable, Equatable, Sendable {
    let id: String
    let provider: LocalTranscriptionProvider
    let displayName: String
    let sizeLabel: String
    let downloadURL: URL?
    let expectedSizeBytes: Int64
    let remoteModelID: String?

    var localFileName: String { downloadURL?.lastPathComponent ?? id }

    var expectedSHA256: String? {
        if provider == .parakeet { return "1495e91b59d7fc53ddca91f3431758ec99f8fa253fdb0e1e851be0f72b14b0f9" }
        guard provider == .whisper else { return nil }
        return [
            "tiny": "be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21",
            "base": "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe",
            "small": "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
            "medium": "6c14d5adee5f86394037b4e4e8b59f1673b6cee10e3cf0b11bbdbee79c156208",
            "large": "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2",
            "turbo": "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
        ][id]
    }

    var remoteRevision: String? {
        switch id {
        case "qwen3-asr-0.6b-mlx": "5eb144179a02acc5e5ba31e748d22b0cf3e303b0"
        case "qwen3-asr-1.7b-mlx": "7278e1e70fe206f11671096ffdd38061171dd6e5"
        default: nil
        }
    }
}

enum LocalModelCatalog {
    static func isSupported(provider: LocalTranscriptionProvider) -> Bool {
        #if arch(arm64)
        true
        #else
        provider != .qwen
        #endif
    }
    static let models: [LocalModelDescriptor] = [
        whisper("tiny", name: "Whisper Tiny", size: "75 MB", bytes: 78_000_000),
        whisper("base", name: "Whisper Base", size: "142 MB", bytes: 148_000_000),
        whisper("small", name: "Whisper Small", size: "466 MB", bytes: 488_000_000),
        whisper("medium", name: "Whisper Medium", size: "1.5 GB", bytes: 1_570_000_000),
        whisper("large", file: "ggml-large-v3.bin", name: "Whisper Large v3", size: "3 GB", bytes: 3_140_000_000),
        whisper("turbo", file: "ggml-large-v3-turbo.bin", name: "Whisper Large v3 Turbo", size: "1.6 GB", bytes: 1_670_000_000),
        LocalModelDescriptor(
            id: "parakeet-tdt-0.6b-v3",
            provider: .parakeet,
            displayName: "Parakeet TDT 0.6B",
            sizeLabel: "680 MB",
            downloadURL: URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2"),
            expectedSizeBytes: 500_000_000,
            remoteModelID: nil
        ),
        LocalModelDescriptor(
            id: "qwen3-asr-0.6b-mlx",
            provider: .qwen,
            displayName: "Qwen3-ASR 0.6B MLX",
            sizeLabel: "1.9 GB",
            downloadURL: nil,
            expectedSizeBytes: 1_880_619_678, // File total at the pinned Hub revision.
            remoteModelID: "Qwen/Qwen3-ASR-0.6B"
        ),
        LocalModelDescriptor(
            id: "qwen3-asr-1.7b-mlx",
            provider: .qwen,
            displayName: "Qwen3-ASR 1.7B MLX",
            sizeLabel: "4.7 GB",
            downloadURL: nil,
            expectedSizeBytes: 4_703_114_308, // Includes both pinned weight shards and tokenizer files.
            remoteModelID: "Qwen/Qwen3-ASR-1.7B"
        ),
    ]

    static func models(for provider: LocalTranscriptionProvider) -> [LocalModelDescriptor] {
        models.filter { $0.provider == provider }
    }

    static func descriptor(provider: LocalTranscriptionProvider, id: String) -> LocalModelDescriptor? {
        models.first { $0.provider == provider && $0.id == id }
    }

    private static func whisper(
        _ id: String,
        file: String? = nil,
        name: String,
        size: String,
        bytes: Int64
    ) -> LocalModelDescriptor {
        let filename = file ?? "ggml-\(id).bin"
        return LocalModelDescriptor(
            id: id,
            provider: .whisper,
            displayName: name,
            sizeLabel: size,
            downloadURL: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/\(filename)"),
            expectedSizeBytes: bytes,
            remoteModelID: nil
        )
    }
}
