local T = tern.i18n.t
local model: any
local pendingVersion: string? = nil

local function node(ui: PaneUI, key: string, parent: string, class: string)
	ui.el(key, parent, "div")
	ui.classes(key, class)
end

local function button(ui: PaneUI, key: string, parent: string, class: string)
	ui.el(key, parent, "button")
	ui.attr(key, "type", "button")
	ui.classes(key, class)
	ui.bind(key, "click")
end

local function disabled(ui: PaneUI, key: string, value: boolean)
	if value then ui.attr(key, "disabled", "disabled") else ui.unset(key, "disabled") end
end

local function labels(ui: PaneUI)
	local title = T("ui.updates.title")
	ui.attr("root", "aria-label", title)
	ui.text("title", title)
	ui.attr("close", "aria-label", T("ui.updates.close"))
	ui.attr("close", "title", T("ui.updates.close"))
	ui.text("currentLabel", T("ui.updates.currentLabel"))
	ui.text("latestLabel", T("ui.updates.latestLabel"))
	ui.text("notesLabel", T("ui.updates.notesLabel"))
	ui.attr("notes", "aria-label", T("ui.updates.notesLabel"))
	ui.text("offHint", T("ui.updates.offHint"))
	ui.text("warning", T("ui.updates.confirmMessage"))
	ui.text("toggle", T("ui.updates.daily"))
	ui.text("check", T("ui.updates.checkNow"))
	ui.text("copy", T("ui.updates.copyLink"))
	ui.text("skip", T("ui.updates.skipVersion"))
	ui.text("later", T("ui.updates.remindLater"))
	ui.text("install", T("ui.updates.updateNow"))
end

local function canInstall(): boolean
	return model.supported and model.available and model.canInstall and model.latest ~= ""
		and not model.installing and not model.checking
end

local function update(ui: PaneUI, nextModel: any)
	if not model or model.locale ~= nextModel.locale then labels(ui) end
	if not model or model.notes ~= nextModel.notes then
		ui.text("notes", nextModel.notes)
		ui.classes("release", if nextModel.notes:find("%S") then "su-release" else "su-hidden")
	end
	model = nextModel
	local busy = model.checking or model.installing
	local available = model.supported and model.available
	ui.text("current", model.current)
	ui.text("latest", if model.latest == "" then "—" else model.latest)
	ui.classes("latest", if available then "su-version su-new" else "su-version")
	ui.text("message", model.message)
	ui.classes("message", if model.message == "" then "su-hidden" else "su-message")
	ui.classes("copy", if model.releaseUrl ~= "" then "su-link" else "su-hidden")
	ui.classes("checks", if model.supported then "su-row su-checks" else "su-hidden")
	ui.attr("toggle", "aria-pressed", if model.enabled then "true" else "false")
	ui.classes("offHint", if model.enabled then "su-hidden" else "su-hint")
	disabled(ui, "toggle", model.installing)
	disabled(ui, "check", busy or not model.enabled)
	ui.classes("actions", if available then "su-row su-actions" else "su-hidden")
	ui.classes("warning", if available and model.canInstall then "su-hint" else "su-hidden")
	ui.classes("later", if model.skipped then "su-hidden" else "su-button")
	ui.classes("skip", if model.skipped then "su-hidden" else "su-link")
	disabled(ui, "skip", busy)
	disabled(ui, "later", busy)
	disabled(ui, "install", not canInstall())
end

return {
	mount = function(ui: PaneUI, initial: any)
		node(ui, "backdrop", "", "su-backdrop")
		ui.bind("backdrop", "click")
		node(ui, "root", "backdrop", "su-root")
		ui.attr("root", "role", "dialog")
		ui.attr("root", "tabindex", "-1")
		ui.shortcut("root", "escape", "close")
		node(ui, "header", "root", "su-row su-header")
		node(ui, "icon", "header", "su-icon")
		ui.icon("icon", "server")
		node(ui, "title", "header", "su-title")
		button(ui, "close", "header", "su-close")
		ui.icon("close", "x")
		node(ui, "body", "root", "su-body")
		node(ui, "versions", "body", "su-row su-versions")
		for _, key in { "current", "latest" } do
			node(ui, key .. "Group", "versions", "su-group")
			node(ui, key .. "Label", key .. "Group", "su-hint")
			node(ui, key, key .. "Group", "su-version")
		end
		button(ui, "copy", "versions", "su-link")
		node(ui, "message", "body", "su-message")
		ui.attr("message", "role", "status")
		node(ui, "release", "body", "su-release")
		node(ui, "notesLabel", "release", "su-label")
		node(ui, "notes", "release", "su-notes")
		ui.attr("notes", "tabindex", "0")
		node(ui, "warning", "body", "su-hint")
		node(ui, "checks", "body", "su-row su-checks")
		button(ui, "toggle", "checks", "su-toggle")
		button(ui, "check", "checks", "su-button")
		node(ui, "offHint", "checks", "su-hint")
		node(ui, "actions", "root", "su-row su-actions")
		button(ui, "skip", "actions", "su-link")
		button(ui, "later", "actions", "su-button")
		button(ui, "install", "actions", "su-primary")
		update(ui, initial)
		ui.after(0, function(u: PaneUI) u.focus("root") end)
	end,

	update = update,

	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev == "confirm" and ev.key == "root" then
			local version = pendingVersion
			pendingVersion = nil
			if ev.value == "confirm" and version == model.latest and canInstall() then
				ui.send("install", "click", model.latest)
			end
		elseif ev.ev == "shortcut" and ev.value == "close" then
			ui.send("close", "click", model.latest)
		elseif ev.ev == "click" then
			if ev.key == "backdrop" then
				if ev.target == "backdrop" then ui.focus("root") end
				return
			end
			if ev.key == "install" then
				if pendingVersion or not canInstall() then return end
				pendingVersion = model.latest
				ui.confirm("root", {
					title = T("ui.updates.confirmTitle", { version = model.latest }),
					message = T("ui.updates.confirmMessage"),
					confirm = T("ui.updates.updateNow"),
					cancel = T("ui.updates.cancel"),
					default = "cancel",
				})
			else
				ui.send(ev.key, "click", model.latest)
			end
		end
	end,

	unmount = function(_ui: PaneUI)
		model = nil
		pendingVersion = nil
	end,
}
