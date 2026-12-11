/// Microphone capture, audio session, speech engines, diarization, voice
/// matching and model downloads. See `docs/ARCHITECTURE.md`.
///
/// Reality check: real speech recognition, diarization and voice matching
/// have **not** been run on a device in CI — there is no model or
/// microphone in the test runner. The pure logic (audio conversion,
/// sample counting across pauses, Nemotron rollover/settling, speaker
/// frame rebasing after drops, Apple result accumulation, installer
/// verification/self-test bookkeeping and error mapping) is unit-tested.
public enum IconiqSpeech {}
