local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local html_entities = require("htmlEntities")
local openssl_digest = require("openssl.digest")
local basexx = require("basexx")

local item_dir = os.getenv("item_dir") or "."
local warc_file_base = os.getenv("warc_file_base") or "kocw"
local skip_video = (os.getenv("KOCW_SKIP_VIDEO") == "1")
local backfeed_items_key = os.getenv("KOCW_BACKFEED_KEY") or ""
local backfeed_outlinks_key = os.getenv("KOCW_OUTLINKS_BACKFEED_KEY") or ""

local declared_types = {}
do
  local raw_item_names = os.getenv("item_names")
  if raw_item_names then
    for line in string.gmatch(raw_item_names, "[^\r\n]+") do
      local t, v = string.match(line, "^([^:]+):(.+)$")
      if t and v then
        declared_types[v] = t
      end
    end
  end
end

local item_type = nil
local item_name = nil
local item_key = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0
local request_body = ""

local discovered_outlinks = {}
local discovered_items = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {["digests"] = {}}
local warc_digests = {}

local function abort_item(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if item and not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

local function kill_grab()
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

local function read_file(file, max_bytes)
  if not file then
    return ""
  end
  local f = assert(io.open(file, "rb"))
  local body
  if max_bytes then
    body = f:read(max_bytes) or ""
  else
    body = f:read("*all") or ""
  end
  f:close()
  return body
end

local function processed(key)
  return downloaded[key] == true or addedtolist[key] == true
end

local function discover_item(target, item)
  if item and item ~= item_key and not target[item] then
    target[item] = true
    return true
  end
  return false
end

local function percent_encode_url(newurl)
  return (string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b <= 32 or b > 126 or c == "|" or c == "[" or c == "]" then
      return string.format("%%%02X", b)
    end
    return c
  end))
end

