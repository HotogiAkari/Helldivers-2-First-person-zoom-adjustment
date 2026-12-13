-- HD2-Addon: mods/sirjose/support_scope_zoom

local name = '第一人称倍率调整'
local owner = 'mods/sirjose/support_scope_zoom'
local zoom_levels = { 1, 1.25, 1.5, 2, 2.5, 3, 3.5, 4, 4.5, 5, 5.5, 6, 6.5, 7, 7.5, 8, 8.5, 9, 9.5, 10 }
local camera_kind = '465f4895f3dc98d1'
local max_option, wheel_option = 'first_person_zoom.max_zoom', 'first_person_zoom.mouse_wheel_zoom'
local previous_max_option = 'first_person_zoom.max_zoom_choice'
local remember_option = 'first_person_zoom.remember_per_weapon'
local sensitivity_option = 'first_person_zoom.scope_sensitivity_enabled'
local custom_sensitivity_option = 'first_person_zoom.scope_sensitivity_custom'
local zoom_in, zoom_out = 'first_person_zoom.zoom_in', 'first_person_zoom.zoom_out'
local fov_tolerance = 0.0001

local engine = stingray or {}
local functions = {}
local function call(path, ...)
    local fn = functions[path]
    if not fn then
        local class, method = path:match('^([^.]+)%.(.+)$')
        local api = engine[class] or _G[class]
        fn = type(api) == 'table' and api[method]
        if type(fn) ~= 'function' then return nil, 'missing ' .. path end
        functions[path] = fn
    end
    local ok, a, b, c = pcall(fn, ...)
    if not ok then return nil, a end
    return a, b, c
end

local ctx, options, bindings
local registered_options, next_options_check = {}, nil
local aim, write
local sensitivity_write, sensitivity_probe_blocked
local remembered, hub_epoch = {}
local native_until = 0
local world, world_time, mission_since
local elapsed, scan_index, next_scan = 0, 0, 0
local camera_units, scan
local camera_resource
local reported = {}
local render_hook

local function log_once(key, message)
    if reported[key] then return end
    reported[key] = true
    if ctx and type(ctx.log) == 'function' then pcall(ctx.log, message) end
end

local function close_enough(a, b)
    return type(a) == 'number' and math.abs(a - b) <= fov_tolerance
end

local function valid_fov(fov)
    return type(fov) == 'number' and fov > 0 and fov < math.pi
end

local function camera_of(unit)
    if call('Unit.alive', unit) ~= true then return end
    local slots = call('Unit.num_cameras', unit)
    if type(slots) == 'number' and slots > 0 then return call('Unit.camera', unit, 1) end
end

local function set_fov(unit, camera, fov)
    local result, reason = call('Camera.set_vertical_fov', camera, fov)
    if reason == nil and result ~= false then
        call('World.update_unit', world, unit)
        return true
    end
    local message = tostring(reason or 'camera write refused')
    log_once(message, name .. ' could not set camera FOV (' .. message .. ').')
    return false
end

local function same_world(main, now)
    return main ~= nil and main == world
        and (type(now) ~= 'number' or type(world_time) ~= 'number' or now >= world_time)
end

local scope_setting_paths = {
    { 'mouse_scope_sensitivity' },
    { 'settings', 'mouse_scope_sensitivity' },
    { 'input_settings', 'settings', 'mouse_scope_sensitivity' },
}

local function scope_sensitivity(path)
    local value = call('Application.user_setting', unpack(path))
    if type(value) == 'number' and value >= 0 and value < math.huge then return value end
end

