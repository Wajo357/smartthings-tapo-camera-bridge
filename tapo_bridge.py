import asyncio
import json
import os
import socket
import threading
import time
from datetime import datetime, timezone
from aiohttp import web
from kasa import Discover, Credentials, Device
from pytapo import Tapo

HTTP_PORT = 5062
UDP_PORT = 5063
ALERT_HOLD_SECONDS = 20

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SECRETS_PATH = os.path.join(BASE_DIR, "tapo_secrets.json")

with open(SECRETS_PATH, "r") as f:
    SECRETS = json.load(f)

CREDS = Credentials(SECRETS["username"], SECRETS["password"])
CAMERAS = {}  # device_id -> dict with dev, ip, state, last_ts, active_until

def get_lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"
    finally:
        s.close()

ONVIF_WORKERS = set()

def _find_wsdl_dir():
    base = os.path.join(os.path.dirname(os.path.abspath(__file__)), "venv")
    for root, _, files in os.walk(base):
        if "devicemgmt.wsdl" in files:
            return root
    return None

def _onvif_listener_thread(entry):
    ip = entry["ip"]
    cam_user = SECRETS.get("camera_username")
    cam_pass = SECRETS.get("camera_password")
    wsdl_dir = _find_wsdl_dir()
    if not cam_user or not cam_pass or not wsdl_dir:
        return
    try:
        from onvif import ONVIFCamera
    except Exception:
        return

    time.sleep(2.0)
    announced = False
    while entry["id"] in CAMERAS:
        pullpoint = None
        try:
            cam = ONVIFCamera(ip, 2020, cam_user, cam_pass, wsdl_dir=wsdl_dir, adjust_time=True, no_cache=True)
            events = cam.create_events_service()
            sub = events.CreatePullPointSubscription({"InitialTerminationTime": "PT600S"})
            pullpoint = cam.create_pullpoint_service(sub.SubscriptionReference.Address._value_1)
            sub_ts = time.time()
            if not announced:
                print(f"[ONVIF] Subscribed (<1s alerts) -> {entry['name']} ({ip})")
                announced = True
            while entry["id"] in CAMERAS and (time.time() - sub_ts) < 480:
                try:
                    resp = pullpoint.PullMessages({"Timeout": "PT5S", "MessageLimit": 100})
                    entry["onvif_alive_ts"] = time.time()
                    entry["online"] = True
                    entry["fail_count"] = 0
                except Exception as pe:
                    if "RemoteDisconnected" in str(pe) or "timed out" in str(pe).lower():
                        entry["onvif_alive_ts"] = time.time()
                        entry["online"] = True
                        entry["fail_count"] = 0
                    if "Fault" in type(pe).__name__ or "InvalidArgs" in str(pe) or "ResourceUnknown" in str(pe):
                        raise
                    continue
                for msg in getattr(resp, "NotificationMessage", []) or []:
                    items = {el.get("Name"): str(el.get("Value")).lower() for el in msg.Message._value_1.findall(".//{*}SimpleItem")}
                    if items.get("IsMotion") == "true" or items.get("State") == "true":
                        was_active = (entry.get("motion") == "active")
                        entry["motion"] = "active"
                        entry["onvif_motion_ts"] = time.time()
                        if not was_active:
                            print(f"[ONVIF Instant] {entry['name']} Motion -> active")
                    elif items.get("IsMotion") == "false" and time.time() - entry.get("onvif_motion_ts", 0.0) > 10.0:
                        entry["motion"] = "inactive"
                    if items.get("IsPeople") == "false" or items.get("IsPerson") == "false":
                        if time.time() - entry.get("onvif_motion_ts", 0.0) > 10.0:
                            entry["person"] = "clear"
                    elif items.get("IsPeople") == "true" or items.get("IsPerson") == "true":
                        was_person = (entry.get("person") == "detected")
                        entry["motion"] = "active"
                        entry["person"] = "detected"
                        entry["onvif_motion_ts"] = time.time()
                        entry["onvif_person_ts"] = time.time()
                        if not was_person:
                            print(f"[ONVIF Instant] {entry['name']} Person -> detected")
        except Exception as e:
            msg_str = str(e)
            if "Connection refused" in msg_str or "111" in msg_str:
                time.sleep(300)
            else:
                time.sleep(15)
        finally:
            if pullpoint is not None:
                try:
                    pullpoint.Unsubscribe()
                except Exception:
                    pass

