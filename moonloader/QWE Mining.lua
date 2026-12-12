-- QWE Mining — загрузчик (открытая часть).
-- Здесь НЕТ логики фермы. Весь код скрипта лежит в qwe_mining_core.dat
-- (урезанный байткод LuaJIT), поэтому игроки не могут его прочитать или изменить.
--
--  * DEV-сборка (ПК автора): если рядом лежит исходник "qwe_mining_core.src",
--    загрузчик при каждом запуске компилирует его в урезанный байткод
--    "qwe_mining_core.dat" и запускает ядро. Автообновление в dev выключено.
--  * RELEASE-сборка (игроки): поставляется только "qwe_mining_core.dat".
--    Загрузчик загружает его и сам обновляет ядро с GitHub (version.json -> .dat).
--
-- Ядро общается с загрузчиком через глобальную таблицу _G.QWE_MINING_UPD.


-- Android (MonetLoader): свой разделитель путей и своё ядро. Байткод с ПК на телефоне не грузится
-- (другая сборка LuaJIT), поэтому ядро для телефона — отдельный файл qwe_mining_core.android.dat.
local MOBILE = MONET_VERSION ~= nil
-- ПК и Android — разные репозитории (ядра разные: байткод 32 и 64 бит)
local REPO = MOBILE and 'thepleinairstudio/qwe-mining-android' or 'thepleinairstudio/qwe-mining'
local SEP  = MOBILE and '/' or '\\'
local dir  = getWorkingDirectory()
local SRC  = dir .. SEP .. 'qwe_mining_core.src'
local DAT  = dir .. SEP .. (MOBILE and 'qwe_mining_core.android.dat' or 'qwe_mining_core.dat')
local TMPJ = dir .. SEP .. 'qwe_mining_update.json'
local TMPD = DAT .. '.new'
local DEVF = dir .. SEP .. 'qwe_dev.txt' -- Android: если есть — исходник после сборки не удаляется
local CORE_DEF = MOBILE and 'monetloader/qwe_mining_core.android.dat' or 'moonloader/qwe_mining_core.dat'
local MIN_CORE = 40000
local MARK     = 'QWE_MINING_UPD'       -- по этой строке узнаём «наш» загрузчик при самообновлении
local LOG      = '[QWE Mining loader]'
local DEV_SKIP = true                   -- у автора автообновление выключено совсем

local function readFile(p) local f = io.open(p, 'rb'); if not f then return nil end local s = f:read('*a'); f:close(); return s end
local function writeFile(p, d) local f = io.open(p, 'wb'); if not f then return false end f:write(d); f:close(); return true end
local function exists(p) local f = io.open(p, 'rb'); if f then f:close(); return true end return false end
local function verNum(v)
	local a, b, c = tostring(v or ''):match('(%d+)%.?(%d*)%.?(%d*)')
	return (tonumber(a) or 0) * 1000000 + (tonumber(b) or 0) * 1000 + (tonumber(c) or 0)
end

-- Общий интерфейс для ядра. Ядро читает .code/.ver и вызывает .check().
-- .code — короткий код состояния, ядро превращает его в свой локализованный текст.
local UPD = { busy = false, code = nil, ver = nil, dev = false }
_G.QWE_MINING_UPD = UPD
local function setStatus(code, ver) UPD.code, UPD.ver = code, ver end

