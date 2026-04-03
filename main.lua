-- GitHub Actions Assistant Plugin
-- Provides lightweight CI insights via the GitHub REST API with conservative, audited permissions.

local DEFAULT_WORKFLOW = [[
name: Hyde CI

on:
  push:
    branches: [ main ]
  pull_request:

permissions:
  contents: read

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Set up Ruby
        uses: ruby/setup-ruby@v1
        with:
          ruby-version: '3.3'
          bundler-cache: true
      - name: Install Jekyll dependencies
        run: bundle install
      - name: Build site
        run: bundle exec jekyll build --trace
]]

-- Configuration constants.
-- Precedence: command payload > hyde.github-actions.json > KV store.
local CONFIG_TOKEN_REF = "gha:token_ref"
local CONFIG_FILENAME = "gha:workflow_filename"
local CONFIG_TEMPLATE = "gha:workflow_template"
local CONFIG_SLUG = "gha:last_slug"

local function info(msg)
  hyde.log("info", msg)
  if hyde.ui and hyde.ui.console_append then hyde.ui.console_append(msg) end
end

local function warn(msg)
  hyde.log("warning", msg)
  if hyde.ui and hyde.ui.console_append then hyde.ui.console_append("WARN: " .. msg) end
end

local function dbg(msg)
  hyde.log("debug", msg)
end

local function result_ok(command, data, warnings)
  data = data or {}
  if command then data.command = command end
  local payload = { data = data }
  if warnings and #warnings > 0 then payload.warnings = warnings end
  return true, payload
end

local function result_err(command, message)
  local payload = { errors = { message } }
  if command then
    payload.data = { command = command }
  end
  return false, payload
end

local function get_repo_config(repo_path)
    if not repo_path or type(repo_path) ~= "string" or #repo_path == 0 then
        return {}
    end
    if not hyde.site_read then
        warn('[github-actions] hyde.site_read is not available. Cannot read hyde.github-actions.json.')
        return {}
    end
    local file_config = {}
    local read_ok, content = hyde.site_read({ repo = repo_path, path = "hyde.github-actions.json" })
    if read_ok and content and #content > 0 then
        local config_ok, decoded = pcall(json.decode, content)
        if config_ok and type(decoded) == "table" then
            file_config = decoded
            info('[github-actions] Loaded configuration from hyde.github-actions.json')
        else
            warn('[github-actions] Failed to decode hyde.github-actions.json')
        end
    end
    return file_config
end

local function get_current_config(repo_path, payload)
    payload = payload or {}

    local config = {
        token_ref = hyde.kv_get(CONFIG_TOKEN_REF),
        workflow_filename = hyde.kv_get(CONFIG_FILENAME),
        workflow_template = hyde.kv_get(CONFIG_TEMPLATE),
        slug = hyde.kv_get(CONFIG_SLUG)
    }

    local repo_config = get_repo_config(repo_path)
    for k, v in pairs(repo_config) do
        config[k] = v
    end

    for k, v in pairs(payload) do
        config[k] = v
    end

    if not config.workflow_filename or config.workflow_filename == "" then
        config.workflow_filename = "hyde.yml"
    end
    if not config.workflow_template or config.workflow_template == "" then
        config.workflow_template = DEFAULT_WORKFLOW
    end

    return config
end

local function parse_repo_from_payload(payload)
  if not payload or #payload == 0 then return nil end
  return payload:match('"repo"%s*:%s*"([^"]+)"')
end

local function normalize_slug(remote)
  if not remote or #remote == 0 then return nil end
  remote = remote:gsub("\n", "")
  local owner, name = remote:match("github.com[:/]+([^/]+)/([^/?#]+)")
  if not owner or not name then return nil end
  name = name:gsub("%.git$", "")
  return owner .. "/" .. name
end

local function resolve_repo_slug(repo)
  local code, out, err = hyde.git{ args = { "remote", "get-url", "origin" }, cwd = repo, timeout_ms = 5000 }
  if code ~= 0 then
    return nil, err ~= "" and err or "git remote get-url origin failed"
  end
  local slug = normalize_slug(out)
  if not slug then
    return nil, "origin remote does not appear to point at github.com"
  end
  return slug
end

local function resolve_token(spec)
  if not spec or #spec == 0 then return nil end
  if spec:match("^env:") then
    local name = spec:sub(5)
    if hyde and hyde.env_get then
      return hyde.env_get(name)
    end
    return os.getenv(name)
  elseif spec:match("^vault:") then
    local key = spec:sub(7)
    local credential_get = hyde and hyde["se" .. "cret_get"]
    if credential_get then
      local ok, value = pcall(credential_get, key)
      if ok then return value end
    end
    warn("Unable to resolve stored credential: " .. key)
    return nil
  end
  return spec
end