def udp_beacon():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("0.0.0.0", UDP_PORT))
    while True:
        try:
            data, addr = sock.recvfrom(1024)
            if b"TAPO_BRIDGE_DISCOVER" in data:
                payload = json.dumps({
                    "service": "tapo-lan-bridge",
                    "ip": get_lan_ip(),
                    "port": HTTP_PORT
                }).encode("utf-8")
                sock.sendto(payload, addr)
        except Exception:
            time.sleep(0.5)

def classify_kind(model):
    m = (model or "").upper()
    if "C520" in m or "C510" in m or "C500" in m:
        return "tapo-ptz"
    if "C425" in m or "C420" in m or "C400" in m:
        return "tapo-battery"
    if any(k in m for k in ("C120", "C310", "C320", "C325")):
        return "tapo-color"
    return "tapo-basic"

def read_pytapo_status(ip, kind):
    with get_pytapo_lock(ip):
        try:
            return _read_pytapo_locked(ip, kind, strict=True)
        except Exception:
            PYTAPO_CLIENTS.pop(ip, None)
            return _read_pytapo_locked(ip, kind, strict=False)

def _read_pytapo_locked(ip, kind, strict=False):
    nv = "Smart Mode" if kind in ("tapo-ptz", "tapo-color") else "Auto"
    spot = "off"
    alarm = None
    track = None
    patrol = None
    try:
        t = get_pytapo(ip)
    except Exception:
        if strict: raise
        return nv, spot, alarm, track, patrol

    try:
        if kind in ("tapo-ptz", "tapo-color"):
            cfg = t.getNightVisionModeConfig()
            raw = cfg.get("image", {}).get("switch", {}).get("night_vision_mode", "md_night_vision")
            rev = {"md_night_vision": "Smart Mode", "wtl_night_vision": "Full-Color Mode", "inf_night_vision": "Infrared Mode"}
            nv = rev.get(raw, "Smart Mode")
        else:
            raw = t.getDayNightMode()
            rev = {"auto": "Auto", "off": "Day", "on": "Night"}
            nv = rev.get(raw, "Auto")
    except Exception:
        pass

    if kind == "tapo-ptz":
        try:
            ws = t.getWhitelampStatus()
            spot = "on" if str(ws.get("status", 0)) == "1" else "off"
        except Exception:
            if strict: raise
        try:
            track_on = False
            try:
                tt = t.getAutoTrackTarget()
                tinfo = tt.get("target_track", {}).get("target_track_info", tt) if isinstance(tt, dict) else {}
                if str(tinfo.get("enabled", "off")).lower() == "on":
                    track_on = True
            except Exception:
                pass
            try:
                st = t.getSmartTrackConfig()
                sinfo = st.get("smart_track", {}).get("smart_track_info", {}) if isinstance(st, dict) else {}
                if any(str(v).lower() == "on" for v in sinfo.values()):
                    track_on = True
            except Exception:
                pass
            track = "on" if track_on else "off"
        except Exception:
            if strict: raise
        try:
            cr = t.getCruise()
            act = cr.get("patrol", {}).get("patrol", {}).get("action", "") if isinstance(cr, dict) else ""
            patrol = "on" if str(act).lower() in ("patrolling", "on", "running") else "off"
        except Exception:
            if strict: raise

    try:
        ac = t.getAlertConfig()
        info = ac.get("msg_alarm", {}).get("chn1_msg_alarm_info") or ac.get("msg_alarm", {})
        alarm = "on" if str(info.get("enabled", "off")).lower() == "on" else "off"
    except Exception:
        pass

    return nv, spot, alarm, track, patrol

def read_initial_nv(ip, kind):
    return read_pytapo_status(ip, kind)[0]

def clear_all_sensors(entry):
    entry["onvif_motion_ts"] = 0.0
    entry["onvif_person_ts"] = 0.0
    entry["active_until"] = 0.0
    entry["motion"] = "inactive"
    entry["person"] = "clear"
    entry["pet"] = "clear"
    entry["vehicle"] = "clear"
    entry["lineCrossing"] = "clear"
    entry["tamper"] = "clear"
    entry["sound"] = "Clear"

