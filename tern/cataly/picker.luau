-- Project only the live OMP sheet. Neither the protocol IDs nor untrusted
-- action strings become client event targets. Operations belong to one view.
local PAGE = 20
local LAYER = {root = 'layer', nodes = 120, depth = 10, max_chars = 24000}
local CHILD = {root = 'main', nodes = 5000, depth = 14, max_chars = 64000}
local EMPTY = {}
local FOREIGN = '다른 입력 창이 열려 있어요. 원본에서 먼저 확인해 주세요.'
local CHANGED = '선택 화면이 바뀌었어요. 다시 확인해 주세요.'
local SAVE = 'OMP 설정에 저장합니다. 이후 작업에도 적용됩니다.'
local names = {
    all = '전체', roles = '역할', chat = '대화', tiny = '경량', image = '이미지', tts = '음성 합성',
    stt = '음성 인식', search = '검색', judge = '평가', embedding = '임베딩', rerank = '재정렬',
    video = '영상', kind = '유형', ['source:project'] = '프로젝트', ['source:user'] = '사용자',
    ['source:bundled'] = '기본 제공', auto = '자동', off = '끄기', minimal = '최소', low = '낮음',
    medium = '보통', high = '높음', xhigh = '매우 높음', max = '최대', inherit = '상속',
}
local fields = {
    Context = '컨텍스트', ['Compacts at'] = '압축 시점', ['Max output'] = '최대 출력',
    Model = '모델', Source = '출처', File = '파일', Status = '상태', Thinking = '추론',
    Cost = '비용', Input = '입력', Output = '출력', Provider = '제공자', Speed = '속도',
    Price = '가격', Reasoning = '추론', Intelligence = '지능 지수', Vision = '이미지 입력',
}
local terms = {
    Project='프로젝트', User='사용자', Bundled='기본 제공', Enabled='활성', Disabled='비활성',
    off='끄기', on='켜기', auto='자동', free='무료', text='텍스트', yes='지원', no='미지원',
    ['No project agents']='프로젝트 에이전트 없음', ['No user agents']='사용자 에이전트 없음',
    ['No bundled agents']='기본 에이전트 없음', ['Select an agent']='에이전트를 선택하세요.',
}
local titles = {switch = '모델 선택', roles = '모델과 역할', agents = '에이전트 설정'}
local actions = {
    configure = '설정', model = '모델 변경', reload = '새로고침', task = '작업 모델',
    ['roles:pick'] = '모델 지정', ['roles:fallback'] = '대체 모델 추가', ['roles:thinking'] = '추론 강도',
    ['roles:clear'] = '지정 해제', ['roles:cycle'] = '순환 목록 변경', refresh = '제공자 새로고침',
    stripApply = '선택 적용', apply = '선택 적용', back = '뒤로', close = '뒤로',
}
local stripNames = {
    Enable = '활성화', Disable = '비활성화', ['agent default'] = '에이전트 기본값',
    ['pick model…'] = '모델 선택', ['clear override'] = '지정 해제', on = '켜기', off = '끄기',
    auto = '자동', inherit = '상속', min = '최소', high = '높음', medium = '보통', low = '낮음',
    xhigh = '매우 높음', max = '최대',
}

