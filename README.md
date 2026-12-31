# Read Aloud

A Mac app that reads your documents to you. Paste text or markdown, drop in a PDF, or give it a web address. Each sentence lights up as it is read, and the app keeps your place in every document.

![Read Aloud reading an article](site/app.png)

The voices come from [VoiceStudio](https://github.com/debpalash/VoiceStudio), a separate free app that runs on your Mac. Your documents are not sent to a voice service.

## Install

You need a Mac with Apple silicon and macOS 13.3 or later.

1. Install [VoiceStudio](https://github.com/debpalash/VoiceStudio/releases/latest) and open it once. Its small voice, KittenTTS, is enough to start.
2. Download [Read Aloud](https://github.com/Adamparishspok/read-aloud/releases/latest/download/Read-Aloud.zip), unzip it and drag it to Applications.
3. If it asks for Python 3, install that from [python.org](https://www.python.org/downloads/macos/).

After that it updates itself. It checks once a day, downloads a patch with only what changed, and applies it when you quit. Check for Updates in the app menu does it right away.

## Use

- <kbd>⌘ Return</kbd> reads. <kbd>Space</kbd> pauses. <kbd>←</kbd> and <kbd>→</kbd> move by a sentence, or by a section with <kbd>Shift</kbd>.
- <kbd>⌃ ⌥ R</kbd> in any app reads the selected text. macOS needs your permission for this: choose Allow Reading Selected Text in the menu bar icon. Without it, the shortcut reads the clipboard.
- Click the voice at the top (or press V) to choose another, hear it, and make the audio. Your saved VoiceStudio voices are listed there too. They sound better and take longer to make than the quick ones.
- Save audio writes the whole reading to Downloads as one file. Changing the speed of that file needs `ffmpeg`.

Documents and finished clips are kept in `~/Library/Application Support/Read Aloud`. Clips take up to 4 GB, then the ones you used longest ago are deleted.

## How it works

| File | What it is |
| --- | --- |
| `server.py` | A local server with no dependencies. Asks VoiceStudio for speech, keeps the clips, and pulls text out of web pages and PDFs. It only answers its own page. |
| `index.html` | The whole interface. |
| `app/main.swift` | The Mac window, menu bar icon, shortcut and updater ([Sparkle](https://sparkle-project.org)). |
| `site/` | The landing page. |

`python3 server.py` runs it in a browser with nothing to build. These settings are read from the environment:

| Name | Default |
| --- | --- |
| `READ_ALOUD_PORT` | `4777` |
| `READ_ALOUD_DATA` | `~/Library/Application Support/Read Aloud` |
| `VOICESTUDIO_URL` | `http://127.0.0.1:3900` |
| `VOICESTUDIO_CLI` | found on your `PATH` or inside VoiceStudio |

## Build

You need Xcode or its command line tools.

- `./build.sh` builds the app and puts it in Applications, replacing the one there. This copy does not update itself.
- `scripts/test-update.sh` builds two versions and checks that the older one turns into the newer one from the patch alone. It leaves your installed copy alone.

## Releasing

Once, make the key that signs updates. It is stored in your login keychain:

```sh
KEYS="$(scripts/sparkle.sh)/bin/generate_keys"
"$KEYS" --account read-aloud
"$KEYS" --account read-aloud -p > scripts/update-key.pub
```

Back it up with `"$KEYS" --account read-aloud -x <file>` and keep that file private. If the key is lost, installed copies may not accept your updates.

For each version, change `VERSION`, write `notes/<version>.md`, push to `main`, then run:

```sh
NOTARY_PROFILE=<your notarytool profile> scripts/release.sh
```

It signs and notarizes the app, makes patches from up to five earlier versions, and publishes a GitHub release. Add `DRY_RUN=1` to stop before publishing.

## License

[MIT](LICENSE). VoiceStudio is a separate app under AGPL-3.0, and Sparkle has its own [license](https://github.com/sparkle-project/Sparkle/blob/2.x/LICENSE). The landing page uses Barlow, under the [SIL Open Font License](site/barlow-LICENSE).
