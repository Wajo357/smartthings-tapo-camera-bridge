local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local cosock = require "cosock"
local socket = require "cosock.socket"
local http = require "cosock.socket.http"
local ltn12 = require "ltn12"
http.TIMEOUT = 4
local json = require "st.json"

local CAP_PERSON = capabilities["yellowdrum27443.personDetection"]
local CAP_PET = capabilities["yellowdrum27443.petDetection"]
local CAP_VEHICLE = capabilities["yellowdrum27443.vehicleDetection"]
local CAP_LC = capabilities["yellowdrum27443.lineCrossingDetection"]
local CAP_TAMPER = capabilities["yellowdrum27443.cameraTamperingDetection"]
local CAP_SOUND = capabilities["yellowdrum27443.soundDetection"]
local CAP_NV = capabilities["yellowdrum27443.nightVisionMode"]
local CAP_COLOR_NV = capabilities["yellowdrum27443.colorNightVisionMode"]
local CAP_PTZ = capabilities["yellowdrum27443.ptzPreset"]

local HTTP_PORT = 5062
local UDP_PORT = 5063
local cached_ip = nil
local fail_count = 0

local PROFILE_MAP = {
  ["tapo-basic"] = "tapo-basic-v6",
  ["tapo-color"] = "tapo-color-v6",
  ["tapo-battery"] = "tapo-battery-v6",
  ["tapo-ptz"] = "tapo-ptz-v7"
}

local function emit_delta(device, key, val, event_obj, comp_id)
  local hold_ts = device:get_field("cmd_ts_" .. key) or 0
  if os.time() - hold_ts < 6 then return end
  local fk = "ev_" .. key
  if device:get_field(fk) == val then return end
  device:set_field(fk, val)
  if comp_id then
    if device.profile and device.profile.components and device.profile.components[comp_id] then
      device:emit_component_event(device.profile.components[comp_id], event_obj)
    end
  else
    device:emit_event(event_obj)
  end
end

local function discover_bridge(driver)
  for _, dev in ipairs(driver:get_devices()) do
    if dev.preferences and dev.preferences.bridgeIpOverride and dev.preferences.bridgeIpOverride ~= "" then
      cached_ip = dev.preferences.bridgeIpOverride
      return cached_ip
    end
  end
  if cached_ip then return cached_ip end

  local udp = socket.udp()
  if not udp then return nil end
  udp:setoption("broadcast", true)
  udp:settimeout(1.5)
  udp:sendto("TAPO_BRIDGE_DISCOVER", "255.255.255.255", UDP_PORT)
  local data = udp:receive()
  udp:close()
  if data then
    local ok, parsed = pcall(json.decode, data)
    if ok and parsed and parsed.ip then
      cached_ip = parsed.ip
      return cached_ip
    end
  end
  return nil
end