local function plain(value, limit)
    if type(value) == 'table' then
        local fragments = {}
        for i, span in ipairs(value.spans or value) do
            if i > 48 then break end
            if type(span) == 'table' and type(span.t) == 'string' then fragments[#fragments+1] = span.t end
        end
        value = table.concat(fragments)
    elseif type(value) == 'number' then value = tostring(value) end
    if type(value) ~= 'string' or value == '' then return '' end
    local at = utf8.offset(value, (limit or 128) + 1)
    if at and at <= #value then value = value:sub(1, at - 1) .. '…' end
    return (value:gsub('%c', ' '):gsub('\194[\128-\159]', ''))
end
local function valid(id)
    return type(id) == 'string' and id ~= '' and #id <= 1024 and not id:find('%c')
end
local function find(list, id)
    if id then for _, item in ipairs(list or EMPTY) do if item.id == id then return item end end end
end
local function nodeWith(root, role)
    if root.p and root.p.role == role then return root end
    for _, child in ipairs(root.c or EMPTY) do
        local found = nodeWith(child, role)
        if found then return found end
    end
end
local function nested(cx, pane, surface)
    local tree = cx.session:surface(pane, CHILD)
    local card = tree and tree.main and tree.main.c and tree.main.c[1]
    if not card or not tree.surface or tree.surface.id ~= surface.id or card.k ~= 'card'
        or not card.p or card.p.role ~= 'omp.hub.agents' or not valid(card.id) then return nil, FOREIGN end
    local list = nodeWith(card, 'omp.model-browser.list')
    if not list or list.k ~= 'list' or not valid(list.id) then return nil, FOREIGN end
    local items = {}
    for _, n in ipairs(list.c or EMPTY) do
        if n.k == 'item' and n.p and valid(n.id) then
            items[#items+1] = {id=n.id,label=n.p.label,detail=n.p.value,disabled=n.p.disabled}
        end
    end
    local function status(root)
        if root.k=='text' and root.id:sub(-7)=='/status' and root.p then
            return plain(root.p.spans or root.p.text)
        end
        for _,n in ipairs(root.c or EMPTY) do
            local value=status(n)
            if value then return value end
        end
    end
    local caption=status(card)
    if caption then
        local field,agent=caption:match('^Picking (.+) override for (.+)$')
        if agent then caption=agent..'  ·  '..(if field=='model' then '모델' else field) end
    end
    return {id=list.id, closeId=card.id, p={items=items, selected=list.p.selected, noun='agent-models',
        total=#items+(list.more or 0)}, more=list.more, caption=caption, c={}}
end

-- OMP may send all rows once then filter/sort solely via order, including
-- headers. Never offer an item that is not in the current scope.
local function ordered(p)
    local rows, index, commands = {}, {}, 0
    for _, item in ipairs(p.items or EMPTY) do
        if item.id=='new' or item.id=='newRole' or item.id=='newFallback' then
            commands+=1
        elseif valid(item.id) and not index[item.id] then
            index[item.id] = item
            if type(p.order) ~= 'table' then rows[#rows+1] = item end
        end
    end
    if type(p.order) == 'table' then
        for _, id in ipairs(p.order) do
            if type(id) == 'string' and index[id] then rows[#rows+1] = index[id] end
        end
    end
    return rows, index, commands
end
local function identify(s, task)
    local p, selected = s.node.p, s.selected
    local strip, confirm = p.strip, p.confirm
    s.subtitle, s.stripLabel = plain(p.subtitle), plain(strip and strip.label)
    s.confirmText = if confirm then plain(confirm.text or confirm.label,220) else ''
    s.selectedLabel = if selected then plain(selected.label) else ''
    s.price = plain(selected and selected.facts and selected.facts.price)
    local selectedDisabled = if selected then plain(selected.disabled) else ''

    -- IDs, not just row positions: the same ordinal can denote another
    -- role after a reload. Strip IDs are positional, so include their labels.
    local parts = {s.surface .. '\n' .. s.mode .. '\n' .. s.node.id,
        p.noun or '',s.subtitle,p.scope or '',p.tab or '',p.selected or '',p.focus or '',p.state or '',
        p.level and p.level.value or '',strip and strip.selected or '',s.stripLabel,
        confirm and plain(confirm.act) or '',s.confirmText,table.concat(p.current or EMPTY, '\0'),s.price,
        p.level and p.level.disabled and '-'..plain(p.level.disabled) or '',p.level and plain(p.level.detail) or ''}
    for _, item in s.rows do parts[#parts+1] = item.id end
    local assign, pick, back
    for _, list in {p.scopes or EMPTY,p.tabs or EMPTY,p.actions or EMPTY,
        strip and strip.items or EMPTY,p.level and p.level.steps or EMPTY} do
        local isAction = list == p.actions
        for _, item in ipairs(list) do
            local id = item.id
            if valid(id) then
                parts[#parts+1] = id .. ':' .. plain(item.label) .. (item.on and '+' or '') .. (item.disabled and '-' or '')
                if isAction then
                    if id=='task' and not task then task=item
                    elseif id=='assign' and not assign then assign=item
                    elseif id=='roles:pick' then pick=true
                    elseif id=='back' then back=true end
                end
            end
        end
    end
    s.isTask = task and task.on == true
    s.rowAction = if pick then 'roles:pick' elseif assign and assign.label=='Assign role' then 'assign' else nil
    s.closeAction = if confirm then 'cancel' elseif back then 'back' else 'close'

    if s.mode=='screen' then
        parts[#parts+1] = s.node.caption or ''
        if #s.rows == 0 then parts[#parts+1] = '' end
        for _, row in ipairs(s.rows) do
            parts[#parts+1] = if row==selected then s.selectedLabel..':'..selectedDisabled
                else plain(row.label)..':'..plain(row.disabled)
        end
    end
    if selected then
        parts[#parts+1] = s.selectedLabel
        parts[#parts+1] = selectedDisabled
        parts[#parts+1] = plain(selected.dot)
    end
    s.identity = table.concat(parts, '\0')
end
local function inspect(cx, pane, kind, base)
    local tree = cx.session:surface(pane, LAYER)
    local sf = type(tree) == 'table' and tree.surface
    if not sf or not valid(sf.id) or sf.role ~= 'omp.session' then return nil, CHANGED end
    local node, task
    if sf.mode == 'screen' and kind == 'agents' and sf.id ~= base then
        local err
        node,err = nested(cx,pane,sf)
        if not node then return nil,err end
    else
        if sf.mode ~= 'inline' or sf.id ~= base then return nil, CHANGED end
        local children = tree.main and tree.main.c or EMPTY
        if #children == 0 then return nil end
        node = children[1]
        if #children ~= 1 or tree.main.more or node.k ~= 'picker' or not node.p or not valid(node.id) then return nil, FOREIGN end
        local p = node.p
        if kind == 'switch' then
            if p.noun ~= 'models' then return nil, FOREIGN end
            if p.anchor ~= 'composer' and not p.level then
                task = find(p.actions, 'task')
                if not task then return nil, FOREIGN end
            end
        elseif kind == 'roles' then
            if p.title ~= 'Models' or (p.noun ~= 'models' and p.noun ~= 'roles' and p.noun ~= 'presets') then return nil, FOREIGN end
        elseif kind ~= 'agents' or p.noun ~= 'agents' or p.title ~= 'Agents' then return nil, FOREIGN end
    end
    local p = node.p
    local rows,index,commands = ordered(p)
    local sample = {surface=sf.id,mode=sf.mode,kind=kind,node=node,rows=rows,selected=index[p.selected],
        commands=commands,busy=p.state=='loading' or (kind=='agents' and #rows==0 and not p.empty)}
    identify(sample,task)
    return sample
end

local function disabled(item)
    if item.disabled then return terms[item.disabled] or (if type(item.disabled)=='string' then plain(item.disabled) else '현재 선택할 수 없어요.') end
end
local function translated(value)
    local text=plain(value)
    return terms[text] or text
end
local function join(parts, item)
    if item and item ~= '' then parts[#parts+1] = item end
end
local function rowInfo(row, kind)
    local f = row.facts or EMPTY
    local parts = {}
    if kind == 'agents' then
        join(parts, translated(f.source)); join(parts, translated(f.model))
        if f.prewalk and plain(f.prewalk)~='off' then join(parts, 'Prewalk ' .. translated(f.prewalk)) end
        if f.advisor and plain(f.advisor)~='off' then join(parts, 'Advisor ' .. translated(f.advisor)) end
    else
        join(parts, plain(f.model)); join(parts, plain(f.thinking))
        if f.ctx then
            local tokens = if type(f.ctx)=='number' and f.ctx>=1000 then string.format('%.4gK',f.ctx/1000) else plain(f.ctx)
            join(parts, tokens .. ' 토큰')
        end
        if f.price then join(parts, if f.price == 'free' then '무료' else plain(f.price)) end
        if f.speed then join(parts, plain(f.speed) .. ' t/s') end
        if f.int then join(parts, 'Int ' .. plain(f.int)) end
    end
    local tags = {}
    for _, chip in ipairs(row.chips or EMPTY) do if chip.on then join(tags,plain(chip.text,36)) end end
    for _, badge in ipairs(row.badges or EMPTY) do if badge.text ~= f.price then join(tags,plain(badge.text,36)) end end
    return table.concat(parts,'  ·  '), table.concat(tags,' · ')
end
local function matches(row, query)
    if query == '' then return true end
    if query:sub(1,1) == '@' then
        local role = query:sub(2)
        for _,chip in ipairs(row.chips or EMPTY) do
            if plain(chip.text):lower():find(role,1,true) then return true end
        end
        return row.id:sub(1,5)=='role:' and row.id:lower():find(role,6,true) ~= nil
    end
    return row.id:lower():find(query,1,true) or plain(row.label):lower():find(query,1,true)
        or plain(row.detail,300):lower():find(query,1,true)
end
local function details(v,s)
    local function add(key, value)
        if key ~= '' and value ~= '' and #v.details < 18 then
            v.details[#v.details+1] = {label=fields[key] or key, text=terms[value] or value}
        end
    end
    if s.selected then
        if s.kind == 'switch' then add('모델 ID',plain(s.selected.id)) end
        local info,tags=rowInfo(s.selected,s.kind)
        if s.kind=='switch' then add('정보',info) end
        add('역할',tags)
    end
    for _,child in ipairs(s.node.c or EMPTY) do
        local p=child.p or EMPTY
        if child.k=='kv' then
            for _,fact in ipairs(p.items or EMPTY) do add(plain(fact.k,50),plain(fact.v,220)) end
        elseif child.k=='md' then v.preview=plain(p.text,400) end
    end
end

local function view(s,query,page)
    local p,kind = s.node.p,s.kind
    local quick,agent,child = kind=='switch',kind=='agents',s.mode=='screen'
    local isTask, plan = s.isTask, s.plan
    local level = if plan then plan.level elseif p.level and not p.level.disabled then p.level.value else nil
    local role = if kind=='roles' then s.subtitle:match('^Assigning (.+)$') else nil
    local display = if kind=='roles' then nodeWith(s.node,'omp.picker.title') else nil
    local displayName = if display then plain(display.p.text or display.p.spans) else nil
    local sub = if child then s.node.caption or '에이전트 모델 선택' elseif quick then (if isTask then '작업 모델' else '현재 대화')
        elseif agent then '활성화 · 모델 · Prewalk · Advisor' elseif role then role..' 역할에 사용할 모델 선택' else 'OMP 기본 모델과 역할 설정'
    local v = {title=titles[kind],subtitle=sub,query=query or '',placeholder=if agent and not child then '에이전트 검색' else '모델, 제공자 또는 @역할 검색',
        busy=s.busy,rows={},scopes={},tabs={},strip={},steps={},actions={},details={},
        empty=if s.busy then '목록을 불러오는 중…' elseif p.state=='error' then plain(p.error or p.empty) else '조건에 맞는 항목이 없어요.'}
    if s.reserving then
        v.reserving, v.title, v.subtitle = true, '모델 예약', '작업이 끝나면 이 대화에만 적용해요.'
    end
    local ops, ordinal = {}, 0
    s.ops = ops
    local function add(list,label,event,options)
        local b = options or {}
        ordinal+=1
        -- A change in available effort steps must not detach the focused row.
        local id = if list==v.rows then 'r'..tostring(#list+1) else 'k'..tostring(ordinal)
        b.id,b.label=id,label
        local info=b.expect
        b.expect=nil
        b.disabled=if b.reason or not event then true else nil
        ops[id]={control=b,event=event,expect=info}
        list[#list+1]=b
        return b
    end
    local function action(name,value)
        return {ev='action',act=name,value=value}
    end
    local strip=p.strip
    local target=s.selectedLabel
    local confirm = (if role then role .. ' → ' else '') .. '“' .. target .. '”\n' .. SAVE
    local function group(src,dst,active,name)
        for _,item in ipairs(src or EMPTY) do
            -- A disabled provider is a login route, not an available choice.
            if item.disabled and valid(item.id) and item.id:sub(1,9)=='provider:' then continue end
            if valid(item.id) then
                local label=names[item.id] or plain(item.label,64)
                if type(item.count)=='number' then label ..= '  '..item.count end
                add(dst,label,action(name,item.id),{on=active==item.id,reason=disabled(item)})
            end
        end
    end
    local controlsLocked = strip or p.confirm
    if not controlsLocked then
        if not s.reserving then
            group(p.scopes,v.scopes,p.scope,'scope')
            group(p.tabs,v.tabs,p.tab,'tab')
        end
        if p.level and p.level.disabled then
            v.hint='이 모델에서는 추론 강도를 조절할 수 없어요.'
        elseif p.level then
            v.stepsLabel='추론 강도'
            for _,step in ipairs(p.level.steps or EMPTY) do
                if valid(step.id) then
                    add(v.steps,names[step.id] or plain(step.label),action('level',step.id),
                        {on=step.id==level,reason=disabled(step)})
                end
            end
        end
    end
    local function stripOption(item,label,name)
        local cfg=agent and (label:match('^model:') or label:match('^advisor:') or label:match('^prewalk:'))
        local nested=agent and label=='pick model…'
        local reason=disabled(item)
        if agent and label=='pattern…' then reason='모델 선택에서 이름으로 검색하세요.' end
        local persist=not cfg and not nested
        local mapping = if label=='default' and kind=='roles' and not item.on then displayName else nil
        return reason, if persist then confirm..'\n'..s.stripLabel..' → '..name else nil,
            {nested=nested,persistent=persist,model=mapping}
    end
    local stripChoice, stripReason, stripConfirm, stripExpect
    if strip then
        v.placeholder=''
        v.stripLabel=s.stripLabel
        local selectedId=strip.selected
        for _,item in ipairs(strip.items or EMPTY) do
            local id=item.id
            if not stripChoice and selectedId and id==selectedId then stripChoice=item end
            if valid(id) then
                local label=plain(item.label)
                local name=stripNames[label] or label
                local reason,message,expect=stripOption(item,label,name)
                if item==stripChoice then stripReason,stripConfirm,stripExpect=reason,message,expect end
                if agent then
                    name = name:gsub('^model: ', '모델  ·  '):gsub('^prewalk: ', 'Prewalk  ·  '):gsub('^advisor: ', 'Advisor  ·  ')
                    name = name:gsub(' off$', ' 끄기'):gsub(' auto$', ' 자동'):gsub('^pattern…$', '패턴 입력')
                end
                add(v.strip,name,action('strip',id),{on=item.on,reason=reason,confirm=message,expect=expect})
            end
        end
    end
    local match=(query or ''):lower():match('^%s*(.-)%s*$')
    local visible = s.rows
    if match~='' then
        visible={}
        for _,r in ipairs(s.rows) do if matches(r,match) then visible[#visible+1]=r end end
    end
    v.total=#visible
    v.pages=math.max(1,math.ceil(v.total/PAGE))
    v.page=math.clamp(math.floor(page or 1),1,v.pages)
    local first=(v.page-1)*PAGE+1
    local current = {}
    for _,id in ipairs(p.current or EMPTY) do current[id]=true end
    local modelEvent, modelConfirm, modelExpect, modelReason
    for i=first,math.min(first+PAGE-1,v.total) do
        local row=visible[i]
        local selected=row.id==p.selected
        local label=if selected then target else plain(row.label)
        local meta,tag=rowInfo(row,kind)
        local reason=disabled(row)
        if agent and not child and row.id:sub(1,6)=='agent:' and row.disabled then reason,tag=nil,'비활성' end
        local opts={detail=plain(row.detail,230),meta=meta,tag=tag,selected=selected,current=current[row.id],reason=reason}
        if quick and label~=row.id then opts.detail=plain(row.id) end
        local event
        if not controlsLocked then
            if child or not selected then
                event={ev='select',item=row.id}
                if child then
                    opts.confirm=sub..' → '..label..'\n'..SAVE
                    opts.expect={persistent=true}
                end
            elseif quick then
                if not modelEvent then
                    local description=label..(if level then ' · '..(names[level] or plain(level)) else '')
                    modelEvent,modelReason={ev='activate',item=row.id},reason
                    if plan then
                        modelConfirm=description..'\n'..plain(row.id)..'\n다음 대기 시점에 이 대화에만 적용해요. 후속 지시가 먼저 시작될 수 있어요.'
                            ..'\n대화를 바꾸거나 작업 공간을 닫으면 예약이 취소돼요. 이후 요청 비용이 달라질 수 있어요.'
                        modelExpect={reservation=description}
                        modelReason=plan.reason or reason
                        if not modelReason and plan.current==row.id and (not level or level==p.level.value) then
                            modelReason='이미 사용 중인 설정이에요.'
                        end
                    else
                        local scope=if isTask then '작업 모델' else '현재 대화 모델'
                        modelConfirm=scope..'을 변경합니다.\n'..description..'\n'..plain(row.id)
                        modelExpect={closes=true,model=if isTask then nil else label}
                    end
                end
                if not modelReason then event,opts.confirm,opts.expect=modelEvent,modelConfirm,modelExpect end
            elseif agent then event=action('configure')
            elseif s.rowAction then event=action(s.rowAction) end
        end
        local b=add(v.rows,label,event,opts)
        if selected then v.selected=b.id end
    end
    if (tonumber(p.total) or 0)>#s.rows+s.commands or s.node.more then v.hint='OMP에서 현재 불러온 항목만 표시합니다.' end
    if p.state=='error' and (not v.empty or v.empty=='') then v.empty='목록을 불러오지 못했습니다.' end
    if p.confirm then
        add(v.actions,'확인',action(p.confirm.act or 'confirm'),{primary=true,confirm=confirm..'\n'..s.confirmText,expect={persistent=true}})
        add(v.actions,'취소',action('cancel'))
    elseif modelEvent then
        add(v.actions,if plan then '모델 예약' else '모델 적용',modelEvent,
            {primary=true,confirm=modelConfirm,reason=modelReason,expect=modelExpect})
    end
    if not p.confirm and not s.reserving then
        for _,a in ipairs(p.actions or EMPTY) do
            local id=a.id
            local label=actions[id]
            local opts
            if id=='apply' or id=='stripApply' then
                if stripChoice then
                    -- The raw selected ID may match an option that wasn't rendered.
                    if not stripExpect then
                        local text=plain(stripChoice.label)
                        stripReason,stripConfirm,stripExpect=stripOption(stripChoice,text,stripNames[text] or text)
                    end
                    opts={on=stripChoice.on,reason=stripReason,confirm=stripConfirm,expect=stripExpect,primary=true}
                    label=if stripConfirm then '선택 적용' else '열기'
                else label=nil end
            else
                opts={on=a.on,reason=disabled(a),primary=a.primary,danger=a.danger}
                if id=='assign' then
                    if a.label=='Assign role' then label='역할에 지정' else label='역할 적용'; opts.confirm=confirm end
                elseif id=='toggle' and agent then
                    label=if a.on then '비활성화' else '활성화'
                    opts.confirm='“'..target..'” 에이전트 '..label..' · '..SAVE
                elseif id=='roles:clear' or id=='roles:cycle' then opts.confirm=confirm
                elseif id=='close' and (not strip and a.label~='Cancel' and a.label~='Keep') then label=nil end
            end
            if label and (not quick or id=='task') then
                if opts.confirm and not opts.expect then
                    opts.expect={persistent=true,model=if role=='DEFAULT' and id=='assign' then displayName else nil}
                end
                if not v.selected and not strip and (id=='configure' or id=='toggle' or id=='model' or id=='assign' or id:sub(1,6)=='roles:') then
                    opts.reason='대상을 먼저 선택하세요.'
                end
                add(v.actions,label,action(id),opts)
            end
        end
    end
    if v.selected or controlsLocked then details(v,s) end
    return v
end

local function event(s,_,id,confirmed)
    local op=s.ops and s.ops[id]
    if not op or op.control.id~=id or op.control.disabled or not op.event
        or (op.control.confirm~=nil)~=(confirmed==true) then return nil,CHANGED end
    local e=table.clone(op.event)
    e.sf,e.id=s.surface,s.node.id
    return e,nil,op.expect or EMPTY
end
local function close(s)
    return {sf=s.surface,ev='action',id=s.node.closeId or s.node.id,act=s.closeAction}
end
return {inspect=inspect,view=view,event=event,close=close}
