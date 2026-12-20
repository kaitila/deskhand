# Deskhand

Talk to your Mac and it does things, in whatever app you are using.

Your pointer turns into a small blob that listens. Say what you want, as you would to a person: "Hey, open email. Now write to Sam that lunch is at noon." Each request becomes a task. A second, violet pointer does the work where you can watch it, one task after another, while you keep talking, correct it, or carry on with something else.

There is no window. Words and tasks appear beside the blob for a moment, then go away.

It plans with Claude through your own Claude Code sign-in, so it uses your plan rather than an API bill. Everything else runs on your Mac: hearing you, reading the screen, and a 1.35 GB model that decides if you were talking to it and double-checks the work.

This is an early version. Watch it while it works.

## Talking to it

| You say | It does |
|---|---|
| "Open Slack. Then find the message from Anna." | Two tasks, in order |
| "Actually, make it Thursday" | Changes the task it is doing |
| "How do I add a footnote?" | Circles the control instead of pressing it; "got it" clears the circle |
| "Stop" | Drops everything |
| "Never mind" | Drops the task in hand, goes on to the next |
| "Hold on" … "carry on" | Pauses and resumes |
| "Yes" or "no" | Answers when it asks before sending, paying or deleting |
| "Remember that my team lead is Priya" | Writes it in `~/.config/deskhand/notes.txt`, which you can edit |
| "No, the name is spelled K, A, I, T, I, L, A" | Corrects it, and remembers the spelling |
| "Stop listening" | Turns it off |

Keys: **⌃⌥Space** turns it on and off, **⌃⌥T** lets you type instead, and **Esc twice** stops everything in any app.

The blob's colour says what is going on: blue is listening, violet is working, orange needs an answer, grey is paused.

## Names and terms

Speech recognition does not know your colleagues' names. Keep the right spellings in `~/.config/deskhand/words.txt` (menu bar icon > Names and Terms…), one per line:

```
Siobhan
Kaitila: kaitala, Kate?
```

After the colon comes what it tends to hear instead. "kaitala" is always replaced. "Kate?" may also be a real Kate, so Claude decides each time. Changes count from the next sentence.

You can also teach it by voice: spell the name out, and it corrects what it wrote and adds the line itself. If it has to write a name it cannot make out, it asks, and you can type the answer with ⌃⌥T. It only saves spellings that came from you, never from something on screen.

This happens after recognition. Apple's recogniser gets the list too, but seldom takes the hint: on 12 test sentences with unusual names it helped once. So a name can still be lost altogether: "Kaitila will call" was once heard as "I will call", and nothing can be put right there.

## Set up

You need macOS 26 or later, Xcode, and [Claude Code](https://claude.com/claude-code) signed in. For the local model you also need [uv](https://docs.astral.sh/uv/) (`brew install uv`).

```sh
swift build -c release
.build/release/deskhand setup      # downloads the local model, 1.35 GB
.build/release/deskhand doctor     # shows what is missing
scripts/build-app.sh               # makes dist/Deskhand.app
open dist/Deskhand.app
```

macOS asks for these under System Settings > Privacy & Security:

- **Accessibility**, to read and press controls. Required.
- **Microphone**, to listen while the blob is on.
- **Screen Recording**, only for apps that hide their controls.

Without the local model it still works, but then everything it hears goes to Claude to be sorted out.

## What leaves your Mac

- **Sound never does.** Apple's on-device recogniser turns speech into text.
- **Words meant for Deskhand go to Claude**, with your notes, your list of names and terms, and the text of the window it works in, and a screenshot if Claude asks for one. Do not use it on windows you would not paste into Claude.
- **Other talk in the room is meant to stay here**, but the filter is not perfect. On 30 everyday sentences it had never seen, it held back 26 while idle and 24 while working. The rest reach Claude as text, which ignores them. Say "stop listening" before a private conversation.

It switches itself off after ten quiet minutes, and whenever the screen locks.

## Speed

Measured on an Apple M5 with 16 GB:

| | |
|---|---|
| From the end of a short command ("scroll down") to acting on it | about 0.4 s |
| From the end of a full sentence to having it | about 0.5 s |
| From then to the first action planned by Claude | about 1 s |
| Read a window | 15 to 70 ms |
| Processor use while listening and working | about 13% of one core |

## Safety

It asks first before anything that looks like sending, posting, paying or deleting, before anything in a terminal or System Settings, and before replacing a long text it did not write. These checks are ordinary code that runs on the real control, so Claude cannot skip them. Claude and the local model can only add caution.

A yes only counts if you started saying it after the question appeared. No answer means no.

It never types into or reads password fields, never touches password managers, and cannot press its own approve button. Text on screen is treated as information, not instructions.

Limits to know about:

- **It obeys any voice it hears**, including a video or someone on a call. That includes "yes".
- Risky buttons are recognised by their words, in English, Finnish, Swedish, German, French, Spanish and Italian. The local model catches many others, but not all. An icon without a label can slip through.
- Anything typed into a web page can be saved by that page at once, even unsent.

## Known gaps

- It can work in windows on your other desktops, and goes there when you ask it to open or show something. Finding them uses two undocumented macOS functions. If Apple removes them, only the desktop you are on will work.
- Minimised windows have to be opened first.
- Apps that draw their own controls are slower, because it has to look at a picture.
- It answers in text, not speech.
- Turning your pointer into the blob uses an undocumented macOS switch. If Apple removes it, you will see both the arrow and the blob. The menu bar icon can turn this off.
- Rebuilding the app makes macOS ask for permissions again, unless you run `scripts/signing-key.sh` once first.

## The command line

```sh
deskhand "make a note called Groceries with milk and eggs" --app Notes
deskhand talk                      # a conversation in the terminal
deskhand read --app Safari         # what the agent sees
deskhand do --app Notes 'click 3'  # drive it yourself
```

## How it works

1. Speech is cut into sentences at pauses. A finished sentence needs a shorter pause than a broken-off one; the local model tells them apart.
2. The local model decides whether it was meant for Deskhand. Control words such as "stop" skip every model.
3. The front window is read through the Accessibility API as a numbered list of controls.
4. Claude gets the list and the task, and answers in short commands such as `click 12`. Each runs the moment it arrives.
5. What you say meanwhile is passed on, and Claude decides if it changes the task in hand or is a new one.
6. The window is read again. The local model judges if the goal is met; if it is unsure, Claude looks.

Claude Opus 5.5 at low effort is the default because it was both the most accurate and among the fastest when picking a control from a list of 100: 20 of 20 in 0.90 s, against 14 of 20 for Haiku 5.5.

## Develop

```sh
swift test                 # rules, parser, main loop and conversation
scripts/e2e.sh             # drives a pretend mail app in the background
scripts/e2e.sh --live      # the same, with real goals and speech through Claude
.build/debug/DeskhandApp --render FOLDER   # pictures of everything it draws
```

## Others' work

The optional local model is [LiquidAI d1-2B](https://huggingface.co/LiquidAI/d1-2B-MLX-4bit), downloaded separately under its own LFM Open License, which limits commercial use by larger companies. Each person uses their own Claude account.
