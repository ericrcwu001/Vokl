# Vokl

Vokl is a privacy-focused macOS menu bar app for fast, system-wide dictation. It records from the microphone, transcribes on your Mac, optionally cleans up dictated speech with Apple’s on-device language model, and inserts the result into the focused app.

<p align="center">
  <img src="docs/image.png" width="400" alt="Vokl settings" />
  <img src="docs/image_indicator.png" width="400" alt="Vokl recording indicator" />
</p>

## Features

- Local transcription with [Whisper.cpp](https://github.com/ggerganov/whisper.cpp) or [FluidAudio Parakeet](https://github.com/FluidInference/FluidAudio)
- Menu bar controls and a compact recording indicator
- Global toggle or hold-to-record shortcuts, including profile-specific shortcuts
- General, Prompt, and Creative Prose semantic-editing profiles
- Meaning-preserving validation that restores names, numbers, negations, uncertainty, and other protected text without blocking ordinary cleanup
- Automatic fallback to the unedited or deterministically cleaned transcript when semantic editing is unavailable or rejected
- Microphone selection for built-in, external, Bluetooth, and Continuity microphones
- Audio-file drag and drop, queued transcription, recording history, and model downloads
- Multiple transcription languages and optional Asian-language autocorrection

## Requirements

- macOS 14 Sonoma or later
- Apple Silicon Mac
- Microphone permission for dictation
- Accessibility permission to insert text into other apps
- macOS 26 with Apple Intelligence enabled for on-device semantic editing

Specialized Prompt and Creative Prose editing currently support English. Transcription itself does not require Apple Intelligence.

## Privacy

Audio transcription and semantic editing run locally after the selected models have been downloaded. Vokl does not require an API key or send recordings to a hosted transcription service. Network access is used when downloading transcription models and dependencies.

Recordings and their diagnostic metadata are stored locally in Vokl’s Application Support directory and can be managed from the app.

## Getting started

1. Launch Vokl and grant Microphone and Accessibility access when prompted.
2. Open **Settings → Models** and download a Whisper or Parakeet model.
3. Choose a language, microphone, and global shortcut.
4. Use the shortcut to start and stop recording. Vokl transcribes the audio and inserts the result into the focused app.
5. On supported Macs, enable **On-device Semantic Editing** from the menu bar and select an editing profile.

## Build from source

Install Xcode and the command-line dependencies:

```sh
brew install cmake libomp rust
git clone --recurse-submodules https://github.com/ericrcwu001/Vokl.git
cd Vokl
./run.sh build
```

The Debug app is written to `build/Build/Products/Debug/Vokl.app`. You can also open `Vokl.xcodeproj` in Xcode. The project’s distribution signing and notarization scripts require your own Apple Developer identity, team, and notary profile.

Run the test suite with:

```sh
xcodebuild test \
  -project Vokl.xcodeproj \
  -scheme Vokl \
  -destination 'platform=macOS,arch=arm64'
```

## Project lineage

Vokl is based on [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper) and retains its Git history and MIT license. It also includes the Whisper.cpp and Asian Autocorrect projects as Git submodules under their respective licenses.

## Contributing

Bug reports and pull requests are welcome. For bugs, include your macOS version, Mac model, selected transcription engine, and relevant logs without attaching private recordings.

## License

Vokl is available under the [MIT License](LICENSE).