local function http_json(method, url, body_tbl)
  local resp_chunks = {}
  local req_body = body_tbl and json.encode(body_tbl) or nil
  local headers = { ["Accept"] = "application/json" }
  if req_body then
    headers["Content-Type"] = "application/json"
    headers["Content-Length"] = tostring(#req_body)
  end
  local _, code = http.request({
    url = url,
    method = method,
    headers = headers,
    source = req_body and ltn12.source.string(req_body) or nil,
    sink = ltn12.sink.table(resp_chunks)
  })
  if code == 200 then
    local ok, parsed = pcall(json.decode, table.concat(resp_chunks))
    if ok then return parsed end
  end
  return nil
end

local function apply_state(device, item)
  local target_prof = PROFILE_MAP[item.kind]
  if target_prof and device:get_field("applied_profile") ~= target_prof then
    device:try_update_metadata({ profile = target_prof })
    device:set_field("applied_profile", target_prof)
  end

  if item.online == false then
    if device:get_field("ev_online") ~= false then
      device:set_field("ev_online", false)
      device:offline()
    end
    return
  elseif device:get_field("ev_online") ~= true then
    device:set_field("ev_online", true)
    device:online()
  end

  local pwr = (item.power == "on") and "on" or "off"
  emit_delta(device, "power", pwr, pwr == "on" and capabilities.switch.switch.on() or capabilities.switch.switch.off())

  if device:supports_capability_by_id("yellowdrum27443.colorNightVisionMode", "main") then
    local nv = item.nightVision or "Smart Mode"
    emit_delta(device, "nv", nv, CAP_COLOR_NV.mode(nv))
  else
    local nv = item.nightVision or "Auto"
    emit_delta(device, "nv", nv, CAP_NV.mode(nv))
  end

  if device:supports_capability_by_id("yellowdrum27443.ptzPreset", "main") then
    local ptz = item.ptzPreset or "Preset 1"
    emit_delta(device, "ptz", ptz, CAP_PTZ.preset(ptz))
  end

  local mot = (item.motion == "active") and "active" or "inactive"
  emit_delta(device, "motion", mot, capabilities.motionSensor.motion(mot))

  local per = (item.person == "detected") and "Detected" or "Clear"
  emit_delta(device, "person", per, CAP_PERSON.person(per))

  if device:supports_capability_by_id("yellowdrum27443.petDetection", "main") then
    local pet = (item.pet == "detected") and "Detected" or "Clear"
    emit_delta(device, "pet", pet, CAP_PET.pet(pet))
  end

  if device:supports_capability_by_id("yellowdrum27443.vehicleDetection", "main") then
    local veh = (item.vehicle == "detected") and "Detected" or "Clear"
    emit_delta(device, "vehicle", veh, CAP_VEHICLE.vehicle(veh))
  end

  local lc = (item.lineCrossing == "detected") and "Detected" or "Clear"
  emit_delta(device, "lc", lc, CAP_LC.lineCrossing(lc))

  local tm = (item.tamper == "detected") and "Detected" or "Clear"
  emit_delta(device, "tamper", tm, CAP_TAMPER.tamper(tm))

  local snd = item.sound or "Clear"
  emit_delta(device, "sound", snd, CAP_SOUND.sound(snd))

  if type(item.battery) == "number" and device:supports_capability_by_id("battery", "main") then
    emit_delta(device, "battery", item.battery, capabilities.battery.battery(item.battery))
  end

  for _, comp_id in ipairs({ "spotlight", "autoTrack", "patrol", "autoAlarm", "led", "petEnabled" }) do
    local st = (item[comp_id] == "on") and "on" or "off"
    emit_delta(device, comp_id, st, st == "on" and capabilities.switch.switch.on() or capabilities.switch.switch.off(), comp_id)
  end
end

local EV_KEYS = {"online","power","nv","ptz","motion","person","pet","vehicle","lc","tamper","sound","battery","spotlight","autoTrack", "patrol","autoAlarm","led","petEnabled"}

local function clear_ev_fields(device)
  for _, k in ipairs(EV_KEYS) do
    device:set_field("ev_" .. k, nil)
  end
end

local EV_KEYS = {"online","power","nv","ptz","motion","person","pet","vehicle","lc","tamper","sound","battery","spotlight","autoTrack", "patrol","autoAlarm","led","petEnabled"}

local function clear_ev_fields(device)
  for _, k in ipairs(EV_KEYS) do
    device:set_field("ev_" .. k, nil)
  end
end

local function mark_all_offline(driver)
  fail_count = fail_count + 1
  if fail_count >= 10 then
    for _, dev in ipairs(driver:get_devices()) do
      clear_ev_fields(dev)
      dev:set_field("ev_online", false)
      dev:offline()
    end
  end
end

local function sync_all(driver)
  local ip = discover_bridge(driver)
  if not ip then
    mark_all_offline(driver)
    return
  end
  local res = http_json("GET", string.format("http://%s:%d/api/devices", ip, HTTP_PORT))
  if not res or not res.devices then
    cached_ip = nil
    mark_all_offline(driver)
    return
  end
  fail_count = 0
  local by_dni = {}
  for _, item in ipairs(res.devices) do
    by_dni["tapo-" .. item.id] = item
  end
  for _, dev in ipairs(driver:get_devices()) do
    local item = by_dni[dev.device_network_id]
    if item then
      apply_state(dev, item)
    end
  end
end

local function discovery_handler(driver, _opts, should_continue)
  local ip = discover_bridge(driver)
  if not ip then return end
  local res = http_json("GET", string.format("http://%s:%d/api/devices", ip, HTTP_PORT))
  if not res or not res.devices then return end

  local existing = {}
  for _, dev in ipairs(driver:get_devices()) do
    existing[dev.device_network_id] = true
  end

  for _, item in ipairs(res.devices) do
    if should_continue and not should_continue() then break end
    local dni = "tapo-" .. item.id
    local prof = PROFILE_MAP[item.kind] or "tapo-basic-v6"
    if not existing[dni] then
      driver:try_create_device({
        type = "LAN",
        device_network_id = dni,
        label = item.name or ("Tapo " .. (item.model or "Camera")),
        profile = prof,
        manufacturer = "TP-Link Tapo",
        model = item.model or "Tapo Camera"
      })
    end
  end
end

local function command_switch(driver, device, command)
  local on = (command.command == "on")
  local comp = command.component or "main"
  local st = on and "on" or "off"
  if comp == "main" then
    device:set_field("ev_power", st)
    device:set_field("cmd_ts_power", os.time())
    device:emit_event(on and capabilities.switch.switch.on() or capabilities.switch.switch.off())
  elseif device.profile and device.profile.components and device.profile.components[comp] then
    device:set_field("ev_" .. comp, st)
    device:set_field("cmd_ts_" .. comp, os.time())
    device:emit_component_event(device.profile.components[comp],
      on and capabilities.switch.switch.on() or capabilities.switch.switch.off())
  end
  cosock.spawn(function()
    local ip = discover_bridge(driver)
    if not ip then return end
    local did = device.device_network_id:gsub("^tapo%-", "")
    http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
      id = did,
      target = comp,
      state = st
    })
  end)
