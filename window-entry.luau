-- `require` compilation is native and excluded from the 50 ms Lua budget.
-- Preloading dependencies directly ensures commands, keybinds and link routes
-- are registered immediately when the window loads or reloads plugins.
require("./store")
require("./ssh")
require("./i18n")
require("./login")
require("./auth")
require("./diag")
require("./window")