-- ===================== автообновление (общий блок QWE, загрузчик v3) =====================
-- Одинаковый во всех загрузчиках QWE (источник: _tools/qwe-updater/updater.part.lua).
-- Перед блоком загрузчик задаёт: REPO, DAT, TMPJ, TMPD, CORE_DEF, MIN_CORE, MARK, LOG, DEV_SKIP,
-- UPD, setStatus, readFile, writeFile, exists, verNum.
--
-- Что чинит по сравнению с v1:
--  * raw.githubusercontent.com 5 минут отдаёт старые файлы и не смотрит на «?t=». Ядро и
--    version.json качаем по ссылке на свежий коммит (api.github.com) — там кэша нет.
--  * API недоступен и качаем с main — сверяем "size" ядра из version.json: не совпал (старый кэш) —
--    ядро не ставим, пробуем ещё раз через 15 с.
--  * ошибка сети / 404 / зависание больше не оставляет «Проверяю…» навсегда.
--  * все скачивания идут из одного потока загрузчика, не из колбэков и не из потоков ядра.
--  * загрузчик обновляет сам себя, если в version.json "loader" больше LOADER_VER.
-- v3: сначала наш сервер в Москве (зеркало main, синхронизация раз в минуту, без кэша) —
--     быстрее GitHub из РФ. Сервер недоступен или отдал не то — всё как в v2, через GitHub.
-- v4: бета-канал для тестеров. Ядро (модуль QWE Hub) пишет config\qwe_hub\channel.txt = «beta», если у
--     аккаунта роль «Тестер». Тогда сравниваем версии на ветках beta и main и ставим ту, что новее
--     (ветки beta нет или она старее — как у всех, main). Зеркало беты: upd.thepleinair.space/<репо>-beta/.
-- v5: «сервер недоступен» — только если он молчал 8 с и дольше. Быстрый отказ или 404 (нет одного файла)
--     больше не отключает сервер на 6 часов всем QWE-скриптам.
local LOADER_VER = 5

local dls = require('moonloader').download_status or {}
local ST_DATA = dls.STATUS_ENDDOWNLOADDATA or 6
local ST_END  = dls.STATUSEX_ENDDOWNLOAD
local RAW_MAIN = 'https://raw.githubusercontent.com/' .. REPO .. '/main/'
local MIRROR = 'https://upd.thepleinair.space/' .. REPO:match('[^/]+$') .. '/'
-- адреса по ветке: main — как раньше, beta — своя ветка и своя папка на сервере
local function rawOf(b) return b == 'beta' and ('https://raw.githubusercontent.com/' .. REPO .. '/beta/') or RAW_MAIN end
local function mirrorOf(b) return b == 'beta' and ('https://upd.thepleinair.space/' .. REPO:match('[^/]+$') .. '-beta/') or MIRROR end
-- свои временные файлы: опоздавшая закачка с зеркала не попадёт в файл закачки с GitHub
local MTMPJ, MTMPD = TMPJ .. '.m', TMPD .. '.m'
-- Скачивания в MoonLoader идут по одному: недоступный сервер держит очередь ~40 с. Неудачу помним
-- 6 часов в общем для всех QWE файле (его же читает модуль QWE Hub в ядрах), удача отметку снимает.
local MSEP = package.config:sub(1, 1)
local MDIR = getWorkingDirectory() .. MSEP .. 'config' .. MSEP .. 'qwe_hub'
local MFILE = MDIR .. MSEP .. 'mirror.txt'
local function mirrorBad()
	local s = readFile(MFILE) or ''
	local st, t = s:match('^(%a+)%s+(%d+)')
	return st == 'bad' and os.time() - (tonumber(t) or 0) < 6 * 3600
end
local function mirrorMark(ok)
	pcall(function() if not doesDirectoryExist(MDIR) then createDirectory(MDIR) end end)
	writeFile(MFILE, (ok and 'ok ' or 'bad ') .. os.time())
end
-- бета-канал: файл пишет ядро по роли «Тестер» из бота QWE Hub
local function betaOn() return ((readFile(MDIR .. MSEP .. 'channel.txt') or ''):match('^%s*(%a+)')) == 'beta' end

-- скачать и дождаться (только внутри потока). Вернёт содержимое или nil и «долго ли молчали» (8 с и больше).
local function fetch(url, path, sec)
	os.remove(path)
	local job = { done = false, ok = false }
	local called = pcall(downloadUrlToFile, url, path, function(_, st)
		if st == ST_DATA then job.ok = true; job.done = true
		elseif ST_END and st == ST_END then job.done = true end
	end)
	if not called then return nil, false end
	local all = (sec or 25) * 10
	local n = all
	while not job.done and n > 0 do wait(100); n = n - 1 end
	local slow = all - n >= 80
	-- конец без данных: на всякий случай даём долететь STATUS_ENDDOWNLOADDATA
	if job.done and not job.ok then wait(300) end
	wait(100)
	local s = readFile(path); os.remove(path)
	if job.ok and s and #s > 0 then return s, false end
	return nil, slow
