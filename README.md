# Unofficial LAN Bridge for Tapo Cameras & SmartThings

Community-built bridge running on a Raspberry Pi or always-on Linux machine (`tapo_bridge.py`, HTTP `:5062` / UDP `:5063`) paired with a SmartThings Edge LAN driver (`edge-driver/`) for TP-Link Tapo Wi-Fi, Color Night Vision, Battery, and Pan/Tilt (PTZ) Cameras (`C110`, `C120`, `C425`, `C520WS`, etc.).

> **Disclaimer:** This is an unofficial, independent project and is not affiliated with, endorsed by, or supported by TP-Link, Tapo, or Samsung SmartThings.

---

## Features
- **100% Local LAN Execution (~50–150 ms Control Latency):** Communicates directly with Tapo cameras on your local subnet using `python-kasa` and `pytapo`—zero Tapo cloud round-trips required for commands or detections.
- **Dedicated AI, Tripwire, Tamper & Sound Sensors:**
  - **Motion Sensor (`motionSensor`):** Standard binary motion sensor (`active` / `inactive`) compatible with **SmartThings Home Monitor (STHM)**.
  - **Person Detection:** `Detected` / `Clear`
  - **Pet / Animal Detection:** `Detected` / `Clear` *(supported on `C120`, `C425`, `C520WS`)*
  - **Vehicle Detection:** `Detected` / `Clear` *(supported on `C120`, `C425`, `C520WS`)*
  - **Line Crossing Detection:** `Detected` / `Clear` (configure virtual tripwires in the Tapo app under *Device Settings → Detection → Line-Crossing Detection*)
  - **Camera Tampering Detection:** `Detected` / `Clear`
  - **Sound Detection:** `Clear`, `Baby Cry`, `Bark`, `Meow`, `Glass Break`
- **Two-Way Synced Camera Controls & Settings:**
  - **Camera Power / Privacy Mode (`switch`):** Turn camera active (`On`) or enable Privacy Mode (`Off`).
  - **Model-Specific Night Vision Mode:**
    - **Color / Spotlight Cameras (`C120`, `C520WS`):** `Smart Mode`, `Full-Color Mode`, `Infrared Mode`
    - **IR Cameras (`C110`, `C425`):** `Auto`, `Day`, `Night`
  - **Motion Alarm Armed (`switch`):** Arm or disarm the camera's built-in motion-triggered siren/alarm.
  - **Status LED (`switch`):** Turn the front status indicator LED on or off (ideal for bedtime or movie night Routines).
  - **Pet Detection Armed (`switch`):** Enable or disable on-camera Pet AI detection dynamically *(supported on `C120`, `C425`, `C520WS`)*.
- **Model-Specific Hardware Support:**
  - **Pan/Tilt Cameras (`C520WS` / `tapo-ptz-v6`):** Adds **PTZ Preset** selector (`Preset 1` – `Preset 8`), **Spotlight / Floodlight** `switch`, and **Auto-Tracking** `switch`.
  - **Battery Cameras (`C425` / `tapo-battery-v6`):** Adds live **Battery** percentage (`0–100%`) and sleep-aware polling so battery cameras stay online between wake events without draining battery life.
- **Zero-Config LAN Discovery & Offline Watchdog:** Auto-discovers Tapo cameras on your subnet and auto-discovers the Pi bridge via UDP broadcast on port `5063`. Marks devices offline if the bridge becomes unreachable and automatically migrates existing devices in-place across driver updates without breaking Routines.

*(Note: Live video streaming is not supported in SmartThings LAN Edge drivers. You can keep the official Tapo Cloud-to-Cloud integration linked alongside this driver if you want live video feeds in the SmartThings app.)*

---

## SmartThings Home Monitor (STHM) Integration
- **Motion & Switches:** Each camera's **Motion Sensor** and **Switch** components appear natively inside **SmartThings Home Monitor → Security** as motion triggers and alarm response actions.
- **Person-Only Intrusion Alerts:** Because SmartThings Home Monitor only lists standard `motionSensor` devices in its built-in sensor picker, you can trigger STHM alerts exclusively on **Person Detection** (ignoring wind, shadows, or pets) by linking a Virtual Motion Sensor via a SmartThings Routine (*If Camera → Person Detection: Detected → Set Virtual Motion Sensor to Active*).

