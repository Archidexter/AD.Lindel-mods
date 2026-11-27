-- LindelOBR — игровой мост нейромода AD.Lindel для Oblivion Remastered (UE4SS, Lua).
--
-- ЧТО ДЕЛАЕТ. Мозг (память, характеры, нейросеть, голос) живёт в лаунчере AD.Lindel. Здесь — только глаза и руки в игре:
--   * раз в 300 мс пишет снимок состояния в io\state.json: где игрок, кто рядом, на кого он смотрит, открыт ли диалог и с кем;
--   * выполняет команды лаунчера из файлов io\cmd_<n>.txt: консольные команды Oblivion (additem, moddisposition, startcombat,
--     addscriptpackage, equipitem …), каждая строка «con<TAB>команда».
-- Файлы, а не сеть: в Lua UE4SS нет сокетов, а файл переживает перезапуск любой из сторон.
--
-- ОТКУДА ИМЕНА. Классы и функции UE взяты из exe игры (строки отражения UHT), а не из запуска. Где у функции несколько вероятных хозяев или
-- форм вызова, мост пробует их по очереди и запоминает сработавшую; что нашлось и что нет — пишет в io\diag.txt (по нему чинится мост).

local MOD_DIR = (debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/"):gsub("/Scripts/main%.lua$", ""))
local IO = MOD_DIR .. "/io/"
local VERSION = "0.1.0"

local function now() return os.time() end
local function fwrite(path, text)
  local tmp = path .. ".tmp"
  local f = io.open(tmp, "wb"); if not f then return false end
  f:write(text); f:close()
  os.remove(path); return os.rename(tmp, path)
end
local diagLines = {}
local function diag(s)
  diagLines[#diagLines + 1] = os.date("%H:%M:%S ") .. tostring(s)
  if #diagLines > 400 then table.remove(diagLines, 1) end
  fwrite(IO .. "diag.txt", table.concat(diagLines, "\n") .. "\n")
end
os.execute = nil  -- мосту не нужен запуск программ; закрыто, чтобы файл команд не мог им воспользоваться

-------------------------------------------------------------------------------- JSON (только запись)
local function jstr(s)
  s = tostring(s)
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" elseif c == "\n" then return "\\n" elseif c == "\r" then return "\\r" elseif c == "\t" then return "\\t" end
    return string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end
local function jenc(v)
  local t = type(v)
  if t == "nil" then return "null"
  elseif t == "boolean" then return v and "true" or "false"
  elseif t == "number" then if v ~= v or v == math.huge or v == -math.huge then return "null" end; return (math.type and math.type(v) == "integer") and tostring(v) or string.format("%.3f", v)
  elseif t == "string" then return jstr(v)
  elseif t == "table" then
    if v[1] ~= nil or next(v) == nil then   -- пустая таблица — пустой список (npcs, events)
      local out = {}; for i = 1, #v do out[i] = jenc(v[i]) end; return "[" .. table.concat(out, ",") .. "]"
    end
    local out = {}
    for k, x in pairs(v) do if k ~= "__array" then out[#out + 1] = jstr(k) .. ":" .. jenc(x) end end
    return "{" .. table.concat(out, ",") .. "}"
  end
  return "null"
end

-------------------------------------------------------------------------------- безопасные обращения к UE
local function valid(o)
  if o == nil or type(o) ~= "userdata" then return false end
  local ok, r = pcall(function() return o:IsValid() end)
  return ok and r == true
end
local function str(v)
  if v == nil then return nil end
  local ok, r = pcall(function()
    if type(v) == "string" or type(v) == "number" or type(v) == "boolean" then return tostring(v) end
    if v.ToString then return v:ToString() end
    if v.GetFullName then return v:GetFullName() end
    return tostring(v)
  end)
  return ok and r or nil
end
local function prop(o, name) local ok, r = pcall(function() return o[name] end); if ok then return r end; return nil end
local function call(o, fname, ...)
  local args = { ... }
  local ok, r = pcall(function() local f = o[fname]; if f == nil then error("no fn") end; return f(o, table.unpack(args)) end)
  if ok then return true, r end
  return false, r
end

-------------------------------------------------------------------------------- поиск функций по именам (один раз)
local WANT = {
  GetHoveredObjectTESForm = true, GetHexFormRefID = true, GetHexFormID = true, FormIDToString = true, GetBPFormID = true,
  GetSpeakerName = true, IsInDialogue = true, GetDisplayName = true, GetPlayerDisplayName = true,
  ExecuteCommand = true, Send_Console_Command = true, ShowSubtitle = true,
}
local FOUND = {}   -- имя функции -> { {cls=путь класса, full=полное имя} ... }
local scanned = false
local function scanFunctions()
  if scanned then return end
  scanned = true
  local n = 0
  local ok, err = pcall(function()
    ForEachUObject(function(obj)
      local cls = obj:GetClass()
      if cls and cls:GetFName():ToString() == "Function" then
        local fn = obj:GetFName():ToString()
        if WANT[fn] then
          local full = obj:GetFullName()                      -- «Function /Script/Altar.VSomething:GetHexFormRefID»
          local path = full:match("^Function (.+):[^:]+$")
          FOUND[fn] = FOUND[fn] or {}
          table.insert(FOUND[fn], { cls = path, full = full })
          n = n + 1
        end
      end
    end)
  end)
  if not ok then diag("scan: ошибка " .. tostring(err)) end
  for fn, list in pairs(FOUND) do for _, x in ipairs(list) do diag("scan: " .. fn .. " @ " .. tostring(x.cls)) end end
  for fn in pairs(WANT) do if not FOUND[fn] then diag("scan: НЕТ функции " .. fn) end end
  diag("scan: найдено " .. n)
end

-- Объект, у которого можно вызвать функцию класса cls: живой экземпляр (не шаблон) или, для библиотек функций, объект по умолчанию.
local function holderOf(clsPath)
  if not clsPath then return nil end
  local short = clsPath:match("%.([^%.]+)$")
  if short then
    local all = FindAllOf(short)
    if all then for _, o in ipairs(all) do if valid(o) and not o:GetFullName():find("Default__", 1, true) then return o end end end
  end
  local pkg, name = clsPath:match("^(.+)%.([^%.]+)$")
  if pkg then local cdo = StaticFindObject(pkg .. ".Default__" .. name); if valid(cdo) then return cdo end end
  return nil
end

-------------------------------------------------------------------------------- номер объекта Oblivion у актёра UE
local refMethod = nil   -- сработавший способ (пишется в diag)
local function hexOf(v)
  if v == nil then return nil end
  local s = str(v)
  if s and s:match("^%x%x%x%x%x%x%x%x$") then return s:upper() end
  if type(v) == "number" and v > 0 then return string.format("%08X", math.floor(v)) end
  local n = tonumber(s or "")
  if n and n > 0 then return string.format("%08X", n) end
  return nil
end

local function refIdOf(obj)
  if not valid(obj) then return nil end
  local tries = {}
  local comp = prop(obj, "TESRefComponent")
  local targets = { obj }
  if valid(comp) then table.insert(targets, 1, comp) end
  for _, o in ipairs(targets) do
    for _, fn in ipairs({ "GetHexFormRefID", "GetHexFormID", "GetBPFormID" }) do
      local ok, r = call(o, fn); if ok and hexOf(r) then refMethod = refMethod or (fn .. " у " .. o:GetClass():GetFName():ToString()); return hexOf(r) end
    end
    for _, p in ipairs({ "FormRefID", "RefID", "FormID", "FormId", "m_formID", "iFormID" }) do
      local v = prop(o, p); if hexOf(v) then refMethod = refMethod or ("свойство " .. p .. " у " .. o:GetClass():GetFName():ToString()); return hexOf(v) end
    end
  end
  -- библиотечные функции, найденные сканом: f(obj) -> строка/число
  for _, fn in ipairs({ "GetHexFormRefID", "FormIDToString", "GetHexFormID" }) do
    for _, x in ipairs(FOUND[fn] or {}) do
      local h = holderOf(x.cls)
      if h then
        for _, o in ipairs(targets) do
          local ok, r = call(h, fn, o); if ok and hexOf(r) then refMethod = refMethod or (fn .. "(obj) у " .. x.cls); return hexOf(r) end
        end
      end
    end
  end
  return nil
end

local function displayNameOf(obj)
  if not valid(obj) then return nil end
  local comp = prop(obj, "TESRefComponent")
  local list = { obj }
  if valid(comp) then table.insert(list, 1, comp) end
  for _, o in ipairs(list) do
    if valid(o) then
      for _, fn in ipairs({ "GetDisplayName", "GetFullName_TES", "GetName" }) do
        local ok, r = call(o, fn); local s = ok and str(r) or nil
        if s and #s > 0 and not s:find("/", 1, true) then return s end
      end
      for _, p in ipairs({ "DisplayName", "FullName", "Name" }) do
        local s = str(prop(o, p)); if s and #s > 0 and not s:find("/", 1, true) and s ~= "None" then return s end
      end
    end
  end
  return nil
end

-------------------------------------------------------------------------------- консоль Oblivion
local ksl = nil
local conMode = nil   -- 3 | 4 | "obv3" | "obv4" — сработавшая форма вызова
local function playerController()
  local pcs = FindAllOf("PlayerController")
  if pcs then for _, p in ipairs(pcs) do if valid(p) and not p:GetFullName():find("Default__", 1, true) then return p end end end
  return nil
end
local function console(cmd)
  if not valid(ksl) then ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
  local pc = playerController()
  if not valid(ksl) or not valid(pc) then return false, "нет KismetSystemLibrary или PlayerController" end
  local forms = conMode and { conMode } or { 3, 4, "obv3", "obv4" }
  local lastErr = nil
  for _, m in ipairs(forms) do
    local text = (m == "obv3" or m == "obv4") and ("ObvConsole " .. cmd) or cmd
    local ok, err = pcall(function()
      if m == 3 or m == "obv3" then ksl:ExecuteConsoleCommand(pc, text, pc)
      else ksl:ExecuteConsoleCommand(pc, text, pc, false) end
    end)
    if ok then if conMode ~= m then conMode = m; diag("консоль: форма вызова " .. tostring(m)) end; return true end
    lastErr = err
  end
  return false, tostring(lastErr)
end

-------------------------------------------------------------------------------- состояние
local function vec(a) if not a then return nil end; return { x = a.X, y = a.Y, z = a.Z } end
local function playerPawn()
  local all = FindAllOf("VOblivionPlayerCharacter")
  if all then for _, p in ipairs(all) do if valid(p) and not p:GetFullName():find("Default__", 1, true) then return p end end end
  return nil
end

local dialogVM = nil
local function dialogState()
  if not valid(dialogVM) then
    for _, cn in ipairs({ "VDialogueMenuViewModel", "DialogueMenuViewModel" }) do
      local all = FindAllOf(cn)
      if all then for _, o in ipairs(all) do if valid(o) and not o:GetFullName():find("Default__", 1, true) then dialogVM = o break end end end
      if valid(dialogVM) then break end
    end
  end
  local d = { open = false }
  if valid(dialogVM) then
    local ok, r = call(dialogVM, "IsInDialogue"); if ok and r ~= nil then d.open = (r == true) end
    local okn, n = call(dialogVM, "GetSpeakerName"); local s = okn and str(n) or str(prop(dialogVM, "SpeakerName"))
    if s and #s > 0 then d.speaker = s end
    if d.open == false and prop(dialogVM, "bIsInDialogue") == true then d.open = true end
  end
  return d
end

local function hoverState()
  local list = FOUND.GetHoveredObjectTESForm or {}
  for _, x in ipairs(list) do
    local h = holderOf(x.cls)
    if h then
      local ok, form = call(h, "GetHoveredObjectTESForm")
      if ok and valid(form) then
        return { ref = refIdOf(form), name = displayNameOf(form), cls = form:GetClass():GetFName():ToString() }
      end
    end
  end
  return nil
end

local events, evId = {}, 0
local function event(kind, data)
  evId = evId + 1
  data = data or {}; data.id = evId; data.kind = kind; data.t = now()
  events[#events + 1] = data
  if #events > 40 then table.remove(events, 1) end
end

local nextCmd = 1
local lastDialog, lastHoverRef = false, nil
local firstWorld = true
local function snapshot()
  local p = playerPawn()
  local st = { v = VERSION, t = now(), nextCmd = nextCmd, inGame = valid(p), events = events, refMethod = refMethod, conMode = conMode and tostring(conMode) or nil }
  if not valid(p) then return st end
  if firstWorld then firstWorld = false; scanFunctions(); event("world") end
  local ok, loc = pcall(function() return p:K2_GetActorLocation() end)
  local okr, rot = pcall(function() return p:K2_GetActorRotation() end)
  st.player = { pos = ok and vec(loc) or nil, yaw = okr and rot and rot.Yaw or nil, ref = "00000014" }
  for _, x in ipairs(FOUND.GetPlayerDisplayName or {}) do
    local h = holderOf(x.cls)
    if h then local okn, n = call(h, "GetPlayerDisplayName"); local s = okn and str(n) or nil; if s and #s > 0 then st.player.name = s break end end
  end
  local d = dialogState(); st.dialog = d
  if d.open ~= lastDialog then event(d.open and "dialogOpen" or "dialogClose", { speaker = d.speaker }); lastDialog = d.open end
  local hv = hoverState(); st.hover = hv
  if hv and hv.ref ~= lastHoverRef then lastHoverRef = hv.ref end
  -- NPC вокруг: актёры UE с парой в мире Oblivion, ближе 40 м
  local npcs = {}
  local all = FindAllOf("VPairedCharacter") or {}
  local pl = ok and loc or nil
  for _, c in ipairs(all) do
    if valid(c) and c ~= p and not c:GetFullName():find("Default__", 1, true) and not c:GetClass():GetFName():ToString():find("Player", 1, true) then
      local okc, cl = pcall(function() return c:K2_GetActorLocation() end)
      if okc and cl and pl then
        local dx, dy, dz = cl.X - pl.X, cl.Y - pl.Y, cl.Z - pl.Z
        local dist = math.sqrt(dx * dx + dy * dy + dz * dz) / 100
        if dist < 40 then npcs[#npcs + 1] = { ref = refIdOf(c), name = displayNameOf(c), d = dist, pos = vec(cl), cls = c:GetClass():GetFName():ToString() } end
      end
    end
  end
  table.sort(npcs, function(a, b) return a.d < b.d end)
  while #npcs > 12 do table.remove(npcs) end
  st.npcs = npcs
  return st
end

-------------------------------------------------------------------------------- команды лаунчера
local function runCommandFile(path)
  local f = io.open(path, "rb"); if not f then return false end
  local text = f:read("a"); f:close(); os.remove(path)
  for line in text:gmatch("[^\r\n]+") do
    local verb, rest = line:match("^(%w+)\t?(.*)$")
    if verb == "con" then
      local ok, err = console(rest)
      if not ok then diag("консоль не выполнила «" .. rest .. "»: " .. tostring(err)) ; event("conFail", { cmd = rest }) end
    elseif verb == "scan" then
      scanned = false; scanFunctions()
    elseif verb == "dump" then
      -- свойства класса объекта под прицелом и игрока: для починки моста по io\diag.txt
      local p = playerPawn()
      for _, o in ipairs({ p, prop(p or {}, "TESRefComponent") }) do
        if valid(o) then
          local names = {}
          pcall(function() o:GetClass():ForEachProperty(function(pp) names[#names + 1] = pp:GetFName():ToString() end) end)
          diag("dump " .. o:GetClass():GetFName():ToString() .. ": " .. table.concat(names, ","))
        end
      end
    elseif verb == "ping" then
      event("pong", { arg = rest })
    end
  end
  return true
end

local busy = false
LoopAsync(300, function()
  if busy then return false end
  busy = true
  ExecuteInGameThread(function()
    local ok, err = pcall(function()
      -- команды: по порядку номеров, без пропусков
      for _ = 1, 8 do
        local path = IO .. "cmd_" .. nextCmd .. ".txt"
        local f = io.open(path, "rb")
        if not f then break end
        f:close()
        runCommandFile(path)
        nextCmd = nextCmd + 1
      end
      fwrite(IO .. "state.json", jenc(snapshot()))
    end)
    if not ok then diag("цикл: " .. tostring(err)) end
    busy = false
  end)
  return false
end)

-- Лаунчер при запуске моста начинает нумерацию с 1: старые файлы прошлой игры убираются
for i = 1, 500 do os.remove(IO .. "cmd_" .. i .. ".txt") end
diag("LindelOBR " .. VERSION .. " загружен, папка " .. MOD_DIR)
