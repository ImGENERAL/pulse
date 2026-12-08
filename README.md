# PULSE for iPhone

Standalone companion for a WHOOP strap (4.0, 5.0, MG) plus Dexcom ONE+ glucose. No WHOOP app needed.

- Connects to the strap over Bluetooth, keeps the link in the background, pulls its history every 15 minutes and on open.
- Works out your own sleep, recovery (tuned on your WHOOP history if you import it) and strain from raw heart rate, beat intervals, temperature and motion.
- Reads Dexcom ONE+ glucose from Apple Health.
- Log habits with their time; the Impact tab shows how each one changes your next recovery, sleep and glucose.
- Sends everything to PULSE Hub on your PC (same Wi-Fi, or anywhere with Tailscale).

The WHOOP protocol details come from the open-source Goose project's notes (github.com/tigercraft4/goose). Unofficial; a WHOOP firmware update can break it.

## Build
GitHub Actions builds an unsigned `PULSE-unsigned.ipa` on every push (`.github/workflows/build.yml`), using XcodeGen (`project.yml`).

## Install from Windows
1. Download `PULSE-unsigned.ipa` from the latest Actions run (Artifacts) or Release.
2. Install Sideloadly (sideloadly.io) and iTunes for Windows (from apple.com, not the Microsoft Store), connect the iPhone by cable, trust the PC.
3. Drag the IPA into Sideloadly, enter your Apple ID, Start.
4. iPhone: Settings → General → VPN & Device Management → trust your Apple ID. Settings → Privacy & Security → Developer Mode → On (restart).
5. Free Apple ID: the app must be re-signed every 7 days. Turn on Sideloadly's auto-refresh, or use a paid Apple Developer account for 1 year.

## First run
- Allow Bluetooth and Apple Health (Blood Glucose).
- Dexcom ONE+ app → Connections → Apple Health → on.
- Import your WHOOP data export on the Data tab first: it gives years of history and tunes PULSE's recovery score to yours.
- Debug files: Files app → On My iPhone → PULSE → raw.
