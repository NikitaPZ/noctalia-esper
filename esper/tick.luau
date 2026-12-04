-- tick.luau: throttled-task registry for the service update() tick.
-- each task owns its own cadence and last-run stamp, so throttle state
-- moves out of the shared M table and into the module that uses it.
-- Modules register at factory time via D.tick (set by service.luau before
-- any module is required); the fns run at tick time, so they may resolve
-- D.* forwarders lazily. every() returns the task record so a caller can
-- zero task.last (force the next run) - the stream-stats task uses that for
-- its per-pass reset.
return function(noctalia, D)
  local tasks = {}
  local function every(seconds, fn)
    local task = { every = seconds, last = 0, fn = fn }
    table.insert(tasks, task)
    return task
  end
  local function run(now)
    for _, t in ipairs(tasks) do
      if now - t.last >= t.every then
        t.last = now
        t.fn(now)
      end
    end
  end
  return { every = every, run = run }
end