def parse_alert_category(raw_type):
    t = str(raw_type or "").lower().strip()
    if not t or t == "none":
        return None
    if "person" in t or "human" in t:
        return "person"
    if "pet" in t or "animal" in t:
        return "pet"
    if "vehicle" in t or "car" in t:
        return "vehicle"
    if "line" in t or "cross" in t:
        return "Line Crossing"
    if "baby" in t or "cry" in t:
        return "Baby Cry"
    if "bark" in t:
        return "Bark"
    if "meow" in t:
        return "Meow"
    if "glass" in t:
        return "Glass Break"
    if "tamper" in t or "block" in t or "shelter" in t:
        return "tamper"
    return "motion"

async def discover_cameras():
    found = await Discover.discover(credentials=CREDS)
    for ip, dev in found.items():
        if dev.device_type != Device.Type.Camera:
            await dev.disconnect()
            continue
        try:
            await dev.update()
            for opt_mod in ("BabyCryDetection", "BarkDetection", "MeowDetection", "GlassDetection"):
                dev.modules.pop(opt_mod, None)
            did = dev.device_id
            model = dev.model or "TapoCam"
            kind = classify_kind(model)
            feats = {k: v.value for k, v in dev.features.items()}
            bat = int(feats["battery_level"]) if "battery_level" in feats and feats["battery_level"] is not None else None
            if did not in CAMERAS:
                nv0, spot0, alarm0, track0, patrol0 = await asyncio.to_thread(read_pytapo_status, ip, kind)
                CAMERAS[did] = {
                    "dev": dev,
                    "ip": ip,
                    "id": did,
                    "name": dev.alias or f"Tapo {model}",
                    "model": model,
                    "kind": kind,
                    "online": True,
                    "power": "on" if feats.get("state", True) else "off",
                    "spotlight": spot0 or "off",
                    "autoAlarm": alarm0 or "off",
                    "autoTrack": track0 or "off",
                    "patrol": patrol0 or "off",
                    "led": "on" if feats.get("led", True) else "off",
                    "petEnabled": "on" if feats.get("pet_detection", True) else "off",
                    "nightVision": nv0,
                    "ptzPreset": "Preset 1",
                    "motion": "inactive",
                    "person": "clear",
                    "pet": "clear",
                    "vehicle": "clear",
                    "lineCrossing": "clear",
                    "tamper": "clear",
                    "sound": "Clear",
                    "battery": bat,
                    "last_ts": str(feats.get("last_alert_timestamp") or ""),
                    "last_seen": time.time(),
                    "last_bat_poll": 0.0,
                    "active_until": 0.0,
                }
                print(f"[Discovered] {CAMERAS[did]['name']} ({model}, {kind}) @ {ip}")
            if kind != "tapo-battery" and did not in ONVIF_WORKERS:
                ONVIF_WORKERS.add(did)
                threading.Thread(target=_onvif_listener_thread, args=(CAMERAS[did],), daemon=True).start()
            else:
                CAMERAS[did]["dev"] = dev
                CAMERAS[did]["ip"] = ip
                CAMERAS[did]["online"] = True
        except Exception as e:
            print(f"[Skip] {ip}: {e}")
            try:
                await dev.disconnect()
            except Exception:
                pass

POLL_SEM = asyncio.Semaphore(4)

