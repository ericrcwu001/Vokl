# Vokl

<p align="center">
  <img src="docs/vokl-icon.png" width="180" alt="Vokl app icon" />
</p>

> Vokl began as a fork of [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper) by Starmel. OpenSuperWhisper provided the local recording and transcription foundation that made this project possible. Vokl retains its Git history and MIT license, and I’m grateful for the original work.

Vokl is my take on Mac dictation: speak naturally, see the words form while you talk, and let the Mac clean up the rough edges before the text lands in whatever app you are using.

It is local-first, built for my own daily workflow, and intentionally stays out of the way until I press a shortcut.

## What Vokl adds

### Live words, not a waiting spinner

Vokl shows a rolling transcript inside the recording pill while you speak. Both Whisper and Parakeet can provide live feedback, while the final result still comes from a full pass over the saved recording for accuracy.

### On-device editing that understands dictation

On supported Macs, Vokl uses Apple’s on-device Foundation Models to turn rough speech into usable text. There is no API key and no cloud LLM.

Three profiles cover different kinds of writing:

- **General** cleans up everyday dictation, false starts, repetitions, filler, grammar, and punctuation.
- **Prompt** prepares speech for an AI prompt without inventing requirements or dropping qualifiers.
- **Creative Prose** makes a lighter pass that protects voice, cadence, dialogue, fragments, and intentional repetition.

Long recordings are edited in coherent chunks instead of being rejected just because they are long.

### Guardrails without the blunt fallback

LLM cleanup is useful only if it keeps what you meant. Vokl checks edits against the original transcript and protects meaning-bearing details such as:

- names, numbers, dates, URLs, paths, email addresses, and code;
- negations, uncertainty, quoted text, and explicit constraints;
- question versus command intent and the order of events.

When one part of an edit goes too far, Vokl can restore that part instead of throwing away the entire cleanup with a generic “too many source words removed” result. If the editor is unavailable or the result cannot be made safe, the original cleaned transcript still goes through.

### A shortcut for each writing mode

Assign separate global shortcuts to General, Prompt, and Creative Prose. A profile shortcut applies that mode to one recording without making you open Settings or change your default. The regular shortcut continues to follow your saved profile.

### Voice-reactive feedback

Recording brings up a subtle perimeter glow that responds to microphone level, plus a compact pill showing the live transcript, elapsed time, active profile, and current stage: connecting, recording, transcribing, or editing. The overlay follows you across spaces and full-screen apps without taking keyboard focus.

### One coordinated record-to-paste path

Recordings started from the app and from global shortcuts now share the same lifecycle, live preview, cancellation behavior, transcription pipeline, semantic editing, history update, and paste delivery. The result is less hidden state and clearer feedback when something is still processing or has fallen back safely.

### History you can trust and inspect

Vokl keeps the settings and processing outcome associated with each recording. You can inspect semantic-editing details, distinguish a full edit from a safe fallback, and regenerate a recording with either its original settings or your current ones. Cancellation, history updates, and delivery back to the target app are coordinated so stale work does not overwrite a newer result.

## The OpenSuperWhisper foundation

Vokl continues to build on the original project’s core capabilities:

- local transcription with [Whisper.cpp](https://github.com/ggerganov/whisper.cpp) and [FluidAudio Parakeet](https://github.com/FluidInference/FluidAudio);
- downloadable models and multiple transcription languages;
- global toggle and hold-to-record shortcuts;
- microphone selection, including external, Bluetooth, and Continuity devices;
- audio-file transcription, a processing queue, and recording history;
- optional Asian-language autocorrection through [Autocorrect](https://github.com/huacnlee/autocorrect).

## Requirements

- Apple Silicon Mac
- macOS 14 Sonoma or later
- Microphone permission to record
- Accessibility permission to paste into the focused app

On-device semantic editing requires macOS 26 and Apple Intelligence. Prompt and Creative Prose editing currently support English. Local transcription works without Apple Intelligence.

## Privacy

Transcription runs on your Mac with models you download. Semantic editing uses Apple’s on-device model. Vokl does not need an account, an API key, or a hosted transcription service.

Recordings, transcripts, and editing diagnostics stay in Vokl’s local Application Support directory. Network access is used to download transcription models and development dependencies.

## Build it

You will need Xcode plus CMake, OpenMP, and Rust:

```sh
brew install cmake libomp rust
git clone --recurse-submodules https://github.com/ericrcwu001/Vokl.git
cd Vokl
./run.sh build
```

The Debug app is created at `build/Build/Products/Debug/Vokl.app`. Distribution signing and notarization require your own Apple Developer identity, team, and notary profile.

To run the tests:

```sh
xcodebuild test \
  -project Vokl.xcodeproj \
  -scheme Vokl \
  -destination 'platform=macOS,arch=arm64'
```

## Project documentation

- [Changelog](CHANGELOG.md) for release-by-release product and engineering updates.
- [Semantic-editing release evidence](docs/semantic-editing-release-evidence.md) for fixture governance, privacy rules, and release-gate details.

## Status

Vokl is a personal fork shaped around how I actually dictate on a Mac. I’m keeping it public because the live feedback and on-device editing may be useful to other people too, but it will continue to move with that workflow.

Issues and pull requests are welcome. Please do not attach private recordings to bug reports.

## License

Vokl is available under the [MIT License](LICENSE). Copyright attribution for both OpenSuperWhisper and Vokl contributors is preserved in the license file.
