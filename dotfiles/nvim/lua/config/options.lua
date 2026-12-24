-- Options are automatically loaded before lazy.nvim startup
-- Default options that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/options.lua
-- Add any additional options here
vim.opt.relativenumber = false
vim.opt.clipboard = "unnamedplus"
-- No plugin needs Neovim's Python provider, and looking for it slows down opening Python files
vim.g.loaded_python3_provider = 0
