-- Stream Deck action: a Stream Deck key that opens, hides, shows, and closes an application using its system icon.
-- Set an application bundle ID in the action settings, or omit it to track the frontmost application. Active means hidden; hold to close. When focusing on show, a visible but unfocused app is focused before the next press hides it and restores the prior app.

local action_id = "com.brettinternet.hammerspoon.application-toggle"
local helpers = require("streamdeck.helpers")

local target_by_instance = {}
local fallback_by_instance = {}
local relevant_events = {
  [hs.application.watcher.activated] = true,
  [hs.application.watcher.deactivated] = true,
  [hs.application.watcher.hidden] = true,
  [hs.application.watcher.unhidden] = true,
  [hs.application.watcher.launched] = true,
  [hs.application.watcher.terminated] = true,
}
local visible_contexts = {}
local transition_generation_by_instance = {}
local application_watcher

local function refresh_visible_contexts()
  for _, context in pairs(visible_contexts) do
    context:refresh()
  end
end

local function start_application_watcher()
  if application_watcher then
    return
  end

  local watcher = hs.application.watcher.new(function(_name, event, _application)
    if relevant_events[event] then
      refresh_visible_contexts()
    end
  end)
  watcher:start()
  application_watcher = watcher
end

local function stop_application_watcher_if_unused()
  if application_watcher and next(visible_contexts) == nil then
    application_watcher:stop()
    application_watcher = nil
  end
end


local function settings_for(context)
  local settings = nil
  if context and type(context.getSettings) == "function" then
    settings = context:getSettings()
  elseif context then
    settings = context.settings
  end

  local focus_on_show = false
  if type(settings) == "table" and type(settings.focusOnShow) == "boolean" then
    focus_on_show = settings.focusOnShow
  end

  if type(settings) ~= "table" then
    return nil, focus_on_show
  end

  local bundle_id = settings.bundleID
  if type(bundle_id) ~= "string" or bundle_id == "" or #bundle_id > 128 then
    return nil, focus_on_show
  end
  return bundle_id, focus_on_show
end

local function target_key(context)
  return context and context.instanceId or "default"
end

local function require_application_api(method_name)
  if type(hs) ~= "table"
    or type(hs.application) ~= "table"
    or type(hs.application[method_name]) ~= "function" then
    error("application unavailable")
  end
end

local function frontmost_application()
  require_application_api("frontmostApplication")

  local ok, application = pcall(hs.application.frontmostApplication)
  if not ok then
    error("failed to inspect frontmost application: " .. tostring(application))
  end
  return application
end

local function application_bundle_id(application)
  if not application or type(application.bundleID) ~= "function" then
    return nil
  end

  local ok, bundle_id = pcall(application.bundleID, application)
  if not ok or type(bundle_id) ~= "string" or bundle_id == "" then
    return nil
  end
  return bundle_id
end

local indicator_colors = {
  open = { red = 52 / 255, green = 199 / 255, blue = 89 / 255, alpha = 1 },
  hidden = { red = 1, green = 204 / 255, blue = 0, alpha = 1 },
  not_running = { red = 1, green = 59 / 255, blue = 48 / 255, alpha = 1 },
}

local function application_system_icon(application, configured_bundle_id)
  local bundle_id = configured_bundle_id or application_bundle_id(application)
  if not bundle_id
    or type(hs) ~= "table"
    or type(hs.image) ~= "table"
    or type(hs.image.imageFromAppBundle) ~= "function" then
    return nil
  end

  local ok, image = pcall(hs.image.imageFromAppBundle, bundle_id)
  if not ok then
    return nil
  end
  return image
end

local function configured_application(bundle_id)
  require_application_api("applicationsForBundleID")

  local ok, applications = pcall(hs.application.applicationsForBundleID, bundle_id)
  if not ok then
    error("failed to find application " .. bundle_id .. ": " .. tostring(applications))
  end
  if type(applications) ~= "table" then
    return nil
  end
  return applications[1]
end

local function launch_or_focus_application(bundle_id)
  require_application_api("launchOrFocusByBundleID")

  local ok, result = pcall(hs.application.launchOrFocusByBundleID, bundle_id)
  if not ok then
    error("failed to open application: " .. tostring(result))
  end
  if result ~= true then
    error("failed to open application")
  end
end

