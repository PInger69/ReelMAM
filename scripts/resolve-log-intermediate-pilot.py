#!/usr/bin/env python3
"""Render one staged Sony X-OCN clip to an independent, verified ProRes 4444 XQ pilot file."""

import argparse
import hashlib
import json
from fractions import Fraction
from pathlib import Path
import os
import subprocess
import tempfile
import uuid
from xml.etree import ElementTree


PROFILE = "davinci-wide-gamut-intermediate-v1"
RAW_SHA_TAG = "com.stradaxr.mam.archive-source-sha256"
PROFILE_TAG = "com.stradaxr.mam.intermediate-color-profile"
FUSCRIPT = "/Applications/DaVinci Resolve/DaVinci Resolve.app/Contents/Libraries/Fusion/fuscript"

LUA = r'''
local source, destination, name, rate, width, height, tc, par, seconds = unpack(arg)
local function requireResult(value, message)
    if not value then error(message, 0) end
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
local pm, scratch
local function render()
    local app
    for _ = 1, 30 do
        app = Resolve()
        if app then break end
        bmd.wait(1)
    end
    requireResult(app, "Start the studio Resolve worker with local scripting access.")
    pm = requireResult(app:GetProjectManager(), "Resolve's project library is unavailable.")
    local current = pm:GetCurrentProject()
    if current then
        local currentName = tostring(current:GetName())
        local untitled = currentName == "Untitled Project" or currentName:match("^Untitled Project %d%d%d%d%-%d%d%-%d%d_%d%d%d%d%d%d$")
        local pool = current:GetMediaPool()
        requireResult(current:IsRenderingInProgress() == false, "Resolve is rendering in the current project. Wait for it to finish before retrying.")
        requireResult(untitled and current:GetTimelineCount() == 0 and pool and folderIsEmpty(pool:GetRootFolder()),
            "Resolve has an open project. Return to the project manager on the worker.")
    end
    scratch = requireResult(pm:CreateProject(name), "Could not create the isolated pilot project.")
    local function set(key, value)
        scratch:SetSetting(key, value)
        local actual = scratch:GetSetting(key)
        requireResult(tostring(actual) == value or (tonumber(value) and tonumber(actual) == tonumber(value)),
            "Resolve rejected " .. key .. "=" .. value .. " (read back " .. tostring(actual) .. ").")
    end
    set("colorScienceMode", "davinciYRGBColorManagedv2")
    set("isAutoColorManage", "0")
    set("rcmPresetMode", "Custom")
    set("separateColorSpaceAndGamma", "0")
    set("colorSpaceTimeline", "DaVinci WG/Intermediate")
    set("timelineWorkingLuminanceMode", "Custom")
    set("timelineWorkingLuminance", "10000")
    set("colorSpaceOutput", "DaVinci WG/Intermediate")
    set("inputDRT", "None")
    set("outputDRT", "None")
    set("timelineResolutionWidth", width)
    set("timelineResolutionHeight", height)
    set("timelinePixelAspectRatio", par)
    scratch:SetSetting("timelineFrameRate", tc:find(";") and rate .. " DF" or rate)
    local actualRate = tonumber(scratch:GetSetting("timelineFrameRate"))
    requireResult(actualRate and math.abs(actualRate - tonumber(rate)) < 0.005, "Resolve rejected the source frame rate.")

    local pool = scratch:GetMediaPool()
    local clips = pool:ImportMedia({source})
    local item = requireResult(clips and clips[1], "Resolve could not import the staged Sony X-OCN clip.")
    requireResult(item:GetClipProperty("File Path") == source, "Resolve imported a different clip.")
    requireResult(item:GetClipProperty("Start TC") == tc, "Resolve disagrees with the original start timecode.")
    local actualWidth, actualHeight = tostring(item:GetClipProperty("Resolution")):match("^(%d+)%s*[xX]%s*(%d+)$")
    requireResult(actualWidth == width and actualHeight == height, "Resolve disagrees with the native source raster.")
    local timeline = requireResult(pool:CreateTimelineFromClips("Native log intermediate", {item}), "Could not make the single-clip timeline.")
    requireResult(scratch:SetCurrentTimeline(timeline), "Could not activate the single-clip timeline.")

    local mov, codec
    for _, extension in pairs(scratch:GetRenderFormats()) do
        if extension == "mov" then mov = extension end
    end
    requireResult(mov, "QuickTime output is unavailable.")
    for label, value in pairs(scratch:GetRenderCodecs(mov)) do
        if tostring(label):lower():find("prores%s+4444%s+xq") then
            requireResult(not codec or codec == value, "Multiple ambiguous ProRes 4444 XQ codecs.")
            codec = value
        end
    end
    requireResult(codec, "Resolve did not report a QuickTime ProRes 4444 XQ encoder.")
    requireResult(scratch:SetCurrentRenderMode(0), "Individual clip rendering is unavailable.")
    requireResult(scratch:SetCurrentRenderFormatAndCodec(mov, codec), "Resolve rejected ProRes 4444 XQ.")
    for _, setting in ipairs({{"TargetDir",destination}, {"SelectAllFrames",true}, {"ExportVideo",true}, {"ExportAudio",false},
        {"FormatWidth",tonumber(width)}, {"FormatHeight",tonumber(height)}, {"PixelAspectRatio",par},
        {"ColorSpaceTag","Same as Project"}, {"GammaTag","Same as Project"}, {"DataBurnIn","None"}}) do
        requireResult(scratch:SetRenderSettings({[setting[1]]=setting[2]}), "Resolve rejected render setting " .. setting[1] .. ".")
    end
    local job = requireResult(scratch:AddRenderJob(), "Could not enqueue the isolated pilot render.")
    requireResult(scratch:StartRendering({job}, false), "Could not start the isolated pilot render.")
    local deadline = os.time() + math.max(600, tonumber(seconds) * 20)
    while scratch:IsRenderingInProgress() do
        if os.time() > deadline then scratch:StopRendering(); error("Pilot render timed out.", 0) end
        bmd.wait(0.5)
    end
    local status = scratch:GetRenderJobStatus(job)
    requireResult(status and status.JobStatus == "Complete", "Pilot render failed: " .. tostring(status and status.JobStatus))
end

local ok, problem = pcall(render)
if scratch and pm then
    if pm:GetCurrentProject() and pm:GetCurrentProject():GetName() == name then pm:SaveProject() end
    if pm:CloseProject(scratch) then pm:DeleteProject(name) end
end
if not ok then io.stderr:write(tostring(problem) .. "\n"); os.exit(1) end
print("SAM_INTERMEDIATE_RENDER_COMPLETE")
'''


