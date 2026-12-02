-- shared setup for the live tests: honour MVS_HOST/MVS_PORT/MVS_HTTP from the
-- environment, so the same suite runs against TK4- (3270/8038) and TK5 (3271/8039).
local M = {}

function M.setup(extra)
  local mvs = require("mvs3270")
  local opts = {
    user = os.getenv("MVS_USER") or "HERC01",
    pass = os.getenv("MVS_PASS"),
    host = os.getenv("MVS_HOST") or "192.168.1.142",
    port = tonumber(os.getenv("MVS_PORT") or "3270"),
    http = tonumber(os.getenv("MVS_HTTP") or "8038"),
    http_check = os.getenv("MVS_HTTP_CHECK") or "auto",
  }
  for k, v in pairs(extra or {}) do opts[k] = v end
  mvs.setup(opts)
  return mvs
end

return M
