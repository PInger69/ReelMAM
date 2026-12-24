-- Run with Resolve's bundled fuscript. Only the scratch project created by this invocation is modified.
local source, destination, name, rate, width, height, expectedTC = unpack(arg)
local enforceTC = arg[9] ~= "0"
local inputColor = arg[10] or "camera-raw"
local cache = arg[11]
local preserveHolds = arg[12] == "1"
local function requireResult(value, reason)
    if not value then error(reason, 0) end
    return value
end
local function folderIsEmpty(folder)
    if not folder then return false end
    local clips, children = folder:GetClipList(), folder:GetSubFolderList()
    if type(clips) ~= "table" or type(children) ~= "table" or #clips ~= 0 then return false end
    for _, child in ipairs(children) do
        if not folderIsEmpty(child) then return false end
    end
    return true
end
local pm, scratch, job
local function render()
    local app
    for i = 1, 60 do
        app = Resolve()
        if app then break end
        bmd.wait(1)
    end
    requireResult(app, "Resolve is unavailable. Check the studio installation and local scripting access.")
    pm = requireResult(app:GetProjectManager(), "Resolve's project library is unavailable.")
    local current = pm:GetCurrentProject()
    if current and tostring(current:GetName()):match("^S%.A%.M%. Preview %x%x%x%x%x%x%x%x%-%x%x%x%x%-") then
        -- A render project left open by an earlier S.A.M. run that quit before its own clean-up.
        -- It is ours by name, so stop its render and remove it; an operator's project never has this name.
        local stale = tostring(current:GetName())
        if current:IsRenderingInProgress() then current:StopRendering() end
        for i = 1, 30 do
            if not current:IsRenderingInProgress() then break end
            bmd.wait(1)
        end
        pm:SaveProject()
        if pm:CloseProject(current) then pm:DeleteProject(stale) end
        current = pm:GetCurrentProject()
    end
    if current then
        local currentName = tostring(current:GetName())
        -- Resolve names an unsaved project "Untitled Project" or "New Project" depending on its version.
        local untitled = currentName == "Untitled Project" or currentName:match("^Untitled Project %d%d%d%d%-%d%d%-%d%d_%d%d%d%d%d%d$")
            or currentName == "New Project" or currentName:match("^New Project %d+$")
        local pool = current:GetMediaPool()
        requireResult(current:IsRenderingInProgress() == false, "Resolve is rendering in the current project. Wait for it to finish before retrying.")
        requireResult(untitled and current:GetTimelineCount() == 0 and pool and folderIsEmpty(pool:GetRootFolder()),
            "Resolve has an open project. Return to the project manager on the worker and retry.")
    end
    scratch = requireResult(pm:CreateProject(name), "Could not create the temporary S.A.M. render project.")
    local function setColor(key, value)
        scratch:SetSetting(key, value)
        local actual = scratch:GetSetting(key)
        requireResult(actual == value,
            "Resolve rejected " .. key .. " (" .. value .. ", read back " .. tostring(actual) .. ").")
    end
    if preserveHolds then setColor("imageRetimeInterpolation", "nearest") end
    local appleLog = inputColor == "apple-log"
    local combinedInput = inputColor == "apple-log-2" and "Apple Log 2" or inputColor
    if inputColor == "unmanaged" then
        setColor("colorScienceMode", "davinciYRGB")
    else
        -- Resolve uses the camera RAW decoder for X-OCN and explicit input profiles for tagged video.
        setColor("colorScienceMode", "davinciYRGBColorManagedv2")
        setColor("isAutoColorManage", "0")
        setColor("rcmPresetMode", "Custom")
        setColor("separateColorSpaceAndGamma", appleLog and "1" or "0")
        if appleLog then
            setColor("colorSpaceInput", "Rec.2020")
            setColor("colorSpaceInputGamma", "Apple Log")
            setColor("colorSpaceTimeline", "DaVinci Wide Gamut")
            setColor("colorSpaceTimelineGamma", "DaVinci Intermediate")
            setColor("timelineWorkingLuminanceMode", "HDR 1000")
            setColor("colorSpaceOutput", "Rec.709")
            setColor("colorSpaceOutputGamma", "Gamma 2.4")
        else
            if inputColor ~= "camera-raw" then setColor("colorSpaceInput", combinedInput) end
            setColor("colorSpaceTimeline", "DaVinci WG/Intermediate")
            setColor("timelineWorkingLuminanceMode", "HDR 1000")
            setColor("colorSpaceOutput", "Rec.709 Gamma 2.4")
        end
        setColor("outputDRT", "DaVinci")
    end
    if cache then
        scratch:SetSetting("perfCacheClipsLocation", cache)
        local actual = tostring(scratch:GetSetting("perfCacheClipsLocation")):gsub("/+$", "")
        requireResult(actual == cache or actual:sub(1, #cache + 1) == cache .. "/",
            "Resolve did not move its temporary cache into the isolated worker folder.")
        setColor("perfOptimisedMediaOn", "0")
        setColor("perfProxyMediaMode", "0")
        setColor("perfRenderCacheMode", "none")
    end
    local function setNumber(key, value)
        scratch:SetSetting(key, tostring(value))
        local actual = tonumber(scratch:GetSetting(key))
        requireResult(actual and math.abs(actual - tonumber(value)) < 0.01,
            "Resolve rejected " .. key .. " (" .. tostring(value) .. ", read back " .. tostring(actual) .. ").")
    end
    if expectedTC:find(";") then
        scratch:SetSetting("timelineFrameRate", rate .. " DF")
        requireResult(math.abs((tonumber(scratch:GetSetting("timelineFrameRate")) or 0) - tonumber(rate)) < 0.01,
            "Resolve rejected the drop-frame project rate.")
    else
        setNumber("timelineFrameRate", rate)
    end
    setNumber("timelineResolutionWidth", width)
    setNumber("timelineResolutionHeight", height)
    local pool = scratch:GetMediaPool()
    local imported = pool:ImportMedia({source})
    local item = requireResult(imported and imported[1], "Resolve could not import the camera original.")
    requireResult(item:GetClipProperty("File Path") == source, "Resolve opened a different source.")
    requireResult(not enforceTC or item:GetClipProperty("Start TC") == expectedTC, "Resolve and the catalog disagree on source timecode.")
    local function setInput(key, value)
        local function matches(actual)
            return actual == value or actual == "Project - " .. value or actual == "Project: " .. value
        end
        if not matches(item:GetClipProperty(key)) then item:SetClipProperty(key, value) end
        local actual = item:GetClipProperty(key)
        requireResult(matches(actual), "Resolve could not confirm the clip's " .. key .. " (" .. value .. ", read back " .. tostring(actual) .. ").")
    end
    if appleLog then
        setInput("Input Color Space", "Rec.2020")
        setInput("Input Gamma", "Apple Log")
    elseif inputColor ~= "camera-raw" and inputColor ~= "unmanaged" then
        setInput("Input Color Space", combinedInput)
    end
    local timeline = requireResult(pool:CreateTimelineFromClips("Preview", {item}), "Resolve could not create the preview timeline.")
    requireResult(scratch:SetCurrentTimeline(timeline), "Resolve could not activate the preview timeline.")
    requireResult(scratch:SetCurrentRenderMode(0), "Individual clip rendering is unavailable.")
    requireResult(scratch:SetCurrentRenderFormatAndCodec("mov","H265"), "Resolve's QuickTime H.265 encoder is unavailable.")
    local renderTag = inputColor == "unmanaged" and "Same as Project" or "Rec.709"
    for _, pair in ipairs({{"TargetDir", destination}, {"SelectAllFrames",true}, {"ExportAudio",false},
        {"ExportVideo",true}, {"FormatWidth",tonumber(width)}, {"FormatHeight",tonumber(height)},
        {"ColorSpaceTag",renderTag}, {"GammaTag",renderTag}, {"DataBurnIn","None"}}) do
        requireResult(scratch:SetRenderSettings({[pair[1]]=pair[2]}), "Resolve rejected " .. pair[1] .. ".")
    end
    scratch:SetRenderSettings({VideoQuality=500}) -- Some Resolve editions use the encoder default.
    job = requireResult(scratch:AddRenderJob(), "Resolve could not enqueue the preview.")
    requireResult(scratch:StartRendering({job}, false), "Resolve could not start the preview.")
    local deadline = os.time() + math.max(600, tonumber(arg[8] or "3600") * 8)
    while scratch:IsRenderingInProgress() do
        if os.time() > deadline then scratch:StopRendering(); error("Resolve render timed out.",0) end
        bmd.wait(0.5)
    end
    local result = scratch:GetRenderJobStatus(job)
    requireResult(result and result.JobStatus == "Complete", "Resolve render failed: " .. tostring(result and result.JobStatus))
end
local ok, message = pcall(render)
if scratch and pm then
    -- Closing by handle and deleting by our fresh UUID cannot delete an operator's project.
    if pm:GetCurrentProject() and pm:GetCurrentProject():GetName() == name then pm:SaveProject() end
    if pm:CloseProject(scratch) then pm:DeleteProject(name) end
end
if not ok then
    local failure = "SAM_ERROR " .. tostring(message)
    print(failure)
    io.stderr:write(failure .. "\n")
    os.exit(1)
else
    print("SAM_RENDER_COMPLETE")
end