end

local function parseJson(s)
	-- decodeJson('') в MoonLoader пробивает pcall — сначала убеждаемся, что это JSON
	if not s or not s:find('{', 1, true) or s:find('<html', 1, true) then return nil end
	local ok, j = pcall(decodeJson, s)
	if ok and type(j) == 'table' then return j end
	return nil
end

-- адрес файлов на свежем коммите main (или nil, если API недоступен)
local function freshBase(b)
	local s = fetch('https://api.github.com/repos/' .. REPO .. '/commits/' .. (b or 'main') .. '?t=' .. os.time(), TMPJ, 20)
	local sha = s and s:match('^%s*{%s*"sha"%s*:%s*"(%x+)"')
	if sha and #sha == 40 then return 'https://raw.githubusercontent.com/' .. REPO .. '/' .. sha .. '/' end
	return nil
end

local function goodCore(bc, size)
	if not bc or #bc < MIN_CORE then return false end
	if tonumber(size) and #bc ~= tonumber(size) then return false end
	return loadstring(bc) ~= nil
end

-- новый загрузчик: пишем поверх себя; не записался целиком — возвращаем старый
local function installLoader(s)
	local okp, path = pcall(function() return thisScript().path end)
	if not okp or type(path) ~= 'string' then return false end
	local old = readFile(path)
	if not old or old == s then return false end
	if writeFile(path, s) and readFile(path) == s then return true end
	writeFile(path, old)
	return false
end

-- новый загрузчик с адреса base: проверяем и ставим (не вышло — не беда, ядро важнее)
local function tryLoader(base, j, tmp)
	if not j.file then return end
	local s = fetch(base .. j.file .. '?t=' .. os.time(), tmp, 30)
	if s and #s > 2000 and s:find(MARK, 1, true) and loadstring(s) then
		if installLoader(s) then print(LOG .. ' loader updated to v' .. tostring(j.loader)) end
	end
end

-- записать новое ядро (старое — в .bak); 'reload' — перезапустить
local function installCore(bc, j, curVer)
	if not bc then setStatus('uptodate', curVer); return end
	if exists(DAT) then writeFile(DAT .. '.bak', readFile(DAT) or '') end
	if not writeFile(DAT, bc) or readFile(DAT) ~= bc then
		local old = readFile(DAT .. '.bak'); if old then writeFile(DAT, old) end
		setStatus('writeerr', j.version); return
	end
	setStatus('updated', j.version)
	return 'reload'
end

-- проверка через наш сервер. false — сервер не помог, идём на GitHub
local function mirrorCheck(curVer, B)
	local MIRROR = mirrorOf(B)
	-- галочка «Резервная ссылка (РФ)» в Настройках снята — ядро ставит UPD.mirror = false
	if UPD.mirror == false or mirrorBad() then return false end
	local s0, slow = fetch(MIRROR .. 'version.json?t=' .. os.time(), MTMPJ, 12)
	local j = parseJson(s0)
	if not j or not j.version then
		if slow then mirrorMark(false) end
		return false
	end
	mirrorMark(true)
	UPD.latest = j.version
	local coreNew = verNum(j.version) > verNum(curVer)
	local loaderNew = (tonumber(j.loader) or 0) > LOADER_VER
	if not coreNew and not loaderNew then setStatus('uptodate', curVer); return end
	if UPD.dev then
		setStatus(coreNew and 'devnewer' or 'uptodate', coreNew and j.version or curVer); return
	end
	local bc
	if coreNew then
		setStatus('updating', j.version)
		-- 2 попытки: сервер мог как раз подтягивать коммит и отдать ядро от прошлой версии
		for i = 1, 2 do
			local s
			s, slow = fetch(MIRROR .. (j.core or CORE_DEF) .. '?t=' .. os.time(), MTMPD, 60)
			if goodCore(s, j.size) then bc = s; break end
			if i < 2 then wait(5000) end
		end
		if not bc then print(LOG .. ' mirror: core failed, trying GitHub'); if slow then mirrorMark(false) end return false end
	end
	if loaderNew then tryLoader(MIRROR, j, MTMPD) end
	return installCore(bc, j, curVer)