local function application_for(context)
  local bundle_id, focus_on_show = settings_for(context)
  if bundle_id ~= nil then
    return configured_application(bundle_id), bundle_id, focus_on_show
  end

  return target_by_instance[target_key(context)] or frontmost_application(), nil, focus_on_show
end

local function application_is_hidden(application)
  local ok, hidden = pcall(application.isHidden, application)
  if not ok then
    error("failed to inspect application visibility: " .. tostring(hidden))
  end
  if type(hidden) ~= "boolean" then
    error("failed to inspect application visibility")
  end
  return hidden
end

local transition_check_delay = 0.25

local function schedule_transition_check(context, application, expected_hidden, operation, generation)
  if type(hs) ~= "table" or type(hs.timer) ~= "table" or type(hs.timer.doAfter) ~= "function" then
    return false
  end

  local scheduled, timer = pcall(hs.timer.doAfter, transition_check_delay, function()
    if visible_contexts[context.instanceId] ~= context
      or transition_generation_by_instance[context.instanceId] ~= generation then return end
    local inspected, hidden = pcall(application_is_hidden, application)
    if not inspected or hidden ~= expected_hidden then
      context:error("Application did not " .. operation, 1200)
    end
    context:refresh()
  end)
  return scheduled and timer ~= nil
end

local function application_name(application)
  local ok, name = pcall(application.name, application)
  if not ok or type(name) ~= "string" or name == "" then
    return "Unknown app"
  end
  return name
end

local function application_has_main_window(application)
  if type(application.mainWindow) ~= "function" then
    error("application cannot inspect its main window")
  end

  local ok, window = pcall(application.mainWindow, application)
  if not ok then
    error("failed to inspect application window: " .. tostring(window))
  end
  return window ~= nil
end

local function application_window_state(application)
  if not application then
    return "not_running"
  end
  if application_is_hidden(application) then
    return "hidden"
  end
  return "open"
end

local function application_icon(context, application, configured_bundle_id, window_state)
  local system_icon = application_system_icon(application, configured_bundle_id)
  if type(hs) ~= "table" or type(hs.canvas) ~= "table" or type(hs.canvas.new) ~= "function" then
    return helpers.png(context, system_icon)
  end

  local size = helpers.imageSize(context)
  local diameter = math.max(8, math.floor(size * 0.2))
  local inset = math.max(2, math.floor(size * 0.05))
  local origin = size - diameter - inset
  local created, canvas = pcall(hs.canvas.new, { x = 0, y = 0, w = size, h = size })
  if not created or not canvas then
    return helpers.png(context, system_icon)
  end

  local composited, image = pcall(function()
    local index = 1
    if system_icon then
      canvas[index] = {
        type = "image",
        image = system_icon,
        frame = { x = 0, y = 0, w = size, h = size },
      }
      index = index + 1
    end
    canvas[index] = {
      type = "oval",
      action = "strokeAndFill",
      frame = { x = origin, y = origin, w = diameter, h = diameter },
      fillColor = indicator_colors[window_state],
      strokeColor = { white = 1, alpha = 1 },
      strokeWidth = 2,
    }
    return canvas:imageFromCanvas()
  end)
  local delete = canvas.delete
  if type(delete) == "function" then
    pcall(delete, canvas)
  end
  if not composited then
    return helpers.png(context, system_icon)
  end
  return helpers.png(context, image) or helpers.png(context, system_icon)
end

local function focus_application(application)
  if type(application.activate) ~= "function" then
    error("application cannot focus")
  end

  local ok, result = pcall(application.activate, application, true)
  if not ok then
    error("failed to focus application: " .. tostring(result))
  end
  if result ~= true then
    error("failed to focus application")
  end
end

local function focus_application_with_fallback(context, application, fallback)
  focus_application(application)
  if fallback and fallback ~= application then
    fallback_by_instance[target_key(context)] = fallback
  end
end

local function launch_or_focus_with_fallback(context, application, bundle_id)
  if not bundle_id then
    error("application cannot reopen without a bundle ID")
  end
  local fallback = frontmost_application()
  launch_or_focus_application(bundle_id)
  if fallback and fallback ~= application then
    fallback_by_instance[target_key(context)] = fallback
  end
end

