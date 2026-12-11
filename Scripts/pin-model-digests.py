#!/usr/bin/env python3
"""Regenerates Sources/PlainsayCore/ModelDigests.swift.

Speech models are downloaded at first run and executed. Neither WhisperKit nor
FluidAudio verifies what it just fetched: WhisperKit hashes a file only to
decide whether an *already cached* copy can be reused (and enforces a hash
strictly only in offline mode), and FluidAudio uses ETags purely to resume
interrupted transfers. So the one place unsigned code enters an otherwise
signed-and-notarised chain had no check at all — raised in the external review
(#1, finding 6) and tracked as #27.

This records the digests Hugging Face publishes for each model, so the app can
recompute them locally after downloading and refuse to load anything that does
not match. It deliberately does NOT download the models: the digests come from
the repository tree API, which is a few hundred kilobytes of JSON instead of
several gigabytes of weights.

What the pin is, and what it is not
-----------------------------------
This is a lockfile, not a signature. The digests are whatever the repository
served at the moment they were taken, exactly as `Package.resolved` records
whatever a dependency resolved to. It cannot tell you the upstream model was
honest on that day. What it does do is make any *later* change detectable — the
realistic attack being an upstream repo, or an account with push access to it,
starting to serve something different than it did when this was reviewed. That
is worth having, and overstating it would be worse than not having it.

Usage:
    python3 Scripts/pin-model-digests.py            # rewrite the manifest
    python3 Scripts/pin-model-digests.py --check    # fail if it is out of date
"""

import json
import os
import pathlib
import sys
import tempfile
import urllib.error
import urllib.request

API = "https://huggingface.co/api/models"

# Every model the app can download, keyed by OnDeviceModel.rawValue.
MODELS = {
    "openai_whisper-base.en": ("argmaxinc/whisperkit-coreml", "openai_whisper-base.en"),
    "openai_whisper-small.en": ("argmaxinc/whisperkit-coreml", "openai_whisper-small.en"),
    "distil-whisper_distil-large-v3_turbo_600MB": (
        "argmaxinc/whisperkit-coreml",
        "distil-whisper_distil-large-v3_turbo_600MB",
    ),
    "openai_whisper-large-v3-v20240930_turbo_632MB": (
        "argmaxinc/whisperkit-coreml",
        "openai_whisper-large-v3-v20240930_turbo_632MB",
    ),
    "nvidia_parakeet-tdt-0.6b-v3": ("FluidInference/parakeet-tdt-0.6b-v3-coreml", ""),
    "moondream_parakeet-ultra": ("FluidInference/parakeet-ultra-coreml", ""),
    "CohereLabs_cohere-transcribe-2.0-nano": ("FluidInference/cohere-transcribe-2.0-nano-coreml", "q8"),
    "CohereLabs_cohere-transcribe-2.0": ("FluidInference/cohere-transcribe-2.0-coreml", "f16"),
}

BENCHMARK_REVISIONS = {
    "moondream_parakeet-ultra": "95eaa59a39d4394f047a4dc5cce480388a60d1b6",
    "CohereLabs_cohere-transcribe-2.0-nano": "98f452ae43451bd13c66d9a9ef697f439c5e8a61",
    "CohereLabs_cohere-transcribe-2.0": "ac0591f6573091690500983ac4645e098f51cecc",
}

# What FluidAudio actually fetches, by top-level path. Its repo also carries
# int4 and v2 encoders, fused variants and the source .mlpackages, which it
# never downloads; pinning those left 65 of 88 paths with nothing on disk, so
# the app logged a manifest that "does not describe this layout" on every
# load. This mirrors `ModelNames.ASR.requiredModelsV3(precision: .int8)` plus
# the config and vocabulary files it downloads beside them — re-check it when
# FluidAudio is bumped (ParakeetLayoutDump prints the real layout).
PARAKEET_FILES = {
    "Preprocessor.mlmodelc",
    "Encoder.mlmodelc",
    "Decoder.mlmodelc",
    "JointDecisionv3.mlmodelc",
    "config.json",
    "parakeet_vocab.json",
    "parakeet_v3_vocab.json",
}
# Dictation loads only the text transcription components, as in the benchmark.
COHERE_FILES = {
    "cohere_encoder_v3.mlmodelc",
    "cohere_decoder_cache_external_v4.mlmodelc",
    "vocab.json",
}
DOWNLOADED = {
    "nvidia_parakeet-tdt-0.6b-v3": PARAKEET_FILES,
    "moondream_parakeet-ultra": PARAKEET_FILES,
    "CohereLabs_cohere-transcribe-2.0-nano": COHERE_FILES,
    "CohereLabs_cohere-transcribe-2.0": COHERE_FILES,
}

# Emitted as Swift source, not as a bundled resource.
#
# `Bundle.module` is a trap for an app packaged by hand: the accessor SwiftPM
# generates checks a build-directory path baked in at compile time, so it
# resolves on the machine that built the app and calls `fatalError` on every
# other one. That shipped — the app crashed for everybody except the build
# machine, while looking perfectly fine there. `Localization.swift` already
# avoided `Bundle.module` for the same reason, with a comment saying so.
#
# Compiling the digests into the binary removes the packaging step that was
# never done, and strengthens the original argument: the expected hashes now
# live inside the signed, notarised executable rather than beside it.
MANIFEST = pathlib.Path("Sources/PlainsayCore/ModelDigests.swift")


