<p align="center"><img src="docs/assets/logo.svg" alt="Plainsay" width="96" height="96"></p>
<h1 align="center">Plainsay</h1>
<p align="center"><strong>Hold a key. Speak. Release. Get text at your cursor—or safely on the clipboard.</strong><br>
A native Mac dictation app in a 12 MB download, with Whisper and Parakeet running locally.<br>
Free, open-source alternative to Wispr Flow and Superwhisper — runs on your Mac.</p>
<p align="center">
  <a href="https://github.com/conrader/plainsay/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/conrader/plainsay?style=flat-square"></a>
  <a href="https://github.com/conrader/plainsay/releases"><img alt="GitHub release downloads" src="https://img.shields.io/github/downloads/conrader/plainsay/total?style=flat-square&label=GitHub%20downloads"></a>
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/github/license/conrader/plainsay?style=flat-square"></a>
  <a href="https://github.com/conrader/plainsay/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/conrader/plainsay?style=flat-square"></a>
  <img alt="macOS 14 or newer" src="https://img.shields.io/badge/macOS-14%2B-14161A?style=flat-square&logo=apple">
  <img alt="Apple silicon" src="https://img.shields.io/badge/Apple%20silicon-required-14161A?style=flat-square&logo=apple">
</p>
<p align="center"><code>brew install --cask conrader/plainsay/plainsay</code> · <a href="https://api.plainsay.app/releases/Plainsay-latest.dmg"><strong>Download the notarized DMG</strong></a></p>
<p align="center"><strong>12 MB native app · free Local mode · no account · usage statistics off by default</strong></p>
<p align="center"><a href="https://github.com/conrader/plainsay"><strong>⭐ Star Plainsay on GitHub</strong></a>, the simplest way to help other Mac users find it.</p>

<p align="center">
  <a href="https://api.plainsay.app/releases/Plainsay-latest.dmg"><img src="docs/assets/social-preview.png" alt="Hold a key, speak, and release to put locally transcribed text at your cursor with Plainsay" width="820"></a>
</p>

<p align="center">
  <a href="https://plainsay.app/">Website</a>
  · <a href="#install">Install</a>
  · <a href="BENCHMARK.md">Benchmark</a>
  · <a href="COMPATIBILITY.md">App compatibility</a>
  · <a href="https://plainsay.app/compare/">Compare Mac dictation apps</a>
</p>

<div align="center">

