-- safe.luau - the ONE CPU-budget guard for every shell-invoked callback.
-- The shell kills any async callback whose thread-CPU crosses ~25ms
-- ("exceeded its CPU budget"), and auto-disables a panel/plugin after
-- repeated escaped kills ("disabled after repeated timeouts"). Two contracts
-- make that survivable (see docs/LESSONS.md, verified since 1.54.1):
--   1. the kill surfaces as a CATCHABLE error, and the budget is DISARMED
--      before the raise, so a retry from the catch handler runs to completion;
--   2. the shell only counts a timeout when the error ESCAPES the callback,
--      so a pcall that never re-raises keeps the timeout counter at zero.
-- guard() applies both: pcall, and on a budget kill retry inside the handler
-- (up to RETRY_MAX) with the budget disarmed; any error is logged and
-- swallowed, never re-raised. watch() is guard() around a state watch.
-- left() is the cooperative soft budget for long loops (render, sweeps):
-- noctalia.nowMs() is wall-clock, so under load it over-counts thread-CPU -
-- the safe direction against the 25ms CPU budget.
-- Factory shape: function(noctalia); the pure classifier is on the instance
-- too (isBudgetKill) and is corpus-pinned in tests/run_tests.luau.

local SOFT_BUDGET_MS = 12 -- wall-clock soft cap for one callback's cooperative loop
local RETRY_MAX = 3 -- retries after a caught budget kill before giving up (logged, never escaped)

-- the shell's CPU-budget error text, raised between VM instructions when a
-- callback's thread-CPU crosses the budget. Plain find: the message is fixed
-- shell text, never a pattern source. Goes through tostring because the value
-- pcall receives is not guaranteed to be a string (a string-only test silently
-- disarmed the pre-1.54.1 retry arms).
local function isBudgetKill(err)
  local msg = type(err) == "string" and err or tostring(err)
  return msg:find("exceeded its CPU budget", 1, true) ~= nil
end

return function(noctalia)
  -- guard(name, fn) -> wrapped fn. Never lets an error escape: an escaped
  -- callback error is what feeds the shell's "repeated timeouts" auto-disable.
  -- On a budget kill the retry runs in this handler with the budget disarmed
  -- (contract 1), so checkpointed/idempotent work (render, archive) converges.
  local function guard(name, fn)
    return function(...)
      local args = table.pack(...)
      local attempt = 0
      while true do
        attempt = attempt + 1
        local t0 = noctalia.nowMs() or 0
        local res = table.pack(pcall(fn, table.unpack(args, 1, args.n)))
        local wall = (noctalia.nowMs() or 0) - t0
        if res[1] then
          if attempt > 1 then
            noctalia.log("esper: budget-kill caught name=" .. name .. " attempts=" .. attempt
              .. " wall=" .. wall .. "ms - completed on retry (budget disarmed)")
          end
          return table.unpack(res, 2, res.n)
        end
        local err = res[2]
        if not isBudgetKill(err) then
          noctalia.log("esper: callback " .. name .. " failed: " .. tostring(err))
          return nil
        end
        if attempt > RETRY_MAX then
          noctalia.log("esper: budget-kill NOT recovered name=" .. name .. " attempts=" .. attempt
            .. " - dropping the callback (no escape): " .. tostring(err))
          return nil
        end
        noctalia.log("esper: budget-kill caught name=" .. name .. " attempt=" .. attempt
          .. " wall=" .. wall .. "ms - retrying with the budget disarmed")
      end
    end
  end

  -- watch(name, key, fn): noctalia.state.watch with the callback guarded.
  local function watch(name, key, fn)
    noctalia.state.watch(key, guard(name, fn))
  end

  -- left(startMs) -> ms left of the soft budget for a cooperative loop:
  -- while safe.left(start) > 0 do chunk() end, then reschedule the rest.
  local function left(startMs)
    return SOFT_BUDGET_MS - ((noctalia.nowMs() or 0) - startMs)
  end

  return {
    guard = guard,
    watch = watch,
    left = left,
    isBudgetKill = isBudgetKill,
    SOFT_BUDGET_MS = SOFT_BUDGET_MS,
    RETRY_MAX = RETRY_MAX,
  }
end
