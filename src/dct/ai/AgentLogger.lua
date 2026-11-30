-- SPDX-License-Identifier: LGPL-3.0

--- AgentLogger interface. Common logging interfaces for the
-- Agent class.
-- @classmod dct.ai.AgentLogger

local class      = require("dcsext.class")
local Logger     = require("dcsext.env.Logger")

local AgentLogger = class("AgentLogger", Logger)

--- Constructor.
function AgentLogger:__init(cls, debug)
	Logger.__init(self, cls.__clsname)
	self.cls = cls

	if debug == true then
		self:setLevel(Logger.level.debug)
	end
end

function AgentLogger:error(fmt, ...)
	Logger.error(self, "%s - "..fmt, self.cls.name, ...)
end

function AgentLogger:warn(fmt, ...)
	Logger.warn(self, "%s - "..fmt, self.cls.name, ...)
end

function AgentLogger:info(fmt, ...)
	Logger.info(self, "%s - "..fmt, self.cls.name, ...)
end

function AgentLogger:debug(fmt, ...)
	Logger.debug(self, "%s - "..fmt, self.cls.name, ...)
end

return AgentLogger