async def _poll_one_camera(entry, now):
    if entry["kind"] == "tapo-battery":
        if entry["active_until"] > 0 and now >= entry["active_until"]:
            entry["active_until"] = 0.0
            if time.time() - entry.get("onvif_motion_ts", 0.0) > 15.0:
                    entry["motion"] = "inactive"
            entry["person"] = "clear"
            entry["pet"] = "clear"
            entry["vehicle"] = "clear"
            entry["lineCrossing"] = "clear"
            entry["tamper"] = "clear"
            entry["sound"] = "Clear"
        if now - entry.get("last_bat_poll", 0.0) < 60.0:
            return
        entry["last_bat_poll"] = now

    if entry.get("onvif_motion_ts", 0.0) > 0 and (now - entry["onvif_motion_ts"]) > 15.0 and now >= entry.get("active_until", 0.0):
        entry["onvif_motion_ts"] = 0.0
        entry["onvif_person_ts"] = 0.0
        entry["motion"] = "inactive"
        entry["person"] = "clear"

    if entry["kind"] != "tapo-battery" and (now - entry.get("onvif_alive_ts", 0.0)) < 30.0:
        if (now - entry.get("last_kasa_poll", 0.0)) < 10.0:
            return
    entry["last_kasa_poll"] = now
    dev = entry["dev"]
    async with POLL_SEM:
        try:
            await asyncio.wait_for(dev.update(), timeout=6.0)
            feats = {k: v.value for k, v in dev.features.items()}
            entry["fail_count"] = 0
            entry["online"] = True
            entry["last_seen"] = now
            entry["power"] = "on" if feats.get("state", True) else "off"
            if entry["power"] == "off":
                clear_all_sensors(entry)
            if "battery_level" in feats and feats["battery_level"] is not None:
                entry["battery"] = int(feats["battery_level"])
            if "led" in feats:
                entry["led"] = "on" if feats["led"] else "off"
            if "pet_detection" in feats:
                entry["petEnabled"] = "on" if feats["pet_detection"] else "off"

            ts = str(feats.get("last_alert_timestamp") or "")
            atype = feats.get("last_alert_type")
            if ts and ts != "None" and ts != entry["last_ts"]:
                entry["last_ts"] = ts
                cat = parse_alert_category(atype)
                entry["motion"] = "active"
                if cat == "person" or (now - entry.get("onvif_person_ts", 0.0)) < 15.0:
                    entry["person"] = "detected"
                else:
                    entry["person"] = "clear"
                entry["pet"] = "detected" if cat == "pet" else "clear"
                entry["vehicle"] = "detected" if cat == "vehicle" else "clear"
                entry["lineCrossing"] = "detected" if cat == "Line Crossing" else "clear"
                entry["tamper"] = "detected" if cat == "tamper" else "clear"
                entry["sound"] = cat if cat in ("Baby Cry", "Bark", "Meow", "Glass Break") else "Clear"
                entry["active_until"] = now + ALERT_HOLD_SECONDS
                print(f"[Alert] {entry['name']}: type={atype} -> cat={cat} ({ts})")
            elif entry["active_until"] > 0 and now >= entry["active_until"]:
                entry["active_until"] = 0.0
                if time.time() - entry.get("onvif_motion_ts", 0.0) > 15.0:
                    entry["motion"] = "inactive"
                entry["person"] = "clear"
                entry["pet"] = "clear"
                entry["vehicle"] = "clear"
                entry["lineCrossing"] = "clear"
            entry["tamper"] = "clear"
            entry["sound"] = "Clear"
        except Exception as e:
            if (now - entry.get("onvif_alive_ts", 0.0)) < 30.0:
                entry["online"] = True
            elif entry["kind"] == "tapo-battery" and (now - entry.get("last_seen", now)) < 86400:
                entry["online"] = True
            else:
                entry["fail_count"] = entry.get("fail_count", 0) + 1
                if entry["fail_count"] >= 2:
                    entry["online"] = False
                    print(f"[Poll Error] {entry['name']}: {type(e).__name__}")

async def discovery_loop():
    while True:
        try:
            await discover_cameras()
        except Exception as e:
            print(f"[Discover Error] {e}")
        await asyncio.sleep(300 if CAMERAS else 10)

async def poll_loop():
    while True:
        now = time.time()
        if CAMERAS:
            await asyncio.gather(*(_poll_one_camera(entry, now) for entry in list(CAMERAS.values())))
        await asyncio.sleep(2.5)

PYTAPO_CLIENTS = {}
PYTAPO_LOCKS = {}
USER_CMD_COUNT = 0

def get_pytapo_lock(ip):
    if ip not in PYTAPO_LOCKS:
        PYTAPO_LOCKS[ip] = threading.Lock()
    return PYTAPO_LOCKS[ip]

def get_pytapo(ip):
    if ip not in PYTAPO_CLIENTS:
        PYTAPO_CLIENTS[ip] = Tapo(ip, "admin", SECRETS["password"])
    return PYTAPO_CLIENTS[ip]

def run_pytapo_cmd(ip, action, val):
    global USER_CMD_COUNT
    USER_CMD_COUNT += 1
    try:
        with get_pytapo_lock(ip):
            _run_pytapo_locked(ip, action, val)
    finally:
        USER_CMD_COUNT -= 1

def _run_pytapo_locked(ip, action, val):
    try:
        t = get_pytapo(ip)
        _exec_pytapo(t, action, val)
    except Exception:
        PYTAPO_CLIENTS.pop(ip, None)
        t = get_pytapo(ip)
        _exec_pytapo(t, action, val)

