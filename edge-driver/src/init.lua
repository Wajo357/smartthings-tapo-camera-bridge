local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local cosock = require "cosock"
local socket = require "cosock.socket"
local http = require "cosock.socket.http"
local ltn12 = require "ltn12"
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
  ["tapo-ptz"] = "tapo-ptz-v6"
}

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

  local sig = table.concat({
    tostring(item.online),
    tostring(item.power),
    tostring(item.spotlight),
    tostring(item.autoAlarm),
    tostring(item.autoTrack),
    tostring(item.led),
    tostring(item.petEnabled),
    tostring(item.nightVision),
    tostring(item.ptzPreset),
    tostring(item.motion),
    tostring(item.person),
    tostring(item.pet),
    tostring(item.vehicle),
    tostring(item.lineCrossing),
    tostring(item.tamper),
    tostring(item.sound),
    tostring(item.battery)
  }, "|")

  if device:get_field("last_sig") == sig then
    return
  end
  device:set_field("last_sig", sig)

  if item.online == false then
    device:offline()
    return
  else
    device:online()
  end

  device:emit_event(item.power == "on" and capabilities.switch.switch.on() or capabilities.switch.switch.off())
  if device:supports_capability_by_id("yellowdrum27443.colorNightVisionMode") then
    device:emit_event(CAP_COLOR_NV.mode(item.nightVision or "Smart Mode"))
  else
    device:emit_event(CAP_NV.mode(item.nightVision or "Auto"))
  end
  if device:supports_capability_by_id("yellowdrum27443.ptzPreset") then
    device:emit_event(CAP_PTZ.preset(item.ptzPreset or "Preset 1"))
  end
  device:emit_event(capabilities.motionSensor.motion(item.motion == "active" and "active" or "inactive"))
  device:emit_event(CAP_PERSON.person(item.person == "detected" and "Detected" or "Clear"))
  device:emit_event(CAP_PET.pet(item.pet == "detected" and "Detected" or "Clear"))
  device:emit_event(CAP_VEHICLE.vehicle(item.vehicle == "detected" and "Detected" or "Clear"))
  device:emit_event(CAP_LC.lineCrossing(item.lineCrossing == "detected" and "Detected" or "Clear"))
  device:emit_event(CAP_TAMPER.tamper(item.tamper == "detected" and "Detected" or "Clear"))
  device:emit_event(CAP_SOUND.sound(item.sound or "Clear"))

  if type(item.battery) == "number" and device:supports_capability_by_id("battery") then
    device:emit_event(capabilities.battery.battery(item.battery))
  end

  if device.profile and device.profile.components then
    for _, comp_id in ipairs({ "spotlight", "autoTrack", "autoAlarm", "led", "petEnabled" }) do
      if device.profile.components[comp_id] then
        device:emit_component_event(device.profile.components[comp_id],
          item[comp_id] == "on" and capabilities.switch.switch.on() or capabilities.switch.switch.off())
      end
    end
  end
end

local function mark_all_offline(driver)
  fail_count = fail_count + 1
  if fail_count >= 5 then
    for _, dev in ipairs(driver:get_devices()) do
      dev:set_field("last_sig", nil)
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
  local ip = discover_bridge(driver)
  if not ip then return end
  local did = device.device_network_id:gsub("^tapo%-", "")
  local res = http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
    id = did,
    target = comp,
    state = on and "on" or "off"
  })
  if res and res.ok then
    if comp == "main" then
      device:emit_event(on and capabilities.switch.switch.on() or capabilities.switch.switch.off())
    elseif device.profile and device.profile.components and device.profile.components[comp] then
      device:emit_component_event(device.profile.components[comp],
        on and capabilities.switch.switch.on() or capabilities.switch.switch.off())
    end
  end
end

local function command_night_vision(driver, device, command)
  local mode = (command.args and (command.args.mode or command.args[1])) or "Auto"
  local ip = discover_bridge(driver)
  if not ip then return end
  local did = device.device_network_id:gsub("^tapo%-", "")
  local res = http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
    id = did,
    target = "nightVision",
    mode = mode
  })
  if res and res.ok then
    if device:supports_capability_by_id("yellowdrum27443.colorNightVisionMode") then
      device:emit_event(CAP_COLOR_NV.mode(mode))
    else
      device:emit_event(CAP_NV.mode(mode))
    end
  end
end

local function command_ptz_preset(driver, device, command)
  local preset = (command.args and (command.args.preset or command.args[1])) or "Preset 1"
  local ip = discover_bridge(driver)
  if not ip then return end
  local did = device.device_network_id:gsub("^tapo%-", "")
  local res = http_json("POST", string.format("http://%s:%d/api/command", ip, HTTP_PORT), {
    id = did,
    target = "ptzPreset",
    preset = preset
  })
  if res and res.ok then
    device:emit_event(CAP_PTZ.preset(preset))
  end
end

local function device_init(driver, device)
  device:set_field("last_sig", nil)
  device:set_field("applied_profile", nil)
  cosock.spawn(function() sync_all(driver) end)
end

local function device_info_changed(driver, device, event, args)
  device:set_field("last_sig", nil)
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
        for _, d in ipairs(driver:get_devices()) do d:set_field("last_sig", nil) end
        sync_all(driver)
      end
    }
  }
})

tapo_driver:call_on_schedule(3, function()
  sync_all(tapo_driver)
end, "tapo-poll")

tapo_driver:run()
