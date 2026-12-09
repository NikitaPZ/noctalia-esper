-- textrender.luau: pure message-text extraction for the panel (moved out of
-- panel.luau so the render hot path stays small and the logic is testable
-- without host stubs). Requires defs.luau and nothing else; must never touch
-- noctalia.* — this module is a plain module like defs.luau, not a factory.

-- require resolution differs between hosts: the standalone luau CLI rejects an
-- explicit ".luau" extension (it appends it itself) while Noctalia takes the
-- literal path — try extensionless first, then literal (same trick as
-- tests/run_tests.luau requireModule)
local defs
do
  local ok, mod = pcall(require, "./defs")
  if ok and mod ~= nil then
    defs = mod
  else
    defs = require("./defs.luau")
  end
end
local truncUtf8 = defs.truncUtf8

local function linkSpans(text)
  local out = {}
  local seen = {}
  local function add(url, label)
    if type(url) == "string" and url:match("^https?://") and not seen[url] and #out < 6 then
      seen[url] = true
      table.insert(out, { url = url, label = label ~= "" and label or url })
    end
  end
  for pair in text:gmatch("%b[]%b()") do
    local inner = pair:match("%b()$")
    local url = inner and inner:sub(2, -2) or ""
    local label = pair:match("^%[(.-)%]") or url
    add(url, label)
  end
  for u in text:gmatch("https?://[%w%.%-%_~:/?#@!$&'()*+,;=%%]+") do
    add((u:gsub("[.,;:!?)%]*`\"']+$", "")), "")
  end
  return out
end

local function stripLinks(text)
  local s = text:gsub("%[([^%]]*)%]%((https?://[^%)]+)%)", "%1")
  s = s:gsub("https?://[%w%.%-%_~:/?#@!$&'()*+,;=%%]+", "")
  return s
end

-- Voxtral TTS inline tags ([emotion=happy], [pace=slow], and the disfluency
-- tags like [um]/[laugh]/[throat clearing]) affect speech only, never the chat
-- display - the system prompt promises the model all of them are stripped here.
-- Luau patterns have no alternation, so the disfluency list is looped.
local DISFLUENCY_TAGS = { "um", "uh", "laugh", "breath", "sigh", "gasp", "sniff", "cough", "throat clearing", "yawn", "chuckle" }
local function stripEmotionTags(text)
  text = text:gsub("%[emotion=[^%]]-%]%s*", ""):gsub("%[pace=[^%]]-%]%s*", "")
  for _, tag in ipairs(DISFLUENCY_TAGS) do
    text = text:gsub("%[" .. tag .. "%]%s*", "")
  end
  return text
end

-- domain -> glyph for source link chips. Only glyph names already used
-- elsewhere in the plugin are mapped (the shell's ui tree has no image node
-- as of 5.7.0 / plugin_api 60, so real favicons can't render - a wrong name
-- here would blank the chip). Host match is exact-then-parent-domain, so subdomains
-- ("developer.mozilla.org", "news.ycombinator.com") resolve too.
local DOMAIN_GLYPHS = {
  ["github.com"] = "code", ["gitlab.com"] = "code", ["bitbucket.org"] = "code",
  ["codeberg.org"] = "code", ["sourceforge.net"] = "code",
  ["stackoverflow.com"] = "code", ["stackexchange.com"] = "code",
  ["superuser.com"] = "code", ["askubuntu.com"] = "code", ["developer.mozilla.org"] = "code",
  ["wikipedia.org"] = "brand-wikipedia",
  ["google.com"] = "search", ["bing.com"] = "search", ["duckduckgo.com"] = "search",
  ["search.brave.com"] = "search", ["startpage.com"] = "search", ["ecosia.org"] = "search",
  ["npmjs.com"] = "package", ["pypi.org"] = "package", ["crates.io"] = "package",
  ["packagist.org"] = "package", ["rubygems.org"] = "package", ["nuget.org"] = "package",
  ["pkg.go.dev"] = "package",
  ["arxiv.org"] = "notes", ["medium.com"] = "notes", ["substack.com"] = "notes",
  ["dev.to"] = "notes", ["readthedocs.io"] = "notes",
}
local LINK_FALLBACK_GLYPH = "link"

local function glyphForUrl(url)
  local host = tostring(url):match("^https?://([^/?#]+)") or ""
  host = host:lower():gsub("^www%.", ""):gsub(":[0-9]+$", "")
  while host ~= "" do
    local g = DOMAIN_GLYPHS[host]
    if g ~= nil then return g end
    host = host:match("%.(.+)$") or ""
  end
  return LINK_FALLBACK_GLYPH
end

-- short chip label: URLs compress to host/first-path-segment so several chips fit per row
local function chipLabel(label)
  local l = label
  if l:match("^https?://") then
    l = l:gsub("^https?://", ""):gsub("[?#].*$", ""):gsub("/+$", "")
    local host, rest = l:match("^([^/]+)/?(.*)$")
    if host and rest ~= "" then
      local seg = rest:match("^([^/]+)")
      l = host .. "/" .. (seg or "")
    end
  end
  if #l > 20 then l = truncUtf8(l, 17) .. "..." end
  return l
end

local function splitSegments(content)
  local segments = {}
  local buf = {}
  local inCode = false
  local lang = ""
  local function flush(kind)
    local t = table.concat(buf, "\n")
    buf = {}
    if t:match("%S") then
      table.insert(segments, { kind = kind, lang = lang, text = t })
    end
    lang = ""
  end
  for line in (content .. "\n"):gmatch("(.-)\n") do
    local fence = line:match("^%s*```(.*)$")
    if fence ~= nil then
      if inCode then
        flush("code")
        inCode = false
      else
        flush("text")
        inCode = true
        lang = fence:match("^%s*(%S*)") or ""
      end
    else
      table.insert(buf, line)
    end
  end
  flush(inCode and "code" or "text")
  return segments
end

-- oversized messages (> PANEL_EXTRACT_MAX_BYTES) never go through
-- splitSegments/linkSpans: one markdown segment, a single stripEmotionTags
-- pass, no chips, no code cards. Worst-case per-message render cost drops from
-- ~3ms to ~0.2ms, which is what keeps a cold panel render under the host CPU
-- budget on a stress-test history.
local function cheapMemo(content)
  return {
    segs = { { kind = "text", lang = "", text = content, plain = stripEmotionTags(content) } },
    chips = {},
  }
end

-- full memo for one message: exactly what the panel memo block built inline
-- before this module existed (byte-identical output for normal-sized text)
local function buildMemo(content)
  local text = tostring(content) -- callers pass message strings; narrows the type
  if #text > defs.PANEL_EXTRACT_MAX_BYTES then return cheapMemo(text) end
  local memo = { segs = {}, chips = {} }
  for si, seg in ipairs(splitSegments(text)) do
    local plain = nil
    if seg.kind ~= "code" then plain = stripEmotionTags(stripLinks(seg.text)) end
    memo.segs[si] = { kind = seg.kind, lang = seg.lang, text = seg.text, plain = plain }
  end
  for _, u in ipairs(linkSpans(text)) do
    table.insert(memo.chips, { url = u.url, label = chipLabel(u.label), glyph = glyphForUrl(u.url) })
  end
  return memo
end

return {
  linkSpans = linkSpans,
  stripLinks = stripLinks,
  stripEmotionTags = stripEmotionTags,
  chipLabel = chipLabel,
  glyphForUrl = glyphForUrl,
  splitSegments = splitSegments,
  buildMemo = buildMemo,
  cheapMemo = cheapMemo,
}
