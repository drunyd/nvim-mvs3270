-- Headless test: mirrored files get a useful filetype (dataset qualifier, then content).
local mvs = require("mvs3270")

local tmp = vim.fn.tempname() .. "-ft"
vim.fn.mkdir(tmp .. "/mvs/HERC01.PRACTICE.JCL", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.TEST.COBOL", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.TEST.ASM", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.TEST.REXX", "p")
vim.fn.mkdir(tmp .. "/mvs/HERC01.MYSTERY.STUFF", "p")
vim.fn.mkdir(tmp .. "/outside", "p")
vim.fn.writefile({ "//HELLO   JOB (ACCT),'X',CLASS=A", "//S1 EXEC PGM=IEFBR14" },
  tmp .. "/mvs/HERC01.PRACTICE.JCL/FIRST")
vim.fn.writefile({ "       IDENTIFICATION DIVISION.", "       PROGRAM-ID. X." },
  tmp .. "/mvs/HERC01.TEST.COBOL/MAIN")
vim.fn.writefile({ "MAIN     CSECT", "         USING *,15" }, tmp .. "/mvs/HERC01.TEST.ASM/MAIN")
vim.fn.writefile({ "/* REXX */", "say 'hi'" }, tmp .. "/mvs/HERC01.TEST.REXX/RUN")
-- a dataset qualifier nobody knows: the content has to decide
vim.fn.writefile({ "//ANY     JOB (ACCT),'X',CLASS=A" }, tmp .. "/mvs/HERC01.MYSTERY.STUFF/JOB1")
vim.fn.writefile({ "plain text" }, tmp .. "/mvs/HERC01.MYSTERY.STUFF/NOTES")
vim.fn.writefile({ "//X JOB" }, tmp .. "/outside/LOOKS.LIKE.JCL")
-- a real mirror has a manifest; it is the marker used to recognise mirror files
vim.fn.writefile({ '{"version": 1, "datasets": [], "files": [], "skipped": [], "ignored": []}' },
  tmp .. "/mvs/.mvs-mirror.json")
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

mvs.setup({ pass = "x", mirror_root = "mvs" })

local function ft_of(path)
  vim.cmd("edit " .. vim.fn.fnameescape(tmp .. "/" .. path))
  local buf, ft = vim.api.nvim_get_current_buf(), vim.bo.filetype
  vim.cmd("enew!")
  -- wipe the edited buffer, not the fresh one: otherwise the next :edit reuses it and
  -- the filetype set by a previous setup() would leak into the next check
  vim.cmd("silent! bwipeout! " .. buf)
  return ft
end

local function check(label, got, want)
  print(("%-34s %-10s %s"):format(label, got == "" and "(none)" or got,
    got == want and "ok" or ("FAIL want " .. want)))
end

check("JCL member",                    ft_of("mvs/HERC01.PRACTICE.JCL/FIRST"), "jcl")
check("COBOL member",                  ft_of("mvs/HERC01.TEST.COBOL/MAIN"), "cobol")
check("ASM member",                    ft_of("mvs/HERC01.TEST.ASM/MAIN"), "asm")
check("REXX member",                   ft_of("mvs/HERC01.TEST.REXX/RUN"), "rexx")
check("unknown qualifier + JCL body",  ft_of("mvs/HERC01.MYSTERY.STUFF/JOB1"), "jcl")
check("unknown qualifier + text body", ft_of("mvs/HERC01.MYSTERY.STUFF/NOTES"), "")
check("outside the mirror untouched",  ft_of("outside/LOOKS.LIKE.JCL"), "")

-- the ambiguity case: a qualifier the table knows beats the content (CNTL -> jcl)
vim.fn.mkdir(tmp .. "/mvs/HERC01.MYSTERY.CNTL", "p")
vim.fn.writefile({ "just some text" }, tmp .. "/mvs/HERC01.MYSTERY.CNTL/NOTES")
check("known qualifier beats content",  ft_of("mvs/HERC01.MYSTERY.CNTL/NOTES"), "jcl")

-- user map wins over the built-in table
mvs.setup({ pass = "x", mirror_root = "mvs", filetypes = { cntl = "jcl" } })
check("user map: cntl -> jcl",         ft_of("mvs/HERC01.MYSTERY.CNTL/NOTES"), "jcl")

-- and it can be switched off
mvs.setup({ pass = "x", mirror_root = "mvs", filetype_detect = false })
check("filetype_detect = false",       ft_of("mvs/HERC01.PRACTICE.JCL/FIRST"), "")
print("autocmds left:", #vim.api.nvim_get_autocmds({ group = "mvs3270_filetype" }))
print("filetype test done")