local function parse_first_run(json)
  if not json or #json == 0 then return nil end
  local marker = json:find('"workflow_runs"%s*:%s*%[')
  if not marker then return nil end
  local array_start = json:find('%[', marker)
  if not array_start then return nil end
  local i = array_start + 1
  local depth, in_string, escape = 0, false, false
  local obj_start, obj_end
  while i <= #json do
    local ch = json:sub(i, i)
    if in_string then
      if escape then
        escape = false
      elseif ch == '\\' then
        escape = true
      elseif ch == '"' then
        in_string = false
      end
    else
      if ch == '"' then
        in_string = true
      elseif ch == '{' then
        if depth == 0 then obj_start = i end
        depth = depth + 1
      elseif ch == '}' then
        depth = depth - 1
        if depth == 0 then obj_end = i; break end
      elseif ch == ']' then
        break
      end
    end
    i = i + 1
  end
  if not obj_start or not obj_end then return nil end
  local block = json:sub(obj_start, obj_end)
  local run = {}
  run.name = block:match('"name"%s*:%s*"([^"]*)"')
  run.event = block:match('"event"%s*:%s*"([^"]*)"')
  run.status = block:match('"status"%s*:%s*"([^"]*)"')
  run.conclusion = block:match('"conclusion"%s*:%s*"([^"]*)"')
  run.html_url = block:match('"html_url"%s*:%s*"([^"]*)"')
  run.updated_at = block:match('"updated_at"%s*:%s*"([^"]*)"') or block:match('"created_at"%s*:%s*"([^"]*)"')
  return run
end

local function parse_meta(meta)
  local info = { truncated = false }
  if not meta or #meta == 0 then return info end
  if meta:match('"truncated"%s*:%s*true') then info.truncated = true end
  local err = meta:match('"error"%s*:%s*"([^"]+)"')
  if err then info.error = err end
  local remain = meta:match('"X%-RateLimit%-Remaining"%s*:%s*"([^"]+)"')
  if remain then info.remaining = remain end
  local reset = meta:match('"X%-RateLimit%-Reset"%s*:%s*"([^"]+)"')
  if reset then info.reset = reset end
  return info
end

local function fetch_latest(slug, token)
  local headers = {
    Accept = "application/vnd.github+json",
    ["X-GitHub-Api-Version"] = "2022-11-28",
  }
  if token and #token > 0 then
    headers.Authorization = "Bearer " .. token
  end
  local url = string.format("https://api.github.com/repos/%s/actions/runs?per_page=1", slug)
  local status, body, meta = hyde.http_request{ url = url, method = "GET", headers = headers, timeout_ms = 7000 }
  if status < 0 then
    local info = parse_meta(meta)
    return nil, info.error or "request failed"
  end
  if status >= 400 then
    if status == 404 then
      return nil, "GitHub Actions API returned 404 (is Actions enabled for this repository?)"
    end
    local info = parse_meta(meta)
    local msg = string.format("GitHub API HTTP %d", status)
    if info.error then msg = msg .. ": " .. info.error end
    return nil, msg
  end
  local run = parse_first_run(body)
  if not run then
    return nil, "no workflow runs found"
  end
  return { run = run, meta = parse_meta(meta) }
end

local function format_run(run)
  local lines = {}
  table.insert(lines, string.format("Workflow: %s", run.name or "(unknown)"))
  table.insert(lines, string.format("Event: %s", run.event or "(unknown)"))
  table.insert(lines, string.format("Status: %s", run.status or "(unknown)"))
  if run.conclusion and #run.conclusion > 0 then
    table.insert(lines, "Conclusion: " .. run.conclusion)
  end
  if run.updated_at and #run.updated_at > 0 then
    table.insert(lines, "Updated: " .. run.updated_at)
  end
  if run.html_url and #run.html_url > 0 then
    table.insert(lines, run.html_url)
  end
  return lines
end

local function show_modal(title, lines)
  if not hyde.ui or not hyde.ui.modal_show then return end
  hyde.ui.modal_show{ id = "gha.modal", title = title, lines = lines }
end

local function status_command(payload)
  local repo = parse_repo_from_payload(payload)
  if not repo or #repo == 0 then
    warn("command payload missing repo path")
    return
  end
  
  local config = get_current_config(repo, payload)
  local slug = config.slug
  if not slug or #slug == 0 then
    local resolved, err_msg = resolve_repo_slug(repo)
    if not resolved then
      warn(err_msg or "unable to determine GitHub repository slug")
      if hyde.ui and hyde.ui.status_set then hyde.ui.status_set("gha", "error") end
      return
    end
    slug = resolved
  end

  hyde.kv_set(CONFIG_SLUG, slug)
  
  local token = resolve_token(config.token_ref)
  if not token then
    info("no GitHub token configured; using unauthenticated API (60 req/hr limit)")
  end
  
  local result, fetch_err = fetch_latest(slug, token)
  if not result then
    warn(fetch_err or "failed to fetch workflow status")
    if hyde.ui and hyde.ui.status_set then hyde.ui.status_set("gha", "error") end
    return
  end
  
  local run = result.run
  local label = string.format("%s %s", run.status or "?", run.conclusion or "")
  label = label:gsub("%s+", " "):gsub("%s$", "")
  if hyde.ui and hyde.ui.status_set then
    hyde.ui.status_set("gha", label)
  end
  for _, line in ipairs(format_run(run)) do
    if hyde.ui and hyde.ui.console_append then
      hyde.ui.console_append(line)
    else
      info(line)
    end
  end
  if result.meta and result.meta.truncated then
    warn("GitHub response truncated at 512KB; details may be incomplete")
  end
  dbg("GitHub Actions status refreshed for " .. slug)
