# Licensing rules for agents and contributors

Read this before you add a dependency, copy code, or start work on a new device adapter.

This file is not legal advice. If a rule here is unclear for your case, stop and ask the owner.

## 1. Why these rules exist

Chinwaggle is open source. The owner does not want people to build closed-source apps from it. The owner may change the license of Chinwaggle from MIT to the GNU Affero General Public License version 3 (AGPL-3.0) later.

Today the code is under the MIT License (see `LICENSE`). The original author is Erik Lindberg (the Less Limitless app). MIT code can go into an AGPL-3.0 program, so a later change is possible. But the change is possible only if we keep these two conditions true:

1. Every part of the app has a license that is compatible with AGPL-3.0.
2. The owner can give permission for each part of the app, so that the app can stay in Apple's App Store. Apple's terms conflict with the GPL family of licenses. A copyright owner can give an exception for their own code. Nobody can give an exception for code that somebody else owns.

The rules below protect both conditions.

## 2. The rules

### Rule 1. Do not bundle closed binaries

Do not add a closed (proprietary) binary to the app. A closed binary is compiled code whose source code you cannot get under an open-source license. Examples:

- Binary-only SDKs, such as the Meta Wearables Device Access Toolkit (DAT) XCFrameworks, and the Plaud SDK (`PlaudBleSDK.framework`, `plaud-sdk.aar`).
- Analytics, crash-reporting or advertising SDKs.
- A `.framework`, `.xcframework`, `.a`, `.dylib`, `.so` or `.aar` file that somebody gives you without its source.

A closed binary blocks the change to AGPL-3.0. The GPL family does not let you ship a program together with a closed library.

If a device needs a vendor SDK, do not add it. Write to the owner. Write what the SDK does, its license, and the open alternatives.

### Rule 2. Build every binary from source

You can bundle a binary only if it comes from open-source code that we build ourselves, with a pinned version, by a script in this repository. Today these are:

| Binary | Source | License |
|---|---|---|
| `libwhisper`, `libggml*` | whisper.cpp | MIT |
| `libopus` | Opus | BSD-3-Clause |
| `Sparkle.framework` (Mac updates) | Sparkle | MIT |

Do not download a prebuilt binary from a release page, even when its source is open. Build it from the source.

### Rule 3. Use only compatible licenses

Before you add a dependency, find its license. Read the `LICENSE` file in the repository at the exact version you use. Do not trust a badge or a summary.

| Group | Licenses | Can you use it? |
|---|---|---|
| Permissive | MIT, BSD-2-Clause, BSD-3-Clause, ISC, Zlib, Apache-2.0, Unlicense, CC0-1.0 | Yes. Keep the notices. Apache-2.0 also needs its `NOTICE` file, if one exists. |
| Weak copyleft | MPL-2.0 | Ask the owner first. |
| Strong copyleft | GPL-2.0, GPL-3.0, AGPL-3.0, LGPL (any version) | **No.** Not even after a change to AGPL-3.0, because we cannot give the App Store exception for code that we do not own. Use the clean-room process (section 3) instead. |
| Not open source | "Personal use only", "non-commercial", CC-BY-NC, SSPL, BSL, "source available", no license file | **No.** No license file means "all rights reserved". |

Examples from our device research:

| Project | License | How we can use it |
|---|---|---|
| Vecta (Plaud) | Apache-2.0 | Code can be reused, with notices. |
| OpenPlod, plaude-cli (Plaud) | MIT | Code can be reused, with notices. |
| Visor, rayban-meta-mac (Meta glasses) | AGPL-3.0 | Clean room only. Never copy code. |
| rayban-meta-freedom | Personal, non-commercial | Do not use. Do not read it for a specification. |
| Meta DAT, Plaud SDK | Closed binaries | Do not bundle (Rule 1). |

### Rule 4. Model weights and data files have licenses too

A machine-learning model (for example a Core ML model that FluidAudio or whisper.cpp loads) has its own license. This is true also when the app downloads the model at run time. Check the license on the model card. A model with a non-commercial license is not permitted.

### Rule 5. Do not paste code that you cannot use

Do not copy code, comments, or test data from a project whose license is not in the "Yes" row of Rule 3. This includes short snippets. This includes code that you change a little, or translate into Swift from another language. Translated code is still a copy.

### Rule 6. Keep the right to change the license

The owner can change the license only for code that he owns, or code under a permissive license. Code from outside contributors stays theirs. Thus:

- Do not merge an outside contribution until the owner approves it. The owner may ask for a Contributor License Agreement (CLA). A CLA lets the owner change the license and publish in the App Store.
- If you are an agent, you write code for the owner. That code is the owner's.

### Rule 7. Record every third-party part

Add each dependency, bundled binary, model, and clean-room specification to `docs/THIRD_PARTY.md`. Create the file if it does not exist. For each part, write these items:

