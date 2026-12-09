# Claude Lens

Call Claude from Ray-Ban Meta glasses with a hand gesture instead of "Hey Meta".

| Gesture (in front of the glasses camera) | What happens |
| --- | --- |
| **Five-finger spread**: fingertips bunched together, then open wide | **Quick look**: takes a photo with the glasses and Claude says what you're looking at |
| **Double tap**: thumb taps index finger twice, other fingers apart | **Live session** on/off: talk normally; each time you speak, Claude also sees the latest camera frames |
| **Thumb glide**: thumb slides along the side of the index finger twice, staying in contact | **Translate mode** on/off: any non-English speech you hear is spoken back in English |
| **Point with your index finger, hold ~1 second** (other fingers curled) | **Solve**: answers the question you're pointing at (or every question in view) (math, English, any subject) and speaks the answers with brief steps, or checks your written answer and says where it went wrong |
| Capture button press / hold *(optional, see below)* | Quick look / live session |

Say "end session" to stop a live session by voice.

## How it works

The iPhone app uses Meta's Wearables Device Access Toolkit (DAT) to stream the glasses camera
(360p, 15 fps) to the phone. Apple's Vision hand-pose detection reads each frame and a small state
machine (`ClaudeLens/Gesture/HandGestureDetector.swift`) recognizes the two gestures. Claude is
called through the Messages API; answers are spoken through the glasses with iOS text-to-speech,
and the live session listens through the glasses mic with on-device speech recognition.

## Install (Windows PC + iPhone, no Mac needed)

The GitHub Actions workflow builds the app on a cloud Mac on every push to `main` and publishes
`ClaudeLens.ipa` as the **latest** release.

1. **Download** `ClaudeLens.ipa` from this repo's Releases page ("Latest build").
2. **Install Sideloadly** on your PC from sideloadly.io, plus iTunes and iCloud from Apple's
   website (not the Microsoft Store versions), which Sideloadly needs to talk to the iPhone.
3. Plug in the iPhone, open Sideloadly, drag in the `.ipa`, enter your Apple ID, click **Start**.
4. On the iPhone: **Settings → General → VPN & Device Management**, trust your Apple ID.
   Also turn on **Settings → Privacy & Security → Developer Mode** if iOS asks.
5. With a free Apple ID the app stops opening after **7 days**; re-run step 3 to refresh it.

## Set up the glasses

1. Meta AI app v254+ and glasses firmware v20+ are required.
2. **Developer Mode**: Meta AI app → Settings → App Info → tap the version number 5 times →
   turn on Developer Mode → Enable.
3. **Turn off "Hey Meta"** so Meta AI stops listening: Meta AI app → your glasses' settings
   gear → Meta AI → "Hey Meta" preferences → turn off "Hey Meta". (No app can fully replace
   Meta AI in the glasses; this switches off its wake word so Claude Lens is what you use.)
4. Open Claude Lens → **Connect my glasses** → approve in the Meta AI app.
5. Settings (gear) → paste your **Anthropic API key** (console.anthropic.com → API Keys).
6. Tap **Start watching**, approve camera access in the Meta AI app, and try the gestures.
   The on-screen readout shows `bunched`, `pinch`, `tap 1`, `fired` as it sees your hand.

## Optional: glasses buttons

The DAT **Inputs** capability (experimental) can send capture-button and touchpad presses to the
app. It needs the app registered in Meta's Wearables Developer Center with Inputs enabled; then
set `META_APP_ID` / `CLIENT_TOKEN` in `project.yml` and turn on Settings → Use glasses buttons.

## Things to know

- The glasses camera light stays on while the app is watching, and the glasses battery drains
  faster than normal.
- A single tap on the glasses touchpad pauses the camera stream (a DAT default); tap again to resume.
- Background use: the app plays silent audio so iOS keeps it running with the phone locked.
  Whether Meta's SDK keeps streaming frames while locked needs testing on your phone.
- Tune Settings → Gesture sensitivity if gestures misfire or don't register.

## Build locally (Mac)

```sh
brew install xcodegen && xcodegen generate && open ClaudeLens.xcodeproj
```
