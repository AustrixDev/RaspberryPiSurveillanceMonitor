-- Debug-Overlay für surveillance-monitor (mpv-Lua-Skript).
-- Zeigt pro Kachel Stream-Werte (FPS, Bitrate, Auflösung, Codec, Drops) und – auf der
-- Kachel mit system=yes – Pi-Auslastung (CPU, Temperatur, RAM, Netzwerk, Drosselung).
-- Wird immer geladen: veröffentlicht Messwerte als user-data/surveillance für die
-- REST-API und blendet das Overlay nur ein, wenn visible=yes (DEBUG=1) bzw. nach
-- "script-message surveillance-debug yes|no" (von der API gesendet).

local mp = require "mp"
local options = require "mp.options"

local opts = { visible = true, system = false, label = "", channel = "", attempt = 0, interval = 1 }
options.read_options(opts, "debugoverlay")

local ov = mp.create_osd_overlay("ass-events")
ov.res_x, ov.res_y = 960, 540

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function fmt(v, pattern)
  if v == nil then return "–" end
  return string.format(pattern, v)
end

-- CPU-Auslastung aus /proc/stat (Differenz zum letzten Aufruf)
local prev_cpu
local function cpu_percent()
  local s = read_file("/proc/stat")
  if not s then return nil end
  local line = s:match("^cpu%s+([^\n]+)")
  local vals, total = {}, 0
  for n in line:gmatch("%d+") do
    vals[#vals + 1] = tonumber(n)
    if #vals <= 8 then total = total + tonumber(n) end
  end
  local idle = vals[4] + (vals[5] or 0)
  local pct
  if prev_cpu and total > prev_cpu.total then
    pct = 100 * (1 - (idle - prev_cpu.idle) / (total - prev_cpu.total))
  end
  prev_cpu = { total = total, idle = idle }
  return pct
end

-- Netzwerkdurchsatz aller Schnittstellen außer lo, in Mbit/s
local prev_net
local function net_mbit()
  local s = read_file("/proc/net/dev")
  if not s then return nil end
  local rx, tx = 0, 0
  for iface, r, t in s:gmatch("\n%s*([%w%.%-_]+):%s*(%d+)%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+(%d+)") do
    if iface ~= "lo" then
      rx, tx = rx + tonumber(r), tx + tonumber(t)
    end
  end
  local now = mp.get_time()
  local down, up
  if prev_net and now > prev_net.t then
    local dt = now - prev_net.t
    down = (rx - prev_net.rx) * 8 / dt / 1e6
    up = (tx - prev_net.tx) * 8 / dt / 1e6
  end
  prev_net = { rx = rx, tx = tx, t = now }
  return down, up
end

local function mem()
  local s = read_file("/proc/meminfo")
  if not s then return nil end
  local total = tonumber(s:match("MemTotal:%s+(%d+)"))
  local avail = tonumber(s:match("MemAvailable:%s+(%d+)"))
  if not total or not avail then return nil end
  return (total - avail) / 1024, total / 1024
end

local function temp()
  local s = read_file("/sys/class/thermal/thermal_zone0/temp")
  return s and tonumber(s) / 1000 or nil
end

-- vcgencmd get_throttled: Unterspannung/Drosselung (alle 5 s, Aufruf ist teurer)
local throttled, throttle_tick = nil, 0
local function throttle_state()
  throttle_tick = throttle_tick - 1
  if throttle_tick > 0 then return throttled end
  throttle_tick = 5
  local p = io.popen("vcgencmd get_throttled 2>/dev/null")
  if not p then return throttled end
  local out = p:read("*a") or ""
  p:close()
  local hex = out:match("0x(%x+)")
  if not hex then throttled = nil; return nil end
  local v = tonumber(hex, 16)
  local now = {}
  if v % 2 == 1 then now[#now + 1] = "UNTERSPANNUNG" end
  if math.floor(v / 4) % 2 == 1 then now[#now + 1] = "GEDROSSELT" end
  if math.floor(v / 8) % 2 == 1 then now[#now + 1] = "TEMP-LIMIT" end
  local past = math.floor(v / 65536) > 0
  if #now > 0 then
    throttled = "{\\c&H4040FF&}" .. table.concat(now, " ") .. "{\\c&HFFFFFF&}"
  elseif past then
    throttled = "ok (seit Boot schon gedrosselt)"
  else
    throttled = "ok"
  end
  return throttled
end

-- Angezeigte FPS selbst messen: estimated-vf-fps/container-fps sind bei RTSP mit
-- low-latency-Profil oft leer. time-pos ändert sich mit jedem angezeigten Frame.
local frames, prev_frames_t, measured_fps = 0, nil, nil
mp.observe_property("time-pos", "number", function(_, v)
  if v then frames = frames + 1 end
end)
local function displayed_fps()
  local now = mp.get_time()
  if prev_frames_t and now > prev_frames_t then
    measured_fps = frames / (now - prev_frames_t)
  end
  frames, prev_frames_t = 0, now
  return measured_fps
end

local function label()
  if opts.label ~= "" then return opts.label end
  return string.format("Kanal %s · Verbindung %s", opts.channel, opts.attempt)
end

local function stream_lines(fps)
  local codec = mp.get_property("current-tracks/video/codec") or "–"
  local w = mp.get_property_number("width")
  local h = mp.get_property_number("height")
  local src = mp.get_property_number("container-fps")
  local lines = {
    label(),
    src and string.format("FPS %s / Quelle %s", fmt(fps, "%.1f"), fmt(src, "%.0f"))
        or string.format("FPS %s", fmt(fps, "%.1f")),
    string.format("%s  %s  %s kbit/s",
      codec, (w and h) and (w .. "x" .. h) or "–",
      fmt((mp.get_property_number("video-bitrate") or 0) / 1000, "%.0f")),
    string.format("Drops VO %s / Dec %s  HW %s",
      fmt(mp.get_property_number("frame-drop-count"), "%d"),
      fmt(mp.get_property_number("decoder-frame-drop-count"), "%d"),
      mp.get_property("hwdec-current") or "no"),
  }
  return lines
end

local function system_lines()
  local cpu = cpu_percent()
  local down, up = net_mbit()
  local used, total = mem()
  local load = (read_file("/proc/loadavg") or ""):match("^(%S+ %S+ %S+)") or "–"
  return {
    "",
    string.format("CPU %s%%  Load %s", fmt(cpu, "%.0f"), load),
    string.format("Temp %s °C  RAM %s/%s MB", fmt(temp(), "%.1f"), fmt(used, "%.0f"), fmt(total, "%.0f")),
    string.format("Netz ↓ %s ↑ %s Mbit/s", fmt(down, "%.1f"), fmt(up, "%.2f")),
    string.format("Strom/Takt: %s", throttle_state() or "–"),
  }
end

local function update()
  local fps = mp.get_property_number("estimated-vf-fps") or displayed_fps()

  -- Messwerte für die REST-API (liest sie per IPC: get_property user-data/surveillance)
  mp.set_property_native("user-data/surveillance", {
    fps = fps,
    channel = tonumber(opts.channel) or opts.channel,
    attempt = tonumber(opts.attempt) or 0,
    overlay = opts.visible,
  })

  if not opts.visible then
    ov:remove()
    return
  end
  local lines = stream_lines(fps)
  if opts.system then
    for _, l in ipairs(system_lines()) do lines[#lines + 1] = l end
  end
  ov.data = "{\\an7\\fnDejaVu Sans Mono\\fs16\\bord2\\shad0\\1c&HFFFFFF&\\3c&H000000&}"
    .. table.concat(lines, "\\N")
  ov:update()
end

-- Overlay zur Laufzeit schalten: script-message surveillance-debug yes|no
mp.register_script_message("surveillance-debug", function(value)
  opts.visible = (value == "yes" or value == "1" or value == "true")
  update()
end)

mp.add_periodic_timer(opts.interval, update)
update()