| Name | Version | License | Where it is used | How we use it (dependency, built from source, model, clean-room spec) | Notice shown in the app? |
|---|---|---|---|---|---|

The app must show the licenses and notices of all bundled parts on an "Acknowledgements" screen.

## 3. Clean-room development

Use this process when the only good source of facts about a device is a project that we cannot copy (Rule 3 or Rule 5). An example is the Meta glasses protocol, which Visor documents and implements under AGPL-3.0.

The idea is this: copyright protects code and text. It does not protect facts, such as how a device protocol works. One team reads the protected source and writes down the facts only. A second team, who never sees the source, writes new code from those facts.

### 3.1 The roles

Each role is a **separate agent session**. The roles must not share context.

| Role | Can read the protected source? | Does what |
|---|---|---|
| **Reader** ("dirty" side) | Yes | Reads the source and its documents. Writes the specification. Writes no product code. |
| **Reviewer** | Yes | Checks that the specification contains facts only, and no copied expression. Later checks the Writer's code for copies. |
| **Writer** ("clean" side) | **No, never** | Writes the Swift code and the tests from the specification only. |
| **Coordinator** (the session that starts the others) | **No** | Starts the sessions and passes the path of the specification. Does not read the protected source, and does not read the Reader's notes on the source. |

### 3.2 How to keep the sessions separate

- Start the Writer as a **fresh** session or a fresh subagent. **Never fork** a session that has read the protected source. A fork copies that session's whole context, so the Writer would become "dirty".
- In Claude Code, this means: use `start_session` with `context: "fresh"`, or the Agent tool with a normal agent type. Do not use `subagent_type: "fork"`.
- Give the Writer only these items: the specification file, this file, and the Chinwaggle repository.
- Do not give the Writer the path, the URL, or the name of the protected repository. Tell the Writer that it must not search for, open or clone it.
- The Reader clones the protected source only into its own scratch folder. Never clone it inside the Chinwaggle repository or a Chinwaggle worktree.
- If a Writer sees protected source by accident, it stops. It writes what it saw in the log (section 3.5). A new, fresh Writer then continues.

### 3.3 What the specification can contain

The Reader writes the specification at `docs/protocols/<device>.md`.

**Permitted** (facts):

- Service and characteristic UUIDs, port numbers, channel numbers, command IDs and constants.
- Message layouts: field order, sizes, types and byte order, written as tables or prose.
- The order of messages in a session, and what the device does in response. Use state diagrams or numbered steps.
- Error cases, timeouts and limits that the Reader saw.
- Cryptographic algorithms by their standard names (for example "ECDSA P-256 over SHA-256"), and what data each one covers.
- Hex dumps of real traffic from the owner's own device.

**Not permitted** (expression):

- Source code in any language, also pseudo-code that follows the original code line by line.
- Copied comments, documentation sentences or test data.
- Names of the original classes, functions or variables, unless the name is part of the protocol itself.
- The original program's structure: its module layout, class design or algorithm steps, when these are not needed to talk to the device.

Write the specification in your own words. Write it as if you had learned the facts from watching the device, not from reading the code.

### 3.4 The process, step by step

1. The Coordinator records the start of the work in the log (section 3.5).
2. The Reader reads the protected source and writes `docs/protocols/<device>.md`. The Reader puts a provenance header at the top: the sources (with URLs, versions and licenses), the date, and the session ID.
3. The Reviewer checks the specification against section 3.3. The Reviewer removes all expression. The Reviewer records "approved" in the log.
4. The Coordinator starts a fresh Writer with only the approved specification.
5. The Writer writes the adapter and its tests from the specification. If the specification is not complete, the Writer writes questions in the log. The Writer does not look for the answer in the source.
6. The Reader answers the questions in the specification, as facts only. The Reviewer approves the change. The Writer continues.
7. At the end, the Reviewer compares the Writer's code with the protected source, and looks for copied structure or text. The Reviewer records the result.
8. Add the specification to `docs/THIRD_PARTY.md` (Rule 7).

### 3.5 The log

Keep the log at `docs/protocols/<device>-cleanroom-log.md`. For each step, write the date, the role, the session ID, and what happened. Do not delete entries. The log is the proof that the Writer never saw the protected source.

## 4. Vendor services are a separate question

These rules are about copyright licenses. A vendor's terms of use (for example Meta's terms, or the use of tokens from a vendor's own app) are a different risk. Network calls to vendor services must also follow `EndpointPolicy`. Do not add a vendor login, a vendor token, or a vendor cloud call without the owner's approval.

## 5. Checklist: before you add something

1. Is it a closed binary? If yes, stop (Rule 1).
2. Is its license in the "Yes" row of Rule 3, at the exact version? If no, stop, or use the clean-room process.
3. Can we build it from source with a script here? If no, do not bundle it (Rule 2).
4. Is it a model or a data file? Check its own license (Rule 4).
5. Did you add it to `docs/THIRD_PARTY.md` and the Acknowledgements screen (Rule 7)?