end

-- версия на ветке b (сначала наш сервер, потом GitHub) — только чтобы выбрать ветку
local function peekVer(b)
	local j
	if UPD.mirror ~= false and not mirrorBad() then j = parseJson(fetch(mirrorOf(b) .. 'version.json?t=' .. os.time(), MTMPJ, 12)) end
	if not j or not j.version then j = parseJson(fetch(rawOf(b) .. 'version.json?t=' .. os.time(), TMPJ, 20)) end
	return j and j.version and tostring(j.version) or nil
end
-- тестер: бета, если она новее main
local function pickBranch()
	if not betaOn() then return 'main' end
	local vb = peekVer('beta')
	if not vb then return 'main' end
	local vm = peekVer('main')
	if not vm or verNum(vb) > verNum(vm) then return 'beta' end
	return 'main'
end

local function runCheck(manual, curVer)
	local B = pickBranch()
	UPD.channel = B
	local RAW_MAIN = rawOf(B)
	local m = mirrorCheck(curVer, B)
	if m ~= false then return m end
	local j = parseJson(fetch(RAW_MAIN .. 'version.json?t=' .. os.time(), TMPJ))
	if not j or not j.version then
		-- raw недоступен — пробуем через свежий коммит
		local base = freshBase(B)
		j = base and parseJson(fetch(base .. 'version.json?t=' .. os.time(), TMPJ))
		if not j or not j.version then setStatus('neterr', curVer); return end
	end
	UPD.latest = j.version
	local coreNew = verNum(j.version) > verNum(curVer)
	local loaderNew = (tonumber(j.loader) or 0) > LOADER_VER
	if not coreNew and not loaderNew then setStatus('uptodate', curVer); return end
	if UPD.dev then
		setStatus(coreNew and 'devnewer' or 'uptodate', coreNew and j.version or curVer); return
	end

	-- version.json с main мог прийти из кэша: берём пару version.json + ядро с одного свежего коммита
	local base = freshBase(B)
	if base then
		local j2 = parseJson(fetch(base .. 'version.json?t=' .. os.time(), TMPJ))
		if j2 and j2.version then
			j = j2; UPD.latest = j.version
			coreNew = verNum(j.version) > verNum(curVer)
			loaderNew = (tonumber(j.loader) or 0) > LOADER_VER
		else
			base = nil
		end
	end
	if not coreNew and not loaderNew then setStatus('uptodate', curVer); return end

	local bc
	if coreNew then
		setStatus('updating', j.version)
		-- по коммиту — 2 попытки; через main (кэш до 5 минут) — 3 попытки с паузой
		local tries, pause = base and 2 or 3, base and 2000 or 15000
		local got = false
		for i = 1, tries do
			local s = fetch((base or RAW_MAIN) .. (j.core or CORE_DEF) .. '?t=' .. os.time(), TMPD, 90)
			got = got or s ~= nil
			-- размер сверяем только для main: по ссылке на коммит пара version.json + ядро и так из одного коммита
			if goodCore(s, not base and j.size) then bc = s; break end
			if i < tries then wait(pause) end
		end
		if not bc then
			print(LOG .. ' core download failed (' .. (got and 'bad data' or 'network') .. ')')
			setStatus(got and 'baddata' or 'neterr', j.version); return
		end
	end

	-- загрузчик: не скачался — не беда, ядро всё равно ставим, загрузчик в следующий раз
	if loaderNew then tryLoader(base or RAW_MAIN, j, TMPD) end
	return installCore(bc, j, curVer) -- 'reload': перезапуск делает updWorker, вне pcall
end

-- ядро просит проверку — только ставим заявку; выполняет её поток загрузчика (updWorker)
function UPD.check(manual, curVer)
	if UPD.dev and DEV_SKIP then setStatus('devbuild', curVer); return end
	if UPD.busy or UPD.req then return end
	UPD.req = { manual, curVer }
	setStatus('checking', curVer)
end