local function encode_field(value)
  return (string.gsub(value, "([^a-zA-Z0-9_%.~%-])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local function decode_html(text)
  text = string.gsub(text, "&#37;", "%%")
  text = string.gsub(text, "&percnt;", "%%")
  return html_entities.decode(text)
end

local function is_kocw_host(url)
  if not url then
    return false
  end
  local parsed = urlparse.parse(url)
  local host = parsed and parsed.host and string.lower(parsed.host)
  if not host then
    return false
  end
  return host == "kocw.net"
    or string.match(host, "%.kocw%.net$") ~= nil
    or host == "kocw.or.kr"
    or string.match(host, "%.kocw%.or%.kr$") ~= nil
    or host == "kinxcdn.com"
    or string.match(host, "%.kinxcdn%.com$") ~= nil
end

local function is_subtitle_url(url)
  local lower = string.lower(url)
  local parsed = urlparse.parse(lower)
  local path = parsed and parsed.path or ""
  return string.match(path, "%.vtt$") ~= nil
    or string.match(path, "%.srt$") ~= nil
    or string.match(path, "%.smi$") ~= nil
end

local function is_binary_asset_url(url)
  local lower = string.lower(url)
  local parsed = urlparse.parse(lower)
  local host = parsed and parsed.host or ""
  if string.match(host, "^vod[0-9]*%.kocw%.net$")
    or string.match(host, "^contents[0-9]*%.kocw%.or%.kr$")
    or string.match(host, "%.xcache%.kinxcdn%.com$") then
    return true
  end
  local path = parsed and parsed.path or ""
  if string.match(path, "%.mp4$")
    or string.match(path, "%.m4v$")
    or string.match(path, "%.flv$")
    or string.match(path, "%.wmv$")
    or string.match(path, "%.avi$")
    or string.match(path, "%.pdf$")
    or string.match(path, "%.pptx?$")
    or string.match(path, "%.docx?$")
    or string.match(path, "%.xlsx?$")
    or string.match(path, "%.hwpx?$")
    or string.match(path, "%.zip$")
    or string.match(path, "%.rar$")
    or string.match(path, "%.7z$")
    or string.match(path, "%.jpe?g$")
    or string.match(path, "%.png$")
    or string.match(path, "%.gif$")
    or string.match(path, "%.webp$") then
    return true
  end
  return false
end

local function is_kem_view_url(url)
  return string.match(url, "^https?://www%.kocw%.net/home/search/kemView%.do%?") ~= nil
end

local function is_vod_url(url)
  return string.match(url, "^https?://www%.kocw%.net/home/vod%.do$") ~= nil
end

local function is_comment_url(url)
  return string.match(url, "^https?://www%.kocw%.net/home/search/searchComment%.do$") ~= nil
end

local function is_cview_url(url)
  return string.match(url, "^https?://www%.kocw%.net/home/cview%.do%?cid=[0-9a-fA-F]+$") ~= nil
end

-- Parse JS calls of the form func_name('arg1', 'arg2', 3, ...), handling
-- backslash-escaped quotes and commas/parens inside quoted strings.
local function parse_js_calls(html, func_name)
  local results = {}
  local search = func_name .. "("
  local pos = 1
  local len = #html

  while true do
    local s, e = string.find(html, search, pos, true)
    if not s then
      break
    end
    pos = e + 1

    -- Skip function definitions and identifier suffixes (e.g. do_f_play).
    local prev = s > 1 and string.sub(html, s - 1, s - 1) or ""
    if not string.match(prev, "[%w_]") then
      local i = e + 1
      while i <= len and string.match(string.sub(html, i, i), "%s") do
        i = i + 1
      end
      -- Only parse calls whose first argument is a single-quoted string.
      if i <= len and string.sub(html, i, i) == "'" then
        local args = {}
        local ok = true
        while i <= len do
          while i <= len and string.match(string.sub(html, i, i), "%s") do
            i = i + 1
          end
          local ch = string.sub(html, i, i)
          if ch == ")" then
            break
          elseif ch == "'" then
            i = i + 1
            local buf = {}
            local closed = false
            while i <= len do
              local c = string.sub(html, i, i)
              if c == "\\" and i < len then
                table.insert(buf, string.sub(html, i + 1, i + 1))
                i = i + 2
              elseif c == "'" then
                closed = true
                i = i + 1
                break
              else
                table.insert(buf, c)
                i = i + 1
              end
            end
            if not closed then
              ok = false
              break
            end
            table.insert(args, table.concat(buf))
          else
            local start_tok = i
            while i <= len do
              local c = string.sub(html, i, i)
              if c == "," or c == ")" then
                break
              end
              i = i + 1
            end
            local tok = string.match(string.sub(html, start_tok, i - 1), "^%s*(.-)%s*$")
            table.insert(args, tok)
          end

          while i <= len and string.match(string.sub(html, i, i), "%s") do
            i = i + 1
          end
          local sep = string.sub(html, i, i)
          if sep == "," then
            i = i + 1
          elseif sep == ")" then
            break
          else
            ok = false
            break
          end
        end
        if ok and #args > 0 then
          table.insert(results, args)
        end
        pos = i + 1
      end
    end
  end
  return results
end

local function find_item(url)
  if is_kem_view_url(url) then
    local kem_id = string.match(url, "[%?&]kemId=([0-9]+)")
    if kem_id then
      return {
        ["type"] = declared_types[kem_id] or "kem",
        ["value"] = kem_id,
      }
    end
  end
  return nil
end

local function finish_item()
  if item_name then
    for _, checked in pairs(context["digests"]) do
      if checked ~= true and not warc_digests[checked] then
        error("WARC digest does not match downloaded data.")
      end
    end
  end
end

local function set_item(url)
  if ids[string.lower(url)] then
    return nil
  end
  local found = find_item(url)
  if found then
    local new_item_type = found["type"]
    local new_item_value = found["value"]
    local new_item_key = new_item_type .. ":" .. new_item_value
    if new_item_key ~= item_key then
      finish_item()
      ids = {}
      context = {
        ["digests"] = {},
      }
      item_key = new_item_key
      item_name = item_key
      item_value = new_item_value
      item_type = new_item_type
      ids["https://www.kocw.net/home/search/kemview.do?kemid=" .. item_value] = true
      ids["http://www.kocw.net/home/search/kemview.do?kemid=" .. item_value] = true
      abortgrab = false
      tries = 0
      retry_url = false
      io.stdout:write("Archiving item " .. item_name .. "\n")
      io.stdout:flush()
    end
  end
end

local function allowed(url, parent)
  local lower = string.lower(url)
  if ids[lower] then
    return true
  end

  for _, pattern in ipairs({
    "^https?://www%.kocw%.net/home/login%.do",
    "^https?://www%.kocw%.net/home/search/deletecomment%.do",
    "^https?://www%.kocw%.net/home/search/insertcomment%.do",
    "^https?://[^/]*googletagmanager%.com/",
    "^https?://[^/]*google%-analytics%.com/",
    "^https?://[^/]*facebook%.com/",
    "^https?://twitter%.com/intent/",
  }) do
    if string.match(lower, pattern) then
      return false
    end
  end

  local found = find_item(url)
  if found then
    if found["value"] ~= item_value then
      discover_item(discovered_items, "kem:" .. found["value"])
      return false
    end
    return true
  end

  if is_vod_url(url) or is_comment_url(url) or is_cview_url(url) then
    return true
  end

  if not is_kocw_host(url) then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
    return false
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}

  if request_body ~= "" then
    downloaded["POST\0" .. url .. "\0" .. request_body] = true
  else
    downloaded[url] = true
  end

  if abortgrab or status_code ~= 200 then
    return {}
  end

  -- Never read binary media or document payloads into Lua memory.
  if is_binary_asset_url(url) then
    return {}
  end

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, body_data)
    if not newurl or newurl == "" then
      return nil
    end
    newurl = decode_html(newurl)
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    if not (string.match(string.lower(newurl), "^https?://") or string.match(newurl, "^/")) then
      return nil
    end
    if not string.match(string.lower(newurl), "^https?://") then
      newurl = urlparse.absolute(url, newurl)
    end
    if not newurl then
      return nil
    end
    newurl = fix_case(newurl)
    newurl = percent_encode_url(newurl)
    if not string.match(newurl, "^https?://[^/%s%?#]+") or string.match(newurl, "[%s\\\"<>]") then
      return nil
    end
    local url_ = string.match(newurl, "^([^#]+)")
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end

    local key = (body_data and "POST" or "GET") .. "\0" .. url_ .. "\0" .. (body_data or "")
    if not processed(key)
      and (body_data or not processed(url_))
      and allowed(url_, url) then
      local url_data = {
        url = url_,
        headers = {},
      }
      if body_data then
        url_data["method"] = "POST"
        url_data["body_data"] = body_data
        url_data["headers"]["Content-Type"] = "application/x-www-form-urlencoded"
        url_data["headers"]["X-Requested-With"] = "XMLHttpRequest"
        url_data["headers"]["Referer"] = url
      end
      table.insert(urls, url_data)
      addedtolist[key] = true
      if not body_data then
        addedtolist[url_] = true
      end
      return true
    end
    return nil
  end

  local function register_kocw_asset(raw_url)
    if not raw_url or raw_url == "" then
      return
    end
    local cleaned = string.match(decode_html(raw_url), "^%s*(.-)%s*$")
    local lower_cleaned = string.lower(cleaned)
    -- Only accept absolute, protocol-relative, or root-relative URLs;
    -- ignore KOCW f_vewLec markers such as [vod]/v/lec/... and [embed]...
    if not (string.match(lower_cleaned, "^https?://") or string.match(cleaned, "^/")) then
      return
    end
    local abs = cleaned
    if not string.match(lower_cleaned, "^https?://") then
      abs = urlparse.absolute(url, abs)
    end
    if not abs then
      return
    end
    abs = percent_encode_url(fix_case(abs))
    abs = string.match(abs, "^([^#]+)")
    if not abs then
      return
    end
    if is_kocw_host(abs) then
      ids[string.lower(abs)] = true
      check(abs)
    else
      discover_item(discovered_outlinks, abs)
    end
  end

  if is_kem_view_url(url) then
    local html = read_file(file)

    -- Archive canonical cid permalink redirect from og:url only.
    local cid = string.match(html, "og:url\"%s+content=\"[^\"]*cview%.do%?cid=([0-9a-fA-F]+)\"")
    if cid then
      check("https://www.kocw.net/home/cview.do?cid=" .. cid)
    end

    -- Archive course comments via POST.
    if item_value then
      check(
        "https://www.kocw.net/home/search/searchComment.do",
        "kemId=" .. encode_field(item_value)
      )
    end

    -- Course thumbnails (skip generic placeholder vod.png).
    for thumb in string.gmatch(html, "(/home/common/contents/thumbnail/[^%s\"'<>]+)") do
      if not string.match(string.lower(thumb), "/vod%.png$") then
        register_kocw_asset(thumb)
      end
    end
    for og_img in string.gmatch(html, "og:image\"%s+content=\"([^\"]+)\"") do
      if not string.match(string.lower(og_img), "/vod%.png$") then
        register_kocw_asset(og_img)
      end
    end

    -- Lecture videos (via POST /home/vod.do) and captions from f_play(...).
    for _, args in ipairs(parse_js_calls(html, "f_play")) do
      local loc = args[1]
      local cap = args[7]
      if loc and loc ~= "" then
        check(
          "https://www.kocw.net/home/vod.do",
          "l=" .. encode_field(loc) .. "&t=m"
        )
      end
      if cap and cap ~= "" then
        register_kocw_asset(cap)
      end
    end

    -- Lecture documents from f_vewLec(...) and downDocFile() urlToPromise(...).
    for _, args in ipairs(parse_js_calls(html, "f_vewLec")) do
      if args[1] and args[1] ~= "" then
        register_kocw_asset(args[1])
      end
    end
    for _, args in ipairs(parse_js_calls(html, "urlToPromise")) do
      if args[1] and args[1] ~= "" then
        register_kocw_asset(args[1])
      end
    end

    -- Safety net for subtitle URLs anywhere in page HTML.
    for cap in string.gmatch(html, "['\"]([^'\"%s<>]+%.[vVsS][tTrRmM][tTiI])['\"]") do
      local lower_cap = string.lower(cap)
      if string.match(lower_cap, "%.vtt$")
        or string.match(lower_cap, "%.srt$")
        or string.match(lower_cap, "%.smi$") then
        register_kocw_asset(cap)
      end
    end
  elseif is_vod_url(url) then
    local body = read_file(file, 8192)
    local vurl = string.match(body, "^%s*(.-)%s*$")
    if vurl and string.match(vurl, "^https?://[^\r\n<>'\"]+$") then
      local encoded = percent_encode_url(fix_case(vurl))
      if is_kocw_host(encoded) then
        if item_type ~= "kem-meta" and not skip_video then
          register_kocw_asset(vurl)
        end
      else
        discover_item(discovered_outlinks, encoded)
      end
    end
  end

  return urls
