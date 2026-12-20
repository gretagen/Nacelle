-- plugins.lua: resolve which generators nacelle enables.
--
-- Which generators run is decided by an enable list per category:
--
--   system -> /etc/nacelle/enabled_system_generators.lua
--            variable: local enabled_system_generators = { ... }
--   house  -> /etc/nacelle/houses/enabled_house_generators.lua
--            variable: local enabled_house_generators = { ... }
--
-- Each category owns its own file *and* its own variable name, so the two
-- lists stay separated and each file reads back under its own name. Older
-- spellings are still read (legacy_files below, and the generic
-- `enabled_generators` variable), because a file that exists under an old
-- name and is silently ignored would make the sync fall back to the built-in
-- defaults, which means uninstalling constructs nobody asked to remove.
--
-- Both files are user-edited, never owned by a construct, so a declaration
-- update can never clobber them. sync.lua and house_sync.lua own no list of
-- their own anymore: they just ask this module "who's enabled?" and iterate
-- whatever comes back.
--
--   file missing: the category's built-in default list (fresh installs,
--                  package tests)
--   file present: replaces the default entirely: add a generator name to
--                  enable it, remove one to disable it
--   file broken: hard error naming the file (never sync with a half-read
--                  list)
--
-- Every generator is in the same position: the defaults are only the list a
-- missing file falls back to, so anything in them (hostname included) can be
-- disabled once the file exists. nacelle enable-generator/disable-generator
-- edit the file; this module stays the one place that reads it.
--
-- Categories are exact words: system or house, no aliases (registry.lua has
-- its own alias table for register/load; this one does not borrow it).
--
-- Order in the return list is respected by the loader (collection is stable),
-- so a file can also order generators where that matters, on the system
-- side subspaces must run before subspaces_packages/merged_packages.

local plugins = {}

-- Install prefix, hoisted to module level because each category's
-- generators_dir is resolved against it (NACELLE_LIB points the CLI at
-- another tree, so a working copy can be tested without repacking).
local LIB = os.getenv("NACELLE_LIB")
if not LIB or LIB == "" then LIB = "/usr/lib/nacelle" end

local CATEGORIES = {
  system = {
    enabled_file   = "/etc/nacelle/enabled_system_generators.lua",
    list_var       = "enabled_system_generators",
    -- Older names still read when the current one is absent (see
    -- enabled_source). Keep the rootfs copy in step with the current name:
    -- etc/haliade/enabled_system_generators.lua.
    legacy_files   = { "/etc/nacelle/enabled_modules.lua" },
    generators_dir = LIB .. "/generators",
    -- Built-in default, used when no enable file exists at all.
    -- Only names whose files ship with nacelle itself: plugin generators
    -- (flatpak, pip, ...) and deleted generators (network, edit,
    -- merged_packages) must not be handed out here, or a fresh install
    -- would try to load files that do not exist.
    defaults = {
      "hostname", "timezone", "locale", "hwclock", "keymap",
      "console_font", "env", "boot", "init", "constructs", "constructs-isolated",
      "subspaces", "subspaces_packages",
      "users", "fstab",
      "rc-services", "runit-services", "dinit-services", "sysmd-services",
      "modules",
      "ssh",
    },
    -- Name pairs that must stay in this order in the enable file.
    order_checks = {
      { "subspaces", "subspaces_packages" },
      { "subspaces", "merged_packages" },
    },
  },

  house = {
    enabled_file   = "/etc/nacelle/houses/enabled_house_generators.lua",
    list_var       = "enabled_house_generators",
    legacy_files   = { "/etc/nacelle/houses/enabled_house_modules.lua" },
    generators_dir = LIB .. "/house-handlers/house_generators",
    -- Built-in default, used when no enable file exists at all; keep in sync
    -- with the file shipped in the rootfs
    -- (etc/haliade/enabled_house_generators.lua); house_sync.lua no longer
    -- carries a list of its own.
    defaults = { "edit", "script", "media", "command" },
    order_checks = {},
  },
}

local function canonical_category(cat)
  if type(cat) ~= "string" then return nil end
  if CATEGORIES[cat] then return cat end
  return nil
end

-- What callers hand to enabled_generators/enabled_source:
--   nil: the system category (compat with the pre-category
--                      signature, used by sync.lua and package tests)
--   "system"/"house": that category and its enable file
--   a path: an explicit file ("/..." or "*.lua"), for tests that
--                      point at their own enable list
-- Anything else is an error naming the two valid categories.
local function resolve_ref(ref)
  if ref == nil then return "system" end
  local cat = canonical_category(ref)
  if cat then return cat end
  if type(ref) == "string" and (ref:find("/", 1, true) or ref:match("%.lua$")) then
    return nil, ref
  end
  error("unknown category '" .. tostring(ref) .. "' (expected system or house)", 0)
