-- Install lazy.nvim and LazyVim at their versions in lazy-lock.json. If lazy.nvim
-- installed LazyVim itself, it would drop every other plugin from that file and
-- then install their newest versions.
local root = vim.fn.stdpath("data") .. "/lazy/"
local lock = vim.json.decode(table.concat(vim.fn.readfile(vim.fn.stdpath("config") .. "/lazy-lock.json"), "\n"))
for name, repo in pairs({ ["lazy.nvim"] = "folke/lazy.nvim", LazyVim = "LazyVim/LazyVim" }) do
  local path = root .. name
  if not (vim.uv or vim.loop).fs_stat(path) then
    local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "https://github.com/" .. repo .. ".git", path })
    if vim.v.shell_error == 0 then
      out = vim.fn.system({ "git", "-C", path, "checkout", "--quiet", lock[name].commit })
    end
    if vim.v.shell_error ~= 0 then
      vim.api.nvim_echo({
        { "Failed to install " .. name .. ":\n", "ErrorMsg" },
        { out, "WarningMsg" },
        { "\nPress any key to exit..." },
      }, true, {})
      vim.fn.getchar()
      os.exit(1)
    end
  end
end
vim.opt.rtp:prepend(root .. "lazy.nvim")

-- LazyVim writes to this file when its news changes. In this folder, which links
-- to the supernova checkout, that would look like a change of yours, and
-- supernova update leaves a checkout with changes alone.
vim.g.lazyvim_json = vim.fn.stdpath("state") .. "/lazyvim.json"

require("lazy").setup({
  spec = {
    -- add LazyVim and import its plugins
    { "LazyVim/LazyVim", import = "lazyvim.plugins" },
    { "folke/tokyonight.nvim", opts = { style = "night" } },
    -- Load the language servers right after a file shows instead of before. A
    -- function, because a table would only be added to LazyVim's own events.
    { "neovim/nvim-lspconfig", event = function() return { "VeryLazy" } end },
    -- LazyVim's clocks with AM and PM
    {
      "nvim-lualine/lualine.nvim",
      opts = function(_, opts)
        opts.sections.lualine_z = { function() return " " .. os.date("%-I:%M %p") end }
      end,
    },
    { "folke/snacks.nvim", opts = { notifier = { date_format = "%-I:%M %p" } } },
  },
  defaults = {
    -- By default, only LazyVim plugins will be lazy-loaded. Your custom plugins will load during startup.
    -- If you know what you're doing, you can set this to `true` to have all your custom plugins lazy-loaded by default.
    lazy = false,
    -- It's recommended to leave version=false for now, since a lot the plugin that support versioning,
    -- have outdated releases, which may break your Neovim install.
    version = false, -- always use the latest git commit
    -- version = "*", -- try installing the latest stable version for plugins that support semver
  },
  install = { colorscheme = { "tokyonight", "habamax" } },
  -- No update checker: supernova pins the plugins, and it runs Git for each of them at every start.
  performance = {
    rtp = {
      -- disable some rtp plugins
      disabled_plugins = {
        "gzip",
        -- "matchit",
        -- "matchparen",
        -- "netrwPlugin",
        "tarPlugin",
        "tohtml",
        "tutor",
        "zipPlugin",
      },
    },
  },
})
