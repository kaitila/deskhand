# Deskhand

Say or type what you want done in a Mac app, and it does it.

It plans with Claude through your own Claude Code sign-in, so it uses your plan rather than an API bill. Everything else runs on your Mac: reading the screen, speech to text, and a 1.35 GB model that double-checks the work.

This is an early version. It has been tested on a pretend mail app, not yet widely on real ones. Watch it while it works.

## Speed

Measured on an Apple M5 with 16 GB:

| | |
|---|---|
| Simple commands such as "save" | 0.1 s, no Claude involved |
| First action of a planned task | about 0.9 s |
| Fill in, mark, save and check an email draft (6 steps) | 3.4 s |
| Read a window | 15 to 70 ms |
| Speech to text, 4 second sentence | 0.3 s |

## Set up

You need macOS 26 or later, Xcode, and [Claude Code](https://claude.com/claude-code) signed in. For the local model you also need [uv](https://docs.astral.sh/uv/) (`brew install uv`).

```sh
swift build -c release
.build/release/deskhand setup      # optional: downloads the local model, 1.35 GB
.build/release/deskhand doctor     # shows what is missing
scripts/build-app.sh               # makes dist/Deskhand.app
```

macOS asks for these under System Settings > Privacy & Security:

- **Accessibility**, to read and press controls. Required.
- **Microphone**, to listen while the bar is open.
- **Screen Recording**, only for apps that hide their controls.

The command line uses your terminal's permissions; the app has its own.

## Use

**The bar.** Open `dist/Deskhand.app`, go to the app you want to work in, and press ⌃⌥Space. Talk and pause, or type and press Return.

**The command line.**

```sh
deskhand "make a note called Groceries with milk and eggs" --app Notes
deskhand "what is on my calendar today?" --app Calendar --dry-run
deskhand read --app Safari         # what the agent sees
deskhand do --app Notes 'click 3'  # drive it yourself
```

**Press Esc twice, in any app, to stop it.**

## How it works

1. Read the front window through the Accessibility API, as a numbered list of controls.
2. Send that list and the goal to Claude, which answers in short commands such as `click 12`.
3. Run each command the moment it arrives, instead of waiting for the full answer.
4. Read the window again. The local model decides if the goal is met; if it is unsure, Claude looks.

Claude Opus 5.5 at low effort is the default because it was both the most accurate and among the fastest when picking a control from a list of 100: 20 of 20 in 0.90 s, against 14 of 20 for Haiku 5.5. Change it with `--model`.

## Safety

It asks first before anything that looks like sending, posting, paying, deleting or quitting, before anything in a terminal or System Settings, and before replacing a long text. These checks are ordinary code that runs on the real control, so Claude cannot skip them. Claude and the local model can only add caution.

It never types into or reads password fields, never touches password managers, and cannot press its own approve button. Text on screen is treated as information, not instructions.

Limits to know about:

- Risky buttons are recognised by their words, in English, Finnish, Swedish, German, French, Spanish and Italian. The local model catches many others, but not all. An icon without a label can slip through.
- The text of the window it works in goes to Anthropic, and so does a screenshot when Claude asks for one. Do not use it on windows you would not paste into Claude.
- Anything typed into a web page can be saved by that page at once, even unsent.

## Known gaps

- It only sees windows on the current desktop.
- Apps that draw their own controls are slower, because it has to look at a picture.
- It speaks to you in text only.
- Rebuilding the app makes macOS ask for permissions again, unless you sign it with your own certificate. `scripts/build-app.sh` explains how.

## Develop

```sh
swift test                 # rules, parser and main loop
scripts/e2e.sh             # drives a pretend mail app in the background
scripts/e2e.sh --live      # the same, with real goals through Claude
```

## Others' work

The optional local model is [LiquidAI d1-2B](https://huggingface.co/LiquidAI/d1-2B-MLX-4bit), downloaded separately under its own LFM Open License, which limits commercial use by larger companies. Each person uses their own Claude account.