end

-- Load the enable file at `path`. The list should live in `list_var` (the
-- category's own variable name). Accepted forms:
--   local <list_var> = { ... }             (canonical, no return needed)
--   local enabled_generators = { ... }     (pre-rename file, hand copies)
--   return { ... }                         (already-returning file)
-- A missing file yields nil; the caller falls back to the category's legacy
-- names, then to its built-in defaults. Any other failure (syntax error,
-- runtime error, wrong shape) is a hard error that names the file, so a
-- corrupt enable list can never silently produce a partial sync.
--
-- Compilation order matters for correctness, not just speed: the appended
-- returns are tried before running the file as-is, so a `local <list_var>`
-- file is read back from its own scope. A file that already ends in a
-- top-level return makes every appended form a syntax error ("return" must
-- be the last statement), so it falls back to running the file as-is; and
-- each file therefore runs at most once per form that compiles, never twice
-- in the same attempt.
local function load_enabled_file(path, list_var)
  list_var = list_var or "enabled_generators"
  local f = io.open(path, "r")
  if not f then return nil end
  local src = f:read("*a")
  f:close()

  local attempts = {
    { src .. "\nreturn " .. list_var, " (+return " .. list_var .. ")" },
  }
  if list_var ~= "enabled_generators" then
    attempts[#attempts + 1] =
      { src .. "\nreturn enabled_generators", " (+return enabled_generators)" }
  end
  attempts[#attempts + 1] = { src, "" }

  local syntax_err, got_type
  for _, a in ipairs(attempts) do
    local chunk, cerr = load(a[1], "@" .. path .. a[2])
    if not chunk then
      syntax_err = cerr
    else
      syntax_err = nil
      local ok, res = pcall(chunk)
      if not ok then
        error("plugin enable file " .. path .. ":\n" .. tostring(res), 0)
      end
      if type(res) == "table" then return res end
      got_type = type(res)
    end
  end

  if syntax_err then
    error("plugin enable file " .. path .. ": " .. tostring(syntax_err), 0)
  end
  error("plugin enable file " .. path ..
    " must define local " .. list_var .. " = { ... } or return the list, got "
    .. tostring(got_type), 0)
end

-- A fresh copy of a category's built-in list, so callers can reshape it
-- without touching CATEGORIES. Defaults to the system category.
function plugins.defaults(category)
  local cat = canonical_category(category or "system")
  if not cat then
    error("unknown category '" .. tostring(category) .. "' (expected system or house)", 0)
  end
  local out = {}
  for _, name in ipairs(CATEGORIES[cat].defaults) do
    out[#out + 1] = name
  end
  return out
end

-- A name listed twice would run its planner twice (every change planned
-- twice), so the first occurrence wins, and the file it came from says so.
local function dedupe(list, path)
  local seen, out, dups = {}, {}, {}
  for _, name in ipairs(list) do
    if seen[name] then
      dups[#dups + 1] = name
    else
      seen[name] = true
      out[#out + 1] = name
    end
  end
  if #dups > 0 then
    io.stderr:write("warning: " .. path .. " lists " .. #dups
      .. " duplicate generator(s) ('" .. table.concat(dups, "', '")
      .. "'): only the first occurrence runs\n")
  end
  return out
end

-- Same as enabled_generators, but also reports where the list came from:
-- the second return is the file that was actually read (current name or a
-- legacy one), or nil when the category's built-in default list is in use
-- (fresh installs, package tests).
function plugins.enabled_source(ref)
  local cat, path = resolve_ref(ref)
  if path then
    -- explicit file (package tests): the generic variable name is the only
    -- thing assumed about it
    local list = load_enabled_file(path, "enabled_generators")
    if list == nil then return plugins.defaults("system"), nil end
    return dedupe(list, path), path
  end

  local cfg = CATEGORIES[cat]
  local list = load_enabled_file(cfg.enabled_file, cfg.list_var)
  if list then return dedupe(list, cfg.enabled_file), cfg.enabled_file end

  -- Current name absent: an older spelling of the same file still counts,
  -- and it is announced: a file silently ignored here would make the sync
  -- fall back to the built-in defaults and start removing constructs.
  for _, legacy in ipairs(cfg.legacy_files) do
    local l = load_enabled_file(legacy, cfg.list_var)
    if l then
      io.stderr:write("note: reading legacy enable file " .. legacy
        .. "; rename it to " .. cfg.enabled_file .. "\n")
      return dedupe(l, legacy), legacy
    end
  end

  return plugins.defaults(cat), nil
end

-- Return the list of enabled generators for a sync run. The optional
-- argument is a category ("system", "house") or an explicit enable file
-- path (used by package tests); nil means the system category.
function plugins.enabled_generators(ref)
  local list = plugins.enabled_source(ref)
  return list
end

-- True when the category's generators dir ships `name`. The only gate for
-- enable-generator and for the display filter: a name with no file is not
-- a generator this machine can run.
function plugins.resolves(cat, name)
  cat = canonical_category(cat)
  if not cat then return false end
  local f = io.open(CATEGORIES[cat].generators_dir .. "/" .. name .. ".lua", "r")
  if f then f:close() return true end
  return false
end

-- A category's order_checks describe names that must stay in this order
-- in its enable file, so warn when an edit strands one after the other.
function plugins.warn_order(cat, list)
  cat = canonical_category(cat)
  if not cat then return end
  local checks = CATEGORIES[cat].order_checks
  if #checks == 0 then return end
  local pos = {}
  for i, n in ipairs(list) do pos[n] = i end
  for _, c in ipairs(checks) do
    local first, later = c[1], c[2]
    if pos[first] and pos[later] and pos[first] > pos[later] then
      io.stderr:write("warning: order: '" .. first .. "' runs after '" .. later
        .. "' in " .. CATEGORIES[cat].enabled_file .. ": move it up ("
        .. first .. " must run first)\n")
    end
  end
end

-- Rewrite the category's enable file in canonical form (its own variable
-- name, its own path). One .bak copy of whatever is there now is kept
-- alongside, so a bad edit is never the only copy. When the current name
-- did not exist yet, the list just written came from a legacy path, which
-- is removed so only one file is ever read.
-- Returns true, or nil plus an error message (never exits: both the CLI
-- and sync.lua call this and decide how to die themselves).
function plugins.write_enabled(cat, list)
  local requested = cat
  cat = canonical_category(cat)
  if not cat then return nil, "unknown category '" .. tostring(requested) .. "'" end
  local cfg = CATEGORIES[cat]
  local lines = {
    "-- Generators a " .. cat .. " sync runs. Add a name to enable it, remove one to disable it.",
  }
  if #cfg.order_checks > 0 then
    lines[#lines + 1] = "-- Order is respected: subspaces must run before subspaces_packages and"
    lines[#lines + 1] = "-- merged_packages."
  end
  lines[#lines + 1] = "local " .. cfg.list_var .. " = {"
  for _, name in ipairs(list) do
    lines[#lines + 1] = '  "' .. name .. '",'
  end
  lines[#lines + 1] = "}"
  lines[#lines + 1] = "return " .. cfg.list_var
  local content = table.concat(lines, "\n") .. "\n"

  local had_current = io.open(cfg.enabled_file, "r")
  if had_current then
    local prev = had_current:read("*a")
    had_current:close()
    local bak = io.open(cfg.enabled_file .. ".bak", "w")
    if bak then
      bak:write(prev)
      bak:close()
    end
  end

  local dir = cfg.enabled_file:match("^(.*/)")
  if dir then os.execute("mkdir -p '" .. dir .. "'") end
  local out, err = io.open(cfg.enabled_file, "w")
  if not out then
    return nil, "cannot write " .. cfg.enabled_file .. ": " .. tostring(err)
  end
  out:write(content)
  out:close()

  if not had_current then
    for _, legacy in ipairs(cfg.legacy_files) do
      local lf = io.open(legacy, "r")
      if lf then
        lf:close()
        if os.remove(legacy) then
          print("Migrated " .. legacy .. " to " .. cfg.enabled_file .. ".")
        else
          io.stderr:write("warning: could not remove legacy " .. legacy
            .. ": " .. cfg.enabled_file .. " now wins, remove it by hand\n")
        end
      end
    end
  end
  return true
end

-- Drop names whose generator file is gone from the category's enable file.
-- A removed plugin then never reaches the require loop (no load error every
-- sync), disappears from see-enabled, and cannot be disabled by name
-- anymore; reinstalling the plugin drops the file back into generators/ and
-- the name shows up under "not enabled" again. Returns the removed names,
-- or an empty list when nothing changed (and nil plus an error when the
-- rewrite fails). Defaults in use (no enable file yet) are left alone:
-- they only ever name files that ship with nacelle itself.
function plugins.prune_missing(cat)
  local requested = cat or "system"
  cat = canonical_category(requested)
  if not cat then return nil, "unknown category '" .. tostring(requested) .. "'" end
  local list, src = plugins.enabled_source(cat)
  if not src then return {} end
  local keep, removed = {}, {}
  for _, name in ipairs(list) do
    if plugins.resolves(cat, name) then
      keep[#keep + 1] = name
    else
      removed[#removed + 1] = name
    end
  end
  if #removed == 0 then return {} end
  local ok, err = plugins.write_enabled(cat, keep)
  if not ok then return nil, err end
  return removed
end

-- CLI entry point, reached only when nacelle execs this file directly:
--   lua plugins.lua see-enabled           <category>
--   lua plugins.lua enable-generator      <category> <name>
--   lua plugins.lua disable-generator     <category> <name>
if arg and arg[0] and arg[0]:match("plugins%.lua$") then

  local function fail(fmt, ...)
    io.stderr:write("error: " .. string.format(fmt, ...) .. "\n")
    os.exit(1)
  end

  local function valid_name(name)
    return type(name) == "string" and name:match("^[%w][%w._-]*$") ~= nil
  end

  local function ctl(action, cat, raw)
    local name = raw
    if type(name) == "string" then
      name = name:gsub("^%s+", ""):gsub("%s+$", ""):gsub("%.lua$", "")
    end
    if not name or name == "" then
      fail("usage: nacelle %s {system|house} <generator name>", action)
    end
    if not valid_name(name) then
      fail("invalid generator name '%s': use letters, digits, '.', '_', '-', "
        .. "starting with a letter or digit", name)
    end

    local list = plugins.enabled_source(cat)

    if action == "enable-generator" then
      for _, n in ipairs(list) do
        if n == name then
          print("'" .. name .. "' is already enabled.")
          os.exit(0)
        end
      end
      -- A name with no file is not a generator this machine can run: refuse
      -- instead of writing it into the list, where it would sit as a load
      -- error (or be pruned away) on every sync.
      if not plugins.resolves(cat, name) then
        fail("generator '%s' not found in %s; install the construct shipping it first",
          name, CATEGORIES[cat].generators_dir)
      end
      list[#list + 1] = name
      plugins.warn_order(cat, list)
      local ok, err = plugins.write_enabled(cat, list)
      if not ok then fail("%s", err) end
      print("Enabled '" .. name .. "' (" .. #list .. " " .. cat .. " generators).")
    else
      local idx
      for i, n in ipairs(list) do
        if n == name then
          idx = i
          break
        end
      end
      if not idx then
        fail("'%s' is not an enabled %s generator", name, cat)
      end
      table.remove(list, idx)
      plugins.warn_order(cat, list)
      local ok, err = plugins.write_enabled(cat, list)
      if not ok then fail("%s", err) end
      print("Disabled '" .. name .. "' (" .. #list .. " " .. cat .. " generators).")
    end
  end

  local function print_enabled(cat)
    local cfg = CATEGORIES[cat]
    local list, src = plugins.enabled_source(cat)

    -- Names with no file on disk are not shown: they are not generators
    -- this machine can run. sync prunes them from the enable file; until
    -- then they are simply absent from this list, same as a name nobody
    -- ever enabled.
    local on, visible = {}, {}
    for _, name in ipairs(list) do
      on[name] = true
      if plugins.resolves(cat, name) then
        visible[#visible + 1] = name
      end
    end

    if src then
      print("enabled generators (" .. cat .. "): " .. src .. " (" .. #visible .. ")")
    else
      print("enabled generators (" .. cat .. "): built-in default list (" .. #visible .. ")")
    end
    print()

    for i, name in ipairs(visible) do
      print(string.format("%3d  %-24s enabled", i, name))
    end

    -- Everything known but not enabled: default names dropped from the list,
    -- plus generator files on disk nobody enabled (typically a plugin construct
    -- that ships its generator but leaves the choice to this list).
    local off = {}
    for _, name in ipairs(cfg.defaults) do
      if not on[name] then off[name] = true end
    end
    local p = io.popen("ls -1 '" .. cfg.generators_dir .. "' 2>/dev/null")
    if p then
      for line in p:lines() do
        local name = line:match("^(.+)%.lua$")
        if name and not on[name] then off[name] = true end
      end
      p:close()
    end

    local names = {}
    for name in pairs(off) do names[#names + 1] = name end
    table.sort(names)
    if #names > 0 then
      print()
      print("not enabled:")
      print("  " .. table.concat(names, "  "))
    end

    os.exit(0)
  end

  local action = arg[1]
  if action ~= "see-enabled" and action ~= "enable-generator"
    and action ~= "disable-generator" then
    fail("unknown plugins action '%s' (expected see-enabled, "
      .. "enable-generator or disable-generator)", tostring(action))
  end

  -- Every action is category-first; the words are exact (system, house).
  local cat = canonical_category(arg[2])
  if not cat then
    if not arg[2] then
      fail("%s needs a category: nacelle %s {system|house}%s", action, action,
        action == "see-enabled" and "" or " <generator name>")
    end
    if action == "see-enabled" then
      fail("unknown category '%s' (expected system or house)", arg[2])
    end
    fail("unknown category '%s' (expected system or house)\n"
      .. "usage: nacelle %s {system|house} <generator name>", arg[2], action)
  end

  if action == "see-enabled" then
    print_enabled(cat)
  else
    ctl(action, cat, arg[3])
  end
end

return plugins