def render_swift(rendered_json: str) -> str:
    # Raw multi-line string literal: backslashes are literal unless followed by
    # the matching `#` count (`\#`). Pick enough `#` delimiters so neither the
    # closing delimiter nor a raw-string escape introducer can appear in payload.
    hashes = "#"
    while f'"""{hashes}' in rendered_json or f"\\{hashes}" in rendered_json:
        hashes += "#"
    return (
        "// Generated by Scripts/pin-model-digests.py. Do not edit.\n"
        "//\n"
        "// Digests for every downloadable speech model, compiled into the binary\n"
        "// rather than shipped as a resource. See the script for why.\n"
        "\n"
        "enum ModelDigests {\n"
        # The closing delimiter sits at column zero because the JSON does:
        # Swift measures a multi-line literal's indentation from the closing
        # line, and anything less indented than it is a compile error.
        f"    static let json = {hashes}\"\"\"\n"
        + rendered_json
        + f"\n\"\"\"{hashes}\n}}\n"
    )


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "plainsay-pin-model-digests"})
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def tree(repo, path, revision="main"):
    """Every file under `path`, recursively."""
    suffix = f"/{path}" if path else ""
    return fetch(f"{API}/{repo}/tree/{revision}{suffix}?recursive=true")


def head_commit(repo):
    """The commit the digests were read at, recorded so a human can diff."""
    return fetch(f"{API}/{repo}")["sha"]


def digests_for(repo, path, keep=None, revision="main"):
    """Maps each file to the strongest digest Hugging Face publishes for it.

    LFS files — the weights, and everything else of any size — carry a real
    sha256 of their contents. Small files are plain git blobs, where the only
    published digest is git's own sha1 over "blob <len>\\0" + contents. Both are
    recomputable locally, so both are recorded, tagged so the app knows which
    function to apply rather than guessing from the digest's length.
    """
    files = {}
    prefix = f"{path}/" if path else ""
    for entry in tree(repo, path, revision=revision):
        if entry.get("type") != "file":
            continue
        relative = entry["path"]
        if prefix and relative.startswith(prefix):
            relative = relative[len(prefix):]
        if keep is not None and relative.split("/", 1)[0] not in keep:
            continue
        lfs = entry.get("lfs")
        if lfs and lfs.get("oid"):
            files[relative] = {"algorithm": "sha256", "digest": lfs["oid"], "size": lfs.get("size", entry.get("size"))}
        else:
            files[relative] = {"algorithm": "git-blob-sha1", "digest": entry["oid"], "size": entry.get("size")}
    if not files:
        raise SystemExit(f"no files found for {repo} {path!r} — refusing to write an empty pin")
    return files


def build():
    manifest = {
        "_comment": (
            "Generated by Scripts/pin-model-digests.py. A lockfile, not a signature: "
            "it records what the model repositories served when it was taken, so any "
            "later change is detected. Do not hand-edit."
        ),
        "models": {},
    }
    for name, (repo, path) in MODELS.items():
        sys.stderr.write(f"pinning {name} from {repo}...\n")
        commit = BENCHMARK_REVISIONS.get(name) or head_commit(repo)
        manifest["models"][name] = {
            "repo": repo,
            "commit": commit,
            "files": digests_for(repo, path, DOWNLOADED.get(name), revision=commit),
        }
    return manifest


def main():
    check = "--check" in sys.argv
    built = build()
    rendered = json.dumps(built, indent=2, sort_keys=True) + "\n"

    swift = render_swift(rendered)

    if check:
        current = MANIFEST.read_text() if MANIFEST.exists() else ""
        if current != swift:
            sys.stderr.write(
                "ModelDigests.swift is out of date with the upstream repositories.\n"
                "This is expected when a model is republished; review what changed "
                "before regenerating, because the whole point of the pin is that a "
                "change is visible.\n"
            )
            return 1
        sys.stderr.write("ModelDigests.swift matches upstream\n")
        return 0

    MANIFEST.parent.mkdir(parents=True, exist_ok=True)
    write_atomic(MANIFEST, swift)
    total = sum(len(m["files"]) for m in built["models"].values())
    sys.stderr.write(f"wrote {MANIFEST} — {len(built['models'])} models, {total} files\n")
    return 0


def write_atomic(path: pathlib.Path, content: str) -> None:
    mode = (path.stat().st_mode & 0o777) if path.exists() else 0o644
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=path.parent,
            prefix=f".{path.name}.",
            suffix=".tmp",
            delete=False,
        ) as handle:
            tmp_path = pathlib.Path(handle.name)
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
        tmp_path = None
    finally:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except urllib.error.URLError as error:
        sys.stderr.write(f"could not reach Hugging Face: {error}\n")
        sys.exit(2)
