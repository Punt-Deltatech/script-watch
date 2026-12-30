-- Script Watch for Roblox Studio: keeps your game's scripts and files on your PC in step.
-- It needs the free Script Watch helper for Windows, and talks only to it (http://localhost).
-- Not made by or affiliated with Roblox. MIT License.
--
-- Safety rules:
--   * Nothing is copied before you press Start. Each time Studio opens, it is off.
--   * If Studio and a file already differ when you press Start, you choose which to keep.
--   * A script that changed since it was last read is never overwritten.

local VERSION = "1.1.1"
-- Where people get the helper program.
local HELPER_URL = "https://github.com/Punt-Deltatech/script-watch/releases/latest"
local DEFAULT_PORT = 34875
local INTERVAL = 5
local BATCH_BYTES = 200000
local STALE_AFTER = 15
local ROW_LIMIT = 40
local BUSY_LIMIT = 30 -- seconds Studio may be busy before it is reported
local WIDE = 300 -- the two row buttons sit side by side from this width
-- Studio blocks requests to 127.0.0.1, so this must be the name "localhost".
local HOST = "http://localhost:"

local ChangeHistoryService = game:GetService("ChangeHistoryService")
local CoreGui = game:GetService("CoreGui")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local ScriptEditorService = game:GetService("ScriptEditorService")

local SCRIPT_CLASSES = { Script = true, LocalScript = true, ModuleScript = true }
local RUN_CONTEXTS = { Server = true, Client = true, Legacy = true }
local ROOTS = {
	{ "ReplicatedStorage" },
	{ "ReplicatedFirst" },
	{ "ServerScriptService" },
	{ "ServerStorage" },
	{ "StarterPlayer", "StarterPlayerScripts" },
	{ "StarterPlayer", "StarterCharacterScripts" },
	{ "StarterGui" },
}

local clientId = HttpService:GenerateGUID(false) -- one per Studio window
local running = true
local syncNow = false
local started = false -- the user pressed Start and has not pressed Stop
local token = nil -- the helper's name for this run
local startRequest = false
local stopRequest = false
local openRequest = false
local chooseRequests = {} -- every click waits its turn
local oldHelper = false
local seenPlaceId = game.PlaceId

local view = {
	lastOk = nil,
	problem = nil,
	message = nil,
	notice = "",
	folder = "",
	exists = false,
	busy = false,
	count = 0,
	diff = {},
	problems = {},
	actions = {},
	failed = {},
}

local sent = {} -- [script] = { key = path, source = last text sent }

----------------------------------------------------------------- only one copy

-- You may have the Creator Store copy and the copy the helper installs.
-- Each copy leaves a note in CoreGui. Only one copy shows a window and syncs:
-- the newest version, or the first one if both are the same.
local claim

local function claimPlace()
	pcall(function()
		local folder = CoreGui:FindFirstChild("ScriptWatchCopies")
		if not folder then
			folder = Instance.new("Folder")
			folder.Name = "ScriptWatchCopies"
			folder.Archivable = false
			folder.Parent = CoreGui
		end
		local note = Instance.new("StringValue")
		note.Name = clientId
		note.Value = VERSION
		note.Archivable = false
		note:SetAttribute("Order", #folder:GetChildren())
		note:SetAttribute("Beat", os.time())
		note.Parent = folder
		claim = note
	end)
end

local function versionNumber(text)
	local a, b, c = string.match(text, "^(%d+)%.(%d+)%.(%d+)$")
	if not a then
		return 0
	end
	return tonumber(a) * 1000000 + tonumber(b) * 1000 + tonumber(c)
end

local function isChosen()
	-- If CoreGui cannot be used, the helper still lets only one window sync.
	if not claim or not claim.Parent then
		return true
	end
	claim:SetAttribute("Beat", os.time())
	local mine = versionNumber(VERSION)
	for _, other in claim.Parent:GetChildren() do
		if other ~= claim and os.time() - (other:GetAttribute("Beat") or 0) <= 10 then
			local theirs = versionNumber(other.Value)
			local order, own = other:GetAttribute("Order") or 0, claim:GetAttribute("Order")
			local first = order < own or (order == own and other.Name < claim.Name)
			if theirs > mine or (theirs == mine and first) then
				return false
			end
		end
	end
	return true
end

----------------------------------------------------------------- settings and messages

local port = DEFAULT_PORT
do
	local ok, value = pcall(plugin.GetSetting, plugin, "ScriptWatch.port")
	if ok and type(value) == "number" then
		port = value
	end
end

local lastNote
local function note(text, isProblem)
	if text ~= lastNote then
		lastNote = text
		if isProblem then
			warn("[Script Watch] " .. text)
		else
			print("[Script Watch] " .. text)
		end
	end
end

----------------------------------------------------------------- reading the place

local function samePrefix(path, root)
	if #path <= #root then
		return false
	end
	for i, name in root do
		if path[i] ~= name then
			return false
		end
	end
	return true
end

local function rootOf(path)
	local best = nil
	for _, root in ROOTS do
		if samePrefix(path, root) and (best == nil or #root > #best) then
			best = root
		end
	end
	return best
end

local function containerOf(root)
	local ok, instance = pcall(game.GetService, game, root[1])
	if not ok then
		return nil
	end
	for i = 2, #root do
		if instance == nil then
			return nil
		end
		instance = instance:FindFirstChild(root[i])
	end
	return instance
end

local function keyOf(path)
	return table.concat(path, "\0")
end

-- Returns a list of { script, path } for every script under the watched locations.
local function findScripts()
	local roots = table.clone(ROOTS)
	table.sort(roots, function(a, b)
		return #a > #b
	end)
	local found, seen = {}, {}
	for _, root in roots do
		local container = containerOf(root)
		if container then
			for _, instance in container:GetDescendants() do
				if SCRIPT_CLASSES[instance.ClassName] and not seen[instance] then
					seen[instance] = true
					local names = {}
					local current = instance
					while current ~= container do
						table.insert(names, 1, current.Name)
						current = current.Parent
					end
					local path = table.clone(root)
					for _, name in names do
						table.insert(path, name)
					end
					table.insert(found, { script = instance, path = path })
				end
			end
		end
	end
	return found
end

local function readSource(s)
	local ok, text = pcall(ScriptEditorService.GetEditorSource, ScriptEditorService, s)
	if ok then
		return text
	end
	return s.Source
end

local function runContextOf(s)
	if s.ClassName == "Script" then
		return s.RunContext.Name
	end
	return nil
end

-- Settings a .luau file cannot hold.
local function specialOf(s)
	local special = {}
	if (s.ClassName == "Script" or s.ClassName == "LocalScript") and not s.Enabled then
		table.insert(special, "Disabled")
	end
	if next(s:GetAttributes()) ~= nil then
		table.insert(special, "Attributes")
	end
	if #s:GetTags() > 0 then
		table.insert(special, "Tags")
	end
	return special
end

----------------------------------------------------------------- talking to the helper

-- Returns the reply, or nil.
local function post(action, body)
	body.client = clientId
	body.placeId = game.PlaceId
	local ok, response = pcall(HttpService.RequestAsync, HttpService, {
		Url = HOST .. tostring(port) .. "/sw/v2/" .. action,
		Method = "POST",
		Headers = { ["Content-Type"] = "application/json", ["X-Script-Watch"] = "1" },
		Body = HttpService:JSONEncode(body),
	})
	if not ok then
		view.problem = "off"
		if not string.find(tostring(response), "ConnectFail", 1, true) then
			view.problem = tostring(response)
			note("request failed: " .. tostring(response) .. ". Allow access to localhost if Studio asks.", true)
		end
		return nil
	end
	local decoded, reply = pcall(HttpService.JSONDecode, HttpService, response.Body)
	if not response.Success or not decoded or type(reply) ~= "table" then
		view.problem = "The program on this computer answered with error " .. tostring(response.StatusCode)
			.. ". Close it and start Script Watch again."
		note(view.problem, true)
		return nil
	end
	view.problem = nil
	view.lastOk = os.clock()
	return reply
end

----------------------------------------------------------------- writing into the place

-- True only while the situation the helper decided in still holds.
local function mayWrite(context)
	return started
		and running
		and RunService:IsEdit()
		and game.PlaceId == context.placeId
		and port == context.port
		and token == context.token
		and isChosen()
end

local function isValid(op)
	if type(op) ~= "table" or type(op.file) ~= "string" or type(op.path) ~= "table" then
		return false
	end
	for _, name in op.path do
		if type(name) ~= "string" then
			return false
		end
	end
	if not SCRIPT_CLASSES[op.class] or rootOf(op.path) == nil then
		return false
	end
	if op.class == "Script" and not RUN_CONTEXTS[op.runContext] then
		return false
	end
	if op.op == "deleted" then
		return true
	end
	return (op.op == "new" or op.op == "changed") and type(op.source) == "string"
end

local CHANGED = "it just changed in Studio"

-- False if the script was renamed or moved after it was listed.
local function isStillAt(s, path)
	local root = rootOf(path)
	local container = root and containerOf(root)
	local current = s
	for i = #path, #root + 1, -1 do
		if not current or current.Name ~= path[i] then
			return false
		end
		current = current.Parent
	end
	return container ~= nil and current == container
end

-- The one script at op.path, or nil and the reason.
local function findTarget(op, byKey)
	local found = byKey[keyOf(op.path)] or {}
	if #found ~= 1 or found[1].ClassName ~= op.class or runContextOf(found[1]) ~= op.runContext then
		return nil, "the script was not found in Studio, or there are two with this name"
	elseif not isStillAt(found[1], op.path) then
		return nil, "it was just renamed or moved in Studio"
	end
	return found[1]
end

local function applyChanged(op, byKey, context)
	local s, reason = findTarget(op, byKey)
	if not s then
		return reason
	end
	-- The helper decided from this text, so only this text may be replaced.
	local expected = sent[s] and sent[s].source
	local written = false
	ScriptEditorService:UpdateSourceAsync(s, function(current)
		written = current == expected and isStillAt(s, op.path) and mayWrite(context)
		if written then
			return op.source
		end
		return nil
	end)
	if written then
		return nil
	end
	return CHANGED
end

local function applyDeleted(op, byKey)
	local s, reason = findTarget(op, byKey)
	if not s then
		return reason
	elseif #s:GetChildren() > 0 then
		return "there are objects inside this script. Remove it in Studio"
	elseif #specialOf(s) > 0 then
		return "removing it would lose its " .. table.concat(specialOf(s), ", ") .. ". Remove it in Studio"
	elseif not sent[s] or readSource(s) ~= sent[s].source then
		return CHANGED
	end
	s.Parent = nil -- not Destroy, so Undo can bring it back
	return nil
end

local function childrenNamed(parent, name)
	local found = {}
	for _, child in parent:GetChildren() do
		if child.Name == name then
			table.insert(found, child)
		end
	end
	return found
end

local function applyNew(op)
	local root = rootOf(op.path)
	local parent = containerOf(root)
	if not parent then
		return "the location " .. table.concat(root, ".") .. " does not exist in this place"
	end
	local missing = {}
	for i = #root + 1, #op.path - 1 do
		local found = {}
		if #missing == 0 then
			found = childrenNamed(parent, op.path[i])
		end
		if #found > 1 then
			return "two objects in Studio are named " .. op.path[i]
		elseif #found == 1 then
			parent = found[1]
		else
			table.insert(missing, op.path[i])
		end
	end
	local name = op.path[#op.path]
	if #missing == 0 and #childrenNamed(parent, name) > 0 then
		return "something with this name is already in Studio"
	end
	local s = Instance.new(op.class)
	s.Name = name
	if op.class == "Script" then
		s.RunContext = Enum.RunContext[op.runContext]
	end
	s.Source = op.source
	for _, folderName in missing do
		local folder = Instance.new("Folder")
		folder.Name = folderName
		folder.Parent = parent
		parent = folder
	end
	s.Parent = parent
	return nil
end

local busySince = nil -- when Studio started to refuse a new undo step

-- Writes what the helper sent. Returns true when anything changed.
local function applyPush(ops, byKey, context)
	local failed, applied = {}, 0
	local function run(op, apply)
		local ok, reason
		if mayWrite(context) then
			ok, reason = pcall(apply, op, byKey, context)
		else
			ok, reason = false, "stopped, or Studio is not in edit mode"
		end
		if ok and not reason then
			applied = applied + 1
			print("[Script Watch] " .. op.op .. ": " .. op.file)
		else
			failed[op.file] = tostring(reason)
		end
	end

	-- One Undo step for added and removed scripts. Edits use the script editor's own Undo.
	local notRemoved = {} -- paths of scripts that should be gone but are not
	local function isBlocked(op)
		for i = 1, #op.path do
			if notRemoved[table.concat(op.path, "\0", 1, i)] then
				return true
			end
		end
		return false
	end
	-- Another tool or plugin may be recording an undo step. That is normal and short,
	-- so nothing is said unless it lasts.
	local recording, busy = nil, false
	for _, op in ops do
		if isValid(op) and op.op ~= "changed" then
			recording = ChangeHistoryService:TryBeginRecording("ScriptWatchSync", "Sync scripts")
			busy = not recording
			break
		end
	end
	if not busy then
		busySince = nil
	else
		busySince = busySince or os.clock()
	end
	for _, op in ops do
		if not isValid(op) then
			note("ignored an instruction that is not valid", true)
		elseif op.op ~= "changed" and busy then
			if os.clock() - busySince > BUSY_LIMIT then
				failed[op.file] = "Studio has been busy for a while. It keeps trying"
			end
		elseif op.op == "new" and isBlocked(op) then
			failed[op.file] = "the old script must be removed first"
		elseif op.op ~= "changed" then
			if op.op == "deleted" then
				run(op, applyDeleted)
			else
				run(op, applyNew)
			end
			if op.op == "deleted" and failed[op.file] then
				notRemoved[keyOf(op.path)] = true
			end
		end
	end
	if recording then
		ChangeHistoryService:FinishRecording(recording, Enum.FinishRecordingOperation.Commit)
	end
	for _, op in ops do
		if isValid(op) and op.op == "changed" then
			run(op, applyChanged)
		end
	end

	for file, reason in failed do
		if view.failed[file] ~= reason then
			warn("[Script Watch] not written: " .. file .. ": " .. reason)
		end
	end
	view.failed = failed
	return applied > 0
end

----------------------------------------------------------------- one pass

local function turnOff()
	started = false
	token = nil
	table.clear(chooseRequests)
	view.diff = {}
	view.problems = {}
	view.failed = {}
	busySince = nil
	view.count = 0
	table.clear(sent)
end

local function start()
	local reply = post("start", { placeName = game.Name, version = VERSION })
	if not reply then
		return false
	elseif reply.error then
		turnOff()
		view.notice = reply.message
		return false
	end
	table.clear(sent)
	if stopRequest then -- Stop was pressed while waiting
		token = reply.token
		return false
	end
	token = reply.token
	started = true
	view.folder = reply.folder
	view.exists = true
	view.notice = ""
	return true
end

-- The helper said no.
local function refused(reply)
	if reply.error == "ended" and started and not view.busy then
		-- The helper was restarted. Start again; anything that differs becomes a question.
		return start()
	end
	turnOff()
	view.notice = reply.message
	return false
end

-- One full report. Returns true when another one should follow at once.
local function report()
	local context = { placeId = game.PlaceId, port = port, token = token }

	local function send(body)
		body.token = context.token
		local reply = post("sync", body)
		if not reply then
			return nil, false
		elseif reply.error then
			return nil, refused(reply)
		elseif reply.resend then
			table.clear(sent)
			return nil, true
		end
		return reply, false
	end

	local manifest, seen, byKey = {}, {}, {}
	local batch, pending, size = {}, {}, 0
	local function flush()
		if #batch == 0 then
			return true, false
		end
		local reply, again = send({ scripts = batch })
		if reply then
			for s, record in pending do
				sent[s] = record
			end
		end
		batch, pending, size = {}, {}, 0
		return reply ~= nil, again
	end

	for _, item in findScripts() do
		local s, path = item.script, item.path
		local key = keyOf(path)
		seen[s] = true
		byKey[key] = byKey[key] or {}
		table.insert(byKey[key], s)
		table.insert(manifest, {
			path = path,
			class = s.ClassName,
			runContext = runContextOf(s),
			special = specialOf(s),
		})
		local source = readSource(s)
		local last = sent[s]
		if not last or last.source ~= source or last.key ~= key then
			table.insert(batch, { path = path, source = source })
			pending[s] = { key = key, source = source }
			size = size + #source
			if size >= BATCH_BYTES then
				local ok, again = flush()
				if not ok then
					return again
				end
			end
		end
	end
	local ok, again = flush()
	if not ok then
		return again
	end
	-- The helper keeps one text per path. When two scripts share a path, forget both,
	-- so the one that remains is read and sent again.
	for _, scripts in byKey do
		if #scripts > 1 then
			for _, s in scripts do
				sent[s] = nil
			end
		end
	end
	for s in sent do
		if not seen[s] then
			sent[s] = nil
		end
	end

	local reply, resend = send({ manifest = manifest })
	if not reply then
		return resend
	end
	view.count = reply.count or 0
	view.diff = reply.diff or {}
	view.problems = reply.problems or {}
	view.actions = reply.actions or {}
	return applyPush(reply.push or {}, byKey, context)
end

local function pass()
	if seenPlaceId ~= game.PlaceId then -- the game was saved to Roblox
		seenPlaceId = game.PlaceId
		turnOff()
	end
	if stopRequest then
		stopRequest = false
		if token then
			post("stop", { token = token })
		end
		turnOff()
	end
	local hello = post("hello", { placeName = game.Name, version = VERSION })
	if not hello then
		return
	end
	if hello.error then
		turnOff()
		view.message = hello.message
		return
	end
	if hello.app ~= "ScriptWatch" or hello.version ~= VERSION then
		turnOff()
		oldHelper = hello.app == "ScriptWatch" and versionNumber(tostring(hello.version)) < versionNumber(VERSION)
		if oldHelper then
			view.message = "The Script Watch program on your PC is older than this plugin. Download the new one here:"
		else
			view.message = hello.message or "Update the plugin and the Script Watch program to the same version."
		end
		return
	end
	view.message = nil
	oldHelper = false
	view.busy = hello.busy
	view.folder = hello.folder
	view.exists = hello.exists
	if startRequest then
		startRequest = false
		if not start() then
			return
		end
	end
	if not started then
		return
	end
	if report() then
		report()
	end
	if #chooseRequests > 0 and started then
		-- The report above was made just now, so the helper compares with the current text.
		view.notice = ""
		while #chooseRequests > 0 and started do
			local request = table.remove(chooseRequests, 1)
			local reply = post("choose", { token = token, keep = request.keep, items = request.items })
			if reply and reply.error then
				view.notice = reply.message
			elseif reply then
				for _, result in reply.results do
					if not result.ok then
						view.notice = "Not done for " .. result.group .. ": " .. result.message
					end
				end
			end
		end
		if report() then
			report()
		end
	end
	if openRequest and started then
		openRequest = false
		post("open", { token = token })
	end
end

----------------------------------------------------------------- window

local function createWindow()
	local toolbar = plugin:CreateToolbar("Script Watch")
	local toolbarButton = toolbar:CreateButton("ScriptWatchToggle", "Show or hide Script Watch", "", "Script Watch")
	toolbarButton.ClickableWhenViewportHidden = true

	local widgetInfo = DockWidgetPluginGuiInfo.new(Enum.InitialDockState.Right, false, false, 320, 420, 240, 200)
	local widget = plugin:CreateDockWidgetPluginGui("ScriptWatchWindow", widgetInfo)
	widget.Name = "ScriptWatchWindow"
	widget.Title = "Script Watch"

	toolbarButton.Click:Connect(function()
		widget.Enabled = not widget.Enabled
	end)
	local function showActive()
		toolbarButton:SetActive(widget.Enabled)
		syncNow = true
	end
	widget:GetPropertyChangedSignal("Enabled"):Connect(showActive)
	showActive()

	local frame = Instance.new("ScrollingFrame")
	frame.Name = "Content"
	frame.Size = UDim2.fromScale(1, 1)
	frame.BorderSizePixel = 0
	frame.ScrollBarThickness = 6
	frame.CanvasSize = UDim2.new()
	frame.AutomaticCanvasSize = Enum.AutomaticSize.Y
	frame.ScrollingDirection = Enum.ScrollingDirection.Y
	frame.Parent = widget

	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 10)
	padding.PaddingBottom = UDim.new(0, 10)
	padding.PaddingLeft = UDim.new(0, 12)
	padding.PaddingRight = UDim.new(0, 12)
	padding.Parent = frame

	local function addLayout(parent)
		local layout = Instance.new("UIListLayout")
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Padding = UDim.new(0, 6)
		layout.Parent = parent
	end
	addLayout(frame)

	local texts, plainButtons = {}, {}

	local function label(parent, order, size, font)
		local text = Instance.new("TextLabel")
		text.LayoutOrder = order
		text.BackgroundTransparency = 1
		text.Size = UDim2.fromScale(1, 0)
		text.AutomaticSize = Enum.AutomaticSize.Y
		text.TextWrapped = true
		text.TextXAlignment = Enum.TextXAlignment.Left
		text.TextSize = size
		text.Font = font
		text.Text = ""
		text.Parent = parent
		table.insert(texts, text)
		return text
	end

	local function rounded(instance)
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, 6)
		corner.Parent = instance
	end

	local function makeButton(parent, order, height)
		local button = Instance.new("TextButton")
		button.LayoutOrder = order
		button.Size = UDim2.new(1, 0, 0, height)
		button.BorderSizePixel = 0
		button.TextSize = 16
		button.TextWrapped = true
		button.Font = Enum.Font.SourceSansBold
		button.Parent = parent
		rounded(button)
		return button
	end

	local function box(order)
		local holder = Instance.new("Frame")
		holder.LayoutOrder = order
		holder.BackgroundTransparency = 1
		holder.Size = UDim2.fromScale(1, 0)
		holder.AutomaticSize = Enum.AutomaticSize.Y
		holder.Parent = frame
		addLayout(holder)
		return holder
	end

	-- A text box that cannot be edited, so the text can be selected and copied.
	local function copyBox(parent, order)
		local input = Instance.new("TextBox")
		input.LayoutOrder = order
		input.Size = UDim2.new(1, 0, 0, 44)
		input.BorderSizePixel = 0
		input.ClearTextOnFocus = false
		input.TextEditable = false
		input.TextWrapped = true
		input.TextSize = 15
		input.Font = Enum.Font.SourceSans
		input.Parent = parent
		rounded(input)
		return input
	end

	local headline = label(frame, 1, 21, Enum.Font.SourceSansBold)
	local info = label(frame, 2, 16, Enum.Font.SourceSans)
	local link = copyBox(frame, 3)
	link.Text = HELPER_URL
	local mainButton = makeButton(frame, 4, 40)
	local openButton = makeButton(frame, 5, 30)
	openButton.Text = "Open folder"
	table.insert(plainButtons, openButton)
	local noticeLine = label(frame, 6, 16, Enum.Font.SourceSans)

	local question = box(7)
	local questionText = label(question, 1, 17, Enum.Font.SourceSansBold)
	questionText.Text = "Studio and your files are different. Which do you want to keep?"
	local questionHelp = label(question, 2, 15, Enum.Font.SourceSans)
	questionHelp.Text = "The other one is saved as a backup first."
	local allStudio = makeButton(question, 3, 34)
	local allFile = makeButton(question, 4, 34)
	local rows = box(8)

	local recentLine = label(frame, 9, 15, Enum.Font.SourceSans)
	local skippedLine = label(frame, 10, 15, Enum.Font.SourceSans)
	local advancedButton = makeButton(frame, 11, 22)
	advancedButton.Text = "Advanced"
	table.insert(plainButtons, advancedButton)
	local advanced = box(12)
	advanced.Visible = false
	local portHelp = label(advanced, 1, 15, Enum.Font.SourceSans)
	portHelp.Text = "Port number. Change it only if you put another number in port.txt."
	local portBox = copyBox(advanced, 2)
	portBox.TextEditable = true
	portBox.Size = UDim2.new(0, 100, 0, 26)
	portBox.Text = tostring(port)

	advancedButton.Activated:Connect(function()
		advanced.Visible = not advanced.Visible
	end)
	portBox.FocusLost:Connect(function()
		local value = tonumber(portBox.Text)
		if value and value % 1 == 0 and value >= 1024 and value <= 65535 and value ~= port then
			turnOff()
			port = value
			pcall(plugin.SetSetting, plugin, "ScriptWatch.port", value)
			view.lastOk = nil
			syncNow = true
		end
		portBox.Text = tostring(port)
	end)
	mainButton.Activated:Connect(function()
		if started then
			started = false -- at once, so nothing more is written
			stopRequest = true
		else
			startRequest = true
			view.notice = ""
		end
		syncNow = true
	end)
	openButton.Activated:Connect(function()
		openRequest = true
		syncNow = true
	end)

	local shownItems = {} -- what the person sees, exactly
	local armed, armedAt = nil, 0

	local function choose(keep, items)
		table.insert(chooseRequests, { keep = keep, items = items })
		view.notice = "Working..."
		syncNow = true
	end
	local function chooseAll(keep, button)
		if armed == button and os.clock() - armedAt < 5 then
			armed = nil
			choose(keep, shownItems)
		else
			armed, armedAt = button, os.clock()
		end
	end
	allStudio.Activated:Connect(function()
		chooseAll("studio", allStudio)
	end)
	allFile.Activated:Connect(function()
		chooseAll("file", allFile)
	end)

	-- Rows are only rebuilt when their content changes, so a click is never lost.
	local signature = nil
	local rowButtons, rowTexts, rowPairs = {}, {}, {}
	local studioRemovals, fileRemovals = 0, 0

	-- Script names are shown as rich text, so these characters must be written another way.
	local function escape(text)
		local codes = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&apos;" }
		return (string.gsub(text, "[&<>\"']", codes))
	end

	local function buildRows()
		local groups, order, parts = {}, {}, {}
		for _, item in view.diff do
			if item.choice then
				if not groups[item.group] then
					groups[item.group] = {}
					table.insert(order, item.group)
				end
				table.insert(groups[item.group], item)
				local failed = view.failed[item.file] or ""
				table.insert(parts, item.file .. item.state .. item.studio .. item["local"] .. item.note .. failed
					.. item.label .. item.saved)
			end
		end
		local newSignature = table.concat(parts, "|")
		if newSignature == signature then
			return #order
		end
		signature = newSignature
		armed = nil
		for _, child in rows:GetChildren() do
			if not child:IsA("UIListLayout") then
				child:Destroy()
			end
		end
		rowButtons, rowTexts, rowPairs = {}, {}, {}
		shownItems = {}
		studioRemovals, fileRemovals = 0, 0
		for index, group in order do
			local items = groups[group]
			local place, name = string.match(group, "^(.*)/([^/]*)$")
			local lines = { "<b>" .. escape(name) .. "</b> (" .. escape(place) .. ")" }
			local versions = {}
			local noStudio, noFile = true, true
			for _, item in items do
				local version = { file = item.file, studio = item.studio, ["local"] = item["local"] }
				table.insert(versions, version)
				table.insert(shownItems, version)
				local detail = item.label
				-- The file name matters only when one script has two files.
				if #items > 1 then
					detail = (string.match(item.file, "[^/]*$")) .. ": " .. detail
				end
				if item.saved ~= "" then
					detail = detail .. ", file saved " .. item.saved
				end
				if item.note ~= "" then
					detail = detail .. ". " .. item.note
				end
				table.insert(lines, escape(detail))
				if item.studio == "none" then
					studioRemovals = studioRemovals + 1
				else
					noStudio = false
				end
				if item["local"] == "none" then
					fileRemovals = fileRemovals + 1
				else
					noFile = false
				end
			end
			if noStudio then
				table.insert(lines, "Keep Studio deletes the file.")
			elseif noFile then
				table.insert(lines, "Keep my file removes it from Studio.")
			end
			if index <= ROW_LIMIT then
				local text = Instance.new("TextLabel")
				text.LayoutOrder = index * 2
				text.BackgroundTransparency = 1
				text.Size = UDim2.fromScale(1, 0)
				text.AutomaticSize = Enum.AutomaticSize.Y
				text.TextWrapped = true
				text.TextXAlignment = Enum.TextXAlignment.Left
				text.TextSize = 15
				text.Font = Enum.Font.SourceSans
				text.RichText = true
				text.Text = table.concat(lines, "\n")
				text.Parent = rows
				table.insert(rowTexts, text)
				local pair = Instance.new("Frame")
				pair.LayoutOrder = index * 2 + 1
				pair.BackgroundTransparency = 1
				pair.Parent = rows
				local studioButton = makeButton(pair, 1, 28)
				studioButton.Text = "Keep Studio"
				studioButton.Activated:Connect(function()
					choose("studio", versions)
				end)
				local fileButton = makeButton(pair, 2, 28)
				fileButton.Text = "Keep my file"
				fileButton.Activated:Connect(function()
					choose("file", versions)
				end)
				table.insert(rowButtons, studioButton)
				table.insert(rowButtons, fileButton)
				table.insert(rowPairs, { pair, studioButton, fileButton })
			end
		end
		return #order
	end

	-- Side by side when there is room, one above the other when there is not.
	local function arrangeRows()
		local wide = widget.AbsoluteSize.X >= WIDE
		for _, row in rowPairs do
			local pair, studioButton, fileButton = row[1], row[2], row[3]
			pair.Size = UDim2.new(1, 0, 0, wide and 28 or 60)
			studioButton.Size = UDim2.new(wide and 0.5 or 1, wide and -3 or 0, 0, 28)
			fileButton.Size = studioButton.Size
			fileButton.Position = wide and UDim2.new(0.5, 3, 0, 0) or UDim2.fromOffset(0, 32)
		end
	end

	local function paint(button, enabled, background, foreground, off, offText)
		button.Active = enabled
		button.Interactable = enabled
		button.AutoButtonColor = enabled
		button.BackgroundColor3 = enabled and background or off
		button.TextColor3 = enabled and foreground or offText
	end

	local function refresh()
		local theme = settings().Studio.Theme
		local background = theme:GetColor(Enum.StudioStyleGuideColor.MainBackground)
		local textColor = theme:GetColor(Enum.StudioStyleGuideColor.MainText)
		local field = theme:GetColor(Enum.StudioStyleGuideColor.InputFieldBackground)
		local dark = background.R + background.G + background.B < 1.5
		local good = dark and Color3.fromRGB(95, 210, 125) or Color3.fromRGB(20, 115, 50)
		local caution = dark and Color3.fromRGB(245, 180, 60) or Color3.fromRGB(145, 85, 0)
		local bad = dark and Color3.fromRGB(255, 125, 125) or Color3.fromRGB(175, 30, 30)
		local offText = dark and Color3.fromRGB(170, 170, 170) or Color3.fromRGB(90, 90, 90)
		local white = Color3.new(1, 1, 1)
		local blue = Color3.fromRGB(30, 100, 190)

		frame.BackgroundColor3 = background
		for _, text in texts do
			text.TextColor3 = textColor
		end
		for _, input in { link, portBox } do
			input.TextColor3 = textColor
			input.BackgroundColor3 = field
		end
		for _, button in plainButtons do
			paint(button, true, field, textColor, field, offText)
		end

		local unsaved = game.PlaceId == 0
		local live = view.lastOk ~= nil and os.clock() - view.lastOk <= STALE_AFTER and not view.problem
		local waiting = started and live and buildRows() or 0
		local info2, title, color = "", "", textColor
		local playing = not RunService:IsEdit()
		if playing then
			title, color = "Stop the play test to sync", caution
		elseif unsaved then
			title, color = "Save your game to Roblox first", caution
		elseif not live then
			title, color = "Not running: double-click Start Script Watch", bad
			info2 = "Script Watch needs its free helper program for Windows. Get it here:"
			if view.problem and view.problem ~= "off" then
				info2 = view.problem .. "\n" .. info2
			end
		elseif view.message then
			title, color, info2 = "Cannot start", bad, view.message
		elseif started then
			if waiting > 0 then
				title, color = "Needs your choice (" .. tostring(waiting) .. ")", caution
			else
				title, color = "Syncing " .. tostring(view.count) .. " scripts", good
				local stuck = 0
				for _, item in view.diff do
					if item.note ~= "" or view.failed[item.file] then
						stuck = stuck + 1
					end
				end
				if stuck > 0 then
					title, color = title .. " (" .. tostring(stuck) .. " not synced, see below)", caution
				end
			end
			info2 = "Your files: " .. view.folder
		elseif view.busy then
			title, color = "Open in another Studio window", caution
			info2 = "Close the other window, wait a few seconds, then press Start here."
		else
			title, color = "Ready", good
			if view.exists then
				info2 = "Your files are in " .. view.folder .. ", in the Script Watch folder."
			else
				info2 = "Start will copy your game's scripts into " .. view.folder
					.. ", in the Script Watch folder on your PC."
			end
		end
		headline.Text, headline.TextColor3 = title, color
		info.Text = info2
		info.Visible = info2 ~= ""
		link.Visible = not playing and not unsaved and (not live or (oldHelper and view.message ~= nil))

		mainButton.Visible = not playing and not unsaved and (started or (live and not view.message))
		mainButton.Text = started and "Stop" or "Start"
		paint(mainButton, started or not view.busy,
			started and Color3.fromRGB(170, 45, 45) or Color3.fromRGB(30, 115, 60), white, field, offText)
		openButton.Visible = not playing and not unsaved and started and live
		noticeLine.Text = view.notice
		noticeLine.Visible = not unsaved and view.notice ~= ""

		question.Visible = waiting > 0
		rows.Visible = waiting > 0
		if armed and os.clock() - armedAt >= 5 then
			armed = nil
		end
		arrangeRows()
		-- With one question the row buttons are enough.
		allStudio.Visible = waiting >= 2
		allFile.Visible = waiting >= 2
		local studioText = "Keep Studio for all"
		if studioRemovals > 0 then
			studioText = studioText .. " (deletes " .. tostring(studioRemovals) .. " files)"
		end
		local fileText = "Keep my file for all"
		if fileRemovals > 0 then
			fileText = fileText .. " (removes " .. tostring(fileRemovals) .. " from Studio)"
		end
		allStudio.Text = armed == allStudio and "Press again to confirm" or studioText
		allFile.Text = armed == allFile and "Press again to confirm" or fileText
		paint(allStudio, true, blue, white, field, offText)
		paint(allFile, true, blue, white, field, offText)
		for _, button in rowButtons do
			paint(button, true, field, textColor, field, offText)
		end
		for _, text in rowTexts do
			text.TextColor3 = textColor
		end

		local recent = {}
		if started and live then
			for _, action in view.actions do
				table.insert(recent, "- " .. action)
			end
		end
		recentLine.Text = "Last actions:\n" .. table.concat(recent, "\n")
		recentLine.Visible = #recent > 0

		local skipped = {}
		if started and live then
			for _, item in view.diff do
				local reason = view.failed[item.file]
				if not item.choice and (item.note ~= "" or reason) then
					table.insert(skipped, "- " .. item.file .. ": " .. (reason or item.note))
				end
			end
			for _, problem in view.problems do
				table.insert(skipped, "- " .. problem)
			end
		end
		while #skipped > 20 do
			table.remove(skipped)
		end
		skippedLine.Text = "Not synced:\n" .. table.concat(skipped, "\n")
		skippedLine.Visible = #skipped > 0
	end

	return { widget = widget, button = toolbarButton, refresh = refresh }
end

----------------------------------------------------------------- loops

claimPlace()

plugin.Unloading:Connect(function()
	running = false
	started = false
	if claim then
		claim:Destroy()
	end
end)

local window = nil
local active = false

task.spawn(function()
	task.wait(2) -- let every copy leave its note first
	while running do
		local chosen = isChosen()
		if chosen and not window then
			window = createWindow()
		end
		if window then
			if not chosen and active then
				turnOff()
				window.widget.Enabled = false
			end
			window.button.Enabled = chosen
			if chosen then
				window.refresh()
			end
		end
		active = chosen and window ~= nil
		task.wait(0.5)
	end
end)

while running do
	syncNow = false
	-- Nothing is contacted until you open the window.
	if active and RunService:IsEdit() and game.PlaceId ~= 0 and (window.widget.Enabled or started or stopRequest) then
		local ok, problem = pcall(pass)
		if not ok then
			view.notice = "Plugin error: " .. tostring(problem)
			note(view.notice, true)
		end
	end
	local waited = 0
	while running and not syncNow and waited < INTERVAL do
		waited = waited + task.wait(0.1)
	end
end
