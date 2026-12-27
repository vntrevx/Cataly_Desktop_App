-- Constant geometry only. Never interpolate titles, file text or model output into SVG.
local paths = {
    panel = 'M5 4H19Q21 4 21 6V18Q21 20 19 20H5Q3 20 3 18V6Q3 4 5 4ZM9 4V20',
    home = 'M3 10L12 3L21 10V20H15V13H9V20H3Z',
    chat = 'M21 11A9 8 0 0 1 8 18L3 20L4 15A9 8 0 1 1 21 11Z',
    graph = 'M3 9H9V15H3ZM15 3H21V9H15ZM15 15H21V21H15ZM9 12H12V6H15M12 12V18H15',
    machine = 'M4 4H20Q22 4 22 6V15Q22 17 20 17H4Q2 17 2 15V6Q2 4 4 4ZM12 17V21M8 21H16',
    back = 'M20 12H4M11 5L4 12L11 19',
    chevron = 'M9 5L16 12L9 19',
    go = 'M6 18L18 6M7 6H18V17',
    up = 'M12 20V4M5 11L12 4L19 11',
    plus = 'M5 12H19M12 5V19',
    minus = 'M5 12H19',
    search = 'M17 10A7 7 0 1 1 3 10A7 7 0 1 1 17 10M15 15L21 21',
    refresh = 'M20 10A8 8 0 1 0 19 16M20 4V10H14',
    moon = 'M20.8 13.6A9 9 0 0 1 10.4 3.2A9 9 0 1 0 20.8 13.6Z',
    sun = 'M17 12A5 5 0 1 1 7 12A5 5 0 1 1 17 12ZM12 2V4M12 20V22M2 12H4M20 12H22M5 5L6.4 6.4M17.6 17.6L19 19M5 19L6.4 17.6M17.6 6.4L19 5',
    fit = 'M4 9V4H9M15 4H20V9M20 15V20H15M9 20H4V15',
    target = 'M20 12A8 8 0 1 1 4 12A8 8 0 1 1 20 12M12 1V6M12 18V23M1 12H6M18 12H23',
    agent = 'M12 2L21 7V17L12 22L3 17V7ZM3 7L12 12L21 7M12 12V22',
    task = 'M9 5H21M9 12H21M9 19H21M2 4L4 6L6 3M2 11L4 13L6 10M2 18L4 20L6 17',
    terminal = 'M4 6L10 12L4 18M12 18H20',
    folder = 'M2 6Q2 4 4 4H9L12 7H20Q22 7 22 9V18Q22 20 20 20H4Q2 20 2 18ZM2 10H22',
    file = 'M5 3H14L19 8V21H5ZM14 3V9H19M9 13H15M9 17H14',
    stop = 'M6 6H18V18H6Z',
    team = 'M9 12A4 4 0 1 0 9 4A4 4 0 1 0 9 12ZM2 21V19A5 5 0 0 1 7 14H11A5 5 0 0 1 16 19V21M16 4A4 4 0 0 1 16 12M18 15Q22 16 22 20V21',
    adjust = 'M4 7H9M15 7H20M4 17H13M19 17H20M15 7A3 3 0 1 1 9 7A3 3 0 1 1 15 7M19 17A3 3 0 1 1 13 17A3 3 0 1 1 19 17',
    down = 'M6 9L12 15L18 9',
    settings = 'M10 3H14L15 6L18 7L21 7L22 10L20 12L21 15L20 18L16 18L14 21H10L8 18H4L3 15L4 12L2 10L3 7H6L9 6ZM15 12A3 3 0 1 1 9 12A3 3 0 1 1 15 12Z',
    paperclip = 'M8 13L15 6A3 3 0 0 1 19 10L10 19A5 5 0 0 1 3 12L13 2M6 15A1.5 1.5 0 0 0 8 17L16 9',
    mic = 'M9 5A3 3 0 0 1 15 5V11A3 3 0 0 1 9 11ZM5 10V11A7 7 0 0 0 19 11V10M12 18V22M9 22H15',
    x = 'M6 6L18 18M6 18L18 6',
    bell = 'M3 17H21L19 14V10A7 7 0 0 0 5 10V14ZM9 20A3 3 0 0 0 15 20M12 1V3',
    copy = 'M8 8H20V21H8ZM4 16V3H16',
}
local glyphs = {}
local function icon(parent, name, class)
    if not glyphs[name] then
        glyphs[name] = '<svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="' .. paths[name] .. '"/></svg>'
    end
    return tern.kit.el(parent, 'icon', 'span', { svg = glyphs[name], class = class or 'glyph', ['aria-hidden'] = 'true' })
end

-- Halo's twisted ribbon. Cache its native canvas paths; only the attention
-- accents depend on the current snapshot.
local function point(t, s)
    local twist = 1.5 * t + 0.8
    local radius = 151 + 17 * s * math.cos(twist)
    local x = radius * math.cos(t)
    local y = .29 * radius * math.sin(t) + 19 * s * math.sin(twist)
    return 205 + x * .978 + y * .208, 90 + y * .978 - x * .208
end

local ribbon
local function orbit(count)
    if not ribbon then
        ribbon = {}
        for line = -16, 16 do
            local path = {}
            for step = 0, 100 do
                local x, y = point(step * math.pi / 50, line / 16)
                -- Tern's replica parses path data in hundredths of a pixel.
                path[#path + 1] = string.format('%s%.0f %.0f', if step == 0 then 'M' else 'L', x * 100, y * 100)
            end
            ribbon[#ribbon + 1] = {'path', table.concat(path), stroke = if math.abs(line) > 13 then '--strand-rim' else '--strand', width = .65}
        end
    end
    if count == 0 then return ribbon end
    local items = table.clone(ribbon)
    for i = 1, count do
        local x, y = point(2.34 + (i - 1) * 2 * math.pi / count, 0)
        for r = 18, 6, -4 do
            items[#items + 1] = {'rect', x - r, y - r, 2 * r, 2 * r, radius = r, fill = '--signal-haze'}
        end
        items[#items + 1] = {'rect', x - 4, y - 4, 8, 8, radius = 4, fill = '--signal'}
    end
    return items
end

return { icon = icon, orbit = orbit }
