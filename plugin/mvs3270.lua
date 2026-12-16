-- Command surface. Works with or without setup(); setup() only overrides defaults.
local function m() return require("mvs3270") end

-- Run setup() with defaults only when the user (or a test) has not done it already:
-- config.cli is never a key, so testing it re-ran setup({}) on every command and threw
-- away a programmatic configuration (host/port and everything else went back to default).
local function ensure_setup()
  if not m()._set_up then m().setup({}) end
  return m()
end

vim.api.nvim_create_user_command("MvsConfig", function()
  ensure_setup().show_config()
end, { desc = "Show the effective mvs3270 configuration and project file" })

vim.api.nvim_create_user_command("MvsReload", function()
  local m = ensure_setup()
  m.reload_project()
  m.sync_cli()
  m.notify(("reloaded %s"):format(m.project.path or "(no project file)"))
end, { desc = "Re-read .mvs3270 and reconnect settings" })

vim.api.nvim_create_user_command("MvsHealth", function()
  ensure_setup().health(function(res, err)
    if not res then return m().notify("health: " .. tostring(err), vim.log.levels.ERROR) end
    m().notify(("%s@%s:%s model %s: %s (%dms) [plugin %s]"):format(
      res.user, res.host, res.port, res.model, res.status, res.ms, m().version))
  end)
end, { desc = "Check the MVS connection/logon" })

vim.api.nvim_create_user_command("MvsList", function(opts)
  ensure_setup().pick_and_edit(opts.args ~= "" and opts.args or nil)
end, { nargs = "?", desc = "Browse datasets -> members -> open in a buffer" })

vim.api.nvim_create_user_command("MvsEdit", function(opts)
  ensure_setup().open_member(opts.args)
end, { nargs = 1, desc = "Open DS(MEMBER) in a buffer" })

vim.api.nvim_create_user_command("MvsWrite", function(opts)
  ensure_setup().write_buffer(0, opts.bang)
end, { bang = true, desc = "Write the current member buffer back to MVS (:MvsWrite! forces)" })

vim.api.nvim_create_user_command("MvsDiff", function()
  ensure_setup().diff_buffer(0)
end, { desc = "Diff the buffer against the host copy" })

vim.api.nvim_create_user_command("MvsMessages", function()
  ensure_setup().messages()
end, { desc = "Show diagnostics of the last operation + host console messages" })

vim.api.nvim_create_user_command("MvsInfo", function(opts)
  ensure_setup().info(opts.args, function(res, err)
    if not res then return m().notify("info: " .. tostring(err), vim.log.levels.ERROR) end
    m().notify(("%s RECFM=%s LRECL=%s BLKSIZE=%s DSORG=%s VOL=%s"):format(
      res.name, res.recfm, res.lrecl, res.blksize, res.dsorg, res.volser))
  end)
end, { nargs = 1, desc = "Show DCB attributes of a dataset" })

vim.api.nvim_create_user_command("MvsDelete", function(opts)
  ensure_setup().delete(opts.args, function(res, err)
    if not res then return m().notify("delete: " .. tostring(err), vim.log.levels.ERROR) end
    m().notify("deleted " .. (res.deleted or opts.args))
  end)
end, { nargs = 1, desc = "Delete a member" })

vim.api.nvim_create_user_command("MvsTso", function(opts)
  ensure_setup().tso(opts.args, function(out, err)
    if not out then return m().notify("tso: " .. tostring(err), vim.log.levels.ERROR) end
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, vim.split(out, "\n", { plain = true }))
    vim.bo[b].filetype = "mvsout"
    vim.api.nvim_open_win(b, true, { split = "botright", height = 12, style = "minimal" })
  end)
end, { nargs = 1, desc = "Run a TSO command (paged output in a scratch window)" })

vim.api.nvim_create_user_command("MvsSubmit", function(opts)
  local file = opts.args ~= "" and opts.args or vim.api.nvim_buf_get_name(0)
  ensure_setup().submit(file, function(out, err)
    if err then return m().notify("submit: " .. tostring(err), vim.log.levels.ERROR) end
    m().notify((out or "submitted"):gsub("%s+$", ""))
  end)
end, { nargs = "?", desc = "Submit a JCL deck via the card reader (3505)" })

vim.api.nvim_create_user_command("MvsConsole", function(opts)
  ensure_setup().console(opts.args, function(out, err)
    if err then return m().notify("console: " .. tostring(err), vim.log.levels.ERROR) end
    m().notify((out or ""):gsub("%s+$", ""))
  end)
end, { nargs = 1, desc = "MVS console command via the Hercules HTTP console" })