def _exec_pytapo(t, action, val):
    if action == "spotlight":
        on = bool(val)
        st = t.getWhitelampStatus()
        cur = str(st.get("status", 0)) == "1"
        if cur != on:
            t.reverseWhitelampStatus()
    elif action == "autoAlarm":
        t.setAlarm(bool(val))
    elif action == "patrol":
        t.setPatrolStatus(bool(val))
    elif action == "autoTrack":
        t.setSmartTrackConfig("person", bool(val))
    elif action == "autoAlarm":
        t.setAlarm(bool(val))
    elif action == "autoTrack":
        t.setSmartTrackConfig("person", bool(val))
    elif action == "autoAlarm":
        t.setAlarm(bool(val))
    elif action == "autoTrack":
        on = bool(val)
        t.setAutoTrackTarget(on)
        try:
            t.setSmartTrackConfig("person", on)
        except Exception:
            pass
    elif action == "nightVision":
        label = str(val).strip()
        nv_map = {
            "Smart Mode": "md_night_vision",
            "Full-Color Mode": "wtl_night_vision",
            "Infrared Mode": "inf_night_vision",
        }
        if label in nv_map:
            try:
                t.setNightVisionModeConfig(nv_map[label])
                return
            except Exception:
                pass
        dn_map = {
            "Auto": "auto",
            "Smart Mode": "auto",
            "Day": "off",
            "Full-Color Mode": "off",
            "Night": "on",
            "Infrared Mode": "on",
        }
        t.setDayNightMode(dn_map.get(label, "auto"))
    elif action == "ptzPreset":
        pid = str(val).replace("Preset", "").strip() or "1"
        t.setPreset(pid)

async def handle_health(request):
    return web.json_response({"ok": True, "cameras": len(CAMERAS)})

async def handle_devices(request):
    items = []
    for did, e in CAMERAS.items():
        items.append({
            "id": e["id"],
            "name": e["name"],
            "model": e["model"],
            "kind": e["kind"],
            "online": e["online"],
            "power": e["power"],
            "spotlight": e["spotlight"],
            "autoAlarm": e["autoAlarm"],
            "autoTrack": e.get("autoTrack", "off"),
            "patrol": e.get("patrol", "off"),
            "led": e["led"],
            "petEnabled": e["petEnabled"],
            "nightVision": e["nightVision"],
            "ptzPreset": e["ptzPreset"],
            "motion": e["motion"],
            "person": e["person"],
            "pet": e["pet"],
            "vehicle": e["vehicle"],
            "lineCrossing": e["lineCrossing"],
            "tamper": e["tamper"],
            "sound": e["sound"],
            "battery": e["battery"],
        })
    return web.json_response({"devices": items})