local function restore_fallback_application(context, application)
  local key = target_key(context)
  local current_frontmost = frontmost_application()
  if current_frontmost and current_frontmost ~= application then
    fallback_by_instance[key] = nil
    return
  end

  local fallback = fallback_by_instance[key]
  if not fallback or fallback == application then
    fallback_by_instance[key] = nil
    return
  end

  focus_application(fallback)
  fallback_by_instance[key] = nil
end

local function toggle_application(context, application)
  local instance_id = context.instanceId
  local transition_generation = (transition_generation_by_instance[instance_id] or 0) + 1
  transition_generation_by_instance[instance_id] = transition_generation
  local hidden = application_is_hidden(application)
  local method_name = hidden and "unhide" or "hide"
  local operation = hidden and "show" or "hide"
  local method = application[method_name]
  if type(method) ~= "function" then
    error("application cannot " .. operation)
  end

  local ok, result = pcall(method, application)
  if not ok then
    error("failed to " .. operation .. " application: " .. tostring(result))
  end
  if application_is_hidden(application) == hidden
    and not schedule_transition_check(context, application, not hidden, operation, transition_generation) then
    error("failed to " .. operation .. " application")
  end
  return hidden
end

local function close_application(application)
  if type(application.kill) ~= "function" then
    error("application cannot close")
  end

  local ok, result = pcall(application.kill, application)
  if not ok then
    error("failed to close application: " .. tostring(result))
  end
  if result ~= true then
    error("failed to close application")
  end
end

return {
  id = action_id,
  name = "Hide/show application",
  description = "Open, hide, show, or close the configured application; without a bundle ID, track the frontmost app.",
  category = "Applications",
  gesture = "Press: open, hide, or show · Hold: close application",
  settingsSchemaVersion = 1,
  settingsSchema = {
    { type = "text", key = "bundleID", label = "Application bundle ID", maxLength = 128, description = "Optional bundle ID; find it with osascript -e 'id of app \"App Name\"'." },
    { type = "boolean", key = "focusOnShow", label = "Focus app when showing", default = false, description = "Focus the app after showing it; defaults to off." },
  },

  appear = function(context)
    visible_contexts[context.instanceId] = context
    start_application_watcher()
  end,
  disappear = function(context)
    visible_contexts[context.instanceId] = nil
    target_by_instance[context.instanceId] = nil
    fallback_by_instance[context.instanceId] = nil
    transition_generation_by_instance[context.instanceId] = (transition_generation_by_instance[context.instanceId] or 0) + 1
    stop_application_watcher_if_unused()
  end,

  appearance = function(context)
    local application, bundle_id = application_for(context)
    local window_state = application_window_state(application)
    local appearance
    if application then
      appearance = {
        title = application_name(application),
        state = application_is_hidden(application) and "active" or "inactive",
      }
    else
      appearance = {
        title = "No app",
        state = "inactive",
      }
    end

    appearance.appearanceVersion = 1
    appearance.icon = application_icon(context, application, bundle_id, window_state)
    return appearance
  end,

  press = function(context)
    local application, bundle_id, focus_on_show = application_for(context)
    if not application then
      if bundle_id ~= nil then
        launch_or_focus_with_fallback(context, nil, bundle_id)
      else
        error("no frontmost application")
      end
    elseif not application_has_main_window(application) then
      launch_or_focus_with_fallback(context, application, bundle_id or application_bundle_id(application))
    else
      local was_hidden = application_is_hidden(application)
      local fallback = focus_on_show and frontmost_application() or nil
      local toggled = false
      if focus_on_show and fallback ~= application then
        if was_hidden then
          toggle_application(context, application)
          toggled = true
        end
        focus_application_with_fallback(context, application, fallback)
      else
        was_hidden = toggle_application(context, application)
        toggled = true
        if not was_hidden then
          restore_fallback_application(context, application)
        end
      end
      if toggled and bundle_id == nil then
        target_by_instance[target_key(context)] = was_hidden and nil or application
      end
    end
    context:success("Application\ntoggled", 900)
  end,
  longPress = function(context)
    local application, bundle_id = application_for(context)
    if not application then
      if bundle_id ~= nil then
        error("application not running: " .. bundle_id)
      end
      error("no frontmost application")
    end

    close_application(application)
    local key = target_key(context)
    fallback_by_instance[key] = nil
    if bundle_id == nil then
      target_by_instance[key] = nil
    end
    context:success("Application\nclosed", 900)
  end,
}