vim.api.nvim_create_user_command("MvsExport", function(opts)
  ensure_setup().export_flow(opts.args)
end, { nargs = "?", desc = "Pick datasets/members under a mask and download them to the mirror" })

vim.api.nvim_create_user_command("MvsStatus", function()
  ensure_setup().status_flow({})
end, { desc = "Show which mirrored files are modified/new/missing" })

vim.api.nvim_create_user_command("MvsSync", function(opts)
  ensure_setup().sync_flow({ force = opts.bang })
end, { bang = true, desc = "Pick changed files and push them back (:MvsSync! forces conflicts)" })

vim.api.nvim_create_user_command("MvsPush", function(opts)
  ensure_setup().push_buffer(0, { force = opts.bang })
end, { bang = true, desc = "Save this buffer and push it to MVS (:MvsPush! forces a changed host copy)" })

vim.api.nvim_create_user_command("MvsPut", function(opts)
  local path = opts.args ~= "" and opts.args or vim.api.nvim_buf_get_name(0)
  if path == "" then
    return m().notify("no file in this buffer - give a path: :MvsPut <file>", vim.log.levels.ERROR)
  end
  ensure_setup().put_file(vim.fs.normalize(vim.fn.fnamemodify(path, ":p")), { force = opts.bang })
end, { nargs = "?", bang = true, complete = "file",
       desc = "Push one mirrored file back to MVS (:MvsPut! ignores a conflict)" })

vim.api.nvim_create_user_command("MvsForget", function(opts)
  ensure_setup().forget_flow(opts.args)
end, { nargs = "?", complete = "file",
       desc = "Drop a file/dataset from the mirror (local only, not deleted on MVS)" })

vim.api.nvim_create_user_command("MvsStage", function()
  ensure_setup()
  require("mvs3270.stage").open()
end, { desc = "Stage panel: the plan for the mirror folder (local, 'r' checks the host, <CR> uploads)" })

vim.api.nvim_create_user_command("MvsBackup", function(opts)
  ensure_setup()
  local pre = {}
  for name in (opts.args or ""):gmatch("%S+") do table.insert(pre, name:upper()) end
  require("mvs3270.backup").open(#pre > 0 and pre or nil)
end, { nargs = "*", desc = "Backup panel: host-side copies of whole datasets (IEBCOPY/IEBGENER), 'l' for the history" })

vim.api.nvim_create_user_command("MvsRestore", function(opts)
  local args = vim.split(vim.trim(opts.args or ""), "%s+")
  local ds, from = (args[1] or ""):upper(), (args[2] or ""):upper()
  if ds == "" then
    return require("mvs3270").notify("usage: :MvsRestore <ds> [<backup>]", vim.log.levels.ERROR)
  end
  ensure_setup()
  local m = require("mvs3270")
  local what = from ~= "" and from or ("the newest backup of " .. ds)
  if vim.fn.confirm(("Restore %s over %s?\nThe current contents of %s are replaced."):format(what, ds, ds),
      "&Yes\n&No", 2) ~= 1 then return end
  m.with_task(("restore %s"):format(ds), function(done)
    m.restore(ds, { from = from ~= "" and from or nil, replace = true }, function(res, err, code)
      if not res then
        done(("restore failed: %s"):format(err or code), false)
        return m.notify(("restore failed: %s"):format(err or code), vim.log.levels.ERROR)
      end
      local ok = res.ok ~= false
      done(("restored %s from %s"):format(res.name or ds, res.from or what), ok)
      m.notify(("restored %s from %s%s"):format(res.name or ds, res.from or what,
        res.job and (" (job " .. res.job .. ")") or ""), ok and vim.log.levels.INFO or vim.log.levels.ERROR)
    end)
  end)
end, { nargs = "+", desc = "Restore a backup over a dataset (:MvsRestore <ds> [<backup>])" })

vim.api.nvim_create_user_command("MvsHealthCheck", function()
  ensure_setup().healthcheck_flow(false)
end, { desc = "Prove the setup: config, session, transfers, backup (scratch datasets under USER.MVSCHK)" })

vim.api.nvim_create_user_command("MvsHealthCheckVerbose", function()
  ensure_setup().healthcheck_flow(true)
end, { desc = "Health check, full tier: adds mirror round trip, conflict guard, VSAM, restore" })

vim.api.nvim_create_user_command("MvsTasks", function()
  ensure_setup()
  require("mvs3270.tasks").open()
end, { desc = "Task log: what is running and at which stage" })