def require(condition, message):
    if not condition:
        raise ValueError(message)


def probe(executable, path):
    command = [executable, "-v", "error", "-show_streams", "-show_format", "-of", "json", str(path)]
    return json.loads(subprocess.check_output(command))


def stream_tags(probed, key):
    return next((value for entry in [probed["format"], *probed["streams"]]
                 for name, value in entry.get("tags", {}).items() if name.lower() == key), None)


def video(probed):
    return next(stream for stream in probed["streams"] if stream["codec_type"] == "video"
                and stream.get("disposition", {}).get("attached_pic") != 1)


def frame_count(stream, rate, container_duration=None):
    if stream.get("nb_frames", "").isdigit():
        return int(stream["nb_frames"])
    duration = stream.get("duration")
    if not duration or duration == "N/A":
        duration = container_duration
    require(duration and duration != "N/A", "Cannot determine the exact source frame count.")
    return round(Fraction(duration) * rate)


def audio_layout(probed):
    return [(a.get("codec_name"), a.get("sample_rate"), a["channels"],
             a.get("channel_layout", "mono" if a["channels"] == 1 else "unknown"))
            for a in probed["streams"] if a["codec_type"] == "audio"]


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as handle:
        for data in iter(lambda: handle.read(4 * 1024 * 1024), b""):
            result.update(data)
    return result.hexdigest()


def local_tool(name):
    for directory in (Path("/usr/local/bin"), Path("/opt/homebrew/bin")):
        candidate = directory / name
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return name


def sony_layout(source):
    """Read the recorded raster and pixel aspect when FFmpeg cannot read the RAW picture."""
    candidates = [source.with_name(source.stem + suffix) for suffix in ("M01.xml", "M01.XML", "m01.xml", "m01.XML")]
    for sidecar in candidates:
        if not sidecar.is_file() or sidecar.is_symlink() or sidecar.stat().st_size > 2 * 1024 * 1024:
            continue
        data = sidecar.read_bytes()
        require(b"<!DOCTYPE" not in data and b"\0" not in data, "Unsupported Sony XML sidecar.")
        root = ElementTree.fromstring(data)
        frame = root.find("{*}VideoFormat/{*}VideoFrame")
        layout = root.find("{*}VideoFormat/{*}VideoLayout")
        if frame is not None and layout is not None and "X-OCN" in frame.get("videoCodec", "").upper():
            return layout.attrib
    return {}