local function set_scope_sensitivity(path, value)
    local args = {}
    for i, key in ipairs(path) do args[i] = key end
    args[#args + 1] = value
    call('Application.set_user_setting', unpack(args))
    return scope_sensitivity(path)
end

local function same_sensitivity(a, b)
    return type(a) == 'number' and math.abs(a - b) <= math.max(0.0000001, math.abs(b) * 0.00001)
end

local function restore_sensitivity()
    local old = sensitivity_write
    sensitivity_write = nil
    if not old or not same_sensitivity(scope_sensitivity(old.path), old.value) then return end
    if not same_sensitivity(set_scope_sensitivity(old.path, old.baseline), old.baseline) then
        sensitivity_write = old
        log_once('scope_restore_failed', name .. ' 无法确认开镜灵敏度已恢复。')
    end
end

local function restore_zoom()
    restore_sensitivity()
    local old = write
    write = nil
    if not old or call('Application.main_world') ~= world then return end
    if not same_world(world, call('World.time', world)) then return end
    local camera = camera_of(old.unit)
    -- 相机仍在使用模组写入的视野值时才恢复原值。
    if camera == old.camera and close_enough(call('Camera.vertical_fov', camera), old.fov) then
        set_fov(old.unit, camera, old.native)
    end
end

local function clear_zoom()
    aim = nil
    restore_zoom()
end

local function vector(value)
    if value ~= nil then
        local x, y, z = call('Vector3.to_elements', value)
        if type(x) == 'number' and type(y) == 'number' and type(z) == 'number' then return x, y, z end
    end
end

local function distance_squared(x, y, z, a, b, c)
    if x == nil or a == nil then return math.huge end
    return (x - a) ^ 2 + (y - b) ^ 2 + (z - c) ^ 2
end

local function refresh_camera_units()
    if not scan and elapsed >= next_scan then
        camera_resource = camera_resource or call('IdString64.from_hex', camera_kind)
        local units = camera_resource and call('World.units_by_resource', world, camera_resource)
        if type(units) == 'table' and next(units) then
            camera_units, next_scan = units, elapsed + 0.25
            return
        end
        scan, scan_index = call('World.units', world), 0
        if type(scan) ~= 'table' then scan = nil end
        camera_units, next_scan = {}, elapsed + 1
    end
    if not scan then
        return
    end
    local limit = math.min(#scan, scan_index + 500)
    for index = scan_index + 1, limit do
        local unit = scan[index]
        if camera_of(unit) then
            local debug_name = call('Unit.debug_name', unit)
            local kind = type(debug_name) == 'string' and debug_name:match('#ID%[(%x+)%]')
            if kind and kind:lower() == camera_kind then
                camera_units[#camera_units + 1] = unit
            end
        end
    end
    scan_index = limit
    if limit == #scan then scan = nil end
end

local function coords(value)
    if type(value) ~= 'table' then return end
    local x, y, z = value.x, value.y, value.z
    if type(x) == 'number' and type(y) == 'number' and type(z) == 'number' then return x, y, z end
end

local function match_zoom_camera(view)
    refresh_camera_units()
    local x, y, z = coords(view.camera)
    local dx, dy, dz = coords(view.forward)
    local matched_unit, matched_camera
    for _, unit in pairs(camera_units or {}) do
        local camera = camera_of(unit)
        if camera then
            local a, b, c = vector(call('Camera.world_position', camera))
            if distance_squared(x, y, z, a, b, c) < 0.65 ^ 2 then
                local rotation = dx and call('Camera.world_rotation', camera)
                local i, j, k = vector(rotation and call('Quaternion.forward', rotation))
                if not i or dx * i + dy * j + dz * k >= 0.9 then
                    if matched_unit and matched_unit ~= unit then return end
                    matched_unit, matched_camera = unit, camera
                end
            end
        end
    end
    return matched_unit, matched_camera
end

local function input_available()
    local mdl = rawget(_G, 'MDL3')
    local panel = type(mdl) == 'table' and mdl.panel
    if type(panel) == 'table' and panel.visible == true then return false end
    local window = call('Window.get_main_window')
    return not window or (call('Window.show_cursor', window) ~= true and call('Window.has_focus', window) ~= false)
end

local function read_aim()
    local hub = rawget(_G, 'HD2Data')
    if type(hub) ~= 'table' or type(hub.ready) ~= 'function'
        or type(hub.mission) ~= 'function' or type(hub.player) ~= 'function' or type(hub.aim) ~= 'function' then
        if elapsed >= 5 then
            log_once('hub', name .. ' requires the HD2 Data Hub addon for weapon identification.')
        end
        return
    end
    if not hub.ready() then return end
    local mission = hub.mission()
    if not mission.in_mission then return mission end
    local player, age = hub.player()
    local view = hub.aim()
    if not player or player.alive == false or (player.life and player.life ~= 'alive')
        or type(age) ~= 'number' or age > 0.2 then return mission end
    return mission, player, view
end

local function first_person_view(player, view)
    if not player or not view or view.avatar ~= player.entity or view.aiming ~= true or view.frozen then return end
    local weapon = player.weapon
    local id = weapon and weapon.entity
    if type(id) ~= 'number' or not (id > 0 and id < 0xffffffff) or (view.weapon and view.weapon ~= id) then return end
    if weapon.slot ~= 'primary' and weapon.slot ~= 'secondary' and weapon.slot ~= 'support' then return end
    -- 用相机与角色的位置关系判断是否处于第一人称瞄准。
    local x, y, z = coords(view.camera)
    local px, py, pz = coords(player.position)
    if distance_squared(x, y, z, px, py, pz) > 3 ^ 2 then return end
    local dx, dy = x - px, y - py
    local distance = math.sqrt(dx * dx + dy * dy)
    local latched = aim and aim.avatar == player.entity and aim.weapon == id
    local fx, fy = coords(view.forward)
    local length = fx and math.sqrt(fx * fx + fy * fy) or 0
    if length > 0.05 then
        local along = (dx * fx + dy * fy) / length
        local side = math.abs(-dx * fy + dy * fx) / length
        local near = along >= 0 and (latched and 1.2 or 1.05) or (latched and 0.85 or 0.65)
        if along < (latched and -0.48 or -0.35) or side > (latched and 0.60 or 0.45) or distance > near then return end
    elseif distance > (latched and 0.85 or 0.65) then
        return
    end
    return id
end

local function first_person_aim()
    local main = call('Application.main_world')
    local now = main and call('World.time', main)
    local mission, player, view = read_aim()
    local epoch = mission and mission.epoch
    if not same_world(main, now) or epoch ~= hub_epoch then
        clear_zoom()
        world, mission_since = main, nil
        camera_units, scan, next_scan = nil, nil, 0
        remembered, hub_epoch, native_until = {}, epoch, 0
    end
    world_time = now
    if not world or not mission or not mission.in_mission then
        mission_since, camera_units, scan = nil, nil, nil
        return
    end
    mission_since = mission_since or elapsed
    if elapsed - mission_since < 0.5 or not input_available() then return end
    local weapon = first_person_view(player, view)
    if weapon then return player.entity, weapon, view end
end

local function native_fov(current)
    -- 引擎可能在更新与渲染之间重设原生视野。
    local native = write and close_enough(current, write.fov) and write.native or current
    if aim.native and not close_enough(native, aim.native) then
        native_until = math.max(native_until, elapsed + 0.15)
        aim.pending, aim.wheel = 0, 0
    end
    aim.native = native
    return native
end

local function apply_zoom(unit, camera, current, native)
    local target = 2 * math.atan(math.tan(native / 2) / aim.magnification)
    if not close_enough(current, target) then
        if not set_fov(unit, camera, target) then return false end
        write = { unit = unit, camera = camera, fov = target, native = native }
    end
    return true
end

local function render_zoom()
    if not aim or not aim.unit then return end
    local main = call('Application.main_world')
    if main ~= world or not same_world(main, call('World.time', main)) then clear_zoom(); return end
    local mission, player, view = read_aim()
    if not mission or mission.epoch ~= hub_epoch or not input_available()
        or not player or player.entity ~= aim.avatar or first_person_view(player, view) ~= aim.weapon then
        clear_zoom()
        return
    end
    local camera = camera_of(aim.unit)
    if camera ~= aim.camera then return end
    local current = call('Camera.vertical_fov', camera)
    if not valid_fov(current) then return end
    local native = native_fov(current)
    if aim.magnification > 1 then log_once('render', name .. ' 渲染阶段已接管瞄具视野。') end
    if aim.magnification > 1 and not apply_zoom(aim.unit, camera, current, native) then clear_zoom() end
end

local function install_render_hook()
    if render_hook then return end
    local previous = rawget(_G, 'render')
    if previous ~= nil and type(previous) ~= 'function' then return end
    local wrapper
    wrapper = function(...)
        if render_hook and render_hook.wrapper == wrapper then render_zoom() end
        if previous then return previous(...) end
    end
    rawset(_G, 'render', wrapper)
    render_hook = { wrapper = wrapper, previous = previous }
end

local function option(id)
    local entry = registered_options[id]
    if entry and entry.watching then return entry.value end
    if options then
        local ok, value = pcall(options.get, id)
        if ok and value ~= nil then return value end
    end
    if entry then return entry.value end
end

local function zoom_value(value)
    local number = tonumber(value) or (type(value) == 'string' and tonumber(value:match('^%s*(%d+%.?%d*)')))
    if number and number == number then return math.max(1, math.min(10, number)) end
end

local function sensitivity_id(quarter)
    return 'first_person_zoom.scope_sensitivity_' .. quarter
end

local function default_sensitivity_percent(quarter)
    return math.floor(4000 / quarter + 0.5) / 10
end

local option_specs = {
    { id = max_option, type = 'slider', label = '额外倍率上限', default = 3, min = 1, max = 10, step = 0.25,
        description = '以当前原生瞄具倍率为 1 倍。' },
    { id = wheel_option, type = 'toggle', label = '滚轮调整倍率', default = false,
        description = '第一人称瞄准时用滚轮调整额外倍率。' },
    { id = remember_option, type = 'toggle', label = '按武器记忆倍率', default = false,
        description = '同一任务中，再次使用同一把武器时恢复其上次的额外倍率。' },
    { id = sensitivity_option, type = 'toggle', label = '临时调整开镜灵敏度（实验）', default = false,
        description = '额外放大时试用引擎设置接口。退出开镜后恢复原值。' },
    { id = custom_sensitivity_option, type = 'toggle', label = '使用自定义倍率灵敏度', default = false,
        description = '关闭时按额外倍率的倒数自动计算。' },
}

for quarter = 5, 40 do
    local group = math.floor((quarter - 5) / 12)
    local group_min = (5 + 12 * group) / 4
    local group_max = (16 + 12 * group) / 4
    option_specs[#option_specs + 1] = {
        id = sensitivity_id(quarter), type = 'slider',
        label = string.format('%g 倍灵敏度（%%）', quarter / 4),
        mod = string.format('%s · 灵敏度 %g–%g 倍', name, group_min, group_max),
        mod_id = owner .. '/sensitivity/' .. (group + 1),
        default = default_sensitivity_percent(quarter), min = 1, max = 200, step = 0.1,
        description = '相对于该武器当前原生开镜灵敏度的百分比。',
    }
end

local function sensitivity_factor(magnification)
    if option(custom_sensitivity_option) ~= true then return 1 / magnification end
    local quarter = math.max(5, math.min(40, math.floor(magnification * 4 + 0.5)))
    local percent = tonumber(option(sensitivity_id(quarter)))
    if not percent or percent ~= percent then percent = default_sensitivity_percent(quarter) end
    return math.max(1, math.min(200, percent)) / 100
end

local function apply_sensitivity(magnification)
    if option(sensitivity_option) ~= true then
        sensitivity_probe_blocked = nil
        restore_sensitivity()
        return
    end
    if sensitivity_probe_blocked then return end

    local path, baseline
    if sensitivity_write then
        path, baseline = sensitivity_write.path, sensitivity_write.baseline
        if not same_sensitivity(scope_sensitivity(path), sensitivity_write.value) then
            sensitivity_write, sensitivity_probe_blocked = nil, true
            log_once('scope_setting_changed', name .. ' 检测到开镜灵敏度由外部改动，已暂停临时调整。')
            return
        end
    else
        for _, candidate in ipairs(scope_setting_paths) do
            baseline = scope_sensitivity(candidate)
            if baseline ~= nil then path = candidate; break end
        end
        if not path then
            sensitivity_probe_blocked = true
            log_once('scope_setting_missing', name .. ' 引擎没有返回可恢复的 mouse_scope_sensitivity，缩放继续使用原生灵敏度。')
            return
        end
    end

    local target = baseline * sensitivity_factor(magnification)
    local previous = sensitivity_write and sensitivity_write.value or baseline
    if same_sensitivity(previous, target) then return end
    local actual = set_scope_sensitivity(path, target)
    if actual and not same_sensitivity(actual, baseline) then
        sensitivity_write = { path = path, baseline = baseline, value = actual }
    else
        sensitivity_write = nil
    end
    if not same_sensitivity(actual, target) then
        restore_sensitivity()
        sensitivity_probe_blocked = true
        log_once('scope_setting_refused', name .. ' 引擎未确认临时的开镜灵敏度，已停止自动调整。')
    else
        log_once('scope_setting_probe', string.format('%s 已读回 %s 的临时值（%g → %g），实际瞄准响应仍需实测。',
            name, table.concat(path, '.'), baseline, actual))
    end
end

local function usable_options(api)
    return type(api) == 'table' and tonumber(api.api) == 1
        and type(api.register_option) == 'function' and type(api.get) == 'function'
        and type(api.on_change) == 'function'
end

local function find_options()
    local api = rawget(_G, 'ModOptionsMenu')
    if usable_options(api) then return api end
    local mdl = rawget(_G, 'MDL3')
    if type(mdl) ~= 'table' then return end
    if usable_options(mdl.mod_options_menu) then return mdl.mod_options_menu end
    if usable_options(mdl.mod_options) then return mdl.mod_options end
end

local function register_options()
    next_options_check = elapsed + 2
    local api = find_options()
    if options ~= api then
        options, registered_options = api, {}
    end
    if not api then return end

    local all_registered = true
    for _, spec in ipairs(option_specs) do
        local id = spec.id
        if not registered_options[id] then
            local default = spec.default
            if id == max_option then
                local read, saved = pcall(api.get, previous_max_option)
                if read then default = zoom_value(saved) or default end
            end
            local called, accepted, reason = pcall(api.register_option, id, {
                type = spec.type, label = spec.label, description = spec.description,
                default = default, min = spec.min, max = spec.max, step = spec.step,
                mod = spec.mod or name, mod_id = spec.mod_id or owner,
            })
            if called and accepted == true then
                local entry = { value = default }
                local read, saved = pcall(api.get, id)
                if read and saved ~= nil then entry.value = saved end
                registered_options[id] = entry
                local bound, result = pcall(api.on_change, id, function(value)
                    if registered_options[id] == entry and entry.value ~= value then
                        entry.value = value
                        if id == sensitivity_option then sensitivity_probe_blocked = nil end
                        if id == max_option and ctx and type(ctx.log) == 'function' then
                            pcall(ctx.log, name .. ' 额外倍率上限已设为 ' .. tostring(value) .. ' 倍。')
                        end
                    end
                end)
                entry.watching = bound and result ~= false
                if not entry.watching then
                    log_once(id .. '.on_change', name .. ' 无法订阅设置变动，将直接读取该设置。')
                end
            else
                all_registered = false
                log_once(id, name .. ' 设置注册失败 ' .. id .. ' (' .. tostring(called and reason or accepted) .. ')')
            end
        end
    end
    if all_registered then next_options_check = nil end
end

local function pressed(id)
    if not bindings then return false end
    local ok, down = pcall(bindings.is_down, id)
    return ok and down == true
end

local function step_zoom(current, limit, steps)
    local last = #zoom_levels
    current = math.min(limit, current)
    if steps > 0 then
        local next_level = 1
        while next_level < last and zoom_levels[next_level] <= current do next_level = next_level + 1 end
        return math.min(limit, zoom_levels[math.min(last, next_level + steps - 1)])
    elseif steps < 0 then
        local previous = last
        while previous > 1 and zoom_levels[previous] >= current do previous = previous - 1 end
        return zoom_levels[math.max(1, previous + steps + 1)]
    end
    return current
end

local function input_steps()
    if elapsed < native_until then aim.wheel = 0; return 0 end
    local keys = (pressed(zoom_in) and 1 or 0) - (pressed(zoom_out) and 1 or 0)
    if option(wheel_option) ~= true then aim.wheel = 0; return keys end
    local index = call('Mouse.axis_index', 'wheel')
    local _, wheel = vector(type(index) == 'number' and call('Mouse.axis', index) or nil)
    if type(wheel) ~= 'number' or wheel ~= wheel or wheel == 0 then return keys end
    if wheel * aim.wheel < 0 then aim.wheel = 0 end
    aim.wheel = aim.wheel + math.max(-8, math.min(8, wheel))
    local notches = aim.wheel >= 0 and math.floor(aim.wheel) or math.ceil(aim.wheel)
    aim.wheel = aim.wheel - notches
    return keys + notches
end

local function update(_, dt)
    elapsed = elapsed + (type(dt) == 'number' and math.max(0, dt) or 0)
    if next_options_check and elapsed >= next_options_check then register_options() end
    install_render_hook()
    local remember_zoom = option(remember_option) == true
    if not remember_zoom and next(remembered) then remembered = {} end
    local avatar, weapon, view = first_person_aim()
    if avatar == nil then clear_zoom(); return end
    log_once('ads', name .. ' 已识别本地第一人称瞄准。')
    if aim and (aim.avatar ~= avatar or aim.weapon ~= weapon) then
        clear_zoom()
        native_until = math.max(native_until, elapsed + 0.15)
        return
    end
    if elapsed < native_until and not aim then return end
    if not aim then
        aim = { avatar = avatar, weapon = weapon, magnification = remembered[weapon] or 1, wheel = 0, pending = 0 }
    end

    local unit, camera = match_zoom_camera(view)
    if not camera or (aim.camera and (aim.unit ~= unit or aim.camera ~= camera)) then
        clear_zoom()
        log_once('camera', name .. ' could not match the active first-person camera.')
        return
    end
    aim.unit, aim.camera = unit, camera
    local current = call('Camera.vertical_fov', camera)
    if not valid_fov(current) then clear_zoom(); return end
    local native = native_fov(current)
    -- 缩放输入延后一帧应用，留出时间检测原生瞄具的倍率变化。
    local steps = elapsed >= native_until and aim.pending or 0
    aim.magnification = step_zoom(aim.magnification, zoom_value(option(max_option)) or 3, steps)
    aim.pending = input_steps()
    if aim.magnification == 1 then
        restore_zoom()
    elseif not apply_zoom(unit, camera, current, native) then
        clear_zoom()
        return
    else
        log_once('zoom', name .. ' 已应用额外缩放。')
        apply_sensitivity(aim.magnification)
    end
    if remember_zoom then remembered[weapon] = aim.magnification > 1 and aim.magnification or nil end
end

local function enable(context)
    ctx = context
    register_options()
    bindings = rawget(_G, 'ModBindingsMenu')
    if type(bindings) == 'table' and type(bindings.register_binding) == 'function'
        and type(bindings.is_down) == 'function' then
        pcall(bindings.register_binding, zoom_in, '提高倍率', nil, { category = name, trigger = 'press', default = 'page up' })
        pcall(bindings.register_binding, zoom_out, '降低倍率', nil, { category = name, trigger = 'press', default = 'page down' })
    else
        bindings = nil
    end
end

local function disable()
    clear_zoom()
    if render_hook and rawget(_G, 'render') == render_hook.wrapper then
        rawset(_G, 'render', render_hook.previous)
    end
    render_hook, ctx, options, bindings = nil, nil, nil, nil
    registered_options, next_options_check = {}, nil
    world, world_time, mission_since = nil, nil, nil
    camera_units, scan = nil, nil
    remembered, hub_epoch, native_until = {}, nil, 0
    sensitivity_probe_blocked = nil
end

return {
    name = name,
    version = '0.2.3-mdl3',
    author = 'SirJose501',
    description = 'Extra first-person zoom with per-weapon memory. Requires HD2 Data Hub.',
    on_enable = enable,
    on_update = update,
    on_disable = disable,
    on_shutdown = disable,
}