end

wget.callbacks.dedup_response = function(url, digest)
  if context["digests"][url] then
    if digest ~= context["digests"][url] then
      error("WARC digest does not match downloaded data.")
    end
    context["digests"][url] = true
  end
  warc_digests[digest] = true
end

wget.callbacks.write_to_warc = function(url, http_stat)
  local headers = http_stat["response_headers"] and http_stat["response_headers"]["headers"] or {}
  status_code = http_stat["statcode"]
  request_body = http_stat["request_body"] or ""
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()

  logged_response = true
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    io.stdout:write("Not writing to WARC.\n")
    io.stdout:flush()
    return false
  end

  if http_stat["res"] < 0 then
    retry_url = true
    return false
  end

  local valid_redirect = false
  if headers["location"] and (status_code == 301 or status_code == 302) then
    local location = urlparse.absolute(url["url"], headers["location"][1])
    if location then
      if is_kem_view_url(url["url"]) or is_cview_url(url["url"]) then
        -- KOCW redirects https://.../kemView.do and cview.do?cid=... to http://.../kemView.do?kemId=...
        local target = find_item(location)
        if target and target["value"] == item_value then
          ids[string.lower(location)] = true
          valid_redirect = true
        end
      elseif is_kocw_host(location) then
        ids[string.lower(location)] = true
        valid_redirect = true
      end
    end
  end

  local is_primary = is_kem_view_url(url["url"]) or is_vod_url(url["url"])
  if not (
    status_code == 200
    or status_code == 206
    or valid_redirect
    or ((status_code == 404 or status_code == 410) and not is_primary)
  ) then
    retry_url = true
    return false
  end

  if http_stat["contlen"] >= 0 and http_stat["len"] ~= http_stat["contlen"] then
    retry_url = true
    return false
  end

  if status_code == 200 then
    if is_kem_view_url(url["url"]) then
      local html = read_file(http_stat["local_file"])
      if not string.match(string.lower(html), "<html") or not string.match(string.lower(html), "</html>") then
        retry_url = true
        return false
      end
    elseif is_vod_url(url["url"]) then
      local body = read_file(http_stat["local_file"], 8192)
      local trimmed = string.match(body, "^%s*(.-)%s*$") or ""
      if trimmed ~= "" and not string.match(trimmed, "^https?://[^\r\n<>'\"]+$") then
        retry_url = true
        return false
      end
    elseif is_binary_asset_url(url["url"]) then
      if http_stat["len"] == 0 and not is_subtitle_url(url["url"]) then
        retry_url = true
        return false
      end
      local sha1 = openssl_digest.new("sha1")
      local f = assert(io.open(http_stat["local_file"], "rb"))
      while true do
        local chunk = f:read(1024 * 1024)
        if not chunk then
          break
        end
        sha1:update(chunk)
      end
      f:close()
      context["digests"][url["url"]] = "sha1:" .. basexx.to_base32(sha1:final())
    end
  end

  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]
  request_body = http_stat["request_body"] or ""
  set_item(url["url"])

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
    retry_url = true
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 and http_stat["newloc"] then
    newloc = urlparse.absolute(url["url"], http_stat["newloc"])
  end

  if status_code == 0 or http_stat["res"] < 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if tries > maxtries then
      io.stdout:write("Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.max(5, math.random(
      math.floor(2 ^ (tries - 0.5)),
      math.floor(2 ^ tries)
    ))
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    if request_body ~= "" then
      downloaded["POST\0" .. url["url"] .. "\0" .. request_body] = true
    else
      downloaded[url["url"]] = true
    end
  end

  if newloc then
    if processed(newloc) or not allowed(newloc, url["url"]) then
      tries = 0
      return wget.actions.EXIT
    end
  end

  tries = 0
  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  finish_item()

  local function submit_backfeed(items, key)
    local attempt = 0
    local maxtries = 5
    while attempt < maxtries do
      if killgrab then
        return false
      end
      local body, code = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs: " .. tostring(code) .. " " .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(2 ^ attempt))
      attempt = attempt + 1
    end
    kill_grab()
    error("Backfeed submission failed.")
  end

  local file = assert(io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w"))
  for item, _ in pairs(bad_items) do
    file:write(item .. "\n")
  end
  file:close()

  local backfeeds = {}
  if backfeed_items_key ~= "" then
    backfeeds[backfeed_items_key] = discovered_items
  end
  if backfeed_outlinks_key ~= "" then
    backfeeds[backfeed_outlinks_key] = discovered_outlinks
  end

  for key, data in pairs(backfeeds) do
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
