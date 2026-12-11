# Benchmark

## Apple M4 model comparison (2026-12-11)

| Model | EN WER | PL WER | Mean latency | Real-time speed | Download | Weights license |
|---|---:|---:|---:|---:|---:|---|
| Parakeet TDT 0.6B v3 | 2.50% | 5.97% | 84 ms | 104.7× | 483.1 MB | CC BY 4.0 |
| **Parakeet Ultra (default)** | **2.40%** | **4.78%** | **87 ms** | **101.0×** | 632.2 MB | CC BY 4.0 |
| Cohere Transcribe 2.0 Nano (optional) | 2.50% | 4.40% | 305 ms | 28.8× | 529.8 MB | Apache 2.0 |
| Cohere Transcribe 2.0 Full (optional) | 2.10% | 2.17% | 1.806 s | 4.9× | 4.26 GB | Apache 2.0 |

The standalone FluidAudio run used a Mac mini (Mac16,10, Apple M4, 16 GiB,
macOS 26.7.3) with revision
[`21da845be254c736aa7f02e68e0b5e129f8deb6f`](https://github.com/FluidInference/FluidAudio/tree/21da845be254c736aa7f02e68e0b5e129f8deb6f).
This revision includes the Cohere Neural Engine re-export and output-lifetime
fixes from [#1243](https://github.com/FluidInference/FluidAudio/pull/1243) and
[#1247](https://github.com/FluidInference/FluidAudio/pull/1247).

The sample includes the 50 English LibriSpeech test-clean clips documented
below and 100 Polish [FLEURS](https://huggingface.co/datasets/google/fleurs/tree/70bb2e84b976b7e960aa89f1c648e09c59f894dd)
`pl_pl` clips (60 dev and 40 held-out utterances from the Plainsay manifests).
The reference totals are 1,002 English words and 1,842 Polish words. Both sets
contain read speech. The sample contains no deliberately code-switched clips.
Each of the four configurations transcribed all 150 clips.

Audio was converted to 16 kHz mono Float32 before each timed call. Mean latency
pools both languages and includes the first inference after model preparation.
Real-time speed (RTFx) is total audio duration divided by total transcription
time. Download size is the number of staged model bytes in decimal units
(4,255.1 MB for Cohere Full). The standalone run used default compute placement
and excluded Plainsay’s audio tuning, postprocessing, and UI. Inference used
automatic language detection with the Cohere v3 encoder and v4 decoder in
verbatim mode with word timestamps disabled. A separate Nano clean-mode run
had identical WER at 304 ms and 28.9×.

| Model | Polish WER change vs. v3 | 95% interval |
|---|---:|---:|
| Parakeet Ultra | −1.19 pp | [−2.40, −0.16] |
| Cohere Transcribe 2.0 Nano | −1.57 pp | [−2.87, −0.37] |
| Cohere Transcribe 2.0 Full | −3.80 pp | [−5.15, −2.57] |

Intervals use 10,000 paired utterance bootstrap resamples. They describe this
sample without adjustment for clustering by speaker or domain. The corresponding
English intervals all cross zero.

Ultra and v3 support 25 European languages. Both Cohere models support Arabic,
Chinese, Dutch, English, French, German, Greek, Italian, Japanese, Korean, Polish,
Portuguese, Spanish, and Vietnamese. Find model provenance and licenses in
[Third-party notices](THIRD_PARTY_NOTICES.md).

## Tuned Parakeet v3 comparison (2026-11-19)

This earlier Mac mini M4 run used 80 held-out FLEURS clips (40 Polish, 40 US
English, 1,614 reference words). Overall WER is the mean of the two language
rates. Latency spans in-memory audio to final text with a loaded model.

| Model | Overall WER | PL WER | EN WER | p90 latency | Download estimate |
|---|---:|---:|---:|---:|---:|
| Whisper Turbo | 5.88% | 5.72% | 6.04% | 1.08 s | ~632 MB |
| Parakeet v3 INT8 (tuned) | 5.68% | 5.20% | 6.15% | 0.21 s | ~475 MB |

The tuned preset uses 320 ms pre-roll, 40 ms post-roll, and up to 4× gain on
quiet clips. Run `eval/run_eval heldout` after the [eval setup](DATA.md).

## Results (2026-08-22)

| Engine | WER | Avg latency | Real-time factor | Utterances |
|---|---|---|---|---|
| Parakeet TDT 0.6B v3 | **2.50%** | 0.10s | 0.014 | 50/50 |
| Whisper large-v3-turbo | **2.89%** | 0.68s | 0.095 | 50/50 |

- **WER** (word error rate): substitutions + deletions + insertions, divided
  by the reference word count, after lowercasing and stripping punctuation
  from both sides (standard ASR-benchmark normalization — see Methodology).
- **Real-time factor**: transcription time ÷ audio duration. Below 1.0 means
  faster than real time; Parakeet here is about 73x faster than the audio
  itself, Whisper about 10.5x.
- Zero failed transcriptions on either engine across all 50 clips.

Full per-utterance results, including every reference and hypothesis
transcript: [`Benchmark/data/results-2026-08-22.json`](Benchmark/data/results-2026-08-22.json)
(SHA-256 `3ad04a01a28ce1b87c52af0782be0c8eb4609a3333d1997515dd48e13af9ca9a`).
The [2026-08-17 result](Benchmark/data/results-2026-08-17.json) remains
available as a historical run rather than being silently replaced.

## Dataset for the August 2026 run

[LibriSpeech](https://www.openslr.org/12/) `test-clean`, from OpenSLR,
licensed CC BY 4.0 (Panayotov et al., 2015). Downloaded fresh from
`openslr.org/resources/12/test-clean.tar.gz` and verified against the
published MD5 checksum (`32fa31d27d2e1cad72775fee3f4849a9`) before use.

`test-clean` contains 2,620 utterances across 40 speakers. This run uses a
**50-utterance stratified sample**: 10 speakers spread evenly across the
sorted speaker list (every 4th), 5 utterances spread evenly across each
speaker's first chapter. This is disclosed as a sample, not the full set —
1,002 reference words total, small enough to review by hand (every
reference and hypothesis is in the results JSON), large enough to span 10
different voices and reading styles.

The 50 FLAC clips and their reference transcripts are committed in
[`Benchmark/data/`](Benchmark/data/) so the benchmark runs standalone,
without re-downloading the full 346 MB archive.

## Methodology for the August 2026 run

- **Audio**: loaded via `AVAudioFile` + `AVAudioConverter`, resampled to
  16 kHz mono Float32 — the same sample format `AudioRecorder` produces. The
  benchmark does not exercise the live microphone, room acoustics, or capture
  path.
- **Engines**: `WhisperKitEngine` and `ParakeetEngine` from `PlainsayCore`
  directly — the identical code the shipping app runs, not a reimplementation.
  No decoder prompt (empty vocabulary) for either. Dependencies were pinned to
  WhisperKit 1.1.0 (`1e2a163736dfa5a198e637ae44c114e1c6d5cc2d`)
  and FluidAudio 0.15.6
  (`4dbf4f9f9a5ff3a53ade848d7ba4e3df13db859b`).
- **Text normalization**: lowercase, strip all punctuation except
  apostrophes (so "don't" stays one word), collapse whitespace — applied to
  both the reference and the hypothesis before scoring. LibriSpeech
  references are bare uppercase words with no punctuation; Whisper's raw
  output includes capitalization and punctuation, so comparing without
  normalizing would count formatting as errors it isn't.
- **WER**: Levenshtein (edit-distance) alignment over word sequences —
  `(substitutions + deletions + insertions) / reference word count`.
- **Latency**: wall-clock time for `transcribe(samples:prompt:)` only after
  engine preparation. Audio decode, file I/O, model download, and model
  preparation are outside the timed region. There is deliberately no hidden,
  unmeasured transcription warm-up: the first timed clip is the first inference
  after `prepare()`, then the same model instance is reused for all 50 clips.
- **Hardware**: MacBook Air (`Mac16,12`), Apple M4 with a 10-core CPU, 16 GB
  memory, macOS 26.5.1 (build `25F80`).
- **Source state**: benchmark behavior and engine code at commit
  [`2bc1552b19a5ae4094bd81714461baf4ebaa7202`](https://github.com/conrader/plainsay/commit/2bc1552b19a5ae4094bd81714461baf4ebaa7202).

## Reproduce the August 2026 run

```sh
git checkout 2bc1552b19a5ae4094bd81714461baf4ebaa7202
swift build --product BenchmarkCLI
.build/debug/BenchmarkCLI Benchmark/data/librispeech-test-clean-manifest.json
```

Prints per-clip progress, then WER/latency/RTF per engine, and writes a full
`results.json` next to the manifest with every reference, hypothesis, and
per-clip timing.

The harness itself is [`Sources/BenchmarkCLI/main.swift`](Sources/BenchmarkCLI/main.swift) —
short enough to read end to end in a few minutes.

## Scope of the August 2026 run

- Not a claim about accuracy on Polish, or any language other than English —
  `test-clean` is English-only. Parakeet's multilingual coverage and
  Whisper's language breadth are separate, unmeasured claims.
- Not a claim about accuracy on real dictation audio (a person talking into
  a laptop mic, mid-sentence corrections, background noise) — LibriSpeech is
  clean, professionally-read audiobook narration. Real dictation WER will be
  higher for both engines.
- Not a comparison against any other app. See the honest, sourced comparison
  pages instead: [plainsay.app/vs/](https://plainsay.app/vs/wispr-flow/).