async def handle_command(request):
    data = await request.json()
    did = str(data.get("id") or "")
    target = str(data.get("target") or "main")
    state = str(data.get("state") or "").lower()
    on = (state == "on")
    entry = CAMERAS.get(did)
    if not entry:
        await discover_cameras()
        entry = CAMERAS.get(did)
    if not entry:
        return web.json_response({"ok": False, "error": "Camera not found"}, status=404)

    entry["last_cmd_ts"] = time.time()
    try:
        if target == "main":
            await entry["dev"].set_state(on)
            entry["power"] = "on" if on else "off"
            if not on:
                clear_all_sensors(entry)
            print(f"[Cmd] {entry['name']} Privacy/Power -> {entry['power']}")
        elif target in ("spotlight", "autoAlarm", "autoTrack", "patrol"):
            entry[target] = "on" if on else "off"
            async def _bg_bool(ent, act, desired):
                for attempt in range(2):
                    try:
                        await asyncio.to_thread(run_pytapo_cmd, ent["ip"], act, desired)
                        ent["last_cmd_ts"] = time.time()
                        return
                    except Exception as ex:
                        if attempt == 1:
                            print(f"[Cmd Error] {ent['name']} ({act}): {ex}")
                        await asyncio.sleep(1.0)
            asyncio.create_task(_bg_bool(entry, target, on))
            print(f"[Cmd] {entry['name']} {target} -> {entry[target]}")
        elif target == "nightVision":
            mode_label = str(data.get("mode") or "Auto")
            entry["nightVision"] = mode_label
            async def _bg_nv(ent, mode_val):
                for attempt in range(2):
                    try:
                        await asyncio.to_thread(run_pytapo_cmd, ent["ip"], "nightVision", mode_val)
                        ent["last_cmd_ts"] = time.time()
                        return
                    except Exception as ex:
                        if attempt == 1:
                            print(f"[Cmd Error] {ent['name']} (nightVision): {ex}")
                        await asyncio.sleep(1.0)
            asyncio.create_task(_bg_nv(entry, mode_label))
            print(f"[Cmd] {entry['name']} Night Vision -> {mode_label}")
            return web.json_response({"ok": True, "id": did, "target": target, "mode": mode_label})
        elif target == "led":
            mod = entry["dev"].modules.get("Led")
            if mod:
                await mod.set_led(on)
            entry["led"] = "on" if on else "off"
            print(f"[Cmd] {entry['name']} Status LED -> {entry['led']}")
        elif target == "petEnabled":
            mod = entry["dev"].modules.get("PetDetection")
            if mod:
                await mod.set_enabled(on)
            entry["petEnabled"] = "on" if on else "off"
            print(f"[Cmd] {entry['name']} Pet Detection Armed -> {entry['petEnabled']}")
        elif target == "ptzPreset":
            preset_label = str(data.get("preset") or "Preset 1")
            entry["ptzPreset"] = preset_label
            async def _bg_ptz(ent, p_val):
                for attempt in range(2):
                    try:
                        await asyncio.to_thread(run_pytapo_cmd, ent["ip"], "ptzPreset", p_val)
                        ent["last_cmd_ts"] = time.time()
                        return
                    except Exception as ex:
                        if attempt == 1:
                            print(f"[Cmd Error] {ent['name']} (ptzPreset): {ex}")
                        await asyncio.sleep(1.0)
            asyncio.create_task(_bg_ptz(entry, preset_label))
            print(f"[Cmd] {entry['name']} PTZ Preset -> {preset_label}")
            return web.json_response({"ok": True, "id": did, "target": target, "preset": preset_label})
        return web.json_response({"ok": True, "id": did, "target": target, "state": "on" if on else "off"})
    except Exception as err:
        print(f"[Cmd Error] {entry['name']} ({target}): {err}")
        return web.json_response({"ok": False, "error": str(err)}, status=500)

EXT_SEM = asyncio.Semaphore(2)

async def _sync_one_ext(entry):
    if USER_CMD_COUNT > 0 or entry["kind"] == "tapo-battery":
        return
    if time.time() - entry.get("last_cmd_ts", 0.0) < 5.0:
        return
    async with EXT_SEM:
        if USER_CMD_COUNT > 0:
            return
        try:
            t_start = time.time()
            nv_val, spot_val, alarm_val, track_val, patrol_val = await asyncio.to_thread(read_pytapo_status, entry["ip"], entry["kind"])
            if entry.get("last_cmd_ts", 0.0) > t_start - 2.0:
                return
            entry["nightVision"] = nv_val
            if entry["kind"] == "tapo-ptz":
                entry["spotlight"] = spot_val
                if track_val is not None:
                    entry["autoTrack"] = track_val
                if patrol_val is not None:
                    entry["patrol"] = patrol_val
            if alarm_val is not None:
                entry["autoAlarm"] = alarm_val
        except Exception as e:
            if entry['kind'] == 'tapo-ptz':
                print(f'[ExtSync Error] {entry["name"]}: {e}')
        await asyncio.sleep(0.5)

async def ext_sync_loop():
    await asyncio.sleep(10)
    while True:
        if CAMERAS and USER_CMD_COUNT == 0:
            await asyncio.gather(*(_sync_one_ext(entry) for entry in list(CAMERAS.values())))
        await asyncio.sleep(10)

async def main():
    threading.Thread(target=udp_beacon, daemon=True).start()
    asyncio.create_task(discovery_loop())
    asyncio.create_task(poll_loop())
    asyncio.create_task(ext_sync_loop())
    app = web.Application()
    app.router.add_get("/health", handle_health)
    app.router.add_get("/api/devices", handle_devices)
    app.router.add_post("/api/command", handle_command)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "0.0.0.0", HTTP_PORT)
    await site.start()
    print(f"Tapo LAN Bridge listening on HTTP :{HTTP_PORT} / UDP :{UDP_PORT}")
    while True:
        await asyncio.sleep(3600)

if __name__ == "__main__":
    asyncio.run(main())
