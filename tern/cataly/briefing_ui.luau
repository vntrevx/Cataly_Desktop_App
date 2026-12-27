local el = tern.kit.el
local status = {
    speaking = '시작할 때 표시된 요약을 읽고 있어요.',
    stopping = '읽기를 중지하고 있어요.',
    done = '요약을 다 읽었어요.',
}

local function render(parent, data, ctx, disabled)
    local brief = data.brief
    if not brief then return end
    local section = el(parent, 'briefing', 'section', {
        class = 'column briefing ' .. brief.phase, ['aria-label'] = '프로젝트 요약',
    })
    local head = el(section, 'head', 'div', {class = 'row'})
    ctx.label(head, 'title', 'section-title grow', '프로젝트 요약')
    local action = if brief.speaking then 'brief-stop' else 'brief-start'
    ctx.button(head, 'speech', 'flat brief-action ' .. action,
        if brief.speaking then '읽기 중지' else '소리로 듣기', if brief.speaking then 'stop' else nil,
        function(ui) ui.send(brief.token, action, '') end,
        brief.phase == 'stopping' or (not brief.speaking and disabled))
    ctx.label(section, 'preview', 'brief-text', brief.text)
    local message = brief.issue or status[brief.phase]
    if message then
        el(section, 'status', 'span', {
            class = 'brief-status ' .. (if brief.issue then 'failed' else 'muted'), role = 'status', text = message,
        })
    end
end

return {render = render}