local function updWorker()
	while true do
		wait(200)
		local r = UPD.req
		if r then
			UPD.busy, UPD.at = true, os.clock()
			local ok, res = pcall(runCheck, r[1], r[2])
			if not ok then print(LOG .. ' update error: ' .. tostring(res)); setStatus('neterr', r[2]) end
			UPD.req, UPD.busy = nil, false
			if ok and res == 'reload' then wait(300); thisScript():reload(); wait(5000) end
		end
	end
end

-- ядра нет совсем (поставили только загрузчик): скачать (сервер, потом GitHub) и перезапуститься
local function firstInstall()
	wait(3000)
	for _ = 1, 3 do
		local mj
		if not mirrorBad() then
			local s0, slow = fetch(MIRROR .. 'version.json?t=' .. os.time(), MTMPJ, 12)
			mj = parseJson(s0)
			if not mj and slow then mirrorMark(false) end
		end
		if mj and mj.version then
			local s = fetch(MIRROR .. (mj.core or CORE_DEF) .. '?t=' .. os.time(), MTMPD, 60)
			if goodCore(s, mj.size) and writeFile(DAT, s) then
				UPD.busy = false
				wait(300)
				thisScript():reload()
				return
			end
		end
		local base = freshBase()
		local j = base and parseJson(fetch(base .. 'version.json?t=' .. os.time(), TMPJ))
		local s = fetch((base or RAW_MAIN) .. ((j and j.core) or CORE_DEF) .. '?t=' .. os.time(), TMPD, 90)
		if goodCore(s, not base and j and j.size) and writeFile(DAT, s) then
			UPD.busy = false
			wait(300)
			thisScript():reload()
			return
		end
		wait(10000)
	end
	UPD.busy = false; setStatus('neterr')
	print(LOG .. ' core not found and could not be downloaded')
end
-- ===================== конец общего блока =====================

-- ============================ запуск ============================
local chunk, srcChunk

-- DEV: есть исходник — компилируем его в урезанный байткод и перезаписываем .dat
local code = readFile(SRC)
if code then
	local c, err = loadstring(code, '@qwe_mining_core')
	if not c then print('[QWE Mining loader] ошибка компиляции исходника: ' .. tostring(err)); return end
	srcChunk = c
	local ok, bc = pcall(string.dump, c, true) -- true = убрать отладочную информацию
	if ok and type(bc) == 'string' and #bc > 0 then
		writeFile(DAT, bc)
	else
		print('[QWE Mining loader] string.dump не сработал, запуск из исходника')
	end
	UPD.dev = true
	-- Android (тест у игроков): ядро собрано — исходник убираем, дальше работает только .dat.
	-- У разработчика рядом лежит qwe_dev.txt — исходник остаётся.
	if MOBILE and ok and type(bc) == 'string' and #bc > 0 and not exists(DEVF) and loadfile(DAT) then
		os.remove(SRC)
		UPD.dev = false
	end
end

local c, err = loadfile(DAT)
if c then
	chunk = c
elseif srcChunk then
	print('[QWE Mining loader] байткод не загрузился (' .. tostring(err) .. '), запуск из исходника')
	chunk = srcChunk
else
	-- Нет ни исходника, ни ядра (например, поставили только загрузчик): один раз
	-- скачиваем ядро с GitHub и перезапускаемся. Обычная установка идёт с .dat.
	if MOBILE then
		-- ядра для телефона на GitHub пока нет — не качаем, иначе перезапуск по кругу
		function main()
			while not isSampAvailable() do wait(500) end
			sampAddChatMessage('[QWE Mining] Не найден файл qwe_mining_core.src / .android.dat — положите его рядом со скриптом.', 0xFF69B4)
		end
		return
	end
	print(LOG .. ' core not found, downloading from GitHub...')
	UPD.busy = true; setStatus('updating')
	function main()
		firstInstall()
		while true do wait(1000) end
	end
	return
end

chunk()

-- поток автообновления запускаем рядом с main() ядра
local coreMain = main
function main()
	lua_thread.create(updWorker)
	if coreMain then return coreMain() end
	while true do wait(1000) end
end