end

local function command_night_vision(driver, device, command)
  local mode = (command.args and (command.args.mode or command.args[1])) or "Auto"
  device:set_field("ev_nv", mode)
  device:set_field("cmd_ts_nv", os.time())
  if device:supports_capability_by_id("yellowdrum27443.colorNightVisionMode", "main") then
    device:emit_event(CAP_COLOR_NV.mode(mode))
  else
    device:emit_event(CAP_NV.mode(mode))
  end
  cosock.spawn(function()
    local ip = discover_bridge(driver)
    if not ip then return end
    local did = device.device_network_id:gsub("^tapo%-", "")
    http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
      id = did,
      target = "nightVision",
      mode = mode
    })
  end)
end

local function command_ptz_preset(driver, device, command)
  local preset = (command.args and (command.args.preset or command.args[1])) or "Preset 1"
  device:set_field("ev_ptz", preset)
  device:set_field("cmd_ts_ptz", os.time())
  device:emit_event(CAP_PTZ.preset(preset))
  cosock.spawn(function()
    local ip = discover_bridge(driver)
    if not ip then return end
    local did = device.device_network_id:gsub("^tapo%-", "")
    http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
      id = did,
      target = "ptzPreset",
      preset = preset
    })
  end)
end

local function device_init(driver, device)
  clear_ev_fields(device)
  device:set_field("applied_profile", nil)
  cosock.spawn(function() sync_all(driver) end)
end

local function device_info_changed(driver, device, event, args)
  clear_ev_fields(device)
  cosock.spawn(function() sync_all(driver) end)
end

local tapo_driver = Driver("tapo-camera-bridge", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_init,
    infoChanged = device_info_changed
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = command_switch,
      [capabilities.switch.commands.off.NAME] = command_switch
    },
    [CAP_NV.ID] = {
      [CAP_NV.commands.setMode.NAME] = command_night_vision
    },
    [CAP_COLOR_NV.ID] = {
      [CAP_COLOR_NV.commands.setMode.NAME] = command_night_vision
    },
    [CAP_PTZ.ID] = {
      [CAP_PTZ.commands.setPreset.NAME] = command_ptz_preset
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = function(driver)
        for _, d in ipairs(driver:get_devices()) do clear_ev_fields(d) end
        sync_all(driver)
      end
    }
  }
})

tapo_driver:call_on_schedule(3, function()
  sync_all(tapo_driver)
end, "tapo-poll")

tapo_driver:run()
