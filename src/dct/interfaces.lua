-- SPDX-License-Identifier: LGPL-3.0

--- interfaces - reusable interface and pattern classes.
-- Namespace aggregating the interface submodules:
--
-- * `Memory` - common way of interacting with facts

local pkgname = "dct.interfaces"
local _t = {}

_t.Action       = require(pkgname..".Action")
_t.Fact         = require(pkgname..".Fact")
_t.Goal         = require(pkgname..".Goal")

--- Provides a common API for interacting with an object that has
-- memory and attempts to remember facts.
-- @see dct.interfaces.Memory
_t.Memory       = require(pkgname..".Memory")
_t.Sensor       = require(pkgname..".Sensor")

return _t
