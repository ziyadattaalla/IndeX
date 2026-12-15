

https://github.com/user-attachments/assets/16adc635-8962-466a-b6a3-e7efd9b25099

# IndeX: Local AI Smart Cursor for macOS

**IndeX** is a 100% local, privacy-first AI Smart Cursor for Apple Silicon Macs. Trigger it anywhere with a single key to write, edit, translate, manage files, control system settings, reply to emails, and teach repeatable workflows. Powered entirely on-device using MLX (`Qwen3-4B-Instruct-2507-4bit`) and Apple's offline Speech & Vision frameworks.

> **Status: Public Beta (v0.1, Phase 1 Foundation)**  
> IndeX runs locally on your Mac with zero cloud API keys, zero subscriptions, and zero telemetry. Read the [Roadmap](#roadmap) below to see what is shipping next.

---

## Features in v0.1 Beta

- **Zero-Copy-Paste Highlight & Act**  
  Highlight text in Word, Safari, Chrome, Mail, Notes, Slack, or PDFs and speak or type commands like *"translate this to French"*, *"make this executive and concise"*, or *"summarize this"*. Editable text is replaced in place. Read-only text is summarized, copied to your clipboard, and previewed in the HUD without clobbering your previous clipboard items.

- **2-Pass Fresh Writing at Cursor**  
  Ask IndeX to draft titles, paragraphs, lists, letters, or essays right where your cursor sits, with automatic formatting support (*"write a paragraph about solar energy and make it bold and italic"*). Uses a Draft + Refine pass to improve clarity and tone.

- **Two-Way Interactive Dynamic Island HUD**  
  A notch-aware floating pill at the top of your screen with a 120Hz waveform. If essential details are missing (like asking to *"add a title"* in an empty doc) or before destructive actions (like moving files to Trash), IndeX pauses and asks you directly. Reply by typing or holding Right Option (`⌥`).

- **Blackboard Multi-Step Orchestrator**  
  Decomposes chained requests (*"summarize this and email it to alex@example.com"*, *"create folder MNO in Documents and put TKO.TXT inside"*) into structured milestones executed cleanly across isolated context windows.

- **Smart Email Compose & Reply**  
  Works with Apple Mail and Gmail. Opens Compose or Reply via Accessibility, Live Menu Bar indexing, or 60ms Apple Vision OCR, drafts context-aware replies using your Mac user identity, fills fields atomically, and hovers over **Send** for your final confirmation.

- **Deterministic Finder & System Automation**  
  - **Finder:** Create folders and files, batch-organize, rename, move, or trash items natively without fragile menu hunting.
  - **macOS Controls:** Toggle Wi-Fi (`CoreWLAN`), Dark Mode, Volume/Mute, Low Power Mode, Display Sleep, or jump straight to Settings panes.
  - **Direct Web Search:** Launch searches directly on Google, YouTube, GitHub, and Amazon.

- **Semantic Teach IndeX (Watch Once, Replay Anywhere)**  
  Record any multi-step workflow once. IndeX compiles it on save into a semantic playbook with natural aliases, dynamic parameter slots, precondition checks, 4-tier adaptive target lookup (Accessibility + Vision OCR), and hover-confirm safety guards on irreversible buttons.

- **Live Menu Bar Discovery**  
  Automatically indexes the active app's native Menu Bar so commands like *"add page numbers"* or *"export as PDF"* work across Mac apps without hardcoding.

---

## Controls

| Action | Trigger |
| :--- | :--- |
| **Voice Command** | Hold **Right Option (`⌥`)**, speak naturally, and release |
| **Text Command Bar** | Double-tap **Right Option (`⌥`)** (or click **Ask IndeX** in the Menu Bar) |
| **Answer IndeX Questions** | Type in the HUD reply bar or hold **Right Option (`⌥`)** to answer by voice |
| **Emergency Stop / Cancel** | Press **`Esc`** anytime (or move physical mouse away during cursor actions) |

---

## Requirements

- **macOS 14.0 (Sonoma)** or newer (macOS 15 Sequoia supported)
- **Apple Silicon Mac** (M1 / M2 / M3 / M4)
- **16 GB Unified Memory recommended** (runs a 4-bit 4B MLX model, ~2.3 GB)
- **Xcode 15+** *(only required if building from source)*

---

## Quick Install (Recommended)

1. Download **`IndeX.zip`** from the [Latest Release](https://github.com).
2. Unzip it and drag **`IndeX.app`** into your **Applications** folder.
3. Because v0.1 Beta is an indie open-source build without Apple notarization, run this once in Terminal so macOS allows it to open:
   ```bash
   xattr -cr /Applications/IndeX.app
   ```
   *(Alternatively, open **System Settings -> Privacy & Security** after launching and click **Open Anyway**).*
4. **First Launch Setup:**
   - Grant **Accessibility**, **Microphone**, **Speech Recognition**, and **Automation** permissions when prompted so IndeX can read UI elements, hear voice commands, and control apps.
   - Allow an internet connection on first launch while MLX downloads `Qwen3-4B-Instruct-2507-4bit` (~2.3 GB). Once cached, IndeX runs **100% offline**.

---

## Building From Source

1. **Clone the repository:**
   ```bash
   git clone https://github.com
   cd IndeX
   ```
2. **Open in Xcode:**
   ```bash
   open IndeX.xcodeproj
   ```
3. Wait for Swift Package Manager to resolve MLX dependencies, select your Mac as the run destination, and press **`Cmd + R`** to build and run.

---

## Known Limitations (v0.1 Beta)

- Works best in native macOS apps (Finder, Mail, Notes, Safari, System Settings) and standard web views.
- Non-native UI frameworks (such as Microsoft Word or heavy Electron apps) can expose limited Accessibility trees. Use **Semantic Teach IndeX** to record reliable workflows for those apps.
- Always keep `Esc` in mind (or move your mouse) if you want to immediately interrupt an automated cursor sequence.

---

## Roadmap

- [x] **Phase 1 (v0.1 Beta):** On-device MLX 4B orchestrator, Dynamic Island HUD, Highlight-to-Act, Gmail/Mail smart replies, Finder & system controls, and Semantic Teach IndeX.
- [ ] **Phase 2:** Browser DOM-to-Cursor Bridge for Safari & Chrome (live DOM + viewport coordinate fusion for near-100% web button and form precision).
- [ ] **Phase 3:** Local User Profile Vault & smart form-filling staging queue with Review & Approve guardrails.
- [ ] **Phase 4:** Shareable community skill playbooks for Semantic Teach IndeX.

---

## Contributing & License

Contributions, bug reports, and new deterministic macOS actions are welcome! Feel free to open an Issue or submit a Pull Request.

Released under the [MIT License](LICENSE).
