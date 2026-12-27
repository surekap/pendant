---
name: lesslimitless
description: Search and read the user's recorded conversations and meetings (library of the Pendant app: pendant and Mac recordings with transcripts, summaries, notes, tags, tasks), and edit titles, notes, tags and tasks. Use when the user asks what was said or decided, who promised what, what happened on a day, or to manage action items from recordings.
---

# Pendant library

`lesslimitless` is the command-line tool of the Pendant app, a fork of Less Limitless. It reads the recordings in `~/Library/Application Support/Pendant`. The tool is in the app: `/Applications/Pendant.app/Contents/MacOS/lesslimitless`. Output is JSON. Run `lesslimitless help` if a command is unclear.

## Finding things

1. `lesslimitless search "<words>" [--from YYYY-MM-DD] [--to YYYY-MM-DD] [--source pendant|mac|imported] [--tag T]`
   All words must match. Each hit has the recording `id`, title, date, and up to 3 matching transcript lines with timestamps.
2. `lesslimitless transcript <id> --start 12:30 --end 15:00` reads the context around a hit. Read a window, not the whole transcript. `--start` and `--end` are offsets into the audio. Each line has `time`, the time of day it was said (24-hour, e.g. "14:32:05", on the recording's date), and `start`/`end`, its offsets. Cite `time` when the user asks when something was said. `language` is the language of the line ("hi"); one recording can have several, and `show` lists them in `languages`, the one with the most speech first.
3. `lesslimitless show <id>` gives the summary, `decisions`, `openQuestions`, notes, tags, tasks (with owner) and `speakerNames`, without the transcript. `artifacts` holds the generated texts: the summary, and a "clean text" (the whole transcript written out as readable prose with speaker turns) when the user made one. For "what was said", the clean text is easier to read than the raw transcript, but it is the model's rewrite, so quote the transcript for exact words.
4. `lesslimitless day 2026-12-04` lists one day's recordings with summaries. `lesslimitless list` is metadata only.
5. `lesslimitless tasks [--state open|completed|all]` lists action items with their recording.

Recordings that the user marked Private do not show in any command. When you find nothing, say that private recordings are left out. Use the option `--include-private` only when the user asks for private recordings in this conversation, never on your own.

IDs may be shortened to a unique prefix (6+ characters).

## Editing

- `edit <id> [--title S] [--notes S] [--append-notes S] [--add-tag T] [--remove-tag T]`
- `transcribe <id>...`: lets the app transcribe recordings that it skips. The app begins with its next queue, for example after a restart.
- `task add <recording-id> <text>`, `task done|reopen|delete <task-id>`, `task edit <task-id> <text>`

Ask the user before any edit. The app refreshes by itself. Re-summarizing a recording in the app regenerates its tasks, so manual task edits can be lost then.

## Answering

- Cite the recording title, date and timestamp for each claim.
- Speakers in a transcript are names ("Anna") or labels such as "Speaker 1" when no name is set. The user gave most names, but the app also fills in names that it guessed from the voice, and this output does not mark them. Labels come from voice detection and can be wrong: one person may be split into two, and background music can show up as a speaker.
- `time` comes from the pendant's page clock. If the pendant's clock was never set, or a page was stamped in the future, the app drops that time and shows "times approximate", and the CLI has no flag for it. Treat a time that looks wrong (middle of the night, date mismatch) as unreliable and say so.
- Lines the user hid are left out of `transcript` and `search`, and the summary and clean text do not use them.
- Transcripts come from speech recognition and have mistakes. Names and numbers are the usual ones. Say so when a name or number matters.
- A recording with no transcript (`hasTranscript: false`) has no text yet. Tell the user instead of guessing.
- Search is word matching, not meaning. If it finds nothing, try other words, a synonym, or `list`/`day` with dates.