---

## Prerequisites
1. **SmartThings Hub** (V2, V3, Aeotec Smart Home Hub, or Station) on the same local network as your Raspberry Pi.
2. **Tapo App Settings:**
   - Enable **Third-Party Compatibility** in the Tapo app (**Me → Third-Party Services → Third-Party Compatibility → ON**).
   - Disable **Two-Step Verification** on your TP-Link ID if enabled (**Me → View Account → Two-Step Verification → OFF**), as local TPAP/PAKE authentication requires standard password verification.
   - Reboot any older camera models once after enabling Third-Party Compatibility if they do not immediately respond on port `443`.
3. **Raspberry Pi or Linux Host** running Python 3.9+ (Python 3.11 recommended).

---

## Quick Setup Guide

### Step 1: Install the SmartThings Edge Driver
1. Enroll your SmartThings Hub in the [**Wajo357 SmartThings Edge Drivers**](https://smartthings.com/invite/WnlLK5ZN3B2K) channel and install **Unofficial LAN Bridge for Tapo Cameras** onto your hub.
   *(Developers can also package and install `edge-driver/` directly using the SmartThings CLI.)*

### Step 2: Set Up the Raspberry Pi Bridge
Clone this repository on your Raspberry Pi and run the interactive installer:

```bash
git clone https://github.com/Wajo357/smartthings-tapo-camera-bridge.git ~/tapo-lan-bridge
cd ~/tapo-lan-bridge
./install.sh
```

During `./install.sh`:
1. Enter your **TP-Link / Tapo Cloud email and password** when prompted—credentials are saved locally to `tapo_secrets.json` (`chmod 600`) and excluded from Git.
2. The installer creates a Python virtual environment, installs dependencies (with automatic OpenSSL 1.1 compatibility fallback for older Raspberry Pi OS releases), and enables `tapo-bridge.service` on HTTP port `5062` / UDP port `5063`.

### Step 3: Discover Cameras in SmartThings
1. Open the **SmartThings** mobile app.
2. Tap **`+` (top-right) → Add device → Scan for nearby devices**.
3. Within ~5 seconds, all discovered Tapo cameras will appear automatically with their model-appropriate controls and AI detection sensors.

---

## Sample SmartThings Routines

### 1. Pet / Animal Detected in Yard → Alert or Turn On Lights
- **If:** **Garden Cam** → *Pet Detection: Detected*
- **Then:** Send push notification *"Animal detected in the yard"* or turn on patio lights.

### 2. Arm Camera Motion Sirens When Away
- **If:** **Ring Alarm** (or Location Mode) → *Armed Away*
- **Then:** Turn **ON** **Motion Alarm Armed** on outdoor Tapo cameras.

### 3. Bedtime Indoor Privacy & Status LED Off
- **If:** Time → *11:00 PM* (or Location Mode → *Night*)
- **Then:** Turn **OFF** **Status LED** (or turn **OFF** main camera switch for Privacy Mode) on indoor cameras.

### 4. Move Pan/Tilt Camera Preset & Enable Auto-Tracking on Sensor Trigger
- **If:** **Gate / Door Sensor** → *Open*
- **Then:** **Coop Cam** (`C520WS`) → *PTZ Preset: Preset 1* and turn **ON** **Auto-Tracking**.

---

## Troubleshooting
- **Camera skipped during discovery:** Confirm **Third-Party Compatibility** is turned ON in the Tapo app and reboot the camera once.
- **Devices not found during SmartThings Scan:** Verify the service is running with `sudo systemctl status tapo-bridge.service` and confirm UDP port `5063` / TCP port `5062` are open. If your SmartThings Hub and Pi are on different VLANs, open any Tapo camera in SmartThings → **Settings (⋮)** and enter your Pi's IP under **Tapo Bridge IP Override**.
- **View live bridge logs:** `sudo journalctl -u tapo-bridge.service -f`

---

## License

This project is licensed under the **MIT License** — see the [LICENSE](LICENSE) file for details. Provided "as is", without warranty of any kind.
