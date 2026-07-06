# Docket

A native macOS (SwiftUI) task manager with a **per-task execution timer**. Simple, fast, offline — your data stays on your machine only (`~/Library/Application Support/Docket/tasks.json`).

![icon](docs/icon.png)

## Features

- Task list with an optional due date
- **Per-task timer**: counts time only while you're working on it (start / pause)
- **Subtasks** with the same controls — a task's time is the sum of its subtasks
- One timer runs at a time (focus): starting something pauses the rest
- **Done** tab grouped by day, with total time worked
- Edit text by double-click or context menu

## Download & use (prebuilt app)

1. Download `Docket.zip` from the [Releases page](../../releases) and unzip it.
2. Drag `Docket.app` into your **Applications** folder.
3. **First launch:** right-click `Docket.app` → **Open** → **Open**.

> Why right-click? The app isn't signed with a paid Apple certificate, so macOS asks for
> confirmation the first time. It's safe — all the source is in this repository. After the first
> time, it opens normally.
>
> Terminal alternative: `xattr -dr com.apple.quarantine /Applications/Docket.app`

## Build from source

Requires Xcode **Command Line Tools** (`xcode-select --install`).

```bash
git clone <repo-url>
cd docket
./build.sh
cp -R Docket.app /Applications/
```

## Files

| File | What |
|---|---|
| `main.swift` | The whole app (model, store, views) |
| `makeicon.swift` | Generates the icon via CoreGraphics |
| `Info.plist` | Bundle metadata |
| `build.sh` | Builds the `.app` from scratch |

## License

MIT — see [LICENSE](LICENSE).