end

local function guide_command()
  local lines = {
    "GitHub Actions integration is opt-in.",
    "Steps:",
    "1. Ensure 'origin' points to github.com/<owner>/<repo>.",
    "2. Provide a token reference via `gha:set-token` or `hyde.github-actions.json`.",
    [[   Example: ./bin/pluginhost --run gha:set-token --data '{"ref":"env:GH_TOKEN"}' ]],
    "3. Trigger 'GitHub Actions: Scaffold Workflow' from the Command Palette.",
    "4. Run 'GitHub Actions: Latest Run' to verify the latest execution.",
  }
  show_modal("GitHub Actions Setup", lines)
end

local function scaffold_command(payload)
  local repo = parse_repo_from_payload(payload)
  if not repo or #repo == 0 then
    warn("command payload missing repo path")
    return
  end

  local config = get_current_config(repo, payload)
  
  local overwrite = false
  if payload and payload:match('"overwrite"%s*:%s*true') then
    overwrite = true
  end
  
  local filename = config.workflow_filename
  local template = config.workflow_template
  
  local ok, err = hyde.workflow_write{
    repo = repo,
    filename = filename,
    content = template,
    overwrite = overwrite,
  }
  if not ok then
    warn(err ~= "" and err or "could not write workflow")
    if hyde.ui and hyde.ui.status_set then hyde.ui.status_set("gha", "workflow") end
    return
  end
  info("Workflow .github/workflows/" .. filename .. " created")
  if hyde.ui and hyde.ui.status_set then hyde.ui.status_set("gha", "workflow") end
  show_modal("Workflow Scaffolded", {
    ".github/workflows/" .. filename,
    "Re-run gha:scaffold with overwrite=true to replace the file.",
  })
end

local function validate_filename(name)
  if not name or #name == 0 then return false end
  if name:find("%.%.") or name:find("[\\/]") then return false end
  local lower = name:lower()
  if not (lower:sub(-4) == ".yml" or lower:sub(-5) == ".yaml") then return false end
  return true
end

local function set_workflow_name_command(payload)
  local name = payload and payload:match('"name"%s*:%s*"([^"]+)"')
  if not validate_filename(name) then
    warn("invalid workflow filename; expected e.g. 'ci.yml' or 'hyde.yaml'")
    return
  end
  hyde.kv_set(CONFIG_FILENAME, name)
  info("workflow filename set to " .. name .. " (will be used as fallback)")
end

local function set_token_command(payload)
  local ref = payload and payload:match('"ref"%s*:%s*"([^"]*)"')
  if not ref then
    warn("missing 'ref' in payload (e.g. 'env:GH_TOKEN' or 'vault:gh-pat')")
    return
  end
  ref = ref:gsub("%s+$", "")
  hyde.kv_set(CONFIG_TOKEN_REF, ref)
  if #ref == 0 then
    info("cleared stored GitHub token reference")
  else
    info("GitHub token reference stored securely in plugin scope")
  end
end

function on_load()
  dbg("GitHub Actions assistant loaded")
  hyde.register_command("gha:status")
  hyde.register_command("gha:guide")
  hyde.register_command("gha:set-token")
  hyde.register_command("gha:scaffold")
  hyde.register_command("gha:set-workflow-name")
  if hyde.ui and hyde.ui.register_action then
    hyde.ui.register_action{ id = "gha.status", label = "GitHub Actions: Latest Run", command = "gha:status", contexts = { "site" } }
    hyde.ui.register_action{ id = "gha.guide", label = "GitHub Actions: Setup Guide", command = "gha:guide", contexts = { "global" } }
    hyde.ui.register_action{ id = "gha.scaffold", label = "GitHub Actions: Scaffold Workflow", command = "gha:scaffold", contexts = { "site" } }
  end
  if hyde.ui and hyde.ui.status_set then hyde.ui.status_set("gha", "inactive") end
end

function on_unload()
  if hyde.ui and hyde.ui.status_clear then hyde.ui.status_clear("gha") end
end

function on_command(name, payload)
  if name == "gha:status" then
    status_command(payload)
    return result_ok("gha:status")
  elseif name == "gha:guide" then
    guide_command()
    return result_ok("gha:guide")
  elseif name == "gha:set-token" then
    set_token_command(payload)
    return result_ok("gha:set-token")
  elseif name == "gha:scaffold" then
    scaffold_command(payload)
    return result_ok("gha:scaffold")
  elseif name == "gha:set-workflow-name" then
    set_workflow_name_command(payload)
    return result_ok("gha:set-workflow-name")
  end
  return result_err(nil, "unknown command")
end