[![As seen on Open Source Alternatives](https://www.opensourcealternatives.to/badge-osa.svg)](https://www.opensourcealternatives.to)

</div>

Plainsay is free and MIT-licensed. With **Local transcription** and Polishing
off or running on your Mac, dictation audio is not uploaded, no account or
subscription is needed, and recognition works offline after the model download.
Automatic checks for signed updates are enabled by default and can be disabled
in Settings. Optional Plainsay Cloud provides hosted transcription and Polishing
for US$4 gross/month (VAT included); Cloud speech sends recorded
audio to the service and includes up to 900 transcription minutes in any rolling
30-day window. An active subscription also unlocks Auto-translate and automatic
email layout for new dictations from any transcription source. Those styles
work with built-in Plainsay Cloud Polishing and style-aware BYOK or compatible
local Polishing providers.

> **Requirements:** macOS 14 or newer and an Apple-silicon Mac. The app is
> signed and notarized. Recommended multilingual models are separate one-time
> downloads of approximately 475–632 MB; smaller English-only options start at
> about 150 MB.

## Voice Edit

### Correct the last dictation

After dictating, press **Control–Option–Command–R**, say **“change Tuesday to
Thursday”**, then press the shortcut again to stop. Plainsay shows a correction
preview without requiring you to select the previous text. Choose **Replace last
dictation** to apply it. **“Undo that”** previews a reversal of the last verified
change; undoing the initial dictation restores any text it originally replaced.
You can also open **Correct last dictation…** from the menu and type the request.

Simple change/replace and undo commands run locally, including for Cloud
subscribers. Polish commands such as **“zamień wtorek na czwartek”** and
**“cofnij to”** are supported too. Repeated matches require a more specific phrase.
Broader requests such as “make it shorter” use your configured Voice Edit provider
when you choose **Preview correction**. Spoken commands still use your selected
speech service, but bypass Polishing and are not pasted, saved in History, or
staged as recovery recordings. Escape cancels recording; the window also offers
Cancel during transcription.

Automatic replacement requires a verified original paste, the same app and field,
and an unchanged readable document. The destination expires after five minutes
without a correction and is kept only in memory. If it cannot be verified, use
**Copy correction** and replace the text manually. Undo never sends a generic
Command–Z to another app. Successful corrections update History's copyable text
while preserving its original raw transcript and retention settings.

### Edit selected text

Select text in another Mac app and press **Control–Option–Command–E**, or choose
**Voice Edit…** from the Plainsay menu. Say the change you want using your usual
dictation key in the request field, or type it, then choose **Preview edit**.
The comparison highlights removed and added text and flags possible changes to
names, numbers, and links. Review those details before copying or replacing.

Replacement checks that the original app, field, selection, and readable document
still match. If an app cannot expose or replace its selection through Accessibility,
paste the original into Voice Edit and copy the result back manually. The original
stays available in the window until you close it. These checks are best-effort;
they do not prove that every fact or intended meaning survived the edit.

Voice Edit uses the selected **Polishing provider**, independently of whether
automatic Polishing is enabled. It supports Gemini, Anthropic, OpenAI, OpenRouter,
and compatible custom endpoints, including configured local models. Preview sends
the original text and editing request to that provider. Dictating the request uses
your existing speech and Polishing settings. **Plainsay Cloud editing commands are
not supported yet**; a Cloud subscription alone does not enable Voice Edit.
The original is limited to 12,000 characters and the instruction to 2,000.
Voice Edit and correction commands are available starting in v0.2.34.

## Install

### Direct download

**[Download the latest notarized DMG](https://api.plainsay.app/releases/Plainsay-latest.dmg)**
and drag Plainsay to Applications. The stable link always points to the latest
release; the [release page](https://github.com/conrader/plainsay/releases/latest)
has checksums and release notes.

### Homebrew

```sh
brew install --cask conrader/plainsay/plainsay
```

Plainsay checks for signed updates automatically. You can also use **Check for
Updates…** from its menu-bar menu.

If Plainsay earns a place in your menu bar, **[star the repository](https://github.com/conrader/plainsay)**.
It is the simplest way to help more Mac users find the project.

## Why Plainsay?

- **Small, native Mac app.** The current notarized DMG is about 12 MB. Plainsay
  is written in Swift and stays out of the way in the menu bar.
- **Two genuinely local engines.** Choose Whisper through
  [WhisperKit](https://github.com/argmaxinc/WhisperKit) or multilingual NVIDIA
  Parakeet through [FluidAudio](https://github.com/FluidInference/FluidAudio).
- **Measured, not hand-waved.** The committed benchmark records every
  reference, hypothesis, and timing. On the benchmark machine and its disclosed
  50-clip English sample, prepared-model average latency was 0.10 s for Parakeet
  and 0.68 s for Whisper, with the first inference included.
- **Broad insertion support.** Plainsay uses the standard paste flow across
  many native apps, Electron apps, web views, and terminals, then attempts to
  restore the previous clipboard contents.
- **Safe fallback.** Polishing is optional and time-bounded. If it is disabled,
  offline, or fails, Plainsay continues with the raw transcript. If no safe
  paste target is found, the text stays on the clipboard.
- **It goes where you dictated it.** The window you were in when you started is
  remembered and brought back before the paste. If it cannot be — the app quit,
  focus will not return, or a different window of it is in front — Plainsay does
  not paste into whatever happens to be there. The text waits on the clipboard
  and the HUD says so.
- **Clear open-source boundary.** The Mac client code, benchmark harness, and
  release scripts are MIT-licensed and auditable; the committed LibriSpeech
  clips are CC BY 4.0. Plainsay Cloud is a separate optional hosted service.

## Verifying the models

Plainsay is signed and notarised, then downloads a Core ML speech model at first
run and executes it. Neither WhisperKit nor FluidAudio verifies a file it has
just fetched, so until v0.2.27 nothing did. Expected digests for every supported
model now ship inside the signed bundle. Before loading, Plainsay hashes the
pinned files that were actually downloaded and refuses any present file whose
contents differ. Repository paths absent because a library downloads only a
subset are reported, not treated as tampering.

[Nobody was checking the speech models](https://plainsay.app/verifying-models/)
— what the libraries actually guarantee, why verifying against a hash from the
same server proves nothing, and what the fix does and does not buy.

## How it compares

Side-by-side pages for the alternatives, written to be useful rather than
flattering — each one ends with the cases where the other app is the better buy.

**[All the main Mac dictation apps compared](https://plainsay.app/compare/)** —
price, what stays on your Mac, what needs an account.

| App | Speech processing | Free Mac usage | Paid option | License |
|---|---|---|---|---|
| **Plainsay** (12 MB DMG) | Local Whisper or Parakeet; optional Cloud | No word/minute quotas in Local mode (up to 10 min/recording), no account | Optional Cloud: US$4/mo or US$40/yr (VAT incl.) | MIT (Mac client) |
| [Wispr Flow](https://plainsay.app/vs/wispr-flow/) | Cloud transcription | 2,000 words/week on desktop (slows down at 2,000; blocked at 5,000 until weekly reset) | Pro: US$15/mo (US$12/mo annual) | Proprietary |
| [Superwhisper](https://plainsay.app/vs/superwhisper/) | Local models (Fast/Nano/Standard free); Pro adds cloud transcription via proxy | Free catalog models | Pro: US$8.49/mo, US$84.99/yr, or US$249.99 once | Proprietary |
| [VoiceInk](https://plainsay.app/vs/voiceink/) | Local models incl. Whisper & Parakeet; optional cloud providers | Build from source or 7-day trial of official build | Paid one-time license | GPL-3.0 |
| [MacWhisper](https://plainsay.app/vs/macwhisper/) | Local models and optional cloud; file transcription & system dictation (direct-download edition) | Free edition available | Pro: €64 one-time (direct download; App Store also offers subscriptions) | Proprietary |
| [Apple Dictation](https://plainsay.app/vs/macos-dictation/) | Keyboard settings indicate on-device vs. server processing for general text (excludes search boxes) | Included with macOS | — | Proprietary (macOS) |

*Comparison facts re-verified against vendor docs on 2026-12-06; each linked `/vs/` page cites official sources and notes where the other app fits better.*

One worth stating here: Plainsay dictates, and that is all it does. It has no
file import, so if you have recordings to transcribe rather than words to speak,
[MacWhisper](https://plainsay.app/vs/macwhisper/) is the tool for that job.

## What leaves your Mac?

| Configuration | Recorded audio | Transcript text | Account | Cost |
|---|---|---|---|---|
| Local transcription, Polishing off or running on your Mac | Stays on your Mac | Stays on your Mac | No | Free |
| Local transcription + hosted Polishing | Stays on your Mac | Sent to the provider you select | Depends on provider | Depends on provider |
| Plainsay Cloud | Sent to Plainsay Cloud | Returned by Cloud; sent onward if Cloud Polishing is enabled | Yes | US$4 gross/month, VAT included; 900 transcription minutes per rolling 30 days |
| Your own speech API | Sent directly to the provider you configure | Returned to Plainsay | Provider key | Provider pricing |
| [Private next dictation](#private-next-dictation) (on-device, no Polishing) | Stays on your Mac | Stays on your Mac; not saved by Plainsay | No | Free |

The hosted routes are explicit:

- **Your own provider:** audio, a language hint, and optional vocabulary prompt
  go directly to the speech endpoint you configure (Groq, deAPI, OpenAI, or a
  compatible custom service). Hosted Polishing sends transcript text,
  vocabulary terms, and any enabled translation-target or email-layout
  instructions directly to Google Gemini, Anthropic, OpenRouter, OpenAI, or the
  compatible endpoint you configure.
- **Plainsay Cloud:** encoded audio, clip duration, language, and an optional
  vocabulary prompt go to `api.plainsay.app`. Speech may be processed on a
  Plainsay-operated transcription node or forwarded to deAPI. If Cloud
  Polishing is enabled, transcript text and vocabulary terms are sent from
  Plainsay Cloud to OpenRouter, using its configured Gemini model. Enabled
  Auto-translate targets and email-layout instructions are sent with the
  cleanup request.
- **Optional Voice Filter:** filtering runs on the Mac, but it is best-effort.
  If the filter is unavailable or fails, a hosted speech mode receives the
  unfiltered recording.

Plainsay Cloud's application database stores account, authentication,
subscription, and usage records: an email address and/or Apple account
identifier, session records, Stripe customer/subscription identifiers and
status, plus each operation's timestamp, type, audio duration, estimated cost,
and Polishing token counts. It deliberately stores neither recorded audio nor
transcript text. Stripe receives the account email and handles checkout and
payment details; Apple handles Apple sign-in, and the configured email-delivery
service receives the address and sign-in message.

API proxy access logging is disabled. Minimal application event logs contain
only the method, matched route template, status, and elapsed time; they exclude
network addresses, headers, query strings, and request bodies. Website and
signed-update delivery can still produce ordinary web-server access records.

Local mode does not mean the app never uses the network: the selected model
must be downloaded once, and the default update check contacts
`api.plainsay.app` (it can be switched off). By default, History keeps up to
100 raw and final transcript records on this Mac for 30 days. You can choose 7, 30, 90, or 365 days, clear the
records, or stop saving them; turning History off deletes saved transcripts.
Audio is staged in an owner-only local folder while a dictation is processed
and removed after a successful or completed attempt. Interrupted recordings
can remain for recovery. On each launch, Plainsay removes ones older than 7
days and keeps no more than the newest 20; clearing History purges them too.
These files are excluded from backups.

### Optional anonymous usage statistics

**Share anonymous usage statistics** is off by default for new and existing
installations. You can enable it on the Ready screen during setup or in
**Settings → General → Privacy**. It helps the developers understand active
installs, version adoption, which features people use, and where dictation fails.

- Usage statistics are optional. We seek prior consent for storing and reading the counters on your Mac under [ePrivacy Article 5(3)](https://eur-lex.europa.eu/legal-content/EN/TXT/?uri=CELEX%3A02002L0058-20091219) and [Poland’s Electronic Communications Law, Article 399](https://eli.sejm.gov.pl/eli/DU/2024/1221/ogl/pol).
- An unchecked switch asks for a specific, informed choice. Consent is our basis for any personal data processed in receiving a report. [GDPR Articles 6(1)(a) and 7](https://eur-lex.europa.eu/eli/reg/2016/679/oj)
- The same switch withdraws consent and clears pending counters. Dictation is available either way. [GDPR Article 7(3)](https://eur-lex.europa.eu/eli/reg/2016/679/oj)

When enabled, Plainsay counts standard dictation attempts on your Mac.
It sends at most one HTTPS batch per UTC day to
`POST https://api.plainsay.app/v1/usage-statistics`, independent of update
checks. The batch can include up to seven closed days to cover time offline.
Turning sharing off cancels any in-flight upload, stops collection and clears
pending statistics. An upload already received is merged into totals.

Each reported day contributes one daily active install. Your Mac marks one
report per Monday–Sunday UTC week as a weekly active install. The figures
cover participating installations. Reinstalls or turning sharing off and on
can count an installation twice in a week. Expired or interrupted deliveries
can reduce counts. No account or install identifier is sent. The request
never contains text, audio, vocabulary, target app names or IDs, file paths,
or error messages. Private dictations and correction commands are excluded.
The network uses the IP address to deliver the request, and the usage
statistics route does not log or store it. The collector folds the report into
90-day totals and keeps no individual reports.

An example request body follows. The language codes are configured speech
hints (or `auto` when unavailable). Dictations, audio minutes, and mode totals
are ranges. Polishing can overlap any speech mode. Failures are capped at
100 per category per day.

```json
{
  "schema": 1,
  "days": [
    {
      "day": "2026-11-16",
      "weekly_active": true,
      "app_version": "0.2.39",
      "macos_version": "15.7",
      "dictations": "5-19",
      "audio_minutes": "1-<5",
      "modes": {"local": "5-19", "polishing": "1-4"},
      "languages": ["pl"],
      "failures": {"polishing": 1}
    }
  ]
}
```

See the [privacy policy](https://plainsay.app/privacy/#usage-statistics) and
[collector and reporting instructions](Server/UsageStatistics/README.md).

### Private next dictation

The menu bar item **Private next dictation** arms one dictation that uses only
the on-device model Plainsay has already loaded. It skips Polishing,
translation and email layout, and Plainsay writes nothing for it to History,
crash-recovery audio, debug audio or "Correct last dictation"; the paste log
line names no app. After one finished private dictation the app returns to
normal. It is available only when Speech is set to On-device and the model is
ready; otherwise it is refused and nothing is recorded. It never falls back to
Cloud or a remote provider.

What it does not cover: the app you paste into and anything it syncs; the
system clipboard (about 600 ms for a confirmed paste, longer if the paste is
unconfirmed or the text was left on the clipboard). Plainsay marks those
clipboard writes concealed and transient, but whether a clipboard manager
honours that is untested. macOS memory, swap and Accessibility, and unified-log
metadata (duration, character count, outcome) are also outside it. Model
downloads and update checks still use the network, and whether the speech
libraries make any network call while transcribing has not been checked
beyond Plainsay's own code, which makes none. A crash or quit before the
paste loses the dictation, because nothing is staged for recovery.

API keys and the Plainsay Cloud session token are stored in macOS Keychain.
Local mode is the default choice on a new installation; cloud use requires an
explicit choice.

## First dictation

1. Choose **On this Mac** for Local mode, then pick the recommended model for
   your languages. Choose a main language, then add any others you use. The
   main language is sent to providers and models that accept only one language
   hint, and is Whisper's fallback when a retry is needed.
2. Grant Microphone, Accessibility, and Input Monitoring permissions. Input
   Monitoring lets Plainsay notice the configured dictation shortcut, the
   `⌃⌥⌘T` translation toggle, and Escape while recording; it never records what
   you type or includes keystrokes in a transcript. On the first request,
   Plainsay brings the system prompt to the front. If you request the permission
   again after macOS no longer has a prompt to show, Plainsay opens the correct
   System Settings pane. macOS may quit Plainsay after a new grant takes effect;
   reopen it and Setup resumes at the same step.
3. Hold **Right Command**, speak, and release. Tap it once instead if you prefer
   toggle mode; tap again to stop.

Each dictation can run for up to 10 minutes. At the boundary, Plainsay stops
recording automatically, shows a notice, and processes the captured audio.

The shortcut, languages, vocabulary, model, and hold/toggle behavior can all be
changed later in Settings.

### Languages, translation, and email layout

- **Wrong-language guard.** With spoken languages configured, Whisper retries
  an evidently out-of-list result in your main language. Parakeet cannot force
  that retry, so it records narrow, high-confidence mismatches in diagnostics
  instead of claiming to have fixed them.
- **Auto-translate (Cloud entitlement).** Choose a target from your configured
  spoken languages or English in the menu-bar menu. With a style-aware BYOK or
  compatible local Polishing provider selected, each new dictation is
  translated until you switch it off. Press
  **Control–Option–Command–T** (`⌃⌥⌘T`) anywhere to toggle the last target.
  Translation is off by default and requires Polishing to be enabled and
  configured.
- **Email mode (Cloud entitlement).** This is off by default. Enable **Format
  dictation as an email** in Settings › General. In supported mail apps and
  recognized webmail compose windows, Plainsay separates a spoken greeting,
  body paragraphs, and sign-off without adding words you did not say. It also
  requires Polishing.
- **Every provider honors the style.** Until 0.2.31 the built-in Plainsay Cloud
  route did not: its request omitted the layout and translation fields, so the
  subscribers those features are sold to were the only people they did nothing
  for. The request now carries them as structured fields — never prompt text,
  which the server composes itself. Audio recovered after a relaunch is still
  polished as plain text: the window it was aimed at is long gone.
- **Vocabulary suggestions.** Settings can propose recurring names and product
  terms from saved dictations. Nothing is added unless you choose **Add**, and
  you can dismiss a suggestion instead. Applied vocabulary corrections use
  conservative edit thresholds, score every candidate, and choose the closest
  match rather than the first acceptable one.

## How it works

```text
key down ──► remember frontmost app and window → show HUD → record 16 kHz mono
key up ────► transcribe locally, in Plainsay Cloud, or through your API
             optional Polishing, translation, and email layout
             (bounded timeout or truncated reply → raw-transcript fallback)
             bring the remembered window back, or stop and keep the clipboard
             snapshot clipboard → paste text → attempt clipboard restore
```

The local engines run as Core ML models accelerated on Apple silicon.
Polishing asks the selected model to turn spoken language into written language
while preserving wording, meaning, and tone; by default it also preserves the
language. With Auto-translate enabled, built-in Cloud Polishing and style-aware
BYOK or compatible local providers render each new result in the target language.
Review important text. Polishing can use Plainsay Cloud, your provider, a
compatible local endpoint, or remain off. It is also
instructed not to invent an ending for a transcript cut off mid-sentence; if a
provider reports that its own reply hit an output limit, Plainsay keeps the raw
transcript instead of inserting partial edited text.

Read [How it works](https://plainsay.app/how-it-works/) for the pipeline and
[Why on-device](https://plainsay.app/why-on-device/) for the privacy trade-offs.

## Speech model benchmarks

Measured on a Mac mini M4 on 2026-11-19 using 80 held-out FLEURS read-speech
clips (40 Polish, 40 US English, 1,614 reference words). Overall word error
rate (WER) is the mean of the Polish and English rates. Latency runs from audio
already in memory to final text with the model loaded.

| Model | WER overall | WER PL | WER EN | p90 latency | Model download size |
|---|---:|---:|---:|---:|---:|
| Whisper Turbo (previous PL+EN fallback) | 5.88% | 5.72% | 6.04% | 1.08 s | ~632 MB |
| Parakeet v3 INT8 (tuned) | 5.68% | 5.20% | 6.15% | 0.21 s | ~475 MB |

The WER difference is within noise (95 vs. 92 word errors). The main gain is
about 5× lower p90 latency. The tuned preset uses 320 ms pre-roll, 40 ms
post-roll, and up to 4× gain on quiet clips. Live microphone audio and clips
longer than 30 seconds remain untested.

Parakeet is the default for new Polish-primary, English-secondary setups on
Apple silicon. Intel Macs default to Whisper Turbo. Existing installs using
Whisper Turbo keep it.

On Apple silicon, follow the [eval data and model setup](DATA.md), then run
`eval/run_eval heldout` to evaluate Parakeet. The paired rerun used the same
command in unpublished autoresearch runs.

## Reproducible benchmark

| Local engine | Word error rate | Average latency | Real-time factor |
|---|---:|---:|---:|
| Parakeet TDT 0.6B v3 | **2.50%** | **0.10 s** | 0.014 |
| Whisper large-v3-turbo | **2.89%** | **0.68 s** | 0.095 |

These are prepared-model results on a disclosed 50-utterance sample from
LibriSpeech `test-clean`; the first inference is included and no hidden
transcription warm-up is subtracted. They are not a claim about every language
or noisy real-world dictation. The exact Mac, source commit, dependency pins,
methodology, limitations, raw results, and one-command harness are in
[BENCHMARK.md](BENCHMARK.md).

## Screenshots

<p align="center">
  <a href="Screenshots/hud-listening.svg"><img src="Screenshots/hud-listening.svg" alt="Plainsay listening HUD beside the current text cursor" width="520"></a><br>
  <sub>The listening HUD stays beside the text cursor while a dictation is active.</sub>
</p>

## Troubleshooting

Settings › About shows the installed version and has a one-click
**Copy Diagnostics Command** action. Run the copied command in Terminal when a
dictation, permission, model, or provider problem needs a detailed report. Its
audio diagnostics compare how long recording was active with how much audio was
actually captured, making an early microphone cut-off visible.

## Build and contribute

Bug reports, small fixes, tests, documentation improvements, and focused
feature proposals are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md),
which covers the development build, tests, and how to propose a change.

```sh
swift build
swift test
```

For security issues, please follow [SECURITY.md](SECURITY.md) instead of
opening a public issue.

## Contact

- Bugs: [open an issue](https://github.com/conrader/plainsay/issues/new/choose)
- Ideas and questions: [GitHub Discussions](https://github.com/conrader/plainsay/discussions)
- Everything else: [hi@plainsay.app](mailto:hi@plainsay.app)
