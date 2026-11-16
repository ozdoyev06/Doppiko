# Third-party components

Doppiko's application, agent, native interface, audio coordinator, launcher and
wake worker are written in Rust. Apple system frameworks remain provided by macOS.

The offline wake worker statically links whisper.cpp 1.8.3 (MIT), pinned to commit
`2eeeba56e9edd762b4b38467bab96c2517163158`. Its third-party C/C++ CPU library is
built without Metal or CoreML. Its source archive, ABI header and cached libraries
are checksum verified by `build.rs`.

Rust dependency versions are fixed by `Cargo.lock`. Their package names, versions,
declared licences and upstream repositories are listed in
`Resources/ThirdParty/crates.json`; supplied licence and notice texts are retained
beside that manifest. The same notices are distributed in the macOS app bundle.
Platform-specific crates in the lock file need not be linked into a macOS build.

No RTK commercial engine, LLMLingua runtime, Codex executable or OpenClaw runtime
is embedded. Durable checkpoints, paired tool results, bounded prompt projection
and local summaries are Doppiko implementations. Research references are recorded
in `migration/agent-research.md`.
