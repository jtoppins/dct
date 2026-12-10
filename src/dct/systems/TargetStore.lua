-- SPDX-License-Identifier: LGPL-3.0

--- TargetStore - thin lookup table of CharacterFacts by key.
-- @classmod dct.systems.TargetStore

local class = require("dcsext.class")
local EventHandler = require("dcsext.interfaces.EventHandler")

local TargetStore = class("TargetStore", EventHandler)

function TargetStore:__init()
	EventHandler.__init(self)
	self._facts = {}
end

function TargetStore:add(fact)
	if fact == nil then
		return
	end
	self._facts[fact:getKey()] = fact
end

function TargetStore:get(key)
	return self._facts[key]
end

function TargetStore:remove(key)
	if type(key) == "table" and type(key.getKey) == "function" then
		key = key:getKey()
	end
	self._facts[key] = nil
end

function TargetStore:iterate()
	return next, self._facts, nil
end

function TargetStore:register()
	EventHandler.register(self)
end

function TargetStore:unregister()
	EventHandler.unregister(self)
end

return TargetStore