def run(args):
    source = args.source.resolve(strict=True)
    destination = args.destination.resolve()
    require(source.is_file() and source.suffix.lower() == ".mxf", "Select the local staged Sony X-OCN MXF.")
    require(not str(source).startswith("/Volumes/"), "Use the verified local working copy of the archival MXF.")
    require(destination.suffix.lower() == ".mov" and not destination.exists(), "Choose a new .mov pilot output.")

    original = probe(args.ffprobe, source)
    raw = video(original)
    sidecar = sony_layout(source)
    width = args.width or int(sidecar.get("pixel", 0)) or raw.get("width")
    height = args.height or int(sidecar.get("numOfVerticalLine", 0)) or raw.get("height")
    sar = args.pixel_aspect or sidecar.get("pixelAspect") or raw.get("sample_aspect_ratio")
    require(width and height and width > 0 and height > 0, "Source raster is unavailable. Supply --width and --height.")
    require(sar in ("1:1", "2:1"), "Confirm the source pixel aspect with --pixel-aspect 1:1 or 2:1.")
    par = "square" if sar == "1:1" else "cinemascope"
    require(raw.get("r_frame_rate") not in (None, "0/0"), "Source frame rate is unavailable.")
    rate = Fraction(raw["r_frame_rate"])
    frames = frame_count(raw, rate, original["format"].get("duration"))
    tc = stream_tags(original, "timecode")
    require(rate > 0 and frames > 0 and tc, "Source frame rate, frame count and start timecode must be known.")
    rate_text = str(rate.numerator) if rate.denominator == 1 else f"{float(rate):.3f}"
    source_sha = digest(source)
    if args.sha256:
        require(source_sha == args.sha256.lower(), "The staged clip does not match the supplied archive SHA-256.")

    def verify_picture(probed):
        clip = video(probed)
        require(clip.get("codec_name") == "prores" and clip.get("codec_tag_string") == "ap4x",
                "Resolve did not render ProRes 4444 XQ (ap4x).")
        require((clip["width"], clip["height"]) == (width, height), "The native raster was not preserved.")
        actual_sar = clip.get("sample_aspect_ratio", "1:1")
        require(("1:1" if actual_sar == "N/A" else actual_sar) == sar, "The original pixel aspect was not preserved.")
        require(Fraction(clip["r_frame_rate"]) == rate and frame_count(clip, rate) == frames
                and stream_tags(probed, "timecode") == tc, "Original timecode, rate or frame count changed.")

    with tempfile.TemporaryDirectory(prefix=".sam-intermediate-", dir=destination.parent) as working:
        scratch = Path(working)
        worker = scratch / "pilot.lua"
        worker.write_text(LUA, encoding="utf-8")
        rendered = subprocess.run([args.fuscript, "-l", "lua", str(worker), str(source), working,
                                   "S.A.M. Log Pilot " + uuid.uuid4().hex, rate_text, str(width), str(height),
                                   tc, par, str(round(frames / rate))], check=True, stdout=subprocess.PIPE, text=True)
        require("SAM_INTERMEDIATE_RENDER_COMPLETE" in rendered.stdout, "Resolve did not confirm the render.")
        pictures = [file for file in scratch.iterdir() if file.suffix.lower() == ".mov" and file.is_file()]
        require(len(pictures) == 1, "Resolve must return exactly one picture file.")
        verify_picture(probe(args.ffprobe, pictures[0]))
        packaged = scratch / "verified.mov"
        subprocess.run([args.ffmpeg, "-v", "error", "-nostdin", "-n", "-i", str(pictures[0]), "-i", str(source),
                        "-map", "0:v:0", "-map", "1:a?", "-map_metadata", "-1", "-map_metadata:s", "-1",
                        "-c", "copy", "-timecode", tc, "-metadata", f"{RAW_SHA_TAG}={source_sha}",
                        "-metadata", f"{PROFILE_TAG}={PROFILE}", "-movflags", "+use_metadata_tags", str(packaged)], check=True)
        final = probe(args.ffprobe, packaged)
        verify_picture(final)
        require(audio_layout(final) == audio_layout(original), "Original audio track layout changed.")
        require(stream_tags(final, RAW_SHA_TAG) == source_sha and stream_tags(final, PROFILE_TAG) == PROFILE,
                "The pilot file is missing its archive hash or color profile.")
        require(digest(source) == source_sha, "The local staged source changed while rendering.")
        os.link(packaged, destination)

    print(json.dumps({"output": str(destination), "codec": "ProRes 4444 XQ", "colorProfile": PROFILE,
                      "width": width, "height": height, "pixelAspect": sar, "frameRate": str(rate),
                      "frames": frames, "startTimecode": tc, "audioTracks": audio_layout(final),
                      "archiveSourceSHA256": source_sha}, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Verified local working copy of the Sony X-OCN MXF")
    parser.add_argument("destination", type=Path, help="New MOV in an existing scratch directory")
    parser.add_argument("--width", type=int)
    parser.add_argument("--height", type=int)
    parser.add_argument("--pixel-aspect", choices=("1:1", "2:1"))
    parser.add_argument("--sha256", help="Expected SHA-256 of the archived original")
    parser.add_argument("--fuscript", default=FUSCRIPT)
    parser.add_argument("--ffmpeg", default=local_tool("ffmpeg"))
    parser.add_argument("--ffprobe", default=local_tool("ffprobe"))
    try:
        run(parser.parse_args())
    except (OSError, ValueError, KeyError, StopIteration, subprocess.SubprocessError) as error:
        parser.exit(1, f"Pilot failed: {error}\n")
